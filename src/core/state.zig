//! State Engine (§3.2, §4.2): the single owner of mutable trading state.
//! All inputs (WS ticks, REST reconciliation, order execution, agent
//! proposals) become messages processed in order; every mutation bumps the
//! snapshot version. Readers only ever see immutable snapshots.

const std = @import("std");
const dec = @import("decimal.zig");
const Decimal = dec.Decimal;
const sm = @import("../risk/state_machine.zig");
const equity_mod = @import("../risk/equity.zig");
const orders_mod = @import("../execution/orders.zig");

pub const FreshnessState = struct {
    pub const default_market_ttl_ms: i64 = 10_000;

    /// Local wall-clock time when the last market input was *received*.
    /// Never the venue timestamp: an exchange `ts` can already be one poll
    /// interval old at ingestion, so judging freshness by it expired the TTL
    /// just before the next poll and flapped NORMAL↔EXIT_ONLY.
    market_last_ms: i64 = 0,
    account_last_ms: i64 = 0,
    /// Data older than this is stale (drives EXIT_ONLY, §7.2).
    market_ttl_ms: i64 = default_market_ttl_ms,
    account_ttl_ms: i64 = 30_000,

    /// Three polls of tolerance: one slow request must not degrade the book,
    /// two consecutive misses should.
    pub fn marketTtlFor(poll_interval_ms: u32) i64 {
        return @max(default_market_ttl_ms, @as(i64, poll_interval_ms) * 3);
    }

    pub fn marketFresh(self: FreshnessState, now_ms: i64) bool {
        return self.market_last_ms > 0 and now_ms - self.market_last_ms <= self.market_ttl_ms;
    }

    pub fn accountFresh(self: FreshnessState, now_ms: i64) bool {
        return self.account_last_ms > 0 and now_ms - self.account_last_ms <= self.account_ttl_ms;
    }
};

pub const PortfolioState = struct {
    version: u64 = 0,
    as_of_ms: i64 = 0,
    cash_usdt: Decimal = Decimal.zero,
    btc_total: Decimal = Decimal.zero,
    btc_available: Decimal = Decimal.zero,
    bid_price: Decimal = Decimal.zero, // liquidation-side price
    mark_price: Decimal = Decimal.zero,
    conservative_equity: Decimal = Decimal.zero,
    /// Current strategy cycle only. Lifetime accounting never gates a new cycle.
    high_watermark: Decimal = Decimal.zero,
    lifetime_hwm: Decimal = Decimal.zero,
    lifetime_drawdown: Decimal = Decimal.zero,
    cycle_id: i64 = 1,
    cycle_started_ms: i64 = 0,
    drawdown: Decimal = Decimal.zero,
    risk_mode: sm.RiskMode = .exit_only, // fail-closed until reconciled
    reconciled: bool = false,
    /// Cash/BTC hold a local projection of fills the venue has not yet
    /// confirmed through an authoritative balance. Never counts as fresh.
    account_projected: bool = false,
    /// Balance changes must be explained by confirmed fills or external proof.
    /// Unknown differences block increases/HWM advancement, not safe exits.
    accounting_ok: bool = true,
    unresolved_orders: bool = false,
    /// Orders the local ledger does not own are resting on the venue. Blocks
    /// new risk (like `unresolved_orders`) but never blocks a risk-reducing exit.
    foreign_pending: bool = false,
    /// False when the DB volume is in low/critical free-space band (FD7).
    disk_ok: bool = true,
    /// False when the audit journal (events append) is failing (AC-GO6):
    /// un-auditable trading must not continue increasing risk.
    journal_ok: bool = true,
    /// False when the order ledger cannot persist intents/progress: orders
    /// the process cannot recover after a crash must not be created.
    ledger_ok: bool = true,
    /// Bumped whenever an external deposit/withdrawal rescales the book; a
    /// proposal formed before it no longer describes the account.
    flow_epoch: u32 = 0,
    freshness: FreshnessState = .{},
};

pub const Message = union(enum) {
    market_tick: struct {
        /// Venue timestamp: display/ordering only, never freshness.
        ts_ms: i64,
        bid: Decimal,
        mark: Decimal,
        /// Local wall time when the poller received the tick. 0 keeps callers
        /// that already work in local time (tests) on the `ts_ms` fallback.
        seen_ms: i64 = 0,
    },
    account_update: struct {
        ts_ms: i64,
        cash_usdt: Decimal,
        btc_total: Decimal,
        btc_available: Decimal,
    },
    /// Local best-effort book from verified fill increments while the venue
    /// balance is unavailable or lagging. Unlike `account_update` it does not
    /// refresh account freshness, never advances the HWM and leaves the book
    /// flagged as unconfirmed until the next authoritative balance.
    account_projection: struct {
        ts_ms: i64,
        cash_usdt: Decimal,
        btc_total: Decimal,
        btc_available: Decimal,
    },
    reconcile_result: struct {
        ts_ms: i64,
        cash_usdt: Decimal,
        btc_total: Decimal,
        btc_available: Decimal,
        hwm_from_db: Decimal,
        clean: bool, // false = mismatch found, corrections were emitted
        /// Set together for a detected external deposit/withdrawal. The HWM is
        /// rescaled before revaluation so performance drawdown stays continuous.
        flow_equity_before: Decimal = Decimal.zero,
        flow_equity_after: Decimal = Decimal.zero,
    },
    order_ambiguity: struct { present: bool },
    /// Orders outside the local ledger are resting on the venue.
    foreign_pending: struct { present: bool },
    risk_trigger: sm.Trigger,
    /// Disk free-space health for the DB volume (FD7). `ok=false` → degraded.
    disk_status: struct { ok: bool },
    /// Audit journal write health (AC-GO6). `ok=false` → degraded.
    journal_status: struct { ok: bool },
    /// Order ledger (intent/progress rows) write health. `ok=false` → degraded.
    ledger_status: struct { ok: bool },
    accounting_status: struct { ok: bool },
    clock_tick: struct { ts_ms: i64 }, // periodic freshness re-evaluation
};

