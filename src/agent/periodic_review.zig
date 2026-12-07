//! Periodic review (定期复盘): fixed-cadence self review over a *window* of
//! trading history, not a single episode.
//!
//! Two cycles run side by side:
//!   short — every `short_interval_ms` (default 8h): what happened this shift,
//!           did the decisions match their stated theses, any drift.
//!   long  — every `long_interval_ms` (default 7d): does the strategy still
//!           hold across shifts; consolidates the short reviews it contains.
//!
//! Everything here is pure: cycle scheduling (a function of timestamps), the
//! deterministic facts blob handed to the model, and strict validation of the
//! model's answer. No clock reads, no I/O, no storage. The core loop collects
//! `Facts` from SQLite, calls the LLM, and applies the parsed `memory_ops`
//! through the same fail-closed path as per-episode reflection: a malformed
//! document mutates nothing.

const std = @import("std");
const dec = @import("../core/decimal.zig");
const mem_store = @import("../memory/store.zig");
const reflection = @import("reflection.zig");

const Decimal = dec.Decimal;

pub const MAX_LIST_ITEMS = 8;
pub const MAX_STRING_LEN = 400;
pub const MAX_SUMMARY_LEN = 900;
pub const MAX_OPS = 8;

/// Minimum spacing between any two periodic reviews, so a long cycle falling
/// due in the same tick as a short one cannot chain two LLM calls back to back
/// and stall the loop (fast risk reaction beats punctual bookkeeping).
pub const MIN_GAP_MS: i64 = 120_000;

pub const Cycle = enum {
    short,
    long,

    pub fn text(self: Cycle) []const u8 {
        return switch (self) {
            .short => "short",
            .long => "long",
        };
    }

    pub fn fromString(s: []const u8) ?Cycle {
        if (std.mem.eql(u8, s, "short")) return .short;
        if (std.mem.eql(u8, s, "long")) return .long;
        return null;
    }
};

/// Deterministic cadence for both cycles. `last_*_ms == 0` means "never ran";
/// the core loop seeds it from the newest stored report at boot (or from the
/// boot timestamp on a fresh DB, so a restart cannot fire an empty review).
pub const Schedule = struct {
    /// 0 disables the cycle entirely.
    short_interval_ms: i64 = 0,
    long_interval_ms: i64 = 0,
    last_short_ms: i64 = 0,
    last_long_ms: i64 = 0,
    /// Newest run of *either* cycle; guards MIN_GAP_MS.
    last_any_ms: i64 = 0,

    pub fn initAt(now_ms: i64, short_interval_ms: i64, long_interval_ms: i64) Schedule {
        return .{
            .short_interval_ms = short_interval_ms,
            .long_interval_ms = long_interval_ms,
            .last_short_ms = now_ms,
            .last_long_ms = now_ms,
            .last_any_ms = now_ms,
        };
    }

    fn elapsed(last_ms: i64, interval_ms: i64, now_ms: i64) bool {
        if (interval_ms <= 0) return false;
        if (last_ms <= 0) return true;
        return now_ms - last_ms >= interval_ms;
    }

    /// Which cycle (if any) is due now. Long wins when both are due: it is the
    /// rarer, higher-signal pass, and the short one refires on the next tick.
    pub fn due(self: Schedule, now_ms: i64) ?Cycle {
        if (self.last_any_ms > 0 and now_ms - self.last_any_ms < MIN_GAP_MS) return null;
        if (elapsed(self.last_long_ms, self.long_interval_ms, now_ms)) return .long;
        if (elapsed(self.last_short_ms, self.short_interval_ms, now_ms)) return .short;
        return null;
    }

    /// Mark a cycle as run at `now_ms` (call even when the run degraded, so a
    /// broken LLM cannot spin the loop on retries).
    pub fn commit(self: *Schedule, cycle: Cycle, now_ms: i64) void {
        switch (cycle) {
            .short => self.last_short_ms = now_ms,
            .long => self.last_long_ms = now_ms,
        }
        self.last_any_ms = now_ms;
    }

    /// Window start for a cycle: one full interval back from `now_ms`.
    pub fn windowStartMs(self: Schedule, cycle: Cycle, now_ms: i64) i64 {
        const span = switch (cycle) {
            .short => self.short_interval_ms,
            .long => self.long_interval_ms,
        };
        return now_ms - @max(span, 0);
    }

    /// Absolute due time for `cycle`; 0 when the cycle is disabled or has no
    /// scheduling anchor yet. Store this value for display and derive a fresh
    /// countdown at serialization time.
    pub fn nextAt(self: Schedule, cycle: Cycle) i64 {
        const interval = switch (cycle) {
            .short => self.short_interval_ms,
            .long => self.long_interval_ms,
        };
        if (interval <= 0) return 0;
        const last = switch (cycle) {
            .short => self.last_short_ms,
            .long => self.last_long_ms,
        };
        if (last <= 0) return 0;
        return last + interval;
    }

    /// ms until the next run of `cycle`; 0 when due or disabled-safe.
    pub fn msUntil(self: Schedule, cycle: Cycle, now_ms: i64) i64 {
        const due_ms = self.nextAt(cycle);
        if (due_ms <= 0) return 0;
        return @max(@as(i64, 0), due_ms - now_ms);
    }
};

