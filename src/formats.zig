//! Rows written as text: for Copy As and Export. Every format takes the
//! same selection: a result's rows (all, or some by index) and columns
//! (one left out: the row id).
const std = @import("std");
const driver = @import("driver.zig");

pub const Format = enum {
    csv,
    tsv,
    json,
    jsonl,
    markdown,
    html,
    xml,
    sql_insert,
    in_list,
    /// A binary file: for Export, not Copy As.
    xlsx,
    parquet,

    pub fn label(f: Format) []const u8 {
        return switch (f) {
            .csv => "CSV",
            .tsv => "Tab-separated",
            .json => "JSON",
            .jsonl => "JSON Lines",
            .markdown => "Markdown",
            .html => "HTML",
            .xml => "XML",
            .sql_insert => "SQL INSERT",
            .in_list => "IN list",
            .xlsx => "Excel (XLSX)",
            .parquet => "Parquet",
        };
    }

    pub fn extension(f: Format) []const u8 {
        return switch (f) {
            .csv => "csv",
            .tsv => "tsv",
            .json => "json",
            .jsonl => "jsonl",
            .markdown => "md",
            .html => "html",
            .xml => "xml",
            .sql_insert, .in_list => "sql",
            .xlsx => "xlsx",
            .parquet => "parquet",
        };
    }
};

/// What a file of this format starts with: the byte order mark Excel needs
/// to read CSV and TSV as UTF-8 and not the system's code page.
pub fn filePrefix(f: Format) []const u8 {
    return switch (f) {
        .csv, .tsv => "\xEF\xBB\xBF",
        else => "",
    };
}

pub const all_formats = [_]Format{ .csv, .tsv, .json, .jsonl, .markdown, .html, .xml, .sql_insert, .in_list };
pub const export_formats = [_]Format{ .csv, .tsv, .xlsx, .parquet, .json, .jsonl, .markdown, .html, .xml, .sql_insert };

pub const Selection = struct {
    rs: *const driver.ResultSet,
    /// Rows by index; null for every row.
    rows: ?[]const usize = null,
    /// A column left out (the row id).
    skip: ?usize = null,
    /// The first column only (IN lists); null: every column.
    only: ?usize = null,
    /// Column names first (CSV, TSV).
    header: bool = true,
    /// The table INSERTs name.
    table: []const u8 = "table",
    quote: u8 = '"',

    pub fn rowCount(s: Selection) usize {
        return if (s.rows) |r| r.len else s.rs.row_count;
    }
    pub fn row(s: Selection, i: usize) usize {
        return if (s.rows) |r| r[i] else i;
    }
    pub fn includes(s: Selection, col: usize) bool {
        if (s.only) |o| return col == o;
        return s.skip == null or s.skip.? != col;
    }
};

const W = std.ArrayList(u8);

pub fn write(a: std.mem.Allocator, out: *W, sel: Selection, f: Format) !void {
    switch (f) {
        .csv => try delimited(a, out, sel, ','),
        .tsv => try delimited(a, out, sel, '\t'),
        .json => try json(a, out, sel, false),
        .jsonl => try json(a, out, sel, true),
        .markdown => try markdown(a, out, sel),
        .html => try html(a, out, sel),
        .xml => try xml(a, out, sel),
        .sql_insert => try inserts(a, out, sel),
        .in_list => try inList(a, out, sel),
        .xlsx => try @import("xlsx.zig").write(a, out, sel),
        .parquet => try @import("parquet.zig").write(a, out, sel),
    }
}

pub fn toOwned(a: std.mem.Allocator, sel: Selection, f: Format) ![]u8 {
    var out: W = .empty;
    errdefer out.deinit(a);
    try write(a, &out, sel, f);
    return out.toOwnedSlice(a);
}

fn delimited(a: std.mem.Allocator, out: *W, sel: Selection, sep: u8) !void {
    const rs = sel.rs;
    if (sel.header) {
        var first = true;
        for (rs.columns, 0..) |name, col| if (sel.includes(col)) {
            if (!first) try out.append(a, sep);
            first = false;
            try field(a, out, name, sep);
        };
        try out.appendSlice(a, "\r\n");
    }
    for (0..sel.rowCount()) |i| {
        const r = sel.row(i);
        var first = true;
        for (0..rs.columns.len) |col| if (sel.includes(col)) {
            if (!first) try out.append(a, sep);
            first = false;
            const cell = rs.cell(r, col);
            if (!cell.is_null) try field(a, out, cell.text, sep);
        };
        try out.appendSlice(a, "\r\n");
    }
}

