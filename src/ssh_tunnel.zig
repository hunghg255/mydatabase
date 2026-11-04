//! SSH tunnels through the system's OpenSSH client, as TablePro does: an
//! `ssh -N -L` to the database's host and port from a free local port,
//! with the user's agent or key (BatchMode: no prompts) and ~/.ssh/config
//! filling what is left empty. The connection then goes to the local port.
const std = @import("std");
const builtin = @import("builtin");
const net = std.Io.net;
const Forwarder = @import("socks_tunnel.zig").Forwarder;

/// The program's environment: what children inherit, plus what they're given.
pub var environ: ?*const std.process.Environ.Map = null;

/// The variable that makes this program print a password for ssh and leave.
pub const askpass_variable = "MYDATABASE_ASKPASS";

/// The words of a command, with double quotes keeping spaces in.
pub fn splitCommand(a: std.mem.Allocator, line: []const u8) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var word: std.ArrayList(u8) = .empty;
    var quoted = false;
    var any = false;
    for (line) |ch| {
        if (ch == '"') {
            quoted = !quoted;
            any = true;
        } else if (!quoted and (ch == ' ' or ch == '\t')) {
            if (any) {
                try out.append(a, try word.toOwnedSlice(a));
                any = false;
            }
        } else {
            try word.append(a, ch);
            any = true;
        }
    }
    if (any) try out.append(a, try word.toOwnedSlice(a));
    return out.items;
}

pub const Options = struct {
    host: []const u8,
    port: u16 = 22,
    user: []const u8 = "",
    /// A private key file; empty for the agent's keys or ssh_config's.
    key: []const u8 = "",
    /// Given to ssh through its askpass; empty for a key or the agent.
    password: []const u8 = "",
    /// Where the database is, seen from the SSH host.
    target_host: []const u8,
    target_port: u16,
};

pub const Tunnel = struct {
    child: ?std.process.Child = null,
    forwarder: ?*Forwarder = null,
    local_port: u16,

    /// Runs `command` (with {port} as a free local port) and waits for the port.
    pub fn startCommand(gpa: std.mem.Allocator, io: std.Io, command: []const u8, timeout_ms: i64, why: *[]const u8) !Tunnel {
        const port = freePort(io) catch {
            why.* = "No free local port for the tunnel";
            return error.TunnelFailed;
        };
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const a = arena.allocator();
        var buf: [8]u8 = undefined;
        const filled = try std.mem.replaceOwned(u8, a, command, "{port}", std.fmt.bufPrint(&buf, "{d}", .{port}) catch "");
        const argv = try splitCommand(a, filled);
        if (argv.len == 0) {
            why.* = "The tunnel command is empty";
            return error.TunnelFailed;
        }
        var child = std.process.spawn(io, .{ .argv = argv, .stdin = .ignore, .stdout = .ignore, .stderr = .ignore, .create_no_window = true }) catch {
            why.* = "Couldn't run the tunnel command";
            return error.TunnelFailed;
        };
        if (waitFor(io, port, timeout_ms)) return .{ .child = child, .local_port = port };
        child.kill(io);
        why.* = "The tunnel command didn't listen on {port} in time";
        return error.TunnelFailed;
    }

    /// Starts the tunnel and waits (up to `timeout_ms`) until its local
    /// port takes connections. On `error.TunnelFailed`, `why` says why.
    pub fn start(gpa: std.mem.Allocator, io: std.Io, o: Options, timeout_ms: i64, why: *[]const u8) !Tunnel {
        const port = freePort(io) catch {
            why.* = "No free local port for the tunnel";
            return error.TunnelFailed;
        };
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const a = arena.allocator();
        var argv: std.ArrayList([]const u8) = .empty;
        try argv.appendSlice(a, &.{ if (builtin.os.tag == .windows) "ssh.exe" else "ssh", "-N", "-T" });
        try argv.appendSlice(a, &.{ "-L", try std.fmt.allocPrint(a, "127.0.0.1:{d}:{s}:{d}", .{ port, o.target_host, o.target_port }) });
        try argv.appendSlice(a, &.{ "-p", try std.fmt.allocPrint(a, "{d}", .{o.port}) });
        // With a password ssh asks this program for it; else it mustn't ask.
        const with_password = o.password.len > 0;
        if (!with_password) try argv.appendSlice(a, &.{ "-o", "BatchMode=yes" });
        try argv.appendSlice(a, &.{ "-o", "ExitOnForwardFailure=yes", "-o", "ServerAliveInterval=30", "-o", "StrictHostKeyChecking=accept-new" });
        if (o.key.len > 0) try argv.appendSlice(a, &.{ "-i", o.key });
        try argv.append(a, if (o.user.len > 0) try std.fmt.allocPrint(a, "{s}@{s}", .{ o.user, o.host }) else o.host);

        var env: ?std.process.Environ.Map = null;
        if (with_password) {
            const parent = environ orelse {
                why.* = "The environment isn't known, so ssh can't be given the password";
                return error.TunnelFailed;
            };
            var map = try parent.clone(a);
            try map.put("SSH_ASKPASS", try std.process.executablePathAlloc(io, a));
            try map.put("SSH_ASKPASS_REQUIRE", "force");
            if (map.get("DISPLAY") == null) try map.put("DISPLAY", ":0");
            try map.put(askpass_variable, o.password);
            env = map;
        }
        var child = std.process.spawn(io, .{
            .argv = argv.items,
            .stdin = .ignore,
            .stdout = .ignore,
            .stderr = .ignore,
            .create_no_window = true,
            .environ_map = if (env) |*m| m else null,
        }) catch {
            why.* = "Couldn't run ssh: is OpenSSH installed?";
            return error.TunnelFailed;
        };
        if (waitFor(io, port, timeout_ms)) return .{ .child = child, .local_port = port };
        child.kill(io);
        why.* = "The SSH tunnel didn't open: check the host, the user, and the password, key or agent";
        return error.TunnelFailed;
    }

    pub fn stop(t: *Tunnel, io: std.Io) void {
        if (t.child) |*c| c.kill(io);
        if (t.forwarder) |f| f.stop();
    }
};

/// Waits until something listens on the port.
fn waitFor(io: std.Io, port: u16, timeout_ms: i64) bool {
    const started = std.Io.Timestamp.now(io, .awake);
    while (started.untilNow(io, .awake).toMilliseconds() < timeout_ms) {
        const addr = net.IpAddress.parse("127.0.0.1", port) catch return false;
        if (addr.connect(io, .{ .mode = .stream })) |s| {
            s.close(io);
            return true;
        } else |_| {}
        std.Io.sleep(io, .fromMilliseconds(150), .awake) catch {};
    }
    return false;
}

/// A port nothing listens on now (the OS's choice).
fn freePort(io: std.Io) !u16 {
    const addr = try net.IpAddress.parse("127.0.0.1", 0);
    var server = try addr.listen(io, .{});
    defer server.deinit(io);
    return server.socket.address.getPort();
}

test "a command's words" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const words = try splitCommand(arena.allocator(), "\"C:\\Program Files\\x.exe\"  --url 127.0.0.1:{port} \"\"");
    try std.testing.expectEqual(@as(usize, 4), words.len);
    try std.testing.expectEqualStrings("C:\\Program Files\\x.exe", words[0]);
    try std.testing.expectEqualStrings("", words[3]);
}

test "a free port" {
    const p = try freePort(std.testing.io);
    try std.testing.expect(p > 0);
}
