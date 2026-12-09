//! Configuration loader — minimal TOML subset sufficient for
//! /etc/alphabound/alphabound.toml (appendix B):
//! [section] headers, key = "string" | integer | float | true/false,
//! full-line and trailing comments with '#'.
//! Unknown keys are rejected (config drift is a deployment bug, not a warning).

const std = @import("std");
const dec = @import("core/decimal.zig");
const scheduler = @import("core/scheduler.zig");
const guardrails = @import("risk/guardrails.zig");
const Decimal = dec.Decimal;

pub const Mode = enum {
    shadow,
    demo,
    live,

    fn fromString(s: []const u8) ?Mode {
        if (std.mem.eql(u8, s, "shadow")) return .shadow;
        if (std.mem.eql(u8, s, "demo")) return .demo;
        if (std.mem.eql(u8, s, "live")) return .live;
        return null;
    }

    /// Demo (OKX simulated) or live (real small sub-account) — both use the
    /// exchange book + optional order path. Shadow never does.
    pub fn isTrading(self: Mode) bool {
        return self == .demo or self == .live;
    }
};

pub const Config = struct {
    // [app]
    environment: []const u8 = "development",
    instance_id: []const u8 = "dev-local",
    // [exchange]
    exchange_provider: []const u8 = "okx",
    instrument: []const u8 = "BTC-USDT",
    mode: Mode = .shadow,
    rest_url: []const u8 = "https://www.okx.com",
    poll_interval_ms: u32 = 2_000,
    // [risk] — max_drawdown is deliberately NOT hot-reloadable (§8.5)
    max_drawdown: Decimal = Decimal.parse("0.10") catch unreachable,
    allow_runtime_override: bool = false,
    taker_fee_rate: Decimal = Decimal.parse("0.001") catch unreachable,
    slippage_rate: Decimal = Decimal.parse("0.0005") catch unreachable,
    initial_capital: Decimal = Decimal.parse("100") catch unreachable,
    /// Floor on per-trade notional (USDT). Raises the instrument's own
    /// min_notional so dust rebalances (fees > edge) plan to HOLD; 0 keeps
    /// the venue minimum only.
    min_trade_notional: Decimal = Decimal.zero,
    /// Minimum |target − current| portfolio-weight deviation required to
    /// trade (e.g. 0.01 = 1%). Suppresses chains of tiny fee-eroding
    /// rebalances. 0 disables. Residual replans are exempt.
    min_rebalance_weight_delta: Decimal = Decimal.zero,
    /// Voluntary-trade guardrails (tighten-only; see risk/guardrails.zig). The
    /// defaults carry the shipped behaviour, so the production file needs no
    /// new keys. Forced risk exits and operator orders are never gated.
    /// After the first parameter version exists, the active row wins. These
    /// keys only bootstrap that row; a mismatch is logged and not applied.
    guard_min_trade_equity_frac: Decimal = guardrails.Params.default_min_trade_equity_frac,
    guard_daily_trade_cap: u32 = guardrails.Params.default_daily_trade_cap,
    guard_reverse_cooldown_ms: i64 = guardrails.Params.default_reverse_cooldown_ms,
    guard_macro_sell_trend_break: bool = false,
    guard_sell_exempt_drawdown: Decimal = guardrails.Params.default_sell_exempt_drawdown,
    /// When false (default), `apply_params` requires a passing backtest
    /// reference. True allows a manual apply with no reference. Production
    /// leaves this false. It does not open an order path.
    params_allow_unbacked_apply: bool = false,
    // [agent]
    agent_provider: []const u8 = "openai",
    agent_model: []const u8 = "gpt-4o-mini",
    /// OpenAI-compatible API root (no trailing slash), e.g. https://api.openai.com/v1
    /// Overridable by LLM_API_URL / OPENAI_BASE_URL env.
    agent_base_url: []const u8 = "https://api.openai.com/v1",
    circuit_breaker_enabled: bool = false,
    circuit_breaker_mode: @import("agent/circuit_breaker.zig").Mode = .observe,
    circuit_breaker_failures: u32 = 3,
    circuit_breaker_open_ms: u32 = 720_000,
    circuit_breaker_half_open_probes: u32 = 1,
    decision_timeout_ms: u32 = 120_000,
    /// 0 disables the TCP/TLS connect + request-write deadline.
    connect_timeout_ms: u32 = 0,
    /// 0 uses the call budget; otherwise caps each LLM attempt.
    request_timeout_ms: u32 = 0,
    llm_resilience_enabled: bool = false,
    llm_retry_on_timeout: bool = true,
    llm_retry_max: u32 = 1,
    llm_retry_backoff_ms: u32 = 500,
    llm_retry_jitter_ms: u32 = 250,
    llm_retry_5xx_max: u32 = 2,
    llm_alert_enabled: bool = false,
    llm_alert_streak: u32 = 2,
    llm_alert_window_ms: u32 = 1_800_000,
    llm_alert_window_count: u32 = 3,
    llm_stale_ms: u32 = 1_800_000,
    alert_webhook_enabled: bool = false,
    alert_webhook_timeout_ms: u32 = 5_000,
    /// A proposal is void when admission/execution happens later than this
    /// after the decision snapshot, or when price/book/risk state moved
    /// materially (see agent/validity.zig); the decision is then redone.
    proposal_max_age_ms: u32 = 300_000,
    proposal_max_price_drift: Decimal = Decimal.parse("0.01") catch unreachable,
    proposal_max_book_drift: Decimal = Decimal.parse("0.01") catch unreachable,
    /// Slow-loop base cadence (active session); 0 disables scheduled agent
    /// ticks (manual/env only). Not a short-term strategy — default 10 min.
    decision_interval_ms: u32 = 600_000,
    /// Cadence outside `active_hours_utc`; 0 → same as decision_interval_ms.
    decision_interval_quiet_ms: u32 = 0,
    /// Hard cooldown floor between any two decisions (event triggers included).
    decision_min_interval_ms: u32 = 120_000,
    /// UTC active trading session "start-end" (end exclusive, may wrap e.g.
    /// "22-4"); empty → every hour uses the base cadence.
    active_hours_utc: []const u8 = "",
    /// Early decision when |bid − last_bid| / last_bid ≥ this fraction; 0 off.
    /// Bootstrap only, same as the `guard_*` keys above: the active parameter
    /// version is what the scheduler reads after the first start.
    event_price_move: Decimal = Decimal.parse("0.005") catch unreachable,
    /// Early decision when drawdown deepens by ≥ this fraction; 0 off.
    event_drawdown_step: Decimal = Decimal.parse("0.01") catch unreachable,
    /// Early decision when the price has drifted ≥ this fraction from the
    /// last *traded* price (cumulative across HOLDs, not dampened by the
    /// no-op backoff). Catches slow grinds that never trip price_move. 0 off.
    event_price_drift: Decimal = Decimal.parse("0.02") catch unreachable,
    /// Opt-in: rolling 15m price range that enters frequent advisory review.
    /// Zero preserves legacy scheduling when upgrading an existing config.
    volatility_enter: Decimal = Decimal.zero,
    volatility_exit: Decimal = Decimal.parse("0.006") catch unreachable,
    volatility_interval_ms: u32 = 180_000,
    volatility_exit_hold_ms: u32 = 900_000,
    /// Opt-in: wider volatility re-decision spacing while the book is flat
    /// (no BTC worth a minimum trade). 0 = off; otherwise 3–60 minutes.
    volatility_flat_interval_ms: u32 = 0,
    /// Cap for honoring a HOLD proposal's `review_after` as a regular-cadence
    /// backoff (ms); 0 disables (legacy fixed cadence). Event triggers
    /// (price_move / drawdown_step / risk_mode_change) always cut through.
    review_backoff_max_ms: u32 = 0,
    /// Cap (ms) for the escalating price_move cooldown after consecutive
    /// no-op decisions (HOLD / plan-held rebalance): each no-op doubles the
    /// price_move floor from decision_min_interval_ms up to this cap.
    /// Only dampens the advisory LLM loop's price_move trigger —
    /// drawdown_step / risk_mode_change and the risk kernel are unaffected.
    /// 0 disables. Default 1h.
    event_noop_backoff_max_ms: u32 = 3_600_000,
    prompt_dir: []const u8 = "prompts",
    /// When false, never call LLM even if keys are present.
    agent_enabled: bool = true,
    // [audit] — scheduled deterministic self-audit (0 disables).
    audit_interval_ms: u32 = 14_400_000, // 4h default
    // [review] — 定期复盘 cadence (0 disables the cycle). Analysis-only:
    // reports land in `periodic_reviews` and may distill low-confidence
    // memories; they never reach the order path.
    review_short_interval_ms: u32 = 28_800_000, // 8h 小周期
    review_long_interval_ms: u32 = 604_800_000, // 7d 大周期
    /// LLM call budget for one periodic-review pass. Deliberately independent
    /// of `decision_timeout_ms`: the review prompt (window facts + memory
    /// digest + prior short-review tail) is batched and routinely larger than
    /// a single decision prompt, so tightening the per-decision budget must
    /// not silently cap — and starve — this call too (see `runPeriodicReview`).
    review_timeout_ms: u32 = 180_000,
    /// Strategy-review switch. `auto` may apply a passing candidate inside
    /// the hard bounds, `propose_only` stores a proposal, `off` does not
    /// search. Default is auto. This does not open an order path and does
    /// not move `max_drawdown`.
    strategy_review_mode: []const u8 = "auto",
    /// Cadence for the automatic round. 0 leaves the schedule idle; a manual
    /// trigger still runs. Default is one day. Floor is one hour.
    strategy_review_interval_ms: u32 = 86_400_000,
    // [writing] — private research articles & trading journals (never public).
    // Enabled by default when an LLM is configured; set `enabled = false` to
    // keep manual-only triggering from the authenticated Dashboard.
    writing_enabled: bool = true,
    writing_article_interval_ms: u32 = 86_400_000, // 24h
    writing_journal_interval_ms: u32 = 14_400_000, // 4h
    writing_journal_min_interval_ms: u32 = 5_400_000, // 90m cooldown
    writing_daily_article_limit: u32 = 2,
    writing_daily_journal_limit: u32 = 6,
    writing_timeout_ms: u32 = 180_000,
    /// When true, after a valid proposal run a second LLM reflection call
    /// (structured memory_ops). Fail-closed → deterministic fallback.
    agent_llm_reflection: bool = true,
    /// When false (default), HOLD proposals use the deterministic reflection
    /// only — skipping the second LLM call on quiet cycles.
    agent_llm_reflection_on_hold: bool = false,
    /// Even with `llm_reflection_on_hold=false`, run the LLM reflection on
    /// every Nth consecutive no-op and whenever position/cash tension is set,
    /// so a long HOLD streak is examined instead of merely counted. 0 = never.
    agent_llm_reflection_hold_every: u32 = 6,
    /// Opt-in error ledger and typed failure event fields.
    llm_error_persist_enabled: bool = false,
    // [storage]
    /// Zero leaves retention unchanged; positive values age only llm_errors.
    llm_error_retain_days: u32 = 0,
    db_path: []const u8 = "trading.db",
    wal: bool = true,
    // [web]
    web_bind: []const u8 = "127.0.0.1:8080",
    static_dir: []const u8 = "dashboard/dist",

    /// sha256 of the raw config text, "sha256:<hex>" — stamped on every event.
    config_hash: [71]u8 = undefined,

    arena: std.heap.ArenaAllocator,

    pub fn validateLlmTimeouts(self: *const Config) ConfigError!void {
        if (self.connect_timeout_ms > 0 and self.connect_timeout_ms >= self.decision_timeout_ms)
            return error.InvalidValue;
    }

    /// Apply optional environment overrides atomically, then revalidate.
    pub fn applyLlmTimeoutOverrides(self: *Config, connect: ?[]const u8, request: ?[]const u8) ConfigError!void {
        var candidate = self.*;
        if (connect) |v| candidate.connect_timeout_ms = std.fmt.parseInt(u32, v, 10) catch return error.InvalidValue;
        if (request) |v| candidate.request_timeout_ms = std.fmt.parseInt(u32, v, 10) catch return error.InvalidValue;
        try candidate.validateLlmTimeouts();
        self.connect_timeout_ms = candidate.connect_timeout_ms;
        self.request_timeout_ms = candidate.request_timeout_ms;
    }

    /// Optional environment values in the same order as the documented retry keys.
    /// Parse all values before applying any of them.
    pub fn applyLlmRetryOverrides(self: *Config, values: [6]?[]const u8) ConfigError!void {
        var candidate = self.*;
        if (values[0]) |v| candidate.llm_resilience_enabled = try parseBool(v);
        if (values[1]) |v| candidate.llm_retry_on_timeout = try parseBool(v);
        if (values[2]) |v| candidate.llm_retry_max = std.fmt.parseInt(u32, v, 10) catch return error.InvalidValue;
        if (values[3]) |v| candidate.llm_retry_backoff_ms = std.fmt.parseInt(u32, v, 10) catch return error.InvalidValue;
        if (values[4]) |v| candidate.llm_retry_jitter_ms = std.fmt.parseInt(u32, v, 10) catch return error.InvalidValue;
        if (values[5]) |v| candidate.llm_retry_5xx_max = std.fmt.parseInt(u32, v, 10) catch return error.InvalidValue;
        self.llm_resilience_enabled = candidate.llm_resilience_enabled;
        self.llm_retry_on_timeout = candidate.llm_retry_on_timeout;
        self.llm_retry_max = candidate.llm_retry_max;
        self.llm_retry_backoff_ms = candidate.llm_retry_backoff_ms;
        self.llm_retry_jitter_ms = candidate.llm_retry_jitter_ms;
        self.llm_retry_5xx_max = candidate.llm_retry_5xx_max;
    }

    pub fn deinit(self: *Config) void {
        self.arena.deinit();
    }

    pub fn hash(self: *const Config) []const u8 {
        return &self.config_hash;
    }

    /// Host component of web_bind (`127.0.0.1` or `0.0.0.0`).
    pub fn guardParams(self: *const Config) guardrails.Params {
        return .{
            .min_trade_notional = self.min_trade_notional,
            .min_trade_equity_frac = self.guard_min_trade_equity_frac,
            .daily_trade_cap = self.guard_daily_trade_cap,
            .reverse_cooldown_ms = self.guard_reverse_cooldown_ms,
            .macro_sell_requires_trend_break = self.guard_macro_sell_trend_break,
            .sell_exempt_drawdown = self.guard_sell_exempt_drawdown,
        };
    }

    pub fn webHost(self: *const Config) []const u8 {
        const colon = std.mem.lastIndexOfScalar(u8, self.web_bind, ':') orelse return "127.0.0.1";
        return self.web_bind[0..colon];
    }

    /// Port component of web_bind.
    pub fn webPort(self: *const Config) u16 {
        const colon = std.mem.lastIndexOfScalar(u8, self.web_bind, ':') orelse return 8080;
        return std.fmt.parseInt(u16, self.web_bind[colon + 1 ..], 10) catch 8080;
    }
};

