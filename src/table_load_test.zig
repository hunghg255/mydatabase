//! A table tab reading off the main thread, on a SQLite file: a real thread,
//! a second connection, and the main thread's queue.
const std = @import("std");
const ui = @import("myzig").ui;
const driver = @import("driver.zig");
const Env = @import("env.zig").Env;
const TableTab = @import("table_tab.zig").TableTab;
const CountKind = @import("table_tab.zig").CountKind;
const table_load = @import("table_load.zig");
const mainthread = @import("worker.zig").mainthread;

const t = std.testing;

const Fixture = struct {
    dir: std.testing.TmpDir,
    path: []u8,
    store: @import("store.zig").Store,
    toasts: ui.Toasts = .{},
    env: Env,

    fn init(f: *Fixture) !void {
        f.dir = t.tmpDir(.{});
        errdefer f.dir.cleanup();
        const dir = try f.dir.dir.realPathFileAlloc(t.io, ".", t.allocator);
        defer t.allocator.free(dir);
        f.path = try std.fs.path.join(t.allocator, &.{ dir, "big.db" });
        errdefer t.allocator.free(f.path);
        var msg: []const u8 = "";
        const conn = @import("sqlite_driver.zig").SqliteConn.open(t.allocator, f.path, false, &msg) catch return error.SkipZigTest;
        f.store = .init(t.allocator, t.io, null);
        f.toasts = .{};
        f.env = .{ .gpa = t.allocator, .io = t.io, .conn = conn, .store = &f.store, .toasts = &f.toasts, .name = "test", .saved = .{ .id = 1, .name = "test", .kind = .sqlite, .path = f.path } };
        try t.expect(f.env.exec("CREATE TABLE rows_ (id INTEGER PRIMARY KEY, note TEXT)", &.{}));
        try t.expect(f.env.exec("WITH RECURSIVE c(x) AS (SELECT 1 UNION ALL SELECT x + 1 FROM c WHERE x < 3000) INSERT INTO rows_ SELECT x, 'n' FROM c", &.{}));
        // Counting this takes minutes, reading a page of it no time.
        try t.expect(f.env.exec("CREATE VIEW endless AS WITH RECURSIVE c(x) AS (SELECT 1 UNION ALL SELECT x + 1 FROM c WHERE x < 5000000000) SELECT x FROM c", &.{}));
    }

    fn deinit(f: *Fixture) void {
        f.env.conn.close();
        f.store.deinit();
        t.allocator.free(f.path);
        f.dir.cleanup();
    }
};

fn setDone(ctx: ?*anyopaque) callconv(.c) void {
    const done: *std.atomic.Value(bool) = @ptrCast(@alignCast(ctx.?));
    done.store(true, .release);
}

/// Runs what the main thread's queue holds, in order.
fn pump() !void {
    var done: std.atomic.Value(bool) = .init(false);
    if (!mainthread.post(&done, setDone)) return error.NoQueue;
    mainthread.runUntil(&done);
}

fn wait(comptime ready: fn (*TableTab) bool, tab: *TableTab) !void {
    for (0..5000) |_| {
        try pump();
        if (ready(tab)) return;
        std.Io.sleep(t.io, .fromMilliseconds(2), .awake) catch {};
    }
    return error.TimedOut;
}

fn idle(tab: *TableTab) bool {
    return tab.job == null;
}

fn pageThere(tab: *TableTab) bool {
    return !tab.loading() and tab.rs != null;
}

fn ids(tab: *TableTab) []const u8 {
    return tab.rs.?.cell(0, tab.rs.?.columnIndex("id").?).text;
}

test "reload returns at once; the page and then the count arrive" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const tab = TableTab.create(&f.env, "rows_", .table);
    defer tab.destroy();
    tab.page_size = 50;
    tab.reload();
    try t.expect(tab.job != null);
    try t.expect(tab.rs == null);
    // No edit lands on rows about to come.
    try t.expect(!tab.editable());
    try wait(idle, tab);
    try t.expectEqualStrings("", tab.error_text.items);
    try t.expectEqual(@as(usize, 50), tab.rs.?.row_count);
    try t.expectEqual(CountKind.exact, tab.count_kind);
    try t.expectEqual(@as(usize, 3000), tab.total);
    try t.expect(tab.conn != null);
    try t.expect(tab.editable());

    // Moving to another page keeps the rows until the new ones come, and
    // the count stands: nothing counts again.
    tab.page = 3;
    tab.keep_count = true;
    tab.reload();
    try t.expectEqual(@as(usize, 50), tab.rs.?.row_count);
    try t.expectEqualStrings("1", ids(tab));
    try wait(idle, tab);
    try t.expectEqualStrings("101", ids(tab));
    try t.expectEqual(@as(usize, 3000), tab.total);
}

