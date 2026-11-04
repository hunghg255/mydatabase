//! PostgreSQL's wire protocol (version 3), the parts a client needs: the
//! startup message, password authentication (cleartext, MD5 and
//! SCRAM-SHA-256), messages framed by a type byte and a length, and the
//! extended query messages (Parse, Bind, Describe, Execute, Sync).
const std = @import("std");
const crypto = std.crypto;

pub const HmacSha256 = crypto.auth.hmac.sha2.HmacSha256;
const Sha256 = crypto.hash.sha2.Sha256;
const b64 = std.base64.standard;

/// A message being written: a type byte (0 for the startup message, which
/// has none) and a length filled in by `finish`.
pub const Builder = struct {
    buf: std.ArrayList(u8) = .empty,
    start: usize = 0,

    pub fn begin(b: *Builder, gpa: std.mem.Allocator, kind: u8) !void {
        if (kind != 0) try b.buf.append(gpa, kind);
        b.start = b.buf.items.len;
        try b.buf.appendNTimes(gpa, 0, 4);
    }

    pub fn int32(b: *Builder, gpa: std.mem.Allocator, v: i32) !void {
        var tmp: [4]u8 = undefined;
        std.mem.writeInt(i32, &tmp, v, .big);
        try b.buf.appendSlice(gpa, &tmp);
    }

    pub fn int16(b: *Builder, gpa: std.mem.Allocator, v: i16) !void {
        var tmp: [2]u8 = undefined;
        std.mem.writeInt(i16, &tmp, v, .big);
        try b.buf.appendSlice(gpa, &tmp);
    }

    pub fn cstr(b: *Builder, gpa: std.mem.Allocator, s: []const u8) !void {
        try b.buf.appendSlice(gpa, s);
        try b.buf.append(gpa, 0);
    }

    pub fn bytes(b: *Builder, gpa: std.mem.Allocator, s: []const u8) !void {
        try b.buf.appendSlice(gpa, s);
    }

    pub fn finish(b: *Builder) void {
        const len: u32 = @intCast(b.buf.items.len - b.start);
        std.mem.writeInt(u32, b.buf.items[b.start..][0..4], len, .big);
    }

    pub fn reset(b: *Builder) void {
        b.buf.clearRetainingCapacity();
    }

    pub fn deinit(b: *Builder, gpa: std.mem.Allocator) void {
        b.buf.deinit(gpa);
    }
};

/// Reads big-endian fields from a message's payload.
pub const Payload = struct {
    data: []const u8,
    at: usize = 0,

    pub fn int32(p: *Payload) !i32 {
        if (p.at + 4 > p.data.len) return error.BadMessage;
        defer p.at += 4;
        return std.mem.readInt(i32, p.data[p.at..][0..4], .big);
    }

    pub fn int16(p: *Payload) !i16 {
        if (p.at + 2 > p.data.len) return error.BadMessage;
        defer p.at += 2;
        return std.mem.readInt(i16, p.data[p.at..][0..2], .big);
    }

    pub fn byte(p: *Payload) !u8 {
        if (p.at >= p.data.len) return error.BadMessage;
        defer p.at += 1;
        return p.data[p.at];
    }

    pub fn cstr(p: *Payload) ![]const u8 {
        const end = std.mem.indexOfScalarPos(u8, p.data, p.at, 0) orelse return error.BadMessage;
        defer p.at = end + 1;
        return p.data[p.at..end];
    }

    pub fn take(p: *Payload, n: usize) ![]const u8 {
        if (p.at + n > p.data.len) return error.BadMessage;
        defer p.at += n;
        return p.data[p.at..][0..n];
    }

    pub fn rest(p: *Payload) []const u8 {
        return p.data[p.at..];
    }
};

/// The startup message: protocol 3.0 and the session's parameters.
pub fn startup(b: *Builder, gpa: std.mem.Allocator, user: []const u8, database: []const u8) !void {
    try b.begin(gpa, 0);
    try b.int32(gpa, 196608);
    try b.cstr(gpa, "user");
    try b.cstr(gpa, user);
    if (database.len > 0) {
        try b.cstr(gpa, "database");
        try b.cstr(gpa, database);
    }
    try b.cstr(gpa, "application_name");
    try b.cstr(gpa, "mydatabase");
    try b.cstr(gpa, "client_encoding");
    try b.cstr(gpa, "UTF8");
    try b.buf.append(gpa, 0);
    b.finish();
}

