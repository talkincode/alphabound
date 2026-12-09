//! Deterministic indicator calculator — the agent's on-demand math tool.
//!
//! The LLM may reply with `{"tool_requests":[...]}` instead of a proposal
//! (one round only). Each request names an indicator, a timeframe and a
//! period; the daemon computes the value locally from exchange candles and
//! feeds the result back as a `market.indicators` observation. The system
//! prescribes no meaning to any indicator — the model chooses what to
//! compute and how to interpret it.
//!
//! All math is pure f64 over candles ordered oldest-first. Same candles +
//! same request → same bytes out (rendered with fixed precision), so the
//! decision context stays replayable.

const std = @import("std");
const okx_rest = @import("../exchange/okx/rest.zig");
const market = @import("market.zig");
const guardrails = @import("../risk/guardrails.zig");

pub const Candle = okx_rest.Candle;

pub const MAX_REQUESTS = 6;
pub const MIN_PERIOD = 2;
pub const MAX_PERIOD = 100;

pub const Kind = enum {
    sma,
    ema,
    rsi,
    atr,
    vol, // realized volatility (stdev of log returns, annualized)
    bollinger,
    range, // donchian range position

    pub fn parse(s: []const u8) ?Kind {
        inline for (@typeInfo(Kind).@"enum".fields) |f| {
            if (std.mem.eql(u8, s, f.name)) return @enumFromInt(f.value);
        }
        return null;
    }

    pub fn text(self: Kind) []const u8 {
        return @tagName(self);
    }
};

/// Whitelisted timeframes (must match OKX bar strings used elsewhere).
pub const bars = [_][]const u8{ "1m", "5m", "15m", "30m", "1H", "4H", "1D" };

pub fn barValid(bar: []const u8) bool {
    for (bars) |b| {
        if (std.mem.eql(u8, b, bar)) return true;
    }
    return false;
}

/// Bars per year for annualizing realized volatility.
fn barsPerYear(bar: []const u8) f64 {
    if (std.mem.eql(u8, bar, "1m")) return 525_600.0;
    if (std.mem.eql(u8, bar, "5m")) return 105_120.0;
    if (std.mem.eql(u8, bar, "15m")) return 35_040.0;
    if (std.mem.eql(u8, bar, "30m")) return 17_520.0;
    if (std.mem.eql(u8, bar, "1H")) return 8_760.0;
    if (std.mem.eql(u8, bar, "4H")) return 2_190.0;
    return 365.0; // 1D
}

/// Regime classification thresholds (deterministic, documented facts).
/// A frame is `trend_up`/`trend_down` when SMA20 has moved by more than
/// `slope_pct` over the last `SLOPE_LOOKBACK` completed bars *and* the last
/// completed close sits on the trend side of SMA20. Failure to establish a
/// trend is `unconfirmed`, NOT evidence of a range. Thresholds are unchanged;
/// independent breakout facts expose moves before a lagging SMA confirms.
pub const SLOPE_LOOKBACK: usize = 5;
pub const TREND_SLOPE_PCT_1D: f64 = 2.0;
pub const TREND_SLOPE_PCT_4H: f64 = 1.0;

pub const Regime = enum {
    unconfirmed,
    trend_up,
    trend_down,

    pub fn text(self: Regime) []const u8 {
        return @tagName(self);
    }
};

/// Pure regime rule shared by structure rendering and tests.
pub fn classifyRegime(close: f64, sma_now: f64, sma_slope_pct: f64, slope_threshold_pct: f64) Regime {
    if (!std.math.isFinite(close) or !std.math.isFinite(sma_now) or
        !std.math.isFinite(sma_slope_pct) or !std.math.isFinite(slope_threshold_pct) or
        close <= 0 or sma_now <= 0 or slope_threshold_pct <= 0) return .unconfirmed;
    if (sma_slope_pct >= slope_threshold_pct and close >= sma_now) return .trend_up;
    if (sma_slope_pct <= -slope_threshold_pct and close <= sma_now) return .trend_down;
    return .unconfirmed;
}

/// Compact HTF structure from venue candles (newest-first, as OKX returns).
/// SMA/range/RSI/slope/ATR use confirmed completed bars only. Breakout facts
/// separately test the latest completed and forming bar against their own
/// PRECEDING full completed windows. A tested candle never moves its target.
/// `broke_prior_*` compatibility fields mean wick excursion, not close
/// confirmation; explicit close/wick-only fields disambiguate. Facts only.
pub fn formatHtfStructure(
    buf: []u8,
    daily_newest_first: []const Candle,
    h4_newest_first: []const Candle,
) error{BufferTooSmall}![]const u8 {
    return formatHtfStructureWithLong(buf, daily_newest_first, h4_newest_first, null);
}

/// `formatHtfStructure` plus a `1D_long` section computed from a longer daily
/// history (`daily_long_newest_first`, up to `LONG_DAILY_MAX` bars). `null`
/// omits the key; an empty or unusable series renders `"1D_long":null`.
pub fn formatHtfStructureWithLong(
    buf: []u8,
    daily_newest_first: []const Candle,
    h4_newest_first: []const Candle,
    daily_long_newest_first: ?[]const Candle,
) error{BufferTooSmall}![]const u8 {
    var w: std.Io.Writer = .fixed(buf);
    w.writeAll("{\"1D\":") catch return error.BufferTooSmall;
    writeBarStructure(&w, daily_newest_first, 20, 14, TREND_SLOPE_PCT_1D) catch return error.BufferTooSmall;
    w.writeAll(",\"4H\":") catch return error.BufferTooSmall;
    writeBarStructure(&w, h4_newest_first, 20, 14, TREND_SLOPE_PCT_4H) catch return error.BufferTooSmall;
    if (daily_long_newest_first) |long| {
        w.writeAll(",\"1D_long\":") catch return error.BufferTooSmall;
        writeLongDailyStructure(&w, long) catch return error.BufferTooSmall;
    }
    w.writeByte('}') catch return error.BufferTooSmall;
    return w.buffered();
}

/// Daily bars fetched for the multi-month view (one OKX request).
pub const LONG_DAILY_MAX: usize = 200;

/// Existing HTF structure lookback window (bars) shared by `writeBarStructure`
/// and `computeFlatReentrySignals` — no new tuned thresholds.
pub const HTF_RANGE_PERIOD: usize = 20;

pub const ReversalStatus = enum {
    confirmed,
    continuation,
    /// 4H recovery established on completed bars (trend_up and close above
    /// SMA20) while 1D is still down or below its SMA20. Sits between a fresh
    /// turn (`confirmed`, only true for a few bars) and daily confirmation
    /// (`continuation`): without it a V-shaped recovery reads `unconfirmed`
    /// for days after the 4H turn has aged out.
    emerging,
    unconfirmed,
    unavailable,

    pub fn text(self: ReversalStatus) []const u8 {
        return @tagName(self);
    }
};

pub const ConsolidationEndStatus = enum {
    breakout_up,
    breakout_down,
    inside_range,
    unavailable,

    pub fn text(self: ConsolidationEndStatus) []const u8 {
        return @tagName(self);
    }
};

pub const BarRegimeEvidence = struct {
    regime: Regime,
    close: f64,
    sma20: f64,
    slope_pct: f64,
    close_above_sma20: bool,
};

pub const FlatReentrySignals = struct {
    reversal_status: ReversalStatus = .unavailable,
    daily: ?BarRegimeEvidence = null,
    h4: ?BarRegimeEvidence = null,
    h4_close_above_prior_high: ?bool = null,

    consolidation_status: ConsolidationEndStatus = .unavailable,
    consolidation_timeframe: ?[]const u8 = null,
    range_high: ?f64 = null,
    range_low: ?f64 = null,
    last_close: ?f64 = null,
};

fn completedWindow(newest_first: []const Candle) []const Candle {
    if (newest_first.len == 0) return &.{};
    const start: usize = if (market.candleConfirmed(newest_first[0]) == true) 0 else 1;
    var end = start;
    while (end < newest_first.len and end - start < 64 and market.candleConfirmed(newest_first[end]) == true) : (end += 1) {}
    return newest_first[start..end];
}

