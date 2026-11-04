//! Finding a value across a database's tables: the SQL for one table (pure),
//! and a job that goes through the tables in a thread, on a connection of its
//! own. Columns a mask hides are left out, since a hit would tell their values.
const std = @import("std");
const builtin = @import("builtin");
const driver = @import("driver.zig");
const masking = @import("masking.zig");

const mainthread = if (builtin.os.tag == .wasi) struct {
    pub fn init() !void {}
    pub fn post(_: ?*anyopaque, _: *const fn (?*anyopaque) callconv(.c) void) bool {
        return false;
    }
} else @import("mainthread");

pub const Mode = enum { contains, exact };

/// The rows read from a table; one more says there are others.
pub const rows_per_table = 20;

fn hasAny(type_name: []const u8, parts: []const []const u8) bool {
    for (parts) |p| if (std.ascii.findIgnoreCase(type_name, p) != null) return true;
    return false;
}

/// Holds text a condition can read. SQLite's columns can have no type at all.
pub fn isText(kind: driver.Kind, type_name: []const u8) bool {
    if (type_name.len == 0) return kind == .sqlite;
    if (kind == .mssql and hasAny(type_name, &.{"text"}) and !hasAny(type_name, &.{"char"})) return false;
    return hasAny(type_name, &.{ "char", "text", "clob", "string", "json", "uuid", "enum", "xml" });
}

pub fn isNumber(type_name: []const u8) bool {
    if (hasAny(type_name, &.{"interval"})) return false;
    return hasAny(type_name, &.{ "int", "number", "numeric", "decimal", "float", "real", "double", "serial", "money" });
}

/// `value` is plain decimal notation, safe to write as it is.
pub fn plainNumber(value: []const u8) bool {
    var digits: usize = 0;
    var dot = false;
    for (value, 0..) |ch, i| {
        if (ch == '-' and i == 0) continue;
        if (ch == '.' and !dot) {
            dot = true;
            continue;
        }
        if (!std.ascii.isDigit(ch)) return false;
        digits += 1;
    }
    return digits > 0;
}

/// `value` as a LIKE pattern with `!` as the escape character.
fn pattern(a: std.mem.Allocator, kind: driver.Kind, value: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.append(a, '%');
    for (value) |ch| {
        if (ch == '!' or ch == '%' or ch == '_' or (ch == '[' and kind == .mssql)) try out.append(a, '!');
        try out.append(a, ch);
    }
    try out.append(a, '%');
    return out.items;
}

/// The condition on `columns`, each by name and type; null when none can hold
/// `value`.
pub fn condition(a: std.mem.Allocator, kind: driver.Kind, d: driver.Dialect, columns: []const driver.ColumnInfo, value: []const u8, mode: Mode) !?[]const u8 {
    var out: std.ArrayList(u8) = .empty;
    const number = plainNumber(value);
    const like = try driver.literal(a, d, try pattern(a, kind, value));
    const exact = try driver.literal(a, d, value);
    for (columns) |col| {
        const q = try driver.quote(a, col.name, d.quote);
        const text_col = isText(kind, col.type_name);
        var one: ?[]const u8 = null;
        if (text_col and mode == .contains) {
            if (kind == .clickhouse) {
                one = try std.fmt.allocPrint(a, "positionCaseInsensitiveUTF8({s}, {s}) > 0", .{ q, exact });
            } else {
                const expr = if (kind == .postgres) try std.fmt.allocPrint(a, "{s}::text", .{q}) else q;
                one = try std.fmt.allocPrint(a, "UPPER({s}) LIKE UPPER({s}) ESCAPE '!'", .{ expr, like });
            }
        } else if (text_col) {
            // Oracle can't compare a CLOB with `=`.
            if (kind == .oracle and hasAny(col.type_name, &.{"clob"})) continue;
            const expr = if (kind == .postgres) try std.fmt.allocPrint(a, "{s}::text", .{q}) else q;
            one = try std.fmt.allocPrint(a, "{s} = {s}", .{ expr, exact });
        } else if (number and isNumber(col.type_name)) {
            one = try std.fmt.allocPrint(a, "{s} = {s}", .{ q, value });
        }
        const cond = one orelse continue;
        if (out.items.len > 0) try out.appendSlice(a, " OR ");
        try out.appendSlice(a, cond);
    }
    return if (out.items.len == 0) null else out.items;
}

