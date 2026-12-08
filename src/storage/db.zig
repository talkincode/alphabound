//! SQLite storage layer (§6): WAL journal, single writer, migrations,
//! and typed repositories. The journal writer is the only DB writer in the
//! process; everything else reads.

const std = @import("std");
const clock = @import("../core/clock.zig");
const dec = @import("../core/decimal.zig");
const c = @cImport({
    @cInclude("sqlite3.h");
});

pub const DbError = error{
    OpenFailed,
    ExecFailed,
    PrepareFailed,
    BindFailed,
    StepFailed,
    NotFound,
    Busy,
};

const StatsWriteError = DbError || error{WriteFailed};

const migration_0001: [:0]const u8 = @embedFile("migration_0001");
const migration_0002: [:0]const u8 = @embedFile("migration_0002");
const migration_0003: [:0]const u8 = @embedFile("migration_0003");
const migration_0004: [:0]const u8 = @embedFile("migration_0004");
const migration_0005: [:0]const u8 = @embedFile("migration_0005");
const migration_0006: [:0]const u8 = @embedFile("migration_0006");
const migration_0007: [:0]const u8 = @embedFile("migration_0007");
const migration_0008: [:0]const u8 = @embedFile("migration_0008");
const migration_0009: [:0]const u8 = @embedFile("migration_0009");
const migration_0010: [:0]const u8 = @embedFile("migration_0010");
const migration_0011: [:0]const u8 = @embedFile("migration_0011");
const migration_0012: [:0]const u8 = @embedFile("migration_0012");
const migration_0013: [:0]const u8 = @embedFile("migration_0013");
const migration_0015: [:0]const u8 = @embedFile("migration_0015");
const migration_0014: [:0]const u8 = @embedFile("migration_0014");
const migration_0017: [:0]const u8 = @embedFile("migration_0017");
const migration_0016: [:0]const u8 = @embedFile("migration_0016");
const migration_0018: [:0]const u8 = @embedFile("migration_0018");
const intel = @import("../intel/protocol.zig");

/// Ordered list of migrations; user_version tracks the applied count.
const migrations = [_][:0]const u8{
    migration_0001,
    migration_0002,
    migration_0003,
    migration_0004,
    migration_0005,
    migration_0006,
    migration_0007,
    migration_0008,
    migration_0009,
    migration_0010,
    migration_0011,
    migration_0012,
    migration_0013,
    migration_0014,
    migration_0015,
    migration_0016,
    migration_0017,
    migration_0018,
};

/// Expected user_version for a fully migrated database (restore drills).
pub const expected_user_version: i64 = migrations.len;

pub const Db = struct {
    handle: *c.sqlite3,

    /// Open (creating if needed) with the §6.1 pragmas and run migrations.
    pub fn open(path: [:0]const u8) DbError!Db {
        var handle: ?*c.sqlite3 = null;
        const flags = c.SQLITE_OPEN_READWRITE | c.SQLITE_OPEN_CREATE;
        if (c.sqlite3_open_v2(path.ptr, &handle, flags, null) != c.SQLITE_OK) {
            if (handle) |h| _ = c.sqlite3_close(h);
            return DbError.OpenFailed;
        }
        var db = Db{ .handle = handle.? };
        errdefer db.close();

        try db.execAll(
            \\PRAGMA journal_mode = WAL;
            \\PRAGMA synchronous = FULL;
            \\PRAGMA busy_timeout = 5000;
            \\PRAGMA foreign_keys = ON;
        );
        try db.migrate();
        return db;
    }

    pub fn close(self: *Db) void {
        _ = c.sqlite3_close(self.handle);
    }

    /// Open an existing database strictly read-only (no migrations, no WAL
    /// conversion). For restore drills / backup verification (AC-OPS4).
    pub fn openReadOnly(path: [:0]const u8) DbError!Db {
        var handle: ?*c.sqlite3 = null;
        if (c.sqlite3_open_v2(path.ptr, &handle, c.SQLITE_OPEN_READONLY, null) != c.SQLITE_OK) {
            if (handle) |h| _ = c.sqlite3_close(h);
            return DbError.OpenFailed;
        }
        var db = Db{ .handle = handle.? };
        errdefer db.close();
        try db.execAll("PRAGMA busy_timeout = 5000;");
        return db;
    }

    /// Execute a multi-statement SQL string (no results expected).
    pub fn execAll(self: *Db, sql: [:0]const u8) DbError!void {
        var errmsg: [*c]u8 = null;
        if (c.sqlite3_exec(self.handle, sql.ptr, null, null, &errmsg) != c.SQLITE_OK) {
            if (errmsg != null) c.sqlite3_free(errmsg);
            return DbError.ExecFailed;
        }
    }

    fn migrate(self: *Db) DbError!void {
        const current = try self.queryInt("PRAGMA user_version");
        var v: usize = @intCast(current);
        while (v < migrations.len) : (v += 1) {
            try self.execAll("BEGIN IMMEDIATE");
            errdefer self.execAll("ROLLBACK") catch {};
            try self.execAll(migrations[v]);
            var vbuf: [64:0]u8 = undefined;
            const stmt = std.fmt.bufPrintZ(&vbuf, "PRAGMA user_version = {d}", .{v + 1}) catch return DbError.ExecFailed;
            try self.execAll(stmt);
            try self.execAll("COMMIT");
        }
    }

    pub fn prepare(self: *Db, sql: [:0]const u8) DbError!Stmt {
        var stmt: ?*c.sqlite3_stmt = null;
        if (c.sqlite3_prepare_v2(self.handle, sql.ptr, -1, &stmt, null) != c.SQLITE_OK) {
            return DbError.PrepareFailed;
        }
        return Stmt{ .handle = stmt.? };
    }

    /// Run a query returning a single integer (first column of first row).
    pub fn queryInt(self: *Db, comptime sql: [:0]const u8) DbError!i64 {
        var stmt = try self.prepare(sql);
        defer stmt.finalize();
        if (try stmt.step()) return stmt.columnInt(0);
        return DbError.NotFound;
    }

    /// True when this connection can take the write lock right now. Used to
    /// prove the ledger is writable again after a failed write.
    pub fn probeWritable(self: *Db) bool {
        self.execAll("BEGIN IMMEDIATE") catch return false;
        self.execAll("ROLLBACK") catch return false;
        return true;
    }

    pub fn lastInsertRowid(self: *Db) i64 {
        return c.sqlite3_last_insert_rowid(self.handle);
    }

    pub fn changes(self: *Db) i64 {
        return c.sqlite3_changes(self.handle);
    }
};

pub const Stmt = struct {
    handle: *c.sqlite3_stmt,

    pub fn finalize(self: *Stmt) void {
        _ = c.sqlite3_finalize(self.handle);
    }

    pub fn reset(self: *Stmt) void {
        _ = c.sqlite3_reset(self.handle);
        _ = c.sqlite3_clear_bindings(self.handle);
    }

    /// 1-based index. Uses SQLITE_STATIC (null destructor): the slice must
    /// stay valid until step() completes — all repos bind-then-step within
    /// one call, so this holds. (SQLITE_TRANSIENT's -1 sentinel doesn't
    /// survive translate-c alignment checks.)
    pub fn bindText(self: *Stmt, idx: c_int, text: []const u8) DbError!void {
        const rc = c.sqlite3_bind_text(self.handle, idx, text.ptr, @intCast(text.len), null);
        if (rc != c.SQLITE_OK) return DbError.BindFailed;
    }

    pub fn bindInt(self: *Stmt, idx: c_int, v: i64) DbError!void {
        if (c.sqlite3_bind_int64(self.handle, idx, v) != c.SQLITE_OK) return DbError.BindFailed;
    }

    pub fn bindFloat(self: *Stmt, idx: c_int, v: f64) DbError!void {
        if (c.sqlite3_bind_double(self.handle, idx, v) != c.SQLITE_OK) return DbError.BindFailed;
    }

    /// Returns true if a row is available, false when done.
    pub fn step(self: *Stmt) DbError!bool {
        return switch (c.sqlite3_step(self.handle)) {
            c.SQLITE_ROW => true,
            c.SQLITE_DONE => false,
            c.SQLITE_BUSY => DbError.Busy,
            else => DbError.StepFailed,
        };
    }

    /// AC-FD6: retry on SQLITE_BUSY for critical writers (events/orders/fills).
    /// Does **not** reset bindings — only re-steps after busy_timeout already waited.
    pub fn stepCritical(self: *Stmt) DbError!bool {
        const policy = @import("policy.zig");
        const max_retries: u32 = 8;
        var attempt: u32 = 0;
        while (true) {
            const rc = c.sqlite3_step(self.handle);
            switch (rc) {
                c.SQLITE_ROW => return true,
                c.SQLITE_DONE => return false,
                c.SQLITE_BUSY, c.SQLITE_LOCKED => {
                    switch (policy.onBusy(attempt, max_retries)) {
                        .retry => {
                            attempt += 1;
                            continue;
                        },
                        .degrade_telemetry => return DbError.Busy,
                    }
                },
                else => return DbError.StepFailed,
            }
        }
    }

    pub fn columnInt(self: *Stmt, idx: c_int) i64 {
        return c.sqlite3_column_int64(self.handle, idx);
    }

    pub fn columnIsNull(self: *Stmt, idx: c_int) bool {
        return c.sqlite3_column_type(self.handle, idx) == c.SQLITE_NULL;
    }

    pub fn columnFloat(self: *Stmt, idx: c_int) f64 {
        return c.sqlite3_column_double(self.handle, idx);
    }

    /// Valid only until the next step/reset/finalize.
    pub fn columnText(self: *Stmt, idx: c_int) []const u8 {
        const ptr = c.sqlite3_column_text(self.handle, idx);
        if (ptr == null) return "";
        const len: usize = @intCast(c.sqlite3_column_bytes(self.handle, idx));
        return ptr[0..len];
    }
};

// ---------------------------------------------------------------------------
// Repositories

pub const EventRow = struct {
    event_id: []const u8,
    ts: []const u8,
    type: []const u8,
    source: []const u8,
    severity: []const u8,
    correlation_id: []const u8 = "",
    state_version: i64 = 0,
    software_version: []const u8 = "",
    config_hash: []const u8 = "",
    payload_json: []const u8 = "{}",
    content_hash: []const u8 = "",
};

pub const EventJsonResult = struct {
    json: []const u8,
    returned_rows: usize,
    truncated: bool,
};

pub const EventsRepo = struct {
    insert: Stmt,

    pub fn init(db: *Db) DbError!EventsRepo {
        return .{ .insert = try db.prepare(
            \\INSERT INTO events (event_id, ts, type, source, severity,
            \\  correlation_id, state_version, software_version, config_hash,
            \\  payload_json, content_hash)
            \\VALUES (?1,?2,?3,?4,?5,?6,?7,?8,?9,?10,?11)
        ) };
    }

    pub fn deinit(self: *EventsRepo) void {
        self.insert.finalize();
    }

    pub fn append(self: *EventsRepo, row: EventRow) DbError!void {
        self.insert.reset();
        try self.insert.bindText(1, row.event_id);
        try self.insert.bindText(2, row.ts);
        try self.insert.bindText(3, row.type);
        try self.insert.bindText(4, row.source);
        try self.insert.bindText(5, row.severity);
        try self.insert.bindText(6, row.correlation_id);
        try self.insert.bindInt(7, row.state_version);
        try self.insert.bindText(8, row.software_version);
        try self.insert.bindText(9, row.config_hash);
        try self.insert.bindText(10, row.payload_json);
        try self.insert.bindText(11, row.content_hash);
        _ = try self.insert.stepCritical();
    }

    /// Newest events as a JSON array (newest first). payload_json must already be valid JSON object.
    pub fn listRecentJson(self: *EventsRepo, db: *Db, out: []u8, limit: i64) DbError![]const u8 {
        return (try self.listRecentJsonWithStatus(db, out, limit)).json;
    }

    /// Like `listRecentJson`, but reports when the output byte budget stopped
    /// the listing early. Callers with a fixed-size cache can log the shortfall
    /// rather than silently mistaking a partial array for a full one.
    pub fn listRecentJsonWithStatus(self: *EventsRepo, db: *Db, out: []u8, limit: i64) DbError!EventJsonResult {
        _ = self;
        var stmt = try db.prepare(
            \\SELECT event_id, ts, type, source, severity, state_version, payload_json
            \\FROM events ORDER BY ts DESC LIMIT ?1
        );
        defer stmt.finalize();
        try stmt.bindInt(1, limit);
        return writeEventRowsWithStatus(&stmt, out);
    }

    /// Agent decision-related events (proposal / invalid / llm fail / reflection), newest first.
    /// Scheduler wake-ups (AGENT_TRIGGER) stay in the raw events feed only.
    pub fn listAgentDecisionsJson(self: *EventsRepo, db: *Db, out: []u8, limit: i64) DbError![]const u8 {
        return (try self.listAgentDecisionsJsonWithStatus(db, out, limit)).json;
    }

    pub fn listAgentDecisionsJsonWithStatus(self: *EventsRepo, db: *Db, out: []u8, limit: i64) DbError!EventJsonResult {
        _ = self;
        var stmt = try db.prepare(
            \\SELECT event_id, ts, type, source, severity, state_version, payload_json
            \\FROM events
            \\WHERE type GLOB 'AGENT_*' AND type != 'AGENT_TRIGGER'
            \\ORDER BY ts DESC
            \\LIMIT ?1
        );
        defer stmt.finalize();
        try stmt.bindInt(1, limit);
        return writeEventRowsWithStatus(&stmt, out);
    }

    /// Events inside [ts_from, ts_to] (RFC3339 strings compare lexicographically),
    /// newest first. Backs the 复盘「事件流」window around a decision.
    pub fn listWindowJson(
        self: *EventsRepo,
        db: *Db,
        out: []u8,
        ts_from: []const u8,
        ts_to: []const u8,
        limit: i64,
    ) DbError![]const u8 {
        _ = self;
        var stmt = try db.prepare(
            \\SELECT event_id, ts, type, source, severity, state_version, payload_json
            \\FROM events
            \\WHERE ts >= ?1 AND ts <= ?2
            \\ORDER BY ts DESC
            \\LIMIT ?3
        );
        defer stmt.finalize();
        try stmt.bindText(1, ts_from);
        try stmt.bindText(2, ts_to);
        try stmt.bindInt(3, limit);
        return writeEventRows(&stmt, out);
    }

    /// payload_json of the newest event with this type + decision_id in payload,
    /// copied into `out`. Null when absent. Feeds the review chat prompt.
    pub fn proposalPayloadByDecision(
        self: *EventsRepo,
        db: *Db,
        out: []u8,
        decision_id: []const u8,
    ) DbError!?[]const u8 {
        _ = self;
        var stmt = try db.prepare(
            \\SELECT payload_json FROM events
            \\WHERE type = 'AGENT_PROPOSAL_OK'
            \\  AND json_extract(payload_json, '$.decision_id') = ?1
            \\ORDER BY ts DESC LIMIT 1
        );
        defer stmt.finalize();
        try stmt.bindText(1, decision_id);
        if (!try stmt.step()) return null;
        const p = stmt.columnText(0);
        const n = @min(p.len, out.len);
        @memcpy(out[0..n], p[0..n]);
        return out[0..n];
    }

    /// Compact proposal lines inside [ts_from, ts_to] (oldest first) for the
    /// review tool round: ts/action/weight/conf/admission verdict only.
    /// Consecutive no-op decisions since the last proposal that actually
    /// executed. `E_hold_streak.evidence_count` only ever grew (rebalances
    /// never reset it), so the "consecutive HOLD" fact the prompt reasons
    /// about was a lifetime counter. Derived from the audit log instead.
    pub fn noopStreakSinceLastExecution(self: *EventsRepo, db: *Db) DbError!u32 {
        return self.noopStreakSince(db, "");
    }

    pub fn noopStreakSince(self: *EventsRepo, db: *Db, since_ts: []const u8) DbError!u32 {
        _ = self;
        var stmt = try db.prepare(
            \\SELECT count(*) FROM events
            \\WHERE type = 'AGENT_PROPOSAL_OK' AND ts >= ?1
            \\  AND seq > COALESCE((
            \\    SELECT max(seq) FROM events
            \\    WHERE type = 'AGENT_PROPOSAL_OK' AND ts >= ?1
            \\      AND json_extract(payload_json, '$.executed') = 1
            \\  ), 0)
        );
        defer stmt.finalize();
        try stmt.bindText(1, since_ts);
        if (!(try stmt.step())) return 0;
        const n = stmt.columnInt(0);
        return if (n < 0) 0 else @intCast(@min(n, std.math.maxInt(u32)));
    }

    pub fn writeProposalsWindowCompact(
        self: *EventsRepo,
        db: *Db,
        w: *std.Io.Writer,
        ts_from: []const u8,
        ts_to: []const u8,
        limit: i64,
    ) DbError!void {
        _ = self;
        var stmt = try db.prepare(
            \\SELECT ts,
            \\  COALESCE(json_extract(payload_json,'$.decision_id'),''),
            \\  COALESCE(json_extract(payload_json,'$.action'),''),
            \\  COALESCE(json_extract(payload_json,'$.target_btc_weight'),''),
            \\  COALESCE(json_extract(payload_json,'$.confidence'),''),
            \\  COALESCE(json_extract(payload_json,'$.admission.verdict'),''),
            \\  COALESCE(json_extract(payload_json,'$.executed'),0)
            \\FROM (
            \\  SELECT ts, payload_json FROM events
            \\  WHERE type = 'AGENT_PROPOSAL_OK' AND ts >= ?1 AND ts <= ?2
            \\  ORDER BY ts DESC LIMIT ?3
            \\) ORDER BY ts ASC
        );
        defer stmt.finalize();
        try stmt.bindText(1, ts_from);
        try stmt.bindText(2, ts_to);
        try stmt.bindInt(3, limit);
        w.writeAll("\"rows\":[") catch return DbError.StepFailed;
        var i: usize = 0;
        while (try stmt.step()) : (i += 1) {
            const mark = w.end;
            const wrote = blk: {
                if (i > 0) w.writeByte(',') catch break :blk false;
                w.print(
                    "{{\"ts\":\"{s}\",\"decision_id\":\"{s}\",\"action\":\"{s}\",\"w\":\"{s}\",\"conf\":\"{s}\",\"verdict\":\"{s}\",\"executed\":{d}}}",
                    .{
                        stmt.columnText(0),
                        stmt.columnText(1),
                        stmt.columnText(2),
                        stmt.columnText(3),
                        stmt.columnText(4),
                        stmt.columnText(5),
                        stmt.columnInt(6),
                    },
                ) catch break :blk false;
                break :blk true;
            };
            if (!wrote) {
                w.end = mark;
                break;
            }
        }
        w.writeAll("]") catch return DbError.StepFailed;
    }

    /// Serialize stepped event rows as a valid JSON array. If a row overflows,
    /// keep the newest rows that fit and report the truncation so cache callers
    /// can retry with a smaller SQL limit.
    fn writeEventRowsWithStatus(stmt: *Stmt, out: []u8) DbError!EventJsonResult {
        if (out.len < 2) return DbError.StepFailed;
        var w: std.Io.Writer = .fixed(out[0 .. out.len - 1]); // reserve "]"
        w.writeAll("[") catch return DbError.StepFailed;
        var i: usize = 0;
        var truncated = false;
        while (try stmt.step()) : (i += 1) {
            const mark = w.end;
            const wrote = blk: {
                if (i > 0) w.writeAll(",") catch break :blk false;
                w.print(
                    "{{\"event_id\":\"{s}\",\"ts\":\"{s}\",\"type\":\"{s}\",\"source\":\"{s}\",\"severity\":\"{s}\",\"state_version\":{d},\"payload\":{s}}}",
                    .{
                        stmt.columnText(0),
                        stmt.columnText(1),
                        stmt.columnText(2),
                        stmt.columnText(3),
                        stmt.columnText(4),
                        stmt.columnInt(5),
                        stmt.columnText(6),
                    },
                ) catch break :blk false;
                break :blk true;
            };
            if (!wrote) {
                w.end = mark;
                truncated = true;
                break;
            }
        }
        out[w.end] = ']';
        return .{
            .json = out[0 .. w.end + 1],
            .returned_rows = i,
            .truncated = truncated,
        };
    }

    fn writeEventRows(stmt: *Stmt, out: []u8) DbError![]const u8 {
        return (try writeEventRowsWithStatus(stmt, out)).json;
    }

    /// Compact event objects for agent context (oldest first). Writes into `backing`
    /// and fills `out_ptrs` with slices. Returns count written (≤ out_ptrs.len).
    pub fn listCompactForContext(
        self: *EventsRepo,
        db: *Db,
        backing: []u8,
        out_ptrs: [][]const u8,
    ) DbError!usize {
        _ = self;
        if (out_ptrs.len == 0) return 0;
        const limit: i64 = @intCast(out_ptrs.len);
        var stmt = try db.prepare(
            \\SELECT type, severity, state_version, ts
            \\FROM events
            \\WHERE severity IN ('INFO','WARN','CRITICAL')
            \\ORDER BY ts DESC
            \\LIMIT ?1
        );
        defer stmt.finalize();
        try stmt.bindInt(1, limit);

        // Collect newest-first into temporary slots, then reverse.
        var tmp_ptrs: [16][]const u8 = undefined;
        var n: usize = 0;
        var off: usize = 0;
        while (try stmt.step()) {
            if (n >= out_ptrs.len) break;
            var w: std.Io.Writer = .fixed(backing[off..]);
            w.print(
                "{{\"type\":\"{s}\",\"severity\":\"{s}\",\"state_version\":{d},\"ts\":\"{s}\"}}",
                .{
                    stmt.columnText(0),
                    stmt.columnText(1),
                    stmt.columnInt(2),
                    stmt.columnText(3),
                },
            ) catch return DbError.StepFailed;
            const piece = w.buffered();
            tmp_ptrs[n] = piece;
            off += piece.len;
            // pad 1 byte separator so slices stay distinct if needed
            if (off < backing.len) {
                backing[off] = 0;
                off += 1;
            }
            n += 1;
        }
        // Oldest first for deterministic context narrative.
        var i: usize = 0;
        while (i < n) : (i += 1) {
            out_ptrs[i] = tmp_ptrs[n - 1 - i];
        }
        return n;
    }

    /// One own past proposal row for the self-review context section.
    pub const ProposalRow = struct { ts: []const u8, payload: []const u8 };

    /// Own recent decision proposals (oldest first) with raw payload JSON.
    /// First-party audit data for the agent's self-review section.
    pub fn listProposalsForContext(
        self: *EventsRepo,
        db: *Db,
        backing: []u8,
        out: []ProposalRow,
    ) DbError!usize {
        _ = self;
        if (out.len == 0) return 0;
        const limit: i64 = @intCast(out.len);
        var stmt = try db.prepare(
            \\SELECT ts, payload_json
            \\FROM events
            \\WHERE type = 'AGENT_PROPOSAL_OK'
            \\ORDER BY ts DESC
            \\LIMIT ?1
        );
        defer stmt.finalize();
        try stmt.bindInt(1, limit);

        var tmp: [16]EventsRepo.ProposalRow = undefined;
        var n: usize = 0;
        var off: usize = 0;
        while (try stmt.step()) {
            if (n >= out.len) break;
            const ts = stmt.columnText(0);
            const payload = stmt.columnText(1);
            if (off + ts.len + payload.len > backing.len) break;
            @memcpy(backing[off .. off + ts.len], ts);
            const ts_slice = backing[off .. off + ts.len];
            off += ts.len;
            @memcpy(backing[off .. off + payload.len], payload);
            const pl_slice = backing[off .. off + payload.len];
            off += payload.len;
            tmp[n] = .{ .ts = ts_slice, .payload = pl_slice };
            n += 1;
        }
        // Oldest first for deterministic context narrative.
        var i: usize = 0;
        while (i < n) : (i += 1) {
            out[i] = tmp[n - 1 - i];
        }
        return n;
    }
};

/// Online backup via SQLite Backup API (§6.1). Safe with WAL; single writer.
pub fn backupToPath(db: *Db, dest_path: [:0]const u8) DbError!void {
    var dest: ?*c.sqlite3 = null;
    if (c.sqlite3_open_v2(dest_path.ptr, &dest, c.SQLITE_OPEN_READWRITE | c.SQLITE_OPEN_CREATE, null) != c.SQLITE_OK) {
        if (dest) |h| _ = c.sqlite3_close(h);
        return DbError.OpenFailed;
    }
    defer _ = c.sqlite3_close(dest.?);

    const bak = c.sqlite3_backup_init(dest.?, "main", db.handle, "main");
    if (bak == null) return DbError.ExecFailed;
    defer _ = c.sqlite3_backup_finish(bak);

    // Copy all pages; retry briefly on BUSY/LOCKED (no sleep — single-writer daemon).
    var tries: u8 = 0;
    while (tries < 64) : (tries += 1) {
        const rc = c.sqlite3_backup_step(bak, -1);
        if (rc == c.SQLITE_DONE) return;
        if (rc == c.SQLITE_OK) continue;
        if (rc == c.SQLITE_BUSY or rc == c.SQLITE_LOCKED) continue;
        return DbError.ExecFailed;
    }
    return DbError.Busy;
}

pub const OrderRow = struct {
    client_order_id: []const u8,
    exchange_order_id: []const u8 = "",
    decision_id: []const u8,
    side: []const u8,
    qty: []const u8,
    price: []const u8,
    status: []const u8,
    created_ts: []const u8,
    updated_ts: []const u8,
};

/// Fixed-capacity text field so rows can outlive a statement without an allocator.
pub fn FixedStr(comptime N: usize) type {
    return struct {
        buf: [N]u8 = undefined,
        len: usize = 0,

        pub fn set(self: *@This(), text: []const u8) void {
            const n = @min(text.len, N);
            @memcpy(self.buf[0..n], text[0..n]);
            self.len = n;
        }

        pub fn get(self: *const @This()) []const u8 {
            return self.buf[0..self.len];
        }
    };
}

/// An order row that may still be resting on the venue (not terminal).
pub const OpenOrderRow = struct {
    client_order_id: FixedStr(40) = .{},
    exchange_order_id: FixedStr(40) = .{},
    decision_id: FixedStr(64) = .{},
    side: FixedStr(8) = .{},
    qty: FixedStr(40) = .{},
    status: FixedStr(16) = .{},
    created_ts: FixedStr(40) = .{},
};

/// Voluntary trading activity since a timestamp (guardrail inputs).
pub const TradeActivity = struct {
    /// Distinct agent decisions with at least one filled/partial order.
    agent_decisions: u32 = 0,
    /// Side of the most recent filled/partial order of any origin ("" if none).
    last_side: FixedStr(8) = .{},
    last_ts: FixedStr(40) = .{},
};

pub const OrdersRepo = struct {
    upsert_stmt: Stmt,

    pub fn init(db: *Db) DbError!OrdersRepo {
        return .{ .upsert_stmt = try db.prepare(
            \\INSERT INTO orders (client_order_id, exchange_order_id, decision_id,
            \\  side, qty, price, status, created_ts, updated_ts)
            \\VALUES (?1,?2,?3,?4,?5,?6,?7,?8,?9)
            \\ON CONFLICT(client_order_id) DO UPDATE SET
            \\  exchange_order_id = CASE
            \\    WHEN excluded.exchange_order_id = '' THEN orders.exchange_order_id
            \\    ELSE excluded.exchange_order_id END,
            \\  status = excluded.status,
            \\  price = excluded.price,
            \\  updated_ts = excluded.updated_ts
            \\WHERE orders.status NOT IN ('FILLED','CANCELED','REJECTED')
            \\   OR excluded.status = orders.status
        ) };
    }

    pub fn deinit(self: *OrdersRepo) void {
        self.upsert_stmt.finalize();
    }

    pub fn upsert(self: *OrdersRepo, row: OrderRow) DbError!void {
        self.upsert_stmt.reset();
        try self.upsert_stmt.bindText(1, row.client_order_id);
        try self.upsert_stmt.bindText(2, row.exchange_order_id);
        try self.upsert_stmt.bindText(3, row.decision_id);
        try self.upsert_stmt.bindText(4, row.side);
        try self.upsert_stmt.bindText(5, row.qty);
        try self.upsert_stmt.bindText(6, row.price);
        try self.upsert_stmt.bindText(7, row.status);
        try self.upsert_stmt.bindText(8, row.created_ts);
        try self.upsert_stmt.bindText(9, row.updated_ts);
        _ = try self.upsert_stmt.stepCritical();
    }

    /// Orders whose final state this process has not recorded (oldest first).
    /// A crash between intent and outcome leaves rows here; recovery must
    /// resolve each against the venue before new trading is allowed.
    pub fn listNonTerminal(self: *OrdersRepo, db: *Db, out: []OpenOrderRow) DbError!usize {
        _ = self;
        var stmt = try db.prepare(
            \\SELECT client_order_id, exchange_order_id, decision_id, side, qty, status, created_ts
            \\FROM orders WHERE status NOT IN ('FILLED','CANCELED','REJECTED')
            \\ORDER BY created_ts ASC LIMIT ?1
        );
        defer stmt.finalize();
        try stmt.bindInt(1, @intCast(out.len));
        var n: usize = 0;
        while (try stmt.step()) {
            if (n >= out.len) break;
            out[n] = .{};
            out[n].client_order_id.set(stmt.columnText(0));
            out[n].exchange_order_id.set(stmt.columnText(1));
            out[n].decision_id.set(stmt.columnText(2));
            out[n].side.set(stmt.columnText(3));
            out[n].qty.set(stmt.columnText(4));
            out[n].status.set(stmt.columnText(5));
            out[n].created_ts.set(stmt.columnText(6));
            n += 1;
        }
        return n;
    }

    /// Executed-trade activity since `since_ts` (RFC3339). Operator (`dec_op_*`)
    /// and flatten (`dec_exit_*`) decisions are not counted as agent decisions
    /// but still define the most recent trade for the reverse-trade cooldown.
    pub fn recentTradeActivity(db: *Db, since_ts: []const u8) DbError!TradeActivity {
        var out = TradeActivity{};
        var cnt = try db.prepare(
            \\SELECT COUNT(DISTINCT decision_id) FROM orders
            \\WHERE created_ts >= ?1 AND status IN ('FILLED','PARTIAL')
            \\  AND substr(decision_id, 1, 7) <> 'dec_op_'
            \\  AND substr(decision_id, 1, 9) <> 'dec_exit_'
        );
        defer cnt.finalize();
        try cnt.bindText(1, since_ts);
        if (try cnt.step()) out.agent_decisions = @intCast(@max(@as(i64, 0), cnt.columnInt(0)));
        var last = try db.prepare(
            \\SELECT side, created_ts FROM orders
            \\WHERE created_ts >= ?1 AND status IN ('FILLED','PARTIAL')
            \\ORDER BY created_ts DESC LIMIT 1
        );
        defer last.finalize();
        try last.bindText(1, since_ts);
        if (try last.step()) {
            out.last_side.set(last.columnText(0));
            out.last_ts.set(last.columnText(1));
        }
        return out;
    }

    /// Newest orders as JSON array (newest first by updated_ts).
    pub fn listRecentJson(self: *OrdersRepo, db: *Db, out: []u8, limit: i64) DbError![]const u8 {
        _ = self;
        var stmt = try db.prepare(
            \\SELECT client_order_id, exchange_order_id, decision_id, side, qty, price,
            \\  status, created_ts, updated_ts
            \\FROM orders ORDER BY updated_ts DESC LIMIT ?1
        );
        defer stmt.finalize();
        try stmt.bindInt(1, limit);
        var w: std.Io.Writer = .fixed(out);
        w.writeAll("[") catch return DbError.StepFailed;
        var i: usize = 0;
        while (try stmt.step()) : (i += 1) {
            if (i > 0) w.writeAll(",") catch return DbError.StepFailed;
            w.print(
                "{{\"client_order_id\":\"{s}\",\"exchange_order_id\":\"{s}\",\"decision_id\":\"{s}\",\"side\":\"{s}\",\"qty\":\"{s}\",\"price\":\"{s}\",\"status\":\"{s}\",\"created_ts\":\"{s}\",\"updated_ts\":\"{s}\"}}",
                .{
                    stmt.columnText(0),
                    stmt.columnText(1),
                    stmt.columnText(2),
                    stmt.columnText(3),
                    stmt.columnText(4),
                    stmt.columnText(5),
                    stmt.columnText(6),
                    stmt.columnText(7),
                    stmt.columnText(8),
                },
            ) catch return DbError.StepFailed;
        }
        w.writeAll("]") catch return DbError.StepFailed;
        return w.buffered();
    }
};