pub const ApplyResult = struct {
    /// Risk mode changed during this message (journal from/to + destination severity).
    mode_changed: bool = false,
    /// Drawdown boundary reached during this message.
    boundary_hit: bool = false,
};

/// A risk-mode change recorded by `Engine.apply`, drained by the owner and
/// journaled as one `RISK_MODE_CHANGED` event. Every `apply` path (market
/// tick, clock tick, reconcile, order ambiguity, disk/journal status) used to
/// be able to flip the mode silently; only the market-tick caller emitted an
/// event, so the journal showed dozens of EXIT_ONLY→NORMAL "changes" with no
/// matching entry. Recording here makes the transition itself the source of
/// truth regardless of which message caused it.
pub const ModeTransition = struct {
    from: sm.RiskMode,
    to: sm.RiskMode,
    /// Message tag that caused the first transition (e.g. "clock_tick").
    cause: []const u8,
    ts_ms: i64,
    /// Additional transitions folded into this record before it was drained.
    bounces: u32 = 0,
};

/// Capacity of the cross-thread message inbox (see `Engine.submit`).
pub const inbox_cap: usize = 256;

pub const Engine = struct {
    state: PortfolioState = .{},
    exit_costs: equity_mod.ExitCostParams,
    max_drawdown: Decimal,
    pending_transition: ?ModeTransition = null,

    // -- Concurrency ---------------------------------------------------------
    // One thread (the owner) mutates state. Other threads never touch it: they
    // `submit` messages that the owner applies in order via `drainInbox`, and
    // read immutable snapshots. `lock` only guards the short copy-in/copy-out
    // sections, so a reader can never observe a half-applied message.
    lock: std.atomic.Mutex = .unlocked,
    /// Owner thread id; 0 = unclaimed (single-threaded use, tests).
    owner: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
    inbox: [inbox_cap]Queued = undefined,
    inbox_len: usize = 0,
    inbox_overflowed: bool = false,
    submitted_seq: u64 = 0,
    applied_seq: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),

    const Queued = struct { seq: u64, msg: Message };

    fn currentThread() u64 {
        return @as(u64, @intCast(std.Thread.getCurrentId())) + 1;
    }

    fn lockState(self: *Engine) void {
        while (!self.lock.tryLock()) std.atomic.spinLoopHint();
    }

    /// Declare the calling thread the state owner (the fast risk loop).
    pub fn claimOwner(self: *Engine) void {
        self.owner.store(currentThread(), .release);
    }

    pub fn isOwner(self: *const Engine) bool {
        const o = self.owner.load(.acquire);
        return o == 0 or o == currentThread();
    }

    /// Return and clear the pending transition record, if any.
    pub fn takeModeTransition(self: *Engine) ?ModeTransition {
        self.lockState();
        defer self.lock.unlock();
        const t = self.pending_transition;
        self.pending_transition = null;
        return t;
    }

    /// Send a message to the state owner. On the owner thread it applies
    /// immediately; from any other thread it is queued (bounded, never blocks)
    /// and applied in submission order by the owner's next `drainInbox`.
    /// Returns a ticket for `waitApplied` (0 when applied inline).
    pub fn submit(self: *Engine, msg: Message) dec.DecimalError!u64 {
        if (self.isOwner()) {
            _ = try self.apply(msg);
            return 0;
        }
        self.lockState();
        defer self.lock.unlock();
        if (self.inbox_len >= inbox_cap) {
            // Dropping silently could lose an "order ambiguity: true"; the owner
            // fails closed instead (see drainInbox).
            self.inbox_overflowed = true;
            return 0;
        }
        self.submitted_seq += 1;
        self.inbox[self.inbox_len] = .{ .seq = self.submitted_seq, .msg = msg };
        self.inbox_len += 1;
        return self.submitted_seq;
    }

    /// Block (bounded) until a submitted message has been applied.
    pub fn waitApplied(self: *Engine, ticket: u64, io: std.Io, timeout_ms: u32) bool {
        if (ticket == 0) return true;
        var waited: u32 = 0;
        while (self.applied_seq.load(.acquire) < ticket) {
            if (waited >= timeout_ms) return false;
            io.sleep(.{ .nanoseconds = 2_000_000 }, .awake) catch return false;
            waited += 2;
        }
        return true;
    }

    /// Submit and wait until the owner applied it (later reads see the effect).
    pub fn submitSync(self: *Engine, msg: Message, io: std.Io) void {
        const ticket = self.submit(msg) catch return;
        _ = self.waitApplied(ticket, io, 1_000);
    }

    /// Owner only: apply every queued message in order. Returns how many.
    pub fn drainInbox(self: *Engine) usize {
        var batch: [inbox_cap]Queued = undefined;
        var n: usize = 0;
        var overflowed = false;
        {
            self.lockState();
            defer self.lock.unlock();
            n = self.inbox_len;
            @memcpy(batch[0..n], self.inbox[0..n]);
            self.inbox_len = 0;
            overflowed = self.inbox_overflowed;
            self.inbox_overflowed = false;
        }
        for (batch[0..n]) |q| {
            _ = self.apply(q.msg) catch {};
            self.applied_seq.store(q.seq, .release);
        }
        if (overflowed) {
            std.debug.print("[state] inbox overflow — failing closed (order ambiguity)\n", .{});
            _ = self.apply(.{ .order_ambiguity = .{ .present = true } }) catch {};
        }
        return n;
    }

    pub fn init(exit_costs: equity_mod.ExitCostParams, max_drawdown: Decimal) Engine {
        return .{ .exit_costs = exit_costs, .max_drawdown = max_drawdown };
    }

    /// Restore high watermark from storage at boot (§7.1 BOOTING).
    pub fn restoreHwm(self: *Engine, hwm: Decimal) void {
        self.lockState();
        defer self.lock.unlock();
        self.state.lifetime_hwm = hwm;
        self.state.high_watermark = hwm;
        self.state.version += 1;
    }

    /// Owner only, after boot restore or a durable human-confirmed transaction.
    /// No order, health transition, resume, or synthetic balance update.
    pub fn installCycle(self: *Engine, id: i64, started: i64, peak: Decimal) void {
        std.debug.assert(self.isOwner());
        self.lockState();
        defer self.lock.unlock();
        self.state.cycle_id = id;
        self.state.cycle_started_ms = started;
        self.state.high_watermark = peak;
        self.state.drawdown = if (self.state.conservative_equity.gt(Decimal.zero)) equity_mod.drawdown(peak, self.state.conservative_equity) catch Decimal.one else Decimal.zero;
        self.state.version += 1;
    }

    /// Sequentially apply one message. This is the only place state mutates.
    pub fn apply(self: *Engine, msg: Message) dec.DecimalError!ApplyResult {
        // A second writer would race the owner. Instead of mutating from here,
        // hand the message to the owner (it is applied, in order, on its next
        // `drainInbox`); the result is empty because nothing changed yet.
        if (!self.isOwner()) {
            _ = try self.submit(msg);
            return .{};
        }
        self.lockState();
        defer self.lock.unlock();
        return self.applyLocked(msg);
    }

    fn applyLocked(self: *Engine, msg: Message) dec.DecimalError!ApplyResult {
        var result = ApplyResult{};
        const prev_mode = self.state.risk_mode;

        switch (msg) {
            .market_tick => |t| {
                const seen_ms = if (t.seen_ms > 0) t.seen_ms else t.ts_ms;
                self.state.bid_price = t.bid;
                self.state.mark_price = t.mark;
                self.state.freshness.market_last_ms = seen_ms;
                self.state.as_of_ms = seen_ms;
                try self.revalue(seen_ms);
            },
            .account_update => |u| {
                self.state.cash_usdt = u.cash_usdt;
                self.state.btc_total = u.btc_total;
                self.state.btc_available = u.btc_available;
                self.state.freshness.account_last_ms = u.ts_ms;
                self.state.account_projected = false;
                self.state.as_of_ms = u.ts_ms;
                try self.revalue(u.ts_ms);
            },
            .account_projection => |u| {
                self.state.cash_usdt = u.cash_usdt;
                self.state.btc_total = u.btc_total;
                self.state.btc_available = u.btc_available;
                self.state.account_projected = true;
                try self.revalueWith(self.state.as_of_ms, false);
            },
            .reconcile_result => |r| {
                self.state.cash_usdt = r.cash_usdt;
                self.state.btc_total = r.btc_total;
                self.state.btc_available = r.btc_available;
                self.state.high_watermark = Decimal.max(self.state.high_watermark, r.hwm_from_db);
                if (!r.flow_equity_before.eql(Decimal.zero) or !r.flow_equity_after.eql(Decimal.zero)) {
                    self.state.flow_epoch +%= 1;
                    self.state.lifetime_hwm = try equity_mod.adjustHighWatermarkForFlow(self.state.lifetime_hwm, r.flow_equity_before, r.flow_equity_after);
                    self.state.high_watermark = try equity_mod.adjustHighWatermarkForFlow(
                        self.state.high_watermark,
                        r.flow_equity_before,
                        r.flow_equity_after,
                    );
                }
                self.state.freshness.account_last_ms = r.ts_ms;
                self.state.account_projected = false;
                self.state.reconciled = r.clean;
                self.state.as_of_ms = r.ts_ms;
                try self.revalue(r.ts_ms);
            },
            .order_ambiguity => |o| {
                self.state.unresolved_orders = o.present;
                self.evaluateHealth(self.state.as_of_ms);
            },
            .foreign_pending => |f| {
                self.state.foreign_pending = f.present;
                self.evaluateHealth(self.state.as_of_ms);
            },
            .risk_trigger => |t| {
                self.state.risk_mode = sm.next(self.state.risk_mode, t);
            },
            .disk_status => |dsk| {
                self.state.disk_ok = dsk.ok;
                self.evaluateHealth(self.state.as_of_ms);
            },
            .journal_status => |j| {
                self.state.journal_ok = j.ok;
                self.evaluateHealth(self.state.as_of_ms);
            },
            .ledger_status => |l| {
                self.state.ledger_ok = l.ok;
                self.evaluateHealth(self.state.as_of_ms);
            },
            .accounting_status => |a| {
                self.state.accounting_ok = a.ok;
                self.evaluateHealth(self.state.as_of_ms);
            },
            .clock_tick => |c| {
                self.state.as_of_ms = c.ts_ms;
                self.evaluateHealth(c.ts_ms);
            },
        }

        self.state.version += 1;
        result.mode_changed = self.state.risk_mode != prev_mode;
        if (result.mode_changed) {
            if (self.pending_transition) |*t| {
                t.to = self.state.risk_mode;
                t.bounces += 1;
            } else {
                self.pending_transition = .{
                    .from = prev_mode,
                    .to = self.state.risk_mode,
                    .cause = @tagName(std.meta.activeTag(msg)),
                    .ts_ms = self.state.as_of_ms,
                };
            }
        }
        result.boundary_hit = self.state.drawdown.gte(self.max_drawdown) and
            self.state.high_watermark.gt(Decimal.zero);
        return result;
    }

    /// Immutable snapshot for readers (agent, dashboard, risk worker).
    pub fn snapshot(self: *const Engine) PortfolioState {
        const mutable: *Engine = @constCast(self);
        mutable.lockState();
        defer mutable.lock.unlock();
        return self.state;
    }

    fn revalue(self: *Engine, now_ms: i64) dec.DecimalError!void {
        return self.revalueWith(now_ms, true);
    }

    /// `advance_hwm=false` re-prices an unconfirmed projection: it may deepen
    /// drawdown (conservative) but must never raise the boundary reference.
    fn revalueWith(self: *Engine, now_ms: i64, advance_hwm: bool) dec.DecimalError!void {
        if (self.state.bid_price.gt(Decimal.zero)) {
            const r = try equity_mod.conservativeEquity(.{
                .cash_usdt = self.state.cash_usdt,
                .btc_total = self.state.btc_total,
                .liq_price = self.state.bid_price,
                .exit_costs = self.exit_costs,
            });
            self.state.conservative_equity = r.equity;
            if (self.state.reconciled and advance_hwm and !self.state.account_projected and self.state.accounting_ok and self.state.freshness.marketFresh(now_ms)) {
                // HWM only advances on reconciled data — unconfirmed balances
                // must not raise the boundary reference (§5.1 conservatism).
                self.state.lifetime_hwm = equity_mod.updateHighWatermark(self.state.lifetime_hwm, r.equity);
                self.state.high_watermark = equity_mod.updateHighWatermark(self.state.high_watermark, r.equity);
            }
            self.state.lifetime_hwm = Decimal.max(self.state.lifetime_hwm, self.state.high_watermark);
            self.state.lifetime_drawdown = try equity_mod.drawdown(self.state.lifetime_hwm, r.equity);
            self.state.drawdown = try equity_mod.drawdown(self.state.high_watermark, r.equity);
        }
        self.evaluateHealth(now_ms);

        // Boundary breach forces flattening (§5.3), regardless of health.
        if (self.state.high_watermark.gt(Decimal.zero) and
            self.state.drawdown.gte(self.max_drawdown) and
            (self.state.risk_mode == .normal or self.state.risk_mode == .exit_only))
        {
            self.state.risk_mode = sm.next(self.state.risk_mode, .exit_trigger);
        }
    }

    fn evaluateHealth(self: *Engine, now_ms: i64) void {
        const healthy = self.state.reconciled and
            !self.state.unresolved_orders and
            !self.state.foreign_pending and
            self.state.disk_ok and
            self.state.journal_ok and
            self.state.ledger_ok and
            !self.state.account_projected and
            self.state.accounting_ok and
            self.state.freshness.marketFresh(now_ms) and
            self.state.freshness.accountFresh(now_ms);
        const trigger: sm.Trigger = if (healthy) .conditions_ok else .degraded;
        self.state.risk_mode = sm.next(self.state.risk_mode, trigger);
    }
};

