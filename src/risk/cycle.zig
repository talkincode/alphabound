//! Strategy-cycle boundaries are human authorizations, not inferred trades.
//! Only the state owner commits a boundary. The append-only ledger, peak
//! checkpoints and event commit together before the engine publishes it.
const std = @import("std");
const state = @import("../core/state.zig");
const storage = @import("../storage/db.zig");
const clock = @import("../core/clock.zig");
const config = @import("../config.zig");
const journal = @import("../observability/journal.zig");
const D = @import("../core/decimal.zig").Decimal;
const Snap = state.PortfolioState;
const Db = storage.Db;
const Kv = storage.KvRepo;
const key = "strategy_cycle_peak_v1";
pub const phrase = "确认";
pub const ttl_ms = 90_000;
pub const Actor = enum { dashboard_session };
pub const Outcome = enum { pending, applied, stale_preview, unsafe_book, busy, storage_error };

pub fn eligible(s: Snap, now: i64) bool {
    return (s.risk_mode == .normal or (s.risk_mode == .halted and s.btc_total.isZero())) and s.reconciled and
        !s.account_projected and !s.unresolved_orders and !s.foreign_pending and s.accounting_ok and s.ledger_ok and s.disk_ok and s.journal_ok and
        s.freshness.market_last_ms <= now and s.freshness.account_last_ms <= now and s.freshness.marketFresh(now) and s.freshness.accountFresh(now) and s.bid_price.gt(.zero) and s.conservative_equity.gt(.zero) and s.high_watermark.gt(.zero);
}
pub const Quote = struct {
    id: i64,
    old: D,
    base: D,
    btc: D,
    cash: D,
    at: i64,
    pub fn from(s: Snap, at: i64) Quote {
        return .{ .id = s.cycle_id, .old = s.high_watermark, .base = s.conservative_equity, .btc = s.btc_total, .cash = s.cash_usdt, .at = at };
    }
    pub fn valid(q: Quote, s: Snap, now: i64) bool {
        return q.at > 0 and q.at <= now and now - q.at <= ttl_ms and std.meta.eql(q, from(s, q.at));
    }
    pub fn signature(q: Quote, secret: *const [32]u8, dd: D) [64]u8 {
        var buf: [400]u8 = undefined;
        const bytes = std.fmt.bufPrint(&buf, "cycle-v1|{d}|{d}|{d}|{d}|{d}|{d}|{d}", .{ q.id, q.old.raw, q.base.raw, q.btc.raw, q.cash.raw, q.at, dd.raw }) catch unreachable;
        var mac: [32]u8 = undefined;
        std.crypto.auth.hmac.sha2.HmacSha256.create(&mac, bytes, secret);
        var out: [64]u8 = undefined;
        _ = std.fmt.bufPrint(&out, "{x}", .{&mac}) catch unreachable;
        return out;
    }
};
pub const Request = struct { q: Quote, actor: Actor, ticket: u64 };
pub const Inbox = struct {
    mutex: std.atomic.Mutex = .unlocked,
    next: u64 = 0,
    pending: ?Request = null,
    outcome: Outcome = .stale_preview,
    fn lock(self: *Inbox) void {
        while (!self.mutex.tryLock()) std.atomic.spinLoopHint();
    }
    pub fn enqueue(self: *Inbox, q: Quote, actor: Actor) ?u64 {
        self.lock();
        defer self.mutex.unlock();
        if (self.outcome == .pending) return null;
        self.next += 1;
        self.pending = .{ .q = q, .actor = actor, .ticket = self.next };
        self.outcome = .pending;
        return self.next;
    }
    pub fn take(self: *Inbox) ?Request {
        self.lock();
        defer self.mutex.unlock();
        const r = self.pending;
        self.pending = null;
        return r;
    }
    pub fn finish(self: *Inbox, t: u64, o: Outcome) void {
        self.lock();
        defer self.mutex.unlock();
        if (self.next == t) self.outcome = o;
    }
    pub fn result(self: *Inbox, t: u64) ?Outcome {
        self.lock();
        defer self.mutex.unlock();
        return if (t != 0 and t == self.next) self.outcome else null;
    }
};

