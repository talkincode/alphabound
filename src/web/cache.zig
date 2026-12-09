//! Dashboard JSON cache layer: seqlock-published state + pre-rendered API
//! blobs the web thread serves lock-free. Extracted from main.zig; the core
//! loop is the single writer, web connections are readers.

const std = @import("std");
const state = @import("../core/state.zig");
const web = @import("server.zig");
const web_auth = @import("auth.zig");
const storage = @import("../storage/db.zig");
const shadow_bench = @import("../core/shadow_bench.zig");
const okx_rest = @import("../exchange/okx/rest.zig");
const config = @import("../config.zig");
const memory = @import("../memory/store.zig");
const latency = @import("../observability/latency.zig");
const resources = @import("../observability/resources.zig");
const openai = @import("../agent/openai.zig");
const clock = @import("../core/clock.zig");
const review = @import("review.zig");
const intel_inbox = @import("../intel/inbox.zig");
const analytics = @import("../analytics/ab_factor.zig");
const external = @import("../tools/external.zig");
const scheduler = @import("../core/scheduler.zig");
const params_store = @import("../params/store.zig");
const dec = @import("../core/decimal.zig");

fn nowMs() i64 {
    return clock.SystemClock.clock().wallMs();
}

pub const EQUITY_JSON_BUFFER_BYTES: usize = 96 * 1024;
pub const EVENTS_JSON_BUFFER_BYTES: usize = 32 * 1024;
/// Non-ok agent runs (newest 300, ~200 B each) for /api/v1/agent-runs filters.
pub const AGENT_PROBLEMS_BUFFER_BYTES: usize = 65536;
pub const AGENT_PROBLEMS_LIMIT: i64 = 300;
/// Bucketed long-horizon equity (≈340 rows × ≤330 B, see EquityRepo.listLongJson).
pub const EQUITY_LONG_BUFFER_BYTES: usize = 131072;
/// Downsampled ~48h equity span for `since` / `until` / `step`. Kept under the
/// HTTP body buffer so a filtered copy still fits.
pub const EQUITY_SPAN_BUFFER_BYTES: usize = 160 * 1024;
const AGENT_PROBLEMS_REFRESH_MS: i64 = 30 * std.time.ms_per_s;
const EQUITY_LONG_REFRESH_MS: i64 = 15 * std.time.ms_per_min;
const EQUITY_SPAN_REFRESH_MS: i64 = 60 * std.time.ms_per_s;
const equity_span_empty: []const u8 = "{\"stored_step_minutes\":1,\"window_start\":null,\"cached_from\":null,\"cached_to\":null,\"points\":[]}";