/// Deterministic window facts. Collected from SQLite by the core loop; the
/// model never queries anything itself during a periodic review.
pub const Facts = struct {
    cycle: Cycle,
    window_from: []const u8 = "",
    window_to: []const u8 = "",
    window_hours: i64 = 0,
    strategy_cycle_id: i64 = 1,
    evidence_cohort_start_ms: i64 = 0,
    window_clipped: bool = false,
    mode: []const u8 = "shadow",
    instrument: []const u8 = "",

    // --- decisions ---
    proposals: i64 = 0,
    holds: i64 = 0,
    rebalances: i64 = 0,
    runs_invalid: i64 = 0,
    runs_error: i64 = 0,
    // --- risk admission ---
    admitted: i64 = 0,
    reduced: i64 = 0,
    rejected: i64 = 0,
    // --- execution ---
    executed: i64 = 0,
    fills: i64 = 0,
    // --- portfolio ---
    equity_start: Decimal = Decimal.zero,
    equity_end: Decimal = Decimal.zero,
    window_return: Decimal = Decimal.zero,
    capital_flow_count: i64 = 0,
    net_capital_flow: Decimal = Decimal.zero,
    max_drawdown: Decimal = Decimal.zero,
    hwm: Decimal = Decimal.zero,
    btc_weight: Decimal = Decimal.zero,
    cash_usdt: Decimal = Decimal.zero,
    cash_weight: Decimal = Decimal.zero,
    min_size: Decimal = Decimal.zero,
    min_notional: Decimal = Decimal.zero,
    cash_covers_min_buy: bool = false,
    risk_mode: []const u8 = "NORMAL",
    // --- benchmark (shadow buy-and-hold) ---
    has_benchmark: bool = false,
    bh_return: Decimal = Decimal.zero,
    alpha_return: Decimal = Decimal.zero,
    // --- health ---
    audit_alerts: i64 = 0,
    audit_warns: i64 = 0,
    faults: i64 = 0,
    memories_active: i64 = 0,
    /// Short reviews already stored inside this window (long cycle input).
    prior_short_reviews: i64 = 0,

    /// Compact JSON for the prompt and for the persisted report row.
    pub fn writeJson(self: Facts, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try w.print(
            "{{\"cycle\":\"{s}\",\"window\":{{\"from\":\"{s}\",\"to\":\"{s}\",\"hours\":{d}}}," ++
                "\"mode\":\"{s}\",\"instrument\":\"{s}\"," ++
                "\"decisions\":{{\"proposals\":{d},\"hold\":{d},\"rebalance\":{d},\"invalid\":{d},\"error\":{d}}}," ++
                "\"admission\":{{\"approved\":{d},\"reduced\":{d},\"rejected\":{d}}}," ++
                "\"execution\":{{\"executed\":{d},\"fills\":{d}}}," ++
                "\"portfolio\":{{\"equity_start\":\"{f}\",\"equity_end\":\"{f}\",\"return\":\"{f}\"," ++
                "\"return_method\":\"modified_dietz\",\"capital_flow_count\":{d},\"net_capital_flow\":\"{f}\"," ++
                "\"max_drawdown\":\"{f}\",\"hwm\":\"{f}\",\"btc_weight\":\"{f}\"," ++
                "\"cash_usdt\":\"{f}\",\"cash_weight\":\"{f}\",\"min_size\":\"{f}\",\"min_notional\":\"{f}\"," ++
                "\"cash_covers_min_buy\":{},\"risk_mode\":\"{s}\"}},",
            .{
                self.cycle.text(),        self.window_from,  self.window_to,     self.window_hours,
                self.mode,                self.instrument,   self.proposals,     self.holds,
                self.rebalances,          self.runs_invalid, self.runs_error,    self.admitted,
                self.reduced,             self.rejected,     self.executed,      self.fills,
                self.equity_start,        self.equity_end,   self.window_return, self.capital_flow_count,
                self.net_capital_flow,    self.max_drawdown, self.hwm,           self.btc_weight,
                self.cash_usdt,           self.cash_weight,  self.min_size,      self.min_notional,
                self.cash_covers_min_buy, self.risk_mode,
            },
        );
        try w.print("\"strategy_cycle_id\":{d},\"evidence_cohort_start_ms\":{d},\"window_clipped\":{},", .{ self.strategy_cycle_id, self.evidence_cohort_start_ms, self.window_clipped });
        if (self.has_benchmark) {
            try w.print(
                "\"benchmark\":{{\"buy_and_hold_return\":\"{f}\",\"alpha\":\"{f}\"}},",
                .{ self.bh_return, self.alpha_return },
            );
        } else {
            try w.writeAll("\"benchmark\":null,");
        }
        try w.print(
            "\"health\":{{\"audit_alerts\":{d},\"audit_warns\":{d},\"faults\":{d}}}," ++
                "\"memories_active\":{d},\"prior_short_reviews\":{d}}}",
            .{ self.audit_alerts, self.audit_warns, self.faults, self.memories_active, self.prior_short_reviews },
        );
    }
};

