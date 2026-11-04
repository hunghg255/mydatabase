//! Rows from a file to import: CSV, JSON (an array of objects, or one object a
//! line) and Excel workbooks (the first sheet). Every format comes out as rows
//! of text fields, the first holding the column names when the file has any.
const std = @import("std");
const formats = @import("formats.zig");
const flate = std.compress.flate;

pub const Rows = [][][]const u8;

pub const extensions = [_][]const u8{ "csv", "tsv", "txt", "json", "jsonl", "ndjson", "xlsx" };

pub fn parse(a: std.mem.Allocator, path: []const u8, bytes: []const u8) !Rows {
    const ext = std.fs.path.extension(path);
    if (std.ascii.eqlIgnoreCase(ext, ".xlsx")) return parseXlsx(a, bytes);
    if (std.ascii.eqlIgnoreCase(ext, ".json") or std.ascii.eqlIgnoreCase(ext, ".jsonl") or std.ascii.eqlIgnoreCase(ext, ".ndjson")) return parseJson(a, bytes);
    return formats.parseCsv(a, bytes, if (std.ascii.eqlIgnoreCase(ext, ".tsv")) '\t' else ',');
}

/// Objects as rows, their keys in the order first seen as the first row.
pub fn parseJson(a: std.mem.Allocator, bytes: []const u8) !Rows {
    const text = std.mem.trim(u8, bytes, " \t\r\n\xEF\xBB\xBF");
    var objects: std.ArrayList(std.json.ObjectMap) = .empty;
    if (text.len > 0 and text[0] == '[') {
        const value = try std.json.parseFromSliceLeaky(std.json.Value, a, text, .{ .parse_numbers = false });
        if (value != .array) return error.NotRows;
        for (value.array.items) |item| {
            if (item != .object) return error.NotRows;
            try objects.append(a, item.object);
        }
    } else {
        var lines = std.mem.tokenizeAny(u8, text, "\r\n");
        while (lines.next()) |line| {
            const t = std.mem.trim(u8, line, " \t");
            if (t.len == 0) continue;
            const value = try std.json.parseFromSliceLeaky(std.json.Value, a, t, .{ .parse_numbers = false });
            if (value != .object) return error.NotRows;
            try objects.append(a, value.object);
        }
    }
    var names: std.ArrayList([]const u8) = .empty;
    for (objects.items) |o| for (o.keys()) |k| {
        var known = false;
        for (names.items) |n| known = known or std.mem.eql(u8, n, k);
        if (!known) try names.append(a, k);
    };
    const rows = try a.alloc([][]const u8, objects.items.len + 1);
    rows[0] = names.items;
    for (objects.items, rows[1..]) |o, *row| {
        row.* = try a.alloc([]const u8, names.items.len);
        for (names.items, row.*) |n, *field| field.* = if (o.get(n)) |v| try jsonField(a, v) else "";
    }
    return rows;
}

fn jsonField(a: std.mem.Allocator, v: std.json.Value) ![]const u8 {
    return switch (v) {
        .null => "",
        .string => |s| s,
        .number_string => |s| s,
        .bool => |b| if (b) "true" else "false",
        else => std.json.Stringify.valueAlloc(a, v, .{}),
    };
}

/// A file of a zip, by name, unpacked.
pub fn zipEntry(a: std.mem.Allocator, zip: []const u8, name: []const u8) !?[]const u8 {
    if (zip.len < 22) return error.NotAZip;
    var end = zip.len - 22;
    while (std.mem.readInt(u32, zip[end..][0..4], .little) != 0x06054b50) {
        if (end == 0) return error.NotAZip;
        end -= 1;
    }
    var at: usize = std.mem.readInt(u32, zip[end + 16 ..][0..4], .little);
    for (0..std.mem.readInt(u16, zip[end + 10 ..][0..2], .little)) |_| {
        if (at + 46 > zip.len or std.mem.readInt(u32, zip[at..][0..4], .little) != 0x02014b50) return error.NotAZip;
        const method = std.mem.readInt(u16, zip[at + 10 ..][0..2], .little);
        const packed_len = std.mem.readInt(u32, zip[at + 20 ..][0..4], .little);
        const name_len = std.mem.readInt(u16, zip[at + 28 ..][0..2], .little);
        const extra = std.mem.readInt(u16, zip[at + 30 ..][0..2], .little);
        const comment = std.mem.readInt(u16, zip[at + 32 ..][0..2], .little);
        const local: usize = std.mem.readInt(u32, zip[at + 42 ..][0..4], .little);
        if (at + 46 + name_len > zip.len) return error.NotAZip;
        if (std.mem.eql(u8, zip[at + 46 ..][0..name_len], name)) {
            if (local + 30 > zip.len) return error.NotAZip;
            const start = local + 30 + std.mem.readInt(u16, zip[local + 26 ..][0..2], .little) + std.mem.readInt(u16, zip[local + 28 ..][0..2], .little);
            if (start + packed_len > zip.len) return error.NotAZip;
            const body = zip[start..][0..packed_len];
            if (method == 0) return body;
            if (method != 8) return error.NotAZip;
            var r: std.Io.Reader = .fixed(body);
            const window = try a.alloc(u8, flate.max_window_len);
            var d: flate.Decompress = .init(&r, .raw, window);
            return d.reader.allocRemaining(a, .limited(512 << 20)) catch error.NotAZip;
        }
        at += 46 + name_len + extra + comment;
    }
    return null;
}

