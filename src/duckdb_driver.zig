//! The DuckDB driver: DuckDB's C API from the library the user has
//! (duckdb.dll, libduckdb.so, libduckdb.dylib, or the path in
//! `MYDATABASE_DUCKDB`), loaded at run time: nothing is compiled or linked.
//! Parameters are written in as literals; rows are read as text.
const std = @import("std");
const builtin = @import("builtin");
const driver = @import("driver.zig");
const dynlib = @import("dynlib.zig");

const Conn = driver.Conn;
const Error = Conn.Error;

const Database = ?*opaque {};
const Connection = ?*opaque {};

/// duckdb.h's duckdb_result (its fields are the library's).
const Result = extern struct {
    column_count: u64 = 0,
    row_count: u64 = 0,
    rows_changed: u64 = 0,
    columns: ?*anyopaque = null,
    error_message: ?[*:0]u8 = null,
    internal_data: ?*anyopaque = null,
};

const Api = struct {
    duckdb_open: *const fn (path: ?[*:0]const u8, out: *Database) callconv(.c) c_int,
    duckdb_close: *const fn (db: *Database) callconv(.c) void,
    duckdb_connect: *const fn (db: Database, out: *Connection) callconv(.c) c_int,
    duckdb_disconnect: *const fn (con: *Connection) callconv(.c) void,
    duckdb_interrupt: *const fn (con: Connection) callconv(.c) void,
    duckdb_query: *const fn (con: Connection, sql: [*:0]const u8, out: *Result) callconv(.c) c_int,
    duckdb_destroy_result: *const fn (r: *Result) callconv(.c) void,
    duckdb_column_count: *const fn (r: *Result) callconv(.c) u64,
    duckdb_row_count: *const fn (r: *Result) callconv(.c) u64,
    duckdb_rows_changed: *const fn (r: *Result) callconv(.c) u64,
    duckdb_column_name: *const fn (r: *Result, col: u64) callconv(.c) ?[*:0]const u8,
    duckdb_column_type: *const fn (r: *Result, col: u64) callconv(.c) c_int,
    duckdb_value_varchar: *const fn (r: *Result, col: u64, row: u64) callconv(.c) ?[*:0]u8,
    duckdb_value_is_null: *const fn (r: *Result, col: u64, row: u64) callconv(.c) bool,
    duckdb_result_error: *const fn (r: *Result) callconv(.c) ?[*:0]const u8,
    duckdb_free: *const fn (p: ?*anyopaque) callconv(.c) void,
};

var api: Api = undefined;
var load_state: std.atomic.Value(u8) = .init(0);

fn load() !*const Api {
    // 0 not tried, 1 loading, 2 loaded, 3 missing.
    while (true) switch (load_state.load(.acquire)) {
        2 => return &api,
        3 => return error.DuckDbMissing,
        0 => if (load_state.cmpxchgStrong(0, 1, .acquire, .monotonic) == null) {
            load_state.store(if (loadOnce()) 2 else 3, .release);
        },
        else => std.atomic.spinLoopHint(),
    };
}

const candidates: []const [:0]const u8 = switch (builtin.os.tag) {
    .windows => &.{ "duckdb.dll", "C:\\Program Files\\DuckDB\\duckdb.dll" },
    .macos => &.{ "libduckdb.dylib", "/opt/homebrew/lib/libduckdb.dylib", "/usr/local/lib/libduckdb.dylib" },
    else => &.{ "libduckdb.so", "/usr/lib/libduckdb.so", "/usr/local/lib/libduckdb.so" },
};

fn loadOnce() bool {
    var custom: [512:0]u8 = undefined;
    if (dynlib.env("MYDATABASE_DUCKDB", &custom)) |p| return dynlib.load(Api, &api, p);
    for (candidates) |name| if (dynlib.load(Api, &api, name)) return true;
    return false;
}

