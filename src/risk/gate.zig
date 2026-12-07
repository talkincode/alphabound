//! Risk Kernel glue shared by the agent path and operator paths: derives the
//! admission view from an engine snapshot and flattens the verdict for
//! journaling. Pure — no I/O; verdict math lives in `admission.zig`.

const std = @import("std");
const dec = @import("../core/decimal.zig");
const state = @import("../core/state.zig");
const config = @import("../config.zig");
const admission = @import("admission.zig");

const Decimal = dec.Decimal;

/// Shadow-path Risk Kernel admission (audit only — never places orders).
pub const ShadowAdmission = struct {
    verdict_txt: []const u8,
    reason_txt: []const u8,
    admitted_weight: Decimal,
    stress_equity: Decimal,
    floor: Decimal,
    recovery_budget: bool = false,

    pub fn approved(self: ShadowAdmission) bool {
        return std.mem.eql(u8, self.verdict_txt, "APPROVE") or std.mem.eql(u8, self.verdict_txt, "REDUCE");
    }
};

pub fn defaultStressParams(cfg: *const config.Config) admission.StressParams {
    return .{
        .price_shock = Decimal.parse("0.05") catch Decimal.zero,
        .trade_fee_rate = cfg.taker_fee_rate,
        .trade_slippage_rate = cfg.slippage_rate,
        .exit_costs = .{ .fee_rate = cfg.taker_fee_rate, .slippage_rate = cfg.slippage_rate },
        // Small absolute reserve so tiny shadow books still exercise the floor path.
        .exit_reserve = Decimal.parse("0.50") catch Decimal.zero,
    };
}

pub fn admissionView(
    snap: state.PortfolioState,
    now_ms: i64,
) admission.SnapshotView {
    return .{
        .version = snap.version,
        .reconciled = snap.reconciled,
        .market_fresh = snap.freshness.marketFresh(now_ms),
        .account_fresh = snap.freshness.accountFresh(now_ms) and !snap.account_projected,
        .unresolved_orders = snap.unresolved_orders or snap.foreign_pending,
        .risk_mode = snap.risk_mode,
        .cash_usdt = snap.cash_usdt,
        .btc_total = snap.btc_total,
        .liq_price = snap.bid_price,
        .mark_price = if (snap.mark_price.gt(Decimal.zero)) snap.mark_price else snap.bid_price,
        .high_watermark = snap.high_watermark,
    };
}

pub fn shadowAdmit(
    snap: state.PortfolioState,
    proposal_snapshot_version: u64,
    target_btc_weight: Decimal,
    cfg: *const config.Config,
    now_ms: i64,
) ShadowAdmission {
    return evaluate(snap, proposal_snapshot_version, target_btc_weight, cfg, defaultStressParams(cfg), now_ms, .standard);
}

/// Agent path: active shock/reserve plus the near-floor voluntary-buy budget.
pub fn shadowAdmitWith(
    snap: state.PortfolioState,
    proposal_snapshot_version: u64,
    target_btc_weight: Decimal,
    cfg: *const config.Config,
    stress: admission.StressParams,
    now_ms: i64,
) ShadowAdmission {
    return evaluate(snap, proposal_snapshot_version, target_btc_weight, cfg, stress, now_ms, .agent);
}

fn evaluate(snap: state.PortfolioState, proposal_snapshot_version: u64, target_btc_weight: Decimal, cfg: *const config.Config, stress: admission.StressParams, now_ms: i64, policy: admission.Policy) ShadowAdmission {
    const view = admissionView(snap, now_ms);
    const prop = admission.ProposalView{
        .snapshot_version = proposal_snapshot_version,
        .target_btc_weight = target_btc_weight,
    };
    const result = admission.admitWithPolicy(view, prop, cfg.max_drawdown, stress, policy) catch {
        return .{
            .verdict_txt = "ERROR",
            .reason_txt = "admission_math_error",
            .admitted_weight = Decimal.zero,
            .stress_equity = Decimal.zero,
            .floor = Decimal.zero,
        };
    };
    return switch (result.verdict) {
        .approve => |w| .{
            .verdict_txt = "APPROVE",
            .reason_txt = if (result.recovery_budget) "recovery_budget" else "ok",
            .recovery_budget = result.recovery_budget,
            .admitted_weight = w,
            .stress_equity = result.stress_equity,
            .floor = result.floor,
        },
        .approve_reduced => |w| .{
            .verdict_txt = "REDUCE",
            .reason_txt = if (result.recovery_budget) "reduced_to_recovery_budget" else "reduced_to_boundary",
            .recovery_budget = result.recovery_budget,
            .admitted_weight = w,
            .stress_equity = result.stress_equity,
            .floor = result.floor,
        },
        .reject => |r| .{
            .verdict_txt = "REJECT",
            .reason_txt = if (result.recovery_budget) "insufficient_recovery_budget" else r.text(),
            .recovery_budget = result.recovery_budget,
            .admitted_weight = Decimal.zero,
            .stress_equity = result.stress_equity,
            .floor = result.floor,
        },
    };
}

pub fn exitView(snap: state.PortfolioState, now_ms: i64) admission.ExitView {
    return .{
        .reconciled = snap.reconciled,
        .market_fresh = snap.freshness.marketFresh(now_ms),
        .account_fresh = snap.freshness.accountFresh(now_ms) and !snap.account_projected,
        // Own ledger only: foreign resting orders cannot cause an oversell (the
        // sell is capped by free BTC) and must not stop a risk-reducing exit.
        .unresolved_orders = snap.unresolved_orders,
        .risk_mode = snap.risk_mode,
        .btc_total = snap.btc_total,
        .btc_available = snap.btc_available,
    };
}

/// Emergency-exit admission for FLATTENING / EXIT_ONLY books (see `admitExit`).
pub fn exitAdmit(snap: state.PortfolioState, now_ms: i64) admission.ExitVerdict {
    return admission.admitExit(exitView(snap, now_ms));
}

test "flat near-floor agent buy can fit but cannot spend the entire loss budget" {
    const D = Decimal;
    var cfg = try config.parse(std.testing.allocator, "");
    defer cfg.deinit();
    const s = state.PortfolioState{
        .version = 1,
        .risk_mode = .normal,
        .reconciled = true,
        .freshness = .{ .market_last_ms = 100, .account_last_ms = 100 },
        .high_watermark = D.fromInt(1000),
        .conservative_equity = D.fromInt(904),
        .cash_usdt = D.fromInt(904),
        .bid_price = D.fromInt(100),
        .mark_price = D.fromInt(100),
    };
    var stress = defaultStressParams(&cfg);
    stress.price_shock = try D.parse("0.10");
    stress.exit_reserve = D.one;
    const r = shadowAdmitWith(s, 1, D.one, &cfg, stress, 100);
    try std.testing.expectEqualStrings("REDUCE", r.verdict_txt);
    // Synthetic HWM floor 900 + reserve 1. Of the remaining 3, keep 1.5.
    try std.testing.expect(r.floor.eql(try D.parse("902.5")));
    try std.testing.expect(r.stress_equity.gte(r.floor));
    try std.testing.expect(r.admitted_weight.gt(try D.parse("0.01")) and r.admitted_weight.lt(try D.parse("0.02")));
}
