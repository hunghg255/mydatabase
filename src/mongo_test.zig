//! The MongoDB driver against a server that speaks OP_MSG from a thread
//! of the test: hello, SCRAM-SHA-256 through saslStart and saslContinue
//! (the server checks the proof and signs back), listCollections, a find
//! with an ObjectId, an array and a missing field, an insert, an error.
const std = @import("std");
const bson = @import("bson.zig");
const MongoConn = @import("mongo_driver.zig").MongoConn;
const HmacSha256 = @import("pg_proto.zig").HmacSha256;
const Sha256 = std.crypto.hash.sha2.Sha256;

const net = std.Io.net;
const password = "secret";
const salt = "fedcba9876543210";

const Fake = struct {
    io: std.Io,
    server: net.Server,
    failed: ?[]const u8 = null,
    // The SCRAM exchange's state between its two steps.
    bare: []const u8 = "",
    server_first: []const u8 = "",

    fn serve(f: *Fake) void {
        f.serveOne() catch |e| {
            if (f.failed == null) f.failed = @errorName(e);
        };
    }

    fn reply(w: *std.Io.Writer, a: std.mem.Allocator, b: *bson.Builder) !void {
        _ = a;
        var header: [21]u8 = undefined;
        std.mem.writeInt(i32, header[0..4], @intCast(21 + b.out.items.len), .little);
        std.mem.writeInt(i32, header[4..8], 1, .little);
        std.mem.writeInt(i32, header[8..12], 0, .little);
        std.mem.writeInt(i32, header[12..16], 2013, .little);
        std.mem.writeInt(u32, header[16..20], 0, .little);
        header[20] = 0;
        try w.writeAll(&header);
        try w.writeAll(b.out.items);
        try w.flush();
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
            const len = r.takeInt(i32, .little) catch return;
            const rest = try a.alloc(u8, @intCast(len - 4));
            try r.readSliceAll(rest);
            const cmd: bson.Doc = .{ .bytes = rest[17..] };
            var it = cmd.iterator();
            const first = it.next() orelse return error.EmptyCommand;
            var b: bson.Builder = .{};
            try b.begin(a);
            if (std.mem.eql(u8, first.key, "hello")) {
                try b.boolean(a, "isWritablePrimary", true);
            } else if (std.mem.eql(u8, first.key, "saslStart")) {
                const client_first = bson.asBinary(cmd.get("payload").?).?;
                if (!std.mem.startsWith(u8, client_first, "n,,n=app,r=")) return error.BadClientFirst;
                f.bare = try a.dupe(u8, client_first[3..]);
                var salt_b64: [24]u8 = undefined;
                _ = std.base64.standard.Encoder.encode(&salt_b64, salt);
                f.server_first = try std.fmt.allocPrint(a, "r={s}SRV,s={s},i=4096", .{ client_first[11..], salt_b64 });
                try b.int32(a, "conversationId", 1);
                try b.binary(a, "payload", f.server_first);
                try b.boolean(a, "done", false);
            } else if (std.mem.eql(u8, first.key, "saslContinue")) {
                const final = bson.asBinary(cmd.get("payload").?).?;
                const pi = std.mem.indexOf(u8, final, ",p=") orelse return error.NoProof;
                var proof: [32]u8 = undefined;
                try std.base64.standard.Decoder.decode(&proof, final[pi + 3 ..]);
                var salted: [32]u8 = undefined;
                try std.crypto.pwhash.pbkdf2(&salted, password, salt, 4096, HmacSha256);
                var ck: [32]u8 = undefined;
                HmacSha256.create(&ck, "Client Key", &salted);
                var stored: [32]u8 = undefined;
                Sha256.hash(&ck, &stored, .{});
                const auth = try std.fmt.allocPrint(a, "{s},{s},{s}", .{ f.bare, f.server_first, final[0..pi] });
                var sig: [32]u8 = undefined;
                HmacSha256.create(&sig, auth, &stored);
                var key: [32]u8 = undefined;
                for (&key, proof, sig) |*x, p, s| x.* = p ^ s;
                var check: [32]u8 = undefined;
                Sha256.hash(&key, &check, .{});
                if (!std.mem.eql(u8, &check, &stored)) return error.BadProof;
                var sk: [32]u8 = undefined;
                HmacSha256.create(&sk, "Server Key", &salted);
                var ss: [32]u8 = undefined;
                HmacSha256.create(&ss, auth, &sk);
                var ssb: [44]u8 = undefined;
                _ = std.base64.standard.Encoder.encode(&ssb, &ss);
                try b.int32(a, "conversationId", 1);
                try b.binary(a, "payload", try std.fmt.allocPrint(a, "v={s}", .{ssb}));
                try b.boolean(a, "done", true);
            } else if (std.mem.eql(u8, first.key, "listCollections")) {
                try b.beginDoc(a, "cursor");
                try b.out.append(a, 4);
                try b.out.appendSlice(a, "firstBatch\x00");
                try b.begin(a);
                try b.beginDoc(a, "0");
                try b.string(a, "name", "users");
                try b.string(a, "type", "collection");
                try b.end(a);
                try b.end(a);
                try b.end(a);
            } else if (std.mem.eql(u8, first.key, "find")) {
                const docs = try bson.fromJson(a, "{\"firstBatch\": [{\"_id\": {\"$oid\": \"65a1b2c3d4e5f60718293a4b\"}, \"name\": \"Ada\", \"age\": 36}, {\"_id\": {\"$oid\": \"65a1b2c3d4e5f60718293a4c\"}, \"name\": \"Grace\", \"tags\": [\"a\", \"b\"]}]}");
                try b.raw(a, "cursor", 3, docs);
            } else if (std.mem.eql(u8, first.key, "insert")) {
                try b.int32(a, "n", 1);
            } else {
                try b.int32(a, "ok", 0);
                try b.string(a, "errmsg", "no such command");
                try b.end(a);
                try reply(w, a, &b);
                continue;
            }
            try b.int32(a, "ok", 1);
            try b.end(a);
            try reply(w, a, &b);
        }
    }
};

