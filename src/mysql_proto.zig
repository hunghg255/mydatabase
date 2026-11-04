//! MySQL's client/server protocol, the parts a client needs: packets (a
//! 3-byte length and a sequence id), length-encoded integers and strings,
//! the handshake and its authentication (mysql_native_password, and
//! caching_sha2_password with its fast path and its full one, the password
//! sent RSA-OAEP encrypted with the server's public key), and the escaping
//! of values written into statements (the text protocol has no parameters).
const std = @import("std");
const Sha1 = std.crypto.hash.Sha1;
const Sha256 = std.crypto.hash.sha2.Sha256;
const Certificate = std.crypto.Certificate;

pub const Capability = struct {
    pub const long_password: u32 = 1;
    pub const found_rows: u32 = 2;
    pub const long_flag: u32 = 4;
    pub const connect_with_db: u32 = 8;
    pub const protocol_41: u32 = 0x200;
    pub const ssl: u32 = 0x800;
    pub const transactions: u32 = 0x2000;
    pub const secure_connection: u32 = 0x8000;
    pub const multi_results: u32 = 0x20000;
    pub const plugin_auth: u32 = 0x80000;
    pub const plugin_auth_lenenc: u32 = 0x200000;
    pub const deprecate_eof: u32 = 0x1000000;
};

pub const client_flags: u32 = Capability.long_password | Capability.found_rows | Capability.long_flag |
    Capability.protocol_41 | Capability.transactions | Capability.secure_connection | Capability.multi_results |
    Capability.plugin_auth | Capability.plugin_auth_lenenc | Capability.deprecate_eof;

/// Reads the fields of a packet.
pub const Payload = struct {
    data: []const u8,
    at: usize = 0,

    pub fn byte(p: *Payload) !u8 {
        if (p.at >= p.data.len) return error.BadPacket;
        defer p.at += 1;
        return p.data[p.at];
    }

    pub fn int(p: *Payload, comptime T: type) !T {
        const n = @sizeOf(T);
        if (p.at + n > p.data.len) return error.BadPacket;
        defer p.at += n;
        return std.mem.readInt(T, p.data[p.at..][0..n], .little);
    }

    pub fn take(p: *Payload, n: usize) ![]const u8 {
        if (p.at + n > p.data.len) return error.BadPacket;
        defer p.at += n;
        return p.data[p.at..][0..n];
    }

    pub fn cstr(p: *Payload) ![]const u8 {
        const end = std.mem.indexOfScalarPos(u8, p.data, p.at, 0) orelse p.data.len;
        defer p.at = @min(end + 1, p.data.len);
        return p.data[p.at..end];
    }

    pub fn rest(p: *Payload) []const u8 {
        return p.data[p.at..];
    }

    /// A length-encoded integer; null for 0xFB (NULL in a row).
    pub fn lenenc(p: *Payload) !?u64 {
        const b = try p.byte();
        return switch (b) {
            0xFB => null,
            0xFC => try p.int(u16),
            0xFD => blk: {
                const s = try p.take(3);
                break :blk @as(u64, s[0]) | @as(u64, s[1]) << 8 | @as(u64, s[2]) << 16;
            },
            0xFE => try p.int(u64),
            else => b,
        };
    }

    /// A length-encoded string; null for NULL.
    pub fn lenencStr(p: *Payload) !?[]const u8 {
        const n = (try p.lenenc()) orelse return null;
        return try p.take(@intCast(n));
    }
};

pub fn putLenenc(a: std.mem.Allocator, out: *std.ArrayList(u8), n: u64) !void {
    if (n < 251) return out.append(a, @intCast(n));
    if (n < 1 << 16) {
        try out.append(a, 0xFC);
        return out.appendSlice(a, &std.mem.toBytes(std.mem.nativeToLittle(u16, @intCast(n))));
    }
    if (n < 1 << 24) {
        try out.append(a, 0xFD);
        return out.appendSlice(a, &.{ @intCast(n & 0xff), @intCast((n >> 8) & 0xff), @intCast((n >> 16) & 0xff) });
    }
    try out.append(a, 0xFE);
    try out.appendSlice(a, &std.mem.toBytes(std.mem.nativeToLittle(u64, n)));
}