pub fn peak(kv: *Kv, id: i64, hwm: D, ts: []const u8) !void {
    if (id == 1) return; // the original period uses the legacy durable HWM
    var buf: [128]u8 = undefined;
    try kv.put(key, try std.fmt.bufPrint(&buf, "{d}|{f}", .{ id, hwm }), ts);
}
pub fn restore(db: *Db, kv: *Kv, engine: *state.Engine) !void {
    var stmt = try db.prepare("SELECT id, confirmed_ts, new_hwm FROM strategy_cycles ORDER BY id DESC LIMIT 1");
    defer stmt.finalize();
    var buf: [128]u8 = undefined;
    const data = try kv.getChecked(key, &buf);
    if (!try stmt.step()) {
        if (data != null) return error.InvalidCycle;
        return;
    }
    var fields = std.mem.splitScalar(u8, data orelse return error.InvalidCycle, '|');
    const id = try std.fmt.parseInt(i64, fields.next() orelse return error.InvalidCycle, 10);
    const hwm = try D.parse(fields.next() orelse return error.InvalidCycle);
    const baseline = try D.parse(stmt.columnText(2));
    if (hwm.lt(baseline) or fields.next() != null or id != stmt.columnInt(0) or id < 2 or !hwm.gt(.zero) or hwm.gt(engine.snapshot().lifetime_hwm)) return error.InvalidCycle;
    engine.installCycle(id, try clock.parseRfc3339Ms(stmt.columnText(1)), hwm);
}
/// Caller owns the fast loop, with no pending or working order/decision job.
pub fn start(db: *Db, kv: *Kv, events: *storage.EventsRepo, engine: *state.Engine, cfg: *const config.Config, r: Request, now: i64) !Outcome {
    const s = engine.snapshot();
    if (!eligible(s, now)) return .unsafe_book;
    if (!r.q.valid(s, now) or now <= s.cycle_started_ms) return .stale_preview;
    const id = try std.math.add(i64, s.cycle_id, 1);
    var tb: [40]u8 = undefined;
    const ts = try clock.formatRfc3339Ms(now, &tb);
    try db.execAll("BEGIN IMMEDIATE");
    var committed = false;
    defer if (!committed) {
        db.execAll("ROLLBACK") catch {};
    };
    if (try db.queryInt("SELECT COALESCE(MAX(id),1) FROM strategy_cycles") != s.cycle_id) return .stale_preview;
    if (try db.queryInt("SELECT COUNT(*) FROM orders WHERE status NOT IN ('FILLED','CANCELED','REJECTED')") != 0) return .unsafe_book;
    var ins = try db.prepare("INSERT INTO strategy_cycles(id,previous_id,confirmed_ts,old_hwm,new_hwm,old_drawdown,confirmed_via,confirmation) VALUES(?1,?2,?3,?4,?5,?6,?7,?8)");
    defer ins.finalize();
    try ins.bindInt(1, id);
    try ins.bindInt(2, s.cycle_id);
    try ins.bindText(3, ts);
    var buf: [64]u8 = undefined;
    var eqbuf: [64]u8 = undefined;
    var ddbuf: [64]u8 = undefined;
    try ins.bindText(4, try s.high_watermark.toString(&buf));
    try ins.bindText(5, try s.conservative_equity.toString(&eqbuf));
    try ins.bindText(6, try s.drawdown.toString(&ddbuf));
    try ins.bindText(7, @tagName(r.actor));
    try ins.bindText(8, phrase);
    _ = try ins.stepCritical();
    try peak(kv, id, s.conservative_equity, ts);
    try kv.put("risk_high_watermark", try s.lifetime_hwm.toString(&buf), ts);
    var eb: [512]u8 = undefined;
    const payload = try std.fmt.bufPrint(&eb, "{{\"from_cycle\":{d},\"cycle_id\":{d},\"old_hwm\":\"{f}\",\"new_hwm\":\"{f}\",\"confirmed_ts\":\"{s}\",\"confirmed_via\":\"{s}\",\"confirmation\":\"确认\"}}", .{ s.cycle_id, id, s.high_watermark, s.conservative_equity, ts, @tagName(r.actor) });
    if (!journal.logEventPayloadChecked(events, engine, "STRATEGY_CYCLE_STARTED", "operator", "WARN", cfg, payload)) return error.AuditFailed;
    try db.execAll("COMMIT");
    committed = true;
    engine.installCycle(id, now, s.conservative_equity);
    return .applied;
}

