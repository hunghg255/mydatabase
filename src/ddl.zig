//! The statements that change a schema: create, rename and drop tables;
//! add, rename, drop and change columns; add and drop indexes. SQLite
//! cannot ALTER a column's type, nullability or default, so those rebuild
//! the table in one transaction, keeping its rows, indexes and foreign keys.
const std = @import("std");
const driver = @import("driver.zig");

pub const ColumnDef = struct {
    name: []const u8,
    type_name: []const u8 = "TEXT",
    primary_key: bool = false,
    not_null: bool = false,
    unique: bool = false,
    /// An SQL expression ('pending', 0, CURRENT_TIMESTAMP), or "" for none.
    default: []const u8 = "",
};

fn q(a: std.mem.Allocator, conn: driver.Conn, name: []const u8) ![]const u8 {
    return conn.quoteIdent(a, name);
}

/// A name a change is about to give, as it will be kept: Oracle folds names
/// it can read unquoted to capitals, and a lower-case one would need quotes
/// in every statement after.
pub fn newName(a: std.mem.Allocator, conn: driver.Conn, name: []const u8) ![]const u8 {
    if (conn.dialect.ddl != .oracle or name.len == 0 or !std.ascii.isAlphabetic(name[0])) return name;
    for (name) |ch| if (!std.ascii.isAlphanumeric(ch) and ch != '_' and ch != '$' and ch != '#') return name;
    return std.ascii.allocUpperString(a, name);
}

fn qNew(a: std.mem.Allocator, conn: driver.Conn, name: []const u8) ![]const u8 {
    return q(a, conn, try newName(a, conn, name));
}

/// The types a new column starts with.
pub const StartTypes = struct { integer: []const u8, text: []const u8, time: []const u8 };

pub fn startTypes(d: driver.Dialect) StartTypes {
    return switch (d.ddl) {
        .oracle => .{ .integer = "NUMBER", .text = "VARCHAR2(255)", .time = "TIMESTAMP" },
        .mysql => .{ .integer = "INT", .text = "VARCHAR(255)", .time = "DATETIME" },
        .mssql => .{ .integer = "INT", .text = "NVARCHAR(255)", .time = "DATETIME2" },
        .standard => .{ .integer = "INTEGER", .text = "TEXT", .time = "TEXT" },
    };
}

/// `name` in brackets, as SQL Server's sp_rename reads names.
fn bracketed(a: std.mem.Allocator, name: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.append(a, '[');
    for (name) |ch| {
        if (ch == ']') try out.append(a, ']');
        try out.append(a, ch);
    }
    try out.append(a, ']');
    return out.items;
}

fn defaultSql(a: std.mem.Allocator, d: []const u8, out: *std.ArrayList(u8)) !void {
    if (d.len == 0) return;
    // An expression that isn't a literal goes in parentheses.
    const literal = d[0] == '\'' or std.ascii.isDigit(d[0]) or d[0] == '-' or std.ascii.eqlIgnoreCase(d, "NULL") or
        std.ascii.eqlIgnoreCase(d, "CURRENT_TIMESTAMP") or std.ascii.eqlIgnoreCase(d, "CURRENT_DATE") or std.ascii.eqlIgnoreCase(d, "CURRENT_TIME") or
        std.ascii.eqlIgnoreCase(d, "TRUE") or std.ascii.eqlIgnoreCase(d, "FALSE") or d[0] == '(';
    if (literal) try out.print(a, " DEFAULT {s}", .{d}) else try out.print(a, " DEFAULT ({s})", .{d});
}

fn columnSql(a: std.mem.Allocator, conn: driver.Conn, c: ColumnDef, inline_pk: bool) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, try qNew(a, conn, c.name));
    if (c.type_name.len > 0) try out.print(a, " {s}", .{c.type_name});
    // Oracle takes the default before the constraints only.
    if (conn.dialect.ddl == .oracle) try defaultSql(a, c.default, &out);
    if (c.primary_key and inline_pk) try out.appendSlice(a, " PRIMARY KEY");
    if (c.not_null and !(c.primary_key and inline_pk)) try out.appendSlice(a, " NOT NULL");
    if (c.unique) try out.appendSlice(a, " UNIQUE");
    if (conn.dialect.ddl != .oracle) try defaultSql(a, c.default, &out);
    return out.items;
}