pub const ParseError = reflection.ValidationError || error{
    CycleMismatch,
    SummaryEmpty,
};

/// A validated periodic review document. Arena-owned like `Reflection`.
pub const Document = struct {
    cycle: Cycle,
    summary: []const u8,
    findings: [][]const u8,
    lessons: [][]const u8,
    risks: [][]const u8,
    memory_ops: []mem_store.Op,

    arena: std.heap.ArenaAllocator,

    pub fn deinit(self: *Document) void {
        self.arena.deinit();
    }
};

/// Parse and validate a raw model review. Fail-closed: anything malformed
/// voids the whole document, so no memory mutation can ride in on a bad doc.
pub fn parse(gpa: std.mem.Allocator, raw: []const u8, expect: Cycle) ParseError!Document {
    var arena = std.heap.ArenaAllocator.init(gpa);
    errdefer arena.deinit();
    const a = arena.allocator();

    var parsed = std.json.parseFromSlice(std.json.Value, a, raw, .{
        .max_value_len = 64 * 1024,
    }) catch return error.MalformedJson;
    defer parsed.deinit();
    if (parsed.value != .object) return error.MalformedJson;
    const obj = parsed.value.object;

    const cycle_v = obj.get("cycle") orelse return error.MissingField;
    if (cycle_v != .string) return error.WrongType;
    const cycle = Cycle.fromString(cycle_v.string) orelse return error.CycleMismatch;
    if (cycle != expect) return error.CycleMismatch;

    const summary_v = obj.get("summary") orelse return error.MissingField;
    if (summary_v != .string) return error.WrongType;
    const summary_trim = std.mem.trim(u8, summary_v.string, " \t\r\n");
    if (summary_trim.len == 0) return error.SummaryEmpty;
    // Over-long prose is clipped to the cap instead of voiding the document.
    const summary = utf8Prefix(summary_trim, MAX_SUMMARY_LEN);
    if (summary.len == 0) return error.StringTooLong;

    const findings = try stringList(a, obj, "findings");
    const lessons = try stringList(a, obj, "lessons");
    const risks = try stringListOptional(a, obj, "risks");

    const ops_v = obj.get("memory_ops") orelse return error.MissingField;
    if (ops_v != .array) return error.WrongType;
    if (ops_v.array.items.len > MAX_OPS) return error.TooManyOps;
    var ops = a.alloc(mem_store.Op, ops_v.array.items.len) catch return error.OutOfMemory;
    for (ops_v.array.items, 0..) |item, i| {
        ops[i] = try reflection.parseOp(a, item);
    }

    return .{
        .cycle = cycle,
        .summary = a.dupe(u8, summary) catch return error.OutOfMemory,
        .findings = findings,
        .lessons = lessons,
        .risks = risks,
        .memory_ops = ops,
        .arena = arena,
    };
}

