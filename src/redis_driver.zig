//! The Redis driver: RESP2 over a TCP stream of `std.Io` (`transport.zig`,
//! so TLS too), in Zig alone. "Tables" are the database's keys (SCAN, up to
//! `max_keys`), and a statement is a command line (`HGETALL user:1`),
//! its reply laid out as rows: an array a row per element, a map (pairs
//! from HGETALL, CONFIG GET...) as field and value.
const std = @import("std");
const driver = @import("driver.zig");
const transport = @import("transport.zig");

const Conn = driver.Conn;
const Error = Conn.Error;

pub const max_keys = 5000;

pub const Options = struct {
    host: []const u8 = "localhost",
    port: u16 = 6379,
    user: []const u8 = "",
    password: []const u8 = "",
    /// The database's number (SELECT n), as text: "" for 0.
    database: []const u8 = "",
    tls: transport.Mode = .off,
};

/// A reply, owned by an arena.
pub const Reply = union(enum) {
    simple: []const u8,
    err: []const u8,
    int: i64,
    bulk: ?[]const u8,
    array: ?[]Reply,
};

/// Splits a command line into words: spaces separate, quotes ("..." with
/// \n \t \" \\ escapes, or '...') keep spaces in.
pub fn words(a: std.mem.Allocator, line: []const u8) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var i: usize = 0;
    while (i < line.len) {
        while (i < line.len and std.ascii.isWhitespace(line[i])) i += 1;
        if (i >= line.len) break;
        var w: std.ArrayList(u8) = .empty;
        if (line[i] == '"' or line[i] == '\'') {
            const q = line[i];
            i += 1;
            while (i < line.len and line[i] != q) : (i += 1) {
                if (q == '"' and line[i] == '\\' and i + 1 < line.len) {
                    i += 1;
                    try w.append(a, switch (line[i]) {
                        'n' => '\n',
                        't' => '\t',
                        'r' => '\r',
                        else => line[i],
                    });
                } else try w.append(a, line[i]);
            }
            i += 1;
        } else {
            while (i < line.len and !std.ascii.isWhitespace(line[i])) : (i += 1) try w.append(a, line[i]);
        }
        try out.append(a, w.items);
    }
    return out.items;
}

/// Commands that only read (Safe Mode and Read-Only let them run).
pub fn isRead(line: []const u8) bool {
    var it = std.mem.tokenizeAny(u8, line, " \t\r\n");
    const cmd = it.next() orelse return false;
    const reads = [_][]const u8{
        "GET",     "MGET",    "STRLEN",  "GETRANGE", "EXISTS", "TYPE",    "TTL",       "PTTL",   "KEYS",     "SCAN",
        "HGET",    "HGETALL", "HMGET",   "HKEYS",    "HVALS",  "HLEN",    "HEXISTS",   "HSCAN",  "LRANGE",   "LLEN",
        "LINDEX",  "SMEMBERS", "SCARD",  "SISMEMBER", "SSCAN", "ZRANGE",  "ZRANGEBYSCORE", "ZCARD", "ZSCORE", "ZSCAN",
        "ZREVRANGE", "XRANGE", "XREVRANGE", "XLEN",  "XINFO",  "INFO",    "DBSIZE",    "PING",   "ECHO",     "TIME",
        "MEMORY",  "OBJECT",  "CONFIG",  "CLIENT",   "COMMAND", "SELECT", "RANDOMKEY", "DUMP",
    };
    for (reads) |r| if (std.ascii.eqlIgnoreCase(cmd, r)) {
        // CONFIG SET and CLIENT KILL write.
        if (std.ascii.eqlIgnoreCase(cmd, "CONFIG") or std.ascii.eqlIgnoreCase(cmd, "CLIENT")) {
            const sub = it.next() orelse return true;
            return std.ascii.eqlIgnoreCase(sub, "GET") or std.ascii.eqlIgnoreCase(sub, "LIST") or std.ascii.eqlIgnoreCase(sub, "INFO");
        }
        return true;
    };
    return false;
}

