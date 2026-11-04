//! Statements for work on a schema's objects, per engine: what a table's menu
//! writes into a query tab (so Safe Mode and a look come first), and the reads
//! of the Tools menu (table health, users and grants).
const std = @import("std");
const driver = @import("driver.zig");

pub const Item = struct { label: []const u8, sql: []const u8 };

/// Empties `table` (quoted).
pub fn truncate(a: std.mem.Allocator, kind: driver.Kind, table: []const u8) ![]const u8 {
    return if (kind == .sqlite) std.fmt.allocPrint(a, "DELETE FROM {s};", .{table}) else std.fmt.allocPrint(a, "TRUNCATE TABLE {s};", .{table});
}

/// A view to fill in, over `table` (quoted).
pub fn createView(a: std.mem.Allocator, table: []const u8) ![]const u8 {
    return std.fmt.allocPrint(a, "CREATE VIEW new_view AS\nSELECT * FROM {s};", .{table});
}

/// The upkeep an engine offers for a table: `name` as it is, `table` quoted.
pub fn maintenance(a: std.mem.Allocator, kind: driver.Kind, name: []const u8, table: []const u8) ![]const Item {
    const fmt = std.fmt.allocPrint;
    return switch (kind) {
        .postgres => a.dupe(Item, &.{
            .{ .label = "VACUUM", .sql = try fmt(a, "VACUUM {s};", .{table}) },
            .{ .label = "ANALYZE", .sql = try fmt(a, "ANALYZE {s};", .{table}) },
            .{ .label = "REINDEX", .sql = try fmt(a, "REINDEX TABLE {s};", .{table}) },
        }),
        .mysql => a.dupe(Item, &.{
            .{ .label = "OPTIMIZE", .sql = try fmt(a, "OPTIMIZE TABLE {s};", .{table}) },
            .{ .label = "ANALYZE", .sql = try fmt(a, "ANALYZE TABLE {s};", .{table}) },
            .{ .label = "CHECK", .sql = try fmt(a, "CHECK TABLE {s};", .{table}) },
        }),
        .sqlite => a.dupe(Item, &.{
            .{ .label = "ANALYZE", .sql = try fmt(a, "ANALYZE {s};", .{table}) },
            .{ .label = "REINDEX", .sql = try fmt(a, "REINDEX {s};", .{table}) },
            .{ .label = "VACUUM (whole database)", .sql = "VACUUM;" },
            .{ .label = "Integrity Check", .sql = "PRAGMA integrity_check;" },
        }),
        .mssql => a.dupe(Item, &.{
            .{ .label = "Rebuild Indexes", .sql = try fmt(a, "ALTER INDEX ALL ON {s} REBUILD;", .{table}) },
            .{ .label = "Update Statistics", .sql = try fmt(a, "UPDATE STATISTICS {s};", .{table}) },
        }),
        .oracle => a.dupe(Item, &.{
            .{ .label = "Gather Statistics", .sql = try fmt(a, "BEGIN\n  DBMS_STATS.GATHER_TABLE_STATS(SYS_CONTEXT('USERENV', 'CURRENT_SCHEMA'), {s});\nEND;\n/", .{try driver.literal(a, .{}, name)}) },
        }),
        .clickhouse => a.dupe(Item, &.{.{ .label = "OPTIMIZE FINAL", .sql = try fmt(a, "OPTIMIZE TABLE {s} FINAL;", .{table}) }}),
        .duckdb => a.dupe(Item, &.{.{ .label = "ANALYZE", .sql = try fmt(a, "ANALYZE {s};", .{table}) }}),
        else => &.{},
    };
}

const ora = "SYS_CONTEXT('USERENV', 'CURRENT_SCHEMA')";

