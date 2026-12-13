//! Background lane for private research articles & trading journals.
//!
//! Runs on its own thread with its own SQLite connection and OpenAI-compatible
//! HTTP client. The trading/risk loop never calls or waits on this lane.
//! All output stays private in SQLite and is served only via authenticated APIs.

const std = @import("std");
const clock = @import("../core/clock.zig");
const db = @import("../storage/db.zig");
const cache = @import("../web/cache.zig");
const openai = @import("../agent/openai.zig");
const writing = @import("writing.zig");
const llm_usage = @import("../observability/llm_usage.zig");
const redaction = @import("../observability/redaction.zig");

const default_article_prompt: []const u8 = @embedFile("writing_article_prompt");
const default_journal_prompt: []const u8 = @embedFile("writing_journal_prompt");

pub const Config = struct {
    enabled: bool = true,
    instrument: []const u8 = "BTC-USDT",
    article_interval_ms: u32 = 86_400_000,
    journal_interval_ms: u32 = 14_400_000,
    journal_min_interval_ms: u32 = 5_400_000,
    daily_article_limit: u32 = 2,
    daily_journal_limit: u32 = 6,
    timeout_ms: u32 = 180_000,
    llm_base_url: []const u8 = "",
    llm_api_key: []const u8 = "",
    llm_model: []const u8 = "",
};

pub const Lane = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    db_path: [:0]const u8,
    cfg: Config,
    web: *cache.WebState,
    stop: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    stopped: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    thread: ?std.Thread = null,
    last_article_ms: i64 = 0,
    last_journal_ms: i64 = 0,
    last_seen_fills: i64 = -1,

    pub fn start(self: *Lane) !void {
        // Seed timestamps from DB so a restart does not burst articles/journals.
        if (db.Db.open(self.db_path)) |opened| {
            var database = opened;
            defer database.close();
            self.last_article_ms = db.WritingRepo.latestArticleMs(&database) catch 0;
            self.last_journal_ms = db.WritingRepo.latestJournalMs(&database) catch 0;
            self.last_seen_fills = db.WritingRepo.countTotalFills(&database) catch 0;
        } else |_| {}

        const now = clock.SystemClock.clock().wallMs();
        if (self.last_article_ms == 0) self.last_article_ms = now;
        if (self.last_journal_ms == 0) self.last_journal_ms = now;

        self.web.writing_enabled = self.cfg.enabled;
        self.thread = try std.Thread.spawn(.{}, run, .{self});
    }

    pub fn shutdown(self: *Lane, timeout_ms: u32) bool {
        self.stop.store(true, .release);
        var waited: u32 = 0;
        while (!self.stopped.load(.acquire)) {
            if (waited >= timeout_ms) return false;
            self.io.sleep(.{ .nanoseconds = 20_000_000 }, .awake) catch break;
            waited += 20;
        }
        if (self.thread) |t| t.join();
        self.thread = null;
        return true;
    }
};