/// `&amp;`, `&#13;` and `_x000D_` turned back into what they stand for.
fn unescape(a: std.mem.Allocator, s: []const u8) ![]const u8 {
    if (std.mem.indexOfAny(u8, s, "&_") == null) return s;
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < s.len) {
        if (s[i] == '&') if (std.mem.indexOfScalarPos(u8, s, i, ';')) |semi| {
            const name = s[i + 1 .. semi];
            const named: ?u8 = if (std.mem.eql(u8, name, "amp")) '&' else if (std.mem.eql(u8, name, "lt")) '<' else if (std.mem.eql(u8, name, "gt")) '>' else if (std.mem.eql(u8, name, "quot")) '"' else if (std.mem.eql(u8, name, "apos")) '\'' else null;
            if (named) |ch| {
                try out.append(a, ch);
                i = semi + 1;
                continue;
            }
            if (name.len > 1 and name[0] == '#') {
                const code = if (name[1] == 'x') std.fmt.parseInt(u21, name[2..], 16) else std.fmt.parseInt(u21, name[1..], 10);
                if (code) |cp| {
                    var buf: [4]u8 = undefined;
                    const n = std.unicode.utf8Encode(cp, &buf) catch 0;
                    try out.appendSlice(a, buf[0..n]);
                    i = semi + 1;
                    continue;
                } else |_| {}
            }
        };
        if (s[i] == '_' and i + 7 <= s.len and s[i + 1] == 'x' and s[i + 6] == '_') if (std.fmt.parseInt(u21, s[i + 2 .. i + 6], 16)) |cp| {
            var buf: [4]u8 = undefined;
            const n = std.unicode.utf8Encode(cp, &buf) catch 0;
            try out.appendSlice(a, buf[0..n]);
            i += 7;
            continue;
        } else |_| {};
        try out.append(a, s[i]);
        i += 1;
    }
    return out.items;
}

/// The text of `tag` elements in `xml`, joined (an `<si>`'s runs).
fn joinedText(a: std.mem.Allocator, xml: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var at: usize = 0;
    while (std.mem.indexOfPos(u8, xml, at, "<t")) |open| {
        const after = open + 2;
        if (after >= xml.len) break;
        // `<t>` or `<t attr...>`, and not `<tag>`.
        if (xml[after] != '>' and xml[after] != ' ') {
            at = after;
            continue;
        }
        const gt = std.mem.indexOfScalarPos(u8, xml, open, '>') orelse break;
        if (xml[gt - 1] == '/') {
            at = gt + 1;
            continue;
        }
        const close = std.mem.indexOfPos(u8, xml, gt, "</t>") orelse break;
        try out.appendSlice(a, xml[gt + 1 .. close]);
        at = close + 4;
    }
    return unescape(a, out.items);
}

/// What `<x ...>` says for `name`, in the attributes `attrs`.
fn attribute(attrs: []const u8, name: []const u8) ?[]const u8 {
    var at: usize = 0;
    while (std.mem.indexOfPos(u8, attrs, at, name)) |i| {
        at = i + name.len;
        if (i > 0 and attrs[i - 1] != ' ') continue;
        if (at + 1 >= attrs.len or attrs[at] != '=' or attrs[at + 1] != '"') continue;
        const end = std.mem.indexOfScalarPos(u8, attrs, at + 2, '"') orelse return null;
        return attrs[at + 2 .. end];
    }
    return null;
}

/// The column of a reference like `AB12`, from 0.
fn columnOf(ref: []const u8) usize {
    var n: usize = 0;
    for (ref) |ch| {
        if (!std.ascii.isAlphabetic(ch)) break;
        n = n * 26 + (std.ascii.toUpper(ch) - 'A' + 1);
    }
    return n -| 1;
}

