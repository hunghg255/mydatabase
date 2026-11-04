//! The MongoDB driver: OP_MSG over a TCP stream of `std.Io`
//! (`transport.zig`, so TLS too) with BSON (`bson.zig`), in Zig alone,
//! authenticated with SCRAM-SHA-256. "Tables" are the database's
//! collections. A statement is mongosh-like (`db.users.find({age:
//! {$gt: 30}})`, `aggregate`, `countDocuments`, `insertOne`, `updateMany`,
//! `deleteOne`, `drop`...) or a command document (`{ping: 1}`); documents
//! come back as rows of their top-level fields, nested values as JSON.
const std = @import("std");
const driver = @import("driver.zig");
const transport = @import("transport.zig");
const bson = @import("bson.zig");
const Scram = @import("pg_proto.zig").Scram;

const Conn = driver.Conn;
const Error = Conn.Error;

pub const max_docs = 1000;

pub const Options = struct {
    host: []const u8 = "localhost",
    port: u16 = 27017,
    user: []const u8 = "",
    password: []const u8 = "",
    database: []const u8 = "test",
    /// Where the user is defined ("admin" by default).
    auth_source: []const u8 = "admin",
    tls: transport.Mode = .off,
};

/// Methods that only read (Safe Mode lets them run).
pub fn isRead(stmt: []const u8) bool {
    const s = std.mem.trim(u8, stmt, " \t\r\n;");
    if (s.len > 0 and s[0] == '{') {
        for ([_][]const u8{ "find", "aggregate", "count", "listCollections", "listIndexes", "ping", "buildInfo", "serverStatus", "dbStats", "collStats", "distinct" }) |k| {
            if (std.mem.indexOf(u8, s, k) != null and std.mem.indexOf(u8, s, "$out") == null and std.mem.indexOf(u8, s, "$merge") == null) return true;
        }
        return false;
    }
    const call = parseCall(s) orelse return false;
    for ([_][]const u8{ "find", "findOne", "countDocuments", "estimatedDocumentCount", "distinct", "getIndexes" }) |m| if (std.mem.eql(u8, call.method, m)) return true;
    if (std.mem.eql(u8, call.method, "aggregate")) return std.mem.indexOf(u8, call.args, "$out") == null and std.mem.indexOf(u8, call.args, "$merge") == null;
    return false;
}

pub const Call = struct { collection: []const u8, method: []const u8, args: []const u8 };

/// `db.<collection>.<method>(<args>)`, the args as written.
pub fn parseCall(s: []const u8) ?Call {
    if (!std.mem.startsWith(u8, s, "db.")) return null;
    const open = std.mem.indexOfScalar(u8, s, '(') orelse return null;
    const close = std.mem.lastIndexOfScalar(u8, s, ')') orelse return null;
    if (close < open) return null;
    const path = s[3..open];
    const dot = std.mem.lastIndexOfScalar(u8, path, '.') orelse return null;
    var coll = path[0..dot];
    // db.getCollection("x").find()
    if (std.mem.startsWith(u8, coll, "getCollection(")) coll = std.mem.trim(u8, coll["getCollection(".len..], "\"')");
    return .{ .collection = coll, .method = path[dot + 1 ..], .args = std.mem.trim(u8, s[open + 1 .. close], " \r\n\t") };
}

/// The call's arguments, split at top-level commas.
fn splitArgs(a: std.mem.Allocator, args: []const u8) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var depth: usize = 0;
    var quote: u8 = 0;
    var start: usize = 0;
    for (args, 0..) |ch, i| {
        if (quote != 0) {
            if (ch == quote and (i == 0 or args[i - 1] != '\\')) quote = 0;
            continue;
        }
        switch (ch) {
            '"', '\'' => quote = ch,
            '{', '[', '(' => depth += 1,
            '}', ']', ')' => depth -|= 1,
            ',' => if (depth == 0) {
                try out.append(a, std.mem.trim(u8, args[start..i], " \r\n\t"));
                start = i + 1;
            },
            else => {},
        }
    }
    const last = std.mem.trim(u8, args[start..], " \r\n\t");
    if (last.len > 0) try out.append(a, last);
    return out.items;
}

