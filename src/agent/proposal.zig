//! Decision Proposal schema and strict validation (§4.3, FR-04).
//!
//! The agent's only pathway to the market is this structured document.
//! Anything malformed — bad JSON, missing fields, out-of-range values,
//! unknown action, wrong types — voids the proposal (fail-closed HOLD).

const std = @import("std");
const dec = @import("../core/decimal.zig");
const Decimal = dec.Decimal;

pub const Action = enum {
    hold,
    rebalance,

    fn fromString(s: []const u8) ?Action {
        if (std.mem.eql(u8, s, "HOLD")) return .hold;
        if (std.mem.eql(u8, s, "REBALANCE")) return .rebalance;
        return null;
    }
};

pub const OrderPolicyType = enum {
    limit_or_market,
    limit_only,
    market_only,

    fn fromString(s: []const u8) ?OrderPolicyType {
        if (std.mem.eql(u8, s, "LIMIT_OR_MARKET")) return .limit_or_market;
        if (std.mem.eql(u8, s, "LIMIT_ONLY")) return .limit_only;
        if (std.mem.eql(u8, s, "MARKET_ONLY")) return .market_only;
        return null;
    }
};

pub const MAX_LIST_ITEMS = 16;
pub const MAX_STRING_LEN = 512;
pub const MAX_OPERATOR_HINT_EVALS = 3;
pub const MAX_HINT_EVAL_ID_LEN = 80;
pub const MAX_HINT_EVAL_REASON_LEN = 200;

pub const HintAdoption = enum {
    adopted,
    partial,
    rejected,

    pub fn fromString(s: []const u8) ?HintAdoption {
        if (std.mem.eql(u8, s, "adopted")) return .adopted;
        if (std.mem.eql(u8, s, "partial")) return .partial;
        if (std.mem.eql(u8, s, "rejected")) return .rejected;
        return null;
    }

    pub fn text(self: HintAdoption) []const u8 {
        return @tagName(self);
    }
};

pub const OperatorHintEval = struct {
    id: []const u8,
    adopted: HintAdoption,
    reason: []const u8,
};

pub const Proposal = struct {
    decision_id: []const u8,
    snapshot_version: u64,
    action: Action,
    /// Target BTC portfolio weight in [0,1]; 0 for HOLD.
    target_btc_weight: Decimal,
    order_policy: OrderPolicy = .{},
    /// Confidence in [0,1].
    confidence: Decimal,
    thesis: [][]const u8,
    invalid_if: [][]const u8,
    /// ISO-8601 duration for scheduled review, e.g. "PT4H" (kept as text).
    review_after: ?[]const u8,
    /// Required on HOLD when `reduce_eval_required` is true: why keep BTC?
    reduce_eval: ?ReduceEval = null,
    /// Required on HOLD when `add_eval_required` is true: why keep cash?
    /// Both evaluations can be required on the same HOLD.
    add_eval: ?AddEval = null,
    /// Optional audit report of how the agent weighed active operator hints.
    /// Malformed entries are dropped and never affect proposal validity or sizing.
    operator_hint_eval: []OperatorHintEval = &.{},

    arena: std.heap.ArenaAllocator,

    pub fn deinit(self: *Proposal) void {
        self.arena.deinit();
    }
};

pub const OrderPolicy = struct {
    type: OrderPolicyType = .limit_or_market,
    /// Urgency in [0,1]; drives limit price aggressiveness.
    urgency: Decimal = Decimal.zero,
    max_wait_ms: u32 = 120_000,
};

pub const ReduceVerdict = enum { keep, cut };

/// Explicit REDUCE check. HOLD + `cut` is a schema conflict (must REBALANCE).
pub const ReduceEval = struct {
    verdict: ReduceVerdict,
    reason: []const u8,
};

pub const AddVerdict = enum { stay, add };

/// Explicit ADD check, mirror of `ReduceEval`. HOLD + `add` is a schema
/// conflict (must REBALANCE to a higher weight).
pub const AddEval = struct {
    verdict: AddVerdict,
    reason: []const u8,
};

pub const ValidationError = error{
    MalformedJson,
    MissingField,
    WrongType,
    UnknownAction,
    UnknownOrderPolicy,
    WeightOutOfRange,
    ConfidenceOutOfRange,
    UrgencyOutOfRange,
    DecisionIdInvalid,
    ListTooLong,
    StringTooLong,
    RebalanceRequiresTarget,
    ReduceEvalInvalid,
    ReduceEvalRequired,
    ReduceEvalConflict,
    AddEvalInvalid,
    AddEvalRequired,
    AddEvalConflict,
    OutOfMemory,
};