pub const FillRow = struct {
    fill_id: []const u8,
    order_id: []const u8,
    price: []const u8,
    qty: []const u8,
    fee: []const u8,
    fee_ccy: []const u8 = "USDT",
    ts: []const u8,
};

/// Cumulative execution state of one order as the venue reports it
/// (`accFillSz`, `avgPx`, accumulated fee).
pub const CumulativeFill = struct {
    order_id: []const u8,
    cum_qty: dec.Decimal,
    avg_price: dec.Decimal,
    cum_fee: dec.Decimal,
    fee_ccy: []const u8,
    ts: []const u8,
};

/// The tranche newly recorded by `applyCumulative` (zero qty = nothing new).
pub const FillIncrement = struct {
    qty: dec.Decimal = dec.Decimal.zero,
    price: dec.Decimal = dec.Decimal.zero,
    fee: dec.Decimal = dec.Decimal.zero,
};

pub const FillsRepo = struct {
    insert: Stmt,
    insert_strict: Stmt,
    sums: Stmt,

    pub fn init(db: *Db) DbError!FillsRepo {
        var insert = try db.prepare(
            \\INSERT OR IGNORE INTO fills (fill_id, order_id, price, qty, fee, fee_ccy, ts)
            \\VALUES (?1,?2,?3,?4,?5,?6,?7)
        );
        errdefer insert.finalize();
        var insert_strict = try db.prepare(
            \\INSERT INTO fills (fill_id, order_id, price, qty, fee, fee_ccy, ts)
            \\VALUES (?1,?2,?3,?4,?5,?6,?7)
        );
        errdefer insert_strict.finalize();
        const sums = try db.prepare("SELECT qty, price, fee, fee_ccy FROM fills WHERE order_id = ?1");
        return .{ .insert = insert, .insert_strict = insert_strict, .sums = sums };
    }

    pub fn deinit(self: *FillsRepo) void {
        self.insert.finalize();
        self.insert_strict.finalize();
        self.sums.finalize();
    }

    /// Project the venue's *cumulative* order execution into the ledger as
    /// increments. Rows are real tranches (qty/price/fee of what was newly
    /// observed), so every reader that sums rows sees the correct total, a
    /// repeated or out-of-order query adds nothing, and a per-trade feed that
    /// lands later can reconcile against the same totals without double
    /// counting. Replaces the old single `clOrdId + "f0"` row that
    /// `INSERT OR IGNORE` froze at its first value.
    pub fn applyCumulative(self: *FillsRepo, db: *Db, cum: CumulativeFill) DbError!FillIncrement {
        _ = db;
        const D = dec.Decimal;
        self.sums.reset();
        defer self.sums.reset();
        self.sums.bindText(1, cum.order_id) catch return DbError.BindFailed;
        var rows: i64 = 0;
        var seen_qty = D.zero;
        var seen_notional = D.zero;
        var seen_fee = D.zero;
        while (try self.sums.step()) {
            rows += 1;
            const q = D.parse(self.sums.columnText(0)) catch continue;
            seen_qty = seen_qty.add(q) catch return DbError.StepFailed;
            if (D.parse(self.sums.columnText(1))) |p| {
                const notional = q.mul(p, .down) catch return DbError.StepFailed;
                seen_notional = seen_notional.add(notional) catch return DbError.StepFailed;
            } else |_| {}
            if (std.mem.eql(u8, self.sums.columnText(3), cum.fee_ccy)) {
                if (D.parse(self.sums.columnText(2))) |f| {
                    seen_fee = seen_fee.add(f) catch return DbError.StepFailed;
                } else |_| {}
            }
        }
        self.sums.reset();

        const new_qty = cum.cum_qty.sub(seen_qty) catch return DbError.StepFailed;
        if (!new_qty.gt(D.zero)) return .{};

        const cum_notional = cum.cum_qty.mul(cum.avg_price, .down) catch return DbError.StepFailed;
        var price = cum.avg_price;
        if (rows > 0) {
            const tranche = cum_notional.sub(seen_notional) catch return DbError.StepFailed;
            if (tranche.gt(D.zero)) price = tranche.div(new_qty, .down) catch return DbError.StepFailed;
        }
        var fee = cum.cum_fee.sub(seen_fee) catch return DbError.StepFailed;
        if (fee.isNegative()) fee = D.zero;

        var id_buf: [64]u8 = undefined;
        const fill_id = std.fmt.bufPrint(&id_buf, "{s}f{d}", .{ cum.order_id, rows }) catch return DbError.BindFailed;
        var price_buf: [48]u8 = undefined;
        var qty_buf: [48]u8 = undefined;
        var fee_buf: [48]u8 = undefined;
        self.insert_strict.reset();
        try self.insert_strict.bindText(1, fill_id);
        try self.insert_strict.bindText(2, cum.order_id);
        try self.insert_strict.bindText(3, price.toString(&price_buf) catch return DbError.BindFailed);
        try self.insert_strict.bindText(4, new_qty.toString(&qty_buf) catch return DbError.BindFailed);
        try self.insert_strict.bindText(5, fee.toString(&fee_buf) catch return DbError.BindFailed);
        try self.insert_strict.bindText(6, cum.fee_ccy);
        try self.insert_strict.bindText(7, cum.ts);
        _ = try self.insert_strict.stepCritical();
        return .{ .qty = new_qty, .price = price, .fee = fee };
    }

    pub fn append(self: *FillsRepo, row: FillRow) DbError!void {
        self.insert.reset();
        try self.insert.bindText(1, row.fill_id);
        try self.insert.bindText(2, row.order_id);
        try self.insert.bindText(3, row.price);
        try self.insert.bindText(4, row.qty);
        try self.insert.bindText(5, row.fee);
        try self.insert.bindText(6, row.fee_ccy);
        try self.insert.bindText(7, row.ts);
        _ = try self.insert.stepCritical();
    }

    /// Newest fills as JSON array (newest first).
    pub fn listRecentJson(self: *FillsRepo, db: *Db, out: []u8, limit: i64) DbError![]const u8 {
        _ = self;
        var stmt = try db.prepare(
            \\SELECT fill_id, order_id, price, qty, fee, fee_ccy, ts
            \\FROM fills ORDER BY ts DESC LIMIT ?1
        );
        defer stmt.finalize();
        try stmt.bindInt(1, limit);
        var w: std.Io.Writer = .fixed(out);
        w.writeAll("[") catch return DbError.StepFailed;
        var i: usize = 0;
        while (try stmt.step()) : (i += 1) {
            if (i > 0) w.writeAll(",") catch return DbError.StepFailed;
            w.print(
                "{{\"fill_id\":\"{s}\",\"order_id\":\"{s}\",\"price\":\"{s}\",\"qty\":\"{s}\",\"fee\":\"{s}\",\"fee_ccy\":\"{s}\",\"ts\":\"{s}\"}}",
                .{
                    stmt.columnText(0),
                    stmt.columnText(1),
                    stmt.columnText(2),
                    stmt.columnText(3),
                    stmt.columnText(4),
                    stmt.columnText(5),
                    stmt.columnText(6),
                },
            ) catch return DbError.StepFailed;
        }
        w.writeAll("]") catch return DbError.StepFailed;
        return w.buffered();
    }

    /// Compact own executions (oldest first) for the agent self-review section:
    /// fill joined to its order for side and decision linkage. When
    /// `mark_price` > 0 each row carries `vs_now_bps`: what the fill earned
    /// versus not trading, marked at that price, before fees (positive = the
    /// trade helped; a buy below / a sell above the mark).
    pub fn listCompactForContext(
        self: *FillsRepo,
        db: *Db,
        backing: []u8,
        out_ptrs: [][]const u8,
        mark_price: f64,
    ) DbError!usize {
        _ = self;
        if (out_ptrs.len == 0) return 0;
        const limit: i64 = @intCast(out_ptrs.len);
        var stmt = try db.prepare(
            \\SELECT f.ts, COALESCE(o.side,''), f.qty, f.price, f.fee, COALESCE(o.decision_id,'')
            \\FROM fills f LEFT JOIN orders o ON o.client_order_id = f.order_id
            \\ORDER BY f.ts DESC
            \\LIMIT ?1
        );
        defer stmt.finalize();
        try stmt.bindInt(1, limit);

        var tmp_ptrs: [16][]const u8 = undefined;
        var n: usize = 0;
        var off: usize = 0;
        while (try stmt.step()) {
            if (n >= out_ptrs.len) break;
            var w: std.Io.Writer = .fixed(backing[off..]);
            const side = stmt.columnText(1);
            w.print(
                "{{\"ts\":\"{s}\",\"side\":\"{s}\",\"qty\":\"{s}\",\"price\":\"{s}\",\"fee\":\"{s}\",\"decision_id\":\"{s}\"",
                .{
                    stmt.columnText(0),
                    side,
                    stmt.columnText(2),
                    stmt.columnText(3),
                    stmt.columnText(4),
                    stmt.columnText(5),
                },
            ) catch return DbError.StepFailed;
            if (fillVsMarkBps(side, parseF64(stmt.columnText(3)), mark_price)) |bps| {
                w.print(",\"vs_now_bps\":{d:.0}", .{bps}) catch return DbError.StepFailed;
            }
            w.writeByte('}') catch return DbError.StepFailed;
            const piece = w.buffered();
            tmp_ptrs[n] = piece;
            off += piece.len;
            if (off < backing.len) {
                backing[off] = 0;
                off += 1;
            }
            n += 1;
        }
        // Oldest first for deterministic context narrative.
        var i: usize = 0;
        while (i < n) : (i += 1) {
            out_ptrs[i] = tmp_ptrs[n - 1 - i];
        }
        return n;
    }
};

pub const EquitySampleRow = struct {
    ts: []const u8,
    interval: []const u8, // "1s" | "1m"
    equity: []const u8,
    hwm: []const u8,
    drawdown: []const u8,
    cash: []const u8,
    btc_value: []const u8,
    /// Marks added by migration 0006. Empty = unknown (pre-migration rows);
    /// analytics must skip those samples instead of inventing a price.
    bid_price: []const u8 = "",
    btc_qty: []const u8 = "",
    bh_equity: []const u8 = "",
    /// External quote-equivalent flow since the previous 1m sample.
    capital_flow: []const u8 = "",
    /// Sum of quote flow × actual flow timestamp (ms), for exact Dietz weights.
    capital_flow_moment: []const u8 = "",
    strategy_cycle_id: i64 = 1,
    cycle_hwm: ?[]const u8 = null,
    cycle_drawdown: ?[]const u8 = null,
};

/// One 1m equity sample decoded for 复盘 analytics. See `listPointsAsc` for why
/// floats are acceptable in this struct and nowhere near the trading path.
pub const EquityPoint = struct {
    ts_ms: i64,
    equity: f64,
    hwm: f64,
    drawdown: f64,
    cash: f64,
    btc_value: f64,
    /// 0 when the row predates migration 0006.
    bid_price: f64,
    btc_qty: f64,
    bh_equity: f64,
    capital_flow: f64 = 0,
    capital_flow_moment: f64 = 0,
    /// True only when the migration-0006 marks are usable.
    marks_ok: bool,
};

fn parseF64(text: []const u8) f64 {
    if (text.len == 0) return 0;
    return std.fmt.parseFloat(f64, text) catch 0;
}

/// Signed bps a fill earned versus not trading, marked at `mark`. Null when
/// either price is unusable or the side is unknown.
fn fillVsMarkBps(side: []const u8, fill_price: f64, mark: f64) ?f64 {
    if (!(fill_price > 0) or !(mark > 0) or !std.math.isFinite(mark)) return null;
    const move = mark / fill_price - 1.0;
    if (std.mem.eql(u8, side, "buy")) return move * 10_000.0;
    if (std.mem.eql(u8, side, "sell")) return -move * 10_000.0;
    return null;
}

/// Hourly bid mark and book split for timing attribution.
pub const HourlyMark = struct {
    ts_ms: i64,
    price: f64,
    btc_value: f64,
    equity: f64,
};

/// How far `/api/v1/equity?since=` looks back. Older history stays on
/// `window=long` and on the statistics windows.
pub const equity_span_hours: i64 = 48;
/// Newest-first load cap. 48h of 1m samples is 2880 rows; the extra hour of
/// slack in the query plus a few duplicate minutes still fit.
pub const equity_span_max_rows: usize = 50 * 60;
/// Finest step that fits the publish buffer wins. Minutes.
pub const equity_span_steps_min = [_]i64{ 1, 5, 15, 30, 60, 240 };

const SpanPick = struct {
    first: usize = 0,
    last: usize = 0,
    count: usize = 0,
};

fn copyExact(dest: []u8, src: []const u8) ?u8 {
    if (src.len > dest.len or src.len > std.math.maxInt(u8)) return null;
    @memcpy(dest[0..src.len], src);
    return @intCast(src.len);
}

fn selectSpan(rows: []const EquityRepo.SpanSample, step_min: i64) SpanPick {
    if (rows.len == 0 or step_min < 1) return .{};
    const step_ms = step_min * std.time.ms_per_min;
    var pick = SpanPick{};
    var open: ?usize = null;
    var open_bucket: i64 = 0;
    for (rows, 0..) |row, i| {
        const bucket = @divFloor(row.ts_ms, step_ms);
        if (open == null or bucket != open_bucket) {
            if (open) |prev| {
                if (pick.count == 0) pick.first = prev;
                pick.last = prev;
                pick.count += 1;
            }
            open = i;
            open_bucket = bucket;
        } else {
            open = i;
        }
    }
    if (open) |prev| {
        if (pick.count == 0) pick.first = prev;
        pick.last = prev;
        pick.count += 1;
    }
    return pick;
}

fn writeQuotedRaw(w: *std.Io.Writer, s: []const u8) !void {
    try w.writeByte('"');
    try w.writeAll(s);
    try w.writeByte('"');
}

fn writeSpanPoint(w: *std.Io.Writer, row: EquityRepo.SpanSample) !void {
    try w.writeAll("{\"ts\":");
    try writeQuotedRaw(w, row.ts[0..row.ts_len]);
    try w.writeAll(",\"equity\":");
    try writeQuotedRaw(w, row.equity[0..row.equity_len]);
    try w.writeAll(",\"hwm\":");
    try writeQuotedRaw(w, row.hwm[0..row.hwm_len]);
    try w.writeAll(",\"drawdown\":");
    try writeQuotedRaw(w, row.drawdown[0..row.drawdown_len]);
    try w.writeAll(",\"bh_equity\":");
    if (row.bh_len == 0) try w.writeAll("null") else try writeQuotedRaw(w, row.bh_equity[0..row.bh_len]);
    try w.writeAll(",\"capital_flow\":");
    if (row.flow_len == 0) try w.writeAll("null") else try writeQuotedRaw(w, row.capital_flow[0..row.flow_len]);
    try w.writeByte('}');
}

/// `count == 0` writes null coverage edges. Returns null when `out` is too small
/// so the caller can retry at a coarser step.
fn writeSpanJson(
    out: []u8,
    step_min: i64,
    window_start: []const u8,
    rows: []const EquityRepo.SpanSample,
    first: usize,
    last: usize,
    count: usize,
) ?[]const u8 {
    var w: std.Io.Writer = .fixed(out);
    w.print("{{\"stored_step_minutes\":{d},\"window_start\":", .{step_min}) catch return null;
    writeQuotedRaw(&w, window_start) catch return null;
    w.writeAll(",\"cached_from\":") catch return null;
    if (count == 0) {
        w.writeAll("null") catch return null;
    } else {
        writeQuotedRaw(&w, rows[first].ts[0..rows[first].ts_len]) catch return null;
    }
    w.writeAll(",\"cached_to\":") catch return null;
    if (count == 0) {
        w.writeAll("null") catch return null;
    } else {
        writeQuotedRaw(&w, rows[last].ts[0..rows[last].ts_len]) catch return null;
    }
    w.writeAll(",\"points\":[") catch return null;
    if (count > 0) {
        const step_ms = step_min * std.time.ms_per_min;
        var wrote: usize = 0;
        var open: ?usize = null;
        var open_bucket: i64 = 0;
        for (rows, 0..) |row, i| {
            const bucket = @divFloor(row.ts_ms, step_ms);
            if (open == null or bucket != open_bucket) {
                if (open) |prev| {
                    if (wrote > 0) w.writeByte(',') catch return null;
                    writeSpanPoint(&w, rows[prev]) catch return null;
                    wrote += 1;
                }
                open = i;
                open_bucket = bucket;
            } else {
                open = i;
            }
        }
        if (open) |prev| {
            if (wrote > 0) w.writeByte(',') catch return null;
            writeSpanPoint(&w, rows[prev]) catch return null;
        }
    }
    w.writeAll("]}") catch return null;
    return w.buffered();
}

pub const EquityRepo = struct {
    insert: Stmt,
    pub fn init(db: *Db) DbError!EquityRepo {
        return .{ .insert = try db.prepare(
            \\INSERT OR REPLACE INTO equity_samples
            \\  (ts, interval, equity, hwm, drawdown, cash, btc_value, bid_price, btc_qty, bh_equity, capital_flow, capital_flow_moment, strategy_cycle_id, cycle_hwm, cycle_drawdown)
            \\VALUES (?1,?2,?3,?4,?5,?6,?7,?8,?9,?10,?11,?12,?13,?14,?15)
        ) };
    }

    pub fn deinit(self: *EquityRepo) void {
        self.insert.finalize();
    }

    pub fn append(self: *EquityRepo, row: EquitySampleRow) DbError!void {
        self.insert.reset();
        try self.insert.bindText(1, row.ts);
        try self.insert.bindText(2, row.interval);
        try self.insert.bindText(3, row.equity);
        try self.insert.bindText(4, row.hwm);
        try self.insert.bindText(5, row.drawdown);
        try self.insert.bindText(6, row.cash);
        try self.insert.bindText(7, row.btc_value);
        try self.insert.bindText(8, row.bid_price);
        try self.insert.bindText(9, row.btc_qty);
        try self.insert.bindText(10, row.bh_equity);
        try self.insert.bindText(11, row.capital_flow);
        try self.insert.bindText(12, row.capital_flow_moment);
        try self.insert.bindInt(13, row.strategy_cycle_id);
        try self.insert.bindText(14, row.cycle_hwm orelse row.hwm);
        try self.insert.bindText(15, row.cycle_drawdown orelse row.drawdown);
        _ = try self.insert.stepCritical();
    }

    /// Latest HWM recorded (for BOOTING restore). Zero string when empty.
    pub fn latestHwm(self: *EquityRepo, db: *Db, buf: []u8) DbError![]const u8 {
        _ = self;
        var stmt = try db.prepare("SELECT hwm FROM equity_samples ORDER BY ts DESC LIMIT 1");
        defer stmt.finalize();
        if (try stmt.step()) {
            const text = stmt.columnText(0);
            if (text.len > buf.len) return DbError.StepFailed;
            @memcpy(buf[0..text.len], text);
            return buf[0..text.len];
        }
        return DbError.NotFound;
    }

    /// Render newest equity samples as a JSON array into `out` (newest first).
    pub fn listRecentJson(self: *EquityRepo, db: *Db, out: []u8, limit: i64) DbError![]const u8 {
        _ = self;
        var stmt = try db.prepare(
            \\SELECT ts, interval, equity, hwm, drawdown, cash, btc_value, bid_price, capital_flow, strategy_cycle_id, COALESCE(cycle_hwm,hwm), COALESCE(cycle_drawdown,drawdown)
            \\FROM equity_samples ORDER BY ts DESC LIMIT ?1
        );
        defer stmt.finalize();
        try stmt.bindInt(1, limit);
        var w: std.Io.Writer = .fixed(out);
        w.writeAll("[") catch return DbError.StepFailed;
        var i: usize = 0;
        while (try stmt.step()) : (i += 1) {
            if (i > 0) w.writeAll(",") catch return DbError.StepFailed;
            w.print(
                "{{\"ts\":\"{s}\",\"interval\":\"{s}\",\"equity\":\"{s}\",\"hwm\":\"{s}\",\"drawdown\":\"{s}\",\"cash\":\"{s}\",\"btc_value\":\"{s}\",\"bid_price\":\"{s}\",\"capital_flow\":\"{s}\",\"cycle_id\":{d},\"cycle_hwm\":\"{s}\",\"cycle_drawdown\":\"{s}\"}}",
                .{
                    stmt.columnText(0),
                    stmt.columnText(1),
                    stmt.columnText(2),
                    stmt.columnText(3),
                    stmt.columnText(4),
                    stmt.columnText(5),
                    stmt.columnText(6),
                    stmt.columnText(7),
                    stmt.columnText(8),
                    stmt.columnInt(9),
                    stmt.columnText(10),
                    stmt.columnText(11),
                },
            ) catch return DbError.StepFailed;
        }
        w.writeAll("]") catch return DbError.StepFailed;
        return w.buffered();
    }

    /// Long-horizon equity curve, **oldest first**: 4h buckets for the last 14
    /// days and daily buckets back to 300 days (≈370 rows; sized for the 128KiB
    /// `EQUITY_LONG_BUFFER_BYTES` in web/cache.zig). Each row is the bucket's last
    /// 1m sample plus the bucket's equity low/high, so a day's intraday drawdown
    /// is visible without 1m rows. `bucket_ms` tells the consumer each row's width.
    pub fn listLongJson(self: *EquityRepo, db: *Db, out: []u8, now_ms: i64) DbError![]const u8 {
        _ = self;
        const fine_ms: i64 = 14 * 24 * std.time.ms_per_hour;
        const coarse_ms: i64 = 300 * 24 * std.time.ms_per_hour;
        var lo_buf: [40]u8 = undefined;
        var mid_buf: [40]u8 = undefined;
        var hi_buf: [40]u8 = undefined;
        const lo_ts = clock.formatRfc3339Ms(now_ms - coarse_ms, &lo_buf) catch return DbError.StepFailed;
        const mid_ts = clock.formatRfc3339Ms(now_ms - fine_ms, &mid_buf) catch return DbError.StepFailed;
        const hi_ts = clock.formatRfc3339Ms(now_ms + std.time.ms_per_hour, &hi_buf) catch return DbError.StepFailed;

        var w: std.Io.Writer = .fixed(out);
        w.writeAll("[") catch return DbError.StepFailed;
        var first = true;
        const tiers = [_]struct { sql: [:0]const u8, from: []const u8, to: []const u8, width_ms: i64 }{
            .{
                .sql =
                \\WITH b AS (
                \\  SELECT substr(ts, 1, 10) AS bk, MAX(ts) AS last_ts,
                \\    MIN(CAST(equity AS REAL)) AS lo, MAX(CAST(equity AS REAL)) AS hi
                \\  FROM equity_samples WHERE interval = '1m' AND ts >= ?1 AND ts < ?2 GROUP BY bk)
                \\SELECT s.ts, s.equity, b.lo, b.hi, s.hwm, s.drawdown, s.bid_price, s.bh_equity, s.capital_flow
                \\FROM b JOIN equity_samples s ON s.ts = b.last_ts AND s.interval = '1m' ORDER BY s.ts ASC
                ,
                .from = lo_ts,
                .to = mid_ts,
                .width_ms = 24 * std.time.ms_per_hour,
            },
            .{
                .sql =
                \\WITH b AS (
                \\  SELECT substr(ts, 1, 10) || 'T' || printf('%02d', CAST(substr(ts, 12, 2) AS INTEGER) / 4 * 4) AS bk,
                \\    MAX(ts) AS last_ts, MIN(CAST(equity AS REAL)) AS lo, MAX(CAST(equity AS REAL)) AS hi
                \\  FROM equity_samples WHERE interval = '1m' AND ts >= ?1 AND ts < ?2 GROUP BY bk)
                \\SELECT s.ts, s.equity, b.lo, b.hi, s.hwm, s.drawdown, s.bid_price, s.bh_equity, s.capital_flow
                \\FROM b JOIN equity_samples s ON s.ts = b.last_ts AND s.interval = '1m' ORDER BY s.ts ASC
                ,
                .from = mid_ts,
                .to = hi_ts,
                .width_ms = 4 * std.time.ms_per_hour,
            },
        };
        for (tiers) |t| {
            var stmt = try db.prepare(t.sql);
            defer stmt.finalize();
            try stmt.bindText(1, t.from);
            try stmt.bindText(2, t.to);
            while (try stmt.step()) {
                if (!first) w.writeAll(",") catch return DbError.StepFailed;
                first = false;
                w.print(
                    "{{\"ts\":\"{s}\",\"bucket_ms\":{d},\"equity\":\"{s}\",\"low\":\"{d:.6}\",\"high\":\"{d:.6}\",\"hwm\":\"{s}\",\"drawdown\":\"{s}\",\"bid_price\":\"{s}\",\"bh_equity\":\"{s}\",\"capital_flow\":\"{s}\"}}",
                    .{
                        stmt.columnText(0),
                        t.width_ms,
                        stmt.columnText(1),
                        stmt.columnFloat(2),
                        stmt.columnFloat(3),
                        stmt.columnText(4),
                        stmt.columnText(5),
                        stmt.columnText(6),
                        stmt.columnText(7),
                        stmt.columnText(8),
                    },
                ) catch return DbError.StepFailed;
            }
        }
        w.writeAll("]") catch return DbError.StepFailed;
        return w.buffered();
    }

    /// One 1m sample copied out of SQLite so a 48h span can be downsampled
    /// without holding a statement open. Decimal text longer than the field is
    /// skipped: a truncated number would look like a real equity.
    pub const SpanSample = struct {
        ts_ms: i64 = 0,
        ts: [32]u8 = undefined,
        ts_len: u8 = 0,
        equity: [48]u8 = undefined,
        equity_len: u8 = 0,
        hwm: [48]u8 = undefined,
        hwm_len: u8 = 0,
        drawdown: [48]u8 = undefined,
        drawdown_len: u8 = 0,
        bh_equity: [48]u8 = undefined,
        bh_len: u8 = 0,
        capital_flow: [48]u8 = undefined,
        flow_len: u8 = 0,
    };

    /// Last ~48h of 1m samples, oldest first, downsampled to the finest step in
    /// `equity_span_steps_min` that fits `out`. The HTTP thread never calls
    /// this: the core loop publishes the JSON. Empty buy-and-hold or flow
    /// marks are JSON null, not zero. `rows` is caller-owned scratch.
    pub fn listSpanJson(
        self: *EquityRepo,
        db: *Db,
        rows: []SpanSample,
        out: []u8,
        now_ms: i64,
    ) DbError![]const u8 {
        _ = self;
        if (rows.len == 0 or out.len < 32) return DbError.StepFailed;
        var lo_buf: [40]u8 = undefined;
        var hi_buf: [40]u8 = undefined;
        const lo_ts = clock.formatRfc3339Ms(now_ms - equity_span_hours * std.time.ms_per_hour, &lo_buf) catch return DbError.StepFailed;
        const hi_ts = clock.formatRfc3339Ms(now_ms + std.time.ms_per_hour, &hi_buf) catch return DbError.StepFailed;

        var stmt = try db.prepare(
            \\SELECT ts, equity, hwm, drawdown, bh_equity, capital_flow
            \\FROM equity_samples
            \\WHERE interval = '1m' AND ts >= ?1 AND ts < ?2
            \\ORDER BY ts DESC
            \\LIMIT ?3
        );
        defer stmt.finalize();
        try stmt.bindText(1, lo_ts);
        try stmt.bindText(2, hi_ts);
        try stmt.bindInt(3, @intCast(rows.len));
        var n: usize = 0;
        while (try stmt.step()) {
            if (n == rows.len) break;
            const ts_text = stmt.columnText(0);
            const ts_len = copyExact(&rows[n].ts, ts_text) orelse continue;
            const ts_ms = clock.parseRfc3339Ms(ts_text) catch continue;
            const equity_len = copyExact(&rows[n].equity, stmt.columnText(1)) orelse continue;
            const hwm_len = copyExact(&rows[n].hwm, stmt.columnText(2)) orelse continue;
            const dd_len = copyExact(&rows[n].drawdown, stmt.columnText(3)) orelse continue;
            const bh_len = copyExact(&rows[n].bh_equity, stmt.columnText(4)) orelse continue;
            const flow_len = copyExact(&rows[n].capital_flow, stmt.columnText(5)) orelse continue;
            rows[n].ts_ms = ts_ms;
            rows[n].ts_len = ts_len;
            rows[n].equity_len = equity_len;
            rows[n].hwm_len = hwm_len;
            rows[n].drawdown_len = dd_len;
            rows[n].bh_len = bh_len;
            rows[n].flow_len = flow_len;
            n += 1;
        }
        if (n == 0) {
            return writeSpanJson(out, 1, lo_ts, rows[0..0], 0, 0, 0) orelse return DbError.StepFailed;
        }
        var i: usize = 0;
        while (i < n / 2) : (i += 1) {
            const tmp = rows[i];
            rows[i] = rows[n - 1 - i];
            rows[n - 1 - i] = tmp;
        }
        const loaded = rows[0..n];
        for (equity_span_steps_min) |step| {
            const sel = selectSpan(loaded, step);
            if (writeSpanJson(out, step, lo_ts, loaded, sel.first, sel.last, sel.count)) |json| return json;
        }
        return DbError.StepFailed;
    }

    /// Decode 1m samples at or after `since_ts` into `out`, **oldest first**,
    /// for 复盘 analytics (AB factor). Returns the number of points written;
    /// stops early when `out` is full.
    ///
    /// Floats are deliberate here and only here: these values feed z-scores and
    /// correlations, never order sizing, admission or risk gates — those stay on
    /// `Decimal`. Rows missing migration-0006 marks are returned with
    /// `marks_ok = false` so callers skip them instead of guessing a price.
    pub fn listPointsAsc(
        self: *EquityRepo,
        db: *Db,
        out: []EquityPoint,
        since_ts: []const u8,
    ) DbError!usize {
        _ = self;
        if (out.len == 0) return 0;
        var stmt = try db.prepare(
            \\SELECT ts, equity, hwm, drawdown, cash, btc_value, bid_price, btc_qty, bh_equity, capital_flow, capital_flow_moment
            \\FROM equity_samples
            \\WHERE interval = '1m' AND ts >= ?1
            \\ORDER BY ts ASC LIMIT ?2
        );
        defer stmt.finalize();
        try stmt.bindText(1, since_ts);
        try stmt.bindInt(2, @intCast(out.len));
        var n: usize = 0;
        while (try stmt.step()) {
            const ts_ms = clock.parseRfc3339Ms(stmt.columnText(0)) catch continue;
            const bid = parseF64(stmt.columnText(6));
            const qty = parseF64(stmt.columnText(7));
            const bh = parseF64(stmt.columnText(8));
            out[n] = .{
                .ts_ms = ts_ms,
                .equity = parseF64(stmt.columnText(1)),
                .hwm = parseF64(stmt.columnText(2)),
                .drawdown = parseF64(stmt.columnText(3)),
                .cash = parseF64(stmt.columnText(4)),
                .btc_value = parseF64(stmt.columnText(5)),
                .bid_price = bid,
                .btc_qty = qty,
                .bh_equity = bh,
                .capital_flow = parseF64(stmt.columnText(9)),
                .capital_flow_moment = parseF64(stmt.columnText(10)),
                .marks_ok = bid > 0 and bh > 0,
            };
            n += 1;
            if (n == out.len) break;
        }
        return n;
    }

    /// Latest equity sample at or before `cutoff_ts` (RFC3339, lexicographically
    /// comparable), rendered as one labelled JSON mark for the self-review
    /// section: `{"ago":"24h","ts":"...","equity":"..."}`.
    pub fn equityMarkJson(
        self: *EquityRepo,
        db: *Db,
        label: []const u8,
        cutoff_ts: []const u8,
        out: []u8,
    ) DbError![]const u8 {
        _ = self;
        var stmt = try db.prepare(
            \\SELECT ts, equity FROM equity_samples
            \\WHERE ts <= ?1 ORDER BY ts DESC LIMIT 1
        );
        defer stmt.finalize();
        try stmt.bindText(1, cutoff_ts);
        if (try stmt.step()) {
            var w: std.Io.Writer = .fixed(out);
            w.print(
                "{{\"ago\":\"{s}\",\"ts\":\"{s}\",\"equity\":\"{s}\"}}",
                .{ label, stmt.columnText(0), stmt.columnText(1) },
            ) catch return DbError.StepFailed;
            return w.buffered();
        }
        return DbError.NotFound;
    }

    /// Last 1m sample of each UTC hour at or after `since_ts`, oldest first,
    /// for self-review timing attribution. Rows without a bid mark are
    /// skipped. Floats for analytics only, as in `listPointsAsc`.
    pub fn listHourlyMarksAsc(
        self: *EquityRepo,
        db: *Db,
        since_ts: []const u8,
        out: []HourlyMark,
    ) DbError!usize {
        _ = self;
        if (out.len == 0) return 0;
        // SQLite returns the bare columns from the MAX(ts) row of each group.
        var stmt = try db.prepare(
            \\SELECT MAX(ts), bid_price, btc_value, equity FROM equity_samples
            \\WHERE interval = '1m' AND ts >= ?1 AND bid_price != ''
            \\GROUP BY substr(ts, 1, 13)
            \\ORDER BY 1 ASC LIMIT ?2
        );
        defer stmt.finalize();
        try stmt.bindText(1, since_ts);
        try stmt.bindInt(2, @intCast(out.len));
        var n: usize = 0;
        while (try stmt.step()) {
            const ts_ms = clock.parseRfc3339Ms(stmt.columnText(0)) catch continue;
            out[n] = .{
                .ts_ms = ts_ms,
                .price = parseF64(stmt.columnText(1)),
                .btc_value = parseF64(stmt.columnText(2)),
                .equity = parseF64(stmt.columnText(3)),
            };
            n += 1;
            if (n == out.len) break;
        }
        return n;
    }

    /// Hourly-bucketed equity trail inside [ts_from, ts_to] (oldest first)
    /// for the review tool round: last sample of each hour.
    pub fn writeTrailCompact(
        self: *EquityRepo,
        db: *Db,
        w: *std.Io.Writer,
        ts_from: []const u8,
        ts_to: []const u8,
        limit: i64,
    ) DbError!void {
        _ = self;
        var stmt = try db.prepare(
            \\SELECT ts, equity, drawdown, capital_flow FROM equity_samples
            \\WHERE ts >= ?1 AND ts <= ?2
            \\GROUP BY substr(ts, 1, 13)
            \\HAVING ts = MAX(ts)
            \\ORDER BY ts ASC LIMIT ?3
        );
        defer stmt.finalize();
        try stmt.bindText(1, ts_from);
        try stmt.bindText(2, ts_to);
        try stmt.bindInt(3, limit);
        w.writeAll("\"rows\":[") catch return DbError.StepFailed;
        var i: usize = 0;
        while (try stmt.step()) : (i += 1) {
            const mark = w.end;
            const wrote = blk: {
                if (i > 0) w.writeByte(',') catch break :blk false;
                w.print(
                    "{{\"ts\":\"{s}\",\"equity\":\"{s}\",\"dd\":\"{s}\",\"capital_flow\":\"{s}\"}}",
                    .{ stmt.columnText(0), stmt.columnText(1), stmt.columnText(2), stmt.columnText(3) },
                ) catch break :blk false;
                break :blk true;
            };
            if (!wrote) {
                w.end = mark;
                break;
            }
        }
        w.writeAll("]") catch return DbError.StepFailed;
    }
};