/// CREATE TABLE with the columns; one key column is written inline, more
/// as a table constraint.
pub fn createTable(a: std.mem.Allocator, conn: driver.Conn, name: []const u8, cols: []const ColumnDef, fks: []const driver.ForeignKey) ![]const u8 {
    var keys: usize = 0;
    for (cols) |c| keys += @intFromBool(c.primary_key);
    var out: std.ArrayList(u8) = .empty;
    try out.print(a, "CREATE TABLE {s} (\n", .{try qNew(a, conn, name)});
    for (cols, 0..) |c, i| {
        if (i > 0) try out.appendSlice(a, ",\n");
        try out.print(a, "  {s}", .{try columnSql(a, conn, c, keys == 1)});
    }
    if (keys > 1) {
        try out.appendSlice(a, ",\n  PRIMARY KEY (");
        var first = true;
        for (cols) |c| if (c.primary_key) {
            if (!first) try out.appendSlice(a, ", ");
            first = false;
            try out.appendSlice(a, try qNew(a, conn, c.name));
        };
        try out.append(a, ')');
    }
    for (fks) |fk| {
        try out.print(a, ",\n  FOREIGN KEY ({s}) REFERENCES {s}({s})", .{ try qNew(a, conn, fk.column), try q(a, conn, fk.ref_table), try q(a, conn, fk.ref_column) });
    }
    try out.appendSlice(a, "\n)");
    return out.items;
}

pub fn renameTable(a: std.mem.Allocator, conn: driver.Conn, from: []const u8, to: []const u8) ![]const u8 {
    if (conn.dialect.ddl == .mssql) return std.fmt.allocPrint(a, "EXEC sp_rename {s}, {s}", .{ try driver.literal(a, conn.dialect, try bracketed(a, from)), try driver.literal(a, conn.dialect, to) });
    return std.fmt.allocPrint(a, "ALTER TABLE {s} RENAME TO {s}", .{ try q(a, conn, from), try qNew(a, conn, to) });
}

pub fn addColumn(a: std.mem.Allocator, conn: driver.Conn, table: []const u8, c: ColumnDef) ![]const u8 {
    const f: []const u8 = try columnSql(a, conn, c, true);
    if (conn.dialect.ddl == .oracle) return std.fmt.allocPrint(a, "ALTER TABLE {s} ADD ({s})", .{ try q(a, conn, table), f });
    if (conn.dialect.ddl == .mssql) return std.fmt.allocPrint(a, "ALTER TABLE {s} ADD {s}", .{ try q(a, conn, table), f });
    return std.fmt.allocPrint(a, "ALTER TABLE {s} ADD COLUMN {s}", .{ try q(a, conn, table), f });
}

pub fn renameColumn(a: std.mem.Allocator, conn: driver.Conn, table: []const u8, from: []const u8, to: []const u8) ![]const u8 {
    if (conn.dialect.ddl == .mssql) {
        const place = try std.fmt.allocPrint(a, "{s}.{s}", .{ try bracketed(a, table), try bracketed(a, from) });
        return std.fmt.allocPrint(a, "EXEC sp_rename {s}, {s}, N'COLUMN'", .{ try driver.literal(a, conn.dialect, place), try driver.literal(a, conn.dialect, to) });
    }
    return std.fmt.allocPrint(a, "ALTER TABLE {s} RENAME COLUMN {s} TO {s}", .{ try q(a, conn, table), try q(a, conn, from), try qNew(a, conn, to) });
}

pub fn dropColumn(a: std.mem.Allocator, conn: driver.Conn, table: []const u8, column: []const u8) ![]const u8 {
    return std.fmt.allocPrint(a, "ALTER TABLE {s} DROP COLUMN {s}", .{ try q(a, conn, table), try q(a, conn, column) });
}

pub fn createIndex(a: std.mem.Allocator, conn: driver.Conn, table: []const u8, name: []const u8, columns: []const []const u8, unique: bool) ![]const u8 {
    var cols: std.ArrayList(u8) = .empty;
    for (columns, 0..) |c, i| {
        if (i > 0) try cols.appendSlice(a, ", ");
        try cols.appendSlice(a, try q(a, conn, c));
    }
    return std.fmt.allocPrint(a, "CREATE {s}INDEX {s} ON {s} ({s})", .{ if (unique) "UNIQUE " else "", try qNew(a, conn, name), try q(a, conn, table), cols.items });
}

