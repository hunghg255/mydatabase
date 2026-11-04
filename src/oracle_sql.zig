//! Oracle's text, without the client library: the connect descriptor, what
//! a statement is and how it must end (PL/SQL keeps its `;`, SQL doesn't),
//! and a script split into statements with PL/SQL blocks kept whole.
const std = @import("std");
const sqlsplit = @import("sqlsplit.zig");

/// A connect descriptor for `service`, or for a SID written `sid:NAME`.
/// null when a part holds a character that would change the descriptor.
pub fn descriptor(a: std.mem.Allocator, host: []const u8, port: u16, service: []const u8, tcps: bool) !?[:0]const u8 {
    const is_sid = std.ascii.startsWithIgnoreCase(service, "sid:");
    const name = if (is_sid) service[4..] else service;
    for ([_][]const u8{ host, name }) |part| {
        if (std.mem.indexOfAny(u8, part, "()=") != null) return null;
    }
    return try std.fmt.allocPrintSentinel(a, "(DESCRIPTION=(ADDRESS=(PROTOCOL={s})(HOST={s})(PORT={d}))(CONNECT_DATA=({s}={s})))", .{
        if (tcps) "TCPS" else "TCP",
        host,
        port,
        if (is_sid) "SID" else "SERVICE_NAME",
        name,
    }, 0);
}

/// The major version in OCIServerVersion's text ("... Release 19.0.0.0.0 ...");
/// 0 when it can't be told.
pub fn majorVersion(banner: []const u8) u32 {
    const at = std.mem.indexOf(u8, banner, "Release ") orelse return 0;
    var i = at + "Release ".len;
    var n: u32 = 0;
    while (i < banner.len and std.ascii.isDigit(banner[i])) : (i += 1) n = n *% 10 +% (banner[i] - '0');
    return n;
}

/// `sql` from its first word, past white space, comments and SQL*Plus's `/`.
fn body(sql: []const u8) []const u8 {
    var s = sql;
    while (true) {
        s = std.mem.trimStart(u8, s, " \t\r\n");
        if (std.mem.startsWith(u8, s, "--")) {
            s = s[(std.mem.indexOfScalar(u8, s, '\n') orelse return "")..];
        } else if (std.mem.startsWith(u8, s, "/*")) {
            s = s[(std.mem.indexOf(u8, s, "*/") orelse return "") + 2..];
        } else if (s.len > 0 and s[0] == '/') {
            s = s[1..];
        } else return s;
    }
}

fn firstWord(s: []const u8) []const u8 {
    var i: usize = 0;
    while (i < s.len and (std.ascii.isAlphanumeric(s[i]) or s[i] == '_')) i += 1;
    return s[0..i];
}

/// What runs as a PL/SQL block: BEGIN or DECLARE with a body, and CREATE of
/// a stored unit.
pub fn isPlsql(sql: []const u8) bool {
    var s = body(sql);
    const w = firstWord(s);
    if (std.ascii.eqlIgnoreCase(w, "declare")) return true;
    if (std.ascii.eqlIgnoreCase(w, "begin")) return std.mem.trim(u8, s[w.len..], " \t\r\n;").len > 0;
    if (!std.ascii.eqlIgnoreCase(w, "create")) return false;
    s = s[w.len..];
    var it = std.mem.tokenizeAny(u8, s, " \t\r\n");
    while (it.next()) |word| {
        for ([_][]const u8{ "procedure", "function", "package", "trigger", "type", "library" }) |unit| {
            if (std.ascii.eqlIgnoreCase(word, unit)) return true;
        }
        var modifier = false;
        for ([_][]const u8{ "or", "replace", "editionable", "noneditionable" }) |m| modifier = modifier or std.ascii.eqlIgnoreCase(word, m);
        if (!modifier) return false;
    }
    return false;
}

pub const Statement = struct {
    /// What to send.
    text: []const u8,
    kind: Kind,

    pub const Kind = enum {
        /// A transaction's start, as the views write it: Oracle has none,
        /// it only stops committing after each statement.
        begin,
        commit,
        rollback,
        other,
    };
};

/// `sql` as Oracle takes it. PL/SQL keeps its last `;`.
pub fn statement(sql: []const u8) Statement {
    var s = std.mem.trim(u8, body(sql), " \t\r\n");
    if (std.mem.endsWith(u8, s, "\n/")) s = std.mem.trimEnd(u8, s[0 .. s.len - 1], " \t\r\n");
    if (isPlsql(s)) return .{ .text = s, .kind = .other };
    s = std.mem.trimEnd(u8, s, " \t\r\n;");
    const kind: Statement.Kind = if (std.ascii.eqlIgnoreCase(s, "begin"))
        .begin
    else if (std.ascii.eqlIgnoreCase(s, "commit"))
        .commit
    else if (std.ascii.eqlIgnoreCase(s, "rollback"))
        .rollback
    else
        .other;
    return .{ .text = s, .kind = kind };
}