/// Parse and validate a raw model response into a Proposal.
/// Caller owns the returned Proposal and must call deinit().
pub fn parse(gpa: std.mem.Allocator, raw: []const u8) ValidationError!Proposal {
    var arena = std.heap.ArenaAllocator.init(gpa);
    errdefer arena.deinit();
    const a = arena.allocator();

    var parsed = std.json.parseFromSlice(std.json.Value, a, raw, .{
        .max_value_len = 64 * 1024,
    }) catch return error.MalformedJson;
    defer parsed.deinit();
    if (parsed.value != .object) return error.MalformedJson;
    const obj = parsed.value.object;

    const raw_id = try getString(obj, "decision_id");
    if (raw_id.len < 4 or !std.mem.startsWith(u8, raw_id, "dec_"))
        return error.DecisionIdInvalid;
    // Normalize instead of rejecting recoverable defects: clamp to 64 chars
    // and map anything outside [A-Za-z0-9_-] to '_' so ids stay stable in
    // logs, order fingerprints, and JSON payloads.
    const clamped = raw_id[0..@min(raw_id.len, 64)];
    const id_buf = try a.alloc(u8, clamped.len);
    for (clamped, 0..) |ch, i|
        id_buf[i] = if (std.ascii.isAlphanumeric(ch) or ch == '_' or ch == '-') ch else '_';
    const decision_id: []const u8 = id_buf;

    const snapshot_version = try getU64(obj, "snapshot_version");

    const action_str = try getString(obj, "action");
    const action = Action.fromString(action_str) orelse return error.UnknownAction;

    var target_weight = Decimal.zero;
    if (action == .rebalance) {
        const target_v = obj.get("target") orelse return error.RebalanceRequiresTarget;
        if (target_v != .object) return error.WrongType;
        const ttype = try getString(target_v.object, "type");
        if (!std.mem.eql(u8, ttype, "portfolio_weight")) return error.RebalanceRequiresTarget;
        target_weight = try getUnitDecimal(target_v.object, "btc", error.WeightOutOfRange);
    }

    const confidence = try getUnitDecimal(obj, "confidence", error.ConfidenceOutOfRange);

    var policy = OrderPolicy{};
    if (obj.get("order_policy")) |pv| {
        if (pv != .object) return error.WrongType;
        const pobj = pv.object;
        const ptype_str = try getString(pobj, "type");
        policy.type = OrderPolicyType.fromString(ptype_str) orelse return error.UnknownOrderPolicy;
        policy.urgency = try getUnitDecimal(pobj, "urgency", error.UrgencyOutOfRange);
        if (pobj.get("max_wait_ms")) |mw| {
            if (mw != .integer or mw.integer < 0 or mw.integer > 3_600_000) return error.WrongType;
            policy.max_wait_ms = @intCast(mw.integer);
        }
    } else if (action == .rebalance) {
        return error.MissingField; // rebalance must state an execution policy
    }

    const thesis = try getStringList(a, obj, "thesis");
    const invalid_if = try getStringList(a, obj, "invalid_if");

    var review_after: ?[]const u8 = null;
    if (obj.get("review_after")) |rv| {
        if (rv != .string) return error.WrongType;
        if (rv.string.len > 32) return error.StringTooLong;
        review_after = try dupString(a, rv.string);
    }

    var reduce_eval: ?ReduceEval = null;
    if (obj.get("reduce_eval")) |rv| {
        if (rv != .object) return error.WrongType;
        const verdict_s = try getString(rv.object, "verdict");
        const verdict: ReduceVerdict = if (std.mem.eql(u8, verdict_s, "keep"))
            .keep
        else if (std.mem.eql(u8, verdict_s, "cut"))
            .cut
        else
            return error.ReduceEvalInvalid;
        const reason = try getString(rv.object, "reason");
        if (reason.len < 8) return error.ReduceEvalInvalid;
        if (action == .hold and verdict == .cut) return error.ReduceEvalConflict;
        reduce_eval = .{ .verdict = verdict, .reason = try dupString(a, reason) };
    }

    var add_eval: ?AddEval = null;
    if (obj.get("add_eval")) |av| {
        if (av != .object) return error.WrongType;
        const verdict_s = try getString(av.object, "verdict");
        const verdict: AddVerdict = if (std.mem.eql(u8, verdict_s, "stay"))
            .stay
        else if (std.mem.eql(u8, verdict_s, "add"))
            .add
        else
            return error.AddEvalInvalid;
        const reason = try getString(av.object, "reason");
        if (reason.len < 8) return error.AddEvalInvalid;
        if (action == .hold and verdict == .add) return error.AddEvalConflict;
        add_eval = .{ .verdict = verdict, .reason = try dupString(a, reason) };
    }

    const operator_hint_eval = parseOperatorHintEvals(a, obj);

    return .{
        .decision_id = decision_id,
        .snapshot_version = snapshot_version,
        .action = action,
        .target_btc_weight = target_weight,
        .order_policy = policy,
        .confidence = confidence,
        .thesis = thesis,
        .invalid_if = invalid_if,
        .review_after = review_after,
        .reduce_eval = reduce_eval,
        .add_eval = add_eval,
        .operator_hint_eval = operator_hint_eval,
        .arena = arena,
    };
}