pub fn dropIndex(a: std.mem.Allocator, conn: driver.Conn, table: []const u8, name: []const u8) ![]const u8 {
    return switch (conn.dialect.ddl) {
        .mysql, .mssql => std.fmt.allocPrint(a, "DROP INDEX {s} ON {s}", .{ try q(a, conn, name), try q(a, conn, table) }),
        .oracle, .standard => std.fmt.allocPrint(a, "DROP INDEX {s}", .{try q(a, conn, name)}),
    };
}

/// A default as MySQL's information_schema reports it, as SQL again: MySQL
/// gives a string without its quotes, and MariaDB with them.
fn mysqlStoredDefault(a: std.mem.Allocator, d: driver.Dialect, value: []const u8) ![]const u8 {
    if (value.len == 0 or value[0] == '\'' or std.ascii.eqlIgnoreCase(value, "NULL")) return value;
    if (std.fmt.parseFloat(f64, value)) |_| return value else |_| {}
    if (value.len >= 17 and std.ascii.eqlIgnoreCase(value[0..17], "CURRENT_TIMESTAMP")) return value;
    if (value[value.len - 1] == ')') return std.fmt.allocPrint(a, "({s})", .{value});
    return driver.literal(a, d, value);
}

fn isTextType(type_name: []const u8) bool {
    for ([_][]const u8{ "char", "text", "enum", "set" }) |word| if (std.ascii.findIgnoreCase(type_name, word) != null) return true;
    return false;
}

/// MySQL's way: one CHANGE COLUMN that states the column whole, keeping what
/// the form doesn't show.
fn alterMysql(a: std.mem.Allocator, conn: driver.Conn, table: []const u8, old: driver.ColumnInfo, new: ColumnDef) ![]const []const u8 {
    var sql: std.ArrayList(u8) = .empty;
    try sql.print(a, "ALTER TABLE {s} CHANGE COLUMN {s} {s} {s}", .{ try q(a, conn, table), try q(a, conn, old.name), try q(a, conn, new.name), new.type_name });
    if (old.charset_sql.len > 0 and isTextType(new.type_name)) try sql.print(a, " {s}", .{old.charset_sql});
    try sql.appendSlice(a, if (new.not_null) " NOT NULL" else " NULL");
    if (std.mem.eql(u8, old.default orelse "", new.default)) {
        if (new.default.len > 0) try sql.print(a, " DEFAULT {s}", .{try mysqlStoredDefault(a, conn.dialect, new.default)});
    } else try defaultSql(a, new.default, &sql);
    if (old.tail_sql.len > 0) try sql.print(a, " {s}", .{old.tail_sql});
    const out = try a.alloc([]const u8, 1);
    out[0] = sql.items;
    return out;
}

/// SQL Server's way: a default is a constraint of its own, in the way of a
/// change of type, and ALTER COLUMN states the type and NULL together.
fn alterMssql(a: std.mem.Allocator, conn: driver.Conn, table: []const u8, old: driver.ColumnInfo, new: ColumnDef) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    const t = try q(a, conn, table);
    const d = conn.dialect;
    const type_changed = !std.ascii.eqlIgnoreCase(old.type_name, new.type_name) and new.type_name.len > 0;
    const default_changed = !std.mem.eql(u8, old.default orelse "", new.default);
    const had_default = if (old.default) |text| text.len > 0 else false;
    try out.append(a, "BEGIN");
    if (!std.mem.eql(u8, old.name, new.name)) try out.append(a, try renameColumn(a, conn, table, old.name, new.name));
    const name = try q(a, conn, new.name);
    const touch_default = default_changed or (type_changed and had_default);
    if (touch_default and had_default) {
        const drop_prefix = try std.fmt.allocPrint(a, "ALTER TABLE {s} DROP CONSTRAINT ", .{t});
        try out.append(a, try std.fmt.allocPrint(a,
            "DECLARE @n sysname, @s nvarchar(max); SELECT @n = dc.name FROM sys.default_constraints dc JOIN sys.columns c ON c.object_id = dc.parent_object_id AND c.column_id = dc.parent_column_id WHERE dc.parent_object_id = OBJECT_ID({s}) AND c.name = {s}; IF @n IS NOT NULL BEGIN SET @s = {s} + QUOTENAME(@n); EXEC sp_executesql @s; END",
            .{ try driver.literal(a, d, try bracketed(a, table)), try driver.literal(a, d, new.name), try driver.literal(a, d, drop_prefix) },
        ));
    }
    if (type_changed or old.not_null != new.not_null) {
        try out.append(a, try std.fmt.allocPrint(a, "ALTER TABLE {s} ALTER COLUMN {s} {s} {s}", .{ t, name, new.type_name, if (new.not_null) "NOT NULL" else "NULL" }));
    }
    if (touch_default and new.default.len > 0) {
        try out.append(a, try std.fmt.allocPrint(a, "ALTER TABLE {s} ADD DEFAULT {s} FOR {s}", .{ t, new.default, name }));
    }
    try out.append(a, "COMMIT");
    return out.items;
}