/// Allowed binds: loopback (bare metal / SSH tunnel) or all-interfaces
/// (container; host should still publish only to 127.0.0.1).
fn validWebBind(bind: []const u8) bool {
    const colon = std.mem.lastIndexOfScalar(u8, bind, ':') orelse return false;
    if (colon == 0 or colon + 1 >= bind.len) return false;
    const host = bind[0..colon];
    const port_s = bind[colon + 1 ..];
    _ = std.fmt.parseInt(u16, port_s, 10) catch return false;
    return std.mem.eql(u8, host, "127.0.0.1") or std.mem.eql(u8, host, "0.0.0.0");
}

pub const ConfigError = error{
    UnknownSection,
    UnknownKey,
    SyntaxError,
    InvalidValue,
    OutOfMemory,
};

pub fn parse(gpa: std.mem.Allocator, text: []const u8) ConfigError!Config {
    var arena = std.heap.ArenaAllocator.init(gpa);
    errdefer arena.deinit();
    const a = arena.allocator();

    var cfg = Config{ .arena = undefined };
    computeHash(text, &cfg.config_hash);

    var section: []const u8 = "";
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |raw_line| {
        const line = stripComment(std.mem.trim(u8, raw_line, " \t\r"));
        if (line.len == 0) continue;
        if (line[0] == '[') {
            if (line[line.len - 1] != ']') return error.SyntaxError;
            section = line[1 .. line.len - 1];
            const known = [_][]const u8{ "app", "exchange", "risk", "agent", "storage", "web", "audit", "review", "writing" };
            var ok = false;
            for (known) |k| {
                if (std.mem.eql(u8, section, k)) ok = true;
            }
            if (!ok) return error.UnknownSection;
            continue;
        }
        const eq = std.mem.indexOfScalar(u8, line, '=') orelse return error.SyntaxError;
        const key = std.mem.trim(u8, line[0..eq], " \t");
        const val = std.mem.trim(u8, line[eq + 1 ..], " \t");
        try applyKey(a, &cfg, section, key, val);
    }
    // Cross-field validation belongs after parsing: key order is immaterial.
    if (!cfg.volatility_enter.isZero() and
        !cfg.volatility_exit.lt(cfg.volatility_enter)) return error.InvalidValue;
    try cfg.validateLlmTimeouts();
    cfg.arena = arena; // final arena state, after all allocations
    return cfg;
}

