//! A SOCKS5 proxy on the way to the database: a local port that takes the
//! driver's connection and carries its bytes through the proxy, so no driver has
//! to know of it.
const std = @import("std");
const net = std.Io.net;

pub const Options = struct {
    proxy_host: []const u8,
    proxy_port: u16 = 1080,
    user: []const u8 = "",
    password: []const u8 = "",
    target_host: []const u8,
    target_port: u16,
};

/// SOCKS5's greeting, and the method it would use.
pub fn greeting(buf: []u8, with_login: bool) []const u8 {
    buf[0] = 5;
    if (with_login) {
        buf[1] = 2;
        buf[2] = 0;
        buf[3] = 2;
        return buf[0..4];
    }
    buf[1] = 1;
    buf[2] = 0;
    return buf[0..3];
}

/// The request to connect to `host` (by name, the proxy resolves it).
pub fn connectRequest(a: std.mem.Allocator, host: []const u8, port: u16) ![]const u8 {
    if (host.len == 0 or host.len > 255) return error.BadHost;
    const out = try a.alloc(u8, 7 + host.len);
    out[0] = 5;
    out[1] = 1;
    out[2] = 0;
    out[3] = 3;
    out[4] = @intCast(host.len);
    @memcpy(out[5..][0..host.len], host);
    std.mem.writeInt(u16, out[5 + host.len ..][0..2], port, .big);
    return out;
}

/// What the proxy's reply code means.
pub fn replyText(code: u8) []const u8 {
    return switch (code) {
        1 => "the proxy failed",
        2 => "the proxy's rules refuse this",
        3 => "the network can't be reached from the proxy",
        4 => "the host can't be reached from the proxy",
        5 => "the database refused the proxy's connection",
        6 => "the connection through the proxy timed out",
        else => "the proxy refused",
    };
}

/// Leads a connection through the proxy up to the database.
fn handshake(a: std.mem.Allocator, r: *std.Io.Reader, w: *std.Io.Writer, o: Options) !void {
    var buf: [4]u8 = undefined;
    try w.writeAll(greeting(&buf, o.user.len > 0));
    try w.flush();
    const choice = try r.takeArray(2);
    if (choice[0] != 5) return error.NotSocks;
    switch (choice[1]) {
        0 => {},
        2 => {
            if (o.user.len > 255 or o.password.len > 255) return error.BadLogin;
            try w.writeByte(1);
            try w.writeByte(@intCast(o.user.len));
            try w.writeAll(o.user);
            try w.writeByte(@intCast(o.password.len));
            try w.writeAll(o.password);
            try w.flush();
            const said = try r.takeArray(2);
            if (said[1] != 0) return error.BadLogin;
        },
        else => return error.NoMethod,
    }
    try w.writeAll(try connectRequest(a, o.target_host, o.target_port));
    try w.flush();
    const head = try r.takeArray(4);
    if (head[1] != 0) return error.Refused;
    switch (head[3]) {
        1 => _ = try r.take(4 + 2),
        4 => _ = try r.take(16 + 2),
        3 => {
            const n = try r.takeByte();
            _ = try r.take(@as(usize, n) + 2);
        },
        else => return error.NotSocks,
    }
}