// ---------------------------------------------------------------------------

const testing = std.testing;

test "a confirmed cycle changes risk peak, not wealth, historical performance or halt" {
    var e = testEngine();
    e.restoreHwm(d("1000"));
    _ = try e.apply(.{ .market_tick = .{ .ts_ms = 100, .bid = d("100"), .mark = d("100") } });
    _ = try e.apply(.{ .reconcile_result = .{ .ts_ms = 100, .cash_usdt = d("950"), .btc_total = .zero, .btc_available = .zero, .hwm_from_db = d("1000"), .clean = true } });
    _ = try e.apply(.{ .risk_trigger = .fatal });
    e.installCycle(2, 101, d("950"));
    _ = try e.apply(.{ .market_tick = .{ .ts_ms = 102, .bid = d("101"), .mark = d("101") } });
    const s = e.snapshot();
    try testing.expect(s.cycle_id == 2 and s.cycle_started_ms == 101);
    try testing.expect(s.high_watermark.eql(d("950")) and s.drawdown.isZero());
    try testing.expect(s.lifetime_hwm.eql(d("1000")) and s.lifetime_drawdown.eql(d("0.05")));
    try testing.expect(s.cash_usdt.eql(d("950")) and s.btc_total.isZero() and s.risk_mode == .halted);
}