/// Reads about the schema's health, none of which change anything.
pub fn health(kind: driver.Kind) []const Item {
    return switch (kind) {
        .sqlite => &.{
            .{ .label = "Tables Without a Primary Key", .sql = "SELECT m.name AS table_name FROM sqlite_master m WHERE m.type = 'table' AND m.name NOT LIKE 'sqlite_%' AND NOT EXISTS (SELECT 1 FROM pragma_table_info(m.name) p WHERE p.pk > 0) ORDER BY 1;" },
            .{ .label = "Indexes", .sql = "SELECT name, tbl_name AS table_name, sql FROM sqlite_master WHERE type = 'index' ORDER BY 2, 1;" },
            .{ .label = "Foreign Key Problems", .sql = "PRAGMA foreign_key_check;" },
        },
        .postgres => &.{
            .{ .label = "Tables Without a Primary Key", .sql = "SELECT c.relname AS table_name FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace WHERE c.relkind = 'r' AND n.nspname = current_schema() AND NOT EXISTS (SELECT 1 FROM pg_constraint k WHERE k.conrelid = c.oid AND k.contype = 'p') ORDER BY 1;" },
            .{ .label = "Largest Tables", .sql = "SELECT relname AS table_name, n_live_tup AS live_rows, n_dead_tup AS dead_rows, pg_size_pretty(pg_total_relation_size(relid)) AS total_size, last_autovacuum FROM pg_stat_user_tables ORDER BY pg_total_relation_size(relid) DESC LIMIT 100;" },
            .{ .label = "Unused Indexes", .sql = "SELECT relname AS table_name, indexrelname AS index_name, pg_size_pretty(pg_relation_size(indexrelid)) AS size FROM pg_stat_user_indexes WHERE idx_scan = 0 ORDER BY pg_relation_size(indexrelid) DESC;" },
            .{ .label = "Users and Roles", .sql = "SELECT rolname, rolsuper, rolcreaterole, rolcreatedb, rolcanlogin, rolvaliduntil FROM pg_roles ORDER BY 1;" },
            .{ .label = "Table Grants", .sql = "SELECT grantee, table_name, privilege_type FROM information_schema.role_table_grants WHERE table_schema = current_schema() ORDER BY 2, 1, 3;" },
        },
        .mysql => &.{
            .{ .label = "Tables Without a Primary Key", .sql = "SELECT t.TABLE_NAME FROM information_schema.TABLES t WHERE t.TABLE_SCHEMA = DATABASE() AND t.TABLE_TYPE = 'BASE TABLE' AND NOT EXISTS (SELECT 1 FROM information_schema.TABLE_CONSTRAINTS k WHERE k.TABLE_SCHEMA = t.TABLE_SCHEMA AND k.TABLE_NAME = t.TABLE_NAME AND k.CONSTRAINT_TYPE = 'PRIMARY KEY') ORDER BY 1;" },
            .{ .label = "Largest Tables", .sql = "SELECT TABLE_NAME, TABLE_ROWS, DATA_LENGTH, INDEX_LENGTH, DATA_FREE FROM information_schema.TABLES WHERE TABLE_SCHEMA = DATABASE() ORDER BY DATA_LENGTH + INDEX_LENGTH DESC LIMIT 100;" },
            .{ .label = "Users", .sql = "SELECT User, Host, account_locked, password_expired FROM mysql.user ORDER BY 1, 2;" },
            .{ .label = "My Grants", .sql = "SHOW GRANTS;" },
        },
        .mssql => &.{
            .{ .label = "Tables Without a Primary Key", .sql = "SELECT t.name AS table_name FROM sys.tables t WHERE NOT EXISTS (SELECT 1 FROM sys.key_constraints k WHERE k.parent_object_id = t.object_id AND k.type = 'PK') ORDER BY 1;" },
            .{ .label = "Largest Tables", .sql = "SELECT TOP 100 t.name AS table_name, SUM(p.rows) AS row_count FROM sys.tables t JOIN sys.partitions p ON p.object_id = t.object_id AND p.index_id IN (0, 1) GROUP BY t.name ORDER BY 2 DESC;" },
            .{ .label = "Unused Indexes", .sql = "SELECT OBJECT_NAME(i.object_id) AS table_name, i.name AS index_name FROM sys.indexes i LEFT JOIN sys.dm_db_index_usage_stats s ON s.object_id = i.object_id AND s.index_id = i.index_id AND s.database_id = DB_ID() WHERE OBJECTPROPERTY(i.object_id, 'IsUserTable') = 1 AND i.name IS NOT NULL AND i.is_primary_key = 0 AND COALESCE(s.user_seeks + s.user_scans + s.user_lookups, 0) = 0 ORDER BY 1, 2;" },
            .{ .label = "Users and Roles", .sql = "SELECT name, type_desc, create_date, is_disabled = NULL FROM sys.database_principals WHERE type IN ('S', 'U', 'G', 'R') ORDER BY 2, 1;" },
        },
        .oracle => &.{
            .{ .label = "Tables Without a Primary Key", .sql = "SELECT t.TABLE_NAME FROM ALL_TABLES t WHERE t.OWNER = " ++ ora ++ " AND NOT EXISTS (SELECT 1 FROM ALL_CONSTRAINTS c WHERE c.OWNER = t.OWNER AND c.TABLE_NAME = t.TABLE_NAME AND c.CONSTRAINT_TYPE = 'P') ORDER BY 1" },
            .{ .label = "Largest Tables", .sql = "SELECT TABLE_NAME, NUM_ROWS, BLOCKS, LAST_ANALYZED FROM ALL_TABLES WHERE OWNER = " ++ ora ++ " ORDER BY NUM_ROWS DESC NULLS LAST" },
            .{ .label = "Invalid Objects", .sql = "SELECT OBJECT_TYPE, OBJECT_NAME, LAST_DDL_TIME FROM ALL_OBJECTS WHERE OWNER = " ++ ora ++ " AND STATUS = 'INVALID' ORDER BY 1, 2" },
            .{ .label = "Unusable Indexes", .sql = "SELECT TABLE_NAME, INDEX_NAME, STATUS FROM ALL_INDEXES WHERE OWNER = " ++ ora ++ " AND STATUS = 'UNUSABLE' ORDER BY 1, 2" },
            .{ .label = "Disabled Constraints", .sql = "SELECT TABLE_NAME, CONSTRAINT_NAME, CONSTRAINT_TYPE FROM ALL_CONSTRAINTS WHERE OWNER = " ++ ora ++ " AND STATUS = 'DISABLED' ORDER BY 1, 2" },
            .{ .label = "Users", .sql = "SELECT USERNAME, CREATED FROM ALL_USERS ORDER BY 1" },
            .{ .label = "My Roles and Privileges", .sql = "SELECT 'ROLE' AS KIND, ROLE AS NAME FROM SESSION_ROLES UNION ALL SELECT 'PRIVILEGE', PRIVILEGE FROM SESSION_PRIVS ORDER BY 1, 2" },
        },
        else => &.{},
    };
}