pub const WebState = struct {
    /// Seqlock: odd = write in progress. Writers (core loop and the slow
    /// lanes publishing their own caches) are serialized by `write_lock`; many
    /// readers (web connections) never block — no Io dependency.
    seq: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
    write_lock: std.atomic.Mutex = .unlocked,
    snapshot: state.PortfolioState = .{},
    ready: bool = false,
    config_hash: [71]u8 = @splat(0),
    /// Set once at boot (main owns the literals / embedded blob).
    software_version: []const u8 = "",
    index_html: []const u8 = "",
    /// Pre-rendered JSON blobs (owned buffers inside WebState).
    agent_runs_buf: [24576]u8 = undefined,
    agent_runs_len: usize = 2,
    /// 64KiB accommodates the 240-sample (~4h) dashboard target at current
    /// row sizes, with an adaptive fallback for unusually large values.
    equity_buf: [EQUITY_JSON_BUFFER_BYTES]u8 = undefined,
    equity_len: usize = 2,
    agent_problems_buf: [AGENT_PROBLEMS_BUFFER_BYTES]u8 = undefined,
    agent_problems_len: usize = 2,
    equity_long_buf: [EQUITY_LONG_BUFFER_BYTES]u8 = undefined,
    equity_long_len: usize = 2,
    /// ~48h downsampled 1m span (`since` / `until` / `step`).
    equity_span_buf: [EQUITY_SPAN_BUFFER_BYTES]u8 = undefined,
    equity_span_len: usize = equity_span_empty.len,
    /// Core-loop only; throttle the slow history queries.
    agent_problems_refreshed_ms: i64 = 0,
    equity_long_refreshed_ms: i64 = 0,
    equity_span_refreshed_ms: i64 = 0,
    /// Sized for the 40-row feed under typical event payloads; cache rendering
    /// reports truncation and retries at the largest fitting row count.
    events_buf: [EVENTS_JSON_BUFFER_BYTES]u8 = undefined,
    events_len: usize = 2,
    shadow_buf: [512]u8 = undefined,
    shadow_len: usize = 2,
    /// Multi-timeframe candles JSON (分时/1m…1D); sized for ~1k bars total.
    candles_buf: [131072]u8 = undefined,
    candles_len: usize = 2,
    memories_buf: [24576]u8 = undefined,
    memories_len: usize = 2,
    system_buf: [8192]u8 = undefined,
    system_len: usize = 2,
    decisions_buf: [49152]u8 = undefined,
    decisions_len: usize = 2,
    /// Bundle: {"orders":[...],"fills":[...]}. Sized for 80 orders (~320 B
    /// each) + 80 fills (~220 B each); undersizing silently emptied the
    /// fills feed in production (list query overflow → catch "[]").
    orders_buf: [65536]u8 = undefined,
    orders_len: usize = 2,
    /// 复盘 chat transcripts (recent turns, newest first).
    review_buf: [49152]u8 = undefined,
    review_len: usize = 2,
    /// Last requested 复盘 context window: {"decision_id":..,"events":[..]}.
    review_ctx_buf: [24576]u8 = undefined,
    review_ctx_len: usize = 2,
    /// Review request mailbox (web thread enqueues, core loop drains).
    review_inbox: ?*review.Inbox = null,
    /// Recent scheduled-audit reports (newest first).
    audit_buf: [24576]u8 = undefined,
    audit_len: usize = 2,
    /// Recent 定期复盘 reports (newest first; 8h + weekly cycles).
    periodic_buf: [49152]u8 = undefined,
    periodic_len: usize = 2,
    /// AB 因子复盘 analytics blob (experimental; sized for 48h/5m + IC rows).
    /// Must match the worst-case test in src/analytics/ab_factor.zig.
    analytics_buf: [131072]u8 = undefined,
    analytics_len: usize = 2,
    /// Opt-in redacted LLM failure history.
    llm_errors_buf: [131072]u8 = undefined,
    llm_errors_len: usize = 2,
    /// Durable LLM / portfolio / trading statistics (UTC windows).
    statistics_buf: [98304]u8 = undefined,
    statistics_len: usize = 2,
    /// Signed intel history for Dashboard / MCP list.
    intel_buf: [49152]u8 = undefined,
    intel_len: usize = 2,
    /// Fear & Greed daily curve (alternative.me; ~90 points).
    sentiment_buf: [8192]u8 = undefined,
    sentiment_len: usize = 2,
    /// Active dynamic-parameter version (read-only).
    params_buf: [4096]u8 = undefined,
    params_len: usize = 2,
    /// Recent parameter versions, newest first.
    param_versions_buf: [16384]u8 = undefined,
    param_versions_len: usize = 2,
    intel_inbox: ?*intel_inbox.Inbox = null,
    intel_hmac: []const u8 = "",
    operator_hint_hmac: []const u8 = "",
    /// Stable for the process. The web thread opens it only for parameter writes.
    param_db_path: [:0]const u8 = "",
    param_allow_unbacked_apply: bool = false,
    /// Absolute notional floor for the backtest gate. The trading loop keeps
    /// its own copy from config and does not read this field.
    param_min_trade_notional: dec.Decimal = dec.Decimal.zero,
    /// Manual strategy-review trigger. The review lane consumes it off the
    /// trading loop; the web thread only sets the flag.
    strategy_review_kick: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    strategy_review_running: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    /// Private writing lane controls (never public).
    cycle_inbox: @import("../risk/cycle.zig").Inbox = .{},
    cycle_limit: dec.Decimal = dec.Decimal.fromRaw(10_000_000),
    writing_kick_article: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    writing_kick_journal: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    writing_running: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    writing_enabled: bool = true,
    writing_daily_article_limit: u32 = 2,
    writing_daily_journal_limit: u32 = 6,
    /// Dashboard / MCP auth (optional; empty token = open).
    auth_cfg: web_auth.Config = .{},
    cred_store: ?*web_auth.CredStore = null,
    challenges: ?*web_auth.ChallengeBank = null,
    fail_guard: ?*web_auth.FailGuard = null,
    trust_proxy: bool = false,
    trusted_proxy_hops: u32 = 1,

    pub fn initEmpty(self: *WebState) void {
        @memcpy(self.agent_runs_buf[0..2], "[]");
        self.agent_runs_len = 2;
        @memcpy(self.equity_buf[0..2], "[]");
        self.equity_len = 2;
        @memcpy(self.agent_problems_buf[0..2], "[]");
        self.agent_problems_len = 2;
        @memcpy(self.equity_long_buf[0..2], "[]");
        self.equity_long_len = 2;
        @memcpy(self.equity_span_buf[0..equity_span_empty.len], equity_span_empty);
        self.equity_span_len = equity_span_empty.len;
        @memcpy(self.events_buf[0..2], "[]");
        self.events_len = 2;
        @memcpy(self.shadow_buf[0..2], "{}");
        self.shadow_len = 2;
        @memcpy(self.candles_buf[0..2], "[]");
        self.candles_len = 2;
        @memcpy(self.memories_buf[0..2], "[]");
        self.memories_len = 2;
        @memcpy(self.system_buf[0..2], "{}");
        self.system_len = 2;
        @memcpy(self.decisions_buf[0..2], "[]");
        self.decisions_len = 2;
        const empty_orders = "{\"orders\":[],\"fills\":[]}";
        @memcpy(self.orders_buf[0..empty_orders.len], empty_orders);
        self.orders_len = empty_orders.len;
        @memcpy(self.review_buf[0..2], "[]");
        self.review_len = 2;
        @memcpy(self.review_ctx_buf[0..2], "{}");
        self.review_ctx_len = 2;
        @memcpy(self.audit_buf[0..2], "[]");
        self.audit_len = 2;
        @memcpy(self.periodic_buf[0..2], "[]");
        self.periodic_len = 2;
        @memcpy(self.analytics_buf[0..2], "{}");
        self.analytics_len = 2;
        @memcpy(self.llm_errors_buf[0..2], "[]");
        self.llm_errors_len = 2;
        @memcpy(self.statistics_buf[0..2], "{}");
        self.statistics_len = 2;
        @memcpy(self.intel_buf[0..2], "[]");
        self.intel_len = 2;
        @memcpy(self.sentiment_buf[0..2], "{}");
        self.sentiment_len = 2;
        @memcpy(self.params_buf[0..2], "{}");
        self.params_len = 2;
        @memcpy(self.param_versions_buf[0..2], "[]");
        self.param_versions_len = 2;
    }

    pub fn refreshParamsCache(self: *WebState, database: *storage.Db) void {
        var active_buf: [4096]u8 = undefined;
        if (params_store.writeActiveJson(database, &active_buf)) |body| {
            self.setJson(.params, body);
        } else |_| {}
        var versions_buf: [16384]u8 = undefined;
        if (params_store.writeVersionsJson(database, &versions_buf)) |body| {
            self.setJson(.param_versions, body);
        } else |_| {}
    }

    pub fn contextFn(userdata: ?*anyopaque) web.Context {
        // Process-static copies so returned Context slices stay stable across
        // handle()/copyBody even if the core loop mutates WebState mid-request.
        // Safe: web accept loop is single-threaded.
        const Tls = struct {
            var agent: [24576]u8 = undefined;
            var equity: [EQUITY_JSON_BUFFER_BYTES]u8 = undefined;
            var agent_problems: [AGENT_PROBLEMS_BUFFER_BYTES]u8 = undefined;
            var equity_long: [EQUITY_LONG_BUFFER_BYTES]u8 = undefined;
            var equity_span: [EQUITY_SPAN_BUFFER_BYTES]u8 = undefined;
            var events: [EVENTS_JSON_BUFFER_BYTES]u8 = undefined;
            var shadow: [512]u8 = undefined;
            var candles: [131072]u8 = undefined;
            var memories: [24576]u8 = undefined;
            var system: [8192]u8 = undefined;
            var decisions: [49152]u8 = undefined;
            var orders: [65536]u8 = undefined;
            var review_chats: [49152]u8 = undefined;
            var review_ctx: [24576]u8 = undefined;
            var audit: [24576]u8 = undefined;
            var periodic: [49152]u8 = undefined;
            var analytics: [131072]u8 = undefined;
            var llm_errors: [131072]u8 = undefined;
            var statistics: [98304]u8 = undefined;
            var intel: [49152]u8 = undefined;
            var sentiment: [8192]u8 = undefined;
            var params: [4096]u8 = undefined;
            var param_versions: [16384]u8 = undefined;
            var config_hash: [71]u8 = undefined;
            var agent_len: usize = 2;
            var equity_len: usize = 2;
            var agent_problems_len: usize = 2;
            var equity_long_len: usize = 2;
            var equity_span_len: usize = equity_span_empty.len;
            var events_len: usize = 2;
            var shadow_len: usize = 2;
            var candles_len: usize = 2;
            var memories_len: usize = 2;
            var system_len: usize = 2;
            var decisions_len: usize = 2;
            var orders_len: usize = 2;
            var review_len: usize = 2;
            var review_ctx_len: usize = 2;
            var audit_len: usize = 2;
            var periodic_len: usize = 2;
            var analytics_len: usize = 2;
            var statistics_len: usize = 2;
            var intel_len: usize = 2;
            var sentiment_len: usize = 2;
            var params_len: usize = 2;
            var param_versions_len: usize = 2;
        };
        const self: *WebState = @ptrCast(@alignCast(userdata.?));
        while (true) {
            const s1 = self.seq.load(.acquire);
            if (s1 % 2 == 1) {
                std.atomic.spinLoopHint();
                continue;
            }
            const snap = self.snapshot;
            const ready = self.ready;
            const al = self.agent_runs_len;
            const el = self.equity_len;
            const apl = self.agent_problems_len;
            const ell = self.equity_long_len;
            const esl = self.equity_span_len;
            const vl = self.events_len;
            const sl = self.shadow_len;
            const cl = self.candles_len;
            const ml = self.memories_len;
            const yl = self.system_len;
            const dl = self.decisions_len;
            const ol = self.orders_len;
            const rl = self.review_len;
            const rcl = self.review_ctx_len;
            const aul = self.audit_len;
            const pdl = self.periodic_len;
            const anl = self.analytics_len;
            const stl = self.statistics_len;
            const llm_errors_len = self.llm_errors_len;
            const il = self.intel_len;
            const sel = self.sentiment_len;
            const pal = self.params_len;
            const pvl = self.param_versions_len;
            if (llm_errors_len > Tls.llm_errors.len or al > Tls.agent.len or el > Tls.equity.len or apl > Tls.agent_problems.len or ell > Tls.equity_long.len or esl > Tls.equity_span.len or vl > Tls.events.len or sl > Tls.shadow.len or cl > Tls.candles.len or ml > Tls.memories.len or yl > Tls.system.len or dl > Tls.decisions.len or ol > Tls.orders.len or rl > Tls.review_chats.len or rcl > Tls.review_ctx.len or aul > Tls.audit.len or pdl > Tls.periodic.len or anl > Tls.analytics.len or stl > Tls.statistics.len or il > Tls.intel.len or sel > Tls.sentiment.len or pal > Tls.params.len or pvl > Tls.param_versions.len) {
                std.atomic.spinLoopHint();
                continue;
            }
            @memcpy(Tls.agent[0..al], self.agent_runs_buf[0..al]);
            @memcpy(Tls.equity[0..el], self.equity_buf[0..el]);
            @memcpy(Tls.agent_problems[0..apl], self.agent_problems_buf[0..apl]);
            @memcpy(Tls.equity_long[0..ell], self.equity_long_buf[0..ell]);
            @memcpy(Tls.equity_span[0..esl], self.equity_span_buf[0..esl]);
            @memcpy(Tls.events[0..vl], self.events_buf[0..vl]);
            @memcpy(Tls.shadow[0..sl], self.shadow_buf[0..sl]);
            @memcpy(Tls.candles[0..cl], self.candles_buf[0..cl]);
            @memcpy(Tls.memories[0..ml], self.memories_buf[0..ml]);
            @memcpy(Tls.system[0..yl], self.system_buf[0..yl]);
            @memcpy(Tls.decisions[0..dl], self.decisions_buf[0..dl]);
            @memcpy(Tls.orders[0..ol], self.orders_buf[0..ol]);
            @memcpy(Tls.review_chats[0..rl], self.review_buf[0..rl]);
            @memcpy(Tls.review_ctx[0..rcl], self.review_ctx_buf[0..rcl]);
            @memcpy(Tls.audit[0..aul], self.audit_buf[0..aul]);
            @memcpy(Tls.periodic[0..pdl], self.periodic_buf[0..pdl]);
            @memcpy(Tls.analytics[0..anl], self.analytics_buf[0..anl]);
            @memcpy(Tls.llm_errors[0..llm_errors_len], self.llm_errors_buf[0..llm_errors_len]);
            @memcpy(Tls.statistics[0..stl], self.statistics_buf[0..stl]);
            @memcpy(Tls.intel[0..il], self.intel_buf[0..il]);
            @memcpy(Tls.sentiment[0..sel], self.sentiment_buf[0..sel]);
            @memcpy(Tls.params[0..pal], self.params_buf[0..pal]);
            @memcpy(Tls.param_versions[0..pvl], self.param_versions_buf[0..pvl]);
            @memcpy(Tls.config_hash[0..], self.config_hash[0..]);
            Tls.agent_len = al;
            Tls.equity_len = el;
            Tls.agent_problems_len = apl;
            Tls.equity_long_len = ell;
            Tls.equity_span_len = esl;
            Tls.events_len = vl;
            Tls.shadow_len = sl;
            Tls.candles_len = cl;
            Tls.memories_len = ml;
            Tls.system_len = yl;
            Tls.decisions_len = dl;
            Tls.orders_len = ol;
            Tls.review_len = rl;
            Tls.review_ctx_len = rcl;
            Tls.audit_len = aul;
            Tls.periodic_len = pdl;
            Tls.analytics_len = anl;
            Tls.statistics_len = stl;
            Tls.intel_len = il;
            Tls.sentiment_len = sel;
            Tls.params_len = pal;
            Tls.param_versions_len = pvl;
            const s2 = self.seq.load(.acquire);
            if (s1 == s2) {
                return .{
                    .snapshot = snap,
                    .ready = ready,
                    .software_version = self.software_version,
                    .config_hash = Tls.config_hash[0..],
                    .agent_runs_json = Tls.agent[0..Tls.agent_len],
                    .equity_json = Tls.equity[0..Tls.equity_len],
                    .agent_problems_json = Tls.agent_problems[0..Tls.agent_problems_len],
                    .equity_long_json = Tls.equity_long[0..Tls.equity_long_len],
                    .equity_span_json = Tls.equity_span[0..Tls.equity_span_len],
                    .events_json = Tls.events[0..Tls.events_len],
                    .shadow_json = Tls.shadow[0..Tls.shadow_len],
                    .candles_json = Tls.candles[0..Tls.candles_len],
                    .memories_json = Tls.memories[0..Tls.memories_len],
                    .system_json = Tls.system[0..Tls.system_len],
                    .decisions_json = Tls.decisions[0..Tls.decisions_len],
                    .orders_json = Tls.orders[0..Tls.orders_len],
                    .review_json = Tls.review_chats[0..Tls.review_len],
                    .review_ctx_json = Tls.review_ctx[0..Tls.review_ctx_len],
                    .review_inbox = self.review_inbox,
                    .audit_json = Tls.audit[0..Tls.audit_len],
                    .periodic_json = Tls.periodic[0..Tls.periodic_len],
                    .analytics_json = Tls.analytics[0..Tls.analytics_len],
                    .llm_errors_json = Tls.llm_errors[0..llm_errors_len],
                    .statistics_json = Tls.statistics[0..Tls.statistics_len],
                    .intel_json = Tls.intel[0..Tls.intel_len],
                    .sentiment_json = Tls.sentiment[0..Tls.sentiment_len],
                    .params_json = Tls.params[0..Tls.params_len],
                    .param_versions_json = Tls.param_versions[0..Tls.param_versions_len],
                    .intel_inbox = self.intel_inbox,
                    .intel_hmac = self.intel_hmac,
                    .operator_hint_hmac = self.operator_hint_hmac,
                    .param_db_path = self.param_db_path,
                    .param_allow_unbacked_apply = self.param_allow_unbacked_apply,
                    .param_min_trade_notional = self.param_min_trade_notional,
                    .strategy_review_kick = &self.strategy_review_kick,
                    .strategy_review_running = &self.strategy_review_running,
                    .cycle_inbox = &self.cycle_inbox,
                    .cycle_limit = self.cycle_limit,
                    .writing_kick_article = &self.writing_kick_article,
                    .writing_kick_journal = &self.writing_kick_journal,
                    .writing_running = &self.writing_running,
                    .writing_enabled = self.writing_enabled,
                    .writing_daily_article_limit = self.writing_daily_article_limit,
                    .writing_daily_journal_limit = self.writing_daily_journal_limit,
                    .index_html = self.index_html,
                    .auth_cfg = self.auth_cfg,
                    .cred_store = self.cred_store,
                    .challenges = self.challenges,
                    .fail_guard = self.fail_guard,
                    .trust_proxy = self.trust_proxy,
                    .trusted_proxy_hops = self.trusted_proxy_hops,
                };
            }
        }
    }

    /// Seqlock read of the portfolio snapshot. The strategy-review lane uses
    /// drawdown and risk mode; it does not take the trading-loop lock.
    pub fn readSnapshot(self: *WebState) state.PortfolioState {
        while (true) {
            const s1 = self.seq.load(.acquire);
            if (s1 % 2 == 1) {
                std.atomic.spinLoopHint();
                continue;
            }
            const snap = self.snapshot;
            if (self.seq.load(.acquire) == s1) return snap;
        }
    }

    fn beginWrite(self: *WebState) void {
        while (!self.write_lock.tryLock()) std.atomic.spinLoopHint();
        _ = self.seq.fetchAdd(1, .acq_rel); // odd: writing
    }

    fn endWrite(self: *WebState) void {
        _ = self.seq.fetchAdd(1, .release); // even: stable
        self.write_lock.unlock();
    }

    pub fn update(self: *WebState, snap: state.PortfolioState, ready: bool) void {
        self.beginWrite();
        self.snapshot = snap;
        self.ready = ready;
        self.endWrite();
    }

    pub fn setJson(self: *WebState, comptime which: enum { agent, agent_problems, equity, equity_long, equity_span, events, shadow, candles, memories, system, decisions, orders, review, review_ctx, audit, periodic, analytics, statistics, llm_errors, intel, sentiment, params, param_versions }, src: []const u8) void {
        self.beginWrite();
        switch (which) {
            .agent => {
                const n = @min(src.len, self.agent_runs_buf.len);
                @memcpy(self.agent_runs_buf[0..n], src[0..n]);
                self.agent_runs_len = n;
            },
            .equity => {
                const n = @min(src.len, self.equity_buf.len);
                @memcpy(self.equity_buf[0..n], src[0..n]);
                self.equity_len = n;
            },
            .agent_problems => {
                const n = @min(src.len, self.agent_problems_buf.len);
                @memcpy(self.agent_problems_buf[0..n], src[0..n]);
                self.agent_problems_len = n;
            },
            .equity_long => {
                const n = @min(src.len, self.equity_long_buf.len);
                @memcpy(self.equity_long_buf[0..n], src[0..n]);
                self.equity_long_len = n;
            },
            .equity_span => {
                const n = @min(src.len, self.equity_span_buf.len);
                @memcpy(self.equity_span_buf[0..n], src[0..n]);
                self.equity_span_len = n;
            },
            .events => {
                const n = @min(src.len, self.events_buf.len);
                @memcpy(self.events_buf[0..n], src[0..n]);
                self.events_len = n;
            },
            .shadow => {
                const n = @min(src.len, self.shadow_buf.len);
                @memcpy(self.shadow_buf[0..n], src[0..n]);
                self.shadow_len = n;
            },
            .candles => {
                const n = @min(src.len, self.candles_buf.len);
                @memcpy(self.candles_buf[0..n], src[0..n]);
                self.candles_len = n;
            },
            .memories => {
                const n = @min(src.len, self.memories_buf.len);
                @memcpy(self.memories_buf[0..n], src[0..n]);
                self.memories_len = n;
            },
            .system => {
                const n = @min(src.len, self.system_buf.len);
                @memcpy(self.system_buf[0..n], src[0..n]);
                self.system_len = n;
            },
            .decisions => {
                const n = @min(src.len, self.decisions_buf.len);
                @memcpy(self.decisions_buf[0..n], src[0..n]);
                self.decisions_len = n;
            },
            .orders => {
                const n = @min(src.len, self.orders_buf.len);
                @memcpy(self.orders_buf[0..n], src[0..n]);
                self.orders_len = n;
            },
            .review => {
                const n = @min(src.len, self.review_buf.len);
                @memcpy(self.review_buf[0..n], src[0..n]);
                self.review_len = n;
            },
            .review_ctx => {
                const n = @min(src.len, self.review_ctx_buf.len);
                @memcpy(self.review_ctx_buf[0..n], src[0..n]);
                self.review_ctx_len = n;
            },
            .audit => {
                const n = @min(src.len, self.audit_buf.len);
                @memcpy(self.audit_buf[0..n], src[0..n]);
                self.audit_len = n;
            },
            .periodic => {
                const n = @min(src.len, self.periodic_buf.len);
                @memcpy(self.periodic_buf[0..n], src[0..n]);
                self.periodic_len = n;
            },
            .analytics => {
                const n = @min(src.len, self.analytics_buf.len);
                @memcpy(self.analytics_buf[0..n], src[0..n]);
                self.analytics_len = n;
            },
            .llm_errors => {
                if (src.len <= self.llm_errors_buf.len) {
                    @memcpy(self.llm_errors_buf[0..src.len], src);
                    self.llm_errors_len = src.len;
                }
            },
            .statistics => {
                const n = @min(src.len, self.statistics_buf.len);
                @memcpy(self.statistics_buf[0..n], src[0..n]);
                self.statistics_len = n;
            },
            .intel => {
                const n = @min(src.len, self.intel_buf.len);
                @memcpy(self.intel_buf[0..n], src[0..n]);
                self.intel_len = n;
            },
            .sentiment => {
                const n = @min(src.len, self.sentiment_buf.len);
                @memcpy(self.sentiment_buf[0..n], src[0..n]);
                self.sentiment_len = n;
            },
            .params => {
                const n = @min(src.len, self.params_buf.len);
                @memcpy(self.params_buf[0..n], src[0..n]);
                self.params_len = n;
            },
            .param_versions => {
                const n = @min(src.len, self.param_versions_buf.len);
                @memcpy(self.param_versions_buf[0..n], src[0..n]);
                self.param_versions_len = n;
            },
        }
        self.endWrite();
    }
};