pub const AgentRunRow = struct {
    run_id: []const u8,
    snapshot_version: i64,
    model: []const u8,
    prompt_hash: []const u8,
    input_digest: []const u8 = "",
    output_digest: []const u8 = "",
    status: []const u8,
    started_ts: []const u8,
    finished_ts: []const u8 = "",
};

pub const AgentRunsRepo = struct {
    insert: Stmt,
    finish: Stmt,

    pub fn init(db: *Db) DbError!AgentRunsRepo {
        return .{
            .insert = try db.prepare(
                \\INSERT INTO agent_runs (run_id, snapshot_version, model, prompt_hash,
                \\  input_digest, output_digest, status, started_ts, finished_ts)
                \\VALUES (?1,?2,?3,?4,?5,?6,?7,?8,?9)
            ),
            .finish = try db.prepare(
                \\UPDATE agent_runs SET status = ?2, output_digest = ?3, finished_ts = ?4,
                \\  input_digest = CASE WHEN length(?5) > 0 THEN ?5 ELSE input_digest END
                \\WHERE run_id = ?1
            ),
        };
    }

    pub fn deinit(self: *AgentRunsRepo) void {
        self.insert.finalize();
        self.finish.finalize();
    }

    pub fn start(self: *AgentRunsRepo, row: AgentRunRow) DbError!void {
        self.insert.reset();
        try self.insert.bindText(1, row.run_id);
        try self.insert.bindInt(2, row.snapshot_version);
        try self.insert.bindText(3, row.model);
        try self.insert.bindText(4, row.prompt_hash);
        try self.insert.bindText(5, row.input_digest);
        try self.insert.bindText(6, row.output_digest);
        try self.insert.bindText(7, row.status);
        try self.insert.bindText(8, row.started_ts);
        try self.insert.bindText(9, row.finished_ts);
        _ = try self.insert.stepCritical();
    }

    pub fn complete(
        self: *AgentRunsRepo,
        run_id: []const u8,
        status: []const u8,
        output_digest: []const u8,
        finished_ts: []const u8,
    ) DbError!void {
        try self.completeWithInput(run_id, status, output_digest, "", finished_ts);
    }

    pub fn completeWithInput(
        self: *AgentRunsRepo,
        run_id: []const u8,
        status: []const u8,
        output_digest: []const u8,
        input_digest: []const u8,
        finished_ts: []const u8,
    ) DbError!void {
        self.finish.reset();
        try self.finish.bindText(1, run_id);
        try self.finish.bindText(2, status);
        try self.finish.bindText(3, output_digest);
        try self.finish.bindText(4, finished_ts);
        try self.finish.bindText(5, input_digest);
        _ = try self.finish.stepCritical();
    }

    /// Newest agent runs as JSON array (newest first).
    pub fn listRecentJson(self: *AgentRunsRepo, db: *Db, out: []u8, limit: i64) DbError![]const u8 {
        _ = self;
        var stmt = try db.prepare(
            \\SELECT run_id, snapshot_version, model, status, started_ts, finished_ts,
            \\  input_digest, output_digest, prompt_hash
            \\FROM agent_runs ORDER BY started_ts DESC LIMIT ?1
        );
        defer stmt.finalize();
        try stmt.bindInt(1, limit);
        var w: std.Io.Writer = .fixed(out);
        w.writeAll("[") catch return DbError.StepFailed;
        var i: usize = 0;
        while (try stmt.step()) : (i += 1) {
            if (i > 0) w.writeAll(",") catch return DbError.StepFailed;
            w.print(
                "{{\"run_id\":\"{s}\",\"snapshot_version\":{d},\"model\":\"{s}\",\"status\":\"{s}\",\"started_ts\":\"{s}\",\"finished_ts\":\"{s}\",\"input_digest\":\"{s}\",\"output_digest\":\"{s}\",\"prompt_hash\":\"{s}\"}}",
                .{
                    stmt.columnText(0),
                    stmt.columnInt(1),
                    stmt.columnText(2),
                    stmt.columnText(3),
                    stmt.columnText(4),
                    stmt.columnText(5),
                    stmt.columnText(6),
                    stmt.columnText(7),
                    stmt.columnText(8),
                },
            ) catch return DbError.StepFailed;
        }
        w.writeAll("]") catch return DbError.StepFailed;
        return w.buffered();
    }

    /// Newest non-`ok` agent runs (any age), newest first, each with an
    /// `error_class` joined at query time from the failure event that shares its
    /// run id (no schema change). Runs whose event was pruned or never written
    /// fall back to a status-derived class. Rows are dropped, never truncated
    /// mid-object, when `out` fills up.
    pub fn listProblemsJson(self: *AgentRunsRepo, db: *Db, out: []u8, limit: i64) DbError![]const u8 {
        _ = self;
        var stmt = try db.prepare(
            \\WITH f AS (
            \\  SELECT json_extract(payload_json, '$.run_id') AS rid,
            \\    COALESCE(json_extract(payload_json, '$.error'), json_extract(payload_json, '$.reason'), '') AS cls
            \\  FROM events
            \\  WHERE type IN ('AGENT_LLM_FAILED', 'AGENT_INVALID_OUTPUT', 'AGENT_INVALID_PROPOSAL')
            \\)
            \\SELECT r.run_id, r.status, r.model, r.started_ts, r.finished_ts, COALESCE(MAX(f.cls), '')
            \\FROM agent_runs r LEFT JOIN f ON f.rid = r.run_id
            \\WHERE r.status <> 'ok'
            \\GROUP BY r.run_id
            \\ORDER BY r.started_ts DESC LIMIT ?1
        );
        defer stmt.finalize();
        try stmt.bindInt(1, limit);
        var w: std.Io.Writer = .fixed(out);
        w.writeAll("[") catch return DbError.StepFailed;
        var row_buf: [512]u8 = undefined;
        var i: usize = 0;
        while (try stmt.step()) {
            const status = stmt.columnText(1);
            var cls = stmt.columnText(5);
            if (cls.len == 0) cls = problemClassFallback(status);
            var rw: std.Io.Writer = .fixed(&row_buf);
            rw.print("{{\"run_id\":\"", .{}) catch continue;
            writeJsonEscaped(&rw, stmt.columnText(0)) catch continue;
            rw.writeAll("\",\"status\":\"") catch continue;
            writeJsonEscaped(&rw, status) catch continue;
            rw.writeAll("\",\"error_class\":\"") catch continue;
            writeJsonEscaped(&rw, cls) catch continue;
            rw.writeAll("\",\"model\":\"") catch continue;
            writeJsonEscaped(&rw, stmt.columnText(2)) catch continue;
            rw.print("\",\"started_ts\":\"{s}\",\"finished_ts\":\"{s}\"}}", .{ stmt.columnText(3), stmt.columnText(4) }) catch continue;
            const row = rw.buffered();
            if (w.end + row.len + 2 > out.len) break;
            if (i > 0) w.writeAll(",") catch return DbError.StepFailed;
            w.writeAll(row) catch return DbError.StepFailed;
            i += 1;
        }
        w.writeAll("]") catch return DbError.StepFailed;
        return w.buffered();
    }
};

fn problemClassFallback(status: []const u8) []const u8 {
    if (std.mem.eql(u8, status, "stale_proposal")) return "stale_proposal";
    if (std.mem.eql(u8, status, "running")) return "unfinished";
    return "unclassified";
}

pub const ToolCallRow = struct {
    run_id: []const u8,
    tool: []const u8,
    source: []const u8 = "",
    as_of: []const u8 = "",
    latency_ms: i64 = 0,
    cost: []const u8 = "0",
    result_digest: []const u8 = "",
    ts: []const u8,
};

pub const ToolCallsRepo = struct {
    insert: Stmt,

    pub fn init(db: *Db) DbError!ToolCallsRepo {
        return .{ .insert = try db.prepare(
            \\INSERT INTO tool_calls (run_id, tool, source, as_of, latency_ms, cost, result_digest, ts)
            \\VALUES (?1,?2,?3,?4,?5,?6,?7,?8)
        ) };
    }

    pub fn deinit(self: *ToolCallsRepo) void {
        self.insert.finalize();
    }

    pub fn append(self: *ToolCallsRepo, row: ToolCallRow) DbError!void {
        self.insert.reset();
        try self.insert.bindText(1, row.run_id);
        try self.insert.bindText(2, row.tool);
        try self.insert.bindText(3, row.source);
        try self.insert.bindText(4, row.as_of);
        try self.insert.bindInt(5, row.latency_ms);
        try self.insert.bindText(6, row.cost);
        try self.insert.bindText(7, row.result_digest);
        try self.insert.bindText(8, row.ts);
        _ = try self.insert.stepCritical();
    }
};

/// Independent redacted failure history, without prompt/completion content.
pub const LlmErrorRow = struct {
    ts_ms: i64,
    run_id: []const u8,
    cause: @import("../observability/llm_errors.zig").Cause,
    http_status: ?u16 = null,
    model: []const u8,
    attempt: u32 = 1,
    // Only local error tags, never provider bodies or credentials.
    detail: []const u8,
};

pub const LlmErrorsRepo = struct {
    db: *Db,
    pub fn append(self: LlmErrorsRepo, row: LlmErrorRow) DbError!void {
        var stmt = try self.db.prepare("INSERT INTO llm_errors(ts_ms,run_id,cause,http_status,model,attempt,detail) VALUES(?1,?2,?3,?4,?5,?6,?7)");
        defer stmt.finalize();
        var run_buf: [320]u8 = undefined;
        var model_buf: [320]u8 = undefined;
        var detail_buf: [320]u8 = undefined;
        const redact = @import("../observability/redaction.zig").redact;
        try stmt.bindInt(1, row.ts_ms);
        try stmt.bindText(2, redact(row.run_id[0..@min(row.run_id.len, 256)], &run_buf));
        try stmt.bindText(3, @tagName(row.cause));
        // Unbound parameter is SQL NULL; absence must not look like HTTP 0.
        if (row.http_status) |code| try stmt.bindInt(4, code);
        try stmt.bindText(5, redact(row.model[0..@min(row.model.len, 256)], &model_buf));
        try stmt.bindInt(6, row.attempt);
        try stmt.bindText(7, redact(row.detail[0..@min(row.detail.len, 256)], &detail_buf));
        _ = try stmt.step();
    }

    pub fn listRecentJson(self: LlmErrorsRepo, out: []u8, limit: i64) DbError![]const u8 {
        var stmt = try self.db.prepare("SELECT id,ts_ms,run_id,cause,http_status,model,attempt,detail FROM llm_errors ORDER BY ts_ms DESC,id DESC LIMIT ?1");
        defer stmt.finalize();
        try stmt.bindInt(1, @min(@max(limit, 1), 200));
        var w: std.Io.Writer = .fixed(out);
        w.writeByte('[') catch return error.StepFailed;
        var first = true;
        while (try stmt.step()) {
            if (!first) w.writeByte(',') catch return error.StepFailed;
            first = false;
            w.print("{{\"id\":{d},\"ts_ms\":{d},\"run_id\":\"", .{ stmt.columnInt(0), stmt.columnInt(1) }) catch return error.StepFailed;
            writeJsonEscaped(&w, stmt.columnText(2)) catch return error.StepFailed;
            w.writeAll("\",\"cause\":\"") catch return error.StepFailed;
            writeJsonEscaped(&w, stmt.columnText(3)) catch return error.StepFailed;
            w.writeAll("\",\"http_status\":") catch return error.StepFailed;
            if (c.sqlite3_column_type(stmt.handle, 4) == c.SQLITE_NULL) {
                w.writeAll("null") catch return error.StepFailed;
            } else w.print("{d}", .{stmt.columnInt(4)}) catch return error.StepFailed;
            w.writeAll(",\"model\":\"") catch return error.StepFailed;
            writeJsonEscaped(&w, stmt.columnText(5)) catch return error.StepFailed;
            w.print("\",\"attempt\":{d},\"detail\":\"", .{stmt.columnInt(6)}) catch return error.StepFailed;
            writeJsonEscaped(&w, stmt.columnText(7)) catch return error.StepFailed;
            w.writeAll("\"}") catch return error.StepFailed;
        }
        w.writeByte(']') catch return error.StepFailed;
        return w.buffered();
    }

    pub fn prune(self: LlmErrorsRepo, now_ms: i64, retain_days: u32) DbError!void {
        if (retain_days == 0) return;
        var stmt = try self.db.prepare("DELETE FROM llm_errors WHERE ts_ms < ?1");
        defer stmt.finalize();
        try stmt.bindInt(1, now_ms - @as(i64, retain_days) * std.time.ms_per_day);
        _ = try stmt.step();
    }
};

/// One provider invocation, persisted without prompt/completion content so
/// statistics can remain useful and safe to expose through the Dashboard.
pub const LlmUsageRow = struct {
    ts: []const u8,
    call_kind: []const u8,
    run_id: []const u8 = "",
    decision_id: []const u8 = "",
    model: []const u8,
    outcome: []const u8,
    error_class: []const u8 = "",
    latency_ms: i64 = 0,
    usage_reported: bool = false,
    prompt_tokens: u64 = 0,
    cached_prompt_tokens: u64 = 0,
    completion_tokens: u64 = 0,
    total_tokens: u64 = 0,
    price_profile: []const u8 = "",
    input_cost_nano_usd: u64 = 0,
    output_cost_nano_usd: u64 = 0,
    cost_known: bool = false,
};

pub const LlmUsageRepo = struct {
    insert: Stmt,
    db: *Db,
    error_persist_enabled: bool = false,

    pub fn init(db: *Db) DbError!LlmUsageRepo {
        return .{ .db = db, .insert = try db.prepare(
            \\INSERT INTO llm_usage (
            \\  ts, call_kind, run_id, decision_id, model, outcome, error_class,
            \\  latency_ms, usage_reported, prompt_tokens, cached_prompt_tokens,
            \\  completion_tokens, total_tokens, price_profile,
            \\  input_cost_nano_usd, output_cost_nano_usd, cost_known
            \\) VALUES (
            \\  ?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12, ?13,
            \\  ?14, ?15, ?16, ?17
            \\)
        ) };
    }

    pub fn deinit(self: *LlmUsageRepo) void {
        self.insert.finalize();
    }

    pub fn append(self: *LlmUsageRepo, row: LlmUsageRow) DbError!void {
        self.insert.reset();
        try self.insert.bindText(1, row.ts);
        try self.insert.bindText(2, row.call_kind);
        try self.insert.bindText(3, row.run_id);
        try self.insert.bindText(4, row.decision_id);
        try self.insert.bindText(5, row.model);
        try self.insert.bindText(6, row.outcome);
        try self.insert.bindText(7, row.error_class);
        try self.insert.bindInt(8, @max(@as(i64, 0), row.latency_ms));
        try self.insert.bindInt(9, if (row.usage_reported) 1 else 0);
        try self.insert.bindInt(10, boundedU64(row.prompt_tokens));
        try self.insert.bindInt(11, boundedU64(row.cached_prompt_tokens));
        try self.insert.bindInt(12, boundedU64(row.completion_tokens));
        try self.insert.bindInt(13, boundedU64(row.total_tokens));
        try self.insert.bindText(14, row.price_profile);
        try self.insert.bindInt(15, boundedU64(row.input_cost_nano_usd));
        try self.insert.bindInt(16, boundedU64(row.output_cost_nano_usd));
        try self.insert.bindInt(17, if (row.cost_known) 1 else 0);
        _ = try self.insert.stepCritical();
    }

    /// Pre-render a bounded read-only analytics payload. It intentionally
    /// includes coverage fields so unknown model prices or omitted provider
    /// usage cannot masquerade as zero spending.
    pub fn writeStatisticsJson(
        self: *LlmUsageRepo,
        db: *Db,
        out: []u8,
        now_ms: i64,
    ) StatsWriteError![]const u8 {
        _ = self;
        var since_24h_buf: [40]u8 = undefined;
        var since_7d_buf: [40]u8 = undefined;
        var since_30d_buf: [40]u8 = undefined;
        const since_24h = clock.formatRfc3339Ms(now_ms - 24 * std.time.ms_per_hour, &since_24h_buf) catch return error.StepFailed;
        const since_7d = clock.formatRfc3339Ms(now_ms - 7 * 24 * std.time.ms_per_hour, &since_7d_buf) catch return error.StepFailed;
        const since_30d = clock.formatRfc3339Ms(now_ms - 30 * 24 * std.time.ms_per_hour, &since_30d_buf) catch return error.StepFailed;

        const last_24h = try llmUsageTotalsSince(db, since_24h);
        const last_7d = try llmUsageTotalsSince(db, since_7d);
        const last_30d = try llmUsageTotalsSince(db, since_30d);
        const all_time = try llmUsageTotalsAll(db);
        var ledger_from_buf: [40]u8 = undefined;
        const ledger_from = try llmUsageFirstTs(db, &ledger_from_buf);

        var w: std.Io.Writer = .fixed(out);
        w.print(
            "{{\"as_of_ms\":{d},\"timezone\":\"UTC\",\"currency\":\"USD\",\"cost_unit\":\"nano_usd\",\"price_basis\":\"market_estimate\",\"last_24h\":",
            .{now_ms},
        ) catch return error.StepFailed;
        try writeLlmUsageTotals(&w, last_24h);
        w.writeAll(",\"last_7d\":") catch return error.StepFailed;
        try writeLlmUsageTotals(&w, last_7d);
        w.writeAll(",\"last_30d\":") catch return error.StepFailed;
        try writeLlmUsageTotals(&w, last_30d);
        w.writeAll(",\"all_time\":") catch return error.StepFailed;
        try writeLlmUsageTotals(&w, all_time);
        w.writeAll(",\"ledger_from\":") catch return error.StepFailed;
        try writeOptText(&w, ledger_from);
        w.writeAll(",\"daily_utc\":") catch return error.StepFailed;
        try writeLlmUsageDaily(db, &w, since_30d);
        w.writeAll(",\"by_kind_30d\":") catch return error.StepFailed;
        try writeLlmUsageByKind(db, &w, since_30d);
        w.writeAll(",\"by_model_30d\":") catch return error.StepFailed;
        try writeLlmUsageByModel(db, &w, since_30d);
        w.writeAll(",\"recent\":") catch return error.StepFailed;
        try writeRecentLlmUsage(db, &w, 32);
        w.writeAll(",\"portfolio\":{\"last_24h\":") catch return error.StepFailed;
        try writePortfolioWindow(db, &w, since_24h);
        w.writeAll(",\"last_7d\":") catch return error.StepFailed;
        try writePortfolioWindow(db, &w, since_7d);
        w.writeAll(",\"last_30d\":") catch return error.StepFailed;
        try writePortfolioWindow(db, &w, since_30d);
        w.writeAll(",\"daily_utc\":") catch return error.StepFailed;
        try writePortfolioDaily(db, &w, since_30d);
        w.writeAll("},\"trading\":{\"last_24h\":") catch return error.StepFailed;
        try writeTradingWindow(db, &w, since_24h);
        w.writeAll(",\"last_7d\":") catch return error.StepFailed;
        try writeTradingWindow(db, &w, since_7d);
        w.writeAll(",\"last_30d\":") catch return error.StepFailed;
        try writeTradingWindow(db, &w, since_30d);
        w.writeAll(",\"daily_utc\":") catch return error.StepFailed;
        try writeTradingDaily(db, &w, since_30d);
        w.writeAll(",\"by_status_30d\":") catch return error.StepFailed;
        try writeOrderStatusCounts(db, &w, since_30d);
        w.writeAll(",\"by_side_30d\":") catch return error.StepFailed;
        try writeFillSideCounts(db, &w, since_30d);
        w.writeAll("}}") catch return error.StepFailed;
        return w.buffered();
    }
};

fn boundedU64(v: u64) i64 {
    return @intCast(@min(v, @as(u64, std.math.maxInt(i64))));
}

const LlmUsageTotals = struct {
    calls: i64 = 0,
    ok_calls: i64 = 0,
    error_calls: i64 = 0,
    usage_reported_calls: i64 = 0,
    priced_calls: i64 = 0,
    prompt_tokens: i64 = 0,
    cached_prompt_tokens: i64 = 0,
    completion_tokens: i64 = 0,
    total_tokens: i64 = 0,
    input_cost_nano_usd: i64 = 0,
    output_cost_nano_usd: i64 = 0,
    avg_latency_ms: i64 = 0,
    max_latency_ms: i64 = 0,
};

fn llmUsageTotalsSince(db: *Db, since: []const u8) DbError!LlmUsageTotals {
    var stmt = try db.prepare(
        \\SELECT
        \\  COUNT(*),
        \\  COALESCE(SUM(CASE WHEN outcome = 'ok' THEN 1 ELSE 0 END), 0),
        \\  COALESCE(SUM(CASE WHEN outcome = 'error' THEN 1 ELSE 0 END), 0),
        \\  COALESCE(SUM(usage_reported), 0),
        \\  COALESCE(SUM(cost_known), 0),
        \\  COALESCE(SUM(prompt_tokens), 0),
        \\  COALESCE(SUM(cached_prompt_tokens), 0),
        \\  COALESCE(SUM(completion_tokens), 0),
        \\  COALESCE(SUM(total_tokens), 0),
        \\  COALESCE(SUM(input_cost_nano_usd), 0),
        \\  COALESCE(SUM(output_cost_nano_usd), 0),
        \\  COALESCE(AVG(latency_ms), 0),
        \\  COALESCE(MAX(latency_ms), 0)
        \\FROM llm_usage WHERE ts >= ?1
    );
    defer stmt.finalize();
    try stmt.bindText(1, since);
    if (!try stmt.step()) return .{};
    return totalsFromStmt(&stmt, 0);
}

fn llmUsageTotalsAll(db: *Db) DbError!LlmUsageTotals {
    var stmt = try db.prepare(
        \\SELECT
        \\  COUNT(*),
        \\  COALESCE(SUM(CASE WHEN outcome = 'ok' THEN 1 ELSE 0 END), 0),
        \\  COALESCE(SUM(CASE WHEN outcome = 'error' THEN 1 ELSE 0 END), 0),
        \\  COALESCE(SUM(usage_reported), 0),
        \\  COALESCE(SUM(cost_known), 0),
        \\  COALESCE(SUM(prompt_tokens), 0),
        \\  COALESCE(SUM(cached_prompt_tokens), 0),
        \\  COALESCE(SUM(completion_tokens), 0),
        \\  COALESCE(SUM(total_tokens), 0),
        \\  COALESCE(SUM(input_cost_nano_usd), 0),
        \\  COALESCE(SUM(output_cost_nano_usd), 0),
        \\  COALESCE(AVG(latency_ms), 0),
        \\  COALESCE(MAX(latency_ms), 0)
        \\FROM llm_usage
    );
    defer stmt.finalize();
    if (!try stmt.step()) return .{};
    return totalsFromStmt(&stmt, 0);
}

fn llmUsageFirstTs(db: *Db, buf: *[40]u8) DbError![]const u8 {
    var stmt = try db.prepare("SELECT MIN(ts) FROM llm_usage WHERE ts != ''");
    defer stmt.finalize();
    if (!try stmt.step()) return "";
    const text = stmt.columnText(0);
    if (text.len == 0 or text.len > buf.len) return "";
    @memcpy(buf[0..text.len], text);
    return buf[0..text.len];
}

fn totalsFromStmt(stmt: *Stmt, base: c_int) LlmUsageTotals {
    return .{
        .calls = stmt.columnInt(base + 0),
        .ok_calls = stmt.columnInt(base + 1),
        .error_calls = stmt.columnInt(base + 2),
        .usage_reported_calls = stmt.columnInt(base + 3),
        .priced_calls = stmt.columnInt(base + 4),
        .prompt_tokens = stmt.columnInt(base + 5),
        .cached_prompt_tokens = stmt.columnInt(base + 6),
        .completion_tokens = stmt.columnInt(base + 7),
        .total_tokens = stmt.columnInt(base + 8),
        .input_cost_nano_usd = stmt.columnInt(base + 9),
        .output_cost_nano_usd = stmt.columnInt(base + 10),
        .avg_latency_ms = stmt.columnInt(base + 11),
        .max_latency_ms = stmt.columnInt(base + 12),
    };
}

fn writeLlmUsageTotals(w: *std.Io.Writer, totals: LlmUsageTotals) DbError!void {
    w.print(
        "{{\"calls\":{d},\"ok_calls\":{d},\"error_calls\":{d},\"usage_reported_calls\":{d},\"priced_calls\":{d},\"prompt_tokens\":{d},\"cached_prompt_tokens\":{d},\"completion_tokens\":{d},\"total_tokens\":{d},\"input_cost_nano_usd\":{d},\"output_cost_nano_usd\":{d},\"avg_latency_ms\":{d},\"max_latency_ms\":{d}}}",
        .{
            totals.calls,
            totals.ok_calls,
            totals.error_calls,
            totals.usage_reported_calls,
            totals.priced_calls,
            totals.prompt_tokens,
            totals.cached_prompt_tokens,
            totals.completion_tokens,
            totals.total_tokens,
            totals.input_cost_nano_usd,
            totals.output_cost_nano_usd,
            totals.avg_latency_ms,
            totals.max_latency_ms,
        },
    ) catch return error.StepFailed;
}

fn writeLlmUsageDaily(db: *Db, w: *std.Io.Writer, since: []const u8) StatsWriteError!void {
    var stmt = try db.prepare(
        \\SELECT substr(ts, 1, 10),
        \\  COUNT(*),
        \\  COALESCE(SUM(CASE WHEN outcome = 'ok' THEN 1 ELSE 0 END), 0),
        \\  COALESCE(SUM(CASE WHEN outcome = 'error' THEN 1 ELSE 0 END), 0),
        \\  COALESCE(SUM(usage_reported), 0),
        \\  COALESCE(SUM(cost_known), 0),
        \\  COALESCE(SUM(prompt_tokens), 0),
        \\  COALESCE(SUM(cached_prompt_tokens), 0),
        \\  COALESCE(SUM(completion_tokens), 0),
        \\  COALESCE(SUM(total_tokens), 0),
        \\  COALESCE(SUM(input_cost_nano_usd), 0),
        \\  COALESCE(SUM(output_cost_nano_usd), 0),
        \\  COALESCE(AVG(latency_ms), 0),
        \\  COALESCE(MAX(latency_ms), 0)
        \\FROM llm_usage WHERE ts >= ?1
        \\GROUP BY substr(ts, 1, 10) ORDER BY 1 ASC
    );
    defer stmt.finalize();
    try stmt.bindText(1, since);
    try w.writeByte('[');
    var first = true;
    while (try stmt.step()) {
        if (!first) try w.writeByte(',');
        first = false;
        try w.writeAll("{\"day\":\"");
        try writeJsonEscaped(w, stmt.columnText(0));
        try w.writeAll("\",\"totals\":");
        try writeLlmUsageTotals(w, totalsFromStmt(&stmt, 1));
        try w.writeByte('}');
    }
    try w.writeByte(']');
}

fn writeLlmUsageByKind(db: *Db, w: *std.Io.Writer, since: []const u8) StatsWriteError!void {
    var stmt = try db.prepare(
        \\SELECT call_kind,
        \\  COUNT(*),
        \\  COALESCE(SUM(CASE WHEN outcome = 'ok' THEN 1 ELSE 0 END), 0),
        \\  COALESCE(SUM(CASE WHEN outcome = 'error' THEN 1 ELSE 0 END), 0),
        \\  COALESCE(SUM(usage_reported), 0),
        \\  COALESCE(SUM(cost_known), 0),
        \\  COALESCE(SUM(prompt_tokens), 0),
        \\  COALESCE(SUM(cached_prompt_tokens), 0),
        \\  COALESCE(SUM(completion_tokens), 0),
        \\  COALESCE(SUM(total_tokens), 0),
        \\  COALESCE(SUM(input_cost_nano_usd), 0),
        \\  COALESCE(SUM(output_cost_nano_usd), 0),
        \\  COALESCE(AVG(latency_ms), 0),
        \\  COALESCE(MAX(latency_ms), 0)
        \\FROM llm_usage WHERE ts >= ?1
        \\GROUP BY call_kind ORDER BY SUM(input_cost_nano_usd + output_cost_nano_usd) DESC, call_kind ASC
    );
    defer stmt.finalize();
    try stmt.bindText(1, since);
    try w.writeByte('[');
    var first = true;
    while (try stmt.step()) {
        if (!first) try w.writeByte(',');
        first = false;
        try w.writeAll("{\"kind\":\"");
        try writeJsonEscaped(w, stmt.columnText(0));
        try w.writeAll("\",\"totals\":");
        try writeLlmUsageTotals(w, totalsFromStmt(&stmt, 1));
        try w.writeByte('}');
    }
    try w.writeByte(']');
}

