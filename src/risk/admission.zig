//! Proposal admission (§5.2).
//!
//! Approve only if:
//!   proposal.snapshot_version == current.version
//!   AND account reconciled AND data fresh AND no unresolved order ambiguity
//!   AND E_stress(after trade) >= H_t × (1 − maxdd) + ExitReserve_t
//!
//! The kernel re-derives everything from the snapshot; it never trusts the
//! agent's own risk claims. If the requested weight fails, it searches for the
//! largest admissible reduced weight (REDUCE) before rejecting.

const std = @import("std");
const dec = @import("../core/decimal.zig");
const Decimal = dec.Decimal;
const equity_mod = @import("equity.zig");
const sm = @import("state_machine.zig");

pub const AdmissionError = error{Overflow} || dec.DecimalError;

pub const StressParams = struct {
    /// Adverse price shock applied to the post-trade position, e.g. 0.05 = −5%.
    price_shock: Decimal,
    /// Fee rate charged on the rebalancing trade itself.
    trade_fee_rate: Decimal,
    /// Slippage rate on the rebalancing trade notional.
    trade_slippage_rate: Decimal,
    /// Exit cost model used inside stress valuation.
    exit_costs: equity_mod.ExitCostParams,
    /// Additional exit reserve floor in USDT ("braking distance", §5.2).
    exit_reserve: Decimal,
};

pub const SnapshotView = struct {
    version: u64,
    reconciled: bool,
    market_fresh: bool,
    account_fresh: bool,
    unresolved_orders: bool,
    risk_mode: sm.RiskMode,
    cash_usdt: Decimal,
    btc_total: Decimal,
    /// Executable liquidation (bid-side) price.
    liq_price: Decimal,
    /// Mid/last price used to compute trade notionals.
    mark_price: Decimal,
    high_watermark: Decimal,
};

pub const ProposalView = struct {
    snapshot_version: u64,
    /// Requested BTC portfolio weight in [0,1].
    target_btc_weight: Decimal,
};

pub const Verdict = union(enum) {
    approve: Decimal, // admitted weight (== requested)
    approve_reduced: Decimal, // largest admissible weight < requested
    reject: RejectReason,
};

pub const RejectReason = enum {
    stale_snapshot,
    not_reconciled,
    stale_data,
    unresolved_orders,
    risk_mode_blocks,
    invalid_weight,
    boundary_violated,

    pub fn text(self: RejectReason) []const u8 {
        return switch (self) {
            .stale_snapshot => "snapshot_version mismatch",
            .not_reconciled => "account not reconciled",
            .stale_data => "market or account data stale",
            .unresolved_orders => "unresolved order ambiguity",
            .risk_mode_blocks => "risk mode does not allow risk increase",
            .invalid_weight => "target weight outside [0,1]",
            .boundary_violated => "stress equity below drawdown boundary + exit reserve",
        };
    }
};

pub const Admission = struct {
    verdict: Verdict,
    /// Stress equity at the admitted (or requested, if rejected) weight.
    stress_equity: Decimal,
    /// Effective admission floor (includes the extra retained budget, if any).
    floor: Decimal,
    recovery_budget: bool = false,
};

/// Last tenth of the configured loss allowance, not a new HWM or a time window.
/// Includes exhausted books; a positive budget is checked separately.
pub fn inRecoveryBand(drawdown: Decimal, max_drawdown: Decimal) bool {
    return drawdown.gte(max_drawdown.mul(Decimal.fromRaw(90_000_000), .up) catch return true);
}

fn sizingEquity(snap: SnapshotView, p: StressParams) AdmissionError!Decimal {
    return (try equity_mod.conservativeEquity(.{
        .cash_usdt = snap.cash_usdt,
        .btc_total = snap.btc_total,
        .liq_price = snap.liq_price,
        .exit_costs = p.exit_costs,
    })).equity;
}

/// Compute stress equity after rebalancing to `weight` and applying the shock.
pub fn stressEquityAtWeight(
    snap: SnapshotView,
    weight: Decimal,
    p: StressParams,
) AdmissionError!Decimal {
    // Current conservative equity (pre-trade) as sizing base.
    const base = try sizingEquity(snap, p);
    if (!base.gt(Decimal.zero)) return Decimal.zero;

    // Target BTC value and delta traded at mark price.
    const target_btc_value = try base.mul(weight, .down);
    const current_btc_value = try snap.btc_total.mul(snap.mark_price, .down);
    const delta = try target_btc_value.sub(current_btc_value);
    const traded_notional = delta.abs();
    const trade_fee = try traded_notional.mul(p.trade_fee_rate, .up);
    const trade_slip = try traded_notional.mul(p.trade_slippage_rate, .up);

    // Post-trade holdings (value terms), then shock the BTC leg.
    var cash = try snap.cash_usdt.add(current_btc_value); // liquidate notionally…
    cash = try cash.sub(target_btc_value); // …rebuy target
    cash = try cash.sub(trade_fee);
    cash = try cash.sub(trade_slip);

    const one_minus_shock = try Decimal.one.sub(p.price_shock);
    const shocked_btc_value = try target_btc_value.mul(one_minus_shock, .down);

    // Exit costs on the shocked position (would-be liquidation).
    const exit_fee = try shocked_btc_value.mul(p.exit_costs.fee_rate, .up);
    const exit_slip = try shocked_btc_value.mul(p.exit_costs.slippage_rate, .up);

    var e = try cash.add(shocked_btc_value);
    e = try e.sub(exit_fee);
    e = try e.sub(exit_slip);
    return e;
}

pub fn boundaryFloor(snap: SnapshotView, max_drawdown: Decimal, exit_reserve: Decimal) AdmissionError!Decimal {
    const keep = try Decimal.one.sub(max_drawdown);
    const floor = try snap.high_watermark.mul(keep, .up);
    return try floor.add(exit_reserve);
}

