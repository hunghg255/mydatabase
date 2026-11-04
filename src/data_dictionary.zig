//! A data dictionary: the schema written out as one HTML or Markdown file, with
//! each table's columns, keys, indexes and comments, and who references it. It
//! holds what the schema says and never a row, so the file can be passed around.
const std = @import("std");
const driver = @import("driver.zig");

pub const Format = enum { html, markdown };
/// The formats' names, in `Format`'s order.
pub const format_labels = [_][]const u8{ "HTML", "Markdown" };

pub fn extension(f: Format) []const u8 {
    return switch (f) {
        .html => "html",
        .markdown => "md",
    };
}

pub const TableDoc = struct {
    name: []const u8,
    kind: driver.ObjectKind,
    comment: []const u8 = "",
    columns: []const driver.ColumnInfo = &.{},
    comments: []const driver.ColumnComment = &.{},
    indexes: []const driver.IndexInfo = &.{},
    foreign: []const driver.ForeignKey = &.{},
    /// Why its columns couldn't be read; the table is still listed.
    failed: []const u8 = "",
};

pub const Doc = struct {
    title: []const u8,
    engine: []const u8,
    schema: []const u8 = "",
    /// When it was written, as text.
    generated: []const u8 = "",
    tables: []const TableDoc,
};

/// What the schema says about one table. What can't be read stays empty.
pub fn read(a: std.mem.Allocator, conn: driver.Conn, table: driver.TableInfo, comment: []const u8) error{OutOfMemory}!TableDoc {
    var doc: TableDoc = .{ .name = table.name, .kind = table.kind, .comment = comment };
    doc.columns = conn.columns(a, table.name) catch |e| {
        if (e == error.OutOfMemory) return error.OutOfMemory;
        doc.failed = try a.dupe(u8, conn.lastError());
        return doc;
    };
    doc.comments = conn.comments(a, table.name) catch &.{};
    doc.indexes = conn.indexes(a, table.name) catch &.{};
    doc.foreign = conn.foreignKeys(a, table.name) catch &.{};
    return doc;
}

const Incoming = struct { table: []const u8, column: []const u8, ref_column: []const u8 };
const IncomingMap = std.StringHashMapUnmanaged(std.ArrayList(Incoming));

/// Who points at each table, from the keys of the tables in the document.
fn incomingOf(a: std.mem.Allocator, doc: Doc) !IncomingMap {
    var map: IncomingMap = .empty;
    for (doc.tables) |t| for (t.foreign) |fk| {
        const gop = try map.getOrPut(a, fk.ref_table);
        if (!gop.found_existing) gop.value_ptr.* = .empty;
        try gop.value_ptr.append(a, .{ .table = t.name, .column = fk.column, .ref_column = fk.ref_column });
    };
    return map;
}

fn foreignOf(t: TableDoc, column: []const u8) ?driver.ForeignKey {
    for (t.foreign) |fk| if (std.mem.eql(u8, fk.column, column)) return fk;
    return null;
}

/// The place of the table `name` in the document.
fn indexOf(doc: Doc, name: []const u8) ?usize {
    for (doc.tables, 0..) |t, i| if (std.mem.eql(u8, t.name, name)) return i;
    return null;
}

fn htmlText(a: std.mem.Allocator, out: *std.ArrayList(u8), s: []const u8) !void {
    for (s) |ch| switch (ch) {
        '&' => try out.appendSlice(a, "&amp;"),
        '<' => try out.appendSlice(a, "&lt;"),
        '>' => try out.appendSlice(a, "&gt;"),
        '"' => try out.appendSlice(a, "&quot;"),
        '\'' => try out.appendSlice(a, "&#39;"),
        else => try out.append(a, ch),
    };
}

/// A link to the table in the document, or its name when it isn't there.
fn htmlTableLink(a: std.mem.Allocator, out: *std.ArrayList(u8), doc: Doc, name: []const u8) !void {
    if (indexOf(doc, name)) |i| {
        try out.print(a, "<a href=\"#t{d}\">", .{i});
        try htmlText(a, out, name);
        try out.appendSlice(a, "</a>");
    } else try htmlText(a, out, name);
}