/// The statement that reads the first matches of `table` (quoted).
pub fn statement(a: std.mem.Allocator, d: driver.Dialect, table: []const u8, where: []const u8, limit: usize) ![]const u8 {
    return switch (d.paging) {
        .limit => std.fmt.allocPrint(a, "SELECT * FROM {s} WHERE {s} LIMIT {d}", .{ table, where, limit }),
        .offset_fetch => std.fmt.allocPrint(a, "SELECT TOP {d} * FROM {s} WHERE {s}", .{ limit, table, where }),
        .fetch_first => std.fmt.allocPrint(a, "SELECT * FROM {s} WHERE {s} FETCH FIRST {d} ROWS ONLY", .{ table, where, limit }),
        .rownum => std.fmt.allocPrint(a, "SELECT * FROM {s} WHERE ({s}) AND ROWNUM <= {d}", .{ table, where, limit }),
    };
}

/// A table with matches, or one that couldn't be read.
pub const Hit = struct {
    table: []const u8,
    /// The rows read, at most `rows_per_table`.
    rows: usize = 0,
    more: bool = false,
    /// The columns the matches were seen in, and one of the values.
    columns: []const u8 = "",
    sample: []const u8 = "",
    /// What opens these rows in a table tab.
    where: []const u8 = "",
    failed: ?[]const u8 = null,
};