pub const RedisConn = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    t: transport.Transport = undefined,
    opts_host: [256]u8 = undefined,
    err_buf: [1024]u8 = undefined,
    err_len: usize = 0,
    broken: bool = false,

    const vtable: Conn.VTable = .{
        .close = close,
        .tables = tables,
        .columns = columns,
        .indexes = indexes,
        .ddl = ddl,
        .foreign_keys = foreignKeys,
        .routines = routines,
        .run = run,
        .last_error = lastError,
        .interrupt = interrupt,
        .alive = alive,
    };

    pub const dialect: driver.Dialect = .{ .quote = '"' };

    pub fn open(gpa: std.mem.Allocator, io: std.Io, o: Options, message: []u8, message_len: *usize) error{ Failed, OutOfMemory }!Conn {
        const self = try gpa.create(RedisConn);
        self.* = .{ .gpa = gpa, .io = io };
        self.connect(o) catch |e| {
            const why = if (e == error.Failed) self.err_buf[0..self.err_len] else @errorName(e);
            const m = @min(why.len, message.len);
            @memcpy(message[0..m], why[0..m]);
            message_len.* = m;
            gpa.destroy(self);
            return error.Failed;
        };
        return .{ .ptr = self, .vtable = &vtable, .dialect = dialect };
    }

    fn connect(self: *RedisConn, o: Options) !void {
        self.t.connect(self.io, o.host, o.port) catch |e| return self.failFmt("Couldn't reach {s}:{d} ({s})", .{ o.host, o.port, @errorName(e) });
        errdefer self.t.close(self.gpa);
        if (o.tls != .off) self.t.startTls(self.gpa, o.host, o.tls) catch |e| {
            if (o.tls != .prefer) return self.failFmt("TLS handshake failed ({s})", .{@errorName(e)});
            // A server without TLS: start again in the clear.
            self.t.close(self.gpa);
            self.t.connect(self.io, o.host, o.port) catch return self.lost();
        };
        var arena: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        if (o.password.len > 0) {
            const args: []const []const u8 = if (o.user.len > 0) &.{ "AUTH", o.user, o.password } else &.{ "AUTH", o.password };
            const r = try self.command(a, args);
            if (r == .err) return self.failFmt("{s}", .{r.err});
        }
        if (o.database.len > 0 and !std.mem.eql(u8, o.database, "0")) {
            const r = try self.command(a, &.{ "SELECT", o.database });
            if (r == .err) return self.failFmt("{s}", .{r.err});
        }
        const pong = try self.command(a, &.{"PING"});
        if (pong == .err) return self.failFmt("{s}", .{pong.err});
    }

    /// Sends a command (an array of bulk strings) and reads its reply.
    pub fn command(self: *RedisConn, a: std.mem.Allocator, args: []const []const u8) error{ Failed, OutOfMemory }!Reply {
        const w = self.t.writer();
        w.print("*{d}\r\n", .{args.len}) catch return self.lost();
        for (args) |arg| {
            w.print("${d}\r\n", .{arg.len}) catch return self.lost();
            w.writeAll(arg) catch return self.lost();
            w.writeAll("\r\n") catch return self.lost();
        }
        self.t.flush() catch return self.lost();
        return self.readReply(a, 0);
    }

    fn readLine(self: *RedisConn) ![]const u8 {
        const r = self.t.reader();
        const line = r.takeDelimiterInclusive('\n') catch return self.lost();
        return std.mem.trimEnd(u8, line, "\r\n");
    }

    fn readReply(self: *RedisConn, a: std.mem.Allocator, depth: usize) error{ Failed, OutOfMemory }!Reply {
        if (depth > 32) return self.failWith("Reply nested too deep");
        const line = try self.readLine();
        if (line.len == 0) return self.lost();
        const rest = line[1..];
        switch (line[0]) {
            '+' => return .{ .simple = try a.dupe(u8, rest) },
            '-' => return .{ .err = try a.dupe(u8, rest) },
            ':' => return .{ .int = std.fmt.parseInt(i64, rest, 10) catch 0 },
            '$' => {
                const n = std.fmt.parseInt(i64, rest, 10) catch return self.lost();
                if (n < 0) return .{ .bulk = null };
                const buf = try a.alloc(u8, @intCast(n));
                self.t.reader().readSliceAll(buf) catch return self.lost();
                _ = self.t.reader().take(2) catch return self.lost();
                return .{ .bulk = buf };
            },
            '*' => {
                const n = std.fmt.parseInt(i64, rest, 10) catch return self.lost();
                if (n < 0) return .{ .array = null };
                const items = try a.alloc(Reply, @intCast(n));
                for (items) |*it| it.* = try self.readReply(a, depth + 1);
                return .{ .array = items };
            },
            else => return self.failWith("The server's reply isn't RESP"),
        }
    }

    fn lost(self: *RedisConn) error{Failed} {
        self.broken = true;
        return self.failWith("The connection to the server was lost");
    }

    fn failWith(self: *RedisConn, msg: []const u8) error{Failed} {
        self.err_len = @min(msg.len, self.err_buf.len);
        @memcpy(self.err_buf[0..self.err_len], msg[0..self.err_len]);
        return error.Failed;
    }

    fn failFmt(self: *RedisConn, comptime fmt: []const u8, args: anytype) error{Failed} {
        const s = std.fmt.bufPrint(&self.err_buf, fmt, args) catch self.err_buf[0..];
        self.err_len = s.len;
        return error.Failed;
    }

    fn from(ptr: *anyopaque) *RedisConn {
        return @ptrCast(@alignCast(ptr));
    }

    fn close(ptr: *anyopaque) void {
        const self = from(ptr);
        self.t.close(self.gpa);
        self.gpa.destroy(self);
    }

    fn lastError(ptr: *anyopaque) []const u8 {
        const self = from(ptr);
        return self.err_buf[0..self.err_len];
    }

    fn alive(ptr: *anyopaque) bool {
        return !from(ptr).broken;
    }

    fn interrupt(_: *anyopaque) void {}

    /// The keys, by SCAN, sorted, up to `max_keys`.
    fn tables(ptr: *anyopaque, arena: std.mem.Allocator) Error![]driver.TableInfo {
        const self = from(ptr);
        var out: std.ArrayList(driver.TableInfo) = .empty;
        var cursor: []const u8 = "0";
        var scratch: std.heap.ArenaAllocator = .init(self.gpa);
        defer scratch.deinit();
        while (out.items.len < max_keys) {
            const r = try self.command(scratch.allocator(), &.{ "SCAN", cursor, "COUNT", "1000" });
            const parts = if (r == .array) r.array orelse break else break;
            if (parts.len < 2) break;
            cursor = try arena.dupe(u8, if (parts[0] == .bulk) parts[0].bulk orelse "0" else "0");
            if (parts[1] == .array) if (parts[1].array) |keys| for (keys) |k| if (k == .bulk) if (k.bulk) |name| {
                try out.append(arena, .{ .name = try arena.dupe(u8, name), .kind = .table });
            };
            if (std.mem.eql(u8, cursor, "0")) break;
        }
        std.mem.sort(driver.TableInfo, out.items, {}, struct {
            fn less(_: void, x: driver.TableInfo, y: driver.TableInfo) bool {
                return std.mem.order(u8, x.name, y.name) == .lt;
            }
        }.less);
        return out.items;
    }

    fn columns(_: *anyopaque, _: std.mem.Allocator, _: []const u8) Error![]driver.ColumnInfo {
        return &.{};
    }
    fn indexes(_: *anyopaque, _: std.mem.Allocator, _: []const u8) Error![]driver.IndexInfo {
        return &.{};
    }
    fn foreignKeys(_: *anyopaque, _: std.mem.Allocator, _: []const u8) Error![]driver.ForeignKey {
        return &.{};
    }
    fn routines(_: *anyopaque, _: std.mem.Allocator) Error![]driver.Routine {
        return &.{};
    }
    fn ddl(_: *anyopaque, _: std.mem.Allocator, _: []const u8) Error!?[]const u8 {
        return null;
    }

    /// A command line; its reply as rows. `params` fill `?` words.
    fn run(ptr: *anyopaque, gpa: std.mem.Allocator, line: []const u8, params: []const driver.Param) Error!driver.ResultSet {
        const self = from(ptr);
        if (self.broken) return self.failWith("The connection to the server was lost; reconnect");
        var result: driver.ResultSet = .init(gpa);
        errdefer result.deinit();
        const a = result.arena.allocator();
        const args = try a.dupe([]const u8, try words(a, line));
        var p: usize = 0;
        for (args) |*w| if (std.mem.eql(u8, w.*, "?") and p < params.len) {
            w.* = switch (params[p]) {
                .null => "",
                .text => |t| t,
                .integer => |n| try std.fmt.allocPrint(a, "{d}", .{n}),
            };
            p += 1;
        };
        if (args.len == 0) return self.failWith("Empty command");
        const reply = try self.command(a, args);
        try layout(a, &result, args[0], reply);
        if (reply == .err) return self.failWith(reply.err);
        return result;
    }
};