/// One row per cycle intersecting the report's window, using minute samples
/// AND both exact boundary valuations. Never bridge two cycles. Historical
/// reporting only; these rows are not sent back into the decision agent.
pub fn writeWindow(w: *std.Io.Writer, db: *Db, flows: *storage.CapitalFlowsRepo, from: []const u8, to: []const u8) !void {
    var st = try db.prepare("SELECT cycle_id,ts,equity,dd FROM strategy_cycle_marks WHERE ts>=?1 AND ts<=?2 ORDER BY cycle_id,ts,mark_order");
    defer st.finalize();
    try st.bindText(1, from);
    try st.bindText(2, to);
    const Segment = struct {
        id: i64 = 0,
        n: usize = 0,
        start_ms: i64 = 0,
        end_ms: i64 = 0,
        first: D = .zero,
        last: D = .zero,
        dd: D = .zero,
        fn write(seg: @This(), out: *std.Io.Writer, database: *Db, repo: *storage.CapitalFlowsRepo) !void {
            var a: [40]u8 = undefined;
            var b: [40]u8 = undefined;
            const lo = try clock.formatRfc3339Ms(seg.start_ms, &a);
            const hi = try clock.formatRfc3339Ms(seg.end_ms, &b);
            const f = try repo.summarizeWindow(database, lo, hi, seg.first, seg.last);
            try out.print("{{\"cycle_id\":{d},\"from\":\"{s}\",\"to\":\"{s}\",\"marks\":{d},\"equity_start\":\"{f}\",\"equity_end\":\"{f}\",\"max_drawdown\":\"{f}\",\"return\":", .{ seg.id, lo, hi, seg.n, seg.first, seg.last, seg.dd });
            if (seg.end_ms > seg.start_ms and seg.first.gt(.zero)) try out.print("\"{f}\"", .{f.adjusted_return}) else try out.writeAll("null");
            try out.writeByte('}');
        }
    };
    try w.writeByte('[');
    var seg = Segment{};
    while (try st.step()) {
        const id = st.columnInt(0);
        const ms = try clock.parseRfc3339Ms(st.columnText(1));
        const eq = try D.parse(st.columnText(2));
        const dd = try D.parse(st.columnText(3));
        if (id != seg.id) {
            if (seg.n > 0) {
                try seg.write(w, db, flows);
                try w.writeByte(',');
            }
            seg = .{ .id = id, .first = eq, .start_ms = ms };
        }
        seg.last = eq;
        seg.end_ms = ms;
        seg.dd = D.max(seg.dd, dd);
        seg.n += 1;
    }
    if (seg.n > 0) try seg.write(w, db, flows);
    try w.writeByte(']');
}

/// On-demand single-cycle plot. Read all edges from one SQLite snapshot, with
/// at most ~160 display buckets. Return and max DD use the original marks.
pub fn writeSeries(w: *std.Io.Writer, db: *Db, id: i64) !void {
    try db.execAll("BEGIN");
    defer db.execAll("ROLLBACK") catch {};
    var agg = try db.prepare("SELECT MIN(ts), MAX(ts), COUNT(*), MAX(CAST(dd AS REAL)) FROM strategy_cycle_marks WHERE cycle_id=?1");
    defer agg.finalize();
    try agg.bindInt(1, id);
    _ = try agg.step();
    try w.print("{{\"cycle_id\":{d},", .{id});
    if (agg.columnInt(2) == 0) {
        try w.writeAll("\"return\":null,\"max_drawdown\":null,\"points\":[]}");
        return;
    }
    const lo = agg.columnText(0);
    const hi = agg.columnText(1);
    var edge = try db.prepare("SELECT (SELECT equity FROM strategy_cycle_marks WHERE cycle_id=?1 AND ts=?2 ORDER BY mark_order LIMIT 1),(SELECT equity FROM strategy_cycle_marks WHERE cycle_id=?1 AND ts=?3 ORDER BY mark_order DESC LIMIT 1)");
    defer edge.finalize();
    try edge.bindInt(1, id);
    try edge.bindText(2, lo);
    try edge.bindText(3, hi);
    _ = try edge.step();
    const first = try D.parse(edge.columnText(0));
    const last = try D.parse(edge.columnText(1));
    const ms = try clock.parseRfc3339Ms(hi) - try clock.parseRfc3339Ms(lo);
    try w.print("\"from\":\"{s}\",\"to\":\"{s}\",\"equity_start\":\"{f}\",\"equity_end\":\"{f}\",\"max_drawdown\":{d:.8},\"return\":", .{ lo, hi, first, last, agg.columnFloat(3) });
    if (ms > 0 and first.gt(.zero)) {
        const ret = try storage.summarizeCapitalFlows(db, lo, hi, first, last);
        try w.print("\"{f}\"", .{ret.adjusted_return});
    } else try w.writeAll("null");
    try w.writeAll(",\"points\":[");
    var points = try db.prepare("SELECT MAX(ts),equity,hwm FROM strategy_cycle_marks WHERE cycle_id=?1 GROUP BY CAST(strftime('%s',ts) AS INTEGER)/?2 ORDER BY MAX(ts)");
    defer points.finalize();
    try points.bindInt(1, id);
    try points.bindInt(2, @max(1, @divFloor(ms, 160_000) + 1));
    var sep = false;
    while (try points.step()) {
        if (sep) try w.writeByte(',');
        sep = true;
        try std.json.Stringify.value(.{ .ts = points.columnText(0), .equity = points.columnText(1), .cycle_hwm = points.columnText(2) }, .{}, w);
    }
    try w.writeAll("]}");
}

