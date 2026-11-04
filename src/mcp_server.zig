//! The MCP server: Streamable HTTP on 127.0.0.1 only, behind a bearer
//! token, so that Claude Desktop, Cursor or another MCP client can read
//! the saved connections' databases. Read-only: `run_query` refuses every
//! statement that doesn't read (`safety.isRead`), and the server opens
//! connections of its own, read-only, in its thread.
const std = @import("std");
const driver = @import("driver.zig");
const store_mod = @import("store.zig");
const connect = @import("connect.zig");
const safety = @import("safety.zig");
const formats = @import("formats.zig");

const net = std.Io.net;
pub const protocol_version = "2025-06-18";
const max_rows = 200;

pub const Server = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    listener: net.Server,
    port: u16,
    token: [64]u8,
    /// The connections clients may use, copied when the server starts.
    arena: std.heap.ArenaAllocator,
    connections: []store_mod.Saved = &.{},
    running: std.atomic.Value(bool) = .init(true),
    thread: ?std.Thread = null,

    /// Listens on 127.0.0.1:`port` (0: any free port) for `token`.
    pub fn start(gpa: std.mem.Allocator, io: std.Io, port: u16, token: []const u8, conns: []const store_mod.Saved) !*Server {
        const s = try gpa.create(Server);
        errdefer gpa.destroy(s);
        const addr = try net.IpAddress.parse("127.0.0.1", port);
        s.* = .{ .gpa = gpa, .io = io, .listener = try addr.listen(io, .{ .reuse_address = true }), .port = 0, .token = undefined, .arena = .init(gpa) };
        s.port = s.listener.socket.address.getPort();
        @memset(&s.token, 0);
        @memcpy(s.token[0..@min(token.len, 64)], token[0..@min(token.len, 64)]);
        const a = s.arena.allocator();
        const copy = try a.alloc(store_mod.Saved, conns.len);
        for (conns, copy) |c, *o| {
            o.* = c;
            o.name = try a.dupe(u8, c.name);
            o.path = try a.dupe(u8, c.path);
            o.host = try a.dupe(u8, c.host);
            o.user = try a.dupe(u8, c.user);
            o.database = try a.dupe(u8, c.database);
            // Clients read; nothing they send writes.
            o.read_only = true;
            o.ssh = false;
        }
        s.connections = copy;
        s.thread = try std.Thread.spawn(.{}, loop, .{s});
        return s;
    }

    pub fn stop(s: *Server) void {
        s.running.store(false, .release);
        // Wake the accept with a connection of our own.
        if (net.IpAddress.parse("127.0.0.1", s.port)) |addr| {
            if (addr.connect(s.io, .{ .mode = .stream })) |st| st.close(s.io) else |_| {}
        } else |_| {}
        if (s.thread) |t| t.join();
        s.listener.deinit(s.io);
        s.arena.deinit();
        s.gpa.destroy(s);
    }

    fn tokenText(s: *const Server) []const u8 {
        const n = std.mem.indexOfScalar(u8, &s.token, 0) orelse s.token.len;
        return s.token[0..n];
    }

    fn loop(s: *Server) void {
        while (s.running.load(.acquire)) {
            const stream = s.listener.accept(s.io) catch continue;
            defer stream.close(s.io);
            if (!s.running.load(.acquire)) return;
            s.serve(stream) catch {};
        }
    }

    fn serve(s: *Server, stream: net.Stream) !void {
        var rbuf: [16 * 1024]u8 = undefined;
        var wbuf: [16 * 1024]u8 = undefined;
        var sr = stream.reader(s.io, &rbuf);
        var sw = stream.writer(s.io, &wbuf);
        var http: std.http.Server = .init(&sr.interface, &sw.interface);
        while (true) {
            var req = http.receiveHead() catch return;
            var arena: std.heap.ArenaAllocator = .init(s.gpa);
            defer arena.deinit();
            const a = arena.allocator();
            var authorized = false;
            var it = req.iterateHeaders();
            while (it.next()) |h| if (std.ascii.eqlIgnoreCase(h.name, "authorization")) {
                const want = std.fmt.allocPrint(a, "Bearer {s}", .{s.tokenText()}) catch "";
                authorized = s.tokenText().len > 0 and std.crypto.timing_safe.eql([64]u8, padded(h.value), padded(want));
            };
            if (!authorized) {
                try req.respond("{\"error\":\"unauthorized\"}", .{ .status = .unauthorized, .extra_headers = &.{.{ .name = "content-type", .value = "application/json" }} });
                continue;
            }
            if (req.head.method != .POST) {
                try req.respond("", .{ .status = .method_not_allowed, .extra_headers = &.{.{ .name = "allow", .value = "POST" }} });
                continue;
            }
            var body_buf: [8192]u8 = undefined;
            const body_reader = req.readerExpectNone(&body_buf);
            const len: usize = @intCast(@min(req.head.content_length orelse 0, 4 << 20));
            const body = a.alloc(u8, len) catch return;
            body_reader.readSliceAll(body) catch return;
            const reply = s.handle(a, body);
            if (reply) |text| {
                try req.respond(text, .{ .extra_headers = &.{.{ .name = "content-type", .value = "application/json" }} });
            } else try req.respond("", .{ .status = .accepted });
            if (!req.head.keep_alive) return;
        }
    }

    fn padded(v: []const u8) [64]u8 {
        var out: [64]u8 = @splat(0);
        @memcpy(out[0..@min(v.len, 64)], v[0..@min(v.len, 64)]);
        return out;
    }

    /// A JSON-RPC message's reply (null for a notification).
    pub fn handle(s: *Server, a: std.mem.Allocator, body: []const u8) ?[]const u8 {
        const parsed = std.json.parseFromSliceLeaky(std.json.Value, a, body, .{}) catch return rpcError(a, .null, -32700, "Parse error");
        const obj = if (parsed == .object) parsed.object else return rpcError(a, .null, -32600, "Invalid request");
        const id = obj.get("id") orelse return null;
        const method = if (obj.get("method")) |m| (if (m == .string) m.string else "") else "";
        const params = obj.get("params");
        if (std.mem.eql(u8, method, "initialize")) {
            return result(a, id, .{
                .protocolVersion = protocol_version,
                .capabilities = .{ .tools = .{} },
                .serverInfo = .{ .name = "mydatabase", .version = "0.1.0" },
                .instructions = "Read-only access to the databases saved in mydatabase. Start with list_connections.",
            });
        }
        if (std.mem.eql(u8, method, "ping")) return result(a, id, .{});
        if (std.mem.eql(u8, method, "tools/list")) return result(a, id, .{ .tools = tool_list });
        if (std.mem.eql(u8, method, "tools/call")) {
            const p = if (params) |v| (if (v == .object) v.object else null) else null;
            const name = if (p) |o| (if (o.get("name")) |n| (if (n == .string) n.string else "") else "") else "";
            const args = if (p) |o| (if (o.get("arguments")) |x| (if (x == .object) x.object else null) else null) else null;
            const out = s.call(a, name, args);
            return result(a, id, .{ .content = &[_]struct { type: []const u8, text: []const u8 }{.{ .type = "text", .text = out.text }}, .isError = out.failed });
        }
        return rpcError(a, id, -32601, "Method not found");
    }

    const Out = struct { text: []const u8, failed: bool = false };

    fn arg(args: ?std.json.ObjectMap, key: []const u8) []const u8 {
        const o = args orelse return "";
        const v = o.get(key) orelse return "";
        return if (v == .string) v.string else "";
    }

    fn find(s: *Server, name: []const u8) ?store_mod.Saved {
        for (s.connections) |c| if (std.mem.eql(u8, c.name, name)) return c;
        return null;
    }

    fn call(s: *Server, a: std.mem.Allocator, name: []const u8, args: ?std.json.ObjectMap) Out {
        if (std.mem.eql(u8, name, "list_connections")) {
            var out: std.ArrayList(u8) = .empty;
            for (s.connections) |c| out.print(a, "{s} ({s}){s}\n", .{ c.name, c.kind.label(), "" }) catch {};
            return .{ .text = if (out.items.len > 0) out.items else "No saved connections." };
        }
        const saved = s.find(arg(args, "connection")) orelse return .{ .text = "Unknown connection: call list_connections for the names.", .failed = true };
        var why: connect.Failure = .{};
        const conn = connect.open(s.gpa, s.io, saved, null, &why) orelse return .{ .text = a.dupe(u8, why.text()) catch "Couldn't connect", .failed = true };
        defer conn.close();
        if (std.mem.eql(u8, name, "list_tables")) {
            const tables = conn.tables(a) catch return .{ .text = a.dupe(u8, conn.lastError()) catch "", .failed = true };
            var out: std.ArrayList(u8) = .empty;
            for (tables) |t| out.print(a, "{s}{s}\n", .{ t.name, if (t.kind == .view) " (view)" else "" }) catch {};
            return .{ .text = out.items };
        }
        if (std.mem.eql(u8, name, "describe_table")) {
            const table = arg(args, "table");
            const cols = conn.columns(a, table) catch return .{ .text = a.dupe(u8, conn.lastError()) catch "", .failed = true };
            var out: std.ArrayList(u8) = .empty;
            for (cols) |c| out.print(a, "{s} {s}{s}{s}{s}\n", .{ c.name, c.type_name, if (c.not_null) " NOT NULL" else "", if (c.primary_key) " PRIMARY KEY" else "", if (c.default) |d| a.dupe(u8, d) catch "" else "" }) catch {};
            for (conn.foreignKeys(a, table) catch &.{}) |fk| out.print(a, "FOREIGN KEY {s} -> {s}({s})\n", .{ fk.column, fk.ref_table, fk.ref_column }) catch {};
            if (conn.ddl(a, table) catch null) |d| out.print(a, "\n{s}\n", .{d}) catch {};
            return .{ .text = out.items };
        }
        if (std.mem.eql(u8, name, "get_table_ddl")) {
            const text = conn.ddl(a, arg(args, "table")) catch return .{ .text = a.dupe(u8, conn.lastError()) catch "", .failed = true };
            return .{ .text = text orelse "The engine keeps no statement for this table." };
        }
        if (std.mem.eql(u8, name, "list_indexes")) {
            const list = conn.indexes(a, arg(args, "table")) catch return .{ .text = a.dupe(u8, conn.lastError()) catch "", .failed = true };
            var out: std.ArrayList(u8) = .empty;
            for (list) |i| out.print(a, "{s}{s}: {s}\n", .{ i.name, if (i.unique) " (unique)" else "", i.columns }) catch {};
            return .{ .text = if (out.items.len > 0) out.items else "No indexes." };
        }
        if (std.mem.eql(u8, name, "list_foreign_keys")) {
            const table = arg(args, "table");
            var out: std.ArrayList(u8) = .empty;
            for (conn.foreignKeys(a, table) catch &.{}) |fk| out.print(a, "{s} -> {s}({s})\n", .{ fk.column, fk.ref_table, fk.ref_column }) catch {};
            for (conn.referencing(a, table) catch &.{}) |r| out.print(a, "{s}({s}) -> {s}\n", .{ r.table, r.column, r.ref_column }) catch {};
            return .{ .text = if (out.items.len > 0) out.items else "No foreign keys." };
        }
        if (std.mem.eql(u8, name, "search_schema")) {
            const q = arg(args, "text");
            const tables = conn.tables(a) catch return .{ .text = a.dupe(u8, conn.lastError()) catch "", .failed = true };
            var out: std.ArrayList(u8) = .empty;
            for (tables) |t| if (std.ascii.findIgnoreCase(t.name, q) != null) out.print(a, "{s}{s}\n", .{ t.name, if (t.kind == .view) " (view)" else "" }) catch {};
            return .{ .text = if (out.items.len > 0) out.items else "No table's name holds that." };
        }
        if (std.mem.eql(u8, name, "list_schemas")) {
            const found = conn.schemas(a) catch return .{ .text = a.dupe(u8, conn.lastError()) catch "", .failed = true };
            var out: std.ArrayList(u8) = .empty;
            for (found.names) |n| out.print(a, "{s}{s}\n", .{ n, if (std.mem.eql(u8, n, found.current)) " (current)" else "" }) catch {};
            return .{ .text = if (out.items.len > 0) out.items else "This engine has no schemas to choose from." };
        }
        if (std.mem.eql(u8, name, "list_routines")) {
            const found = conn.routines(a) catch return .{ .text = a.dupe(u8, conn.lastError()) catch "", .failed = true };
            var out: std.ArrayList(u8) = .empty;
            for (found) |r| out.print(a, "{s} ({s}){s}{s}\n", .{ r.name, r.kind, if (r.table.len > 0) " on " else "", r.table }) catch {};
            return .{ .text = if (out.items.len > 0) out.items else "No routines or triggers." };
        }
        if (std.mem.eql(u8, name, "explain_query")) {
            const sql = std.mem.trim(u8, arg(args, "sql"), " \r\n\t;");
            if (!safety.isRead(sql)) return .{ .text = "Refused: this server only explains statements that read.", .failed = true };
            // Oracle's EXPLAIN PLAN writes to PLAN_TABLE, so it isn't a read.
            const prefix: ?[]const u8 = switch (saved.kind) {
                .sqlite => "EXPLAIN QUERY PLAN ",
                .postgres, .mysql, .clickhouse, .duckdb => "EXPLAIN ",
                else => null,
            };
            const head = prefix orelse return .{ .text = "This engine's plans can't be read without writing.", .failed = true };
            var rs = conn.run(s.gpa, std.fmt.allocPrint(a, "{s}{s}", .{ head, sql }) catch "", &.{}) catch return .{ .text = a.dupe(u8, conn.lastError()) catch "", .failed = true };
            defer rs.deinit();
            return .{ .text = formats.toOwned(a, .{ .rs = &rs }, .json) catch "" };
        }
        if (std.mem.eql(u8, name, "run_query")) {
            const sql = std.mem.trim(u8, arg(args, "sql"), " \r\n\t;");
            if (!safety.isRead(sql)) return .{ .text = "Refused: this server only runs statements that read (SELECT, WITH, EXPLAIN, read-only PRAGMA).", .failed = true };
            var rs = conn.run(s.gpa, sql, &.{}) catch return .{ .text = a.dupe(u8, conn.lastError()) catch "", .failed = true };
            defer rs.deinit();
            const n = @min(rs.row_count, max_rows);
            const rows = a.alloc(usize, n) catch return .{ .text = "", .failed = true };
            for (rows, 0..) |*r, i| r.* = i;
            const json = formats.toOwned(a, .{ .rs = &rs, .rows = rows }, .json) catch return .{ .text = "", .failed = true };
            const note = if (rs.row_count > max_rows) std.fmt.allocPrint(a, "\n(first {d} of {d} rows)", .{ max_rows, rs.row_count }) catch "" else "";
            return .{ .text = std.fmt.allocPrint(a, "{s}{s}", .{ json, note }) catch json };
        }
        return .{ .text = "Unknown tool", .failed = true };
    }
};