/// Oracle's way: MODIFY, each statement committing on its own.
fn alterOracle(a: std.mem.Allocator, conn: driver.Conn, table: []const u8, old: driver.ColumnInfo, new: ColumnDef) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    const t = try q(a, conn, table);
    var name = try q(a, conn, old.name);
    if (!std.mem.eql(u8, old.name, new.name)) {
        try out.append(a, try renameColumn(a, conn, table, old.name, new.name));
        name = try qNew(a, conn, new.name);
    }
    if (!std.ascii.eqlIgnoreCase(old.type_name, new.type_name) and new.type_name.len > 0)
        try out.append(a, try std.fmt.allocPrint(a, "ALTER TABLE {s} MODIFY ({s} {s})", .{ t, name, new.type_name }));
    if (!std.mem.eql(u8, old.default orelse "", new.default))
        try out.append(a, try std.fmt.allocPrint(a, "ALTER TABLE {s} MODIFY ({s} DEFAULT {s})", .{ t, name, if (new.default.len == 0) "NULL" else new.default }));
    if (old.not_null != new.not_null)
        try out.append(a, try std.fmt.allocPrint(a, "ALTER TABLE {s} MODIFY ({s} {s})", .{ t, name, if (new.not_null) "NOT NULL" else "NULL" }));
    return out.items;
}

/// The ALTER TABLE statements that change a column in place, for engines
/// that can (PostgreSQL, Oracle): its name, type, NOT NULL and default, in
/// one transaction where the engine has that for schema changes.
pub fn alterColumn(a: std.mem.Allocator, conn: driver.Conn, table: []const u8, old: driver.ColumnInfo, new: ColumnDef) ![]const []const u8 {
    switch (conn.dialect.ddl) {
        .oracle => return alterOracle(a, conn, table, old, new),
        .mysql => return alterMysql(a, conn, table, old, new),
        .mssql => return alterMssql(a, conn, table, old, new),
        .standard => {},
    }
    var out: std.ArrayList([]const u8) = .empty;
    const t = try q(a, conn, table);
    var name = try q(a, conn, old.name);
    try out.append(a, "BEGIN");
    if (!std.mem.eql(u8, old.name, new.name)) {
        try out.append(a, try renameColumn(a, conn, table, old.name, new.name));
        name = try q(a, conn, new.name);
    }
    if (!std.ascii.eqlIgnoreCase(old.type_name, new.type_name) and new.type_name.len > 0)
        try out.append(a, try std.fmt.allocPrint(a, "ALTER TABLE {s} ALTER COLUMN {s} TYPE {s} USING {s}::{s}", .{ t, name, new.type_name, name, new.type_name }));
    if (old.not_null != new.not_null)
        try out.append(a, try std.fmt.allocPrint(a, "ALTER TABLE {s} ALTER COLUMN {s} {s} NOT NULL", .{ t, name, if (new.not_null) "SET" else "DROP" }));
    if (!std.mem.eql(u8, old.default orelse "", new.default)) {
        if (new.default.len == 0) {
            try out.append(a, try std.fmt.allocPrint(a, "ALTER TABLE {s} ALTER COLUMN {s} DROP DEFAULT", .{ t, name }));
        } else try out.append(a, try std.fmt.allocPrint(a, "ALTER TABLE {s} ALTER COLUMN {s} SET DEFAULT {s}", .{ t, name, new.default }));
    }
    try out.append(a, "COMMIT");
    return out.items;
}