/// Live connectivity/status snapshot for Dashboard「状态」页.
pub const RuntimeStatus = struct {
    /// Setters are called from the fast loop and the slow lanes; readers
    /// (`refreshSystemCache`) hold the lock while rendering. Strings point into
    /// the owned scratch buffers below, so a copy would not be safe.
    lock: std.atomic.Mutex = .unlocked,
    volatility: scheduler.VolatilityStatus = .{},
    volatility_as_of_ms: i64 = 0,
    okx_public: []const u8 = "unknown",
    okx_public_ms: i64 = 0,
    okx_public_detail: []const u8 = "",
    okx_private: []const u8 = "unknown",
    okx_private_ms: i64 = 0,
    okx_private_detail: []const u8 = "",
    llm_breaker: []const u8 = "disabled",
    llm: []const u8 = "unknown",
    llm_ms: i64 = 0,
    llm_detail: []const u8 = "",
    last_bid: []const u8 = "",
    egress_ip: []const u8 = "",
    egress_ip_ms: i64 = 0,
    /// FD7 disk free-space band for DB volume: ok | low | critical | unknown
    disk: []const u8 = "unknown",
    disk_free_bytes: u64 = 0,
    disk_ms: i64 = 0,
    cpu_pct_x10: u32 = 0,
    host_cpu_pct_x10: u32 = 0,
    rss_bytes: u64 = 0,
    mem_used_bytes: u64 = 0,
    mem_total_bytes: u64 = 0,
    net_rx_bps: u64 = 0,
    net_tx_bps: u64 = 0,
    res_ms: i64 = 0,
    res_ready: bool = false,
    // LLM token totals since process start
    llm_calls: u64 = 0,
    prompt_tokens: u64 = 0,
    completion_tokens: u64 = 0,
    total_tokens: u64 = 0,
    acct_usdt: []const u8 = "",
    acct_btc: []const u8 = "",
    acct_usdt_buf: [48]u8 = undefined,
    acct_btc_buf: [48]u8 = undefined,
    last_decision: []const u8 = "",
    last_decision_buf: [96]u8 = undefined,
    last_decision_ms: i64 = 0,
    // Scheduled audit surface (定时审计): status + findings for the alert bell.
    audit_status: []const u8 = "unknown",
    audit_ms: i64 = 0,
    audit_findings: u32 = 0,
    audit_alerts: []const u8 = "[]",
    audit_alerts_buf: [3072]u8 = undefined,
    // 定期复盘 surface: last cycle outcome + next-due countdowns.
    review_status: []const u8 = "idle",
    review_cycle: []const u8 = "",
    review_ms: i64 = 0,
    review_next_short_due_ms: i64 = 0,
    review_next_long_due_ms: i64 = 0,
    // Advisory-loop pause surface: static reason text ("none" | "operator" |
    // "crash_latch") and when the pause began (0 = not paused).
    pause_reason: []const u8 = "none",
    paused_since_ms: i64 = 0,
    // Owned scratch for mutable strings
    bid_buf: [48]u8 = undefined,
    bid_len: usize = 0,
    pub_detail_buf: [96]u8 = undefined,
    pub_detail_len: usize = 0,
    priv_detail_buf: [96]u8 = undefined,
    priv_detail_len: usize = 0,
    llm_detail_buf: [96]u8 = undefined,
    llm_detail_len: usize = 0,
    egress_buf: [64]u8 = undefined,
    egress_len: usize = 0,

    pub fn acquire(self: *RuntimeStatus) void {
        while (!self.lock.tryLock()) std.atomic.spinLoopHint();
    }

    pub fn release(self: *RuntimeStatus) void {
        self.lock.unlock();
    }

    pub fn addUsage(self: *RuntimeStatus, u: openai.Usage) void {
        self.acquire();
        defer self.release();
        self.llm_calls += 1;
        self.prompt_tokens += u.prompt_tokens;
        self.completion_tokens += u.completion_tokens;
        self.total_tokens += if (u.total_tokens > 0) u.total_tokens else u.prompt_tokens + u.completion_tokens;
    }
    pub fn setBid(self: *RuntimeStatus, bid_txt: []const u8) void {
        self.acquire();
        defer self.release();
        const n = @min(bid_txt.len, self.bid_buf.len);
        @memcpy(self.bid_buf[0..n], bid_txt[0..n]);
        self.bid_len = n;
        self.last_bid = self.bid_buf[0..self.bid_len];
    }
    /// `reason` must be static text (e.g. `safety.PauseReason.text()`).
    pub fn setPause(self: *RuntimeStatus, reason: []const u8, since_ms: i64) void {
        self.acquire();
        defer self.release();
        self.pause_reason = reason;
        self.paused_since_ms = since_ms;
    }
    pub fn setPub(self: *RuntimeStatus, status: []const u8, detail: []const u8) void {
        self.acquire();
        defer self.release();
        self.okx_public = status;
        self.okx_public_ms = nowMs();
        const n = @min(detail.len, self.pub_detail_buf.len);
        @memcpy(self.pub_detail_buf[0..n], detail[0..n]);
        self.pub_detail_len = n;
        self.okx_public_detail = self.pub_detail_buf[0..self.pub_detail_len];
    }
    pub fn setPriv(self: *RuntimeStatus, status: []const u8, detail: []const u8) void {
        self.acquire();
        defer self.release();
        self.okx_private = status;
        self.okx_private_ms = nowMs();
        const n = @min(detail.len, self.priv_detail_buf.len);
        @memcpy(self.priv_detail_buf[0..n], detail[0..n]);
        self.priv_detail_len = n;
        self.okx_private_detail = self.priv_detail_buf[0..self.priv_detail_len];
    }
    pub fn setLlmBreaker(self: *RuntimeStatus, breaker_state: @import("../agent/circuit_breaker.zig").State) void {
        self.acquire();
        defer self.release();
        self.llm_breaker = @tagName(breaker_state);
    }

    pub fn setLlm(self: *RuntimeStatus, status: []const u8, detail: []const u8) void {
        self.acquire();
        defer self.release();
        self.llm = status;
        self.llm_ms = nowMs();
        const n = @min(detail.len, self.llm_detail_buf.len);
        @memcpy(self.llm_detail_buf[0..n], detail[0..n]);
        self.llm_detail_len = n;
        self.llm_detail = self.llm_detail_buf[0..self.llm_detail_len];
    }
    pub fn setAccount(self: *RuntimeStatus, usdt: []const u8, btc: []const u8) void {
        self.acquire();
        defer self.release();
        var n = @min(usdt.len, self.acct_usdt_buf.len);
        @memcpy(self.acct_usdt_buf[0..n], usdt[0..n]);
        self.acct_usdt = self.acct_usdt_buf[0..n];
        n = @min(btc.len, self.acct_btc_buf.len);
        @memcpy(self.acct_btc_buf[0..n], btc[0..n]);
        self.acct_btc = self.acct_btc_buf[0..n];
    }
    pub fn setLastDecision(self: *RuntimeStatus, text: []const u8) void {
        self.acquire();
        defer self.release();
        const n = @min(text.len, self.last_decision_buf.len);
        @memcpy(self.last_decision_buf[0..n], text[0..n]);
        self.last_decision = self.last_decision_buf[0..n];
        self.last_decision_ms = nowMs();
    }

    /// Publish the latest audit outcome. `status` must be a static string
    /// ("ok"/"warn"/"alert"); `alerts_json` is a findings JSON array.
    pub fn setAudit(self: *RuntimeStatus, status: []const u8, alerts_json: []const u8, findings: u32) void {
        self.acquire();
        defer self.release();
        self.audit_status = status;
        self.audit_findings = findings;
        self.audit_ms = nowMs();
        if (alerts_json.len <= self.audit_alerts_buf.len) {
            @memcpy(self.audit_alerts_buf[0..alerts_json.len], alerts_json);
            self.audit_alerts = self.audit_alerts_buf[0..alerts_json.len];
        } else {
            self.audit_alerts = "[]"; // oversized detail lives in audit_reports
        }
    }
    /// Immediate LLM alerts replace only their own checks, preserving other
    /// scheduled findings and their severity until the next full audit.
    pub fn setLlmAudit(self: *RuntimeStatus, status: []const u8, alerts_json: []const u8) void {
        self.acquire();
        defer self.release();
        var parsed = std.json.parseFromSlice(std.json.Value, std.heap.page_allocator, self.audit_alerts, .{}) catch return;
        defer parsed.deinit();
        var buf: [3072]u8 = undefined;
        var w: std.Io.Writer = .fixed(&buf);
        w.writeByte('[') catch return;
        var count: u32 = 0;
        var overall = status;
        for (parsed.value.array.items) |item| {
            const check = item.object.get("check") orelse continue;
            if (std.mem.eql(u8, check.string, "llm.error_llm_streak") or
                std.mem.eql(u8, check.string, "llm.error_llm_window") or
                std.mem.eql(u8, check.string, "llm.status_stale")) continue;
            if (count > 0) w.writeByte(',') catch return;
            std.json.Stringify.value(item, .{}, &w) catch return;
            count += 1;
            if (item.object.get("severity")) |sev| {
                if (std.mem.eql(u8, sev.string, "alert")) overall = "alert";
            }
        }
        if (alerts_json.len > 2) {
            if (count > 0) w.writeByte(',') catch return;
            w.writeAll(alerts_json[1 .. alerts_json.len - 1]) catch return;
            count += @intCast(std.mem.count(u8, alerts_json, "\"check\":"));
        }
        w.writeByte(']') catch return;
        const merged = w.buffered();
        @memcpy(self.audit_alerts_buf[0..merged.len], merged);
        self.audit_alerts = self.audit_alerts_buf[0..merged.len];
        self.audit_status = overall;
        self.audit_findings = count;
        self.audit_ms = nowMs();
    }

    /// Publish the latest 定期复盘 outcome. `status` / `cycle` must be static
    /// strings ("ok"/"degraded"/"failed", "short"/"long").
    pub fn setPeriodicReview(self: *RuntimeStatus, status: []const u8, cycle: []const u8) void {
        self.acquire();
        defer self.release();
        self.review_status = status;
        self.review_cycle = cycle;
        self.review_ms = nowMs();
    }
    pub fn setReviewDueAt(self: *RuntimeStatus, short_due_ms: i64, long_due_ms: i64) void {
        self.acquire();
        defer self.release();
        self.review_next_short_due_ms = short_due_ms;
        self.review_next_long_due_ms = long_due_ms;
    }
    pub fn setEgress(self: *RuntimeStatus, ip: []const u8) void {
        self.acquire();
        defer self.release();
        const n = @min(ip.len, self.egress_buf.len);
        @memcpy(self.egress_buf[0..n], ip[0..n]);
        self.egress_len = n;
        self.egress_ip = self.egress_buf[0..self.egress_len];
        self.egress_ip_ms = nowMs();
    }
    pub fn setDisk(self: *RuntimeStatus, band: []const u8, free_bytes: u64) void {
        self.acquire();
        defer self.release();
        self.disk = band;
        self.disk_free_bytes = free_bytes;
        self.disk_ms = nowMs();
    }
    pub fn setResources(self: *RuntimeStatus, snap: resources.Snapshot) void {
        self.acquire();
        defer self.release();
        self.cpu_pct_x10 = snap.cpu_pct_x10;
        self.host_cpu_pct_x10 = snap.host_cpu_pct_x10;
        self.rss_bytes = snap.rss_bytes;
        self.mem_used_bytes = snap.mem_used_bytes;
        self.mem_total_bytes = snap.mem_total_bytes;
        self.net_rx_bps = snap.net_rx_bps;
        self.net_tx_bps = snap.net_tx_bps;
        self.res_ms = nowMs();
        self.res_ready = snap.ready;
    }
};