/// MD5 authentication's answer: "md5" and hex(md5(hex(md5(password user)) salt)).
pub fn md5Password(out: *[35]u8, user: []const u8, password: []const u8, salt: [4]u8) void {
    var inner: [16]u8 = undefined;
    var h = crypto.hash.Md5.init(.{});
    h.update(password);
    h.update(user);
    h.final(&inner);
    const inner_hex = std.fmt.bytesToHex(inner, .lower);
    var outer: [16]u8 = undefined;
    h = crypto.hash.Md5.init(.{});
    h.update(&inner_hex);
    h.update(&salt);
    h.final(&outer);
    out[0..3].* = "md5".*;
    out[3..].* = std.fmt.bytesToHex(outer, .lower);
}

/// SCRAM-SHA-256 (RFC 5802, 7677) from the client's side.
pub const Scram = struct {
    nonce_buf: [32]u8 = undefined,
    nonce_len: usize = 0,
    first_bare: [128]u8 = undefined,
    first_bare_len: usize = 0,
    server_signature: [32]u8 = undefined,

    pub fn init(random_bytes: [18]u8) Scram {
        var enc: [24]u8 = undefined;
        _ = b64.Encoder.encode(&enc, &random_bytes);
        return withNonce(&enc, "");
    }

    /// With a nonce and a user of its own (PostgreSQL sends no user: n=).
    pub fn withNonce(client_nonce: []const u8, user: []const u8) Scram {
        var s: Scram = .{};
        @memcpy(s.nonce_buf[0..client_nonce.len], client_nonce);
        s.nonce_len = client_nonce.len;
        const bare = std.fmt.bufPrint(&s.first_bare, "n={s},r={s}", .{ user, client_nonce }) catch unreachable;
        s.first_bare_len = bare.len;
        return s;
    }

    pub fn nonce(s: *const Scram) []const u8 {
        return s.nonce_buf[0..s.nonce_len];
    }

    /// The client-first-message.
    pub fn first(s: *const Scram, a: std.mem.Allocator) ![]u8 {
        return std.fmt.allocPrint(a, "n,,{s}", .{s.first_bare[0..s.first_bare_len]});
    }

    /// The client-final-message for the server-first-message.
    pub fn final(s: *Scram, a: std.mem.Allocator, password: []const u8, server_first: []const u8) ![]u8 {
        var server_nonce: []const u8 = "";
        var salt_b64: []const u8 = "";
        var iterations: u32 = 0;
        var it = std.mem.splitScalar(u8, server_first, ',');
        while (it.next()) |attr| {
            if (attr.len < 2 or attr[1] != '=') continue;
            switch (attr[0]) {
                'r' => server_nonce = attr[2..],
                's' => salt_b64 = attr[2..],
                'i' => iterations = std.fmt.parseInt(u32, attr[2..], 10) catch 0,
                else => {},
            }
        }
        if (!std.mem.startsWith(u8, server_nonce, s.nonce()) or salt_b64.len == 0 or iterations == 0) return error.BadServerFirst;
        const salt = try a.alloc(u8, try b64.Decoder.calcSizeForSlice(salt_b64));
        try b64.Decoder.decode(salt, salt_b64);

        var salted: [32]u8 = undefined;
        try crypto.pwhash.pbkdf2(&salted, password, salt, iterations, HmacSha256);
        var client_key: [32]u8 = undefined;
        HmacSha256.create(&client_key, "Client Key", &salted);
        var stored_key: [32]u8 = undefined;
        Sha256.hash(&client_key, &stored_key, .{});

        const without_proof = try std.fmt.allocPrint(a, "c=biws,r={s}", .{server_nonce});
        const auth = try std.fmt.allocPrint(a, "{s},{s},{s}", .{ s.first_bare[0..s.first_bare_len], server_first, without_proof });
        var client_sig: [32]u8 = undefined;
        HmacSha256.create(&client_sig, auth, &stored_key);
        var proof: [32]u8 = undefined;
        for (&proof, client_key, client_sig) |*p, k, sg| p.* = k ^ sg;

        var server_key: [32]u8 = undefined;
        HmacSha256.create(&server_key, "Server Key", &salted);
        HmacSha256.create(&s.server_signature, auth, &server_key);

        var proof_b64: [44]u8 = undefined;
        _ = b64.Encoder.encode(&proof_b64, &proof);
        return std.fmt.allocPrint(a, "{s},p={s}", .{ without_proof, proof_b64 });
    }

    /// Whether the server-final-message proves the server knows the password.
    pub fn verify(s: *const Scram, server_final: []const u8) bool {
        if (!std.mem.startsWith(u8, server_final, "v=")) return false;
        var want: [44]u8 = undefined;
        _ = b64.Encoder.encode(&want, &s.server_signature);
        const got = std.mem.trimEnd(u8, server_final[2..], "\r\n");
        return std.mem.eql(u8, got, &want);
    }
};