pub fn loadFile(gpa: std.mem.Allocator, io: std.Io, path: []const u8) !Config {
    const text = try std.Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(256 * 1024));
    defer gpa.free(text);
    return try parse(gpa, text);
}

fn parseBreakerMode(val: []const u8) ConfigError!@import("agent/circuit_breaker.zig").Mode {
    return std.meta.stringToEnum(@import("agent/circuit_breaker.zig").Mode, val) orelse error.InvalidValue;
}

fn parsePositiveU32(val: []const u8) ConfigError!u32 {
    const n = parseInt(u32, val) catch return error.InvalidValue;
    return if (n > 0) n else error.InvalidValue;
}

/// Only proposal availability settings; invalid overrides fail boot closed.
pub fn applyCircuitBreakerEnv(cfg: *Config, env: *const std.process.Environ.Map) ConfigError!void {
    if (env.get("LLM_CIRCUIT_BREAKER_ENABLED")) |v| cfg.circuit_breaker_enabled = try parseBool(v);
    if (env.get("LLM_CB_MODE")) |v| cfg.circuit_breaker_mode = try parseBreakerMode(v);
    if (env.get("LLM_CB_FAILURES")) |v| cfg.circuit_breaker_failures = try parsePositiveU32(v);
    if (env.get("LLM_CB_OPEN_MS")) |v| cfg.circuit_breaker_open_ms = try parsePositiveU32(v);
}

fn computeHash(text: []const u8, out: *[71]u8) void {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(text, &digest, .{});
    out[0..7].* = "sha256:".*;
    const hex = "0123456789abcdef";
    for (digest, 0..) |b, i| {
        out[7 + i * 2] = hex[b >> 4];
        out[7 + i * 2 + 1] = hex[b & 0x0f];
    }
}

fn stripComment(line: []const u8) []const u8 {
    var in_str = false;
    for (line, 0..) |c, i| {
        if (c == '"') in_str = !in_str;
        if (c == '#' and !in_str) return std.mem.trim(u8, line[0..i], " \t");
    }
    return line;
}