const Schema = struct {
    type: []const u8 = "object",
    properties: std.json.Value,
    required: []const []const u8,
};

fn props(comptime spec: []const [2][]const u8) []const u8 {
    comptime var out: []const u8 = "{";
    inline for (spec, 0..) |p, i| out = out ++ (if (i > 0) "," else "") ++ "\"" ++ p[0] ++ "\":{\"type\":\"string\",\"description\":\"" ++ p[1] ++ "\"}";
    return out ++ "}";
}

const Tool = struct {
    name: []const u8,
    description: []const u8,
    inputSchema: struct { type: []const u8 = "object", properties: std.json.Value = .null, required: []const []const u8 = &.{} },
};

const table_args = "{\"type\":\"object\",\"properties\":" ++ props(&.{ .{ "connection", "A name from list_connections" }, .{ "table", "The table's name" } }) ++ ",\"required\":[\"connection\",\"table\"]}";

const tool_list = [_]struct { name: []const u8, description: []const u8, inputSchema: RawJson }{
    .{ .name = "list_connections", .description = "The databases saved in mydatabase, by name and engine.", .inputSchema = .{ .raw = "{\"type\":\"object\",\"properties\":{}}" } },
    .{ .name = "list_tables", .description = "The tables and views of a connection.", .inputSchema = .{ .raw = "{\"type\":\"object\",\"properties\":" ++ props(&.{.{ "connection", "A name from list_connections" }}) ++ ",\"required\":[\"connection\"]}" } },
    .{ .name = "describe_table", .description = "A table's columns, keys, foreign keys and CREATE statement.", .inputSchema = .{ .raw = "{\"type\":\"object\",\"properties\":" ++ props(&.{ .{ "connection", "A name from list_connections" }, .{ "table", "The table's name" } }) ++ ",\"required\":[\"connection\",\"table\"]}" } },
    .{ .name = "get_table_ddl", .description = "The statement that makes a table.", .inputSchema = .{ .raw = table_args } },
    .{ .name = "list_indexes", .description = "A table's indexes and their columns.", .inputSchema = .{ .raw = table_args } },
    .{ .name = "list_foreign_keys", .description = "The foreign keys of a table, and those pointing at it.", .inputSchema = .{ .raw = table_args } },
    .{ .name = "search_schema", .description = "Tables and views whose names hold some text.", .inputSchema = .{ .raw = "{\"type\":\"object\",\"properties\":" ++ props(&.{ .{ "connection", "A name from list_connections" }, .{ "text", "What a table's name holds" } }) ++ ",\"required\":[\"connection\",\"text\"]}" } },
    .{ .name = "list_schemas", .description = "The schemas or databases of a connection.", .inputSchema = .{ .raw = "{\"type\":\"object\",\"properties\":" ++ props(&.{.{ "connection", "A name from list_connections" }}) ++ ",\"required\":[\"connection\"]}" } },
    .{ .name = "list_routines", .description = "The functions, procedures and triggers of a connection.", .inputSchema = .{ .raw = "{\"type\":\"object\",\"properties\":" ++ props(&.{.{ "connection", "A name from list_connections" }}) ++ ",\"required\":[\"connection\"]}" } },
    .{ .name = "explain_query", .description = "The plan of one statement that reads, without running it.", .inputSchema = .{ .raw = "{\"type\":\"object\",\"properties\":" ++ props(&.{ .{ "connection", "A name from list_connections" }, .{ "sql", "One statement that reads" } }) ++ ",\"required\":[\"connection\",\"sql\"]}" } },
    .{ .name = "run_query", .description = "Runs one read-only SQL statement (SELECT, WITH, EXPLAIN) and returns up to 200 rows as JSON.", .inputSchema = .{ .raw = "{\"type\":\"object\",\"properties\":" ++ props(&.{ .{ "connection", "A name from list_connections" }, .{ "sql", "One statement that reads" } }) ++ ",\"required\":[\"connection\",\"sql\"]}" } },
};

