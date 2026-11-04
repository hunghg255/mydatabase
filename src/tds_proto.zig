//! SQL Server's TDS 7.4: packets, PRELOGIN, LOGIN7, the SQL batch, and a
//! column's type and value read from the token stream as text.
const std = @import("std");
const calendar = @import("calendar.zig");

pub const Packet = enum(u8) {
    sql_batch = 0x01,
    reply = 0x04,
    attention = 0x06,
    login7 = 0x10,
    prelogin = 0x12,
    _,
};

pub const header_len = 8;
/// What a packet carries at most, the header included.
pub const packet_size = 4096;

/// The header of a packet; `last` marks a message's end.
pub fn header(t: Packet, len: usize, id: u8, last: bool) [header_len]u8 {
    var h: [header_len]u8 = .{ @intFromEnum(t), @intFromBool(last), 0, 0, 0, 0, id, 0 };
    std.mem.writeInt(u16, h[2..4], @intCast(len + header_len), .big);
    return h;
}

/// Encryption a PRELOGIN offers or answers.
pub const Encrypt = enum(u8) { off = 0, on = 1, not_supported = 2, required = 3, _ };

/// A PRELOGIN offering `encrypt`.
pub fn prelogin(a: std.mem.Allocator, encrypt: Encrypt) ![]u8 {
    // VERSION (6 bytes), ENCRYPTION (1), MARS (1), then the end.
    const opts = [_]struct { tok: u8, len: u16 }{ .{ .tok = 0, .len = 6 }, .{ .tok = 1, .len = 1 }, .{ .tok = 4, .len = 1 } };
    var out: std.ArrayList(u8) = .empty;
    var off: u16 = opts.len * 5 + 1;
    for (opts) |o| {
        try out.append(a, o.tok);
        try out.appendSlice(a, &std.mem.toBytes(std.mem.nativeToBig(u16, off)));
        try out.appendSlice(a, &std.mem.toBytes(std.mem.nativeToBig(u16, o.len)));
        off += o.len;
    }
    try out.append(a, 0xFF);
    try out.appendSlice(a, &.{ 0x10, 0, 0, 0, 0, 0 });
    try out.append(a, @intFromEnum(encrypt));
    try out.append(a, 0);
    return out.items;
}

/// The encryption a PRELOGIN reply chose.
pub fn preloginEncrypt(body: []const u8) ?Encrypt {
    var i: usize = 0;
    while (i + 5 <= body.len and body[i] != 0xFF) : (i += 5) {
        if (body[i] != 1) continue;
        const off = std.mem.readInt(u16, body[i + 1 ..][0..2], .big);
        if (off < body.len) return @enumFromInt(body[off]);
    }
    return null;
}

pub const Login = struct {
    host: []const u8 = "mydatabase",
    user: []const u8,
    password: []const u8,
    app: []const u8 = "mydatabase",
    server: []const u8,
    database: []const u8 = "",
};

/// A LOGIN7 for SQL Server authentication.
pub fn login7(a: std.mem.Allocator, l: Login) ![]u8 {
    const fixed = 94;
    var data: std.ArrayList(u8) = .empty;
    var out: std.ArrayList(u8) = .empty;
    try out.appendNTimes(a, 0, fixed);
    const h = out.items;
    std.mem.writeInt(u32, h[4..8], 0x74000004, .little);
    std.mem.writeInt(u32, h[8..12], packet_size, .little);
    h[24] = 0xE0; // USE_DB, INIT_DB_FATAL, SET_LANG
    h[25] = 0x03; // INIT_LANG_FATAL, ODBC (QUOTED_IDENTIFIER and the like on)
    std.mem.writeInt(u32, h[32..36], 0x0409, .little);
    const fields = [_][]const u8{ l.host, l.user, l.password, l.app, l.server, "", "mydatabase", "", l.database };
    for (fields, 0..) |f, i| {
        const at = 36 + i * 4;
        std.mem.writeInt(u16, h[at..][0..2], @intCast(fixed + data.items.len), .little);
        const start = data.items.len;
        try appendUtf16(a, &data, f);
        if (i == 2) for (data.items[start..]) |*b| {
            b.* = ((b.* << 4) | (b.* >> 4)) ^ 0xA5;
        };
        std.mem.writeInt(u16, h[at + 2 ..][0..2], @intCast((data.items.len - start) / 2), .little);
    }
    // ClientID (6), SSPI, AtchDBFile, ChangePassword (empty), cbSSPILong.
    for ([_]usize{ 78, 82, 86 }) |at| std.mem.writeInt(u16, h[at..][0..2], @intCast(fixed + data.items.len), .little);
    try out.appendSlice(a, data.items);
    std.mem.writeInt(u32, out.items[0..4], @intCast(out.items.len), .little);
    return out.items;
}