const EventListKind = enum { events, agent_decisions };

fn listEventJson(
    events: *storage.EventsRepo,
    db: *storage.Db,
    out: []u8,
    limit: i64,
    kind: EventListKind,
) storage.DbError!storage.EventJsonResult {
    return switch (kind) {
        .events => events.listRecentJsonWithStatus(db, out, limit),
        .agent_decisions => events.listAgentDecisionsJsonWithStatus(db, out, limit),
    };
}

/// Render the newest rows that fit. The API remains a JSON array for
/// compatibility, while byte-budget truncation is reported with the requested
/// and returned row counts rather than silently appearing complete.
fn renderEventJson(
    events: *storage.EventsRepo,
    db: *storage.Db,
    out: []u8,
    requested_limit: i64,
    kind: EventListKind,
) ?[]const u8 {
    if (requested_limit <= 0 or out.len < 2) return null;
    const name: []const u8 = switch (kind) {
        .events => "events",
        .agent_decisions => "decisions",
    };
    const rendered = listEventJson(events, db, out, requested_limit, kind) catch |err| {
        std.debug.print("[dashboard] {s} json render failed: {t}\n", .{ name, err });
        return null;
    };
    if (rendered.truncated) {
        std.debug.print(
            "[dashboard] {s} json truncated by byte budget: requested={d} returned={d} buffer={d}\n",
            .{ name, requested_limit, rendered.returned_rows, out.len },
        );
    }
    return rendered.json;
}

