//! Private research article & trading journal core logic.
//!
//! Pure functions only: Asia/Shanghai day formatting, strict JSON extraction
//! and schema validation, plain-language readability checks, journal title &
//! ledger fact-consistency guards. No clock reads, no network, no DB I/O.
//!
//! Modeled after AlphaGold's article/blog quality gates, adapted for
//! AlphaBound's multi-instrument private trading ledger (never public).

const std = @import("std");

pub const MAX_TITLE_LEN: usize = 240;
pub const MAX_CATEGORY_LEN: usize = 96;
pub const MAX_MOOD_LEN: usize = 96;
pub const MAX_TOPIC_TAG_LEN: usize = 96;
pub const MAX_SUMMARY_LEN: usize = 900;
pub const MAX_BODY_LEN: usize = 16 * 1024;
pub const MAX_KEY_POINTS: usize = 6;
pub const MAX_SOURCES: usize = 12;
pub const MAX_FACTS: usize = 20;

pub const WritingKind = enum {
    article,
    journal,

    pub fn text(self: WritingKind) []const u8 {
        return switch (self) {
            .article => "article",
            .journal => "journal",
        };
    }

    pub fn fromString(s: []const u8) ?WritingKind {
        if (std.mem.eql(u8, s, "article")) return .article;
        if (std.mem.eql(u8, s, "journal")) return .journal;
        return null;
    }
};

pub const JournalTrigger = enum {
    trade_fill,
    market_move,
    daily_check,
    manual,

    pub fn text(self: JournalTrigger) []const u8 {
        return switch (self) {
            .trade_fill => "trade_fill",
            .market_move => "market_move",
            .daily_check => "daily_check",
            .manual => "manual",
        };
    }

    pub fn defaultTopicTag(self: JournalTrigger) []const u8 {
        return switch (self) {
            .trade_fill => "成交笔记",
            .market_move => "盘面异动",
            .daily_check => "盘后杂记",
            .manual => "随手记",
        };
    }
};

pub const LengthHint = enum {
    short,
    medium,

    pub fn text(self: LengthHint) []const u8 {
        return switch (self) {
            .short => "short",
            .medium => "medium",
        };
    }
};

pub const Prediction = struct {
    stance: []const u8,
    claim: []const u8,
    invalid_if: []const u8,
    horizon_hours: u32,
};

pub const ArticleDraft = struct {
    day: []const u8,
    title: []const u8,
    category: []const u8,
    summary: []const u8,
    body: []const u8,
    key_points: []const []const u8,
    source_ids: []const []const u8,
    prediction: ?Prediction = null,
    arena: std.heap.ArenaAllocator,

    pub fn deinit(self: *ArticleDraft) void {
        self.arena.deinit();
    }
};

pub const JournalDraft = struct {
    day: []const u8,
    title: []const u8,
    mood: []const u8,
    topic_tag: []const u8,
    body: []const u8,
    fact_ids: []const []const u8,
    source_ids: []const []const u8,
    prediction: ?Prediction = null,
    arena: std.heap.ArenaAllocator,

    pub fn deinit(self: *JournalDraft) void {
        self.arena.deinit();
    }
};

pub const AccountFacts = struct {
    position_qty: f64 = 0,
    position_weight_pct: f64 = 0,
    trades_today: u32 = 0,
    total_trades_all_time: u32 = 0,
};

pub const ParseError = error{
    InvalidJson,
    NotObject,
    MissingField,
    WrongType,
    EmptyField,
    StringTooLong,
    DayMismatch,
    UnknownSourceId,
    UnknownFactId,
    InvalidPrediction,
    UnsafeHtml,
    JargonTitle,
    TooMuchJargon,
    TitleTooManyCommas,
    TitleCliche,
    FactPositionMismatch,
    FactTradeMismatch,
    OutOfMemory,
};