const page_style =
    \\:root{color-scheme:light dark;--bg:#fff;--fg:#1c1c1e;--muted:#6e6e73;--line:#d9d9de;--head:#f4f4f6;--accent:#0a66d6}
    \\@media (prefers-color-scheme:dark){:root{--bg:#1c1c1e;--fg:#f2f2f4;--muted:#a1a1a6;--line:#3a3a3e;--head:#2a2a2e;--accent:#6aa9ff}}
    \\body{margin:0;background:var(--bg);color:var(--fg);font:14px/1.5 system-ui,"Segoe UI",sans-serif}
    \\main{max-width:1100px;margin:0 auto;padding:24px 16px}
    \\h1{font-size:24px;margin:0}h2{font-size:18px;margin:32px 0 4px;scroll-margin-top:12px}h3{font-size:13px;margin:14px 0 4px;color:var(--muted)}
    \\a{color:var(--accent);text-decoration:none}a:hover{text-decoration:underline}
    \\.muted{color:var(--muted)}.scroll{overflow-x:auto}
    \\table{border-collapse:collapse;width:100%;font-size:13px}th,td{border:1px solid var(--line);padding:4px 8px;text-align:left;vertical-align:top}th{background:var(--head)}
    \\code{font:12px ui-monospace,Consolas,monospace}ul.index{columns:3 220px;padding-left:18px}
    \\
;

/// One file with nothing it needs from elsewhere.
pub fn html(a: std.mem.Allocator, doc: Doc) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    const incoming = try incomingOf(a, doc);
    try out.appendSlice(a, "<!doctype html>\n<html><head><meta charset=\"utf-8\"><meta name=\"viewport\" content=\"width=device-width,initial-scale=1\"><title>");
    try htmlText(a, &out, doc.title);
    try out.print(a, "</title><style>\n{s}</style></head><body><main>\n<h1>", .{page_style});
    try htmlText(a, &out, doc.title);
    try out.appendSlice(a, "</h1>\n<p class=\"muted\">");
    try htmlText(a, &out, doc.engine);
    if (doc.schema.len > 0) {
        try out.appendSlice(a, " · ");
        try htmlText(a, &out, doc.schema);
    }
    try out.print(a, " · {d} tables and views", .{doc.tables.len});
    if (doc.generated.len > 0) {
        try out.appendSlice(a, " · ");
        try htmlText(a, &out, doc.generated);
    }
    try out.appendSlice(a, "</p>\n<ul class=\"index\">\n");
    for (doc.tables) |t| {
        try out.appendSlice(a, "<li>");
        try htmlTableLink(a, &out, doc, t.name);
        try out.appendSlice(a, "</li>\n");
    }
    try out.appendSlice(a, "</ul>\n");
    for (doc.tables, 0..) |t, i| {
        try out.print(a, "<section><h2 id=\"t{d}\">", .{i});
        try htmlText(a, &out, t.name);
        if (t.kind == .view) try out.appendSlice(a, " <span class=\"muted\">(view)</span>");
        try out.appendSlice(a, "</h2>\n");
        if (t.comment.len > 0) {
            try out.appendSlice(a, "<p>");
            try htmlText(a, &out, t.comment);
            try out.appendSlice(a, "</p>\n");
        }
        if (t.failed.len > 0) {
            try out.appendSlice(a, "<p class=\"muted\">Couldn't be read: ");
            try htmlText(a, &out, t.failed);
            try out.appendSlice(a, "</p>\n</section>\n");
            continue;
        }
        try out.appendSlice(a, "<div class=\"scroll\"><table><tr><th>Column</th><th>Type</th><th>Null</th><th>Default</th><th>Key</th><th>Comment</th></tr>\n");
        for (t.columns) |c| {
            try out.appendSlice(a, "<tr><td><code>");
            try htmlText(a, &out, c.name);
            try out.appendSlice(a, "</code></td><td><code>");
            try htmlText(a, &out, c.type_name);
            try out.print(a, "</code></td><td>{s}</td><td><code>", .{if (c.not_null) "NOT NULL" else ""});
            try htmlText(a, &out, c.default orelse "");
            try out.appendSlice(a, "</code></td><td>");
            if (c.primary_key) try out.appendSlice(a, "PK ");
            if (foreignOf(t, c.name)) |fk| {
                try out.appendSlice(a, "FK → ");
                try htmlTableLink(a, &out, doc, fk.ref_table);
                try out.append(a, '.');
                try htmlText(a, &out, fk.ref_column);
            }
            try out.appendSlice(a, "</td><td>");
            try htmlText(a, &out, driver.commentOf(t.comments, c.name));
            try out.appendSlice(a, "</td></tr>\n");
        }
        try out.appendSlice(a, "</table></div>\n");
        if (t.indexes.len > 0) {
            try out.appendSlice(a, "<h3>Indexes</h3><ul>\n");
            for (t.indexes) |ix| {
                try out.appendSlice(a, "<li><code>");
                try htmlText(a, &out, ix.name);
                try out.appendSlice(a, "</code> (");
                try htmlText(a, &out, ix.columns);
                try out.print(a, "){s}</li>\n", .{if (ix.unique) " unique" else ""});
            }
            try out.appendSlice(a, "</ul>\n");
        }
        if (incoming.get(t.name)) |refs| {
            try out.appendSlice(a, "<h3>Referenced by</h3><ul>\n");
            for (refs.items) |r| {
                try out.appendSlice(a, "<li>");
                try htmlTableLink(a, &out, doc, r.table);
                try out.append(a, '.');
                try htmlText(a, &out, r.column);
                try out.appendSlice(a, " → ");
                try htmlText(a, &out, r.ref_column);
                try out.appendSlice(a, "</li>\n");
            }
            try out.appendSlice(a, "</ul>\n");
        }
        try out.appendSlice(a, "</section>\n");
    }
    try out.appendSlice(a, "</main></body></html>\n");
    return out.items;
}

/// `s` as text in Markdown: nothing in it makes a table's cell end, or markup.
fn mdText(a: std.mem.Allocator, out: *std.ArrayList(u8), s: []const u8) !void {
    for (s) |ch| switch (ch) {
        '|' => try out.appendSlice(a, "\\|"),
        '\\' => try out.appendSlice(a, "\\\\"),
        '`' => try out.appendSlice(a, "\\`"),
        '*' => try out.appendSlice(a, "\\*"),
        '_' => try out.appendSlice(a, "\\_"),
        '[' => try out.appendSlice(a, "\\["),
        ']' => try out.appendSlice(a, "\\]"),
        '#' => try out.appendSlice(a, "\\#"),
        '<' => try out.appendSlice(a, "&lt;"),
        '>' => try out.appendSlice(a, "&gt;"),
        '\r' => {},
        '\n' => try out.appendSlice(a, "<br>"),
        else => try out.append(a, ch),
    };
}

pub fn markdown(a: std.mem.Allocator, doc: Doc) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    const incoming = try incomingOf(a, doc);
    try out.appendSlice(a, "# ");
    try mdText(a, &out, doc.title);
    try out.appendSlice(a, "\n\n");
    try mdText(a, &out, doc.engine);
    if (doc.schema.len > 0) {
        try out.appendSlice(a, " · ");
        try mdText(a, &out, doc.schema);
    }
    try out.print(a, " · {d} tables and views", .{doc.tables.len});
    if (doc.generated.len > 0) {
        try out.appendSlice(a, " · ");
        try mdText(a, &out, doc.generated);
    }
    try out.appendSlice(a, "\n");
    for (doc.tables) |t| {
        try out.appendSlice(a, "\n## ");
        try mdText(a, &out, t.name);
        if (t.kind == .view) try out.appendSlice(a, " (view)");
        try out.appendSlice(a, "\n\n");
        if (t.comment.len > 0) {
            try mdText(a, &out, t.comment);
            try out.appendSlice(a, "\n\n");
        }
        if (t.failed.len > 0) {
            try out.appendSlice(a, "Couldn't be read: ");
            try mdText(a, &out, t.failed);
            try out.appendSlice(a, "\n");
            continue;
        }
        try out.appendSlice(a, "| Column | Type | Null | Default | Key | Comment |\n| --- | --- | --- | --- | --- | --- |\n");
        for (t.columns) |c| {
            try out.appendSlice(a, "| ");
            try mdText(a, &out, c.name);
            try out.appendSlice(a, " | ");
            try mdText(a, &out, c.type_name);
            try out.print(a, " | {s} | ", .{if (c.not_null) "NOT NULL" else ""});
            try mdText(a, &out, c.default orelse "");
            try out.appendSlice(a, " | ");
            if (c.primary_key) try out.appendSlice(a, "PK ");
            if (foreignOf(t, c.name)) |fk| {
                try out.appendSlice(a, "FK → ");
                try mdText(a, &out, fk.ref_table);
                try out.append(a, '.');
                try mdText(a, &out, fk.ref_column);
            }
            try out.appendSlice(a, " | ");
            try mdText(a, &out, driver.commentOf(t.comments, c.name));
            try out.appendSlice(a, " |\n");
        }
        if (t.indexes.len > 0) {
            try out.appendSlice(a, "\nIndexes:\n\n");
            for (t.indexes) |ix| {
                try out.appendSlice(a, "- ");
                try mdText(a, &out, ix.name);
                try out.appendSlice(a, " (");
                try mdText(a, &out, ix.columns);
                try out.print(a, "){s}\n", .{if (ix.unique) " unique" else ""});
            }
        }
        if (incoming.get(t.name)) |refs| {
            try out.appendSlice(a, "\nReferenced by:\n\n");
            for (refs.items) |r| {
                try out.appendSlice(a, "- ");
                try mdText(a, &out, r.table);
                try out.append(a, '.');
                try mdText(a, &out, r.column);
                try out.appendSlice(a, " → ");
                try mdText(a, &out, r.ref_column);
                try out.append(a, '\n');
            }
        }
    }
    return out.items;
}

pub fn render(a: std.mem.Allocator, doc: Doc, f: Format) ![]const u8 {
    return switch (f) {
        .html => html(a, doc),
        .markdown => markdown(a, doc),
    };
}

const testing = std.testing;

fn sample() Doc {
    const S = struct {
        const columns = [_]driver.ColumnInfo{
            .{ .name = "ID", .type_name = "NUMBER", .not_null = true, .default = null, .primary_key = true },
            .{ .name = "NOTE", .type_name = "VARCHAR2(9)", .not_null = false, .default = "'a|b'", .primary_key = false },
        };
        const child_columns = [_]driver.ColumnInfo{
            .{ .name = "PARENT_ID", .type_name = "NUMBER", .not_null = false, .default = null, .primary_key = false },
        };
        const comments = [_]driver.ColumnComment{.{ .column = "NOTE", .comment = "<b>Ghi chú</b>\nhai dòng" }};
        const foreign = [_]driver.ForeignKey{.{ .column = "PARENT_ID", .ref_table = "PARENT", .ref_column = "ID" }};
        const indexes = [_]driver.IndexInfo{.{ .name = "P_NOTE", .unique = true, .columns = "NOTE" }};
        const tables = [_]TableDoc{
            .{ .name = "PARENT", .kind = .table, .comment = "Bảng cha", .columns = &columns, .comments = &comments, .indexes = &indexes },
            .{ .name = "CHILD", .kind = .view, .columns = &child_columns, .foreign = &foreign },
            .{ .name = "BROKEN", .kind = .table, .failed = "ORA-00942" },
        };
    };
    return .{ .title = "HIS <test>", .engine = "Oracle", .schema = "HIS_RS", .generated = "2026-11-04", .tables = &S.tables };
}

test "the html file is escaped, and links what it holds" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const out = try html(arena.allocator(), sample());
    try testing.expect(std.mem.indexOf(u8, out, "<title>HIS &lt;test&gt;</title>") != null);
    // A comment can't write markup into the page.
    try testing.expect(std.mem.indexOf(u8, out, "<b>Ghi") == null);
    try testing.expect(std.mem.indexOf(u8, out, "&lt;b&gt;Ghi chú") != null);
    try testing.expect(std.mem.indexOf(u8, out, "<h2 id=\"t0\">PARENT</h2>") != null);
    try testing.expect(std.mem.indexOf(u8, out, "FK → <a href=\"#t0\">PARENT</a>.ID") != null);
    try testing.expect(std.mem.indexOf(u8, out, "Referenced by") != null);
    try testing.expect(std.mem.indexOf(u8, out, "<a href=\"#t1\">CHILD</a>.PARENT_ID → ID") != null);
    try testing.expect(std.mem.indexOf(u8, out, "Couldn&#39;t") == null);
    try testing.expect(std.mem.indexOf(u8, out, "ORA-00942") != null);
    try testing.expect(std.mem.indexOf(u8, out, "http") == null);
}

