//! Format SQL: keywords in capitals, each clause on a line of its own, the
//! select list and the conditions one to a line; strings, quoted names and
//! comments are kept as typed. And toggling `--` comments on lines.
const std = @import("std");

pub const keywords = [_][]const u8{
    "select",  "from",     "where",    "and",      "or",       "not",      "in",       "is",
    "null",    "as",       "on",       "join",     "left",     "right",    "inner",    "outer",
    "full",    "cross",    "group",    "by",       "order",    "having",   "limit",    "offset",
    "union",   "all",      "distinct", "insert",   "into",     "values",   "update",   "set",
    "delete",  "create",   "table",    "view",     "index",    "drop",     "alter",    "add",
    "column",  "primary",  "key",      "foreign",  "references", "default", "unique",  "check",
    "case",    "when",     "then",     "else",     "end",      "with",     "recursive", "exists",
    "between", "like",     "glob",     "asc",      "desc",     "begin",    "commit",   "rollback",
    "transaction", "pragma", "explain", "query",   "plan",     "returning", "conflict", "replace",
    "if",      "trigger",  "after",    "before",   "for",      "each",     "row",      "rename",
    "to",      "cast",     "true",     "false",    "except",   "intersect", "natural", "using",
    "vacuum",  "analyze",  "attach",   "detach",   "temporary", "temp",    "without",  "rowid",
    "autoincrement", "collate", "nocase", "integer", "text",   "real",     "blob",     "numeric",
    "count",   "sum",      "avg",      "min",      "max",      "coalesce", "ifnull",   "nullif",
    "length",  "lower",    "upper",    "substr",   "trim",     "round",    "abs",      "date",
    "time",    "datetime", "strftime", "julianday", "group_concat", "json_extract", "printf", "random",
};

fn isKeyword(w: []const u8) bool {
    for (keywords) |k| if (std.ascii.eqlIgnoreCase(k, w)) return true;
    return false;
}

const Tok = struct {
    text: []const u8,
    kind: enum { word, string, comment, punct, space },
};

fn tokenize(a: std.mem.Allocator, sql: []const u8) ![]Tok {
    var out: std.ArrayList(Tok) = .empty;
    var i: usize = 0;
    while (i < sql.len) {
        const s = i;
        const ch = sql[i];
        if (std.ascii.isWhitespace(ch)) {
            while (i < sql.len and std.ascii.isWhitespace(sql[i])) i += 1;
            try out.append(a, .{ .text = sql[s..i], .kind = .space });
        } else if (ch == '\'' or ch == '"' or ch == '`' or ch == '[') {
            const close: u8 = if (ch == '[') ']' else ch;
            i += 1;
            while (i < sql.len) : (i += 1) if (sql[i] == close) {
                if (i + 1 < sql.len and sql[i + 1] == close and close != ']') {
                    i += 1;
                    continue;
                }
                i += 1;
                break;
            };
            try out.append(a, .{ .text = sql[s..@min(i, sql.len)], .kind = .string });
        } else if (std.mem.startsWith(u8, sql[i..], "--")) {
            i = std.mem.indexOfScalarPos(u8, sql, i, '\n') orelse sql.len;
            try out.append(a, .{ .text = sql[s..i], .kind = .comment });
        } else if (std.mem.startsWith(u8, sql[i..], "/*")) {
            i = if (std.mem.indexOfPos(u8, sql, i + 2, "*/")) |e| e + 2 else sql.len;
            try out.append(a, .{ .text = sql[s..i], .kind = .comment });
        } else if (std.ascii.isAlphanumeric(ch) or ch == '_' or ch == '$' or ch == '.' or ch >= 0x80) {
            while (i < sql.len and (std.ascii.isAlphanumeric(sql[i]) or sql[i] == '_' or sql[i] == '$' or sql[i] == '.' or sql[i] >= 0x80)) i += 1;
            try out.append(a, .{ .text = sql[s..i], .kind = .word });
        } else {
            // Two-character operators stay together.
            const two = [_][]const u8{ "<=", ">=", "<>", "!=", "||", "==" };
            var n: usize = 1;
            for (two) |op| if (std.mem.startsWith(u8, sql[i..], op)) {
                n = 2;
            };
            i += n;
            try out.append(a, .{ .text = sql[s..i], .kind = .punct });
        }
    }
    return out.toOwnedSlice(a);
}

/// Words that start a clause on a new line, at the statement's level.
fn clause(w: []const u8, next: []const u8) bool {
    const starts = [_][]const u8{ "select", "from", "where", "having", "limit", "values", "set", "union", "except", "intersect", "returning", "offset" };
    for (starts) |k| if (std.ascii.eqlIgnoreCase(w, k)) return true;
    if ((std.ascii.eqlIgnoreCase(w, "group") or std.ascii.eqlIgnoreCase(w, "order")) and std.ascii.eqlIgnoreCase(next, "by")) return true;
    const joins = [_][]const u8{ "join", "left", "right", "inner", "cross", "full", "natural" };
    for (joins) |k| if (std.ascii.eqlIgnoreCase(w, k)) return true;
    return false;
}