fn d(s: []const u8) Decimal {
    return Decimal.parse(s) catch unreachable;
}

fn testEngine() Engine {
    return Engine.init(
        .{ .fee_rate = d("0.001"), .slippage_rate = d("0.0005") },
        d("0.10"),
    );
}

test "starts exit_only until reconciled and fresh" {
    var e = testEngine();
    try testing.expectEqual(sm.RiskMode.exit_only, e.snapshot().risk_mode);

    _ = try e.apply(.{ .market_tick = .{ .ts_ms = 1000, .bid = d("100000"), .mark = d("100050") } });
    try testing.expectEqual(sm.RiskMode.exit_only, e.snapshot().risk_mode); // account still unknown

    _ = try e.apply(.{ .reconcile_result = .{
        .ts_ms = 1500,
        .cash_usdt = d("100"),
        .btc_total = d("0"),
        .btc_available = d("0"),
        .hwm_from_db = d("100"),
        .clean = true,
    } });
    try testing.expectEqual(sm.RiskMode.normal, e.snapshot().risk_mode);
    try testing.expect(e.snapshot().reconciled);
}

test "versions increase monotonically per message" {
    var e = testEngine();
    const v0 = e.snapshot().version;
    _ = try e.apply(.{ .clock_tick = .{ .ts_ms = 1 } });
    _ = try e.apply(.{ .clock_tick = .{ .ts_ms = 2 } });
    try testing.expectEqual(v0 + 2, e.snapshot().version);
}

