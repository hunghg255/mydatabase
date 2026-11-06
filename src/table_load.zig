//! Reading a table tab's rows off the main thread, so a big table never holds
//! the window up. A `Load` reads the page first and shows it, then a second
//! one counts the rows, which is what takes long. Both run in a thread on the
//! tab's own connection, one at a time; a new read cancels the one running and
//! starts when it ends. Where a second connection can't open, or in headless
//! runs (`Env.background`), they run right here on the session's.
const std = @import("std");
const builtin = @import("builtin");
const driver = @import("driver.zig");
const connect = @import("connect.zig");
const store_mod = @import("store.zig");
const Env = @import("env.zig").Env;
const mainthread = @import("worker.zig").mainthread;
const table_tab = @import("table_tab.zig");
const TableTab = table_tab.TableTab;
const CountKind = table_tab.CountKind;

/// Loads not yet freed, for a test that a closed tab's load frees itself.
pub var alive: std.atomic.Value(usize) = .init(0);

/// What a page of `rows` from `offset` says about a total not counted: a page
/// that isn't full ends the table, and a full one may have rows after it.
pub fn totalAfterPage(kind: CountKind, total: usize, offset: usize, rows: usize, page_size: usize) struct { kind: CountKind, total: usize } {
    const seen = offset + rows;
    if (rows < page_size) return .{ .kind = .exact, .total = seen };
    return switch (kind) {
        .exact => .{ .kind = .exact, .total = @max(total, seen) },
        else => .{ .kind = kind, .total = @max(total, seen + 1) },
    };
}

test "a page corrects a total that wasn't counted" {
    const one = totalAfterPage(.unknown, 0, 0, 200, 200);
    try std.testing.expectEqual(CountKind.unknown, one.kind);
    try std.testing.expectEqual(@as(usize, 201), one.total);
    const low = totalAfterPage(.estimate, 100, 200, 200, 200);
    try std.testing.expectEqual(CountKind.estimate, low.kind);
    try std.testing.expectEqual(@as(usize, 401), low.total);
    const high = totalAfterPage(.estimate, 1_000_000, 0, 200, 200);
    try std.testing.expectEqual(@as(usize, 1_000_000), high.total);
    const end = totalAfterPage(.estimate, 1_000_000, 400, 17, 200);
    try std.testing.expectEqual(CountKind.exact, end.kind);
    try std.testing.expectEqual(@as(usize, 417), end.total);
}

/// The statement that reads a page.
pub fn pageSql(a: std.mem.Allocator, d: driver.Dialect, table: []const u8, row_id: bool, where: []const u8, by: ?[]const u8, offset: usize, page_size: usize) ![]const u8 {
    var sql: std.ArrayList(u8) = .empty;
    try sql.appendSlice(a, try driver.selectFrom(a, d, table, row_id, table_tab.row_id_column));
    if (where.len > 0) try sql.print(a, " WHERE {s}", .{where});
    if (by) |o| try sql.print(a, " ORDER BY {s}", .{o});
    switch (d.paging) {
        .limit => try sql.print(a, " LIMIT {d} OFFSET {d}", .{ page_size, offset }),
        .offset_fetch, .fetch_first => {
            if (by == null and d.paging == .offset_fetch) try sql.appendSlice(a, " ORDER BY (SELECT NULL)");
            try sql.print(a, " OFFSET {d} ROWS FETCH NEXT {d} ROWS ONLY", .{ offset, page_size });
        },
        .rownum => return driver.pageByRownum(a, sql.items, offset, page_size),
    }
    return sql.items;
}

pub const Stage = enum { page, count };

/// How often a cancel looks whether the read ended, and how many looks go by
/// before it says it again.
const interrupt_tick_ms = 5;
const interrupt_every = 40;

