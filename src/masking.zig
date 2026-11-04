//! Hides column values, by rules on column names, everywhere a result goes:
//! `wrap` puts the masks on every result of a connection, so the grid, copies,
//! exports and the MCP server only ever see the masked text. Rules match the
//! name a result reports, so a renamed column escapes them, and they don't
//! replace the database's own permissions.
const std = @import("std");
const driver = @import("driver.zig");

const Conn = driver.Conn;
const Error = Conn.Error;

pub const Mask = enum {
    /// `••••`
    full,
    /// `••••.com`
    last4,
    /// `j•••@example.com`
    email,
    /// 12 hex characters, the same for equal values until the app quits.
    hash,
    /// NULL
    null,
};

/// The masks' names, in `Mask`'s order.
pub const mask_labels = [_][]const u8{ "Full", "Last 4 Characters", "Email", "Stable Hash", "NULL" };

pub const Rule = struct {
    /// `column` or `table.column`; `*` is any run of characters, `?` one, and
    /// case doesn't matter.
    pattern: []const u8,
    mask: Mask = .full,
};

/// Column names people use for personal data. A start: they can't know a
/// schema's own names.
pub const common_rules = [_]Rule{
    .{ .pattern = "*password*" },
    .{ .pattern = "*passwd*" },
    .{ .pattern = "*secret*" },
    .{ .pattern = "*token*" },
    .{ .pattern = "*email*", .mask = .email },
    .{ .pattern = "*phone*", .mask = .last4 },
    .{ .pattern = "*mobile*", .mask = .last4 },
    .{ .pattern = "*dien_thoai*", .mask = .last4 },
    .{ .pattern = "*cccd*", .mask = .last4 },
    .{ .pattern = "*cmnd*", .mask = .last4 },
    .{ .pattern = "*hein_card*", .mask = .last4 },
    .{ .pattern = "*bhyt*", .mask = .last4 },
    .{ .pattern = "*patient_name*" },
    .{ .pattern = "*ho_ten*" },
    .{ .pattern = "*address*" },
    .{ .pattern = "*dia_chi*" },
    .{ .pattern = "*dob*" },
    .{ .pattern = "*ngay_sinh*" },
};

const hidden = "••••";

/// Keys `Mask.hash`, so that a hash can't be looked up in a table made
/// elsewhere. Set once at start, before any thread reads it.
var hash_key: [32]u8 = @splat(0);

pub fn seedHash(io: std.Io) void {
    io.random(&hash_key);
}

/// `name` fits `pattern`, ignoring case.
fn glob(pattern: []const u8, name: []const u8) bool {
    var p: usize = 0;
    var n: usize = 0;
    var star: ?usize = null;
    var resume_at: usize = 0;
    while (n < name.len) {
        if (p < pattern.len and pattern[p] == '*') {
            star = p;
            resume_at = n;
            p += 1;
        } else if (p < pattern.len and (pattern[p] == '?' or std.ascii.toLower(pattern[p]) == std.ascii.toLower(name[n]))) {
            p += 1;
            n += 1;
        } else if (star) |s| {
            p = s + 1;
            resume_at += 1;
            n = resume_at;
        } else return false;
    }
    while (p < pattern.len and pattern[p] == '*') p += 1;
    return p == pattern.len;
}

/// The app's own columns (the row id, the paging column, its counts): they
/// name rows and pages, and no rule may change them.
fn ownColumn(name: []const u8) bool {
    return std.mem.eql(u8, name, "__rowid") or (name.len >= 5 and std.ascii.eqlIgnoreCase(name[0..5], "mydb_"));
}

/// The first rule for a result's column. A result doesn't say which table a
/// column came from, so `table.column` matches by the column alone.
pub fn maskFor(rules: []const Rule, column: []const u8) ?Mask {
    if (ownColumn(column)) return null;
    for (rules) |r| {
        const dot = std.mem.lastIndexOfScalar(u8, r.pattern, '.');
        const part = if (dot) |d| r.pattern[d + 1 ..] else r.pattern;
        if (part.len > 0 and glob(part, column)) return r.mask;
    }
    return null;
}

