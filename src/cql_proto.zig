//! Cassandra's native protocol, version 4: the frame header, the body's
//! primitive types, and result values written as text the way cqlsh writes
//! them.
const std = @import("std");
const civil = @import("calendar.zig").civil;

pub const version: u8 = 0x04;

pub const Opcode = enum(u8) {
    @"error" = 0x00,
    startup = 0x01,
    ready = 0x02,
    authenticate = 0x03,
    options = 0x05,
    supported = 0x06,
    query = 0x07,
    result = 0x08,
    auth_response = 0x0F,
    auth_success = 0x10,
    _,
};

pub const header_len = 9;

/// A frame header (big-endian).
pub fn header(op: Opcode, stream: i16, body_len: usize) [header_len]u8 {
    var h: [header_len]u8 = undefined;
    h[0] = version;
    h[1] = 0;
    std.mem.writeInt(i16, h[2..4], stream, .big);
    h[4] = @intFromEnum(op);
    std.mem.writeInt(i32, h[5..9], @intCast(body_len), .big);
    return h;
}

/// Writes a body's primitives.
pub const Body = struct {
    out: std.ArrayList(u8) = .empty,

    pub fn short(b: *Body, a: std.mem.Allocator, v: u16) !void {
        var x: [2]u8 = undefined;
        std.mem.writeInt(u16, &x, v, .big);
        try b.out.appendSlice(a, &x);
    }
    pub fn int(b: *Body, a: std.mem.Allocator, v: i32) !void {
        var x: [4]u8 = undefined;
        std.mem.writeInt(i32, &x, v, .big);
        try b.out.appendSlice(a, &x);
    }
    pub fn string(b: *Body, a: std.mem.Allocator, s: []const u8) !void {
        try b.short(a, @intCast(s.len));
        try b.out.appendSlice(a, s);
    }
    pub fn longString(b: *Body, a: std.mem.Allocator, s: []const u8) !void {
        try b.int(a, @intCast(s.len));
        try b.out.appendSlice(a, s);
    }
    /// [bytes]: an int length (-1 for null) and the bytes.
    pub fn bytes(b: *Body, a: std.mem.Allocator, s: ?[]const u8) !void {
        if (s) |v| try b.longString(a, v) else try b.int(a, -1);
    }
    pub fn byte(b: *Body, a: std.mem.Allocator, v: u8) !void {
        try b.out.append(a, v);
    }
};

/// Reads a body's primitives; a short body is `error.Malformed`.
pub const Reader = struct {
    buf: []const u8,
    pos: usize = 0,

    pub fn take(r: *Reader, n: usize) ![]const u8 {
        if (r.buf.len - r.pos < n) return error.Malformed;
        defer r.pos += n;
        return r.buf[r.pos..][0..n];
    }
    pub fn short(r: *Reader) !u16 {
        return std.mem.readInt(u16, (try r.take(2))[0..2], .big);
    }
    pub fn int(r: *Reader) !i32 {
        return std.mem.readInt(i32, (try r.take(4))[0..4], .big);
    }
    pub fn string(r: *Reader) ![]const u8 {
        return r.take(try r.short());
    }
    pub fn bytes(r: *Reader) !?[]const u8 {
        const n = try r.int();
        if (n < 0) return null;
        return try r.take(@intCast(n));
    }
};

/// A column's type ([option]), its parameters in `sub`.
pub const Type = struct {
    id: u16,
    sub: []const Type = &.{},
    /// A user type's field names.
    names: []const []const u8 = &.{},
    /// A custom type's class, a user type's name.
    name: []const u8 = "",

    pub const ascii = 0x01;
    pub const bigint = 0x02;
    pub const blob = 0x03;
    pub const boolean = 0x04;
    pub const counter = 0x05;
    pub const decimal = 0x06;
    pub const double = 0x07;
    pub const float = 0x08;
    pub const int = 0x09;
    pub const timestamp = 0x0B;
    pub const uuid = 0x0C;
    pub const varchar = 0x0D;
    pub const varint = 0x0E;
    pub const timeuuid = 0x0F;
    pub const inet = 0x10;
    pub const date = 0x11;
    pub const time = 0x12;
    pub const smallint = 0x13;
    pub const tinyint = 0x14;
    pub const list = 0x20;
    pub const map = 0x21;
    pub const set = 0x22;
    pub const udt = 0x30;
    pub const tuple = 0x31;

    pub fn read(a: std.mem.Allocator, r: *Reader, depth: usize) !Type {
        if (depth > 16) return error.Malformed;
        const id = try r.short();
        switch (id) {
            0 => return .{ .id = 0, .name = try r.string() },
            list, set => {
                const sub = try a.alloc(Type, 1);
                sub[0] = try read(a, r, depth + 1);
                return .{ .id = id, .sub = sub };
            },
            map => {
                const sub = try a.alloc(Type, 2);
                for (sub) |*s| s.* = try read(a, r, depth + 1);
                return .{ .id = id, .sub = sub };
            },
            udt => {
                _ = try r.string();
                const name = try r.string();
                const n = try r.short();
                const sub = try a.alloc(Type, n);
                const names = try a.alloc([]const u8, n);
                for (sub, names) |*s, *nm| {
                    nm.* = try r.string();
                    s.* = try read(a, r, depth + 1);
                }
                return .{ .id = id, .sub = sub, .names = names, .name = name };
            },
            tuple => {
                const n = try r.short();
                const sub = try a.alloc(Type, n);
                for (sub) |*s| s.* = try read(a, r, depth + 1);
                return .{ .id = id, .sub = sub };
            },
            else => return .{ .id = id },
        }
    }

    pub fn numeric(t: Type) bool {
        return switch (t.id) {
            bigint, counter, decimal, double, float, int, varint, smallint, tinyint => true,
            else => false,
        };
    }
};

