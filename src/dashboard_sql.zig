//! What the Server Dashboard asks each engine: its sessions, a line of
//! numbers about the server, and the statements that stop a session.
const std = @import("std");
const driver = @import("driver.zig");

/// The column holding what names a session to the statements that stop it.
/// The grid hides it, and masks leave it alone.
pub const key_column = "mydb_key";
pub const session_column = "Session";
pub const state_column = "State";
pub const blocked_by_column = "Blocked By";

pub const Spec = struct {
    /// Every user session, as `key_column`, Session, User, Client, State,
    /// Wait, Seconds, Blocked By and SQL.
    sessions: []const u8,
    /// One row of numbers, each column's name its label.
    metrics: []const u8,
    /// What it takes to read these, said when they fail.
    needs: []const u8 = "",
    /// There's a way to stop a statement without ending its session.
    cancels: bool = true,
    /// Blocked By says something on this engine.
    blocks: bool = true,
};

const oracle: Spec = .{
    .sessions = "SELECT s.SID || ',' || s.SERIAL# AS \"mydb_key\", s.SID AS \"Session\", s.USERNAME AS \"User\", s.MACHINE AS \"Client\", s.STATUS AS \"State\", s.EVENT AS \"Wait\", s.LAST_CALL_ET AS \"Seconds\", s.BLOCKING_SESSION AS \"Blocked By\", q.SQL_TEXT AS \"SQL\"" ++
        " FROM V$SESSION s LEFT JOIN V$SQL q ON q.SQL_ID = s.SQL_ID AND q.CHILD_NUMBER = s.SQL_CHILD_NUMBER" ++
        " WHERE s.TYPE = 'USER' AND s.SID <> SYS_CONTEXT('USERENV', 'SID') ORDER BY s.BLOCKING_SESSION NULLS LAST, s.STATUS, s.LAST_CALL_ET DESC",
    .metrics = "SELECT (SELECT VERSION FROM V$INSTANCE) AS \"Version\", (SELECT ROUND(SYSDATE - STARTUP_TIME, 1) FROM V$INSTANCE) AS \"Up (days)\", (SELECT DATABASE_ROLE FROM V$DATABASE) AS \"Role\", (SELECT OPEN_MODE FROM V$DATABASE) AS \"Open Mode\" FROM DUAL",
    .needs = "The user needs to read V$SESSION, V$SQL, V$INSTANCE and V$DATABASE (for example GRANT SELECT_CATALOG_ROLE).",
};

const postgres: Spec = .{
    .sessions = "SELECT pid::text AS mydb_key, pid AS \"Session\", usename AS \"User\", client_addr::text AS \"Client\", state AS \"State\", wait_event AS \"Wait\", COALESCE(EXTRACT(EPOCH FROM now() - query_start)::bigint, 0) AS \"Seconds\", NULLIF(array_to_string(pg_blocking_pids(pid), ','), '') AS \"Blocked By\", query AS \"SQL\"" ++
        " FROM pg_stat_activity WHERE pid <> pg_backend_pid() AND backend_type = 'client backend' ORDER BY cardinality(pg_blocking_pids(pid)) DESC, state, query_start",
    .metrics = "SELECT current_setting('server_version') AS \"Version\", pg_size_pretty(pg_database_size(current_database())) AS \"Database\", round(extract(epoch FROM now() - pg_postmaster_start_time()) / 86400, 1) AS \"Up (days)\", (SELECT round(100.0 * sum(blks_hit) / NULLIF(sum(blks_hit) + sum(blks_read), 0), 1) FROM pg_stat_database) AS \"Cache Hit %\"",
};

const mysql: Spec = .{
    .sessions = "SELECT ID AS mydb_key, ID AS `Session`, USER AS `User`, HOST AS `Client`, COMMAND AS `State`, STATE AS `Wait`, TIME AS `Seconds`, NULL AS `Blocked By`, INFO AS `SQL`" ++
        " FROM information_schema.PROCESSLIST WHERE ID <> CONNECTION_ID() ORDER BY COMMAND = 'Sleep', TIME DESC",
    .metrics = "SELECT VERSION() AS `Version`, @@max_connections AS `Max Connections`",
    .blocks = false,
};