/// The last `count` characters of `s`, or null when it holds no more than that.
fn lastChars(s: []const u8, count: usize) ?[]const u8 {
    var i = s.len;
    var seen: usize = 0;
    while (i > 0) {
        i -= 1;
        if (s[i] & 0xC0 != 0x80) {
            seen += 1;
            if (seen == count) return if (i > 0) s[i..] else null;
        }
    }
    return null;
}

/// `cell` with `mask` on it. NULL stays NULL.
pub fn maskCell(a: std.mem.Allocator, mask: Mask, cell: driver.Cell) error{OutOfMemory}!driver.Cell {
    if (cell.is_null) return cell;
    const s = cell.text;
    return switch (mask) {
        .full => .{ .text = hidden },
        .null => .{ .text = "NULL", .is_null = true },
        .last4 => .{ .text = if (lastChars(s, 4)) |tail| try std.fmt.allocPrint(a, hidden ++ "{s}", .{tail}) else hidden },
        .email => email: {
            const at = std.mem.lastIndexOfScalar(u8, s, '@') orelse break :email .{ .text = hidden };
            if (at == 0) break :email .{ .text = hidden };
            const first = std.unicode.utf8ByteSequenceLength(s[0]) catch 1;
            if (first > at) break :email .{ .text = hidden };
            break :email .{ .text = try std.fmt.allocPrint(a, "{s}•••{s}", .{ s[0..first], s[at..] }) };
        },
        .hash => hash: {
            var digest: [16]u8 = undefined;
            std.crypto.hash.blake2.Blake2b128.hash(s, &digest, .{ .key = &hash_key });
            break :hash .{ .text = try std.fmt.allocPrint(a, "{x}", .{digest[0..6]}) };
        },
    };
}

/// Puts the masks on `rs`; its cells stay in its arena.
pub fn apply(rs: *driver.ResultSet, rules: []const Rule) error{OutOfMemory}!void {
    if (rs.columns.len == 0) return;
    const a = rs.arena.allocator();
    const masks = try a.alloc(?Mask, rs.columns.len);
    const masked = try a.alloc(bool, rs.columns.len);
    var any = false;
    for (masks, masked, rs.columns) |*m, *flag, name| {
        m.* = maskFor(rules, name);
        flag.* = m.* != null;
        any = any or flag.*;
    }
    if (!any) return;
    const cells = try a.dupe(driver.Cell, rs.cells);
    for (cells, 0..) |*cell, i| {
        if (masks[i % masks.len]) |m| cell.* = try maskCell(a, m, cell.*);
    }
    rs.cells = cells;
    rs.masked = masked;
}