test "disk not ok degrades to exit_only until cleared" {
    var e = testEngine();
    _ = try e.apply(.{ .market_tick = .{ .ts_ms = 1000, .bid = d("100000"), .mark = d("100000") } });
    _ = try e.apply(.{ .reconcile_result = .{
        .ts_ms = 1000,
        .cash_usdt = d("100"),
        .btc_total = d("0"),
        .btc_available = d("0"),
        .hwm_from_db = d("100"),
        .clean = true,
    } });
    try testing.expectEqual(sm.RiskMode.normal, e.snapshot().risk_mode);

    _ = try e.apply(.{ .disk_status = .{ .ok = false } });
    try testing.expectEqual(sm.RiskMode.exit_only, e.snapshot().risk_mode);
    try testing.expect(!e.snapshot().disk_ok);

    // Fresh market tick must not clear disk pressure by itself.
    _ = try e.apply(.{ .market_tick = .{ .ts_ms = 2000, .bid = d("100000"), .mark = d("100000") } });
    try testing.expectEqual(sm.RiskMode.exit_only, e.snapshot().risk_mode);

    _ = try e.apply(.{ .disk_status = .{ .ok = true } });
    _ = try e.apply(.{ .market_tick = .{ .ts_ms = 3000, .bid = d("100000"), .mark = d("100000") } });
    try testing.expectEqual(sm.RiskMode.normal, e.snapshot().risk_mode);
}

test "journal failure degrades to exit_only until writes recover (AC-GO6)" {
    var e = testEngine();
    _ = try e.apply(.{ .market_tick = .{ .ts_ms = 1000, .bid = d("100000"), .mark = d("100000") } });
    _ = try e.apply(.{ .reconcile_result = .{
        .ts_ms = 1000,
        .cash_usdt = d("100"),
        .btc_total = d("0"),
        .btc_available = d("0"),
        .hwm_from_db = d("100"),
        .clean = true,
    } });
    try testing.expectEqual(sm.RiskMode.normal, e.snapshot().risk_mode);

    _ = try e.apply(.{ .journal_status = .{ .ok = false } });
    try testing.expectEqual(sm.RiskMode.exit_only, e.snapshot().risk_mode);
    try testing.expect(!e.snapshot().journal_ok);

    // Fresh market data must not clear a broken audit journal by itself.
    _ = try e.apply(.{ .market_tick = .{ .ts_ms = 2000, .bid = d("100000"), .mark = d("100000") } });
    try testing.expectEqual(sm.RiskMode.exit_only, e.snapshot().risk_mode);

    _ = try e.apply(.{ .journal_status = .{ .ok = true } });
    _ = try e.apply(.{ .market_tick = .{ .ts_ms = 3000, .bid = d("100000"), .mark = d("100000") } });
    try testing.expectEqual(sm.RiskMode.normal, e.snapshot().risk_mode);
}

test "stale market data degrades to exit_only" {
    var e = testEngine();
    _ = try e.apply(.{ .market_tick = .{ .ts_ms = 1000, .bid = d("100000"), .mark = d("100000") } });
    _ = try e.apply(.{ .reconcile_result = .{
        .ts_ms = 1000,
        .cash_usdt = d("100"),
        .btc_total = d("0"),
        .btc_available = d("0"),
        .hwm_from_db = d("100"),
        .clean = true,
    } });
    try testing.expectEqual(sm.RiskMode.normal, e.snapshot().risk_mode);

    // 60 seconds later with no market data → stale → EXIT_ONLY
    _ = try e.apply(.{ .clock_tick = .{ .ts_ms = 61_000 } });
    try testing.expectEqual(sm.RiskMode.exit_only, e.snapshot().risk_mode);

    // fresh tick + fresh account restores NORMAL
    _ = try e.apply(.{ .account_update = .{ .ts_ms = 61_500, .cash_usdt = d("100"), .btc_total = d("0"), .btc_available = d("0") } });
    _ = try e.apply(.{ .market_tick = .{ .ts_ms = 62_000, .bid = d("100000"), .mark = d("100000") } });
    try testing.expectEqual(sm.RiskMode.normal, e.snapshot().risk_mode);
}

test "market freshness uses local receipt time, not the venue timestamp" {
    var e = testEngine();
    // Book and balance arrive together at local time 9000, but the venue
    // stamped the tick 8s earlier. Judging freshness by the venue ts expired
    // the TTL just before the next poll and flapped NORMAL↔EXIT_ONLY (issue #65).
    _ = try e.apply(.{ .market_tick = .{ .ts_ms = 1000, .seen_ms = 9000, .bid = d("100000"), .mark = d("100000") } });
    _ = try e.apply(.{ .reconcile_result = .{
        .ts_ms = 9000,
        .cash_usdt = d("100"),
        .btc_total = d("0"),
        .btc_available = d("0"),
        .hwm_from_db = d("100"),
        .clean = true,
    } });
    try testing.expectEqual(sm.RiskMode.normal, e.snapshot().risk_mode);
    try testing.expectEqual(@as(i64, 9000), e.snapshot().freshness.market_last_ms);

    // Still well inside the TTL of the *receipt* stamp: no degradation.
    _ = try e.apply(.{ .clock_tick = .{ .ts_ms = 12_000 } });
    try testing.expectEqual(sm.RiskMode.normal, e.snapshot().risk_mode);

    // The TTL still bites once the local stamp is genuinely old.
    _ = try e.apply(.{ .clock_tick = .{ .ts_ms = 19_500 } });
    try testing.expectEqual(sm.RiskMode.exit_only, e.snapshot().risk_mode);
}

test "market ttl derives from the poll interval with a floor" {
    try testing.expectEqual(@as(i64, 10_000), FreshnessState.marketTtlFor(2000));
    try testing.expectEqual(@as(i64, 10_000), FreshnessState.marketTtlFor(3000));
    try testing.expectEqual(@as(i64, 15_000), FreshnessState.marketTtlFor(5000));
}

test "operator exit_trigger moves normal to flattening" {
    var e = testEngine();
    // Reach NORMAL via clean reconcile + fresh market tick.
    _ = try e.apply(.{ .reconcile_result = .{
        .ts_ms = 1000,
        .cash_usdt = d("100"),
        .btc_total = d("0"),
        .btc_available = d("0"),
        .hwm_from_db = d("100"),
        .clean = true,
    } });
    _ = try e.apply(.{ .market_tick = .{ .ts_ms = 1100, .bid = d("100000"), .mark = d("100000") } });
    try testing.expectEqual(sm.RiskMode.normal, e.snapshot().risk_mode);
    _ = try e.apply(.{ .risk_trigger = .exit_trigger });
    try testing.expectEqual(sm.RiskMode.flattening, e.snapshot().risk_mode);
}