/// Sell capacity requires review on every HOLD, not a cut. The parser already
/// validates a reasoned keep verdict; absence rejects the proposal fail-closed.
pub fn enforceReduceEval(p: *const Proposal, required: bool) ValidationError!void {
    if (!required or p.action != .hold) return;
    if (p.reduce_eval == null) return error.ReduceEvalRequired;
}

/// Buy capacity requires review on every HOLD, not an add. Independent of the
/// reduce requirement: a mixed book must justify both staying and keeping.
pub fn enforceAddEval(p: *const Proposal, required: bool) ValidationError!void {
    if (!required or p.action != .hold) return;
    if (p.add_eval == null) return error.AddEvalRequired;
}

/// `add_eval.add` must accompany a REBALANCE *above* the current weight and
/// `reduce_eval.cut` one *below* it — otherwise the verdict contradicts the
/// proposed trade and the proposal is rejected (degrades to HOLD).
pub fn enforceEvalDirection(p: *const Proposal, current_weight: Decimal) ValidationError!void {
    if (p.action != .rebalance) return;
    if (p.add_eval) |ae| {
        if (ae.verdict == .add and !p.target_btc_weight.gt(current_weight)) return error.AddEvalConflict;
    }
    if (p.reduce_eval) |re| {
        if (re.verdict == .cut and !p.target_btc_weight.lt(current_weight)) return error.ReduceEvalConflict;
    }
}

fn getString(obj: std.json.ObjectMap, key: []const u8) ValidationError![]const u8 {
    const v = obj.get(key) orelse return error.MissingField;
    if (v != .string) return error.WrongType;
    if (v.string.len > MAX_STRING_LEN) return error.StringTooLong;
    return v.string;
}

fn getU64(obj: std.json.ObjectMap, key: []const u8) ValidationError!u64 {
    const v = obj.get(key) orelse return error.MissingField;
    if (v != .integer or v.integer < 0) return error.WrongType;
    return @intCast(v.integer);
}

/// Read a JSON number and validate it lies in [0,1], returning a Decimal.
fn getUnitDecimal(obj: std.json.ObjectMap, key: []const u8, range_err: ValidationError) ValidationError!Decimal {
    const v = obj.get(key) orelse return error.MissingField;
    const d = switch (v) {
        .integer => |i| Decimal.fromInt(std.math.cast(i64, i) orelse return error.WrongType),
        .float => |f| blk: {
            if (!std.math.isFinite(f)) return error.WrongType;
            // Model outputs are advisory; convert via rounding to 1e-8.
            const scaled = f * @as(f64, @floatFromInt(dec.ONE_RAW));
            if (scaled > 9.2e18 or scaled < -9.2e18) return error.WrongType;
            break :blk Decimal.fromRaw(@intFromFloat(@round(scaled)));
        },
        .number_string => |s| Decimal.parse(s) catch return error.WrongType,
        else => return error.WrongType,
    };
    if (d.isNegative() or d.gt(Decimal.one)) return range_err;
    return d;
}

fn getStringList(a: std.mem.Allocator, obj: std.json.ObjectMap, key: []const u8) ValidationError![][]const u8 {
    const v = obj.get(key) orelse return error.MissingField;
    if (v != .array) return error.WrongType;
    const arr = v.array;
    if (arr.items.len > MAX_LIST_ITEMS) return error.ListTooLong;
    var out = a.alloc([]const u8, arr.items.len) catch return error.OutOfMemory;
    for (arr.items, 0..) |item, i| {
        if (item != .string) return error.WrongType;
        if (item.string.len > MAX_STRING_LEN) return error.StringTooLong;
        out[i] = try dupString(a, item.string);
    }
    return out;
}