/// Keeps a local port open while the session lasts.
pub const Forwarder = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    arena: std.heap.ArenaAllocator,
    options: Options,
    server: net.Server,
    local_port: u16,
    stopping: std.atomic.Value(bool) = .init(false),
    /// The accepting loop and each connection: the last to end frees it.
    refs: std.atomic.Value(usize) = .init(1),

    fn release(f: *Forwarder) void {
        if (f.refs.fetchSub(1, .acq_rel) != 1) return;
        const gpa = f.gpa;
        f.arena.deinit();
        gpa.destroy(f);
    }

    pub fn start(gpa: std.mem.Allocator, io: std.Io, o: Options) !*Forwarder {
        const f = try gpa.create(Forwarder);
        errdefer gpa.destroy(f);
        const addr = try net.IpAddress.parse("127.0.0.1", 0);
        var server = try addr.listen(io, .{});
        errdefer server.deinit(io);
        f.* = .{ .gpa = gpa, .io = io, .arena = .init(gpa), .options = o, .server = server, .local_port = server.socket.address.getPort() };
        const a = f.arena.allocator();
        f.options.proxy_host = try a.dupe(u8, o.proxy_host);
        f.options.user = try a.dupe(u8, o.user);
        f.options.password = try a.dupe(u8, o.password);
        f.options.target_host = try a.dupe(u8, o.target_host);
        const t = try std.Thread.spawn(.{}, loop, .{f});
        t.detach();
        return f;
    }

    /// Stops taking connections. The thread frees the forwarder when it ends.
    pub fn stop(f: *Forwarder) void {
        // The loop may free it from here on.
        const io = f.io;
        const port = f.local_port;
        f.stopping.store(true, .release);
        // Wakes the accept with a connection of its own.
        const addr = net.IpAddress.parse("127.0.0.1", port) catch return;
        if (addr.connect(io, .{ .mode = .stream })) |s| s.close(io) else |_| {}
    }

    fn loop(f: *Forwarder) void {
        while (!f.stopping.load(.acquire)) {
            const stream = f.server.accept(f.io) catch break;
            if (f.stopping.load(.acquire)) {
                stream.close(f.io);
                break;
            }
            _ = f.refs.fetchAdd(1, .acq_rel);
            const t = std.Thread.spawn(.{}, serve, .{ f, stream }) catch {
                f.release();
                stream.close(f.io);
                continue;
            };
            t.detach();
        }
        f.server.deinit(f.io);
        f.release();
    }
};

/// One connection: through the proxy, then bytes both ways until either ends.
fn serve(f: *Forwarder, local: net.Stream) void {
    defer f.release();
    const io = f.io;
    const options = f.options;
    var arena: std.heap.ArenaAllocator = .init(f.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const name = net.HostName.init(options.proxy_host) catch return local.close(io);
    const remote = name.connect(io, options.proxy_port, .{ .mode = .stream }) catch return local.close(io);
    var rbuf: [4096]u8 = undefined;
    var wbuf: [1024]u8 = undefined;
    var rr = remote.reader(io, &rbuf);
    var rw = remote.writer(io, &wbuf);
    handshake(a, &rr.interface, &rw.interface, options) catch {
        remote.close(io);
        local.close(io);
        return;
    };
    // What the proxy's reply brought along goes first.
    const pump = std.Thread.spawn(.{}, carry, .{ io, local, remote, &rr.interface }) catch {
        remote.close(io);
        local.close(io);
        return;
    };
    var from_local: [16 * 1024]u8 = undefined;
    var lr = local.reader(io, &from_local);
    while (true) {
        const got = lr.interface.peekGreedy(1) catch break;
        rw.interface.writeAll(got) catch break;
        rw.interface.flush() catch break;
        lr.interface.toss(got.len);
    }
    remote.shutdown(io, .both) catch {};
    local.shutdown(io, .both) catch {};
    pump.join();
    remote.close(io);
    local.close(io);
}

fn carry(io: std.Io, local: net.Stream, remote: net.Stream, from: *std.Io.Reader) void {
    var buf: [1024]u8 = undefined;
    var lw = local.writer(io, &buf);
    while (true) {
        const got = from.peekGreedy(1) catch break;
        lw.interface.writeAll(got) catch break;
        lw.interface.flush() catch break;
        from.toss(got.len);
    }
    local.shutdown(io, .both) catch {};
    remote.shutdown(io, .both) catch {};
}

test "requests are as RFC 1928 has them" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const req = try connectRequest(arena.allocator(), "db.lan", 5432);
    try std.testing.expectEqualSlices(u8, &.{ 5, 1, 0, 3, 6, 'd', 'b', '.', 'l', 'a', 'n', 0x15, 0x38 }, req);
    var buf: [4]u8 = undefined;
    try std.testing.expectEqualSlices(u8, &.{ 5, 1, 0 }, greeting(&buf, false));
    try std.testing.expectEqualSlices(u8, &.{ 5, 2, 0, 2 }, greeting(&buf, true));
    try std.testing.expectError(error.BadHost, connectRequest(arena.allocator(), "", 1));
}