fn writeLlmUsageByModel(db: *Db, w: *std.Io.Writer, since: []const u8) StatsWriteError!void {
    var stmt = try db.prepare(
        \\SELECT model,
        \\  COUNT(*),
        \\  COALESCE(SUM(CASE WHEN outcome = 'ok' THEN 1 ELSE 0 END), 0),
        \\  COALESCE(SUM(CASE WHEN outcome = 'error' THEN 1 ELSE 0 END), 0),
        \\  COALESCE(SUM(usage_reported), 0),
        \\  COALESCE(SUM(cost_known), 0),
        \\  COALESCE(SUM(prompt_tokens), 0),
        \\  COALESCE(SUM(cached_prompt_tokens), 0),
        \\  COALESCE(SUM(completion_tokens), 0),
        \\  COALESCE(SUM(total_tokens), 0),
        \\  COALESCE(SUM(input_cost_nano_usd), 0),
        \\  COALESCE(SUM(output_cost_nano_usd), 0),
        \\  COALESCE(AVG(latency_ms), 0),
        \\  COALESCE(MAX(latency_ms), 0)
        \\FROM llm_usage WHERE ts >= ?1
        \\GROUP BY model ORDER BY SUM(input_cost_nano_usd + output_cost_nano_usd) DESC, model ASC
    );
    defer stmt.finalize();
    try stmt.bindText(1, since);
    try w.writeByte('[');
    var first = true;
    while (try stmt.step()) {
        if (!first) try w.writeByte(',');
        first = false;
        try w.writeAll("{\"model\":\"");
        try writeJsonEscaped(w, stmt.columnText(0));
        try w.writeAll("\",\"totals\":");
        try writeLlmUsageTotals(w, totalsFromStmt(&stmt, 1));
        try w.writeByte('}');
    }
    try w.writeByte(']');
}

fn writeRecentLlmUsage(db: *Db, w: *std.Io.Writer, limit: i64) StatsWriteError!void {
    var stmt = try db.prepare(
        \\SELECT ts, call_kind, model, outcome, error_class, latency_ms,
        \\  usage_reported, prompt_tokens, cached_prompt_tokens, completion_tokens,
        \\  total_tokens, price_profile, input_cost_nano_usd, output_cost_nano_usd,
        \\  cost_known
        \\FROM llm_usage ORDER BY id DESC LIMIT ?1
    );
    defer stmt.finalize();
    try stmt.bindInt(1, limit);
    try w.writeByte('[');
    var first = true;
    while (try stmt.step()) {
        if (!first) try w.writeByte(',');
        first = false;
        try w.writeAll("{\"ts\":\"");
        try writeJsonEscaped(w, stmt.columnText(0));
        try w.writeAll("\",\"kind\":\"");
        try writeJsonEscaped(w, stmt.columnText(1));
        try w.writeAll("\",\"model\":\"");
        try writeJsonEscaped(w, stmt.columnText(2));
        try w.writeAll("\",\"outcome\":\"");
        try writeJsonEscaped(w, stmt.columnText(3));
        try w.writeAll("\",\"error_class\":\"");
        try writeJsonEscaped(w, stmt.columnText(4));
        try w.print(
            "\",\"latency_ms\":{d},\"usage_reported\":{},\"prompt_tokens\":{d},\"cached_prompt_tokens\":{d},\"completion_tokens\":{d},\"total_tokens\":{d},\"price_profile\":\"",
            .{
                stmt.columnInt(5),
                stmt.columnInt(6) != 0,
                stmt.columnInt(7),
                stmt.columnInt(8),
                stmt.columnInt(9),
                stmt.columnInt(10),
            },
        );
        try writeJsonEscaped(w, stmt.columnText(11));
        try w.print(
            "\",\"input_cost_nano_usd\":{d},\"output_cost_nano_usd\":{d},\"cost_known\":{}}}",
            .{ stmt.columnInt(12), stmt.columnInt(13), stmt.columnInt(14) != 0 },
        );
    }
    try w.writeByte(']');
}

fn parseDec(text: []const u8) ?dec.Decimal {
    if (text.len == 0) return null;
    return dec.Decimal.parse(text) catch null;
}

fn addDec(a: dec.Decimal, b: dec.Decimal) dec.Decimal {
    return a.add(b) catch a;
}

fn writeQuotedDec(w: *std.Io.Writer, value: dec.Decimal) error{WriteFailed}!void {
    try w.writeByte('"');
    value.format(w) catch return error.WriteFailed;
    try w.writeByte('"');
}

fn writeOptQuotedDec(w: *std.Io.Writer, value: ?dec.Decimal) error{WriteFailed}!void {
    if (value) |v| {
        try writeQuotedDec(w, v);
    } else {
        try w.writeAll("null");
    }
}

fn writeOptText(w: *std.Io.Writer, value: []const u8) error{WriteFailed}!void {
    if (value.len == 0) {
        try w.writeAll("null");
        return;
    }
    try w.writeByte('"');
    try writeJsonEscaped(w, value);
    try w.writeByte('"');
}

const PortfolioEdge = struct {
    ts: []const u8 = "",
    equity: ?dec.Decimal = null,
    cash: ?dec.Decimal = null,
    btc_value: ?dec.Decimal = null,
    btc_qty: ?dec.Decimal = null,
    hwm: ?dec.Decimal = null,
    bh_equity: ?dec.Decimal = null,
};

fn copyPortfolioTs(dest: *[40]u8, src: []const u8) []const u8 {
    const n = @min(src.len, dest.len);
    @memcpy(dest[0..n], src[0..n]);
    return dest[0..n];
}

fn readPortfolioEdge(db: *Db, since: []const u8, comptime newest: bool, ts_buf: *[40]u8) DbError!PortfolioEdge {
    const sql: [:0]const u8 = if (newest)
        \\SELECT ts, equity, cash, btc_value, btc_qty, hwm, bh_equity
        \\FROM equity_samples
        \\WHERE interval = '1m' AND ts >= ?1
        \\ORDER BY ts DESC LIMIT 1
    else
        \\SELECT ts, equity, cash, btc_value, btc_qty, hwm, bh_equity
        \\FROM equity_samples
        \\WHERE interval = '1m' AND ts >= ?1
        \\ORDER BY ts ASC LIMIT 1
    ;
    var stmt = try db.prepare(sql);
    defer stmt.finalize();
    try stmt.bindText(1, since);
    if (!try stmt.step()) return .{};
    return .{
        .ts = copyPortfolioTs(ts_buf, stmt.columnText(0)),
        .equity = parseDec(stmt.columnText(1)),
        .cash = parseDec(stmt.columnText(2)),
        .btc_value = parseDec(stmt.columnText(3)),
        .btc_qty = parseDec(stmt.columnText(4)),
        .hwm = parseDec(stmt.columnText(5)),
        .bh_equity = parseDec(stmt.columnText(6)),
    };
}

fn countEquitySamples(db: *Db, since: []const u8) DbError!struct { total: i64, marked: i64 } {
    var stmt = try db.prepare(
        \\SELECT COUNT(*),
        \\  COALESCE(SUM(CASE WHEN bid_price != '' AND bh_equity != '' THEN 1 ELSE 0 END), 0)
        \\FROM equity_samples
        \\WHERE interval = '1m' AND ts >= ?1
    );
    defer stmt.finalize();
    try stmt.bindText(1, since);
    if (!try stmt.step()) return .{ .total = 0, .marked = 0 };
    return .{ .total = stmt.columnInt(0), .marked = stmt.columnInt(1) };
}

fn maxDrawdownSince(db: *Db, since: []const u8) DbError!?dec.Decimal {
    var stmt = try db.prepare(
        \\SELECT drawdown FROM equity_samples
        \\WHERE interval = '1m' AND ts >= ?1 AND drawdown != ''
        \\ORDER BY CAST(drawdown AS REAL) DESC LIMIT 1
    );
    defer stmt.finalize();
    try stmt.bindText(1, since);
    if (!try stmt.step()) return null;
    return parseDec(stmt.columnText(0));
}

fn writePortfolioWindow(db: *Db, w: *std.Io.Writer, since: []const u8) StatsWriteError!void {
    var start_ts_buf: [40]u8 = undefined;
    var end_ts_buf: [40]u8 = undefined;
    const counts = try countEquitySamples(db, since);
    const start = try readPortfolioEdge(db, since, false, &start_ts_buf);
    const end = try readPortfolioEdge(db, since, true, &end_ts_buf);
    const max_dd = try maxDrawdownSince(db, since);
    const flow_window = if (start.equity != null and end.equity != null)
        try summarizeCapitalFlows(db, start.ts, end.ts, start.equity.?, end.equity.?)
    else
        CapitalFlowWindow{};
    const window_return = if (start.equity != null and end.equity != null)
        flow_window.adjusted_return
    else
        null;
    const btc_weight = if (end.equity) |eq|
        if (eq.gt(dec.Decimal.zero) and end.btc_value != null)
            end.btc_value.?.div(eq, .down) catch null
        else
            null
    else
        null;
    const bh_return = if (start.bh_equity != null and end.bh_equity != null)
        (try summarizeCapitalFlows(db, start.ts, end.ts, start.bh_equity.?, end.bh_equity.?)).adjusted_return
    else
        null;
    const alpha_return = if (window_return != null and bh_return != null)
        window_return.?.sub(bh_return.?) catch null
    else
        null;

    try w.writeAll("{\"sample_count\":");
    try w.print("{d}", .{counts.total});
    try w.writeAll(",\"marked_sample_count\":");
    try w.print("{d}", .{counts.marked});
    try w.writeAll(",\"start_ts\":");
    try writeOptText(w, start.ts);
    try w.writeAll(",\"end_ts\":");
    try writeOptText(w, end.ts);
    try w.writeAll(",\"equity_start\":");
    try writeOptQuotedDec(w, start.equity);
    try w.writeAll(",\"equity_end\":");
    try writeOptQuotedDec(w, end.equity);
    try w.writeAll(",\"cash_end\":");
    try writeOptQuotedDec(w, end.cash);
    try w.writeAll(",\"btc_value_end\":");
    try writeOptQuotedDec(w, end.btc_value);
    try w.writeAll(",\"btc_qty_end\":");
    try writeOptQuotedDec(w, end.btc_qty);
    try w.writeAll(",\"hwm_end\":");
    try writeOptQuotedDec(w, end.hwm);
    try w.writeAll(",\"btc_weight_end\":");
    try writeOptQuotedDec(w, btc_weight);
    try w.writeAll(",\"window_return\":");
    try writeOptQuotedDec(w, window_return);
    try w.print(",\"capital_flow_count\":{d},\"net_capital_flow\":\"{f}\",\"return_method\":\"modified_dietz\"", .{
        flow_window.count,
        flow_window.net_flow,
    });
    try w.writeAll(",\"max_drawdown\":");
    try writeOptQuotedDec(w, max_dd);
    try w.writeAll(",\"bh_equity_start\":");
    try writeOptQuotedDec(w, start.bh_equity);
    try w.writeAll(",\"bh_equity_end\":");
    try writeOptQuotedDec(w, end.bh_equity);
    try w.writeAll(",\"bh_return\":");
    try writeOptQuotedDec(w, bh_return);
    try w.writeAll(",\"alpha_return\":");
    try writeOptQuotedDec(w, alpha_return);
    try w.writeByte('}');
}

fn writePortfolioDaily(db: *Db, w: *std.Io.Writer, since: []const u8) StatsWriteError!void {
    var stmt = try db.prepare(
        \\SELECT d.day, e.ts, e.equity, e.cash, e.btc_value, e.drawdown, e.bh_equity, e.strategy_cycle_id
        \\FROM (
        \\  SELECT substr(ts, 1, 10) AS day, MAX(ts) AS ts
        \\  FROM equity_samples
        \\  WHERE interval = '1m' AND ts >= ?1
        \\  GROUP BY 1
        \\) d
        \\JOIN equity_samples e ON e.interval = '1m' AND e.ts = d.ts
        \\ORDER BY d.day ASC
    );
    defer stmt.finalize();
    try stmt.bindText(1, since);
    try w.writeByte('[');
    var first = true;
    var prev_equity: ?dec.Decimal = null;
    var prev_ts_buf: [40]u8 = undefined;
    var prev_ts_len: usize = 0;
    while (try stmt.step()) {
        if (!first) try w.writeByte(',');
        first = false;
        const equity = parseDec(stmt.columnText(2));
        const flow_window = if (prev_equity != null and equity != null and prev_ts_len > 0)
            try summarizeCapitalFlows(db, prev_ts_buf[0..prev_ts_len], stmt.columnText(1), prev_equity.?, equity.?)
        else
            CapitalFlowWindow{};
        const day_return = if (prev_equity != null and equity != null)
            flow_window.adjusted_return
        else
            null;
        prev_equity = equity;
        const current_ts = stmt.columnText(1);
        prev_ts_len = @min(current_ts.len, prev_ts_buf.len);
        @memcpy(prev_ts_buf[0..prev_ts_len], current_ts[0..prev_ts_len]);
        try w.writeAll("{\"day\":\"");
        try writeJsonEscaped(w, stmt.columnText(0));
        try w.writeAll("\",\"equity\":");
        try writeOptQuotedDec(w, equity);
        try w.writeAll(",\"cash\":");
        try writeOptQuotedDec(w, parseDec(stmt.columnText(3)));
        try w.writeAll(",\"btc_value\":");
        try writeOptQuotedDec(w, parseDec(stmt.columnText(4)));
        try w.writeAll(",\"drawdown\":");
        try writeOptQuotedDec(w, parseDec(stmt.columnText(5)));
        try w.writeAll(",\"bh_equity\":");
        try writeOptQuotedDec(w, parseDec(stmt.columnText(6)));
        try w.print(",\"cycle_id\":{d}", .{stmt.columnInt(7)});
        try w.writeAll(",\"day_return\":");
        try writeOptQuotedDec(w, day_return);
        try w.print(",\"capital_flow_count\":{d},\"net_capital_flow\":\"{f}\"", .{
            flow_window.count,
            flow_window.net_flow,
        });
        try w.writeByte('}');
    }
    try w.writeByte(']');
}

const OrderCounts = struct {
    orders: i64 = 0,
    filled: i64 = 0,
    canceled: i64 = 0,
    rejected: i64 = 0,
    open: i64 = 0,
};

fn readOrderCounts(db: *Db, since: []const u8) DbError!OrderCounts {
    var stmt = try db.prepare(
        \\SELECT
        \\  COUNT(*),
        \\  COALESCE(SUM(CASE WHEN status = 'FILLED' THEN 1 ELSE 0 END), 0),
        \\  COALESCE(SUM(CASE WHEN status = 'CANCELED' THEN 1 ELSE 0 END), 0),
        \\  COALESCE(SUM(CASE WHEN status = 'REJECTED' THEN 1 ELSE 0 END), 0),
        \\  COALESCE(SUM(CASE WHEN status IN ('PLANNED','SUBMITTED','ACKNOWLEDGED','PARTIAL') THEN 1 ELSE 0 END), 0)
        \\FROM orders WHERE created_ts >= ?1
    );
    defer stmt.finalize();
    try stmt.bindText(1, since);
    if (!try stmt.step()) return .{};
    return .{
        .orders = stmt.columnInt(0),
        .filled = stmt.columnInt(1),
        .canceled = stmt.columnInt(2),
        .rejected = stmt.columnInt(3),
        .open = stmt.columnInt(4),
    };
}

const FillTotals = struct {
    fills: i64 = 0,
    buy_fills: i64 = 0,
    sell_fills: i64 = 0,
    unlinked_fills: i64 = 0,
    buy_qty: dec.Decimal = dec.Decimal.zero,
    sell_qty: dec.Decimal = dec.Decimal.zero,
    buy_notional: dec.Decimal = dec.Decimal.zero,
    sell_notional: dec.Decimal = dec.Decimal.zero,
    fee_usdt: dec.Decimal = dec.Decimal.zero,
    fee_other_fills: i64 = 0,
    truncated: bool = false,
};

fn accumulateFill(totals: *FillTotals, side: []const u8, qty_text: []const u8, price_text: []const u8, fee_text: []const u8, fee_ccy: []const u8) void {
    totals.fills += 1;
    const qty = parseDec(qty_text) orelse dec.Decimal.zero;
    const price = parseDec(price_text) orelse dec.Decimal.zero;
    const notional = qty.mul(price, .down) catch dec.Decimal.zero;
    if (std.mem.eql(u8, side, "buy")) {
        totals.buy_fills += 1;
        totals.buy_qty = addDec(totals.buy_qty, qty);
        totals.buy_notional = addDec(totals.buy_notional, notional);
    } else if (std.mem.eql(u8, side, "sell")) {
        totals.sell_fills += 1;
        totals.sell_qty = addDec(totals.sell_qty, qty);
        totals.sell_notional = addDec(totals.sell_notional, notional);
    } else {
        totals.unlinked_fills += 1;
    }
    if (fee_ccy.len == 0 or std.mem.eql(u8, fee_ccy, "USDT")) {
        if (parseDec(fee_text)) |fee| totals.fee_usdt = addDec(totals.fee_usdt, fee);
    } else if (parseDec(fee_text) != null) {
        totals.fee_other_fills += 1;
    }
}

fn readFillTotals(db: *Db, since: []const u8) DbError!FillTotals {
    var stmt = try db.prepare(
        \\SELECT COALESCE(o.side, ''), f.qty, f.price, f.fee, f.fee_ccy
        \\FROM fills f LEFT JOIN orders o ON o.client_order_id = f.order_id
        \\WHERE f.ts >= ?1
        \\ORDER BY f.ts ASC
        \\LIMIT 20001
    );
    defer stmt.finalize();
    try stmt.bindText(1, since);
    var totals = FillTotals{};
    var n: i64 = 0;
    while (try stmt.step()) {
        n += 1;
        if (n > 20000) {
            totals.truncated = true;
            break;
        }
        accumulateFill(
            &totals,
            stmt.columnText(0),
            stmt.columnText(1),
            stmt.columnText(2),
            stmt.columnText(3),
            stmt.columnText(4),
        );
    }
    return totals;
}

fn writeTradingWindow(db: *Db, w: *std.Io.Writer, since: []const u8) StatsWriteError!void {
    const orders = try readOrderCounts(db, since);
    const fills = try readFillTotals(db, since);
    const net_btc = fills.buy_qty.sub(fills.sell_qty) catch fills.buy_qty;
    const turnover = addDec(fills.buy_notional, fills.sell_notional);
    try w.writeAll("{\"orders\":");
    try w.print("{d}", .{orders.orders});
    try w.writeAll(",\"filled_orders\":");
    try w.print("{d}", .{orders.filled});
    try w.writeAll(",\"canceled_orders\":");
    try w.print("{d}", .{orders.canceled});
    try w.writeAll(",\"rejected_orders\":");
    try w.print("{d}", .{orders.rejected});
    try w.writeAll(",\"open_orders\":");
    try w.print("{d}", .{orders.open});
    try w.writeAll(",\"fills\":");
    try w.print("{d}", .{fills.fills});
    try w.writeAll(",\"buy_fills\":");
    try w.print("{d}", .{fills.buy_fills});
    try w.writeAll(",\"sell_fills\":");
    try w.print("{d}", .{fills.sell_fills});
    try w.writeAll(",\"unlinked_fills\":");
    try w.print("{d}", .{fills.unlinked_fills});
    try w.writeAll(",\"buy_qty\":");
    try writeQuotedDec(w, fills.buy_qty);
    try w.writeAll(",\"sell_qty\":");
    try writeQuotedDec(w, fills.sell_qty);
    try w.writeAll(",\"net_btc\":");
    try writeQuotedDec(w, net_btc);
    try w.writeAll(",\"buy_notional\":");
    try writeQuotedDec(w, fills.buy_notional);
    try w.writeAll(",\"sell_notional\":");
    try writeQuotedDec(w, fills.sell_notional);
    try w.writeAll(",\"turnover\":");
    try writeQuotedDec(w, turnover);
    try w.writeAll(",\"fee_usdt\":");
    try writeQuotedDec(w, fills.fee_usdt);
    try w.writeAll(",\"fee_other_fills\":");
    try w.print("{d}", .{fills.fee_other_fills});
    try w.writeAll(",\"truncated\":");
    try w.writeAll(if (fills.truncated) "true" else "false");
    try w.writeByte('}');
}

fn writeTradingDaily(db: *Db, w: *std.Io.Writer, since: []const u8) StatsWriteError!void {
    var stmt = try db.prepare(
        \\SELECT substr(f.ts, 1, 10), COALESCE(o.side, ''), f.qty, f.price, f.fee, f.fee_ccy
        \\FROM fills f LEFT JOIN orders o ON o.client_order_id = f.order_id
        \\WHERE f.ts >= ?1
        \\ORDER BY f.ts ASC
        \\LIMIT 20001
    );
    defer stmt.finalize();
    try stmt.bindText(1, since);

    const Daily = struct {
        day: [10]u8 = undefined,
        day_len: usize = 0,
        fills: i64 = 0,
        buy_fills: i64 = 0,
        sell_fills: i64 = 0,
        buy_notional: dec.Decimal = dec.Decimal.zero,
        sell_notional: dec.Decimal = dec.Decimal.zero,
        fee_usdt: dec.Decimal = dec.Decimal.zero,
    };
    var days: [32]Daily = undefined;
    var n_days: usize = 0;
    var n: i64 = 0;
    while (try stmt.step()) {
        n += 1;
        if (n > 20000) break;
        const day = stmt.columnText(0);
        var slot: ?*Daily = null;
        if (n_days > 0) {
            const last = &days[n_days - 1];
            if (std.mem.eql(u8, last.day[0..last.day_len], day)) slot = last;
        }
        if (slot == null and n_days < days.len) {
            days[n_days] = .{};
            const copied = @min(day.len, days[n_days].day.len);
            @memcpy(days[n_days].day[0..copied], day[0..copied]);
            days[n_days].day_len = copied;
            slot = &days[n_days];
            n_days += 1;
        }
        const row = slot orelse continue;
        var tmp = FillTotals{};
        accumulateFill(&tmp, stmt.columnText(1), stmt.columnText(2), stmt.columnText(3), stmt.columnText(4), stmt.columnText(5));
        row.fills += tmp.fills;
        row.buy_fills += tmp.buy_fills;
        row.sell_fills += tmp.sell_fills;
        row.buy_notional = addDec(row.buy_notional, tmp.buy_notional);
        row.sell_notional = addDec(row.sell_notional, tmp.sell_notional);
        row.fee_usdt = addDec(row.fee_usdt, tmp.fee_usdt);
    }

    try w.writeByte('[');
    var i: usize = 0;
    while (i < n_days) : (i += 1) {
        if (i > 0) try w.writeByte(',');
        const row = days[i];
        try w.writeAll("{\"day\":\"");
        try writeJsonEscaped(w, row.day[0..row.day_len]);
        try w.writeAll("\",\"fills\":");
        try w.print("{d}", .{row.fills});
        try w.writeAll(",\"buy_fills\":");
        try w.print("{d}", .{row.buy_fills});
        try w.writeAll(",\"sell_fills\":");
        try w.print("{d}", .{row.sell_fills});
        try w.writeAll(",\"buy_notional\":");
        try writeQuotedDec(w, row.buy_notional);
        try w.writeAll(",\"sell_notional\":");
        try writeQuotedDec(w, row.sell_notional);
        try w.writeAll(",\"turnover\":");
        try writeQuotedDec(w, addDec(row.buy_notional, row.sell_notional));
        try w.writeAll(",\"fee_usdt\":");
        try writeQuotedDec(w, row.fee_usdt);
        try w.writeByte('}');
    }
    try w.writeByte(']');
}

fn writeOrderStatusCounts(db: *Db, w: *std.Io.Writer, since: []const u8) StatsWriteError!void {
    var stmt = try db.prepare(
        \\SELECT status, COUNT(*)
        \\FROM orders WHERE created_ts >= ?1
        \\GROUP BY status ORDER BY COUNT(*) DESC, status ASC
    );
    defer stmt.finalize();
    try stmt.bindText(1, since);
    try w.writeByte('[');
    var first = true;
    while (try stmt.step()) {
        if (!first) try w.writeByte(',');
        first = false;
        try w.writeAll("{\"status\":\"");
        try writeJsonEscaped(w, stmt.columnText(0));
        try w.writeAll("\",\"orders\":");
        try w.print("{d}", .{stmt.columnInt(1)});
        try w.writeByte('}');
    }
    try w.writeByte(']');
}

fn writeFillSideCounts(db: *Db, w: *std.Io.Writer, since: []const u8) StatsWriteError!void {
    const totals = try readFillTotals(db, since);
    try w.writeByte('[');
    var first = true;
    if (totals.buy_fills > 0) {
        try w.writeAll("{\"side\":\"buy\",\"fills\":");
        try w.print("{d}", .{totals.buy_fills});
        try w.writeAll(",\"qty\":");
        try writeQuotedDec(w, totals.buy_qty);
        try w.writeAll(",\"notional\":");
        try writeQuotedDec(w, totals.buy_notional);
        try w.writeByte('}');
        first = false;
    }
    if (totals.sell_fills > 0) {
        if (!first) try w.writeByte(',');
        try w.writeAll("{\"side\":\"sell\",\"fills\":");
        try w.print("{d}", .{totals.sell_fills});
        try w.writeAll(",\"qty\":");
        try writeQuotedDec(w, totals.sell_qty);
        try w.writeAll(",\"notional\":");
        try writeQuotedDec(w, totals.sell_notional);
        try w.writeByte('}');
    }
    try w.writeByte(']');
}

pub const MemoryRow = struct {
    memory_id: []const u8,
    version: i64,
    kind: []const u8,
    status: []const u8 = "active",
    confidence: f64 = 0,
    evidence_count: i64 = 0,
    content_json: []const u8,
    created_ts: []const u8,
};

pub const MemoriesRepo = struct {
    insert: Stmt,
    insert_next: Stmt,

    pub fn init(db: *Db) DbError!MemoriesRepo {
        var insert = try db.prepare(
            \\INSERT INTO memories (memory_id, version, kind, status, confidence,
            \\  evidence_count, content_json, created_ts)
            \\VALUES (?1,?2,?3,?4,?5,?6,?7,?8)
        );
        errdefer insert.finalize();
        return .{ .insert = insert, .insert_next = try db.prepare(
            \\INSERT INTO memories (memory_id, version, kind, status, confidence,
            \\  evidence_count, content_json, created_ts)
            \\VALUES (?1,(SELECT COALESCE(MAX(version),0)+1 FROM memories WHERE memory_id=?1),?2,?3,?4,?5,?6,?7)
            \\RETURNING version
        ) };
    }

    pub fn deinit(self: *MemoriesRepo) void {
        self.insert.finalize();
        self.insert_next.finalize();
    }

    /// The bounded index may evict an ID and later recreate it. Allocate its
    /// version from durable history, never reset it to 1 or overwrite a row.
    /// Caller must synchronize the returned version back to the live index.
    pub fn appendNext(self: *MemoriesRepo, row: MemoryRow) DbError!i64 {
        self.insert_next.reset();
        defer self.insert_next.reset();
        try self.insert_next.bindText(1, row.memory_id);
        try self.insert_next.bindText(2, row.kind);
        try self.insert_next.bindText(3, row.status);
        try self.insert_next.bindFloat(4, row.confidence);
        try self.insert_next.bindInt(5, row.evidence_count);
        try self.insert_next.bindText(6, row.content_json);
        try self.insert_next.bindText(7, row.created_ts);
        if (!try self.insert_next.stepCritical()) return DbError.StepFailed;
        const version = self.insert_next.columnInt(0);
        _ = try self.insert_next.stepCritical();
        return version;
    }

    pub fn append(self: *MemoriesRepo, row: MemoryRow) DbError!void {
        self.insert.reset();
        try self.insert.bindText(1, row.memory_id);
        try self.insert.bindInt(2, row.version);
        try self.insert.bindText(3, row.kind);
        try self.insert.bindText(4, row.status);
        try self.insert.bindFloat(5, row.confidence);
        try self.insert.bindInt(6, row.evidence_count);
        try self.insert.bindText(7, row.content_json);
        try self.insert.bindText(8, row.created_ts);
        _ = try self.insert.stepCritical();
    }

    /// Latest version per memory_id as a JSON array (newest first).
    pub fn listLatestJson(self: *MemoriesRepo, db: *Db, out: []u8, limit: i64) DbError![]const u8 {
        _ = self;
        var stmt = try db.prepare(
            \\SELECT memory_id, version, kind, status, confidence, evidence_count,
            \\  content_json, created_ts
            \\FROM memories m
            \\WHERE version = (
            \\  SELECT MAX(version) FROM memories m2 WHERE m2.memory_id = m.memory_id
            \\)
            \\ORDER BY created_ts DESC
            \\LIMIT ?1
        );
        defer stmt.finalize();
        try stmt.bindInt(1, limit);
        if (out.len < 2) return DbError.StepFailed;
        var w: std.Io.Writer = .fixed(out[0 .. out.len - 1]); // reserve "]"
        w.writeAll("[") catch return DbError.StepFailed;
        var i: usize = 0;
        while (try stmt.step()) : (i += 1) {
            const mark = w.end;
            const wrote = blk: {
                if (i > 0) w.writeAll(",") catch break :blk false;
                // confidence is REAL in SQLite; print as decimal string without scientific notation.
                const conf = stmt.columnFloat(4);
                w.print(
                    "{{\"memory_id\":\"{s}\",\"version\":{d},\"kind\":\"{s}\",\"status\":\"{s}\",\"confidence\":\"{d:.6}\",\"evidence_count\":{d},\"content\":{s},\"created_ts\":\"{s}\"}}",
                    .{
                        stmt.columnText(0),
                        stmt.columnInt(1),
                        stmt.columnText(2),
                        stmt.columnText(3),
                        conf,
                        stmt.columnInt(5),
                        stmt.columnText(6),
                        stmt.columnText(7),
                    },
                ) catch break :blk false;
                break :blk true;
            };
            // Keep as many newest rows as fit; drop the overflowing row and
            // older ones instead of blanking the whole memories API.
            if (!wrote) {
                w.end = mark;
                break;
            }
        }
        out[w.end] = ']';
        return out[0 .. w.end + 1];
    }

    /// Callback for each latest-version row (boot rebuild of in-memory store).
    /// Terminal rows (invalidated/merged) are skipped — retrieval never
    /// surfaces them and they would only consume index slots; full history
    /// stays in the table. Newest first so the freshest memories survive if
    /// the row count ever exceeds the in-process index capacity.
    pub fn forEachLatest(
        self: *MemoriesRepo,
        db: *Db,
        ctx: *anyopaque,
        cb: *const fn (ctx: *anyopaque, row: MemoryRow) void,
    ) DbError!void {
        _ = self;
        var stmt = try db.prepare(
            \\SELECT memory_id, version, kind, status, confidence, evidence_count,
            \\  content_json, created_ts
            \\FROM memories m
            \\WHERE version = (
            \\  SELECT MAX(version) FROM memories m2 WHERE m2.memory_id = m.memory_id
            \\)
            \\  AND status NOT IN ('invalidated','merged')
            \\ORDER BY created_ts DESC
        );
        defer stmt.finalize();
        while (try stmt.step()) {
            cb(ctx, .{
                .memory_id = stmt.columnText(0),
                .version = stmt.columnInt(1),
                .kind = stmt.columnText(2),
                .status = stmt.columnText(3),
                .confidence = stmt.columnFloat(4),
                .evidence_count = stmt.columnInt(5),
                .content_json = stmt.columnText(6),
                .created_ts = stmt.columnText(7),
            });
        }
    }
};