fn run(self: *Lane) void {
    defer self.stopped.store(true, .release);
    while (!self.stop.load(.acquire)) {
        self.io.sleep(.{ .nanoseconds = 1_000_000_000 }, .awake) catch {};
        if (self.stop.load(.acquire)) break;

        const now = clock.SystemClock.clock().wallMs();
        const manual_article = self.web.writing_kick_article.swap(false, .acq_rel);
        const manual_journal = self.web.writing_kick_journal.swap(false, .acq_rel);

        var want_article = manual_article;
        var want_journal = manual_journal;
        var journal_trigger: writing.JournalTrigger = if (manual_journal) .manual else .daily_check;

        if (!want_article and !want_journal and self.cfg.enabled) {
            if (self.cfg.article_interval_ms != 0 and
                now - self.last_article_ms >= @as(i64, self.cfg.article_interval_ms))
            {
                want_article = true;
            } else if (self.cfg.journal_interval_ms != 0 and
                now - self.last_journal_ms >= @as(i64, self.cfg.journal_interval_ms))
            {
                want_journal = true;
                journal_trigger = .daily_check;
            } else if (self.cfg.journal_min_interval_ms == 0 or
                now - self.last_journal_ms >= @as(i64, self.cfg.journal_min_interval_ms))
            {
                // Detect newly settled fills for trade_fill journal.
                if (db.Db.open(self.db_path)) |opened| {
                    var database = opened;
                    defer database.close();
                    const total_fills = db.WritingRepo.countTotalFills(&database) catch self.last_seen_fills;
                    if (self.last_seen_fills >= 0 and total_fills > self.last_seen_fills) {
                        self.last_seen_fills = total_fills;
                        want_journal = true;
                        journal_trigger = .trade_fill;
                    } else if (self.last_seen_fills < 0) {
                        self.last_seen_fills = total_fills;
                    }
                } else |_| {}
            }
        }

        if (!want_article and !want_journal) continue;
        if (self.web.writing_running.swap(true, .acq_rel)) {
            if (manual_article) self.web.writing_kick_article.store(true, .release);
            if (manual_journal) self.web.writing_kick_journal.store(true, .release);
            continue;
        }
        defer self.web.writing_running.store(false, .release);

        if (want_article) {
            executeArticle(self, now, if (manual_article) "manual" else "schedule");
            self.last_article_ms = clock.SystemClock.clock().wallMs();
        }
        if (want_journal and !self.stop.load(.acquire)) {
            executeJournal(self, now, journal_trigger, manual_journal);
            self.last_journal_ms = clock.SystemClock.clock().wallMs();
        }
    }
}

fn executeArticle(self: *Lane, now_ms: i64, trigger_kind: []const u8) void {
    var database = db.Db.open(self.db_path) catch |err| {
        std.debug.print("[writing] db open failed: {t}\n", .{err});
        return;
    };
    defer database.close();

    var day_buf: [10]u8 = undefined;
    const day = writing.shanghaiDay(now_ms, &day_buf);

    const today_count = db.WritingRepo.countArticlesForDay(&database, day) catch 0;
    if (today_count >= @as(i64, self.cfg.daily_article_limit)) {
        saveStatus(&database, now_ms, "article:skipped:daily_quota_exhausted");
        return;
    }

    if (self.cfg.llm_api_key.len == 0 or self.cfg.llm_base_url.len == 0 or self.cfg.llm_model.len == 0) {
        saveStatus(&database, now_ms, "article:skipped:llm_not_configured");
        return;
    }

    const snap = cache.WebState.readSnapshot(self.web);

    var source_id_storage: [12][64]u8 = undefined;
    var source_ids_list: [12][]const u8 = undefined;
    var source_count: usize = 0;

    var brief_buf: [16384]u8 = undefined;
    const brief_json = buildArticleBrief(
        &database,
        &brief_buf,
        day,
        self.cfg.instrument,
        snap,
        &source_id_storage,
        &source_ids_list,
        &source_count,
    ) catch {
        saveStatus(&database, now_ms, "article:error:brief_build_failed");
        return;
    };

    var client = openai.Client.init(
        self.gpa,
        self.io,
        self.cfg.llm_base_url,
        self.cfg.llm_api_key,
        self.cfg.llm_model,
    );
    defer client.deinit();
    client.timeout_ms = self.cfg.timeout_ms;

    var retry_prompt_buf: [20480]u8 = undefined;
    var user_msg: []const u8 = brief_json;

    var attempt: u8 = 0;
    while (attempt < 2) : (attempt += 1) {
        const started_ms = clock.SystemClock.clock().wallMs();
        const res = client.chat(default_article_prompt, user_msg) catch |err| {
            recordWritingUsage(&database, "writing_article", self.cfg.llm_model, started_ms, .failed, writingErrorClass(err), .{});
            var status_buf: [128]u8 = undefined;
            const msg = std.fmt.bufPrint(&status_buf, "article:error:llm_{t}", .{err}) catch "article:error:llm_failed";
            saveStatus(&database, now_ms, msg);
            return;
        };
        defer self.gpa.free(res.content);
        recordWritingUsage(&database, "writing_article", self.cfg.llm_model, started_ms, .ok, "", res.usage);

        if (writing.parseAndValidateArticle(
            self.gpa,
            res.content,
            day,
            source_ids_list[0..source_count],
        )) |parsed_draft| {
            var draft = parsed_draft;
            defer draft.deinit();

            var id_buf: [48]u8 = undefined;
            const id = std.fmt.bufPrint(&id_buf, "art-{s}-{d}", .{ day, now_ms }) catch "art-0";

            var kp_buf: [4096]u8 = undefined;
            const kp_json = writing.formatStringArrayJson(&kp_buf, draft.key_points) catch "[]";

            var src_buf: [1024]u8 = undefined;
            const src_json = writing.formatStringArrayJson(&src_buf, draft.source_ids) catch "[]";

            var pred_buf: [1024]u8 = undefined;
            const pred_json = (writing.formatPredictionJson(&pred_buf, draft.prediction) catch null) orelse "null";

            var price_buf: [48]u8 = undefined;
            const price_str = fmtDec(snap.bid_price, &price_buf);

            var safe_title_buf: [512]u8 = undefined;
            var safe_summary_buf: [1024]u8 = undefined;
            var safe_body_buf: [16384]u8 = undefined;
            const safe_title = redaction.redact(draft.title, &safe_title_buf);
            const safe_summary = redaction.redact(draft.summary, &safe_summary_buf);
            const safe_body = redaction.redact(draft.body, &safe_body_buf);

            db.WritingRepo.insertArticle(&database, .{
                .id = id,
                .day = draft.day,
                .instrument = self.cfg.instrument,
                .title = safe_title,
                .category = draft.category,
                .summary = safe_summary,
                .body = safe_body,
                .key_points_json = kp_json,
                .sources_json = src_json,
                .prediction_json = pred_json,
                .trigger_kind = trigger_kind,
                .quote_price = price_str,
                .created_at_ms = now_ms,
            }) catch |err| {
                std.debug.print("[writing] insertArticle failed: {t}\n", .{err});
                saveStatus(&database, now_ms, "article:error:db_insert_failed");
                return;
            };

            saveStatus(&database, now_ms, "article:ok");
            return;
        } else |err| {
            if (attempt == 0) {
                user_msg = std.fmt.bufPrint(
                    &retry_prompt_buf,
                    "{s}\n\n[上次草稿校验未通过：{t}。请严格修正该问题并仅返回一个合法 JSON 对象。]",
                    .{ brief_json, err },
                ) catch brief_json;
                continue;
            }
            var status_buf: [128]u8 = undefined;
            const msg = std.fmt.bufPrint(&status_buf, "article:rejected:{t}", .{err}) catch "article:rejected";
            saveStatus(&database, now_ms, msg);
            return;
        }
    }
}