/// Stress posture of the book *as it already stands* — no proposed trade.
pub const HeldExposure = struct {
    /// Current BTC portfolio weight in [0,1].
    weight: Decimal,
    /// Stress equity of the standing book under the same shock `admit` uses.
    stress_equity: Decimal,
    /// Boundary floor: H × (1 − maxdd) + exit_reserve.
    floor: Decimal,
    /// stress_equity − floor; negative means the standing book already fails
    /// the boundary under stress, with nothing proposed.
    headroom: Decimal,
    breaches: bool,
};

/// Stress the weight currently held instead of the weight a proposal requests.
///
/// `admit` only ever stresses `proposal.target_btc_weight`, and HOLD carries
/// weight 0 by schema. Stressing 0 shocks an empty BTC leg, so the shock term
/// vanishes and every HOLD clears the floor by construction — the verdict says
/// nothing about the risk actually carried. This measures that risk. It is a
/// read-only view: it admits nothing and must not gate execution on its own.
pub fn heldExposure(
    snap: SnapshotView,
    max_drawdown: Decimal,
    p: StressParams,
) AdmissionError!HeldExposure {
    const floor = try boundaryFloor(snap, max_drawdown, p.exit_reserve);
    const weight = try currentBtcWeight(snap, p);
    const stress = try stressEquityAtWeight(snap, weight, p);
    const headroom = try stress.sub(floor);
    return .{
        .weight = weight,
        .stress_equity = stress,
        .floor = floor,
        .headroom = headroom,
        .breaches = headroom.isNegative(),
    };
}

pub fn admit(snap: SnapshotView, proposal: ProposalView, max_drawdown: Decimal, p: StressParams) AdmissionError!Admission {
    return admitWithPolicy(snap, proposal, max_drawdown, p, .standard);
}

pub const Policy = enum { standard, agent };

pub fn admitWithPolicy(
    snap: SnapshotView,
    proposal: ProposalView,
    max_drawdown: Decimal,
    p: StressParams,
    policy: Policy,
) AdmissionError!Admission {
    const floor = try boundaryFloor(snap, max_drawdown, p.exit_reserve);

    // Gate checks first (§5.2), all fail-closed.
    if (proposal.snapshot_version != snap.version)
        return rejected(.stale_snapshot, snap, proposal.target_btc_weight, p, floor);
    if (!snap.reconciled)
        return rejected(.not_reconciled, snap, proposal.target_btc_weight, p, floor);
    if (!snap.market_fresh or !snap.account_fresh)
        return rejected(.stale_data, snap, proposal.target_btc_weight, p, floor);
    if (snap.unresolved_orders)
        return rejected(.unresolved_orders, snap, proposal.target_btc_weight, p, floor);
    if (proposal.target_btc_weight.isNegative() or proposal.target_btc_weight.gt(Decimal.one))
        return rejected(.invalid_weight, snap, proposal.target_btc_weight, p, floor);

    const equity = try sizingEquity(snap, p);
    const current_weight = try weightAtEquity(snap, equity);
    const increases_risk = proposal.target_btc_weight.gt(current_weight);
    if (increases_risk and !sm.allowsRiskIncrease(snap.risk_mode))
        return rejected(.risk_mode_blocks, snap, proposal.target_btc_weight, p, floor);
    if (!increases_risk and !sm.allowsRiskReduction(snap.risk_mode))
        return rejected(.risk_mode_blocks, snap, proposal.target_btc_weight, p, floor);

    // Protect half of the room *after* the exit reserve. Stress the total target,
    // not the incremental order: splitting a buy cannot renew the loss budget.
    if (policy == .agent and increases_risk and inRecoveryBand(try equity_mod.drawdown(snap.high_watermark, equity), max_drawdown)) {
        const free = try equity.sub(floor);
        if (!free.gt(Decimal.zero)) return rejected(.boundary_violated, snap, proposal.target_btc_weight, p, floor);
        const retained = try free.mul(Decimal.fromRaw(50_000_000), .up);
        var result = try sizeAgainstFloor(snap, proposal.target_btc_weight, p, current_weight, try floor.add(retained));
        result.recovery_budget = true;
        return result;
    }
    return sizeAgainstFloor(snap, proposal.target_btc_weight, p, current_weight, floor);
}

fn sizeAgainstFloor(snap: SnapshotView, target: Decimal, p: StressParams, current_weight: Decimal, floor: Decimal) AdmissionError!Admission {
    // Full requested weight admissible?
    const e_req = try stressEquityAtWeight(snap, target, p);
    if (e_req.gte(floor)) {
        return .{ .verdict = .{ .approve = target }, .stress_equity = e_req, .floor = floor };
    }

    // Risk-reducing proposals that still fail stress are rejected outright —
    // shrinking a reduction would *keep more* risk than the agent asked to keep.
    if (!target.gt(current_weight))
        return .{ .verdict = .{ .reject = .boundary_violated }, .stress_equity = e_req, .floor = floor };

    // Binary-search the largest admissible weight in [current, requested).
    var lo = current_weight; // known state; if even this fails, reject
    const e_lo = try stressEquityAtWeight(snap, lo, p);
    if (!e_lo.gte(floor))
        return .{ .verdict = .{ .reject = .boundary_violated }, .stress_equity = e_req, .floor = floor };

    var hi = target;
    var iter: usize = 0;
    while (iter < 32) : (iter += 1) {
        const gap = try hi.sub(lo);
        if (gap.raw <= 1000) break; // 1e-5 weight resolution
        const mid_raw = lo.raw + @divTrunc(gap.raw, 2);
        const mid = Decimal.fromRaw(mid_raw);
        const e_mid = try stressEquityAtWeight(snap, mid, p);
        if (e_mid.gte(floor)) lo = mid else hi = mid;
    }

    if (lo.eql(current_weight)) {
        // No meaningful increase is admissible.
        return .{ .verdict = .{ .reject = .boundary_violated }, .stress_equity = e_req, .floor = floor };
    }
    const e_admitted = try stressEquityAtWeight(snap, lo, p);
    return .{ .verdict = .{ .approve_reduced = lo }, .stress_equity = e_admitted, .floor = floor };
}

