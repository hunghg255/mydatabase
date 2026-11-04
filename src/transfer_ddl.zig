//! A table for the target of a copy, when it has none: its columns from the
//! source, with types the target's engine has.
const std = @import("std");
const driver = @import("driver.zig");

const Class = enum { integer, decimal, real, text, binary, date, datetime, boolean };

fn classOf(type_name: []const u8) Class {
    var buf: [64]u8 = undefined;
    const t = std.ascii.lowerString(&buf, type_name[0..@min(type_name.len, buf.len)]);
    const has = struct {
        fn in(s: []const u8, part: []const u8) bool {
            return std.mem.indexOf(u8, s, part) != null;
        }
    }.in;
    if (has(t, "bool") or std.mem.eql(u8, t, "bit") or std.mem.eql(u8, t, "tinyint(1)")) return .boolean;
    if (has(t, "blob") or has(t, "binary") or has(t, "bytea") or std.mem.startsWith(u8, t, "raw")) return .binary;
    if (has(t, "timestamp") or has(t, "datetime")) return .datetime;
    if (has(t, "date")) return .date;
    if (has(t, "dec") or has(t, "numeric") or has(t, "money")) return .decimal;
    if (std.mem.startsWith(u8, t, "number")) return if (has(t, ",")) .decimal else .integer;
    if (has(t, "real") or has(t, "floa") or has(t, "doub")) return .real;
    if (has(t, "int") or has(t, "serial")) return .integer;
    return .text;
}

/// A type of `kind` for a value of `class`.
fn typeFor(kind: driver.Kind, class: Class) []const u8 {
    return switch (kind) {
        .oracle => switch (class) {
            .integer => "NUMBER(19)",
            .decimal => "NUMBER",
            .real => "BINARY_DOUBLE",
            .text => "CLOB",
            .binary => "BLOB",
            .date => "DATE",
            .datetime => "TIMESTAMP",
            .boolean => "NUMBER(1)",
        },
        .mssql => switch (class) {
            .integer => "BIGINT",
            .decimal => "DECIMAL(38,10)",
            .real => "FLOAT",
            .text => "NVARCHAR(MAX)",
            .binary => "VARBINARY(MAX)",
            .date => "DATE",
            .datetime => "DATETIME2",
            .boolean => "BIT",
        },
        .mysql => switch (class) {
            .integer => "BIGINT",
            .decimal => "DECIMAL(38,10)",
            .real => "DOUBLE",
            .text => "LONGTEXT",
            .binary => "LONGBLOB",
            .date => "DATE",
            .datetime => "DATETIME(6)",
            .boolean => "TINYINT(1)",
        },
        .postgres, .duckdb => switch (class) {
            .integer => "BIGINT",
            .decimal => "NUMERIC",
            .real => "DOUBLE PRECISION",
            .text => "TEXT",
            .binary => if (kind == .duckdb) "BLOB" else "BYTEA",
            .date => "DATE",
            .datetime => "TIMESTAMP",
            .boolean => "BOOLEAN",
        },
        .clickhouse => switch (class) {
            .integer => "Int64",
            .decimal => "Decimal(38,10)",
            .real => "Float64",
            .text, .binary => "String",
            .date => "Date",
            .datetime => "DateTime",
            .boolean => "Bool",
        },
        else => switch (class) {
            .integer, .boolean => "INTEGER",
            .decimal => "NUMERIC",
            .real => "REAL",
            .text => "TEXT",
            .binary => "BLOB",
            .date, .datetime => "TEXT",
        },
    };
}

/// CREATE TABLE for `table` on `to`, from `columns` as `from` describes them:
/// the same types between the same engines. Defaults stay behind, since they
/// are the source's expressions; NOT NULL and the primary key go along.
pub fn createTable(a: std.mem.Allocator, from: driver.Kind, to: driver.Kind, q: u8, table: []const u8, columns: []const driver.ColumnInfo) ![]const u8 {
    if (columns.len == 0) return error.NoColumns;
    var out: std.ArrayList(u8) = .empty;
    try out.print(a, "CREATE TABLE {s} (", .{try driver.quote(a, table, q)});
    var keys: std.ArrayList(u8) = .empty;
    for (columns, 0..) |col, i| {
        if (i > 0) try out.appendSlice(a, ", ");
        const class = classOf(col.type_name);
        var type_name = if (from == to and col.type_name.len > 0) col.type_name else typeFor(to, class);
        // A key can't be an unbounded text on these.
        if (col.primary_key and class == .text and from != to) type_name = switch (to) {
            .mysql => "VARCHAR(255)",
            .mssql => "NVARCHAR(450)",
            .oracle => "VARCHAR2(255)",
            else => type_name,
        };
        try out.print(a, "{s} {s}", .{ try driver.quote(a, col.name, q), type_name });
        if (col.not_null or col.primary_key) try out.appendSlice(a, " NOT NULL");
        if (col.primary_key) {
            if (keys.items.len > 0) try keys.appendSlice(a, ", ");
            try keys.appendSlice(a, try driver.quote(a, col.name, q));
        }
    }
    if (keys.items.len > 0) try out.print(a, ", PRIMARY KEY ({s})", .{keys.items});
    try out.append(a, ')');
    return out.items;
}

test "types cross engines" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cols = [_]driver.ColumnInfo{
        .{ .name = "ID", .type_name = "NUMBER(10)", .not_null = true, .default = null, .primary_key = true },
        .{ .name = "AMOUNT", .type_name = "NUMBER(12,2)", .not_null = false, .default = null, .primary_key = false },
        .{ .name = "NOTE", .type_name = "VARCHAR2(40)", .not_null = false, .default = null, .primary_key = false },
        .{ .name = "AT", .type_name = "TIMESTAMP(6)", .not_null = false, .default = null, .primary_key = false },
    };
    try std.testing.expectEqualStrings(
        "CREATE TABLE \"t\" (\"ID\" BIGINT NOT NULL, \"AMOUNT\" NUMERIC, \"NOTE\" TEXT, \"AT\" TIMESTAMP, PRIMARY KEY (\"ID\"))",
        try createTable(a, .oracle, .postgres, '"', "t", &cols),
    );
    try std.testing.expectEqualStrings(
        "CREATE TABLE \"t\" (\"ID\" NUMBER(10) NOT NULL, \"AMOUNT\" NUMBER(12,2), \"NOTE\" VARCHAR2(40), \"AT\" TIMESTAMP(6), PRIMARY KEY (\"ID\"))",
        try createTable(a, .oracle, .oracle, '"', "t", &cols),
    );
    try std.testing.expectError(error.NoColumns, createTable(a, .oracle, .oracle, '"', "t", &.{}));
}
