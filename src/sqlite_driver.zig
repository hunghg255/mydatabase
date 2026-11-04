//! The SQLite driver, over myzig's sqlite plugin (the system's library,
//! loaded at run time: nothing is linked or shipped).
const std = @import("std");
const sqlite = @import("sqlite");
const driver = @import("driver.zig");

const Conn = driver.Conn;
const Error = Conn.Error;

pub const SqliteConn = struct {
    gpa: std.mem.Allocator,
    db: sqlite.Db,
    err_buf: [512]u8 = undefined,
    err_len: usize = 0,

    const vtable: Conn.VTable = .{
        .close = close,
        .tables = tables,
        .columns = columns,
        .indexes = indexes,
        .ddl = ddl,
        .foreign_keys = foreignKeys,
        .referencing = referencing,
        .routines = routines,
        .run = run,
        .last_error = lastError,
        .interrupt = interrupt,
    };

    /// Opens the file at `path` (or ":memory:").
    /// On `error.Failed`, `message.*` says why (a static string).
    pub fn open(gpa: std.mem.Allocator, path: []const u8, read_only: bool, message: *[]const u8) error{ Failed, OutOfMemory }!Conn {
        const self = try gpa.create(SqliteConn);
        errdefer gpa.destroy(self);
        self.* = .{ .gpa = gpa, .db = undefined };
        self.db = sqlite.Db.open(path, .{ .read_only = read_only }) catch |e| {
            message.* = switch (e) {
                error.SqliteMissing => "SQLite library not found on this system",
                error.Sqlite => "SQLite could not open the file",
                else => @errorName(e),
            };
            return error.Failed;
        };
        return .{ .ptr = self, .vtable = &vtable, .dialect = .{ .quote = '"', .row_id = "rowid" } };
    }

    fn from(ptr: *anyopaque) *SqliteConn {
        return @ptrCast(@alignCast(ptr));
    }

    fn close(ptr: *anyopaque) void {
        const self = from(ptr);
        self.db.close();
        self.gpa.destroy(self);
    }

    fn interrupt(ptr: *anyopaque) void {
        from(ptr).db.interrupt();
    }

    fn lastError(ptr: *anyopaque) []const u8 {
        const self = from(ptr);
        return self.err_buf[0..self.err_len];
    }

    fn fail(self: *SqliteConn, e: anyerror) Error {
        if (e == error.OutOfMemory) return error.OutOfMemory;
        // SQLite's own message where it has one (a constraint's names the
        // column), else the error's name.
        const diag = self.db.diagnostics.text();
        const msg = if (diag.len > 0 and e != error.MultipleStatements and e != error.WrongParameterCount) diag else @errorName(e);
        self.err_len = @min(msg.len, self.err_buf.len);
        @memcpy(self.err_buf[0..self.err_len], msg[0..self.err_len]);
        return error.Failed;
    }

    fn tables(ptr: *anyopaque, arena: std.mem.Allocator) Error![]driver.TableInfo {
        const self = from(ptr);
        const Row = struct { name: []const u8, type: []const u8 };
        const rows = self.db.all(Row, arena,
            \\SELECT name, type FROM sqlite_schema
            \\WHERE type IN ('table', 'view') AND name NOT LIKE 'sqlite_%'
            \\ORDER BY type, name COLLATE NOCASE
        , .{}) catch |e| return self.fail(e);
        const out = try arena.alloc(driver.TableInfo, rows.len);
        for (rows, out) |r, *o| o.* = .{ .name = r.name, .kind = if (std.mem.eql(u8, r.type, "view")) .view else .table };
        return out;
    }

    fn columns(ptr: *anyopaque, arena: std.mem.Allocator, table: []const u8) Error![]driver.ColumnInfo {
        const self = from(ptr);
        const Row = struct { name: []const u8, type: []const u8, notnull: i64, dflt_value: ?[]const u8 = null, pk: i64 };
        const rows = self.db.all(Row, arena, "SELECT name, type, \"notnull\", dflt_value, pk FROM pragma_table_info(?)", .{table}) catch |e| return self.fail(e);
        const out = try arena.alloc(driver.ColumnInfo, rows.len);
        for (rows, out) |r, *o| o.* = .{
            .name = r.name,
            .type_name = r.type,
            .not_null = r.notnull != 0,
            .default = r.dflt_value,
            .primary_key = r.pk != 0,
        };
        return out;
    }

    fn indexes(ptr: *anyopaque, arena: std.mem.Allocator, table: []const u8) Error![]driver.IndexInfo {
        const self = from(ptr);
        const Row = struct { name: []const u8, unique: i64, cols: ?[]const u8 = null };
        const rows = self.db.all(Row, arena,
            \\SELECT il.name AS name, il."unique" AS "unique",
            \\  (SELECT group_concat(ii.name, ', ') FROM pragma_index_info(il.name) ii) AS cols
            \\FROM pragma_index_list(?) il ORDER BY il.name
        , .{table}) catch |e| return self.fail(e);
        const out = try arena.alloc(driver.IndexInfo, rows.len);
        for (rows, out) |r, *o| o.* = .{ .name = r.name, .unique = r.unique != 0, .columns = r.cols orelse "" };
        return out;
    }

    fn foreignKeys(ptr: *anyopaque, arena: std.mem.Allocator, table: []const u8) Error![]driver.ForeignKey {
        const self = from(ptr);
        const Row = struct { from: []const u8, table: []const u8, to: ?[]const u8 = null };
        const rows = self.db.all(Row, arena, "SELECT \"from\", \"table\", \"to\" FROM pragma_foreign_key_list(?) ORDER BY id, seq", .{table}) catch |e| return self.fail(e);
        const out = try arena.alloc(driver.ForeignKey, rows.len);
        for (rows, out) |r, *o| o.* = .{ .column = r.from, .ref_table = r.table, .ref_column = r.to orelse "rowid" };
        return out;
    }

    fn referencing(ptr: *anyopaque, arena: std.mem.Allocator, table: []const u8) Error![]driver.Reference {
        const self = from(ptr);
        const Row = struct { name: []const u8, from: []const u8, to: []const u8 };
        // A key that names no column points at the table's primary key.
        const rows = self.db.all(Row, arena,
            \\SELECT m.name AS name, f."from" AS "from",
            \\  COALESCE(f."to", (SELECT p.name FROM pragma_table_info(?) p WHERE p.pk = 1), 'rowid') AS "to"
            \\FROM sqlite_schema m, pragma_foreign_key_list(m.name) f
            \\WHERE m.type = 'table' AND f."table" = ? ORDER BY m.name, f."from"
        , .{ table, table }) catch return &.{};
        const out = try arena.alloc(driver.Reference, rows.len);
        for (rows, out) |r, *o| o.* = .{ .table = r.name, .column = r.from, .ref_column = r.to };
        return out;
    }

    fn routines(ptr: *anyopaque, arena: std.mem.Allocator) Error![]driver.Routine {
        const self = from(ptr);
        const Row = struct { name: []const u8, tbl_name: []const u8, sql: ?[]const u8 = null };
        const rows = self.db.all(Row, arena, "SELECT name, tbl_name, sql FROM sqlite_schema WHERE type = 'trigger' ORDER BY name", .{}) catch |e| return self.fail(e);
        const out = try arena.alloc(driver.Routine, rows.len);
        for (rows, out) |r, *o| o.* = .{ .name = r.name, .kind = "trigger", .table = r.tbl_name, .definition = r.sql orelse "" };
        return out;
    }

    fn ddl(ptr: *anyopaque, arena: std.mem.Allocator, table: []const u8) Error!?[]const u8 {
        const self = from(ptr);
        const Row = struct { sql: ?[]const u8 = null };
        const row = self.db.one(Row, arena, "SELECT sql FROM sqlite_schema WHERE name = ?", .{table}) catch |e| return self.fail(e);
        return if (row) |r| r.sql else null;
    }

    fn run(ptr: *anyopaque, gpa: std.mem.Allocator, sql: []const u8, params: []const driver.Param) Error!driver.ResultSet {
        const self = from(ptr);
        var result: driver.ResultSet = .init(gpa);
        errdefer result.deinit();
        const arena = result.arena.allocator();

        var st = self.db.prepare(sql) catch |e| return self.fail(e);
        defer st.finalize();
        var values: [64]sqlite.Value = undefined;
        if (params.len > values.len) return error.Unsupported;
        for (params, 0..) |p, i| values[i] = switch (p) {
            .null => .null,
            .text => |t| .{ .text = t },
            .integer => |n| .{ .integer = n },
        };
        st.bindValues(values[0..params.len]) catch |e| return self.fail(e);

        const n = st.columnCount();
        if (n == 0) {
            const r = st.run() catch |e| return self.fail(e);
            result.affected = r.changes;
            return result;
        }
        const names = try arena.alloc([]const u8, n);
        for (names, 0..) |*c, i| c.* = try arena.dupe(u8, st.columnName(i));
        result.columns = names;

        var cells: std.ArrayList(driver.Cell) = .empty;
        while (st.step() catch |e| return self.fail(e)) {
            if (result.row_count >= driver.rowLimit()) {
                result.truncated = true;
                break;
            }
            for (0..n) |i| {
                const v = st.value(arena, i) catch |e| return self.fail(e);
                try cells.append(arena, try cellOf(arena, v));
            }
            result.row_count += 1;
        }
        result.cells = cells.items;
        return result;
    }
};