test "a read asked for while another runs takes its place" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const tab = TableTab.create(&f.env, "rows_", .table);
    defer tab.destroy();
    tab.page_size = 50;
    tab.reload();
    tab.page = 2;
    tab.reload();
    tab.page = 4;
    tab.reload();
    try wait(idle, tab);
    try t.expectEqual(@as(usize, 4), tab.page);
    try t.expectEqualStrings("151", ids(tab));
}

test "the page shows while a count that takes long runs, and a move cancels it" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const tab = TableTab.create(&f.env, "endless", .view);
    defer tab.destroy();
    tab.page_size = 10;
    tab.reload();
    try wait(pageThere, tab);
    try t.expectEqual(@as(usize, 10), tab.rs.?.row_count);
    try t.expect(tab.job != null);
    try t.expectEqual(table_load.Stage.count, tab.job.?.stage);
    try t.expectEqual(CountKind.unknown, tab.count_kind);
    try t.expectEqual(@as(usize, 11), tab.total);

    // The count is cancelled, the next page read, and a new count starts.
    tab.page = 2;
    tab.reload();
    try wait(pageThere, tab);
    try t.expectEqualStrings("11", tab.rs.?.cell(0, 0).text);
    try t.expectEqual(table_load.Stage.count, tab.job.?.stage);

    // Stopped for a write: the count is dropped and nothing else starts.
    tab.stopCount();
    try wait(idle, tab);
    try t.expectEqual(CountKind.unknown, tab.count_kind);
}

test "a bad filter comes back as an error, and leaves the rows and row ids" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const tab = TableTab.create(&f.env, "rows_", .table);
    defer tab.destroy();
    tab.reload();
    try wait(idle, tab);
    tab.applyFilter("no_such_column = 1");
    try wait(idle, tab);
    try t.expect(tab.error_text.items.len > 0);
    try t.expect(tab.rs != null);
    tab.applyFilter("id <= 7");
    try wait(idle, tab);
    try t.expectEqualStrings("", tab.error_text.items);
    try t.expectEqual(@as(usize, 7), tab.total);
    try t.expectEqual(CountKind.exact, tab.count_kind);
}

test "a page past the end shows the last page there is" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const tab = TableTab.create(&f.env, "rows_", .table);
    defer tab.destroy();
    tab.page_size = 1000;
    tab.reload();
    try wait(idle, tab);
    try t.expect(f.env.exec("DELETE FROM rows_ WHERE id > 1500", &.{}));
    tab.page = 3;
    tab.keep_count = true;
    tab.reload();
    try wait(idle, tab);
    try t.expectEqual(@as(usize, 2), tab.page);
    try t.expectEqual(@as(usize, 1500), tab.total);
    try t.expectEqual(@as(usize, 500), tab.rs.?.row_count);
}

test "a tab closed while it reads leaves the load to free itself" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const before = table_load.alive.load(.acquire);
    {
        const tab = TableTab.create(&f.env, "endless", .view);
        tab.reload();
        try t.expect(tab.job != null);
        tab.destroy();
    }
    for (0..5000) |_| {
        try pump();
        if (table_load.alive.load(.acquire) == before) break;
        std.Io.sleep(t.io, .fromMilliseconds(2), .awake) catch {};
    }
    try t.expectEqual(before, table_load.alive.load(.acquire));
}

test "where a second connection can't be, it reads as before, on the session's" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    f.env.background = false;
    const tab = TableTab.create(&f.env, "rows_", .table);
    defer tab.destroy();
    tab.reload();
    try t.expect(tab.job == null);
    try t.expect(tab.conn == null);
    try t.expect(tab.rs != null);
    try t.expectEqual(CountKind.exact, tab.count_kind);
}

fn never(_: *anyopaque) bool {
    return false;
}

test "a tab's connection that died opens again, and reads stay in a thread" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const tab = TableTab.create(&f.env, "rows_", .table);
    defer tab.destroy();
    tab.reload();
    try wait(idle, tab);
    const real = tab.conn.?;
    var dead = real.vtable.*;
    dead.alive = never;
    tab.conn = .{ .ptr = real.ptr, .vtable = &dead, .dialect = real.dialect };
    tab.reload();
    try wait(idle, tab);
    try t.expectEqualStrings("", tab.error_text.items);
    try t.expect(!tab.no_own_conn);
    try t.expect(tab.conn != null);
    tab.reload();
    try t.expect(tab.job != null);
    try wait(idle, tab);
}