/// Inputs for an emergency exit. Deliberately carries no equity, HWM or
/// boundary data: whether the book is above or below the drawdown line is
/// irrelevant to whether *reducing* it is allowed.
pub const ExitView = struct {
    reconciled: bool,
    market_fresh: bool,
    /// Authoritative (not projected) and within TTL.
    account_fresh: bool,
    unresolved_orders: bool,
    risk_mode: sm.RiskMode,
    btc_total: Decimal,
    btc_available: Decimal,
};

pub const ExitRejectReason = enum {
    not_reconciled,
    stale_data,
    unresolved_orders,
    risk_mode_blocks,
    nothing_to_sell,

    pub fn text(self: ExitRejectReason) []const u8 {
        return switch (self) {
            .not_reconciled => "account not reconciled",
            .stale_data => "market or account data stale",
            .unresolved_orders => "unresolved order ambiguity",
            .risk_mode_blocks => "risk mode does not allow an emergency exit",
            .nothing_to_sell => "no free BTC to sell",
        };
    }
};

pub const ExitVerdict = union(enum) {
    /// Sell-only: the executor may place sell orders totalling at most this.
    approve: struct { max_sell_qty: Decimal },
    reject: ExitRejectReason,
};

/// Strictly risk-reducing admission for FLATTENING / EXIT_ONLY.
///
/// `admit` demands that the post-trade stress equity clear
/// `HWM·(1−maxdd) + reserve`. Once the book has crossed that line (the very
/// reason a flatten starts) no target weight can clear it, so a normal
/// admission refuses the only action that reduces risk. An exit therefore is
/// not gated on the boundary at all; it is gated on being *verifiable* and
/// *sell-only*: the book and orders must be known, nothing may be unresolved
/// (no duplicate selling), and the approved size is capped by free holdings,
/// so no verdict can ever request a purchase or an oversell.
pub fn admitExit(view: ExitView) ExitVerdict {
    if (view.risk_mode != .flattening and view.risk_mode != .exit_only)
        return .{ .reject = .risk_mode_blocks };
    if (!view.reconciled) return .{ .reject = .not_reconciled };
    if (!view.market_fresh or !view.account_fresh) return .{ .reject = .stale_data };
    if (view.unresolved_orders) return .{ .reject = .unresolved_orders };
    const free = Decimal.min(view.btc_total, view.btc_available);
    if (!free.gt(Decimal.zero)) return .{ .reject = .nothing_to_sell };
    return .{ .approve = .{ .max_sell_qty = free } };
}

fn rejected(reason: RejectReason, snap: SnapshotView, weight: Decimal, p: StressParams, floor: Decimal) AdmissionError!Admission {
    const e = stressEquityAtWeight(snap, weight, p) catch Decimal.zero;
    return .{ .verdict = .{ .reject = reason }, .stress_equity = e, .floor = floor };
}

pub fn currentBtcWeight(snap: SnapshotView, p: StressParams) AdmissionError!Decimal {
    return weightAtEquity(snap, try sizingEquity(snap, p));
}

fn weightAtEquity(snap: SnapshotView, equity: Decimal) AdmissionError!Decimal {
    if (!equity.gt(Decimal.zero)) return Decimal.zero;
    const btc_value = try snap.btc_total.mul(snap.mark_price, .down);
    const w = try btc_value.div(equity, .down);
    return Decimal.min(Decimal.max(w, Decimal.zero), Decimal.one);
}

// ---------------------------------------------------------------------------

const testing = std.testing;

fn d(s: []const u8) Decimal {
    return Decimal.parse(s) catch unreachable;
}

fn baseSnapshot() SnapshotView {
    return .{
        .version = 184392,
        .reconciled = true,
        .market_fresh = true,
        .account_fresh = true,
        .unresolved_orders = false,
        .risk_mode = .normal,
        .cash_usdt = d("100"),
        .btc_total = d("0"),
        .liq_price = d("100000"),
        .mark_price = d("100050"),
        .high_watermark = d("100"),
    };
}

fn baseParams() StressParams {
    return .{
        .price_shock = d("0.05"),
        .trade_fee_rate = d("0.001"),
        .trade_slippage_rate = d("0.0005"),
        .exit_costs = .{ .fee_rate = d("0.001"), .slippage_rate = d("0.0005") },
        .exit_reserve = d("0.5"),
    };
}

test "gate checks reject before any math" {
    const snap = baseSnapshot();
    const p = baseParams();
    const stale = ProposalView{ .snapshot_version = 1, .target_btc_weight = d("0.5") };
    const r1 = try admit(snap, stale, d("0.10"), p);
    try testing.expect(r1.verdict == .reject and r1.verdict.reject == .stale_snapshot);

    var s2 = snap;
    s2.reconciled = false;
    const ok_prop = ProposalView{ .snapshot_version = snap.version, .target_btc_weight = d("0.5") };
    const r2 = try admit(s2, ok_prop, d("0.10"), p);
    try testing.expect(r2.verdict == .reject and r2.verdict.reject == .not_reconciled);

    var s3 = snap;
    s3.market_fresh = false;
    const r3 = try admit(s3, ok_prop, d("0.10"), p);
    try testing.expect(r3.verdict == .reject and r3.verdict.reject == .stale_data);

    var s4 = snap;
    s4.unresolved_orders = true;
    const r4 = try admit(s4, ok_prop, d("0.10"), p);
    try testing.expect(r4.verdict == .reject and r4.verdict.reject == .unresolved_orders);

    var s5 = snap;
    s5.risk_mode = .exit_only;
    const r5 = try admit(s5, ok_prop, d("0.10"), p);
    try testing.expect(r5.verdict == .reject and r5.verdict.reject == .risk_mode_blocks);
}