test "event dashboard cache reports byte-budget truncation" {
    var db = try storage.Db.open(":memory:");
    defer db.close();
    var events = try storage.EventsRepo.init(&db);
    defer events.deinit();

    var payload_buf: [1048]u8 = undefined;
    const prefix = "{\"note\":\"";
    const suffix = "\"}";
    @memcpy(payload_buf[0..prefix.len], prefix);
    @memset(payload_buf[prefix.len .. prefix.len + 1024], 'x');
    @memcpy(payload_buf[prefix.len + 1024 .. prefix.len + 1024 + suffix.len], suffix);
    const payload_json = payload_buf[0 .. prefix.len + 1024 + suffix.len];
    for (0..40) |i| {
        var id_buf: [24]u8 = undefined;
        var ts_buf: [40]u8 = undefined;
        const event_id = try std.fmt.bufPrint(&id_buf, "evt_{d:0>3}", .{i});
        const ts = try std.fmt.bufPrint(&ts_buf, "2026-08-09T08:{d:0>2}:00.000Z", .{i});
        try events.append(.{
            .event_id = event_id,
            .ts = ts,
            .type = "SYNTHETIC",
            .source = "test",
            .severity = "INFO",
            .payload_json = payload_json,
        });
    }

    var out: [EVENTS_JSON_BUFFER_BYTES]u8 = undefined;
    const json = renderEventJson(&events, &db, &out, 40, .events) orelse return error.MissingEventJson;
    const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, json, .{});
    defer parsed.deinit();
    const returned = parsed.value.array.items.len;
    try std.testing.expect(returned > 0);
    try std.testing.expect(returned < 40);
    try std.testing.expect(json.len <= EVENTS_JSON_BUFFER_BYTES);
}

/// History-wide blobs (all non-ok agent runs, long equity curve). Throttled:
/// the underlying scans touch the whole table, unlike the recent-N lists.
fn refreshSlowHistoryCaches(
    ws: *WebState,
    db: *storage.Db,
    runs: *storage.AgentRunsRepo,
    equity: *storage.EquityRepo,
) void {
    const now = nowMs();
    if (now - ws.agent_problems_refreshed_ms >= AGENT_PROBLEMS_REFRESH_MS) {
        ws.agent_problems_refreshed_ms = now;
        var tmp: [AGENT_PROBLEMS_BUFFER_BYTES]u8 = undefined;
        if (runs.listProblemsJson(db, &tmp, AGENT_PROBLEMS_LIMIT)) |j| {
            ws.setJson(.agent_problems, j);
        } else |err| {
            std.debug.print("[cache] agent problems render failed: {t}\n", .{err});
        }
    }
    if (now - ws.equity_long_refreshed_ms >= EQUITY_LONG_REFRESH_MS) {
        ws.equity_long_refreshed_ms = now;
        var tmp: [EQUITY_LONG_BUFFER_BYTES]u8 = undefined;
        if (equity.listLongJson(db, &tmp, now)) |j| {
            ws.setJson(.equity_long, j);
        } else |err| {
            std.debug.print("[cache] long equity render failed: {t}\n", .{err});
        }
    }
    if (now - ws.equity_span_refreshed_ms >= EQUITY_SPAN_REFRESH_MS) {
        ws.equity_span_refreshed_ms = now;
        // Single-writer core loop. The row scratch is ~0.8MiB; keep it off the stack.
        const Scratch = struct {
            var rows: [storage.equity_span_max_rows]storage.EquityRepo.SpanSample = undefined;
            var json: [EQUITY_SPAN_BUFFER_BYTES]u8 = undefined;
        };
        if (equity.listSpanJson(db, &Scratch.rows, &Scratch.json, now)) |j| {
            ws.setJson(.equity_span, j);
        } else |err| {
            std.debug.print("[cache] equity span render failed: {t}\n", .{err});
        }
    }
}

pub fn refreshWebCaches(
    ws: *WebState,
    db: *storage.Db,
    runs: *storage.AgentRunsRepo,
    equity: *storage.EquityRepo,
    events: *storage.EventsRepo,
    memories: *storage.MemoriesRepo,
    orders: *storage.OrdersRepo,
    fills: *storage.FillsRepo,
    bh: shadow_bench.Comparison,
) void {
    // Separate scratch buffers so a large events dump cannot clobber shadow JSON mid-format.
    var tmp_agent: [24576]u8 = undefined;
    // Must match WebState.equity_buf; 64KiB makes the intended 240 samples viable.
    var tmp_equity: [EQUITY_JSON_BUFFER_BYTES]u8 = undefined;
    var tmp_events: [EVENTS_JSON_BUFFER_BYTES]u8 = undefined;
    var tmp_shadow: [768]u8 = undefined;
    var tmp_mem: [24576]u8 = undefined;
    if (runs.listRecentJson(db, &tmp_agent, 50)) |j| {
        ws.setJson(.agent, j);
    } else |_| {}
    // Prefer ~4h of 1m samples; fall back if a row ever grows past the budget.
    {
        const requested_eq_limit: i64 = 240;
        var eq_limit = requested_eq_limit;
        var equity_ok = false;
        while (eq_limit >= 30) : (eq_limit = @divTrunc(eq_limit, 2)) {
            if (equity.listRecentJson(db, &tmp_equity, eq_limit)) |j| {
                ws.setJson(.equity, j);
                if (eq_limit < requested_eq_limit) {
                    std.debug.print(
                        "[dashboard] equity window reduced: requested={d} retry_limit={d} bytes={d} buffer={d}\n",
                        .{ requested_eq_limit, eq_limit, j.len, tmp_equity.len },
                    );
                }
                equity_ok = true;
                break;
            } else |_| {}
        }
        if (!equity_ok) {
            std.debug.print("[dashboard] equity json render failed (buffer/db)\n", .{});
        }
    }
    refreshSlowHistoryCaches(ws, db, runs, equity);
    if (renderEventJson(events, db, &tmp_events, 40, .events)) |j| {
        ws.setJson(.events, j);
    }
    var tmp_dec: [49152]u8 = undefined;
    if (renderEventJson(events, db, &tmp_dec, 80, .agent_decisions)) |j| {
        ws.setJson(.decisions, j);
    }
    if (memories.listLatestJson(db, &tmp_mem, 40)) |j| {
        ws.setJson(.memories, j);
    } else |_| {}
    if (shadow_bench.formatJson(&tmp_shadow, bh)) |j| {
        ws.setJson(.shadow, j);
    } else |_| {}

    // Orders bundle for Dashboard / Gate3 trade visibility.
    // Worst case at limit 80: orders ~320 B/row, fills ~220 B/row.
    var tmp_ord: [32768]u8 = undefined;
    var tmp_fills: [24576]u8 = undefined;
    var tmp_bundle: [61440]u8 = undefined;
    const orders_j = orders.listRecentJson(db, &tmp_ord, 80) catch |err| blk: {
        std.debug.print("[cache] orders list render failed: {t}\n", .{err});
        break :blk "[]";
    };
    const fills_j = fills.listRecentJson(db, &tmp_fills, 80) catch |err| blk: {
        std.debug.print("[cache] fills list render failed: {t}\n", .{err});
        break :blk "[]";
    };
    var bw: std.Io.Writer = .fixed(&tmp_bundle);
    bw.print("{{\"orders\":{s},\"fills\":{s}}}", .{ orders_j, fills_j }) catch {
        ws.setJson(.orders, "{\"orders\":[],\"fills\":[]}");
        return;
    };
    ws.setJson(.orders, bw.buffered());
}