fn barRegimeEvidence(completed_newest_first: []const Candle, slope_threshold_pct: f64) ?BarRegimeEvidence {
    if (completed_newest_first.len < HTF_RANGE_PERIOD + SLOPE_LOOKBACK) return null;
    const close = completed_newest_first[0].close.toF64Lossy();
    var sma: f64 = 0;
    for (completed_newest_first[0..HTF_RANGE_PERIOD]) |c| sma += c.close.toF64Lossy();
    sma /= @as(f64, @floatFromInt(HTF_RANGE_PERIOD));
    var sma_prev: f64 = 0;
    for (completed_newest_first[SLOPE_LOOKBACK .. SLOPE_LOOKBACK + HTF_RANGE_PERIOD]) |c| sma_prev += c.close.toF64Lossy();
    sma_prev /= @as(f64, @floatFromInt(HTF_RANGE_PERIOD));
    const slope_pct = if (sma_prev > 0) (sma - sma_prev) / sma_prev * 100.0 else 0.0;
    const regime = classifyRegime(close, sma, slope_pct, slope_threshold_pct);
    return .{
        .regime = regime,
        .close = close,
        .sma20 = sma,
        .slope_pct = slope_pct,
        .close_above_sma20 = close > sma,
    };
}

fn hadPriorDownState(completed_newest_first: []const Candle, slope_threshold_pct: f64) bool {
    if (completed_newest_first.len < HTF_RANGE_PERIOD + SLOPE_LOOKBACK) return false;
    const prev_close = completed_newest_first[SLOPE_LOOKBACK].close.toF64Lossy();
    var sma_prev: f64 = 0;
    for (completed_newest_first[SLOPE_LOOKBACK .. SLOPE_LOOKBACK + HTF_RANGE_PERIOD]) |c| {
        sma_prev += c.close.toF64Lossy();
    }
    sma_prev /= @as(f64, @floatFromInt(HTF_RANGE_PERIOD));
    if (prev_close < sma_prev) return true;
    if (barRegimeEvidence(completed_newest_first[SLOPE_LOOKBACK..], slope_threshold_pct)) |prev_ev| {
        if (prev_ev.regime == .trend_down) return true;
    }
    return false;
}

/// Deterministic market-structure facts for an all-cash book, derived strictly
/// from completed 1D/4H bars using existing `classifyRegime` / `breakoutAgainst`
/// constants. Advisory facts for model reasoning only — never an order trigger.
pub fn computeFlatReentrySignals(
    daily_newest_first: []const Candle,
    h4_newest_first: []const Candle,
) FlatReentrySignals {
    var out = FlatReentrySignals{};
    const d1_completed = completedWindow(daily_newest_first);
    const h4_completed = completedWindow(h4_newest_first);

    out.daily = barRegimeEvidence(d1_completed, TREND_SLOPE_PCT_1D);
    out.h4 = barRegimeEvidence(h4_completed, TREND_SLOPE_PCT_4H);

    const h4_bo: ?Breakout = if (h4_completed.len > HTF_RANGE_PERIOD)
        breakoutAgainst(h4_completed[0], h4_completed[1..], HTF_RANGE_PERIOD)
    else
        null;
    const d1_bo: ?Breakout = if (d1_completed.len > HTF_RANGE_PERIOD)
        breakoutAgainst(d1_completed[0], d1_completed[1..], HTF_RANGE_PERIOD)
    else
        null;

    if (h4_bo) |b| out.h4_close_above_prior_high = b.close_above;

    const d1_supportive = if (out.daily) |d1| d1.regime != .trend_down and d1.close_above_sma20 else false;
    const h4_supportive = if (out.h4) |h4| h4.regime != .trend_down and h4.close_above_sma20 else false;

    const d1_turned_up = d1_supportive and hadPriorDownState(d1_completed, TREND_SLOPE_PCT_1D);
    const h4_turned_up = h4_supportive and hadPriorDownState(h4_completed, TREND_SLOPE_PCT_4H);

    const h4_prior_ev: ?BarRegimeEvidence = if (h4_completed.len > 1)
        barRegimeEvidence(h4_completed[1..], TREND_SLOPE_PCT_4H)
    else
        null;
    const breakout_confirmed = if (h4_bo) |b|
        b.close_above and (if (h4_prior_ev) |prev| prev.regime != .trend_up else false)
    else
        false;

    if (out.daily == null and out.h4 == null) {
        out.reversal_status = .unavailable;
    } else if (d1_turned_up or h4_turned_up or breakout_confirmed) {
        out.reversal_status = .confirmed;
    } else {
        const structure_supportive = if (out.daily != null and out.h4 != null)
            d1_supportive and h4_supportive
        else
            d1_supportive or h4_supportive;
        const h4_recovery = if (out.h4) |h4| h4.regime == .trend_up and h4.close_above_sma20 else false;
        out.reversal_status = if (structure_supportive)
            .continuation
        else if (h4_recovery and !d1_supportive)
            .emerging
        else
            .unconfirmed;
    }

    if (h4_bo) |b| {
        out.consolidation_timeframe = "4H";
        out.range_high = b.prior_high;
        out.range_low = b.prior_low;
        out.last_close = h4_completed[0].close.toF64Lossy();
        out.consolidation_status = if (b.close_above)
            .breakout_up
        else if (b.close_below)
            .breakout_down
        else
            .inside_range;
    } else if (d1_bo) |b| {
        out.consolidation_timeframe = "1D";
        out.range_high = b.prior_high;
        out.range_low = b.prior_low;
        out.last_close = d1_completed[0].close.toF64Lossy();
        out.consolidation_status = if (b.close_above)
            .breakout_up
        else if (b.close_below)
            .breakout_down
        else
            .inside_range;
    } else {
        out.consolidation_status = .unavailable;
    }

    return out;
}

pub fn formatFlatReentrySignals(buf: []u8, sig: FlatReentrySignals) error{BufferTooSmall}![]const u8 {
    var w: std.Io.Writer = .fixed(buf);
    writeFlatReentrySignals(&w, sig) catch return error.BufferTooSmall;
    return w.buffered();
}

pub fn writeFlatReentrySignals(w: *std.Io.Writer, sig: FlatReentrySignals) !void {
    try w.print("{{\"basis\":\"completed_bars_only\",\"reversal\":{{\"status\":\"{s}\"", .{sig.reversal_status.text()});
    if (sig.daily) |d1| {
        try w.print(
            ",\"1D_regime\":\"{s}\",\"1D_close\":{d:.1},\"1D_sma20\":{d:.1},\"1D_close_above_sma20\":{}",
            .{ d1.regime.text(), d1.close, d1.sma20, d1.close_above_sma20 },
        );
    } else {
        try w.writeAll(",\"1D_regime\":null,\"1D_close\":null,\"1D_sma20\":null,\"1D_close_above_sma20\":null");
    }
    if (sig.h4) |h4| {
        try w.print(
            ",\"4H_regime\":\"{s}\",\"4H_close\":{d:.1},\"4H_sma20\":{d:.1},\"4H_close_above_sma20\":{}",
            .{ h4.regime.text(), h4.close, h4.sma20, h4.close_above_sma20 },
        );
    } else {
        try w.writeAll(",\"4H_regime\":null,\"4H_close\":null,\"4H_sma20\":null,\"4H_close_above_sma20\":null");
    }
    if (sig.h4_close_above_prior_high) |above| {
        try w.print(",\"4H_close_above_prior_high\":{}", .{above});
    } else {
        try w.writeAll(",\"4H_close_above_prior_high\":null");
    }
    try w.print("}},\"consolidation_end\":{{\"status\":\"{s}\"", .{sig.consolidation_status.text()});
    if (sig.consolidation_timeframe) |tf| {
        try w.print(",\"timeframe\":\"{s}\"", .{tf});
    } else {
        try w.writeAll(",\"timeframe\":null");
    }
    if (sig.range_high) |rh| {
        try w.print(",\"range_high\":{d:.1}", .{rh});
    } else {
        try w.writeAll(",\"range_high\":null");
    }
    if (sig.range_low) |rl| {
        try w.print(",\"range_low\":{d:.1}", .{rl});
    } else {
        try w.writeAll(",\"range_low\":null");
    }
    if (sig.last_close) |lc| {
        try w.print(",\"last_close\":{d:.1}", .{lc});
    } else {
        try w.writeAll(",\"last_close\":null");
    }
    try w.writeAll("}}");
}

/// Last completed daily close versus the 50-bar SMA, from newest-first candles.
/// The forming bar is skipped and any unconfirmed/legacy row ends the run, so
/// an unproven series yields an unknown trend (fail-closed for macro sells).
pub fn dailyTrend(newest_first: []const Candle) guardrails.Trend {
    return dailyTrendPeriod(newest_first, guardrails.TREND_MA_PERIOD);
}

