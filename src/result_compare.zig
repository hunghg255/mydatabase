//! Two results side by side: rows matched by a key column, or whole, each marked
//! as only on one side, changed or the same. It reads only the rows there are
//! and runs no SQL. A dialog of a query tab shows it.
const std = @import("std");
const ui = @import("myzig").ui;
const driver = @import("driver.zig");
const Grid = @import("grid.zig").Grid;

pub const Counts = struct { only_left: usize = 0, only_right: usize = 0, changed: usize = 0, same: usize = 0 };

const status_column = "Status";
const sep = "\x1f";

fn appendKey(a: std.mem.Allocator, out: *std.ArrayList(u8), cell: driver.Cell) !void {
    // A NULL matches only a NULL, not the text that spells it.
    if (cell.is_null) try out.append(a, 0) else try out.appendSlice(a, cell.text);
    try out.appendSlice(a, sep);
}

/// `right`'s column for each column of `left` of the same name.
fn columnMap(a: std.mem.Allocator, left: *const driver.ResultSet, right: *const driver.ResultSet) ![]?usize {
    const out = try a.alloc(?usize, left.columns.len);
    for (left.columns, out) |name, *o| o.* = right.columnIndex(name);
    return out;
}

pub const Options = struct {
    /// The column that names a row, by name; null matches whole rows.
    key: ?[]const u8 = null,
    only_differences: bool = true,
};

/// A result of the status, `left`'s columns and those only `right` has. A cell
/// that changed reads `old → new`.
pub fn compare(gpa: std.mem.Allocator, left: *const driver.ResultSet, right: *const driver.ResultSet, opts: Options, counts: *Counts) !driver.ResultSet {
    var rs: driver.ResultSet = .init(gpa);
    errdefer rs.deinit();
    const a = rs.arena.allocator();
    const map = try columnMap(a, left, right);
    // Right's columns left has no match for.
    var extra: std.ArrayList(usize) = .empty;
    for (right.columns, 0..) |name, col| if (left.columnIndex(name) == null) try extra.append(a, col);
    const columns = try a.alloc([]const u8, 1 + left.columns.len + extra.items.len);
    columns[0] = status_column;
    const masked = try a.alloc(bool, columns.len);
    @memset(masked, false);
    var any_masked = false;
    for (left.columns, 0..) |name, i| {
        columns[1 + i] = try a.dupe(u8, name);
        masked[1 + i] = left.isMasked(i) or (map[i] != null and right.isMasked(map[i].?));
        any_masked = any_masked or masked[1 + i];
    }
    for (extra.items, 0..) |col, i| {
        columns[1 + left.columns.len + i] = try a.dupe(u8, right.columns[col]);
        masked[1 + left.columns.len + i] = right.isMasked(col);
        any_masked = any_masked or right.isMasked(col);
    }
    rs.columns = columns;
    if (any_masked) rs.masked = masked;

    const left_key = if (opts.key) |k| left.columnIndex(k) else null;
    const right_key = if (opts.key) |k| right.columnIndex(k) else null;
    const by_key = left_key != null and right_key != null;

    // Right's rows by what names them, in order.
    var rows: std.StringHashMapUnmanaged(std.ArrayList(usize)) = .empty;
    var scratch: std.heap.ArenaAllocator = .init(gpa);
    defer scratch.deinit();
    const sa = scratch.allocator();
    for (0..right.row_count) |row| {
        var key: std.ArrayList(u8) = .empty;
        if (by_key) {
            try appendKey(sa, &key, right.cell(row, right_key.?));
        } else for (left.columns, map) |_, m| {
            try appendKey(sa, &key, if (m) |col| right.cell(row, col) else driver.Cell{ .text = "", .is_null = true });
        }
        const e = try rows.getOrPut(sa, key.items);
        if (!e.found_existing) e.value_ptr.* = .empty;
        try e.value_ptr.append(sa, row);
    }

    const used = try sa.alloc(bool, right.row_count);
    @memset(used, false);
    var cells: std.ArrayList(driver.Cell) = .empty;
    var total: usize = 0;
    const row_width = columns.len;
    for (0..left.row_count) |row| {
        var key: std.ArrayList(u8) = .empty;
        if (by_key) {
            try appendKey(sa, &key, left.cell(row, left_key.?));
        } else for (0..left.columns.len) |col| try appendKey(sa, &key, left.cell(row, col));
        var match: ?usize = null;
        if (rows.getPtr(key.items)) |list| {
            for (list.items) |r| if (!used[r]) {
                match = r;
                used[r] = true;
                break;
            };
        }
        const other = match orelse {
            counts.only_left += 1;
            try leftRow(a, &cells, left, row, "Only Left", extra.items.len);
            total += 1;
            continue;
        };
        var changed = false;
        const start = cells.items.len;
        try cells.append(a, .{ .text = "Same" });
        for (0..left.columns.len) |col| {
            const l = left.cell(row, col);
            const m = map[col];
            const r = if (m) |rc| right.cell(other, rc) else driver.Cell{ .text = "", .is_null = true };
            const differs = m != null and (l.is_null != r.is_null or (!l.is_null and !std.mem.eql(u8, l.text, r.text)));
            if (differs) {
                changed = true;
                try cells.append(a, .{ .text = try std.fmt.allocPrint(a, "{s} → {s}", .{ if (l.is_null) "NULL" else l.text, if (r.is_null) "NULL" else r.text }) });
            } else try cells.append(a, .{ .text = try a.dupe(u8, l.text), .is_null = l.is_null, .number = l.number });
        }
        for (extra.items) |col| {
            const r = right.cell(other, col);
            try cells.append(a, .{ .text = try a.dupe(u8, r.text), .is_null = r.is_null, .number = r.number });
        }
        if (changed) {
            counts.changed += 1;
            cells.items[start] = .{ .text = "Changed" };
        } else {
            counts.same += 1;
            if (opts.only_differences) {
                cells.shrinkRetainingCapacity(start);
                continue;
            }
        }
        total += 1;
    }
    for (0..right.row_count) |row| {
        if (used[row]) continue;
        counts.only_right += 1;
        try cells.append(a, .{ .text = "Only Right" });
        for (map) |m| {
            const cell = if (m) |col| right.cell(row, col) else driver.Cell{ .text = "NULL", .is_null = true };
            try cells.append(a, .{ .text = try a.dupe(u8, cell.text), .is_null = cell.is_null, .number = cell.number });
        }
        for (extra.items) |col| {
            const r = right.cell(row, col);
            try cells.append(a, .{ .text = try a.dupe(u8, r.text), .is_null = r.is_null, .number = r.number });
        }
        total += 1;
    }
    std.debug.assert(cells.items.len == total * row_width);
    rs.cells = cells.items;
    rs.row_count = total;
    return rs;
}

