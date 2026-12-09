//! The SeaweedFS driver: the filer's HTTP interface (8888) through
//! `std.http.Client`. "Tables" are what the folder in use holds, "schemas"
//! are the folders to go to, and a statement is a command line
//! (`seaweed_command.zig`): `ls /photos *.jpg`, `cat /notes.txt`.
const std = @import("std");
const driver = @import("driver.zig");
const command = @import("seaweed_command.zig");

const Conn = driver.Conn;
const Error = Conn.Error;

/// The most the sidebar lists, and the folders to choose from.
const max_entries = 5000;
/// What `cat` shows of a file.
const max_cat = 1 << 20;
/// The largest file `upload` sends, as it is read whole.
const max_upload = 512 << 20;
const page = 1000;

pub const Options = struct {
    host: []const u8 = "localhost",
    port: u16 = 8888,
    /// With a user, HTTP Basic (a proxy's); alone, the password is the
    /// filer's JWT.
    user: []const u8 = "",
    password: []const u8 = "",
    /// The folder to start in: "" for the root.
    folder: []const u8 = "",
    https: bool = false,
};

const Entry = struct {
    path: []const u8,
    dir: bool,
    size: u64,
    mime: []const u8,
    modified: []const u8,
    owner: []const u8,
    ttl: i64,

    fn name(e: Entry) []const u8 {
        return std.fs.path.basenamePosix(e.path);
    }
};

const Listing = struct { entries: []Entry, more: bool };

const Response = struct {
    status: std.http.Status,
    body: []const u8,
    /// The body was longer than was asked for.
    cut: bool = false,

    fn ok(r: Response) bool {
        return r.status.class() == .success;
    }
};