/// Daily trend against `period` completed closes. The shipped call is 50.
/// Periods outside 1..=200 stay unknown rather than reading past the buffer.
pub fn dailyTrendPeriod(newest_first: []const Candle, period: usize) guardrails.Trend {
    if (newest_first.len == 0 or period == 0 or period > 200) return .{};
    const start: usize = if (market.candleConfirmed(newest_first[0]) == true) 0 else 1;
    var closes: [200]@TypeOf(newest_first[0].close) = undefined;
    var n: usize = 0;
    var i = start;
    while (i < newest_first.len and n < period and market.candleConfirmed(newest_first[i]) == true) : (i += 1) {
        closes[n] = newest_first[i].close;
        n += 1;
    }
    return guardrails.trendFromClosesPeriod(closes[0..n], period);
}

/// Multi-month daily context: where the latest completed close sits against
/// 50/100/200-day means, trailing returns, the 90-day range, distance from the
/// window high, and 30-day realized volatility. Completed bars only; every
/// field appears only when its full lookback exists. Measurements, not a
/// policy — no regime label is derived here.
fn writeLongDailyStructure(w: *std.Io.Writer, newest_first: []const Candle) !void {
    if (newest_first.len == 0) {
        try w.writeAll("null");
        return;
    }
    const start: usize = if (market.candleConfirmed(newest_first[0]) == true) 0 else 1;
    var end = start;
    while (end < newest_first.len and end - start < LONG_DAILY_MAX and market.candleConfirmed(newest_first[end]) == true) : (end += 1) {}
    const completed = newest_first[start..end];
    const n = completed.len;
    if (n < 2) {
        try w.writeAll("null");
        return;
    }
    var closes_buf: [LONG_DAILY_MAX]f64 = undefined;
    for (0..n) |i| closes_buf[i] = completed[n - 1 - i].close.toF64Lossy(); // oldest first
    const closes = closes_buf[0..n];
    const close = closes[n - 1];
    if (!(close > 0)) {
        try w.writeAll("null");
        return;
    }
    try w.print("{{\"bar\":\"1D\",\"indicator_basis\":\"completed\",\"completed_n\":{d},\"completed_close\":{d:.1}", .{ n, close });

    for ([_]usize{ 50, 100, 200 }) |k| {
        if (n < k) continue;
        const sma = mean(closes[n - k ..]);
        try w.print(",\"sma{d}\":{d:.1},\"close_vs_sma{d}_pct\":{d:.2}", .{ k, sma, k, (close / sma - 1.0) * 100.0 });
    }
    const slope_lookback: usize = 10;
    if (n >= 50 + slope_lookback) {
        const now = mean(closes[n - 50 ..]);
        const prev = mean(closes[n - 50 - slope_lookback .. n - slope_lookback]);
        if (prev > 0) try w.print(",\"sma50_slope10_pct\":{d:.2}", .{(now / prev - 1.0) * 100.0});
    }
    for ([_]usize{ 7, 30, 90, 180 }) |k| {
        if (n <= k) continue;
        const base = closes[n - 1 - k];
        if (base > 0) try w.print(",\"ret_{d}d_pct\":{d:.2}", .{ k, (close / base - 1.0) * 100.0 });
    }
    const range_k: usize = 90;
    if (n >= range_k) {
        var hi: f64 = -std.math.inf(f64);
        var lo: f64 = std.math.inf(f64);
        for (completed[0..range_k]) |c| {
            hi = @max(hi, c.high.toF64Lossy());
            lo = @min(lo, c.low.toF64Lossy());
        }
        const width = hi - lo;
        const pos = if (width > 0) (close - lo) / width else 0.5;
        try w.print(",\"range90_high\":{d:.1},\"range90_low\":{d:.1},\"range90_pos\":{d:.2}", .{ hi, lo, pos });
    }
    var whi: f64 = -std.math.inf(f64);
    var wlo: f64 = std.math.inf(f64);
    for (completed) |c| {
        whi = @max(whi, c.high.toF64Lossy());
        wlo = @min(wlo, c.low.toF64Lossy());
    }
    if (whi > 0) try w.print(",\"window_high\":{d:.1},\"window_low\":{d:.1},\"off_window_high_pct\":{d:.2}", .{ whi, wlo, (close / whi - 1.0) * 100.0 });
    if (n >= 31) try w.print(",\"realized_vol30_ann_pct\":{d:.1}", .{realizedVol(closes, 30, 365.0) * 100.0});
    try w.writeByte('}');
}

/// A full-window breakout comparison. `wick_only_*` means an excursion
/// beyond the boundary with price back inside, NOT a prediction of reversal.
pub const Breakout = struct {
    prior_high: f64,
    prior_low: f64,
    broke_high: bool,
    broke_low: bool,
    close_above: bool,
    close_below: bool,
    wick_only_high: bool,
    wick_only_low: bool,
};

pub fn breakoutAgainst(c: Candle, prior_completed: []const Candle, period: usize) ?Breakout {
    if (period == 0 or prior_completed.len < period) return null;
    var hi: f64 = -std.math.inf(f64);
    var lo: f64 = std.math.inf(f64);
    for (prior_completed[0..period]) |prior| {
        if (market.candleConfirmed(prior) != true) return null;
        hi = @max(hi, prior.high.toF64Lossy());
        lo = @min(lo, prior.low.toF64Lossy());
    }
    const close = c.close.toF64Lossy();
    const broke_high = c.high.toF64Lossy() > hi;
    const broke_low = c.low.toF64Lossy() < lo;
    return .{
        .prior_high = hi,
        .prior_low = lo,
        .broke_high = broke_high,
        .broke_low = broke_low,
        .close_above = close > hi,
        .close_below = close < lo,
        .wick_only_high = broke_high and close <= hi,
        .wick_only_low = broke_low and close >= lo,
    };
}

fn writeBreakoutFields(w: *std.Io.Writer, b: Breakout, period: usize) !void {
    try w.print(
        "\"prior_completed_n\":{d},\"prior_completed_high\":{d:.1},\"prior_completed_low\":{d:.1},\"broke_prior_high\":{},\"broke_prior_low\":{},\"close_above_prior_high\":{},\"close_below_prior_low\":{},\"wick_only_high\":{},\"wick_only_low\":{}",
        .{ period, b.prior_high, b.prior_low, b.broke_high, b.broke_low, b.close_above, b.close_below, b.wick_only_high, b.wick_only_low },
    );
}