test "drawdown breach forces flattening and HWM only rises reconciled" {
    var e = testEngine();
    _ = try e.apply(.{ .reconcile_result = .{
        .ts_ms = 1000,
        .cash_usdt = d("0"),
        .btc_total = d("0.001"),
        .btc_available = d("0.001"),
        .hwm_from_db = d("0"),
        .clean = true,
    } });
    _ = try e.apply(.{ .market_tick = .{ .ts_ms = 1100, .bid = d("120000"), .mark = d("120000") } });
    const hwm_at_peak = e.snapshot().high_watermark;
    try testing.expect(hwm_at_peak.gt(d("119"))); // ~119.82 after exit costs

    // price collapses 15% → drawdown > 10% → flattening
    const r = try e.apply(.{ .market_tick = .{ .ts_ms = 1200, .bid = d("102000"), .mark = d("102000") } });
    try testing.expectEqual(sm.RiskMode.flattening, e.snapshot().risk_mode);
    try testing.expect(r.boundary_hit);
    try testing.expect(e.snapshot().high_watermark.eql(hwm_at_peak)); // HWM did not fall
}

test "capital-flow reconcile preserves drawdown percentage" {
    var e = testEngine();
    _ = try e.apply(.{ .market_tick = .{ .ts_ms = 1000, .bid = d("100000"), .mark = d("100000") } });
    _ = try e.apply(.{ .reconcile_result = .{
        .ts_ms = 1100,
        .cash_usdt = d("100"),
        .btc_total = Decimal.zero,
        .btc_available = Decimal.zero,
        .hwm_from_db = Decimal.zero,
        .clean = true,
    } });
    _ = try e.apply(.{ .reconcile_result = .{
        .ts_ms = 1200,
        .cash_usdt = d("95"),
        .btc_total = Decimal.zero,
        .btc_available = Decimal.zero,
        .hwm_from_db = d("100"),
        .clean = true,
    } });
    const before_dd = e.snapshot().drawdown;

    _ = try e.apply(.{ .reconcile_result = .{
        .ts_ms = 1300,
        .cash_usdt = d("195"),
        .btc_total = Decimal.zero,
        .btc_available = Decimal.zero,
        .hwm_from_db = d("100"),
        .clean = true,
        .flow_equity_before = d("95"),
        .flow_equity_after = d("195"),
    } });

    const diff = try e.snapshot().drawdown.sub(before_dd);
    try testing.expect(diff.abs().lte(d("0.00000001")));
    try testing.expect(e.snapshot().high_watermark.gt(d("205")));
}

test "full withdrawal resets HWM instead of creating a false drawdown" {
    var e = testEngine();
    _ = try e.apply(.{ .market_tick = .{ .ts_ms = 1000, .bid = d("100000"), .mark = d("100000") } });
    _ = try e.apply(.{ .reconcile_result = .{
        .ts_ms = 1100,
        .cash_usdt = d("100"),
        .btc_total = Decimal.zero,
        .btc_available = Decimal.zero,
        .hwm_from_db = d("100"),
        .clean = true,
    } });
    _ = try e.apply(.{ .reconcile_result = .{
        .ts_ms = 1200,
        .cash_usdt = Decimal.zero,
        .btc_total = Decimal.zero,
        .btc_available = Decimal.zero,
        .hwm_from_db = d("100"),
        .clean = true,
        .flow_equity_before = d("100"),
        .flow_equity_after = Decimal.zero,
    } });

    try testing.expect(e.snapshot().high_watermark.eql(Decimal.zero));
    try testing.expect(e.snapshot().drawdown.eql(Decimal.zero));
    try testing.expect(e.snapshot().risk_mode != .flattening);
}

test "order ambiguity blocks normal mode" {
    var e = testEngine();
    _ = try e.apply(.{ .market_tick = .{ .ts_ms = 1000, .bid = d("100000"), .mark = d("100000") } });
    _ = try e.apply(.{ .reconcile_result = .{
        .ts_ms = 1000,
        .cash_usdt = d("100"),
        .btc_total = d("0"),
        .btc_available = d("0"),
        .hwm_from_db = d("100"),
        .clean = true,
    } });
    try testing.expectEqual(sm.RiskMode.normal, e.snapshot().risk_mode);
    _ = try e.apply(.{ .order_ambiguity = .{ .present = true } });
    try testing.expectEqual(sm.RiskMode.exit_only, e.snapshot().risk_mode);
    _ = try e.apply(.{ .order_ambiguity = .{ .present = false } });
    try testing.expectEqual(sm.RiskMode.normal, e.snapshot().risk_mode);
}

test "replay determinism: same messages, same final state" {
    const msgs = [_]Message{
        .{ .market_tick = .{ .ts_ms = 1000, .bid = d("100000"), .mark = d("100050") } },
        .{ .reconcile_result = .{ .ts_ms = 1100, .cash_usdt = d("100"), .btc_total = d("0"), .btc_available = d("0"), .hwm_from_db = d("100"), .clean = true } },
        .{ .market_tick = .{ .ts_ms = 1200, .bid = d("101000"), .mark = d("101020") } },
        .{ .account_update = .{ .ts_ms = 1300, .cash_usdt = d("50"), .btc_total = d("0.0005"), .btc_available = d("0.0005") } },
        .{ .market_tick = .{ .ts_ms = 1400, .bid = d("99000"), .mark = d("99010") } },
        .{ .clock_tick = .{ .ts_ms = 5000 } },
    };
    var e1 = testEngine();
    var e2 = testEngine();
    for (msgs) |m| {
        _ = try e1.apply(m);
        _ = try e2.apply(m);
    }
    const s1 = e1.snapshot();
    const s2 = e2.snapshot();
    try testing.expectEqual(s1.version, s2.version);
    try testing.expect(s1.conservative_equity.eql(s2.conservative_equity));
    try testing.expect(s1.high_watermark.eql(s2.high_watermark));
    try testing.expect(s1.drawdown.eql(s2.drawdown));
    try testing.expectEqual(s1.risk_mode, s2.risk_mode);
}