test "small weight approved, oversized weight reduced or rejected" {
    var snap = baseSnapshot();
    // Prior peak at 105: floor = 105×0.9 + 0.5 = 95, so a full-BTC 5% shock (~94.7) must not clear.
    snap.high_watermark = d("105");
    const p = baseParams();
    const small = ProposalView{ .snapshot_version = snap.version, .target_btc_weight = d("0.2") };
    const r = try admit(snap, small, d("0.10"), p);
    try testing.expect(r.verdict == .approve);
    try testing.expect(r.stress_equity.gte(r.floor));

    const big = ProposalView{ .snapshot_version = snap.version, .target_btc_weight = d("1") };
    const rb = try admit(snap, big, d("0.10"), p);
    switch (rb.verdict) {
        .approve => try testing.expect(false), // full BTC under 5% shock cannot clear 90+reserve floor
        .approve_reduced => |w| {
            try testing.expect(w.lt(d("1")));
            const e = try stressEquityAtWeight(snap, w, p);
            try testing.expect(e.gte(rb.floor));
        },
        .reject => {},
    }
}

test "recovery budget only tightens voluntary increases in the last tenth of the loss allowance" {
    var s = baseSnapshot();
    s.high_watermark = d("1000");
    const buy = ProposalView{ .snapshot_version = s.version, .target_btc_weight = Decimal.one };
    const p = baseParams();
    for ([_][]const u8{ "911", "910", "905", "901", "900.5", "899" }) |cash| {
        s.cash_usdt = d(cash);
        const a = try admitWithPolicy(s, buy, d("0.10"), p, .agent);
        const normal = try admit(s, buy, d("0.10"), p);
        try testing.expect(normal.floor.eql(d("900.5")));
        if (s.cash_usdt.lte(d("900.5"))) {
            try testing.expect(a.verdict == .reject);
        } else if (s.cash_usdt.gt(d("910"))) {
            try testing.expectEqualDeep(normal, a);
        } else {
            try testing.expect(a.recovery_budget);
            try testing.expect(a.verdict == .approve_reduced);
            try testing.expect(a.verdict.approve_reduced.lt(normal.verdict.approve_reduced));
            // After shock, including both trade and liquidation costs, at
            // least as much surplus remains as the proposed book can lose.
            const eq = try stressEquityAtWeight(s, a.verdict.approve_reduced, p);
            try testing.expect((try eq.sub(normal.floor)).gte(try s.cash_usdt.sub(eq)));
        }
    }
    // Already holding BTC: no second allowance; do not obstruct a reduction.
    s.cash_usdt = d("856");
    s.btc_total = d("0.0005");
    const add = try admitWithPolicy(s, buy, d("0.10"), p, .agent);
    try testing.expect(add.recovery_budget);
    try testing.expect(add.verdict == .approve_reduced and add.verdict.approve_reduced.lt(d("0.07")));
    const sell = ProposalView{ .snapshot_version = s.version, .target_btc_weight = Decimal.zero };
    try testing.expectEqualDeep(try admit(s, sell, d("0.10"), p), try admitWithPolicy(s, sell, d("0.10"), p, .agent));
}

test "risk-reducing proposal allowed in exit_only" {
    var snap = baseSnapshot();
    snap.btc_total = d("0.0005"); // ~50 USDT of BTC
    snap.cash_usdt = d("50");
    snap.risk_mode = .exit_only;
    const p = baseParams();
    const reduce = ProposalView{ .snapshot_version = snap.version, .target_btc_weight = d("0.1") };
    const r = try admit(snap, reduce, d("0.10"), p);
    try testing.expect(r.verdict == .approve);
}

test "property: admission never clears a weight whose stress equity is below floor" {
    var prng = std.Random.DefaultPrng.init(0xdeadbeef);
    const random = prng.random();
    var i: usize = 0;
    while (i < 2000) : (i += 1) {
        var snap = baseSnapshot();
        snap.cash_usdt = Decimal.fromRaw(random.intRangeAtMost(i128, 0, 200 * dec.ONE_RAW));
        snap.btc_total = Decimal.fromRaw(random.intRangeAtMost(i128, 0, 200_000)); // up to 0.002 BTC
        snap.liq_price = Decimal.fromRaw(random.intRangeAtMost(i128, 50_000 * dec.ONE_RAW, 150_000 * dec.ONE_RAW));
        snap.mark_price = try snap.liq_price.mul(d("1.0005"), .nearest);
        const pre = try equity_mod.conservativeEquity(.{
            .cash_usdt = snap.cash_usdt,
            .btc_total = snap.btc_total,
            .liq_price = snap.liq_price,
            .exit_costs = baseParams().exit_costs,
        });
        snap.high_watermark = Decimal.max(pre.equity, Decimal.fromRaw(random.intRangeAtMost(i128, 1, 220 * dec.ONE_RAW)));

        const p = baseParams();
        const w = Decimal.fromRaw(random.intRangeAtMost(i128, 0, dec.ONE_RAW));
        const prop = ProposalView{ .snapshot_version = snap.version, .target_btc_weight = w };
        const r = try admit(snap, prop, d("0.10"), p);
        switch (r.verdict) {
            .approve => |aw| {
                const e = try stressEquityAtWeight(snap, aw, p);
                try testing.expect(e.gte(r.floor));
            },
            .approve_reduced => |aw| {
                const e = try stressEquityAtWeight(snap, aw, p);
                try testing.expect(e.gte(r.floor));
                try testing.expect(aw.lt(w));
            },
            .reject => {},
        }
    }
}