fn writeBarStructure(
    w: *std.Io.Writer,
    newest_first: []const Candle,
    range_period: usize,
    rsi_period: usize,
    slope_threshold_pct: f64,
) !void {
    if (newest_first.len == 0) {
        try w.writeAll("null");
        return;
    }
    const last = newest_first[0];
    const confirmed = market.candleConfirmed(last);
    const basis: []const u8 = if (confirmed) |yes| (if (yes) "completed" else "forming") else "unknown";
    const start: usize = if (confirmed == true) 0 else 1;
    var end = start;
    // Never jump over an unknown/unconfirmed historical row to synthesize a
    // continuous completed window. Admission separately checks timestamps.
    while (end < newest_first.len and end - start < 64 and market.candleConfirmed(newest_first[end]) == true) : (end += 1) {}
    const completed = newest_first[start..end];
    const n = completed.len;
    var oldest: [64]Candle = undefined;
    for (0..n) |i| oldest[i] = completed[n - 1 - i];
    const cs = oldest[0..n];
    try w.print("{{\"n\":{d},\"close\":{d:.1},\"latest_basis\":\"{s}\",\"indicator_basis\":\"completed\",\"completed_n\":{d}", .{ newest_first.len, last.close.toF64Lossy(), basis, n });

    // Top-level compatibility breakout fields always describe the newest
    // candle, with its basis explicit. Never use a partial lookback as 20 bars.
    const latest_prior = if (confirmed == true) completed[1..] else completed;
    if (confirmed != null) {
        if (breakoutAgainst(last, latest_prior, range_period)) |b| {
            try w.writeByte(',');
            try writeBreakoutFields(w, b, range_period);
        }
    }
    try w.writeAll(",\"latest_completed_breakout\":");
    if (n > range_period) {
        const b = breakoutAgainst(completed[0], completed[1..], range_period).?;
        try w.print("{{\"ts_ms\":{d},\"close\":{d:.1},", .{ completed[0].ts_ms, completed[0].close.toF64Lossy() });
        try writeBreakoutFields(w, b, range_period);
        try w.writeByte('}');
    } else try w.writeAll("null");
    try w.writeAll(",\"forming_breakout\":");
    if (confirmed == false and n >= range_period) {
        const b = breakoutAgainst(last, completed, range_period).?;
        try w.print("{{\"ts_ms\":{d},\"close\":{d:.1},", .{ last.ts_ms, last.close.toF64Lossy() });
        try writeBreakoutFields(w, b, range_period);
        try w.writeByte('}');
    } else try w.writeAll("null");

    if (n == 0) {
        try w.writeByte('}');
        return;
    }
    const close = completed[0].close.toF64Lossy();
    try w.print(",\"completed_close\":{d:.1}", .{close});
    if (n >= range_period) {
        const window = cs[n - range_period ..];
        var sma: f64 = 0;
        var hi: f64 = -std.math.inf(f64);
        var lo: f64 = std.math.inf(f64);
        for (window) |c| {
            sma += c.close.toF64Lossy();
            hi = @max(hi, c.high.toF64Lossy());
            lo = @min(lo, c.low.toF64Lossy());
        }
        sma /= @as(f64, @floatFromInt(range_period));
        const width = hi - lo;
        const pos = if (width > 0) (close - lo) / width else 0.5;
        const width_pct = if (close > 0) width / close * 100.0 else 0.0;
        try w.print(
            ",\"sma{d}\":{d:.1},\"range{d}_high\":{d:.1},\"range{d}_low\":{d:.1},\"range{d}_pos\":{d:.2},\"range{d}_width_pct\":{d:.2}",
            .{ range_period, sma, range_period, hi, range_period, lo, range_period, pos, range_period, width_pct },
        );
        if (n >= range_period + SLOPE_LOOKBACK) {
            const prev_window = cs[n - range_period - SLOPE_LOOKBACK .. n - SLOPE_LOOKBACK];
            var sma_prev: f64 = 0;
            for (prev_window) |c| sma_prev += c.close.toF64Lossy();
            sma_prev /= @as(f64, @floatFromInt(range_period));
            const slope_pct = if (sma_prev > 0) (sma - sma_prev) / sma_prev * 100.0 else 0.0;
            const regime = classifyRegime(close, sma, slope_pct, slope_threshold_pct);
            try w.print(
                ",\"sma{d}_slope_pct\":{d:.2},\"regime\":\"{s}\"",
                .{ range_period, slope_pct, regime.text() },
            );
        }
    }
    if (n >= rsi_period * 3) {
        var closes_buf: [64]f64 = undefined;
        for (cs, 0..) |c, i| closes_buf[i] = c.close.toF64Lossy();
        try w.print(",\"rsi{d}\":{d:.1}", .{ rsi_period, rsi(closes_buf[0..n], rsi_period) });
    }
    if (n > rsi_period) {
        const a = atr(cs, rsi_period);
        const atr_pct = if (close > 0) a / close * 100.0 else 0.0;
        try w.print(",\"atr{d}_pct\":{d:.2}", .{ rsi_period, atr_pct });
    }
    try w.writeByte('}');
}

pub const Request = struct {
    kind: Kind,
    bar: []const u8, // slice into caller-provided backing
    period: usize,
};

pub const ParseError = error{
    NotToolRequest,
    TooManyRequests,
    BadRequest,
    BufferTooSmall,
};

/// Detect + parse a `{"tool_requests":[...]}` reply. Returns request count,
/// or error.NotToolRequest when the key is absent (caller then treats the
/// reply as a Decision Proposal). Bar strings are copied into `backing`.
pub fn parseRequests(
    gpa: std.mem.Allocator,
    json_slice: []const u8,
    backing: []u8,
    out: []Request,
) ParseError!usize {
    const parsed = std.json.parseFromSlice(std.json.Value, gpa, json_slice, .{}) catch
        return error.NotToolRequest;
    defer parsed.deinit();
    if (parsed.value != .object) return error.NotToolRequest;
    const arr_v = parsed.value.object.get("tool_requests") orelse return error.NotToolRequest;
    if (arr_v != .array) return error.BadRequest;
    const items = arr_v.array.items;
    if (items.len == 0) return error.BadRequest;
    if (items.len > MAX_REQUESTS or items.len > out.len) return error.TooManyRequests;

    var off: usize = 0;
    for (items, 0..) |item, i| {
        if (item != .object) return error.BadRequest;
        const obj = item.object;
        const name_v = obj.get("name") orelse return error.BadRequest;
        if (name_v != .string) return error.BadRequest;
        const kind = Kind.parse(name_v.string) orelse return error.BadRequest;
        const bar_v = obj.get("bar") orelse return error.BadRequest;
        if (bar_v != .string) return error.BadRequest;
        if (!barValid(bar_v.string)) return error.BadRequest;
        var period: usize = defaultPeriod(kind);
        if (obj.get("period")) |p| {
            if (p != .integer) return error.BadRequest;
            if (p.integer < MIN_PERIOD or p.integer > MAX_PERIOD) return error.BadRequest;
            period = @intCast(p.integer);
        }
        if (off + bar_v.string.len > backing.len) return error.BufferTooSmall;
        const bar_copy = backing[off .. off + bar_v.string.len];
        @memcpy(@constCast(bar_copy), bar_v.string);
        off += bar_v.string.len;
        out[i] = .{ .kind = kind, .bar = bar_copy, .period = period };
    }
    return items.len;
}

pub fn defaultPeriod(kind: Kind) usize {
    return switch (kind) {
        .sma, .ema, .bollinger, .range => 20,
        .rsi, .atr => 14,
        .vol => 30,
    };
}

/// Candles needed to compute a request with a warm-up margin.
pub fn candlesNeeded(req: Request) usize {
    return switch (req.kind) {
        .sma, .bollinger, .range => req.period + 1,
        .ema, .rsi, .atr => req.period * 3, // seeded recursions want warm-up
        .vol => req.period + 2,
    };
}

pub const ComputeError = error{InsufficientData};

/// Compute one indicator over candles ordered OLDEST-FIRST. Unlike stable
/// HTF structure, on-demand values may include the live bar; their basis is
/// explicit. Unknown confirmation/history holes cannot produce a value.
pub fn compute(w: *std.Io.Writer, req: Request, candles: []const Candle) (ComputeError || std.Io.Writer.Error)!void {
    const n = candles.len;
    if (n < candlesNeeded(req) or n < 2) return error.InsufficientData;

    var closes_buf: [512]f64 = undefined;
    if (n > closes_buf.len) return error.InsufficientData;
    for (candles, 0..) |c, i| closes_buf[i] = c.close.toF64Lossy();
    const closes = closes_buf[0..n];
    const last_close = closes[n - 1];
    for (candles, 0..) |c, i| {
        const confirmed = market.candleConfirmed(c) orelse return error.InsufficientData;
        if (!confirmed and i != n - 1) return error.InsufficientData;
    }
    try head(w, req);
    try w.print("\"basis\":\"{s}\",\"latest_ts_ms\":{d},", .{
        if (market.candleConfirmed(candles[n - 1]) == true) @as([]const u8, "completed") else "includes_forming",
        candles[n - 1].ts_ms,
    });

    switch (req.kind) {
        .sma => {
            const v = mean(closes[n - req.period ..]);
            try w.print("\"value\":{d:.2},\"close\":{d:.2}}}", .{ v, last_close });
        },
        .ema => {
            const v = ema(closes, req.period);
            try w.print("\"value\":{d:.2},\"close\":{d:.2}}}", .{ v, last_close });
        },
        .rsi => {
            const v = rsi(closes, req.period);
            try w.print("\"value\":{d:.1}}}", .{v});
        },
        .atr => {
            const v = atr(candles, req.period);
            try w.print("\"value\":{d:.2},\"pct_of_close\":{d:.3}}}", .{ v, 100.0 * v / last_close });
        },
        .vol => {
            const v = realizedVol(closes, req.period, barsPerYear(req.bar));
            try w.print("\"annualized_pct\":{d:.1}}}", .{v * 100.0});
        },
        .bollinger => {
            const window = closes[n - req.period ..];
            const mid = mean(window);
            const sd = stdev(window, mid);
            const upper = mid + 2.0 * sd;
            const lower = mid - 2.0 * sd;
            const width = upper - lower;
            const pos = if (width > 0) (last_close - lower) / width else 0.5;
            try w.print(
                "\"mid\":{d:.2},\"upper\":{d:.2},\"lower\":{d:.2},\"pos\":{d:.2},\"width_pct\":{d:.2}}}",
                .{ mid, upper, lower, pos, 100.0 * width / mid },
            );
        },
        .range => {
            var hi: f64 = -std.math.inf(f64);
            var lo: f64 = std.math.inf(f64);
            for (candles[n - req.period ..]) |c| {
                hi = @max(hi, c.high.toF64Lossy());
                lo = @min(lo, c.low.toF64Lossy());
            }
            const width = hi - lo;
            const pos = if (width > 0) (last_close - lo) / width else 0.5;
            try w.print("\"high\":{d:.2},\"low\":{d:.2},\"pos\":{d:.2},\"window_includes_latest\":true,", .{ hi, lo, pos });
            const b = breakoutAgainst(candles[n - 1], candles[n - req.period - 1 .. n - 1], req.period).?;
            try writeBreakoutFields(w, b, req.period);
            try w.writeByte('}');
        },
    }
}

