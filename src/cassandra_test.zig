//! The Cassandra driver against a server that speaks the native protocol
//! v4 from a thread of the test: STARTUP, PasswordAuthenticator, USE, the
//! schema tables, a SELECT that comes in two pages (uuid, list, a null),
//! an INSERT and an error.
const std = @import("std");
const cql = @import("cql_proto.zig");
const CassConn = @import("cassandra_driver.zig").CassConn;

const net = std.Io.net;

const Fake = struct {
    io: std.Io,
    server: net.Server,
    failed: ?[]const u8 = null,

    fn serve(f: *Fake) void {
        f.serveOne() catch |e| {
            if (f.failed == null) f.failed = @errorName(e);
        };
    }

    fn send(w: *std.Io.Writer, op: cql.Opcode, body: []const u8) !void {
        var h = cql.header(op, 0, body.len);
        h[0] = 0x84;
        try w.writeAll(&h);
        try w.writeAll(body);
        try w.flush();
    }

    /// A Rows result of varchar columns.
    fn rows(a: std.mem.Allocator, names: []const []const u8, values: []const []const u8) ![]const u8 {
        var b: cql.Body = .{};
        try b.int(a, 2);
        try b.int(a, 0x0001);
        try b.int(a, @intCast(names.len));
        try b.string(a, "system_schema");
        try b.string(a, "t");
        for (names) |n| {
            try b.string(a, n);
            try b.short(a, cql.Type.varchar);
        }
        try b.int(a, @intCast(values.len / names.len));
        for (values) |v| try b.bytes(a, v);
        return b.out.items;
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
        var arena: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
        defer arena.deinit();
        const a = arena.allocator();
        while (true) {
            const h = r.takeArray(cql.header_len) catch return;
            if (h[0] != 0x04) return error.BadVersion;
            const body = try a.alloc(u8, @intCast(std.mem.readInt(i32, h[5..9], .big)));
            try r.readSliceAll(body);
            var rd: cql.Reader = .{ .buf = body };
            switch (@as(cql.Opcode, @enumFromInt(h[4]))) {
                .startup => {
                    var b: cql.Body = .{};
                    try b.string(a, "org.apache.cassandra.auth.PasswordAuthenticator");
                    try send(w, .authenticate, b.out.items);
                },
                .auth_response => {
                    const tok = (try rd.bytes()) orelse return error.NoToken;
                    if (!std.mem.eql(u8, tok, "\x00app\x00secret")) return error.BadToken;
                    var b: cql.Body = .{};
                    try b.bytes(a, null);
                    try send(w, .auth_success, b.out.items);
                },
                .query => {
                    const q = try rd.take(@intCast(try rd.int()));
                    _ = try rd.short();
                    const flags = (try rd.take(1))[0];
                    try f.answer(w, a, q, flags);
                },
                else => return error.UnexpectedOpcode,
            }
        }
    }

    fn answer(f: *Fake, w: *std.Io.Writer, a: std.mem.Allocator, q: []const u8, flags: u8) !void {
        _ = f;
        if (std.mem.eql(u8, q, "USE \"shop\"")) {
            var b: cql.Body = .{};
            try b.int(a, 3);
            try b.string(a, "shop");
            return send(w, .result, b.out.items);
        }
        if (std.mem.startsWith(u8, q, "SELECT table_name FROM system_schema.tables WHERE keyspace_name = 'shop'"))
            return send(w, .result, try rows(a, &.{"table_name"}, &.{"users"}));
        if (std.mem.startsWith(u8, q, "SELECT keyspace_name"))
            return send(w, .result, try rows(a, &.{"keyspace_name"}, &.{ "system", "shop" }));
        if (std.mem.startsWith(u8, q, "SELECT column_name"))
            return send(w, .result, try rows(a, &.{ "column_name", "type", "kind", "position" }, &.{ "name", "text", "regular", "-1", "id", "uuid", "partition_key", "0" }));
        if (std.mem.eql(u8, q, "SELECT * FROM users")) {
            // Two pages; the first says more follow.
            const second = flags & 0x08 != 0;
            var b: cql.Body = .{};
            try b.int(a, 2);
            try b.int(a, 0x0001 | @as(i32, if (second) 0 else 0x0002));
            try b.int(a, 4);
            if (!second) try b.bytes(a, "page-2");
            try b.string(a, "shop");
            try b.string(a, "users");
            try b.string(a, "id");
            try b.short(a, cql.Type.uuid);
            try b.string(a, "name");
            try b.short(a, cql.Type.varchar);
            try b.string(a, "tags");
            try b.short(a, cql.Type.list);
            try b.short(a, cql.Type.varchar);
            try b.string(a, "age");
            try b.short(a, cql.Type.int);
            try b.int(a, 1);
            try b.bytes(a, &@as([16]u8, @splat(0xab)));
            try b.bytes(a, if (second) "Grace" else "Ada");
            try b.bytes(a, "\x00\x00\x00\x01\x00\x00\x00\x01x");
            try b.bytes(a, if (second) null else "\x00\x00\x00\x24");
            return send(w, .result, b.out.items);
        }
        if (std.mem.startsWith(u8, q, "INSERT INTO users (name) VALUES ('it''s')")) {
            var b: cql.Body = .{};
            try b.int(a, 1);
            return send(w, .result, b.out.items);
        }
        var b: cql.Body = .{};
        try b.int(a, 0x2000);
        try b.string(a, "line 1:0 no viable alternative at input 'nope'");
        return send(w, .@"error", b.out.items);
    }
};

