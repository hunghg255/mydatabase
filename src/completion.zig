//! Completion in the SQL editor: keywords, tables and views, the columns
//! of the tables a statement names (by their aliases too, after `alias.`),
//! and snippets, filtered by the word before the caret.
const std = @import("std");
const driver = @import("driver.zig");
const sqlformat = @import("sqlformat.zig");

pub const Kind = enum { keyword, table, view, column, snippet };

pub const Item = struct {
    label: []const u8,
    /// What replaces the word (the label when empty).
    insert: []const u8 = "",
    kind: Kind,
    detail: []const u8 = "",

    pub fn text(i: Item) []const u8 {
        return if (i.insert.len > 0) i.insert else i.label;
    }
};

pub const snippets = [_]Item{
    .{ .label = "sel", .insert = "SELECT *\nFROM ", .kind = .snippet, .detail = "SELECT * FROM …" },
    .{ .label = "selw", .insert = "SELECT *\nFROM table\nWHERE ", .kind = .snippet, .detail = "SELECT … WHERE" },
    .{ .label = "ins", .insert = "INSERT INTO table (column)\nVALUES (value);", .kind = .snippet, .detail = "INSERT INTO …" },
    .{ .label = "upd", .insert = "UPDATE table\nSET column = value\nWHERE id = ;", .kind = .snippet, .detail = "UPDATE … SET … WHERE" },
    .{ .label = "del", .insert = "DELETE FROM table\nWHERE id = ;", .kind = .snippet, .detail = "DELETE … WHERE" },
    .{ .label = "join", .insert = "JOIN table t ON t.id = ", .kind = .snippet, .detail = "JOIN … ON" },
    .{ .label = "cte", .insert = "WITH name AS (\n  SELECT *\n  FROM table\n)\nSELECT *\nFROM name;", .kind = .snippet, .detail = "WITH … AS" },
    .{ .label = "ct", .insert = "CREATE TABLE name (\n  id INTEGER PRIMARY KEY,\n  created_at TEXT DEFAULT (datetime('now'))\n);", .kind = .snippet, .detail = "CREATE TABLE" },
    .{ .label = "ci", .insert = "CREATE INDEX name ON table (column);", .kind = .snippet, .detail = "CREATE INDEX" },
};

/// The word being typed: the bytes before `caret` that are a name, with
/// a `qualifier.` before it, if any.
pub const Word = struct {
    start: usize,
    prefix: []const u8,
    qualifier: []const u8 = "",
};

fn nameChar(ch: u8) bool {
    return std.ascii.isAlphanumeric(ch) or ch == '_' or ch >= 0x80;
}

pub fn wordAt(text: []const u8, caret: usize) Word {
    var s = @min(caret, text.len);
    while (s > 0 and nameChar(text[s - 1])) s -= 1;
    var w: Word = .{ .start = s, .prefix = text[s..@min(caret, text.len)] };
    if (s > 0 and text[s - 1] == '.') {
        var q = s - 1;
        while (q > 0 and nameChar(text[q - 1])) q -= 1;
        w.qualifier = text[q .. s - 1];
    }
    return w;
}

/// A table a statement names (after FROM, JOIN, UPDATE, INTO), with its alias.
pub const Ref = struct { table: []const u8, alias: []const u8 = "" };

/// The tables `sql` names, among `known` (by name, any case).
pub fn tablesIn(a: std.mem.Allocator, sql: []const u8, known: []const driver.TableInfo) ![]Ref {
    var out: std.ArrayList(Ref) = .empty;
    var words: std.ArrayList([]const u8) = .empty;
    var i: usize = 0;
    while (i < sql.len) {
        if (sql[i] == '"' or sql[i] == '`' or sql[i] == '[') {
            const close: u8 = if (sql[i] == '[') ']' else sql[i];
            const s = i + 1;
            i = std.mem.indexOfScalarPos(u8, sql, s, close) orelse sql.len;
            try words.append(a, sql[s..i]);
            i += 1;
        } else if (sql[i] == '\'') {
            i = (std.mem.indexOfScalarPos(u8, sql, i + 1, '\'') orelse sql.len) + 1;
        } else if (nameChar(sql[i])) {
            const s = i;
            while (i < sql.len and nameChar(sql[i])) i += 1;
            try words.append(a, sql[s..i]);
        } else {
            if (sql[i] == ',') try words.append(a, ",");
            i += 1;
        }
    }
    const w = words.items;
    for (w, 0..) |word, k| {
        const lead = std.ascii.eqlIgnoreCase(word, "from") or std.ascii.eqlIgnoreCase(word, "join") or
            std.ascii.eqlIgnoreCase(word, "update") or std.ascii.eqlIgnoreCase(word, "into") or std.mem.eql(u8, word, ",");
        if (!lead or k + 1 >= w.len) continue;
        const name = w[k + 1];
        const table = for (known) |t| {
            if (std.ascii.eqlIgnoreCase(t.name, name)) break t.name;
        } else continue;
        var alias: []const u8 = "";
        if (k + 2 < w.len) {
            var j = k + 2;
            if (std.ascii.eqlIgnoreCase(w[j], "as") and j + 1 < w.len) j += 1;
            if (!isClauseWord(w[j]) and !std.mem.eql(u8, w[j], ",")) alias = w[j];
        }
        try out.append(a, .{ .table = table, .alias = alias });
    }
    return out.items;
}