/// A value as the grid shows it.
pub fn cellOf(arena: std.mem.Allocator, v: sqlite.Value) !driver.Cell {
    return switch (v) {
        .null => .{ .text = "NULL", .is_null = true },
        .integer => |n| .{ .text = try std.fmt.allocPrint(arena, "{d}", .{n}), .number = true },
        .real => |f| .{ .text = try std.fmt.allocPrint(arena, "{d}", .{f}), .number = true },
        .text => |t| .{ .text = t },
        .blob => |b| .{ .text = try std.fmt.allocPrint(arena, "<BLOB {d} bytes>", .{b.len}) },
    };
}

test "sqlite driver round trip" {
    const gpa = std.testing.allocator;
    var msg: []const u8 = "";
    const conn = SqliteConn.open(gpa, ":memory:", false, &msg) catch return error.SkipZigTest;
    defer conn.close();
    var r0 = try conn.run(gpa, "CREATE TABLE t (id INTEGER PRIMARY KEY, name TEXT NOT NULL, note TEXT)", &.{});
    r0.deinit();
    var r1 = try conn.run(gpa, "INSERT INTO t (name, note) VALUES (?, ?)", &.{ .{ .text = "Ada" }, .null });
    try std.testing.expectEqual(@as(?i64, 1), r1.affected);
    r1.deinit();
    var rows = try conn.run(gpa, "SELECT id, name, note FROM t", &.{});
    defer rows.deinit();
    try std.testing.expectEqual(@as(usize, 1), rows.row_count);
    try std.testing.expectEqualStrings("Ada", rows.cell(0, 1).text);
    try std.testing.expect(rows.cell(0, 2).is_null);

    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const ts = try conn.tables(arena.allocator());
    try std.testing.expectEqual(@as(usize, 1), ts.len);
    const cols = try conn.columns(arena.allocator(), "t");
    try std.testing.expectEqual(@as(usize, 3), cols.len);
    try std.testing.expect(cols[0].primary_key);
    try std.testing.expect(cols[1].not_null);

    try std.testing.expectError(error.Failed, conn.run(gpa, "SELECT nope FROM t", &.{}));
    try std.testing.expect(conn.lastError().len > 0);
}