fn head(w: *std.Io.Writer, req: Request) std.Io.Writer.Error!void {
    try w.print("{{\"name\":\"{s}\",\"bar\":\"{s}\",\"period\":{d},", .{ req.kind.text(), req.bar, req.period });
}

/// One error entry so the model sees why a request produced no value.
pub fn writeError(w: *std.Io.Writer, req: Request, reason: []const u8) std.Io.Writer.Error!void {
    try head(w, req);
    try w.print("\"error\":\"{s}\"}}", .{reason});
}

// --- math (all slices oldest-first) ---------------------------------------

fn mean(xs: []const f64) f64 {
    var s: f64 = 0;
    for (xs) |x| s += x;
    return s / @as(f64, @floatFromInt(xs.len));
}

fn stdev(xs: []const f64, mu: f64) f64 {
    if (xs.len < 2) return 0;
    var s: f64 = 0;
    for (xs) |x| s += (x - mu) * (x - mu);
    return @sqrt(s / @as(f64, @floatFromInt(xs.len - 1)));
}

fn ema(closes: []const f64, period: usize) f64 {
    const k = 2.0 / (@as(f64, @floatFromInt(period)) + 1.0);
    var v = mean(closes[0..period]); // SMA seed
    for (closes[period..]) |c| v = c * k + v * (1.0 - k);
    return v;
}

/// Wilder RSI.
fn rsi(closes: []const f64, period: usize) f64 {
    var gain: f64 = 0;
    var loss: f64 = 0;
    var i: usize = 1;
    while (i <= period) : (i += 1) {
        const d = closes[i] - closes[i - 1];
        if (d > 0) gain += d else loss -= d;
    }
    var avg_gain = gain / @as(f64, @floatFromInt(period));
    var avg_loss = loss / @as(f64, @floatFromInt(period));
    const p: f64 = @floatFromInt(period);
    while (i < closes.len) : (i += 1) {
        const d = closes[i] - closes[i - 1];
        const g = if (d > 0) d else 0;
        const l = if (d < 0) -d else 0;
        avg_gain = (avg_gain * (p - 1) + g) / p;
        avg_loss = (avg_loss * (p - 1) + l) / p;
    }
    if (avg_loss == 0) return 100.0;
    const rs = avg_gain / avg_loss;
    return 100.0 - 100.0 / (1.0 + rs);
}

/// Wilder ATR.
fn atr(candles: []const Candle, period: usize) f64 {
    var v: f64 = 0;
    var i: usize = 1;
    // seed: simple mean of first `period` true ranges
    while (i <= period) : (i += 1) {
        v += trueRange(candles[i], candles[i - 1]);
    }
    v /= @as(f64, @floatFromInt(period));
    const p: f64 = @floatFromInt(period);
    while (i < candles.len) : (i += 1) {
        v = (v * (p - 1) + trueRange(candles[i], candles[i - 1])) / p;
    }
    return v;
}

fn trueRange(c: Candle, prev: Candle) f64 {
    const h = c.high.toF64Lossy();
    const l = c.low.toF64Lossy();
    const pc = prev.close.toF64Lossy();
    return @max(h - l, @max(@abs(h - pc), @abs(l - pc)));
}

/// Annualized stdev of the last `period` log returns.
fn realizedVol(closes: []const f64, period: usize, per_year: f64) f64 {
    const n = closes.len;
    var rets_buf: [512]f64 = undefined;
    var cnt: usize = 0;
    var i = n - period;
    while (i < n) : (i += 1) {
        if (closes[i - 1] <= 0 or closes[i] <= 0) continue;
        rets_buf[cnt] = @log(closes[i] / closes[i - 1]);
        cnt += 1;
    }
    if (cnt < 2) return 0;
    const rets = rets_buf[0..cnt];
    const mu = mean(rets);
    return stdev(rets, mu) * @sqrt(per_year);
}

// ---------------------------------------------------------------------------

const testing = std.testing;
const Decimal = @import("../core/decimal.zig").Decimal;

fn mkCandle(o: f64, h: f64, l: f64, c: f64) Candle {
    var buf: [64]u8 = undefined;
    return .{
        .ts_ms = 0,
        .open = parseF(&buf, o),
        .high = parseF(&buf, h),
        .low = parseF(&buf, l),
        .close = parseF(&buf, c),
        .vol = Decimal.zero,
        .confirmed = true,
    };
}

fn parseF(buf: []u8, v: f64) Decimal {
    const s = std.fmt.bufPrint(buf, "{d:.4}", .{v}) catch unreachable;
    return Decimal.parse(s) catch unreachable;
}

test "dailyTrend skips the forming bar and needs 50 confirmed closes" {
    var series: [52]Candle = undefined;
    for (&series, 0..) |*b, i| b.* = mkCandle(100, 100, 100, if (i == 0) 10 else 100);
    series[0].confirmed = false; // forming bar must not leak into the SMA or the close
    series[1] = mkCandle(90, 90, 90, 90);
    const t = dailyTrend(&series);
    try testing.expect(t.known);
    try testing.expect(t.broken()); // 90 < SMA of 50 closes (one 90, 49 x 100)
    try testing.expect(t.daily_close.eql(Decimal.parse("90") catch unreachable));

    try testing.expect(!dailyTrend(series[0..50]).known); // forming bar + 49 completed
    series[10].confirmed = null; // an unproven row ends the run
    try testing.expect(!dailyTrend(&series).known);
    try testing.expect(!dailyTrend(&.{}).known);
}

test "rsi on known series matches reference" {
    // Classic Wilder example-style series: steady gains → RSI near 100.
    var candles: [50]Candle = undefined;
    for (0..50) |i| {
        const px = 100.0 + @as(f64, @floatFromInt(i));
        candles[i] = mkCandle(px, px + 1, px - 1, px);
    }
    var buf: [256]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try compute(&w, .{ .kind = .rsi, .bar = "1H", .period = 14 }, &candles);
    try testing.expect(std.mem.indexOf(u8, w.buffered(), "\"value\":100.0") != null);

    // Alternating up/down of equal size → RSI ≈ 50.
    var candles2: [60]Candle = undefined;
    for (0..60) |i| {
        const px: f64 = if (i % 2 == 0) 100.0 else 101.0;
        candles2[i] = mkCandle(px, px + 1, px - 1, px);
    }
    var w2: std.Io.Writer = .fixed(&buf);
    try compute(&w2, .{ .kind = .rsi, .bar = "1H", .period = 14 }, &candles2);
    const out = w2.buffered();
    try testing.expect(std.mem.indexOf(u8, out, "\"name\":\"rsi\"") != null);
    // parse value and assert 45..55
    const key = "\"value\":";
    const vi = std.mem.indexOf(u8, out, key).? + key.len;
    const ve = std.mem.indexOfScalarPos(u8, out, vi, '}').?;
    const v = try std.fmt.parseFloat(f64, out[vi..ve]);
    try testing.expect(v > 45.0 and v < 55.0);
}

test "sma and ema of constant series equal the constant" {
    var candles: [64]Candle = undefined;
    for (0..64) |i| candles[i] = mkCandle(50, 51, 49, 50);
    var buf: [256]u8 = undefined;

    var w: std.Io.Writer = .fixed(&buf);
    try compute(&w, .{ .kind = .sma, .bar = "4H", .period = 20 }, &candles);
    try testing.expect(std.mem.indexOf(u8, w.buffered(), "\"value\":50.00") != null);

    var w2: std.Io.Writer = .fixed(&buf);
    try compute(&w2, .{ .kind = .ema, .bar = "4H", .period = 20 }, &candles);
    try testing.expect(std.mem.indexOf(u8, w2.buffered(), "\"value\":50.00") != null);
}

test "atr of fixed-range candles equals the range" {
    var candles: [50]Candle = undefined;
    for (0..50) |i| candles[i] = mkCandle(100, 102, 98, 100); // TR = 4 every bar
    var buf: [256]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try compute(&w, .{ .kind = .atr, .bar = "1D", .period = 14 }, &candles);
    try testing.expect(std.mem.indexOf(u8, w.buffered(), "\"value\":4.00") != null);
}