fn executeJournal(self: *Lane, now_ms: i64, trigger: writing.JournalTrigger, manual: bool) void {
    var database = db.Db.open(self.db_path) catch |err| {
        std.debug.print("[writing] db open failed: {t}\n", .{err});
        return;
    };
    defer database.close();

    var day_buf: [10]u8 = undefined;
    const day = writing.shanghaiDay(now_ms, &day_buf);

    const today_count = db.WritingRepo.countJournalsForDay(&database, day) catch 0;
    if (today_count >= @as(i64, self.cfg.daily_journal_limit)) {
        saveStatus(&database, now_ms, "journal:skipped:daily_quota_exhausted");
        return;
    }

    if (!manual and self.cfg.journal_min_interval_ms > 0) {
        const latest_ms = db.WritingRepo.latestJournalMs(&database) catch 0;
        if (latest_ms > 0 and now_ms - latest_ms < @as(i64, self.cfg.journal_min_interval_ms)) {
            saveStatus(&database, now_ms, "journal:skipped:cooldown_active");
            return;
        }
    }

    if (self.cfg.llm_api_key.len == 0 or self.cfg.llm_base_url.len == 0 or self.cfg.llm_model.len == 0) {
        saveStatus(&database, now_ms, "journal:skipped:llm_not_configured");
        return;
    }

    const snap = cache.WebState.readSnapshot(self.web);
    const length_hint: writing.LengthHint = switch (trigger) {
        .trade_fill, .market_move => .short,
        .daily_check, .manual => .medium,
    };

    var source_id_storage: [12][64]u8 = undefined;
    var source_ids_list: [12][]const u8 = undefined;
    var source_count: usize = 0;

    const allowed_fact_ids = [_][]const u8{
        "fact_cash",
        "fact_position",
        "fact_weight",
        "fact_equity",
        "fact_hwm",
        "fact_mode",
        "fact_trades_today",
        "fact_total_trades",
        "fact_quote",
    };

    var account_facts: writing.AccountFacts = .{};
    var pack_buf: [20480]u8 = undefined;
    const pack_json = buildJournalFactPack(
        &database,
        &pack_buf,
        day,
        self.cfg.instrument,
        trigger,
        length_hint,
        snap,
        &account_facts,
        &source_id_storage,
        &source_ids_list,
        &source_count,
    ) catch {
        saveStatus(&database, now_ms, "journal:error:factpack_build_failed");
        return;
    };

    var client = openai.Client.init(
        self.gpa,
        self.io,
        self.cfg.llm_base_url,
        self.cfg.llm_api_key,
        self.cfg.llm_model,
    );
    defer client.deinit();
    client.timeout_ms = self.cfg.timeout_ms;

    var retry_prompt_buf: [24576]u8 = undefined;
    var user_msg: []const u8 = pack_json;

    var attempt: u8 = 0;
    while (attempt < 2) : (attempt += 1) {
        const started_ms = clock.SystemClock.clock().wallMs();
        const res = client.chat(default_journal_prompt, user_msg) catch |err| {
            recordWritingUsage(&database, "writing_journal", self.cfg.llm_model, started_ms, .failed, writingErrorClass(err), .{});
            var status_buf: [128]u8 = undefined;
            const msg = std.fmt.bufPrint(&status_buf, "journal:error:llm_{t}", .{err}) catch "journal:error:llm_failed";
            saveStatus(&database, now_ms, msg);
            return;
        };
        defer self.gpa.free(res.content);
        recordWritingUsage(&database, "writing_journal", self.cfg.llm_model, started_ms, .ok, "", res.usage);

        if (writing.parseAndValidateJournal(
            self.gpa,
            res.content,
            day,
            trigger,
            &allowed_fact_ids,
            source_ids_list[0..source_count],
            account_facts,
        )) |parsed_draft| {
            var draft = parsed_draft;
            defer draft.deinit();

            var id_buf: [48]u8 = undefined;
            const id = std.fmt.bufPrint(&id_buf, "jrn-{s}-{d}", .{ day, now_ms }) catch "jrn-0";

            var facts_buf: [1024]u8 = undefined;
            const facts_json = writing.formatStringArrayJson(&facts_buf, draft.fact_ids) catch "[]";

            var src_buf: [1024]u8 = undefined;
            const src_json = writing.formatStringArrayJson(&src_buf, draft.source_ids) catch "[]";

            var pred_buf: [1024]u8 = undefined;
            const pred_json = (writing.formatPredictionJson(&pred_buf, draft.prediction) catch null) orelse "null";

            var price_buf: [48]u8 = undefined;
            const price_str = fmtDec(snap.bid_price, &price_buf);

            var safe_title_buf: [512]u8 = undefined;
            var safe_body_buf: [16384]u8 = undefined;
            const safe_title = redaction.redact(draft.title, &safe_title_buf);
            const safe_body = redaction.redact(draft.body, &safe_body_buf);

            db.WritingRepo.insertJournal(&database, .{
                .id = id,
                .day = draft.day,
                .instrument = self.cfg.instrument,
                .trigger_kind = trigger.text(),
                .length_hint = length_hint.text(),
                .title = safe_title,
                .mood = draft.mood,
                .topic_tag = draft.topic_tag,
                .body = safe_body,
                .facts_json = facts_json,
                .sources_json = src_json,
                .prediction_json = pred_json,
                .quote_price = price_str,
                .created_at_ms = now_ms,
            }) catch |err| {
                std.debug.print("[writing] insertJournal failed: {t}\n", .{err});
                saveStatus(&database, now_ms, "journal:error:db_insert_failed");
                return;
            };

            saveStatus(&database, now_ms, "journal:ok");
            return;
        } else |err| {
            if (attempt == 0) {
                user_msg = std.fmt.bufPrint(
                    &retry_prompt_buf,
                    "{s}\n\n[上次草稿校验未通过：{t}。请严格修正该问题并仅返回一个合法 JSON 对象。]",
                    .{ pack_json, err },
                ) catch pack_json;
                continue;
            }
            var status_buf: [128]u8 = undefined;
            const msg = std.fmt.bufPrint(&status_buf, "journal:rejected:{t}", .{err}) catch "journal:rejected";
            saveStatus(&database, now_ms, msg);
            return;
        }
    }
}

