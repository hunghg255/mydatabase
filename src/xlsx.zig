//! Rows as an Excel workbook: one worksheet of inline strings and numbers, in
//! a zip made here. A number goes as a number only when Excel keeps every digit
//! of it, so long ids stay whole, and a text value is never read as a formula.
const std = @import("std");
const driver = @import("driver.zig");
const formats = @import("formats.zig");
const flate = std.compress.flate;

const W = std.ArrayList(u8);

/// What a cell of Excel holds at most, in UTF-16 units.
pub const max_cell = 32767;
/// A sheet's rows: more can't be opened.
const max_rows = 1_048_576;

pub const Error = error{ OutOfMemory, TooBig };

pub fn write(a: std.mem.Allocator, out: *W, sel: formats.Selection) Error!void {
    const sheet = try sheetXml(a, sel);
    const workbook = try std.fmt.allocPrint(a, workbook_head ++ "{s}" ++ workbook_tail, .{try sheetName(a, sel.table)});
    var zip: Zip = .{ .a = a, .out = out };
    try zip.add("[Content_Types].xml", content_types);
    try zip.add("_rels/.rels", root_rels);
    try zip.add("xl/workbook.xml", workbook);
    try zip.add("xl/_rels/workbook.xml.rels", workbook_rels);
    try zip.add("xl/styles.xml", styles);
    try zip.add("xl/worksheets/sheet1.xml", sheet);
    try zip.finish();
}

/// The values a workbook would cut, being longer than a cell holds.
pub fn cutCells(sel: formats.Selection) usize {
    var n: usize = 0;
    for (0..sel.rowCount()) |i| {
        for (0..sel.rs.columns.len) |col| if (sel.includes(col)) {
            const cell = sel.rs.cell(sel.row(i), col);
            if (!cell.is_null and cell.text.len > max_cell and utf16Len(cell.text) > max_cell) n += 1;
        };
    }
    return n;
}

fn utf16Len(s: []const u8) usize {
    var n: usize = 0;
    for (s) |b| {
        if (b & 0xC0 != 0x80) n += 1;
        if (b >= 0xF0) n += 1;
    }
    return n;
}

fn sheetXml(a: std.mem.Allocator, sel: formats.Selection) Error![]const u8 {
    const rs = sel.rs;
    if (sel.rowCount() + @intFromBool(sel.header) > max_rows) return error.TooBig;
    var out: W = .empty;
    try out.appendSlice(a, "<?xml version=\"1.0\" encoding=\"UTF-8\" standalone=\"yes\"?>\n<worksheet xmlns=\"http://schemas.openxmlformats.org/spreadsheetml/2006/main\">");
    if (sel.header) try out.appendSlice(a, "<sheetViews><sheetView workbookViewId=\"0\"><pane ySplit=\"1\" topLeftCell=\"A2\" activePane=\"bottomLeft\" state=\"frozen\"/></sheetView></sheetViews>");
    try widths(a, &out, sel);
    try out.appendSlice(a, "<sheetData>");
    var line: usize = 1;
    if (sel.header) {
        try out.print(a, "<row r=\"{d}\">", .{line});
        var at: usize = 0;
        for (rs.columns, 0..) |name, col| if (sel.includes(col)) {
            try textCell(a, &out, at, line, name, true);
            at += 1;
        };
        try out.appendSlice(a, "</row>");
        line += 1;
    }
    for (0..sel.rowCount()) |i| {
        try out.print(a, "<row r=\"{d}\">", .{line});
        var at: usize = 0;
        for (0..rs.columns.len) |col| if (sel.includes(col)) {
            defer at += 1;
            const cell = rs.cell(sel.row(i), col);
            if (cell.is_null) continue;
            if (cell.number and exactNumber(cell.text)) {
                try out.appendSlice(a, "<c r=\"");
                try cellRef(a, &out, at, line);
                try out.appendSlice(a, "\"><v>");
                if (cell.text[0] == '.') try out.append(a, '0');
                if (std.mem.startsWith(u8, cell.text, "-.")) {
                    try out.appendSlice(a, "-0");
                    try out.appendSlice(a, cell.text[1..]);
                } else try out.appendSlice(a, cell.text);
                try out.appendSlice(a, "</v></c>");
            } else try textCell(a, &out, at, line, cell.text, false);
        };
        try out.appendSlice(a, "</row>");
        line += 1;
    }
    try out.appendSlice(a, "</sheetData></worksheet>");
    return out.items;
}