/// Convert UTC epoch milliseconds to Asia/Shanghai (UTC+8) "YYYY-MM-DD".
pub fn shanghaiDay(now_ms: i64, out: *[10]u8) []const u8 {
    const shanghai_offset_sec: i64 = 8 * 3600;
    const sec = @divFloor(now_ms, 1000) + shanghai_offset_sec;
    const days_since_epoch = @divFloor(sec, 86400);
    // Howard Hinnant civil_from_days algorithm (exact Gregorian calendar).
    const z = days_since_epoch + 719468;
    const era = @divFloor(if (z >= 0) z else z - 146096, 146097);
    const doe: u64 = @intCast(z - era * 146097); // [0, 146096]
    const yoe: u64 = (doe - doe / 1460 + doe / 36524 - doe / 146096) / 365; // [0, 399]
    var y: i64 = @as(i64, @intCast(yoe)) + era * 400;
    const doy: u64 = doe - (365 * yoe + yoe / 4 - yoe / 100); // [0, 365]
    const mp: u64 = (5 * doy + 2) / 153; // [0, 11]
    const d: u64 = doy - (153 * mp + 2) / 5 + 1; // [1, 31]
    const m: u64 = if (mp < 10) mp + 3 else mp - 9; // [1, 12]
    if (m <= 2) y += 1;

    const year_u: u32 = if (y >= 0) @intCast(y) else 1970;
    return std.fmt.bufPrint(out, "{d:0>4}-{d:0>2}-{d:0>2}", .{ year_u, m, d }) catch "1970-01-01";
}

/// Extract the first balanced JSON object `{...}` from a model reply (handles
/// ```json ... ``` fences or leading/trailing chatter).
pub fn extractJsonObject(raw: []const u8) ?[]const u8 {
    const start = std.mem.indexOfScalar(u8, raw, '{') orelse return null;
    var depth: usize = 0;
    var in_str = false;
    var escaped = false;
    var i: usize = start;
    while (i < raw.len) : (i += 1) {
        const c = raw[i];
        if (in_str) {
            if (escaped) {
                escaped = false;
            } else if (c == '\\') {
                escaped = true;
            } else if (c == '"') {
                in_str = false;
            }
            continue;
        }
        switch (c) {
            '"' => in_str = true,
            '{' => depth += 1,
            '}' => {
                if (depth == 0) return null;
                depth -= 1;
                if (depth == 0) return raw[start .. i + 1];
            },
            else => {},
        }
    }
    return null;
}

pub fn containsUnsafeHtml(text: []const u8) bool {
    const needles = [_][]const u8{
        "<script",  "</script", "<iframe", "<img",    "<svg",
        "<style",   "<div",     "<span",   "<a ",     "javascript:",
        "onerror=", "onload=",
    };
    for (needles) |needle| {
        if (containsAsciiIgnoreCase(text, needle)) return true;
    }
    return false;
}

fn containsAsciiIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0 or needle.len > haystack.len) return false;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[i .. i + needle.len], needle)) return true;
    }
    return false;
}

const HEAVY_JARGON_TERMS = [_][]const u8{
    "边际缓和",
    "边际卖压",
    "边际改善",
    "边际走弱",
    "终端利率",
    "定价权重",
    "结构性买盘",
    "尾部风险",
    "对实际利率脱敏",
    "多杀多",
    "阶段修复",
    "共识机制",
    "鹰派压制",
    "持续上涨动能",
    "货币紧缩环境尚未实质性转变",
    "点阵图",
};

const TITLE_JARGON_TERMS = [_][]const u8{
    "鹰派压制",
    "定价权重",
    "边际缓和",
    "边际卖压",
    "边际改善",
    "边际走弱",
};

pub fn assertPlainLanguageArticle(
    title: []const u8,
    summary: []const u8,
    body: []const u8,
    key_points: []const []const u8,
) ParseError!void {
    for (TITLE_JARGON_TERMS) |term| {
        if (std.mem.indexOf(u8, title, term) != null) return error.JargonTitle;
    }
    var hits: usize = 0;
    for (HEAVY_JARGON_TERMS) |term| {
        var found = std.mem.indexOf(u8, title, term) != null or
            std.mem.indexOf(u8, summary, term) != null or
            std.mem.indexOf(u8, body, term) != null;
        if (!found) {
            for (key_points) |kp| {
                if (std.mem.indexOf(u8, kp, term) != null) {
                    found = true;
                    break;
                }
            }
        }
        if (found) {
            hits += 1;
            if (hits >= 2) return error.TooMuchJargon;
        }
    }
}

const JOURNAL_CLICHES = [_][]const u8{
    "空手看戏",
    "逗笑了",
    "茶倒续了",
    "稳如老狗",
    "楼下煎饼摊",
    "端着茶",
};