fn buildArticleBrief(
    database: *db.Db,
    out: []u8,
    day: []const u8,
    instrument: []const u8,
    snap: @import("../core/state.zig").PortfolioState,
    source_id_storage: *[12][64]u8,
    source_ids_list: *[12][]const u8,
    source_count: *usize,
) ![]const u8 {
    var w: std.Io.Writer = .fixed(out);
    var price_buf: [48]u8 = undefined;
    var cash_buf: [48]u8 = undefined;
    var pos_buf: [48]u8 = undefined;
    var eq_buf: [48]u8 = undefined;
    const price_s = fmtDec(snap.bid_price, &price_buf);
    const cash_s = fmtDec(snap.cash_usdt, &cash_buf);
    const pos_s = fmtDec(snap.btc_total, &pos_buf);
    const eq_s = fmtDec(snap.conservative_equity, &eq_buf);

    try w.writeAll("{\"brief\":{\"day\":");
    try writing.writeJsonString(&w, day);
    try w.writeAll(",\"timezone\":\"Asia/Shanghai\",\"instrument\":");
    try writing.writeJsonString(&w, instrument);
    try w.writeAll(",\"lastPrice\":");
    try writing.writeJsonString(&w, price_s);
    try w.writeAll(",\"cashUsdt\":");
    try writing.writeJsonString(&w, cash_s);
    try w.writeAll(",\"positionQty\":");
    try writing.writeJsonString(&w, pos_s);
    try w.writeAll(",\"conservativeEquity\":");
    try writing.writeJsonString(&w, eq_s);
    try w.writeAll(",\"sources\":[");

    var stmt = database.prepare(
        "SELECT id, source_id, kind, headline, substr(body, 1, 240) FROM intel ORDER BY accepted_ms DESC LIMIT 10",
    ) catch null;
    if (stmt) |*s| {
        defer s.finalize();
        var i: usize = 0;
        while ((s.step() catch false) and i < 10) : (i += 1) {
            const id_raw = s.columnText(0);
            if (id_raw.len == 0 or id_raw.len > 64) continue;
            @memcpy(source_id_storage[source_count.*][0..id_raw.len], id_raw);
            source_ids_list[source_count.*] = source_id_storage[source_count.*][0..id_raw.len];
            source_count.* += 1;

            if (source_count.* > 1) try w.writeByte(',');
            try w.writeAll("{\"id\":");
            try writing.writeJsonString(&w, id_raw);
            try w.writeAll(",\"source\":");
            try writing.writeJsonString(&w, s.columnText(1));
            try w.writeAll(",\"kind\":");
            try writing.writeJsonString(&w, s.columnText(2));
            try w.writeAll(",\"title\":");
            try writing.writeJsonString(&w, s.columnText(3));
            try w.writeAll(",\"summary\":");
            try writing.writeJsonString(&w, s.columnText(4));
            try w.writeByte('}');
        }
    }
    try w.writeAll("]}}");
    return w.buffered();
}