pub const ReviewChatRow = struct {
    decision_id: []const u8,
    anchor_ts: []const u8 = "",
    role: []const u8, // 'user' | 'assistant' | 'summary'
    content: []const u8,
    model: []const u8 = "",
    created_ts: []const u8,
};

/// 复盘对话 transcripts. Analysis-only side channel: rows never feed the
/// trading loop; an explicit summarize step may distill them into a memory.
pub const ReviewChatsRepo = struct {
    insert: Stmt,

    pub fn init(db: *Db) DbError!ReviewChatsRepo {
        return .{ .insert = try db.prepare(
            \\INSERT INTO review_chats (decision_id, anchor_ts, role, content, model, created_ts)
            \\VALUES (?1,?2,?3,?4,?5,?6)
        ) };
    }

    pub fn deinit(self: *ReviewChatsRepo) void {
        self.insert.finalize();
    }

    pub fn append(self: *ReviewChatsRepo, row: ReviewChatRow) DbError!void {
        self.insert.reset();
        try self.insert.bindText(1, row.decision_id);
        try self.insert.bindText(2, row.anchor_ts);
        try self.insert.bindText(3, row.role);
        try self.insert.bindText(4, row.content);
        try self.insert.bindText(5, row.model);
        try self.insert.bindText(6, row.created_ts);
        _ = try self.insert.stepCritical();
    }

    pub fn countForDecision(self: *ReviewChatsRepo, db: *Db, decision_id: []const u8) DbError!i64 {
        _ = self;
        var stmt = try db.prepare("SELECT COUNT(*) FROM review_chats WHERE decision_id = ?1");
        defer stmt.finalize();
        try stmt.bindText(1, decision_id);
        if (!try stmt.step()) return 0;
        return stmt.columnInt(0);
    }

    /// Newest turns as a JSON array (newest first; client re-sorts by id).
    /// Content is raw text → JSON-escaped here. Rows that overflow `out`
    /// are dropped (with all older rows) instead of failing the listing.
    pub fn listRecentJson(self: *ReviewChatsRepo, db: *Db, out: []u8, limit: i64) DbError![]const u8 {
        _ = self;
        var stmt = try db.prepare(
            \\SELECT id, decision_id, anchor_ts, role, content, model, created_ts
            \\FROM review_chats ORDER BY id DESC LIMIT ?1
        );
        defer stmt.finalize();
        try stmt.bindInt(1, limit);
        if (out.len < 2) return DbError.StepFailed;
        var w: std.Io.Writer = .fixed(out[0 .. out.len - 1]); // reserve "]"
        w.writeAll("[") catch return DbError.StepFailed;
        var i: usize = 0;
        while (try stmt.step()) : (i += 1) {
            const mark = w.end;
            const wrote = blk: {
                if (i > 0) w.writeAll(",") catch break :blk false;
                w.print(
                    "{{\"id\":{d},\"decision_id\":\"{s}\",\"anchor_ts\":\"{s}\",\"role\":\"{s}\",\"content\":\"",
                    .{ stmt.columnInt(0), stmt.columnText(1), stmt.columnText(2), stmt.columnText(3) },
                ) catch break :blk false;
                writeJsonEscaped(&w, stmt.columnText(4)) catch break :blk false;
                w.print(
                    "\",\"model\":\"{s}\",\"created_ts\":\"{s}\"}}",
                    .{ stmt.columnText(5), stmt.columnText(6) },
                ) catch break :blk false;
                break :blk true;
            };
            if (!wrote) {
                w.end = mark;
                break;
            }
        }
        out[w.end] = ']';
        return out[0 .. w.end + 1];
    }

    /// Plain-text transcript tail (oldest→newest of the last `max_turns`),
    /// "role: content" lines. Feeds the review LLM prompt.
    pub fn transcriptTail(
        self: *ReviewChatsRepo,
        db: *Db,
        out: []u8,
        decision_id: []const u8,
        max_turns: i64,
    ) DbError![]const u8 {
        _ = self;
        var stmt = try db.prepare(
            \\SELECT role, content FROM (
            \\  SELECT id, role, content FROM review_chats
            \\  WHERE decision_id = ?1 AND role != 'summary'
            \\  ORDER BY id DESC LIMIT ?2
            \\) ORDER BY id ASC
        );
        defer stmt.finalize();
        try stmt.bindText(1, decision_id);
        try stmt.bindInt(2, max_turns);
        var w: std.Io.Writer = .fixed(out);
        while (try stmt.step()) {
            const mark = w.end;
            const wrote = blk: {
                w.print("{s}: {s}\n", .{ stmt.columnText(0), stmt.columnText(1) }) catch break :blk false;
                break :blk true;
            };
            if (!wrote) {
                w.end = mark;
                break;
            }
        }
        return w.buffered();
    }
};

pub const AuditReportRow = struct {
    audit_id: []const u8,
    ts: []const u8,
    status: []const u8, // 'ok' | 'warn' | 'alert'
    findings: i64,
    report_json: []const u8,
};

/// Scheduled audit reports (定时审计): full findings JSON kept for replay.
pub const AuditReportsRepo = struct {
    insert: Stmt,

    pub fn init(db: *Db) DbError!AuditReportsRepo {
        return .{ .insert = try db.prepare(
            \\INSERT INTO audit_reports (audit_id, ts, status, findings, report_json)
            \\VALUES (?1,?2,?3,?4,?5)
        ) };
    }

    pub fn deinit(self: *AuditReportsRepo) void {
        self.insert.finalize();
    }

    pub fn append(self: *AuditReportsRepo, row: AuditReportRow) DbError!void {
        self.insert.reset();
        try self.insert.bindText(1, row.audit_id);
        try self.insert.bindText(2, row.ts);
        try self.insert.bindText(3, row.status);
        try self.insert.bindInt(4, row.findings);
        try self.insert.bindText(5, row.report_json);
        _ = try self.insert.stepCritical();
    }

    /// ms timestamp of the newest report (parsed from RFC3339 ts), or null.
    pub fn latestTs(self: *AuditReportsRepo, db: *Db, out: []u8) DbError!?[]const u8 {
        _ = self;
        var stmt = try db.prepare("SELECT ts FROM audit_reports ORDER BY id DESC LIMIT 1");
        defer stmt.finalize();
        if (!try stmt.step()) return null;
        const t = stmt.columnText(0);
        const n = @min(t.len, out.len);
        @memcpy(out[0..n], t[0..n]);
        return out[0..n];
    }

    /// Newest reports as a JSON array (newest first); report_json embedded raw.
    /// Overflowing rows are dropped (with older ones) instead of failing.
    pub fn listRecentJson(self: *AuditReportsRepo, db: *Db, out: []u8, limit: i64) DbError![]const u8 {
        _ = self;
        var stmt = try db.prepare(
            \\SELECT audit_id, ts, status, findings, report_json
            \\FROM audit_reports ORDER BY id DESC LIMIT ?1
        );
        defer stmt.finalize();
        try stmt.bindInt(1, limit);
        if (out.len < 2) return DbError.StepFailed;
        var w: std.Io.Writer = .fixed(out[0 .. out.len - 1]);
        w.writeAll("[") catch return DbError.StepFailed;
        var i: usize = 0;
        while (try stmt.step()) : (i += 1) {
            const mark = w.end;
            const wrote = blk: {
                if (i > 0) w.writeAll(",") catch break :blk false;
                w.print("{s}", .{stmt.columnText(4)}) catch break :blk false;
                break :blk true;
            };
            if (!wrote) {
                w.end = mark;
                break;
            }
        }
        out[w.end] = ']';
        return out[0 .. w.end + 1];
    }
};

pub const PeriodicReviewRow = struct {
    review_id: []const u8,
    cycle: []const u8,
    ts: []const u8,
    window_from: []const u8 = "",
    window_to: []const u8 = "",
    status: []const u8 = "degraded",
    trigger: []const u8 = "schedule",
    summary: []const u8 = "",
    memory_id: []const u8 = "",
    ops_applied: i64 = 0,
    model: []const u8 = "",
    report_json: []const u8,
};

/// Periodic review reports (定期复盘): one row per closed 8h / weekly window.
/// Analysis-only projection — the trading loop never reads it back.
pub const PeriodicReviewsRepo = struct {
    insert: Stmt,

    pub fn init(db: *Db) DbError!PeriodicReviewsRepo {
        return .{ .insert = try db.prepare(
            \\INSERT INTO periodic_reviews
            \\  (review_id, cycle, ts, window_from, window_to, status, trigger,
            \\   summary, memory_id, ops_applied, model, report_json)
            \\VALUES (?1,?2,?3,?4,?5,?6,?7,?8,?9,?10,?11,?12)
        ) };
    }

    pub fn deinit(self: *PeriodicReviewsRepo) void {
        self.insert.finalize();
    }

    pub fn append(self: *PeriodicReviewsRepo, row: PeriodicReviewRow) DbError!void {
        self.insert.reset();
        try self.insert.bindText(1, row.review_id);
        try self.insert.bindText(2, row.cycle);
        try self.insert.bindText(3, row.ts);
        try self.insert.bindText(4, row.window_from);
        try self.insert.bindText(5, row.window_to);
        try self.insert.bindText(6, row.status);
        try self.insert.bindText(7, row.trigger);
        try self.insert.bindText(8, row.summary);
        try self.insert.bindText(9, row.memory_id);
        try self.insert.bindInt(10, row.ops_applied);
        try self.insert.bindText(11, row.model);
        try self.insert.bindText(12, row.report_json);
        _ = try self.insert.stepCritical();
    }

    /// RFC3339 ts of the newest report for `cycle`, copied into `out`.
    /// Null when the cycle has never run (fresh DB / first deploy).
    pub fn latestTsForCycle(self: *PeriodicReviewsRepo, db: *Db, out: []u8, cycle: []const u8) DbError!?[]const u8 {
        _ = self;
        var stmt = try db.prepare(
            "SELECT ts FROM periodic_reviews WHERE cycle = ?1 ORDER BY id DESC LIMIT 1",
        );
        defer stmt.finalize();
        try stmt.bindText(1, cycle);
        if (!try stmt.step()) return null;
        const t = stmt.columnText(0);
        if (t.len > out.len) return null;
        @memcpy(out[0..t.len], t);
        return out[0..t.len];
    }

    /// Reports inside a window for one cycle (used to feed the weekly review
    /// with the short reviews it contains).
    pub fn countInWindow(
        self: *PeriodicReviewsRepo,
        db: *Db,
        cycle: []const u8,
        ts_from: []const u8,
        ts_to: []const u8,
    ) DbError!i64 {
        _ = self;
        var stmt = try db.prepare(
            \\SELECT COUNT(*) FROM periodic_reviews
            \\WHERE cycle = ?1 AND ts >= ?2 AND ts <= ?3
        );
        defer stmt.finalize();
        try stmt.bindText(1, cycle);
        try stmt.bindText(2, ts_from);
        try stmt.bindText(3, ts_to);
        if (!try stmt.step()) return 0;
        return stmt.columnInt(0);
    }

    /// Plain-text digest of recent summaries (oldest→newest) as
    /// "ts [cycle] summary" lines. Feeds the long-cycle prompt.
    pub fn summaryTail(
        self: *PeriodicReviewsRepo,
        db: *Db,
        out: []u8,
        cycle: []const u8,
        ts_from: []const u8,
        limit: i64,
    ) DbError![]const u8 {
        _ = self;
        var stmt = try db.prepare(
            \\SELECT ts, cycle, summary FROM (
            \\  SELECT id, ts, cycle, summary FROM periodic_reviews
            \\  WHERE cycle = ?1 AND ts >= ?2 AND summary != ''
            \\  ORDER BY id DESC LIMIT ?3
            \\) ORDER BY id ASC
        );
        defer stmt.finalize();
        try stmt.bindText(1, cycle);
        try stmt.bindText(2, ts_from);
        try stmt.bindInt(3, limit);
        var w: std.Io.Writer = .fixed(out);
        while (try stmt.step()) {
            const mark = w.end;
            w.print("{s} [{s}] {s}\n", .{ stmt.columnText(0), stmt.columnText(1), stmt.columnText(2) }) catch {
                w.end = mark;
                break;
            };
        }
        return w.buffered();
    }

    /// Newest reports as a JSON array (newest first); report_json embedded raw.
    /// Overflowing rows are dropped (with older ones) instead of failing.
    pub fn listRecentJson(self: *PeriodicReviewsRepo, db: *Db, out: []u8, limit: i64) DbError![]const u8 {
        _ = self;
        var stmt = try db.prepare(
            \\SELECT review_id, cycle, ts, window_from, window_to, status, trigger,
            \\       summary, memory_id, ops_applied, model, report_json
            \\FROM periodic_reviews ORDER BY id DESC LIMIT ?1
        );
        defer stmt.finalize();
        try stmt.bindInt(1, limit);
        if (out.len < 2) return DbError.StepFailed;
        var w: std.Io.Writer = .fixed(out[0 .. out.len - 1]); // reserve "]"
        w.writeAll("[") catch return DbError.StepFailed;
        var i: usize = 0;
        while (try stmt.step()) : (i += 1) {
            const mark = w.end;
            const wrote = blk: {
                if (i > 0) w.writeAll(",") catch break :blk false;
                w.print(
                    "{{\"review_id\":\"{s}\",\"cycle\":\"{s}\",\"ts\":\"{s}\",\"window_from\":\"{s}\"," ++
                        "\"window_to\":\"{s}\",\"status\":\"{s}\",\"trigger\":\"{s}\",\"summary\":\"",
                    .{
                        stmt.columnText(0), stmt.columnText(1), stmt.columnText(2),
                        stmt.columnText(3), stmt.columnText(4), stmt.columnText(5),
                        stmt.columnText(6),
                    },
                ) catch break :blk false;
                writeJsonEscaped(&w, stmt.columnText(7)) catch break :blk false;
                w.print(
                    "\",\"memory_id\":\"{s}\",\"ops_applied\":{d},\"model\":\"{s}\",\"report\":{s}}}",
                    .{ stmt.columnText(8), stmt.columnInt(9), stmt.columnText(10), stmt.columnText(11) },
                ) catch break :blk false;
                break :blk true;
            };
            if (!wrote) {
                w.end = mark;
                break;
            }
        }
        out[w.end] = ']';
        return out[0 .. w.end + 1];
    }
};

pub const CapitalFlowRow = struct {
    flow_id: []const u8,
    ts: []const u8,
    direction: []const u8,
    cash_delta: []const u8,
    btc_delta: []const u8,
    quote_value: []const u8,
    equity_before: []const u8,
    equity_after: []const u8,
};

pub const CapitalFlowWindow = struct {
    count: i64 = 0,
    net_flow: dec.Decimal = dec.Decimal.zero,
    weighted_flow: dec.Decimal = dec.Decimal.zero,
    adjusted_return: dec.Decimal = dec.Decimal.zero,
};

pub const CapitalFlowAttribution = struct {
    net_flow: dec.Decimal = dec.Decimal.zero,
    /// Sum of quote_value × actual flow timestamp in Unix milliseconds.
    moment_ms: f64 = 0,
};

pub const CapitalFlowsRepo = struct {
    insert: Stmt,

    pub fn init(db: *Db) DbError!CapitalFlowsRepo {
        return .{ .insert = try db.prepare(
            \\INSERT INTO capital_flows
            \\  (flow_id, ts, direction, cash_delta, btc_delta, quote_value, equity_before, equity_after)
            \\VALUES (?1,?2,?3,?4,?5,?6,?7,?8)
        ) };
    }

    pub fn deinit(self: *CapitalFlowsRepo) void {
        self.insert.finalize();
    }

    pub fn append(self: *CapitalFlowsRepo, row: CapitalFlowRow) DbError!void {
        self.insert.reset();
        try self.insert.bindText(1, row.flow_id);
        try self.insert.bindText(2, row.ts);
        try self.insert.bindText(3, row.direction);
        try self.insert.bindText(4, row.cash_delta);
        try self.insert.bindText(5, row.btc_delta);
        try self.insert.bindText(6, row.quote_value);
        try self.insert.bindText(7, row.equity_before);
        try self.insert.bindText(8, row.equity_after);
        _ = try self.insert.stepCritical();
    }

    /// Recent first-party capital movements for decision context, oldest first.
    pub fn listForContext(
        self: *CapitalFlowsRepo,
        db: *Db,
        backing: []u8,
        out_ptrs: [][]const u8,
    ) DbError!usize {
        _ = self;
        if (out_ptrs.len == 0) return 0;
        const cap = @min(out_ptrs.len, 16);
        var stmt = try db.prepare(
            \\SELECT ts, direction, cash_delta, btc_delta, quote_value
            \\FROM capital_flows ORDER BY ts DESC LIMIT ?1
        );
        defer stmt.finalize();
        try stmt.bindInt(1, @intCast(cap));

        var tmp: [16][]const u8 = undefined;
        var n: usize = 0;
        var off: usize = 0;
        while (try stmt.step()) {
            if (n == cap) break;
            var w: std.Io.Writer = .fixed(backing[off..]);
            w.print(
                "{{\"ts\":\"{s}\",\"direction\":\"{s}\",\"cash_delta\":\"{s}\",\"btc_delta\":\"{s}\",\"quote_value\":\"{s}\",\"classification\":\"external_capital_not_pnl\"}}",
                .{
                    stmt.columnText(0),
                    stmt.columnText(1),
                    stmt.columnText(2),
                    stmt.columnText(3),
                    stmt.columnText(4),
                },
            ) catch return DbError.StepFailed;
            tmp[n] = w.buffered();
            off += tmp[n].len;
            if (off < backing.len) {
                backing[off] = 0;
                off += 1;
            }
            n += 1;
        }
        for (0..n) |i| out_ptrs[i] = tmp[n - 1 - i];
        return n;
    }

    /// Durable flow attribution for the next equity sample. Recomputing from
    /// the ledger survives a crash between reconcile and minute sampling.
    pub fn netSinceLastEquitySample(
        self: *CapitalFlowsRepo,
        db: *Db,
        ts_to: []const u8,
    ) DbError!dec.Decimal {
        return (try self.attributionSinceLastEquitySample(db, ts_to)).net_flow;
    }

    pub fn attributionSinceLastEquitySample(
        self: *CapitalFlowsRepo,
        db: *Db,
        ts_to: []const u8,
    ) DbError!CapitalFlowAttribution {
        _ = self;
        var edge = try db.prepare(
            \\SELECT ts FROM equity_samples
            \\WHERE interval = '1m' AND ts < ?1 ORDER BY ts DESC LIMIT 1
        );
        defer edge.finalize();
        try edge.bindText(1, ts_to);
        const has_edge = try edge.step();
        const ts_from = if (has_edge) edge.columnText(0) else "";

        var stmt = try db.prepare(
            \\SELECT ts, quote_value FROM capital_flows
            \\WHERE ts > ?1 AND ts <= ?2 ORDER BY ts ASC
        );
        defer stmt.finalize();
        try stmt.bindText(1, ts_from);
        try stmt.bindText(2, ts_to);
        var out = CapitalFlowAttribution{};
        while (try stmt.step()) {
            const flow = dec.Decimal.parse(stmt.columnText(1)) catch continue;
            const flow_ms = clock.parseRfc3339Ms(stmt.columnText(0)) catch continue;
            out.net_flow = out.net_flow.add(flow) catch return DbError.StepFailed;
            out.moment_ms += flow.toF64Lossy() * @as(f64, @floatFromInt(flow_ms));
        }
        return out;
    }

    /// Modified Dietz return removes external flows and weights each flow by
    /// its remaining time in the window.
    pub fn summarizeWindow(
        self: *CapitalFlowsRepo,
        db: *Db,
        ts_from: []const u8,
        ts_to: []const u8,
        equity_start: dec.Decimal,
        equity_end: dec.Decimal,
    ) DbError!CapitalFlowWindow {
        _ = self;
        return summarizeCapitalFlows(db, ts_from, ts_to, equity_start, equity_end);
    }
};

pub fn summarizeCapitalFlows(
    db: *Db,
    ts_from: []const u8,
    ts_to: []const u8,
    equity_start: dec.Decimal,
    equity_end: dec.Decimal,
) DbError!CapitalFlowWindow {
    var out = CapitalFlowWindow{};
    const from_ms = clock.parseRfc3339Ms(ts_from) catch return out;
    const to_ms = clock.parseRfc3339Ms(ts_to) catch return out;
    const span_ms = to_ms - from_ms;
    if (span_ms <= 0) return out;

    var stmt = try db.prepare(
        \\SELECT ts, quote_value FROM capital_flows
        \\WHERE ts > ?1 AND ts <= ?2 ORDER BY ts ASC
    );
    defer stmt.finalize();
    try stmt.bindText(1, ts_from);
    try stmt.bindText(2, ts_to);
    while (try stmt.step()) {
        const flow = dec.Decimal.parse(stmt.columnText(1)) catch continue;
        const flow_ms = clock.parseRfc3339Ms(stmt.columnText(0)) catch continue;
        const remaining_ms = @max(@as(i64, 0), to_ms - flow_ms);
        const weight = dec.Decimal.fromInt(remaining_ms).div(dec.Decimal.fromInt(span_ms), .nearest) catch continue;
        const weighted = flow.mul(weight, .nearest) catch continue;
        out.net_flow = out.net_flow.add(flow) catch continue;
        out.weighted_flow = out.weighted_flow.add(weighted) catch continue;
        out.count += 1;
    }

    const numerator = (equity_end.sub(equity_start) catch return out).sub(out.net_flow) catch return out;
    const denominator = equity_start.add(out.weighted_flow) catch return out;
    if (denominator.gt(dec.Decimal.zero)) {
        out.adjusted_return = numerator.div(denominator, .nearest) catch dec.Decimal.zero;
    }
    return out;
}

/// Small runtime key/value store for persisted baselines (e.g. the shadow
/// buy-and-hold benchmark). Single writer like every other repo.
pub const KvRepo = struct {
    put_stmt: Stmt,
    get_stmt: Stmt,

    pub fn init(db: *Db) DbError!KvRepo {
        return .{
            .put_stmt = try db.prepare(
                \\INSERT INTO runtime_kv (key, value, updated_ts) VALUES (?1,?2,?3)
                \\ON CONFLICT(key) DO UPDATE SET value=excluded.value, updated_ts=excluded.updated_ts
            ),
            .get_stmt = try db.prepare("SELECT value FROM runtime_kv WHERE key = ?1"),
        };
    }

    pub fn deinit(self: *KvRepo) void {
        self.put_stmt.finalize();
        self.get_stmt.finalize();
    }

    pub fn put(self: *KvRepo, key: []const u8, value: []const u8, ts: []const u8) DbError!void {
        self.put_stmt.reset();
        try self.put_stmt.bindText(1, key);
        try self.put_stmt.bindText(2, value);
        try self.put_stmt.bindText(3, ts);
        _ = try self.put_stmt.stepCritical();
    }

    /// Copy the value for `key` into `out`; null when missing or too large.
    pub fn get(self: *KvRepo, key: []const u8, out: []u8) ?[]const u8 {
        return self.getChecked(key, out) catch null;
    }

    pub fn getChecked(self: *KvRepo, key: []const u8, out: []u8) DbError!?[]const u8 {
        self.get_stmt.reset();
        // A statement left mid-result pins a read snapshot; with several
        // writer connections that turns this connection's next write into
        // SQLITE_BUSY_SNAPSHOT, which busy_timeout never retries.
        defer self.get_stmt.reset();
        try self.get_stmt.bindText(1, key);
        const has = try self.get_stmt.step();
        if (!has) return null;
        const v = self.get_stmt.columnText(0);
        if (v.len > out.len) return DbError.StepFailed;
        @memcpy(out[0..v.len], v);
        return out[0..v.len];
    }
};

pub const IntelInsert = struct {
    duplicate: bool,
};

/// Signed external intel. Single-writer ingest; list payloads never include
/// signature or nonce.
pub const IntelRepo = struct {
    insert: Stmt,
    db: *Db,

    pub fn init(db: *Db) DbError!IntelRepo {
        return .{
            .db = db,
            .insert = try db.prepare(
                \\INSERT OR IGNORE INTO intel (
                \\  id, source_id, kind, instrument, headline, body,
                \\  claims_json, tags_json, refs_json, conf_milles,
                \\  as_of_ms, expires_ms, dedup_key, nonce, signature, accepted_ms
                \\) VALUES (?1,?2,?3,?4,?5,?6,?7,?8,?9,?10,?11,?12,?13,?14,?15,?16)
            ),
        };
    }

    pub fn deinit(self: *IntelRepo) void {
        self.insert.finalize();
    }

    pub fn append(self: *IntelRepo, item: *const intel.Item, accepted_ms: i64) DbError!IntelInsert {
        self.insert.reset();
        try self.insert.bindText(1, item.id());
        try self.insert.bindText(2, item.sourceId());
        try self.insert.bindText(3, item.kind.text());
        try self.insert.bindText(4, item.instrument());
        try self.insert.bindText(5, item.headline());
        try self.insert.bindText(6, item.body());
        try self.insert.bindText(7, item.claimsJson());
        try self.insert.bindText(8, item.tagsJson());
        try self.insert.bindText(9, item.refsJson());
        try self.insert.bindInt(10, item.conf_milles);
        try self.insert.bindInt(11, item.as_of_ms);
        try self.insert.bindInt(12, item.expires_ms);
        try self.insert.bindText(13, item.dedupKey());
        try self.insert.bindText(14, item.nonce());
        try self.insert.bindText(15, item.signature());
        try self.insert.bindInt(16, accepted_ms);
        _ = try self.insert.stepCritical();
        return .{ .duplicate = self.db.changes() == 0 };
    }

    pub fn listRecentJson(self: *IntelRepo, db: *Db, out: []u8, now_ms: i64, limit: i64) DbError![]const u8 {
        _ = self;
        var stmt = try db.prepare(
            \\SELECT id, source_id, kind, instrument, headline, body,
            \\  claims_json, tags_json, refs_json, conf_milles,
            \\  as_of_ms, expires_ms, accepted_ms
            \\FROM intel ORDER BY accepted_ms DESC LIMIT ?1
        );
        defer stmt.finalize();
        try stmt.bindInt(1, limit);
        if (out.len < 2) return DbError.StepFailed;
        var w: std.Io.Writer = .fixed(out[0 .. out.len - 1]);
        w.writeAll("[") catch return DbError.StepFailed;
        var i: usize = 0;
        while (try stmt.step()) : (i += 1) {
            const mark = w.end;
            const wrote = blk: {
                if (i > 0) w.writeByte(',') catch break :blk false;
                var item = itemFromStmt(&stmt) orelse break :blk false;
                const accepted = stmt.columnInt(12);
                intel.writeApiObject(&w, &item, now_ms, accepted) catch break :blk false;
                break :blk true;
            };
            if (!wrote) {
                w.end = mark;
                break;
            }
        }
        out[w.end] = ']';
        return out[0 .. w.end + 1];
    }

    /// Ranked, unexpired, non-D external intel as JSON objects (oldest-to-newest not
    /// required; rank order is score desc). Operator hints are excluded here.
    pub fn listForContext(
        self: *IntelRepo,
        db: *Db,
        now_ms: i64,
        backing: []u8,
        ptrs: [][]const u8,
    ) DbError!usize {
        _ = self;
        var stmt = try db.prepare(
            \\SELECT id, source_id, kind, instrument, headline, body,
            \\  claims_json, tags_json, refs_json, conf_milles,
            \\  as_of_ms, expires_ms, accepted_ms
            \\FROM intel WHERE kind != 'operator_hint' AND expires_ms > ?1 AND accepted_ms <= ?1
            \\ORDER BY accepted_ms DESC LIMIT 32
        );
        defer stmt.finalize();
        try stmt.bindInt(1, now_ms);
        var items: [32]intel.Item = undefined;
        var n: usize = 0;
        while (try stmt.step()) {
            if (n >= items.len) break;
            items[n] = itemFromStmt(&stmt) orelse continue;
            n += 1;
        }
        var ranked_buf: [32]intel.Ranked = undefined;
        const ranked = intel.rank(items[0..n], now_ms, intel.default_source_trust_milles, &ranked_buf);
        var w: std.Io.Writer = .fixed(backing);
        var count: usize = 0;
        for (ranked) |r| {
            if (count >= ptrs.len) break;
            const start = w.end;
            intel.writeContextObject(&w, r.item, r.score, r.grade) catch break;
            ptrs[count] = backing[start..w.end];
            count += 1;
        }
        return count;
    }

    /// Active operator hints (as_of_ms <= now < expires_ms) for `instrument`
    /// (or wildcard `*`), newest first, at most 3 items. Writes context JSON
    /// objects into `backing` (returned via `json_ptrs`) and copies hint IDs
    /// into `id_ptrs` when provided.
    pub fn listOperatorHintsForContext(
        self: *IntelRepo,
        db: *Db,
        now_ms: i64,
        instrument: []const u8,
        backing: []u8,
        json_ptrs: [][]const u8,
        id_ptrs: ?[][]const u8,
    ) DbError!usize {
        _ = self;
        var stmt = try db.prepare(
            \\SELECT id, source_id, kind, instrument, headline, body,
            \\  claims_json, tags_json, refs_json, conf_milles,
            \\  as_of_ms, expires_ms, accepted_ms
            \\FROM intel
            \\WHERE kind = 'operator_hint'
            \\  AND as_of_ms <= ?1 AND expires_ms > ?1
            \\  AND (instrument = ?2 OR instrument = '*')
            \\ORDER BY as_of_ms DESC, accepted_ms DESC, id DESC
            \\LIMIT 3
        );
        defer stmt.finalize();
        try stmt.bindInt(1, now_ms);
        try stmt.bindText(2, instrument);
        var w: std.Io.Writer = .fixed(backing);
        const cap = @min(json_ptrs.len, intel.operator_hint_context_limit);
        var count: usize = 0;
        while (try stmt.step()) {
            if (count >= cap) break;
            const item = itemFromStmt(&stmt) orelse continue;
            if (item.kind != .operator_hint) continue;
            if (!intel.activeHint(now_ms, item.as_of_ms, item.expires_ms)) continue;
            const start = w.end;
            intel.writeOperatorHintContextObject(&w, &item) catch break;
            const json_end = w.end;
            if (id_ptrs) |ids| {
                if (count >= ids.len) {
                    w.end = start;
                    break;
                }
                const id_start = w.end;
                w.writeAll(item.id()) catch {
                    w.end = start;
                    break;
                };
                ids[count] = backing[id_start..w.end];
            }
            json_ptrs[count] = backing[start..json_end];
            count += 1;
        }
        return count;
    }
};

fn itemFromStmt(stmt: *Stmt) ?intel.Item {
    var item = intel.Item{};
    const kind = intel.Kind.fromString(stmt.columnText(2)) orelse return null;
    item.kind = kind;
    const conf = stmt.columnInt(9);
    if (conf < 0 or conf > 1000) return null;
    item.conf_milles = @intCast(conf);
    item.as_of_ms = stmt.columnInt(10);
    item.expires_ms = stmt.columnInt(11);
    copyCol(&item.id_buf, &item.id_len, stmt.columnText(0));
    copyCol(&item.source_buf, &item.source_len, stmt.columnText(1));
    copyCol(&item.instrument_buf, &item.instrument_len, stmt.columnText(3));
    copyCol(&item.headline_buf, &item.headline_len, stmt.columnText(4));
    copyCol(&item.body_buf, &item.body_len, stmt.columnText(5));
    copyCol(&item.claims_json_buf, &item.claims_json_len, stmt.columnText(6));
    copyCol(&item.tags_json_buf, &item.tags_json_len, stmt.columnText(7));
    copyCol(&item.refs_json_buf, &item.refs_json_len, stmt.columnText(8));
    return item;
}

fn copyCol(dest: []u8, len: *usize, src: []const u8) void {
    const n = @min(src.len, dest.len);
    @memcpy(dest[0..n], src[0..n]);
    len.* = n;
}