test "mongodb driver against a fake server" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    const addr = try net.IpAddress.parse("127.0.0.1", 0);
    var fake: Fake = .{ .io = io, .server = try addr.listen(io, .{ .reuse_address = true }) };
    defer fake.server.deinit(io);
    const port = fake.server.socket.address.getPort();
    const t = try std.Thread.spawn(.{}, Fake.serve, .{&fake});

    var why: [256]u8 = undefined;
    var why_len: usize = 0;
    const conn = MongoConn.open(gpa, io, .{ .host = "127.0.0.1", .port = port, .user = "app", .password = password, .database = "shop" }, &why, &why_len) catch {
        t.join();
        std.debug.print("open failed: {s} / server: {?s}\n", .{ why[0..why_len], fake.failed });
        return error.TestUnexpectedResult;
    };
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const colls = try conn.tables(arena.allocator());
    try std.testing.expectEqual(@as(usize, 1), colls.len);
    try std.testing.expectEqualStrings("users", colls[0].name);

    var rs = try conn.run(gpa, "db.users.find({age: {$gt: 30}})", &.{});
    try std.testing.expectEqual(@as(usize, 2), rs.row_count);
    try std.testing.expectEqualStrings("_id", rs.columns[0]);
    try std.testing.expectEqualStrings("ObjectId(\"65a1b2c3d4e5f60718293a4b\")", rs.cell(0, 0).text);
    try std.testing.expect(rs.cell(0, 2).number);
    try std.testing.expect(rs.cell(1, 2).is_null); // Grace has no age
    try std.testing.expectEqualStrings("[\"a\", \"b\"]", rs.cell(1, 3).text);
    rs.deinit();

    var ins = try conn.run(gpa, "db.users.insertOne({name: 'Linh'})", &.{});
    try std.testing.expectEqual(@as(?i64, 1), ins.affected);
    ins.deinit();

    try std.testing.expectError(error.Failed, conn.run(gpa, "{nope: 1}", &.{}));
    try std.testing.expectEqualStrings("no such command", conn.lastError());
    conn.close();
    t.join();
    try std.testing.expectEqual(@as(?[]const u8, null), fake.failed);
}