const testing = std.testing;
test "failed audit rolls back cycle, old quotes cannot be replayed, and restart restores the correct peak" {
    var db = try Db.open(":memory:");
    defer db.close();
    var kv = try Kv.init(&db);
    defer kv.deinit();
    var events = try storage.EventsRepo.init(&db);
    defer events.deinit();
    var cfg = try config.parse(testing.allocator, "");
    defer cfg.deinit();
    var e = state.Engine.init(.{ .fee_rate = .zero, .slippage_rate = .zero }, cfg.max_drawdown);
    const t: i64 = 1_700_000_000_000;
    e.restoreHwm(D.fromInt(1000));
    _ = try e.apply(.{ .reconcile_result = .{ .cash_usdt = D.fromInt(950), .btc_total = .zero, .btc_available = .zero, .hwm_from_db = D.fromInt(1000), .clean = true, .ts_ms = t } });
    _ = try e.apply(.{ .market_tick = .{ .ts_ms = t, .mark = D.one, .bid = D.one } });
    const r = Request{ .q = Quote.from(e.snapshot(), t), .actor = .dashboard_session, .ticket = 1 };
    try db.execAll("CREATE TRIGGER synthetic_reject BEFORE INSERT ON events WHEN NEW.type='STRATEGY_CYCLE_STARTED' BEGIN SELECT RAISE(ABORT,'synthetic'); END");
    try testing.expectError(error.AuditFailed, start(&db, &kv, &events, &e, &cfg, r, t));
    try testing.expectEqual(@as(i64, 0), try db.queryInt("SELECT COUNT(*) FROM strategy_cycles"));
    try testing.expect(e.snapshot().cycle_id == 1);
    try db.execAll("DROP TRIGGER synthetic_reject");
    try testing.expectEqual(Outcome.unsafe_book, try start(&db, &kv, &events, &e, &cfg, r, t));
    // As in the daemon, a successful audited event restores journal health.
    try testing.expect(journal.logEventPayloadChecked(&events, &e, "SYNTHETIC_RECOVERY", "test", "INFO", &cfg, "{}"));
    try testing.expectEqual(Outcome.applied, try start(&db, &kv, &events, &e, &cfg, r, t));
    try testing.expectEqual(Outcome.stale_preview, try start(&db, &kv, &events, &e, &cfg, r, t + 1));
    try testing.expectEqual(@as(i64, 1), try db.queryInt("SELECT COUNT(*) FROM strategy_cycles WHERE previous_id=1 AND id=2 AND old_hwm='1000' AND new_hwm='950' AND old_drawdown='0.05' AND confirmation='确认' AND confirmed_via='dashboard_session'"));
    try testing.expectEqual(@as(i64, 1), try db.queryInt("SELECT COUNT(*) FROM events WHERE type='STRATEGY_CYCLE_STARTED'"));
    try testing.expectError(error.ExecFailed, db.execAll("UPDATE strategy_cycles SET new_hwm='1'"));
    e.restoreHwm(D.fromInt(1000));
    try restore(&db, &kv, &e);
    try testing.expect(e.snapshot().high_watermark.eql(D.fromInt(950)) and e.snapshot().lifetime_hwm.eql(D.fromInt(1000)));
    try kv.put(key, "2|12", "synthetic-time");
    try testing.expectError(error.InvalidCycle, restore(&db, &kv, &e));
}