pub const SeaweedConn = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    client: std.http.Client,
    /// Holds the address and login.
    arena: std.heap.ArenaAllocator,
    base: []const u8 = "",
    auth: []const u8 = "",
    folder: std.ArrayList(u8) = .empty,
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

    pub fn open(gpa: std.mem.Allocator, io: std.Io, o: Options, message: []u8, message_len: *usize) error{ Failed, OutOfMemory }!Conn {
        const self = try gpa.create(SeaweedConn);
        self.* = .{ .gpa = gpa, .io = io, .client = .{ .allocator = gpa, .io = io }, .arena = .init(gpa) };
        errdefer close(self);
        self.connect(o) catch |e| {
            const why = if (e == error.Failed) self.err_buf[0..self.err_len] else "Out of memory";
            message_len.* = @min(why.len, message.len);
            @memcpy(message[0..message_len.*], why[0..message_len.*]);
            return error.Failed;
        };
        return .{ .ptr = self, .vtable = &vtable, .dialect = .{} };
    }

    fn connect(self: *SeaweedConn, o: Options) Error!void {
        const a = self.arena.allocator();
        // An IPv6 address needs its brackets in a URL.
        const six = std.mem.indexOfScalar(u8, o.host, ':') != null and o.host[0] != '[';
        self.base = try std.fmt.allocPrint(a, "{s}://{s}{s}{s}:{d}", .{ if (o.https) "https" else "http", if (six) "[" else "", o.host, if (six) "]" else "", o.port });
        if (o.user.len > 0) {
            const both = try std.fmt.allocPrint(a, "{s}:{s}", .{ o.user, o.password });
            const enc = std.base64.standard.Encoder;
            const out = try a.alloc(u8, enc.calcSize(both.len));
            self.auth = try std.fmt.allocPrint(a, "Basic {s}", .{enc.encode(out, both)});
        } else if (o.password.len > 0) self.auth = try std.fmt.allocPrint(a, "Bearer {s}", .{o.password});
        // A header can't hold a line's end.
        if (std.mem.indexOfAny(u8, self.auth, "\r\n") != null) return self.failWith("The password holds a line break");
        try self.setFolder(o.folder);
        var scratch: std.heap.ArenaAllocator = .init(self.gpa);
        defer scratch.deinit();
        _ = try self.list(scratch.allocator(), self.folder.items, "", 1);
    }

    fn setFolder(self: *SeaweedConn, path: []const u8) error{OutOfMemory}!void {
        const full = try command.resolve(self.gpa, "/", path);
        defer self.gpa.free(full);
        self.folder.clearRetainingCapacity();
        try self.folder.appendSlice(self.gpa, full);
    }

    fn from(ptr: *anyopaque) *SeaweedConn {
        return @ptrCast(@alignCast(ptr));
    }

    fn close(ptr: *anyopaque) void {
        const self = from(ptr);
        self.client.deinit();
        self.folder.deinit(self.gpa);
        self.arena.deinit();
        self.gpa.destroy(self);
    }

    fn lastError(ptr: *anyopaque) []const u8 {
        const self = from(ptr);
        return self.err_buf[0..self.err_len];
    }

    fn interrupt(_: *anyopaque) void {}

    fn failWith(self: *SeaweedConn, msg: []const u8) error{Failed} {
        const m = std.mem.trim(u8, msg, "\r\n ");
        self.err_len = @min(m.len, self.err_buf.len);
        @memcpy(self.err_buf[0..self.err_len], m[0..self.err_len]);
        return error.Failed;
    }

    fn failFmt(self: *SeaweedConn, comptime fmt: []const u8, args: anytype) error{Failed} {
        var buf: [1024]u8 = undefined;
        return self.failWith(std.fmt.bufPrint(&buf, fmt, args) catch "The request failed");
    }

    /// Why the filer refused, from its answer.
    fn refused(self: *SeaweedConn, path: []const u8, r: Response) error{Failed} {
        return switch (r.status) {
            .not_found => self.failFmt("{s} isn't there", .{path}),
            .unauthorized, .forbidden => self.failWith("The filer refused the login (without a user, the password is its JWT)"),
            .method_not_allowed => self.failWith("The filer doesn't allow this (listing folders may be turned off)"),
            else => self.failFmt("The filer answered {d}: {s}", .{ @backingInt(r.status), r.body[0..@min(r.body.len, 600)] }),
        };
    }

    fn notReached(self: *SeaweedConn, e: anyerror) error{Failed} {
        return self.failFmt("Couldn't reach {s} ({s})", .{ self.base, @errorName(e) });
    }

    fn headers(self: *const SeaweedConn) std.http.Client.Request.Headers {
        return .{
            .authorization = if (self.auth.len > 0) .{ .override = self.auth } else .default,
            // As it is stored, so ranges and sizes are the file's own.
            .accept_encoding = .{ .override = "identity" },
        };
    }

    /// Sends a request for `path` (escaped here) and its query.
    fn request(self: *SeaweedConn, a: std.mem.Allocator, method: std.http.Method, path: []const u8, query: []const u8, payload: ?[]const u8) Error!Response {
        const url = try std.fmt.allocPrint(a, "{s}{s}{s}", .{ self.base, try command.escape(a, path), query });
        var out: std.Io.Writer.Allocating = .init(a);
        const r = self.client.fetch(.{
            .location = .{ .url = url },
            .method = method,
            .payload = payload,
            .keep_alive = false,
            .response_writer = &out.writer,
            .headers = self.headers(),
            .extra_headers = &.{.{ .name = "Accept", .value = "application/json" }},
        }) catch |e| return self.notReached(e);
        return .{ .status = r.status, .body = out.written() };
    }

    /// The first bytes of a file.
    fn head(self: *SeaweedConn, a: std.mem.Allocator, path: []const u8) Error!Response {
        const url = try std.fmt.allocPrint(a, "{s}{s}", .{ self.base, try command.escape(a, path) });
        // Stops a server that doesn't do ranges from sending it all.
        var out: std.Io.Writer = .fixed(try a.alloc(u8, max_cat));
        const r = self.client.fetch(.{
            .location = .{ .url = url },
            .method = .GET,
            .keep_alive = false,
            .response_writer = &out,
            .headers = self.headers(),
            .extra_headers = &.{.{ .name = "Range", .value = std.fmt.comptimePrint("bytes=0-{d}", .{max_cat - 1}) }},
        }) catch |e| {
            if (e == error.WriteFailed and out.end > 0) return .{ .status = .ok, .body = out.buffered(), .cut = true };
            return self.notReached(e);
        };
        return .{ .status = r.status, .body = out.buffered() };
    }

    /// Adds a page of a folder to `out`: what comes after `after`. Returns
    /// where the next page starts, or null at the end.
    fn listPage(self: *SeaweedConn, a: std.mem.Allocator, path: []const u8, after: []const u8, pattern: []const u8, limit: usize, out: *std.ArrayList(Entry)) Error!?[]const u8 {
        var query: std.ArrayList(u8) = .empty;
        try query.print(a, "?limit={d}", .{limit});
        if (after.len > 0) try query.print(a, "&lastFileName={s}", .{try command.escapeQuery(a, after)});
        if (pattern.len > 0) try query.print(a, "&namePattern={s}", .{try command.escapeQuery(a, pattern)});
        // The slash at the end asks for the folder.
        const dir = if (std.mem.eql(u8, path, "/")) path else try std.fmt.allocPrint(a, "{s}/", .{path});
        const r = try self.request(a, .GET, dir, query.items, null);
        if (!r.ok()) return self.refused(path, r);
        const v = std.json.parseFromSliceLeaky(std.json.Value, a, r.body, .{}) catch return self.failWith("That isn't a SeaweedFS filer (its port is usually 8888)");
        if (v != .object or v.object.get("Path") == null) return self.failFmt("{s} isn't a folder of a SeaweedFS filer", .{path});
        const entries = v.object.get("Entries") orelse return null;
        if (entries == .array) for (entries.array.items) |e| if (try entryOf(a, e)) |x| try out.append(a, x);
        const more = v.object.get("ShouldDisplayLoadMore") orelse return null;
        const last = v.object.get("LastFileName") orelse return null;
        if (more != .bool or !more.bool or last != .string or last.string.len == 0) return null;
        // The same place again would never end.
        return if (std.mem.eql(u8, last.string, after)) null else last.string;
    }

    /// What a folder holds, up to `limit`.
    fn list(self: *SeaweedConn, a: std.mem.Allocator, path: []const u8, pattern: []const u8, limit: usize) Error!Listing {
        var out: std.ArrayList(Entry) = .empty;
        var after: []const u8 = "";
        while (out.items.len < limit) {
            after = (try self.listPage(a, path, after, pattern, @min(page, limit - out.items.len), &out)) orelse return .{ .entries = out.items, .more = false };
        }
        return .{ .entries = out.items, .more = true };
    }

    fn metadata(self: *SeaweedConn, a: std.mem.Allocator, path: []const u8) Error!std.json.Value {
        const r = try self.request(a, .GET, path, "?metadata=true", null);
        if (!r.ok()) return self.refused(path, r);
        const v = std.json.parseFromSliceLeaky(std.json.Value, a, r.body, .{}) catch return self.failWith("The filer's answer isn't JSON");
        return if (v == .object) v else self.failWith("The filer's answer isn't an entry");
    }

    fn tables(ptr: *anyopaque, arena: std.mem.Allocator) Error![]driver.TableInfo {
        const self = from(ptr);
        var scratch: std.heap.ArenaAllocator = .init(self.gpa);
        defer scratch.deinit();
        const l = try self.list(scratch.allocator(), self.folder.items, "", max_entries);
        const out = try arena.alloc(driver.TableInfo, l.entries.len);
        for (out, l.entries) |*o, e| o.* = .{
            .name = if (e.dir) try std.fmt.allocPrint(arena, "{s}/", .{e.name()}) else try arena.dupe(u8, e.name()),
            .kind = if (e.dir) .table else .view,
        };
        // Folders first.
        std.mem.sort(driver.TableInfo, out, {}, struct {
            fn less(_: void, x: driver.TableInfo, y: driver.TableInfo) bool {
                if (x.kind != y.kind) return x.kind == .table;
                return std.mem.order(u8, x.name, y.name) == .lt;
            }
        }.less);
        return out;
    }

    /// The folders to go to: those around the one in use, and those in it.
    fn schemas(ptr: *anyopaque, arena: std.mem.Allocator) Error!Conn.Schemas {
        const self = from(ptr);
        const current = try arena.dupe(u8, self.folder.items);
        var names: std.ArrayList([]const u8) = .empty;
        try names.append(arena, "/");
        for (current, 0..) |ch, i| if (ch == '/' and i > 0) try names.append(arena, current[0..i]);
        if (current.len > 1) try names.append(arena, current);
        var scratch: std.heap.ArenaAllocator = .init(self.gpa);
        defer scratch.deinit();
        // A folder that went still leaves those above it to go to.
        const l = self.list(scratch.allocator(), current, "", max_entries) catch return .{ .names = names.items, .current = current };
        for (l.entries) |e| if (e.dir) try names.append(arena, try arena.dupe(u8, e.path));
        return .{ .names = names.items, .current = current };
    }

    fn useSchema(ptr: *anyopaque, name: []const u8) Error!void {
        try from(ptr).setFolder(name);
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

    fn run(ptr: *anyopaque, gpa: std.mem.Allocator, line: []const u8, _: []const driver.Param) Error!driver.ResultSet {
        const self = from(ptr);
        var result: driver.ResultSet = .init(gpa);
        errdefer result.deinit();
        const a = result.arena.allocator();
        const cmd = command.parse(a, self.folder.items, line) catch |e| return switch (e) {
            error.OutOfMemory => error.OutOfMemory,
            error.Unknown => self.failWith(command.help),
            error.Root => self.failWith("The root can't be removed, moved or written over"),
        };
        switch (cmd) {
            .ls => |c| try self.ls(a, &result, c.path, c.pattern),
            .stat => |path| try self.stat(a, &result, path),
            .cat => |path| try self.cat(a, &result, path),
            .download => |c| try self.download(a, &result, c.remote, c.local),
            .upload => |c| {
                const bytes = std.Io.Dir.cwd().readFileAlloc(self.io, c.local, gpa, .limited(max_upload)) catch |e| return self.failFmt("Couldn't read {s} ({s})", .{ c.local, @errorName(e) });
                defer gpa.free(bytes);
                try self.change(a, &result, .PUT, c.remote, "", bytes);
            },
            // A path that ends in a slash is made a folder.
            .mkdir => |path| try self.change(a, &result, .POST, try std.fmt.allocPrint(a, "{s}/", .{path}), "", ""),
            .mv => |c| {
                // Nothing that is there already is moved over.
                const there = try self.request(a, .GET, c.to, "?metadata=true", null);
                if (there.ok()) return self.failFmt("{s} is there already", .{c.to});
                if (there.status != .not_found) return self.refused(c.to, there);
                try self.change(a, &result, .POST, c.to, try std.fmt.allocPrint(a, "?mv.from={s}", .{try command.escapeQuery(a, c.from)}), "");
            },
            .rm => |c| {
                // Removing what isn't there succeeds: say so instead.
                _ = try self.metadata(a, c.path);
                try self.change(a, &result, .DELETE, c.path, if (c.recursive) "?recursive=true" else "", null);
            },
        }
        return result;
    }

    fn change(self: *SeaweedConn, a: std.mem.Allocator, rs: *driver.ResultSet, method: std.http.Method, path: []const u8, query: []const u8, payload: ?[]const u8) Error!void {
        const r = try self.request(a, method, path, query, payload);
        if (!r.ok()) return self.refused(path, r);
        rs.affected = 1;
    }

    fn ls(self: *SeaweedConn, a: std.mem.Allocator, rs: *driver.ResultSet, path: []const u8, pattern: []const u8) Error!void {
        const l = try self.list(a, path, pattern, driver.rowLimit());
        rs.columns = try a.dupe([]const u8, &.{ "name", "type", "size", "mime", "modified", "owner", "ttl", "path" });
        rs.row_count = l.entries.len;
        rs.truncated = l.more;
        var cells: std.ArrayList(driver.Cell) = .empty;
        for (l.entries) |e| try cells.appendSlice(a, &.{
            .{ .text = e.name() },
            .{ .text = if (e.dir) "folder" else "file" },
            if (e.dir) .{ .text = "NULL", .is_null = true } else .{ .text = try std.fmt.allocPrint(a, "{d}", .{e.size}), .number = true },
            .{ .text = e.mime },
            .{ .text = e.modified },
            .{ .text = e.owner },
            .{ .text = try std.fmt.allocPrint(a, "{d}", .{e.ttl}), .number = true },
            .{ .text = e.path },
        });
        rs.cells = cells.items;
    }

    /// Everything the filer knows of an entry, a row each.
    fn stat(self: *SeaweedConn, a: std.mem.Allocator, rs: *driver.ResultSet, path: []const u8) Error!void {
        const o = (try self.metadata(a, path)).object;
        rs.columns = try a.dupe([]const u8, &.{ "field", "value" });
        var cells: std.ArrayList(driver.Cell) = .empty;
        var it = o.iterator();
        while (it.next()) |kv| {
            // A small file's own bytes: `cat` shows them.
            if (std.mem.eql(u8, kv.key_ptr.*, "Content")) continue;
            const v = kv.value_ptr.*;
            try cells.append(a, .{ .text = kv.key_ptr.* });
            try cells.append(a, switch (v) {
                .null => .{ .text = "NULL", .is_null = true },
                .string => |s| .{ .text = s },
                else => .{ .text = try std.json.Stringify.valueAlloc(a, v, .{}), .number = v == .integer },
            });
            rs.row_count += 1;
        }
        rs.cells = cells.items;
    }

    fn cat(self: *SeaweedConn, a: std.mem.Allocator, rs: *driver.ResultSet, path: []const u8) Error!void {
        const e = try entryOf(a, try self.metadata(a, path));
        if (e != null and e.?.dir) return self.failFmt("{s} is a folder: use ls", .{path});
        // A range of an empty file is refused, and is empty.
        var r = try self.head(a, path);
        if (r.status == .range_not_satisfiable) r = .{ .status = .ok, .body = "" };
        if (!r.ok()) return self.refused(path, r);
        var text = r.body;
        const cut = r.cut or (text.len == max_cat and (e == null or e.?.size > max_cat));
        // A cut can fall inside a letter.
        if (cut) for (0..3) |_| {
            if (std.unicode.utf8ValidateSlice(text)) break;
            text = text[0 .. text.len - 1];
        };
        if (!std.unicode.utf8ValidateSlice(text) or std.mem.indexOfScalar(u8, text, 0) != null)
            return self.failFmt("{s} isn't text: use download", .{path});
        rs.columns = try a.dupe([]const u8, &.{"content"});
        rs.cells = try a.dupe(driver.Cell, &.{.{ .text = text }});
        rs.row_count = 1;
        rs.truncated = cut;
    }

    /// Writes a file to this computer, never over one that is there.
    fn download(self: *SeaweedConn, a: std.mem.Allocator, rs: *driver.ResultSet, remote: []const u8, local: []const u8) Error!void {
        const e = try entryOf(a, try self.metadata(a, remote));
        if (e != null and e.?.dir) return self.failWith("Only files can be downloaded");
        const dir = std.Io.Dir.cwd();
        const file = dir.createFile(self.io, local, .{ .exclusive = true }) catch |err| return self.failFmt("Couldn't make {s} ({s})", .{ local, @errorName(err) });
        errdefer dir.deleteFile(self.io, local) catch {};
        defer file.close(self.io);
        var buf: [64 * 1024]u8 = undefined;
        var w = file.writer(self.io, &buf);
        const url = try std.fmt.allocPrint(a, "{s}{s}", .{ self.base, try command.escape(a, remote) });
        const r = self.client.fetch(.{
            .location = .{ .url = url },
            .method = .GET,
            .keep_alive = false,
            .response_writer = &w.interface,
            .headers = self.headers(),
        }) catch |err| return self.notReached(err);
        if (r.status.class() != .success) return self.refused(remote, .{ .status = r.status, .body = "" });
        w.interface.flush() catch return self.failFmt("Couldn't write {s}", .{local});
        rs.affected = 1;
    }
};