/// More of a schema's objects to read: sequences, materialized views, custom
/// types, and the statements that took longest.
pub fn browse(kind: driver.Kind) []const Item {
    return switch (kind) {
        .postgres => &.{
            .{ .label = "Sequences", .sql = "SELECT sequence_name, data_type, start_value, increment FROM information_schema.sequences WHERE sequence_schema = current_schema() ORDER BY 1;" },
            .{ .label = "Materialized Views", .sql = "SELECT matviewname, ispopulated, definition FROM pg_matviews WHERE schemaname = current_schema() ORDER BY 1;" },
            .{ .label = "Custom Types", .sql = "SELECT t.typname, CASE t.typtype WHEN 'e' THEN 'enum' WHEN 'c' THEN 'composite' WHEN 'd' THEN 'domain' ELSE t.typtype::text END AS kind FROM pg_type t JOIN pg_namespace n ON n.oid = t.typnamespace WHERE n.nspname = current_schema() AND t.typtype IN ('e', 'c', 'd') AND NOT EXISTS (SELECT 1 FROM pg_class c WHERE c.oid = t.typrelid AND c.relkind <> 'c') ORDER BY 1;" },
            .{ .label = "Slowest Statements", .sql = "SELECT round(mean_exec_time::numeric, 1) AS mean_ms, calls, round(total_exec_time::numeric, 1) AS total_ms, query FROM pg_stat_statements ORDER BY total_exec_time DESC LIMIT 50;" },
        },
        .mysql => &.{
            .{ .label = "Slowest Statements", .sql = "SELECT ROUND(AVG_TIMER_WAIT / 1e9, 1) AS mean_ms, COUNT_STAR AS calls, ROUND(SUM_TIMER_WAIT / 1e9, 1) AS total_ms, DIGEST_TEXT AS query FROM performance_schema.events_statements_summary_by_digest ORDER BY SUM_TIMER_WAIT DESC LIMIT 50;" },
        },
        .mssql => &.{
            .{ .label = "Sequences", .sql = "SELECT name, start_value, increment, current_value FROM sys.sequences ORDER BY 1;" },
            .{ .label = "Custom Types", .sql = "SELECT name, is_table_type FROM sys.types WHERE is_user_defined = 1 ORDER BY 1;" },
            .{ .label = "Slowest Statements", .sql = "SELECT TOP 50 s.total_elapsed_time / NULLIF(s.execution_count, 0) / 1000 AS mean_ms, s.execution_count AS calls, s.total_elapsed_time / 1000 AS total_ms, t.text AS query FROM sys.dm_exec_query_stats s CROSS APPLY sys.dm_exec_sql_text(s.sql_handle) t ORDER BY s.total_elapsed_time DESC;" },
        },
        .oracle => &.{
            .{ .label = "Sequences", .sql = "SELECT SEQUENCE_NAME, MIN_VALUE, MAX_VALUE, INCREMENT_BY, LAST_NUMBER FROM ALL_SEQUENCES WHERE SEQUENCE_OWNER = " ++ ora ++ " ORDER BY 1" },
            .{ .label = "Materialized Views", .sql = "SELECT MVIEW_NAME, REFRESH_METHOD, LAST_REFRESH_DATE, STALENESS FROM ALL_MVIEWS WHERE OWNER = " ++ ora ++ " ORDER BY 1" },
            .{ .label = "Custom Types", .sql = "SELECT TYPE_NAME, TYPECODE, ATTRIBUTES, METHODS FROM ALL_TYPES WHERE OWNER = " ++ ora ++ " ORDER BY 1" },
            .{ .label = "Slowest Statements", .sql = "SELECT ROUND(ELAPSED_TIME / NULLIF(EXECUTIONS, 0) / 1000, 1) AS MEAN_MS, EXECUTIONS, ROUND(ELAPSED_TIME / 1000, 1) AS TOTAL_MS, SQL_ID, SUBSTR(SQL_TEXT, 1, 500) AS QUERY FROM V$SQLAREA ORDER BY ELAPSED_TIME DESC FETCH FIRST 50 ROWS ONLY" },
        },
        .clickhouse => &.{
            .{ .label = "Materialized Views", .sql = "SELECT name, as_select FROM system.tables WHERE database = currentDatabase() AND engine = 'MaterializedView' ORDER BY name" },
            .{ .label = "Slowest Statements", .sql = "SELECT query_duration_ms, read_rows, query FROM system.query_log WHERE type = 'QueryFinish' ORDER BY query_duration_ms DESC LIMIT 50" },
        },
        .duckdb => &.{
            .{ .label = "Sequences", .sql = "SELECT sequence_name, start_value, increment_by FROM duckdb_sequences() ORDER BY 1;" },
            .{ .label = "Custom Types", .sql = "SELECT type_name, logical_type FROM duckdb_types() WHERE NOT internal ORDER BY 1;" },
        },
        else => &.{},
    };
}