fn dupString(a: std.mem.Allocator, s: []const u8) ValidationError![]const u8 {
    return a.dupe(u8, s) catch return error.OutOfMemory;
}

fn utf8SafePrefix(s: []const u8, max_bytes: usize) []const u8 {
    if (s.len <= max_bytes) return s;
    var end = max_bytes;
    while (end > 0 and (s[end] & 0xC0) == 0x80) : (end -= 1) {}
    return s[0..end];
}

/// Fault-tolerant parser for optional `operator_hint_eval`. Drops invalid
/// entries, caps at 3 items with bounded strings, and never fails a proposal.
fn parseOperatorHintEvals(a: std.mem.Allocator, obj: std.json.ObjectMap) []OperatorHintEval {
    const v = obj.get("operator_hint_eval") orelse return &.{};
    if (v != .array) return &.{};
    var tmp: [MAX_OPERATOR_HINT_EVALS]OperatorHintEval = undefined;
    var n: usize = 0;
    for (v.array.items) |item| {
        if (n >= MAX_OPERATOR_HINT_EVALS) break;
        if (item != .object) continue;
        const eobj = item.object;
        const id_v = eobj.get("id") orelse continue;
        if (id_v != .string or id_v.string.len == 0 or id_v.string.len > MAX_HINT_EVAL_ID_LEN) continue;
        const adopted_v = eobj.get("adopted") orelse continue;
        if (adopted_v != .string) continue;
        const adopted = HintAdoption.fromString(adopted_v.string) orelse continue;
        var reason_s: []const u8 = "";
        if (eobj.get("reason")) |rv| {
            if (rv != .string) continue;
            reason_s = utf8SafePrefix(rv.string, MAX_HINT_EVAL_REASON_LEN);
        }
        var dup = false;
        for (tmp[0..n]) |prev| {
            if (std.mem.eql(u8, prev.id, id_v.string)) {
                dup = true;
                break;
            }
        }
        if (dup) continue;
        const id_copy = a.dupe(u8, id_v.string) catch break;
        const reason_copy = a.dupe(u8, reason_s) catch break;
        tmp[n] = .{ .id = id_copy, .adopted = adopted, .reason = reason_copy };
        n += 1;
    }
    if (n == 0) return &.{};
    const out = a.alloc(OperatorHintEval, n) catch return &.{};
    @memcpy(out, tmp[0..n]);
    return out;
}

// ---------------------------------------------------------------------------

const testing = std.testing;

const valid_json =
    \\{
    \\  "decision_id": "dec_01JTEST",
    \\  "snapshot_version": 184392,
    \\  "action": "REBALANCE",
    \\  "target": { "type": "portfolio_weight", "btc": 0.62 },
    \\  "order_policy": { "type": "LIMIT_OR_MARKET", "urgency": 0.40, "max_wait_ms": 120000 },
    \\  "confidence": 0.71,
    \\  "thesis": ["4h trend remains positive", "exchange inflow is neutral"],
    \\  "evidence": [{"tool": "okx.market", "as_of": "2026-08-09T08:30:00Z"}],
    \\  "invalid_if": ["4h structure breaks", "wallet inflow spikes"],
    \\  "review_after": "PT4H"
    \\}
;

test "design example proposal parses" {
    var p = try parse(testing.allocator, valid_json);
    defer p.deinit();
    try testing.expectEqualStrings("dec_01JTEST", p.decision_id);
    try testing.expectEqual(@as(u64, 184392), p.snapshot_version);
    try testing.expectEqual(Action.rebalance, p.action);
    try testing.expect(p.target_btc_weight.eql(Decimal.parse("0.62") catch unreachable));
    try testing.expect(p.confidence.eql(Decimal.parse("0.71") catch unreachable));
    try testing.expectEqual(@as(usize, 2), p.thesis.len);
    try testing.expectEqual(@as(usize, 2), p.invalid_if.len);
    try testing.expectEqualStrings("PT4H", p.review_after.?);
}

test "hold without target is fine" {
    const hold_json =
        \\{"decision_id":"dec_x1","snapshot_version":5,"action":"HOLD",
        \\ "confidence":0.5,"thesis":["wait"],"invalid_if":[]}
    ;
    var p = try parse(testing.allocator, hold_json);
    defer p.deinit();
    try testing.expectEqual(Action.hold, p.action);
    try testing.expect(p.target_btc_weight.isZero());
}