pub const DuckConn = struct {
    gpa: std.mem.Allocator,
    a: *const Api,
    db: Database = null,
    con: Connection = null,
    err_buf: [1024]u8 = undefined,
    err_len: usize = 0,

    const vtable: Conn.VTable = .{
        .close = close,
        .tables = tables,
        .columns = columns,
        .indexes = indexes,
        .ddl = ddl,
        .foreign_keys = foreignKeys,
        .routines = routines,
        .run = run,
        .last_error = lastError,
        .interrupt = interrupt,
    };

    pub const dialect: driver.Dialect = .{ .quote = '"', .row_id = "rowid" };

    /// Opens the database file at `path` (":memory:" for one in memory).
    pub fn open(gpa: std.mem.Allocator, path: []const u8, message: *[]const u8) error{ Failed, OutOfMemory }!Conn {
        const a = load() catch {
            message.* = "DuckDB's library (duckdb.dll / libduckdb) isn't installed";
            return error.Failed;
        };
        const self = try gpa.create(DuckConn);
        errdefer gpa.destroy(self);
        self.* = .{ .gpa = gpa, .a = a };
        const z = try gpa.dupeSentinel(u8, path, 0);
        defer gpa.free(z);
        if (a.duckdb_open(if (std.mem.eql(u8, path, ":memory:")) null else z.ptr, &self.db) != 0) {
            message.* = "DuckDB couldn't open the file";
            return error.Failed;
        }
        if (a.duckdb_connect(self.db, &self.con) != 0) {
            a.duckdb_close(&self.db);
            message.* = "DuckDB couldn't connect";
            return error.Failed;
        }
        return .{ .ptr = self, .vtable = &vtable, .dialect = dialect };
    }

    fn from(ptr: *anyopaque) *DuckConn {
        return @ptrCast(@alignCast(ptr));
    }

    fn close(ptr: *anyopaque) void {
        const self = from(ptr);
        self.a.duckdb_disconnect(&self.con);
        self.a.duckdb_close(&self.db);
        self.gpa.destroy(self);
    }

    fn lastError(ptr: *anyopaque) []const u8 {
        const self = from(ptr);
        return self.err_buf[0..self.err_len];
    }

    fn interrupt(ptr: *anyopaque) void {
        const self = from(ptr);
        self.a.duckdb_interrupt(self.con);
    }

    fn failWith(self: *DuckConn, msg: []const u8) error{Failed} {
        self.err_len = @min(msg.len, self.err_buf.len);
        @memcpy(self.err_buf[0..self.err_len], msg[0..self.err_len]);
        return error.Failed;
    }

    fn run(ptr: *anyopaque, gpa: std.mem.Allocator, sql: []const u8, params: []const driver.Param) Error!driver.ResultSet {
        const self = from(ptr);
        const a = self.a;
        var result: driver.ResultSet = .init(gpa);
        errdefer result.deinit();
        const ar = result.arena.allocator();
        const text = try driver.interpolate(ar, sql, params);
        const z = try ar.dupeSentinel(u8, text, 0);
        var r: Result = .{};
        defer a.duckdb_destroy_result(&r);
        if (a.duckdb_query(self.con, z.ptr, &r) != 0) {
            const msg = if (a.duckdb_result_error(&r)) |m| std.mem.span(m) else "DuckDB failed";
            return self.failWith(msg);
        }
        const ncols = a.duckdb_column_count(&r);
        const nrows = a.duckdb_row_count(&r);
        if (ncols == 0) {
            result.affected = @intCast(a.duckdb_rows_changed(&r));
            return result;
        }
        const names = try ar.alloc([]const u8, ncols);
        const numeric = try ar.alloc(bool, ncols);
        for (names, numeric, 0..) |*n, *num, col| {
            n.* = try ar.dupe(u8, if (a.duckdb_column_name(&r, col)) |s| std.mem.span(s) else "?");
            const t = a.duckdb_column_type(&r, col);
            num.* = (t >= 2 and t <= 11) or t == 16 or t == 19;
        }
        result.columns = names;
        const rows: usize = @intCast(@min(nrows, driver.rowLimit()));
        result.truncated = nrows > driver.rowLimit();
        const cells = try ar.alloc(driver.Cell, rows * ncols);
        for (0..rows) |row| for (0..ncols) |col| {
            const cell = &cells[row * ncols + col];
            if (a.duckdb_value_is_null(&r, col, row)) {
                cell.* = .{ .text = "NULL", .is_null = true };
                continue;
            }
            const v = a.duckdb_value_varchar(&r, col, row);
            defer a.duckdb_free(@ptrCast(v));
            cell.* = .{ .text = try ar.dupe(u8, if (v) |s| std.mem.span(s) else ""), .number = numeric[col] };
        };
        result.cells = cells;
        result.row_count = rows;
        return result;
    }

    fn tables(ptr: *anyopaque, arena: std.mem.Allocator) Error![]driver.TableInfo {
        var r = try run(ptr, from(ptr).gpa, "SELECT table_name, table_type FROM information_schema.tables WHERE table_schema = current_schema() ORDER BY table_type, lower(table_name)", &.{});
        defer r.deinit();
        const out = try arena.alloc(driver.TableInfo, r.row_count);
        for (out, 0..) |*o, i| o.* = .{ .name = try arena.dupe(u8, r.cell(i, 0).text), .kind = if (std.mem.eql(u8, r.cell(i, 1).text, "VIEW")) .view else .table };
        return out;
    }

    fn columns(ptr: *anyopaque, arena: std.mem.Allocator, table: []const u8) Error![]driver.ColumnInfo {
        var r = try run(ptr, from(ptr).gpa,
            \\SELECT c.column_name, c.data_type, c.is_nullable, c.column_default,
            \\  EXISTS (SELECT 1 FROM duckdb_constraints() k WHERE k.table_name = c.table_name AND k.constraint_type = 'PRIMARY KEY' AND list_contains(k.constraint_column_names, c.column_name))
            \\FROM information_schema.columns c WHERE c.table_schema = current_schema() AND c.table_name = ? ORDER BY c.ordinal_position
        , &.{.{ .text = table }});
        defer r.deinit();
        const out = try arena.alloc(driver.ColumnInfo, r.row_count);
        for (out, 0..) |*o, i| o.* = .{
            .name = try arena.dupe(u8, r.cell(i, 0).text),
            .type_name = try arena.dupe(u8, r.cell(i, 1).text),
            .not_null = std.mem.eql(u8, r.cell(i, 2).text, "NO"),
            .default = if (r.cell(i, 3).is_null) null else try arena.dupe(u8, r.cell(i, 3).text),
            .primary_key = std.mem.eql(u8, r.cell(i, 4).text, "true"),
        };
        return out;
    }

    fn indexes(ptr: *anyopaque, arena: std.mem.Allocator, table: []const u8) Error![]driver.IndexInfo {
        var r = run(ptr, from(ptr).gpa, "SELECT index_name, is_unique, expressions FROM duckdb_indexes() WHERE table_name = ?", &.{.{ .text = table }}) catch return &.{};
        defer r.deinit();
        const out = try arena.alloc(driver.IndexInfo, r.row_count);
        for (out, 0..) |*o, i| o.* = .{ .name = try arena.dupe(u8, r.cell(i, 0).text), .unique = std.mem.eql(u8, r.cell(i, 1).text, "true"), .columns = try arena.dupe(u8, r.cell(i, 2).text) };
        return out;
    }

    fn ddl(ptr: *anyopaque, arena: std.mem.Allocator, table: []const u8) Error!?[]const u8 {
        var r = run(ptr, from(ptr).gpa, "SELECT sql FROM duckdb_tables() WHERE table_name = ? UNION ALL SELECT sql FROM duckdb_views() WHERE view_name = ?", &.{ .{ .text = table }, .{ .text = table } }) catch return null;
        defer r.deinit();
        if (r.row_count == 0 or r.cell(0, 0).is_null) return null;
        return try arena.dupe(u8, r.cell(0, 0).text);
    }

    fn foreignKeys(_: *anyopaque, _: std.mem.Allocator, _: []const u8) Error![]driver.ForeignKey {
        return &.{};
    }
    fn routines(_: *anyopaque, _: std.mem.Allocator) Error![]driver.Routine {
        return &.{};
    }
};

test "duckdb, where its library is installed" {
    const gpa = std.testing.allocator;
    var msg: []const u8 = "";
    const conn = DuckConn.open(gpa, ":memory:", &msg) catch return error.SkipZigTest;
    defer conn.close();
    var r = try conn.run(gpa, "CREATE TABLE t (id INTEGER PRIMARY KEY, name VARCHAR)", &.{});
    r.deinit();
    var r2 = try conn.run(gpa, "INSERT INTO t VALUES (1, ?)", &.{.{ .text = "it's" }});
    r2.deinit();
    var rs = try conn.run(gpa, "SELECT id, name FROM t", &.{});
    defer rs.deinit();
    try std.testing.expectEqualStrings("it's", rs.cell(0, 1).text);
}