/// Statements to fill in and run: new schemas and databases, users and grants.
pub fn templates(kind: driver.Kind) []const Item {
    return switch (kind) {
        .postgres => &.{
            .{ .label = "New Schema", .sql = "CREATE SCHEMA new_schema;" },
            .{ .label = "New Database", .sql = "CREATE DATABASE new_database;" },
            .{ .label = "New User", .sql = "CREATE ROLE new_user LOGIN PASSWORD 'change-me';" },
            .{ .label = "Grant Read Access", .sql = "GRANT USAGE ON SCHEMA public TO new_user;\nGRANT SELECT ON ALL TABLES IN SCHEMA public TO new_user;" },
            .{ .label = "Revoke Access", .sql = "REVOKE ALL ON ALL TABLES IN SCHEMA public FROM new_user;" },
        },
        .mysql => &.{
            .{ .label = "New Database", .sql = "CREATE DATABASE new_database;" },
            .{ .label = "New User", .sql = "CREATE USER 'new_user'@'%' IDENTIFIED BY 'change-me';" },
            .{ .label = "Grant Read Access", .sql = "GRANT SELECT ON new_database.* TO 'new_user'@'%';" },
            .{ .label = "Revoke Access", .sql = "REVOKE ALL PRIVILEGES ON new_database.* FROM 'new_user'@'%';" },
        },
        .mssql => &.{
            .{ .label = "New Schema", .sql = "CREATE SCHEMA new_schema;" },
            .{ .label = "New Database", .sql = "CREATE DATABASE new_database;" },
            .{ .label = "New Login and User", .sql = "CREATE LOGIN new_user WITH PASSWORD = 'change-me';\nCREATE USER new_user FOR LOGIN new_user;" },
            .{ .label = "Grant Read Access", .sql = "ALTER ROLE db_datareader ADD MEMBER new_user;" },
            .{ .label = "Back Up on the Server", .sql = "BACKUP DATABASE new_database TO DISK = 'C:\\backups\\new_database.bak';" },
        },
        .oracle => &.{
            .{ .label = "New User", .sql = "CREATE USER new_user IDENTIFIED BY \"change-me\";\nGRANT CREATE SESSION TO new_user;" },
            .{ .label = "Grant Read on a Table", .sql = "GRANT SELECT ON some_table TO new_user;" },
            .{ .label = "Revoke Read on a Table", .sql = "REVOKE SELECT ON some_table FROM new_user;" },
        },
        .clickhouse => &.{.{ .label = "New Database", .sql = "CREATE DATABASE new_database;" }},
        .duckdb => &.{.{ .label = "New Schema", .sql = "CREATE SCHEMA new_schema;" }},
        else => &.{},
    };
}