/// A column as it is, for a rebuild.
pub fn fromInfo(c: driver.ColumnInfo) ColumnDef {
    return .{ .name = c.name, .type_name = c.type_name, .primary_key = c.primary_key, .not_null = c.not_null, .default = c.default orelse "" };
}

/// The statements that make `table` again with `cols` (the column at
/// `changed` of the old ones replaced by `new`), keeping its rows,
/// foreign keys and the indexes `index_sql` names (their CREATE text).
pub fn rebuild(a: std.mem.Allocator, conn: driver.Conn, table: []const u8, old: []const driver.ColumnInfo, changed: usize, new: ColumnDef, fks: []const driver.ForeignKey, index_sql: []const []const u8) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    const tmp = try std.fmt.allocPrint(a, "{s}__rebuild", .{table});
    var defs: std.ArrayList(ColumnDef) = .empty;
    var into: std.ArrayList(u8) = .empty;
    var from: std.ArrayList(u8) = .empty;
    for (old, 0..) |c, i| {
        const def = if (i == changed) new else fromInfo(c);
        try defs.append(a, def);
        if (i > 0) {
            try into.appendSlice(a, ", ");
            try from.appendSlice(a, ", ");
        }
        try into.appendSlice(a, try q(a, conn, def.name));
        try from.appendSlice(a, try q(a, conn, c.name));
    }
    // Foreign keys follow a renamed column.
    const keys = try a.dupe(driver.ForeignKey, fks);
    for (keys) |*fk| if (changed < old.len and std.mem.eql(u8, fk.column, old[changed].name)) {
        fk.column = new.name;
    };
    try out.append(a, "PRAGMA foreign_keys = OFF");
    try out.append(a, "BEGIN");
    try out.append(a, try createTable(a, conn, tmp, defs.items, keys));
    try out.append(a, try std.fmt.allocPrint(a, "INSERT INTO {s} ({s}) SELECT {s} FROM {s}", .{ try q(a, conn, tmp), into.items, from.items, try q(a, conn, table) }));
    try out.append(a, try std.fmt.allocPrint(a, "DROP TABLE {s}", .{try q(a, conn, table)}));
    try out.append(a, try renameTable(a, conn, tmp, table));
    for (index_sql) |s| try out.append(a, s);
    try out.append(a, "PRAGMA foreign_key_check");
    try out.append(a, "COMMIT");
    try out.append(a, "PRAGMA foreign_keys = ON");
    return out.items;
}

test "mysql's schema changes" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const conn: driver.Conn = .{ .ptr = undefined, .vtable = undefined, .dialect = .{ .quote = '`', .backslash_escapes = true, .ddl = .mysql } };
    const one = struct {
        fn one(ar: std.mem.Allocator, c: driver.Conn, old: driver.ColumnInfo, new: ColumnDef) ![]const u8 {
            const s = try alterColumn(ar, c, "t", old, new);
            try std.testing.expectEqual(@as(usize, 1), s.len);
            return s[0];
        }
    }.one;
    // A change of type keeps the stored default and what the form doesn't show.
    try std.testing.expectEqualStrings(
        "ALTER TABLE `t` CHANGE COLUMN `a` `a` VARCHAR(20) CHARACTER SET utf8mb4 COLLATE utf8mb4_bin NOT NULL DEFAULT 'pending' COMMENT 'x'",
        try one(a, conn, .{ .name = "a", .type_name = "varchar(10)", .not_null = true, .default = "pending", .primary_key = false, .charset_sql = "CHARACTER SET utf8mb4 COLLATE utf8mb4_bin", .tail_sql = "COMMENT 'x'" }, .{ .name = "a", .type_name = "VARCHAR(20)", .not_null = true, .default = "pending" }),
    );
    // AUTO_INCREMENT stays, and a number takes no character set.
    try std.testing.expectEqualStrings(
        "ALTER TABLE `t` CHANGE COLUMN `id` `key` BIGINT NOT NULL AUTO_INCREMENT",
        try one(a, conn, .{ .name = "id", .type_name = "int", .not_null = true, .default = null, .primary_key = true, .charset_sql = "CHARACTER SET x", .tail_sql = "AUTO_INCREMENT" }, .{ .name = "key", .type_name = "BIGINT", .not_null = true }),
    );
    // A default the user wrote goes as written; each form of a stored one too.
    try std.testing.expectEqualStrings("ALTER TABLE `t` CHANGE COLUMN `a` `a` int NULL DEFAULT 5", try one(a, conn, .{ .name = "a", .type_name = "int", .not_null = true, .default = "1", .primary_key = false }, .{ .name = "a", .type_name = "int", .default = "5" }));
    try std.testing.expectEqualStrings("0.5", try mysqlStoredDefault(a, conn.dialect, "0.5"));
    try std.testing.expectEqualStrings("'x'", try mysqlStoredDefault(a, conn.dialect, "'x'"));
    try std.testing.expectEqualStrings("CURRENT_TIMESTAMP(6)", try mysqlStoredDefault(a, conn.dialect, "CURRENT_TIMESTAMP(6)"));
    try std.testing.expectEqualStrings("(uuid())", try mysqlStoredDefault(a, conn.dialect, "uuid()"));
    try std.testing.expectEqualStrings("'o''k'", try mysqlStoredDefault(a, conn.dialect, "o'k"));
    try std.testing.expectEqualStrings("DROP INDEX `i` ON `t`", try dropIndex(a, conn, "t", "i"));
    try std.testing.expectEqualStrings("ALTER TABLE `t` ADD COLUMN `n` VARCHAR(255)", try addColumn(a, conn, "t", .{ .name = "n", .type_name = "VARCHAR(255)" }));
}