fn isClauseWord(w: []const u8) bool {
    const words = [_][]const u8{ "where", "join", "left", "right", "inner", "cross", "full", "on", "group", "order", "limit", "set", "values", "having", "union", "natural", "using", "offset" };
    for (words) |k| if (std.ascii.eqlIgnoreCase(k, w)) return true;
    return false;
}

fn startsIgnoreCase(s: []const u8, prefix: []const u8) bool {
    return s.len >= prefix.len and std.ascii.eqlIgnoreCase(s[0..prefix.len], prefix);
}

/// Where the columns of a table come from (the session's cache).
pub const Columns = struct {
    ctx: *anyopaque,
    of: *const fn (ctx: *anyopaque, table: []const u8) []const driver.ColumnInfo,
};

/// The items for the word at the caret, best first, at most `max`.
pub fn items(a: std.mem.Allocator, sql: []const u8, word: Word, known: []const driver.TableInfo, cols: Columns, max: usize) ![]Item {
    var out: std.ArrayList(Item) = .empty;
    const refs = try tablesIn(a, sql, known);
    if (word.qualifier.len > 0) {
        // `alias.` or `table.`: that table's columns.
        for (refs) |r| {
            if (!std.ascii.eqlIgnoreCase(r.alias, word.qualifier) and !std.ascii.eqlIgnoreCase(r.table, word.qualifier)) continue;
            for (cols.of(cols.ctx, r.table)) |c| if (startsIgnoreCase(c.name, word.prefix)) {
                try out.append(a, .{ .label = c.name, .kind = .column, .detail = c.type_name });
            };
            break;
        }
        // A table the statement doesn't name yet.
        if (out.items.len == 0) for (known) |t| if (std.ascii.eqlIgnoreCase(t.name, word.qualifier)) {
            for (cols.of(cols.ctx, t.name)) |c| if (startsIgnoreCase(c.name, word.prefix)) {
                try out.append(a, .{ .label = c.name, .kind = .column, .detail = c.type_name });
            };
        };
        return out.items[0..@min(out.items.len, max)];
    }
    if (word.prefix.len == 0) return &.{};
    // Columns of the tables named, then tables, keywords and snippets.
    for (refs) |r| for (cols.of(cols.ctx, r.table)) |c| if (startsIgnoreCase(c.name, word.prefix)) {
        var dup = false;
        for (out.items) |o| dup = dup or std.mem.eql(u8, o.label, c.name);
        if (!dup) try out.append(a, .{ .label = c.name, .kind = .column, .detail = r.table });
    };
    for (known) |t| if (startsIgnoreCase(t.name, word.prefix)) {
        try out.append(a, .{ .label = t.name, .kind = if (t.kind == .view) .view else .table });
    };
    for (sqlformat.keywords) |k| if (startsIgnoreCase(k, word.prefix) and !std.ascii.eqlIgnoreCase(k, word.prefix)) {
        const upper = try std.ascii.allocUpperString(a, k);
        try out.append(a, .{ .label = upper, .kind = .keyword });
    };
    for (snippets) |sn| if (startsIgnoreCase(sn.label, word.prefix)) try out.append(a, sn);
    return out.items[0..@min(out.items.len, max)];
}

test "word and tables" {
    const w = wordAt("select c.na", 11);
    try std.testing.expectEqualStrings("na", w.prefix);
    try std.testing.expectEqualStrings("c", w.qualifier);
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const known = [_]driver.TableInfo{ .{ .name = "customers", .kind = .table }, .{ .name = "orders", .kind = .table } };
    const refs = try tablesIn(arena.allocator(), "select * from customers c join orders as o on o.id = c.id where", &known);
    try std.testing.expectEqual(@as(usize, 2), refs.len);
    try std.testing.expectEqualStrings("c", refs[0].alias);
    try std.testing.expectEqualStrings("o", refs[1].alias);
}

test "items for an alias" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const known = [_]driver.TableInfo{.{ .name = "customers", .kind = .table }};
    const Fake = struct {
        fn of(_: *anyopaque, _: []const u8) []const driver.ColumnInfo {
            const cols = [_]driver.ColumnInfo{
                .{ .name = "id", .type_name = "INTEGER", .not_null = true, .default = null, .primary_key = true },
                .{ .name = "name", .type_name = "TEXT", .not_null = false, .default = null, .primary_key = false },
            };
            return &cols;
        }
    };
    var dummy: u8 = 0;
    const sql = "select c.n from customers c";
    const got = try items(arena.allocator(), sql, wordAt(sql, 10), &known, .{ .ctx = &dummy, .of = Fake.of }, 10);
    try std.testing.expectEqual(@as(usize, 1), got.len);
    try std.testing.expectEqualStrings("name", got[0].label);
    const kw = try items(arena.allocator(), "sel", wordAt("sel", 3), &known, .{ .ctx = &dummy, .of = Fake.of }, 10);
    try std.testing.expectEqualStrings("SELECT", kw[0].label);
}
