//! How a value can be read other than as stored: per column in the grid
//! (Display As, which changes only what is drawn), and in View Row (a tree of a
//! JSON value, the hex of bytes, a PNG).
const std = @import("std");
const ui = @import("myzig").ui;
const calendar = @import("calendar.zig");

pub const Display = enum {
    stored,
    unix_seconds,
    unix_millis,
    uuid,
    text_from_hex,

    pub fn label(d: Display) []const u8 {
        return switch (d) {
            .stored => "Stored Value",
            .unix_seconds => "Unix Time (seconds)",
            .unix_millis => "Unix Time (milliseconds)",
            .uuid => "UUID",
            .text_from_hex => "Text from Hex",
        };
    }
};

pub const displays = std.enums.values(Display);

fn dateTime(a: std.mem.Allocator, ms: i64) ?[]const u8 {
    const secs = @divFloor(ms, 1000);
    const day = calendar.civil(@divFloor(secs, 86400));
    const rest = @mod(secs, 86400);
    return std.fmt.allocPrint(a, "{d:0>4}-{d:0>2}-{d:0>2} {d:0>2}:{d:0>2}:{d:0>2} UTC", .{ @abs(day.y), day.m, day.d, @abs(@divFloor(rest, 3600)), @abs(@divFloor(@mod(rest, 3600), 60)), @abs(@mod(rest, 60)) }) catch null;
}

/// The bytes a value spells in hex (with `0x` or without), or null.
pub fn hexBytes(a: std.mem.Allocator, text: []const u8) ?[]const u8 {
    var s = text;
    if (std.mem.startsWith(u8, s, "0x") or std.mem.startsWith(u8, s, "0X") or std.mem.startsWith(u8, s, "\\x")) s = s[2..];
    if (s.len == 0 or s.len % 2 != 0) return null;
    const out = a.alloc(u8, s.len / 2) catch return null;
    _ = std.fmt.hexToBytes(out, s) catch return null;
    return out;
}

/// `text` as `d` shows it; what can't be read that way stays as it is.
pub fn format(a: std.mem.Allocator, d: Display, text: []const u8) []const u8 {
    return switch (d) {
        .stored => text,
        .unix_seconds, .unix_millis => {
            const n = std.fmt.parseInt(i64, text, 10) catch return text;
            if (@abs(n) > 100_000_000_000_000_000) return text;
            return dateTime(a, if (d == .unix_seconds) n * 1000 else n) orelse text;
        },
        .uuid => {
            const b = hexBytes(a, text) orelse return text;
            if (b.len != 16) return text;
            return std.fmt.allocPrint(a, "{x}-{x}-{x}-{x}-{x}", .{ b[0..4], b[4..6], b[6..8], b[8..10], b[10..16] }) catch text;
        },
        .text_from_hex => {
            const b = hexBytes(a, text) orelse return text;
            return if (std.unicode.utf8ValidateSlice(b)) b else text;
        },
    };
}

const png_signature = "\x89PNG\r\n\x1a\n";

/// The bytes of a PNG a value holds, raw or in hex.
pub fn pngBytes(a: std.mem.Allocator, text: []const u8) ?[]const u8 {
    if (std.mem.startsWith(u8, text, png_signature)) return text;
    if (text.len < 16 or text.len > 8 << 20) return null;
    const b = hexBytes(a, text) orelse return null;
    return if (std.mem.startsWith(u8, b, png_signature)) b else null;
}

/// Offset, bytes and characters, 16 to a line; at most `limit` bytes.
pub fn hexDump(a: std.mem.Allocator, bytes: []const u8, limit: usize) []const u8 {
    var out: std.ArrayList(u8) = .empty;
    const shown = bytes[0..@min(bytes.len, limit)];
    var at: usize = 0;
    while (at < shown.len) : (at += 16) {
        const line = shown[at..@min(at + 16, shown.len)];
        out.print(a, "{x:0>8}  ", .{at}) catch break;
        for (0..16) |i| {
            if (i < line.len) out.print(a, "{x:0>2} ", .{line[i]}) catch break else out.appendSlice(a, "   ") catch break;
        }
        out.append(a, ' ') catch break;
        for (line) |b| out.append(a, if (b >= 0x20 and b < 0x7f) b else '.') catch break;
        out.append(a, '\n') catch break;
    }
    if (bytes.len > shown.len) out.print(a, "… {d} more bytes\n", .{bytes.len - shown.len}) catch {};
    return out.items;
}