test "engine records silent mode transitions with their cause" {
    var e = Engine.init(.{ .fee_rate = Decimal.zero, .slippage_rate = Decimal.zero }, Decimal.parse("0.10") catch unreachable);
    e.state.reconciled = true;
    e.state.disk_ok = true;
    e.state.journal_ok = true;
    const t0: i64 = 1_000_000;
    _ = try e.apply(.{ .account_update = .{ .ts_ms = t0, .cash_usdt = Decimal.parse("100") catch unreachable, .btc_total = Decimal.zero, .btc_available = Decimal.zero } });
    _ = try e.apply(.{ .market_tick = .{ .ts_ms = t0, .bid = Decimal.parse("100") catch unreachable, .mark = Decimal.parse("100") catch unreachable } });
    try std.testing.expectEqual(sm.RiskMode.normal, e.state.risk_mode);
    _ = e.takeModeTransition(); // discard boot-time transitions, if any

    // Account goes stale on a clock tick: mode flips to EXIT_ONLY silently.
    _ = try e.apply(.{ .clock_tick = .{ .ts_ms = t0 + 60_000 } });
    try std.testing.expectEqual(sm.RiskMode.exit_only, e.state.risk_mode);
    // Fresh account + market: back to NORMAL before anyone drained.
    _ = try e.apply(.{ .account_update = .{ .ts_ms = t0 + 61_000, .cash_usdt = Decimal.parse("100") catch unreachable, .btc_total = Decimal.zero, .btc_available = Decimal.zero } });
    _ = try e.apply(.{ .market_tick = .{ .ts_ms = t0 + 61_000, .bid = Decimal.parse("100") catch unreachable, .mark = Decimal.parse("100") catch unreachable } });
    try std.testing.expectEqual(sm.RiskMode.normal, e.state.risk_mode);

    const t = e.takeModeTransition() orelse return error.TestExpectedTransition;
    try std.testing.expectEqual(sm.RiskMode.normal, t.from);
    try std.testing.expectEqual(sm.RiskMode.normal, t.to);
    try std.testing.expectEqualStrings("clock_tick", t.cause);
    try std.testing.expectEqual(@as(u32, 1), t.bounces);
    try std.testing.expect(e.takeModeTransition() == null);
}

fn reconciledNormalEngine() !Engine {
    var e = testEngine();
    _ = try e.apply(.{ .market_tick = .{ .ts_ms = 1000, .bid = d("100000"), .mark = d("100000") } });
    _ = try e.apply(.{ .reconcile_result = .{
        .ts_ms = 1000,
        .cash_usdt = d("100"),
        .btc_total = d("0"),
        .btc_available = d("0"),
        .hwm_from_db = d("100"),
        .clean = true,
    } });
    try testing.expectEqual(sm.RiskMode.normal, e.snapshot().risk_mode);
    return e;
}

test "projection moves the book without refreshing account freshness or the HWM" {
    var e = try reconciledNormalEngine();
    const before = e.snapshot();
    // A projected buy that (wrongly or not) shows the book richer than reality.
    _ = try e.apply(.{ .account_projection = .{
        .ts_ms = 2000,
        .cash_usdt = d("0"),
        .btc_total = d("0.002"),
        .btc_available = d("0.002"),
    } });
    const after = e.snapshot();
    try testing.expect(after.btc_total.eql(d("0.002")));
    try testing.expectEqual(before.freshness.account_last_ms, after.freshness.account_last_ms);
    try testing.expect(after.high_watermark.eql(before.high_watermark));
    try testing.expect(after.account_projected);
    // Not authoritative: new risk must wait for a venue reconcile.
    try testing.expectEqual(sm.RiskMode.exit_only, after.risk_mode);
}

test "an authoritative balance clears the projection flag" {
    var e = try reconciledNormalEngine();
    _ = try e.apply(.{ .account_projection = .{ .ts_ms = 2000, .cash_usdt = d("50"), .btc_total = d("0.0005"), .btc_available = d("0.0005") } });
    try testing.expect(e.snapshot().account_projected);
    _ = try e.apply(.{ .reconcile_result = .{
        .ts_ms = 2100,
        .cash_usdt = d("50"),
        .btc_total = d("0.0005"),
        .btc_available = d("0.0005"),
        .hwm_from_db = d("100"),
        .clean = true,
    } });
    try testing.expect(!e.snapshot().account_projected);
    try testing.expectEqual(sm.RiskMode.normal, e.snapshot().risk_mode);
}

test "a projection can deepen drawdown into flattening but never lift the boundary" {
    var e = try reconciledNormalEngine();
    _ = try e.apply(.{ .account_projection = .{ .ts_ms = 2000, .cash_usdt = d("80"), .btc_total = d("0"), .btc_available = d("0") } });
    try testing.expectEqual(sm.RiskMode.flattening, e.snapshot().risk_mode);
    try testing.expect(e.snapshot().high_watermark.eql(d("100")));
}

test "ledger write failure degrades trading until a write succeeds again" {
    var e = try reconciledNormalEngine();
    _ = try e.apply(.{ .ledger_status = .{ .ok = false } });
    try testing.expectEqual(sm.RiskMode.exit_only, e.snapshot().risk_mode);
    try testing.expect(!e.snapshot().ledger_ok);
    _ = try e.apply(.{ .ledger_status = .{ .ok = true } });
    try testing.expectEqual(sm.RiskMode.normal, e.snapshot().risk_mode);
}

