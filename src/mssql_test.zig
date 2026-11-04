//! The SQL Server driver against a server that speaks TDS from a thread of
//! the test: PRELOGIN without encryption, LOGIN7 (the server unscrambles
//! the password), a table list, a SELECT with an int, an nvarchar, a
//! numeric and an nvarchar(max) (ROW and NBCROW), an INSERT, an error.
const std = @import("std");
const tds = @import("tds_proto.zig");
const MssqlConn = @import("mssql_driver.zig").MssqlConn;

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

    fn send(w: *std.Io.Writer, body: []const u8) !void {
        try w.writeAll(&tds.header(.reply, body.len, 1, true));
        try w.writeAll(body);
        try w.flush();
    }

    fn u16le(a: std.mem.Allocator, out: *std.ArrayList(u8), v: u16) !void {
        try out.appendSlice(a, &std.mem.toBytes(std.mem.nativeToLittle(u16, v)));
    }

    fn done(a: std.mem.Allocator, out: *std.ArrayList(u8), status: u16, count: u64) !void {
        try out.append(a, 0xFD);
        try u16le(a, out, status);
        try u16le(a, out, 0);
        try out.appendSlice(a, &std.mem.toBytes(std.mem.nativeToLittle(u64, count)));
    }

    fn bString(a: std.mem.Allocator, out: *std.ArrayList(u8), s: []const u8) !void {
        try out.append(a, @intCast(s.len));
        try tds.appendUtf16(a, out, s);
    }

    /// A column of COLMETADATA: UserType, Flags, then the type's bytes.
    fn column(a: std.mem.Allocator, out: *std.ArrayList(u8), type_info: []const u8, name: []const u8) !void {
        try out.appendNTimes(a, 0, 6);
        try out.appendSlice(a, type_info);
        try bString(a, out, name);
    }

    fn nvarchar(a: std.mem.Allocator, out: *std.ArrayList(u8), s: []const u8) !void {
        try u16le(a, out, @intCast(s.len * 2));
        try tds.appendUtf16(a, out, s);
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
            const h = r.takeArray(tds.header_len) catch return;
            const body = try a.alloc(u8, std.mem.readInt(u16, h[2..4], .big) - tds.header_len);
            try r.readSliceAll(body);
            if (h[1] & 1 == 0) return error.SplitMessage;
            var out: std.ArrayList(u8) = .empty;
            switch (@as(tds.Packet, @enumFromInt(h[0]))) {
                .prelogin => {
                    if (tds.preloginEncrypt(body) != .not_supported) return error.OfferedEncryption;
                    try out.appendSlice(a, &.{ 1, 0, 6, 0, 1, 0xFF, @intFromEnum(tds.Encrypt.not_supported) });
                },
                .login7 => {
                    const user_off = std.mem.readInt(u16, body[40..42], .little);
                    const user_len = std.mem.readInt(u16, body[42..44], .little);
                    if (!std.mem.eql(u8, try tds.utf8(a, body[user_off..][0 .. user_len * 2]), "sa")) return error.BadUser;
                    const pw_off = std.mem.readInt(u16, body[44..46], .little);
                    const pw_len = std.mem.readInt(u16, body[46..48], .little);
                    const pw = try a.dupe(u8, body[pw_off..][0 .. pw_len * 2]);
                    for (pw) |*b| {
                        const x = b.* ^ 0xA5;
                        b.* = (x << 4) | (x >> 4);
                    }
                    if (!std.mem.eql(u8, try tds.utf8(a, pw), "Pässw0rd")) {
                        try out.append(a, 0xAA);
                        var e: std.ArrayList(u8) = .empty;
                        try e.appendSlice(a, &std.mem.toBytes(std.mem.nativeToLittle(i32, 18456)));
                        try e.appendSlice(a, &.{ 1, 14 });
                        const msg = "Login failed for user 'sa'.";
                        try u16le(a, &e, msg.len);
                        try tds.appendUtf16(a, &e, msg);
                        try e.appendSlice(a, &.{ 0, 0, 0, 0, 0, 0 });
                        try u16le(a, &out, @intCast(e.items.len));
                        try out.appendSlice(a, e.items);
                        try done(a, &out, 0x02, 0);
                    } else {
                        try out.appendSlice(a, &.{ 0xAD, 6, 0, 1, 0x74, 0, 0, 4, 0 });
                        try out.appendSlice(a, &.{ 0xE3, 3, 0, 1, 0, 0 });
                        try done(a, &out, 0, 0);
                    }
                },
                .sql_batch => try f.answer(a, &out, try tds.utf8(a, body[22..])),
                else => return error.UnexpectedPacket,
            }
            try send(w, out.items);
        }
    }

    fn answer(_: *Fake, a: std.mem.Allocator, out: *std.ArrayList(u8), sql: []const u8) !void {
        if (std.mem.startsWith(u8, sql, "SELECT TABLE_NAME, TABLE_TYPE")) {
            try out.appendSlice(a, &.{ 0x81, 2, 0 });
            const nv = [_]u8{ 0xE7, 0x00, 0x01, 0, 0, 0, 0, 0 };
            try column(a, out, &nv, "TABLE_NAME");
            try column(a, out, &nv, "TABLE_TYPE");
            try out.append(a, 0xD1);
            try nvarchar(a, out, "users");
            try nvarchar(a, out, "BASE TABLE");
            return done(a, out, 0x10, 1);
        }
        if (std.mem.eql(u8, sql, "SELECT * FROM users")) {
            try out.appendSlice(a, &.{ 0x81, 4, 0 });
            try column(a, out, &.{ 0x26, 4 }, "id");
            try column(a, out, &.{ 0xE7, 200, 0, 0, 0, 0, 0, 0 }, "name");
            try column(a, out, &.{ 0x6C, 5, 10, 2 }, "price");
            try column(a, out, &.{ 0xE7, 0xFF, 0xFF, 0, 0, 0, 0, 0 }, "note");
            // A ROW, then an NBCROW whose note is NULL.
            try out.appendSlice(a, &.{ 0xD1, 4, 1, 0, 0, 0 });
            try nvarchar(a, out, "Ada");
            try out.appendSlice(a, &.{ 5, 1, 0xE2, 0x04, 0, 0 });
            var note: std.ArrayList(u8) = .empty;
            try tds.appendUtf16(a, &note, "first");
            try out.appendSlice(a, &std.mem.toBytes(std.mem.nativeToLittle(u64, note.items.len)));
            try out.appendSlice(a, &std.mem.toBytes(std.mem.nativeToLittle(u32, @intCast(note.items.len))));
            try out.appendSlice(a, note.items);
            try out.appendSlice(a, &.{ 0, 0, 0, 0 });
            try out.appendSlice(a, &.{ 0xD2, 0b1000, 4, 2, 0, 0, 0 });
            try nvarchar(a, out, "Grace");
            try out.appendSlice(a, &.{ 5, 0, 0x64, 0, 0, 0 });
            return done(a, out, 0x10, 2);
        }
        if (std.mem.eql(u8, sql, "INSERT INTO users (name) VALUES (N'it''s')")) return done(a, out, 0x10, 1);
        try out.append(a, 0xAA);
        var e: std.ArrayList(u8) = .empty;
        try e.appendSlice(a, &std.mem.toBytes(std.mem.nativeToLittle(i32, 208)));
        try e.appendSlice(a, &.{ 1, 16 });
        const msg = "Invalid object name 'nope'.";
        try u16le(a, &e, msg.len);
        try tds.appendUtf16(a, &e, msg);
        try e.appendSlice(a, &.{ 0, 0, 1, 0, 0, 0 });
        try u16le(a, out, @intCast(e.items.len));
        try out.appendSlice(a, e.items);
        return done(a, out, 0x02, 0);
    }
};