test "cassandra driver against a fake server" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    const addr = try net.IpAddress.parse("127.0.0.1", 0);
    var fake: Fake = .{ .io = io, .server = try addr.listen(io, .{ .reuse_address = true }) };
    defer fake.server.deinit(io);
    const port = fake.server.socket.address.getPort();
    const t = try std.Thread.spawn(.{}, Fake.serve, .{&fake});

    var why: [256]u8 = undefined;
    var why_len: usize = 0;
    const conn = CassConn.open(gpa, io, .{ .host = "127.0.0.1", .port = port, .user = "app", .password = "secret", .keyspace = "shop" }, &why, &why_len) catch {
        t.join();
        std.debug.print("open failed: {s} / server: {?s}\n", .{ why[0..why_len], fake.failed });
        return error.TestUnexpectedResult;
    };
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const tables = try conn.tables(arena.allocator());
    try std.testing.expectEqual(@as(usize, 1), tables.len);
    try std.testing.expectEqualStrings("users", tables[0].name);
    const sch = try conn.schemas(arena.allocator());
    try std.testing.expectEqualStrings("shop", sch.current);
    try std.testing.expectEqualStrings("shop", sch.names[0]);
    const cols = try conn.columns(arena.allocator(), "users");
    try std.testing.expectEqualStrings("id", cols[0].name);
    try std.testing.expect(cols[0].primary_key);
    const ddl = (try conn.ddl(arena.allocator(), "users")).?;
    try std.testing.expect(std.mem.indexOf(u8, ddl, "PRIMARY KEY ((\"id\"))") != null);

    var rs = try conn.run(gpa, "SELECT * FROM users;", &.{});
    try std.testing.expectEqual(@as(usize, 2), rs.row_count);
    try std.testing.expectEqualStrings("abababab-abab-abab-abab-abababababab", rs.cell(0, 0).text);
    try std.testing.expectEqualStrings("Grace", rs.cell(1, 1).text);
    try std.testing.expectEqualStrings("['x']", rs.cell(0, 2).text);
    try std.testing.expectEqualStrings("36", rs.cell(0, 3).text);
    try std.testing.expect(rs.cell(1, 3).is_null);
    rs.deinit();

    var ins = try conn.run(gpa, "INSERT INTO users (name) VALUES (?)", &.{.{ .text = "it's" }});
    ins.deinit();
    try std.testing.expectError(error.Failed, conn.run(gpa, "nope", &.{}));
    try std.testing.expectEqualStrings("line 1:0 no viable alternative at input 'nope'", conn.lastError());
    conn.close();
    t.join();
    try std.testing.expectEqual(@as(?[]const u8, null), fake.failed);
}