test "malformed inputs are rejected fail-closed" {
    const gpa = testing.allocator;
    try testing.expectError(error.MalformedJson, parse(gpa, "not json"));
    try testing.expectError(error.MalformedJson, parse(gpa, "[1,2,3]"));
    try testing.expectError(error.MissingField, parse(gpa,
        \\{"snapshot_version":1,"action":"HOLD","confidence":0.5,"thesis":[],"invalid_if":[]}
    ));
    try testing.expectError(error.UnknownAction, parse(gpa,
        \\{"decision_id":"dec_a","snapshot_version":1,"action":"YOLO","confidence":0.5,"thesis":[],"invalid_if":[]}
    ));
    try testing.expectError(error.WeightOutOfRange, parse(gpa,
        \\{"decision_id":"dec_a","snapshot_version":1,"action":"REBALANCE",
        \\ "target":{"type":"portfolio_weight","btc":1.5},
        \\ "order_policy":{"type":"LIMIT_ONLY","urgency":0},
        \\ "confidence":0.5,"thesis":[],"invalid_if":[]}
    ));
    try testing.expectError(error.ConfidenceOutOfRange, parse(gpa,
        \\{"decision_id":"dec_a","snapshot_version":1,"action":"HOLD","confidence":-0.1,"thesis":[],"invalid_if":[]}
    ));
    try testing.expectError(error.DecisionIdInvalid, parse(gpa,
        \\{"decision_id":"nope","snapshot_version":1,"action":"HOLD","confidence":0.5,"thesis":[],"invalid_if":[]}
    ));
    try testing.expectError(error.MissingField, parse(gpa,
        \\{"decision_id":"dec_a","snapshot_version":1,"action":"REBALANCE",
        \\ "target":{"type":"portfolio_weight","btc":0.5},
        \\ "confidence":0.5,"thesis":[],"invalid_if":[]}
    )); // rebalance without order_policy
}

test "decision_id normalization: overlong ids clamp, bad chars map to underscore" {
    const gpa = testing.allocator;
    // 70-char id (dec_ + 66 'a') clamps to 64 instead of rejecting.
    var long = try parse(gpa,
        \\{"decision_id":"dec_aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","snapshot_version":1,"action":"HOLD","confidence":0.5,"thesis":[],"invalid_if":[]}
    );
    defer long.deinit();
    try testing.expectEqual(@as(usize, 64), long.decision_id.len);
    try testing.expect(std.mem.startsWith(u8, long.decision_id, "dec_"));

    // Chars outside [A-Za-z0-9_-] become '_'.
    var odd = try parse(gpa,
        \\{"decision_id":"dec_a.b/c d","snapshot_version":1,"action":"HOLD","confidence":0.5,"thesis":[],"invalid_if":[]}
    );
    defer odd.deinit();
    try testing.expectEqualStrings("dec_a_b_c_d", odd.decision_id);
}

test "fuzz: random bytes never crash the parser" {
    var prng = std.Random.DefaultPrng.init(0xfeed);
    const random = prng.random();
    var buf: [256]u8 = undefined;
    var i: usize = 0;
    while (i < 2000) : (i += 1) {
        const len = random.intRangeAtMost(usize, 0, buf.len);
        random.bytes(buf[0..len]);
        var p = parse(testing.allocator, buf[0..len]) catch continue;
        p.deinit(); // in the absurd case random bytes parse, it must still be well-formed
    }
}

test "AC-FR04 fuzz: truncations of a valid proposal fail closed, never crash" {
    // Every prefix of a valid document is either rejected or (for the full
    // document) parses cleanly. No prefix may panic or leak.
    var len: usize = 0;
    while (len <= valid_json.len) : (len += 1) {
        var p = parse(testing.allocator, valid_json[0..len]) catch continue;
        defer p.deinit();
        try testing.expectEqual(valid_json.len, len); // only the full doc may parse
    }
}