/// Columns as wide as their first rows need.
fn widths(a: std.mem.Allocator, out: *W, sel: formats.Selection) Error!void {
    const rs = sel.rs;
    try out.appendSlice(a, "<cols>");
    var at: usize = 1;
    var any = false;
    for (rs.columns, 0..) |name, col| if (sel.includes(col)) {
        var chars = name.len;
        for (0..@min(sel.rowCount(), 100)) |i| chars = @max(chars, rs.cell(sel.row(i), col).text.len);
        try out.print(a, "<col min=\"{d}\" max=\"{d}\" width=\"{d}\" customWidth=\"1\"/>", .{ at, at, std.math.clamp(chars + 2, 8, 60) });
        at += 1;
        any = true;
    };
    if (any) try out.appendSlice(a, "</cols>") else out.shrinkRetainingCapacity(out.items.len - "<cols>".len);
}

fn cellRef(a: std.mem.Allocator, out: *W, col: usize, row: usize) Error!void {
    var letters: [4]u8 = undefined;
    var i = letters.len;
    var n = col + 1;
    while (n > 0) {
        n -= 1;
        i -= 1;
        letters[i] = 'A' + @as(u8, @intCast(n % 26));
        n /= 26;
    }
    try out.appendSlice(a, letters[i..]);
    try out.print(a, "{d}", .{row});
}

fn textCell(a: std.mem.Allocator, out: *W, col: usize, row: usize, text: []const u8, bold: bool) Error!void {
    try out.appendSlice(a, "<c r=\"");
    try cellRef(a, out, col, row);
    try out.appendSlice(a, if (bold) "\" s=\"1\" t=\"inlineStr\"><is><t xml:space=\"preserve\">" else "\" t=\"inlineStr\"><is><t xml:space=\"preserve\">");
    try xmlText(a, out, text, max_cell);
    try out.appendSlice(a, "</t></is></c>");
}

/// Plain decimal notation of at most the 15 digits Excel keeps.
fn exactNumber(s: []const u8) bool {
    var i: usize = 0;
    if (i < s.len and s[i] == '-') i += 1;
    var digits: usize = 0;
    var significant: usize = 0;
    var dot = false;
    while (i < s.len) : (i += 1) {
        if (s[i] == '.') {
            if (dot) return false;
            dot = true;
        } else if (std.ascii.isDigit(s[i])) {
            digits += 1;
            if (significant > 0 or s[i] != '0') significant += 1;
        } else return false;
    }
    return digits > 0 and significant <= 15;
}

/// `s` as XML text of at most `limit` UTF-16 units, without what XML can't
/// hold. `_x0041_` means a character to Excel, so its underscore is written so
/// that it stays what it was.
fn xmlText(a: std.mem.Allocator, out: *W, s: []const u8, limit: usize) Error!void {
    var i: usize = 0;
    var units: usize = 0;
    while (i < s.len) {
        const len = std.unicode.utf8ByteSequenceLength(s[i]) catch 0;
        const cp: u21 = if (len == 0 or i + len > s.len) 0xFFFD else std.unicode.utf8Decode(s[i .. i + len]) catch 0xFFFD;
        const step: usize = if (cp == 0xFFFD and (len == 0 or i + len > s.len)) 1 else len;
        units += if (cp >= 0x10000) @as(usize, 2) else 1;
        if (units > limit) return;
        switch (cp) {
            '&' => try out.appendSlice(a, "&amp;"),
            '<' => try out.appendSlice(a, "&lt;"),
            '>' => try out.appendSlice(a, "&gt;"),
            '\r' => try out.appendSlice(a, "&#13;"),
            '\t', '\n' => try out.append(a, @intCast(cp)),
            0...8, 11, 12, 14...0x1f => {},
            0xFFFE, 0xFFFF => try out.appendSlice(a, "\u{FFFD}"),
            '_' => try out.appendSlice(a, if (isEscape(s[i..])) "_x005F_" else "_"),
            else => {
                if (cp == 0xFFFD) {
                    try out.appendSlice(a, "\u{FFFD}");
                } else try out.appendSlice(a, s[i .. i + step]);
            },
        }
        i += step;
    }
}

fn isEscape(s: []const u8) bool {
    if (s.len < 7 or s[1] != 'x' or s[6] != '_') return false;
    for (s[2..6]) |ch| if (!std.ascii.isHex(ch)) return false;
    return true;
}