fn field(a: std.mem.Allocator, out: *W, s: []const u8, sep: u8) !void {
    const needs = std.mem.indexOfAny(u8, s, &.{ sep, '"', '\n', '\r' }) != null;
    if (!needs) return out.appendSlice(a, s);
    try out.append(a, '"');
    for (s) |ch| {
        if (ch == '"') try out.append(a, '"');
        try out.append(a, ch);
    }
    try out.append(a, '"');
}

fn jsonString(a: std.mem.Allocator, out: *W, s: []const u8) !void {
    try out.append(a, '"');
    for (s) |ch| switch (ch) {
        '"' => try out.appendSlice(a, "\\\""),
        '\\' => try out.appendSlice(a, "\\\\"),
        '\n' => try out.appendSlice(a, "\\n"),
        '\r' => try out.appendSlice(a, "\\r"),
        '\t' => try out.appendSlice(a, "\\t"),
        0...8, 11, 12, 14...0x1f => try out.print(a, "\\u{x:0>4}", .{ch}),
        else => try out.append(a, ch),
    };
    try out.append(a, '"');
}

fn jsonValue(a: std.mem.Allocator, out: *W, cell: driver.Cell) !void {
    if (cell.is_null) return out.appendSlice(a, "null");
    if (cell.number and std.mem.indexOfAny(u8, cell.text, "nN") == null) return out.appendSlice(a, cell.text);
    try jsonString(a, out, cell.text);
}

fn json(a: std.mem.Allocator, out: *W, sel: Selection, lines: bool) !void {
    const rs = sel.rs;
    if (!lines) try out.appendSlice(a, "[\n");
    for (0..sel.rowCount()) |i| {
        const r = sel.row(i);
        try out.appendSlice(a, if (lines) "{" else "  {");
        var first = true;
        for (rs.columns, 0..) |name, col| if (sel.includes(col)) {
            if (!first) try out.appendSlice(a, ", ");
            first = false;
            try jsonString(a, out, name);
            try out.appendSlice(a, ": ");
            try jsonValue(a, out, rs.cell(r, col));
        };
        try out.append(a, '}');
        if (!lines and i + 1 < sel.rowCount()) try out.append(a, ',');
        try out.append(a, '\n');
    }
    if (!lines) try out.appendSlice(a, "]\n");
}

fn mdCell(a: std.mem.Allocator, out: *W, s: []const u8) !void {
    for (s) |ch| switch (ch) {
        '|' => try out.appendSlice(a, "\\|"),
        '\n' => try out.appendSlice(a, "<br>"),
        '\r' => {},
        else => try out.append(a, ch),
    };
}

fn markdown(a: std.mem.Allocator, out: *W, sel: Selection) !void {
    const rs = sel.rs;
    try out.append(a, '|');
    for (rs.columns, 0..) |name, col| if (sel.includes(col)) {
        try out.append(a, ' ');
        try mdCell(a, out, name);
        try out.appendSlice(a, " |");
    };
    try out.appendSlice(a, "\n|");
    for (0..rs.columns.len) |col| if (sel.includes(col)) {
        try out.appendSlice(a, if (rs.row_count > 0 and rs.cell(sel.row(0), col).number) " ---: |" else " --- |");
    };
    try out.append(a, '\n');
    for (0..sel.rowCount()) |i| {
        const r = sel.row(i);
        try out.append(a, '|');
        for (0..rs.columns.len) |col| if (sel.includes(col)) {
            const cell = rs.cell(r, col);
            try out.append(a, ' ');
            try mdCell(a, out, if (cell.is_null) "NULL" else cell.text);
            try out.appendSlice(a, " |");
        };
        try out.append(a, '\n');
    }
}

fn escapeXml(a: std.mem.Allocator, out: *W, s: []const u8) !void {
    for (s) |ch| switch (ch) {
        '<' => try out.appendSlice(a, "&lt;"),
        '>' => try out.appendSlice(a, "&gt;"),
        '&' => try out.appendSlice(a, "&amp;"),
        '"' => try out.appendSlice(a, "&quot;"),
        else => try out.append(a, ch),
    };
}

