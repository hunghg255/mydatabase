//! The table tab on an engine that counts slowly, over SQLite, whose SQL takes
//! everything Oracle's dialect asks of the tab.
const std = @import("std");
const ui = @import("myzig").ui;
const driver = @import("driver.zig");
const Env = @import("env.zig").Env;
const TableTab = @import("table_tab.zig").TableTab;
const CountKind = @import("table_tab.zig").CountKind;

test "a table on an engine that counts slowly" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var msg: []const u8 = "";
    const sqlite = @import("sqlite_driver.zig").SqliteConn.open(gpa, ":memory:", false, &msg) catch return error.SkipZigTest;
    defer sqlite.close();
    var vtable = sqlite.vtable.*;
    vtable.estimate_rows = struct {
        fn estimate(_: *anyopaque, table: []const u8) ?usize {
            return if (std.mem.eql(u8, table, "logs")) 100 else null;
        }
    }.estimate;
    const conn: driver.Conn = .{ .ptr = sqlite.ptr, .vtable = &vtable, .dialect = .{
        .row_id = "rowid",
        .row_id_text = true,
        .row_id_qualified = true,
        .key_first = true,
        .counts_slowly = true,
    } };
    var store: @import("store.zig").Store = .init(gpa, io, null);
    defer store.deinit();
    var toasts: ui.Toasts = .{};
    var env: Env = .{ .gpa = gpa, .io = io, .conn = conn, .store = &store, .toasts = &toasts, .name = "test" };
    try std.testing.expect(env.exec("CREATE TABLE logs (note TEXT)", &.{}));
    try std.testing.expect(env.exec("INSERT INTO logs VALUES ('a'), ('b'), ('c'), ('d'), ('e')", &.{}));
    try std.testing.expect(env.exec("CREATE TABLE keyed (id INTEGER PRIMARY KEY, note TEXT)", &.{}));
    try std.testing.expect(env.exec("CREATE TABLE plain (note TEXT)", &.{}));

    const t = TableTab.create(&env, "logs", .table);
    defer t.destroy();
    t.page_size = 2;
    t.reload();
    try std.testing.expectEqualStrings("", t.error_text.items);
    try std.testing.expectEqual(CountKind.estimate, t.count_kind);
    try std.testing.expectEqual(@as(usize, 100), t.total);
    try std.testing.expectEqual(@as(usize, 2), t.rs.?.row_count);

    // With no primary key, rows are named by the row id, bound as text.
    try std.testing.expect(t.rowIdColumn() != null);
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const key = t.key(arena.allocator()).?;
    try std.testing.expect(!key.integer);
    try std.testing.expectEqualStrings("rowid", key.exprs[0]);

    // The estimate was too high: a page past the end counts, and clamps.
    t.page = 50;
    t.reload();
    try std.testing.expectEqual(CountKind.exact, t.count_kind);
    try std.testing.expectEqual(@as(usize, 5), t.total);
    try std.testing.expectEqual(@as(usize, 3), t.page);
    try std.testing.expectEqual(@as(usize, 1), t.rs.?.row_count);

    // A bad filter is an error, and leaves the row ids alone.
    t.applyFilter("no_such_column = 1");
    try std.testing.expect(t.error_text.items.len > 0);
    try std.testing.expect(t.has_row_id);

    // A filter isn't estimated: the pager learns as it reads.
    t.applyFilter("note <> 'a'");
    try std.testing.expectEqualStrings("", t.error_text.items);
    try std.testing.expectEqual(CountKind.unknown, t.count_kind);
    try std.testing.expectEqual(@as(usize, 3), t.total);
    t.page = 2;
    t.reload();
    try std.testing.expectEqual(CountKind.unknown, t.count_kind);
    try std.testing.expectEqual(@as(usize, 5), t.total);
    t.page = 3;
    t.reload();
    try std.testing.expectEqual(CountKind.exact, t.count_kind);
    try std.testing.expectEqual(@as(usize, 4), t.total);
    try std.testing.expectEqual(@as(usize, 2), t.page);

    // Asked for, the count runs.
    t.count_kind = .unknown;
    t.count_wanted = true;
    t.reload();
    try std.testing.expectEqual(CountKind.exact, t.count_kind);
    try std.testing.expectEqual(@as(usize, 4), t.total);

    // A primary key names the rows where there is one.
    const k = TableTab.create(&env, "keyed", .table);
    defer k.destroy();
    k.reload();
    try std.testing.expect(!k.has_row_id);
    try std.testing.expectEqual(@as(?usize, null), k.rowIdColumn());

    // No statistics, and an empty table.
    const p = TableTab.create(&env, "plain", .table);
    defer p.destroy();
    p.reload();
    try std.testing.expectEqual(CountKind.exact, p.count_kind);
    try std.testing.expectEqual(@as(usize, 0), p.total);
}