fn intOf(o: std.json.ObjectMap, name: []const u8) i64 {
    const v = o.get(name) orelse return 0;
    return if (v == .integer) v.integer else 0;
}

fn sizeOf(o: std.json.ObjectMap, name: []const u8) u64 {
    return @intCast(@max(0, intOf(o, name)));
}

fn textOf(o: std.json.ObjectMap, name: []const u8) []const u8 {
    const v = o.get(name) orelse return "";
    return if (v == .string) v.string else "";
}

/// An entry of the filer's JSON; null for what isn't one.
fn entryOf(a: std.mem.Allocator, v: std.json.Value) !?Entry {
    if (v != .object) return null;
    const o = v.object;
    const path = textOf(o, "FullPath");
    if (path.len == 0) return null;
    // Older filers give sizes only to the file's chunks.
    var size = sizeOf(o, "FileSize");
    if (size == 0) if (o.get("chunks")) |chunks| if (chunks == .array) for (chunks.array.items) |ch| if (ch == .object) {
        size = @max(size, sizeOf(ch.object, "offset") +| sizeOf(ch.object, "size"));
    };
    // "2026-01-02T03:04:05.678Z", to the second.
    const when = textOf(o, "Mtime");
    const modified = try a.dupe(u8, when[0..@min(when.len, 19)]);
    std.mem.replaceScalar(u8, modified, 'T', ' ');
    return .{
        .path = path,
        // Go's mode: the top bit is a folder.
        .dir = intOf(o, "Mode") & 0x80000000 != 0,
        .size = size,
        .mime = textOf(o, "Mime"),
        .modified = modified,
        .owner = textOf(o, "UserName"),
        .ttl = intOf(o, "TtlSec"),
    };
}