const FakeProxy = struct {
    server: net.Server,
    target_port: u16,
    login: bool,
    saw_host: [16]u8 = undefined,
    saw_len: usize = 0,
    saw_login: bool = false,

    /// One client: a SOCKS5 proxy that echoes what follows the handshake.
    fn run(p: *FakeProxy) void {
        const io = std.testing.io;
        const s = p.server.accept(io) catch return;
        defer s.close(io);
        var rb: [1024]u8 = undefined;
        var wb: [1024]u8 = undefined;
        var rs = s.reader(io, &rb);
        var ws = s.writer(io, &wb);
        const r = &rs.interface;
        const w = &ws.interface;
        const head = r.takeArray(2) catch return;
        _ = r.take(head[1]) catch return;
        w.writeAll(&.{ 5, if (p.login) @as(u8, 2) else 0 }) catch return;
        w.flush() catch return;
        if (p.login) {
            _ = r.takeByte() catch return;
            const un = r.takeByte() catch return;
            const user = r.take(un) catch return;
            p.saw_login = std.mem.eql(u8, user, "me");
            const pn = r.takeByte() catch return;
            const pass = r.take(pn) catch return;
            p.saw_login = p.saw_login and std.mem.eql(u8, pass, "pw");
            w.writeAll(&.{ 1, 0 }) catch return;
            w.flush() catch return;
        }
        const req = r.takeArray(5) catch return;
        const host = r.take(req[4]) catch return;
        p.saw_len = @min(host.len, p.saw_host.len);
        @memcpy(p.saw_host[0..p.saw_len], host[0..p.saw_len]);
        _ = r.take(2) catch return;
        w.writeAll(&.{ 5, 0, 0, 1, 0, 0, 0, 0, 0, 0 }) catch return;
        w.flush() catch return;
        while (true) {
            const got = r.peekGreedy(1) catch return;
            w.writeAll(got) catch return;
            w.flush() catch return;
            r.toss(got.len);
        }
    }
};

test "bytes go through a proxy, with a login" {
    const io = std.testing.io;
    // A connection's thread can end after the test: not the testing allocator.
    const gpa = std.heap.smp_allocator;
    const addr = try net.IpAddress.parse("127.0.0.1", 0);
    var fake: FakeProxy = .{ .server = try addr.listen(io, .{}), .target_port = 5432, .login = true };
    defer fake.server.deinit(io);
    const thread = try std.Thread.spawn(.{}, FakeProxy.run, .{&fake});
    const f = try Forwarder.start(gpa, io, .{ .proxy_host = "127.0.0.1", .proxy_port = fake.server.socket.address.getPort(), .user = "me", .password = "pw", .target_host = "db.lan", .target_port = 5432 });
    const local = try net.IpAddress.parse("127.0.0.1", f.local_port);
    const s = try local.connect(io, .{ .mode = .stream });
    var rb: [64]u8 = undefined;
    var wb: [64]u8 = undefined;
    var rs = s.reader(io, &rb);
    var ws = s.writer(io, &wb);
    try ws.interface.writeAll("ping");
    try ws.interface.flush();
    try std.testing.expectEqualStrings("ping", try rs.interface.take(4));
    s.close(io);
    thread.join();
    f.stop();
    try std.testing.expect(fake.saw_login);
    try std.testing.expectEqualStrings("db.lan", fake.saw_host[0..fake.saw_len]);
}