/// A SQL batch: the transaction header TDS 7.2 asks for, then the text.
pub fn sqlBatch(a: std.mem.Allocator, sql: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, &.{ 22, 0, 0, 0, 18, 0, 0, 0, 2, 0 });
    try out.appendNTimes(a, 0, 8);
    try out.appendSlice(a, &.{ 1, 0, 0, 0 });
    try appendUtf16(a, &out, sql);
    return out.items;
}

pub fn appendUtf16(a: std.mem.Allocator, out: *std.ArrayList(u8), s: []const u8) !void {
    var it = (std.unicode.Utf8View.init(s) catch std.unicode.Utf8View.initUnchecked(s)).iterator();
    while (it.nextCodepoint()) |cp| {
        var units: [2]u16 = undefined;
        const n: usize = if (cp >= 0x10000) blk: {
            const v = cp - 0x10000;
            units = .{ @intCast(0xD800 + (v >> 10)), @intCast(0xDC00 + (v & 0x3FF)) };
            break :blk 2;
        } else blk: {
            units[0] = @intCast(cp);
            break :blk 1;
        };
        for (units[0..n]) |u| try out.appendSlice(a, &std.mem.toBytes(std.mem.nativeToLittle(u16, u)));
    }
}

/// UTF-16LE bytes as UTF-8.
pub fn utf8(a: std.mem.Allocator, bytes: []const u8) ![]const u8 {
    const units = try a.alloc(u16, bytes.len / 2);
    for (units, 0..) |*u, i| u.* = std.mem.readInt(u16, bytes[i * 2 ..][0..2], .little);
    return std.unicode.utf16LeToUtf8Alloc(a, units) catch try a.dupe(u8, "?");
}

/// Single-byte text (a varchar's code page) as UTF-8, read as Latin-1.
fn latin1(a: std.mem.Allocator, bytes: []const u8) ![]const u8 {
    if (std.unicode.utf8ValidateSlice(bytes)) return bytes;
    var out: std.ArrayList(u8) = .empty;
    for (bytes) |b| {
        var buf: [2]u8 = undefined;
        const n = std.unicode.utf8Encode(b, &buf) catch 1;
        try out.appendSlice(a, buf[0..n]);
    }
    return out.items;
}

/// Reads a token stream; a short one is `error.Malformed`.
pub const Reader = struct {
    buf: []const u8,
    pos: usize = 0,

    pub fn done(r: *const Reader) bool {
        return r.pos >= r.buf.len;
    }
    pub fn take(r: *Reader, n: usize) ![]const u8 {
        if (r.buf.len - r.pos < n) return error.Malformed;
        defer r.pos += n;
        return r.buf[r.pos..][0..n];
    }
    pub fn int(r: *Reader, comptime T: type) !T {
        return std.mem.readInt(T, (try r.take(@sizeOf(T)))[0..@sizeOf(T)], .little);
    }
    /// B_VARCHAR: a byte of characters, UTF-16.
    pub fn bString(r: *Reader, a: std.mem.Allocator) ![]const u8 {
        return utf8(a, try r.take(@as(usize, try r.int(u8)) * 2));
    }
    /// US_VARCHAR: two bytes of characters, UTF-16.
    pub fn usString(r: *Reader, a: std.mem.Allocator) ![]const u8 {
        return utf8(a, try r.take(@as(usize, try r.int(u16)) * 2));
    }
};