fn stringList(a: std.mem.Allocator, obj: std.json.ObjectMap, key: []const u8) ParseError![][]const u8 {
    const v = obj.get(key) orelse return error.MissingField;
    return listFromValue(a, v);
}

fn stringListOptional(a: std.mem.Allocator, obj: std.json.ObjectMap, key: []const u8) ParseError![][]const u8 {
    const v = obj.get(key) orelse return a.alloc([]const u8, 0) catch return error.OutOfMemory;
    if (v == .null) return a.alloc([]const u8, 0) catch return error.OutOfMemory;
    return listFromValue(a, v);
}

fn listFromValue(a: std.mem.Allocator, v: std.json.Value) ParseError![][]const u8 {
    if (v != .array) return error.WrongType;
    // Keep the cap. Extra items are dropped so a verbose model does not
    // degrade the whole review; each kept item is still type-checked.
    const n = @min(v.array.items.len, MAX_LIST_ITEMS);
    var out = a.alloc([]const u8, n) catch return error.OutOfMemory;
    for (v.array.items[0..n], 0..) |item, i| {
        if (item != .string) return error.WrongType;
        const clipped = utf8Prefix(item.string, MAX_STRING_LEN);
        if (clipped.len == 0) return error.StringTooLong;
        out[i] = a.dupe(u8, clipped) catch return error.OutOfMemory;
    }
    return out;
}

fn utf8Prefix(s: []const u8, max_len: usize) []const u8 {
    if (s.len <= max_len) return s;
    var end = max_len;
    while (end > 0 and (s[end] & 0xc0) == 0x80) end -= 1;
    return s[0..end];
}

// ---------------------------------------------------------------------------

const testing = std.testing;

const hour_ms: i64 = 3_600_000;

test "schedule fires each cycle on its own cadence" {
    const t0: i64 = 1_000_000_000;
    var s = Schedule.initAt(t0, 8 * hour_ms, 7 * 24 * hour_ms);

    try testing.expect(s.due(t0) == null);
    try testing.expect(s.due(t0 + 7 * hour_ms) == null);

    // 8h in: short due, long not.
    try testing.expectEqual(Cycle.short, s.due(t0 + 8 * hour_ms).?);
    s.commit(.short, t0 + 8 * hour_ms);
    try testing.expect(s.due(t0 + 8 * hour_ms) == null);

    // Next short only after another 8h.
    try testing.expect(s.due(t0 + 15 * hour_ms) == null);
    try testing.expectEqual(Cycle.short, s.due(t0 + 16 * hour_ms).?);

    // A week in the long cycle wins the tie, short refires afterwards.
    const week = t0 + 7 * 24 * hour_ms;
    try testing.expectEqual(Cycle.long, s.due(week).?);
    s.commit(.long, week);
    try testing.expect(s.due(week) == null); // MIN_GAP_MS holds the short back
    try testing.expectEqual(Cycle.short, s.due(week + MIN_GAP_MS).?);
}