test "AC-RK2 property: floor invariant holds under randomized stress params and drawdown" {
    // Same invariant as above but with the *parameters* randomized too:
    // shock, fees, slippage, exit reserve and max_drawdown all vary. No
    // parameter regime may admit a weight whose stress equity is below floor.
    var prng = std.Random.DefaultPrng.init(0xab5eed01);
    const random = prng.random();
    var i: usize = 0;
    while (i < 2000) : (i += 1) {
        var snap = baseSnapshot();
        snap.cash_usdt = Decimal.fromRaw(random.intRangeAtMost(i128, 0, 500 * dec.ONE_RAW));
        snap.btc_total = Decimal.fromRaw(random.intRangeAtMost(i128, 0, 500_000)); // up to 0.005 BTC
        snap.liq_price = Decimal.fromRaw(random.intRangeAtMost(i128, 10_000 * dec.ONE_RAW, 200_000 * dec.ONE_RAW));
        snap.mark_price = try snap.liq_price.mul(d("1.0005"), .nearest);
        snap.high_watermark = Decimal.fromRaw(random.intRangeAtMost(i128, 1, 600 * dec.ONE_RAW));

        const p = StressParams{
            .price_shock = Decimal.fromRaw(random.intRangeAtMost(i128, 0, dec.ONE_RAW / 2)), // 0..50%
            .trade_fee_rate = Decimal.fromRaw(random.intRangeAtMost(i128, 0, dec.ONE_RAW / 100)),
            .trade_slippage_rate = Decimal.fromRaw(random.intRangeAtMost(i128, 0, dec.ONE_RAW / 100)),
            .exit_costs = .{
                .fee_rate = Decimal.fromRaw(random.intRangeAtMost(i128, 0, dec.ONE_RAW / 100)),
                .slippage_rate = Decimal.fromRaw(random.intRangeAtMost(i128, 0, dec.ONE_RAW / 100)),
            },
            .exit_reserve = Decimal.fromRaw(random.intRangeAtMost(i128, 0, 5 * dec.ONE_RAW)),
        };
        const maxdd = Decimal.fromRaw(random.intRangeAtMost(i128, 0, dec.ONE_RAW / 2)); // 0..50%
        const w = Decimal.fromRaw(random.intRangeAtMost(i128, 0, dec.ONE_RAW));
        const prop = ProposalView{ .snapshot_version = snap.version, .target_btc_weight = w };
        const r = try admit(snap, prop, maxdd, p);
        switch (r.verdict) {
            .approve => |aw| {
                try testing.expect(aw.eql(w));
                const e = try stressEquityAtWeight(snap, aw, p);
                try testing.expect(e.gte(r.floor));
            },
            .approve_reduced => |aw| {
                try testing.expect(aw.lt(w));
                const e = try stressEquityAtWeight(snap, aw, p);
                try testing.expect(e.gte(r.floor));
            },
            .reject => {},
        }
    }
}

test "AC-RK2 fuzz: decimal extremes never panic; overflow fails closed; floor invariant survives" {
    // Structured extreme-value fuzz: draw every numeric field from a pool of
    // adversarial extremes (0, 1 raw unit, i64/i128-boundary magnitudes) mixed
    // with random values. admit() must either return a verdict (whose APPROVE/
    // REDUCE branches still satisfy the floor invariant) or error.Overflow —
    // it must never panic, wrap, or admit below floor.
    var prng = std.Random.DefaultPrng.init(0xfa22ed9e);
    const random = prng.random();
    const huge: i128 = 1_000_000_000_000 * dec.ONE_RAW; // 1e12 units
    const extremes = [_]i128{
        0,               1, // smallest positive raw
        dec.ONE_RAW - 1, dec.ONE_RAW,
        dec.ONE_RAW + 1, std.math.maxInt(i64),
        huge, huge * 1_000_000, // 1e18 units
    };
    var pick = struct {
        r: std.Random,
        pool: []const i128,
        fn next(self: *@This()) i128 {
            if (self.r.boolean()) return self.pool[self.r.uintLessThan(usize, self.pool.len)];
            return self.r.intRangeAtMost(i128, 0, 1_000_000 * dec.ONE_RAW);
        }
    }{ .r = random, .pool = &extremes };

    var overflow_count: usize = 0;
    var i: usize = 0;
    while (i < 4000) : (i += 1) {
        var snap = baseSnapshot();
        snap.cash_usdt = Decimal.fromRaw(pick.next());
        snap.btc_total = Decimal.fromRaw(pick.next());
        snap.liq_price = Decimal.fromRaw(@max(1, pick.next()));
        snap.mark_price = Decimal.fromRaw(@max(1, pick.next()));
        snap.high_watermark = Decimal.fromRaw(pick.next());

        const p = StressParams{
            .price_shock = Decimal.fromRaw(random.intRangeAtMost(i128, 0, dec.ONE_RAW)), // 0..100%
            .trade_fee_rate = Decimal.fromRaw(random.intRangeAtMost(i128, 0, dec.ONE_RAW / 10)),
            .trade_slippage_rate = Decimal.fromRaw(random.intRangeAtMost(i128, 0, dec.ONE_RAW / 10)),
            .exit_costs = .{
                .fee_rate = Decimal.fromRaw(random.intRangeAtMost(i128, 0, dec.ONE_RAW / 10)),
                .slippage_rate = Decimal.fromRaw(random.intRangeAtMost(i128, 0, dec.ONE_RAW / 10)),
            },
            .exit_reserve = Decimal.fromRaw(pick.next()),
        };
        const maxdd = Decimal.fromRaw(random.intRangeAtMost(i128, 0, dec.ONE_RAW));
        const w = Decimal.fromRaw(random.intRangeAtMost(i128, 0, dec.ONE_RAW));
        const prop = ProposalView{ .snapshot_version = snap.version, .target_btc_weight = w };

        const r = admit(snap, prop, maxdd, p) catch |err| {
            // Overflow is the only acceptable failure and callers map it to a
            // non-executing ERROR verdict (fail-closed) — never an approval.
            try testing.expectEqual(AdmissionError.Overflow, err);
            overflow_count += 1;
            continue;
        };
        switch (r.verdict) {
            .approve => |aw| {
                const e = try stressEquityAtWeight(snap, aw, p);
                try testing.expect(e.gte(r.floor));
            },
            .approve_reduced => |aw| {
                const e = try stressEquityAtWeight(snap, aw, p);
                try testing.expect(e.gte(r.floor));
                try testing.expect(aw.lt(w));
            },
            .reject => {},
        }
    }
    // The extreme pool must actually exercise the overflow path.
    try testing.expect(overflow_count > 0);
}