test "markdown cells hold their text" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const out = try markdown(arena.allocator(), sample());
    try testing.expect(std.mem.indexOf(u8, out, "| NOTE | VARCHAR2(9) |  | 'a\\|b' |  | &lt;b&gt;Ghi chú&lt;/b&gt;<br>hai dòng |") != null);
    try testing.expect(std.mem.indexOf(u8, out, "## CHILD (view)") != null);
    try testing.expect(std.mem.indexOf(u8, out, "| PARENT\\_ID | NUMBER |  |  | FK → PARENT.ID |  |") != null);
    try testing.expect(std.mem.indexOf(u8, out, "- CHILD.PARENT\\_ID → ID") != null);
    try testing.expect(std.mem.indexOf(u8, out, "- P\\_NOTE (NOTE) unique") != null);
    try testing.expect(std.mem.indexOf(u8, out, "Couldn't be read: ORA-00942") != null);
}

test "a table's document from a connection" {
    const gpa = testing.allocator;
    var msg: []const u8 = "";
    const conn = @import("sqlite_driver.zig").SqliteConn.open(gpa, ":memory:", false, &msg) catch return error.SkipZigTest;
    defer conn.close();
    var made = try conn.run(gpa, "CREATE TABLE p (id INTEGER PRIMARY KEY, name TEXT)", &.{});
    made.deinit();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const doc = try read(arena.allocator(), conn, .{ .name = "p", .kind = .table }, "");
    try testing.expectEqual(@as(usize, 2), doc.columns.len);
    try testing.expect(doc.columns[0].primary_key);
}