/// What `EXPLAIN PLAN FOR x` asks about, in a statement of that form.
pub fn planTarget(s: []const u8) ?[]const u8 {
    var rest = s;
    for ([_][]const u8{ "explain", "plan", "for" }) |word| {
        rest = std.mem.trimStart(u8, rest, " \t\r\n");
        if (rest.len <= word.len or !std.ascii.eqlIgnoreCase(rest[0..word.len], word)) return null;
        if (std.mem.indexOfScalar(u8, " \t\r\n", rest[word.len]) == null) return null;
        rest = rest[word.len..];
    }
    const target = std.mem.trim(u8, rest, " \t\r\n");
    return if (target.len > 0) target else null;
}

/// Where a line holding only `/` starts, from `from` on.
fn slashLine(sql: []const u8, from: usize) ?usize {
    var i = from;
    while (i < sql.len) {
        const e = std.mem.indexOfScalarPos(u8, sql, i, '\n') orelse sql.len;
        if (std.mem.eql(u8, std.mem.trim(u8, sql[i..e], " \t\r"), "/")) return i;
        i = e + 1;
    }
    return null;
}

/// Past the `;` that ends a block with no `/` after it, counting BEGIN and
/// CASE against END (END IF and END LOOP close nothing counted); the text's
/// end when the block never opens or closes (a package).
fn blockEnd(sql: []const u8, from: usize) usize {
    var depth: usize = 0;
    var opened = false;
    var i = from;
    while (i < sql.len) {
        const ch = sql[i];
        if (ch == '\'') {
            i = (std.mem.indexOfScalarPos(u8, sql, i + 1, '\'') orelse return sql.len) + 1;
        } else if (std.mem.startsWith(u8, sql[i..], "--")) {
            i = std.mem.indexOfScalarPos(u8, sql, i, '\n') orelse return sql.len;
        } else if (std.mem.startsWith(u8, sql[i..], "/*")) {
            i = (std.mem.indexOfPos(u8, sql, i + 2, "*/") orelse return sql.len) + 2;
        } else if (std.ascii.isAlphabetic(ch)) {
            const w = firstWord(sql[i..]);
            i += w.len;
            if (std.ascii.eqlIgnoreCase(w, "begin") or std.ascii.eqlIgnoreCase(w, "case")) {
                depth += 1;
                opened = true;
            } else if (std.ascii.eqlIgnoreCase(w, "end")) {
                const next = firstWord(std.mem.trimStart(u8, sql[i..], " \t\r\n"));
                if (std.ascii.eqlIgnoreCase(next, "if") or std.ascii.eqlIgnoreCase(next, "loop")) continue;
                if (depth > 0) depth -= 1;
            }
        } else if (ch == ';' and opened and depth == 0) {
            return i + 1;
        } else i += 1;
    }
    return sql.len;
}

/// CREATE of a package or a type, whose body holds many units.
fn holdsUnits(sql: []const u8) bool {
    const s = body(sql);
    if (!std.ascii.eqlIgnoreCase(firstWord(s), "create")) return false;
    var it = std.mem.tokenizeAny(u8, s, " \t\r\n");
    var n: usize = 0;
    while (it.next()) |w| : (n += 1) {
        if (n > 4) return false;
        if (std.ascii.eqlIgnoreCase(w, "package") or std.ascii.eqlIgnoreCase(w, "type")) return true;
    }
    return false;
}

/// The statements of a script: PL/SQL blocks whole, up to a `/` line or
/// their last END.
pub fn split(a: std.mem.Allocator, sql: []const u8) ![]sqlsplit.Range {
    var out: std.ArrayList(sqlsplit.Range) = .empty;
    var from: usize = 0;
    while (from < sql.len) {
        const rest = sql[from..];
        const ranges = try sqlsplit.split(a, rest);
        var next: usize = sql.len;
        var block = false;
        for (ranges) |r| {
            const stmt = rest[r.start..r.end];
            if (isPlsql(stmt)) {
                const start = from + r.start;
                const slash = slashLine(sql, start);
                // A package holds many BEGIN ... END: only `/` or the text's
                // end closes it. Otherwise whichever comes first.
                const counted = if (holdsUnits(stmt)) sql.len else blockEnd(sql, start);
                const by_slash = slash != null and slash.? < counted;
                const end = if (by_slash) slash.? else counted;
                try out.append(a, .{ .start = start, .end = end });
                next = if (by_slash) (std.mem.indexOfScalarPos(u8, sql, end, '\n') orelse sql.len - 1) + 1 else end;
                block = true;
                break;
            }
            try out.append(a, .{ .start = from + r.start, .end = from + r.end });
        }
        if (!block) break;
        from = next;
    }
    return out.items;
}