fn leftRow(a: std.mem.Allocator, cells: *std.ArrayList(driver.Cell), left: *const driver.ResultSet, row: usize, status: []const u8, extras: usize) !void {
    try cells.append(a, .{ .text = status });
    for (0..left.columns.len) |col| {
        const l = left.cell(row, col);
        try cells.append(a, .{ .text = try a.dupe(u8, l.text), .is_null = l.is_null, .number = l.number });
    }
    for (0..extras) |_| try cells.append(a, .{ .text = "NULL", .is_null = true });
}

/// The dialog: which result, matched how, and the rows.
pub const CompareView = struct {
    gpa: std.mem.Allocator,
    dialog: ui.OverlayState = .{},
    grid: Grid,
    result: ?driver.ResultSet = null,
    counts: Counts = .{},
    other: usize = 0,
    other_box: ui.SelectState = .{},
    /// 0: whole rows; i + 1: the left result's column i.
    key: usize = 0,
    key_box: ui.SelectState = .{},
    only_differences: bool = true,

    pub fn init(gpa: std.mem.Allocator) CompareView {
        return .{ .gpa = gpa, .grid = .init(gpa) };
    }

    pub fn deinit(v: *CompareView) void {
        if (v.result) |*r| r.deinit();
        v.grid.deinit();
    }

    pub fn show(v: *CompareView) void {
        if (v.result) |*r| r.deinit();
        v.result = null;
        v.grid.reset();
        v.dialog.show();
    }

    /// `left` against one of `others` (labels beside them).
    pub fn view(v: *CompareView, c: *ui.Context, left: *const driver.ResultSet, labels: []const []const u8, others: []const *const driver.ResultSet) void {
        const d = ui.dialog(c, &v.dialog, .{ .width = .{ .px = 860 } }) orelse return;
        defer d.end();
        const th = c.theme;
        ui.text(c, "Compare Results", .{ .size = 15, .weight = .bold });
        ui.row(c, .{ .width = .fill, .gap = 8, .align_items = .center });
        ui.text(c, "This result against", .{ .size = 12, .color = th.muted });
        _ = ui.select(c, &v.other, labels, &v.other_box, .{ .width = .{ .px = 150 }, .size = 12 });
        ui.text(c, "matching rows by", .{ .size = 12, .color = th.muted });
        const names = c.alloc().alloc([]const u8, left.columns.len + 1) catch return;
        names[0] = "the whole row";
        @memcpy(names[1..], left.columns);
        _ = ui.select(c, &v.key, names, &v.key_box, .{ .width = .{ .px = 180 }, .size = 12 });
        _ = ui.checkbox(c, "Only differences", &v.only_differences);
        ui.spacer(c);
        const run = ui.button(c, "Compare", .{ .size = 12, .variant = .primary, .disabled = others.len == 0 }).clicked;
        ui.end(c);
        if (run and others.len > 0) {
            if (v.result) |*r| r.deinit();
            v.result = null;
            v.counts = .{};
            v.grid.reset();
            const key = if (v.key > 0 and v.key <= left.columns.len) left.columns[v.key - 1] else null;
            v.result = compare(v.gpa, left, others[@min(v.other, others.len - 1)], .{ .key = key, .only_differences = v.only_differences }, &v.counts) catch null;
        }
        if (v.result) |*rs| {
            const n = v.counts;
            ui.text(c, c.print("{d} only left · {d} only right · {d} changed · {d} the same", .{ n.only_left, n.only_right, n.changed, n.same }), .{ .size = 12, .color = th.muted });
            ui.column(c, .{ .width = .fill, .height = .{ .px = 380 } });
            _ = v.grid.view(c, rs, .{});
            ui.end(c);
        } else ui.text(c, "Only the rows here are read. No SQL runs.", .{ .size = 12, .color = th.muted });
        ui.row(c, .{ .width = .fill, .justify = .end });
        if (ui.button(c, "Close", .{ .size = 12 }).clicked) v.dialog.close();
        ui.end(c);
    }
};