test "sql server driver against a fake server" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    const addr = try net.IpAddress.parse("127.0.0.1", 0);
    var fake: Fake = .{ .io = io, .server = try addr.listen(io, .{ .reuse_address = true }) };
    defer fake.server.deinit(io);
    const port = fake.server.socket.address.getPort();
    const t = try std.Thread.spawn(.{}, Fake.serve, .{&fake});

    var why: [256]u8 = undefined;
    var why_len: usize = 0;
    const conn = MssqlConn.open(gpa, io, .{ .host = "127.0.0.1", .port = port, .user = "sa", .password = "Pässw0rd" }, &why, &why_len) catch {
        t.join();
        std.debug.print("open failed: {s} / server: {?s}\n", .{ why[0..why_len], fake.failed });
        return error.TestUnexpectedResult;
    };
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const tables = try conn.tables(arena.allocator());
    try std.testing.expectEqual(@as(usize, 1), tables.len);
    try std.testing.expectEqualStrings("users", tables[0].name);

    var rs = try conn.run(gpa, "SELECT * FROM users", &.{});
    try std.testing.expectEqual(@as(usize, 2), rs.row_count);
    try std.testing.expectEqualStrings("note", rs.columns[3]);
    try std.testing.expectEqualStrings("1", rs.cell(0, 0).text);
    try std.testing.expectEqualStrings("12.50", rs.cell(0, 2).text);
    try std.testing.expectEqualStrings("first", rs.cell(0, 3).text);
    try std.testing.expectEqualStrings("Grace", rs.cell(1, 1).text);
    try std.testing.expectEqualStrings("-1.00", rs.cell(1, 2).text);
    try std.testing.expect(rs.cell(1, 3).is_null);
    rs.deinit();

    var ins = try conn.run(gpa, "INSERT INTO users (name) VALUES (?)", &.{.{ .text = "it's" }});
    try std.testing.expectEqual(@as(?i64, 1), ins.affected);
    ins.deinit();
    try std.testing.expectError(error.Failed, conn.run(gpa, "nope", &.{}));
    try std.testing.expectEqualStrings("Invalid object name 'nope'. (208)", conn.lastError());
    conn.close();
    t.join();
    try std.testing.expectEqual(@as(?[]const u8, null), fake.failed);
}