pub const TextError = error{ OutOfMemory, Malformed };

/// A value as text (`inner` quotes strings, as inside a collection).
pub fn text(a: std.mem.Allocator, t: Type, v: []const u8, inner: bool) TextError![]const u8 {
    switch (t.id) {
        Type.ascii, Type.varchar => return if (inner) std.fmt.allocPrint(a, "'{s}'", .{v}) else v,
        Type.bigint, Type.counter, Type.int, Type.smallint, Type.tinyint, Type.varint => return intText(a, v),
        Type.boolean => return if (v.len > 0 and v[0] != 0) "True" else "False",
        Type.double => if (v.len == 8) return std.fmt.allocPrint(a, "{d}", .{@as(f64, @bitCast(std.mem.readInt(u64, v[0..8], .big)))}),
        Type.float => if (v.len == 4) return std.fmt.allocPrint(a, "{d}", .{@as(f32, @bitCast(std.mem.readInt(u32, v[0..4], .big)))}),
        Type.decimal => if (v.len >= 4) {
            const scale = std.mem.readInt(i32, v[0..4], .big);
            const digits = try intText(a, v[4..]);
            return scaled(a, digits, scale);
        },
        Type.uuid, Type.timeuuid => if (v.len == 16) {
            const h = std.fmt.bytesToHex(v[0..16].*, .lower);
            return std.fmt.allocPrint(a, "{s}-{s}-{s}-{s}-{s}", .{ h[0..8], h[8..12], h[12..16], h[16..20], h[20..32] });
        },
        Type.inet => if (v.len == 4) {
            return std.fmt.allocPrint(a, "{d}.{d}.{d}.{d}", .{ v[0], v[1], v[2], v[3] });
        } else if (v.len == 16) {
            var out: std.ArrayList(u8) = .empty;
            var i: usize = 0;
            while (i < 16) : (i += 2) {
                if (i > 0) try out.append(a, ':');
                try out.print(a, "{x}", .{std.mem.readInt(u16, v[i..][0..2], .big)});
            }
            return out.items;
        },
        Type.timestamp => if (v.len == 8) {
            const ms = std.mem.readInt(i64, v[0..8], .big);
            const d = civil(@divFloor(ms, 86_400_000));
            const in_day: u64 = @intCast(@mod(ms, 86_400_000));
            return std.fmt.allocPrint(a, "{d:0>4}-{d:0>2}-{d:0>2} {d:0>2}:{d:0>2}:{d:0>2}.{d:0>3}Z", .{
                @abs(d.y), d.m, d.d, in_day / 3_600_000, in_day / 60_000 % 60, in_day / 1000 % 60, in_day % 1000,
            });
        },
        Type.date => if (v.len == 4) {
            const days: i64 = @as(i64, std.mem.readInt(u32, v[0..4], .big)) - (1 << 31);
            const d = civil(days);
            return std.fmt.allocPrint(a, "{d:0>4}-{d:0>2}-{d:0>2}", .{ @abs(d.y), d.m, d.d });
        },
        Type.time => if (v.len == 8) {
            const ns: u64 = @intCast(@max(0, std.mem.readInt(i64, v[0..8], .big)));
            const s = ns / std.time.ns_per_s;
            return std.fmt.allocPrint(a, "{d:0>2}:{d:0>2}:{d:0>2}.{d:0>9}", .{ s / 3600, s / 60 % 60, s % 60, ns % std.time.ns_per_s });
        },
        Type.list, Type.set => {
            var r: Reader = .{ .buf = v };
            const n = try r.int();
            var out: std.ArrayList(u8) = .empty;
            try out.append(a, if (t.id == Type.list) '[' else '{');
            for (0..@intCast(@max(n, 0))) |i| {
                if (i > 0) try out.appendSlice(a, ", ");
                try out.appendSlice(a, try element(a, t.sub[0], try r.bytes()));
            }
            try out.append(a, if (t.id == Type.list) ']' else '}');
            return out.items;
        },
        Type.map => {
            var r: Reader = .{ .buf = v };
            const n = try r.int();
            var out: std.ArrayList(u8) = .empty;
            try out.append(a, '{');
            for (0..@intCast(@max(n, 0))) |i| {
                if (i > 0) try out.appendSlice(a, ", ");
                try out.appendSlice(a, try element(a, t.sub[0], try r.bytes()));
                try out.appendSlice(a, ": ");
                try out.appendSlice(a, try element(a, t.sub[1], try r.bytes()));
            }
            try out.append(a, '}');
            return out.items;
        },
        Type.tuple, Type.udt => {
            var r: Reader = .{ .buf = v };
            var out: std.ArrayList(u8) = .empty;
            try out.append(a, if (t.id == Type.tuple) '(' else '{');
            for (t.sub, 0..) |st, i| {
                if (r.pos >= v.len) break;
                if (i > 0) try out.appendSlice(a, ", ");
                if (t.id == Type.udt) try out.print(a, "{s}: ", .{t.names[i]});
                try out.appendSlice(a, try element(a, st, try r.bytes()));
            }
            try out.append(a, if (t.id == Type.tuple) ')' else '}');
            return out.items;
        },
        else => {},
    }
    return std.fmt.allocPrint(a, "0x{x}", .{v});
}