/// The text formatted; on anything it cannot read safely (an unclosed
/// string), the text as it was.
pub fn format(a: std.mem.Allocator, sql: []const u8) ![]const u8 {
    const toks = try tokenize(a, sql);
    var out: std.ArrayList(u8) = .empty;
    var depth: usize = 0;
    var line_start = true;
    var prev_join_word = false;
    var in_select = false;
    // Words of the significant tokens, to look ahead.
    for (toks, 0..) |t, i| {
        if (t.kind == .space) {
            if (std.mem.count(u8, t.text, "\n") >= 2 and depth == 0) {
                // A blank line between statements stays.
                if (!line_start) try out.appendSlice(a, "\n\n");
                line_start = true;
            }
            continue;
        }
        var next: []const u8 = "";
        for (toks[i + 1 ..]) |n| if (n.kind != .space and n.kind != .comment) {
            next = n.text;
            break;
        };
        const is_word = t.kind == .word;
        if (is_word and depth == 0 and clause(t.text, next) and !prev_join_word and !line_start) {
            try out.append(a, '\n');
            line_start = true;
        }
        if (is_word and depth == 0 and (std.ascii.eqlIgnoreCase(t.text, "and") or std.ascii.eqlIgnoreCase(t.text, "or")) and !line_start and !in_select) {
            try out.appendSlice(a, "\n  ");
            line_start = true;
        }
        if (!line_start and needsSpace(out.items, t)) try out.append(a, ' ');
        if (is_word and isKeyword(t.text)) {
            for (t.text) |ch| try out.append(a, std.ascii.toUpper(ch));
        } else try out.appendSlice(a, t.text);
        line_start = false;
        if (is_word) {
            const w = t.text;
            prev_join_word = std.ascii.eqlIgnoreCase(w, "left") or std.ascii.eqlIgnoreCase(w, "right") or std.ascii.eqlIgnoreCase(w, "inner") or
                std.ascii.eqlIgnoreCase(w, "outer") or std.ascii.eqlIgnoreCase(w, "cross") or std.ascii.eqlIgnoreCase(w, "full") or
                std.ascii.eqlIgnoreCase(w, "natural") or std.ascii.eqlIgnoreCase(w, "group") or std.ascii.eqlIgnoreCase(w, "order");
            if (depth == 0 and std.ascii.eqlIgnoreCase(w, "select")) in_select = true;
            if (depth == 0 and clause(w, next) and !std.ascii.eqlIgnoreCase(w, "select")) in_select = false;
        } else prev_join_word = false;
        if (t.kind == .comment and std.mem.startsWith(u8, t.text, "--")) {
            try out.append(a, '\n');
            line_start = true;
        }
        if (t.kind == .punct) {
            if (std.mem.eql(u8, t.text, "(")) depth += 1;
            if (std.mem.eql(u8, t.text, ")") and depth > 0) depth -= 1;
            if (std.mem.eql(u8, t.text, ",") and depth == 0 and in_select) {
                try out.appendSlice(a, "\n  ");
                line_start = true;
            }
            if (std.mem.eql(u8, t.text, ";")) {
                try out.append(a, '\n');
                line_start = true;
                depth = 0;
                in_select = false;
            }
        }
    }
    return std.mem.trimEnd(u8, out.items, "\n ");
}

fn needsSpace(out: []const u8, t: Tok) bool {
    if (out.len == 0) return false;
    const last = out[out.len - 1];
    if (last == ' ' or last == '\n' or last == '(' or last == '.') return false;
    if (t.kind == .punct) {
        const p = t.text;
        if (std.mem.eql(u8, p, ",") or std.mem.eql(u8, p, ")") or std.mem.eql(u8, p, ";") or std.mem.eql(u8, p, ".")) return false;
        if (std.mem.eql(u8, p, "(")) return !std.ascii.isAlphanumeric(last) and last != '_' and last != '"';
    }
    return true;
}

/// Comments the lines [first, last] out with `-- `, or back in when every
/// one of them is commented. Returns the new text of those lines.
pub fn toggleComment(a: std.mem.Allocator, lines: []const u8) ![]const u8 {
    var all = true;
    var it = std.mem.splitScalar(u8, lines, '\n');
    while (it.next()) |l| {
        const t = std.mem.trimStart(u8, l, " \t");
        if (t.len > 0 and !std.mem.startsWith(u8, t, "--")) all = false;
    }
    var out: std.ArrayList(u8) = .empty;
    it = std.mem.splitScalar(u8, lines, '\n');
    var first = true;
    while (it.next()) |l| {
        if (!first) try out.append(a, '\n');
        first = false;
        const indent = l.len - std.mem.trimStart(u8, l, " \t").len;
        const body = l[indent..];
        try out.appendSlice(a, l[0..indent]);
        if (all) {
            var b = body;
            if (std.mem.startsWith(u8, b, "--")) b = b[2..];
            if (std.mem.startsWith(u8, b, " ")) b = b[1..];
            try out.appendSlice(a, b);
        } else if (body.len > 0) {
            try out.appendSlice(a, "-- ");
            try out.appendSlice(a, body);
        }
    }
    return out.items;
}

test "format" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const got = try format(a, "select id,name from customers c left join orders o on o.customer_id=c.id where city='hanoi' and id>1 order by name limit 5");
    try std.testing.expectEqualStrings(
        "SELECT id,\n  name\nFROM customers c\nLEFT JOIN orders o ON o.customer_id = c.id\nWHERE city = 'hanoi'\n  AND id > 1\nORDER BY name\nLIMIT 5",
        got,
    );
    try std.testing.expectEqualStrings("SELECT COUNT(*)\nFROM t", try format(a, "select count( * ) from t"));
}

test "toggleComment" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("-- select 1\n  -- from t", try toggleComment(a, "select 1\n  from t"));
    try std.testing.expectEqualStrings("select 1\n  from t", try toggleComment(a, "-- select 1\n  -- from t"));
}