/// A connection whose results are masked.
const Masked = struct {
    gpa: std.mem.Allocator,
    inner: Conn,
    arena: std.heap.ArenaAllocator,
    rules: []const Rule,

    const vtable: Conn.VTable = .{
        .close = close,
        .tables = tables,
        .columns = columns,
        .indexes = indexes,
        .foreign_keys = foreignKeys,
        .routines = routines,
        .ddl = ddl,
        .run = run,
        .last_error = lastError,
        .interrupt = interrupt,
        .alive = alive,
        .schemas = schemas,
        .use_schema = useSchema,
        .estimate_rows = estimateRows,
        .comments = comments,
        .referencing = referencing,
        .table_comments = tableComments,
        .take_output = takeOutput,
    };

    fn from(ptr: *anyopaque) *Masked {
        return @ptrCast(@alignCast(ptr));
    }

    fn close(ptr: *anyopaque) void {
        const self = from(ptr);
        self.inner.close();
        self.arena.deinit();
        self.gpa.destroy(self);
    }

    fn run(ptr: *anyopaque, gpa: std.mem.Allocator, sql: []const u8, params: []const driver.Param) Error!driver.ResultSet {
        const self = from(ptr);
        var rs = try self.inner.run(gpa, sql, params);
        errdefer rs.deinit();
        try apply(&rs, self.rules);
        return rs;
    }

    fn tables(ptr: *anyopaque, arena: std.mem.Allocator) Error![]driver.TableInfo {
        return from(ptr).inner.tables(arena);
    }
    fn columns(ptr: *anyopaque, arena: std.mem.Allocator, table: []const u8) Error![]driver.ColumnInfo {
        return from(ptr).inner.columns(arena, table);
    }
    fn indexes(ptr: *anyopaque, arena: std.mem.Allocator, table: []const u8) Error![]driver.IndexInfo {
        return from(ptr).inner.indexes(arena, table);
    }
    fn foreignKeys(ptr: *anyopaque, arena: std.mem.Allocator, table: []const u8) Error![]driver.ForeignKey {
        return from(ptr).inner.foreignKeys(arena, table);
    }
    fn routines(ptr: *anyopaque, arena: std.mem.Allocator) Error![]driver.Routine {
        return from(ptr).inner.routines(arena);
    }
    fn ddl(ptr: *anyopaque, arena: std.mem.Allocator, table: []const u8) Error!?[]const u8 {
        return from(ptr).inner.ddl(arena, table);
    }
    fn lastError(ptr: *anyopaque) []const u8 {
        return from(ptr).inner.lastError();
    }
    fn interrupt(ptr: *anyopaque) void {
        from(ptr).inner.interrupt();
    }
    fn alive(ptr: *anyopaque) bool {
        return from(ptr).inner.alive();
    }
    fn schemas(ptr: *anyopaque, arena: std.mem.Allocator) Error!Conn.Schemas {
        return from(ptr).inner.schemas(arena);
    }
    fn useSchema(ptr: *anyopaque, name: []const u8) Error!void {
        return from(ptr).inner.useSchema(name);
    }
    fn estimateRows(ptr: *anyopaque, table: []const u8) ?usize {
        return from(ptr).inner.estimateRows(table);
    }
    fn comments(ptr: *anyopaque, arena: std.mem.Allocator, table: []const u8) Error![]driver.ColumnComment {
        return from(ptr).inner.comments(arena, table);
    }
    fn referencing(ptr: *anyopaque, arena: std.mem.Allocator, table: []const u8) Error![]driver.Reference {
        return from(ptr).inner.referencing(arena, table);
    }
    fn tableComments(ptr: *anyopaque, arena: std.mem.Allocator) Error![]driver.ColumnComment {
        return from(ptr).inner.tableComments(arena);
    }
    fn takeOutput(ptr: *anyopaque, gpa: std.mem.Allocator) ?[]u8 {
        return from(ptr).inner.takeOutput(gpa);
    }
};

/// `inner` with its results masked by `rules` (copied); closing it closes
/// `inner`. On failure `inner` stays open.
pub fn wrap(gpa: std.mem.Allocator, inner: Conn, rules: []const Rule) error{OutOfMemory}!Conn {
    const self = try gpa.create(Masked);
    errdefer gpa.destroy(self);
    self.* = .{ .gpa = gpa, .inner = inner, .arena = .init(gpa), .rules = &.{} };
    errdefer self.arena.deinit();
    const a = self.arena.allocator();
    const copy = try a.dupe(Rule, rules);
    for (copy) |*r| r.pattern = try a.dupe(u8, r.pattern);
    self.rules = copy;
    return .{ .ptr = self, .vtable = &Masked.vtable, .dialect = inner.dialect };
}

const testing = std.testing;

test "patterns" {
    try testing.expect(glob("*email*", "CONTACT_EMAIL"));
    try testing.expect(glob("s?n", "SSN"));
    try testing.expect(!glob("s?n", "SN"));
    try testing.expect(!glob("email", "email2"));
    try testing.expect(glob("*a*b", "xaybab"));
    const rules = [_]Rule{ .{ .pattern = "users.ssn", .mask = .last4 }, .{ .pattern = "*.email", .mask = .email }, .{ .pattern = "*" } };
    try testing.expectEqual(Mask.last4, maskFor(&rules, "SSN").?);
    try testing.expectEqual(Mask.email, maskFor(&rules, "email").?);
    try testing.expectEqual(Mask.full, maskFor(&rules, "other").?);
    try testing.expect(maskFor(&rules, "__rowid") == null);
    try testing.expect(maskFor(&rules, "mydb_count__") == null);
    try testing.expect(maskFor(&rules, driver.rownum_column) == null);
}

