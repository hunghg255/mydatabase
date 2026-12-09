//! The SeaweedFS driver against a filer played by a thread of the test: a
//! folder listed over two pages, a file's text, a file that isn't there, a
//! move, a removal, a folder made, and the login's header.
const std = @import("std");
const SeaweedConn = @import("seaweed_driver.zig").SeaweedConn;

const net = std.Io.net;
const testing = std.testing;

const Fake = struct {
    io: std.Io,
    server: net.Server,
    seen: std.ArrayList(u8) = .empty,
    refused: usize = 0,

    fn serve(f: *Fake) void {
        // Each request comes on a connection of its own.
        while (f.one() catch true) {}
    }

    fn one(f: *Fake) !bool {
        var stream = try f.server.accept(f.io);
        defer stream.close(f.io);
        var rb: [8192]u8 = undefined;
        var wb: [8192]u8 = undefined;
        var sr = stream.reader(f.io, &rb);
        var sw = stream.writer(f.io, &wb);
        var http: std.http.Server = .init(&sr.interface, &sw.interface);
        var req = try http.receiveHead();
        // Reading a body ends the head's text: copy what is kept.
        var tb: [512]u8 = undefined;
        const target = try std.fmt.bufPrint(&tb, "{s}", .{req.head.target});
        if (std.mem.eql(u8, target, "/stop")) return false;
        const method = req.head.method;
        try f.seen.print(testing.allocator, "{s} {s}\n", .{ @tagName(method), target });
        var authorized = false;
        var it = req.iterateHeaders();
        while (it.next()) |h| if (std.ascii.eqlIgnoreCase(h.name, "authorization")) {
            authorized = std.mem.eql(u8, h.value, "Bearer token");
        };
        if (!authorized) f.refused += 1;
        var status: std.http.Status = .ok;
        const body: []const u8 = if (!authorized) blk: {
            status = .unauthorized;
            break :blk "";
        } else if (method != .GET)
            ""
        else if (std.mem.eql(u8, target, "/?limit=1") or std.mem.eql(u8, target, "/a%20b/?limit=1"))
            \\{"Path":"/","Entries":null,"ShouldDisplayLoadMore":false,"LastFileName":""}
        else if (std.mem.indexOf(u8, target, "lastFileName=docs") != null)
            \\{"Path":"/","Entries":[{"FullPath":"/note.txt","Mode":432,"Mime":"text/plain","Mtime":"2026-01-02T03:04:05.6Z","FileSize":5}],"ShouldDisplayLoadMore":false,"LastFileName":"note.txt"}
        else if (std.mem.startsWith(u8, target, "/?limit="))
            \\{"Path":"/","Entries":[{"FullPath":"/docs","Mode":2147484152}],"ShouldDisplayLoadMore":true,"LastFileName":"docs"}
        else if (std.mem.eql(u8, target, "/note.txt?metadata=true"))
            \\{"FullPath":"/note.txt","Mode":432,"FileSize":5,"Md5":null}
        else if (std.mem.eql(u8, target, "/note.txt"))
            "hello"
        else blk: {
            status = .not_found;
            break :blk "";
        };
        try req.respond(body, .{ .status = status, .keep_alive = false });
        return true;
    }
};

fn stop(io: std.Io, port: u16) void {
    const addr = net.IpAddress.parse("127.0.0.1", port) catch return;
    var stream = addr.connect(io, .{ .mode = .stream }) catch return;
    defer stream.close(io);
    var wb: [64]u8 = undefined;
    var w = stream.writer(io, &wb);
    w.interface.writeAll("GET /stop HTTP/1.1\r\n\r\n") catch return;
    w.interface.flush() catch return;
}

test "seaweedfs driver against a fake filer" {
    const io = testing.io;
    const gpa = testing.allocator;
    const addr = try net.IpAddress.parse("127.0.0.1", 0);
    var fake: Fake = .{ .io = io, .server = try addr.listen(io, .{ .reuse_address = true }) };
    defer fake.server.deinit(io);
    defer fake.seen.deinit(gpa);
    const port = fake.server.socket.address.getPort();
    const t = try std.Thread.spawn(.{}, Fake.serve, .{&fake});
    defer t.join();
    defer stop(io, port);

    var why: [256]u8 = undefined;
    var why_len: usize = 0;
    try testing.expectError(error.Failed, SeaweedConn.open(gpa, io, .{ .host = "127.0.0.1", .port = port }, &why, &why_len));
    try testing.expect(std.mem.indexOf(u8, why[0..why_len], "refused the login") != null);

    const conn = SeaweedConn.open(gpa, io, .{ .host = "127.0.0.1", .port = port, .password = "token" }, &why, &why_len) catch {
        std.debug.print("open failed: {s}\n", .{why[0..why_len]});
        return error.TestUnexpectedResult;
    };
    defer conn.close();

    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const files = try conn.tables(arena.allocator());
    try testing.expectEqual(@as(usize, 2), files.len);
    try testing.expectEqualStrings("docs/", files[0].name);
    try testing.expectEqualStrings("note.txt", files[1].name);
    const folders = try conn.schemas(arena.allocator());
    try testing.expectEqual(@as(usize, 2), folders.names.len);
    try testing.expectEqualStrings("/docs", folders.names[1]);

    var l = try conn.run(gpa, "ls /", &.{});
    defer l.deinit();
    try testing.expectEqual(@as(usize, 2), l.row_count);
    try testing.expectEqualStrings("folder", l.cell(0, 1).text);
    try testing.expectEqualStrings("5", l.cell(1, 2).text);
    try testing.expectEqualStrings("2026-01-02 03:04:05", l.cell(1, 4).text);

    var c = try conn.run(gpa, "cat note.txt", &.{});
    defer c.deinit();
    try testing.expectEqualStrings("hello", c.cell(0, 0).text);

    try testing.expectError(error.Failed, conn.run(gpa, "cat /missing", &.{}));
    try testing.expectEqualStrings("/missing isn't there", conn.lastError());
    try testing.expectError(error.Failed, conn.run(gpa, "mv /x /note.txt", &.{}));
    try testing.expectError(error.Failed, conn.run(gpa, "rm -r /", &.{}));

    try conn.useSchema("/a b");
    inline for (.{ "mkdir new", "mv /note.txt moved.txt", "rm -r /note.txt" }) |line| {
        var r = try conn.run(gpa, line, &.{});
        r.deinit();
    }
    for ([_][]const u8{
        "POST /a%20b/new/\n",
        "POST /a%20b/moved.txt?mv.from=%2Fnote.txt\n",
        "DELETE /note.txt?recursive=true\n",
    }) |want| try testing.expect(std.mem.indexOf(u8, fake.seen.items, want) != null);
    try testing.expectEqual(@as(usize, 1), fake.refused);
}