pub const MongoConn = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    t: transport.Transport = undefined,
    database: [128]u8 = undefined,
    database_len: usize = 0,
    request: i32 = 1,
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
        .schemas = schemas,
        .use_schema = useSchema,
    };

    pub const dialect: driver.Dialect = .{ .quote = '"' };

    pub fn open(gpa: std.mem.Allocator, io: std.Io, o: Options, message: []u8, message_len: *usize) error{ Failed, OutOfMemory }!Conn {
        const self = try gpa.create(MongoConn);
        self.* = .{ .gpa = gpa, .io = io };
        self.setDb(if (o.database.len > 0) o.database else "test");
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

    fn setDb(self: *MongoConn, name: []const u8) void {
        self.database_len = @min(name.len, self.database.len);
        @memcpy(self.database[0..self.database_len], name[0..self.database_len]);
    }

    fn db(self: *const MongoConn) []const u8 {
        return self.database[0..self.database_len];
    }

    fn connect(self: *MongoConn, o: Options) !void {
        self.t.connect(self.io, o.host, o.port) catch |e| return self.failFmt("Couldn't reach {s}:{d} ({s})", .{ o.host, o.port, @errorName(e) });
        errdefer self.t.close(self.gpa);
        if (o.tls != .off) self.t.startTls(self.gpa, o.host, o.tls) catch |e| return self.failFmt("TLS handshake failed ({s})", .{@errorName(e)});
        var arena: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        var hello: bson.Builder = .{};
        try hello.begin(a);
        try hello.int32(a, "hello", 1);
        try hello.string(a, "$db", "admin");
        try hello.end(a);
        _ = try self.command(a, hello.out.items);
        if (o.user.len > 0) try self.auth(a, o);
    }

    /// SCRAM-SHA-256 through saslStart and saslContinue.
    fn auth(self: *MongoConn, a: std.mem.Allocator, o: Options) !void {
        var random: [18]u8 = undefined;
        self.io.random(&random);
        var enc: [24]u8 = undefined;
        _ = std.base64.standard.Encoder.encode(&enc, &random);
        // The user's name with SCRAM's escapes (= and ,).
        var user: std.ArrayList(u8) = .empty;
        for (o.user) |ch| switch (ch) {
            '=' => try user.appendSlice(a, "=3D"),
            ',' => try user.appendSlice(a, "=2C"),
            else => try user.append(a, ch),
        };
        var scram = Scram.withNonce(&enc, user.items);
        const source = if (o.auth_source.len > 0) o.auth_source else "admin";
        var start: bson.Builder = .{};
        try start.begin(a);
        try start.int32(a, "saslStart", 1);
        try start.string(a, "mechanism", "SCRAM-SHA-256");
        try start.binary(a, "payload", try scram.first(a));
        try start.beginDoc(a, "options");
        try start.boolean(a, "skipEmptyExchange", true);
        try start.end(a);
        try start.string(a, "$db", source);
        try start.end(a);
        const r1 = try self.command(a, start.out.items);
        const conv = r1.get("conversationId") orelse return self.failWith("No SASL conversation");
        const server_first = bson.asBinary(r1.get("payload") orelse return self.failWith("No SASL payload")) orelse return self.failWith("Bad SASL payload");
        const final = scram.final(a, o.password, server_first) catch return self.failWith("The server's SCRAM challenge is malformed");
        var cont: bson.Builder = .{};
        try cont.begin(a);
        try cont.int32(a, "saslContinue", 1);
        try cont.element(a, conv);
        try cont.binary(a, "payload", final);
        try cont.string(a, "$db", source);
        try cont.end(a);
        const r2 = try self.command(a, cont.out.items);
        const sig = bson.asBinary(r2.get("payload") orelse return self.failWith("No SASL proof")) orelse "";
        if (!scram.verify(sig)) return self.failWith("The server's SCRAM signature is wrong");
    }

    /// Sends a command (with its $db) and returns the reply; a reply with
    /// ok: 0 fails with its errmsg.
    pub fn command(self: *MongoConn, a: std.mem.Allocator, doc: []const u8) error{ Failed, OutOfMemory }!bson.Doc {
        const w = self.t.writer();
        var header: [21]u8 = undefined;
        std.mem.writeInt(i32, header[0..4], @intCast(21 + doc.len), .little);
        std.mem.writeInt(i32, header[4..8], self.request, .little);
        self.request +%= 1;
        std.mem.writeInt(i32, header[8..12], 0, .little);
        std.mem.writeInt(i32, header[12..16], 2013, .little); // OP_MSG
        std.mem.writeInt(u32, header[16..20], 0, .little);
        header[20] = 0; // a section of kind 0: the body
        w.writeAll(&header) catch return self.lost();
        w.writeAll(doc) catch return self.lost();
        self.t.flush() catch return self.lost();
        const r = self.t.reader();
        const len = r.takeInt(i32, .little) catch return self.lost();
        if (len < 21 or len > 48 << 20) return self.lost();
        const rest = try a.alloc(u8, @intCast(len - 4));
        r.readSliceAll(rest) catch return self.lost();
        const op = std.mem.readInt(i32, rest[8..12], .little);
        if (op != 2013 or rest[16] != 0) return self.failWith("Unexpected reply");
        const reply: bson.Doc = .{ .bytes = rest[17..] };
        if (reply.get("ok")) |ok| if ((bson.asInt(ok) orelse 1) == 0) {
            const msg = if (reply.get("errmsg")) |e| bson.asString(e) orelse "Command failed" else "Command failed";
            return self.failWith(msg);
        };
        return reply;
    }

    fn lost(self: *MongoConn) error{Failed} {
        self.broken = true;
        return self.failWith("The connection to the server was lost");
    }

    fn failWith(self: *MongoConn, msg: []const u8) error{Failed} {
        self.err_len = @min(msg.len, self.err_buf.len);
        @memcpy(self.err_buf[0..self.err_len], msg[0..self.err_len]);
        return error.Failed;
    }

    fn failFmt(self: *MongoConn, comptime fmt: []const u8, args: anytype) error{Failed} {
        const s = std.fmt.bufPrint(&self.err_buf, fmt, args) catch self.err_buf[0..];
        self.err_len = s.len;
        return error.Failed;
    }

    fn from(ptr: *anyopaque) *MongoConn {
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

    /// A command from JSON, with `$db` added.
    fn jsonCommand(self: *MongoConn, a: std.mem.Allocator, json_text: []const u8) ![]const u8 {
        const strict = bson.relaxed(a, json_text) catch return self.failWith("Couldn't read the command");
        var v = std.json.parseFromSliceLeaky(std.json.Value, a, strict, .{}) catch return self.failWith("The command isn't a document");
        if (v != .object) return self.failWith("The command isn't a document");
        try v.object.put(a, "$db", .{ .string = self.db() });
        var out: std.ArrayList(u8) = .empty;
        bson.writeDoc(a, &out, v.object, false) catch return self.failWith("Couldn't write the command");
        return out.items;
    }

    fn arg(self: *MongoConn, a: std.mem.Allocator, args: []const []const u8, i: usize, default: []const u8) ![]const u8 {
        const src = if (i < args.len and args[i].len > 0) args[i] else default;
        const strict = bson.relaxed(a, src) catch return self.failWith("Couldn't read an argument");
        _ = std.json.parseFromSliceLeaky(std.json.Value, a, strict, .{}) catch return self.failWith("An argument isn't JSON");
        return strict;
    }

    /// A mongosh call as a command document's JSON.
    fn callCommand(self: *MongoConn, a: std.mem.Allocator, call: Call) ![]const u8 {
        const args = try splitArgs(a, call.args);
        const coll = try std.json.Stringify.valueAlloc(a, call.collection, .{});
        const m = call.method;
        if (std.mem.eql(u8, m, "find") or std.mem.eql(u8, m, "findOne"))
            return std.fmt.allocPrint(a, "{{\"find\": {s}, \"filter\": {s}, \"projection\": {s}, \"limit\": {d}, \"batchSize\": 1000}}", .{ coll, try self.arg(a, args, 0, "{}"), try self.arg(a, args, 1, "{}"), @as(usize, if (std.mem.eql(u8, m, "findOne")) 1 else max_docs) });
        if (std.mem.eql(u8, m, "aggregate"))
            return std.fmt.allocPrint(a, "{{\"aggregate\": {s}, \"pipeline\": {s}, \"cursor\": {{\"batchSize\": 1000}}}}", .{ coll, try self.arg(a, args, 0, "[]") });
        if (std.mem.eql(u8, m, "countDocuments") or std.mem.eql(u8, m, "count"))
            return std.fmt.allocPrint(a, "{{\"aggregate\": {s}, \"pipeline\": [{{\"$match\": {s}}}, {{\"$count\": \"count\"}}], \"cursor\": {{}}}}", .{ coll, try self.arg(a, args, 0, "{}") });
        if (std.mem.eql(u8, m, "estimatedDocumentCount"))
            return std.fmt.allocPrint(a, "{{\"count\": {s}}}", .{coll});
        if (std.mem.eql(u8, m, "distinct"))
            return std.fmt.allocPrint(a, "{{\"distinct\": {s}, \"key\": {s}, \"query\": {s}}}", .{ coll, try self.arg(a, args, 0, "\"_id\""), try self.arg(a, args, 1, "{}") });
        if (std.mem.eql(u8, m, "insertOne"))
            return std.fmt.allocPrint(a, "{{\"insert\": {s}, \"documents\": [{s}]}}", .{ coll, try self.arg(a, args, 0, "{}") });
        if (std.mem.eql(u8, m, "insertMany"))
            return std.fmt.allocPrint(a, "{{\"insert\": {s}, \"documents\": {s}}}", .{ coll, try self.arg(a, args, 0, "[]") });
        if (std.mem.eql(u8, m, "updateOne") or std.mem.eql(u8, m, "updateMany"))
            return std.fmt.allocPrint(a, "{{\"update\": {s}, \"updates\": [{{\"q\": {s}, \"u\": {s}, \"multi\": {s}}}]}}", .{ coll, try self.arg(a, args, 0, "{}"), try self.arg(a, args, 1, "{}"), if (std.mem.eql(u8, m, "updateMany")) "true" else "false" });
        if (std.mem.eql(u8, m, "deleteOne") or std.mem.eql(u8, m, "deleteMany"))
            return std.fmt.allocPrint(a, "{{\"delete\": {s}, \"deletes\": [{{\"q\": {s}, \"limit\": {d}}}]}}", .{ coll, try self.arg(a, args, 0, "{}"), @as(u8, if (std.mem.eql(u8, m, "deleteOne")) 1 else 0) });
        if (std.mem.eql(u8, m, "drop")) return std.fmt.allocPrint(a, "{{\"drop\": {s}}}", .{coll});
        if (std.mem.eql(u8, m, "getIndexes")) return std.fmt.allocPrint(a, "{{\"listIndexes\": {s}}}", .{coll});
        return self.failFmt("db.{s}.{s}() isn't supported here; send the command document instead", .{ call.collection, m });
    }

    fn run(ptr: *anyopaque, gpa: std.mem.Allocator, stmt_in: []const u8, params: []const driver.Param) Error!driver.ResultSet {
        _ = params;
        const self = from(ptr);
        if (self.broken) return self.failWith("The connection to the server was lost; reconnect");
        var result: driver.ResultSet = .init(gpa);
        errdefer result.deinit();
        const a = result.arena.allocator();
        const stmt = std.mem.trim(u8, stmt_in, " \t\r\n;");
        // `use <db>` switches the database, as mongosh does.
        if (std.mem.startsWith(u8, stmt, "use ")) {
            self.setDb(std.mem.trim(u8, stmt[4..], " "));
            result.affected = 0;
            return result;
        }
        const json = if (stmt.len > 0 and stmt[0] == '{') stmt else if (parseCall(stmt)) |call| try self.callCommand(a, call) else return self.failWith("Write a db.<collection>.<method>(…) call or a command document");
        const doc = try self.jsonCommand(a, json);
        const reply = try self.command(a, doc);
        try layout(a, &result, reply);
        return result;
    }

    fn tables(ptr: *anyopaque, arena: std.mem.Allocator) Error![]driver.TableInfo {
        const self = from(ptr);
        var scratch: std.heap.ArenaAllocator = .init(self.gpa);
        defer scratch.deinit();
        const doc = try self.jsonCommand(scratch.allocator(), "{\"listCollections\": 1, \"nameOnly\": true}");
        const reply = try self.command(scratch.allocator(), doc);
        var out: std.ArrayList(driver.TableInfo) = .empty;
        const batch = firstBatch(reply) orelse return out.items;
        var it = batch.iterator();
        while (it.next()) |e| if (bson.asDoc(e)) |d| {
            const name = if (d.get("name")) |n| bson.asString(n) orelse continue else continue;
            const kind: driver.ObjectKind = if (d.get("type")) |t| (if (std.mem.eql(u8, bson.asString(t) orelse "", "view")) .view else .table) else .table;
            try out.append(arena, .{ .name = try arena.dupe(u8, name), .kind = kind });
        };
        std.mem.sort(driver.TableInfo, out.items, {}, struct {
            fn less(_: void, x: driver.TableInfo, y: driver.TableInfo) bool {
                return std.mem.order(u8, x.name, y.name) == .lt;
            }
        }.less);
        return out.items;
    }

    /// The fields of 50 documents, with the type of the first value seen.
    fn columns(ptr: *anyopaque, arena: std.mem.Allocator, table: []const u8) Error![]driver.ColumnInfo {
        const self = from(ptr);
        var scratch: std.heap.ArenaAllocator = .init(self.gpa);
        defer scratch.deinit();
        const sa = scratch.allocator();
        const q = try std.fmt.allocPrint(sa, "{{\"find\": {s}, \"limit\": 50}}", .{try std.json.Stringify.valueAlloc(sa, table, .{})});
        const reply = try self.command(sa, try self.jsonCommand(sa, q));
        var out: std.ArrayList(driver.ColumnInfo) = .empty;
        const batch = firstBatch(reply) orelse return out.items;
        var it = batch.iterator();
        while (it.next()) |e| if (bson.asDoc(e)) |d| {
            var fi = d.iterator();
            while (fi.next()) |f| {
                for (out.items) |c| {
                    if (std.mem.eql(u8, c.name, f.key)) break;
                } else try out.append(arena, .{ .name = try arena.dupe(u8, f.key), .type_name = typeName(f.kind), .not_null = false, .default = null, .primary_key = std.mem.eql(u8, f.key, "_id") });
            }
        };
        return out.items;
    }

    fn indexes(ptr: *anyopaque, arena: std.mem.Allocator, table: []const u8) Error![]driver.IndexInfo {
        const self = from(ptr);
        var scratch: std.heap.ArenaAllocator = .init(self.gpa);
        defer scratch.deinit();
        const sa = scratch.allocator();
        const q = try std.fmt.allocPrint(sa, "{{\"listIndexes\": {s}}}", .{try std.json.Stringify.valueAlloc(sa, table, .{})});
        const reply = self.command(sa, try self.jsonCommand(sa, q)) catch return &.{};
        var out: std.ArrayList(driver.IndexInfo) = .empty;
        const batch = firstBatch(reply) orelse return out.items;
        var it = batch.iterator();
        while (it.next()) |e| if (bson.asDoc(e)) |d| {
            var keys: std.ArrayList(u8) = .empty;
            if (d.get("key")) |k| try bson.text(arena, &keys, k, false);
            try out.append(arena, .{
                .name = try arena.dupe(u8, if (d.get("name")) |n| bson.asString(n) orelse "" else ""),
                .unique = if (d.get("unique")) |u| (bson.asInt(u) orelse 0) != 0 else false,
                .columns = keys.items,
            });
        };
        return out.items;
    }

    fn ddl(_: *anyopaque, _: std.mem.Allocator, _: []const u8) Error!?[]const u8 {
        return null;
    }
    fn foreignKeys(_: *anyopaque, _: std.mem.Allocator, _: []const u8) Error![]driver.ForeignKey {
        return &.{};
    }
    fn routines(_: *anyopaque, _: std.mem.Allocator) Error![]driver.Routine {
        return &.{};
    }

    fn schemas(ptr: *anyopaque, arena: std.mem.Allocator) Error!Conn.Schemas {
        const self = from(ptr);
        var scratch: std.heap.ArenaAllocator = .init(self.gpa);
        defer scratch.deinit();
        var b: bson.Builder = .{};
        const sa = scratch.allocator();
        try b.begin(sa);
        try b.int32(sa, "listDatabases", 1);
        try b.boolean(sa, "nameOnly", true);
        try b.string(sa, "$db", "admin");
        try b.end(sa);
        const reply = self.command(sa, b.out.items) catch return .{};
        var names: std.ArrayList([]const u8) = .empty;
        const list = if (reply.get("databases")) |d| bson.asDoc(d) orelse return .{} else return .{};
        var it = list.iterator();
        while (it.next()) |e| if (bson.asDoc(e)) |d| if (d.get("name")) |n| if (bson.asString(n)) |s| {
            try names.append(arena, try arena.dupe(u8, s));
        };
        return .{ .names = names.items, .current = try arena.dupe(u8, self.db()) };
    }

    fn useSchema(ptr: *anyopaque, name: []const u8) Error!void {
        from(ptr).setDb(name);
    }
};

fn typeName(kind: u8) []const u8 {
    return switch (kind) {
        1 => "double",
        2 => "string",
        3 => "object",
        4 => "array",
        5 => "binData",
        7 => "objectId",
        8 => "bool",
        9 => "date",
        10 => "null",
        16 => "int",
        18 => "long",
        19 => "decimal",
        else => "mixed",
    };
}

fn firstBatch(reply: bson.Doc) ?bson.Doc {
    const cur = bson.asDoc(reply.get("cursor") orelse return null) orelse return null;
    return bson.asDoc(cur.get("firstBatch") orelse return null);
}

/// A reply as rows: a cursor's documents by their top-level fields, a
/// write's counts, or the reply itself.
fn layout(a: std.mem.Allocator, rs: *driver.ResultSet, reply: bson.Doc) !void {
    if (firstBatch(reply)) |batch| {
        var names: std.ArrayList([]const u8) = .empty;
        var docs: std.ArrayList(bson.Doc) = .empty;
        var it = batch.iterator();
        while (it.next()) |e| if (bson.asDoc(e)) |d| {
            if (docs.items.len >= max_docs) {
                rs.truncated = true;
                break;
            }
            try docs.append(a, d);
            var fi = d.iterator();
            while (fi.next()) |f| {
                for (names.items) |n| {
                    if (std.mem.eql(u8, n, f.key)) break;
                } else try names.append(a, f.key);
            }
        };
        rs.columns = names.items;
        var cells: std.ArrayList(driver.Cell) = .empty;
        for (docs.items) |d| {
            for (names.items) |n| {
                const e = d.get(n) orelse {
                    try cells.append(a, .{ .text = "", .is_null = true });
                    continue;
                };
                var t: std.ArrayList(u8) = .empty;
                try bson.text(a, &t, e, false);
                try cells.append(a, .{ .text = t.items, .is_null = e.kind == 10, .number = bson.isNumber(e) });
            }
            rs.row_count += 1;
        }
        rs.cells = cells.items;
        return;
    }
    if (reply.get("n")) |n| if (reply.get("cursor") == null) {
        // A write: its count; with nothing else to show, no columns.
        rs.affected = bson.asInt(n) orelse 0;
        if (reply.get("values") == null) return;
    };
    // Any other reply: its fields as one row.
    var names: std.ArrayList([]const u8) = .empty;
    var cells: std.ArrayList(driver.Cell) = .empty;
    var it = reply.iterator();
    while (it.next()) |e| {
        try names.append(a, e.key);
        var t: std.ArrayList(u8) = .empty;
        try bson.text(a, &t, e, false);
        try cells.append(a, .{ .text = t.items, .number = bson.isNumber(e) });
    }
    rs.columns = names.items;
    rs.cells = cells.items;
    rs.row_count = 1;
}

test "mongosh calls" {
    const c = parseCall("db.users.find({age: {$gt: 30}}, {name: 1})").?;
    try std.testing.expectEqualStrings("users", c.collection);
    try std.testing.expectEqualStrings("find", c.method);
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const args = try splitArgs(arena.allocator(), c.args);
    try std.testing.expectEqual(@as(usize, 2), args.len);
    try std.testing.expect(isRead("db.users.find({})"));
    try std.testing.expect(!isRead("db.users.deleteMany({})"));
    try std.testing.expect(!isRead("db.users.aggregate([{$out: 'x'}])"));
}