test "bollinger and range position at top of band" {
    var candles: [30]Candle = undefined;
    for (0..30) |i| {
        const px = 100.0 + @as(f64, @floatFromInt(i)) * 0.5;
        candles[i] = mkCandle(px, px + 0.5, px - 0.5, px);
    }
    var buf: [512]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try compute(&w, .{ .kind = .bollinger, .bar = "1H", .period = 20 }, &candles);
    try testing.expect(std.mem.indexOf(u8, w.buffered(), "\"pos\":") != null);

    var w2: std.Io.Writer = .fixed(&buf);
    try compute(&w2, .{ .kind = .range, .bar = "1H", .period = 20 }, &candles);
    // Uptrend close sits near the top of the donchian range.
    try testing.expect(std.mem.indexOf(u8, w2.buffered(), "\"pos\":0.95") != null);
}

test "vol of constant series is zero" {
    var candles: [40]Candle = undefined;
    for (0..40) |i| candles[i] = mkCandle(50, 50, 50, 50);
    var buf: [256]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try compute(&w, .{ .kind = .vol, .bar = "1D", .period = 30 }, &candles);
    try testing.expect(std.mem.indexOf(u8, w.buffered(), "\"annualized_pct\":0.0") != null);
}

test "insufficient data errors instead of fabricating" {
    var candles: [5]Candle = undefined;
    for (0..5) |i| candles[i] = mkCandle(50, 51, 49, 50);
    var buf: [128]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try testing.expectError(error.InsufficientData, compute(&w, .{ .kind = .rsi, .bar = "1H", .period = 14 }, &candles));
}

test "parseRequests: valid batch, defaults, and rejections" {
    const gpa = testing.allocator;
    var backing: [128]u8 = undefined;
    var reqs: [MAX_REQUESTS]Request = undefined;

    const ok_json =
        \\{"tool_requests":[{"name":"rsi","bar":"4H","period":14},{"name":"atr","bar":"1D"}]}
    ;
    const n = try parseRequests(gpa, ok_json, &backing, &reqs);
    try testing.expectEqual(@as(usize, 2), n);
    try testing.expectEqual(Kind.rsi, reqs[0].kind);
    try testing.expectEqualStrings("4H", reqs[0].bar);
    try testing.expectEqual(@as(usize, 14), reqs[0].period);
    try testing.expectEqual(@as(usize, defaultPeriod(.atr)), reqs[1].period);

    // Not a tool request → caller falls through to proposal parsing.
    try testing.expectError(error.NotToolRequest, parseRequests(gpa, "{\"action\":\"HOLD\"}", &backing, &reqs));
    // Unknown indicator / bad bar / bad period rejected.
    try testing.expectError(error.BadRequest, parseRequests(gpa, "{\"tool_requests\":[{\"name\":\"macd\",\"bar\":\"1H\"}]}", &backing, &reqs));
    try testing.expectError(error.BadRequest, parseRequests(gpa, "{\"tool_requests\":[{\"name\":\"rsi\",\"bar\":\"3m\"}]}", &backing, &reqs));
    try testing.expectError(error.BadRequest, parseRequests(gpa, "{\"tool_requests\":[{\"name\":\"rsi\",\"bar\":\"1H\",\"period\":500}]}", &backing, &reqs));
    // Too many requests bounded.
    const many =
        \\{"tool_requests":[{"name":"rsi","bar":"1H"},{"name":"rsi","bar":"4H"},{"name":"rsi","bar":"1D"},{"name":"atr","bar":"1H"},{"name":"atr","bar":"4H"},{"name":"atr","bar":"1D"},{"name":"sma","bar":"1H"}]}
    ;
    try testing.expectError(error.TooManyRequests, parseRequests(gpa, many, &backing, &reqs));
    try testing.expect(barValid("30m"));
}

test "formatHtfStructure flags a daily breakout vs prior completed high" {
    var daily: [24]Candle = undefined;
    for (0..23) |i| {
        const px = 64000.0 + @as(f64, @floatFromInt(i)) * 10.0;
        daily[23 - i] = mkCandle(px, px + 50, px - 50, px); // newest-first
    }
    // Forming bar breaks the prior 20-completed high (~64220+50).
    daily[0] = mkCandle(65000, 70000, 64800, 68680);
    daily[0].confirmed = false;

    var h4: [24]Candle = undefined;
    for (0..24) |i| {
        const px = 65000.0;
        h4[i] = mkCandle(px, px + 20, px - 20, px);
    }

    var buf: [4096]u8 = undefined;
    const s = try formatHtfStructure(&buf, &daily, &h4);
    try testing.expect(std.mem.indexOf(u8, s, "\"broke_prior_high\":true") != null);
    try testing.expect(std.mem.indexOf(u8, s, "\"1D\":{") != null);
    try testing.expect(std.mem.indexOf(u8, s, "\"4H\":{") != null);
    try testing.expect(std.mem.indexOf(u8, s, "\"sma20\":") != null);
}

test "structure labels a flat SMA as unconfirmed and a rising SMA as trend_up" {
    var flat: [30]Candle = undefined;
    for (0..30) |i| flat[i] = mkCandle(70000, 70100, 69900, 70000);
    var buf: [4096]u8 = undefined;
    const s_flat = try formatHtfStructure(&buf, &flat, &flat);
    try testing.expect(std.mem.indexOf(u8, s_flat, "\"regime\":\"unconfirmed\"") != null);
    try testing.expect(std.mem.indexOf(u8, s_flat, "\"range20_width_pct\":") != null);
    try testing.expect(std.mem.indexOf(u8, s_flat, "\"atr14_pct\":") != null);
    try testing.expect(std.mem.indexOf(u8, s_flat, "\"broke_prior_low\":false") != null);

    var up: [30]Candle = undefined;
    for (0..30) |i| {
        const px = 60000.0 * std.math.pow(f64, 1.01, @as(f64, @floatFromInt(i)));
        up[29 - i] = mkCandle(px, px * 1.002, px * 0.998, px);
    }
    var buf2: [4096]u8 = undefined;
    const s_up = try formatHtfStructure(&buf2, &up, &up);
    try testing.expect(std.mem.indexOf(u8, s_up, "\"regime\":\"trend_up\"") != null);

    var down: [30]Candle = undefined;
    for (0..30) |i| {
        const px = 90000.0 * std.math.pow(f64, 0.99, @as(f64, @floatFromInt(i)));
        down[29 - i] = mkCandle(px, px * 1.002, px * 0.998, px);
    }
    var buf3: [4096]u8 = undefined;
    const s_down = try formatHtfStructure(&buf3, &down, &down);
    try testing.expect(std.mem.indexOf(u8, s_down, "\"regime\":\"trend_down\"") != null);
    try testing.expect(std.mem.indexOf(u8, s_down, "\"broke_prior_low\":true") != null);
}

test "classifyRegime requires both slope and side of SMA" {
    try testing.expectEqual(Regime.trend_up, classifyRegime(100, 95, 3.0, 2.0));
    try testing.expectEqual(Regime.unconfirmed, classifyRegime(90, 95, 3.0, 2.0));
    try testing.expectEqual(Regime.trend_down, classifyRegime(90, 95, -3.0, 2.0));
    try testing.expectEqual(Regime.unconfirmed, classifyRegime(100, 95, 1.0, 2.0));
}

test "fresh completed breakout remains visible while SMA trend is unconfirmed" {
    for ([_]bool{ true, false }) |up| {
        var candles: [32]Candle = undefined;
        for (&candles) |*c| c.* = mkCandle(100, 101, 99, 100);
        candles[1] = if (up) mkCandle(100, 103, 99, 102) else mkCandle(100, 101, 97, 98);
        candles[0] = if (up) mkCandle(102, 110, 101, 104) else mkCandle(98, 99, 90, 96);
        candles[0].confirmed = false;
        var buf: [4096]u8 = undefined;
        const text = try formatHtfStructure(&buf, &candles, &.{});
        const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, text, .{});
        defer parsed.deinit();
        const daily = parsed.value.object.get("1D").?.object;
        try testing.expectEqualStrings("unconfirmed", daily.get("regime").?.string);
        try testing.expectEqualStrings("completed", daily.get("indicator_basis").?.string);
        try testing.expectEqualStrings("forming", daily.get("latest_basis").?.string);
        // Forming extreme is excluded from SMA/range and the completed
        // breakout target. Each candle compares to a fixed preceding window.
        const completed = daily.get("latest_completed_breakout").?.object;
        const forming = daily.get("forming_breakout").?.object;
        const bound = if (up) "prior_completed_high" else "prior_completed_low";
        try testing.expectApproxEqAbs(if (up) @as(f64, 101) else 99, completed.get(bound).?.float, 0.01);
        try testing.expectApproxEqAbs(if (up) @as(f64, 103) else 97, forming.get(bound).?.float, 0.01);
        try testing.expect(completed.get(if (up) "close_above_prior_high" else "close_below_prior_low").?.bool);
        try testing.expect(forming.get(if (up) "close_above_prior_high" else "close_below_prior_low").?.bool);
        try testing.expect(!completed.get(if (up) "wick_only_high" else "wick_only_low").?.bool);
        try testing.expectApproxEqAbs(if (up) @as(f64, 103) else 97, daily.get(if (up) "range20_high" else "range20_low").?.float, 0.01);
    }
}