fn text(a: std.mem.Allocator, r: Reply) !driver.Cell {
    return switch (r) {
        .simple => |s| .{ .text = s },
        .err => |e| .{ .text = e },
        .int => |n| .{ .text = try std.fmt.allocPrint(a, "{d}", .{n}), .number = true },
        .bulk => |b| if (b) |s| .{ .text = s } else .{ .text = "NULL", .is_null = true },
        .array => |arr| if (arr) |items| blk: {
            var out: std.ArrayList(u8) = .empty;
            for (items, 0..) |it, i| {
                if (i > 0) try out.appendSlice(a, ", ");
                try out.appendSlice(a, (try text(a, it)).text);
            }
            break :blk .{ .text = out.items };
        } else .{ .text = "NULL", .is_null = true },
    };
}

/// Lays a reply out as rows: pairs for the commands that answer with them.
fn layout(a: std.mem.Allocator, rs: *driver.ResultSet, cmd: []const u8, reply: Reply) !void {
    const pairs = [_][]const u8{ "HGETALL", "CONFIG" };
    var paired = false;
    for (pairs) |pc| paired = paired or std.ascii.eqlIgnoreCase(cmd, pc);
    var cells: std.ArrayList(driver.Cell) = .empty;
    switch (reply) {
        .array => |arr| {
            const items = arr orelse &.{};
            if (paired) {
                rs.columns = try a.dupe([]const u8, &.{ "field", "value" });
                var i: usize = 0;
                while (i + 1 < items.len) : (i += 2) {
                    try cells.append(a, try text(a, items[i]));
                    try cells.append(a, try text(a, items[i + 1]));
                    rs.row_count += 1;
                }
            } else {
                rs.columns = try a.dupe([]const u8, &.{ "#", "value" });
                for (items, 0..) |it, i| {
                    try cells.append(a, .{ .text = try std.fmt.allocPrint(a, "{d}", .{i + 1}), .number = true });
                    try cells.append(a, try text(a, it));
                    rs.row_count += 1;
                }
            }
        },
        .int => |n| {
            rs.columns = try a.dupe([]const u8, &.{"integer"});
            try cells.append(a, .{ .text = try std.fmt.allocPrint(a, "{d}", .{n}), .number = true });
            rs.row_count = 1;
        },
        else => {
            rs.columns = try a.dupe([]const u8, &.{"reply"});
            try cells.append(a, try text(a, reply));
            rs.row_count = 1;
        },
    }
    rs.cells = cells.items;
}

test "command words" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const w = try words(arena.allocator(), "SET \"user name\" 'it is' plain\\n \"a\\\"b\"");
    try std.testing.expectEqual(@as(usize, 5), w.len);
    try std.testing.expectEqualStrings("user name", w[1]);
    try std.testing.expectEqualStrings("it is", w[2]);
    try std.testing.expectEqualStrings("a\"b", w[4]);
}

test "reads" {
    try std.testing.expect(isRead("hgetall user:1"));
    try std.testing.expect(isRead("CONFIG GET maxmemory"));
    try std.testing.expect(!isRead("CONFIG SET maxmemory 1"));
    try std.testing.expect(!isRead("DEL user:1"));
    try std.testing.expect(!isRead("FLUSHALL"));
}