fn applyKey(a: std.mem.Allocator, cfg: *Config, section: []const u8, key: []const u8, val: []const u8) ConfigError!void {
    if (std.mem.eql(u8, section, "app")) {
        if (std.mem.eql(u8, key, "environment")) {
            cfg.environment = try parseString(a, val);
        } else if (std.mem.eql(u8, key, "instance_id")) {
            cfg.instance_id = try parseString(a, val);
        } else return error.UnknownKey;
    } else if (std.mem.eql(u8, section, "exchange")) {
        if (std.mem.eql(u8, key, "provider")) {
            cfg.exchange_provider = try parseString(a, val);
        } else if (std.mem.eql(u8, key, "instrument")) {
            cfg.instrument = try parseString(a, val);
        } else if (std.mem.eql(u8, key, "mode")) {
            cfg.mode = Mode.fromString(try parseString(a, val)) orelse return error.InvalidValue;
        } else if (std.mem.eql(u8, key, "rest_url")) {
            cfg.rest_url = try parseString(a, val);
        } else if (std.mem.eql(u8, key, "poll_interval_ms")) {
            cfg.poll_interval_ms = parseInt(u32, val) catch return error.InvalidValue;
            if (cfg.poll_interval_ms < 200) return error.InvalidValue; // rate-limit floor
        } else return error.UnknownKey;
    } else if (std.mem.eql(u8, section, "risk")) {
        if (std.mem.eql(u8, key, "max_drawdown")) {
            cfg.max_drawdown = Decimal.parse(val) catch return error.InvalidValue;
            if (cfg.max_drawdown.isNegative() or cfg.max_drawdown.gt(Decimal.parse("0.5") catch unreachable))
                return error.InvalidValue; // sanity bound: never above 50%
        } else if (std.mem.eql(u8, key, "valuation")) {
            const v = try parseString(a, val);
            if (!std.mem.eql(u8, v, "conservative_liquidation")) return error.InvalidValue;
        } else if (std.mem.eql(u8, key, "allow_runtime_override")) {
            cfg.allow_runtime_override = try parseBool(val);
            if (cfg.allow_runtime_override) return error.InvalidValue; // hard rule: never true
        } else if (std.mem.eql(u8, key, "taker_fee_rate")) {
            cfg.taker_fee_rate = Decimal.parse(val) catch return error.InvalidValue;
            if (cfg.taker_fee_rate.isNegative()) return error.InvalidValue;
        } else if (std.mem.eql(u8, key, "slippage_rate")) {
            cfg.slippage_rate = Decimal.parse(val) catch return error.InvalidValue;
            if (cfg.slippage_rate.isNegative()) return error.InvalidValue;
        } else if (std.mem.eql(u8, key, "initial_capital")) {
            cfg.initial_capital = Decimal.parse(val) catch return error.InvalidValue;
            if (!cfg.initial_capital.gt(Decimal.zero)) return error.InvalidValue;
        } else if (std.mem.eql(u8, key, "min_trade_notional")) {
            cfg.min_trade_notional = Decimal.parse(val) catch return error.InvalidValue;
            if (cfg.min_trade_notional.isNegative()) return error.InvalidValue;
        } else if (std.mem.eql(u8, key, "min_rebalance_weight_delta")) {
            cfg.min_rebalance_weight_delta = Decimal.parse(val) catch return error.InvalidValue;
            if (cfg.min_rebalance_weight_delta.isNegative()) return error.InvalidValue;
            // Above 0.5 the band would mute nearly all rebalances — reject as misconfig.
            if (cfg.min_rebalance_weight_delta.gt(Decimal.parse("0.5") catch unreachable)) return error.InvalidValue;
        } else if (std.mem.eql(u8, key, "guard_min_trade_equity_frac")) {
            cfg.guard_min_trade_equity_frac = Decimal.parse(val) catch return error.InvalidValue;
            if (cfg.guard_min_trade_equity_frac.isNegative()) return error.InvalidValue;
            if (cfg.guard_min_trade_equity_frac.gt(Decimal.parse("0.5") catch unreachable)) return error.InvalidValue;
        } else if (std.mem.eql(u8, key, "guard_daily_trade_cap")) {
            cfg.guard_daily_trade_cap = parseInt(u32, val) catch return error.InvalidValue;
        } else if (std.mem.eql(u8, key, "guard_reverse_cooldown_ms")) {
            cfg.guard_reverse_cooldown_ms = parseInt(i64, val) catch return error.InvalidValue;
            if (cfg.guard_reverse_cooldown_ms < 0 or cfg.guard_reverse_cooldown_ms > 24 * 3_600_000) return error.InvalidValue;
        } else if (std.mem.eql(u8, key, "guard_macro_sell_trend_break")) {
            cfg.guard_macro_sell_trend_break = try parseBool(val);
        } else if (std.mem.eql(u8, key, "guard_sell_exempt_drawdown")) {
            cfg.guard_sell_exempt_drawdown = Decimal.parse(val) catch return error.InvalidValue;
            if (cfg.guard_sell_exempt_drawdown.isNegative()) return error.InvalidValue;
        } else if (std.mem.eql(u8, key, "params_allow_unbacked_apply")) {
            cfg.params_allow_unbacked_apply = try parseBool(val);
        } else return error.UnknownKey;
    } else if (std.mem.eql(u8, section, "agent")) {
        if (std.mem.eql(u8, key, "llm_error_persist_enabled")) {
            cfg.llm_error_persist_enabled = try parseBool(val);
        } else if (std.mem.eql(u8, key, "provider")) {
            cfg.agent_provider = try parseString(a, val);
        } else if (std.mem.eql(u8, key, "model")) {
            cfg.agent_model = try parseString(a, val);
        } else if (std.mem.eql(u8, key, "base_url")) {
            cfg.agent_base_url = try parseString(a, val);
        } else if (std.mem.eql(u8, key, "circuit_breaker_enabled")) {
            cfg.circuit_breaker_enabled = try parseBool(val);
        } else if (std.mem.eql(u8, key, "circuit_breaker_mode")) {
            cfg.circuit_breaker_mode = try parseBreakerMode(try parseString(a, val));
        } else if (std.mem.eql(u8, key, "circuit_breaker_failures")) {
            cfg.circuit_breaker_failures = try parsePositiveU32(val);
        } else if (std.mem.eql(u8, key, "circuit_breaker_open_ms")) {
            cfg.circuit_breaker_open_ms = try parsePositiveU32(val);
        } else if (std.mem.eql(u8, key, "circuit_breaker_half_open_probes")) {
            cfg.circuit_breaker_half_open_probes = try parsePositiveU32(val);
        } else if (std.mem.eql(u8, key, "llm_alert_enabled")) {
            cfg.llm_alert_enabled = try parseBool(val);
        } else if (std.mem.eql(u8, key, "llm_alert_streak")) {
            cfg.llm_alert_streak = parseInt(u32, val) catch return error.InvalidValue;
            if (cfg.llm_alert_streak == 0) return error.InvalidValue;
        } else if (std.mem.eql(u8, key, "llm_alert_window_ms")) {
            cfg.llm_alert_window_ms = parseInt(u32, val) catch return error.InvalidValue;
            if (cfg.llm_alert_window_ms == 0) return error.InvalidValue;
        } else if (std.mem.eql(u8, key, "llm_alert_window_count")) {
            cfg.llm_alert_window_count = parseInt(u32, val) catch return error.InvalidValue;
            if (cfg.llm_alert_window_count == 0) return error.InvalidValue;
        } else if (std.mem.eql(u8, key, "llm_stale_ms")) {
            cfg.llm_stale_ms = parseInt(u32, val) catch return error.InvalidValue;
            if (cfg.llm_stale_ms == 0) return error.InvalidValue;
        } else if (std.mem.eql(u8, key, "alert_webhook_enabled")) {
            cfg.alert_webhook_enabled = try parseBool(val);
        } else if (std.mem.eql(u8, key, "alert_webhook_timeout_ms")) {
            cfg.alert_webhook_timeout_ms = parseInt(u32, val) catch return error.InvalidValue;
            if (cfg.alert_webhook_timeout_ms == 0) return error.InvalidValue;
        } else if (std.mem.eql(u8, key, "decision_timeout_ms")) {
            cfg.decision_timeout_ms = parseInt(u32, val) catch return error.InvalidValue;
        } else if (std.mem.eql(u8, key, "connect_timeout_ms")) {
            cfg.connect_timeout_ms = parseInt(u32, val) catch return error.InvalidValue;
        } else if (std.mem.eql(u8, key, "request_timeout_ms")) {
            cfg.request_timeout_ms = parseInt(u32, val) catch return error.InvalidValue;
        } else if (std.mem.eql(u8, key, "llm_resilience_enabled")) {
            cfg.llm_resilience_enabled = try parseBool(val);
        } else if (std.mem.eql(u8, key, "llm_retry_on_timeout")) {
            cfg.llm_retry_on_timeout = try parseBool(val);
        } else if (std.mem.eql(u8, key, "llm_retry_max")) {
            cfg.llm_retry_max = parseInt(u32, val) catch return error.InvalidValue;
        } else if (std.mem.eql(u8, key, "llm_retry_backoff_ms")) {
            cfg.llm_retry_backoff_ms = parseInt(u32, val) catch return error.InvalidValue;
        } else if (std.mem.eql(u8, key, "llm_retry_jitter_ms")) {
            cfg.llm_retry_jitter_ms = parseInt(u32, val) catch return error.InvalidValue;
        } else if (std.mem.eql(u8, key, "llm_retry_5xx_max")) {
            cfg.llm_retry_5xx_max = parseInt(u32, val) catch return error.InvalidValue;
        } else if (std.mem.eql(u8, key, "proposal_max_age_ms")) {
            cfg.proposal_max_age_ms = parseInt(u32, val) catch return error.InvalidValue;
            if (cfg.proposal_max_age_ms == 0) return error.InvalidValue;
        } else if (std.mem.eql(u8, key, "proposal_max_price_drift")) {
            cfg.proposal_max_price_drift = Decimal.parse(val) catch return error.InvalidValue;
            if (!cfg.proposal_max_price_drift.gt(Decimal.zero) or
                cfg.proposal_max_price_drift.gte(Decimal.fromInt(1))) return error.InvalidValue;
        } else if (std.mem.eql(u8, key, "proposal_max_book_drift")) {
            cfg.proposal_max_book_drift = Decimal.parse(val) catch return error.InvalidValue;
            if (!cfg.proposal_max_book_drift.gt(Decimal.zero) or
                cfg.proposal_max_book_drift.gte(Decimal.fromInt(1))) return error.InvalidValue;
        } else if (std.mem.eql(u8, key, "decision_interval_ms")) {
            cfg.decision_interval_ms = parseInt(u32, val) catch return error.InvalidValue;
        } else if (std.mem.eql(u8, key, "decision_interval_quiet_ms")) {
            cfg.decision_interval_quiet_ms = parseInt(u32, val) catch return error.InvalidValue;
        } else if (std.mem.eql(u8, key, "decision_min_interval_ms")) {
            cfg.decision_min_interval_ms = parseInt(u32, val) catch return error.InvalidValue;
        } else if (std.mem.eql(u8, key, "active_hours_utc")) {
            cfg.active_hours_utc = try parseString(a, val);
            _ = scheduler.parseHours(cfg.active_hours_utc) catch return error.InvalidValue;
        } else if (std.mem.eql(u8, key, "event_price_move")) {
            cfg.event_price_move = Decimal.parse(val) catch return error.InvalidValue;
            if (cfg.event_price_move.isNegative() or
                cfg.event_price_move.gte(Decimal.fromInt(1))) return error.InvalidValue;
        } else if (std.mem.eql(u8, key, "event_drawdown_step")) {
            cfg.event_drawdown_step = Decimal.parse(val) catch return error.InvalidValue;
            if (cfg.event_drawdown_step.isNegative() or
                cfg.event_drawdown_step.gte(Decimal.fromInt(1))) return error.InvalidValue;
        } else if (std.mem.eql(u8, key, "event_price_drift")) {
            cfg.event_price_drift = Decimal.parse(val) catch return error.InvalidValue;
            if (cfg.event_price_drift.isNegative() or
                cfg.event_price_drift.gte(Decimal.fromInt(1))) return error.InvalidValue;
        } else if (std.mem.eql(u8, key, "volatility_enter")) {
            cfg.volatility_enter = Decimal.parse(val) catch return error.InvalidValue;
            if (cfg.volatility_enter.isNegative() or
                cfg.volatility_enter.gte(Decimal.fromInt(1))) return error.InvalidValue;
        } else if (std.mem.eql(u8, key, "volatility_exit")) {
            cfg.volatility_exit = Decimal.parse(val) catch return error.InvalidValue;
            if (cfg.volatility_exit.isNegative() or
                cfg.volatility_exit.gte(Decimal.fromInt(1))) return error.InvalidValue;
        } else if (std.mem.eql(u8, key, "volatility_interval_ms")) {
            cfg.volatility_interval_ms = parseInt(u32, val) catch return error.InvalidValue;
            if (cfg.volatility_interval_ms < 180_000 or
                cfg.volatility_interval_ms > 3_600_000) return error.InvalidValue;
        } else if (std.mem.eql(u8, key, "volatility_exit_hold_ms")) {
            cfg.volatility_exit_hold_ms = parseInt(u32, val) catch return error.InvalidValue;
            if (cfg.volatility_exit_hold_ms < 60_000 or
                cfg.volatility_exit_hold_ms > 3_600_000) return error.InvalidValue;
        } else if (std.mem.eql(u8, key, "volatility_flat_interval_ms")) {
            cfg.volatility_flat_interval_ms = parseInt(u32, val) catch return error.InvalidValue;
            if (cfg.volatility_flat_interval_ms != 0 and
                (cfg.volatility_flat_interval_ms < 180_000 or
                    cfg.volatility_flat_interval_ms > 3_600_000)) return error.InvalidValue;
        } else if (std.mem.eql(u8, key, "review_backoff_max_ms")) {
            cfg.review_backoff_max_ms = parseInt(u32, val) catch return error.InvalidValue;
        } else if (std.mem.eql(u8, key, "event_noop_backoff_max_ms")) {
            cfg.event_noop_backoff_max_ms = parseInt(u32, val) catch return error.InvalidValue;
        } else if (std.mem.eql(u8, key, "prompt_dir")) {
            cfg.prompt_dir = try parseString(a, val);
        } else if (std.mem.eql(u8, key, "enabled")) {
            cfg.agent_enabled = try parseBool(val);
        } else if (std.mem.eql(u8, key, "llm_reflection") or std.mem.eql(u8, key, "agent_llm_reflection")) {
            cfg.agent_llm_reflection = try parseBool(val);
        } else if (std.mem.eql(u8, key, "llm_reflection_on_hold")) {
            cfg.agent_llm_reflection_on_hold = try parseBool(val);
        } else if (std.mem.eql(u8, key, "llm_reflection_hold_every")) {
            cfg.agent_llm_reflection_hold_every = parseInt(u32, val) catch return error.InvalidValue;
        } else return error.UnknownKey;
    } else if (std.mem.eql(u8, section, "storage")) {
        if (std.mem.eql(u8, key, "path")) {
            cfg.db_path = try parseString(a, val);
        } else if (std.mem.eql(u8, key, "wal")) {
            cfg.wal = try parseBool(val);
        } else if (std.mem.eql(u8, key, "llm_error_retain_days")) {
            cfg.llm_error_retain_days = parseInt(u32, val) catch return error.InvalidValue;
        } else return error.UnknownKey;
    } else if (std.mem.eql(u8, section, "web")) {
        if (std.mem.eql(u8, key, "bind")) {
            cfg.web_bind = try parseString(a, val);
            // §6.4: loopback by default; 0.0.0.0 only for container port-publish
            // (host must still pin published address to 127.0.0.1).
            if (!validWebBind(cfg.web_bind)) return error.InvalidValue;
        } else if (std.mem.eql(u8, key, "static_dir")) {
            cfg.static_dir = try parseString(a, val);
        } else return error.UnknownKey;
    } else if (std.mem.eql(u8, section, "audit")) {
        if (std.mem.eql(u8, key, "interval_ms")) {
            cfg.audit_interval_ms = parseInt(u32, val) catch return error.InvalidValue;
            // Floor guards alert fatigue; 0 disables entirely.
            if (cfg.audit_interval_ms != 0 and cfg.audit_interval_ms < 600_000) return error.InvalidValue;
        } else return error.UnknownKey;
    } else if (std.mem.eql(u8, section, "review")) {
        // Floors keep a misconfigured cadence from turning the review into a
        // second decision loop (each run costs one LLM call).
        if (std.mem.eql(u8, key, "short_interval_ms")) {
            cfg.review_short_interval_ms = parseInt(u32, val) catch return error.InvalidValue;
            if (cfg.review_short_interval_ms != 0 and cfg.review_short_interval_ms < 600_000) return error.InvalidValue;
        } else if (std.mem.eql(u8, key, "long_interval_ms")) {
            cfg.review_long_interval_ms = parseInt(u32, val) catch return error.InvalidValue;
            if (cfg.review_long_interval_ms != 0 and cfg.review_long_interval_ms < 3_600_000) return error.InvalidValue;
        } else if (std.mem.eql(u8, key, "timeout_ms")) {
            cfg.review_timeout_ms = parseInt(u32, val) catch return error.InvalidValue;
            // Floor guards against a misconfiguration reintroducing the
            // starve-the-review bug this field exists to prevent; no 0-off
            // escape hatch (unlike the interval knobs above).
            if (cfg.review_timeout_ms < 30_000) return error.InvalidValue;
        } else if (std.mem.eql(u8, key, "strategy_mode")) {
            const mode = try parseString(a, val);
            if (!std.mem.eql(u8, mode, "auto") and !std.mem.eql(u8, mode, "propose_only") and !std.mem.eql(u8, mode, "off")) {
                return error.InvalidValue;
            }
            cfg.strategy_review_mode = mode;
        } else if (std.mem.eql(u8, key, "strategy_interval_ms")) {
            cfg.strategy_review_interval_ms = parseInt(u32, val) catch return error.InvalidValue;
            if (cfg.strategy_review_interval_ms != 0 and cfg.strategy_review_interval_ms < 3_600_000) return error.InvalidValue;
        } else return error.UnknownKey;
    } else if (std.mem.eql(u8, section, "writing")) {
        if (std.mem.eql(u8, key, "enabled")) {
            cfg.writing_enabled = try parseBool(val);
        } else if (std.mem.eql(u8, key, "article_interval_ms")) {
            cfg.writing_article_interval_ms = parseInt(u32, val) catch return error.InvalidValue;
            if (cfg.writing_article_interval_ms != 0 and cfg.writing_article_interval_ms < 3_600_000) return error.InvalidValue;
        } else if (std.mem.eql(u8, key, "journal_interval_ms")) {
            cfg.writing_journal_interval_ms = parseInt(u32, val) catch return error.InvalidValue;
            if (cfg.writing_journal_interval_ms != 0 and cfg.writing_journal_interval_ms < 1_800_000) return error.InvalidValue;
        } else if (std.mem.eql(u8, key, "journal_min_interval_ms")) {
            cfg.writing_journal_min_interval_ms = parseInt(u32, val) catch return error.InvalidValue;
        } else if (std.mem.eql(u8, key, "daily_article_limit")) {
            cfg.writing_daily_article_limit = parseInt(u32, val) catch return error.InvalidValue;
            if (cfg.writing_daily_article_limit == 0 or cfg.writing_daily_article_limit > 20) return error.InvalidValue;
        } else if (std.mem.eql(u8, key, "daily_journal_limit")) {
            cfg.writing_daily_journal_limit = parseInt(u32, val) catch return error.InvalidValue;
            if (cfg.writing_daily_journal_limit == 0 or cfg.writing_daily_journal_limit > 30) return error.InvalidValue;
        } else if (std.mem.eql(u8, key, "timeout_ms")) {
            cfg.writing_timeout_ms = parseInt(u32, val) catch return error.InvalidValue;
            if (cfg.writing_timeout_ms < 30_000) return error.InvalidValue;
        } else return error.UnknownKey;
    } else {
        return error.UnknownSection;
    }
}