/// The server's first packet.
pub const Handshake = struct {
    version: []const u8 = "",
    thread_id: u32 = 0,
    /// The 20 bytes of the scramble.
    nonce: [20]u8 = @splat(0),
    capabilities: u32 = 0,
    plugin: []const u8 = "mysql_native_password",

    pub fn parse(data: []const u8) !Handshake {
        var h: Handshake = .{};
        var p: Payload = .{ .data = data };
        if (try p.byte() != 10) return error.UnsupportedProtocol;
        h.version = try p.cstr();
        h.thread_id = try p.int(u32);
        const part1 = try p.take(8);
        @memcpy(h.nonce[0..8], part1);
        _ = try p.byte();
        const lower = try p.int(u16);
        h.capabilities = lower;
        if (p.rest().len == 0) return h;
        _ = try p.byte(); // charset
        _ = try p.int(u16); // status
        h.capabilities |= @as(u32, try p.int(u16)) << 16;
        const auth_len = try p.byte();
        _ = try p.take(10);
        const n2 = @max(13, @as(usize, auth_len) -| 8);
        const part2 = try p.take(@min(n2, p.rest().len));
        @memcpy(h.nonce[8..20], part2[0..12]);
        if (h.capabilities & Capability.plugin_auth != 0) h.plugin = try p.cstr();
        return h;
    }
};

/// mysql_native_password: SHA1(password) XOR SHA1(nonce + SHA1(SHA1(password))).
pub fn nativePassword(out: *[20]u8, password: []const u8, nonce: []const u8) void {
    var h1: [20]u8 = undefined;
    Sha1.hash(password, &h1, .{});
    var h2: [20]u8 = undefined;
    Sha1.hash(&h1, &h2, .{});
    var h = Sha1.init(.{});
    h.update(nonce);
    h.update(&h2);
    var h3: [20]u8 = undefined;
    h.final(&h3);
    for (out, h1, h3) |*o, x, y| o.* = x ^ y;
}

/// caching_sha2_password's scramble: SHA256(password) XOR
/// SHA256(SHA256(SHA256(password)) + nonce).
pub fn sha2Password(out: *[32]u8, password: []const u8, nonce: []const u8) void {
    var h1: [32]u8 = undefined;
    Sha256.hash(password, &h1, .{});
    var h2: [32]u8 = undefined;
    Sha256.hash(&h1, &h2, .{});
    var h = Sha256.init(.{});
    h.update(&h2);
    h.update(nonce);
    var h3: [32]u8 = undefined;
    h.final(&h3);
    for (out, h1, h3) |*o, x, y| o.* = x ^ y;
}

/// The answer to `plugin`'s challenge, for the handshake response.
pub fn authResponse(a: std.mem.Allocator, plugin: []const u8, password: []const u8, nonce: []const u8) ![]u8 {
    if (password.len == 0) return a.alloc(u8, 0);
    if (std.mem.eql(u8, plugin, "caching_sha2_password")) {
        const out = try a.alloc(u8, 32);
        sha2Password(out[0..32], password, nonce);
        return out;
    }
    if (std.mem.eql(u8, plugin, "mysql_clear_password")) return std.fmt.allocPrint(a, "{s}\x00", .{password});
    const out = try a.alloc(u8, 20);
    nativePassword(out[0..20], password, nonce);
    return out;
}

const Modulus = std.crypto.ff.Modulus(4096);

