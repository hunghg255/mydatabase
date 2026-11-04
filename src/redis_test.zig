//! The Redis driver against a server that speaks RESP from a thread of the
//! test: PING, SCAN for the key list, HGETALL laid out as fields and
//! values, a missing key, an integer reply and an error.
const std = @import("std");
const RedisConn = @import("redis_driver.zig").RedisConn;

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

    fn serveOne(f: *Fake) !void {
        const io = f.io;
        var stream = try f.server.accept(io);
        defer stream.close(io);
        var rb: [4096]u8 = undefined;
        var wb: [4096]u8 = undefined;
        var sr = stream.reader(io, &rb);
        var sw = stream.writer(io, &wb);
        const r = &sr.interface;
        const w = &sw.interface;
        var arena: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
        defer arena.deinit();
        const a = arena.allocator();
        while (true) {
            // *N then N bulk strings.
            const head = r.takeDelimiterInclusive('\n') catch return;
            if (head.len < 2 or head[0] != '*') return error.NotAnArray;
            const n = try std.fmt.parseInt(usize, std.mem.trimEnd(u8, head[1..], "\r\n"), 10);
            const args = try a.alloc([]u8, n);
            for (args) |*arg| {
                const len_line = try r.takeDelimiterInclusive('\n');
                const len = try std.fmt.parseInt(usize, std.mem.trimEnd(u8, len_line[1..], "\r\n"), 10);
                arg.* = try a.alloc(u8, len);
                try r.readSliceAll(arg.*);
                _ = try r.take(2);
            }
            const cmd = args[0];
            if (std.ascii.eqlIgnoreCase(cmd, "PING")) {
                try w.writeAll("+PONG\r\n");
            } else if (std.ascii.eqlIgnoreCase(cmd, "SCAN")) {
                try w.writeAll("*2\r\n$1\r\n0\r\n*2\r\n$6\r\nuser:1\r\n$4\r\nhits\r\n");
            } else if (std.ascii.eqlIgnoreCase(cmd, "HGETALL")) {
                try w.writeAll("*4\r\n$4\r\nname\r\n$3\r\nAda\r\n$4\r\ncity\r\n$5\r\nHanoi\r\n");
            } else if (std.ascii.eqlIgnoreCase(cmd, "GET")) {
                try w.writeAll("$-1\r\n");
            } else if (std.ascii.eqlIgnoreCase(cmd, "INCR")) {
                try w.writeAll(":42\r\n");
            } else try w.writeAll("-ERR unknown command\r\n");
            try w.flush();
        }
    }
};

test "redis driver against a fake server" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    const addr = try net.IpAddress.parse("127.0.0.1", 0);
    var fake: Fake = .{ .io = io, .server = try addr.listen(io, .{ .reuse_address = true }) };
    defer fake.server.deinit(io);
    const port = fake.server.socket.address.getPort();
    const t = try std.Thread.spawn(.{}, Fake.serve, .{&fake});

    var why: [256]u8 = undefined;
    var why_len: usize = 0;
    const conn = RedisConn.open(gpa, io, .{ .host = "127.0.0.1", .port = port }, &why, &why_len) catch {
        t.join();
        std.debug.print("open failed: {s} / server: {?s}\n", .{ why[0..why_len], fake.failed });
        return error.TestUnexpectedResult;
    };

    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const keys = try conn.tables(arena.allocator());
    try std.testing.expectEqual(@as(usize, 2), keys.len);
    try std.testing.expectEqualStrings("hits", keys[0].name); // sorted

    var h = try conn.run(gpa, "HGETALL ?", &.{.{ .text = "user:1" }});
    try std.testing.expectEqualStrings("field", h.columns[0]);
    try std.testing.expectEqual(@as(usize, 2), h.row_count);
    try std.testing.expectEqualStrings("Hanoi", h.cell(1, 1).text);
    h.deinit();

    var g = try conn.run(gpa, "GET missing", &.{});
    try std.testing.expect(g.cell(0, 0).is_null);
    g.deinit();

    var n = try conn.run(gpa, "INCR hits", &.{});
    try std.testing.expectEqualStrings("42", n.cell(0, 0).text);
    n.deinit();

    try std.testing.expectError(error.Failed, conn.run(gpa, "NOPE", &.{}));
    try std.testing.expectEqualStrings("ERR unknown command", conn.lastError());
    conn.close();
    t.join();
    try std.testing.expectEqual(@as(?[]const u8, null), fake.failed);
}