fn html(a: std.mem.Allocator, out: *W, sel: Selection) !void {
    const rs = sel.rs;
    try out.appendSlice(a, "<!doctype html>\n<meta charset=\"utf-8\">\n<table>\n  <thead><tr>");
    for (rs.columns, 0..) |name, col| if (sel.includes(col)) {
        try out.appendSlice(a, "<th>");
        try escapeXml(a, out, name);
        try out.appendSlice(a, "</th>");
    };
    try out.appendSlice(a, "</tr></thead>\n  <tbody>\n");
    for (0..sel.rowCount()) |i| {
        const r = sel.row(i);
        try out.appendSlice(a, "    <tr>");
        for (0..rs.columns.len) |col| if (sel.includes(col)) {
            const cell = rs.cell(r, col);
            try out.appendSlice(a, "<td>");
            if (!cell.is_null) try escapeXml(a, out, cell.text);
            try out.appendSlice(a, "</td>");
        };
        try out.appendSlice(a, "</tr>\n");
    }
    try out.appendSlice(a, "  </tbody>\n</table>\n");
}

/// A column name as an XML element name: letters, digits, `_`, `-`, `.`.
fn xmlName(a: std.mem.Allocator, out: *W, name: []const u8) !void {
    if (name.len == 0 or !(std.ascii.isAlphabetic(name[0]) or name[0] == '_')) try out.append(a, '_');
    for (name) |ch| try out.append(a, if (std.ascii.isAlphanumeric(ch) or ch == '_' or ch == '-' or ch == '.') ch else '_');
}

fn xml(a: std.mem.Allocator, out: *W, sel: Selection) !void {
    const rs = sel.rs;
    try out.appendSlice(a, "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n<rows>\n");
    for (0..sel.rowCount()) |i| {
        const r = sel.row(i);
        try out.appendSlice(a, "  <row>\n");
        for (rs.columns, 0..) |name, col| if (sel.includes(col)) {
            const cell = rs.cell(r, col);
            try out.appendSlice(a, "    <");
            try xmlName(a, out, name);
            if (cell.is_null) {
                try out.appendSlice(a, " null=\"true\"/>\n");
                continue;
            }
            try out.append(a, '>');
            try escapeXml(a, out, cell.text);
            try out.appendSlice(a, "</");
            try xmlName(a, out, name);
            try out.appendSlice(a, ">\n");
        };
        try out.appendSlice(a, "  </row>\n");
    }
    try out.appendSlice(a, "</rows>\n");
}

pub fn sqlValue(a: std.mem.Allocator, out: *W, cell: driver.Cell) !void {
    if (cell.is_null) return out.appendSlice(a, "NULL");
    if (cell.number) return out.appendSlice(a, cell.text);
    try out.append(a, '\'');
    for (cell.text) |ch| {
        if (ch == '\'') try out.append(a, '\'');
        try out.append(a, ch);
    }
    try out.append(a, '\'');
}

fn ident(a: std.mem.Allocator, out: *W, name: []const u8, q: u8) !void {
    try out.append(a, q);
    for (name) |ch| {
        if (ch == q) try out.append(a, q);
        try out.append(a, ch);
    }
    try out.append(a, q);
}

fn inserts(a: std.mem.Allocator, out: *W, sel: Selection) !void {
    const rs = sel.rs;
    for (0..sel.rowCount()) |i| {
        const r = sel.row(i);
        try out.appendSlice(a, "INSERT INTO ");
        try ident(a, out, sel.table, sel.quote);
        try out.appendSlice(a, " (");
        var first = true;
        for (rs.columns, 0..) |name, col| if (sel.includes(col)) {
            if (!first) try out.appendSlice(a, ", ");
            first = false;
            try ident(a, out, name, sel.quote);
        };
        try out.appendSlice(a, ") VALUES (");
        first = true;
        for (0..rs.columns.len) |col| if (sel.includes(col)) {
            if (!first) try out.appendSlice(a, ", ");
            first = false;
            try sqlValue(a, out, rs.cell(r, col));
        };
        try out.appendSlice(a, ");\n");
    }
}

fn inList(a: std.mem.Allocator, out: *W, sel: Selection) !void {
    const rs = sel.rs;
    const col = sel.only orelse 0;
    try out.append(a, '(');
    for (0..sel.rowCount()) |i| {
        if (i > 0) try out.appendSlice(a, ", ");
        try sqlValue(a, out, rs.cell(sel.row(i), col));
    }
    try out.append(a, ')');
}