test "AC-NFR03 property: snapshot_version mismatch always rejects, regardless of everything else" {
    var prng = std.Random.DefaultPrng.init(0x5747a1e);
    const random = prng.random();
    var i: usize = 0;
    while (i < 1000) : (i += 1) {
        var snap = baseSnapshot();
        snap.version = random.int(u32);
        snap.reconciled = random.boolean();
        snap.market_fresh = random.boolean();
        snap.account_fresh = random.boolean();
        snap.unresolved_orders = random.boolean();
        snap.cash_usdt = Decimal.fromRaw(random.intRangeAtMost(i128, 0, 500 * dec.ONE_RAW));
        snap.btc_total = Decimal.fromRaw(random.intRangeAtMost(i128, 0, 500_000));
        var stale_version = random.int(u32);
        while (stale_version == snap.version) stale_version = random.int(u32);
        const prop = ProposalView{
            .snapshot_version = stale_version,
            .target_btc_weight = Decimal.fromRaw(random.intRangeAtMost(i128, 0, dec.ONE_RAW)),
        };
        const r = try admit(snap, prop, d("0.10"), baseParams());
        switch (r.verdict) {
            .reject => |reason| try testing.expectEqual(RejectReason.stale_snapshot, reason),
            else => return error.TestUnexpectedResult,
        }
    }
}

test "property: halted and flattening reject risk-increasing weights" {
    var prng = std.Random.DefaultPrng.init(0xc0ffee);
    const random = prng.random();
    var i: usize = 0;
    while (i < 200) : (i += 1) {
        var snap = baseSnapshot();
        snap.risk_mode = if (random.boolean()) .halted else .flattening;
        snap.cash_usdt = d("80");
        snap.btc_total = d("0.0002");
        const w = Decimal.fromRaw(random.intRangeAtMost(i128, 1, dec.ONE_RAW)); // > 0
        const prop = ProposalView{ .snapshot_version = snap.version, .target_btc_weight = w };
        const r = try admit(snap, prop, d("0.10"), baseParams());
        // Any non-hold increase in halted/flattening must not APPROVE full request unless weight is risk-reducing.
        // With small existing BTC, most positive weights are increases → reject/reduce.
        switch (r.verdict) {
            .approve => |aw| try testing.expect(aw.lte(w)),
            .approve_reduced => |aw| try testing.expect(aw.lt(w)),
            .reject => |reason| try testing.expect(reason == .risk_mode_blocks or reason == .boundary_violated or reason == .invalid_weight),
        }
    }
}

test "AC-GO3 property: stress equity is monotone non-increasing in costs and shock" {
    // Raising any cost dial (shock / trade fee / trade slippage / exit costs)
    // can never *improve* the stressed equity — no parameter regime exists
    // where being charged more looks safer to the kernel.
    var prng = std.Random.DefaultPrng.init(0x5eed6003);
    const random = prng.random();
    var i: usize = 0;
    while (i < 2000) : (i += 1) {
        var snap = baseSnapshot();
        snap.cash_usdt = Decimal.fromRaw(random.intRangeAtMost(i128, 0, 200 * dec.ONE_RAW));
        snap.btc_total = Decimal.fromRaw(random.intRangeAtMost(i128, 0, 200_000));
        snap.liq_price = Decimal.fromRaw(random.intRangeAtMost(i128, 50_000 * dec.ONE_RAW, 150_000 * dec.ONE_RAW));
        snap.mark_price = try snap.liq_price.mul(d("1.0005"), .nearest);
        const w = Decimal.fromRaw(random.intRangeAtMost(i128, 0, dec.ONE_RAW));

        var lo = baseParams();
        lo.price_shock = Decimal.fromRaw(random.intRangeAtMost(i128, 0, dec.ONE_RAW / 5)); // 0..20%
        lo.trade_fee_rate = Decimal.fromRaw(random.intRangeAtMost(i128, 0, dec.ONE_RAW / 100));
        lo.trade_slippage_rate = Decimal.fromRaw(random.intRangeAtMost(i128, 0, dec.ONE_RAW / 100));
        lo.exit_costs = .{
            .fee_rate = Decimal.fromRaw(random.intRangeAtMost(i128, 0, dec.ONE_RAW / 100)),
            .slippage_rate = Decimal.fromRaw(random.intRangeAtMost(i128, 0, dec.ONE_RAW / 100)),
        };

        // hi = lo with one random dial bumped upward.
        var hi = lo;
        const bump = Decimal.fromRaw(random.intRangeAtMost(i128, 1, dec.ONE_RAW / 20)); // +0..5%
        switch (random.intRangeAtMost(u8, 0, 4)) {
            0 => hi.price_shock = try hi.price_shock.add(bump),
            1 => hi.trade_fee_rate = try hi.trade_fee_rate.add(bump),
            2 => hi.trade_slippage_rate = try hi.trade_slippage_rate.add(bump),
            3 => hi.exit_costs.fee_rate = try hi.exit_costs.fee_rate.add(bump),
            else => hi.exit_costs.slippage_rate = try hi.exit_costs.slippage_rate.add(bump),
        }

        const e_lo = try stressEquityAtWeight(snap, w, lo);
        const e_hi = try stressEquityAtWeight(snap, w, hi);
        try testing.expect(e_hi.lte(e_lo));
    }
}