test "sql server's schema changes" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const conn: driver.Conn = .{ .ptr = undefined, .vtable = undefined, .dialect = .{ .string_prefix = "N", .ddl = .mssql } };
    try std.testing.expectEqualStrings("ALTER TABLE \"t\" ADD \"n\" INT NOT NULL", try addColumn(a, conn, "t", .{ .name = "n", .type_name = "INT", .not_null = true }));
    try std.testing.expectEqualStrings("EXEC sp_rename N'[t].[a]', N'b', N'COLUMN'", try renameColumn(a, conn, "t", "a", "b"));
    try std.testing.expectEqualStrings("EXEC sp_rename N'[o''k]', N'b'", try renameTable(a, conn, "o'k", "b"));
    try std.testing.expectEqualStrings("DROP INDEX \"i\" ON \"t\"", try dropIndex(a, conn, "t", "i"));

    // Only NOT NULL: the type goes with it, and the default stays.
    const plain = try alterColumn(a, conn, "t", .{ .name = "a", .type_name = "int", .not_null = false, .default = "((0))", .primary_key = false }, .{ .name = "a", .type_name = "int", .not_null = true, .default = "((0))" });
    try std.testing.expectEqual(@as(usize, 3), plain.len);
    try std.testing.expectEqualStrings("ALTER TABLE \"t\" ALTER COLUMN \"a\" int NOT NULL", plain[1]);

    // A new type: the default's constraint comes off and goes back on.
    const typed = try alterColumn(a, conn, "t", .{ .name = "a", .type_name = "int", .not_null = false, .default = "((0))", .primary_key = false }, .{ .name = "b", .type_name = "bigint", .default = "((0))" });
    try std.testing.expectEqual(@as(usize, 6), typed.len);
    try std.testing.expectEqualStrings("BEGIN", typed[0]);
    try std.testing.expectEqualStrings("EXEC sp_rename N'[t].[a]', N'b', N'COLUMN'", typed[1]);
    try std.testing.expect(std.mem.indexOf(u8, typed[2], "OBJECT_ID(N'[t]') AND c.name = N'b'") != null);
    try std.testing.expect(std.mem.indexOf(u8, typed[2], "SET @s = N'ALTER TABLE \"t\" DROP CONSTRAINT ' + QUOTENAME(@n)") != null);
    try std.testing.expectEqualStrings("ALTER TABLE \"t\" ALTER COLUMN \"b\" bigint NULL", typed[3]);
    try std.testing.expectEqualStrings("ALTER TABLE \"t\" ADD DEFAULT ((0)) FOR \"b\"", typed[4]);
    try std.testing.expectEqualStrings("COMMIT", typed[5]);

    // A default removed, with no other change, touches nothing else.
    const gone = try alterColumn(a, conn, "t", .{ .name = "a", .type_name = "int", .not_null = false, .default = "((0))", .primary_key = false }, .{ .name = "a", .type_name = "int" });
    try std.testing.expectEqual(@as(usize, 3), gone.len);
    try std.testing.expect(std.mem.startsWith(u8, gone[1], "DECLARE"));
}

