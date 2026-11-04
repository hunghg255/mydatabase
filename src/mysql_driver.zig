//! The MySQL and MariaDB driver: the client/server protocol over a TCP
//! stream of `std.Io` (`mysql_proto.zig`), in Zig alone. Statements go as
//! COM_QUERY with their `?` parameters written in as escaped literals;
//! results come in the text protocol. The schema is read from
//! information_schema for the current database. `interrupt` sends KILL
//! QUERY on a connection of its own.
const std = @import("std");
const driver = @import("driver.zig");
const proto = @import("mysql_proto.zig");
const transport = @import("transport.zig");

const Conn = driver.Conn;
const Error = Conn.Error;
const net = std.Io.net;

pub const Options = struct {
    host: []const u8 = "localhost",
    port: u16 = 3306,
    user: []const u8 = "root",
    password: []const u8 = "",
    database: []const u8 = "",
    read_only: bool = false,
    tls: transport.Mode = .prefer,
};

pub const MyConn = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    t: transport.Transport = undefined,
    secure: bool = false,
    /// The packet being read (continuations joined), and the next sequence id.
    pkt: std.ArrayList(u8) = .empty,
    seq: u8 = 0,
    thread_id: u32 = 0,
    /// The capabilities both sides have.
    flags: u32 = 0,
    /// What `interrupt` connects with to send KILL QUERY.
    opts: Options = .{},
    strings: [512]u8 = undefined,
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
        var r = try run(self, self.gpa, "SELECT schema_name, schema_name = DATABASE() FROM information_schema.schemata WHERE schema_name NOT IN ('mysql', 'performance_schema', 'sys', 'information_schema') ORDER BY schema_name", &.{});
        defer r.deinit();
        const names = try arena.alloc([]const u8, r.row_count);
        var current: []const u8 = "";
        for (names, 0..) |*n, i| {
            n.* = try arena.dupe(u8, r.cell(i, 0).text);
            if (std.mem.eql(u8, r.cell(i, 1).text, "1")) current = n.*;
        }
        return .{ .names = names, .current = current };
    }

    fn useSchema(ptr: *anyopaque, name: []const u8) Error!void {
        const self = from(ptr);
        var arena: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena.deinit();
        const q = try driver.quote(arena.allocator(), name, '`');
        var r = try run(self, self.gpa, try std.fmt.allocPrint(arena.allocator(), "USE {s}", .{q}), &.{});
        r.deinit();
    }

    fn alive(ptr: *anyopaque) bool {
        return !from(ptr).broken;
    }

    /// No row id: rows can't be told apart without a key, so table tabs
    /// are read-only on MySQL for now.
    pub const dialect: driver.Dialect = .{ .quote = '`', .backslash_escapes = true, .ddl = .mysql };

    pub fn open(gpa: std.mem.Allocator, io: std.Io, o: Options, message: []u8, message_len: *usize) error{ Failed, OutOfMemory }!Conn {
        const self = try gpa.create(MyConn);
        self.* = .{ .gpa = gpa, .io = io };
        self.keep(o);
        self.connect() catch |e| {
            const why = if (e == error.Failed) self.err_buf[0..self.err_len] else @errorName(e);
            const m = @min(why.len, message.len);
            @memcpy(message[0..m], why[0..m]);
            message_len.* = m;
            self.pkt.deinit(gpa);
            gpa.destroy(self);
            return error.Failed;
        };
        var c: Conn = .{ .ptr = self, .vtable = &vtable, .dialect = dialect };
        _ = &c;
        for ([_][]const u8{ "SET NAMES utf8mb4", if (o.read_only) "SET SESSION TRANSACTION READ ONLY" else "" }) |sql| {
            if (sql.len == 0) continue;
            var r = run(self, gpa, sql, &.{}) catch {
                close(self);
                return error.Failed;
            };
            r.deinit();
        }
        return c;
    }

    /// Copies the options' strings into the connection.
    fn keep(self: *MyConn, o: Options) void {
        var at: usize = 0;
        const S = struct {
            fn put(buf: []u8, pos: *usize, s: []const u8) []const u8 {
                const n = @min(s.len, buf.len - pos.*);
                @memcpy(buf[pos.*..][0..n], s[0..n]);
                defer pos.* += n;
                return buf[pos.*..][0..n];
            }
        };
        self.opts = .{
            .host = S.put(&self.strings, &at, o.host),
            .port = o.port,
            .user = S.put(&self.strings, &at, o.user),
            .password = S.put(&self.strings, &at, o.password),
            .database = S.put(&self.strings, &at, o.database),
            .read_only = o.read_only,
            .tls = o.tls,
        };
    }

    fn connect(self: *MyConn) !void {
        const o = self.opts;
        self.t.connect(self.io, o.host, o.port) catch |e| return self.failFmt("Couldn't reach {s}:{d} ({s})", .{ o.host, o.port, @errorName(e) });
        errdefer self.t.close(self.gpa);
        var arena: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena.deinit();
        const a = arena.allocator();

        try self.readPacket();
        if (self.pkt.items.len > 0 and self.pkt.items[0] == 0xFF) return self.failPacket();
        const hs = proto.Handshake.parse(try a.dupe(u8, self.pkt.items)) catch return self.failWith("Unsupported server handshake");
        self.thread_id = hs.thread_id;
        var plugin = try a.dupe(u8, hs.plugin);
        var nonce: []const u8 = try a.dupe(u8, &hs.nonce);

        // HandshakeResponse41.
        var out: std.ArrayList(u8) = .empty;
        var flags = proto.client_flags;
        if (o.database.len > 0) flags |= proto.Capability.connect_with_db;
        flags &= hs.capabilities | proto.Capability.connect_with_db;
        if (o.tls != .off) {
            if (hs.capabilities & proto.Capability.ssl != 0) {
                // SSLRequest: the response's first 32 bytes, then TLS.
                flags |= proto.Capability.ssl;
                var req: [32]u8 = @splat(0);
                std.mem.writeInt(u32, req[0..4], flags, .little);
                std.mem.writeInt(u32, req[4..8], 16 << 20, .little);
                req[8] = 45;
                try self.writePacket(&req);
                self.t.startTls(self.gpa, o.host, o.tls) catch |e| return self.failFmt("TLS handshake failed ({s})", .{@errorName(e)});
                self.secure = true;
            } else if (o.tls != .prefer) return self.failWith("The server doesn't offer TLS");
        }
        self.flags = flags;
        try out.appendSlice(a, &std.mem.toBytes(std.mem.nativeToLittle(u32, flags)));
        try out.appendSlice(a, &std.mem.toBytes(std.mem.nativeToLittle(u32, 16 << 20)));
        try out.append(a, 45); // utf8mb4_general_ci
        try out.appendNTimes(a, 0, 23);
        try out.appendSlice(a, o.user);
        try out.append(a, 0);
        const resp = try proto.authResponse(a, plugin, o.password, nonce);
        try proto.putLenenc(a, &out, resp.len);
        try out.appendSlice(a, resp);
        if (o.database.len > 0) {
            try out.appendSlice(a, o.database);
            try out.append(a, 0);
        }
        try out.appendSlice(a, plugin);
        try out.append(a, 0);
        try self.writePacket(out.items);

        while (true) {
            try self.readPacket();
            const data = self.pkt.items;
            if (data.len == 0) return self.failWith("Empty packet during authentication");
            switch (data[0]) {
                0x00 => return,
                0xFF => return self.failPacket(),
                0xFE => {
                    // AuthSwitchRequest: another plugin and nonce.
                    var p: proto.Payload = .{ .data = data[1..] };
                    plugin = try a.dupe(u8, p.cstr() catch "");
                    nonce = try a.dupe(u8, std.mem.trimEnd(u8, p.rest(), "\x00"));
                    try self.writePacket(try proto.authResponse(a, plugin, o.password, nonce));
                },
                0x01 => {
                    // caching_sha2_password: 3 is a fast pass, 4 asks for the
                    // full authentication.
                    if (data.len >= 2 and data[1] == 3) continue;
                    if (data.len >= 2 and data[1] == 4 and self.secure) {
                        // Over TLS the password itself may go.
                        try self.writePacket(try std.fmt.allocPrint(a, "{s}\x00", .{o.password}));
                        continue;
                    }
                    if (data.len >= 2 and data[1] == 4) {
                        try self.writePacket(&.{0x02}); // the server's public key, please
                        try self.readPacket();
                        const pem = try a.dupe(u8, if (self.pkt.items.len > 0 and self.pkt.items[0] == 0x01) self.pkt.items[1..] else self.pkt.items);
                        var seed: [20]u8 = undefined;
                        self.io.random(&seed);
                        const enc = proto.rsaEncryptPassword(a, pem, o.password, nonce, seed) catch return self.failWith("Couldn't encrypt the password with the server's key");
                        try self.writePacket(enc);
                        continue;
                    }
                    // A public key sent unasked (sha256_password).
                },
                else => {},
            }
        }
    }

    fn writePacket(self: *MyConn, payload: []const u8) !void {
        const w = self.t.writer();
        var rest = payload;
        while (true) {
            const n = @min(rest.len, 0xFFFFFF);
            const head = [4]u8{ @intCast(n & 0xff), @intCast((n >> 8) & 0xff), @intCast((n >> 16) & 0xff), self.seq };
            self.seq +%= 1;
            w.writeAll(&head) catch return self.lost();
            w.writeAll(rest[0..n]) catch return self.lost();
            rest = rest[n..];
            if (n < 0xFFFFFF) break;
        }
        self.t.flush() catch return self.lost();
    }

    /// Reads a packet (joining the ones a large payload is split into).
    fn readPacket(self: *MyConn) !void {
        const r = self.t.reader();
        self.pkt.clearRetainingCapacity();
        while (true) {
            const head = r.takeArray(4) catch return self.lost();
            const n: usize = @as(usize, head[0]) | @as(usize, head[1]) << 8 | @as(usize, head[2]) << 16;
            self.seq = head[3] +% 1;
            const at = self.pkt.items.len;
            try self.pkt.resize(self.gpa, at + n);
            r.readSliceAll(self.pkt.items[at..]) catch return self.lost();
            if (n < 0xFFFFFF) return;
        }
    }

    fn lost(self: *MyConn) error{Failed} {
        self.broken = true;
        return self.failWith("The connection to the server was lost");
    }

    fn failWith(self: *MyConn, msg: []const u8) error{Failed} {
        self.err_len = @min(msg.len, self.err_buf.len);
        @memcpy(self.err_buf[0..self.err_len], msg[0..self.err_len]);
        return error.Failed;
    }

    fn failFmt(self: *MyConn, comptime fmt: []const u8, args: anytype) error{Failed} {
        const s = std.fmt.bufPrint(&self.err_buf, fmt, args) catch self.err_buf[0..];
        self.err_len = s.len;
        return error.Failed;
    }

    fn failPacket(self: *MyConn) error{Failed} {
        const e = proto.ErrorPacket.parse(self.pkt.items);
        return self.failFmt("{s} ({d} {s})", .{ e.message, e.code, e.state });
    }

    fn from(ptr: *anyopaque) *MyConn {
        return @ptrCast(@alignCast(ptr));
    }

    fn close(ptr: *anyopaque) void {
        const self = from(ptr);
        if (!self.broken) {
            self.seq = 0;
            self.writePacket(&.{0x01}) catch {}; // COM_QUIT
        }
        self.t.close(self.gpa);
        self.pkt.deinit(self.gpa);
        self.gpa.destroy(self);
    }

    fn lastError(ptr: *anyopaque) []const u8 {
        const self = from(ptr);
        return self.err_buf[0..self.err_len];
    }

    /// KILL QUERY on a connection of its own.
    fn interrupt(ptr: *anyopaque) void {
        const self = from(ptr);
        var why: [256]u8 = undefined;
        var len: usize = 0;
        const killer = open(self.gpa, self.io, self.opts, &why, &len) catch return;
        defer killer.close();
        var buf: [32]u8 = undefined;
        const sql = std.fmt.bufPrint(&buf, "KILL QUERY {d}", .{self.thread_id}) catch return;
        var r = killer.run(self.gpa, sql, &.{}) catch return;
        r.deinit();
    }

    /// `sql` with its `?` (outside strings and quoted names) replaced by
    /// the parameters as literals.
    fn interpolate(a: std.mem.Allocator, sql: []const u8, params: []const driver.Param) ![]const u8 {
        if (params.len == 0) return sql;
        var out: std.ArrayList(u8) = .empty;
        var p: usize = 0;
        var quote: u8 = 0;
        var i: usize = 0;
        while (i < sql.len) : (i += 1) {
            const ch = sql[i];
            if (quote != 0) {
                try out.append(a, ch);
                if (ch == '\\' and quote != '`' and i + 1 < sql.len) {
                    i += 1;
                    try out.append(a, sql[i]);
                } else if (ch == quote) quote = 0;
            } else if (ch == '\'' or ch == '"' or ch == '`') {
                quote = ch;
                try out.append(a, ch);
            } else if (ch == '?' and p < params.len) {
                try proto.appendLiteral(a, &out, switch (params[p]) {
                    .null => .null,
                    .integer => |n| .{ .integer = n },
                    .text => |t| .{ .text = t },
                });
                p += 1;
            } else try out.append(a, ch);
        }
        return out.items;
    }

    fn run(ptr: *anyopaque, gpa: std.mem.Allocator, sql: []const u8, params: []const driver.Param) Error!driver.ResultSet {
        const self = from(ptr);
        if (self.broken) return self.failWith("The connection to the server was lost; reconnect");
        var result: driver.ResultSet = .init(gpa);
        errdefer result.deinit();
        const a = result.arena.allocator();
        const text = try interpolate(a, sql, params);
        const cmd = try a.alloc(u8, text.len + 1);
        cmd[0] = 0x03; // COM_QUERY
        @memcpy(cmd[1..], text);
        self.seq = 0;
        try self.writePacket(cmd);

        try self.readPacket();
        var first = self.pkt.items;
        if (first.len == 0) return self.failWith("Empty reply");
        if (first[0] == 0xFF) return self.failPacket();
        if (first[0] == 0x00) {
            var p: proto.Payload = .{ .data = first[1..] };
            result.affected = @intCast((p.lenenc() catch null) orelse 0);
            return result;
        }
        var p: proto.Payload = .{ .data = first };
        const n: usize = @intCast((p.lenenc() catch return self.lost()) orelse 0);
        const names = try a.alloc([]const u8, n);
        const numeric = try a.alloc(bool, n);
        for (names, numeric) |*name, *num| {
            try self.readPacket();
            var cp: proto.Payload = .{ .data = self.pkt.items };
            for (0..4) |_| _ = cp.lenencStr() catch return self.lost(); // catalog, schema, table, org_table
            name.* = try a.dupe(u8, (cp.lenencStr() catch return self.lost()) orelse "");
            _ = cp.lenencStr() catch return self.lost(); // org_name
            _ = cp.lenenc() catch return self.lost();
            _ = cp.take(6) catch return self.lost(); // charset, length
            num.* = proto.isNumeric(cp.byte() catch 0xfd);
        }
        result.columns = names;
        // Without DEPRECATE_EOF, an EOF packet ends the column definitions.
        if (self.flags & proto.Capability.deprecate_eof == 0) try self.readPacket();
        var cells: std.ArrayList(driver.Cell) = .empty;
        while (true) {
            try self.readPacket();
            first = self.pkt.items;
            if (first.len > 0 and first[0] == 0xFE and first.len < 9) break; // OK/EOF
            if (first.len > 0 and first[0] == 0xFF) return self.failPacket();
            if (result.row_count >= driver.rowLimit()) {
                result.truncated = true;
                continue;
            }
            var rp: proto.Payload = .{ .data = first };
            for (0..n) |i| {
                const v = rp.lenencStr() catch return self.lost();
                try cells.append(a, if (v) |s| .{ .text = try a.dupe(u8, s), .number = numeric[i] } else .{ .text = "NULL", .is_null = true });
            }
            result.row_count += 1;
        }
        result.cells = cells.items;
        return result;
    }

    fn tables(ptr: *anyopaque, arena: std.mem.Allocator) Error![]driver.TableInfo {
        var r = try run(ptr, from(ptr).gpa, "SELECT table_name, table_type FROM information_schema.tables WHERE table_schema = DATABASE() ORDER BY table_type, table_name", &.{});
        defer r.deinit();
        const out = try arena.alloc(driver.TableInfo, r.row_count);
        for (out, 0..) |*o, i| o.* = .{ .name = try arena.dupe(u8, r.cell(i, 0).text), .kind = if (std.mem.eql(u8, r.cell(i, 1).text, "VIEW")) .view else .table };
        return out;
    }

    fn columns(ptr: *anyopaque, arena: std.mem.Allocator, table: []const u8) Error![]driver.ColumnInfo {
        var r = try run(ptr, from(ptr).gpa,
            \\SELECT column_name, column_type, is_nullable, column_default, column_key,
            \\  extra, character_set_name, collation_name, column_comment
            \\FROM information_schema.columns WHERE table_schema = DATABASE() AND table_name = ?
            \\ORDER BY ordinal_position
        , &.{.{ .text = table }});
        defer r.deinit();
        const out = try arena.alloc(driver.ColumnInfo, r.row_count);
        for (out, 0..) |*o, i| o.* = .{
            .name = try arena.dupe(u8, r.cell(i, 0).text),
            .type_name = try arena.dupe(u8, r.cell(i, 1).text),
            .not_null = std.mem.eql(u8, r.cell(i, 2).text, "NO"),
            .default = if (r.cell(i, 3).is_null) null else try arena.dupe(u8, r.cell(i, 3).text),
            .primary_key = std.mem.eql(u8, r.cell(i, 4).text, "PRI"),
        };
        if (r.columns.len >= 9) for (out, 0..) |*o, i| {
            const rest = try keptOfColumn(arena, r.cell(i, 5).text, r.cell(i, 6), r.cell(i, 7), r.cell(i, 8));
            o.charset_sql = rest.charset;
            o.tail_sql = rest.tail;
            o.generated = rest.generated;
        };
        return out;
    }

    /// What stating a column again must keep, from information_schema.
    fn keptOfColumn(a: std.mem.Allocator, extra: []const u8, charset: driver.Cell, collation: driver.Cell, comment: driver.Cell) error{OutOfMemory}!struct { charset: []const u8, tail: []const u8, generated: bool } {
        var tail: std.ArrayList(u8) = .empty;
        if (std.ascii.findIgnoreCase(extra, "auto_increment") != null) try tail.appendSlice(a, "AUTO_INCREMENT");
        if (std.ascii.findIgnoreCase(extra, "on update ")) |at| {
            if (tail.items.len > 0) try tail.append(a, ' ');
            try tail.appendSlice(a, std.mem.trimEnd(u8, extra[at..], " "));
        }
        if (!comment.is_null and comment.text.len > 0) {
            if (tail.items.len > 0) try tail.append(a, ' ');
            try tail.print(a, "COMMENT {s}", .{try driver.literal(a, dialect, comment.text)});
        }
        const stored = std.ascii.findIgnoreCase(extra, "VIRTUAL GENERATED") != null or std.ascii.findIgnoreCase(extra, "STORED GENERATED") != null;
        const set = if (charset.is_null or collation.is_null) "" else try std.fmt.allocPrint(a, "CHARACTER SET {s} COLLATE {s}", .{ charset.text, collation.text });
        return .{ .charset = set, .tail = tail.items, .generated = stored };
    }

    fn tableComments(ptr: *anyopaque, arena: std.mem.Allocator) Error![]driver.ColumnComment {
        var r = run(ptr, from(ptr).gpa,
            \\SELECT table_name, table_comment FROM information_schema.tables
            \\WHERE table_schema = DATABASE() AND table_type = 'BASE TABLE' AND table_comment <> ''
        , &.{}) catch return &.{};
        defer r.deinit();
        return driver.commentsFrom(arena, &r);
    }

    fn indexes(ptr: *anyopaque, arena: std.mem.Allocator, table: []const u8) Error![]driver.IndexInfo {
        var r = try run(ptr, from(ptr).gpa,
            \\SELECT index_name, MIN(non_unique) = 0, GROUP_CONCAT(column_name ORDER BY seq_in_index SEPARATOR ', ')
            \\FROM information_schema.statistics WHERE table_schema = DATABASE() AND table_name = ?
            \\GROUP BY index_name ORDER BY index_name
        , &.{.{ .text = table }});
        defer r.deinit();
        const out = try arena.alloc(driver.IndexInfo, r.row_count);
        for (out, 0..) |*o, i| o.* = .{ .name = try arena.dupe(u8, r.cell(i, 0).text), .unique = std.mem.eql(u8, r.cell(i, 1).text, "1"), .columns = try arena.dupe(u8, r.cell(i, 2).text) };
        return out;
    }

    fn comments(ptr: *anyopaque, arena: std.mem.Allocator, table: []const u8) Error![]driver.ColumnComment {
        var r = run(ptr, from(ptr).gpa,
            \\SELECT column_name, column_comment FROM information_schema.columns
            \\WHERE table_schema = DATABASE() AND table_name = ? AND column_comment <> ''
        , &.{.{ .text = table }}) catch return &.{};
        defer r.deinit();
        return driver.commentsFrom(arena, &r);
    }

    fn referencing(ptr: *anyopaque, arena: std.mem.Allocator, table: []const u8) Error![]driver.Reference {
        var r = run(ptr, from(ptr).gpa,
            \\SELECT table_name, column_name, referenced_column_name FROM information_schema.key_column_usage
            \\WHERE table_schema = DATABASE() AND referenced_table_schema = DATABASE() AND referenced_table_name = ?
            \\ORDER BY table_name, column_name
        , &.{.{ .text = table }}) catch return &.{};
        defer r.deinit();
        return driver.referencesFrom(arena, &r);
    }

    fn foreignKeys(ptr: *anyopaque, arena: std.mem.Allocator, table: []const u8) Error![]driver.ForeignKey {
        var r = try run(ptr, from(ptr).gpa,
            \\SELECT column_name, referenced_table_name, referenced_column_name FROM information_schema.key_column_usage
            \\WHERE table_schema = DATABASE() AND table_name = ? AND referenced_table_name IS NOT NULL
            \\ORDER BY constraint_name, ordinal_position
        , &.{.{ .text = table }});
        defer r.deinit();
        const out = try arena.alloc(driver.ForeignKey, r.row_count);
        for (out, 0..) |*o, i| o.* = .{ .column = try arena.dupe(u8, r.cell(i, 0).text), .ref_table = try arena.dupe(u8, r.cell(i, 1).text), .ref_column = try arena.dupe(u8, r.cell(i, 2).text) };
        return out;
    }

    fn routines(ptr: *anyopaque, arena: std.mem.Allocator) Error![]driver.Routine {
        var r = try run(ptr, from(ptr).gpa,
            \\SELECT trigger_name, 'trigger', event_object_table, action_statement FROM information_schema.triggers WHERE trigger_schema = DATABASE()
            \\UNION ALL
            \\SELECT routine_name, LOWER(routine_type), '', COALESCE(routine_definition, '') FROM information_schema.routines WHERE routine_schema = DATABASE()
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

    fn ddl(ptr: *anyopaque, arena: std.mem.Allocator, table: []const u8) Error!?[]const u8 {
        const q = try driver.quote(arena, table, '`');
        const sql = try std.fmt.allocPrint(arena, "SHOW CREATE TABLE {s}", .{q});
        var r = run(ptr, from(ptr).gpa, sql, &.{}) catch return null;
        defer r.deinit();
        if (r.row_count == 0 or r.columns.len < 2) return null;
        return try arena.dupe(u8, r.cell(0, 1).text);
    }
};

test "interpolate leaves quoted question marks" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const got = try MyConn.interpolate(arena.allocator(), "SELECT '?', `a?` FROM t WHERE x = ? AND y = ?", &.{ .{ .text = "o'k" }, .null });
    try std.testing.expectEqualStrings("SELECT '?', `a?` FROM t WHERE x = 'o\\'k' AND y = NULL", got);
}

test "what stating a column again keeps" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const none: driver.Cell = .{ .text = "NULL", .is_null = true };
    const k = try MyConn.keptOfColumn(a, "auto_increment", none, none, .{ .text = "" });
    try std.testing.expectEqualStrings("AUTO_INCREMENT", k.tail);
    try std.testing.expectEqualStrings("", k.charset);
    const t = try MyConn.keptOfColumn(a, "DEFAULT_GENERATED on update CURRENT_TIMESTAMP(3)", .{ .text = "utf8mb4" }, .{ .text = "utf8mb4_bin" }, .{ .text = "it's" });
    try std.testing.expectEqualStrings("on update CURRENT_TIMESTAMP(3) COMMENT 'it''s'", t.tail);
    try std.testing.expectEqualStrings("CHARACTER SET utf8mb4 COLLATE utf8mb4_bin", t.charset);
    try std.testing.expect(!t.generated);
    try std.testing.expect((try MyConn.keptOfColumn(a, "STORED GENERATED", none, none, none)).generated);
}