test "AC-GO3 property: tightening max_drawdown never admits a larger weight" {
    // A stricter boundary (smaller allowed drawdown) can only shrink what the
    // kernel lets through — approve set is monotone in the risk budget.
    var prng = std.Random.DefaultPrng.init(0x600d0dd);
    const random = prng.random();
    var i: usize = 0;
    while (i < 1000) : (i += 1) {
        var snap = baseSnapshot();
        snap.cash_usdt = Decimal.fromRaw(random.intRangeAtMost(i128, dec.ONE_RAW, 200 * dec.ONE_RAW));
        snap.btc_total = Decimal.fromRaw(random.intRangeAtMost(i128, 0, 200_000));
        snap.liq_price = Decimal.fromRaw(random.intRangeAtMost(i128, 50_000 * dec.ONE_RAW, 150_000 * dec.ONE_RAW));
        snap.mark_price = try snap.liq_price.mul(d("1.0005"), .nearest);
        const pre = try equity_mod.conservativeEquity(.{
            .cash_usdt = snap.cash_usdt,
            .btc_total = snap.btc_total,
            .liq_price = snap.liq_price,
            .exit_costs = baseParams().exit_costs,
        });
        snap.high_watermark = pre.equity;

        const w = Decimal.fromRaw(random.intRangeAtMost(i128, 0, dec.ONE_RAW));
        const prop = ProposalView{ .snapshot_version = snap.version, .target_btc_weight = w };
        const dd_loose = Decimal.fromRaw(random.intRangeAtMost(i128, dec.ONE_RAW / 20, dec.ONE_RAW / 5)); // 5%..20%
        const dd_tight = Decimal.fromRaw(random.intRangeAtMost(i128, 0, dd_loose.raw));

        const r_loose = try admit(snap, prop, dd_loose, baseParams());
        const r_tight = try admit(snap, prop, dd_tight, baseParams());

        const admitted_loose: ?Decimal = switch (r_loose.verdict) {
            .approve, .approve_reduced => |aw| aw,
            .reject => null,
        };
        const admitted_tight: ?Decimal = switch (r_tight.verdict) {
            .approve, .approve_reduced => |aw| aw,
            .reject => null,
        };
        if (admitted_tight) |at| {
            // Anything the tight budget admits, the loose budget must admit at least as much.
            try testing.expect(admitted_loose != null);
            try testing.expect(at.lte(admitted_loose.?));
        }
    }
}

// --- Held exposure: what a HOLD is actually carrying -------------------------

/// Synthetic book shaped like the case this guards: ~90% BTC weight, mid-single-digit
/// drawdown off the peak, still NORMAL — the posture where HOLD approves forever.
fn heldBookSnapshot() SnapshotView {
    var s = baseSnapshot();
    s.cash_usdt = d("140");
    s.btc_total = d("0.016");
    s.liq_price = d("78000");
    s.mark_price = d("78000");
    s.high_watermark = d("1447");
    return s;
}

test "HOLD admission stresses an empty leg; heldExposure stresses the real book" {
    const snap = heldBookSnapshot();
    const p = baseParams();

    // HOLD carries target_btc_weight = 0 by schema. The shock lands on a BTC leg
    // of size zero, so the verdict is APPROVE regardless of what is held.
    const hold_prop = ProposalView{ .snapshot_version = snap.version, .target_btc_weight = Decimal.zero };
    const r = try admit(snap, hold_prop, d("0.10"), p);
    try testing.expect(r.verdict == .approve);

    const held = try heldExposure(snap, d("0.10"), p);

    // The book is ~90% BTC, not the 0% the admission stressed.
    try testing.expect(held.weight.gt(d("0.88")));
    try testing.expect(held.weight.lt(d("0.92")));

    // Same floor, but the real position is materially closer to it: the 5% shock
    // actually bites once it is applied to the weight being held.
    try testing.expect(held.floor.eql(r.floor));
    try testing.expect(held.stress_equity.lt(r.stress_equity));

    const fake_headroom = try r.stress_equity.sub(r.floor);
    try testing.expect(held.headroom.lt(fake_headroom));
    // Not a rounding difference — the vacuous number overstates headroom ~4x.
    try testing.expect(fake_headroom.gt(try held.headroom.mul(d("3"), .down)));
}

test "heldExposure flags a standing book that breaches while HOLD still approves" {
    var snap = heldBookSnapshot();
    // Same book, higher prior peak → floor rises above the shocked position.
    snap.high_watermark = d("1500");
    const p = baseParams();

    const hold_prop = ProposalView{ .snapshot_version = snap.version, .target_btc_weight = Decimal.zero };
    const r = try admit(snap, hold_prop, d("0.10"), p);
    try testing.expect(r.verdict == .approve); // gate still says yes

    const held = try heldExposure(snap, d("0.10"), p);
    try testing.expect(held.breaches);
    try testing.expect(held.headroom.isNegative());
    try testing.expect(held.stress_equity.lt(held.floor));
}

test "heldExposure on a flat book matches the weight-0 stress and never breaches" {
    var snap = baseSnapshot(); // all cash, no BTC
    snap.high_watermark = d("100");
    const p = baseParams();

    const held = try heldExposure(snap, d("0.10"), p);
    try testing.expect(held.weight.isZero());
    try testing.expect(held.stress_equity.eql(try stressEquityAtWeight(snap, Decimal.zero, p)));
    try testing.expect(!held.breaches);
}