test "oracle's schema changes" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const conn: driver.Conn = .{ .ptr = undefined, .vtable = undefined, .dialect = .{ .ddl = .oracle } };
    try std.testing.expectEqualStrings("ALTER TABLE \"T\" ADD (\"NOTE\" VARCHAR2(9) DEFAULT 'x' NOT NULL)", try addColumn(a, conn, "T", .{ .name = "note", .type_name = "VARCHAR2(9)", .not_null = true, .default = "'x'" }));
    try std.testing.expectEqualStrings("ALTER TABLE \"T\" ADD (\"Tên\" NUMBER)", try addColumn(a, conn, "T", .{ .name = "Tên", .type_name = "NUMBER" }));
    try std.testing.expectEqualStrings("ALTER TABLE \"T\" RENAME TO \"U\"", try renameTable(a, conn, "T", "u"));
    try std.testing.expectEqualStrings("CREATE TABLE \"P\" (\n  \"ID\" NUMBER PRIMARY KEY,\n  \"AT\" TIMESTAMP DEFAULT CURRENT_TIMESTAMP\n)", try createTable(a, conn, "p", &.{ .{ .name = "id", .type_name = "NUMBER", .primary_key = true }, .{ .name = "at", .type_name = "TIMESTAMP", .default = "CURRENT_TIMESTAMP" } }, &.{}));
    const stmts = try alterColumn(a, conn, "T", .{ .name = "A", .type_name = "NUMBER", .not_null = true, .default = "1", .primary_key = false }, .{ .name = "b", .type_name = "VARCHAR2(9)", .not_null = false, .default = "" });
    try std.testing.expectEqual(@as(usize, 4), stmts.len);
    try std.testing.expectEqualStrings("ALTER TABLE \"T\" RENAME COLUMN \"A\" TO \"B\"", stmts[0]);
    try std.testing.expectEqualStrings("ALTER TABLE \"T\" MODIFY (\"B\" VARCHAR2(9))", stmts[1]);
    try std.testing.expectEqualStrings("ALTER TABLE \"T\" MODIFY (\"B\" DEFAULT NULL)", stmts[2]);
    try std.testing.expectEqualStrings("ALTER TABLE \"T\" MODIFY (\"B\" NULL)", stmts[3]);
}

test "ddl" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var msg: []const u8 = "";
    const conn = @import("sqlite_driver.zig").SqliteConn.open(std.testing.allocator, ":memory:", false, &msg) catch return error.SkipZigTest;
    defer conn.close();
    const sql = try createTable(a, conn, "people", &.{
        .{ .name = "id", .type_name = "INTEGER", .primary_key = true },
        .{ .name = "name", .not_null = true, .default = "'x'" },
        .{ .name = "at", .default = "datetime('now')" },
    }, &.{});
    try std.testing.expectEqualStrings("CREATE TABLE \"people\" (\n  \"id\" INTEGER PRIMARY KEY,\n  \"name\" TEXT NOT NULL DEFAULT 'x',\n  \"at\" TEXT DEFAULT (datetime('now'))\n)", sql);
    var r = try conn.run(std.testing.allocator, sql, &.{});
    r.deinit();
    var ins = try conn.run(std.testing.allocator, "INSERT INTO people (name) VALUES ('Ada')", &.{});
    ins.deinit();

    // A rebuild changes a column's type and name, keeping the rows.
    const old = try conn.columns(a, "people");
    const stmts = try rebuild(a, conn, "people", old, 1, .{ .name = "full_name", .type_name = "VARCHAR(80)", .not_null = true }, &.{}, &.{});
    for (stmts) |st| {
        var rr = try conn.run(std.testing.allocator, st, &.{});
        rr.deinit();
    }
    var rows = try conn.run(std.testing.allocator, "SELECT full_name FROM people", &.{});
    defer rows.deinit();
    try std.testing.expectEqualStrings("Ada", rows.cell(0, 0).text);
    const cols = try conn.columns(a, "people");
    try std.testing.expectEqualStrings("VARCHAR(80)", cols[1].type_name);
}
