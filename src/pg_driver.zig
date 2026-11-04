//! The PostgreSQL driver: the wire protocol over a TCP stream of `std.Io`
//! (`pg_proto.zig`), in Zig alone. Statements go through the extended
//! query protocol with text parameters ($1, $2...) and text results; the
//! schema is read from the catalogs of the session's current schema.
//! `interrupt` sends a CancelRequest on a connection of its own.
const std = @import("std");
const driver = @import("driver.zig");
const proto = @import("pg_proto.zig");
const transport = @import("transport.zig");

const Conn = driver.Conn;
const Error = Conn.Error;
const net = std.Io.net;

pub const Options = struct {
    host: []const u8 = "localhost",
    port: u16 = 5432,
    user: []const u8 = "postgres",
    password: []const u8 = "",
    database: []const u8 = "",
    read_only: bool = false,
    tls: transport.Mode = .prefer,
};

pub const PgConn = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    t: transport.Transport = undefined,
    out: proto.Builder = .{},
    /// The payload of the message being read.
    msg: std.ArrayList(u8) = .empty,
    pid: i32 = 0,
    secret: i32 = 0,
    host: [256]u8 = undefined,
    host_len: usize = 0,
    port: u16 = 5432,
    err_buf: [1024]u8 = undefined,
    /// What the last statement's notices said (RAISE NOTICE).
    notices: std.ArrayList(u8) = .empty,
    err_len: usize = 0,
    broken: bool = false,

    const vtable: Conn.VTable = .{
        .take_output = takeOutput,
        .close = close,
        .tables = tables,
        .columns = columns,
        .indexes = indexes,
        .ddl = ddl,
        .foreign_keys = foreignKeys,
        .comments = comments,
        .referencing = referencing,
        .table_comments = tableComments,
        .routines = routines,
        .run = run,
        .last_error = lastError,
        .interrupt = interrupt,
        .alive = alive,
        .schemas = schemas,
        .use_schema = useSchema,
    };

    fn schemas(ptr: *anyopaque, arena: std.mem.Allocator) Error!driver.Conn.Schemas {
        const self = from(ptr);
        var r = try run(self, self.gpa,
            \\SELECT nspname, nspname = current_schema() FROM pg_namespace
            \\WHERE nspname NOT LIKE 'pg\_%' AND nspname <> 'information_schema' ORDER BY nspname
        , &.{});
        defer r.deinit();
        const names = try arena.alloc([]const u8, r.row_count);
        var current: []const u8 = "";
        for (names, 0..) |*n, i| {
            n.* = try arena.dupe(u8, r.cell(i, 0).text);
            if (std.mem.eql(u8, r.cell(i, 1).text, "t")) current = n.*;
        }
        return .{ .names = names, .current = current };
    }

    fn useSchema(ptr: *anyopaque, name: []const u8) Error!void {
        const self = from(ptr);
        var arena: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena.deinit();
        const q = try driver.quote(arena.allocator(), name, '"');
        var r = try run(self, self.gpa, try std.fmt.allocPrint(arena.allocator(), "SET search_path TO {s}, public", .{q}), &.{});
        r.deinit();
    }

    fn alive(ptr: *anyopaque) bool {
        return !from(ptr).broken;
    }

    pub const dialect: driver.Dialect = .{ .quote = '"', .row_id = "ctid", .row_id_cast = "::tid", .numbered_params = true };

    /// Connects and authenticates; on `error.Failed`, `message` holds why.
    pub fn open(gpa: std.mem.Allocator, io: std.Io, o: Options, message: []u8, message_len: *usize) error{ Failed, OutOfMemory }!Conn {
        const self = try gpa.create(PgConn);
        self.* = .{ .gpa = gpa, .io = io };
        const n = @min(o.host.len, self.host.len);
        @memcpy(self.host[0..n], o.host[0..n]);
        self.host_len = n;
        self.port = o.port;
        self.connect(o) catch |e| {
            const why = if (e == error.Failed) self.err_buf[0..self.err_len] else @errorName(e);
            const m = @min(why.len, message.len);
            @memcpy(message[0..m], why[0..m]);
            message_len.* = m;
            self.out.deinit(gpa);
            self.msg.deinit(gpa);
            gpa.destroy(self);
            return error.Failed;
        };
        const c: Conn = .{ .ptr = self, .vtable = &vtable, .dialect = dialect };
        if (o.read_only) {
            var r = run(self, gpa, "SET SESSION CHARACTERISTICS AS TRANSACTION READ ONLY", &.{}) catch {
                close(self);
                return error.Failed;
            };
            r.deinit();
        }
        return c;
    }

    fn connect(self: *PgConn, o: Options) !void {
        self.t.connect(self.io, o.host, o.port) catch |e| return self.failFmt("Couldn't reach {s}:{d} ({s})", .{ o.host, o.port, @errorName(e) });
        errdefer self.t.close(self.gpa);
        if (o.tls != .off) {
            // SSLRequest: the server answers S (TLS follows) or N.
            var req: [8]u8 = undefined;
            std.mem.writeInt(u32, req[0..4], 8, .big);
            std.mem.writeInt(u32, req[4..8], 80877103, .big);
            self.t.writer().writeAll(&req) catch return self.lost();
            self.t.flush() catch return self.lost();
            const answer = self.t.reader().takeByte() catch return self.lost();
            if (answer == 'S') {
                self.t.startTls(self.gpa, o.host, o.tls) catch |e| return self.failFmt("TLS handshake failed ({s})", .{@errorName(e)});
            } else if (o.tls != .prefer) return self.failWith("The server doesn't offer TLS");
        }
        self.out.reset();
        try proto.startup(&self.out, self.gpa, o.user, if (o.database.len > 0) o.database else o.user);
        try self.send();
        var scram: ?proto.Scram = null;
        while (true) {
            const kind = try self.readMessage();
            var p: proto.Payload = .{ .data = self.msg.items };
            switch (kind) {
                'R' => {
                    const code = try p.int32();
                    switch (code) {
                        0 => {},
                        3 => try self.password(o.password),
                        5 => {
                            const salt = (try p.take(4))[0..4].*;
                            var hashed: [35]u8 = undefined;
                            proto.md5Password(&hashed, o.user, o.password, salt);
                            try self.password(&hashed);
                        },
                        10 => {
                            var mechs = p;
                            var ok = false;
                            while (mechs.cstr()) |m| {
                                if (m.len == 0) break;
                                if (std.mem.eql(u8, m, "SCRAM-SHA-256")) ok = true;
                            } else |_| {}
                            if (!ok) return self.failWith("The server asks for a SASL mechanism other than SCRAM-SHA-256");
                            var random: [18]u8 = undefined;
                            self.io.random(&random);
                            scram = .init(random);
                            var arena: std.heap.ArenaAllocator = .init(self.gpa);
                            defer arena.deinit();
                            const first = try scram.?.first(arena.allocator());
                            self.out.reset();
                            try self.out.begin(self.gpa, 'p');
                            try self.out.cstr(self.gpa, "SCRAM-SHA-256");
                            try self.out.int32(self.gpa, @intCast(first.len));
                            try self.out.bytes(self.gpa, first);
                            self.out.finish();
                            try self.send();
                        },
                        11 => {
                            var arena: std.heap.ArenaAllocator = .init(self.gpa);
                            defer arena.deinit();
                            const s = if (scram) |*sc| sc else return self.failWith("Unexpected SASL continue");
                            const final = s.final(arena.allocator(), o.password, p.rest()) catch return self.failWith("The server's SCRAM challenge is malformed");
                            self.out.reset();
                            try self.out.begin(self.gpa, 'p');
                            try self.out.bytes(self.gpa, final);
                            self.out.finish();
                            try self.send();
                        },
                        12 => if (scram) |*s| {
                            if (!s.verify(p.rest())) return self.failWith("The server's SCRAM signature is wrong");
                        },
                        else => return self.failFmt("Unsupported authentication method ({d})", .{code}),
                    }
                },
                'K' => {
                    self.pid = try p.int32();
                    self.secret = try p.int32();
                },
                'E' => return self.failError(),
                'Z' => return,
                else => {}, // ParameterStatus, notices
            }
        }
    }

    fn password(self: *PgConn, pw: []const u8) !void {
        self.out.reset();
        try self.out.begin(self.gpa, 'p');
        try self.out.cstr(self.gpa, pw);
        self.out.finish();
        try self.send();
    }

    fn send(self: *PgConn) !void {
        self.t.writer().writeAll(self.out.buf.items) catch return self.lost();
        self.t.flush() catch return self.lost();
    }

    /// Reads one message into `msg`, returning its type.
    fn readMessage(self: *PgConn) !u8 {
        const r = self.t.reader();
        const kind = r.takeByte() catch return self.lost();
        const len = r.takeInt(u32, .big) catch return self.lost();
        if (len < 4 or len > 1 << 30) return self.lost();
        try self.msg.resize(self.gpa, len - 4);
        r.readSliceAll(self.msg.items) catch return self.lost();
        return kind;
    }

    fn lost(self: *PgConn) error{Failed} {
        self.broken = true;
        return self.failWith("The connection to the server was lost");
    }

    fn failWith(self: *PgConn, msg: []const u8) error{Failed} {
        self.err_len = @min(msg.len, self.err_buf.len);
        @memcpy(self.err_buf[0..self.err_len], msg[0..self.err_len]);
        return error.Failed;
    }

    fn failFmt(self: *PgConn, comptime fmt: []const u8, args: anytype) error{Failed} {
        const s = std.fmt.bufPrint(&self.err_buf, fmt, args) catch self.err_buf[0..];
        self.err_len = s.len;
        return error.Failed;
    }

    fn failError(self: *PgConn) error{Failed} {
        const f = proto.ErrorFields.parse(self.msg.items);
        const s = if (f.detail.len > 0)
            std.fmt.bufPrint(&self.err_buf, "{s} ({s}) {s}", .{ f.message, f.code, f.detail }) catch self.err_buf[0..]
        else
            std.fmt.bufPrint(&self.err_buf, "{s} ({s})", .{ f.message, f.code }) catch self.err_buf[0..];
        self.err_len = s.len;
        return error.Failed;
    }

    fn from(ptr: *anyopaque) *PgConn {
        return @ptrCast(@alignCast(ptr));
    }

    fn takeOutput(ptr: *anyopaque, gpa: std.mem.Allocator) ?[]u8 {
        const self = from(ptr);
        if (self.notices.items.len == 0) return null;
        return gpa.dupe(u8, self.notices.items) catch null;
    }

    fn close(ptr: *anyopaque) void {
        const self = from(ptr);
        self.notices.deinit(self.gpa);
        if (!self.broken) {
            self.out.reset();
            if (self.out.begin(self.gpa, 'X')) |_| {
                self.out.finish();
                self.send() catch {};
            } else |_| {}
        }
        self.t.close(self.gpa);
        self.out.deinit(self.gpa);
        self.msg.deinit(self.gpa);
        self.gpa.destroy(self);
    }

    fn lastError(ptr: *anyopaque) []const u8 {
        const self = from(ptr);
        return self.err_buf[0..self.err_len];
    }

    /// A CancelRequest on a connection of its own, as the protocol has it.
    fn interrupt(ptr: *anyopaque) void {
        const self = from(ptr);
        const host = net.HostName.init(self.host[0..self.host_len]) catch return;
        const s = host.connect(self.io, self.port, .{ .mode = .stream }) catch return;
        defer s.close(self.io);
        var buf: [16]u8 = undefined;
        std.mem.writeInt(u32, buf[0..4], 16, .big);
        std.mem.writeInt(u32, buf[4..8], 80877102, .big);
        std.mem.writeInt(i32, buf[8..12], self.pid, .big);
        std.mem.writeInt(i32, buf[12..16], self.secret, .big);
        var wb: [32]u8 = undefined;
        var w = s.writer(self.io, &wb);
        w.interface.writeAll(&buf) catch return;
        w.interface.flush() catch {};
    }

    /// Parse, Bind, Describe, Execute and Sync for one statement, then the
    /// rows until ReadyForQuery.
    fn run(ptr: *anyopaque, gpa: std.mem.Allocator, sql: []const u8, params: []const driver.Param) Error!driver.ResultSet {
        const self = from(ptr);
        if (self.broken) return self.failWith("The connection to the server was lost; reconnect");
        self.notices.clearRetainingCapacity();
        var result: driver.ResultSet = .init(gpa);
        errdefer result.deinit();
        const a = result.arena.allocator();
        const o = &self.out;
        o.reset();
        try o.begin(self.gpa, 'P');
        try o.cstr(self.gpa, "");
        try o.cstr(self.gpa, sql);
        try o.int16(self.gpa, 0);
        o.finish();
        try o.begin(self.gpa, 'B');
        try o.cstr(self.gpa, "");
        try o.cstr(self.gpa, "");
        try o.int16(self.gpa, 0);
        try o.int16(self.gpa, @intCast(params.len));
        var num: [32]u8 = undefined;
        for (params) |prm| switch (prm) {
            .null => try o.int32(self.gpa, -1),
            .text => |t| {
                try o.int32(self.gpa, @intCast(t.len));
                try o.bytes(self.gpa, t);
            },
            .integer => |n| {
                const s = std.fmt.bufPrint(&num, "{d}", .{n}) catch unreachable;
                try o.int32(self.gpa, @intCast(s.len));
                try o.bytes(self.gpa, s);
            },
        };
        try o.int16(self.gpa, 0);
        o.finish();
        try o.begin(self.gpa, 'D');
        try o.bytes(self.gpa, "P");
        try o.cstr(self.gpa, "");
        o.finish();
        try o.begin(self.gpa, 'E');
        try o.cstr(self.gpa, "");
        try o.int32(self.gpa, 0);
        o.finish();
        try o.begin(self.gpa, 'S');
        o.finish();
        try self.send();

        var failed = false;
        var numeric: []bool = &.{};
        var cells: std.ArrayList(driver.Cell) = .empty;
        while (true) {
            const kind = try self.readMessage();
            var p: proto.Payload = .{ .data = self.msg.items };
            switch (kind) {
                'T' => {
                    const n: usize = @intCast(@max(0, p.int16() catch return self.lost()));
                    const names = try a.alloc([]const u8, n);
                    numeric = try a.alloc(bool, n);
                    for (names, numeric) |*name, *isnum| {
                        name.* = try a.dupe(u8, p.cstr() catch return self.lost());
                        _ = p.take(6) catch return self.lost();
                        isnum.* = proto.isNumeric(p.int32() catch return self.lost());
                        _ = p.take(8) catch return self.lost();
                    }
                    result.columns = names;
                },
                'D' => {
                    if (result.row_count >= driver.rowLimit()) {
                        result.truncated = true;
                        continue;
                    }
                    const n: usize = @intCast(@max(0, p.int16() catch return self.lost()));
                    for (0..n) |i| {
                        const len = p.int32() catch return self.lost();
                        if (len < 0) {
                            try cells.append(a, .{ .text = "NULL", .is_null = true });
                        } else {
                            const v = p.take(@intCast(len)) catch return self.lost();
                            try cells.append(a, .{ .text = try a.dupe(u8, v), .number = i < numeric.len and numeric[i] });
                        }
                    }
                    result.row_count += 1;
                },
                'C' => {
                    const tag = p.cstr() catch "";
                    if (result.columns.len == 0) result.affected = proto.affected(tag) orelse 0;
                },
                'E' => {
                    self.failError() catch {};
                    failed = true;
                },
                'N' => if (self.notices.items.len < 256 * 1024) {
                    const f = proto.ErrorFields.parse(self.msg.items);
                    self.notices.print(self.gpa, "{s}\n", .{f.message}) catch {};
                },
                'Z' => break,
                else => {}, // ParseComplete, BindComplete, NoData
            }
        }
        if (failed) return error.Failed;
        result.cells = cells.items;
        return result;
    }

    /// Runs a catalog query and returns its rows (for the schema readers).
    fn rows(self: *PgConn, arena: std.mem.Allocator, sql: []const u8, params: []const driver.Param) Error!driver.ResultSet {
        _ = arena;
        return run(self, self.gpa, sql, params);
    }

    fn tables(ptr: *anyopaque, arena: std.mem.Allocator) Error![]driver.TableInfo {
        const self = from(ptr);
        var r = try self.rows(arena,
            \\SELECT table_name, table_type FROM information_schema.tables
            \\WHERE table_schema = current_schema()
            \\ORDER BY table_type, lower(table_name)
        , &.{});
        defer r.deinit();
        const out = try arena.alloc(driver.TableInfo, r.row_count);
        for (out, 0..) |*o, i| o.* = .{
            .name = try arena.dupe(u8, r.cell(i, 0).text),
            .kind = if (std.mem.eql(u8, r.cell(i, 1).text, "VIEW")) .view else .table,
        };
        return out;
    }

    fn columns(ptr: *anyopaque, arena: std.mem.Allocator, table: []const u8) Error![]driver.ColumnInfo {
        const self = from(ptr);
        var r = try self.rows(arena,
            \\SELECT c.column_name, c.data_type, c.is_nullable, c.column_default,
            \\  EXISTS (SELECT 1 FROM information_schema.table_constraints tc
            \\    JOIN information_schema.key_column_usage k ON k.constraint_name = tc.constraint_name AND k.table_schema = tc.table_schema
            \\    WHERE tc.constraint_type = 'PRIMARY KEY' AND tc.table_schema = c.table_schema AND tc.table_name = c.table_name AND k.column_name = c.column_name)
            \\FROM information_schema.columns c
            \\WHERE c.table_schema = current_schema() AND c.table_name = $1
            \\ORDER BY c.ordinal_position
        , &.{.{ .text = table }});
        defer r.deinit();
        const out = try arena.alloc(driver.ColumnInfo, r.row_count);
        for (out, 0..) |*o, i| o.* = .{
            .name = try arena.dupe(u8, r.cell(i, 0).text),
            .type_name = try arena.dupe(u8, r.cell(i, 1).text),
            .not_null = std.mem.eql(u8, r.cell(i, 2).text, "NO"),
            .default = if (r.cell(i, 3).is_null) null else try arena.dupe(u8, r.cell(i, 3).text),
            .primary_key = std.mem.eql(u8, r.cell(i, 4).text, "t"),
        };
        return out;
    }

    fn indexes(ptr: *anyopaque, arena: std.mem.Allocator, table: []const u8) Error![]driver.IndexInfo {
        const self = from(ptr);
        var r = try self.rows(arena,
            \\SELECT i.relname, ix.indisunique,
            \\  (SELECT string_agg(a.attname, ', ' ORDER BY k.n) FROM unnest(ix.indkey) WITH ORDINALITY k(attnum, n)
            \\   JOIN pg_attribute a ON a.attrelid = t.oid AND a.attnum = k.attnum)
            \\FROM pg_index ix JOIN pg_class t ON t.oid = ix.indrelid JOIN pg_class i ON i.oid = ix.indexrelid
            \\JOIN pg_namespace ns ON ns.oid = t.relnamespace
            \\WHERE ns.nspname = current_schema() AND t.relname = $1 ORDER BY i.relname
        , &.{.{ .text = table }});
        defer r.deinit();
        const out = try arena.alloc(driver.IndexInfo, r.row_count);
        for (out, 0..) |*o, i| o.* = .{
            .name = try arena.dupe(u8, r.cell(i, 0).text),
            .unique = std.mem.eql(u8, r.cell(i, 1).text, "t"),
            .columns = try arena.dupe(u8, r.cell(i, 2).text),
        };
        return out;
    }

    fn comments(ptr: *anyopaque, arena: std.mem.Allocator, table: []const u8) Error![]driver.ColumnComment {
        const self = from(ptr);
        var r = self.rows(arena,
            \\SELECT a.attname, d.description FROM pg_description d
            \\JOIN pg_class t ON t.oid = d.objoid JOIN pg_namespace ns ON ns.oid = t.relnamespace
            \\JOIN pg_attribute a ON a.attrelid = d.objoid AND a.attnum = d.objsubid
            \\WHERE d.classoid = 'pg_class'::regclass AND d.objsubid > 0 AND ns.nspname = current_schema() AND t.relname = $1
        , &.{.{ .text = table }}) catch return &.{};
        defer r.deinit();
        return driver.commentsFrom(arena, &r);
    }

    fn tableComments(ptr: *anyopaque, arena: std.mem.Allocator) Error![]driver.ColumnComment {
        const self = from(ptr);
        var r = self.rows(arena,
            \\SELECT t.relname, d.description FROM pg_description d
            \\JOIN pg_class t ON t.oid = d.objoid JOIN pg_namespace ns ON ns.oid = t.relnamespace
            \\WHERE d.classoid = 'pg_class'::regclass AND d.objsubid = 0 AND ns.nspname = current_schema()
        , &.{}) catch return &.{};
        defer r.deinit();
        return driver.commentsFrom(arena, &r);
    }

    fn referencing(ptr: *anyopaque, arena: std.mem.Allocator, table: []const u8) Error![]driver.Reference {
        const self = from(ptr);
        var r = self.rows(arena,
            \\SELECT t.relname, a.attname, ra.attname
            \\FROM pg_constraint con
            \\JOIN pg_class t ON t.oid = con.conrelid JOIN pg_namespace tns ON tns.oid = t.relnamespace
            \\JOIN pg_class rt ON rt.oid = con.confrelid JOIN pg_namespace ns ON ns.oid = rt.relnamespace
            \\CROSS JOIN LATERAL unnest(con.conkey, con.confkey) AS k(col, ref)
            \\JOIN pg_attribute a ON a.attrelid = con.conrelid AND a.attnum = k.col
            \\JOIN pg_attribute ra ON ra.attrelid = con.confrelid AND ra.attnum = k.ref
            \\WHERE con.contype = 'f' AND ns.nspname = current_schema() AND tns.nspname = current_schema() AND rt.relname = $1
            \\ORDER BY 1, 2
        , &.{.{ .text = table }}) catch return &.{};
        defer r.deinit();
        return driver.referencesFrom(arena, &r);
    }

    fn foreignKeys(ptr: *anyopaque, arena: std.mem.Allocator, table: []const u8) Error![]driver.ForeignKey {
        const self = from(ptr);
        var r = try self.rows(arena,
            \\SELECT a.attname, rt.relname, ra.attname
            \\FROM pg_constraint con
            \\JOIN pg_class t ON t.oid = con.conrelid JOIN pg_namespace ns ON ns.oid = t.relnamespace
            \\JOIN pg_class rt ON rt.oid = con.confrelid
            \\CROSS JOIN LATERAL unnest(con.conkey, con.confkey) AS k(col, ref)
            \\JOIN pg_attribute a ON a.attrelid = con.conrelid AND a.attnum = k.col
            \\JOIN pg_attribute ra ON ra.attrelid = con.confrelid AND ra.attnum = k.ref
            \\WHERE con.contype = 'f' AND ns.nspname = current_schema() AND t.relname = $1
        , &.{.{ .text = table }});
        defer r.deinit();
        const out = try arena.alloc(driver.ForeignKey, r.row_count);
        for (out, 0..) |*o, i| o.* = .{
            .column = try arena.dupe(u8, r.cell(i, 0).text),
            .ref_table = try arena.dupe(u8, r.cell(i, 1).text),
            .ref_column = try arena.dupe(u8, r.cell(i, 2).text),
        };
        return out;
    }

    fn routines(ptr: *anyopaque, arena: std.mem.Allocator) Error![]driver.Routine {
        const self = from(ptr);
        var r = try self.rows(arena,
            \\SELECT t.tgname, 'trigger', c.relname, pg_get_triggerdef(t.oid)
            \\FROM pg_trigger t JOIN pg_class c ON c.oid = t.tgrelid JOIN pg_namespace ns ON ns.oid = c.relnamespace
            \\WHERE NOT t.tgisinternal AND ns.nspname = current_schema()
            \\UNION ALL
            \\SELECT p.proname, CASE p.prokind WHEN 'p' THEN 'procedure' ELSE 'function' END, '', pg_get_functiondef(p.oid)
            \\FROM pg_proc p JOIN pg_namespace ns ON ns.oid = p.pronamespace
            \\WHERE ns.nspname = current_schema() AND p.prokind IN ('f', 'p')
            \\ORDER BY 2, 1
        , &.{});
        defer r.deinit();
        const out = try arena.alloc(driver.Routine, r.row_count);
        for (out, 0..) |*o, i| o.* = .{
            .name = try arena.dupe(u8, r.cell(i, 0).text),
            .kind = try arena.dupe(u8, r.cell(i, 1).text),
            .table = try arena.dupe(u8, r.cell(i, 2).text),
            .definition = try arena.dupe(u8, r.cell(i, 3).text),
        };
        return out;
    }

    /// A CREATE TABLE written from the catalog: columns, their defaults
    /// and the table's constraints.
    fn ddl(ptr: *anyopaque, arena: std.mem.Allocator, table: []const u8) Error!?[]const u8 {
        const self = from(ptr);
        var r = try self.rows(arena,
            \\SELECT 'CREATE TABLE ' || quote_ident(c.relname) || E' (\n' ||
            \\  (SELECT string_agg('  ' || quote_ident(a.attname) || ' ' || format_type(a.atttypid, a.atttypmod) ||
            \\     CASE WHEN a.attnotnull THEN ' NOT NULL' ELSE '' END ||
            \\     COALESCE(' DEFAULT ' || pg_get_expr(d.adbin, d.adrelid), ''), E',\n' ORDER BY a.attnum)
            \\   FROM pg_attribute a LEFT JOIN pg_attrdef d ON d.adrelid = a.attrelid AND d.adnum = a.attnum
            \\   WHERE a.attrelid = c.oid AND a.attnum > 0 AND NOT a.attisdropped) ||
            \\  COALESCE((SELECT string_agg(E',\n  CONSTRAINT ' || quote_ident(con.conname) || ' ' || pg_get_constraintdef(con.oid), '')
            \\   FROM pg_constraint con WHERE con.conrelid = c.oid), '') || E'\n)'
            \\FROM pg_class c JOIN pg_namespace ns ON ns.oid = c.relnamespace
            \\WHERE ns.nspname = current_schema() AND c.relname = $1
        , &.{.{ .text = table }});
        defer r.deinit();
        if (r.row_count == 0 or r.cell(0, 0).is_null) return null;
        return try arena.dupe(u8, r.cell(0, 0).text);
    }
};