/// Re-render signed intel history blob from SQLite (core loop only).
pub fn refreshIntelCache(ws: *WebState, db: *storage.Db, repo: *storage.IntelRepo, now_ms: i64) void {
    var tmp: [49152]u8 = undefined;
    if (repo.listRecentJson(db, &tmp, now_ms, 80)) |j| {
        ws.setJson(.intel, j);
    } else |_| {}
}

pub fn refreshReviewCache(ws: *WebState, db: *storage.Db, repo: *storage.ReviewChatsRepo) void {
    var tmp: [49152]u8 = undefined;
    if (repo.listRecentJson(db, &tmp, 150)) |j| {
        ws.setJson(.review, j);
    } else |_| {}
}

/// Re-render recent scheduled-audit reports blob (core loop only).
pub fn refreshAuditCache(ws: *WebState, db: *storage.Db, repo: *storage.AuditReportsRepo) void {
    var tmp: [24576]u8 = undefined;
    if (repo.listRecentJson(db, &tmp, 16)) |j| {
        ws.setJson(.audit, j);
    } else |_| {}
}

/// Re-render recent 定期复盘 reports blob (core loop only).
pub fn refreshPeriodicReviewCache(ws: *WebState, db: *storage.Db, repo: *storage.PeriodicReviewsRepo) void {
    var tmp: [49152]u8 = undefined;
    if (repo.listRecentJson(db, &tmp, 24)) |j| {
        ws.setJson(.periodic, j);
    } else |_| {}
}

/// Re-render the durable LLM metering ledger for the HTTP cache. The web
/// thread never opens SQLite; this preserves the core-loop single-writer model.
pub fn refreshStatisticsCache(ws: *WebState, db: *storage.Db, repo: *storage.LlmUsageRepo) void {
    var tmp: [65536]u8 = undefined;
    if (repo.writeStatisticsJson(db, &tmp, nowMs())) |json| {
        ws.setJson(.statistics, json);
    } else |err| {
        std.debug.print("[dashboard] statistics json render failed: {t}\n", .{err});
    }
}

/// Re-render the AB 因子复盘 analytics blob from the 1m equity trail (core
/// loop only). Research-only: the output feeds the 复盘 tab chart + IC table
/// and never any decision or risk path.
pub fn refreshAnalyticsCache(ws: *WebState, db: *storage.Db, equity: *storage.EquityRepo) void {
    // Static scratch: ~2880 EquityPoint (~250KiB) + Series (~350KiB) + JSON.
    // Single-writer core loop, so plain container-level state is safe.
    const S = struct {
        var points: [analytics.max_points]storage.EquityPoint = undefined;
        var series: analytics.Series = .{};
        var json: [131072]u8 = undefined;
    };
    var since_buf: [40]u8 = undefined;
    const since_ms = nowMs() - 48 * std.time.ms_per_hour;
    const since_ts = clock.formatRfc3339Ms(since_ms, &since_buf) catch return;
    const n = equity.listPointsAsc(db, &S.points, since_ts) catch return;
    const params: analytics.Params = .{};
    analytics.compute(S.points[0..n], params, &S.series);
    const ics = [_]analytics.IcRow{
        analytics.computeIc(S.points[0..n], &S.series, params, 60),
        analytics.computeIc(S.points[0..n], &S.series, params, 240),
    };
    const json = analytics.writeJson(&S.json, &S.series, &ics) catch {
        std.debug.print("[dashboard] analytics json overflow\n", .{});
        return;
    };
    ws.setJson(.analytics, json);
}

const CandleBarSpec = struct { okx_bar: []const u8, limit: u16 };

/// Dashboard timeframes (OKX public candles). 1m powers 分时 line chart.
// Aggregate JSON must fit web body buffer (~192KiB).
const candle_bar_specs = [_]CandleBarSpec{
    .{ .okx_bar = "1m", .limit = 180 }, // 分时 / 1分 ≈ 3h
    .{ .okx_bar = "5m", .limit = 120 },
    .{ .okx_bar = "15m", .limit = 96 },
    .{ .okx_bar = "1H", .limit = 72 },
    .{ .okx_bar = "4H", .limit = 60 },
    .{ .okx_bar = "1D", .limit = 90 },
};

pub fn refreshCandlesCache(
    gpa: std.mem.Allocator,
    ws: *WebState,
    okx: *okx_rest.Client,
    cfg: *const config.Config,
) void {
    // Keep 1H candles for legacy top-level `candles` field (and default UI).
    var default_bars: [100]okx_rest.Candle = undefined;
    var default_n: usize = 0;

    var tmp: [131072]u8 = undefined;
    var w: std.Io.Writer = .fixed(&tmp);
    w.print(
        "{{\"instrument\":\"{s}\",\"default_bar\":\"1H\",\"bars\":{{",
        .{cfg.instrument},
    ) catch return;

    var any = false;
    for (candle_bar_specs) |spec| {
        var path_buf: [192]u8 = undefined;
        const path = std.fmt.bufPrint(
            &path_buf,
            "/api/v5/market/candles?instId={s}&bar={s}&limit={d}",
            .{ cfg.instrument, spec.okx_bar, spec.limit },
        ) catch continue;
        const body = okx.getPublic(path) catch continue;
        defer gpa.free(body);

        var raw: [300]okx_rest.Candle = undefined;
        const count = okx_rest.parseCandles(gpa, body, raw[0..spec.limit]) catch continue;
        if (count == 0) continue;

        var ordered: [300]okx_rest.Candle = undefined;
        var i: usize = 0;
        while (i < count) : (i += 1) {
            ordered[i] = raw[count - 1 - i];
        }

        if (std.mem.eql(u8, spec.okx_bar, "1H")) {
            const n = @min(count, default_bars.len);
            @memcpy(default_bars[0..n], ordered[0..n]);
            default_n = n;
        }

        if (any) w.writeByte(',') catch return;
        any = true;
        w.print("\"{s}\":{{\"bar\":\"{s}\",\"candles\":", .{ spec.okx_bar, spec.okx_bar }) catch return;
        writeCandlesArray(&w, ordered[0..count]) catch return;
        w.writeByte('}') catch return;
    }

    if (!any) return;

    // Close bars; legacy top-level fields keep older clients working.
    w.writeAll("},\"bar\":\"1H\",\"candles\":") catch return;
    if (default_n > 0) {
        writeCandlesArray(&w, default_bars[0..default_n]) catch return;
    } else {
        w.writeAll("[]") catch return;
    }
    // Same blob, not a new API: BTC-USDT → BTC-USDT-SWAP funding snapshot.
    var funding_ok = false;
    var swap_buf: [48]u8 = undefined;
    if (std.fmt.bufPrint(&swap_buf, "{s}-SWAP", .{cfg.instrument})) |swap_inst| {
        var fr_path_buf: [128]u8 = undefined;
        if (std.fmt.bufPrint(&fr_path_buf, "/api/v5/public/funding-rate?instId={s}", .{swap_inst})) |fr_path| {
            if (okx.getPublic(fr_path)) |fr_body| {
                defer gpa.free(fr_body);
                if (okx_rest.parseFundingRate(gpa, fr_body)) |fr| {
                    w.print(
                        ",\"funding_rate\":\"{f}\",\"next_funding_ms\":{d}",
                        .{ fr.funding_rate, fr.next_funding_ms },
                    ) catch return;
                    funding_ok = true;
                } else |_| {}
            } else |_| {}
        } else |_| {}
    } else |_| {}
    if (!funding_ok) w.writeAll(",\"funding_rate\":null,\"next_funding_ms\":null") catch return;
    w.writeAll("}") catch return;
    ws.setJson(.candles, w.buffered());
}