test "AC-FR04 fuzz: byte flips keep invariants when they parse at all" {
    var prng = std.Random.DefaultPrng.init(0xabad1dea);
    const random = prng.random();
    var buf: [valid_json.len]u8 = undefined;
    var round: usize = 0;
    while (round < 4000) : (round += 1) {
        @memcpy(&buf, valid_json);
        // Flip 1-4 random bytes to arbitrary values.
        const flips = random.intRangeAtMost(usize, 1, 4);
        var f: usize = 0;
        while (f < flips) : (f += 1) {
            buf[random.intRangeAtMost(usize, 0, buf.len - 1)] = random.int(u8);
        }
        var p = parse(testing.allocator, &buf) catch continue;
        defer p.deinit();
        // Mutants that still parse must uphold every schema invariant.
        try testing.expect(std.mem.startsWith(u8, p.decision_id, "dec_"));
        try testing.expect(p.decision_id.len >= 4 and p.decision_id.len <= 64);
        try testing.expect(!p.target_btc_weight.isNegative());
        try testing.expect(!p.target_btc_weight.gt(Decimal.one));
        try testing.expect(!p.confidence.isNegative());
        try testing.expect(!p.confidence.gt(Decimal.one));
        try testing.expect(!p.order_policy.urgency.isNegative());
        try testing.expect(!p.order_policy.urgency.gt(Decimal.one));
        try testing.expect(p.order_policy.max_wait_ms <= 3_600_000);
        try testing.expect(p.thesis.len <= MAX_LIST_ITEMS);
        try testing.expect(p.invalid_if.len <= MAX_LIST_ITEMS);
        if (p.action == .hold) try testing.expect(p.target_btc_weight.isZero());
        if (p.action == .hold) {
            if (p.reduce_eval) |re| try testing.expect(re.verdict != .cut);
        }
    }
}

test "reduce_eval keep is accepted; cut on HOLD is a conflict" {
    const gpa = testing.allocator;
    var keep = try parse(gpa,
        \\{"decision_id":"dec_k","snapshot_version":1,"action":"HOLD","confidence":0.5,
        \\ "thesis":["overbought"],"invalid_if":[],
        \\ "reduce_eval":{"verdict":"keep","reason":"4H SMA20 intact"}}
    );
    defer keep.deinit();
    try testing.expect(keep.reduce_eval != null);
    try testing.expectEqual(ReduceVerdict.keep, keep.reduce_eval.?.verdict);
    try enforceReduceEval(&keep, true);

    try testing.expectError(error.ReduceEvalConflict, parse(gpa,
        \\{"decision_id":"dec_c","snapshot_version":1,"action":"HOLD","confidence":0.5,
        \\ "thesis":["overbought"],"invalid_if":[],
        \\ "reduce_eval":{"verdict":"cut","reason":"should have rebalanced"}}
    ));
    try testing.expectError(error.ReduceEvalInvalid, parse(gpa,
        \\{"decision_id":"dec_s","snapshot_version":1,"action":"HOLD","confidence":0.5,
        \\ "thesis":[],"invalid_if":[],
        \\ "reduce_eval":{"verdict":"keep","reason":"short"}}
    ));

    var bare = try parse(gpa,
        \\{"decision_id":"dec_b","snapshot_version":1,"action":"HOLD","confidence":0.5,"thesis":[],"invalid_if":[]}
    );
    defer bare.deinit();
    try enforceReduceEval(&bare, false);
    try testing.expectError(error.ReduceEvalRequired, enforceReduceEval(&bare, true));
}