/// JSON written as it is.
const RawJson = struct {
    raw: []const u8,
    pub fn jsonStringify(v: RawJson, w: anytype) !void {
        try w.beginWriteRaw();
        try w.writer.writeAll(v.raw);
        w.endWriteRaw();
    }
};

fn result(a: std.mem.Allocator, id: std.json.Value, value: anytype) []const u8 {
    return std.json.Stringify.valueAlloc(a, .{ .jsonrpc = "2.0", .id = id, .result = value }, .{}) catch "";
}

fn rpcError(a: std.mem.Allocator, id: std.json.Value, code: i32, message: []const u8) []const u8 {
    return std.json.Stringify.valueAlloc(a, .{ .jsonrpc = "2.0", .id = id, .@"error" = .{ .code = code, .message = message } }, .{}) catch "";
}

/// A new random token, as hex.
pub fn newToken(io: std.Io) [64]u8 {
    var raw: [32]u8 = undefined;
    io.random(&raw);
    return std.fmt.bytesToHex(raw, .lower);
}

test "mcp over http" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "x.db", .data = "" });
    const path = try tmp.dir.realPathFileAlloc(io, "x.db", gpa);
    defer gpa.free(path);
    {
        var msg: []const u8 = "";
        const c = @import("sqlite_driver.zig").SqliteConn.open(gpa, path, false, &msg) catch return error.SkipZigTest;
        var r = try c.run(gpa, "CREATE TABLE t (id INTEGER PRIMARY KEY, name TEXT)", &.{});
        r.deinit();
        var r2 = try c.run(gpa, "INSERT INTO t (name) VALUES ('Ada')", &.{});
        r2.deinit();
        c.close();
    }
    const token = newToken(io);
    const server = try Server.start(gpa, io, 0, &token, &.{.{ .id = 1, .name = "local", .path = path }});
    defer server.stop();

    var client: std.http.Client = .{ .allocator = gpa, .io = io };
    defer client.deinit();
    const url = try std.fmt.allocPrint(gpa, "http://127.0.0.1:{d}/mcp", .{server.port});
    defer gpa.free(url);
    const auth = try std.fmt.allocPrint(gpa, "Bearer {s}", .{token});
    defer gpa.free(auth);
    const Ask = struct {
        fn post(cl: *std.http.Client, u: []const u8, au: []const u8, body: []const u8, out: *std.Io.Writer.Allocating) !std.http.Status {
            const r = try cl.fetch(.{ .location = .{ .url = u }, .method = .POST, .payload = body, .response_writer = &out.writer, .extra_headers = &.{ .{ .name = "authorization", .value = au }, .{ .name = "content-type", .value = "application/json" } } });
            return r.status;
        }
    };
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    try std.testing.expectEqual(std.http.Status.ok, try Ask.post(&client, url, auth, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/list\"}", &out));
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "run_query") != null);
    out.clearRetainingCapacity();
    _ = try Ask.post(&client, url, auth, "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tools/call\",\"params\":{\"name\":\"run_query\",\"arguments\":{\"connection\":\"local\",\"sql\":\"SELECT name FROM t\"}}}", &out);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "Ada") != null);
    out.clearRetainingCapacity();
    _ = try Ask.post(&client, url, auth, "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"tools/call\",\"params\":{\"name\":\"run_query\",\"arguments\":{\"connection\":\"local\",\"sql\":\"DELETE FROM t\"}}}", &out);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "Refused") != null);
    out.clearRetainingCapacity();
    try std.testing.expectEqual(std.http.Status.unauthorized, try Ask.post(&client, url, "Bearer nope", "{}", &out));
}