pub const Load = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    /// Copies of what it reads; only one thread uses it at a time.
    arena: std.heap.ArenaAllocator,
    /// Main thread only: the tab waiting, null once it closed.
    tab: ?*TableTab,
    stage: Stage,
    /// The connection it runs on, the tab's while it runs. In a thread, null
    /// until it opened one from `saved`, as it does when the tab's has died.
    conn: ?driver.Conn,
    conn_ready: std.atomic.Value(bool) = .init(false),
    saved: store_mod.Saved = .{ .id = 0, .name = "" },
    schema: []const u8 = "",
    cancelled: std.atomic.Value(bool) = .init(false),
    /// The threads using it: the one reading, and one sending a cancel. The
    /// last to leave posts it, so the connection stays until both are done.
    users: std.atomic.Value(u32) = .init(1),
    /// The main thread's queue refused the result: the view picks it up.
    unposted: std.atomic.Value(bool) = .init(false),
    started: std.Io.Timestamp,

    name: []const u8 = "",
    table: []const u8 = "",
    where: []const u8 = "",
    by: ?[]const u8 = null,
    page_size: usize = 50,
    /// Read the table's keys, columns and comments too.
    describe: bool = false,
    /// `Dialect.key_first`: a primary key takes the place of the row id.
    settle: bool = false,
    /// Ask the statistics for the total, not counted.
    estimate: bool = false,
    /// A count follows the page, unless the page settled the total.
    want_count: bool = false,

    // What it read; the page's state goes in and comes out changed.
    page: usize = 1,
    total: usize = 0,
    kind: CountKind = .unknown,
    has_row_id: bool = false,
    rs: ?driver.ResultSet = null,
    err: ?[]const u8 = null,
    open_failed: bool = false,
    /// The total is known without a count of its own.
    settled: bool = false,
    counted: ?usize = null,
    keys: std.heap.ArenaAllocator,
    foreign: []driver.ForeignKey = &.{},
    info: []driver.ColumnInfo = &.{},
    comments: []driver.ColumnComment = &.{},

    fn create(t: *TableTab, stage: Stage) !*Load {
        const env = t.env;
        const gpa = env.gpa;
        const l = try gpa.create(Load);
        l.* = .{
            .gpa = gpa,
            .io = env.io,
            .arena = .init(gpa),
            .keys = .init(gpa),
            .tab = t,
            .stage = stage,
            .conn = null,
            .started = env.now(),
        };
        _ = alive.fetchAdd(1, .monotonic);
        errdefer l.destroy();
        const a = l.arena.allocator();
        l.name = try a.dupe(u8, t.name);
        l.table = try env.conn.quoteIdent(a, t.name);
        l.where = try a.dupe(u8, std.mem.trim(u8, t.applied.items, " \t\r\n"));
        l.by = t.orderBy(a);
        l.page_size = t.page_size;
        l.page = t.page;
        l.total = t.total;
        l.kind = t.count_kind;
        l.has_row_id = t.has_row_id;
        const d = env.conn.dialect;
        const asked = t.count_wanted;
        l.describe = !t.described;
        l.settle = d.key_first and !t.row_id_settled;
        l.estimate = d.counts_slowly and !asked and t.count_kind != .exact;
        l.want_count = asked or (!d.counts_slowly and !(t.keep_count and t.count_kind == .exact));
        return l;
    }

    /// Copies what opening a connection reads: the session can go first.
    fn copySaved(l: *Load, saved: store_mod.Saved, schema: []const u8) !void {
        const a = l.arena.allocator();
        l.saved = saved;
        inline for (.{ "name", "path", "host", "user", "database", "ssh_host", "ssh_user", "ssh_key", "proxy_host", "proxy_user", "tunnel_command", "group" }) |f| {
            @field(l.saved, f) = try a.dupe(u8, @field(saved, f));
        }
        const masks = try a.dupe(@import("masking.zig").Rule, saved.masks);
        for (masks) |*m| m.pattern = try a.dupe(u8, m.pattern);
        l.saved.masks = masks;
        l.schema = try a.dupe(u8, schema);
    }

    fn destroy(l: *Load) void {
        if (l.rs) |*rs| rs.deinit();
        l.keys.deinit();
        l.arena.deinit();
        l.gpa.destroy(l);
        _ = alive.fetchSub(1, .monotonic);
    }

    /// Stops the statement running and what follows it. SQLite stops at once;
    /// a network engine may have to reach the server to say so, which goes
    /// on in a thread and never holds the window up.
    pub fn cancel(l: *Load) void {
        // Sequentially consistent with `conn_ready`: either this sees the
        // connection ready, or the thread sees the cancel before it reads.
        if (l.cancelled.swap(true, .seq_cst)) return;
        if (!l.conn_ready.load(.seq_cst)) return;
        if (l.saved.kind == .sqlite) l.conn.?.interrupt();
        if (!l.enter()) return;
        if (std.Thread.spawn(.{}, interruptMain, .{l})) |th| {
            th.detach();
        } else |_| {
            l.conn.?.interrupt();
            l.leave();
        }
    }

    /// An interrupt that lands just before a statement starts does nothing,
    /// so it is said again until the read has ended.
    fn interruptMain(l: *Load) void {
        var ticks: u32 = 0;
        while (l.users.load(.acquire) > 1) : (ticks += 1) {
            if (ticks % interrupt_every == 0) l.conn.?.interrupt();
            std.Io.sleep(l.io, .fromMilliseconds(interrupt_tick_ms), .awake) catch {};
        }
        l.leave();
    }

    /// One more thread uses it; false: the read already ended.
    fn enter(l: *Load) bool {
        var n = l.users.load(.acquire);
        while (n > 0) {
            n = l.users.cmpxchgWeak(n, n + 1, .acq_rel, .acquire) orelse return true;
        }
        return false;
    }

    /// A thread is done with it; the last one hands it to the main thread.
    fn leave(l: *Load) void {
        if (l.users.fetchSub(1, .acq_rel) != 1) return;
        if (!mainthread.post(l, posted)) l.unposted.store(true, .release);
    }

    fn isCancelled(l: *const Load) bool {
        return l.cancelled.load(.seq_cst);
    }

    fn fail(l: *Load, conn: driver.Conn) void {
        l.err = l.arena.allocator().dupe(u8, conn.lastError()) catch "Out of memory";
    }

    /// The row count under the filter, or null: it failed.
    fn countRows(l: *Load, conn: driver.Conn) ?usize {
        var scratch: std.heap.ArenaAllocator = .init(l.gpa);
        defer scratch.deinit();
        const a = scratch.allocator();
        const sql = if (l.where.len > 0)
            std.fmt.allocPrint(a, "SELECT count(*) AS mydb_count__ FROM {s} WHERE {s}", .{ l.table, l.where }) catch return null
        else
            std.fmt.allocPrint(a, "SELECT count(*) AS mydb_count__ FROM {s}", .{l.table}) catch return null;
        var r = conn.run(l.gpa, sql, &.{}) catch return null;
        defer r.deinit();
        return if (r.row_count > 0) std.fmt.parseInt(usize, r.cell(0, 0).text, 10) catch 0 else 0;
    }

    fn lastPage(l: *const Load) usize {
        return @max(1, std.math.divCeil(usize, l.total, l.page_size) catch 1);
    }

    /// The page at `l.page`; a read that fails with the row id goes again
    /// without it (a view, a table WITHOUT ROWID). A bad filter fails that
    /// way too, and says nothing about the row ids.
    fn readOnce(l: *Load, conn: driver.Conn) ?driver.ResultSet {
        var scratch: std.heap.ArenaAllocator = .init(l.gpa);
        defer scratch.deinit();
        const offset = (l.page - 1) * l.page_size;
        const t0 = std.Io.Timestamp.now(l.io, .awake);
        const first = pageSql(scratch.allocator(), conn.dialect, l.table, l.has_row_id, l.where, l.by, offset, l.page_size) catch return null;
        const res = conn.run(l.gpa, first, &.{}) catch {
            if (l.isCancelled()) return null;
            if (!l.has_row_id) {
                l.fail(conn);
                return null;
            }
            const second = pageSql(scratch.allocator(), conn.dialect, l.table, false, l.where, l.by, offset, l.page_size) catch return null;
            var again = conn.run(l.gpa, second, &.{}) catch {
                if (!l.isCancelled()) l.fail(conn);
                return null;
            };
            l.has_row_id = false;
            again.elapsed_ms = t0.untilNow(l.io, .awake).toMilliseconds();
            return again;
        };
        var out = res;
        out.elapsed_ms = t0.untilNow(l.io, .awake).toMilliseconds();
        return out;
    }

    fn readPage(l: *Load, conn: driver.Conn) void {
        if (l.describe) {
            const a = l.keys.allocator();
            l.foreign = conn.foreignKeys(a, l.name) catch &.{};
            l.info = conn.columns(a, l.name) catch &.{};
            l.comments = conn.comments(a, l.name) catch &.{};
        }
        if (l.settle) for (l.info) |info| if (info.primary_key) {
            l.has_row_id = false;
        };
        if (l.kind != .exact) {
            const guess = if (l.estimate and l.where.len == 0) conn.estimateRows(l.name) else null;
            l.total = guess orelse 0;
            l.kind = if (guess != null) .estimate else .unknown;
        }
        if (l.kind == .exact) l.page = std.math.clamp(l.page, 1, l.lastPage());
        if (l.isCancelled()) return;
        var res = l.readOnce(conn) orelse return;
        // Past the end, as a high estimate or rows gone let a page be: count,
        // and read the last page.
        if (res.row_count == 0 and l.page > 1) {
            res.deinit();
            const n = l.countRows(conn) orelse {
                if (!l.isCancelled()) l.fail(conn);
                return;
            };
            l.total = n;
            l.kind = .exact;
            l.settled = true;
            l.page = std.math.clamp(l.page, 1, l.lastPage());
            res = l.readOnce(conn) orelse return;
        }
        const offset = (l.page - 1) * l.page_size;
        const known = totalAfterPage(l.kind, l.total, offset, res.row_count, l.page_size);
        l.total = known.total;
        l.kind = known.kind;
        if (res.row_count < l.page_size) l.settled = true;
        l.rs = res;
    }

    fn read(l: *Load, conn: driver.Conn) void {
        switch (l.stage) {
            .page => l.readPage(conn),
            .count => l.counted = l.countRows(conn),
        }
    }

    /// In the thread: a connection, unless the one it has still answers.
    fn openConn(l: *Load) void {
        if (l.conn) |c| if (!c.alive()) {
            c.close();
            l.conn = null;
        };
        if (l.conn == null) {
            var why: connect.Failure = .{};
            const c = connect.open(l.gpa, l.io, l.saved, null, &why) orelse {
                l.open_failed = true;
                return;
            };
            if (l.schema.len > 0) c.useSchema(l.schema) catch {};
            l.conn = c;
        }
        l.conn_ready.store(true, .seq_cst);
    }

    fn threadMain(l: *Load) void {
        l.openConn();
        if (l.conn) |c| if (!l.isCancelled()) l.read(c);
        l.leave();
    }

    fn posted(ctx: ?*anyopaque) callconv(.c) void {
        finished(@ptrCast(@alignCast(ctx.?)));
    }
};

