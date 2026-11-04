//! Writing a result as an Apache Parquet file: one row group, uncompressed PLAIN
//! pages, a column of whole numbers as INT64 and any other as UTF-8 text (so
//! decimals keep every digit). Thrift's compact protocol is written by hand.
const std = @import("std");
const driver = @import("driver.zig");
const Selection = @import("formats.zig").Selection;

const magic = "PAR1";
/// Rows in a page: readers go through big columns a page at a time.
const page_rows = 10_000;

const Thrift = struct {
    a: std.mem.Allocator,
    out: *std.ArrayList(u8),
    last: i16 = 0,

    const t_i32 = 5;
    const t_i64 = 6;
    const t_binary = 8;
    const t_list = 9;
    const t_struct = 12;

    fn varint(w: Thrift, value: u64) !void {
        var v = value;
        while (v >= 0x80) : (v >>= 7) try w.out.append(w.a, @intCast((v & 0x7f) | 0x80));
        try w.out.append(w.a, @intCast(v));
    }

    fn field(w: *Thrift, id: i16, kind: u8) !void {
        const delta = id - w.last;
        std.debug.assert(delta > 0 and delta <= 15);
        try w.out.append(w.a, @as(u8, @intCast(delta)) << 4 | kind);
        w.last = id;
    }

    fn zigzag(v: i64) u64 {
        return @bitCast((v << 1) ^ (v >> 63));
    }

    fn int32(w: *Thrift, id: i16, v: i64) !void {
        try w.field(id, t_i32);
        try w.varint(zigzag(v));
    }

    fn int64(w: *Thrift, id: i16, v: i64) !void {
        try w.field(id, t_i64);
        try w.varint(zigzag(v));
    }

    fn string(w: *Thrift, id: i16, s: []const u8) !void {
        try w.field(id, t_binary);
        try w.rawString(s);
    }

    fn rawString(w: Thrift, s: []const u8) !void {
        try w.varint(s.len);
        try w.out.appendSlice(w.a, s);
    }

    fn list(w: *Thrift, id: i16, kind: u8, n: usize) !void {
        try w.field(id, t_list);
        try w.listHead(kind, n);
    }

    fn listHead(w: Thrift, kind: u8, n: usize) !void {
        if (n < 15) {
            try w.out.append(w.a, @as(u8, @intCast(n)) << 4 | kind);
        } else {
            try w.out.append(w.a, 0xF0 | kind);
            try w.varint(n);
        }
    }

    /// A struct inside this one: returns its writer, and `stop` ends it.
    fn nested(w: Thrift) Thrift {
        return .{ .a = w.a, .out = w.out };
    }

    fn stop(w: Thrift) !void {
        try w.out.append(w.a, 0);
    }
};

const type_int64 = 2;
const type_bytes = 6;
const enc_plain = 0;
const enc_rle = 3;
const optional = 1;
const converted_utf8 = 0;

/// Whether a text is what INT64 reads back exactly the same.
fn plainInt(s: []const u8) ?i64 {
    if (s.len == 0 or s.len > 19) return null;
    const digits = if (s[0] == '-') s[1..] else s;
    if (digits.len == 0) return null;
    if (digits.len > 1 and digits[0] == '0') return null;
    for (digits) |ch| if (!std.ascii.isDigit(ch)) return null;
    return std.fmt.parseInt(i64, s, 10) catch null;
}

fn isIntColumn(sel: Selection, col: usize) bool {
    var any = false;
    for (0..sel.rowCount()) |i| {
        const cell = sel.rs.cell(sel.row(i), col);
        if (cell.is_null) continue;
        if (plainInt(cell.text) == null) return false;
        any = true;
    }
    return any;
}

/// Definition levels as RLE runs, with their length first.
fn levels(a: std.mem.Allocator, out: *std.ArrayList(u8), sel: Selection, col: usize, from: usize, to: usize) !void {
    const at = out.items.len;
    try out.appendNTimes(a, 0, 4);
    const w: Thrift = .{ .a = a, .out = out };
    var i = from;
    while (i < to) {
        const present = !sel.rs.cell(sel.row(i), col).is_null;
        var run: usize = 1;
        while (i + run < to and !sel.rs.cell(sel.row(i + run), col).is_null == present) run += 1;
        try w.varint(run << 1);
        try out.append(a, @intFromBool(present));
        i += run;
    }
    std.mem.writeInt(u32, out.items[at..][0..4], @intCast(out.items.len - at - 4), .little);
}