test "masks" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const of = struct {
        fn of(ar: std.mem.Allocator, m: Mask, s: []const u8) ![]const u8 {
            return (try maskCell(ar, m, .{ .text = s })).text;
        }
    }.of;
    try testing.expectEqualStrings("••••", try of(a, .full, "jane"));
    try testing.expectEqualStrings("••••.com", try of(a, .last4, "jane.doe@example.com"));
    try testing.expectEqualStrings("••••", try of(a, .last4, "1234"));
    try testing.expectEqualStrings("••••Việt", try of(a, .last4, "Tiếng Việt"));
    try testing.expectEqualStrings("j•••@example.com", try of(a, .email, "jane.doe@example.com"));
    try testing.expectEqualStrings("đ•••@x.vn", try of(a, .email, "đức@x.vn"));
    try testing.expectEqualStrings("••••", try of(a, .email, "no at sign"));
    try testing.expectEqualStrings("••••", try of(a, .email, "@x.vn"));
    const h = try of(a, .hash, "same");
    try testing.expectEqual(@as(usize, 12), h.len);
    try testing.expectEqualStrings(h, try of(a, .hash, "same"));
    try testing.expect(!std.mem.eql(u8, h, try of(a, .hash, "other")));
    const nulled = try maskCell(a, .null, .{ .text = "x", .number = true });
    try testing.expect(nulled.is_null and !nulled.number);
    // NULL stays NULL under every mask.
    try testing.expect((try maskCell(a, .full, .{ .text = "NULL", .is_null = true })).is_null);
}

test "a wrapped connection masks its results" {
    const gpa = testing.allocator;
    var msg: []const u8 = "";
    const sqlite = @import("sqlite_driver.zig").SqliteConn.open(gpa, ":memory:", false, &msg) catch return error.SkipZigTest;
    const conn = wrap(gpa, sqlite, &.{.{ .pattern = "*email*", .mask = .email }}) catch |e| {
        sqlite.close();
        return e;
    };
    defer conn.close();
    var made = try conn.run(gpa, "CREATE TABLE people (id INTEGER PRIMARY KEY, EMAIL TEXT)", &.{});
    made.deinit();
    var put = try conn.run(gpa, "INSERT INTO people (EMAIL) VALUES ('ada@x.org'), (NULL)", &.{});
    put.deinit();

    var rs = try conn.run(gpa, "SELECT id, EMAIL FROM people ORDER BY id", &.{});
    defer rs.deinit();
    try testing.expect(rs.anyMasked());
    try testing.expect(!rs.isMasked(0));
    try testing.expect(rs.isMasked(1));
    try testing.expectEqualStrings("1", rs.cell(0, 0).text);
    try testing.expectEqualStrings("a•••@x.org", rs.cell(0, 1).text);
    try testing.expect(rs.cell(1, 1).is_null);

    // A filter still runs on the stored value.
    var found = try conn.run(gpa, "SELECT email FROM people WHERE email = 'ada@x.org'", &.{});
    defer found.deinit();
    try testing.expectEqual(@as(usize, 1), found.row_count);
    try testing.expectEqualStrings("a•••@x.org", found.cell(0, 0).text);

    // Other columns come through as they are, unmarked.
    var plain = try conn.run(gpa, "SELECT id FROM people", &.{});
    defer plain.deinit();
    try testing.expect(!plain.anyMasked());
    // The schema readers are the engine's.
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    try testing.expectEqual(@as(usize, 2), (try conn.columns(arena.allocator(), "people")).len);
}