/// Escape raw text into a JSON string value (no surrounding quotes).
fn writeJsonEscaped(w: *std.Io.Writer, s: []const u8) error{WriteFailed}!void {
    for (s) |ch| {
        switch (ch) {
            '"' => try w.writeAll("\\\""),
            '\\' => try w.writeAll("\\\\"),
            '\n' => try w.writeAll("\\n"),
            '\r' => try w.writeAll("\\r"),
            '\t' => try w.writeAll("\\t"),
            else => {
                if (ch < 0x20) {
                    try w.print("\\u{x:0>4}", .{ch});
                } else {
                    try w.writeByte(ch);
                }
            },
        }
    }
}

pub const ResearchArticleRow = struct {
    id: []const u8,
    day: []const u8,
    instrument: []const u8,
    title: []const u8,
    category: []const u8,
    summary: []const u8,
    body: []const u8,
    key_points_json: []const u8 = "[]",
    sources_json: []const u8 = "[]",
    prediction_json: []const u8 = "null",
    trigger_kind: []const u8 = "schedule",
    quote_price: []const u8 = "",
    created_at_ms: i64,
};

pub const TradingJournalRow = struct {
    id: []const u8,
    day: []const u8,
    instrument: []const u8,
    trigger_kind: []const u8,
    length_hint: []const u8 = "medium",
    title: []const u8,
    mood: []const u8,
    topic_tag: []const u8,
    body: []const u8,
    facts_json: []const u8 = "[]",
    sources_json: []const u8 = "[]",
    prediction_json: []const u8 = "null",
    quote_price: []const u8 = "",
    created_at_ms: i64,
};

/// Private research articles & trading journals repository (never exposed publicly).
pub const WritingRepo = struct {
    pub fn insertArticle(db: *Db, row: ResearchArticleRow) DbError!void {
        var stmt = try db.prepare(
            \\INSERT INTO research_articles
            \\  (id, day, instrument, title, category, summary, body,
            \\   key_points_json, sources_json, prediction_json, trigger_kind,
            \\   quote_price, created_at_ms)
            \\VALUES (?1,?2,?3,?4,?5,?6,?7,?8,?9,?10,?11,?12,?13)
        );
        defer stmt.finalize();
        try stmt.bindText(1, row.id);
        try stmt.bindText(2, row.day);
        try stmt.bindText(3, row.instrument);
        try stmt.bindText(4, row.title);
        try stmt.bindText(5, row.category);
        try stmt.bindText(6, row.summary);
        try stmt.bindText(7, row.body);
        try stmt.bindText(8, row.key_points_json);
        try stmt.bindText(9, row.sources_json);
        try stmt.bindText(10, row.prediction_json);
        try stmt.bindText(11, row.trigger_kind);
        try stmt.bindText(12, row.quote_price);
        try stmt.bindInt(13, row.created_at_ms);
        _ = try stmt.stepCritical();
    }

    pub fn insertJournal(db: *Db, row: TradingJournalRow) DbError!void {
        var stmt = try db.prepare(
            \\INSERT INTO trading_journals
            \\  (id, day, instrument, trigger_kind, length_hint, title, mood,
            \\   topic_tag, body, facts_json, sources_json, prediction_json,
            \\   quote_price, created_at_ms)
            \\VALUES (?1,?2,?3,?4,?5,?6,?7,?8,?9,?10,?11,?12,?13,?14)
        );
        defer stmt.finalize();
        try stmt.bindText(1, row.id);
        try stmt.bindText(2, row.day);
        try stmt.bindText(3, row.instrument);
        try stmt.bindText(4, row.trigger_kind);
        try stmt.bindText(5, row.length_hint);
        try stmt.bindText(6, row.title);
        try stmt.bindText(7, row.mood);
        try stmt.bindText(8, row.topic_tag);
        try stmt.bindText(9, row.body);
        try stmt.bindText(10, row.facts_json);
        try stmt.bindText(11, row.sources_json);
        try stmt.bindText(12, row.prediction_json);
        try stmt.bindText(13, row.quote_price);
        try stmt.bindInt(14, row.created_at_ms);
        _ = try stmt.stepCritical();
    }

    pub fn countArticlesForDay(db: *Db, day: []const u8) DbError!i64 {
        var stmt = try db.prepare("SELECT COUNT(*) FROM research_articles WHERE day = ?1");
        defer stmt.finalize();
        try stmt.bindText(1, day);
        if (!try stmt.step()) return 0;
        return stmt.columnInt(0);
    }

    pub fn countJournalsForDay(db: *Db, day: []const u8) DbError!i64 {
        var stmt = try db.prepare("SELECT COUNT(*) FROM trading_journals WHERE day = ?1");
        defer stmt.finalize();
        try stmt.bindText(1, day);
        if (!try stmt.step()) return 0;
        return stmt.columnInt(0);
    }

    pub fn latestArticleMs(db: *Db) DbError!i64 {
        var stmt = try db.prepare("SELECT COALESCE(MAX(created_at_ms), 0) FROM research_articles");
        defer stmt.finalize();
        if (!try stmt.step()) return 0;
        return stmt.columnInt(0);
    }

    pub fn latestJournalMs(db: *Db) DbError!i64 {
        var stmt = try db.prepare("SELECT COALESCE(MAX(created_at_ms), 0) FROM trading_journals");
        defer stmt.finalize();
        if (!try stmt.step()) return 0;
        return stmt.columnInt(0);
    }

    pub fn countTotalFills(db: *Db) DbError!i64 {
        var stmt = try db.prepare("SELECT COUNT(*) FROM fills");
        defer stmt.finalize();
        if (!try stmt.step()) return 0;
        return stmt.columnInt(0);
    }

    pub fn countFillsSince(db: *Db, ts_iso: []const u8) DbError!i64 {
        var stmt = try db.prepare("SELECT COUNT(*) FROM fills WHERE ts >= ?1");
        defer stmt.finalize();
        try stmt.bindText(1, ts_iso);
        if (!try stmt.step()) return 0;
        return stmt.columnInt(0);
    }

    pub fn listArticlesJson(db: *Db, out: []u8, limit: i64) DbError![]const u8 {
        var stmt = try db.prepare(
            \\SELECT id, day, instrument, title, category, summary, body,
            \\       key_points_json, sources_json, COALESCE(prediction_json, 'null'),
            \\       trigger_kind, quote_price, created_at_ms
            \\FROM research_articles ORDER BY created_at_ms DESC LIMIT ?1
        );
        defer stmt.finalize();
        try stmt.bindInt(1, limit);
        if (out.len < 2) return DbError.StepFailed;
        var w: std.Io.Writer = .fixed(out[0 .. out.len - 1]);
        w.writeAll("[") catch return DbError.StepFailed;
        var i: usize = 0;
        while (try stmt.step()) : (i += 1) {
            const mark = w.end;
            const wrote = blk: {
                if (i > 0) w.writeAll(",") catch break :blk false;
                w.writeAll("{\"id\":\"") catch break :blk false;
                writeJsonEscaped(&w, stmt.columnText(0)) catch break :blk false;
                w.writeAll("\",\"day\":\"") catch break :blk false;
                writeJsonEscaped(&w, stmt.columnText(1)) catch break :blk false;
                w.writeAll("\",\"instrument\":\"") catch break :blk false;
                writeJsonEscaped(&w, stmt.columnText(2)) catch break :blk false;
                w.writeAll("\",\"title\":\"") catch break :blk false;
                writeJsonEscaped(&w, stmt.columnText(3)) catch break :blk false;
                w.writeAll("\",\"category\":\"") catch break :blk false;
                writeJsonEscaped(&w, stmt.columnText(4)) catch break :blk false;
                w.writeAll("\",\"summary\":\"") catch break :blk false;
                writeJsonEscaped(&w, stmt.columnText(5)) catch break :blk false;
                w.writeAll("\",\"body\":\"") catch break :blk false;
                writeJsonEscaped(&w, stmt.columnText(6)) catch break :blk false;
                const kp = stmt.columnText(7);
                const src = stmt.columnText(8);
                const pred = stmt.columnText(9);
                w.print("\",\"key_points\":{s},\"source_ids\":{s},\"prediction\":{s},\"trigger_kind\":\"", .{
                    if (kp.len > 0) kp else "[]",
                    if (src.len > 0) src else "[]",
                    if (pred.len > 0) pred else "null",
                }) catch break :blk false;
                writeJsonEscaped(&w, stmt.columnText(10)) catch break :blk false;
                w.writeAll("\",\"quote_price\":\"") catch break :blk false;
                writeJsonEscaped(&w, stmt.columnText(11)) catch break :blk false;
                w.print("\",\"created_at_ms\":{d}}}", .{stmt.columnInt(12)}) catch break :blk false;
                break :blk true;
            };
            if (!wrote) {
                w.end = mark;
                break;
            }
        }
        out[w.end] = ']';
        return out[0 .. w.end + 1];
    }

    pub fn listJournalsJson(db: *Db, out: []u8, limit: i64) DbError![]const u8 {
        var stmt = try db.prepare(
            \\SELECT id, day, instrument, trigger_kind, length_hint, title, mood,
            \\       topic_tag, body, facts_json, sources_json,
            \\       COALESCE(prediction_json, 'null'), quote_price, created_at_ms
            \\FROM trading_journals ORDER BY created_at_ms DESC LIMIT ?1
        );
        defer stmt.finalize();
        try stmt.bindInt(1, limit);
        if (out.len < 2) return DbError.StepFailed;
        var w: std.Io.Writer = .fixed(out[0 .. out.len - 1]);
        w.writeAll("[") catch return DbError.StepFailed;
        var i: usize = 0;
        while (try stmt.step()) : (i += 1) {
            const mark = w.end;
            const wrote = blk: {
                if (i > 0) w.writeAll(",") catch break :blk false;
                w.writeAll("{\"id\":\"") catch break :blk false;
                writeJsonEscaped(&w, stmt.columnText(0)) catch break :blk false;
                w.writeAll("\",\"day\":\"") catch break :blk false;
                writeJsonEscaped(&w, stmt.columnText(1)) catch break :blk false;
                w.writeAll("\",\"instrument\":\"") catch break :blk false;
                writeJsonEscaped(&w, stmt.columnText(2)) catch break :blk false;
                w.writeAll("\",\"trigger_kind\":\"") catch break :blk false;
                writeJsonEscaped(&w, stmt.columnText(3)) catch break :blk false;
                w.writeAll("\",\"length_hint\":\"") catch break :blk false;
                writeJsonEscaped(&w, stmt.columnText(4)) catch break :blk false;
                w.writeAll("\",\"title\":\"") catch break :blk false;
                writeJsonEscaped(&w, stmt.columnText(5)) catch break :blk false;
                w.writeAll("\",\"mood\":\"") catch break :blk false;
                writeJsonEscaped(&w, stmt.columnText(6)) catch break :blk false;
                w.writeAll("\",\"topic_tag\":\"") catch break :blk false;
                writeJsonEscaped(&w, stmt.columnText(7)) catch break :blk false;
                w.writeAll("\",\"body\":\"") catch break :blk false;
                writeJsonEscaped(&w, stmt.columnText(8)) catch break :blk false;
                const facts = stmt.columnText(9);
                const src = stmt.columnText(10);
                const pred = stmt.columnText(11);
                w.print("\",\"fact_ids\":{s},\"source_ids\":{s},\"prediction\":{s},\"quote_price\":\"", .{
                    if (facts.len > 0) facts else "[]",
                    if (src.len > 0) src else "[]",
                    if (pred.len > 0) pred else "null",
                }) catch break :blk false;
                writeJsonEscaped(&w, stmt.columnText(12)) catch break :blk false;
                w.print("\",\"created_at_ms\":{d}}}", .{stmt.columnInt(13)}) catch break :blk false;
                break :blk true;
            };
            if (!wrote) {
                w.end = mark;
                break;
            }
        }
        out[w.end] = ']';
        return out[0 .. w.end + 1];
    }

    /// Compact summary of recent journal titles and openings (anti-repetition prompt context).
    pub fn recentJournalOpeningsJson(db: *Db, out: []u8, limit: i64) DbError![]const u8 {
        var stmt = try db.prepare(
            \\SELECT day, trigger_kind, topic_tag, title, mood, substr(body, 1, 90)
            \\FROM trading_journals ORDER BY created_at_ms DESC LIMIT ?1
        );
        defer stmt.finalize();
        try stmt.bindInt(1, limit);
        if (out.len < 2) return DbError.StepFailed;
        var w: std.Io.Writer = .fixed(out[0 .. out.len - 1]);
        w.writeAll("[") catch return DbError.StepFailed;
        var i: usize = 0;
        while (try stmt.step()) : (i += 1) {
            const mark = w.end;
            const wrote = blk: {
                if (i > 0) w.writeAll(",") catch break :blk false;
                w.writeAll("{\"day\":\"") catch break :blk false;
                writeJsonEscaped(&w, stmt.columnText(0)) catch break :blk false;
                w.writeAll("\",\"triggerKind\":\"") catch break :blk false;
                writeJsonEscaped(&w, stmt.columnText(1)) catch break :blk false;
                w.writeAll("\",\"topicTag\":\"") catch break :blk false;
                writeJsonEscaped(&w, stmt.columnText(2)) catch break :blk false;
                w.writeAll("\",\"title\":\"") catch break :blk false;
                writeJsonEscaped(&w, stmt.columnText(3)) catch break :blk false;
                w.writeAll("\",\"mood\":\"") catch break :blk false;
                writeJsonEscaped(&w, stmt.columnText(4)) catch break :blk false;
                w.writeAll("\",\"opening\":\"") catch break :blk false;
                writeJsonEscaped(&w, stmt.columnText(5)) catch break :blk false;
                w.writeAll("\"}") catch break :blk false;
                break :blk true;
            };
            if (!wrote) {
                w.end = mark;
                break;
            }
        }
        out[w.end] = ']';
        return out[0 .. w.end + 1];
    }
};

// ---------------------------------------------------------------------------

const testing = std.testing;

fn tmpDbPath(tmp: *std.testing.TmpDir, buf: []u8) ![:0]const u8 {
    var dir_buf: [512]u8 = undefined;
    const n = try tmp.dir.realPath(std.testing.io, &dir_buf);
    return std.fmt.bufPrintZ(buf, "{s}/test.db", .{dir_buf[0..n]});
}

test "open runs migrations and sets WAL" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [512]u8 = undefined;
    const path = try tmpDbPath(&tmp, &buf);

    var db = try Db.open(path);
    defer db.close();

    try testing.expectEqual(@as(i64, @intCast(migrations.len)), try db.queryInt("PRAGMA user_version"));

    var stmt = try db.prepare("PRAGMA journal_mode");
    defer stmt.finalize();
    try testing.expect(try stmt.step());
    try testing.expectEqualStrings("wal", stmt.columnText(0));

    // Re-open: migrations must be idempotent.
    var db2 = try Db.open(path);
    db2.close();
}

test "LLM usage ledger aggregates priced and unmetered calls explicitly" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [512]u8 = undefined;
    const path = try tmpDbPath(&tmp, &path_buf);
    var db = try Db.open(path);
    defer db.close();
    var repo = try LlmUsageRepo.init(&db);
    defer repo.deinit();

    const now_ms: i64 = 1_800_000_000_000;
    var ts_priced_buf: [40]u8 = undefined;
    var ts_error_buf: [40]u8 = undefined;
    var ts_unknown_buf: [40]u8 = undefined;
    var ts_old_buf: [40]u8 = undefined;
    const ts_priced = try clock.formatRfc3339Ms(now_ms - std.time.ms_per_hour, &ts_priced_buf);
    const ts_error = try clock.formatRfc3339Ms(now_ms - 2 * std.time.ms_per_hour, &ts_error_buf);
    const ts_unknown = try clock.formatRfc3339Ms(now_ms - 3 * std.time.ms_per_hour, &ts_unknown_buf);
    const ts_old = try clock.formatRfc3339Ms(now_ms - 31 * 24 * std.time.ms_per_hour, &ts_old_buf);

    try repo.append(.{
        .ts = ts_priced,
        .call_kind = "proposal",
        .run_id = "run_1",
        .model = "DeepSeek-V4-Flash-0731",
        .outcome = "ok",
        .latency_ms = 120,
        .usage_reported = true,
        .prompt_tokens = 100,
        .cached_prompt_tokens = 10,
        .completion_tokens = 20,
        .total_tokens = 120,
        .price_profile = "test-rate",
        .input_cost_nano_usd = 1_000,
        .output_cost_nano_usd = 2_000,
        .cost_known = true,
    });
    try repo.append(.{
        .ts = ts_error,
        .call_kind = "reflection",
        .run_id = "run_1",
        .model = "DeepSeek-V4-Flash-0731",
        .outcome = "error",
        .error_class = "timeout",
        .latency_ms = 200,
    });
    try repo.append(.{
        .ts = ts_unknown,
        .call_kind = "review_chat",
        .decision_id = "dec_1",
        .model = "unpriced-model",
        .outcome = "ok",
        .latency_ms = 80,
        .usage_reported = true,
        .prompt_tokens = 7,
        .completion_tokens = 3,
        .total_tokens = 10,
    });
    try repo.append(.{
        .ts = ts_old,
        .call_kind = "proposal",
        .model = "DeepSeek-V4-Flash-0731",
        .outcome = "ok",
        .usage_reported = true,
        .prompt_tokens = 1,
        .total_tokens = 1,
        .cost_known = true,
        .input_cost_nano_usd = 99,
    });

    var out: [65536]u8 = undefined;
    const json = try repo.writeStatisticsJson(&db, &out, now_ms);
    var parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, json, .{});
    defer parsed.deinit();
    const root = parsed.value.object;
    try testing.expectEqualStrings("UTC", root.get("timezone").?.string);
    try testing.expectEqualStrings("market_estimate", root.get("price_basis").?.string);
    const totals = root.get("last_24h").?.object;
    try testing.expectEqual(@as(i64, 3), totals.get("calls").?.integer);
    try testing.expectEqual(@as(i64, 1), totals.get("error_calls").?.integer);
    try testing.expectEqual(@as(i64, 2), totals.get("usage_reported_calls").?.integer);
    try testing.expectEqual(@as(i64, 1), totals.get("priced_calls").?.integer);
    try testing.expectEqual(@as(i64, 3_000), totals.get("input_cost_nano_usd").?.integer + totals.get("output_cost_nano_usd").?.integer);
    try testing.expectEqual(@as(usize, 4), root.get("recent").?.array.items.len);
    const all_time = root.get("all_time").?.object;
    try testing.expectEqual(@as(i64, 4), all_time.get("calls").?.integer);
    try testing.expectEqual(@as(i64, 3_099), all_time.get("input_cost_nano_usd").?.integer + all_time.get("output_cost_nano_usd").?.integer);
    try testing.expectEqualStrings(ts_old, root.get("ledger_from").?.string);
    // No equity samples yet: every portfolio window stays null, not zero.
    for ([_][]const u8{ "last_24h", "last_7d", "last_30d" }) |window| {
        const empty_pf = root.get("portfolio").?.object.get(window).?.object;
        try testing.expectEqual(@as(i64, 0), empty_pf.get("sample_count").?.integer);
        try testing.expect(empty_pf.get("window_return").? == .null);
        try testing.expect(empty_pf.get("max_drawdown").? == .null);
        try testing.expect(empty_pf.get("bh_return").? == .null);
        try testing.expect(empty_pf.get("alpha_return").? == .null);
        try testing.expect(empty_pf.get("equity_start").? == .null);
        try testing.expect(empty_pf.get("equity_end").? == .null);
        try testing.expect(empty_pf.get("start_ts").? == .null);
        try testing.expect(empty_pf.get("end_ts").? == .null);
    }

    var equity = try EquityRepo.init(&db);
    defer equity.deinit();
    var orders = try OrdersRepo.init(&db);
    defer orders.deinit();
    var fills = try FillsRepo.init(&db);
    defer fills.deinit();
    try equity.append(.{
        .ts = ts_error,
        .interval = "1m",
        .equity = "98",
        .hwm = "100",
        .drawdown = "0.02",
        .cash = "40",
        .btc_value = "58",
        .bid_price = "58000",
        .btc_qty = "0.001",
        .bh_equity = "100",
    });
    try equity.append(.{
        .ts = ts_priced,
        .interval = "1m",
        .equity = "101",
        .hwm = "101",
        .drawdown = "0",
        .cash = "41",
        .btc_value = "60",
        .bid_price = "60000",
        .btc_qty = "0.001",
        .bh_equity = "103",
    });
    try orders.upsert(.{
        .client_order_id = "ab_stats_buy",
        .decision_id = "dec_stats",
        .side = "buy",
        .qty = "0.001",
        .price = "100",
        .status = "FILLED",
        .created_ts = ts_priced,
        .updated_ts = ts_priced,
    });
    try fills.append(.{
        .fill_id = "f_stats_buy",
        .order_id = "ab_stats_buy",
        .price = "100",
        .qty = "0.001",
        .fee = "0.01",
        .fee_ccy = "USDT",
        .ts = ts_priced,
    });

    const json2 = try repo.writeStatisticsJson(&db, &out, now_ms);
    var parsed2 = try std.json.parseFromSlice(std.json.Value, testing.allocator, json2, .{});
    defer parsed2.deinit();
    const portfolio = parsed2.value.object.get("portfolio").?.object.get("last_24h").?.object;
    try testing.expectEqual(@as(i64, 2), portfolio.get("sample_count").?.integer);
    try testing.expectEqualStrings("98", portfolio.get("equity_start").?.string);
    try testing.expectEqualStrings("101", portfolio.get("equity_end").?.string);
    try testing.expect(portfolio.get("window_return").? == .string);
    try testing.expectEqual(@as(i64, 0), portfolio.get("capital_flow_count").?.integer);
    try testing.expectEqualStrings("modified_dietz", portfolio.get("return_method").?.string);
    try testing.expect(portfolio.get("alpha_return").? == .string);
    const trading = parsed2.value.object.get("trading").?.object.get("last_24h").?.object;
    try testing.expectEqual(@as(i64, 1), trading.get("orders").?.integer);
    try testing.expectEqual(@as(i64, 1), trading.get("filled_orders").?.integer);
    try testing.expectEqual(@as(i64, 1), trading.get("fills").?.integer);
    try testing.expectEqualStrings("0.001", trading.get("buy_qty").?.string);
    try testing.expectEqualStrings("0.1", trading.get("buy_notional").?.string);
    try testing.expectEqualStrings("0.01", trading.get("fee_usdt").?.string);
}

test "equity span covers 24h, drops older samples, and coarsens to fit" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [512]u8 = undefined;
    const path = try tmpDbPath(&tmp, &path_buf);
    var db = try Db.open(path);
    defer db.close();
    var equity = try EquityRepo.init(&db);
    defer equity.deinit();

    const now = try clock.parseRfc3339Ms("2026-10-12T12:00:00.000Z");
    var ts_buf: [40]u8 = undefined;
    const old_ts = try clock.formatRfc3339Ms(now - 49 * std.time.ms_per_hour, &ts_buf);
    try equity.append(.{
        .ts = old_ts,
        .interval = "1m",
        .equity = "999",
        .hwm = "999",
        .drawdown = "0",
        .cash = "1",
        .btc_value = "0",
    });
    var day_buf: [40]u8 = undefined;
    const day_ts = try clock.formatRfc3339Ms(now - 24 * std.time.ms_per_hour, &day_buf);
    try equity.append(.{
        .ts = day_ts,
        .interval = "1m",
        .equity = "124",
        .hwm = "130",
        .drawdown = "0.04",
        .cash = "1",
        .btc_value = "0",
        .bh_equity = "120",
        .capital_flow = "0",
    });
    var minute: i64 = 0;
    while (minute <= 180) : (minute += 1) {
        var one_buf: [40]u8 = undefined;
        const one_ts = try clock.formatRfc3339Ms(now - (180 - minute) * std.time.ms_per_min, &one_buf);
        try equity.append(.{
            .ts = one_ts,
            .interval = "1m",
            .equity = "100",
            .hwm = "130",
            .drawdown = "0.02",
            .cash = "1",
            .btc_value = "0",
            .bh_equity = "",
            .capital_flow = "",
        });
    }

    const rows = try testing.allocator.alloc(EquityRepo.SpanSample, equity_span_max_rows);
    defer testing.allocator.free(rows);
    var out: [64 * 1024]u8 = undefined;
    const json = try equity.listSpanJson(&db, rows, &out, now);
    try testing.expect(std.mem.indexOf(u8, json, "999") == null);
    try testing.expect(std.mem.indexOf(u8, json, day_ts) != null);
    try testing.expect(std.mem.indexOf(u8, json, "\"bh_equity\":\"120\"") != null);
    try testing.expect(std.mem.indexOf(u8, json, "\"bh_equity\":null") != null);
    try testing.expect(std.mem.indexOf(u8, json, "\"stored_step_minutes\":1") != null);

    var tiny: [4096]u8 = undefined;
    const coarse = try equity.listSpanJson(&db, rows, &tiny, now);
    const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, coarse, .{});
    defer parsed.deinit();
    const step = parsed.value.object.get("stored_step_minutes").?.integer;
    try testing.expect(step > 1);
    try testing.expect(std.mem.indexOf(u8, coarse, "999") == null);
    try testing.expect(std.mem.indexOf(u8, coarse, "\"equity\":\"124\"") != null);
}

test "portfolio window matches sample edges and strips external flow" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [512]u8 = undefined;
    const path = try tmpDbPath(&tmp, &path_buf);
    var db = try Db.open(path);
    defer db.close();
    var usage = try LlmUsageRepo.init(&db);
    defer usage.deinit();
    var equity = try EquityRepo.init(&db);
    defer equity.deinit();
    var flows = try CapitalFlowsRepo.init(&db);
    defer flows.deinit();

    const now = try clock.parseRfc3339Ms("2026-10-12T12:00:00.000Z");
    var start_buf: [40]u8 = undefined;
    var end_buf: [40]u8 = undefined;
    var flow_buf: [40]u8 = undefined;
    const start_ts = try clock.formatRfc3339Ms(now - 2 * std.time.ms_per_hour, &start_buf);
    const end_ts = try clock.formatRfc3339Ms(now - std.time.ms_per_min, &end_buf);
    const flow_ts = try clock.formatRfc3339Ms(now - std.time.ms_per_hour, &flow_buf);

    // Marks missing: equity change is real, benchmark fields stay null.
    try equity.append(.{
        .ts = start_ts,
        .interval = "1m",
        .equity = "100",
        .hwm = "100",
        .drawdown = "0",
        .cash = "100",
        .btc_value = "0",
    });
    try equity.append(.{
        .ts = end_ts,
        .interval = "1m",
        .equity = "110",
        .hwm = "110",
        .drawdown = "0.04",
        .cash = "110",
        .btc_value = "0",
    });
    var out: [65536]u8 = undefined;
    const unmarked = try usage.writeStatisticsJson(&db, &out, now);
    var parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, unmarked, .{});
    defer parsed.deinit();
    const plain = parsed.value.object.get("portfolio").?.object.get("last_24h").?.object;
    try testing.expectEqualStrings(start_ts, plain.get("start_ts").?.string);
    try testing.expectEqualStrings(end_ts, plain.get("end_ts").?.string);
    try testing.expect(plain.get("bh_return").? == .null);
    try testing.expect(plain.get("alpha_return").? == .null);
    try testing.expect((try dec.Decimal.parse(plain.get("window_return").?.string)).eql(try dec.Decimal.parse("0.1")));
    try testing.expectEqualStrings("0.04", plain.get("max_drawdown").?.string);
    try testing.expectEqual(@as(i64, 0), plain.get("capital_flow_count").?.integer);

    // Same edges, with a deposit. Return uses those timestamps and the flow,
    // not (end-start)/start.
    try equity.append(.{
        .ts = start_ts,
        .interval = "1m",
        .equity = "100",
        .hwm = "100",
        .drawdown = "0",
        .cash = "100",
        .btc_value = "0",
        .bh_equity = "100",
        .bid_price = "100",
        .btc_qty = "1",
    });
    try equity.append(.{
        .ts = end_ts,
        .interval = "1m",
        .equity = "160",
        .hwm = "160",
        .drawdown = "0",
        .cash = "160",
        .btc_value = "0",
        .bh_equity = "108",
        .bid_price = "108",
        .btc_qty = "1",
    });
    try flows.append(.{
        .flow_id = "flow_window",
        .ts = flow_ts,
        .direction = "deposit",
        .cash_delta = "50",
        .btc_delta = "0",
        .quote_value = "50",
        .equity_before = "100",
        .equity_after = "150",
    });
    const marked = try usage.writeStatisticsJson(&db, &out, now);
    var parsed2 = try std.json.parseFromSlice(std.json.Value, testing.allocator, marked, .{});
    defer parsed2.deinit();
    const window = parsed2.value.object.get("portfolio").?.object.get("last_24h").?.object;
    try testing.expectEqualStrings(start_ts, window.get("start_ts").?.string);
    try testing.expectEqualStrings(end_ts, window.get("end_ts").?.string);
    const equity_ret = try flows.summarizeWindow(&db, start_ts, end_ts, try dec.Decimal.parse("100"), try dec.Decimal.parse("160"));
    const bh_ret = try flows.summarizeWindow(&db, start_ts, end_ts, try dec.Decimal.parse("100"), try dec.Decimal.parse("108"));
    try testing.expect((try dec.Decimal.parse(window.get("window_return").?.string)).eql(equity_ret.adjusted_return));
    try testing.expect((try dec.Decimal.parse(window.get("bh_return").?.string)).eql(bh_ret.adjusted_return));
    const alpha = equity_ret.adjusted_return.sub(bh_ret.adjusted_return) catch return error.Unexpected;
    try testing.expect((try dec.Decimal.parse(window.get("alpha_return").?.string)).eql(alpha));
    try testing.expect(!equity_ret.adjusted_return.eql(try dec.Decimal.parse("0.6")));
    try testing.expectEqual(@as(i64, 1), window.get("capital_flow_count").?.integer);
}

test "events append and read back" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [512]u8 = undefined;
    const path = try tmpDbPath(&tmp, &buf);
    var db = try Db.open(path);
    defer db.close();

    var repo = try EventsRepo.init(&db);
    defer repo.deinit();

    try repo.append(.{
        .event_id = "evt_001",
        .ts = "2026-08-09T08:31:04.482Z",
        .type = "RISK_DECISION",
        .source = "risk-kernel",
        .severity = "INFO",
        .correlation_id = "dec_001",
        .state_version = 42,
        .payload_json = "{\"decision\":\"APPROVE\"}",
    });
    try repo.append(.{
        .event_id = "evt_002",
        .ts = "2026-08-09T08:31:05.000Z",
        .type = "ORDER_SUBMITTED",
        .source = "execution",
        .severity = "INFO",
    });

    try testing.expectEqual(@as(i64, 2), try db.queryInt("SELECT COUNT(*) FROM events"));

    // seq is monotonic append order
    var stmt = try db.prepare("SELECT seq, event_id FROM events ORDER BY seq");
    defer stmt.finalize();
    try testing.expect(try stmt.step());
    try testing.expectEqual(@as(i64, 1), stmt.columnInt(0));
    try testing.expectEqualStrings("evt_001", stmt.columnText(1));
    try testing.expect(try stmt.step());
    try testing.expectEqual(@as(i64, 2), stmt.columnInt(0));

    // duplicate event_id rejected (audit log integrity)
    try testing.expectError(DbError.StepFailed, repo.append(.{
        .event_id = "evt_001",
        .ts = "2026-08-09T08:31:06.000Z",
        .type = "X",
        .source = "x",
        .severity = "INFO",
    }));

    // Full listing fits.
    var big: [2048]u8 = undefined;
    const all = try repo.listRecentJson(&db, &big, 40);
    try testing.expect(std.mem.indexOf(u8, all, "evt_001") != null);
    try testing.expect(std.mem.indexOf(u8, all, "evt_002") != null);

    // Undersized buffers keep the newest rows as valid JSON and explicitly
    // report that older rows were omitted, so cache callers can retry.
    var small: [180]u8 = undefined;
    const partial = try repo.listRecentJsonWithStatus(&db, &small, 40);
    const truncated = partial.json;
    try testing.expect(partial.truncated);
    try testing.expectEqual(@as(usize, 1), partial.returned_rows);
    try testing.expect(truncated.len >= 2);
    try testing.expectEqual(@as(u8, '['), truncated[0]);
    try testing.expectEqual(@as(u8, ']'), truncated[truncated.len - 1]);
    try testing.expect(std.mem.indexOf(u8, truncated, "evt_002") != null); // newest kept
    try testing.expect(std.mem.indexOf(u8, truncated, "evt_001") == null); // oldest dropped

    // Scheduler wake-ups are excluded from the decisions listing.
    try repo.append(.{
        .event_id = "evt_003",
        .ts = "2026-08-09T08:31:07.000Z",
        .type = "AGENT_TRIGGER",
        .source = "agent",
        .severity = "INFO",
        .payload_json = "{\"reason\":\"interval_active\"}",
    });
    try repo.append(.{
        .event_id = "evt_004",
        .ts = "2026-08-09T08:31:08.000Z",
        .type = "AGENT_PROPOSAL_OK",
        .source = "agent",
        .severity = "INFO",
    });
    const decisions = try repo.listAgentDecisionsJson(&db, &big, 40);
    try testing.expect(std.mem.indexOf(u8, decisions, "AGENT_PROPOSAL_OK") != null);
    try testing.expect(std.mem.indexOf(u8, decisions, "AGENT_TRIGGER") == null);
    const feed = try repo.listRecentJson(&db, &big, 40);
    try testing.expect(std.mem.indexOf(u8, feed, "AGENT_TRIGGER") != null);
}

