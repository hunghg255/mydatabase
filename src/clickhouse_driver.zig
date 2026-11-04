//! The ClickHouse driver: its HTTP interface (8123, or 8443 over TLS)
//! through `std.http.Client`, in Zig alone. A statement is POSTed as the
//! body, reading statements with `FORMAT TabSeparatedWithNamesAndTypes`;
//! `?` parameters are written in as escaped literals. Each request has a
//! query_id, which `interrupt` kills. The schema is read from `system`.
const std = @import("std");
const driver = @import("driver.zig");

const Conn = driver.Conn;
const Error = Conn.Error;

pub const Options = struct {
    host: []const u8 = "localhost",
    port: u16 = 8123,
    user: []const u8 = "default",
    password: []const u8 = "",
    database: []const u8 = "",
    https: bool = false,
};

pub const ChConn = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    client: std.http.Client,
    base: [320]u8 = undefined,
    base_len: usize = 0,
    user: [128]u8 = undefined,
    user_len: usize = 0,
    password: [256]u8 = undefined,
    password_len: usize = 0,
    database: [128]u8 = undefined,
    database_len: usize = 0,
    /// The running request's query_id, for KILL QUERY.
    query_id: [32]u8 = @splat('0'),
    err_buf: [1024]u8 = undefined,
    err_len: usize = 0,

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
        .schemas = schemas,
        .use_schema = useSchema,
    };

    pub const dialect: driver.Dialect = .{ .quote = '`', .backslash_escapes = true };

    pub fn open(gpa: std.mem.Allocator, io: std.Io, o: Options, message: []u8, message_len: *usize) error{ Failed, OutOfMemory }!Conn {
        const self = try gpa.create(ChConn);
        self.* = .{ .gpa = gpa, .io = io, .client = .{ .allocator = gpa, .io = io } };
        const b = std.fmt.bufPrint(&self.base, "{s}://{s}:{d}/", .{ if (o.https) "https" else "http", o.host, o.port }) catch "";
        self.base_len = b.len;
        put(&self.user, &self.user_len, if (o.user.len > 0) o.user else "default");
        put(&self.password, &self.password_len, o.password);
        put(&self.database, &self.database_len, o.database);
        const c: Conn = .{ .ptr = self, .vtable = &vtable, .dialect = dialect };
        var r = run(self, gpa, "SELECT version()", &.{}) catch {
            const why = self.err_buf[0..self.err_len];
            const m = @min(why.len, message.len);
            @memcpy(message[0..m], why[0..m]);
            message_len.* = m;
            self.client.deinit();
            gpa.destroy(self);
            return error.Failed;
        };
        r.deinit();
        return c;
    }

    fn put(buf: []u8, len: *usize, s: []const u8) void {
        len.* = @min(s.len, buf.len);
        @memcpy(buf[0..len.*], s[0..len.*]);
    }

    fn from(ptr: *anyopaque) *ChConn {
        return @ptrCast(@alignCast(ptr));
    }

    fn close(ptr: *anyopaque) void {
        const self = from(ptr);
        self.client.deinit();
        self.gpa.destroy(self);
    }

    fn lastError(ptr: *anyopaque) []const u8 {
        const self = from(ptr);
        return self.err_buf[0..self.err_len];
    }

    fn failWith(self: *ChConn, msg: []const u8) error{Failed} {
        const m = std.mem.trimEnd(u8, msg, "\r\n ");
        self.err_len = @min(m.len, self.err_buf.len);
        @memcpy(self.err_buf[0..self.err_len], m[0..self.err_len]);
        return error.Failed;
    }

    /// POSTs `body` and returns the response's body (or fails with it).
    fn post(self: *ChConn, a: std.mem.Allocator, client: *std.http.Client, body: []const u8, query_id: []const u8) error{ Failed, OutOfMemory }![]const u8 {
        var url: std.ArrayList(u8) = .empty;
        try url.appendSlice(a, self.base[0..self.base_len]);
        try url.print(a, "?query_id={s}", .{query_id});
        if (self.database_len > 0) try url.print(a, "&database={s}", .{self.database[0..self.database_len]});
        var out: std.Io.Writer.Allocating = .init(a);
        const r = client.fetch(.{
            .location = .{ .url = url.items },
            .method = .POST,
            .payload = body,
            .response_writer = &out.writer,
            .privileged_headers = &.{
                .{ .name = "X-ClickHouse-User", .value = self.user[0..self.user_len] },
                .{ .name = "X-ClickHouse-Key", .value = self.password[0..self.password_len] },
            },
        }) catch |e| {
            var buf: [256]u8 = undefined;
            return self.failWith(std.fmt.bufPrint(&buf, "Couldn't reach {s} ({s})", .{ self.base[0..self.base_len], @errorName(e) }) catch "Couldn't reach the server");
        };
        if (r.status != .ok) return self.failWith(out.written());
        return out.written();
    }

    fn interrupt(ptr: *anyopaque) void {
        const self = from(ptr);
        var arena: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena.deinit();
        var client: std.http.Client = .{ .allocator = self.gpa, .io = self.io };
        defer client.deinit();
        const sql = std.fmt.allocPrint(arena.allocator(), "KILL QUERY WHERE query_id = '{s}' ASYNC", .{&self.query_id}) catch return;
        _ = self.post(arena.allocator(), &client, sql, "kill") catch {};
    }

    fn reads(sql: []const u8) bool {
        var it = std.mem.tokenizeAny(u8, sql, " \t\r\n(");
        const first = it.next() orelse return false;
        for ([_][]const u8{ "select", "with", "show", "describe", "desc", "exists", "explain" }) |k| if (std.ascii.eqlIgnoreCase(first, k)) return true;
        return false;
    }

    fn run(ptr: *anyopaque, gpa: std.mem.Allocator, sql_in: []const u8, params: []const driver.Param) Error!driver.ResultSet {
        const self = from(ptr);
        var result: driver.ResultSet = .init(gpa);
        errdefer result.deinit();
        const a = result.arena.allocator();
        var sql = std.mem.trimEnd(u8, try interpolate(a, sql_in, params), " \t\r\n;");
        const rows = reads(sql) and std.ascii.findIgnoreCase(sql, " format ") == null;
        if (rows) sql = try std.fmt.allocPrint(a, "{s}\nFORMAT TabSeparatedWithNamesAndTypes", .{sql});
        var id_raw: [16]u8 = undefined;
        self.io.random(&id_raw);
        self.query_id = std.fmt.bytesToHex(id_raw, .lower);
        const body = try self.post(a, &self.client, sql, &self.query_id);
        if (!rows) {
            result.affected = 0;
            return result;
        }
        try parseTsv(a, &result, body);
        return result;
    }

    fn tables(ptr: *anyopaque, arena: std.mem.Allocator) Error![]driver.TableInfo {
        var r = try run(ptr, from(ptr).gpa, "SELECT name, engine LIKE '%View' FROM system.tables WHERE database = currentDatabase() ORDER BY name", &.{});
        defer r.deinit();
        const out = try arena.alloc(driver.TableInfo, r.row_count);
        for (out, 0..) |*o, i| o.* = .{ .name = try arena.dupe(u8, r.cell(i, 0).text), .kind = if (std.mem.eql(u8, r.cell(i, 1).text, "1")) .view else .table };
        return out;
    }

    fn columns(ptr: *anyopaque, arena: std.mem.Allocator, table: []const u8) Error![]driver.ColumnInfo {
        var r = try run(ptr, from(ptr).gpa, "SELECT name, type, default_expression, is_in_primary_key FROM system.columns WHERE database = currentDatabase() AND table = ? ORDER BY position", &.{.{ .text = table }});
        defer r.deinit();
        const out = try arena.alloc(driver.ColumnInfo, r.row_count);
        for (out, 0..) |*o, i| {
            const ty = try arena.dupe(u8, r.cell(i, 1).text);
            o.* = .{
                .name = try arena.dupe(u8, r.cell(i, 0).text),
                .type_name = ty,
                .not_null = !std.mem.startsWith(u8, ty, "Nullable("),
                .default = if (r.cell(i, 2).text.len == 0) null else try arena.dupe(u8, r.cell(i, 2).text),
                .primary_key = std.mem.eql(u8, r.cell(i, 3).text, "1"),
            };
        }
        return out;
    }

    fn indexes(ptr: *anyopaque, arena: std.mem.Allocator, table: []const u8) Error![]driver.IndexInfo {
        var r = run(ptr, from(ptr).gpa, "SELECT name, expr FROM system.data_skipping_indices WHERE database = currentDatabase() AND table = ?", &.{.{ .text = table }}) catch return &.{};
        defer r.deinit();
        const out = try arena.alloc(driver.IndexInfo, r.row_count);
        for (out, 0..) |*o, i| o.* = .{ .name = try arena.dupe(u8, r.cell(i, 0).text), .unique = false, .columns = try arena.dupe(u8, r.cell(i, 1).text) };
        return out;
    }

    fn ddl(ptr: *anyopaque, arena: std.mem.Allocator, table: []const u8) Error!?[]const u8 {
        var r = run(ptr, from(ptr).gpa, "SELECT create_table_query FROM system.tables WHERE database = currentDatabase() AND name = ?", &.{.{ .text = table }}) catch return null;
        defer r.deinit();
        if (r.row_count == 0) return null;
        return try arena.dupe(u8, r.cell(0, 0).text);
    }

    fn foreignKeys(_: *anyopaque, _: std.mem.Allocator, _: []const u8) Error![]driver.ForeignKey {
        return &.{};
    }
    fn routines(_: *anyopaque, _: std.mem.Allocator) Error![]driver.Routine {
        return &.{};
    }

    fn schemas(ptr: *anyopaque, arena: std.mem.Allocator) Error!Conn.Schemas {
        var r = try run(ptr, from(ptr).gpa, "SELECT name, name = currentDatabase() FROM system.databases WHERE name NOT IN ('system', 'INFORMATION_SCHEMA', 'information_schema') ORDER BY name", &.{});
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
        put(&self.database, &self.database_len, name);
    }
};