/// A column's TYPE_INFO.
pub const Type = struct {
    id: u8,
    max: u32 = 0,
    precision: u8 = 0,
    scale: u8 = 0,

    pub fn numeric(t: Type) bool {
        return switch (t.id) {
            0x30, 0x34, 0x38, 0x7F, 0x26, 0x3B, 0x3E, 0x6D, 0x3C, 0x7A, 0x6E, 0x6A, 0x6C => true,
            else => false,
        };
    }

    fn plp(t: Type) bool {
        return switch (t.id) {
            0xA7, 0xAF, 0xE7, 0xEF, 0xA5, 0xAD => t.max == 0xFFFF,
            0xF1, 0xF0 => true,
            else => false,
        };
    }

    fn wide(t: Type) bool {
        return t.id == 0xE7 or t.id == 0xEF or t.id == 0x63 or t.id == 0xF1;
    }

    pub fn read(r: *Reader, a: std.mem.Allocator) !Type {
        const id = try r.int(u8);
        var t: Type = .{ .id = id };
        switch (id) {
            0x1F, 0x30, 0x32, 0x34, 0x38, 0x7F, 0x3A, 0x3B, 0x3C, 0x3D, 0x3E, 0x7A, 0x28 => {},
            0x26, 0x68, 0x6D, 0x6E, 0x6F, 0x24 => t.max = try r.int(u8),
            0x6A, 0x6C => {
                t.max = try r.int(u8);
                t.precision = try r.int(u8);
                t.scale = try r.int(u8);
            },
            0x29, 0x2A, 0x2B => t.scale = try r.int(u8),
            0xA7, 0xAF, 0xE7, 0xEF => {
                t.max = try r.int(u16);
                _ = try r.take(5);
            },
            0xA5, 0xAD => t.max = try r.int(u16),
            0x23, 0x63, 0x22 => {
                t.max = try r.int(u32);
                if (id != 0x22) _ = try r.take(5);
                const parts = try r.int(u8);
                for (0..parts) |_| _ = try r.usString(a);
            },
            0xF1 => if (try r.int(u8) == 1) {
                _ = try r.bString(a);
                _ = try r.bString(a);
                _ = try r.usString(a);
            },
            0x62 => t.max = try r.int(u32),
            0xF0 => {
                t.max = try r.int(u16);
                _ = try r.bString(a);
                _ = try r.bString(a);
                _ = try r.bString(a);
                _ = try r.usString(a);
            },
            else => return error.UnknownType,
        }
        return t;
    }

    /// The bytes of a value (null for NULL), from the row's stream.
    pub fn value(t: Type, r: *Reader, a: std.mem.Allocator) !?[]const u8 {
        if (t.plp()) {
            const total = try r.int(u64);
            if (total == std.math.maxInt(u64)) return null;
            var out: std.ArrayList(u8) = .empty;
            while (true) {
                const n = try r.int(u32);
                if (n == 0) break;
                try out.appendSlice(a, try r.take(n));
            }
            return out.items;
        }
        switch (t.id) {
            0x1F => return null,
            0x30, 0x32 => return try r.take(1),
            0x34 => return try r.take(2),
            0x38, 0x3A, 0x3B, 0x7A => return try r.take(4),
            0x7F, 0x3C, 0x3D, 0x3E => return try r.take(8),
            0xA7, 0xAF, 0xE7, 0xEF, 0xA5, 0xAD => {
                const n = try r.int(u16);
                return if (n == 0xFFFF) null else try r.take(n);
            },
            0x23, 0x63, 0x22 => {
                const ptr = try r.int(u8);
                if (ptr == 0) return null;
                _ = try r.take(ptr + 8);
                return try r.take(try r.int(u32));
            },
            0x62 => {
                const n = try r.int(u32);
                return if (n == 0) null else try r.take(n);
            },
            else => {
                const n = try r.int(u8);
                return if (n == 0) null else try r.take(n);
            },
        }
    }

    /// A value as text.
    pub fn text(t: Type, a: std.mem.Allocator, v: []const u8) ![]const u8 {
        if (t.wide()) return utf8(a, v);
        switch (t.id) {
            0xA7, 0xAF, 0x23 => return latin1(a, v),
            0x32, 0x68 => return if (v[0] != 0) "1" else "0",
            0x30, 0x34, 0x38, 0x7F, 0x26 => return switch (v.len) {
                1 => std.fmt.allocPrint(a, "{d}", .{v[0]}),
                2 => std.fmt.allocPrint(a, "{d}", .{std.mem.readInt(i16, v[0..2], .little)}),
                4 => std.fmt.allocPrint(a, "{d}", .{std.mem.readInt(i32, v[0..4], .little)}),
                8 => std.fmt.allocPrint(a, "{d}", .{std.mem.readInt(i64, v[0..8], .little)}),
                else => hex(a, v),
            },
            0x3B, 0x3E, 0x6D => return switch (v.len) {
                4 => std.fmt.allocPrint(a, "{d}", .{@as(f32, @bitCast(std.mem.readInt(u32, v[0..4], .little)))}),
                8 => std.fmt.allocPrint(a, "{d}", .{@as(f64, @bitCast(std.mem.readInt(u64, v[0..8], .little)))}),
                else => hex(a, v),
            },
            0x3C, 0x7A, 0x6E => {
                const n: i64 = if (v.len == 8)
                    (@as(i64, std.mem.readInt(i32, v[0..4], .little)) << 32) | std.mem.readInt(u32, v[4..8], .little)
                else
                    std.mem.readInt(i32, v[0..4], .little);
                return decimal(a, n < 0, @abs(n), 4);
            },
            0x6A, 0x6C => {
                var n: u128 = 0;
                var i = v.len;
                while (i > 1) : (i -= 1) n = (n << 8) | v[i - 1];
                return decimal(a, v[0] == 0, n, t.scale);
            },
            0x24 => if (v.len == 16) {
                return std.fmt.allocPrint(a, "{X:0>8}-{X:0>4}-{X:0>4}-{X}-{X}", .{
                    std.mem.readInt(u32, v[0..4], .little), std.mem.readInt(u16, v[4..6], .little), std.mem.readInt(u16, v[6..8], .little), v[8..10], v[10..16],
                });
            },
            0x28 => return date(a, v),
            0x29 => return time(a, v, t.scale),
            0x2A => if (v.len >= 3) {
                const d = v[v.len - 3 ..];
                return std.fmt.allocPrint(a, "{s} {s}", .{ try date(a, d), try time(a, v[0 .. v.len - 3], t.scale) });
            },
            0x2B => if (v.len >= 5) {
                const off = std.mem.readInt(i16, v[v.len - 2 ..][0..2], .little);
                const d = v[v.len - 5 .. v.len - 2];
                const m: u16 = @abs(off);
                return std.fmt.allocPrint(a, "{s} {s} (UTC) {c}{d:0>2}:{d:0>2}", .{ try date(a, d), try time(a, v[0 .. v.len - 5], t.scale), @as(u8, if (off < 0) '-' else '+'), m / 60, m % 60 });
            },
            0x3D, 0x3A, 0x6F => {
                // DATETIME: days since 1900 and 1/300 s; SMALLDATETIME:
                // days and minutes.
                const days: i64, const ms: u64 = if (v.len == 8)
                    .{ std.mem.readInt(i32, v[0..4], .little), @as(u64, std.mem.readInt(u32, v[4..8], .little)) * 10 / 3 }
                else
                    .{ std.mem.readInt(u16, v[0..2], .little), @as(u64, std.mem.readInt(u16, v[2..4], .little)) * 60_000 };
                const d = calendar.civil(days - 25567);
                return std.fmt.allocPrint(a, "{d:0>4}-{d:0>2}-{d:0>2} {d:0>2}:{d:0>2}:{d:0>2}.{d:0>3}", .{ @abs(d.y), d.m, d.d, ms / 3_600_000, ms / 60_000 % 60, ms / 1000 % 60, ms % 1000 });
            },
            else => {},
        }
        return hex(a, v);
    }
};