test "audit chain queries trace orders to stamped decision events (AC-GO5)" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [512]u8 = undefined;
    const path = try tmpDbPath(&tmp, &buf);
    var db = try Db.open(path);
    defer db.close();

    var events = try EventsRepo.init(&db);
    defer events.deinit();
    var orders = try OrdersRepo.init(&db);
    defer orders.deinit();
    var fills = try FillsRepo.init(&db);
    defer fills.deinit();

    // Fully traceable order: stamped proposal event + ORDER_* event + fill.
    try events.append(.{
        .event_id = "evt_p1",
        .ts = "t1",
        .type = "AGENT_PROPOSAL_OK",
        .source = "agent",
        .severity = "INFO",
        .software_version = "0.1.0",
        .config_hash = "sha256:abc",
        .payload_json = "{\"decision_id\":\"dec_ok\",\"snapshot_version\":5,\"admission\":{\"verdict\":\"APPROVE\"}}",
    });
    try events.append(.{
        .event_id = "evt_o1",
        .ts = "t2",
        .type = "ORDER_ACK",
        .source = "execution",
        .severity = "INFO",
        .software_version = "0.1.0",
        .config_hash = "sha256:abc",
        .payload_json = "{\"client_order_id\":\"ab_good\",\"decision_id\":\"dec_ok\"}",
    });
    try orders.upsert(.{
        .client_order_id = "ab_good",
        .decision_id = "dec_ok",
        .side = "buy",
        .qty = "0.001",
        .price = "100",
        .status = "FILLED",
        .created_ts = "t2",
        .updated_ts = "t3",
    });
    try fills.append(.{ .fill_id = "f_good", .order_id = "ab_good", .price = "100", .qty = "0.001", .fee = "0", .ts = "t3" });

    const q_no_dec = "SELECT COUNT(*) FROM orders WHERE decision_id = ''";
    const q_no_proposal =
        \\SELECT COUNT(*) FROM orders o WHERE NOT EXISTS (
        \\  SELECT 1 FROM events e
        \\  WHERE e.type IN ('ORDER_INTENT','AGENT_PROPOSAL_OK','ADMIN_TARGET_WEIGHT')
        \\  AND instr(e.payload_json, '"decision_id":"' || o.decision_id || '"') > 0)
    ;
    const q_unstamped =
        \\SELECT COUNT(*) FROM orders o WHERE EXISTS (
        \\  SELECT 1 FROM events e
        \\  WHERE e.type IN ('ORDER_INTENT','AGENT_PROPOSAL_OK','ADMIN_TARGET_WEIGHT')
        \\  AND instr(e.payload_json, '"decision_id":"' || o.decision_id || '"') > 0
        \\  AND (e.config_hash = '' OR e.software_version = ''))
    ;
    const q_no_events =
        \\SELECT COUNT(*) FROM orders o WHERE NOT EXISTS (
        \\  SELECT 1 FROM events e WHERE e.type LIKE 'ORDER_%'
        \\  AND instr(e.payload_json, o.client_order_id) > 0)
    ;
    const q_orphan_fills =
        \\SELECT COUNT(*) FROM fills f WHERE NOT EXISTS (
        \\  SELECT 1 FROM orders o WHERE o.client_order_id = f.order_id)
    ;

    try testing.expectEqual(@as(i64, 0), try db.queryInt(q_no_dec));
    try testing.expectEqual(@as(i64, 0), try db.queryInt(q_no_proposal));
    try testing.expectEqual(@as(i64, 0), try db.queryInt(q_unstamped));
    try testing.expectEqual(@as(i64, 0), try db.queryInt(q_no_events));
    try testing.expectEqual(@as(i64, 0), try db.queryInt(q_orphan_fills));

    // Operator probe path: ADMIN_TARGET_WEIGHT is a valid decision anchor.
    try events.append(.{
        .event_id = "evt_op",
        .ts = "t2b",
        .type = "ADMIN_TARGET_WEIGHT",
        .source = "admin",
        .severity = "CRITICAL",
        .software_version = "0.1.0",
        .config_hash = "sha256:abc",
        .payload_json = "{\"decision_id\":\"dec_op_tw_1\",\"source\":\"operator\",\"admission\":\"APPROVE\"}",
    });
    try events.append(.{
        .event_id = "evt_op_ack",
        .ts = "t2c",
        .type = "ORDER_ACK",
        .source = "execution",
        .severity = "INFO",
        .software_version = "0.1.0",
        .config_hash = "sha256:abc",
        .payload_json = "{\"clOrdId\":\"ab_op\",\"decision_id\":\"dec_op_tw_1\"}",
    });
    try orders.upsert(.{
        .client_order_id = "ab_op",
        .decision_id = "dec_op_tw_1",
        .side = "buy",
        .qty = "0.001",
        .price = "market",
        .status = "FILLED",
        .created_ts = "t2b",
        .updated_ts = "t2c",
    });
    try testing.expectEqual(@as(i64, 0), try db.queryInt(q_no_proposal));

    // Broken chain: order with no proposal event, no ORDER_* event; orphan fill;
    // plus an unstamped proposal for a second order.
    try events.append(.{
        .event_id = "evt_p2",
        .ts = "t4",
        .type = "AGENT_PROPOSAL_OK",
        .source = "agent",
        .severity = "INFO",
        .payload_json = "{\"decision_id\":\"dec_unstamped\"}",
    });
    try orders.upsert(.{
        .client_order_id = "ab_orphan",
        .decision_id = "dec_missing",
        .side = "sell",
        .qty = "1",
        .price = "1",
        .status = "LIVE",
        .created_ts = "t4",
        .updated_ts = "t4",
    });
    try orders.upsert(.{
        .client_order_id = "ab_unstamped",
        .decision_id = "dec_unstamped",
        .side = "sell",
        .qty = "1",
        .price = "1",
        .status = "LIVE",
        .created_ts = "t4",
        .updated_ts = "t4",
    });
    // Orphan fill: FK is ON in normal operation, so simulate a damaged
    // restore snapshot by inserting with FK off.
    try db.execAll("PRAGMA foreign_keys = OFF;");
    try fills.append(.{ .fill_id = "f_orphan", .order_id = "ab_ghost", .price = "1", .qty = "1", .fee = "0", .ts = "t5" });
    try db.execAll("PRAGMA foreign_keys = ON;");

    try testing.expectEqual(@as(i64, 1), try db.queryInt(q_no_proposal)); // dec_missing
    try testing.expectEqual(@as(i64, 1), try db.queryInt(q_unstamped)); // dec_unstamped
    try testing.expectEqual(@as(i64, 2), try db.queryInt(q_no_events)); // both new orders
    try testing.expectEqual(@as(i64, 1), try db.queryInt(q_orphan_fills)); // f_orphan
}

test "recentTradeActivity counts agent decisions and finds the last trade" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [512]u8 = undefined;
    const path = try tmpDbPath(&tmp, &buf);
    var db = try Db.open(path);
    defer db.close();
    var repo = try OrdersRepo.init(&db);
    defer repo.deinit();

    const rows = [_]struct { id: []const u8, dec: []const u8, side: []const u8, status: []const u8, ts: []const u8 }{
        .{ .id = "o1", .dec = "dec_a", .side = "buy", .status = "FILLED", .ts = "2026-01-01T01:00:00.000Z" },
        .{ .id = "o2", .dec = "dec_a", .side = "buy", .status = "FILLED", .ts = "2026-01-01T01:00:02.000Z" }, // same decision, second leg
        .{ .id = "o3", .dec = "dec_b", .side = "sell", .status = "REJECTED", .ts = "2026-01-01T02:00:00.000Z" },
        .{ .id = "o4", .dec = "dec_op_tw_1", .side = "sell", .status = "FILLED", .ts = "2026-01-01T03:00:00.000Z" },
        .{ .id = "o5", .dec = "dec_c", .side = "sell", .status = "PARTIAL", .ts = "2026-01-01T04:00:00.000Z" },
        .{ .id = "o6", .dec = "dec_old", .side = "buy", .status = "FILLED", .ts = "2025-12-30T04:00:00.000Z" }, // outside window
    };
    for (rows) |r| try repo.upsert(.{
        .client_order_id = r.id,
        .decision_id = r.dec,
        .side = r.side,
        .qty = "0.001",
        .price = "100",
        .status = r.status,
        .created_ts = r.ts,
        .updated_ts = r.ts,
    });
    const act = try OrdersRepo.recentTradeActivity(&db, "2026-01-01T00:00:00.000Z");
    try testing.expectEqual(@as(u32, 2), act.agent_decisions); // dec_a + dec_c; no operator, no rejected
    try testing.expectEqualStrings("sell", act.last_side.get());
    try testing.expectEqualStrings("2026-01-01T04:00:00.000Z", act.last_ts.get());

    const none = try OrdersRepo.recentTradeActivity(&db, "2026-02-01T00:00:00.000Z");
    try testing.expectEqual(@as(u32, 0), none.agent_decisions);
    try testing.expectEqual(@as(usize, 0), none.last_side.get().len);
}

test "orders upsert projection" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [512]u8 = undefined;
    const path = try tmpDbPath(&tmp, &buf);
    var db = try Db.open(path);
    defer db.close();

    var repo = try OrdersRepo.init(&db);
    defer repo.deinit();

    try repo.upsert(.{
        .client_order_id = "ab0011223344556677889900aabbccdd",
        .decision_id = "dec_001",
        .side = "buy",
        .qty = "0.00100000",
        .price = "100000.00000000",
        .status = "SUBMITTED",
        .created_ts = "t1",
        .updated_ts = "t1",
    });
    try repo.upsert(.{
        .client_order_id = "ab0011223344556677889900aabbccdd",
        .exchange_order_id = "okx-777",
        .decision_id = "dec_001",
        .side = "buy",
        .qty = "0.00100000",
        .price = "100000.00000000",
        .status = "FILLED",
        .created_ts = "t1",
        .updated_ts = "t2",
    });

    try testing.expectEqual(@as(i64, 1), try db.queryInt("SELECT COUNT(*) FROM orders"));
    var stmt = try db.prepare("SELECT status, exchange_order_id, created_ts FROM orders");
    defer stmt.finalize();
    try testing.expect(try stmt.step());
    try testing.expectEqualStrings("FILLED", stmt.columnText(0));
    try testing.expectEqualStrings("okx-777", stmt.columnText(1));
    try testing.expectEqualStrings("t1", stmt.columnText(2)); // created preserved

    var json_buf: [1024]u8 = undefined;
    const json = try repo.listRecentJson(&db, &json_buf, 10);
    try testing.expect(std.mem.indexOf(u8, json, "\"status\":\"FILLED\"") != null);
    try testing.expect(std.mem.indexOf(u8, json, "okx-777") != null);

    // Query-path upsert with empty exchange_order_id must not wipe ACK ordId.
    try repo.upsert(.{
        .client_order_id = "ab0011223344556677889900aabbccdd",
        .exchange_order_id = "",
        .decision_id = "dec_001",
        .side = "buy",
        .qty = "0.00100000",
        .price = "100001.5",
        .status = "FILLED",
        .created_ts = "t1",
        .updated_ts = "t3",
    });
    var stmt2 = try db.prepare("SELECT exchange_order_id, price FROM orders WHERE client_order_id = ?1");
    defer stmt2.finalize();
    try stmt2.bindText(1, "ab0011223344556677889900aabbccdd");
    try testing.expect(try stmt2.step());
    try testing.expectEqualStrings("okx-777", stmt2.columnText(0));
    try testing.expectEqualStrings("100001.5", stmt2.columnText(1));
}

test "fills idempotent, equity samples, agent runs and tool calls" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [512]u8 = undefined;
    const path = try tmpDbPath(&tmp, &buf);
    var db = try Db.open(path);
    defer db.close();

    var orders = try OrdersRepo.init(&db);
    defer orders.deinit();
    try orders.upsert(.{
        .client_order_id = "abff",
        .decision_id = "dec_9",
        .side = "sell",
        .qty = "1",
        .price = "1",
        .status = "LIVE",
        .created_ts = "t",
        .updated_ts = "t",
    });

    var fills = try FillsRepo.init(&db);
    defer fills.deinit();
    const fill = FillRow{
        .fill_id = "f1",
        .order_id = "abff",
        .price = "100000",
        .qty = "0.0005",
        .fee = "0.05",
        .ts = "t2",
    };
    try fills.append(fill);
    try fills.append(fill); // duplicate push from WS + REST poll → ignored
    try testing.expectEqual(@as(i64, 1), try db.queryInt("SELECT COUNT(*) FROM fills"));
    var fills_json_buf: [512]u8 = undefined;
    const fills_json = try fills.listRecentJson(&db, &fills_json_buf, 10);
    try testing.expect(std.mem.indexOf(u8, fills_json, "\"fill_id\":\"f1\"") != null);
    try testing.expect(std.mem.indexOf(u8, fills_json, "abff") != null);

    var equity = try EquityRepo.init(&db);
    defer equity.deinit();
    try equity.append(.{
        .ts = "2026-08-09T08:31:04.000Z",
        .interval = "1s",
        .equity = "99.5",
        .hwm = "100",
        .drawdown = "0.005",
        .cash = "50",
        .btc_value = "49.5",
    });
    var hwm_buf: [64]u8 = undefined;
    try testing.expectEqualStrings("100", try equity.latestHwm(&db, &hwm_buf));

    var runs = try AgentRunsRepo.init(&db);
    defer runs.deinit();
    try runs.start(.{
        .run_id = "run_1",
        .snapshot_version = 7,
        .model = "gpt-x",
        .prompt_hash = "sha256:p",
        .status = "running",
        .started_ts = "t3",
    });
    try runs.complete("run_1", "ok", "sha256:o", "t4");
    var stmt = try db.prepare("SELECT status, output_digest FROM agent_runs WHERE run_id='run_1'");
    defer stmt.finalize();
    try testing.expect(try stmt.step());
    try testing.expectEqualStrings("ok", stmt.columnText(0));

    var tools = try ToolCallsRepo.init(&db);
    defer tools.deinit();
    try tools.append(.{ .run_id = "run_1", .tool = "get_market_snapshot", .latency_ms = 12, .ts = "t3" });
    // FK enforced: unknown run rejected
    try testing.expectError(DbError.StepFailed, tools.append(.{ .run_id = "nope", .tool = "x", .ts = "t" }));

    var mems = try MemoriesRepo.init(&db);
    defer mems.deinit();
    try mems.append(.{
        .memory_id = "m1",
        .version = 1,
        .kind = "strategy",
        .status = "unverified",
        .confidence = 0.6,
        .evidence_count = 3,
        .content_json = "{\"text\":\"spread widens near funding\",\"tags\":[\"BTC\"]}",
        .created_ts = "t5",
    });
    try mems.append(.{
        .memory_id = "m1",
        .version = 2,
        .kind = "strategy",
        .status = "active",
        .confidence = 0.7,
        .evidence_count = 4,
        .content_json = "{\"text\":\"updated\",\"tags\":[\"BTC\"]}",
        .created_ts = "t6",
    });
    try testing.expectEqual(@as(i64, 2), try db.queryInt("SELECT COUNT(*) FROM memories"));
    var mem_json_buf: [1024]u8 = undefined;
    const mem_json = try mems.listLatestJson(&db, &mem_json_buf, 10);
    // Latest version only — one object, version 2.
    try testing.expect(std.mem.indexOf(u8, mem_json, "\"memory_id\":\"m1\"") != null);
    try testing.expect(std.mem.indexOf(u8, mem_json, "\"version\":2") != null);
    try testing.expect(std.mem.indexOf(u8, mem_json, "\"version\":1") == null);
}

test "dashboard equity buffer holds the full 240-sample window" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [512]u8 = undefined;
    const path = try tmpDbPath(&tmp, &path_buf);
    var db = try Db.open(path);
    defer db.close();
    var repo = try EquityRepo.init(&db);
    defer repo.deinit();

    for (0..240) |i| {
        var ts_buf: [40]u8 = undefined;
        const ts = try std.fmt.bufPrint(&ts_buf, "2026-08-09T{d:0>2}:{d:0>2}:00.000Z", .{ 8 + i / 60, i % 60 });
        try repo.append(.{
            .ts = ts,
            .interval = "1m",
            .equity = "12345678901234",
            .hwm = "12345678901234",
            .drawdown = "12345678901234",
            .cash = "12345678901234",
            .btc_value = "12345678901234",
            .bid_price = "12345678901234",
            .capital_flow = "12345678901234",
        });
    }

    var json_buf: [@import("../web/cache.zig").EQUITY_JSON_BUFFER_BYTES]u8 = undefined;
    const json = try repo.listRecentJson(&db, &json_buf, 240);
    const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, json, .{});
    defer parsed.deinit();
    try testing.expectEqual(@as(usize, 240), parsed.value.array.items.len);
    try testing.expect(json.len > 49_152); // would not fit the former 48KiB buffer
}

test "listProblemsJson joins failure classes and skips ok runs" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [512]u8 = undefined;
    const path = try tmpDbPath(&tmp, &path_buf);
    var db = try Db.open(path);
    defer db.close();
    var runs = try AgentRunsRepo.init(&db);
    defer runs.deinit();
    var events = try EventsRepo.init(&db);
    defer events.deinit();

    const specs = [_]struct { id: []const u8, status: []const u8, ts: []const u8 }{
        .{ .id = "run_ok", .status = "ok", .ts = "2026-09-01T00:00:00.000Z" },
        .{ .id = "run_llm", .status = "error_llm", .ts = "2026-09-02T00:00:00.000Z" },
        .{ .id = "run_bad", .status = "invalid_proposal", .ts = "2026-09-03T00:00:00.000Z" },
        .{ .id = "run_lost", .status = "error_llm", .ts = "2026-09-04T00:00:00.000Z" },
        .{ .id = "run_stale", .status = "stale_proposal", .ts = "2026-09-05T00:00:00.000Z" },
    };
    for (specs) |sp| {
        try runs.start(.{ .run_id = sp.id, .snapshot_version = 1, .model = "m", .prompt_hash = "h", .status = "running", .started_ts = sp.ts });
        try runs.complete(sp.id, sp.status, "o", sp.ts);
    }
    try runs.start(.{ .run_id = "run_open", .snapshot_version = 1, .model = "m", .prompt_hash = "h", .status = "running", .started_ts = "2026-09-06T00:00:00.000Z" });
    try events.append(.{
        .event_id = "e1",
        .ts = "2026-09-02T00:00:01.000Z",
        .type = "AGENT_LLM_FAILED",
        .source = "agent",
        .severity = "WARN",
        .correlation_id = "",
        .state_version = 1,
        .payload_json = "{\"run_id\":\"run_llm\",\"model\":\"m\",\"error\":\"timeout\",\"degraded\":false}",
    });
    try events.append(.{
        .event_id = "e2",
        .ts = "2026-09-03T00:00:01.000Z",
        .type = "AGENT_INVALID_PROPOSAL",
        .source = "agent",
        .severity = "WARN",
        .correlation_id = "",
        .state_version = 1,
        .payload_json = "{\"run_id\":\"run_bad\",\"reason\":\"MalformedJson\"}",
    });

    var out: [4096]u8 = undefined;
    const json = try runs.listProblemsJson(&db, &out, 50);
    const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, json, .{});
    defer parsed.deinit();
    const items = parsed.value.array.items;
    try testing.expectEqual(@as(usize, 5), items.len); // run_ok excluded
    // Newest first, with joined / fallback classes.
    try testing.expectEqualStrings("run_open", items[0].object.get("run_id").?.string);
    try testing.expectEqualStrings("unfinished", items[0].object.get("error_class").?.string);
    try testing.expectEqualStrings("stale_proposal", items[1].object.get("error_class").?.string);
    try testing.expectEqualStrings("unclassified", items[2].object.get("error_class").?.string);
    try testing.expectEqualStrings("MalformedJson", items[3].object.get("error_class").?.string);
    try testing.expectEqualStrings("timeout", items[4].object.get("error_class").?.string);

    // A full buffer drops whole rows instead of emitting broken JSON.
    var tiny: [400]u8 = undefined;
    const clipped = try runs.listProblemsJson(&db, &tiny, 50);
    const p2 = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, clipped, .{});
    defer p2.deinit();
    try testing.expect(p2.value.array.items.len < 5);
}

test "listLongJson buckets by 4h then by day and fits the cache buffer" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [512]u8 = undefined;
    const path = try tmpDbPath(&tmp, &path_buf);
    var db = try Db.open(path);
    defer db.close();
    var repo = try EquityRepo.init(&db);
    defer repo.deinit();

    const now_ms: i64 = 1_790_000_000_000;
    const day_ms: i64 = 24 * std.time.ms_per_hour;
    // Densest case: one 1m sample per bucket across the whole horizon, with
    // maximum-width values, plus a second sample in the newest 4h bucket.
    var t = now_ms - 299 * day_ms;
    while (t < now_ms - 10 * 60_000) : (t += if (t < now_ms - 14 * day_ms) day_ms else 4 * std.time.ms_per_hour) {
        var ts_buf: [40]u8 = undefined;
        const ts = try clock.formatRfc3339Ms(t, &ts_buf);
        try repo.append(.{
            .ts = ts,
            .interval = "1m",
            .equity = "12345678901234",
            .hwm = "12345678901234",
            .drawdown = "12345678901234",
            .cash = "12345678901234",
            .btc_value = "12345678901234",
            .bid_price = "12345678901234",
            .bh_equity = "12345678901234",
            .capital_flow = "12345678901234",
        });
    }
    var small_ts: [40]u8 = undefined;
    try repo.append(.{ .ts = try clock.formatRfc3339Ms(now_ms - 60_000, &small_ts), .interval = "1m", .equity = "90", .hwm = "100", .drawdown = "0.1", .cash = "0", .btc_value = "90", .bid_price = "1", .bh_equity = "100" });
    var one_s: [40]u8 = undefined;
    try repo.append(.{ .ts = try clock.formatRfc3339Ms(now_ms - 30_000, &one_s), .interval = "1s", .equity = "1", .hwm = "1", .drawdown = "0", .cash = "0", .btc_value = "1" });

    var out: [128 * 1024]u8 = undefined;
    const json = try repo.listLongJson(&db, &out, now_ms);
    const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, json, .{});
    defer parsed.deinit();
    const items = parsed.value.array.items;
    try testing.expect(items.len > 300 and items.len < 400);
    try testing.expectEqual(@as(i64, 24 * std.time.ms_per_hour), items[0].object.get("bucket_ms").?.integer);
    const last = items[items.len - 1].object;
    try testing.expectEqual(@as(i64, 4 * std.time.ms_per_hour), last.get("bucket_ms").?.integer);
    // 1s rows are ignored; the bucket low/high span the bucket's 1m samples.
    try testing.expectEqualStrings("90", last.get("equity").?.string);
    try testing.expect(std.mem.startsWith(u8, last.get("low").?.string, "90.0"));
    try testing.expect(json.len < out.len);
}

test "memory recreated after index eviction continues durable versions" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [512]u8 = undefined;
    const path = try tmpDbPath(&tmp, &buf);
    var db = try Db.open(path);
    defer db.close();
    var repo = try MemoriesRepo.init(&db);
    defer repo.deinit();
    const row = MemoryRow{
        .memory_id = "PR_short",
        .version = 1,
        .kind = "reflection",
        .content_json = "{\"summary\":\"synthetic observation\"}",
        .created_ts = "2026-01-01T00:00:00.000Z",
    };
    try repo.append(row);
    // A fresh index would attempt v1 again. Audit history remains append-only.
    try testing.expectEqual(@as(i64, 2), try repo.appendNext(row));
    try testing.expectEqual(@as(i64, 3), try repo.appendNext(row));
    try testing.expectEqual(@as(i64, 3), try db.queryInt("SELECT COUNT(*) FROM memories"));
    try testing.expectEqual(@as(i64, 1), try db.queryInt("SELECT COUNT(*) FROM memories WHERE version=1"));
}

test "events compact context order and sqlite backup" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [512]u8 = undefined;
    const path = try tmpDbPath(&tmp, &buf);
    var db = try Db.open(path);
    defer db.close();

    var events = try EventsRepo.init(&db);
    defer events.deinit();
    try events.append(.{ .event_id = "e1", .ts = "t1", .type = "A", .source = "core", .severity = "INFO", .state_version = 1, .payload_json = "{}" });
    try events.append(.{ .event_id = "e2", .ts = "t2", .type = "B", .source = "core", .severity = "WARN", .state_version = 2, .payload_json = "{}" });
    try events.append(.{ .event_id = "e3", .ts = "t3", .type = "C", .source = "core", .severity = "DEBUG", .state_version = 3, .payload_json = "{}" });

    var backing: [1024]u8 = undefined;
    var ptrs: [8][]const u8 = undefined;
    const n = try events.listCompactForContext(&db, &backing, &ptrs);
    // DEBUG filtered out; oldest-first among INFO/WARN
    try testing.expectEqual(@as(usize, 2), n);
    try testing.expect(std.mem.indexOf(u8, ptrs[0], "\"type\":\"A\"") != null);
    try testing.expect(std.mem.indexOf(u8, ptrs[1], "\"type\":\"B\"") != null);

    var bak_buf: [512:0]u8 = undefined;
    const bak = try std.fmt.bufPrintZ(&bak_buf, "{s}.bak", .{path});
    try backupToPath(&db, bak);
    var bak_db = try Db.open(bak);
    defer bak_db.close();
    try testing.expectEqual(@as(i64, 3), try bak_db.queryInt("SELECT COUNT(*) FROM events"));
}

test "self-review queries: proposals, fills join, equity marks" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [512]u8 = undefined;
    const path = try tmpDbPath(&tmp, &buf);
    var db = try Db.open(path);
    defer db.close();

    var events = try EventsRepo.init(&db);
    defer events.deinit();
    try events.append(.{ .event_id = "e1", .ts = "2026-08-13T10:00:00.000Z", .type = "AGENT_PROPOSAL_OK", .source = "agent", .severity = "INFO", .state_version = 1, .payload_json = "{\"decision_id\":\"dec_a\",\"action\":\"HOLD\"}" });
    try events.append(.{ .event_id = "e2", .ts = "2026-08-13T11:00:00.000Z", .type = "AGENT_TRIGGER", .source = "core", .severity = "DEBUG", .state_version = 2, .payload_json = "{}" });
    try events.append(.{ .event_id = "e3", .ts = "2026-08-13T12:00:00.000Z", .type = "AGENT_PROPOSAL_OK", .source = "agent", .severity = "INFO", .state_version = 3, .payload_json = "{\"decision_id\":\"dec_b\",\"action\":\"REBALANCE\"}" });

    var prop_backing: [2048]u8 = undefined;
    var prop_rows: [4]EventsRepo.ProposalRow = undefined;
    const pn = try events.listProposalsForContext(&db, &prop_backing, &prop_rows);
    // Only AGENT_PROPOSAL_OK rows, oldest first.
    try testing.expectEqual(@as(usize, 2), pn);
    try testing.expect(std.mem.indexOf(u8, prop_rows[0].payload, "dec_a") != null);
    try testing.expect(std.mem.indexOf(u8, prop_rows[1].payload, "dec_b") != null);
    try testing.expectEqualStrings("2026-08-13T10:00:00.000Z", prop_rows[0].ts);

    var orders = try OrdersRepo.init(&db);
    defer orders.deinit();
    try orders.upsert(.{
        .client_order_id = "ab01",
        .decision_id = "dec_b",
        .side = "buy",
        .qty = "0.0001",
        .price = "64000",
        .status = "FILLED",
        .created_ts = "2026-08-13T12:01:00.000Z",
        .updated_ts = "2026-08-13T12:01:05.000Z",
    });
    var fills = try FillsRepo.init(&db);
    defer fills.deinit();
    try fills.append(.{ .fill_id = "f1", .order_id = "ab01", .price = "64000", .qty = "0.0001", .fee = "0.006", .ts = "2026-08-13T12:01:05.000Z" });
    try orders.upsert(.{
        .client_order_id = "ab00",
        .decision_id = "dec_a",
        .side = "sell",
        .qty = "0.0002",
        .price = "63000",
        .status = "FILLED",
        .created_ts = "2026-08-13T09:00:00.000Z",
        .updated_ts = "2026-08-13T09:00:05.000Z",
    });
    try fills.append(.{ .fill_id = "f0", .order_id = "ab00", .price = "63000", .qty = "0.0002", .fee = "0.01", .ts = "2026-08-13T09:00:00.000Z" });

    var fill_backing: [1024]u8 = undefined;
    var fill_ptrs: [4][]const u8 = undefined;
    const fn_ = try fills.listCompactForContext(&db, &fill_backing, &fill_ptrs, 64640);
    try testing.expectEqual(@as(usize, 2), fn_);
    // Oldest first; each row carries side + decision_id from the joined order.
    try testing.expect(std.mem.indexOf(u8, fill_ptrs[0], "\"side\":\"sell\"") != null);
    try testing.expect(std.mem.indexOf(u8, fill_ptrs[0], "\"decision_id\":\"dec_a\"") != null);
    try testing.expect(std.mem.indexOf(u8, fill_ptrs[1], "\"side\":\"buy\"") != null);
    try testing.expect(std.mem.indexOf(u8, fill_ptrs[1], "\"decision_id\":\"dec_b\"") != null);
    // Marked at 64640: the 63000 sell cost 260 bps, the 64000 buy earned 100.
    try testing.expect(std.mem.indexOf(u8, fill_ptrs[0], "\"vs_now_bps\":-260") != null);
    try testing.expect(std.mem.indexOf(u8, fill_ptrs[1], "\"vs_now_bps\":100") != null);
    // No mark, no counterfactual.
    _ = try fills.listCompactForContext(&db, &fill_backing, &fill_ptrs, 0);
    try testing.expect(std.mem.indexOf(u8, fill_ptrs[0], "vs_now_bps") == null);
    const parsed_fill = try std.json.parseFromSlice(std.json.Value, testing.allocator, fill_ptrs[1], .{});
    parsed_fill.deinit();

    var equity = try EquityRepo.init(&db);
    defer equity.deinit();
    try equity.append(.{ .ts = "2026-08-13T08:00:00.000Z", .interval = "1m", .equity = "99.0", .hwm = "100", .drawdown = "0.01", .cash = "50", .btc_value = "49" });
    try equity.append(.{ .ts = "2026-08-13T11:30:00.000Z", .interval = "1m", .equity = "99.7", .hwm = "100", .drawdown = "0.003", .cash = "50", .btc_value = "49.7" });

    var mark_buf: [128]u8 = undefined;
    const mark = try equity.equityMarkJson(&db, "1h", "2026-08-13T11:45:00.000Z", &mark_buf);
    try testing.expect(std.mem.indexOf(u8, mark, "\"ago\":\"1h\"") != null);
    try testing.expect(std.mem.indexOf(u8, mark, "\"equity\":\"99.7\"") != null);

    // Hourly marks: last sample per hour, oldest first, unmarked rows skipped.
    try equity.append(.{ .ts = "2026-08-13T12:10:00.000Z", .interval = "1m", .equity = "100", .hwm = "100", .drawdown = "0", .cash = "50", .btc_value = "50", .bid_price = "64000" });
    try equity.append(.{ .ts = "2026-08-13T12:50:00.000Z", .interval = "1m", .equity = "101", .hwm = "101", .drawdown = "0", .cash = "50", .btc_value = "51", .bid_price = "65280" });
    try equity.append(.{ .ts = "2026-08-13T13:05:00.000Z", .interval = "1m", .equity = "101", .hwm = "101", .drawdown = "0", .cash = "20", .btc_value = "81", .bid_price = "65300" });
    var hourly: [8]HourlyMark = undefined;
    const hn = try equity.listHourlyMarksAsc(&db, "2026-08-13T00:00:00.000Z", &hourly);
    try testing.expectEqual(@as(usize, 2), hn);
    try testing.expectApproxEqAbs(@as(f64, 65280), hourly[0].price, 1e-9);
    try testing.expectApproxEqAbs(@as(f64, 51), hourly[0].btc_value, 1e-9);
    try testing.expectApproxEqAbs(@as(f64, 81), hourly[1].btc_value, 1e-9);
    try testing.expect(hourly[0].ts_ms < hourly[1].ts_ms);
    // Cutoff before any sample → NotFound.
    var mark_buf2: [128]u8 = undefined;
    try testing.expectError(DbError.NotFound, equity.equityMarkJson(&db, "7d", "2026-08-13T07:00:00.000Z", &mark_buf2));
}