/// `?` outside strings and quoted names written in as literals.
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
            if (ch == '\\' and i + 1 < sql.len) {
                i += 1;
                try out.append(a, sql[i]);
            } else if (ch == quote) quote = 0;
        } else if (ch == '\'' or ch == '"' or ch == '`') {
            quote = ch;
            try out.append(a, ch);
        } else if (ch == '?' and p < params.len) {
            switch (params[p]) {
                .null => try out.appendSlice(a, "NULL"),
                .integer => |n| try out.print(a, "{d}", .{n}),
                .text => |t| {
                    try out.append(a, '\'');
                    for (t) |c| switch (c) {
                        '\'' => try out.appendSlice(a, "\\'"),
                        '\\' => try out.appendSlice(a, "\\\\"),
                        else => try out.append(a, c),
                    };
                    try out.append(a, '\'');
                },
            }
            p += 1;
        } else try out.append(a, ch);
    }
    return out.items;
}

/// A TabSeparatedWithNamesAndTypes body: names, types, then rows; `\N` is
/// NULL and `\t \n \\` are escapes.
fn parseTsv(a: std.mem.Allocator, rs: *driver.ResultSet, body: []const u8) !void {
    var lines = std.mem.splitScalar(u8, body, '\n');
    const names_line = lines.next() orelse return;
    const types_line = lines.next() orelse "";
    var names: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, names_line, '\t');
    while (it.next()) |n| try names.append(a, try unescape(a, n));
    var numeric: std.ArrayList(bool) = .empty;
    var ti = std.mem.splitScalar(u8, types_line, '\t');
    while (ti.next()) |t| {
        const base = if (std.mem.startsWith(u8, t, "Nullable(")) t[9..] else t;
        try numeric.append(a, std.mem.startsWith(u8, base, "Int") or std.mem.startsWith(u8, base, "UInt") or std.mem.startsWith(u8, base, "Float") or std.mem.startsWith(u8, base, "Decimal"));
    }
    rs.columns = names.items;
    var cells: std.ArrayList(driver.Cell) = .empty;
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        if (rs.row_count >= driver.rowLimit()) {
            rs.truncated = true;
            break;
        }
        var fi = std.mem.splitScalar(u8, line, '\t');
        var col: usize = 0;
        while (col < names.items.len) : (col += 1) {
            const f = fi.next() orelse "";
            if (std.mem.eql(u8, f, "\\N")) {
                try cells.append(a, .{ .text = "NULL", .is_null = true });
            } else try cells.append(a, .{ .text = try unescape(a, f), .number = col < numeric.items.len and numeric.items[col] });
        }
        rs.row_count += 1;
    }
    rs.cells = cells.items;
}