test "add_eval stay is accepted; add on HOLD is a conflict; required with buy capacity" {
    const gpa = testing.allocator;
    var stay = try parse(gpa,
        \\{"decision_id":"dec_flat_1","snapshot_version":7,"action":"HOLD","confidence":0.5,
        \\ "thesis":["range regime, mid-band"],"invalid_if":["4H close > range high"],
        \\ "add_eval":{"verdict":"stay","reason":"range regime, price mid-band, no edge"}}
    );
    defer stay.deinit();
    try testing.expect(stay.add_eval != null);
    try testing.expectEqual(AddVerdict.stay, stay.add_eval.?.verdict);
    try enforceAddEval(&stay, true);

    try testing.expectError(error.AddEvalConflict, parse(gpa,
        \\{"decision_id":"dec_flat_2","snapshot_version":7,"action":"HOLD","confidence":0.5,
        \\ "thesis":["x"],"invalid_if":["y"],
        \\ "add_eval":{"verdict":"add","reason":"should have rebalanced"}}
    ));
    try testing.expectError(error.AddEvalInvalid, parse(gpa,
        \\{"decision_id":"dec_flat_3","snapshot_version":7,"action":"HOLD","confidence":0.5,
        \\ "thesis":["x"],"invalid_if":["y"],
        \\ "add_eval":{"verdict":"stay","reason":"short"}}
    ));

    var bare = try parse(gpa,
        \\{"decision_id":"dec_flat_4","snapshot_version":7,"action":"HOLD","confidence":0.5,
        \\ "thesis":["x"],"invalid_if":["y"]}
    );
    defer bare.deinit();
    try enforceAddEval(&bare, false);
    try testing.expectError(error.AddEvalRequired, enforceAddEval(&bare, true));

    // REBALANCE with add verdict is fine.
    var reb = try parse(gpa,
        \\{"decision_id":"dec_flat_5","snapshot_version":7,"action":"REBALANCE",
        \\ "target":{"type":"portfolio_weight","btc":0.4},"confidence":0.6,
        \\ "order_policy":{"type":"LIMIT_OR_MARKET","urgency":0.3,"max_wait_ms":60000},
        \\ "thesis":["x"],"invalid_if":["y"],
        \\ "add_eval":{"verdict":"add","reason":"range low, 4H RSI 32, cash idle 9 cycles"}}
    );
    defer reb.deinit();
    try enforceAddEval(&reb, true);
    // add to 0.4 from 0.1 is upward → ok; from 0.5 it contradicts the verdict.
    try enforceEvalDirection(&reb, Decimal.parse("0.1") catch unreachable);
    try testing.expectError(error.AddEvalConflict, enforceEvalDirection(&reb, Decimal.parse("0.5") catch unreachable));

    var cut = try parse(gpa,
        \\{"decision_id":"dec_cut_1","snapshot_version":7,"action":"REBALANCE",
        \\ "target":{"type":"portfolio_weight","btc":0.6},"confidence":0.6,
        \\ "order_policy":{"type":"LIMIT_OR_MARKET","urgency":0.3,"max_wait_ms":60000},
        \\ "thesis":["x"],"invalid_if":["y"],
        \\ "reduce_eval":{"verdict":"cut","reason":"overbought at range top, trim"}}
    );
    defer cut.deinit();
    try enforceEvalDirection(&cut, Decimal.parse("0.9") catch unreachable);
    try testing.expectError(error.ReduceEvalConflict, enforceEvalDirection(&cut, Decimal.parse("0.6") catch unreachable));
}

test "mixed allocation HOLD requires both reviews but stay and keep never force orders" {
    const context = @import("context.zig");
    const required = context.exposureReviewRequirements(.{
        .cash_usdt = Decimal.fromInt(78),
        .btc_total = try Decimal.parse("0.00022"),
        .btc_available = try Decimal.parse("0.00022"),
        .conservative_equity = Decimal.fromInt(100),
        .bid_price = Decimal.fromInt(100000),
        .mark_price = Decimal.fromInt(100000),
        .risk_mode = .normal,
        .reconciled = true,
    }, try Decimal.parse("0.00001"), Decimal.fromInt(10), Decimal.fromRaw(1));
    try testing.expect(required.add_eval_required and required.reduce_eval_required);

    var p = try parse(testing.allocator,
        \\{"decision_id":"dec_mixed","snapshot_version":1,"action":"HOLD","confidence":0.5,
        \\ "thesis":["Current exposure balances trend and uncertainty"],"invalid_if":["Trend breaks"],
        \\ "add_eval":{"verdict":"stay","reason":"Cash can buy, but evidence does not justify more exposure"},
        \\ "reduce_eval":{"verdict":"keep","reason":"Available BTC can sell, but the trend remains intact"}}
    );
    defer p.deinit();
    try enforceAddEval(&p, required.add_eval_required);
    try enforceReduceEval(&p, required.reduce_eval_required);
    try enforceEvalDirection(&p, try Decimal.parse("0.22"));
    try testing.expectEqual(Action.hold, p.action);
    try testing.expect(p.target_btc_weight.isZero());
    try testing.expectEqual(AddVerdict.stay, p.add_eval.?.verdict);
    try testing.expectEqual(ReduceVerdict.keep, p.reduce_eval.?.verdict);

    // Satisfying either side alone does not bypass the other requirement.
    const add_eval = p.add_eval;
    p.add_eval = null;
    try enforceReduceEval(&p, required.reduce_eval_required);
    try testing.expectError(error.AddEvalRequired, enforceAddEval(&p, required.add_eval_required));
    p.add_eval = add_eval;
    p.reduce_eval = null;
    try enforceAddEval(&p, required.add_eval_required);
    try testing.expectError(error.ReduceEvalRequired, enforceReduceEval(&p, required.reduce_eval_required));
    p.add_eval = null;
    try testing.expectError(error.AddEvalRequired, enforceAddEval(&p, required.add_eval_required));
    try testing.expectError(error.ReduceEvalRequired, enforceReduceEval(&p, required.reduce_eval_required));
    try testing.expectEqual(Action.hold, p.action);

    // An actual REBALANCE still uses normal target/direction/risk validation,
    // not the HOLD counterfactual requirement.
    var reb = try parse(testing.allocator, valid_json);
    defer reb.deinit();
    try enforceAddEval(&reb, required.add_eval_required);
    try enforceReduceEval(&reb, required.reduce_eval_required);
}

