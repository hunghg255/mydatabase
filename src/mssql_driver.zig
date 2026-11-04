//! The SQL Server driver: TDS 7.4 (`tds_proto.zig`) over TCP, in Zig
//! alone, with SQL Server authentication. A statement goes as a SQL batch
//! with `?` written in as N'...' literals; Stop sends an attention. TLS
//! runs its handshake inside PRELOGIN packets (`tds_tls.zig`), then
//! carries everything. Databases are the schemas.
const std = @import("std");
const driver = @import("driver.zig");
const transport = @import("transport.zig");
const tds = @import("tds_proto.zig");
const Shim = @import("tds_tls.zig").Shim;

const Conn = driver.Conn;
const Error = Conn.Error;

pub const Options = struct {
    host: []const u8 = "localhost",
    port: u16 = 1433,
    user: []const u8 = "sa",
    password: []const u8 = "",
    database: []const u8 = "",
    tls: transport.Mode = .off,
};

pub const MssqlConn = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    t: transport.Transport = undefined,
    err_buf: [1024]u8 = undefined,
    /// What the last statement printed (PRINT, informational messages).
    messages: std.ArrayList(u8) = .empty,
    err_len: usize = 0,
    broken: bool = false,
    /// A statement is running, so Stop has something to stop.
    running: std.atomic.Value(bool) = .init(false),
    attention: std.atomic.Value(bool) = .init(false),
    write_lock: std.Io.Mutex = .init,
    shim: Shim = undefined,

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

    pub const dialect: driver.Dialect = .{ .quote = '"', .paging = .offset_fetch, .string_prefix = "N", .ddl = .mssql };

    pub fn open(gpa: std.mem.Allocator, io: std.Io, o: Options, message: []u8, message_len: *usize) error{ Failed, OutOfMemory }!Conn {
        const self = try gpa.create(MssqlConn);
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

    fn connect(self: *MssqlConn, o: Options) !void {
        // Prefer asks without TLS first, and again with it if the server
        // requires it.
        const want_tls = o.tls == .require or o.tls == .verify;
        self.attempt(o, want_tls) catch |e| {
            if (e != error.NeedsTls or o.tls != .prefer) return e;
            try self.attempt(o, true);
        };
    }

    fn attempt(self: *MssqlConn, o: Options, use_tls: bool) !void {
        self.t.connect(self.io, o.host, o.port) catch |e| return self.failFmt("Couldn't reach {s}:{d} ({s})", .{ o.host, o.port, @errorName(e) });
        errdefer self.t.close(self.gpa);
        var arena: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        try self.send(.prelogin, try tds.prelogin(a, if (use_tls) .on else .not_supported));
        const pre = try self.receive(a);
        const answer = tds.preloginEncrypt(pre) orelse .not_supported;
        if (use_tls) {
            if (answer != .on and answer != .required) return self.failWith("The server doesn't offer encryption");
            self.shim.init(&self.t.sock_reader.interface, &self.t.sock_writer.interface);
            self.t.startTlsOver(self.gpa, o.host, if (o.tls == .verify) .verify else .require, &self.shim.reader, &self.shim.writer, &self.shim.writer) catch |e|
                return self.failFmt("TLS handshake failed ({s})", .{@errorName(e)});
            self.shim.framed = false;
        } else switch (answer) {
            .not_supported, .off => {},
            else => {
                self.failWith("The server requires encryption; set TLS to Prefer or Require") catch {};
                return error.NeedsTls;
            },
        }
        try self.send(.login7, try tds.login7(a, .{ .user = o.user, .password = o.password, .server = o.host, .database = o.database }));
        const reply = try self.receive(a);
        var ok = false;
        _ = try self.tokens(a, reply, null, &ok);
        if (!ok) return if (self.err_len > 0) error.Failed else self.failWith("The server didn't accept the login");
    }

    /// Sends one message, in packets.
    fn send(self: *MssqlConn, kind: tds.Packet, body: []const u8) error{Failed}!void {
        self.write_lock.lockUncancelable(self.io);
        defer self.write_lock.unlock(self.io);
        const w = self.t.writer();
        const room = tds.packet_size - tds.header_len;
        var i: usize = 0;
        var id: u8 = 1;
        while (true) : (id +%= 1) {
            const n = @min(room, body.len - i);
            const last = i + n == body.len;
            w.writeAll(&tds.header(kind, n, id, last)) catch return self.lost();
            w.writeAll(body[i..][0..n]) catch return self.lost();
            i += n;
            if (last) break;
        }
        self.t.flush() catch return self.lost();
    }

    /// Reads one message: its packets' bodies, joined.
    fn receive(self: *MssqlConn, a: std.mem.Allocator) error{ Failed, OutOfMemory }![]const u8 {
        var out: std.ArrayList(u8) = .empty;
        const r = self.t.reader();
        while (true) {
            const h = r.takeArray(tds.header_len) catch return self.lost();
            const len = std.mem.readInt(u16, h[2..4], .big);
            if (len < tds.header_len) return self.lost();
            const at = out.items.len;
            try out.resize(a, at + len - tds.header_len);
            r.readSliceAll(out.items[at..]) catch return self.lost();
            if (h[1] & 0x01 != 0) return out.items;
            if (out.items.len > 1 << 30) return self.failWith("The result is too large");
        }
    }

    fn lost(self: *MssqlConn) error{Failed} {
        self.broken = true;
        return self.failWith("The connection to the server was lost");
    }

    fn failWith(self: *MssqlConn, msg: []const u8) error{Failed} {
        self.err_len = @min(msg.len, self.err_buf.len);
        @memcpy(self.err_buf[0..self.err_len], msg[0..self.err_len]);
        return error.Failed;
    }

    fn failFmt(self: *MssqlConn, comptime fmt: []const u8, args: anytype) error{Failed} {
        const s = std.fmt.bufPrint(&self.err_buf, fmt, args) catch self.err_buf[0..];
        self.err_len = s.len;
        return error.Failed;
    }

    /// What a reply's tokens left: done (the last DONE seen), and whether
    /// an attention was acknowledged.
    const Outcome = struct { failed: bool = false, affected: ?i64 = null, attention_ack: bool = false };

    /// Reads a reply's tokens; rows of its first result set go to `rs`.
    /// `login_ok` is set by a LOGINACK.
    fn tokens(self: *MssqlConn, a: std.mem.Allocator, body: []const u8, rs: ?*driver.ResultSet, login_ok: *bool) error{ Failed, OutOfMemory }!Outcome {
        var out: Outcome = .{};
        var r: tds.Reader = .{ .buf = body };
        var types: []tds.Type = &.{};
        var cells: std.ArrayList(driver.Cell) = .empty;
        // Rows go to the first result set with columns; later ones are read past.
        var keep = false;
        var kept = false;
        self.err_len = 0;
        parse: while (!r.done()) {
            const tok = r.int(u8) catch break;
            switch (tok) {
                0x81 => { // COLMETADATA
                    const n = r.int(u16) catch break :parse;
                    if (n == 0xFFFF) continue;
                    types = try a.alloc(tds.Type, n);
                    const names = try a.alloc([]const u8, n);
                    for (types, names) |*t, *nm| {
                        _ = r.take(6) catch break :parse; // UserType, Flags
                        t.* = tds.Type.read(&r, a) catch |e| return self.malformed(e);
                        nm.* = r.bString(a) catch break :parse;
                    }
                    keep = rs != null and !kept;
                    if (keep) {
                        rs.?.columns = names;
                        kept = true;
                    }
                },
                0xD1, 0xD2 => { // ROW, NBCROW
                    var nulls: []const u8 = &.{};
                    if (tok == 0xD2) nulls = r.take((types.len + 7) / 8) catch break :parse;
                    const full = keep and rs.?.row_count < driver.rowLimit();
                    for (types, 0..) |t, i| {
                        const is_null = tok == 0xD2 and nulls[i / 8] & (@as(u8, 1) << @intCast(i % 8)) != 0;
                        const v = if (is_null) null else t.value(&r, a) catch |e| return self.malformed(e);
                        if (!full) continue;
                        try cells.append(a, if (v) |bytes| .{ .text = try t.text(a, bytes), .number = t.numeric() } else .{ .text = "NULL", .is_null = true });
                    }
                    if (full) rs.?.row_count += 1 else if (keep) rs.?.truncated = true;
                },
                0xFD, 0xFE, 0xFF => { // DONE, DONEPROC, DONEINPROC
                    const status = r.int(u16) catch break :parse;
                    _ = r.int(u16) catch break :parse;
                    const count = r.int(u64) catch break :parse;
                    if (status & 0x0010 != 0 and tok != 0xFE) out.affected = @as(i64, @intCast(@min(count, std.math.maxInt(i64))));
                    if (status & 0x0002 != 0) out.failed = true;
                    if (status & 0x0020 != 0) out.attention_ack = true;
                },
                0xAA, 0xAB => { // ERROR, INFO
                    const len = r.int(u16) catch break :parse;
                    const tb = r.take(len) catch break :parse;
                    var er: tds.Reader = .{ .buf = tb };
                    const number = er.int(i32) catch 0;
                    _ = er.take(2) catch {};
                    const msg = er.usString(a) catch "";
                    if (tok == 0xAA) {
                        if (self.err_len == 0) _ = self.failFmt("{s} ({d})", .{ msg, number }) catch {};
                        out.failed = true;
                    } else if (self.messages.items.len < 256 * 1024) {
                        self.messages.print(self.gpa, "{s}\n", .{msg}) catch {};
                    }
                },
                0xAD => { // LOGINACK
                    _ = r.take(r.int(u16) catch break :parse) catch break :parse;
                    login_ok.* = true;
                },
                0xE3, 0xA9, 0xA5, 0xA4 => _ = r.take(r.int(u16) catch break :parse) catch break :parse, // ENVCHANGE, ORDER, COLINFO, TABNAME
                0x79 => _ = r.take(4) catch break :parse, // RETURNSTATUS
                0xAC => _ = r.take(r.int(u16) catch break :parse) catch break :parse, // RETURNVALUE
                0xAE => { // FEATUREEXTACK
                    while (true) {
                        const id = r.int(u8) catch break :parse;
                        if (id == 0xFF) break;
                        _ = r.take(r.int(u32) catch break :parse) catch break :parse;
                    }
                },
                else => return self.failFmt("Unknown TDS token 0x{X:0>2}", .{tok}),
            }
        }
        if (rs) |set| set.cells = cells.items;
        return out;
    }

    fn malformed(self: *MssqlConn, e: anyerror) error{ Failed, OutOfMemory } {
        if (e == error.OutOfMemory) return error.OutOfMemory;
        return self.failFmt("The server's reply couldn't be read ({s})", .{@errorName(e)});
    }

    fn from(ptr: *anyopaque) *MssqlConn {
        return @ptrCast(@alignCast(ptr));
    }

    fn takeOutput(ptr: *anyopaque, gpa: std.mem.Allocator) ?[]u8 {
        const self = from(ptr);
        if (self.messages.items.len == 0) return null;
        return gpa.dupe(u8, self.messages.items) catch null;
    }

    fn close(ptr: *anyopaque) void {
        const self = from(ptr);
        self.messages.deinit(self.gpa);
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

    /// An attention: the server stops the batch and says so.
    fn interrupt(ptr: *anyopaque) void {
        const self = from(ptr);
        if (!self.running.load(.acquire) or self.attention.swap(true, .acq_rel)) return;
        self.send(.attention, &.{}) catch {};
    }

    fn run(ptr: *anyopaque, gpa: std.mem.Allocator, sql: []const u8, params: []const driver.Param) Error!driver.ResultSet {
        const self = from(ptr);
        if (self.broken) return self.failWith("The connection to the server was lost; reconnect");
        self.messages.clearRetainingCapacity();
        var result: driver.ResultSet = .init(gpa);
        errdefer result.deinit();
        const a = result.arena.allocator();
        var text = try interpolate(a, sql, params);
        // A transaction's start, as the views write it.
        const bare = std.mem.trim(u8, text, " \t\r\n;");
        if (std.ascii.eqlIgnoreCase(bare, "BEGIN")) text = "BEGIN TRANSACTION";
        self.attention.store(false, .release);
        self.running.store(true, .release);
        defer self.running.store(false, .release);
        try self.send(.sql_batch, try tds.sqlBatch(a, text));
        var scratch: std.heap.ArenaAllocator = .init(gpa);
        defer scratch.deinit();
        var ok = false;
        var out = try self.tokens(a, try self.receive(scratch.allocator()), &result, &ok);
        // After an attention, the reply that acknowledges it.
        while (self.attention.load(.acquire) and !out.attention_ack) {
            _ = scratch.reset(.retain_capacity);
            const more = try self.tokens(a, try self.receive(scratch.allocator()), null, &ok);
            out.attention_ack = more.attention_ack;
        }
        if (self.attention.load(.acquire)) return self.failWith("Stopped");
        if (out.failed) return if (self.err_len > 0) error.Failed else self.failWith("The statement failed");
        if (result.columns.len == 0) result.affected = out.affected;
        return result;
    }

    /// A query of the server's catalog.
    fn list(self: *MssqlConn, sql: []const u8, params: []const driver.Param) Error!driver.ResultSet {
        return run(self, self.gpa, sql, params);
    }

    fn tables(ptr: *anyopaque, arena: std.mem.Allocator) Error![]driver.TableInfo {
        const self = from(ptr);
        var r = try self.list("SELECT TABLE_NAME, TABLE_TYPE FROM INFORMATION_SCHEMA.TABLES WHERE TABLE_SCHEMA = SCHEMA_NAME() ORDER BY TABLE_TYPE, TABLE_NAME", &.{});
        defer r.deinit();
        const out = try arena.alloc(driver.TableInfo, r.row_count);
        for (out, 0..) |*o, i| o.* = .{ .name = try arena.dupe(u8, r.cell(i, 0).text), .kind = if (std.mem.eql(u8, r.cell(i, 1).text, "VIEW")) .view else .table };
        return out;
    }

    fn columns(ptr: *anyopaque, arena: std.mem.Allocator, table: []const u8) Error![]driver.ColumnInfo {
        const self = from(ptr);
        var r = try self.list(
            \\SELECT c.COLUMN_NAME, c.DATA_TYPE + CASE WHEN c.CHARACTER_MAXIMUM_LENGTH = -1 THEN '(max)'
            \\  WHEN c.CHARACTER_MAXIMUM_LENGTH IS NOT NULL THEN '(' + CAST(c.CHARACTER_MAXIMUM_LENGTH AS varchar(10)) + ')'
            \\  WHEN c.DATA_TYPE IN ('decimal', 'numeric') THEN '(' + CAST(c.NUMERIC_PRECISION AS varchar(10)) + ',' + CAST(c.NUMERIC_SCALE AS varchar(10)) + ')'
            \\  ELSE '' END,
            \\  c.IS_NULLABLE, c.COLUMN_DEFAULT,
            \\  CASE WHEN EXISTS (SELECT 1 FROM INFORMATION_SCHEMA.TABLE_CONSTRAINTS tc JOIN INFORMATION_SCHEMA.KEY_COLUMN_USAGE k
            \\    ON k.CONSTRAINT_NAME = tc.CONSTRAINT_NAME AND k.TABLE_SCHEMA = tc.TABLE_SCHEMA
            \\    WHERE tc.CONSTRAINT_TYPE = 'PRIMARY KEY' AND tc.TABLE_SCHEMA = c.TABLE_SCHEMA AND tc.TABLE_NAME = c.TABLE_NAME AND k.COLUMN_NAME = c.COLUMN_NAME) THEN 1 ELSE 0 END
            \\FROM INFORMATION_SCHEMA.COLUMNS c WHERE c.TABLE_SCHEMA = SCHEMA_NAME() AND c.TABLE_NAME = ? ORDER BY c.ORDINAL_POSITION
        , &.{.{ .text = table }});
        defer r.deinit();
        const out = try arena.alloc(driver.ColumnInfo, r.row_count);
        for (out, 0..) |*o, i| o.* = .{
            .name = try arena.dupe(u8, r.cell(i, 0).text),
            .type_name = try arena.dupe(u8, r.cell(i, 1).text),
            .not_null = std.mem.eql(u8, r.cell(i, 2).text, "NO"),
            .default = if (r.cell(i, 3).is_null) null else try arena.dupe(u8, r.cell(i, 3).text),
            .primary_key = std.mem.eql(u8, r.cell(i, 4).text, "1"),
        };
        return out;
    }

    fn indexes(ptr: *anyopaque, arena: std.mem.Allocator, table: []const u8) Error![]driver.IndexInfo {
        const self = from(ptr);
        var r = self.list(
            \\SELECT i.name, i.is_unique, STRING_AGG(c.name, ', ') WITHIN GROUP (ORDER BY ic.key_ordinal)
            \\FROM sys.indexes i JOIN sys.index_columns ic ON ic.object_id = i.object_id AND ic.index_id = i.index_id
            \\JOIN sys.columns c ON c.object_id = ic.object_id AND c.column_id = ic.column_id
            \\WHERE i.object_id = OBJECT_ID(?) AND i.name IS NOT NULL GROUP BY i.name, i.is_unique ORDER BY i.name
        , &.{.{ .text = table }}) catch return &.{};
        defer r.deinit();
        const out = try arena.alloc(driver.IndexInfo, r.row_count);
        for (out, 0..) |*o, i| o.* = .{ .name = try arena.dupe(u8, r.cell(i, 0).text), .unique = std.mem.eql(u8, r.cell(i, 1).text, "1"), .columns = try arena.dupe(u8, r.cell(i, 2).text) };
        return out;
    }

    fn comments(ptr: *anyopaque, arena: std.mem.Allocator, table: []const u8) Error![]driver.ColumnComment {
        const self = from(ptr);
        var r = self.list(
            \\SELECT c.name, CAST(p.value AS nvarchar(4000)) FROM sys.extended_properties p
            \\JOIN sys.columns c ON c.object_id = p.major_id AND c.column_id = p.minor_id
            \\WHERE p.class = 1 AND p.name = 'MS_Description' AND p.major_id = OBJECT_ID(?)
        , &.{.{ .text = table }}) catch return &.{};
        defer r.deinit();
        return driver.commentsFrom(arena, &r);
    }

    fn tableComments(ptr: *anyopaque, arena: std.mem.Allocator) Error![]driver.ColumnComment {
        const self = from(ptr);
        var r = self.list(
            \\SELECT OBJECT_NAME(p.major_id), CAST(p.value AS nvarchar(4000)) FROM sys.extended_properties p
            \\WHERE p.class = 1 AND p.minor_id = 0 AND p.name = 'MS_Description' AND OBJECT_SCHEMA_NAME(p.major_id) = SCHEMA_NAME()
        , &.{}) catch return &.{};
        defer r.deinit();
        return driver.commentsFrom(arena, &r);
    }

    fn referencing(ptr: *anyopaque, arena: std.mem.Allocator, table: []const u8) Error![]driver.Reference {
        const self = from(ptr);
        var r = self.list(
            \\SELECT OBJECT_NAME(f.parent_object_id), pc.name, rc.name FROM sys.foreign_key_columns f
            \\JOIN sys.columns pc ON pc.object_id = f.parent_object_id AND pc.column_id = f.parent_column_id
            \\JOIN sys.columns rc ON rc.object_id = f.referenced_object_id AND rc.column_id = f.referenced_column_id
            \\WHERE f.referenced_object_id = OBJECT_ID(?) ORDER BY 1, 2
        , &.{.{ .text = table }}) catch return &.{};
        defer r.deinit();
        return driver.referencesFrom(arena, &r);
    }

    fn foreignKeys(ptr: *anyopaque, arena: std.mem.Allocator, table: []const u8) Error![]driver.ForeignKey {
        const self = from(ptr);
        var r = self.list(
            \\SELECT pc.name, OBJECT_NAME(f.referenced_object_id), rc.name FROM sys.foreign_key_columns f
            \\JOIN sys.columns pc ON pc.object_id = f.parent_object_id AND pc.column_id = f.parent_column_id
            \\JOIN sys.columns rc ON rc.object_id = f.referenced_object_id AND rc.column_id = f.referenced_column_id
            \\WHERE f.parent_object_id = OBJECT_ID(?)
        , &.{.{ .text = table }}) catch return &.{};
        defer r.deinit();
        const out = try arena.alloc(driver.ForeignKey, r.row_count);
        for (out, 0..) |*o, i| o.* = .{ .column = try arena.dupe(u8, r.cell(i, 0).text), .ref_table = try arena.dupe(u8, r.cell(i, 1).text), .ref_column = try arena.dupe(u8, r.cell(i, 2).text) };
        return out;
    }

    fn routines(ptr: *anyopaque, arena: std.mem.Allocator) Error![]driver.Routine {
        const self = from(ptr);
        var r = self.list(
            \\SELECT o.name, CASE o.type WHEN 'TR' THEN 'trigger' WHEN 'P' THEN 'procedure' ELSE 'function' END,
            \\  ISNULL(OBJECT_NAME(o.parent_object_id), ''), m.definition
            \\FROM sys.sql_modules m JOIN sys.objects o ON o.object_id = m.object_id
            \\WHERE o.type IN ('P', 'FN', 'IF', 'TF', 'TR') AND o.schema_id = SCHEMA_ID() ORDER BY o.type, o.name
        , &.{}) catch return &.{};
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

    /// A view's definition, or a CREATE TABLE written from the columns.
    fn ddl(ptr: *anyopaque, arena: std.mem.Allocator, table: []const u8) Error!?[]const u8 {
        const self = from(ptr);
        if (self.list("SELECT OBJECT_DEFINITION(OBJECT_ID(?))", &.{.{ .text = table }})) |res| {
            var r = res;
            defer r.deinit();
            if (r.row_count > 0 and !r.cell(0, 0).is_null) return try arena.dupe(u8, r.cell(0, 0).text);
        } else |_| {}
        const cols = try columns(ptr, arena, table);
        if (cols.len == 0) return null;
        var out: std.ArrayList(u8) = .empty;
        try out.print(arena, "CREATE TABLE {s} (\n", .{try driver.quote(arena, table, '"')});
        var pk: std.ArrayList(u8) = .empty;
        for (cols, 0..) |c, i| {
            try out.print(arena, "    {s} {s}{s}", .{ try driver.quote(arena, c.name, '"'), c.type_name, if (c.not_null) " NOT NULL" else "" });
            if (c.default) |d| try out.print(arena, " DEFAULT {s}", .{d});
            if (i + 1 < cols.len) try out.appendSlice(arena, ",\n");
            if (c.primary_key) {
                if (pk.items.len > 0) try pk.appendSlice(arena, ", ");
                try pk.appendSlice(arena, try driver.quote(arena, c.name, '"'));
            }
        }
        if (pk.items.len > 0) try out.print(arena, ",\n    PRIMARY KEY ({s})", .{pk.items});
        try out.appendSlice(arena, "\n)");
        return out.items;
    }

    fn schemas(ptr: *anyopaque, arena: std.mem.Allocator) Error!Conn.Schemas {
        const self = from(ptr);
        var r = try self.list("SELECT name, DB_NAME() FROM sys.databases ORDER BY name", &.{});
        defer r.deinit();
        const names = try arena.alloc([]const u8, r.row_count);
        for (names, 0..) |*n, i| n.* = try arena.dupe(u8, r.cell(i, 0).text);
        return .{ .names = names, .current = if (r.row_count > 0) try arena.dupe(u8, r.cell(0, 1).text) else "" };
    }

    fn useSchema(ptr: *anyopaque, name: []const u8) Error!void {
        const self = from(ptr);
        const q = try driver.quote(self.gpa, name, '"');
        defer self.gpa.free(q);
        const sql = try std.fmt.allocPrint(self.gpa, "USE {s}", .{q});
        defer self.gpa.free(sql);
        var r = try run(self, self.gpa, sql, &.{});
        r.deinit();
    }
};

/// `?` written in as literals, text as N'...' (Unicode).
fn interpolate(a: std.mem.Allocator, sql: []const u8, params: []const driver.Param) ![]const u8 {
    if (params.len == 0) return sql;
    var out: std.ArrayList(u8) = .empty;
    var p: usize = 0;
    var in: u8 = 0;
    for (sql) |ch| {
        if (in != 0) {
            try out.append(a, ch);
            if (ch == in) in = 0;
        } else if (ch == '\'' or ch == '"' or ch == '[') {
            in = if (ch == '[') ']' else ch;
            try out.append(a, ch);
        } else if (ch == '?' and p < params.len) {
            switch (params[p]) {
                .null => try out.appendSlice(a, "NULL"),
                .integer => |n| try out.print(a, "{d}", .{n}),
                .text => |t| {
                    try out.append(a, 'N');
                    try out.appendSlice(a, try driver.quote(a, t, '\''));
                },
            }
            p += 1;
        } else try out.append(a, ch);
    }
    return out.items;
}

test "interpolate as N literals" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectEqualStrings("SELECT [a?], N'it''s', 3", try interpolate(arena.allocator(), "SELECT [a?], ?, ?", &.{ .{ .text = "it's" }, .{ .integer = 3 } }));
}