pub fn assertNaturalJournalTitle(title: []const u8) ParseError!void {
    var commas: usize = 0;
    var i: usize = 0;
    while (i < title.len) {
        if (title[i] == ',') {
            commas += 1;
            i += 1;
        } else if (i + 3 <= title.len and std.mem.eql(u8, title[i .. i + 3], "，")) {
            commas += 1;
            i += 3;
        } else {
            i += 1;
        }
    }
    if (commas >= 2) return error.TitleTooManyCommas;
    for (JOURNAL_CLICHES) |cliche| {
        if (std.mem.indexOf(u8, title, cliche) != null) return error.TitleCliche;
    }
    if (commas >= 1) {
        const twist_cues = [_][]const u8{ "倒是", "倒挺", "倒续" };
        for (twist_cues) |cue| {
            if (std.mem.indexOf(u8, title, cue) != null) return error.TitleCliche;
        }
    }
}

fn hasPrefixBefore(text: []const u8, idx: usize, prefixes: []const []const u8) bool {
    const window_start = if (idx > 24) idx - 24 else 0;
    const prefix = text[window_start..idx];
    for (prefixes) |p| {
        if (std.mem.indexOf(u8, prefix, p) != null) return true;
    }
    return false;
}

pub fn assertJournalFactConsistency(
    title: []const u8,
    body: []const u8,
    facts: AccountFacts,
) ParseError!void {
    const texts = [_][]const u8{ title, body };
    const past_or_neg = [_][]const u8{
        "之前", "以前", "昨天", "上午", "原本", "本来", "不是", "没有",
        "没再", "不再", "还不", "并未", "并非", "如果", "要是", "打算",
        "计划", "避免", "不",   "没",   "未",   "别",
    };

    for (texts) |text| {
        // 1. Non-empty position claiming empty.
        if (facts.position_qty > 0.00001) {
            const empty_terms = [_][]const u8{ "空仓", "零持仓", "手里没仓", "手里没货", "没持仓" };
            for (empty_terms) |term| {
                var pos: usize = 0;
                while (std.mem.indexOfPos(u8, text, pos, term)) |idx| {
                    if (!hasPrefixBefore(text, idx, &past_or_neg)) {
                        return error.FactPositionMismatch;
                    }
                    pos = idx + term.len;
                }
            }
        }

        // 2. Named position size contradictions (满仓 / 半仓 / 重仓).
        const named_checks = [_]struct { word: []const u8, min_pct: f64, max_pct: f64 }{
            .{ .word = "满仓", .min_pct = 85.0, .max_pct = 100.1 },
            .{ .word = "半仓", .min_pct = 35.0, .max_pct = 65.0 },
            .{ .word = "重仓", .min_pct = 35.0, .max_pct = 100.1 },
        };
        for (named_checks) |chk| {
            var pos: usize = 0;
            while (std.mem.indexOfPos(u8, text, pos, chk.word)) |idx| {
                if (!hasPrefixBefore(text, idx, &past_or_neg)) {
                    if (facts.position_weight_pct < chk.min_pct or facts.position_weight_pct > chk.max_pct) {
                        return error.FactPositionMismatch;
                    }
                }
                pos = idx + chk.word.len;
            }
        }

        // 3. Today's trade count contradictions.
        if (facts.trades_today == 0) {
            const claimed_today = [_][]const u8{
                "今天买了", "今天卖了", "今日买了", "今日卖了",
                "今天成交了", "今日成交了", "今天加了仓", "今天减了仓",
            };
            for (claimed_today) |term| {
                if (std.mem.indexOf(u8, text, term)) |idx| {
                    if (!hasPrefixBefore(text, idx, &past_or_neg)) {
                        return error.FactTradeMismatch;
                    }
                }
            }
        } else {
            const claimed_zero = [_][]const u8{
                "今天没成交", "今日没成交", "今天没有成交", "今日零成交",
                "一整天没动", "全天没动",
            };
            for (claimed_zero) |term| {
                if (std.mem.indexOf(u8, text, term) != null) {
                    return error.FactTradeMismatch;
                }
            }
        }

        // 4. Zero all-time trades yet fabricating multi-trade history.
        if (facts.total_trades_all_time == 0) {
            const fab_terms = [_][]const u8{
                "前面几次", "前几笔", "好几笔", "多笔成交", "历次成交",
                "最早那笔", "又补了一点", "再次补仓",
            };
            for (fab_terms) |term| {
                if (std.mem.indexOf(u8, text, term)) |idx| {
                    if (!hasPrefixBefore(text, idx, &past_or_neg)) {
                        return error.FactTradeMismatch;
                    }
                }
            }
        }
    }
}