fn hex(a: std.mem.Allocator, v: []const u8) ![]const u8 {
    return std.fmt.allocPrint(a, "0x{X}", .{v});
}

fn decimal(a: std.mem.Allocator, neg: bool, n: u128, scale: u8) ![]const u8 {
    const digits = try std.fmt.allocPrint(a, "{d}", .{n});
    const s: usize = scale;
    var out: std.ArrayList(u8) = .empty;
    if (neg and n != 0) try out.append(a, '-');
    if (s == 0) {
        try out.appendSlice(a, digits);
    } else if (digits.len <= s) {
        try out.appendSlice(a, "0.");
        try out.appendNTimes(a, '0', s - digits.len);
        try out.appendSlice(a, digits);
    } else {
        try out.appendSlice(a, digits[0 .. digits.len - s]);
        try out.append(a, '.');
        try out.appendSlice(a, digits[digits.len - s ..]);
    }
    return out.items;
}

/// DATE: three bytes of days since 0001-01-01.
fn date(a: std.mem.Allocator, v: []const u8) ![]const u8 {
    if (v.len < 3) return hex(a, v);
    const days: i64 = @as(i64, v[0]) | @as(i64, v[1]) << 8 | @as(i64, v[2]) << 16;
    const d = calendar.civil(days - 719162);
    return std.fmt.allocPrint(a, "{d:0>4}-{d:0>2}-{d:0>2}", .{ @abs(d.y), d.m, d.d });
}