const Producer = struct {
    engine: *Engine,
    count: usize,

    fn run(self: *Producer) void {
        var i: usize = 0;
        while (i < self.count) : (i += 1) {
            // Alternating flags; the last submitted value must win.
            _ = self.engine.submit(.{ .order_ambiguity = .{ .present = i % 2 == 0 } }) catch {};
        }
    }
};

test "non-owner submissions are applied by the owner in order, never inline" {
    var e = try reconciledNormalEngine();
    e.claimOwner();
    var producer = Producer{ .engine = &e, .count = 101 }; // last value: present = true
    const t = try std.Thread.spawn(.{}, Producer.run, .{&producer});
    t.join();
    // The producer thread must not have touched the state.
    try testing.expect(!e.snapshot().unresolved_orders);
    try testing.expectEqual(@as(usize, 101), e.drainInbox());
    try testing.expect(e.snapshot().unresolved_orders);
    try testing.expectEqual(@as(u64, 101), e.applied_seq.load(.acquire));
}

test "owner submissions apply immediately" {
    var e = try reconciledNormalEngine();
    e.claimOwner();
    const ticket = try e.submit(.{ .order_ambiguity = .{ .present = true } });
    try testing.expectEqual(@as(u64, 0), ticket);
    try testing.expect(e.snapshot().unresolved_orders);
}

test "an inbox overflow fails closed instead of losing a message" {
    var e = try reconciledNormalEngine();
    e.claimOwner();
    var producer = Producer{ .engine = &e, .count = inbox_cap + 50 };
    const t = try std.Thread.spawn(.{}, Producer.run, .{&producer});
    t.join();
    _ = e.drainInbox();
    try testing.expect(e.snapshot().unresolved_orders);
}

const Reader = struct {
    engine: *Engine,
    stop: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    torn: bool = false,

    fn run(self: *Reader) void {
        while (!self.stop.load(.acquire)) {
            const s = self.engine.snapshot();
            // The writer always sets cash and btc to the same value.
            if (!s.cash_usdt.eql(s.btc_total)) self.torn = true;
        }
    }
};

test "snapshots are never torn while the owner applies messages" {
    var e = try reconciledNormalEngine();
    e.claimOwner();
    var reader = Reader{ .engine = &e };
    const t = try std.Thread.spawn(.{}, Reader.run, .{&reader});
    var i: i64 = 1;
    while (i < 4000) : (i += 1) {
        const v = Decimal.fromInt(i);
        _ = try e.apply(.{ .account_projection = .{ .ts_ms = 0, .cash_usdt = v, .btc_total = v, .btc_available = v } });
    }
    reader.stop.store(true, .release);
    t.join();
    try testing.expect(!reader.torn);
}

test "submitSync returns once the owner applied the message" {
    var e = try reconciledNormalEngine();
    e.claimOwner();
    const Drainer = struct {
        fn run(engine: *Engine, stop: *std.atomic.Value(bool)) void {
            while (!stop.load(.acquire)) {
                _ = engine.drainInbox();
                std.atomic.spinLoopHint();
            }
        }
    };
    var stop = std.atomic.Value(bool).init(false);
    // The drainer plays the owner: claim ownership from its own thread.
    const Owner = struct {
        fn run(engine: *Engine, stop_flag: *std.atomic.Value(bool)) void {
            engine.claimOwner();
            Drainer.run(engine, stop_flag);
        }
    };
    const t = try std.Thread.spawn(.{}, Owner.run, .{ &e, &stop });
    // Wait until the spawned thread owns the engine.
    while (e.isOwner()) std.atomic.spinLoopHint();
    e.submitSync(.{ .order_ambiguity = .{ .present = true } }, testing.io);
    try testing.expect(e.snapshot().unresolved_orders);
    stop.store(true, .release);
    t.join();
}

test "an external capital flow advances the flow epoch" {
    var e = try reconciledNormalEngine();
    try testing.expectEqual(@as(u32, 0), e.snapshot().flow_epoch);
    _ = try e.apply(.{ .reconcile_result = .{
        .ts_ms = 1300,
        .cash_usdt = d("200"),
        .btc_total = Decimal.zero,
        .btc_available = Decimal.zero,
        .hwm_from_db = d("100"),
        .clean = true,
        .flow_equity_before = d("100"),
        .flow_equity_after = d("200"),
    } });
    try testing.expectEqual(@as(u32, 1), e.snapshot().flow_epoch);
}

const NonOwnerApply = struct {
    engine: *Engine,

    fn run(self: *NonOwnerApply) void {
        _ = self.engine.apply(.{ .order_ambiguity = .{ .present = true } }) catch {};
    }
};

test "apply from a non-owner thread is queued for the owner, not applied in place" {
    var e = try reconciledNormalEngine();
    e.claimOwner();
    var w = NonOwnerApply{ .engine = &e };
    const t = try std.Thread.spawn(.{}, NonOwnerApply.run, .{&w});
    t.join();
    try testing.expect(!e.snapshot().unresolved_orders);
    try testing.expectEqual(@as(usize, 1), e.drainInbox());
    try testing.expect(e.snapshot().unresolved_orders);
}

test "foreign pending orders degrade like unresolved ones and clear independently" {
    var e = try reconciledNormalEngine();
    _ = try e.apply(.{ .foreign_pending = .{ .present = true } });
    try testing.expectEqual(sm.RiskMode.exit_only, e.snapshot().risk_mode);
    try testing.expect(e.snapshot().foreign_pending);
    try testing.expect(!e.snapshot().unresolved_orders);
    _ = try e.apply(.{ .foreign_pending = .{ .present = false } });
    try testing.expectEqual(sm.RiskMode.normal, e.snapshot().risk_mode);
}