const mssql: Spec = .{
    .sessions = "SELECT CAST(s.session_id AS varchar(12)) AS mydb_key, s.session_id AS \"Session\", s.login_name AS \"User\", s.host_name AS \"Client\", s.status AS \"State\", r.wait_type AS \"Wait\", DATEDIFF(second, COALESCE(r.start_time, s.last_request_start_time), SYSDATETIME()) AS \"Seconds\", NULLIF(r.blocking_session_id, 0) AS \"Blocked By\", t.text AS \"SQL\"" ++
        " FROM sys.dm_exec_sessions s LEFT JOIN sys.dm_exec_requests r ON r.session_id = s.session_id OUTER APPLY sys.dm_exec_sql_text(r.sql_handle) t" ++
        " WHERE s.is_user_process = 1 AND s.session_id <> @@SPID ORDER BY CASE WHEN r.blocking_session_id > 0 THEN 0 ELSE 1 END, s.status, \"Seconds\" DESC",
    .metrics = "SELECT CAST(SERVERPROPERTY('ProductVersion') AS varchar(32)) AS \"Version\", (SELECT sqlserver_start_time FROM sys.dm_os_sys_info) AS \"Started\"",
    .needs = "The login needs VIEW SERVER STATE.",
    .cancels = false,
};

/// What the dashboard asks `kind`; null for an engine it doesn't cover.
pub fn spec(kind: driver.Kind) ?Spec {
    return switch (kind) {
        .oracle => oracle,
        .postgres => postgres,
        .mysql => mysql,
        .mssql => mssql,
        else => null,
    };
}

pub const Stop = enum { cancel, terminate };

/// `key` holds what a session's key may: digits, and for Oracle `sid,serial`.
fn validKey(kind: driver.Kind, key: []const u8) bool {
    if (key.len == 0) return false;
    var commas: usize = 0;
    for (key) |ch| {
        if (ch == ',') {
            commas += 1;
        } else if (!std.ascii.isDigit(ch)) return false;
    }
    if (kind != .oracle) return commas == 0;
    return commas == 1 and key[0] != ',' and key[key.len - 1] != ',';
}

/// The statement that stops the session `key` names; null when the engine
/// has no such thing, or the key isn't one.
pub fn stopSql(a: std.mem.Allocator, kind: driver.Kind, how: Stop, key: []const u8) !?[]const u8 {
    if (!validKey(kind, key)) return null;
    return switch (kind) {
        .oracle => switch (how) {
            .cancel => try std.fmt.allocPrint(a, "ALTER SYSTEM CANCEL SQL '{s}'", .{key}),
            .terminate => try std.fmt.allocPrint(a, "ALTER SYSTEM KILL SESSION '{s}' IMMEDIATE", .{key}),
        },
        .postgres => switch (how) {
            .cancel => try std.fmt.allocPrint(a, "SELECT pg_cancel_backend({s})", .{key}),
            .terminate => try std.fmt.allocPrint(a, "SELECT pg_terminate_backend({s})", .{key}),
        },
        .mysql => switch (how) {
            .cancel => try std.fmt.allocPrint(a, "KILL QUERY {s}", .{key}),
            .terminate => try std.fmt.allocPrint(a, "KILL {s}", .{key}),
        },
        .mssql => switch (how) {
            .cancel => null,
            .terminate => try std.fmt.allocPrint(a, "KILL {s}", .{key}),
        },
        else => null,
    };
}

pub const Summary = struct {
    sessions: usize = 0,
    active: usize = 0,
    /// Sessions waiting on another.
    blocked: usize = 0,
    /// Sessions others wait on, and that nothing blocks: where to look first.
    roots: usize = 0,
};

fn isActive(state: []const u8) bool {
    for ([_][]const u8{ "active", "running", "runnable", "query", "execute" }) |word| if (std.ascii.eqlIgnoreCase(state, word)) return true;
    return false;
}