/// `table` as Excel takes a sheet's name, escaped for XML.
fn sheetName(a: std.mem.Allocator, table: []const u8) Error![]const u8 {
    var plain: W = .empty;
    var it = std.mem.tokenizeAny(u8, table, "\\/?*[]:'");
    var units: usize = 0;
    outer: while (it.next()) |part| {
        if (plain.items.len > 0) try plain.append(a, '_');
        var i: usize = 0;
        while (i < part.len) {
            const len = std.unicode.utf8ByteSequenceLength(part[i]) catch 1;
            if (i + len > part.len) break;
            units += if (len == 4) @as(usize, 2) else 1;
            if (units > 31) break :outer;
            try plain.appendSlice(a, part[i .. i + len]);
            i += len;
        }
    }
    if (plain.items.len == 0) try plain.appendSlice(a, "Sheet1");
    var out: W = .empty;
    try xmlText(a, &out, plain.items, 31);
    // Quotes aren't in it: the tokens above took them out.
    return out.items;
}

/// A zip being written: stored or deflated, whichever is smaller.
const Zip = struct {
    a: std.mem.Allocator,
    out: *W,
    central: W = .empty,
    count: u16 = 0,

    fn le(z: *Zip, list: *W, comptime T: type, v: T) Error!void {
        var buf: [@sizeOf(T)]u8 = undefined;
        std.mem.writeInt(T, &buf, v, .little);
        try list.appendSlice(z.a, &buf);
    }

    fn add(z: *Zip, name: []const u8, data: []const u8) Error!void {
        const crc = std.hash.Crc32.hash(data);
        const packed_data = deflate(z.a, data) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            error.WriteFailed => data,
        };
        const stored = packed_data.len >= data.len;
        const body = if (stored) data else packed_data;
        const limit = std.math.maxInt(u32);
        if (z.out.items.len > limit or body.len > limit or data.len > limit) return error.TooBig;
        const at: u32 = @intCast(z.out.items.len);
        const method: u16 = if (stored) 0 else 8;
        // The local header.
        try z.le(z.out, u32, 0x04034b50);
        try z.fields(z.out, method, crc, body.len, data.len, name.len);
        try z.out.appendSlice(z.a, name);
        try z.out.appendSlice(z.a, body);
        // Its entry in the directory.
        try z.le(&z.central, u32, 0x02014b50);
        try z.le(&z.central, u16, 20);
        try z.fields(&z.central, method, crc, body.len, data.len, name.len);
        try z.le(&z.central, u16, 0); // comment
        try z.le(&z.central, u16, 0); // disk
        try z.le(&z.central, u16, 0); // internal attributes
        try z.le(&z.central, u32, 0); // external attributes
        try z.le(&z.central, u32, at);
        try z.central.appendSlice(z.a, name);
        z.count += 1;
    }

    fn fields(z: *Zip, list: *W, method: u16, crc: u32, packed_len: usize, len: usize, name_len: usize) Error!void {
        try z.le(list, u16, 20); // version needed
        try z.le(list, u16, 0); // flags
        try z.le(list, u16, method);
        try z.le(list, u16, 0); // time
        try z.le(list, u16, 0x21); // 1980-01-01
        try z.le(list, u32, crc);
        try z.le(list, u32, @intCast(packed_len));
        try z.le(list, u32, @intCast(len));
        try z.le(list, u16, @intCast(name_len));
        try z.le(list, u16, 0); // extra
    }

    fn finish(z: *Zip) Error!void {
        const limit = std.math.maxInt(u32);
        if (z.out.items.len + z.central.items.len > limit) return error.TooBig;
        const start: u32 = @intCast(z.out.items.len);
        try z.out.appendSlice(z.a, z.central.items);
        try z.le(z.out, u32, 0x06054b50);
        try z.le(z.out, u16, 0);
        try z.le(z.out, u16, 0);
        try z.le(z.out, u16, z.count);
        try z.le(z.out, u16, z.count);
        try z.le(z.out, u32, @intCast(z.central.items.len));
        try z.le(z.out, u32, start);
        try z.le(z.out, u16, 0);
    }
};

fn deflate(a: std.mem.Allocator, data: []const u8) error{ OutOfMemory, WriteFailed }![]const u8 {
    var sink: std.Io.Writer.Allocating = try .initCapacity(a, data.len / 4 + 1024);
    const window = try a.alloc(u8, flate.max_window_len);
    defer a.free(window);
    const comp = try a.create(flate.Compress);
    defer a.destroy(comp);
    comp.* = try flate.Compress.init(&sink.writer, window, .raw, .level_1);
    try comp.writer.writeAll(data);
    try comp.finish();
    return sink.written();
}