fn parseString(a: std.mem.Allocator, val: []const u8) ConfigError![]const u8 {
    if (val.len < 2 or val[0] != '"' or val[val.len - 1] != '"') return error.SyntaxError;
    return a.dupe(u8, val[1 .. val.len - 1]) catch return error.OutOfMemory;
}

fn parseBool(val: []const u8) ConfigError!bool {
    if (std.mem.eql(u8, val, "true")) return true;
    if (std.mem.eql(u8, val, "false")) return false;
    return error.InvalidValue;
}

fn parseInt(comptime T: type, val: []const u8) !T {
    return std.fmt.parseInt(T, val, 10);
}

// ---------------------------------------------------------------------------

const testing = std.testing;

const sample =
    \\# AlphaBound config
    \\[app]
    \\environment = "production"
    \\instance_id = "azure-btc-01"
    \\
    \\[exchange]
    \\provider = "okx"
    \\instrument = "BTC-USDT"
    \\mode = "shadow"                # shadow | demo | live
    \\
    \\[risk]
    \\max_drawdown = 0.10
    \\valuation = "conservative_liquidation"
    \\allow_runtime_override = false
    \\
    \\[agent]
    \\provider = "configured-adapter"
    \\model = "configured-model"
    \\decision_timeout_ms = 30000
    \\prompt_dir = "/etc/alphabound/prompts"
    \\
    \\[storage]
    \\path = "/var/lib/alphabound/trading.db"
    \\wal = true
    \\
    \\[web]
    \\bind = "127.0.0.1:8080"
    \\static_dir = "/opt/alphabound/ui/current"
;

test "appendix B config parses" {
    var cfg = try parse(testing.allocator, sample);
    defer cfg.deinit();
    try testing.expectEqualStrings("azure-btc-01", cfg.instance_id);
    try testing.expectEqual(Mode.shadow, cfg.mode);
    try testing.expect(!Mode.shadow.isTrading());
    try testing.expect(Mode.demo.isTrading());
    try testing.expect(Mode.live.isTrading());
    try testing.expect(cfg.max_drawdown.eql(Decimal.parse("0.10") catch unreachable));
    try testing.expectEqual(@as(u32, 30000), cfg.decision_timeout_ms);
    try testing.expectEqualStrings("127.0.0.1:8080", cfg.web_bind);
    try testing.expect(std.mem.startsWith(u8, cfg.hash(), "sha256:"));
}

