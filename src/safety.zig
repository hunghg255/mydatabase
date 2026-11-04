//! Safe Mode: what a statement does, as far as its words show, and what a
//! connection's level asks before running it.
const std = @import("std");

pub const Level = enum {
    /// Asks only before DROP, TRUNCATE, and DELETE or UPDATE without WHERE.
    off,
    /// Also asks before every other write.
    confirm_writes,
    /// Refuses every statement that does not read.
    read_only,

    pub fn label(l: Level) []const u8 {
        return switch (l) {
            .off => "Off",
            .confirm_writes => "Confirm Writes",
            .read_only => "Read-Only",
        };
    }
};

pub const level_labels = [_][]const u8{ "Off", "Confirm Writes", "Read-Only" };

pub const Verdict = enum { run, confirm, refuse };

/// The words of a statement outside strings, quoted names and comments,
/// lowercased into `buf` (up to its size).
fn words(stmt: []const u8, buf: []u8) []const u8 {
    var n: usize = 0;
    var i: usize = 0;
    while (i < stmt.len and n < buf.len) {
        const ch = stmt[i];
        if (ch == '\'' or ch == '"' or ch == '`' or ch == '[') {
            const close: u8 = if (ch == '[') ']' else ch;
            i += 1;
            while (i < stmt.len and stmt[i] != close) i += 1;
            i += 1;
            buf[n] = ' ';
            n += 1;
        } else if (std.mem.startsWith(u8, stmt[i..], "--")) {
            i = std.mem.indexOfScalarPos(u8, stmt, i, '\n') orelse stmt.len;
        } else if (std.mem.startsWith(u8, stmt[i..], "/*")) {
            i = if (std.mem.indexOfPos(u8, stmt, i + 2, "*/")) |e| e + 2 else stmt.len;
        } else {
            buf[n] = if (std.ascii.isAlphanumeric(ch) or ch == '_') std.ascii.toLower(ch) else ' ';
            n += 1;
            i += 1;
        }
    }
    return buf[0..n];
}

fn has(text: []const u8, word: []const u8) bool {
    var it = std.mem.tokenizeScalar(u8, text, ' ');
    while (it.next()) |w| if (std.mem.eql(u8, w, word)) return true;
    return false;
}

fn first(text: []const u8) []const u8 {
    var it = std.mem.tokenizeScalar(u8, text, ' ');
    return it.next() orelse "";
}

/// Reads and changes nothing: SELECT (and WITH, VALUES, EXPLAIN) without a
/// write inside, and SQLite's PRAGMAs that only read (no `=`).
pub fn isRead(stmt: []const u8) bool {
    var buf: [4096]u8 = undefined;
    const w = words(stmt, &buf);
    const f = first(w);
    const reads = [_][]const u8{ "select", "with", "values", "explain", "show", "describe", "desc" };
    for (reads) |r| if (std.mem.eql(u8, f, r)) {
        for ([_][]const u8{ "insert", "update", "delete", "replace", "create", "drop", "alter" }) |bad| {
            if (has(w, bad)) return false;
        }
        return true;
    };
    if (std.mem.eql(u8, f, "pragma")) return std.mem.indexOfScalar(u8, stmt, '=') == null;
    return false;
}

/// Loses data at once: DROP, TRUNCATE, and DELETE or UPDATE of every row.
pub fn isDangerous(stmt: []const u8) bool {
    var buf: [4096]u8 = undefined;
    const w = words(stmt, &buf);
    const f = first(w);
    if (std.mem.eql(u8, f, "drop") or std.mem.eql(u8, f, "truncate")) return true;
    if (std.mem.eql(u8, f, "delete") or std.mem.eql(u8, f, "update")) return !has(w, "where");
    return false;
}

pub fn verdict(level: Level, stmt: []const u8) Verdict {
    if (isRead(stmt)) return .run;
    return switch (level) {
        .read_only => .refuse,
        .confirm_writes => .confirm,
        .off => if (isDangerous(stmt)) .confirm else .run,
    };
}

/// The verdict for a script: the strictest of its statements'.
pub fn verdictAll(level: Level, stmts: []const []const u8) Verdict {
    var v: Verdict = .run;
    for (stmts) |s| v = @enumFromInt(@max(@intFromEnum(v), @intFromEnum(verdict(level, s))));
    return v;
}

test "reads" {
    try std.testing.expect(isRead("SELECT * FROM t WHERE name = 'drop table'"));
    try std.testing.expect(isRead("with x as (select 1) select * from x"));
    try std.testing.expect(!isRead("with x as (select 1) delete from t"));
    try std.testing.expect(isRead("pragma table_info(t)"));
    try std.testing.expect(!isRead("pragma foreign_keys = on"));
    try std.testing.expect(!isRead("insert into t values (1)"));
}

test "dangerous" {
    try std.testing.expect(isDangerous("DROP TABLE t"));
    try std.testing.expect(isDangerous("delete from t"));
    try std.testing.expect(!isDangerous("delete from t where id = 1"));
    try std.testing.expect(isDangerous("update t set a = 'where'"));
    try std.testing.expect(!isDangerous("insert into t values (1)"));
}

test "verdicts" {
    try std.testing.expectEqual(Verdict.run, verdict(.off, "insert into t values (1)"));
    try std.testing.expectEqual(Verdict.confirm, verdict(.off, "delete from t"));
    try std.testing.expectEqual(Verdict.confirm, verdict(.confirm_writes, "insert into t values (1)"));
    try std.testing.expectEqual(Verdict.refuse, verdict(.read_only, "insert into t values (1)"));
    try std.testing.expectEqual(Verdict.run, verdict(.read_only, "select 1"));
    try std.testing.expectEqual(Verdict.refuse, verdictAll(.read_only, &.{ "select 1", "drop table t" }));
}