const content_types =
    "<?xml version=\"1.0\" encoding=\"UTF-8\" standalone=\"yes\"?>\n<Types xmlns=\"http://schemas.openxmlformats.org/package/2006/content-types\">" ++
    "<Default Extension=\"rels\" ContentType=\"application/vnd.openxmlformats-package.relationships+xml\"/>" ++
    "<Default Extension=\"xml\" ContentType=\"application/xml\"/>" ++
    "<Override PartName=\"/xl/workbook.xml\" ContentType=\"application/vnd.openxmlformats-officedocument.spreadsheetml.sheet.main+xml\"/>" ++
    "<Override PartName=\"/xl/worksheets/sheet1.xml\" ContentType=\"application/vnd.openxmlformats-officedocument.spreadsheetml.worksheet+xml\"/>" ++
    "<Override PartName=\"/xl/styles.xml\" ContentType=\"application/vnd.openxmlformats-officedocument.spreadsheetml.styles+xml\"/></Types>";

const root_rels =
    "<?xml version=\"1.0\" encoding=\"UTF-8\" standalone=\"yes\"?>\n<Relationships xmlns=\"http://schemas.openxmlformats.org/package/2006/relationships\">" ++
    "<Relationship Id=\"rId1\" Type=\"http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument\" Target=\"xl/workbook.xml\"/></Relationships>";

const workbook_head =
    "<?xml version=\"1.0\" encoding=\"UTF-8\" standalone=\"yes\"?>\n<workbook xmlns=\"http://schemas.openxmlformats.org/spreadsheetml/2006/main\" xmlns:r=\"http://schemas.openxmlformats.org/officeDocument/2006/relationships\"><sheets><sheet name=\"";
const workbook_tail = "\" sheetId=\"1\" r:id=\"rId1\"/></sheets></workbook>";

const workbook_rels =
    "<?xml version=\"1.0\" encoding=\"UTF-8\" standalone=\"yes\"?>\n<Relationships xmlns=\"http://schemas.openxmlformats.org/package/2006/relationships\">" ++
    "<Relationship Id=\"rId1\" Type=\"http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet\" Target=\"worksheets/sheet1.xml\"/>" ++
    "<Relationship Id=\"rId2\" Type=\"http://schemas.openxmlformats.org/officeDocument/2006/relationships/styles\" Target=\"styles.xml\"/></Relationships>";

const styles =
    "<?xml version=\"1.0\" encoding=\"UTF-8\" standalone=\"yes\"?>\n<styleSheet xmlns=\"http://schemas.openxmlformats.org/spreadsheetml/2006/main\">" ++
    "<fonts count=\"2\"><font><sz val=\"11\"/><name val=\"Calibri\"/></font><font><b/><sz val=\"11\"/><name val=\"Calibri\"/></font></fonts>" ++
    "<fills count=\"2\"><fill><patternFill patternType=\"none\"/></fill><fill><patternFill patternType=\"gray125\"/></fill></fills>" ++
    "<borders count=\"1\"><border><left/><right/><top/><bottom/><diagonal/></border></borders>" ++
    "<cellStyleXfs count=\"1\"><xf numFmtId=\"0\" fontId=\"0\" fillId=\"0\" borderId=\"0\"/></cellStyleXfs>" ++
    "<cellXfs count=\"2\"><xf numFmtId=\"0\" fontId=\"0\" fillId=\"0\" borderId=\"0\" xfId=\"0\"/><xf numFmtId=\"0\" fontId=\"1\" fillId=\"0\" borderId=\"0\" xfId=\"0\" applyFont=\"1\"/></cellXfs></styleSheet>";