/// The password for caching_sha2_password's full authentication: the
/// password (and a NUL) XOR the nonce, RSA-OAEP (SHA-1) encrypted with the
/// server's public key (PEM).
pub fn rsaEncryptPassword(a: std.mem.Allocator, pem: []const u8, password: []const u8, nonce: []const u8, seed: [20]u8) ![]u8 {
    const der_bytes = try pemBody(a, pem);
    const key = try rsaKey(der_bytes);
    const k = key.modulus.len;
    const msg = try a.alloc(u8, password.len + 1);
    for (msg, 0..) |*m, i| m.* = (if (i < password.len) password[i] else 0) ^ nonce[i % nonce.len];
    if (msg.len + 2 * 20 + 2 > k) return error.PasswordTooLong;
    // OAEP: EM = 0x00 || maskedSeed || maskedDB.
    const em = try a.alloc(u8, k);
    @memset(em, 0);
    const db = em[21..];
    Sha1.hash("", db[0..20], .{});
    db[db.len - msg.len - 1] = 0x01;
    @memcpy(db[db.len - msg.len ..], msg);
    @memcpy(em[1..21], &seed);
    mgf1Xor(db, em[1..21]);
    mgf1Xor(em[1..21], db);
    const n = try Modulus.fromBytes(key.modulus, .big);
    const m = try Modulus.Fe.fromBytes(n, em, .big);
    const e = try Modulus.Fe.fromBytes(n, key.exponent, .big);
    const c = try n.powPublic(m, e);
    const out = try a.alloc(u8, k);
    try c.toBytes(out, .big);
    return out;
}

/// XORs `out` with MGF1-SHA1 of `seed`.
fn mgf1Xor(out: []u8, seed: []const u8) void {
    var counter: u32 = 0;
    var i: usize = 0;
    while (i < out.len) : (counter += 1) {
        var h = Sha1.init(.{});
        h.update(seed);
        var cb: [4]u8 = undefined;
        std.mem.writeInt(u32, &cb, counter, .big);
        h.update(&cb);
        var d: [20]u8 = undefined;
        h.final(&d);
        for (d) |b| {
            if (i >= out.len) break;
            out[i] ^= b;
            i += 1;
        }
    }
}

fn pemBody(a: std.mem.Allocator, pem: []const u8) ![]u8 {
    var b64: std.ArrayList(u8) = .empty;
    var it = std.mem.splitScalar(u8, pem, '\n');
    while (it.next()) |line| {
        const l = std.mem.trim(u8, line, " \r\t");
        if (l.len == 0 or std.mem.startsWith(u8, l, "-----")) continue;
        try b64.appendSlice(a, l);
    }
    const out = try a.alloc(u8, try std.base64.standard.Decoder.calcSizeForSlice(b64.items));
    try std.base64.standard.Decoder.decode(out, b64.items);
    return out;
}

/// The modulus and exponent of a SubjectPublicKeyInfo (or a bare
/// RSAPublicKey).
fn rsaKey(spki: []const u8) !struct { modulus: []const u8, exponent: []const u8 } {
    const der = Certificate.der;
    const outer = try der.Element.parse(spki, 0);
    const first = try der.Element.parse(spki, outer.slice.start);
    if (first.identifier.tag == .integer) {
        const r = try Certificate.rsa.PublicKey.parseDer(spki);
        return .{ .modulus = r.modulus, .exponent = r.exponent };
    }
    const bits = try der.Element.parse(spki, first.slice.end);
    const inner = spki[bits.slice.start + 1 .. bits.slice.end];
    const r = try Certificate.rsa.PublicKey.parseDer(inner);
    return .{ .modulus = r.modulus, .exponent = r.exponent };
}

/// An error packet's code, state and message.
pub const ErrorPacket = struct {
    code: u16 = 0,
    state: []const u8 = "",
    message: []const u8 = "",

    pub fn parse(data: []const u8) ErrorPacket {
        var p: Payload = .{ .data = data };
        _ = p.byte() catch return .{};
        var e: ErrorPacket = .{ .code = p.int(u16) catch 0 };
        if (p.rest().len > 0 and p.rest()[0] == '#') {
            _ = p.byte() catch {};
            e.state = p.take(5) catch "";
        }
        e.message = p.rest();
        return e;
    }
};