test "statements for a table" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("DELETE FROM \"t\";", try truncate(a, .sqlite, "\"t\""));
    try std.testing.expectEqualStrings("TRUNCATE TABLE \"T\";", try truncate(a, .oracle, "\"T\""));
    const ora_items = try maintenance(a, .oracle, "O'K", "\"O'K\"");
    try std.testing.expect(std.mem.indexOf(u8, ora_items[0].sql, "'O''K'") != null);
    try std.testing.expectEqual(@as(usize, 0), (try maintenance(a, .redis, "k", "k")).len);
}

test "the health reads only read, and SQLite's run" {
    const safety = @import("safety.zig");
    for (std.enums.values(driver.Kind)) |k| for (health(k)) |item| {
        try std.testing.expect(safety.isRead(item.sql) or std.mem.startsWith(u8, item.sql, "SHOW") or std.mem.startsWith(u8, item.sql, "PRAGMA"));
    };
    const gpa = std.testing.allocator;
    var msg: []const u8 = "";
    const conn = @import("sqlite_driver.zig").SqliteConn.open(gpa, ":memory:", false, &msg) catch return error.SkipZigTest;
    defer conn.close();
    for ([_][]const u8{ "CREATE TABLE no_key (a)", "CREATE TABLE with_key (id INTEGER PRIMARY KEY)" }) |sql| {
        var made = try conn.run(gpa, sql, &.{});
        made.deinit();
    }
    var r = try conn.run(gpa, health(.sqlite)[0].sql, &.{});
    defer r.deinit();
    try std.testing.expectEqual(@as(usize, 1), r.row_count);
    try std.testing.expectEqualStrings("no_key", r.cell(0, 0).text);
    for (health(.sqlite)[1..]) |item| {
        var other = try conn.run(gpa, item.sql, &.{});
        other.deinit();
    }
}