test "schedule: zero interval disables a cycle; unknown last fires immediately" {
    const t0: i64 = 5_000_000;
    var off = Schedule.initAt(t0, 0, 0);
    try testing.expect(off.due(t0 + 30 * 24 * hour_ms) == null);
    try testing.expectEqual(@as(i64, 0), off.msUntil(.short, -1));

    // Restored-from-DB style: long never ran (0) → due at once.
    var s: Schedule = .{ .short_interval_ms = 8 * hour_ms, .long_interval_ms = 7 * 24 * hour_ms };
    try testing.expectEqual(Cycle.long, s.due(t0).?);
    s.commit(.long, t0);
    try testing.expectEqual(Cycle.short, s.due(t0 + MIN_GAP_MS).?);

    // Windows span exactly one interval back.
    try testing.expectEqual(t0 - 8 * hour_ms, s.windowStartMs(.short, t0));
    try testing.expectEqual(t0 - 7 * 24 * hour_ms, s.windowStartMs(.long, t0));
    s.commit(.short, t0 + MIN_GAP_MS);
    try testing.expectEqual(t0 + MIN_GAP_MS + 8 * hour_ms, s.nextAt(.short));
    try testing.expectEqual(@as(i64, 7 * hour_ms), s.msUntil(.short, t0 + MIN_GAP_MS + hour_ms));
}

test "downtime longer than the interval fires once, not once per missed slot" {
    const t0: i64 = 100_000_000;
    var s = Schedule.initAt(t0, 8 * hour_ms, 0);
    const late = t0 + 3 * 24 * hour_ms; // daemon was down for 3 days
    try testing.expectEqual(Cycle.short, s.due(late).?);
    s.commit(.short, late);
    try testing.expect(s.due(late + 7 * hour_ms) == null);
}

test "facts render compact json with and without benchmark" {
    var buf: [3072]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    const f: Facts = .{
        .cycle = .short,
        .window_from = "2026-08-20T00:00:00.000Z",
        .window_to = "2026-08-20T08:00:00.000Z",
        .window_hours = 8,
        .instrument = "BTC-USDT",
        .proposals = 12,
        .holds = 10,
        .rebalances = 2,
        .admitted = 11,
        .reduced = 1,
        .executed = 2,
        .fills = 3,
        .equity_start = try Decimal.parse("100"),
        .equity_end = try Decimal.parse("101.5"),
        .window_return = try Decimal.parse("0.015"),
        .capital_flow_count = 1,
        .net_capital_flow = try Decimal.parse("50"),
        .max_drawdown = try Decimal.parse("0.004"),
        .btc_weight = try Decimal.parse("0.98"),
        .cash_usdt = try Decimal.parse("8.82"),
        .cash_weight = try Decimal.parse("0.02"),
        .min_notional = try Decimal.parse("10"),
        .cash_covers_min_buy = false,
        .has_benchmark = true,
        .bh_return = try Decimal.parse("0.02"),
        .alpha_return = try Decimal.parse("-0.005"),
        .memories_active = 14,
    };
    try f.writeJson(&w);
    const out = w.buffered();
    try testing.expect(std.mem.indexOf(u8, out, "\"cycle\":\"short\"") != null);
    try testing.expect(std.mem.indexOf(u8, out, "\"hours\":8") != null);
    try testing.expect(std.mem.indexOf(u8, out, "\"hold\":10") != null);
    try testing.expect(std.mem.indexOf(u8, out, "\"alpha\":\"-0.005\"") != null);
    try testing.expect(std.mem.indexOf(u8, out, "\"cash_usdt\":\"8.82\"") != null);
    try testing.expect(std.mem.indexOf(u8, out, "\"cash_covers_min_buy\":false") != null);
    try testing.expect(std.mem.indexOf(u8, out, "\"capital_flow_count\":1") != null);
    try testing.expect(std.mem.indexOf(u8, out, "\"net_capital_flow\":\"50\"") != null);
    // Must be valid JSON.
    var parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, out, .{});
    parsed.deinit();

    var buf2: [3072]u8 = undefined;
    var w2: std.Io.Writer = .fixed(&buf2);
    var f2 = f;
    f2.has_benchmark = false;
    f2.cycle = .long;
    try f2.writeJson(&w2);
    try testing.expect(std.mem.indexOf(u8, w2.buffered(), "\"benchmark\":null") != null);
    var parsed2 = try std.json.parseFromSlice(std.json.Value, testing.allocator, w2.buffered(), .{});
    parsed2.deinit();
}