const Chunk = struct { offset: u64, size: u64, name: []const u8, is_int: bool };

fn writeColumn(a: std.mem.Allocator, out: *std.ArrayList(u8), sel: Selection, col: usize, is_int: bool) !void {
    const total = sel.rowCount();
    var from: usize = 0;
    while (from < total or (total == 0 and from == 0)) {
        const to = @min(from + page_rows, total);
        var page: std.ArrayList(u8) = .empty;
        try levels(a, &page, sel, col, from, to);
        for (from..to) |i| {
            const cell = sel.rs.cell(sel.row(i), col);
            if (cell.is_null) continue;
            if (is_int) {
                var buf: [8]u8 = undefined;
                std.mem.writeInt(i64, &buf, plainInt(cell.text).?, .little);
                try page.appendSlice(a, &buf);
            } else {
                var buf: [4]u8 = undefined;
                std.mem.writeInt(u32, &buf, @intCast(cell.text.len), .little);
                try page.appendSlice(a, &buf);
                try page.appendSlice(a, cell.text);
            }
        }
        var h: Thrift = .{ .a = a, .out = out };
        try h.int32(1, 0); // DATA_PAGE
        try h.int32(2, @intCast(page.items.len));
        try h.int32(3, @intCast(page.items.len));
        try h.field(5, Thrift.t_struct);
        var d = h.nested();
        try d.int32(1, @intCast(to - from));
        try d.int32(2, enc_plain);
        try d.int32(3, enc_rle);
        try d.int32(4, enc_rle);
        try d.stop();
        try h.stop();
        try out.appendSlice(a, page.items);
        if (total == 0) break;
        from = to;
    }
}

/// Writes the rows of `sel` to `out`.
pub fn write(a: std.mem.Allocator, out: *std.ArrayList(u8), sel: Selection) !void {
    try out.appendSlice(a, magic);
    var chunks: std.ArrayList(Chunk) = .empty;
    for (sel.rs.columns, 0..) |name, col| {
        if (!sel.includes(col)) continue;
        const offset = out.items.len;
        const is_int = isIntColumn(sel, col);
        try writeColumn(a, out, sel, col, is_int);
        try chunks.append(a, .{ .offset = offset, .size = out.items.len - offset, .name = name, .is_int = is_int });
    }
    const rows: i64 = @intCast(sel.rowCount());
    const footer_at = out.items.len;
    var m: Thrift = .{ .a = a, .out = out };
    try m.int32(1, 1); // version
    try m.list(2, Thrift.t_struct, chunks.items.len + 1);
    {
        var root = m.nested();
        try root.string(4, "schema");
        try root.int32(5, @intCast(chunks.items.len));
        try root.stop();
    }
    for (chunks.items) |ch| {
        var e = m.nested();
        try e.int32(1, if (ch.is_int) type_int64 else type_bytes);
        try e.int32(3, optional);
        try e.string(4, ch.name);
        if (!ch.is_int) try e.int32(6, converted_utf8);
        try e.stop();
    }
    try m.int64(3, rows);
    try m.list(4, Thrift.t_struct, 1);
    {
        var group = m.nested();
        try group.list(1, Thrift.t_struct, chunks.items.len);
        var bytes: i64 = 0;
        for (chunks.items) |ch| {
            bytes += @intCast(ch.size);
            var chunk = group.nested();
            try chunk.int64(2, @intCast(ch.offset));
            try chunk.field(3, Thrift.t_struct);
            var meta = chunk.nested();
            try meta.int32(1, if (ch.is_int) type_int64 else type_bytes);
            try meta.list(2, Thrift.t_i32, 2);
            try meta.varint(Thrift.zigzag(enc_plain));
            try meta.varint(Thrift.zigzag(enc_rle));
            try meta.list(3, Thrift.t_binary, 1);
            try meta.rawString(ch.name);
            try meta.int32(4, 0); // UNCOMPRESSED
            try meta.int64(5, rows);
            try meta.int64(6, @intCast(ch.size));
            try meta.int64(7, @intCast(ch.size));
            try meta.int64(9, @intCast(ch.offset));
            try meta.stop();
            try chunk.stop();
        }
        try group.int64(2, bytes);
        try group.int64(3, rows);
        try group.stop();
    }
    try m.string(6, "mydatabase");
    try m.stop();
    var len: [4]u8 = undefined;
    std.mem.writeInt(u32, &len, @intCast(out.items.len - footer_at), .little);
    try out.appendSlice(a, &len);
    try out.appendSlice(a, magic);
}