/// A file of `zip` by name, read back through its directory.
fn testEntry(a: std.mem.Allocator, zip: []const u8, name: []const u8) ![]const u8 {
    const end = zip.len - 22;
    try std.testing.expectEqual(@as(u32, 0x06054b50), std.mem.readInt(u32, zip[end..][0..4], .little));
    var at: usize = std.mem.readInt(u32, zip[end + 16 ..][0..4], .little);
    for (0..std.mem.readInt(u16, zip[end + 10 ..][0..2], .little)) |_| {
        const method = std.mem.readInt(u16, zip[at + 10 ..][0..2], .little);
        const crc = std.mem.readInt(u32, zip[at + 16 ..][0..4], .little);
        const packed_len = std.mem.readInt(u32, zip[at + 20 ..][0..4], .little);
        const name_len = std.mem.readInt(u16, zip[at + 28 ..][0..2], .little);
        const local = std.mem.readInt(u32, zip[at + 42 ..][0..4], .little);
        if (std.mem.eql(u8, zip[at + 46 ..][0..name_len], name)) {
            const body = zip[local + 30 + name_len ..][0..packed_len];
            var data = body;
            if (method == 8) {
                var r: std.Io.Reader = .fixed(body);
                const window = try a.alloc(u8, flate.max_window_len);
                var d: flate.Decompress = .init(&r, .raw, window);
                data = try d.reader.allocRemaining(a, .unlimited);
            }
            try std.testing.expectEqual(crc, std.hash.Crc32.hash(data));
            return data;
        }
        at += 46 + name_len;
    }
    return error.TestUnexpectedResult;
}

test "a workbook holds its rows, in a zip its directory can read" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var rs: driver.ResultSet = .init(std.testing.allocator);
    defer rs.deinit();
    const ra = rs.arena.allocator();
    rs.columns = try ra.dupe([]const u8, &.{ "__rowid", "id", "tên <x>", "n" });
    rs.cells = try ra.dupe(driver.Cell, &.{
        .{ .text = "AAA" }, .{ .text = "12345678901234567", .number = true }, .{ .text = "=1+1 & \x01_x0041_" }, .{ .text = ".5", .number = true },
        .{ .text = "BBB" }, .{ .text = "7", .number = true },                 .{ .text = "NULL", .is_null = true }, .{ .text = "-1.25", .number = true },
    });
    rs.row_count = 2;
    var out: W = .empty;
    try write(a, &out, .{ .rs = &rs, .skip = 0, .table = "bảng:một" });
    const sheet = try testEntry(a, out.items, "xl/worksheets/sheet1.xml");
    const has = struct {
        fn has(s: []const u8, part: []const u8) !void {
            if (std.mem.indexOf(u8, s, part) == null) {
                std.debug.print("missing {s}\n", .{part});
                return error.TestUnexpectedResult;
            }
        }
    }.has;
    try has(sheet, "<c r=\"B1\" s=\"1\" t=\"inlineStr\"><is><t xml:space=\"preserve\">tên &lt;x&gt;</t>");
    // Seventeen digits would lose some as a number; a formula stays text.
    try has(sheet, "<c r=\"A2\" t=\"inlineStr\"><is><t xml:space=\"preserve\">12345678901234567</t>");
    try has(sheet, "<t xml:space=\"preserve\">=1+1 &amp; _x005F_x0041_</t>");
    try has(sheet, "<c r=\"C2\"><v>0.5</v></c>");
    try has(sheet, "<c r=\"A3\"><v>7</v></c>");
    try has(sheet, "<c r=\"C3\"><v>-1.25</v></c>");
    try std.testing.expect(std.mem.indexOf(u8, sheet, "AAA") == null);
    try has(try testEntry(a, out.items, "xl/workbook.xml"), "name=\"bảng_một\"");
    try has(try testEntry(a, out.items, "[Content_Types].xml"), "sheet1.xml");
}

test "a value longer than a cell is cut where a character ends" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const long = try a.alloc(u8, (max_cell + 2) * "ệ".len);
    for (0..max_cell + 2) |i| @memcpy(long[i * 3 ..][0..3], "ệ");
    var out: W = .empty;
    try xmlText(a, &out, long, max_cell);
    try std.testing.expectEqual(max_cell * "ệ".len, out.items.len);
    try std.testing.expect(std.unicode.utf8ValidateSlice(out.items));
    var rs: driver.ResultSet = .init(std.testing.allocator);
    defer rs.deinit();
    rs.columns = try rs.arena.allocator().dupe([]const u8, &.{"t"});
    rs.cells = try rs.arena.allocator().dupe(driver.Cell, &.{.{ .text = long }});
    rs.row_count = 1;
    try std.testing.expectEqual(@as(usize, 1), cutCells(.{ .rs = &rs }));
}

test "bytes that aren't UTF-8 don't break the file" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var out: W = .empty;
    try xmlText(arena.allocator(), &out, "a\xFFb\xE1", 100);
    try std.testing.expectEqualStrings("a\u{FFFD}b\u{FFFD}", out.items);
}