fn unescape(a: std.mem.Allocator, s: []const u8) ![]const u8 {
    if (std.mem.indexOfScalar(u8, s, '\\') == null) return a.dupe(u8, s);
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < s.len) : (i += 1) {
        if (s[i] == '\\' and i + 1 < s.len) {
            i += 1;
            try out.append(a, switch (s[i]) {
                't' => '\t',
                'n' => '\n',
                'r' => '\r',
                '0' => 0,
                else => s[i],
            });
        } else try out.append(a, s[i]);
    }
    return out.items;
}

test "tab separated with names and types" {
    var rs: driver.ResultSet = .init(std.testing.allocator);
    defer rs.deinit();
    try parseTsv(rs.arena.allocator(), &rs, "id\tname\tnote\nUInt64\tString\tNullable(String)\n1\tAda\\tL\t\\N\n2\tGrace\tx\\\\y\n");
    try std.testing.expectEqual(@as(usize, 2), rs.row_count);
    try std.testing.expect(rs.cell(0, 0).number);
    try std.testing.expectEqualStrings("Ada\tL", rs.cell(0, 1).text);
    try std.testing.expect(rs.cell(0, 2).is_null);
    try std.testing.expectEqualStrings("x\\y", rs.cell(1, 2).text);
}

test "clickhouse over a fake HTTP server" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const net = std.Io.net;
    const addr = try net.IpAddress.parse("127.0.0.1", 0);
    var server = try addr.listen(io, .{ .reuse_address = true });
    defer server.deinit(io);
    const port = server.socket.address.getPort();
    const Fake = struct {
        fn serve(s: *net.Server, i: std.Io) void {
            const stream = s.accept(i) catch return;
            defer stream.close(i);
            var rb: [8192]u8 = undefined;
            var wb: [8192]u8 = undefined;
            var sr = stream.reader(i, &rb);
            var sw = stream.writer(i, &wb);
            var http: std.http.Server = .init(&sr.interface, &sw.interface);
            while (true) {
                var req = http.receiveHead() catch return;
                var bb: [4096]u8 = undefined;
                const r = req.readerExpectNone(&bb);
                var body: [4096]u8 = undefined;
                const n: usize = @intCast(req.head.content_length orelse 0);
                r.readSliceAll(body[0..n]) catch return;
                const sql = body[0..n];
                const reply = if (std.mem.indexOf(u8, sql, "boom") != null)
                    "Code: 62. DB::Exception: Syntax error"
                else if (std.mem.indexOf(u8, sql, "version()") != null)
                    "version()\nString\n24.8\n"
                else
                    "name\tn\nString\tUInt32\nAda\t1\n";
                const status: std.http.Status = if (std.mem.indexOf(u8, sql, "boom") != null) .bad_request else .ok;
                req.respond(reply, .{ .status = status }) catch return;
            }
        }
    };
    const t = try std.Thread.spawn(.{}, Fake.serve, .{ &server, io });
    var why: [256]u8 = undefined;
    var why_len: usize = 0;
    const conn = ChConn.open(gpa, io, .{ .host = "127.0.0.1", .port = port }, &why, &why_len) catch {
        t.join();
        std.debug.print("open failed: {s}\n", .{why[0..why_len]});
        return error.TestUnexpectedResult;
    };
    var rs = try conn.run(gpa, "SELECT name, n FROM t WHERE name = ?", &.{.{ .text = "Ada" }});
    try std.testing.expectEqualStrings("Ada", rs.cell(0, 0).text);
    try std.testing.expect(rs.cell(0, 1).number);
    rs.deinit();
    try std.testing.expectError(error.Failed, conn.run(gpa, "SELECT boom", &.{}));
    try std.testing.expect(std.mem.indexOf(u8, conn.lastError(), "Syntax error") != null);
    conn.close();
    t.join();
}