/// A value written into a statement as a literal: NULL, a number, or a
/// quoted string with MySQL's escapes.
pub fn appendLiteral(a: std.mem.Allocator, out: *std.ArrayList(u8), v: union(enum) { null, integer: i64, text: []const u8 }) !void {
    switch (v) {
        .null => try out.appendSlice(a, "NULL"),
        .integer => |n| try out.print(a, "{d}", .{n}),
        .text => |s| {
            try out.append(a, '\'');
            for (s) |ch| switch (ch) {
                0 => try out.appendSlice(a, "\\0"),
                '\n' => try out.appendSlice(a, "\\n"),
                '\r' => try out.appendSlice(a, "\\r"),
                '\\' => try out.appendSlice(a, "\\\\"),
                '\'' => try out.appendSlice(a, "\\'"),
                '"' => try out.appendSlice(a, "\\\""),
                0x1a => try out.appendSlice(a, "\\Z"),
                else => try out.append(a, ch),
            };
            try out.append(a, '\'');
        },
    }
}

/// Column types whose text is a number.
pub fn isNumeric(t: u8) bool {
    return switch (t) {
        0, 1, 2, 3, 4, 5, 8, 9, 13, 246 => true,
        else => false,
    };
}

test "lenenc" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var out: std.ArrayList(u8) = .empty;
    for ([_]u64{ 7, 300, 70000, 1 << 30 }) |n| try putLenenc(a, &out, n);
    var p: Payload = .{ .data = out.items };
    for ([_]u64{ 7, 300, 70000, 1 << 30 }) |n| try std.testing.expectEqual(@as(?u64, n), try p.lenenc());
}

test "native password, as MySQL's documentation computes it" {
    var out: [20]u8 = undefined;
    nativePassword(&out, "secret", "12345678901234567890");
    // Without a password, the response is empty; with one it is 20 bytes
    // and recovers SHA1(password) given SHA1(SHA1(password)) and the nonce.
    var h1: [20]u8 = undefined;
    Sha1.hash("secret", &h1, .{});
    var h2: [20]u8 = undefined;
    Sha1.hash(&h1, &h2, .{});
    var h = Sha1.init(.{});
    h.update("12345678901234567890");
    h.update(&h2);
    var h3: [20]u8 = undefined;
    h.final(&h3);
    var back: [20]u8 = undefined;
    for (&back, out, h3) |*b, x, y| b.* = x ^ y;
    try std.testing.expectEqualSlices(u8, &h1, &back);
}

test "literals" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var out: std.ArrayList(u8) = .empty;
    try appendLiteral(arena.allocator(), &out, .{ .text = "it's \\ \"x\"\n" });
    try std.testing.expectEqualStrings("'it\\'s \\\\ \\\"x\\\"\\n'", out.items);
}

test "handshake v10" {
    var pkt: std.ArrayList(u8) = .empty;
    defer pkt.deinit(std.testing.allocator);
    const a = std.testing.allocator;
    try pkt.append(a, 10);
    try pkt.appendSlice(a, "8.0.36\x00");
    try pkt.appendSlice(a, &.{ 5, 0, 0, 0 });
    try pkt.appendSlice(a, "abcdefgh");
    try pkt.append(a, 0);
    try pkt.appendSlice(a, &.{ 0xff, 0xff, 0x21, 2, 0, 0xff, 0x0f, 21 });
    try pkt.appendNTimes(a, 0, 10);
    try pkt.appendSlice(a, "ijklmnopqrst\x00");
    try pkt.appendSlice(a, "caching_sha2_password\x00");
    const h = try Handshake.parse(pkt.items);
    try std.testing.expectEqualStrings("8.0.36", h.version);
    try std.testing.expectEqual(@as(u32, 5), h.thread_id);
    try std.testing.expectEqualStrings("abcdefghijklmnopqrst", &h.nonce);
    try std.testing.expectEqualStrings("caching_sha2_password", h.plugin);
}