fn buildJournalFactPack(
    database: *db.Db,
    out: []u8,
    day: []const u8,
    instrument: []const u8,
    trigger: writing.JournalTrigger,
    length_hint: writing.LengthHint,
    snap: @import("../core/state.zig").PortfolioState,
    account_facts: *writing.AccountFacts,
    source_id_storage: *[12][64]u8,
    source_ids_list: *[12][]const u8,
    source_count: *usize,
) ![]const u8 {
    var w: std.Io.Writer = .fixed(out);

    const cash_f = snap.cash_usdt.toF64Lossy();
    const pos_f = snap.btc_total.toF64Lossy();
    const eq_f = snap.conservative_equity.toF64Lossy();
    const weight_pct: f64 = if (eq_f > 0.0001)
        @max(0.0, @min(100.0, ((eq_f - cash_f) / eq_f) * 100.0))
    else
        0.0;
    const cheng = weight_pct / 10.0;

    var day_prefix_buf: [24]u8 = undefined;
    const day_prefix = std.fmt.bufPrint(&day_prefix_buf, "{s}T00:00:00Z", .{day}) catch day;
    const total_fills = db.WritingRepo.countTotalFills(database) catch 0;
    const today_fills = db.WritingRepo.countFillsSince(database, day_prefix) catch 0;

    account_facts.* = .{
        .position_qty = pos_f,
        .position_weight_pct = weight_pct,
        .trades_today = if (today_fills > 0) @intCast(today_fills) else 0,
        .total_trades_all_time = if (total_fills > 0) @intCast(total_fills) else 0,
    };

    var price_buf: [48]u8 = undefined;
    var cash_buf: [48]u8 = undefined;
    var pos_buf: [48]u8 = undefined;
    var eq_buf: [48]u8 = undefined;
    var hwm_buf: [48]u8 = undefined;
    const price_s = fmtDec(snap.bid_price, &price_buf);
    const cash_s = fmtDec(snap.cash_usdt, &cash_buf);
    const pos_s = fmtDec(snap.btc_total, &pos_buf);
    const eq_s = fmtDec(snap.conservative_equity, &eq_buf);
    const hwm_s = fmtDec(snap.high_watermark, &hwm_buf);

    var cheng_buf: [32]u8 = undefined;
    const cheng_s = if (weight_pct < 0.5)
        "空仓（0 成）"
    else
        std.fmt.bufPrint(&cheng_buf, "约 {d:.1} 成", .{cheng}) catch "轻仓";

    try w.writeAll("{\"factPack\":{\"day\":");
    try writing.writeJsonString(&w, day);
    try w.writeAll(",\"timezone\":\"Asia/Shanghai\",\"instrument\":");
    try writing.writeJsonString(&w, instrument);
    try w.writeAll(",\"triggerKind\":");
    try writing.writeJsonString(&w, trigger.text());
    try w.writeAll(",\"lengthHint\":");
    try writing.writeJsonString(&w, length_hint.text());
    try w.print(",\"tradesCountToday\":{d},\"accountSummary\":{{\"totalTradesAllTime\":{d},\"positionQty\":", .{
        today_fills,
        total_fills,
    });
    try writing.writeJsonString(&w, pos_s);
    try w.print(",\"positionWeightPct\":\"{d:.2}%\",\"positionWeightCheng\":", .{weight_pct});
    try writing.writeJsonString(&w, cheng_s);
    try w.writeAll(",\"cashUsdt\":");
    try writing.writeJsonString(&w, cash_s);
    try w.writeAll(",\"conservativeEquity\":");
    try writing.writeJsonString(&w, eq_s);
    try w.writeAll(",\"highWatermark\":");
    try writing.writeJsonString(&w, hwm_s);
    try w.writeAll(",\"riskMode\":");
    try writing.writeJsonString(&w, @tagName(snap.risk_mode));
    try w.writeAll("},\"facts\":[");
    try w.print("{{\"id\":\"fact_cash\",\"label\":\"现金\",\"value\":\"{s} USDT\"}},", .{cash_s});
    try w.print("{{\"id\":\"fact_position\",\"label\":\"持仓数量\",\"value\":\"{s}\"}},", .{pos_s});
    try w.print("{{\"id\":\"fact_weight\",\"label\":\"仓位占比\",\"value\":\"{d:.2}%（{s}）\"}},", .{ weight_pct, cheng_s });
    try w.print("{{\"id\":\"fact_equity\",\"label\":\"账面净值\",\"value\":\"{s} USDT\"}},", .{eq_s});
    try w.print("{{\"id\":\"fact_hwm\",\"label\":\"历史高水位\",\"value\":\"{s} USDT\"}},", .{hwm_s});
    try w.print("{{\"id\":\"fact_mode\",\"label\":\"账户状态\",\"value\":\"{s}\"}},", .{@tagName(snap.risk_mode)});
    try w.print("{{\"id\":\"fact_trades_today\",\"label\":\"今日成交\",\"value\":\"{d} 笔\"}},", .{today_fills});
    try w.print("{{\"id\":\"fact_total_trades\",\"label\":\"累计成交\",\"value\":\"{d} 笔\"}},", .{total_fills});
    try w.print("{{\"id\":\"fact_quote\",\"label\":\"当前现价\",\"value\":\"{s} USDT\"}}]", .{price_s});

    // Recent fills
    try w.writeAll(",\"recentTrades\":[");
    var fstmt = database.prepare(
        \\SELECT f.fill_id, o.side, f.qty, f.price, f.fee, f.ts
        \\FROM fills f LEFT JOIN orders o ON o.client_order_id = f.order_id
        \\ORDER BY f.ts DESC LIMIT 8
    ) catch null;
    if (fstmt) |*s| {
        defer s.finalize();
        var fi: usize = 0;
        while ((s.step() catch false) and fi < 8) : (fi += 1) {
            if (fi > 0) try w.writeByte(',');
            try w.writeAll("{\"id\":");
            try writing.writeJsonString(&w, s.columnText(0));
            try w.writeAll(",\"side\":");
            try writing.writeJsonString(&w, s.columnText(1));
            try w.writeAll(",\"qty\":");
            try writing.writeJsonString(&w, s.columnText(2));
            try w.writeAll(",\"price\":");
            try writing.writeJsonString(&w, s.columnText(3));
            try w.writeAll(",\"fee\":");
            try writing.writeJsonString(&w, s.columnText(4));
            try w.writeAll(",\"ts\":");
            try writing.writeJsonString(&w, s.columnText(5));
            try w.writeByte('}');
        }
    }
    try w.writeByte(']');

    // Recent intel sources
    try w.writeAll(",\"sources\":[");
    var istmt = database.prepare(
        "SELECT id, source_id, headline FROM intel ORDER BY accepted_ms DESC LIMIT 8",
    ) catch null;
    if (istmt) |*s| {
        defer s.finalize();
        var ii: usize = 0;
        while ((s.step() catch false) and ii < 8) : (ii += 1) {
            const id_raw = s.columnText(0);
            if (id_raw.len == 0 or id_raw.len > 64) continue;
            @memcpy(source_id_storage[source_count.*][0..id_raw.len], id_raw);
            source_ids_list[source_count.*] = source_id_storage[source_count.*][0..id_raw.len];
            source_count.* += 1;

            if (source_count.* > 1) try w.writeByte(',');
            try w.writeAll("{\"id\":");
            try writing.writeJsonString(&w, id_raw);
            try w.writeAll(",\"source\":");
            try writing.writeJsonString(&w, s.columnText(1));
            try w.writeAll(",\"title\":");
            try writing.writeJsonString(&w, s.columnText(2));
            try w.writeByte('}');
        }
    }
    try w.writeByte(']');

    // Recent journal openings (anti-repetition)
    var recent_buf: [2048]u8 = undefined;
    const recent_json = db.WritingRepo.recentJournalOpeningsJson(database, &recent_buf, 5) catch "[]";
    try w.writeAll(",\"recentPosts\":");
    try w.writeAll(recent_json);

    try w.writeAll("}}");
    return w.buffered();
}