fn countingAgain(tab: *TableTab) bool {
    const j = tab.job orelse return false;
    return j.stage == .count;
}

test "a save stops what another tab counts, which counts again after it" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    // A count over real pages, as on a big table: it holds a read lock.
    try t.expect(f.env.exec("CREATE VIEW slow AS SELECT a.id FROM rows_ a, rows_ b, rows_ c", &.{}));
    const other = TableTab.create(&f.env, "slow", .view);
    defer other.destroy();
    other.page_size = 10;
    other.reload();
    try wait(pageThere, other);
    try t.expectEqual(table_load.Stage.count, other.job.?.stage);

    const tab = TableTab.create(&f.env, "rows_", .table);
    defer tab.destroy();
    tab.reload();
    try wait(idle, tab);
    const note = tab.rs.?.columnIndex("note").?;
    tab.changes.set(0, note, .{ .text = "saved" }, .{ .text = "n" });
    std.Io.sleep(t.io, .fromMilliseconds(50), .awake) catch {};

    const t0 = std.Io.Timestamp.now(t.io, .awake);
    tab.saveNow();
    // Waiting for the count's lock would take the busy timeout, 5 seconds.
    try t.expect(t0.untilNow(t.io, .awake).toMilliseconds() < 2000);
    try wait(idle, tab);
    try t.expect(!tab.changes.dirty());
    try t.expectEqualStrings("saved", tab.rs.?.cell(0, note).text);

    try wait(countingAgain, other);
    other.stopCount();
    try wait(idle, other);
}

fn connected(tab: *TableTab) bool {
    const j = tab.job orelse return false;
    return j.conn_ready.load(.acquire);
}

/// A cancel like a network engine's: it takes as long as reaching the server.
const SlowCancel = struct {
    var vtable: driver.Conn.VTable = undefined;
    var real: *const driver.Conn.VTable = undefined;
    var sent: std.atomic.Value(bool) = .init(false);

    fn interrupt(ptr: *anyopaque) void {
        std.Io.sleep(t.io, .fromMilliseconds(300), .awake) catch {};
        real.interrupt(ptr);
        sent.store(true, .release);
    }
};

test "a cancel that takes long leaves the main thread, and the connection outlives it" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try t.expect(f.env.exec("CREATE VIEW slow AS SELECT a.id FROM rows_ a, rows_ b, rows_ c", &.{}));
    const tab = TableTab.create(&f.env, "slow", .view);
    defer tab.destroy();
    tab.page_size = 10;
    tab.reload();
    try wait(pageThere, tab);
    tab.stopCount();
    try wait(idle, tab);

    const real = tab.conn.?;
    SlowCancel.real = real.vtable;
    SlowCancel.vtable = real.vtable.*;
    SlowCancel.vtable.interrupt = SlowCancel.interrupt;
    SlowCancel.sent.store(false, .release);
    tab.conn = .{ .ptr = real.ptr, .vtable = &SlowCancel.vtable, .dialect = real.dialect };
    f.env.saved.kind = .postgres;
    tab.reload();
    try wait(pageThere, tab);
    try t.expectEqual(table_load.Stage.count, tab.job.?.stage);
    try wait(connected, tab);

    const t0 = std.Io.Timestamp.now(t.io, .awake);
    tab.stopCount();
    try t.expect(t0.untilNow(t.io, .awake).toMilliseconds() < 100);
    try wait(idle, tab);
    // The load came back only once the cancel had finished with the connection.
    try t.expect(SlowCancel.sent.load(.acquire));
}

test "a cancel right as a count starts always stops it" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try t.expect(f.env.exec("CREATE VIEW slow AS SELECT a.id FROM rows_ a, rows_ b, rows_ c", &.{}));
    const tab = TableTab.create(&f.env, "slow", .view);
    defer tab.destroy();
    tab.page_size = 10;
    tab.reload();
    try wait(pageThere, tab);
    tab.stopCount();
    try wait(idle, tab);
    // Each round lands somewhere around the statement's start; one that does
    // nothing would leave a count of minutes and time out here.
    for (0..50) |i| {
        tab.count_wanted = true;
        tab.reload();
        try wait(pageThere, tab);
        var spin: usize = 0;
        while (spin < i * 160) : (spin += 1) std.atomic.spinLoopHint();
        tab.stopCount();
        try wait(idle, tab);
    }
}