const testing = std.testing;

test "connect descriptors" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqualStrings(
        "(DESCRIPTION=(ADDRESS=(PROTOCOL=TCP)(HOST=db)(PORT=1521))(CONNECT_DATA=(SERVICE_NAME=orclstb)))",
        (try descriptor(a, "db", 1521, "orclstb", false)).?,
    );
    try testing.expect(std.mem.indexOf(u8, (try descriptor(a, "db", 1521, "SID:orcl", true)).?, "(SID=orcl)") != null);
    try testing.expectEqual(@as(?[:0]const u8, null), try descriptor(a, "db)(x=y", 1521, "s", false));
}

test "server versions" {
    try testing.expectEqual(@as(u32, 19), majorVersion("Oracle Database 19c Enterprise Edition Release 19.0.0.0.0 - Production"));
    try testing.expectEqual(@as(u32, 11), majorVersion("Oracle Database 11g Release 11.2.0.4.0 - 64bit Production"));
    try testing.expectEqual(@as(u32, 0), majorVersion("who knows"));
}

test "statements end as Oracle takes them" {
    try testing.expectEqualStrings("SELECT 1 FROM dual", statement("  SELECT 1 FROM dual ;\n").text);
    try testing.expectEqualStrings("BEGIN x; END;", statement("BEGIN x; END;\n/").text);
    try testing.expectEqualStrings("CREATE OR REPLACE TRIGGER t BEGIN x; END;", statement("-- c\nCREATE OR REPLACE TRIGGER t BEGIN x; END;").text);
    try testing.expectEqualStrings("SELECT 2 FROM dual", statement("/\nSELECT 2 FROM dual;").text);
    try testing.expectEqual(Statement.Kind.begin, statement("BEGIN;").kind);
    try testing.expectEqual(Statement.Kind.begin, statement("begin").kind);
    try testing.expectEqual(Statement.Kind.commit, statement("commit;").kind);
    try testing.expectEqual(Statement.Kind.rollback, statement("ROLLBACK").kind);
    try testing.expectEqual(Statement.Kind.other, statement("BEGIN x; END;").kind);
    try testing.expect(!isPlsql("CREATE TABLE type_list (id NUMBER)"));
}

test "the statement an EXPLAIN PLAN asks about" {
    try testing.expectEqualStrings("SELECT 1 FROM dual", planTarget("explain  plan\nFOR SELECT 1 FROM dual").?);
    try testing.expect(planTarget("EXPLAIN PLAN SET STATEMENT_ID = 'x' FOR SELECT 1 FROM dual") == null);
    try testing.expect(planTarget("EXPLAIN PLAN FOR ") == null);
    try testing.expect(planTarget("EXPLAINPLAN FOR x") == null);
    try testing.expect(planTarget("SELECT 1 FROM dual") == null);
}

test "scripts split with PL/SQL blocks whole" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const sql =
        \\SELECT 1 FROM dual;
        \\BEGIN
        \\  IF x THEN y; END IF;
        \\  z;
        \\END;
        \\SELECT 2 FROM dual;
        \\CREATE PACKAGE p AS
        \\  a NUMBER;
        \\END p;
        \\/
        \\SELECT 3 FROM dual;
    ;
    const r = try split(a, sql);
    try testing.expectEqual(@as(usize, 5), r.len);
    try testing.expectEqualStrings("SELECT 1 FROM dual", sql[r[0].start..r[0].end]);
    try testing.expect(std.mem.endsWith(u8, sql[r[1].start..r[1].end], "END;"));
    try testing.expect(std.mem.indexOf(u8, sql[r[1].start..r[1].end], "z;") != null);
    try testing.expectEqualStrings("SELECT 2 FROM dual", std.mem.trim(u8, sql[r[2].start..r[2].end], " \r\n"));
    try testing.expect(std.mem.indexOf(u8, sql[r[3].start..r[3].end], "END p;") != null);
    try testing.expectEqualStrings("SELECT 3 FROM dual", std.mem.trim(u8, sql[r[4].start..r[4].end], " \r\n"));
}