fn testRows(columns: []const []const u8, cells: []const []const u8) driver.ResultSet {
    var rs: driver.ResultSet = .init(std.testing.allocator);
    const a = rs.arena.allocator();
    rs.columns = a.dupe([]const u8, columns) catch unreachable;
    const out = a.alloc(driver.Cell, cells.len) catch unreachable;
    for (out, cells) |*o, t| o.* = if (std.mem.eql(u8, t, "NULL")) .{ .text = "NULL", .is_null = true } else .{ .text = t };
    rs.cells = out;
    rs.row_count = cells.len / columns.len;
    return rs;
}

test "rows matched by a key" {
    var left = testRows(&.{ "id", "name" }, &.{ "1", "a", "2", "b", "3", "c" });
    defer left.deinit();
    var right = testRows(&.{ "id", "name", "more" }, &.{ "2", "B", "x", "3", "c", "y", "4", "d", "z" });
    defer right.deinit();
    var n: Counts = .{};
    var r = try compare(std.testing.allocator, &left, &right, .{ .key = "id" }, &n);
    defer r.deinit();
    try std.testing.expectEqual(Counts{ .only_left = 1, .only_right = 1, .changed = 1, .same = 1 }, n);
    try std.testing.expectEqual(@as(usize, 3), r.row_count);
    try std.testing.expectEqualStrings("Only Left", r.cell(0, 0).text);
    try std.testing.expectEqualStrings("Changed", r.cell(1, 0).text);
    try std.testing.expectEqualStrings("b → B", r.cell(1, 2).text);
    try std.testing.expectEqualStrings("x", r.cell(1, 3).text);
    try std.testing.expectEqualStrings("Only Right", r.cell(2, 0).text);
    try std.testing.expectEqualStrings("z", r.cell(2, 3).text);
}

test "whole rows, repeats and NULLs" {
    var left = testRows(&.{"a"}, &.{ "x", "x", "NULL", "y" });
    defer left.deinit();
    var right = testRows(&.{"a"}, &.{ "x", "NULL", "NULL" });
    defer right.deinit();
    var n: Counts = .{};
    var r = try compare(std.testing.allocator, &left, &right, .{ .only_differences = false }, &n);
    defer r.deinit();
    try std.testing.expectEqual(Counts{ .only_left = 2, .only_right = 1, .changed = 0, .same = 2 }, n);
    try std.testing.expectEqual(@as(usize, 5), r.row_count);
}

test "a text NULL isn't a NULL" {
    var left = testRows(&.{"a"}, &.{"x"});
    defer left.deinit();
    left.cells = try left.arena.allocator().dupe(driver.Cell, &.{.{ .text = "NULL" }});
    var right = testRows(&.{"a"}, &.{"NULL"});
    defer right.deinit();
    var n: Counts = .{};
    var r = try compare(std.testing.allocator, &left, &right, .{}, &n);
    defer r.deinit();
    try std.testing.expectEqual(Counts{ .only_left = 1, .only_right = 1 }, n);
}