pub fn parseAndValidateArticle(
    gpa: std.mem.Allocator,
    raw: []const u8,
    expected_day: []const u8,
    allowed_source_ids: []const []const u8,
) ParseError!ArticleDraft {
    const slice = extractJsonObject(raw) orelse return error.InvalidJson;
    var arena = std.heap.ArenaAllocator.init(gpa);
    errdefer arena.deinit();
    const a = arena.allocator();

    const parsed = std.json.parseFromSlice(std.json.Value, a, slice, .{}) catch return error.InvalidJson;
    if (parsed.value != .object) return error.NotObject;
    const obj = parsed.value.object;

    const day = try reqString(a, obj, "day", 16);
    if (!std.mem.eql(u8, day, expected_day)) return error.DayMismatch;
    const title = try reqString(a, obj, "title", MAX_TITLE_LEN);
    const category = try reqString(a, obj, "category", MAX_CATEGORY_LEN);
    const summary = try reqString(a, obj, "summary", MAX_SUMMARY_LEN);
    const body = try reqString(a, obj, "body", MAX_BODY_LEN);
    const key_points = try reqStringList(a, obj, "key_points", MAX_KEY_POINTS, 400);
    if (key_points.len == 0) return error.EmptyField;
    const source_ids = try optStringList(a, obj, "source_ids", MAX_SOURCES, 128);
    const prediction = try optPrediction(a, obj);

    for (source_ids) |sid| {
        if (!containsSlice(allowed_source_ids, sid)) return error.UnknownSourceId;
    }

    if (containsUnsafeHtml(title) or containsUnsafeHtml(category) or
        containsUnsafeHtml(summary) or containsUnsafeHtml(body))
    {
        return error.UnsafeHtml;
    }
    for (key_points) |kp| {
        if (containsUnsafeHtml(kp)) return error.UnsafeHtml;
    }
    if (prediction) |p| {
        if (containsUnsafeHtml(p.claim) or containsUnsafeHtml(p.invalid_if)) return error.UnsafeHtml;
    }

    try assertPlainLanguageArticle(title, summary, body, key_points);

    return .{
        .day = day,
        .title = title,
        .category = category,
        .summary = summary,
        .body = body,
        .key_points = key_points,
        .source_ids = source_ids,
        .prediction = prediction,
        .arena = arena,
    };
}

pub fn parseAndValidateJournal(
    gpa: std.mem.Allocator,
    raw: []const u8,
    expected_day: []const u8,
    trigger: JournalTrigger,
    allowed_fact_ids: []const []const u8,
    allowed_source_ids: []const []const u8,
    account_facts: AccountFacts,
) ParseError!JournalDraft {
    const slice = extractJsonObject(raw) orelse return error.InvalidJson;
    var arena = std.heap.ArenaAllocator.init(gpa);
    errdefer arena.deinit();
    const a = arena.allocator();

    const parsed = std.json.parseFromSlice(std.json.Value, a, slice, .{}) catch return error.InvalidJson;
    if (parsed.value != .object) return error.NotObject;
    const obj = parsed.value.object;

    const day = try reqString(a, obj, "day", 16);
    if (!std.mem.eql(u8, day, expected_day)) return error.DayMismatch;
    const title = try reqString(a, obj, "title", MAX_TITLE_LEN);
    const mood = try reqString(a, obj, "mood", MAX_MOOD_LEN);
    const topic_tag = optString(a, obj, "topic_tag", MAX_TOPIC_TAG_LEN) catch trigger.defaultTopicTag();
    const body = try reqString(a, obj, "body", MAX_BODY_LEN);
    const fact_ids = try optStringList(a, obj, "fact_ids", MAX_FACTS, 64);
    const source_ids = try optStringList(a, obj, "source_ids", MAX_SOURCES, 128);
    const prediction = try optPrediction(a, obj);

    for (fact_ids) |fid| {
        if (!containsSlice(allowed_fact_ids, fid)) return error.UnknownFactId;
    }
    for (source_ids) |sid| {
        if (!containsSlice(allowed_source_ids, sid)) return error.UnknownSourceId;
    }

    if (containsUnsafeHtml(title) or containsUnsafeHtml(mood) or
        containsUnsafeHtml(topic_tag) or containsUnsafeHtml(body))
    {
        return error.UnsafeHtml;
    }
    if (prediction) |p| {
        if (containsUnsafeHtml(p.claim) or containsUnsafeHtml(p.invalid_if)) return error.UnsafeHtml;
    }

    try assertNaturalJournalTitle(title);
    try assertJournalFactConsistency(title, body, account_facts);

    return .{
        .day = day,
        .title = title,
        .mood = mood,
        .topic_tag = if (topic_tag.len > 0) topic_tag else trigger.defaultTopicTag(),
        .body = body,
        .fact_ids = fact_ids,
        .source_ids = source_ids,
        .prediction = prediction,
        .arena = arena,
    };
}