pub const Job = struct {
    gpa: std.mem.Allocator,
    arena: std.heap.ArenaAllocator,
    conn: driver.Conn,
    owns_conn: bool,
    kind: driver.Kind,
    value: []const u8,
    mode: Mode,
    tables: []const []const u8,
    masks: []const masking.Rule,
    /// Tables gone through, and hits ready: the main thread reads only those.
    progress: std.atomic.Value(usize) = .init(0),
    hits: []Hit = &.{},
    hit_count: std.atomic.Value(usize) = .init(0),
    done: std.atomic.Value(bool) = .init(false),
    cancelled: std.atomic.Value(bool) = .init(false),
    /// What the owner needs back, for a redraw.
    ctx_window: ?*anyopaque = null,
    on_done: ?*const fn (ctx: *anyopaque, job: *Job) void,
    ctx: *anyopaque,

    pub const Spec = struct {
        conn: driver.Conn,
        owns_conn: bool,
        kind: driver.Kind,
        value: []const u8,
        mode: Mode,
        tables: []const []const u8,
        masks: []const masking.Rule = &.{},
    };

    pub fn create(gpa: std.mem.Allocator, s: Spec, ctx: *anyopaque, on_done: *const fn (*anyopaque, *Job) void) !*Job {
        const job = try gpa.create(Job);
        errdefer gpa.destroy(job);
        job.* = .{
            .gpa = gpa,
            .arena = .init(gpa),
            .conn = s.conn,
            .owns_conn = s.owns_conn,
            .kind = s.kind,
            .value = "",
            .mode = s.mode,
            .tables = &.{},
            .masks = &.{},
            .on_done = on_done,
            .ctx = ctx,
        };
        errdefer job.arena.deinit();
        const a = job.arena.allocator();
        job.value = try a.dupe(u8, s.value);
        const names = try a.alloc([]const u8, s.tables.len);
        for (names, s.tables) |*n, t| n.* = try a.dupe(u8, t);
        job.tables = names;
        const rules = try a.dupe(masking.Rule, s.masks);
        for (rules) |*r| r.pattern = try a.dupe(u8, r.pattern);
        job.masks = rules;
        job.hits = try a.alloc(Hit, s.tables.len);
        return job;
    }

    pub fn destroy(job: *Job) void {
        if (job.owns_conn) job.conn.close();
        job.arena.deinit();
        job.gpa.destroy(job);
    }

    pub fn start(job: *Job, background: bool) void {
        if (background and builtin.os.tag != .wasi) {
            mainthread.init() catch return job.runHere();
            if (std.Thread.spawn(.{}, threadMain, .{job})) |t| {
                t.detach();
                return;
            } else |_| {}
        }
        job.runHere();
    }

    fn runHere(job: *Job) void {
        job.work();
        finished(job);
    }

    fn threadMain(job: *Job) void {
        job.work();
        if (!mainthread.post(job, finished)) std.log.warn("the search couldn't reach the main thread", .{});
    }

    fn finished(ctx: ?*anyopaque) callconv(.c) void {
        const job: *Job = @ptrCast(@alignCast(ctx.?));
        if (job.on_done) |f| f(job.ctx, job) else job.destroy();
    }

    pub fn cancel(job: *Job) void {
        job.cancelled.store(true, .release);
        job.conn.interrupt();
    }

    fn publish(job: *Job, hit: Hit) void {
        const n = job.hit_count.load(.monotonic);
        job.hits[n] = hit;
        job.hit_count.store(n + 1, .release);
    }

    fn work(job: *Job) void {
        defer job.done.store(true, .release);
        for (job.tables, 0..) |table, i| {
            if (job.cancelled.load(.acquire)) return;
            job.searchTable(table) catch |e| {
                if (job.cancelled.load(.acquire)) return;
                const a = job.arena.allocator();
                const why = if (e == error.OutOfMemory) "Out of memory" else job.conn.lastError();
                job.publish(.{ .table = table, .failed = a.dupe(u8, why) catch "It failed" });
            };
            job.progress.store(i + 1, .release);
        }
    }

    fn searchTable(job: *Job, table: []const u8) !void {
        const a = job.arena.allocator();
        var scratch: std.heap.ArenaAllocator = .init(job.gpa);
        defer scratch.deinit();
        const sa = scratch.allocator();
        const all = try job.conn.columns(sa, table);
        var open: std.ArrayList(driver.ColumnInfo) = .empty;
        for (all) |col| if (masking.maskFor(job.masks, col.name) == null) try open.append(sa, col);
        const where = (try condition(sa, job.kind, job.conn.dialect, open.items, job.value, job.mode)) orelse return;
        const quoted = try job.conn.quoteIdent(sa, table);
        const sql = try statement(sa, job.conn.dialect, quoted, where, rows_per_table + 1);
        var rs = try job.conn.run(job.gpa, sql, &.{});
        defer rs.deinit();
        if (rs.row_count == 0) return;
        var hit: Hit = .{
            .table = table,
            .rows = @min(rs.row_count, rows_per_table),
            .more = rs.row_count > rows_per_table,
            .where = try a.dupe(u8, where),
        };
        var names: std.ArrayList(u8) = .empty;
        for (rs.columns, 0..) |name, col| {
            if (masking.maskFor(job.masks, name) != null) continue;
            for (0..rs.row_count) |row| {
                const cell = rs.cell(row, col);
                if (cell.is_null or std.ascii.findIgnoreCase(cell.text, job.value) == null) continue;
                if (names.items.len > 0) try names.appendSlice(a, ", ");
                try names.appendSlice(a, name);
                if (hit.sample.len == 0) hit.sample = try a.dupe(u8, around(cell.text, job.value));
                break;
            }
        }
        hit.columns = names.items;
        job.publish(hit);
    }
};

/// A short part of `text` around where it holds `value`, on a line of its own
/// and not cutting a character.
pub fn around(text: []const u8, value: []const u8) []const u8 {
    const at = std.ascii.findIgnoreCase(text, value) orelse 0;
    var lo = at -| 30;
    var hi = @min(text.len, at + value.len + 60);
    while (lo > 0 and text[lo] & 0xC0 == 0x80) lo -= 1;
    while (hi < text.len and text[hi] & 0xC0 == 0x80) hi += 1;
    const part = text[lo..hi];
    const line = std.mem.indexOfAny(u8, part, "\r\n") orelse part.len;
    return part[0..line];
}