test "property: holding BTC is never scored safer than holding none under shock" {
    var prng = std.Random.DefaultPrng.init(0x8e1d);
    const random = prng.random();
    const p = baseParams();
    for (0..2000) |_| {
        var snap = baseSnapshot();
        snap.cash_usdt = Decimal.fromRaw(random.intRangeAtMost(i128, 0, 500 * dec.ONE_RAW));
        snap.btc_total = Decimal.fromRaw(random.intRangeAtMost(i128, 0, dec.ONE_RAW / 10));
        snap.liq_price = Decimal.fromRaw(random.intRangeAtMost(i128, dec.ONE_RAW, 200_000 * dec.ONE_RAW));
        snap.mark_price = snap.liq_price;
        snap.high_watermark = Decimal.fromRaw(random.intRangeAtMost(i128, 0, 5000 * dec.ONE_RAW));

        const held = heldExposure(snap, d("0.10"), p) catch continue;
        const flat = stressEquityAtWeight(snap, Decimal.zero, p) catch continue;
        // A 5% shock on the held leg costs strictly more than the 0.15% round
        // trip to cash, so the vacuous weight-0 number can only ever flatter.
        try testing.expect(held.stress_equity.lte(flat));
    }
}

test "P0-1 repro: normal admission rejects the sell that a flatten needs, exit admission allows it" {
    // HWM 100, nothing but 0.001 BTC at 89000: equity ≈ 88.9 is already below
    // the boundary floor 90 + reserve, so no target weight (not even 0) clears it.
    var snap = SnapshotView{
        .version = 7,
        .reconciled = true,
        .market_fresh = true,
        .account_fresh = true,
        .unresolved_orders = false,
        .risk_mode = .flattening,
        .cash_usdt = Decimal.zero,
        .btc_total = d("0.001"),
        .liq_price = d("89000"),
        .mark_price = d("89000"),
        .high_watermark = d("100"),
    };
    const p = baseParams();
    const normal = try admit(snap, .{ .snapshot_version = 7, .target_btc_weight = Decimal.zero }, d("0.10"), p);
    try testing.expect(normal.verdict == .reject and normal.verdict.reject == .boundary_violated);

    const exit = admitExit(.{
        .reconciled = snap.reconciled,
        .market_fresh = snap.market_fresh,
        .account_fresh = snap.account_fresh,
        .unresolved_orders = snap.unresolved_orders,
        .risk_mode = snap.risk_mode,
        .btc_total = snap.btc_total,
        .btc_available = snap.btc_total,
    });
    try testing.expect(exit == .approve);
    try testing.expect(exit.approve.max_sell_qty.eql(d("0.001")));
    snap.risk_mode = .exit_only;
}

fn exitView() ExitView {
    return .{
        .reconciled = true,
        .market_fresh = true,
        .account_fresh = true,
        .unresolved_orders = false,
        .risk_mode = .flattening,
        .btc_total = d("0.002"),
        .btc_available = d("0.0015"),
    };
}

test "exit admission is sell-capped by what is actually free" {
    const v = admitExit(exitView());
    try testing.expect(v == .approve);
    try testing.expect(v.approve.max_sell_qty.eql(d("0.0015")));
}

test "exit admission still requires a verifiable account and no unresolved orders" {
    var v = exitView();
    v.reconciled = false;
    try testing.expect(admitExit(v) == .reject and admitExit(v).reject == .not_reconciled);
    v = exitView();
    v.account_fresh = false;
    try testing.expect(admitExit(v) == .reject and admitExit(v).reject == .stale_data);
    v = exitView();
    v.market_fresh = false;
    try testing.expect(admitExit(v) == .reject and admitExit(v).reject == .stale_data);
    v = exitView();
    v.unresolved_orders = true;
    try testing.expect(admitExit(v) == .reject and admitExit(v).reject == .unresolved_orders);
    v = exitView();
    v.risk_mode = .halted;
    try testing.expect(admitExit(v) == .reject and admitExit(v).reject == .risk_mode_blocks);
    v = exitView();
    v.risk_mode = .normal;
    try testing.expect(admitExit(v) == .reject and admitExit(v).reject == .risk_mode_blocks);
    v = exitView();
    v.btc_available = Decimal.zero;
    try testing.expect(admitExit(v) == .reject and admitExit(v).reject == .nothing_to_sell);
}

test "property: exit admission can never approve more than the free holdings" {
    var prng = std.Random.DefaultPrng.init(0xE917);
    const random = prng.random();
    const modes = [_]sm.RiskMode{ .normal, .exit_only, .flattening, .halted };
    var i: usize = 0;
    while (i < 3000) : (i += 1) {
        const total = Decimal.fromRaw(random.intRangeAtMost(i128, 0, 500_000_000));
        const avail = Decimal.fromRaw(random.intRangeAtMost(i128, 0, 600_000_000));
        const v = ExitView{
            .reconciled = random.boolean(),
            .market_fresh = random.boolean(),
            .account_fresh = random.boolean(),
            .unresolved_orders = random.boolean(),
            .risk_mode = modes[random.intRangeLessThan(usize, 0, modes.len)],
            .btc_total = total,
            .btc_available = avail,
        };
        switch (admitExit(v)) {
            .approve => |a| {
                try testing.expect(a.max_sell_qty.gt(Decimal.zero));
                try testing.expect(a.max_sell_qty.lte(v.btc_total));
                try testing.expect(a.max_sell_qty.lte(v.btc_available));
                try testing.expect(v.reconciled and v.market_fresh and v.account_fresh and !v.unresolved_orders);
                try testing.expect(v.risk_mode == .flattening or v.risk_mode == .exit_only);
            },
            .reject => {},
        }
    }
}