/// A JSON value's outline, opened and closed by its path.
pub const JsonTree = struct {
    /// Paths closed, kept between frames; everything else shows open.
    closed: std.StringHashMapUnmanaged(void) = .empty,
    arena: ?std.heap.ArenaAllocator = null,
    shown: usize = 0,

    const max_nodes = 2000;

    pub fn deinit(t: *JsonTree, gpa: std.mem.Allocator) void {
        t.closed.deinit(gpa);
        if (t.arena) |*ar| ar.deinit();
    }

    /// Draws `text`; false when it isn't an object or an array.
    pub fn view(t: *JsonTree, c: *ui.Context, gpa: std.mem.Allocator, text: []const u8) bool {
        const s = std.mem.trim(u8, text, " \t\r\n");
        if (s.len < 2 or (s[0] != '{' and s[0] != '[')) return false;
        const a = c.alloc();
        const value = std.json.parseFromSliceLeaky(std.json.Value, a, s, .{ .parse_numbers = false }) catch return false;
        t.shown = 0;
        ui.column(c, .{ .width = .fill, .gap = 1 });
        defer ui.end(c);
        t.node(c, gpa, "$", "", value, 0);
        if (t.shown >= max_nodes) ui.text(c, c.print("Showing the first {d} items.", .{max_nodes}), .{ .size = 11, .color = c.theme.muted });
        return true;
    }

    fn node(t: *JsonTree, c: *ui.Context, gpa: std.mem.Allocator, path: []const u8, name: []const u8, v: std.json.Value, depth: u32) void {
        if (t.shown >= max_nodes) return;
        t.shown += 1;
        const th = c.theme;
        const a = c.alloc();
        ui.key(c, path);
        const branch = v == .object or v == .array;
        const pad: f32 = @floatFromInt(depth * 14);
        const row = ui.pressable(c, .{ .direction = .row, .width = .fill, .padding = .{ .left = pad }, .gap = 4, .align_items = .center, .radius = 3 }, th.surface_hover);
        const is_closed = t.closed.contains(path);
        if (branch) ui.icon(c, if (is_closed) "chevron.right" else "chevron.down", .{ .size = 9, .color = th.muted });
        if (name.len > 0) ui.text(c, c.print("{s}:", .{name}), .{ .size = 12, .mono = true, .color = th.accent });
        switch (v) {
            .object => |o| ui.text(c, c.print("{{{d}}}", .{o.count()}), .{ .size = 11, .color = th.muted }),
            .array => |l| ui.text(c, c.print("[{d}]", .{l.items.len}), .{ .size = 11, .color = th.muted }),
            .string => |s| ui.text(c, c.print("\"{s}\"", .{s}), .{ .size = 12, .mono = true, .wrap = true }),
            .number_string => |s| ui.text(c, s, .{ .size = 12, .mono = true, .color = th.success }),
            .integer => |n| ui.text(c, c.print("{d}", .{n}), .{ .size = 12, .mono = true, .color = th.success }),
            .float => |n| ui.text(c, c.print("{d}", .{n}), .{ .size = 12, .mono = true, .color = th.success }),
            .bool => |b| ui.text(c, if (b) "true" else "false", .{ .size = 12, .mono = true, .color = th.warning }),
            .null => ui.text(c, "null", .{ .size = 12, .mono = true, .italic = true, .color = th.muted }),
        }
        ui.end(c);
        if (branch and row.clicked) t.toggle(gpa, path, is_closed);
        if (!branch or is_closed) return;
        switch (v) {
            .object => |o| {
                var it = o.iterator();
                while (it.next()) |e| {
                    const child = std.fmt.allocPrint(a, "{s}.{s}", .{ path, e.key_ptr.* }) catch return;
                    t.node(c, gpa, child, e.key_ptr.*, e.value_ptr.*, depth + 1);
                }
            },
            .array => |l| for (l.items, 0..) |item, i| {
                const child = std.fmt.allocPrint(a, "{s}[{d}]", .{ path, i }) catch return;
                t.node(c, gpa, child, std.fmt.allocPrint(a, "{d}", .{i}) catch "", item, depth + 1);
            },
            else => {},
        }
    }

    fn toggle(t: *JsonTree, gpa: std.mem.Allocator, path: []const u8, was_closed: bool) void {
        if (was_closed) {
            _ = t.closed.remove(path);
            return;
        }
        if (t.arena == null) t.arena = .init(gpa);
        const copy = t.arena.?.allocator().dupe(u8, path) catch return;
        t.closed.put(gpa, copy, {}) catch {};
    }
};

test "values shown another way" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("2024-02-29 01:02:00 UTC", format(a, .unix_seconds, "1709168520"));
    try std.testing.expectEqualStrings("2024-02-29 01:02:00 UTC", format(a, .unix_millis, "1709168520000"));
    try std.testing.expectEqualStrings("not a time", format(a, .unix_seconds, "not a time"));
    try std.testing.expectEqualStrings("00112233-4455-6677-8899-aabbccddeeff", format(a, .uuid, "0x00112233445566778899AABBCCDDEEFF"));
    try std.testing.expectEqualStrings("0x0011", format(a, .uuid, "0x0011"));
    try std.testing.expectEqualStrings("Việt", format(a, .text_from_hex, "0x5669E1BB8774"));
    try std.testing.expectEqualStrings("0xFF", format(a, .text_from_hex, "0xFF"));
    try std.testing.expectEqualStrings("x", format(a, .stored, "x"));
}

test "bytes as a dump, and pictures known by their start" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("00000000  41 00                                            A.\n", hexDump(a, "A\x00", 100));
    try std.testing.expect(std.mem.endsWith(u8, hexDump(a, "abcdef", 3), "… 3 more bytes\n"));
    try std.testing.expect(pngBytes(a, "0x89504E470D0A1A0A0000") != null);
    try std.testing.expect(pngBytes(a, "plain text, long enough") == null);
    try std.testing.expect(pngBytes(a, "0xFFD8FFE000104A464946") == null);
}
