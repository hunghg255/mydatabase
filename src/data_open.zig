//! Opening a data file without a database: its rows go into a table of a private
//! in-memory SQLite database, with a type for each column as its values say.
const std = @import("std");
const driver = @import("driver.zig");
const data_file = @import("data_file.zig");

/// A table's name from a file's: letters, digits and underscores.
pub fn tableName(a: std.mem.Allocator, path: []const u8) ![]const u8 {
    const stem = std.fs.path.stem(path);
    const out = try a.dupe(u8, if (stem.len > 0) stem else "data");
    for (out) |*ch| if (!std.ascii.isAlphanumeric(ch.*) and ch.* != '_' and ch.* < 0x80) {
        ch.* = '_';
    };
    return out;
}

fn typeOf(rows: data_file.Rows, col: usize) []const u8 {
    var ints = true;
    var reals = true;
    var any = false;
    for (rows[1..]) |row| {
        if (col >= row.len or row[col].len == 0) continue;
        any = true;
        const v = row[col];
        // Leading zeros and long digits are codes: they stay as written.
        const digits = if (v[0] == '-') v[1..] else v;
        if (digits.len > 1 and digits[0] == '0' and digits[1] != '.') return "TEXT";
        if (digits.len > 15) return "TEXT";
        if (ints and (std.fmt.parseInt(i64, v, 10) catch null) == null) ints = false;
        if (reals and !isPlainReal(v)) reals = false;
        if (!ints and !reals) return "TEXT";
    }
    if (!any) return "TEXT";
    return if (ints) "INTEGER" else "REAL";
}

/// Digits with one point, unlike what parseFloat also takes (inf, nan, 1e5).
fn isPlainReal(v: []const u8) bool {
    const s = if (v[0] == '-') v[1..] else v;
    if (s.len == 0) return false;
    var points: usize = 0;
    for (s) |ch| {
        if (ch == '.') {
            points += 1;
        } else if (!std.ascii.isDigit(ch)) return false;
    }
    return points <= 1;
}

/// Creates `table` from `rows`, whose first holds the column names, and fills it.
/// Returns how many rows went in.
pub fn load(a: std.mem.Allocator, gpa: std.mem.Allocator, conn: driver.Conn, table: []const u8, rows: data_file.Rows) !usize {
    if (rows.len == 0 or rows[0].len == 0) return error.Empty;
    const header = rows[0];
    var defs: std.ArrayList(u8) = .empty;
    var names: std.ArrayList(u8) = .empty;
    var marks: std.ArrayList(u8) = .empty;
    for (header, 0..) |name, i| {
        if (i > 0) {
            try defs.appendSlice(a, ", ");
            try names.appendSlice(a, ", ");
            try marks.appendSlice(a, ", ");
        }
        const label = if (std.mem.trim(u8, name, " ").len > 0) name else try std.fmt.allocPrint(a, "column_{d}", .{i + 1});
        const quoted = try conn.quoteIdent(a, label);
        try defs.print(a, "{s} {s}", .{ quoted, typeOf(rows, i) });
        try names.appendSlice(a, quoted);
        try marks.appendSlice(a, try conn.placeholder(a, i + 1));
    }
    const t = try conn.quoteIdent(a, table);
    var made = try conn.run(gpa, try std.fmt.allocPrint(a, "CREATE TABLE {s} ({s})", .{ t, defs.items }), &.{});
    made.deinit();
    const insert = try std.fmt.allocPrint(a, "INSERT INTO {s} ({s}) VALUES ({s})", .{ t, names.items, marks.items });
    const params = try a.alloc(driver.Param, header.len);
    var begun = try conn.run(gpa, "BEGIN", &.{});
    begun.deinit();
    for (rows[1..]) |row| {
        for (params, 0..) |*p, i| p.* = if (i < row.len and row[i].len > 0) .{ .text = row[i] } else .null;
        var r = try conn.run(gpa, insert, params);
        r.deinit();
    }
    var done = try conn.run(gpa, "COMMIT", &.{});
    done.deinit();
    return rows.len - 1;
}

test "a file becomes a table with types that keep its values" {
    const gpa = std.testing.allocator;
    var msg: []const u8 = "";
    const conn = @import("sqlite_driver.zig").SqliteConn.open(gpa, ":memory:", false, &msg) catch return error.SkipZigTest;
    defer conn.close();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const rows = try data_file.parse(a, "people.csv", "id,code,price,name\n1,007,1.5,Lan\n2,010,2,\n");
    const table = try tableName(a, "C:/x/my people.csv");
    try std.testing.expectEqualStrings("my_people", table);
    try std.testing.expectEqual(@as(usize, 2), try load(a, gpa, conn, table, rows));
    var rs = try conn.run(gpa, "SELECT id + 1, code, price * 2, name FROM my_people ORDER BY id", &.{});
    defer rs.deinit();
    try std.testing.expectEqualStrings("2", rs.cell(0, 0).text);
    try std.testing.expectEqualStrings("007", rs.cell(0, 1).text);
    try std.testing.expectEqualStrings("3", rs.cell(0, 2).text);
    try std.testing.expect(rs.cell(1, 3).is_null);
}