/// A second connection is worth opening: the read goes off the main thread.
fn inThread(t: *const TableTab) bool {
    if (builtin.os.tag == .wasi or !t.env.background or t.no_own_conn) return false;
    return connect.canOpenTwice(t.env.saved);
}

/// Runs `l` in a thread on the tab's connection; false: it can't be.
fn spawn(t: *TableTab, l: *Load) bool {
    mainthread.init() catch return false;
    // Even with a connection, which may turn out dead and need opening again.
    l.copySaved(t.env.saved, t.env.schema()) catch return false;
    l.conn = t.conn;
    t.job = l;
    t.conn = null;
    if (std.Thread.spawn(.{}, Load.threadMain, .{l})) |th| {
        th.detach();
        return true;
    } else |_| {}
    t.conn = l.conn;
    t.job = null;
    return false;
}

/// Reads the page again, as the filter, the sort and the page say; pending
/// changes are dropped when it arrives. The rows shown stay until then.
pub fn start(t: *TableTab) void {
    t.loaded = true;
    if (t.job) |running| {
        t.load_again = true;
        running.cancel();
        return;
    }
    const l = Load.create(t, .page) catch return;
    if (inThread(t) and spawn(t, l)) return;
    l.conn = null;
    l.read(t.env.conn);
    applied(t, l);
}