fn fmtDec(d: @import("../core/decimal.zig").Decimal, buf: []u8) []const u8 {
    return std.fmt.bufPrint(buf, "{f}", .{d}) catch "0";
}

fn saveStatus(database: *db.Db, now_ms: i64, status: []const u8) void {
    var ts_buf: [32]u8 = undefined;
    const ts = std.fmt.bufPrint(&ts_buf, "{d}", .{now_ms}) catch "0";
    var stmt = database.prepare(
        "INSERT INTO runtime_kv(key, value, updated_ts) VALUES('writing_last_status', ?1, ?2) " ++
            "ON CONFLICT(key) DO UPDATE SET value=excluded.value, updated_ts=excluded.updated_ts",
    ) catch return;
    defer stmt.finalize();
    stmt.bindText(1, status) catch return;
    stmt.bindText(2, ts) catch return;
    _ = stmt.step() catch {};
}

/// Render private writing status JSON for `GET /api/v1/writing/status`.
pub fn renderStatusJson(
    database: *db.Db,
    out: []u8,
    now_ms: i64,
    enabled: bool,
    running: bool,
    daily_article_limit: u32,
    daily_journal_limit: u32,
) ![]const u8 {
    var day_buf: [10]u8 = undefined;
    const day = writing.shanghaiDay(now_ms, &day_buf);
    const articles_today = db.WritingRepo.countArticlesForDay(database, day) catch 0;
    const journals_today = db.WritingRepo.countJournalsForDay(database, day) catch 0;

    var last_status_buf: [256]u8 = undefined;
    var last_status: []const u8 = "";
    if (database.prepare("SELECT value FROM runtime_kv WHERE key = 'writing_last_status'")) |opened_stmt| {
        var stmt = opened_stmt;
        defer stmt.finalize();
        if (stmt.step() catch false) {
            const v = stmt.columnText(0);
            const n = @min(v.len, last_status_buf.len);
            @memcpy(last_status_buf[0..n], v[0..n]);
            last_status = last_status_buf[0..n];
        }
    } else |_| {}

    var w: std.Io.Writer = .fixed(out);
    try w.print(
        "{{\"private_only\":true,\"day\":\"{s}\",\"auto_enabled\":{},\"running\":{},\"articles_today\":{d},\"daily_article_limit\":{d},\"journals_today\":{d},\"daily_journal_limit\":{d},\"last_status\":",
        .{
            day,
            enabled,
            running,
            articles_today,
            daily_article_limit,
            journals_today,
            daily_journal_limit,
        },
    );
    try writing.writeJsonString(&w, last_status);
    try w.writeByte('}');
    return w.buffered();
}