/// A workbook's first sheet, cells of text and numbers. Dates stay the numbers
/// Excel keeps them as.
pub fn parseXlsx(a: std.mem.Allocator, bytes: []const u8) !Rows {
    var strings: std.ArrayList([]const u8) = .empty;
    if (try zipEntry(a, bytes, "xl/sharedStrings.xml")) |xml| {
        var at: usize = 0;
        while (std.mem.indexOfPos(u8, xml, at, "<si>")) |open| {
            const close = std.mem.indexOfPos(u8, xml, open, "</si>") orelse break;
            try strings.append(a, try joinedText(a, xml[open..close]));
            at = close + 5;
        }
    }
    const sheet = (try zipEntry(a, bytes, "xl/worksheets/sheet1.xml")) orelse return error.NoSheet;
    var rows: std.ArrayList([][]const u8) = .empty;
    var at: usize = 0;
    var width: usize = 0;
    while (std.mem.indexOfPos(u8, sheet, at, "<row")) |row_open| {
        const head_end = std.mem.indexOfScalarPos(u8, sheet, row_open, '>') orelse break;
        if (sheet[head_end - 1] == '/') {
            at = head_end + 1;
            try rows.append(a, &.{});
            continue;
        }
        const row_end = std.mem.indexOfPos(u8, sheet, head_end, "</row>") orelse break;
        var fields: std.ArrayList([]const u8) = .empty;
        var cat = head_end;
        while (std.mem.indexOfPos(u8, sheet[0..row_end], cat, "<c ")) |cell_open| {
            const gt = std.mem.indexOfScalarPos(u8, sheet, cell_open, '>') orelse break;
            const attrs = sheet[cell_open + 3 .. gt];
            const col = if (attribute(attrs, "r")) |ref| columnOf(ref) else fields.items.len;
            if (sheet[gt - 1] == '/') {
                cat = gt + 1;
                continue;
            }
            const close = std.mem.indexOfPos(u8, sheet, gt, "</c>") orelse break;
            const inner = sheet[gt + 1 .. close];
            const kind = attribute(attrs, "t") orelse "n";
            var value: []const u8 = "";
            if (std.mem.eql(u8, kind, "inlineStr")) {
                value = try joinedText(a, inner);
            } else if (std.mem.indexOf(u8, inner, "<v>")) |v_open| if (std.mem.indexOfPos(u8, inner, v_open, "</v>")) |v_close| {
                const raw = inner[v_open + 3 .. v_close];
                if (std.mem.eql(u8, kind, "s")) {
                    const i = std.fmt.parseInt(usize, raw, 10) catch strings.items.len;
                    if (i < strings.items.len) value = strings.items[i];
                } else value = try unescape(a, raw);
            };
            while (fields.items.len < col) try fields.append(a, "");
            try fields.append(a, value);
            cat = close + 4;
        }
        width = @max(width, fields.items.len);
        try rows.append(a, fields.items);
        at = row_end + 6;
    }
    // Every row as wide as the widest: the mapping reads the first.
    for (rows.items) |*row| if (row.len < width) {
        const full = try a.alloc([]const u8, width);
        @memcpy(full[0..row.len], row.*);
        @memset(full[row.len..], "");
        row.* = full;
    };
    return rows.items;
}

test "json rows" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const rows = try parseJson(a, "[{\"id\":12345678901234567890,\"tên\":\"Mai\"},{\"id\":2,\"tag\":{\"x\":1},\"ok\":true,\"tên\":null}]");
    try std.testing.expectEqual(@as(usize, 3), rows.len);
    try std.testing.expectEqualStrings("tên", rows[0][1]);
    try std.testing.expectEqualStrings("12345678901234567890", rows[1][0]);
    try std.testing.expectEqualStrings("", rows[2][1]);
    try std.testing.expectEqualStrings("{\"x\":1}", rows[2][2]);
    try std.testing.expectEqualStrings("true", rows[2][3]);
    const lines = try parseJson(a, "{\"a\":1}\r\n\r\n{\"a\":2}\n");
    try std.testing.expectEqual(@as(usize, 3), lines.len);
    try std.testing.expectEqualStrings("2", lines[2][0]);
    try std.testing.expectError(error.NotRows, parseJson(a, "[1,2]"));
}

test "a workbook this app writes reads back" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const driver = @import("driver.zig");
    var rs: driver.ResultSet = .init(std.testing.allocator);
    defer rs.deinit();
    const ra = rs.arena.allocator();
    rs.columns = try ra.dupe([]const u8, &.{ "id", "tên", "ghi" });
    rs.cells = try ra.dupe(driver.Cell, &.{
        .{ .text = "1", .number = true }, .{ .text = "a & <b>_x0041_\r\ny" }, .{ .text = "NULL", .is_null = true },
        .{ .text = "2.5", .number = true }, .{ .text = "Việt" },              .{ .text = "z" },
    });
    rs.row_count = 2;
    const file = try formats.toOwned(a, .{ .rs = &rs, .table = "t" }, .xlsx);
    const rows = try parse(a, "x.XLSX", file);
    try std.testing.expectEqual(@as(usize, 3), rows.len);
    try std.testing.expectEqualStrings("tên", rows[0][1]);
    try std.testing.expectEqualStrings("a & <b>_x0041_\r\ny", rows[1][1]);
    // The empty cell is left out of the file and comes back empty.
    try std.testing.expectEqualStrings("", rows[1][2]);
    try std.testing.expectEqualStrings("2.5", rows[2][0]);
    try std.testing.expectEqualStrings("z", rows[2][2]);
}

test "a workbook with shared strings, as Excel writes" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("ab&", try joinedText(a, "<si><r><rPr/><t>a</t></r><r><t xml:space=\"preserve\">b&amp;</t></r></si>"));
    try std.testing.expectEqual(@as(usize, 27), columnOf("AB12"));
    try std.testing.expectEqualStrings("s", attribute("r=\"A1\" s=\"3\" t=\"s\"", "t").?);
    try std.testing.expectEqualStrings("A1", attribute("r=\"A1\" s=\"3\" t=\"s\"", "r").?);
    try std.testing.expectError(error.NotAZip, parseXlsx(a, "not a zip file, not at all so"));
}
