//! The MySQL driver against a server that speaks the protocol from a
//! thread of the test: the handshake (mysql_native_password, the server
//! checks the scramble), a query with rows and a NULL, a command with a
//! row count, and an error; the connection goes on after it.
const std = @import("std");
const proto = @import("mysql_proto.zig");
const MyConn = @import("mysql_driver.zig").MyConn;

const net = std.Io.net;
const Sha1 = std.crypto.hash.Sha1;
const password = "secret";
const nonce = "abcdefghijklmnopqrst";

const Fake = struct {
    io: std.Io,
    server: net.Server,
    failed: ?[]const u8 = null,
    last_sql: [256]u8 = undefined,
    last_len: usize = 0,
    queries: usize = 0,

    fn serve(f: *Fake) void {
        f.serveOne() catch |e| {
            if (f.failed == null) f.failed = @errorName(e);
        };
    }

    fn serveOne(f: *Fake) !void {
        const io = f.io;
        var stream = try f.server.accept(io);
        defer stream.close(io);
        var rb: [8192]u8 = undefined;
        var wb: [8192]u8 = undefined;
        var sr = stream.reader(io, &rb);
        var sw = stream.writer(io, &wb);
        var conn: Wire = .{ .r = &sr.interface, .w = &sw.interface };
        var arena: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
        defer arena.deinit();
        const a = arena.allocator();

        var hs: std.ArrayList(u8) = .empty;
        try hs.append(a, 10);
        try hs.appendSlice(a, "8.0.36-fake\x00");
        try hs.appendSlice(a, &.{ 9, 0, 0, 0 });
        try hs.appendSlice(a, nonce[0..8]);
        try hs.append(a, 0);
        const caps = proto.client_flags | proto.Capability.connect_with_db;
        try hs.appendSlice(a, &.{ @intCast(caps & 0xff), @intCast((caps >> 8) & 0xff), 45, 2, 0, @intCast((caps >> 16) & 0xff), @intCast((caps >> 24) & 0xff), 21 });
        try hs.appendNTimes(a, 0, 10);
        try hs.appendSlice(a, nonce[8..]);
        try hs.append(a, 0);
        try hs.appendSlice(a, "mysql_native_password\x00");
        try conn.send(hs.items, 0);

        // HandshakeResponse41: flags, size, charset, filler, user, auth.
        const resp = try conn.read(a);
        var p: proto.Payload = .{ .data = resp };
        _ = try p.take(32);
        const user = try p.cstr();
        if (!std.mem.eql(u8, user, "app")) return error.WrongUser;
        const auth = (try p.lenencStr()) orelse "";
        var want: [20]u8 = undefined;
        proto.nativePassword(&want, password, nonce);
        if (!std.mem.eql(u8, auth, &want)) return error.WrongPassword;
        const db = try p.cstr();
        if (!std.mem.eql(u8, db, "shop")) return error.WrongDatabase;
        try conn.send(&.{ 0, 0, 0, 2, 0, 0, 0 }, 2);

        while (true) {
            const cmd = conn.read(a) catch return;
            if (cmd.len == 0 or cmd[0] == 0x01) return;
            const sql = cmd[1..];
            f.queries += 1;
            f.last_len = @min(sql.len, f.last_sql.len);
            @memcpy(f.last_sql[0..f.last_len], sql[0..f.last_len]);
            if (std.mem.indexOf(u8, sql, "boom") != null) {
                try conn.send("\xff\x28\x04#42000You have an error in your SQL syntax", 1);
            } else if (std.mem.startsWith(u8, sql, "UPDATE") or std.mem.startsWith(u8, sql, "SET")) {
                try conn.send(&.{ 0, 3, 0, 2, 0, 0, 0 }, 1);
            } else {
                var seq: u8 = 1;
                try conn.send(&.{2}, seq);
                seq += 1;
                inline for (.{ .{ "id", 3 }, .{ "name", 253 } }) |col| {
                    var d: std.ArrayList(u8) = .empty;
                    for ([_][]const u8{ "def", "shop", "people", "people", col[0], col[0] }) |s| {
                        try proto.putLenenc(a, &d, s.len);
                        try d.appendSlice(a, s);
                    }
                    try d.appendSlice(a, &.{ 0x0c, 45, 0, 0xff, 0, 0, 0, col[1], 0, 0, 0, 0, 0 });
                    try conn.send(d.items, seq);
                    seq += 1;
                }
                try conn.send("\x011\x03Ada", seq);
                seq += 1;
                try conn.send("\x012\xfb", seq);
                seq += 1;
                try conn.send(&.{ 0xfe, 0, 0, 2, 0, 0, 0 }, seq);
            }
        }
    }
};

const Wire = struct {
    r: *std.Io.Reader,
    w: *std.Io.Writer,

    fn send(c: *Wire, payload: []const u8, seq: u8) !void {
        const n = payload.len;
        try c.w.writeAll(&.{ @intCast(n & 0xff), @intCast((n >> 8) & 0xff), @intCast(n >> 16), seq });
        try c.w.writeAll(payload);
        try c.w.flush();
    }

    fn read(c: *Wire, a: std.mem.Allocator) ![]u8 {
        const head = try c.r.takeArray(4);
        const n: usize = @as(usize, head[0]) | @as(usize, head[1]) << 8 | @as(usize, head[2]) << 16;
        const out = try a.alloc(u8, n);
        try c.r.readSliceAll(out);
        return out;
    }
};

test "mysql driver against a fake server" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    const addr = try net.IpAddress.parse("127.0.0.1", 0);
    var fake: Fake = .{ .io = io, .server = try addr.listen(io, .{ .reuse_address = true }) };
    defer fake.server.deinit(io);
    const port = fake.server.socket.address.getPort();
    const t = try std.Thread.spawn(.{}, Fake.serve, .{&fake});

    var why: [512]u8 = undefined;
    var why_len: usize = 0;
    // The fake server offers no TLS: "prefer" goes on without it.
    const conn = MyConn.open(gpa, io, .{ .host = "127.0.0.1", .port = port, .user = "app", .password = password, .database = "shop" }, &why, &why_len) catch {
        t.join();
        std.debug.print("open failed: {s} / server: {?s}\n", .{ why[0..why_len], fake.failed });
        return error.TestUnexpectedResult;
    };

    var rs = try conn.run(gpa, "SELECT id, name FROM people WHERE name <> ?", &.{.{ .text = "o'k" }});
    try std.testing.expectEqualStrings("SELECT id, name FROM people WHERE name <> 'o\\'k'", fake.last_sql[0..fake.last_len]);
    try std.testing.expectEqual(@as(usize, 2), rs.row_count);
    try std.testing.expectEqualStrings("Ada", rs.cell(0, 1).text);
    try std.testing.expect(rs.cell(0, 0).number);
    try std.testing.expect(rs.cell(1, 1).is_null);
    rs.deinit();

    var up = try conn.run(gpa, "UPDATE people SET name = 'x'", &.{});
    try std.testing.expectEqual(@as(?i64, 3), up.affected);
    up.deinit();

    try std.testing.expectError(error.Failed, conn.run(gpa, "SELECT boom", &.{}));
    try std.testing.expect(std.mem.indexOf(u8, conn.lastError(), "1064") != null);
    var again = try conn.run(gpa, "SELECT 1", &.{});
    again.deinit();
    conn.close();
    t.join();
    try std.testing.expectEqual(@as(?[]const u8, null), fake.failed);
}
