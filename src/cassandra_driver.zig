//! The Cassandra driver: CQL over the native protocol v4 (`cql_proto.zig`)
//! on a stream of `transport.zig` (so TLS too), in Zig alone. Logs in with
//! PasswordAuthenticator, reads the schema from `system_schema`, pages
//! results until `driver.rowLimit()`. Keyspaces are the schemas.
const std = @import("std");
const driver = @import("driver.zig");
const transport = @import("transport.zig");
const cql = @import("cql_proto.zig");

const Conn = driver.Conn;
const Error = Conn.Error;

pub const Options = struct {
    host: []const u8 = "localhost",
    port: u16 = 9042,
    user: []const u8 = "",
    password: []const u8 = "",
    keyspace: []const u8 = "",
    tls: transport.Mode = .off,
};

const consistency_one: u16 = 0x0001;
const page_size: i32 = 5000;

pub const CassConn = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    t: transport.Transport = undefined,
    keyspace: [256]u8 = undefined,
    keyspace_len: usize = 0,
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
        const self = try gpa.create(CassConn);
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

    fn connect(self: *CassConn, o: Options) !void {
        self.t.connect(self.io, o.host, o.port) catch |e| return self.failFmt("Couldn't reach {s}:{d} ({s})", .{ o.host, o.port, @errorName(e) });
        errdefer self.t.close(self.gpa);
        if (o.tls != .off) self.t.startTls(self.gpa, o.host, o.tls) catch |e| {
            if (o.tls != .prefer) return self.failFmt("TLS handshake failed ({s})", .{@errorName(e)});
            self.t.close(self.gpa);
            self.t.connect(self.io, o.host, o.port) catch return self.lost();
        };
        var arena: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        var b: cql.Body = .{};
        try b.short(a, 1);
        try b.string(a, "CQL_VERSION");
        try b.string(a, "3.0.0");
        var reply = try self.request(a, .startup, b.out.items);
        if (reply.op == .authenticate) {
            var tok: std.ArrayList(u8) = .empty;
            try tok.append(a, 0);
            try tok.appendSlice(a, o.user);
            try tok.append(a, 0);
            try tok.appendSlice(a, o.password);
            var ab: cql.Body = .{};
            try ab.bytes(a, tok.items);
            reply = try self.request(a, .auth_response, ab.out.items);
            if (reply.op != .auth_success) return self.failWith("The server asked for more than a user name and password");
        } else if (reply.op != .ready) return self.failWith("The server didn't answer STARTUP");
        if (o.keyspace.len > 0) try useSchema(self, o.keyspace);
    }

    const Frame = struct { op: cql.Opcode, body: []const u8 };

    /// Sends one request and reads its response; an ERROR is `error.Failed`.
    fn request(self: *CassConn, a: std.mem.Allocator, op: cql.Opcode, body: []const u8) error{ Failed, OutOfMemory }!Frame {
        if (self.broken) return self.failWith("The connection to the server was lost; reconnect");
        const w = self.t.writer();
        w.writeAll(&cql.header(op, 0, body.len)) catch return self.lost();
        w.writeAll(body) catch return self.lost();
        self.t.flush() catch return self.lost();
        while (true) {
            const r = self.t.reader();
            const h = r.takeArray(cql.header_len) catch return self.lost();
            const len = std.mem.readInt(i32, h[5..9], .big);
            if (len < 0 or len > 256 << 20) return self.lost();
            const stream = std.mem.readInt(i16, h[2..4], .big);
            const resp_op: cql.Opcode = @enumFromInt(h[4]);
            const buf = try a.alloc(u8, @intCast(len));
            r.readSliceAll(buf) catch return self.lost();
            if (h[1] & 0x01 != 0) return self.failWith("The server compressed a frame it wasn't asked to");
            if (stream < 0) continue; // An event.
            if (resp_op == .@"error") {
                var rd: cql.Reader = .{ .buf = buf };
                _ = rd.int() catch 0;
                return self.failWith(rd.string() catch "The server reported an error");
            }
            return .{ .op = resp_op, .body = buf };
        }
    }

    fn lost(self: *CassConn) error{Failed} {
        self.broken = true;
        return self.failWith("The connection to the server was lost");
    }

    fn failWith(self: *CassConn, msg: []const u8) error{Failed} {
        self.err_len = @min(msg.len, self.err_buf.len);
        @memcpy(self.err_buf[0..self.err_len], msg[0..self.err_len]);
        return error.Failed;
    }

    fn failFmt(self: *CassConn, comptime fmt: []const u8, args: anytype) error{Failed} {
        const s = std.fmt.bufPrint(&self.err_buf, fmt, args) catch self.err_buf[0..];
        self.err_len = s.len;
        return error.Failed;
    }

    fn from(ptr: *anyopaque) *CassConn {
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

    /// The protocol has no way to stop a query; it ends at its timeout.
    fn interrupt(_: *anyopaque) void {}

    fn currentKeyspace(self: *CassConn) []const u8 {
        return self.keyspace[0..self.keyspace_len];
    }

    fn run(ptr: *anyopaque, gpa: std.mem.Allocator, sql: []const u8, params: []const driver.Param) Error!driver.ResultSet {
        const self = from(ptr);
        var result: driver.ResultSet = .init(gpa);
        errdefer result.deinit();
        const a = result.arena.allocator();
        const text = std.mem.trimEnd(u8, try driver.interpolate(a, sql, params), " \t\r\n;");
        var scratch: std.heap.ArenaAllocator = .init(gpa);
        defer scratch.deinit();
        var cells: std.ArrayList(driver.Cell) = .empty;
        var paging: ?[]const u8 = null;
        var types: []const cql.Type = &.{};
        while (true) {
            const s = scratch.allocator();
            var b: cql.Body = .{};
            try b.longString(s, text);
            try b.short(s, consistency_one);
            try b.byte(s, 0x04 | @as(u8, if (paging != null) 0x08 else 0));
            try b.int(s, page_size);
            if (paging) |p| try b.bytes(s, p);
            const reply = try self.request(s, .query, b.out.items);
            if (reply.op != .result) return self.failWith("The server answered a query with something else");
            var r: cql.Reader = .{ .buf = reply.body };
            const kind = r.int() catch return self.failWith("A malformed result");
            switch (kind) {
                0x0002 => {},
                0x0003 => {
                    const ks = r.string() catch "";
                    self.keyspace_len = @min(ks.len, self.keyspace.len);
                    @memcpy(self.keyspace[0..self.keyspace_len], ks[0..self.keyspace_len]);
                    return result;
                },
                else => return result, // Void, Schema_change.
            }
            paging = null;
            readRows(a, &r, &result, &types, &cells, &paging) catch |e| switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return self.failWith("A malformed result"),
            };
            if (paging == null) break;
            if (result.row_count >= driver.rowLimit()) {
                result.truncated = true;
                break;
            }
            paging = try a.dupe(u8, paging.?);
            _ = scratch.reset(.retain_capacity);
        }
        result.cells = cells.items;
        return result;
    }

    /// Reads one page of a Rows result into `rs`; `paging` is set when more
    /// pages follow.
    fn readRows(a: std.mem.Allocator, r: *cql.Reader, rs: *driver.ResultSet, types: *[]const cql.Type, cells: *std.ArrayList(driver.Cell), paging: *?[]const u8) !void {
        const flags = try r.int();
        const ncols: usize = @intCast(@max(0, try r.int()));
        if (flags & 0x0002 != 0) paging.* = try r.bytes();
        if (flags & 0x0004 == 0) {
            const global = flags & 0x0001 != 0;
            if (global) {
                _ = try r.string();
                _ = try r.string();
            }
            const names = try a.alloc([]const u8, ncols);
            const ts = try a.alloc(cql.Type, ncols);
            for (names, ts) |*n, *t| {
                if (!global) {
                    _ = try r.string();
                    _ = try r.string();
                }
                n.* = try a.dupe(u8, try r.string());
                t.* = try cql.Type.read(a, r, 0);
            }
            rs.columns = names;
            types.* = ts;
        }
        if (types.len != ncols) return error.Malformed;
        const nrows: usize = @intCast(@max(0, try r.int()));
        for (0..nrows) |_| {
            if (rs.row_count >= driver.rowLimit()) {
                rs.truncated = true;
                paging.* = null;
                return;
            }
            for (types.*) |t| {
                const v = try r.bytes();
                try cells.append(a, if (v) |bytes| .{ .text = try cql.text(a, t, try a.dupe(u8, bytes), false), .number = t.numeric() } else .{ .text = "NULL", .is_null = true });
            }
            rs.row_count += 1;
        }
    }

    /// Runs a schema query of this keyspace.
    fn system(self: *CassConn, gpa: std.mem.Allocator, comptime q: []const u8, table: ?[]const u8) Error!driver.ResultSet {
        const ks = self.currentKeyspace();
        if (table) |t| return run(self, gpa, q ++ " WHERE keyspace_name = ? AND table_name = ?", &.{ .{ .text = ks }, .{ .text = t } });
        return run(self, gpa, q ++ " WHERE keyspace_name = ?", &.{.{ .text = ks }});
    }

    fn tables(ptr: *anyopaque, arena: std.mem.Allocator) Error![]driver.TableInfo {
        const self = from(ptr);
        if (self.keyspace_len == 0) return &.{};
        var out: std.ArrayList(driver.TableInfo) = .empty;
        var t = try self.system(self.gpa, "SELECT table_name FROM system_schema.tables", null);
        defer t.deinit();
        for (0..t.row_count) |i| try out.append(arena, .{ .name = try arena.dupe(u8, t.cell(i, 0).text), .kind = .table });
        if (self.system(self.gpa, "SELECT view_name FROM system_schema.views", null)) |v| {
            var views = v;
            defer views.deinit();
            for (0..views.row_count) |i| try out.append(arena, .{ .name = try arena.dupe(u8, views.cell(i, 0).text), .kind = .view });
        } else |_| {}
        std.mem.sort(driver.TableInfo, out.items, {}, struct {
            fn less(_: void, x: driver.TableInfo, y: driver.TableInfo) bool {
                return std.mem.order(u8, x.name, y.name) == .lt;
            }
        }.less);
        return out.items;
    }

    const Col = struct { info: driver.ColumnInfo, rank: u8, pos: i64 };

    /// Partition key first, then the clustering columns, then the rest.
    fn columns(ptr: *anyopaque, arena: std.mem.Allocator, table: []const u8) Error![]driver.ColumnInfo {
        const self = from(ptr);
        var r = try self.system(self.gpa, "SELECT column_name, type, kind, position FROM system_schema.columns", table);
        defer r.deinit();
        const cols = try arena.alloc(Col, r.row_count);
        for (cols, 0..) |*c, i| {
            const kind = r.cell(i, 2).text;
            const rank: u8 = if (std.mem.eql(u8, kind, "partition_key")) 0 else if (std.mem.eql(u8, kind, "clustering")) 1 else if (std.mem.eql(u8, kind, "static")) 2 else 3;
            c.* = .{
                .info = .{ .name = try arena.dupe(u8, r.cell(i, 0).text), .type_name = try arena.dupe(u8, r.cell(i, 1).text), .not_null = rank < 2, .default = null, .primary_key = rank < 2 },
                .rank = rank,
                .pos = std.fmt.parseInt(i64, r.cell(i, 3).text, 10) catch 0,
            };
        }
        std.mem.sort(Col, cols, {}, struct {
            fn less(_: void, x: Col, y: Col) bool {
                if (x.rank != y.rank) return x.rank < y.rank;
                if (x.rank < 2 and x.pos != y.pos) return x.pos < y.pos;
                return std.mem.order(u8, x.info.name, y.info.name) == .lt;
            }
        }.less);
        const out = try arena.alloc(driver.ColumnInfo, cols.len);
        for (out, cols) |*o, c| o.* = c.info;
        return out;
    }

    fn indexes(ptr: *anyopaque, arena: std.mem.Allocator, table: []const u8) Error![]driver.IndexInfo {
        const self = from(ptr);
        var r = self.system(self.gpa, "SELECT index_name, options FROM system_schema.indexes", table) catch return &.{};
        defer r.deinit();
        const out = try arena.alloc(driver.IndexInfo, r.row_count);
        for (out, 0..) |*o, i| o.* = .{ .name = try arena.dupe(u8, r.cell(i, 0).text), .unique = false, .columns = try arena.dupe(u8, r.cell(i, 1).text) };
        return out;
    }

    /// A CREATE TABLE written from the columns (Cassandra keeps none).
    fn ddl(ptr: *anyopaque, arena: std.mem.Allocator, table: []const u8) Error!?[]const u8 {
        const self = from(ptr);
        var scratch: std.heap.ArenaAllocator = .init(self.gpa);
        defer scratch.deinit();
        var r = try self.system(self.gpa, "SELECT column_name, type, kind, position FROM system_schema.columns", table);
        defer r.deinit();
        const cols = try columns(ptr, scratch.allocator(), table);
        if (cols.len == 0) return null;
        var out: std.ArrayList(u8) = .empty;
        try out.print(arena, "CREATE TABLE {s}.{s} (\n", .{ try driver.quote(arena, self.currentKeyspace(), '"'), try driver.quote(arena, table, '"') });
        for (cols) |c| try out.print(arena, "    {s} {s},\n", .{ try driver.quote(arena, c.name, '"'), c.type_name });
        // The partition key in parentheses, then the clustering columns.
        var pk: std.ArrayList(u8) = .empty;
        var ck: std.ArrayList(u8) = .empty;
        for (cols) |c| {
            if (!c.primary_key) continue;
            var partition = false;
            for (0..r.row_count) |i| if (std.mem.eql(u8, r.cell(i, 0).text, c.name)) {
                partition = std.mem.eql(u8, r.cell(i, 2).text, "partition_key");
            };
            const list = if (partition) &pk else &ck;
            if (list.items.len > 0) try list.appendSlice(arena, ", ");
            try list.appendSlice(arena, try driver.quote(arena, c.name, '"'));
        }
        try out.print(arena, "    PRIMARY KEY (({s}){s}{s})\n)", .{ pk.items, if (ck.items.len > 0) ", " else "", ck.items });
        return out.items;
    }

    fn foreignKeys(_: *anyopaque, _: std.mem.Allocator, _: []const u8) Error![]driver.ForeignKey {
        return &.{};
    }

    fn routines(ptr: *anyopaque, arena: std.mem.Allocator) Error![]driver.Routine {
        const self = from(ptr);
        var r = self.system(self.gpa, "SELECT function_name, body FROM system_schema.functions", null) catch return &.{};
        defer r.deinit();
        const out = try arena.alloc(driver.Routine, r.row_count);
        for (out, 0..) |*o, i| o.* = .{ .name = try arena.dupe(u8, r.cell(i, 0).text), .kind = "function", .definition = try arena.dupe(u8, r.cell(i, 1).text) };
        return out;
    }

    fn schemas(ptr: *anyopaque, arena: std.mem.Allocator) Error!Conn.Schemas {
        const self = from(ptr);
        var r = try run(self, self.gpa, "SELECT keyspace_name FROM system_schema.keyspaces", &.{});
        defer r.deinit();
        const names = try arena.alloc([]const u8, r.row_count);
        for (names, 0..) |*n, i| n.* = try arena.dupe(u8, r.cell(i, 0).text);
        std.mem.sort([]const u8, names, {}, struct {
            fn less(_: void, x: []const u8, y: []const u8) bool {
                return std.mem.order(u8, x, y) == .lt;
            }
        }.less);
        return .{ .names = names, .current = try arena.dupe(u8, self.currentKeyspace()) };
    }

    fn useSchema(ptr: *anyopaque, name: []const u8) Error!void {
        const self = from(ptr);
        var arena: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena.deinit();
        const q = try std.fmt.allocPrint(arena.allocator(), "USE {s}", .{try driver.quote(arena.allocator(), name, '"')});
        var r = try run(self, self.gpa, q, &.{});
        r.deinit();
    }
};