fn writingErrorClass(err: openai.Error) []const u8 {
    return switch (err) {
        error.HttpFailed => "http_failed",
        error.Timeout => "timeout",
        error.ConnectTimeout => "connect",
        error.ApiError => "api_error",
        error.MalformedResponse => "malformed_response",
        error.EmptyContent => "empty_content",
        error.OutOfMemory => "oom",
        error.BufferTooSmall => "buffer",
    };
}

fn recordWritingUsage(
    database: *db.Db,
    call_kind: []const u8,
    model: []const u8,
    started_ms: i64,
    outcome: llm_usage.Outcome,
    error_class: []const u8,
    usage: openai.Usage,
) void {
    var repo = db.LlmUsageRepo.init(database) catch |err| {
        std.debug.print("[writing] usage repo init failed: {t}\n", .{err});
        return;
    };
    defer repo.deinit();
    var ts_buf: [40]u8 = undefined;
    const latency_ms = @max(@as(i64, 0), clock.SystemClock.clock().wallMs() - started_ms);
    repo.append(llm_usage.row(.{
        .ts_ms = started_ms,
        .call_kind = call_kind,
        .model = model,
        .outcome = outcome,
        .error_class = error_class,
        .latency_ms = latency_ms,
        .usage = usage,
    }, &ts_buf)) catch |err| {
        std.debug.print("[writing] usage ledger append failed: {t}\n", .{err});
    };
}

test "recordWritingUsage persists priced llm_usage rows for writing calls" {
    const testing = std.testing;
    var database = try db.Db.open(":memory:");
    defer database.close();

    recordWritingUsage(&database, "writing_journal", "deepseek-flash", 3_600_000, .ok, "", .{
        .reported = true,
        .prompt_tokens = 1200,
        .cached_prompt_tokens = 400,
        .completion_tokens = 300,
        .total_tokens = 1500,
    });
    recordWritingUsage(&database, "writing_article", "deepseek-flash", 3_601_000, .failed, "timeout", .{});

    try testing.expectEqual(@as(i64, 1), try database.queryInt("SELECT COUNT(*) FROM llm_usage WHERE call_kind='writing_journal' AND outcome='ok' AND cost_known=1 AND total_tokens=1500"));
    try testing.expectEqual(@as(i64, 1), try database.queryInt("SELECT COUNT(*) FROM llm_usage WHERE call_kind='writing_article' AND outcome='error' AND error_class='timeout'"));
}