test "unknown keys and unsafe values rejected" {
    try testing.expectError(error.UnknownKey, parse(testing.allocator,
        \\[risk]
        \\yolo_mode = true
    ));
    try testing.expectError(error.InvalidValue, parse(testing.allocator,
        \\[risk]
        \\allow_runtime_override = true
    ));
    try testing.expectError(error.InvalidValue, parse(testing.allocator,
        \\[risk]
        \\max_drawdown = 0.9
    ));
    try testing.expectError(error.UnknownSection, parse(testing.allocator,
        \\[hacks]
        \\x = 1
    ));
    try testing.expectError(error.InvalidValue, parse(testing.allocator,
        \\[web]
        \\bind = "1.2.3.4:8080"
    ));
}

test "[review] section parses, validates floors and stays optional" {
    var cfg = try parse(testing.allocator,
        \\[review]
        \\short_interval_ms = 28800000
        \\long_interval_ms = 604800000
    );
    defer cfg.deinit();
    try testing.expectEqual(@as(u32, 28_800_000), cfg.review_short_interval_ms);
    try testing.expectEqual(@as(u32, 604_800_000), cfg.review_long_interval_ms);

    // 0 disables a cycle without tripping the floor.
    var off = try parse(testing.allocator,
        \\[review]
        \\short_interval_ms = 0
        \\long_interval_ms = 0
    );
    defer off.deinit();
    try testing.expectEqual(@as(u32, 0), off.review_short_interval_ms);
    try testing.expectEqual(@as(u32, 0), off.review_long_interval_ms);
    try testing.expectEqualStrings("auto", cfg.strategy_review_mode);
    try testing.expectEqual(@as(u32, 86_400_000), cfg.strategy_review_interval_ms);

    var strategy = try parse(testing.allocator,
        \\[review]
        \\strategy_mode = "propose_only"
        \\strategy_interval_ms = 0
    );
    defer strategy.deinit();
    try testing.expectEqualStrings("propose_only", strategy.strategy_review_mode);
    try testing.expectEqual(@as(u32, 0), strategy.strategy_review_interval_ms);
    try testing.expectError(error.InvalidValue, parse(testing.allocator,
        \\[review]
        \\strategy_mode = "live"
    ));
    try testing.expectError(error.InvalidValue, parse(testing.allocator,
        \\[review]
        \\strategy_interval_ms = 60000
    ));

    try testing.expectError(error.InvalidValue, parse(testing.allocator,
        \\[review]
        \\short_interval_ms = 60000
    ));
    try testing.expectError(error.InvalidValue, parse(testing.allocator,
        \\[review]
        \\long_interval_ms = 600000
    ));
    try testing.expectError(error.UnknownKey, parse(testing.allocator,
        \\[review]
        \\cadence = 1
    ));
}

test "review_timeout_ms is independent of decision_timeout_ms and floors at 30s" {
    // Default stays generous even when unset.
    var defaults = try parse(testing.allocator, "");
    defer defaults.deinit();
    try testing.expectEqual(@as(u32, 180_000), defaults.review_timeout_ms);

    // A tight decision_timeout_ms (the exact appendix B example that
    // previously capped periodic review via @min()) must not shrink it.
    var cfg = try parse(testing.allocator,
        \\[agent]
        \\decision_timeout_ms = 30000
        \\[review]
        \\timeout_ms = 200000
    );
    defer cfg.deinit();
    try testing.expectEqual(@as(u32, 30_000), cfg.decision_timeout_ms);
    try testing.expectEqual(@as(u32, 200_000), cfg.review_timeout_ms);

    try testing.expectError(error.InvalidValue, parse(testing.allocator,
        \\[review]
        \\timeout_ms = 29999
    ));
}

test "min_trade_notional parses with validation" {
    var cfg = try parse(testing.allocator,
        \\[risk]
        \\min_trade_notional = 25
    );
    defer cfg.deinit();
    try testing.expect(cfg.min_trade_notional.eql(Decimal.fromInt(25)));

    try testing.expectError(error.InvalidValue, parse(testing.allocator,
        \\[risk]
        \\min_trade_notional = -1
    ));
}

test "min_rebalance_weight_delta parses with range validation" {
    var cfg = try parse(testing.allocator,
        \\[risk]
        \\min_rebalance_weight_delta = 0.01
    );
    defer cfg.deinit();
    try testing.expect(cfg.min_rebalance_weight_delta.eql(Decimal.parse("0.01") catch unreachable));

    var off = try parse(testing.allocator, "[risk]\n");
    defer off.deinit();
    try testing.expect(off.min_rebalance_weight_delta.isZero());

    try testing.expectError(error.InvalidValue, parse(testing.allocator,
        \\[risk]
        \\min_rebalance_weight_delta = -0.01
    ));
    try testing.expectError(error.InvalidValue, parse(testing.allocator,
        \\[risk]
        \\min_rebalance_weight_delta = 0.6
    ));
}

test "guardrail keys default to the shipped tighten-only behaviour and validate" {
    var cfg = try parse(testing.allocator, "[risk]\n");
    defer cfg.deinit();
    const p = cfg.guardParams();
    try testing.expect(p.min_trade_equity_frac.eql(Decimal.parse("0.05") catch unreachable));
    try testing.expectEqual(@as(u32, 6), p.daily_trade_cap);
    try testing.expectEqual(@as(i64, 4 * 3_600_000), p.reverse_cooldown_ms);
    try testing.expect(!p.macro_sell_requires_trend_break);
    try testing.expect(p.sell_exempt_drawdown.eql(Decimal.parse("0.01") catch unreachable));
    try testing.expect(!cfg.params_allow_unbacked_apply);

    var tuned = try parse(testing.allocator,
        \\[risk]
        \\min_trade_notional = 12
        \\guard_min_trade_equity_frac = 0.02
        \\guard_daily_trade_cap = 0
        \\guard_reverse_cooldown_ms = 3600000
        \\guard_macro_sell_trend_break = true
    );
    defer tuned.deinit();
    const tp = tuned.guardParams();
    try testing.expect(tp.min_trade_notional.eql(Decimal.fromInt(12)));
    try testing.expectEqual(@as(u32, 0), tp.daily_trade_cap);
    try testing.expect(tp.macro_sell_requires_trend_break);

    try testing.expectError(error.InvalidValue, parse(testing.allocator, "[risk]\nguard_min_trade_equity_frac = 0.9\n"));
    try testing.expectError(error.InvalidValue, parse(testing.allocator, "[risk]\nguard_reverse_cooldown_ms = -1\n"));
    try testing.expectError(error.InvalidValue, parse(testing.allocator, "[risk]\nguard_daily_trade_cap = -3\n"));
}

test "container bind 0.0.0.0 is allowed" {
    var cfg = try parse(testing.allocator,
        \\[web]
        \\bind = "0.0.0.0:8080"
    );
    defer cfg.deinit();
    try testing.expectEqualStrings("0.0.0.0", cfg.webHost());
    try testing.expectEqual(@as(u16, 8080), cfg.webPort());
}

test "config hash changes with content" {
    var c1 = try parse(testing.allocator, "[app]\nenvironment = \"a\"");
    defer c1.deinit();
    var c2 = try parse(testing.allocator, "[app]\nenvironment = \"b\"");
    defer c2.deinit();
    try testing.expect(!std.mem.eql(u8, c1.hash(), c2.hash()));
}

test "multi-factor schedule keys parse with validation" {
    var cfg = try parse(testing.allocator,
        \\[agent]
        \\decision_interval_ms = 900000
        \\decision_interval_quiet_ms = 3600000
        \\decision_min_interval_ms = 180000
        \\active_hours_utc = "13-21"
        \\event_price_move = 0.005
        \\event_drawdown_step = 0.01
        \\llm_reflection_on_hold = true
    );
    defer cfg.deinit();
    try testing.expectEqual(@as(u32, 900_000), cfg.decision_interval_ms);
    try testing.expectEqual(@as(u32, 3_600_000), cfg.decision_interval_quiet_ms);
    try testing.expectEqual(@as(u32, 180_000), cfg.decision_min_interval_ms);
    try testing.expectEqualStrings("13-21", cfg.active_hours_utc);
    try testing.expect(cfg.event_price_move.eql(Decimal.parse("0.005") catch unreachable));
    try testing.expect(cfg.agent_llm_reflection_on_hold);

    try testing.expectError(error.InvalidValue, parse(testing.allocator,
        \\[agent]
        \\active_hours_utc = "25-3"
    ));
    try testing.expectError(error.InvalidValue, parse(testing.allocator,
        \\[agent]
        \\event_price_move = 1.5
    ));
    try testing.expectError(error.InvalidValue, parse(testing.allocator,
        \\[agent]
        \\event_drawdown_step = -0.01
    ));
}