test "wick excursion is not close confirmation and uses strict symmetric boundaries" {
    var prior: [20]Candle = undefined;
    for (&prior) |*c| c.* = mkCandle(100, 101, 99, 100);
    const both = breakoutAgainst(mkCandle(100, 105, 95, 100), &prior, 20).?;
    try testing.expect(both.broke_high and both.broke_low);
    try testing.expect(both.wick_only_high and both.wick_only_low);
    try testing.expect(!both.close_above and !both.close_below);
    const equal = breakoutAgainst(mkCandle(100, 101, 99, 101), &prior, 20).?;
    try testing.expect(!equal.broke_high and !equal.close_above);
    try testing.expect(!equal.broke_low and !equal.close_below);
    try testing.expect(breakoutAgainst(prior[0], prior[0..19], 20) == null);
    prior[5].confirmed = false;
    try testing.expect(breakoutAgainst(prior[0], &prior, 20) == null);
}

test "forming wick cannot rewrite completed indicators or become a confirmed breakout" {
    var candles: [46]Candle = undefined;
    for (&candles) |*c| c.* = mkCandle(100, 101, 99, 100);
    candles[0] = mkCandle(100, 150, 50, 100);
    candles[0].confirmed = false;
    var buf: [4096]u8 = undefined;
    const text = try formatHtfStructure(&buf, &candles, &.{});
    const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, text, .{});
    defer parsed.deinit();
    const daily = parsed.value.object.get("1D").?.object;
    try testing.expectApproxEqAbs(@as(f64, 100), daily.get("sma20").?.float, 0.01);
    try testing.expectApproxEqAbs(@as(f64, 101), daily.get("range20_high").?.float, 0.01);
    try testing.expectApproxEqAbs(@as(f64, 99), daily.get("range20_low").?.float, 0.01);
    try testing.expectEqualStrings("unconfirmed", daily.get("regime").?.string);
    const b = daily.get("forming_breakout").?.object;
    try testing.expect(b.get("wick_only_high").?.bool and b.get("wick_only_low").?.bool);
    try testing.expect(!b.get("close_above_prior_high").?.bool and !b.get("close_below_prior_low").?.bool);
    const completed = daily.get("latest_completed_breakout").?.object;
    try testing.expect(!completed.get("broke_prior_high").?.bool and !completed.get("broke_prior_low").?.bool);
}

test "empty short and unknown confirmation series never fabricate structure" {
    var buf: [4096]u8 = undefined;
    try testing.expectEqualStrings("{\"1D\":null,\"4H\":null}", try formatHtfStructure(&buf, &.{}, &.{}));
    var candles = [_]Candle{mkCandle(100, 101, 99, 100)} ** 20;
    for ([_]usize{ 1, 19, 20 }) |count| {
        const text = try formatHtfStructure(&buf, candles[0..count], &.{});
        const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, text, .{});
        defer parsed.deinit();
        const daily = parsed.value.object.get("1D").?.object;
        try testing.expect(daily.get("regime") == null);
        try testing.expect(daily.get("broke_prior_high") == null);
        try testing.expect(daily.get("latest_completed_breakout").? == .null);
        try testing.expect(daily.get("forming_breakout").? == .null);
    }
    for (&candles) |*c| c.confirmed = null;
    const text = try formatHtfStructure(&buf, &candles, &.{});
    const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, text, .{});
    defer parsed.deinit();
    const daily = parsed.value.object.get("1D").?.object;
    try testing.expectEqualStrings("unknown", daily.get("latest_basis").?.string);
    try testing.expectEqual(@as(i64, 0), daily.get("completed_n").?.integer);
    try testing.expect(daily.get("sma20") == null);
    try testing.expect(daily.get("broke_prior_high") == null);
}

test "1D_long reports multi-month means, returns and range from completed bars only" {
    // 120 completed daily bars rising 0.5%/day, plus a forming bar with an
    // absurd wick that must not leak into any long-horizon field.
    var candles: [121]Candle = undefined;
    for (0..120) |i| {
        const px = 50000.0 * std.math.pow(f64, 1.005, @as(f64, @floatFromInt(i)));
        candles[120 - i] = mkCandle(px, px * 1.001, px * 0.999, px); // newest-first
    }
    candles[0] = mkCandle(90000, 200000, 1000, 90000);
    candles[0].confirmed = false;

    var buf: [8192]u8 = undefined;
    const text = try formatHtfStructureWithLong(&buf, candles[0..45], &.{}, &candles);
    const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, text, .{});
    defer parsed.deinit();
    const long = parsed.value.object.get("1D_long").?.object;
    try testing.expectEqual(@as(i64, 120), long.get("completed_n").?.integer);
    const last = 50000.0 * std.math.pow(f64, 1.005, 119.0);
    try testing.expectApproxEqRel(last, long.get("completed_close").?.float, 1e-3);
    // A steady uptrend closes above its 50/100-day means; 200 is unavailable.
    try testing.expect(long.get("close_vs_sma50_pct").?.float > 0);
    try testing.expect(long.get("close_vs_sma100_pct").?.float > 0);
    try testing.expect(long.get("sma200") == null);
    try testing.expect(long.get("sma50_slope10_pct").?.float > 0);
    const ret30 = (std.math.pow(f64, 1.005, 30.0) - 1.0) * 100.0;
    try testing.expectApproxEqAbs(ret30, long.get("ret_30d_pct").?.float, 0.02);
    try testing.expect(long.get("ret_180d_pct") == null);
    // Forming wick excluded: the window high is the last completed high.
    try testing.expectApproxEqRel(last * 1.001, long.get("window_high").?.float, 1e-3);
    try testing.expect(long.get("range90_pos").?.float > 0.95);
    try testing.expect(long.get("realized_vol30_ann_pct") != null);

    // Existing callers without a long series keep the original document.
    try testing.expectEqualStrings("{\"1D\":null,\"4H\":null}", try formatHtfStructure(&buf, &.{}, &.{}));
    try testing.expectEqualStrings("{\"1D\":null,\"4H\":null,\"1D_long\":null}", try formatHtfStructureWithLong(&buf, &.{}, &.{}, &.{}));
}

test "invalid regime inputs cannot manufacture trend evidence" {
    try testing.expectEqual(Regime.unconfirmed, classifyRegime(100, 100, 0, 0));
    try testing.expectEqual(Regime.unconfirmed, classifyRegime(100, 100, std.math.nan(f64), 2));
    try testing.expectEqual(Regime.unconfirmed, classifyRegime(100, 100, std.math.inf(f64), 2));
    try testing.expectEqual(Regime.unconfirmed, classifyRegime(0, 0, 3, 2));
}

test "on-demand range distinguishes current-inclusive range from prior breakout target" {
    var candles = [_]Candle{mkCandle(100, 101, 99, 100)} ** 21; // oldest-first
    candles[20] = mkCandle(100, 110, 98, 104);
    candles[20].confirmed = false;
    var buf: [1024]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try compute(&w, .{ .kind = .range, .bar = "1H", .period = 20 }, &candles);
    const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, w.buffered(), .{});
    defer parsed.deinit();
    const root = parsed.value.object;
    try testing.expectEqualStrings("includes_forming", root.get("basis").?.string);
    try testing.expect(root.get("window_includes_latest").?.bool);
    try testing.expectApproxEqAbs(@as(f64, 110), root.get("high").?.float, 0.01);
    try testing.expectApproxEqAbs(@as(f64, 101), root.get("prior_completed_high").?.float, 0.01);
    try testing.expect(root.get("close_above_prior_high").?.bool);
    try testing.expect(!root.get("wick_only_high").?.bool);
    try testing.expect(root.get("wick_only_low").?.bool);
    candles[1].confirmed = null;
    w = .fixed(&buf);
    try testing.expectError(error.InsufficientData, compute(&w, .{ .kind = .range, .bar = "1H", .period = 20 }, &candles));
    try testing.expectEqual(@as(usize, 0), w.buffered().len);
}