/// The fields of an ErrorResponse or NoticeResponse: severity, code,
/// message, detail and hint.
pub const ErrorFields = struct {
    severity: []const u8 = "",
    code: []const u8 = "",
    message: []const u8 = "",
    detail: []const u8 = "",
    hint: []const u8 = "",
    position: []const u8 = "",

    pub fn parse(data: []const u8) ErrorFields {
        var f: ErrorFields = .{};
        var p: Payload = .{ .data = data };
        while (true) {
            const kind = p.byte() catch break;
            if (kind == 0) break;
            const v = p.cstr() catch break;
            switch (kind) {
                'S' => f.severity = v,
                'C' => f.code = v,
                'M' => f.message = v,
                'D' => f.detail = v,
                'H' => f.hint = v,
                'P' => f.position = v,
                else => {},
            }
        }
        return f;
    }
};

/// The rows a command's tag says it changed ("UPDATE 3", "INSERT 0 1").
pub fn affected(tag: []const u8) ?i64 {
    const last = std.mem.lastIndexOfScalar(u8, tag, ' ') orelse return null;
    const n = std.fmt.parseInt(i64, tag[last + 1 ..], 10) catch return null;
    const verb = tag[0 .. std.mem.indexOfScalar(u8, tag, ' ') orelse tag.len];
    for ([_][]const u8{ "INSERT", "UPDATE", "DELETE", "MERGE", "COPY" }) |v| if (std.mem.eql(u8, verb, v)) return n;
    return null;
}

/// Type OIDs whose text is a number (written bare in JSON and SQL).
pub fn isNumeric(oid: i32) bool {
    return switch (oid) {
        20, 21, 23, 26, 700, 701, 1700 => true,
        else => false,
    };
}

test "md5 password" {
    var out: [35]u8 = undefined;
    md5Password(&out, "postgres", "secret", .{ 1, 2, 3, 4 });
    try std.testing.expect(std.mem.startsWith(u8, &out, "md5"));
}

test "scram, RFC 7677's example" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var s = Scram.withNonce("rOprNGfwEbeRWgbNEkqO", "user");
    try std.testing.expectEqualStrings("n,,n=user,r=rOprNGfwEbeRWgbNEkqO", try s.first(a));
    const server_first = "r=rOprNGfwEbeRWgbNEkqO%hvYDpWUa2RaTCAfuxFIlj)hNlF$k0,s=W22ZaJ0SNY7soEsUEjb6gQ==,i=4096";
    const final = try s.final(a, "pencil", server_first);
    try std.testing.expectEqualStrings("c=biws,r=rOprNGfwEbeRWgbNEkqO%hvYDpWUa2RaTCAfuxFIlj)hNlF$k0,p=dHzbZapWIk4jUhN+Ute9ytag9zjfMHgsqmmiz7AndVQ=", final);
    try std.testing.expect(s.verify("v=6rriTRBi23WpRR/wtup+mMhUZUn/dB5nLTJRsjl95G4="));
    try std.testing.expect(!s.verify("v=AAAA"));
    try std.testing.expectError(error.BadServerFirst, s.final(a, "pencil", "r=other,s=AA==,i=1"));
}

test "command tags" {
    try std.testing.expectEqual(@as(?i64, 3), affected("UPDATE 3"));
    try std.testing.expectEqual(@as(?i64, 1), affected("INSERT 0 1"));
    try std.testing.expectEqual(@as(?i64, null), affected("SELECT 5"));
    try std.testing.expectEqual(@as(?i64, null), affected("CREATE TABLE"));
}
