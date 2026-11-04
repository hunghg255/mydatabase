//! Splits SQL text into statements at the semicolons outside strings,
//! quoted identifiers and comments, so the editor can run a script, the
//! selection, or the statement under the caret.
const std = @import("std");

pub const Range = struct { start: usize, end: usize };

/// The statements of `sql`, trimmed, without their semicolons; empty ones
/// (comments only) left out.
pub fn split(gpa: std.mem.Allocator, sql: []const u8) ![]Range {
    var out: std.ArrayList(Range) = .empty;
    errdefer out.deinit(gpa);
    var start: usize = 0;
    var i: usize = 0;
    // Inside a trigger's BEGIN ... END (and CASE ... END within it),
    // semicolons end its statements, not the trigger.
    var depth: usize = 0;
    var words: usize = 0;
    var trigger = false;
    while (i < sql.len) {
        const ch = sql[i];
        if (std.ascii.isAlphabetic(ch) or ch == '_') {
            const w0 = i;
            while (i < sql.len and (std.ascii.isAlphanumeric(sql[i]) or sql[i] == '_')) i += 1;
            const w = sql[w0..i];
            words += 1;
            if (words <= 4 and std.ascii.eqlIgnoreCase(w, "trigger")) trigger = true;
            if (trigger) {
                if (std.ascii.eqlIgnoreCase(w, "begin")) {
                    depth += 1;
                } else if (depth > 0 and std.ascii.eqlIgnoreCase(w, "case")) {
                    depth += 1;
                } else if (depth > 0 and std.ascii.eqlIgnoreCase(w, "end")) depth -= 1;
            }
            continue;
        }
        switch (ch) {
            ';' => if (depth > 0) {
                i += 1;
                continue;
            },
            else => {},
        }
        if (ch == ';') {
            try push(gpa, &out, sql, start, i);
            i += 1;
            start = i;
            words = 0;
            trigger = false;
            continue;
        }
        switch (ch) {
            '\'', '"', '`' => i = skipQuoted(sql, i, ch),
            '[' => i = skipQuoted(sql, i, ']'),
            '-' => if (i + 1 < sql.len and sql[i + 1] == '-') {
                i = std.mem.indexOfScalarPos(u8, sql, i, '\n') orelse sql.len;
            } else {
                i += 1;
            },
            '/' => if (i + 1 < sql.len and sql[i + 1] == '*') {
                i = if (std.mem.indexOfPos(u8, sql, i + 2, "*/")) |e| e + 2 else sql.len;
            } else {
                i += 1;
            },
            ';' => {
                try push(gpa, &out, sql, start, i);
                i += 1;
                start = i;
            },
            else => i += 1,
        }
    }
    try push(gpa, &out, sql, start, sql.len);
    return out.toOwnedSlice(gpa);
}

/// The statement holding byte `at` (the caret), or the one before it when
/// the caret is past the last semicolon on blank text.
pub fn at(ranges: []const Range, pos: usize) ?Range {
    var best: ?Range = null;
    for (ranges) |r| {
        if (r.start <= pos) best = r;
        if (pos <= r.end) return if (r.start <= pos) r else best orelse r;
    }
    return best;
}

fn skipQuoted(sql: []const u8, open: usize, close: u8) usize {
    var i = open + 1;
    while (i < sql.len) : (i += 1) {
        if (sql[i] == close) {
            // A doubled quote is the quote itself.
            if (i + 1 < sql.len and sql[i + 1] == close and close != ']') {
                i += 1;
                continue;
            }
            return i + 1;
        }
    }
    return sql.len;
}

fn push(gpa: std.mem.Allocator, out: *std.ArrayList(Range), sql: []const u8, a: usize, b: usize) !void {
    var s = a;
    var e = b;
    while (s < e and std.ascii.isWhitespace(sql[s])) s += 1;
    while (e > s and std.ascii.isWhitespace(sql[e - 1])) e -= 1;
    if (onlyComments(sql[s..e])) return;
    try out.append(gpa, .{ .start = s, .end = e });
}

fn onlyComments(s: []const u8) bool {
    var i: usize = 0;
    while (i < s.len) {
        if (std.ascii.isWhitespace(s[i])) {
            i += 1;
        } else if (std.mem.startsWith(u8, s[i..], "--")) {
            i = std.mem.indexOfScalarPos(u8, s, i, '\n') orelse s.len;
        } else if (std.mem.startsWith(u8, s[i..], "/*")) {
            i = if (std.mem.indexOfPos(u8, s, i + 2, "*/")) |e| e + 2 else s.len;
        } else return false;
    }
    return true;
}

/// Whether a statement reads rows (so a table view can page it).
pub fn isSelect(stmt: []const u8) bool {
    var it = std.mem.tokenizeAny(u8, stmt, " \t\r\n(");
    const first = it.next() orelse return false;
    inline for (.{ "select", "with", "pragma", "explain", "values", "show", "describe" }) |kw| {
        if (std.ascii.eqlIgnoreCase(first, kw)) return true;
    }
    return false;
}

test "split respects strings and comments" {
    const gpa = std.testing.allocator;
    const sql = "select 'a;b' ; -- c;d\n insert into \"x;y\" values (1);/* ; */ ; select 2";
    const r = try split(gpa, sql);
    defer gpa.free(r);
    try std.testing.expectEqual(@as(usize, 3), r.len);
    try std.testing.expectEqualStrings("select 'a;b'", sql[r[0].start..r[0].end]);
    try std.testing.expectEqualStrings("-- c;d\n insert into \"x;y\" values (1)", sql[r[1].start..r[1].end]);
    try std.testing.expectEqualStrings("select 2", sql[r[2].start..r[2].end]);
}

test "a trigger's body stays one statement" {
    const gpa = std.testing.allocator;
    const sql = "create trigger t after insert on a begin update b set x = case when 1 then 2 end; delete from c; end; select 1";
    const r = try split(gpa, sql);
    defer gpa.free(r);
    try std.testing.expectEqual(@as(usize, 2), r.len);
    try std.testing.expectEqualStrings("select 1", sql[r[1].start..r[1].end]);
}

test "statement at the caret" {
    const gpa = std.testing.allocator;
    const sql = "select 1;\nselect 2;\n";
    const r = try split(gpa, sql);
    defer gpa.free(r);
    try std.testing.expectEqual(@as(usize, 0), at(r, 3).?.start);
    try std.testing.expectEqual(@as(usize, 10), at(r, 12).?.start);
    try std.testing.expectEqual(@as(usize, 10), at(r, sql.len).?.start);
}

test "isSelect" {
    try std.testing.expect(isSelect("  SELECT * from t"));
    try std.testing.expect(isSelect("with x as (select 1) select * from x"));
    try std.testing.expect(!isSelect("update t set a = 1"));
}