fn startCount(t: *TableTab) void {
    const l = Load.create(t, .count) catch return;
    if (inThread(t) and spawn(t, l)) return;
    l.conn = null;
    l.read(t.env.conn);
    applied(t, l);
}

/// A load is done, on the main thread.
fn finished(l: *Load) void {
    const t = l.tab orelse {
        if (l.conn) |c| c.close();
        l.destroy();
        return;
    };
    t.job = null;
    t.conn = l.conn;
    if (t.conn_stale) {
        if (t.conn) |c| c.close();
        t.conn = null;
        t.conn_stale = false;
    }
    if (l.open_failed) t.no_own_conn = true;
    const again = t.load_again or l.open_failed;
    const recount = t.count_again;
    t.load_again = false;
    t.count_again = false;
    if (again) {
        l.destroy();
        start(t);
    } else if (l.isCancelled()) {
        l.destroy();
        if (recount) startCount(t);
    } else applied(t, l);
    t.env.redraw();
}

/// Stops what the session's tabs count, before a write on the main thread. A
/// SQLite file can't commit under a reader, and the window would wait for it
/// until the busy timeout. Each count starts again once it stopped, which is
/// after the write, as the write holds the main thread.
pub fn stopCounts(env: *Env) void {
    if (env.saved.kind != .sqlite) return;
    var node = env.table_tabs.first;
    while (node) |n| : (node = n.next) {
        const t: *TableTab = @alignCast(@fieldParentPtr("node", n));
        const j = t.job orelse continue;
        if (j.stage != .count) continue;
        t.count_again = true;
        j.cancel();
    }
}