test "the condition fits each engine" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cols = [_]driver.ColumnInfo{
        .{ .name = "name", .type_name = "VARCHAR2(50)", .not_null = false, .default = null, .primary_key = false },
        .{ .name = "notes", .type_name = "CLOB", .not_null = false, .default = null, .primary_key = false },
        .{ .name = "age", .type_name = "NUMBER(3,0)", .not_null = false, .default = null, .primary_key = false },
        .{ .name = "at", .type_name = "DATE", .not_null = false, .default = null, .primary_key = false },
    };
    const oracle: driver.Dialect = .{};
    try std.testing.expectEqualStrings(
        "UPPER(\"name\") LIKE UPPER('%a!_b%') ESCAPE '!' OR UPPER(\"notes\") LIKE UPPER('%a!_b%') ESCAPE '!'",
        (try condition(a, .oracle, oracle, &cols, "a_b", .contains)).?,
    );
    // A CLOB can't take `=`; a number can, when the value is one.
    try std.testing.expectEqualStrings("\"name\" = '12' OR \"age\" = 12", (try condition(a, .oracle, oracle, &cols, "12", .exact)).?);
    // A quote in the value stays inside the string.
    try std.testing.expectEqualStrings("\"name\" = 'o''k'", (try condition(a, .oracle, oracle, &cols, "o'k", .exact)).?);
    try std.testing.expect((try condition(a, .oracle, oracle, cols[3..], "x", .contains)) == null);
    try std.testing.expectEqualStrings("positionCaseInsensitiveUTF8(\"name\", 'x') > 0 OR positionCaseInsensitiveUTF8(\"notes\", 'x') > 0", (try condition(a, .clickhouse, oracle, &cols, "x", .contains)).?);
    try std.testing.expect(std.mem.startsWith(u8, (try condition(a, .postgres, oracle, cols[0..1], "x", .contains)).?, "UPPER(\"name\"::text)"));
    try std.testing.expectEqualStrings("SELECT * FROM t WHERE (a) AND ROWNUM <= 3", try statement(a, .{ .paging = .rownum }, "t", "a", 3));
    try std.testing.expectEqualStrings("SELECT TOP 3 * FROM t WHERE a", try statement(a, .{ .paging = .offset_fetch }, "t", "a", 3));
}

test "numbers and text around a match" {
    try std.testing.expect(plainNumber("-12.5"));
    for ([_][]const u8{ "", "-", "1;drop", "1e5", "1.2.3", "0x1" }) |bad| try std.testing.expect(!plainNumber(bad));
    try std.testing.expectEqualStrings("Việt", around("Việt\nsecond", "vi"));
    try std.testing.expect(!isNumber("INTERVAL DAY"));
    try std.testing.expect(!isText(.mssql, "ntext"));
    try std.testing.expect(isText(.mssql, "nvarchar(50)"));
    try std.testing.expect(isText(.sqlite, ""));
    try std.testing.expect(!isText(.postgres, "bytea"));
}

test "the job finds rows, skips masked columns, and says what failed" {
    const gpa = std.testing.allocator;
    var msg: []const u8 = "";
    const conn = @import("sqlite_driver.zig").SqliteConn.open(gpa, ":memory:", false, &msg) catch return error.SkipZigTest;
    defer conn.close();
    for ([_][]const u8{
        "CREATE TABLE people (id INTEGER PRIMARY KEY, name TEXT, email TEXT)",
        "INSERT INTO people VALUES (1, 'Nguyen Mai', 'mai@x.org'), (2, 'Tran An', 'an@mai.org')",
        "CREATE TABLE empty_one (id INTEGER PRIMARY KEY, note TEXT)",
    }) |sql| {
        var r = try conn.run(gpa, sql, &.{});
        r.deinit();
    }
    const Done = struct {
        fn done(_: *anyopaque, _: *Job) void {}
    };
    var ctx: u8 = 0;
    const job = try Job.create(gpa, .{
        .conn = conn,
        .owns_conn = false,
        .kind = .sqlite,
        .value = "MAI",
        .mode = .contains,
        .tables = &.{ "people", "empty_one", "missing" },
        .masks = &.{.{ .pattern = "*email*" }},
    }, &ctx, Done.done);
    defer job.destroy();
    job.start(false);
    try std.testing.expectEqual(@as(usize, 3), job.progress.load(.acquire));
    const hits = job.hits[0..job.hit_count.load(.acquire)];
    // `missing` has no columns, so nothing is searched and nothing is said.
    try std.testing.expectEqual(@as(usize, 1), hits.len);
    try std.testing.expectEqualStrings("people", hits[0].table);
    // `an@mai.org` would match, but the mask keeps its column out.
    try std.testing.expectEqual(@as(usize, 1), hits[0].rows);
    try std.testing.expectEqualStrings("name", hits[0].columns);
    try std.testing.expectEqualStrings("Nguyen Mai", hits[0].sample);
    try std.testing.expect(std.mem.indexOf(u8, hits[0].where, "email") == null);
}