test "liquidation and price ticks do not roll cycles; a changed or expired preview is invalid" {
    var s = Snap{ .cycle_id = 3, .high_watermark = D.fromInt(100), .conservative_equity = D.fromInt(95), .cash_usdt = D.fromInt(95) };
    const q = Quote.from(s, 1000);
    try testing.expect(q.valid(s, 1001));
    s.conservative_equity = D.fromInt(94);
    try testing.expect(!q.valid(s, 1001));
    s.conservative_equity = q.base;
    try testing.expect(!q.valid(s, 1000 + ttl_ms + 1));
    var e = state.Engine.init(.{ .fee_rate = .zero, .slippage_rate = .zero }, D.fromRaw(10_000_000));
    e.restoreHwm(D.fromInt(100));
    e.installCycle(3, 1000, D.fromInt(95));
    _ = try e.apply(.{ .reconcile_result = .{ .cash_usdt = D.fromInt(45), .btc_total = D.one, .btc_available = D.one, .hwm_from_db = D.fromInt(95), .clean = true, .ts_ms = 1001 } });
    _ = try e.apply(.{ .market_tick = .{ .ts_ms = 1001, .bid = D.fromInt(50), .mark = D.fromInt(50) } });
    for (0..2) |_| _ = try e.apply(.{ .reconcile_result = .{ .cash_usdt = D.fromInt(94), .btc_total = .zero, .btc_available = .zero, .hwm_from_db = D.fromInt(95), .clean = true, .ts_ms = 1002 } });
    const flat = e.snapshot();
    try testing.expect(flat.cycle_id == 3 and flat.cycle_started_ms == 1000 and flat.high_watermark.eql(D.fromInt(95)) and flat.drawdown.gt(.zero));
}

test "weekly segments use both ends of a boundary, and keep historical loss out of next cycle" {
    var db = try Db.open(":memory:");
    defer db.close();
    var flows = try storage.CapitalFlowsRepo.init(&db);
    defer flows.deinit();
    var eq = try storage.EquityRepo.init(&db);
    defer eq.deinit();
    try eq.append(.{ .ts = "2026-01-01T00:00:00.000Z", .interval = "1m", .equity = "100", .hwm = "100", .drawdown = "0", .cash = "100", .btc_value = "0" });
    try db.execAll("INSERT INTO strategy_cycles VALUES(2,1,'2026-01-02T00:00:00.000Z','100','95','0.05','dashboard_session','确认')");
    try eq.append(.{ .strategy_cycle_id = 2, .ts = "2026-01-03T00:00:00.000Z", .interval = "1m", .equity = "96.9", .hwm = "100", .drawdown = "0.031", .cycle_hwm = "96.9", .cycle_drawdown = "0", .cash = "96.9", .btc_value = "0" });
    var buf: [4096]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try writeWindow(&w, &db, &flows, "2026-01-01", "2026-01-04");
    var parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, w.buffered(), .{});
    defer parsed.deinit();
    const rows = parsed.value.array.items;
    try testing.expect(rows.len == 2);
    try testing.expectEqualStrings("-0.05", rows[0].object.get("return").?.string);
    try testing.expectEqualStrings("0.05", rows[0].object.get("max_drawdown").?.string);
    try testing.expectEqualStrings("0.02", rows[1].object.get("return").?.string);
    try testing.expectEqualStrings("0", rows[1].object.get("max_drawdown").?.string);
    w = .fixed(&buf);
    try writeSeries(&w, &db, 2);
    const series = try std.json.parseFromSlice(std.json.Value, testing.allocator, w.buffered(), .{});
    defer series.deinit();
    try testing.expectEqualStrings("0.02", series.value.object.get("return").?.string);
    try testing.expect(series.value.object.get("points").?.array.items.len == 2);
}