test "review chats append, list, transcript and count" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [512]u8 = undefined;
    const path = try tmpDbPath(&tmp, &buf);
    var db = try Db.open(path);
    defer db.close();

    var repo = try ReviewChatsRepo.init(&db);
    defer repo.deinit();

    try repo.append(.{
        .decision_id = "dec_1",
        .anchor_ts = "2026-08-14T03:26:41.212Z",
        .role = "user",
        .content = "当时为什么 HOLD？\n有\"引号\"",
        .created_ts = "2026-08-14T04:00:00.000Z",
    });
    try repo.append(.{
        .decision_id = "dec_1",
        .anchor_ts = "2026-08-14T03:26:41.212Z",
        .role = "assistant",
        .content = "基于负基差与卖压占优。",
        .model = "test-model",
        .created_ts = "2026-08-14T04:00:10.000Z",
    });
    try repo.append(.{
        .decision_id = "dec_2",
        .role = "user",
        .content = "另一个决策",
        .created_ts = "2026-08-14T05:00:00.000Z",
    });

    try testing.expectEqual(@as(i64, 2), try repo.countForDecision(&db, "dec_1"));
    try testing.expectEqual(@as(i64, 0), try repo.countForDecision(&db, "dec_x"));

    var out: [4096]u8 = undefined;
    const j = try repo.listRecentJson(&db, &out, 10);
    // Newest first; quotes and newlines escaped.
    try testing.expect(std.mem.indexOf(u8, j, "\"decision_id\":\"dec_2\"") != null);
    try testing.expect(std.mem.indexOf(u8, j, "\\\"引号\\\"") != null);
    try testing.expect(std.mem.indexOf(u8, j, "\\n") != null);
    try testing.expect(std.mem.indexOf(u8, j, "\"model\":\"test-model\"") != null);
    // Valid JSON array
    var parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, j, .{});
    defer parsed.deinit();
    try testing.expectEqual(@as(usize, 3), parsed.value.array.items.len);

    var tr_buf: [1024]u8 = undefined;
    const tr = try repo.transcriptTail(&db, &tr_buf, "dec_1", 8);
    // Oldest first, role-prefixed lines.
    try testing.expect(std.mem.startsWith(u8, tr, "user: "));
    try testing.expect(std.mem.indexOf(u8, tr, "assistant: 基于负基差") != null);
}

test "events window query filters by ts range" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [512]u8 = undefined;
    const path = try tmpDbPath(&tmp, &buf);
    var db = try Db.open(path);
    defer db.close();

    var repo = try EventsRepo.init(&db);
    defer repo.deinit();
    try repo.append(.{ .event_id = "e1", .ts = "2026-08-14T02:00:00.000Z", .type = "MARKET_TICK", .source = "t", .severity = "INFO" });
    try repo.append(.{ .event_id = "e2", .ts = "2026-08-14T03:00:00.000Z", .type = "AGENT_PROPOSAL_OK", .source = "agent", .severity = "INFO", .payload_json = "{\"decision_id\":\"dec_9\",\"action\":\"HOLD\"}" });
    try repo.append(.{ .event_id = "e3", .ts = "2026-08-14T04:00:00.000Z", .type = "MARKET_TICK", .source = "t", .severity = "INFO" });

    var out: [2048]u8 = undefined;
    const j = try repo.listWindowJson(&db, &out, "2026-08-14T02:30:00.000Z", "2026-08-14T03:30:00.000Z", 10);
    try testing.expect(std.mem.indexOf(u8, j, "\"event_id\":\"e2\"") != null);
    try testing.expect(std.mem.indexOf(u8, j, "\"event_id\":\"e1\"") == null);
    try testing.expect(std.mem.indexOf(u8, j, "\"event_id\":\"e3\"") == null);

    var pl_buf: [512]u8 = undefined;
    const pl = try repo.proposalPayloadByDecision(&db, &pl_buf, "dec_9");
    try testing.expect(pl != null);
    try testing.expect(std.mem.indexOf(u8, pl.?, "\"action\":\"HOLD\"") != null);
    try testing.expect((try repo.proposalPayloadByDecision(&db, &pl_buf, "dec_none")) == null);
}

test "runtime_kv put/get round-trip and overwrite" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [512]u8 = undefined;
    const path = try tmpDbPath(&tmp, &buf);

    var db = try Db.open(path);
    defer db.close();
    var kv = try KvRepo.init(&db);
    defer kv.deinit();

    var out: [128]u8 = undefined;
    try testing.expect(kv.get("shadow_bh", &out) == null);

    try kv.put("shadow_bh", "v1|403.2|68624.9|0.00586|0.001", "2026-08-19T16:00:00.000Z");
    const v = kv.get("shadow_bh", &out).?;
    try testing.expectEqualStrings("v1|403.2|68624.9|0.00586|0.001", v);

    // Overwrite wins; unrelated key stays missing.
    try kv.put("shadow_bh", "v1|500|70000|0.007|0.001", "2026-08-19T17:00:00.000Z");
    const v2 = kv.get("shadow_bh", &out).?;
    try testing.expectEqualStrings("v1|500|70000|0.007|0.001", v2);
    try testing.expect(kv.get("other", &out) == null);

    // Value larger than out buffer fails closed.
    var tiny: [4]u8 = undefined;
    try testing.expect(kv.get("shadow_bh", &tiny) == null);
}

test "capital flows persist and produce a flow-adjusted window return" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [512]u8 = undefined;
    const db_path = try tmpDbPath(&tmp, &path_buf);

    var db = try Db.open(db_path);
    defer db.close();
    var repo = try CapitalFlowsRepo.init(&db);
    defer repo.deinit();
    var equity = try EquityRepo.init(&db);
    defer equity.deinit();
    try equity.append(.{
        .ts = "2026-08-24T00:00:00.000Z",
        .interval = "1m",
        .equity = "100",
        .hwm = "100",
        .drawdown = "0",
        .cash = "100",
        .btc_value = "0",
    });

    try repo.append(.{
        .flow_id = "flow_1",
        .ts = "2026-08-24T01:00:00.000Z",
        .direction = "deposit",
        .cash_delta = "50",
        .btc_delta = "0",
        .quote_value = "50",
        .equity_before = "100",
        .equity_after = "150",
    });

    const summary = try repo.summarizeWindow(
        &db,
        "2026-08-24T00:00:00.000Z",
        "2026-08-24T02:00:00.000Z",
        dec.Decimal.parse("100") catch unreachable,
        dec.Decimal.parse("160") catch unreachable,
    );
    try std.testing.expectEqual(@as(i64, 1), summary.count);
    try std.testing.expect(summary.net_flow.eql(dec.Decimal.fromInt(50)));
    try std.testing.expect(summary.adjusted_return.eql(dec.Decimal.parse("0.08") catch unreachable));
    const pending = try repo.netSinceLastEquitySample(&db, "2026-08-24T02:00:00.000Z");
    try std.testing.expect(pending.eql(dec.Decimal.fromInt(50)));
    try equity.append(.{
        .ts = "2026-08-24T02:00:00.000Z",
        .interval = "1m",
        .equity = "160",
        .hwm = "160",
        .drawdown = "0",
        .cash = "160",
        .btc_value = "0",
        .capital_flow = "50",
    });
    const repeated = try repo.netSinceLastEquitySample(&db, "2026-08-24T02:00:00.000Z");
    try std.testing.expect(repeated.eql(dec.Decimal.fromInt(50)));

    var backing: [512]u8 = undefined;
    var ptrs: [4][]const u8 = undefined;
    const n = try repo.listForContext(&db, &backing, &ptrs);
    try std.testing.expectEqual(@as(usize, 1), n);
    try std.testing.expect(std.mem.indexOf(u8, ptrs[0], "\"direction\":\"deposit\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, ptrs[0], "\"quote_value\":\"50\"") != null);
}

test "periodic reviews append, list, cycle cursor and summary tail" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [512]u8 = undefined;
    const path = try tmpDbPath(&tmp, &buf);

    var db = try Db.open(path);
    defer db.close();
    var repo = try PeriodicReviewsRepo.init(&db);
    defer repo.deinit();

    var cursor: [64]u8 = undefined;
    try testing.expect((try repo.latestTsForCycle(&db, &cursor, "short")) == null);

    try repo.append(.{
        .review_id = "pr_short_1",
        .cycle = "short",
        .ts = "2026-08-20T00:00:00.000Z",
        .window_from = "2026-08-19T16:00:00.000Z",
        .window_to = "2026-08-20T00:00:00.000Z",
        .status = "ok",
        .summary = "10 次 HOLD，超额 -0.5%\n第二行",
        .memory_id = "PR_short_20260820T00",
        .ops_applied = 2,
        .model = "gpt-x",
        .report_json = "{\"cycle\":\"short\",\"facts\":{\"proposals\":12}}",
    });
    try repo.append(.{
        .review_id = "pr_short_2",
        .cycle = "short",
        .ts = "2026-08-20T08:00:00.000Z",
        .status = "degraded",
        .summary = "无 LLM，仅记录事实",
        .report_json = "{\"cycle\":\"short\"}",
    });
    try repo.append(.{
        .review_id = "pr_long_1",
        .cycle = "long",
        .ts = "2026-08-20T09:00:00.000Z",
        .status = "ok",
        .summary = "周度：策略仍未跑赢买入持有",
        .report_json = "{\"cycle\":\"long\"}",
    });

    // Unique review_id is enforced (a retry cannot duplicate a report).
    try testing.expectError(
        DbError.StepFailed,
        repo.append(.{ .review_id = "pr_short_1", .cycle = "short", .ts = "x", .status = "ok", .report_json = "{}" }),
    );

    const short_cursor = (try repo.latestTsForCycle(&db, &cursor, "short")).?;
    try testing.expectEqualStrings("2026-08-20T08:00:00.000Z", short_cursor);
    var cursor2: [64]u8 = undefined;
    const long_cursor = (try repo.latestTsForCycle(&db, &cursor2, "long")).?;
    try testing.expectEqualStrings("2026-08-20T09:00:00.000Z", long_cursor);

    try testing.expectEqual(@as(i64, 2), try repo.countInWindow(&db, "short", "2026-08-19T00:00:00.000Z", "2026-08-21T00:00:00.000Z"));
    try testing.expectEqual(@as(i64, 1), try repo.countInWindow(&db, "short", "2026-08-20T04:00:00.000Z", "2026-08-21T00:00:00.000Z"));

    var tail_buf: [1024]u8 = undefined;
    const tail = try repo.summaryTail(&db, &tail_buf, "short", "2026-08-19T00:00:00.000Z", 10);
    try testing.expect(std.mem.indexOf(u8, tail, "[short]") != null);
    try testing.expect(std.mem.indexOf(u8, tail, "无 LLM") != null);

    var list_buf: [4096]u8 = undefined;
    const json = try repo.listRecentJson(&db, &list_buf, 10);
    try testing.expect(std.mem.startsWith(u8, json, "[{"));
    try testing.expect(std.mem.endsWith(u8, json, "}]"));
    // Newest first; raw report embedded; summary newlines escaped.
    try testing.expect(std.mem.indexOf(u8, json, "\"review_id\":\"pr_long_1\"") != null);
    try testing.expect(std.mem.indexOf(u8, json, "\"report\":{\"cycle\":\"short\",\"facts\":{\"proposals\":12}}") != null);
    try testing.expect(std.mem.indexOf(u8, json, "\\n第二行") != null);
    var parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, json, .{});
    defer parsed.deinit();
    try testing.expectEqual(@as(usize, 3), parsed.value.array.items.len);
}

fn fillIntelItem(item: *intel.Item, id: []const u8, as_of: i64) void {
    item.kind = .macro;
    item.conf_milles = 620;
    item.as_of_ms = as_of;
    item.expires_ms = as_of + 7 * 86_400_000;
    const src = "collector.macro";
    const inst = "BTC-USDT";
    const hl = "US spot BTC ETF saw net inflows";
    const body = "Issuers reported a second consecutive session of net creations.";
    const nonce = "0123456789abcdef0123456789abcdef";
    const claims = "[{\"text\":\"ETF creations continued\",\"polarity\":\"bull\"}]";
    const n = @min(id.len, item.id_buf.len);
    @memcpy(item.id_buf[0..n], id[0..n]);
    item.id_len = n;
    @memcpy(item.source_buf[0..src.len], src);
    item.source_len = src.len;
    @memcpy(item.instrument_buf[0..inst.len], inst);
    item.instrument_len = inst.len;
    @memcpy(item.headline_buf[0..hl.len], hl);
    item.headline_len = hl.len;
    @memcpy(item.body_buf[0..body.len], body);
    item.body_len = body.len;
    @memcpy(item.nonce_buf[0..nonce.len], nonce);
    item.nonce_len = nonce.len;
    @memcpy(item.claims_json_buf[0..claims.len], claims);
    item.claims_json_len = claims.len;
    @memcpy(item.tags_json_buf[0..2], "[]");
    item.tags_json_len = 2;
    @memcpy(item.refs_json_buf[0..2], "[]");
    item.refs_json_len = 2;
    intel.computeDedup(item);
}

test "intel repo appends, dedups, and lists without signature" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [512]u8 = undefined;
    const path = try tmpDbPath(&tmp, &path_buf);
    var db = try Db.open(path);
    defer db.close();
    var repo = try IntelRepo.init(&db);
    defer repo.deinit();

    const as_of: i64 = 1_700_000_000_000;
    var item = intel.Item{};
    fillIntelItem(&item, "intel_db_test_01", as_of);
    try intel.signItem(intel.test_hmac_key, &item);

    const first = try repo.append(&item, as_of + 1_000);
    try testing.expect(!first.duplicate);
    const second = try repo.append(&item, as_of + 2_000);
    try testing.expect(second.duplicate);

    var other = item;
    const id2 = "intel_db_test_02";
    @memcpy(other.id_buf[0..id2.len], id2);
    other.id_len = id2.len;
    const third = try repo.append(&other, as_of + 3_000);
    try testing.expect(third.duplicate);

    var out: [8192]u8 = undefined;
    const json = try repo.listRecentJson(&db, &out, as_of + 1_000, 10);
    try testing.expect(std.mem.indexOf(u8, json, "\"id\":\"intel_db_test_01\"") != null);
    try testing.expect(std.mem.indexOf(u8, json, "\"signature\"") == null);
    try testing.expect(std.mem.indexOf(u8, json, "\"nonce\"") == null);
    try testing.expect(std.mem.indexOf(u8, json, item.signature()) == null);

    var backing: [8192]u8 = undefined;
    var ptrs: [8][]const u8 = undefined;
    const n = try repo.listForContext(&db, as_of + 1_000, &backing, &ptrs);
    try testing.expectEqual(@as(usize, 1), n);
    try testing.expect(std.mem.indexOf(u8, ptrs[0], "intel_db_test_01") != null);
    try testing.expect(std.mem.indexOf(u8, ptrs[0], "\"untrusted\":true") != null);
}

test "operator hints are stored, filtered by active window and instrument, capped at 3 newest, and excluded from intel list" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [512]u8 = undefined;
    const path = try tmpDbPath(&tmp, &path_buf);
    var db = try Db.open(path);
    defer db.close();
    var repo = try IntelRepo.init(&db);
    defer repo.deinit();

    const now: i64 = 1_700_000_000_000;
    const hour: i64 = 3_600_000;

    // 4 active BTC-USDT operator hints (should keep only newest 3) + 1 expired + 1 future + 1 other instrument
    const specs = [_]struct { id: []const u8, hl: []const u8, inst: []const u8, as_of: i64, exp: i64 }{
        .{ .id = "intel_op_01", .hl = "Operator hint number one", .inst = "BTC-USDT", .as_of = now - 4 * hour, .exp = now + 20 * hour },
        .{ .id = "intel_op_02", .hl = "Operator hint number two", .inst = "BTC-USDT", .as_of = now - 3 * hour, .exp = now + 20 * hour },
        .{ .id = "intel_op_03", .hl = "Operator hint number three", .inst = "BTC-USDT", .as_of = now - 2 * hour, .exp = now + 20 * hour },
        .{ .id = "intel_op_04", .hl = "Operator hint number four", .inst = "BTC-USDT", .as_of = now - 1 * hour, .exp = now + 20 * hour },
        .{ .id = "intel_op_exp", .hl = "Expired operator hint now", .inst = "BTC-USDT", .as_of = now - 5 * hour, .exp = now },
        .{ .id = "intel_op_fut", .hl = "Future operator hint soon", .inst = "BTC-USDT", .as_of = now + 1000, .exp = now + 24 * hour },
        .{ .id = "intel_op_eth", .hl = "Other instrument ETH hint", .inst = "ETH-USDT", .as_of = now - 500, .exp = now + 24 * hour },
    };
    for (specs, 0..) |sp, idx| {
        var it = intel.Item{
            .kind = .operator_hint,
            .conf_milles = 700,
            .as_of_ms = sp.as_of,
            .expires_ms = sp.exp,
        };
        @memcpy(it.id_buf[0..sp.id.len], sp.id);
        it.id_len = sp.id.len;
        const src = "operator.mcp";
        @memcpy(it.source_buf[0..src.len], src);
        it.source_len = src.len;
        @memcpy(it.instrument_buf[0..sp.inst.len], sp.inst);
        it.instrument_len = sp.inst.len;
        @memcpy(it.headline_buf[0..sp.hl.len], sp.hl);
        it.headline_len = sp.hl.len;
        const body = "Reference-only operator market color.";
        @memcpy(it.body_buf[0..body.len], body);
        it.body_len = body.len;
        const nonce = "0123456789abcdef0123456789abcdef";
        @memcpy(it.nonce_buf[0..nonce.len], nonce);
        it.nonce_len = nonce.len;
        const claims = "[{\"text\":\"Desk view\",\"polarity\":\"bull\"}]";
        @memcpy(it.claims_json_buf[0..claims.len], claims);
        it.claims_json_len = claims.len;
        @memcpy(it.tags_json_buf[0..2], "[]");
        it.tags_json_len = 2;
        @memcpy(it.refs_json_buf[0..2], "[]");
        it.refs_json_len = 2;
        intel.computeDedup(&it);
        try intel.signItem(intel.test_operator_hint_hmac_key, &it);
        const ins = try repo.append(&it, now - 10_000 + @as(i64, @intCast(idx)));
        try testing.expect(!ins.duplicate);
    }

    // External ranked intel list must exclude all operator hints.
    var intel_backing: [8192]u8 = undefined;
    var intel_ptrs: [8][]const u8 = undefined;
    const intel_n = try repo.listForContext(&db, now, &intel_backing, &intel_ptrs);
    try testing.expectEqual(@as(usize, 0), intel_n);

    // Operator hints list returns newest 3 active BTC-USDT hints only.
    var hint_backing: [8192]u8 = undefined;
    var hint_ptrs: [3][]const u8 = undefined;
    var id_ptrs: [3][]const u8 = undefined;
    const hint_n = try repo.listOperatorHintsForContext(&db, now, "BTC-USDT", &hint_backing, &hint_ptrs, &id_ptrs);
    try testing.expectEqual(@as(usize, 3), hint_n);
    try testing.expectEqualStrings("intel_op_04", id_ptrs[0]);
    try testing.expectEqualStrings("intel_op_03", id_ptrs[1]);
    try testing.expectEqualStrings("intel_op_02", id_ptrs[2]);
    try testing.expect(std.mem.indexOf(u8, hint_ptrs[0], intel.operator_hint_label) != null);
}

fn testOrder(client_id: []const u8, status: []const u8) OrderRow {
    return .{
        .client_order_id = client_id,
        .decision_id = "dec_t",
        .side = "buy",
        .qty = "0.001",
        .price = "market",
        .status = status,
        .created_ts = "2026-01-01T00:00:00.000Z",
        .updated_ts = "2026-01-01T00:00:00.000Z",
    };
}

test "orders upsert never regresses a terminal order to a live status" {
    var db = try Db.open(":memory:");
    defer db.close();
    var orders = try OrdersRepo.init(&db);
    defer orders.deinit();
    try orders.upsert(testOrder("abterm", "PLANNED"));
    try orders.upsert(testOrder("abterm", "FILLED"));
    try orders.upsert(testOrder("abterm", "UNKNOWN")); // late/stale writer
    var stmt = try db.prepare("SELECT status FROM orders WHERE client_order_id = 'abterm'");
    defer stmt.finalize();
    try testing.expect(try stmt.step());
    try testing.expectEqualStrings("FILLED", stmt.columnText(0));
}

test "orders listNonTerminal returns only orders that may still be on the book" {
    var db = try Db.open(":memory:");
    defer db.close();
    var orders = try OrdersRepo.init(&db);
    defer orders.deinit();
    try orders.upsert(testOrder("abplan", "PLANNED"));
    try orders.upsert(testOrder("abunk", "UNKNOWN"));
    try orders.upsert(testOrder("abpart", "PARTIAL"));
    try orders.upsert(testOrder("abdone", "FILLED"));
    try orders.upsert(testOrder("abcanc", "CANCELED"));
    try orders.upsert(testOrder("abrej", "REJECTED"));
    var rows: [8]OpenOrderRow = undefined;
    const n = try orders.listNonTerminal(&db, &rows);
    try testing.expectEqual(@as(usize, 3), n);
    var seen_plan = false;
    for (rows[0..n]) |r| {
        if (std.mem.eql(u8, r.client_order_id.get(), "abplan")) {
            seen_plan = true;
            try testing.expectEqualStrings("PLANNED", r.status.get());
            try testing.expectEqualStrings("buy", r.side.get());
        }
    }
    try testing.expect(seen_plan);
}

test "cumulative fill projection records increments once and survives repeats" {
    var db = try Db.open(":memory:");
    defer db.close();
    var orders = try OrdersRepo.init(&db);
    defer orders.deinit();
    var fills = try FillsRepo.init(&db);
    defer fills.deinit();
    try orders.upsert(testOrder("abcum", "ACKNOWLEDGED"));
    const D = dec.Decimal;
    const ts = "2026-01-01T00:00:01.000Z";

    const a = try fills.applyCumulative(&db, .{ .order_id = "abcum", .cum_qty = try D.parse("0.0002"), .avg_price = try D.parse("100000"), .cum_fee = try D.parse("0.00000020"), .fee_ccy = "BTC", .ts = ts });
    try testing.expect(a.qty.eql(try D.parse("0.0002")));
    try testing.expect(a.price.eql(try D.parse("100000")));

    // Larger partial at a better average: only the new tranche is added.
    const b = try fills.applyCumulative(&db, .{ .order_id = "abcum", .cum_qty = try D.parse("0.0007"), .avg_price = try D.parse("99000"), .cum_fee = try D.parse("0.00000070"), .fee_ccy = "BTC", .ts = ts });
    try testing.expect(b.qty.eql(try D.parse("0.0005")));
    try testing.expect(b.fee.eql(try D.parse("0.0000005")));
    // 0.0007@99000 total notional 69.3 = 0.0002@100000 (20) + 0.0005@98600 (49.3)
    try testing.expect(b.price.eql(try D.parse("98600")));

    // Same cumulative again (duplicate query) and a stale lower one: nothing new.
    const dup = try fills.applyCumulative(&db, .{ .order_id = "abcum", .cum_qty = try D.parse("0.0007"), .avg_price = try D.parse("99000"), .cum_fee = try D.parse("0.0000007"), .fee_ccy = "BTC", .ts = ts });
    try testing.expect(dup.qty.isZero());
    const stale = try fills.applyCumulative(&db, .{ .order_id = "abcum", .cum_qty = try D.parse("0.0002"), .avg_price = try D.parse("100000"), .cum_fee = try D.parse("0.0000002"), .fee_ccy = "BTC", .ts = ts });
    try testing.expect(stale.qty.isZero());

    const last = try fills.applyCumulative(&db, .{ .order_id = "abcum", .cum_qty = try D.parse("0.001"), .avg_price = try D.parse("99000"), .cum_fee = try D.parse("0.000001"), .fee_ccy = "BTC", .ts = ts });
    try testing.expect(last.qty.eql(try D.parse("0.0003")));
    try testing.expectEqual(@as(i64, 3), try db.queryInt("SELECT COUNT(*) FROM fills"));
    var stmt = try db.prepare("SELECT qty, price FROM fills WHERE order_id = 'abcum'");
    defer stmt.finalize();
    var total = D.zero;
    var notional = D.zero;
    while (try stmt.step()) {
        const q = try D.parse(stmt.columnText(0));
        total = try total.add(q);
        notional = try notional.add(try q.mul(try D.parse(stmt.columnText(1)), .down));
    }
    try testing.expect(total.eql(try D.parse("0.001")));
    try testing.expect(notional.eql(try D.parse("99")));
}

test "a connection that read the kv store can still write after another connection wrote" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [512]u8 = undefined;
    const path = try tmpDbPath(&tmp, &buf);
    var a = try Db.open(path);
    defer a.close();
    var b = try Db.open(path);
    defer b.close();
    var kv_a = try KvRepo.init(&a);
    defer kv_a.deinit();
    var kv_b = try KvRepo.init(&b);
    defer kv_b.deinit();
    var events_a = try EventsRepo.init(&a);
    defer events_a.deinit();

    try kv_a.put("k", "v1", "t1");
    var out: [16]u8 = undefined;
    try testing.expectEqualStrings("v1", (try kv_a.getChecked("k", &out)).?);
    // Another connection (a lane) commits in between.
    try kv_b.put("k", "v2", "t2");
    // The reader's next write must not fail on a pinned read snapshot.
    try events_a.append(.{ .event_id = "e1", .ts = "t", .type = "T", .source = "s", .severity = "INFO", .state_version = 1, .payload_json = "{}" });
    try kv_a.put("k", "v3", "t3");
    try testing.expectEqualStrings("v3", (try kv_b.getChecked("k", &out)).?);
}

test "cumulative fill reads do not pin a read snapshot" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [512]u8 = undefined;
    const path = try tmpDbPath(&tmp, &buf);
    var a = try Db.open(path);
    defer a.close();
    var b = try Db.open(path);
    defer b.close();
    var orders_a = try OrdersRepo.init(&a);
    defer orders_a.deinit();
    var fills_a = try FillsRepo.init(&a);
    defer fills_a.deinit();
    var events_b = try EventsRepo.init(&b);
    defer events_b.deinit();
    try orders_a.upsert(testOrder("abpin", "ACKNOWLEDGED"));
    const D = dec.Decimal;
    _ = try fills_a.applyCumulative(&a, .{ .order_id = "abpin", .cum_qty = try D.parse("0.0001"), .avg_price = try D.parse("100"), .cum_fee = D.zero, .fee_ccy = "USDT", .ts = "t" });
    try events_b.append(.{ .event_id = "e2", .ts = "t", .type = "T", .source = "s", .severity = "INFO", .state_version = 1, .payload_json = "{}" });
    _ = try fills_a.applyCumulative(&a, .{ .order_id = "abpin", .cum_qty = try D.parse("0.0003"), .avg_price = try D.parse("100"), .cum_fee = D.zero, .fee_ccy = "USDT", .ts = "t" });
    try testing.expectEqual(@as(i64, 2), try a.queryInt("SELECT COUNT(*) FROM fills"));
}

test "LLM errors insert list redaction and independent retention" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [512]u8 = undefined;
    var db = try Db.open(try tmpDbPath(&tmp, &path_buf));
    defer db.close();
    const repo = LlmErrorsRepo{ .db = &db };
    var out: [8192]u8 = undefined;
    try testing.expectEqualStrings("[]", try repo.listRecentJson(&out, 50));
    const now: i64 = 1_800_000_000_000;
    const cutoff = now - 180 * std.time.ms_per_day;
    try repo.append(.{ .ts_ms = cutoff - 1, .run_id = "old", .cause = .timeout, .model = "synthetic", .detail = "timeout" });
    try repo.append(.{ .ts_ms = cutoff, .run_id = "boundary", .cause = .empty, .model = "synthetic", .detail = "empty_content" });
    try repo.append(.{ .ts_ms = now, .run_id = "recent\"\\", .cause = .api_status, .http_status = 429, .model = "synthetic", .attempt = 2, .detail = "token=synthetic-value" });
    var parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, try repo.listRecentJson(&out, 50), .{});
    defer parsed.deinit();
    const items = parsed.value.array.items;
    try testing.expectEqual(@as(usize, 3), items.len);
    const row = items[0].object;
    try testing.expectEqual(@as(i64, 429), row.get("http_status").?.integer);
    try testing.expectEqualStrings("api_status", row.get("cause").?.string);
    try testing.expectEqualStrings("recent\"\\", row.get("run_id").?.string);
    try testing.expectEqualStrings("token=[REDACTED]", row.get("detail").?.string);
    try testing.expectEqual(@as(i64, 2), row.get("attempt").?.integer);
    try testing.expect(items[1].object.get("http_status").? == .null);
    try repo.prune(now, 0);
    try testing.expectEqual(@as(i64, 3), try db.queryInt("SELECT COUNT(*) FROM llm_errors"));
    // Legacy retention has no agent_runs/llm_usage deletion; even explicit
    // parent cleanup must never cascade into this independent error history.
    try db.execAll("INSERT INTO agent_runs(run_id,snapshot_version,model,prompt_hash,status,started_ts) VALUES('boundary',1,'synthetic','','error_llm','synthetic');");
    var usage = try LlmUsageRepo.init(&db);
    defer usage.deinit();
    try usage.append(.{ .ts = "synthetic", .run_id = "boundary", .call_kind = "proposal", .model = "synthetic", .outcome = "error" });
    try db.execAll("DELETE FROM llm_usage; DELETE FROM agent_runs;");
    try repo.prune(now, 180);
    try testing.expectEqual(@as(i64, 2), try db.queryInt("SELECT COUNT(*) FROM llm_errors"));
    try testing.expectEqual(@as(i64, 1), try db.queryInt("SELECT COUNT(*) FROM llm_errors WHERE run_id='boundary'"));
    var limited = try std.json.parseFromSlice(std.json.Value, testing.allocator, try repo.listRecentJson(&out, 1), .{});
    defer limited.deinit();
    try testing.expectEqual(@as(usize, 1), limited.value.array.items.len);
}