/// Daily Fear & Greed curve for the overview chart. Failures leave the last
/// good blob in place — never invent values. Independent of the agent tool.
pub fn refreshSentimentCache(
    gpa: std.mem.Allocator,
    ws: *WebState,
    okx: *okx_rest.Client,
) void {
    const body = okx.getAbsoluteUrl("https://api.alternative.me/fng/?limit=90") catch return;
    defer gpa.free(body);
    var pts: [external.DASHBOARD_FNG_POINTS]external.FearGreedPoint = undefined;
    const n = external.parseFearGreed(gpa, body, &pts) catch return;
    var tmp: [8192]u8 = undefined;
    const json = external.formatSentimentDashboard(&tmp, pts[0..n]) catch return;
    ws.setJson(.sentiment, json);
}

fn writeCandlesArray(w: *std.Io.Writer, candles: []const okx_rest.Candle) error{BufferTooSmall}!void {
    w.writeByte('[') catch return error.BufferTooSmall;
    for (candles, 0..) |c, i| {
        if (i > 0) w.writeByte(',') catch return error.BufferTooSmall;
        w.print(
            "{{\"ts_ms\":{d},\"o\":\"{f}\",\"h\":\"{f}\",\"l\":\"{f}\",\"c\":\"{f}\",\"vol\":\"{f}\"}}",
            .{ c.ts_ms, c.open, c.high, c.low, c.close, c.vol },
        ) catch return error.BufferTooSmall;
    }
    w.writeByte(']') catch return error.BufferTooSmall;
}

/// Execution flags computed by main at boot (venue authorization is main's
/// policy call; this layer only renders it).
pub const ExecFlags = struct {
    allowed: bool = false,
    real_money: bool = false,
};

fn countdownUntil(due_ms: i64, now_ms: i64) i64 {
    if (due_ms <= 0) return 0;
    return @max(@as(i64, 0), due_ms - now_ms);
}

fn writeLlmBreaker(w: *std.Io.Writer, cfg: *const config.Config, st: *const RuntimeStatus) !void {
    if (cfg.circuit_breaker_enabled) try w.print("\"llm_breaker\":\"{s}\",", .{st.llm_breaker});
}

test "breaker system field is absent by default and exposes enabled state" {
    var cfg = try config.parse(std.testing.allocator, "");
    defer cfg.deinit();
    var st = RuntimeStatus{};
    var buf: [128]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try writeLlmBreaker(&w, &cfg, &st);
    try std.testing.expectEqualStrings("", w.buffered());
    cfg.circuit_breaker_enabled = true;
    inline for (.{ .closed, .open, .half_open }) |breaker_state| {
        st.setLlmBreaker(breaker_state);
        w = .fixed(&buf);
        try w.writeByte('{');
        try writeLlmBreaker(&w, &cfg, &st);
        try w.writeAll("\"extra\":0}");
        const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, w.buffered(), .{});
        defer parsed.deinit();
        try std.testing.expectEqualStrings(@tagName(breaker_state), parsed.value.object.get("llm_breaker").?.string);
    }
}

fn writeReview(w: *std.Io.Writer, cfg: *const config.Config, st: *const RuntimeStatus, now_ms: i64) !void {
    try w.print(
        "\"review\":{{\"status\":\"{s}\",\"cycle\":\"{s}\",\"ts_ms\":{d},\"short_interval_ms\":{d},\"long_interval_ms\":{d},\"next_short_ms\":{d},\"next_long_ms\":{d}}},",
        .{
            st.review_status,
            st.review_cycle,
            st.review_ms,
            cfg.review_short_interval_ms,
            cfg.review_long_interval_ms,
            countdownUntil(st.review_next_short_due_ms, now_ms),
            countdownUntil(st.review_next_long_due_ms, now_ms),
        },
    );
}

/// `"pause":{"reason":..,"since_ms":..},` — why the advisory loop is paused.
/// A running loop always reports `none` / 0 whatever the stale status says.
fn writePause(w: *std.Io.Writer, paused: bool, st: *const RuntimeStatus) !void {
    try w.print("\"pause\":{{\"reason\":\"{s}\",\"since_ms\":{d}}},", .{
        if (paused) st.pause_reason else "none",
        if (paused) st.paused_since_ms else 0,
    });
}

test "system pause JSON names the latch only while paused" {
    var st: RuntimeStatus = .{};
    st.setPause("crash_latch", 1234);
    var buf: [256]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try w.writeByte('{');
    try writePause(&w, true, &st);
    try w.writeAll("\"x\":0}");
    const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, w.buffered(), .{});
    defer parsed.deinit();
    const pause = parsed.value.object.get("pause").?.object;
    try std.testing.expectEqualStrings("crash_latch", pause.get("reason").?.string);
    try std.testing.expectEqual(@as(i64, 1234), pause.get("since_ms").?.integer);

    var w2: std.Io.Writer = .fixed(&buf);
    try writePause(&w2, false, &st);
    try std.testing.expectEqualStrings("\"pause\":{\"reason\":\"none\",\"since_ms\":0},", w2.buffered());
}

fn writeVolatility(w: *std.Io.Writer, cfg: *const config.Config, st: *const RuntimeStatus) !void {
    try w.print(
        "{{\"enabled\":{},\"ready\":{},\"active\":{},\"range\":\"{f}\",\"as_of_ms\":{d},\"window_ms\":{d},\"max_gap_ms\":{d},\"enter\":\"{f}\",\"exit\":\"{f}\",\"interval_ms\":{d},\"exit_hold_ms\":{d},\"flat_interval_ms\":{d}}}",
        .{
            !cfg.volatility_enter.isZero(),
            st.volatility.ready,
            st.volatility.active,
            st.volatility.range,
            st.volatility_as_of_ms,
            scheduler.volatility_window_ms,
            scheduler.volatility_max_gap_ms,
            cfg.volatility_enter,
            cfg.volatility_exit,
            @max(cfg.decision_min_interval_ms, cfg.volatility_interval_ms),
            cfg.volatility_exit_hold_ms,
            // Effective flat-book spacing; 0 = same as interval_ms.
            if (cfg.volatility_flat_interval_ms == 0) 0 else @max(@max(cfg.decision_min_interval_ms, cfg.volatility_interval_ms), cfg.volatility_flat_interval_ms),
        },
    );
}

test "system review JSON counts down from the absolute due time" {
    const hour_ms: i64 = 3_600_000;
    var cfg = try config.parse(std.testing.allocator, "");
    defer cfg.deinit();
    var st: RuntimeStatus = .{};
    st.setReviewDueAt(9 * hour_ms, 0);
    var buf: [512]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try w.writeByte('{');
    try writeReview(&w, &cfg, &st, 2 * hour_ms);
    try w.writeAll("\"extra\":0}");
    const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, w.buffered(), .{});
    defer parsed.deinit();
    const review_json = parsed.value.object.get("review").?.object;
    try std.testing.expectEqual(@as(i64, 7 * hour_ms), review_json.get("next_short_ms").?.integer);
    try std.testing.expectEqual(@as(i64, 0), review_json.get("next_long_ms").?.integer);
}

test "system volatility JSON exposes effective cadence and observed state" {
    var cfg = try config.parse(std.testing.allocator,
        \\[agent]
        \\volatility_enter = 0.01
        \\decision_min_interval_ms = 240000
    );
    defer cfg.deinit();
    var st: RuntimeStatus = .{};
    st.volatility = .{ .ready = true, .active = true, .range = cfg.volatility_enter };
    st.volatility_as_of_ms = 1234;
    var buf: [1024]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try writeVolatility(&w, &cfg, &st);
    const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, w.buffered(), .{});
    defer parsed.deinit();
    const obj = parsed.value.object;
    try std.testing.expect(obj.get("enabled").?.bool);
    try std.testing.expect(obj.get("active").?.bool);
    try std.testing.expectEqual(@as(i64, 240_000), obj.get("interval_ms").?.integer);
    try std.testing.expectEqualStrings("0.01", obj.get("range").?.string);
}

