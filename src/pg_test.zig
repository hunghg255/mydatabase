//! The PostgreSQL driver against a server that speaks the protocol from a
//! thread of the test: startup, SCRAM-SHA-256 (the server checks the
//! client's proof and signs back), a query with rows and a NULL, a command
//! with a row count, and an error; then the schema readers' failures don't
//! break the connection.
const std = @import("std");
const driver = @import("driver.zig");
const proto = @import("pg_proto.zig");
const PgConn = @import("pg_driver.zig").PgConn;

const net = std.Io.net;
const Sha256 = std.crypto.hash.sha2.Sha256;
const HmacSha256 = proto.HmacSha256;
const password = "secret";
const salt = "0123456789abcdef";

const Fake = struct {
    io: std.Io,
    server: net.Server,
    failed: ?[]const u8 = null,
    queries: usize = 0,

    fn fail(f: *Fake, why: []const u8) void {
        if (f.failed == null) f.failed = why;
    }

    fn serve(f: *Fake) void {
        f.serveOne() catch |e| f.fail(@errorName(e));
    }

    fn serveOne(f: *Fake) !void {
        const io = f.io;
        var stream = try f.server.accept(io);
        defer stream.close(io);
        var rb: [8192]u8 = undefined;
        var wb: [8192]u8 = undefined;
        var sr = stream.reader(io, &rb);
        var sw = stream.writer(io, &wb);
        const r = &sr.interface;
        const w = &sw.interface;
        var gpa_state: std.heap.DebugAllocator(.{}) = .init;
        defer _ = gpa_state.deinit();
        const gpa = gpa_state.allocator();
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const a = arena.allocator();

        // An SSLRequest first (the driver prefers TLS): answer N, then the
        // startup: a length and the protocol, then parameters.
        var len = try r.takeInt(u32, .big);
        const code = try r.takeInt(u32, .big);
        if (len == 8 and code == 80877103) {
            try w.writeAll("N");
            try w.flush();
            len = try r.takeInt(u32, .big);
            _ = try r.take(len - 4);
        } else _ = try r.take(len - 8);
        var out: proto.Builder = .{};
        defer out.deinit(gpa);

        try out.begin(gpa, 'R');
        try out.int32(gpa, 10);
        try out.cstr(gpa, "SCRAM-SHA-256");
        try out.buf.append(gpa, 0);
        out.finish();
        try w.writeAll(out.buf.items);
        try w.flush();

        // SASLInitialResponse: the mechanism and the client-first-message.
        var msg = try readMsg(r, a);
        if (msg.kind != 'p') return f.fail("expected SASLInitialResponse");
        var p: proto.Payload = .{ .data = msg.data };
        _ = try p.cstr();
        const n: usize = @intCast(try p.int32());
        const client_first = try p.take(n);
        if (!std.mem.startsWith(u8, client_first, "n,,n=,r=")) return f.fail("client-first framing");
        const bare = client_first[3..];
        const cnonce = client_first[8..];
        var salt_b64: [24]u8 = undefined;
        _ = std.base64.standard.Encoder.encode(&salt_b64, salt);
        const server_first = try std.fmt.allocPrint(a, "r={s}SRV,s={s},i=4096", .{ cnonce, salt_b64 });
        out.reset();
        try out.begin(gpa, 'R');
        try out.int32(gpa, 11);
        try out.bytes(gpa, server_first);
        out.finish();
        try w.writeAll(out.buf.items);
        try w.flush();

        // The client-final-message: check its proof.
        msg = try readMsg(r, a);
        const final = msg.data;
        const pi = std.mem.indexOf(u8, final, ",p=") orelse return f.fail("no proof");
        const without_proof = final[0..pi];
        var proof: [32]u8 = undefined;
        try std.base64.standard.Decoder.decode(&proof, final[pi + 3 ..]);
        var salted: [32]u8 = undefined;
        try std.crypto.pwhash.pbkdf2(&salted, password, salt, 4096, HmacSha256);
        var client_key: [32]u8 = undefined;
        HmacSha256.create(&client_key, "Client Key", &salted);
        var stored: [32]u8 = undefined;
        Sha256.hash(&client_key, &stored, .{});
        const auth = try std.fmt.allocPrint(a, "{s},{s},{s}", .{ bare, server_first, without_proof });
        var sig: [32]u8 = undefined;
        HmacSha256.create(&sig, auth, &stored);
        var recovered: [32]u8 = undefined;
        for (&recovered, proof, sig) |*x, pr, sg| x.* = pr ^ sg;
        var check: [32]u8 = undefined;
        Sha256.hash(&recovered, &check, .{});
        if (!std.mem.eql(u8, &check, &stored)) return f.fail("bad proof");
        var server_key: [32]u8 = undefined;
        HmacSha256.create(&server_key, "Server Key", &salted);
        var server_sig: [32]u8 = undefined;
        HmacSha256.create(&server_sig, auth, &server_key);
        var sig_b64: [44]u8 = undefined;
        _ = std.base64.standard.Encoder.encode(&sig_b64, &server_sig);

        out.reset();
        try out.begin(gpa, 'R');
        try out.int32(gpa, 12);
        try out.bytes(gpa, "v=");
        try out.bytes(gpa, &sig_b64);
        out.finish();
        try out.begin(gpa, 'R');
        try out.int32(gpa, 0);
        out.finish();
        try out.begin(gpa, 'S');
        try out.cstr(gpa, "server_version");
        try out.cstr(gpa, "17.0");
        out.finish();
        try out.begin(gpa, 'K');
        try out.int32(gpa, 42);
        try out.int32(gpa, 7);
        out.finish();
        try ready(&out, gpa);
        try w.writeAll(out.buf.items);
        try w.flush();

        // Statements: Parse, Bind, Describe, Execute, Sync.
        var sql: []const u8 = "";
        while (true) {
            msg = readMsg(r, a) catch return;
            switch (msg.kind) {
                'X' => return,
                'P' => {
                    var q: proto.Payload = .{ .data = msg.data };
                    _ = try q.cstr();
                    sql = try a.dupe(u8, try q.cstr());
                },
                'S' => {
                    // A server that goes away mid-session.
                    if (std.mem.indexOf(u8, sql, "die") != null) return;
                    f.queries += 1;
                    out.reset();
                    try respond(&out, gpa, sql);
                    try w.writeAll(out.buf.items);
                    try w.flush();
                },
                else => {},
            }
        }
    }

    fn ready(out: *proto.Builder, gpa: std.mem.Allocator) !void {
        try out.begin(gpa, 'Z');
        try out.bytes(gpa, "I");
        out.finish();
    }

    fn respond(out: *proto.Builder, gpa: std.mem.Allocator, sql: []const u8) !void {
        if (std.mem.indexOf(u8, sql, "boom") != null) {
            try out.begin(gpa, 'E');
            try out.bytes(gpa, "S");
            try out.cstr(gpa, "ERROR");
            try out.bytes(gpa, "C");
            try out.cstr(gpa, "42601");
            try out.bytes(gpa, "M");
            try out.cstr(gpa, "syntax error at or near \"boom\"");
            try out.buf.append(gpa, 0);
            out.finish();
            return ready(out, gpa);
        }
        try out.begin(gpa, '1');
        out.finish();
        try out.begin(gpa, '2');
        out.finish();
        if (std.mem.startsWith(u8, sql, "UPDATE")) {
            try out.begin(gpa, 'n');
            out.finish();
            try out.begin(gpa, 'C');
            try out.cstr(gpa, "UPDATE 3");
            out.finish();
            return ready(out, gpa);
        }
        try out.begin(gpa, 'T');
        try out.int16(gpa, 2);
        inline for (.{ .{ "id", 23 }, .{ "name", 25 } }) |col| {
            try out.cstr(gpa, col[0]);
            try out.int32(gpa, 0);
            try out.int16(gpa, 0);
            try out.int32(gpa, col[1]);
            try out.int16(gpa, -1);
            try out.int32(gpa, -1);
            try out.int16(gpa, 0);
        }
        out.finish();
        for ([_]?[]const u8{ "Ada", null }, 1..) |name, id| {
            try out.begin(gpa, 'D');
            try out.int16(gpa, 2);
            var buf: [8]u8 = undefined;
            const ids = std.fmt.bufPrint(&buf, "{d}", .{id}) catch unreachable;
            try out.int32(gpa, @intCast(ids.len));
            try out.bytes(gpa, ids);
            if (name) |nm| {
                try out.int32(gpa, @intCast(nm.len));
                try out.bytes(gpa, nm);
            } else try out.int32(gpa, -1);
            out.finish();
        }
        try out.begin(gpa, 'C');
        try out.cstr(gpa, "SELECT 2");
        out.finish();
        try ready(out, gpa);
    }
};