test "operator_hint_eval is optional, bounded to 3, drops bad items, and never invalidates a proposal" {
    const gpa = testing.allocator;

    // Valid items, including partial/adopted/rejected, plus 4th item dropped.
    const with_evals =
        \\{"decision_id":"dec_op_1","snapshot_version":10,"action":"REBALANCE",
        \\ "target":{"type":"portfolio_weight","btc":0.35},
        \\ "order_policy":{"type":"LIMIT_OR_MARKET","urgency":0.2,"max_wait_ms":60000},
        \\ "confidence":0.65,"thesis":["4H breakout"],"invalid_if":["4H close < 64000"],
        \\ "operator_hint_eval":[
        \\   {"id":"intel_op_1","adopted":"adopted","reason":"matches 4H breakout"},
        \\   {"id":"intel_op_bad","adopted":"force_buy","reason":"bad enum dropped"},
        \\   "not-an-object",
        \\   {"id":"intel_op_2","adopted":"partial","reason":"scaled smaller"},
        \\   {"id":"intel_op_1","adopted":"rejected","reason":"duplicate id dropped"},
        \\   {"id":"intel_op_3","adopted":"rejected","reason":"contradicts daily structure"},
        \\   {"id":"intel_op_4","adopted":"adopted","reason":"exceeds cap of 3"}
        \\ ]}
    ;
    var p = try parse(gpa, with_evals);
    defer p.deinit();
    try testing.expectEqual(Action.rebalance, p.action);
    try testing.expect(p.target_btc_weight.eql(Decimal.parse("0.35") catch unreachable));
    try testing.expectEqual(@as(usize, 3), p.operator_hint_eval.len);
    try testing.expectEqualStrings("intel_op_1", p.operator_hint_eval[0].id);
    try testing.expectEqual(HintAdoption.adopted, p.operator_hint_eval[0].adopted);
    try testing.expectEqualStrings("matches 4H breakout", p.operator_hint_eval[0].reason);
    try testing.expectEqualStrings("intel_op_2", p.operator_hint_eval[1].id);
    try testing.expectEqual(HintAdoption.partial, p.operator_hint_eval[1].adopted);
    try testing.expectEqualStrings("intel_op_3", p.operator_hint_eval[2].id);
    try testing.expectEqual(HintAdoption.rejected, p.operator_hint_eval[2].adopted);

    // Completely wrong type for operator_hint_eval never invalidates the proposal.
    var p_bad_type = try parse(gpa,
        \\{"decision_id":"dec_op_2","snapshot_version":10,"action":"HOLD",
        \\ "confidence":0.5,"thesis":["wait"],"invalid_if":[],
        \\ "operator_hint_eval":"not-an-array"}
    );
    defer p_bad_type.deinit();
    try testing.expectEqual(Action.hold, p_bad_type.action);
    try testing.expectEqual(@as(usize, 0), p_bad_type.operator_hint_eval.len);

    // Overlong reason is clamped safely without erroring; overlong id is dropped.
    const long_reason = "x" ** 260;
    const long_id = "i" ** 90;
    const raw_bounds = std.fmt.allocPrint(gpa,
        \\{{"decision_id":"dec_op_3","snapshot_version":10,"action":"HOLD",
        \\ "confidence":0.5,"thesis":["wait"],"invalid_if":[],
        \\ "operator_hint_eval":[
        \\   {{"id":"{s}","adopted":"adopted","reason":"ok"}},
        \\   {{"id":"intel_op_ok","adopted":"partial","reason":"{s}"}}
        \\ ]}}
    , .{ long_id, long_reason }) catch unreachable;
    defer gpa.free(raw_bounds);
    var p_bounds = try parse(gpa, raw_bounds);
    defer p_bounds.deinit();
    try testing.expectEqual(@as(usize, 1), p_bounds.operator_hint_eval.len);
    try testing.expectEqualStrings("intel_op_ok", p_bounds.operator_hint_eval[0].id);
    try testing.expectEqual(@as(usize, MAX_HINT_EVAL_REASON_LEN), p_bounds.operator_hint_eval[0].reason.len);
}