/// TIME(scale): units of 10^-scale seconds since midnight.
fn time(a: std.mem.Allocator, v: []const u8, scale: u8) ![]const u8 {
    var n: u64 = 0;
    var i = v.len;
    while (i > 0) : (i -= 1) n = (n << 8) | v[i - 1];
    const per = std.math.pow(u64, 10, scale);
    const s = n / per;
    const base = try std.fmt.allocPrint(a, "{d:0>2}:{d:0>2}:{d:0>2}", .{ s / 3600, s / 60 % 60, s % 60 });
    if (scale == 0) return base;
    const frac = try std.fmt.allocPrint(a, "{d}", .{n % per + per});
    return std.fmt.allocPrint(a, "{s}.{s}", .{ base, frac[1..] });
}

test "values as text" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("-12.50", try (Type{ .id = 0x6C, .scale = 2 }).text(a, &.{ 0, 0xE2, 0x04, 0, 0 }));
    try std.testing.expectEqualStrings("2024-02-29", try (Type{ .id = 0x28 }).text(a, &.{ 0x80, 0x46, 0x0B }));
    try std.testing.expectEqualStrings("12:30:05.25", try (Type{ .id = 0x29, .scale = 2 }).text(a, (&std.mem.toBytes(@as(u32, 4500525)))[0..3]));
    try std.testing.expectEqualStrings("1.2345", try (Type{ .id = 0x6E }).text(a, &.{ 0, 0, 0, 0, 0x39, 0x30, 0, 0 }));
    try std.testing.expectEqualStrings("héllo", try (Type{ .id = 0xE7 }).text(a, &.{ 'h', 0, 0xE9, 0, 'l', 0, 'l', 0, 'o', 0 }));
    try std.testing.expectEqualStrings("1900-01-02 00:00:01.000", try (Type{ .id = 0x3D }).text(a, &.{ 1, 0, 0, 0, 44, 1, 0, 0 }));
}