test "volatility scheduling is opt-in and validates hysteresis independent of key order" {
    var defaults = try parse(testing.allocator, "");
    defer defaults.deinit();
    try testing.expect(defaults.volatility_enter.isZero());
    try testing.expectEqual(@as(u32, 180_000), defaults.volatility_interval_ms);

    var cfg = try parse(testing.allocator,
        \\[agent]
        \\volatility_exit = 0.006
        \\volatility_interval_ms = 180000
        \\volatility_exit_hold_ms = 900000
        \\volatility_enter = 0.01
    );
    defer cfg.deinit();
    try testing.expect(cfg.volatility_enter.eql(try Decimal.parse("0.01")));
    try testing.expect(cfg.volatility_exit.eql(try Decimal.parse("0.006")));
    try testing.expectEqual(@as(u32, 900_000), cfg.volatility_exit_hold_ms);

    const invalid = [_][]const u8{
        "[agent]\nvolatility_enter = -0.01",
        "[agent]\nvolatility_enter = 1",
        "[agent]\nvolatility_exit = -0.01",
        "[agent]\nvolatility_exit = 1",
        "[agent]\nvolatility_enter = 0.005",
        "[agent]\nvolatility_enter = 0.01\nvolatility_exit = 0.01",
        "[agent]\nvolatility_exit = 0.02\nvolatility_enter = 0.01",
        "[agent]\nvolatility_interval_ms = 0",
        "[agent]\nvolatility_interval_ms = 179999",
        "[agent]\nvolatility_interval_ms = 3600001",
        "[agent]\nvolatility_exit_hold_ms = 59999",
        "[agent]\nvolatility_exit_hold_ms = 3600001",
        "[agent]\nvolatility_flat_interval_ms = 179999",
        "[agent]\nvolatility_flat_interval_ms = 3600001",
    };
    for (invalid) |text| try testing.expectError(error.InvalidValue, parse(testing.allocator, text));

    // Flat-book spacing is opt-in: absent or 0 keeps the legacy cadence.
    try testing.expectEqual(@as(u32, 0), defaults.volatility_flat_interval_ms);
    var flat = try parse(testing.allocator, "[agent]\nvolatility_flat_interval_ms = 900000\n");
    defer flat.deinit();
    try testing.expectEqual(@as(u32, 900_000), flat.volatility_flat_interval_ms);
    var flat_off = try parse(testing.allocator, "[agent]\nvolatility_flat_interval_ms = 0\n");
    defer flat_off.deinit();
    try testing.expectEqual(@as(u32, 0), flat_off.volatility_flat_interval_ms);
}

test "proposal validity keys parse, default conservatively and reject nonsense" {
    var cfg = try parse(testing.allocator, "[agent]\nproposal_max_age_ms = 90000\nproposal_max_price_drift = 0.005\nproposal_max_book_drift = 0.02\n");
    defer cfg.deinit();
    try testing.expectEqual(@as(u32, 90_000), cfg.proposal_max_age_ms);
    try testing.expect(cfg.proposal_max_price_drift.eql(try Decimal.parse("0.005")));
    try testing.expect(cfg.proposal_max_book_drift.eql(try Decimal.parse("0.02")));
    var def = try parse(testing.allocator, "[agent]\nmodel = \"x\"\n");
    defer def.deinit();
    try testing.expectEqual(@as(u32, 300_000), def.proposal_max_age_ms);
    try testing.expectError(error.InvalidValue, parse(testing.allocator, "[agent]\nproposal_max_age_ms = 0\n"));
    try testing.expectError(error.InvalidValue, parse(testing.allocator, "[agent]\nproposal_max_price_drift = 1\n"));
    try testing.expectError(error.InvalidValue, parse(testing.allocator, "[agent]\nproposal_max_book_drift = 0\n"));
}

test "LLM timeout defaults, whitelist, validation and environment overrides" {
    const t = std.testing;
    var defaults = try parse(t.allocator, "");
    defer defaults.deinit();
    try t.expectEqual(@as(u32, 0), defaults.connect_timeout_ms);
    try t.expectEqual(@as(u32, 0), defaults.request_timeout_ms);
    var cfg = try parse(t.allocator, "[agent]\nconnect_timeout_ms=200\nrequest_timeout_ms=500\ndecision_timeout_ms=1000");
    defer cfg.deinit();
    try t.expectEqual(@as(u32, 200), cfg.connect_timeout_ms);
    try t.expectEqual(@as(u32, 500), cfg.request_timeout_ms);
    try cfg.applyLlmTimeoutOverrides("100", "400");
    try t.expectEqual(@as(u32, 100), cfg.connect_timeout_ms);
    try t.expectEqual(@as(u32, 400), cfg.request_timeout_ms);
    try cfg.applyLlmTimeoutOverrides(null, null);
    try t.expectError(error.InvalidValue, cfg.applyLlmTimeoutOverrides("1000", "300"));
    try t.expectEqual(@as(u32, 400), cfg.request_timeout_ms);
    for ([_][]const u8{ "-1", "4294967296", "bad", "" }) |bad| {
        try t.expectError(error.InvalidValue, cfg.applyLlmTimeoutOverrides(bad, null));
        try t.expectError(error.InvalidValue, cfg.applyLlmTimeoutOverrides(null, bad));
    }
    try cfg.applyLlmTimeoutOverrides("0", "0");
    try t.expectEqual(@as(u32, 0), cfg.connect_timeout_ms);
    try t.expectEqual(@as(u32, 0), cfg.request_timeout_ms);
    try t.expectError(error.InvalidValue, parse(t.allocator, "[agent]\ndecision_timeout_ms=200\nconnect_timeout_ms=200"));
    try t.expectError(error.InvalidValue, parse(t.allocator, "[agent]\nconnect_timeout_ms=201\ndecision_timeout_ms=200"));
    try t.expectError(error.InvalidValue, parse(t.allocator, "[agent]\nconnect_timeout_ms=-1"));
    try t.expectError(error.InvalidValue, parse(t.allocator, "[agent]\nrequest_timeout_ms=bad"));
    try t.expectError(error.UnknownKey, parse(t.allocator, "[agent]\nconnect_timout_ms=200"));
}

test "LLM retry keys are whitelisted and preserve defaults" {
    const t = std.testing;
    var defaults = try parse(t.allocator, "");
    defer defaults.deinit();
    try t.expectEqual(@as(bool, false), defaults.llm_resilience_enabled);
    try t.expectEqual(@as(bool, true), defaults.llm_retry_on_timeout);
    try t.expectEqual(@as(u32, 1), defaults.llm_retry_max);
    try t.expectEqual(@as(u32, 500), defaults.llm_retry_backoff_ms);
    try t.expectEqual(@as(u32, 250), defaults.llm_retry_jitter_ms);
    try t.expectEqual(@as(u32, 2), defaults.llm_retry_5xx_max);
    var cfg = try parse(t.allocator, "[agent]\nllm_resilience_enabled=true\nllm_retry_on_timeout=false\nllm_retry_max=3\nllm_retry_backoff_ms=10\nllm_retry_jitter_ms=20\nllm_retry_5xx_max=4");
    defer cfg.deinit();
    try t.expect(cfg.llm_resilience_enabled);
    try t.expect(!cfg.llm_retry_on_timeout);
    try t.expectEqual(@as(u32, 3), cfg.llm_retry_max);
    try t.expectEqual(@as(u32, 10), cfg.llm_retry_backoff_ms);
    try t.expectEqual(@as(u32, 20), cfg.llm_retry_jitter_ms);
    try t.expectEqual(@as(u32, 4), cfg.llm_retry_5xx_max);
    try cfg.applyLlmRetryOverrides(.{ "false", "true", "1", "500", "250", "2" });
    try t.expectEqual(@as(bool, false), cfg.llm_resilience_enabled);
    try t.expectEqual(@as(bool, true), cfg.llm_retry_on_timeout);
    try t.expectEqual(@as(u32, 1), cfg.llm_retry_max);
    try t.expectEqual(@as(u32, 500), cfg.llm_retry_backoff_ms);
    try t.expectEqual(@as(u32, 250), cfg.llm_retry_jitter_ms);
    try t.expectEqual(@as(u32, 2), cfg.llm_retry_5xx_max);
    try t.expectError(error.InvalidValue, cfg.applyLlmRetryOverrides(.{ "true", null, "-1", null, null, null }));
    try t.expect(!cfg.llm_resilience_enabled);
    try t.expectError(error.InvalidValue, cfg.applyLlmRetryOverrides(.{ "invalid", null, null, null, null, null }));
    try t.expectError(error.UnknownKey, parse(t.allocator, "[agent]\nllm_retry_unknown=1"));
    try t.expectError(error.InvalidValue, parse(t.allocator, "[agent]\nllm_resilience_enabled=invalid"));
    try t.expectError(error.InvalidValue, parse(t.allocator, "[agent]\nllm_retry_on_timeout=invalid"));
    try t.expectError(error.InvalidValue, parse(t.allocator, "[agent]\nllm_retry_max=-1"));
    try t.expectError(error.InvalidValue, parse(t.allocator, "[agent]\nllm_retry_backoff_ms=-1"));
    try t.expectError(error.InvalidValue, parse(t.allocator, "[agent]\nllm_retry_jitter_ms=-1"));
    try t.expectError(error.InvalidValue, parse(t.allocator, "[agent]\nllm_retry_5xx_max=-1"));
}