const good_doc =
    \\{
    \\  "cycle": "short",
    \\  "summary": "本轮 12 次决策中 10 次 HOLD，净值 +1.5%，但同期买入持有 +2%，超额为负。",
    \\  "findings": ["HOLD 连续 10 次期间价格单边上行", "两次调仓都在冲高后执行"],
    \\  "lessons": ["单边上行时的 HOLD 需要按机会成本计负分"],
    \\  "risks": ["样本仅 8 小时，结论置信度低"],
    \\  "memory_ops": [
    \\    { "op": "UPDATE", "memory_id": "H17", "confidence_delta": -0.05, "evidence_increment": 1 },
    \\    { "op": "CREATE", "memory_id": "PR_short_1", "kind": "reflection", "status": "active",
    \\      "confidence": 0.3, "content": {"tags": ["periodic_review", "BTC-USDT"]} }
    \\  ]
    \\}
;

test "parses a well-formed periodic review document" {
    var d = try parse(testing.allocator, good_doc, .short);
    defer d.deinit();

    try testing.expectEqual(Cycle.short, d.cycle);
    try testing.expect(std.mem.indexOf(u8, d.summary, "超额为负") != null);
    try testing.expectEqual(@as(usize, 2), d.findings.len);
    try testing.expectEqual(@as(usize, 1), d.lessons.len);
    try testing.expectEqual(@as(usize, 1), d.risks.len);
    try testing.expectEqual(@as(usize, 2), d.memory_ops.len);
    try testing.expectEqualStrings("H17", d.memory_ops[0].update.memory_id);
    try testing.expectEqual(mem_store.Kind.reflection, d.memory_ops[1].create.kind);
}

test "risks is optional; missing/null yields an empty list" {
    const raw =
        \\{"cycle":"long","summary":"周度无显著变化。","findings":[],"lessons":[],"memory_ops":[]}
    ;
    var d = try parse(testing.allocator, raw, .long);
    defer d.deinit();
    try testing.expectEqual(@as(usize, 0), d.risks.len);
    try testing.expectEqual(@as(usize, 0), d.memory_ops.len);
}