pub fn refreshSystemCache(
    ws: *WebState,
    db: *storage.Db,
    cfg: *const config.Config,
    mem_count: usize,
    boot_ms: i64,
    private_keys: bool,
    private_ws: bool,
    agent_on: bool,
    paused: bool,
    st_mut: *RuntimeStatus,
    risk_lat: *const latency.Histogram,
    exec: ExecFlags,
) void {
    if (cfg.llm_error_persist_enabled) {
        var error_buf: [131072]u8 = undefined;
        const repo = storage.LlmErrorsRepo{ .db = db };
        if (repo.listRecentJson(&error_buf, 200)) |json| ws.setJson(.llm_errors, json) else |_| {}
    }
    st_mut.acquire();
    defer st_mut.release();
    const st: *const RuntimeStatus = st_mut;
    const total = storage.Db.queryInt(db, "SELECT COUNT(*) FROM agent_runs") catch 0;
    const ok = storage.Db.queryInt(db, "SELECT COUNT(*) FROM agent_runs WHERE status = 'ok'") catch 0;
    const invalid = storage.Db.queryInt(db, "SELECT COUNT(*) FROM agent_runs WHERE status LIKE 'invalid%'") catch 0;
    const errors = storage.Db.queryInt(db, "SELECT COUNT(*) FROM agent_runs WHERE status LIKE 'error%'") catch 0;
    const tools_n = storage.Db.queryInt(db, "SELECT COUNT(*) FROM tool_calls") catch 0;
    const rate: f64 = if (total > 0) @as(f64, @floatFromInt(ok)) * 100.0 / @as(f64, @floatFromInt(total)) else 0;
    const uptime = @max(@as(i64, 0), nowMs() - boot_ms);
    const mode_txt: []const u8 = switch (cfg.mode) {
        .shadow => "shadow",
        .demo => "demo",
        .live => "live",
    };
    var tmp: [8192]u8 = undefined;
    var w: std.Io.Writer = .fixed(&tmp);
    w.print(
        "{{\"software_version\":\"{s}\",\"config_hash\":\"{s}\",\"mode\":\"{s}\",\"instrument\":\"{s}\",\"ready\":true,\"paused\":{},\"started_ms\":{d},\"uptime_ms\":{d},\"web_bind\":\"{s}\",\"private_keys\":{},\"private_ws_opt_in\":{},\"agent_enabled\":{},\"memories\":{d},\"memories_cap\":{d},",
        .{
            ws.software_version,
            cfg.hash(),
            mode_txt,
            cfg.instrument,
            paused,
            boot_ms,
            uptime,
            cfg.web_bind,
            private_keys,
            private_ws,
            agent_on,
            mem_count,
            memory.MAX_MEMORIES,
        },
    ) catch return;
    writePause(&w, paused, st) catch return;
    if (cfg.llm_error_persist_enabled) w.writeAll("\"llm_error_persist_enabled\":true,") catch return;
    w.print(
        "\"agent\":{{\"total\":{d},\"ok\":{d},\"invalid\":{d},\"errors\":{d},\"valid_rate\":{d:.1},\"tool_calls\":{d}}},",
        .{ total, ok, invalid, errors, rate, tools_n },
    ) catch return;
    w.print(
        "\"execution\":{{\"enabled\":{},\"real_money\":{}}},",
        .{ exec.allowed, exec.real_money },
    ) catch return;
    w.print(
        "\"audit\":{{\"status\":\"{s}\",\"ts_ms\":{d},\"findings\":{d},\"interval_ms\":{d},\"alerts\":{s}}},",
        .{ st.audit_status, st.audit_ms, st.audit_findings, cfg.audit_interval_ms, st.audit_alerts },
    ) catch return;
    writeLlmBreaker(&w, cfg, st) catch return;
    writeReview(&w, cfg, st, nowMs()) catch return;

    w.print(
        "\"schedule\":{{\"base_ms\":{d},\"quiet_ms\":{d},\"min_ms\":{d},\"active_hours_utc\":\"{s}\",\"price_move\":\"{f}\",\"drawdown_step\":\"{f}\",\"reflect_on_hold\":{},\"review_backoff_max_ms\":{d},\"noop_backoff_max_ms\":{d}}},",
        .{
            cfg.decision_interval_ms,
            cfg.decision_interval_quiet_ms,
            cfg.decision_min_interval_ms,
            if (cfg.active_hours_utc.len > 0) cfg.active_hours_utc else "always",
            cfg.event_price_move,
            cfg.event_drawdown_step,
            cfg.agent_llm_reflection_on_hold,
            cfg.review_backoff_max_ms,
            cfg.event_noop_backoff_max_ms,
        },
    ) catch return;
    w.writeAll("\"volatility\":") catch return;
    writeVolatility(&w, cfg, st) catch return;
    w.writeByte(',') catch return;
    w.print(
        "\"status\":{{\"okx_public\":\"{s}\",\"okx_public_ms\":{d},\"okx_public_detail\":\"{s}\",\"okx_private\":\"{s}\",\"okx_private_ms\":{d},\"okx_private_detail\":\"{s}\",\"llm\":\"{s}\",\"llm_ms\":{d},\"llm_detail\":\"{s}\",\"last_bid\":\"{s}\",",
        .{
            st.okx_public,
            st.okx_public_ms,
            st.okx_public_detail,
            st.okx_private,
            st.okx_private_ms,
            st.okx_private_detail,
            st.llm,
            st.llm_ms,
            st.llm_detail,
            st.last_bid,
        },
    ) catch return;
    w.print(
        "\"latency_us\":{{\"p50\":{d},\"p99\":{d},\"max\":{d},\"samples\":{d}}},",
        .{ risk_lat.percentile(50), risk_lat.percentile(99), risk_lat.maxUs(), risk_lat.count() },
    ) catch return;
    w.print(
        "\"egress_ip\":\"{s}\",\"egress_ip_ms\":{d},\"disk\":\"{s}\",\"disk_free_bytes\":{d},\"disk_ms\":{d},\"cpu_pct_x10\":{d},\"host_cpu_pct_x10\":{d},\"rss_bytes\":{d},\"mem_used_bytes\":{d},\"mem_total_bytes\":{d},\"net_rx_bps\":{d},\"net_tx_bps\":{d},\"res_ms\":{d},\"res_ready\":{},\"llm_calls\":{d},\"prompt_tokens\":{d},\"completion_tokens\":{d},\"total_tokens\":{d},\"acct_usdt\":\"{s}\",\"acct_btc\":\"{s}\",\"last_decision\":\"{s}\",\"last_decision_ms\":{d}}}}}",
        .{
            st.egress_ip,
            st.egress_ip_ms,
            st.disk,
            st.disk_free_bytes,
            st.disk_ms,
            st.cpu_pct_x10,
            st.host_cpu_pct_x10,
            st.rss_bytes,
            st.mem_used_bytes,
            st.mem_total_bytes,
            st.net_rx_bps,
            st.net_tx_bps,
            st.res_ms,
            st.res_ready,
            st.llm_calls,
            st.prompt_tokens,
            st.completion_tokens,
            st.total_tokens,
            st.acct_usdt,
            st.acct_btc,
            st.last_decision,
            st.last_decision_ms,
        },
    ) catch return;
    ws.setJson(.system, w.buffered());
}

// -- tests --------------------------------------------------------------------

const testing = std.testing;

test "web state seqlock roundtrip preserves json blobs" {
    var ws = WebState{};
    ws.initEmpty();
    ws.software_version = "test";
    ws.index_html = "<html></html>";
    ws.setJson(.system, "{\"mode\":\"shadow\"}");
    ws.setJson(.orders, "{\"orders\":[1],\"fills\":[]}");
    ws.setJson(.sentiment, "{\"now\":20,\"class\":\"extreme_fear\"}");
    ws.setJson(.llm_errors, "[{\"cause\":\"timeout\"}]");
    ws.setJson(.equity_span, equity_span_empty);
    const ctx = WebState.contextFn(&ws);
    try testing.expectEqualStrings("{\"mode\":\"shadow\"}", ctx.system_json);
    try testing.expectEqualStrings(equity_span_empty, ctx.equity_span_json);
    try testing.expectEqualStrings("{\"orders\":[1],\"fills\":[]}", ctx.orders_json);
    try testing.expectEqualStrings("{\"now\":20,\"class\":\"extreme_fear\"}", ctx.sentiment_json);
    try testing.expectEqualStrings("[{\"cause\":\"timeout\"}]", ctx.llm_errors_json);
    try testing.expectEqualStrings("test", ctx.software_version);
    try testing.expect(!ctx.ready);
}

test "web state setJson truncates oversized payloads instead of overflowing" {
    var ws = WebState{};
    ws.initEmpty();
    var big: [1024]u8 = undefined;
    @memset(&big, 'x');
    ws.setJson(.shadow, &big); // shadow_buf is 512
    try testing.expectEqual(@as(usize, 512), ws.shadow_len);
}

test "runtime status setters clamp and stamp" {
    var st = RuntimeStatus{};
    st.setBid("12345.6");
    try testing.expectEqualStrings("12345.6", st.last_bid);
    st.setPub("ok", "ticker");
    try testing.expectEqualStrings("ok", st.okx_public);
    try testing.expect(st.okx_public_ms != 0);
    var long: [200]u8 = undefined;
    @memset(&long, 'd');
    st.setLlm("error", &long);
    try testing.expectEqual(@as(usize, st.llm_detail_buf.len), st.llm_detail.len);
    st.addUsage(.{ .prompt_tokens = 10, .completion_tokens = 5, .total_tokens = 0 });
    try testing.expectEqual(@as(u64, 15), st.total_tokens);
    try testing.expectEqual(@as(u64, 1), st.llm_calls);
}

test "immediate LLM bell preserves unrelated alerts and replaces old LLM findings" {
    var st: RuntimeStatus = .{};
    st.setAudit("alert", "[{\"check\":\"data.db_integrity\",\"severity\":\"alert\",\"detail\":\"synthetic\"}]", 1);
    const alerts = "[{\"check\":\"llm.error_llm_streak\",\"severity\":\"warn\",\"detail\":\"synthetic\"}]";
    st.setLlmAudit("warn", alerts);
    st.setLlmAudit("warn", alerts);
    try std.testing.expectEqualStrings("alert", st.audit_status);
    try std.testing.expectEqual(@as(u32, 2), st.audit_findings);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, st.audit_alerts, "llm.error_llm_streak"));
    try std.testing.expect(std.mem.indexOf(u8, st.audit_alerts, "data.db_integrity") != null);
    var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, st.audit_alerts, .{});
    defer parsed.deinit();
}