fn element(a: std.mem.Allocator, t: Type, v: ?[]const u8) TextError![]const u8 {
    return if (v) |b| text(a, t, b, true) else "null";
}

/// A big-endian two's complement integer of any length, in decimal.
fn intText(a: std.mem.Allocator, v: []const u8) ![]const u8 {
    if (v.len == 0) return "0";
    if (v.len <= 16) {
        var n: i128 = if (v[0] & 0x80 != 0) -1 else 0;
        for (v) |b| n = (n << 8) | b;
        return std.fmt.allocPrint(a, "{d}", .{n});
    }
    return std.fmt.allocPrint(a, "0x{x}", .{v});
}

/// `digits` (a decimal integer) divided by 10^scale.
fn scaled(a: std.mem.Allocator, digits: []const u8, scale: i32) ![]const u8 {
    if (scale <= 0 or digits.len == 0 or digits[0] == '0' and digits.len == 1) return digits;
    const neg = digits[0] == '-';
    const ds = if (neg) digits[1..] else digits;
    const s: usize = @intCast(scale);
    var out: std.ArrayList(u8) = .empty;
    if (neg) try out.append(a, '-');
    if (ds.len <= s) {
        try out.appendSlice(a, "0.");
        try out.appendNTimes(a, '0', s - ds.len);
        try out.appendSlice(a, ds);
    } else {
        try out.appendSlice(a, ds[0 .. ds.len - s]);
        try out.append(a, '.');
        try out.appendSlice(a, ds[ds.len - s ..]);
    }
    return out.items;
}

test "values as text" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("-2", try text(a, .{ .id = Type.int }, &.{ 0xff, 0xff, 0xff, 0xfe }, false));
    try std.testing.expectEqualStrings("2024-02-29 12:30:05.250Z", try text(a, .{ .id = Type.timestamp }, &std.mem.toBytes(std.mem.nativeToBig(i64, 1709209805250)), false));
    try std.testing.expectEqualStrings("1970-01-02", try text(a, .{ .id = Type.date }, &.{ 0x80, 0, 0, 1 }, false));
    try std.testing.expectEqualStrings("-1.25", try text(a, .{ .id = Type.decimal }, &.{ 0, 0, 0, 2, 0xff, 0x83 }, false));
    try std.testing.expectEqualStrings("0.05", try text(a, .{ .id = Type.decimal }, &.{ 0, 0, 0, 2, 5 }, false));
    const list_t: Type = .{ .id = Type.list, .sub = &.{.{ .id = Type.varchar }} };
    try std.testing.expectEqualStrings("['a', 'bc']", try text(a, list_t, &.{ 0, 0, 0, 2, 0, 0, 0, 1, 'a', 0, 0, 0, 2, 'b', 'c' }, false));
    try std.testing.expectEqualStrings("01020304-0506-0708-090a-0b0c0d0e0f10", try text(a, .{ .id = Type.uuid }, &.{ 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16 }, false));
}