/// Parses CSV (RFC 4180: quoted fields, doubled quotes, CRLF or LF) into
/// rows of fields, allocated with `a`.
pub fn parseCsv(a: std.mem.Allocator, text: []const u8, sep: u8) ![][][]const u8 {
    var rows: std.ArrayList([][]const u8) = .empty;
    var fields: std.ArrayList([]const u8) = .empty;
    var cur: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    var quoted = false;
    var any = false;
    // Skip a byte order mark.
    if (std.mem.startsWith(u8, text, "\xEF\xBB\xBF")) i = 3;
    while (i < text.len) : (i += 1) {
        const ch = text[i];
        if (quoted) {
            if (ch == '"') {
                if (i + 1 < text.len and text[i + 1] == '"') {
                    try cur.append(a, '"');
                    i += 1;
                } else quoted = false;
            } else try cur.append(a, ch);
            continue;
        }
        any = true;
        if (ch == '"') {
            quoted = true;
        } else if (ch == sep) {
            try fields.append(a, try cur.toOwnedSlice(a));
        } else if (ch == '\n' or ch == '\r') {
            if (ch == '\r' and i + 1 < text.len and text[i + 1] == '\n') i += 1;
            try fields.append(a, try cur.toOwnedSlice(a));
            try rows.append(a, try fields.toOwnedSlice(a));
            any = false;
        } else try cur.append(a, ch);
    }
    if (any or cur.items.len > 0 or fields.items.len > 0) {
        try fields.append(a, try cur.toOwnedSlice(a));
        try rows.append(a, try fields.toOwnedSlice(a));
    }
    return rows.toOwnedSlice(a);
}

fn testRows(a: std.mem.Allocator) !driver.ResultSet {
    var rs: driver.ResultSet = .init(a);
    const cols = try rs.arena.allocator().dupe([]const u8, &.{ "id", "name" });
    const cells = try rs.arena.allocator().dupe(driver.Cell, &.{
        .{ .text = "1", .number = true }, .{ .text = "Ada, \"the\" first" },
        .{ .text = "2", .number = true }, .{ .text = "NULL", .is_null = true },
    });
    rs.columns = cols;
    rs.cells = cells;
    rs.row_count = 2;
    return rs;
}

test "formats" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var rs = try testRows(std.testing.allocator);
    defer rs.deinit();
    const sel: Selection = .{ .rs = &rs, .table = "people" };
    try std.testing.expectEqualStrings("id,name\r\n1,\"Ada, \"\"the\"\" first\"\r\n2,\r\n", try toOwned(a, sel, .csv));
    try std.testing.expectEqualStrings("{\"id\": 1, \"name\": \"Ada, \\\"the\\\" first\"}\n{\"id\": 2, \"name\": null}\n", try toOwned(a, sel, .jsonl));
    try std.testing.expectEqualStrings("INSERT INTO \"people\" (\"id\", \"name\") VALUES (1, 'Ada, \"the\" first');\nINSERT INTO \"people\" (\"id\", \"name\") VALUES (2, NULL);\n", try toOwned(a, sel, .sql_insert));
    try std.testing.expectEqualStrings("(1, 2)", try toOwned(a, .{ .rs = &rs, .only = 0 }, .in_list));
    const md = try toOwned(a, sel, .markdown);
    try std.testing.expect(std.mem.startsWith(u8, md, "| id | name |\n| ---: | --- |\n"));
}

test "CSV files start with a byte order mark, which parseCsv skips" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("", filePrefix(.json));
    const text = try std.mem.concat(a, u8, &.{ filePrefix(.csv), "tên\r\nViệt\r\n" });
    const rows = try parseCsv(a, text, ',');
    try std.testing.expectEqualStrings("tên", rows[0][0]);
    try std.testing.expectEqualStrings("Việt", rows[1][0]);
}

test "parseCsv" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const rows = try parseCsv(arena.allocator(), "a,b\r\n1,\"x,\"\"y\"\"\nz\"\n2,\n", ',');
    try std.testing.expectEqual(@as(usize, 3), rows.len);
    try std.testing.expectEqualStrings("x,\"y\"\nz", rows[1][1]);
    try std.testing.expectEqualStrings("", rows[2][1]);
}