const Msg = struct { kind: u8, data: []const u8 };

fn readMsg(r: *std.Io.Reader, a: std.mem.Allocator) !Msg {
    const kind = try r.takeByte();
    const len = try r.takeInt(u32, .big);
    const data = try a.alloc(u8, len - 4);
    try r.readSliceAll(data);
    return .{ .kind = kind, .data = data };
}

test "postgres driver against a fake server" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    const addr = try net.IpAddress.parse("127.0.0.1", 0);
    var fake: Fake = .{ .io = io, .server = try addr.listen(io, .{ .reuse_address = true }) };
    defer fake.server.deinit(io);
    const port = fake.server.socket.address.getPort();
    const t = try std.Thread.spawn(.{}, Fake.serve, .{&fake});

    var why: [512]u8 = undefined;
    var why_len: usize = 0;
    const conn = PgConn.open(gpa, io, .{ .host = "127.0.0.1", .port = port, .user = "", .password = password, .database = "app" }, &why, &why_len) catch {
        t.join();
        std.debug.print("open failed: {s} / server: {?s}\n", .{ why[0..why_len], fake.failed });
        return error.TestUnexpectedResult;
    };

    var rs = try conn.run(gpa, "SELECT id, name FROM people WHERE id > $1", &.{.{ .integer = 0 }});
    try std.testing.expectEqual(@as(usize, 2), rs.row_count);
    try std.testing.expectEqualStrings("name", rs.columns[1]);
    try std.testing.expectEqualStrings("Ada", rs.cell(0, 1).text);
    try std.testing.expect(rs.cell(0, 0).number);
    try std.testing.expect(rs.cell(1, 1).is_null);
    rs.deinit();

    var up = try conn.run(gpa, "UPDATE people SET name = $1", &.{.{ .text = "x" }});
    try std.testing.expectEqual(@as(?i64, 3), up.affected);
    up.deinit();

    try std.testing.expectError(error.Failed, conn.run(gpa, "SELECT boom", &.{}));
    try std.testing.expect(std.mem.indexOf(u8, conn.lastError(), "42601") != null);

    // The connection still works after an error.
    var again = try conn.run(gpa, "SELECT 1", &.{});
    again.deinit();
    try std.testing.expect(conn.alive());
    // Then the server goes: the connection says it was lost.
    try std.testing.expectError(error.Failed, conn.run(gpa, "SELECT die", &.{}));
    try std.testing.expect(!conn.alive());
    conn.close();
    t.join();
    try std.testing.expectEqual(@as(?[]const u8, null), fake.failed);
    try std.testing.expectEqual(@as(usize, 4), fake.queries);
}