test "malformed periodic reviews are rejected fail-closed" {
    const cases = [_]struct { raw: []const u8, expect: Cycle, err: anyerror }{
        .{ .raw = "not json", .expect = .short, .err = error.MalformedJson },
        .{ .raw = "[]", .expect = .short, .err = error.MalformedJson },
        // cycle must match the one we asked for (no silent relabeling)
        .{ .raw = good_doc, .expect = .long, .err = error.CycleMismatch },
        .{
            .raw = "{\"cycle\":\"yearly\",\"summary\":\"x\",\"findings\":[],\"lessons\":[],\"memory_ops\":[]}",
            .expect = .short,
            .err = error.CycleMismatch,
        },
        .{
            .raw = "{\"cycle\":\"short\",\"summary\":\"   \",\"findings\":[],\"lessons\":[],\"memory_ops\":[]}",
            .expect = .short,
            .err = error.SummaryEmpty,
        },
        .{
            .raw = "{\"cycle\":\"short\",\"findings\":[],\"lessons\":[],\"memory_ops\":[]}",
            .expect = .short,
            .err = error.MissingField,
        },
        .{
            .raw =
            \\{"cycle":"short","summary":"s","findings":[],"lessons":[],
            \\ "memory_ops":[{"op":"DROP","memory_id":"H1"}]}
            ,
            .expect = .short,
            .err = error.UnknownOp,
        },
        .{
            .raw =
            \\{"cycle":"short","summary":"s","findings":[],"lessons":[],
            \\ "memory_ops":[{"op":"UPDATE","memory_id":"bad id!"}]}
            ,
            .expect = .short,
            .err = error.MemoryIdInvalid,
        },
        .{
            .raw = "{\"cycle\":\"short\",\"summary\":\"s\",\"findings\":[1],\"lessons\":[],\"memory_ops\":[]}",
            .expect = .short,
            .err = error.WrongType,
        },
    };
    for (cases) |case| {
        try testing.expectError(case.err, parse(testing.allocator, case.raw, case.expect));
    }
}

test "oversized narrative lists and strings are truncated, not rejected" {
    var long_item: [MAX_STRING_LEN + 8]u8 = undefined;
    @memset(&long_item, 'a');
    var buf: [4096]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try w.writeAll("{\"cycle\":\"short\",\"summary\":\"s\",\"findings\":[");
    for (0..MAX_LIST_ITEMS + 3) |i| {
        if (i > 0) try w.writeByte(',');
        if (i == 0) {
            try w.print("\"{s}\"", .{long_item});
        } else {
            try w.print("\"f{d}\"", .{i});
        }
    }
    // The item past the cap is not a string. Truncation must ignore it.
    try w.writeAll(",1],\"lessons\":[\"only\"],\"risks\":[\"r\"],\"memory_ops\":[]}");
    var d = try parse(testing.allocator, w.buffered(), .short);
    defer d.deinit();
    try testing.expectEqual(MAX_LIST_ITEMS, d.findings.len);
    try testing.expectEqual(MAX_STRING_LEN, d.findings[0].len);
    try testing.expectEqualStrings("f1", d.findings[1]);
    try testing.expectEqual(@as(usize, 1), d.lessons.len);
    try testing.expectEqual(@as(usize, 0), d.memory_ops.len);

    var summary: [MAX_SUMMARY_LEN + 4]u8 = undefined;
    @memset(&summary, 'b');
    var sbuf: [MAX_SUMMARY_LEN + 128]u8 = undefined;
    const raw = std.fmt.bufPrint(&sbuf, "{{\"cycle\":\"long\",\"summary\":\"{s}\",\"findings\":[],\"lessons\":[],\"memory_ops\":[]}}", .{summary}) catch unreachable;
    var doc = try parse(testing.allocator, raw, .long);
    defer doc.deinit();
    try testing.expectEqual(MAX_SUMMARY_LEN, doc.summary.len);
}

test "too many memory ops are rejected" {
    var buf: [4096]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try w.writeAll("{\"cycle\":\"short\",\"summary\":\"s\",\"findings\":[],\"lessons\":[],\"memory_ops\":[");
    for (0..MAX_OPS + 1) |i| {
        if (i > 0) try w.writeByte(',');
        try w.print("{{\"op\":\"INVALIDATE\",\"memory_id\":\"H{d}\"}}", .{i});
    }
    try w.writeAll("]}");
    try testing.expectError(error.TooManyOps, parse(testing.allocator, w.buffered(), .short));
}