test "LLM error switches default off and remain whitelisted" {
    var defaults = try parse(testing.allocator, "");
    defer defaults.deinit();
    try testing.expect(!defaults.llm_error_persist_enabled);
    try testing.expectEqual(@as(u32, 0), defaults.llm_error_retain_days);
    var enabled = try parse(testing.allocator, "[agent]\nllm_error_persist_enabled = true\n[storage]\nllm_error_retain_days = 180\n");
    defer enabled.deinit();
    try testing.expect(enabled.llm_error_persist_enabled);
    try testing.expectEqual(@as(u32, 180), enabled.llm_error_retain_days);
    try testing.expectError(error.InvalidValue, parse(testing.allocator, "[storage]\nllm_error_retain_days = -1\n"));
    try testing.expectError(error.InvalidValue, parse(testing.allocator, "[agent]\nllm_error_persist_enabled = 1\n"));
    try testing.expectError(error.UnknownKey, parse(testing.allocator, "[agent]\nllm_errors_enabled = true\n"));
    try testing.expectError(error.UnknownKey, parse(testing.allocator, "[storage]\nllm_errors_retain_days = 180\n"));
}

test "circuit breaker defaults, whitelist, validation and env overrides" {
    var defaults = try parse(testing.allocator, "");
    defer defaults.deinit();
    try testing.expect(!defaults.circuit_breaker_enabled);
    try testing.expectEqual(.observe, defaults.circuit_breaker_mode);
    try testing.expectEqual(@as(u32, 3), defaults.circuit_breaker_failures);
    try testing.expectEqual(@as(u32, 720_000), defaults.circuit_breaker_open_ms);
    try testing.expectEqual(@as(u32, 1), defaults.circuit_breaker_half_open_probes);
    var cfg = try parse(testing.allocator,
        \\[agent]
        \\circuit_breaker_enabled = true
        \\circuit_breaker_mode = "enforce"
        \\circuit_breaker_failures = 4
        \\circuit_breaker_open_ms = 1000
        \\circuit_breaker_half_open_probes = 2
    );
    defer cfg.deinit();
    try testing.expect(cfg.circuit_breaker_enabled);
    try testing.expectEqual(.enforce, cfg.circuit_breaker_mode);
    try testing.expectEqual(@as(u32, 4), cfg.circuit_breaker_failures);
    try testing.expectEqual(@as(u32, 1000), cfg.circuit_breaker_open_ms);
    try testing.expectEqual(@as(u32, 2), cfg.circuit_breaker_half_open_probes);
    inline for (.{ "circuit_breaker_failures", "circuit_breaker_open_ms", "circuit_breaker_half_open_probes" }) |key| {
        inline for (.{ "0", "-1", "4294967296", "no" }) |v| {
            try testing.expectError(error.InvalidValue, parse(testing.allocator, "[agent]\n" ++ key ++ " = " ++ v));
        }
    }
    try testing.expectError(error.InvalidValue, parse(testing.allocator, "[agent]\ncircuit_breaker_mode = \"other\""));
    try testing.expectError(error.InvalidValue, parse(testing.allocator, "[agent]\ncircuit_breaker_enabled = 1"));
    try testing.expectError(error.UnknownKey, parse(testing.allocator, "[agent]\ncircuit_breaker_typo = true"));
    var env = std.process.Environ.Map.init(testing.allocator);
    defer env.deinit();
    try applyCircuitBreakerEnv(&cfg, &env);
    try testing.expect(cfg.circuit_breaker_enabled);
    try env.put("LLM_CIRCUIT_BREAKER_ENABLED", "false");
    try env.put("LLM_CB_MODE", "observe");
    try env.put("LLM_CB_FAILURES", "5");
    try env.put("LLM_CB_OPEN_MS", "2000");
    try applyCircuitBreakerEnv(&cfg, &env);
    try testing.expect(!cfg.circuit_breaker_enabled);
    try testing.expectEqual(.observe, cfg.circuit_breaker_mode);
    try testing.expectEqual(@as(u32, 5), cfg.circuit_breaker_failures);
    try testing.expectEqual(@as(u32, 2000), cfg.circuit_breaker_open_ms);
    inline for (.{ "LLM_CIRCUIT_BREAKER_ENABLED", "LLM_CB_MODE", "LLM_CB_FAILURES", "LLM_CB_OPEN_MS" }) |key| {
        var bad = std.process.Environ.Map.init(testing.allocator);
        defer bad.deinit();
        try bad.put(key, "invalid");
        try testing.expectError(error.InvalidValue, applyCircuitBreakerEnv(&cfg, &bad));
    }
}

test "LLM alert keys are explicit, opt-in, and positive" {
    var defaults = try parse(testing.allocator, "");
    defer defaults.deinit();
    try testing.expect(!defaults.llm_alert_enabled and !defaults.alert_webhook_enabled);
    try testing.expectEqual(@as(u32, 2), defaults.llm_alert_streak);
    try testing.expectEqual(@as(u32, 1_800_000), defaults.llm_alert_window_ms);
    try testing.expectEqual(@as(u32, 3), defaults.llm_alert_window_count);
    try testing.expectEqual(@as(u32, 1_800_000), defaults.llm_stale_ms);
    try testing.expectEqual(@as(u32, 5_000), defaults.alert_webhook_timeout_ms);
    var cfg = try parse(testing.allocator,
        \\[agent]
        \\llm_alert_enabled = true
        \\llm_alert_streak = 4
        \\llm_alert_window_ms = 1000
        \\llm_alert_window_count = 5
        \\llm_stale_ms = 2000
        \\alert_webhook_enabled = true
        \\alert_webhook_timeout_ms = 3000
    );
    defer cfg.deinit();
    try testing.expect(cfg.llm_alert_enabled and cfg.alert_webhook_enabled);
    try testing.expectEqual(@as(u32, 4), cfg.llm_alert_streak);
    try testing.expectEqual(@as(u32, 1000), cfg.llm_alert_window_ms);
    try testing.expectEqual(@as(u32, 5), cfg.llm_alert_window_count);
    try testing.expectEqual(@as(u32, 2000), cfg.llm_stale_ms);
    try testing.expectEqual(@as(u32, 3000), cfg.alert_webhook_timeout_ms);
    inline for (.{ "llm_alert_streak", "llm_alert_window_ms", "llm_alert_window_count", "llm_stale_ms", "alert_webhook_timeout_ms" }) |key| {
        try testing.expectError(error.InvalidValue, parse(testing.allocator, "[agent]\n" ++ key ++ " = 0"));
        try testing.expectError(error.InvalidValue, parse(testing.allocator, "[agent]\n" ++ key ++ " = -1"));
    }
    try testing.expectError(error.InvalidValue, parse(testing.allocator, "[agent]\nllm_alert_enabled = 1"));
    try testing.expectError(error.UnknownKey, parse(testing.allocator, "[agent]\nalert_webhook_url = \"https://example.invalid\""));
    try testing.expectError(error.UnknownKey, parse(testing.allocator, "[agent]\nllm_alert_unknown = true"));
}