fn containsSlice(haystack: []const []const u8, needle: []const u8) bool {
    for (haystack) |item| {
        if (std.mem.eql(u8, item, needle)) return true;
    }
    return false;
}

fn reqString(a: std.mem.Allocator, obj: std.json.ObjectMap, key: []const u8, max_len: usize) ParseError![]const u8 {
    const v = obj.get(key) orelse return error.MissingField;
    if (v != .string) return error.WrongType;
    const trimmed = std.mem.trim(u8, v.string, " \t\r\n");
    if (trimmed.len == 0) return error.EmptyField;
    if (trimmed.len > max_len) return error.StringTooLong;
    return a.dupe(u8, trimmed) catch return error.OutOfMemory;
}

fn optString(a: std.mem.Allocator, obj: std.json.ObjectMap, key: []const u8, max_len: usize) ParseError![]const u8 {
    const v = obj.get(key) orelse return error.MissingField;
    if (v == .null) return "";
    if (v != .string) return error.WrongType;
    const trimmed = std.mem.trim(u8, v.string, " \t\r\n");
    if (trimmed.len > max_len) return error.StringTooLong;
    return a.dupe(u8, trimmed) catch return error.OutOfMemory;
}

fn reqStringList(
    a: std.mem.Allocator,
    obj: std.json.ObjectMap,
    key: []const u8,
    max_items: usize,
    max_item_len: usize,
) ParseError![]const []const u8 {
    const v = obj.get(key) orelse return error.MissingField;
    return parseStringArray(a, v, max_items, max_item_len);
}

fn optStringList(
    a: std.mem.Allocator,
    obj: std.json.ObjectMap,
    key: []const u8,
    max_items: usize,
    max_item_len: usize,
) ParseError![]const []const u8 {
    const v = obj.get(key) orelse return &.{};
    if (v == .null) return &.{};
    return parseStringArray(a, v, max_items, max_item_len);
}

fn parseStringArray(
    a: std.mem.Allocator,
    v: std.json.Value,
    max_items: usize,
    max_item_len: usize,
) ParseError![]const []const u8 {
    if (v != .array) return error.WrongType;
    const n = @min(v.array.items.len, max_items);
    var out = a.alloc([]const u8, n) catch return error.OutOfMemory;
    for (v.array.items[0..n], 0..) |item, i| {
        if (item != .string) return error.WrongType;
        const trimmed = std.mem.trim(u8, item.string, " \t\r\n");
        if (trimmed.len == 0) return error.EmptyField;
        if (trimmed.len > max_item_len) return error.StringTooLong;
        out[i] = a.dupe(u8, trimmed) catch return error.OutOfMemory;
    }
    return out;
}

fn optPrediction(a: std.mem.Allocator, obj: std.json.ObjectMap) ParseError!?Prediction {
    const v = obj.get("prediction") orelse return null;
    if (v == .null) return null;
    if (v != .object) return error.InvalidPrediction;
    const po = v.object;
    const stance = reqString(a, po, "stance", 16) catch return error.InvalidPrediction;
    if (!std.mem.eql(u8, stance, "bullish") and
        !std.mem.eql(u8, stance, "bearish") and
        !std.mem.eql(u8, stance, "range"))
    {
        return error.InvalidPrediction;
    }
    const claim = reqString(a, po, "claim", 240) catch return error.InvalidPrediction;
    const invalid_if = reqString(a, po, "invalid_if", 240) catch return error.InvalidPrediction;
    const h_v = po.get("horizon_hours") orelse return error.InvalidPrediction;
    const h: i64 = switch (h_v) {
        .integer => |n| n,
        .float => |f| @intFromFloat(f),
        else => return error.InvalidPrediction,
    };
    if (h < 24 or h > 168) return error.InvalidPrediction;
    return .{
        .stance = stance,
        .claim = claim,
        .invalid_if = invalid_if,
        .horizon_hours = @intCast(h),
    };
}