/// Picks up a result the main thread's queue refused.
pub fn poll(t: *TableTab) void {
    if (t.job) |l| if (l.unposted.load(.acquire)) finished(l);
}

/// The tab closes: the load frees itself, and the connection, when it ends.
pub fn abandon(l: *Load) void {
    l.tab = null;
    l.cancel();
}

/// What `l` read goes to the tab, and `l` goes.
fn applied(t: *TableTab, l: *Load) void {
    switch (l.stage) {
        .page => {
            const count_next = takePage(t, l);
            l.destroy();
            if (count_next) startCount(t);
        },
        .count => {
            const n = l.counted;
            l.destroy();
            const total = n orelse return;
            t.total = total;
            t.count_kind = .exact;
            // Rows went since the page was read: show the last there is.
            if (t.page > t.pageCount()) {
                t.page = t.pageCount();
                t.keep_count = true;
                start(t);
            }
        },
    }
}

/// True when a count should follow.
fn takePage(t: *TableTab, l: *Load) bool {
    t.count_wanted = false;
    t.keep_count = false;
    t.error_text.clearRetainingCapacity();
    if (l.describe) {
        t.keys.deinit();
        t.keys = l.keys;
        l.keys = .init(l.gpa);
        t.foreign = l.foreign;
        t.info = l.info;
        t.comments = l.comments;
        t.described = true;
    }
    if (l.settle) t.row_id_settled = true;
    t.has_row_id = l.has_row_id;
    if (l.err) |e| {
        t.setError(e);
        return false;
    }
    const res = l.rs orelse return false;
    l.rs = null;
    t.page = l.page;
    t.total = l.total;
    t.count_kind = l.kind;
    if (t.rs) |*old| old.deinit();
    t.rs = res;
    t.changes.reset(res.row_count, res.columns.len);
    t.grid.editing = null;
    return l.want_count and !l.settled;
}