test "flat_reentry_signals classifies confirmed, continuation, unconfirmed, unavailable, and range states" {
    // 1. Missing / insufficient data => unavailable everywhere.
    const empty_sig = computeFlatReentrySignals(&.{}, &.{});
    try testing.expectEqual(ReversalStatus.unavailable, empty_sig.reversal_status);
    try testing.expectEqual(ConsolidationEndStatus.unavailable, empty_sig.consolidation_status);
    var json_buf: [768]u8 = undefined;
    const empty_json = try formatFlatReentrySignals(&json_buf, empty_sig);
    var parsed_empty = try std.json.parseFromSlice(std.json.Value, testing.allocator, empty_json, .{});
    defer parsed_empty.deinit();
    try testing.expectEqualStrings("unavailable", parsed_empty.value.object.get("reversal").?.object.get("status").?.string);
    try testing.expectEqualStrings("unavailable", parsed_empty.value.object.get("consolidation_end").?.object.get("status").?.string);

    // 2. Clear downtrend on both 1D and 4H (newest-first): reversal unconfirmed, breakout_down.
    var down: [30]Candle = undefined;
    for (0..30) |i| {
        // oldest (index 29) = 100000, newest (index 0) = 71000
        const px = 71000.0 + @as(f64, @floatFromInt(i)) * 1000.0;
        down[i] = mkCandle(px, px + 100, px - 100, px);
    }
    const down_sig = computeFlatReentrySignals(&down, &down);
    try testing.expectEqual(ReversalStatus.unconfirmed, down_sig.reversal_status);
    try testing.expectEqual(Regime.trend_down, down_sig.daily.?.regime);
    try testing.expectEqual(Regime.trend_down, down_sig.h4.?.regime);
    try testing.expectEqual(ConsolidationEndStatus.breakout_down, down_sig.consolidation_status);

    // 3. Consolidation range with latest completed close inside range => unconfirmed + inside_range.
    // Forming bar spikes above range high, but must be ignored (completed bars only).
    var range_bars: [30]Candle = undefined;
    for (1..30) |i| {
        const px = 65000.0;
        range_bars[i] = mkCandle(px, 66000, 64000, px);
    }
    range_bars[0] = mkCandle(65000, 72000, 64500, 71000);
    range_bars[0].confirmed = false; // forming bar must NOT trigger breakout_up or reversal
    const inside_sig = computeFlatReentrySignals(&range_bars, &range_bars);
    try testing.expectEqual(ReversalStatus.unconfirmed, inside_sig.reversal_status);
    try testing.expectEqual(ConsolidationEndStatus.inside_range, inside_sig.consolidation_status);
    try testing.expectApproxEqAbs(@as(f64, 66000.0), inside_sig.range_high.?, 0.1);
    try testing.expectApproxEqAbs(@as(f64, 64000.0), inside_sig.range_low.?, 0.1);
    try testing.expectApproxEqAbs(@as(f64, 65000.0), inside_sig.last_close.?, 0.1);

    // 4. Branch (b): Completed 4H bar closes above prior 20-bar range high after non-trend_up
    // prior window => reversal confirmed + breakout_up, even while lagging 1D is still trend_down.
    var h4_break = range_bars;
    h4_break[0] = mkCandle(65500, 67500, 65400, 67000);
    h4_break[0].confirmed = true;
    const bo_sig = computeFlatReentrySignals(&down, &h4_break);
    try testing.expectEqual(ReversalStatus.confirmed, bo_sig.reversal_status);
    try testing.expectEqual(ConsolidationEndStatus.breakout_up, bo_sig.consolidation_status);
    try testing.expect(bo_sig.h4_close_above_prior_high.?);
    try testing.expectEqualStrings("4H", bo_sig.consolidation_timeframe.?);

    // 5. Branch (a): Real turn on completed bars — bar SLOPE_LOOKBACK ago closed below SMA20
    // (and earlier window was trend_down), newest completed bar is not trend_down and closes
    // above SMA20, while still inside the prior 20-bar range => reversal confirmed (via turn, not breakout).
    var turn: [35]Candle = undefined;
    // Oldest 30 bars (indices 34..5) decline from 89000 down to 60000; index 5 is 60000 < SMA20(69500).
    for (5..35) |i| {
        const px = 60000.0 + @as(f64, @floatFromInt(i - 5)) * 1000.0;
        turn[i] = mkCandle(px, px + 100, px - 100, px);
    }
    // Newest 5 bars (indices 4..0) rally back above SMA20 (~66675) while staying below prior 20-bar high (75100).
    const rally = [_]f64{ 69000, 67500, 66000, 64000, 62000 };
    for (rally, 0..) |px, i| {
        turn[i] = mkCandle(px, px + 100, px - 100, px);
    }
    const turn_sig = computeFlatReentrySignals(&down, &turn);
    try testing.expectEqual(ReversalStatus.confirmed, turn_sig.reversal_status);
    try testing.expectEqual(ConsolidationEndStatus.inside_range, turn_sig.consolidation_status);
    try testing.expect(!turn_sig.h4_close_above_prior_high.?);
    try testing.expect(turn_sig.h4.?.close_above_sma20);
    try testing.expect(turn_sig.h4.?.regime != .trend_down);

    // 1D turn alone also confirms reversal even when 4H is flat inside range.
    const d1_turn_sig = computeFlatReentrySignals(&turn, &range_bars);
    try testing.expectEqual(ReversalStatus.confirmed, d1_turn_sig.reversal_status);
    try testing.expectEqual(ConsolidationEndStatus.inside_range, d1_turn_sig.consolidation_status);

    // 6. Ongoing uptrend on both 1D & 4H (no prior down state, prior 4H window already trend_up):
    // supportive structure without a reversal => continuation (NOT confirmed).
    var up: [30]Candle = undefined;
    for (0..30) |i| {
        // oldest (index 29) = 60000, newest (index 0) = 89000
        const px = 89000.0 - @as(f64, @floatFromInt(i)) * 1000.0;
        up[i] = mkCandle(px, px + 100, px - 100, px);
    }
    const up_sig = computeFlatReentrySignals(&up, &up);
    try testing.expectEqual(ReversalStatus.continuation, up_sig.reversal_status);
    try testing.expectEqual(Regime.trend_up, up_sig.daily.?.regime);
    try testing.expectEqual(Regime.trend_up, up_sig.h4.?.regime);
    try testing.expect(up_sig.daily.?.close_above_sma20);
    try testing.expectEqual(ConsolidationEndStatus.breakout_up, up_sig.consolidation_status);

    const up_json = try formatFlatReentrySignals(&json_buf, up_sig);
    var parsed_up = try std.json.parseFromSlice(std.json.Value, testing.allocator, up_json, .{});
    defer parsed_up.deinit();
    try testing.expectEqualStrings("continuation", parsed_up.value.object.get("reversal").?.object.get("status").?.string);
    try testing.expectEqualStrings("breakout_up", parsed_up.value.object.get("consolidation_end").?.object.get("status").?.string);

    const turn_json = try formatFlatReentrySignals(&json_buf, turn_sig);
    var parsed_turn = try std.json.parseFromSlice(std.json.Value, testing.allocator, turn_json, .{});
    defer parsed_turn.deinit();
    try testing.expectEqualStrings("confirmed", parsed_turn.value.object.get("reversal").?.object.get("status").?.string);

    // 7. Production shape (2026-12): 1D still trend_down, 4H uptrend already
    // older than the 5-bar turn window and its breakout comes from a trend_up
    // window. Neither turn nor breakout can confirm, so this used to read
    // `unconfirmed` through the whole recovery; it is `emerging`.
    const emerging_sig = computeFlatReentrySignals(&down, &up);
    try testing.expectEqual(ReversalStatus.emerging, emerging_sig.reversal_status);
    try testing.expectEqual(Regime.trend_down, emerging_sig.daily.?.regime);
    try testing.expectEqual(Regime.trend_up, emerging_sig.h4.?.regime);
    const emerging_json = try formatFlatReentrySignals(&json_buf, emerging_sig);
    var parsed_emerging = try std.json.parseFromSlice(std.json.Value, testing.allocator, emerging_json, .{});
    defer parsed_emerging.deinit();
    try testing.expectEqualStrings("emerging", parsed_emerging.value.object.get("reversal").?.object.get("status").?.string);

    // A 4H that is merely above SMA20 without a trend_up slope stays unconfirmed.
    const flat_h4_sig = computeFlatReentrySignals(&down, &range_bars);
    try testing.expectEqual(ReversalStatus.unconfirmed, flat_h4_sig.reversal_status);
}
