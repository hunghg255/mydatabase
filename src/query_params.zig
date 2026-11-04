//! `:name` placeholders in a statement: finding them outside strings,
//! comments and casts, and writing their values in as literals.
const std = @import("std");
const driver = @import("driver.zig");

pub const Kind = enum { text, number, null };
pub const kind_labels = [_][]const u8{ "Text", "Number", "NULL" };

/// A placeholder's place in its statement: `:` to the end of the name.
const Found = struct { start: usize, end: usize };

/// Statements that define code keep their colons: `:NEW.id` in a trigger,
/// and PL/SQL's own binds.
fn takesParams(sql: []const u8) bool {
    var it = std.mem.tokenizeAny(u8, sql, " \t\r\n(");
    const first = it.next() orelse return false;
    for ([_][]const u8{ "create", "declare", "begin" }) |word| if (std.ascii.eqlIgnoreCase(first, word)) return false;
    return true;
}

fn nameChar(ch: u8) bool {
    return std.ascii.isAlphanumeric(ch) or ch == '_';
}

/// The `$tag$` that opens at `i`, or null when none does.
fn dollarTag(sql: []const u8, i: usize) ?[]const u8 {
    var j = i + 1;
    while (j < sql.len and nameChar(sql[j])) j += 1;
    if (j >= sql.len or sql[j] != '$') return null;
    return sql[i .. j + 1];
}

/// The next placeholder from `from` on.
fn next(sql: []const u8, from: usize) ?Found {
    var i = from;
    while (i < sql.len) {
        const ch = sql[i];
        switch (ch) {
            '\'', '"', '`' => {
                i += 1;
                while (i < sql.len and sql[i] != ch) i += 1;
                i += 1;
            },
            '-' => {
                if (i + 1 < sql.len and sql[i + 1] == '-') {
                    i = std.mem.indexOfScalarPos(u8, sql, i, '\n') orelse sql.len;
                } else i += 1;
            },
            '/' => {
                if (i + 1 < sql.len and sql[i + 1] == '*') {
                    const end = std.mem.indexOfPos(u8, sql, i + 2, "*/") orelse sql.len;
                    i = @min(end + 2, sql.len);
                } else i += 1;
            },
            '$' => {
                if (dollarTag(sql, i)) |tag| {
                    const end = std.mem.indexOfPos(u8, sql, i + tag.len, tag) orelse sql.len;
                    i = @min(end + tag.len, sql.len);
                } else i += 1;
            },
            ':' => {
                // Not a cast (::), a slice or a time (1:2), or a := assignment.
                const before: u8 = if (i > 0) sql[i - 1] else ' ';
                const after: u8 = if (i + 1 < sql.len) sql[i + 1] else ' ';
                if (before == ':' or before == ']' or nameChar(before) or after == ':' or !(std.ascii.isAlphabetic(after) or after == '_')) {
                    i += 1;
                    continue;
                }
                var e = i + 1;
                while (e < sql.len and nameChar(sql[e])) e += 1;
                return .{ .start = i, .end = e };
            },
            else => i += 1,
        }
    }
    return null;
}

/// The names in `stmts`, each once, in the order they first come.
pub fn names(a: std.mem.Allocator, stmts: []const []const u8) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    for (stmts) |sql| {
        if (!takesParams(sql)) continue;
        var at: usize = 0;
        found: while (next(sql, at)) |f| {
            at = f.end;
            const name = sql[f.start + 1 .. f.end];
            for (out.items) |have| if (std.mem.eql(u8, have, name)) continue :found;
            try out.append(a, name);
        }
    }
    return out.items;
}

/// `sql` with each placeholder replaced by what `literal` gives for its name.
pub fn substitute(a: std.mem.Allocator, sql: []const u8, ctx: anytype, literal: fn (@TypeOf(ctx), []const u8) []const u8) ![]const u8 {
    if (!takesParams(sql)) return sql;
    var out: std.ArrayList(u8) = .empty;
    var at: usize = 0;
    while (next(sql, at)) |f| {
        try out.appendSlice(a, sql[at..f.start]);
        try out.appendSlice(a, literal(ctx, sql[f.start + 1 .. f.end]));
        at = f.end;
    }
    try out.appendSlice(a, sql[at..]);
    return out.items;
}

/// A value as SQL, or null when a number isn't one.
pub fn literalOf(a: std.mem.Allocator, d: driver.Dialect, kind: Kind, value: []const u8) !?[]const u8 {
    return switch (kind) {
        .null => "NULL",
        .text => try driver.literal(a, d, value),
        .number => number: {
            const v = std.mem.trim(u8, value, " ");
            _ = std.fmt.parseFloat(f64, v) catch break :number null;
            // Only digits, a sign, a point and an exponent: not inf or nan.
            for (v) |ch| if (!std.ascii.isDigit(ch) and std.mem.indexOfScalar(u8, "+-.eE", ch) == null) break :number null;
            break :number v;
        },
    };
}

const testing = std.testing;

test "what counts as a parameter" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const found = try names(a, &.{
        "SELECT ':no', \":no\", `:no`, a::int, b[1:2], '12:30' -- :no\n/* :no */ FROM t WHERE x = :id AND y = :status OR z = :id",
        "SELECT @v := 1, $$ :no $$, $tag$ :no $tag$ WHERE at > :since AND (v=:_x)",
    });
    try testing.expectEqual(@as(usize, 4), found.len);
    try testing.expectEqualStrings("id", found[0]);
    try testing.expectEqualStrings("status", found[1]);
    try testing.expectEqualStrings("since", found[2]);
    try testing.expectEqualStrings("_x", found[3]);
    try testing.expectEqual(@as(usize, 0), (try names(a, &.{"CREATE TRIGGER t BEFORE INSERT ON x BEGIN :NEW.a := :b; END;"})).len);
    try testing.expectEqual(@as(usize, 0), (try names(a, &.{"BEGIN :x := 1; END;"})).len);
}

test "values go in as literals" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const out = try substitute(a, "SELECT ':id' WHERE a = :id AND b = :id", @as(u8, 0), struct {
        fn f(_: u8, name: []const u8) []const u8 {
            return if (std.mem.eql(u8, name, "id")) "7" else "?";
        }
    }.f);
    try testing.expectEqualStrings("SELECT ':id' WHERE a = 7 AND b = 7", out);

    try testing.expectEqualStrings("'o''k'", (try literalOf(a, .{}, .text, "o'k")).?);
    try testing.expectEqualStrings("'a\\\\'' OR 1=1'", (try literalOf(a, .{ .backslash_escapes = true }, .text, "a\\' OR 1=1")).?);
    try testing.expectEqualStrings("N'Việt'", (try literalOf(a, .{ .string_prefix = "N" }, .text, "Việt")).?);
    try testing.expectEqualStrings("NULL", (try literalOf(a, .{}, .null, "x")).?);
    try testing.expectEqualStrings("-1.5e3", (try literalOf(a, .{}, .number, " -1.5e3 ")).?);
    try testing.expect((try literalOf(a, .{}, .number, "1; DROP TABLE t")) == null);
    try testing.expect((try literalOf(a, .{}, .number, "nan")) == null);
    try testing.expect((try literalOf(a, .{}, .number, "inf")) == null);
}