/// Format a JSON array of strings into `buf`.
pub fn formatStringArrayJson(buf: []u8, items: []const []const u8) ![]const u8 {
    var w: std.Io.Writer = .fixed(buf);
    try w.writeByte('[');
    for (items, 0..) |item, i| {
        if (i > 0) try w.writeByte(',');
        try writeJsonString(&w, item);
    }
    try w.writeByte(']');
    return w.buffered();
}

/// Format optional Prediction as JSON object into `buf`, or null if absent.
pub fn formatPredictionJson(buf: []u8, pred: ?Prediction) !?[]const u8 {
    const p = pred orelse return null;
    var w: std.Io.Writer = .fixed(buf);
    try w.writeAll("{\"stance\":");
    try writeJsonString(&w, p.stance);
    try w.writeAll(",\"claim\":");
    try writeJsonString(&w, p.claim);
    try w.writeAll(",\"invalid_if\":");
    try writeJsonString(&w, p.invalid_if);
    try w.print(",\"horizon_hours\":{d}}}", .{p.horizon_hours});
    return w.buffered();
}

pub fn writeJsonString(w: *std.Io.Writer, s: []const u8) !void {
    try w.writeByte('"');
    for (s) |c| {
        switch (c) {
            '"' => try w.writeAll("\\\""),
            '\\' => try w.writeAll("\\\\"),
            '\n' => try w.writeAll("\\n"),
            '\r' => try w.writeAll("\\r"),
            '\t' => try w.writeAll("\\t"),
            0x00...0x08, 0x0b, 0x0c, 0x0e...0x1f => try w.print("\\u{x:0>4}", .{c}),
            else => try w.writeByte(c),
        }
    }
    try w.writeByte('"');
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

test "shanghaiDay converts UTC epoch ms to Asia/Shanghai YYYY-MM-DD" {
    var buf: [10]u8 = undefined;
    // 2026-12-06 16:00:00 UTC == 2026-12-07 00:00:00 +08:00
    const ms_midnight: i64 = 1796572800_000;
    try testing.expectEqualStrings("2026-12-07", shanghaiDay(ms_midnight, &buf));
    // 1 second earlier is 2026-12-06 23:59:59 +08:00
    try testing.expectEqualStrings("2026-12-06", shanghaiDay(ms_midnight - 1000, &buf));
}

test "parseAndValidateArticle accepts valid plain-language draft" {
    const raw =
        \\```json
        \\{
        \\  "day": "2026-12-07",
        \\  "title": "高利率压着，BTC 现在等什么？",
        \\  "category": "行情拆解",
        \\  "summary": "眼下价格卡在震荡区间，市场在等新的宏观数据表态。",
        \\  "body": "今天现货停在 86500 USDT 附近，整体还在区间里来回磨。\n\n接下来重点看就业和通胀数据，决定降息节奏。",
        \\  "key_points": ["现价在 86500 USDT 附近震荡", "失效条件：放量跌破支撑或宏观转向"],
        \\  "source_ids": ["intel-1"],
        \\  "prediction": {"stance": "range", "claim": "短期继续区间震荡", "invalid_if": "有效跌破 82000", "horizon_hours": 72}
        \\}
        \\```
    ;
    const allowed = [_][]const u8{"intel-1"};
    var draft = try parseAndValidateArticle(testing.allocator, raw, "2026-12-07", &allowed);
    defer draft.deinit();
    try testing.expectEqualStrings("行情拆解", draft.category);
    try testing.expectEqual(@as(usize, 2), draft.key_points.len);
    try testing.expectEqual(@as(usize, 1), draft.source_ids.len);
    try testing.expect(draft.prediction != null);
    try testing.expectEqual(@as(u32, 72), draft.prediction.?.horizon_hours);
}

test "parseAndValidateArticle rejects heavy jargon and unknown sources" {
    const jargon_raw =
        \\{
        \\  "day": "2026-12-07",
        \\  "title": "行情复盘",
        \\  "category": "行情拆解",
        \\  "summary": "边际缓和与尾部风险并存。",
        \\  "body": "市场面临终端利率和结构性买盘分歧。",
        \\  "key_points": ["观察利率变化"],
        \\  "source_ids": []
        \\}
    ;
    try testing.expectError(
        error.TooMuchJargon,
        parseAndValidateArticle(testing.allocator, jargon_raw, "2026-12-07", &.{}),
    );

    const bad_source_raw =
        \\{
        \\  "day": "2026-12-07",
        \\  "title": "今天盘面横盘",
        \\  "category": "行情拆解",
        \\  "summary": "价格在区间里磨。",
        \\  "body": "短线没有明确方向，先观察。",
        \\  "key_points": ["观察方向"],
        \\  "source_ids": ["fabricated-id"]
        \\}
    ;
    try testing.expectError(
        error.UnknownSourceId,
        parseAndValidateArticle(testing.allocator, bad_source_raw, "2026-12-07", &.{}),
    );
}

test "parseAndValidateJournal enforces natural title and ledger fact consistency" {
    const valid_raw =
        \\{
        \\  "day": "2026-12-07",
        \\  "title": "今天没动手",
        \\  "mood": "平静",
        \\  "topic_tag": "盘后杂记",
        \\  "body": "今天盘面波动不大，手里还有一点轻仓，没有做新的买卖。",
        \\  "fact_ids": ["fact_equity"],
        \\  "source_ids": []
        \\}
    ;
    const facts_ids = [_][]const u8{"fact_equity"};
    var ok = try parseAndValidateJournal(
        testing.allocator,
        valid_raw,
        "2026-12-07",
        .daily_check,
        &facts_ids,
        &.{},
        .{ .position_qty = 0.01, .position_weight_pct = 15.0, .trades_today = 0, .total_trades_all_time = 2 },
    );
    defer ok.deinit();
    try testing.expectEqualStrings("今天没动手", ok.title);

    // Multi-comma AI phrasing title rejected.
    const bad_title =
        \\{
        \\  "day": "2026-12-07",
        \\  "title": "价格往上冲，我没动，倒是看了一出戏",
        \\  "mood": "平静",
        \\  "topic_tag": "盘后杂记",
        \\  "body": "今天没有操作。",
        \\  "fact_ids": [],
        \\  "source_ids": []
        \\}
    ;
    try testing.expectError(
        error.TitleTooManyCommas,
        parseAndValidateJournal(testing.allocator, bad_title, "2026-12-07", .daily_check, &.{}, &.{}, .{}),
    );

    // Non-empty position claiming 空仓 rejected.
    const mismatch_pos =
        \\{
        \\  "day": "2026-12-07",
        \\  "title": "今天观望",
        \\  "mood": "平静",
        \\  "topic_tag": "盘后杂记",
        \\  "body": "目前空仓等待更低的位置。",
        \\  "fact_ids": [],
        \\  "source_ids": []
        \\}
    ;
    try testing.expectError(
        error.FactPositionMismatch,
        parseAndValidateJournal(
            testing.allocator,
            mismatch_pos,
            "2026-12-07",
            .daily_check,
            &.{},
            &.{},
            .{ .position_qty = 0.05, .position_weight_pct = 20.0, .trades_today = 0, .total_trades_all_time = 1 },
        ),
    );

    // Today zero trades claiming 今天买了 rejected.
    const mismatch_trade =
        \\{
        \\  "day": "2026-12-07",
        \\  "title": "下午买了一笔",
        \\  "mood": "平静",
        \\  "topic_tag": "成交笔记",
        \\  "body": "今天买了一点现货，等后面表现。",
        \\  "fact_ids": [],
        \\  "source_ids": []
        \\}
    ;
    try testing.expectError(
        error.FactTradeMismatch,
        parseAndValidateJournal(
            testing.allocator,
            mismatch_trade,
            "2026-12-07",
            .daily_check,
            &.{},
            &.{},
            .{ .position_qty = 0, .position_weight_pct = 0, .trades_today = 0, .total_trades_all_time = 0 },
        ),
    );
}