/// True when the session on row `row` is a blocker with no blocker of its own.
pub fn isRoot(rs: *const driver.ResultSet, row: usize) bool {
    const by = rs.columnIndex(blocked_by_column) orelse return false;
    const who = rs.columnIndex(session_column) orelse return false;
    const cell = rs.cell(row, by);
    if (!cell.is_null and cell.text.len > 0) return false;
    const name = rs.cell(row, who).text;
    for (0..rs.row_count) |other| {
        const other_by = rs.cell(other, by);
        if (other_by.is_null) continue;
        var ids = std.mem.tokenizeScalar(u8, other_by.text, ',');
        while (ids.next()) |id| if (std.mem.eql(u8, std.mem.trim(u8, id, " "), name)) return true;
    }
    return false;
}

pub fn summarize(rs: *const driver.ResultSet) Summary {
    var out: Summary = .{ .sessions = rs.row_count };
    const by = rs.columnIndex(blocked_by_column);
    const state = rs.columnIndex(state_column);
    for (0..rs.row_count) |row| {
        if (state) |s| {
            if (isActive(rs.cell(row, s).text)) out.active += 1;
        }
        if (by) |b| {
            const cell = rs.cell(row, b);
            if (!cell.is_null and cell.text.len > 0) out.blocked += 1;
        }
        if (isRoot(rs, row)) out.roots += 1;
    }
    return out;
}

const testing = std.testing;

test "every engine's sessions have the columns the view reads" {
    for ([_]driver.Kind{ .oracle, .postgres, .mysql, .mssql }) |kind| {
        const sql = spec(kind).?.sessions;
        for ([_][]const u8{ key_column, session_column, state_column, blocked_by_column, "User", "Client", "Wait", "Seconds", "SQL" }) |name|
            try testing.expect(std.mem.indexOf(u8, sql, name) != null);
    }
    try testing.expect(spec(.sqlite) == null);
}

test "statements that stop a session" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqualStrings("ALTER SYSTEM KILL SESSION '12,345' IMMEDIATE", (try stopSql(a, .oracle, .terminate, "12,345")).?);
    try testing.expectEqualStrings("ALTER SYSTEM CANCEL SQL '12,345'", (try stopSql(a, .oracle, .cancel, "12,345")).?);
    try testing.expectEqualStrings("SELECT pg_terminate_backend(7)", (try stopSql(a, .postgres, .terminate, "7")).?);
    try testing.expectEqualStrings("KILL QUERY 7", (try stopSql(a, .mysql, .cancel, "7")).?);
    try testing.expectEqualStrings("KILL 7", (try stopSql(a, .mssql, .terminate, "7")).?);
    try testing.expect((try stopSql(a, .mssql, .cancel, "7")) == null);
    // Nothing but a session's number goes into the statement.
    try testing.expect((try stopSql(a, .oracle, .terminate, "1,2' IMMEDIATE; DROP")) == null);
    try testing.expect((try stopSql(a, .oracle, .terminate, "12")) == null);
    try testing.expect((try stopSql(a, .postgres, .terminate, "1,2")) == null);
    try testing.expect((try stopSql(a, .mysql, .terminate, "")) == null);
    try testing.expect((try stopSql(a, .sqlite, .terminate, "1")) == null);
}

test "who blocks whom" {
    const gpa = testing.allocator;
    var msg: []const u8 = "";
    const conn = @import("sqlite_driver.zig").SqliteConn.open(gpa, ":memory:", false, &msg) catch return error.SkipZigTest;
    defer conn.close();
    // 1 blocks 2, which blocks 3; 4 is idle.
    var rs = try conn.run(gpa,
        \\SELECT '1' AS "Session", 'ACTIVE' AS "State", NULL AS "Blocked By"
        \\UNION ALL SELECT '2', 'ACTIVE', '1' UNION ALL SELECT '3', 'active', '2,9' UNION ALL SELECT '4', 'INACTIVE', NULL
    , &.{});
    defer rs.deinit();
    const s = summarize(&rs);
    try testing.expectEqual(@as(usize, 4), s.sessions);
    try testing.expectEqual(@as(usize, 3), s.active);
    try testing.expectEqual(@as(usize, 2), s.blocked);
    try testing.expectEqual(@as(usize, 1), s.roots);
    try testing.expect(isRoot(&rs, 0));
    try testing.expect(!isRoot(&rs, 1));
    try testing.expect(!isRoot(&rs, 3));
}