/// Reads the compact protocol back, for the tests: the fields of a struct.
const TestReader = struct {
    b: []const u8,
    i: usize = 0,

    fn varint(r: *TestReader) u64 {
        var v: u64 = 0;
        var shift: u6 = 0;
        while (true) {
            const byte = r.b[r.i];
            r.i += 1;
            v |= @as(u64, byte & 0x7f) << shift;
            if (byte & 0x80 == 0) return v;
            shift += 7;
        }
    }

    fn zig(r: *TestReader) i64 {
        const v = r.varint();
        return @as(i64, @intCast(v >> 1)) ^ -@as(i64, @intCast(v & 1));
    }

    /// Skips a value of `kind`, keeping the i32s and i64s of a struct it walks.
    fn skip(r: *TestReader, kind: u8) void {
        switch (kind) {
            5, 6 => _ = r.zig(),
            8 => {
                const n = r.varint();
                r.i += @intCast(n);
            },
            9 => {
                const head = r.b[r.i];
                r.i += 1;
                const n = if (head >> 4 == 15) r.varint() else head >> 4;
                for (0..n) |_| r.skip(head & 0x0f);
            },
            12 => while (true) {
                const head = r.b[r.i];
                r.i += 1;
                if (head == 0) return;
                std.debug.assert(head >> 4 != 0);
                r.skip(head & 0x0f);
            },
            else => unreachable,
        }
    }
};

fn testSet(a: std.mem.Allocator, rows: usize) !driver.ResultSet {
    const cols = try a.dupe([]const u8, &.{ "id", "name" });
    const cells = try a.alloc(driver.Cell, rows * 2);
    for (0..rows) |i| {
        cells[i * 2] = .{ .text = try std.fmt.allocPrint(a, "{d}", .{i + 1}) };
        cells[i * 2 + 1] = if (i % 3 == 2) .{ .text = "", .is_null = true } else .{ .text = "tên" };
    }
    return .{ .columns = cols, .cells = cells, .row_count = rows, .arena = undefined };
}

test "a file is framed, and its footer and pages parse" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const rs = try testSet(a, 25_000);
    var out: std.ArrayList(u8) = .empty;
    try write(a, &out, .{ .rs = &rs });
    const f = out.items;
    try std.testing.expectEqualStrings(magic, f[0..4]);
    try std.testing.expectEqualStrings(magic, f[f.len - 4..]);
    const len = std.mem.readInt(u32, f[f.len - 8..][0..4], .little);
    const footer = f[f.len - 8 - len .. f.len - 8];
    var r: TestReader = .{ .b = footer };
    r.skip(12);
    try std.testing.expectEqual(footer.len, r.i);
    try std.testing.expect(std.mem.indexOf(u8, footer, "name") != null);

    // Walks the pages of the first column: three of them, 25,000 values.
    var page: TestReader = .{ .b = f, .i = 4 };
    var seen: i64 = 0;
    var pages: usize = 0;
    while (seen < 25_000) : (pages += 1) {
        try std.testing.expectEqual(@as(u8, 0x15), f[page.i]);
        page.i += 1;
        try std.testing.expectEqual(@as(i64, 0), page.zig());
        page.i += 1;
        const size = page.zig();
        page.i += 1;
        _ = page.zig();
        try std.testing.expectEqual(@as(u8, 0x2C), f[page.i]);
        page.i += 1;
        page.i += 1;
        seen += page.zig();
        page.skip(12);
        page.i -= 0;
        page.i += 1;
        page.i += @intCast(size);
    }
    try std.testing.expectEqual(@as(usize, 3), pages);
}

test "only exact numbers become INT64" {
    try std.testing.expectEqual(@as(?i64, 12), plainInt("12"));
    try std.testing.expectEqual(@as(?i64, -5), plainInt("-5"));
    try std.testing.expect(plainInt("007") == null);
    try std.testing.expect(plainInt("1.5") == null);
    try std.testing.expect(plainInt("99999999999999999999") == null);
}
