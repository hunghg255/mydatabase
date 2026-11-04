//! The context menu of a grid's cells.
const std = @import("std");
const ui = @import("myzig").ui;
const formats = @import("formats.zig");
const cell_view = @import("cell_view.zig");
const marks = @import("grid_marks.zig");
const grid_mod = @import("grid.zig");
const Grid = grid_mod.Grid;

pub fn build(ctx: *anyopaque, m: *ui.MenuPanel, shown: usize, col: usize) void {
    items(@ptrCast(@alignCast(ctx)), m, shown, col);
}

/// The menu of the cell at `shown` and the table's column `col`.
pub fn items(g: *Grid, m: *ui.MenuPanel, shown: usize, col: usize) void {
    if (shown >= g.order.items.len) return;
    const row = g.order.items[shown];
    const rcol = Grid.columnOf(col);
    const opts = g.menu_opts;
    if (row < g.result_rows and m.item("View Row…", .{ .icon = "doc.text", .shortcut = "⌘I" })) g.details.open(shown);
    if (row < g.result_rows and opts.overlay != null and m.item("Related Rows…", .{ .icon = "arrow.right.square" })) g.pending = .{ .kind = .related_rows, .row = row, .col = rcol orelse 0 };
    if (rcol) |rc| {
        if (m.item("Copy Value", .{ .icon = "doc.on.doc" })) g.pending = .{ .kind = .copy_value, .row = row, .col = rc };
        if (g.view_columns.len > rc and m.item("Copy Column Name", .{})) g.copy_name = g.view_columns[rc];
    }
    if (m.item("Copy Row", .{})) g.pending = .{ .kind = .copy_row, .row = row, .col = rcol orelse 0 };
    if (m.item("Find…", .{ .icon = "magnifyingglass", .shortcut = "⌘F" })) g.find.show();
    if (rcol) |rc| if (rc < g.display.items.len) if (m.submenu("Display As")) |sub| {
        defer sub.end();
        for (cell_view.displays) |d| if (sub.item(d.label(), .{ .icon = if (g.display.items[rc] == d) "checkmark" else "" })) {
            g.display.items[rc] = d;
            g.display_changed = true;
        };
    };
    if (rcol) |rc| arrange(g, m, rc);
    if (m.submenu("Copy As")) |sub| {
        defer sub.end();
        for (formats.all_formats) |f| if (sub.item(f.label(), .{})) {
            g.copy_as = f;
            g.copy_row = shown;
            g.copy_col = rcol orelse 0;
        };
    }
    if (rcol) |rc| {
        // Only a table's rows are read with a filter.
        if (opts.overlay != null) {
            if (m.item("Filter by This Value", .{ .icon = "magnifyingglass" })) g.pending = .{ .kind = .filter_value, .row = row, .col = rc };
            if (m.submenu("Narrow Results")) |sub| {
                defer sub.end();
                const choices = [_]struct { []const u8, grid_mod.NarrowOp }{
                    .{ "Equal to This Value", .eq },
                    .{ "Not Equal to This Value", .ne },
                    .{ "Greater Than This Value", .gt },
                    .{ "Less Than This Value", .lt },
                    .{ "Is NULL", .is_null },
                    .{ "Is Not NULL", .not_null },
                };
                for (choices) |choice| if (sub.item(choice[0], .{})) {
                    g.pending = .{ .kind = .narrow, .narrow = choice[1], .row = row, .col = rc };
                };
            }
        }
        if (opts.overlay) |o| if (o.is_key) |f| if (f(o.ctx, rc)) {
            if (m.item("Open Referenced Row", .{ .icon = "arrow.right.square", .shortcut = "⌘J" })) g.pending = .{ .kind = .open_referenced, .row = row, .col = rc };
        };
        if (opts.editable) {
            m.separator();
            if (m.item("Edit Value…", .{ .icon = "pencil" })) g.pending = .{ .kind = .edit, .row = row, .col = rc };
            if (m.item("Set NULL", .{})) g.pending = .{ .kind = .set_null, .row = row, .col = rc };
            if (m.item("Set Empty", .{})) g.pending = .{ .kind = .set_empty, .row = row, .col = rc };
            if (m.item("Set DEFAULT", .{})) g.pending = .{ .kind = .set_default, .row = row, .col = rc };
            if (m.item("Generate UUID", .{})) g.pending = .{ .kind = .set_uuid, .row = row, .col = rc };
            if (opts.overlay) |o| if (o.is_key) |f| if (f(o.ctx, rc)) {
                if (m.item("Choose from Referenced Table…", .{ .icon = "magnifyingglass" })) g.pending = .{ .kind = .pick_key, .row = row, .col = rc };
            };
        }
    }
    if (opts.editable) {
        m.separator();
        if (m.item("Duplicate Row", .{ .icon = "doc.on.doc" })) g.pending = .{ .kind = .duplicate_row, .row = row, .col = rcol orelse 0 };
        if (m.item("Delete Row", .{ .icon = "trash", .shortcut = "⌫" })) g.pending = .{ .kind = .delete_row, .row = row, .col = rcol orelse 0 };
    }
}

/// Freezing, and sorting by more than one column.
fn arrange(g: *Grid, m: *ui.MenuPanel, rc: usize) void {
    if (g.frozen != null and g.frozen.? == rc + 1) {
        if (m.item("Unfreeze Columns", .{})) g.setFrozen(null);
    } else if (m.item("Freeze Up to This Column", .{})) g.setFrozen(rc + 1);
    if (m.submenu("Also Sort By This Column")) |sub| {
        defer sub.end();
        if (sub.item("Ascending", .{ .icon = "chevron.up" })) g.addSortKey(rc + 1, false);
        if (sub.item("Descending", .{ .icon = "chevron.down" })) g.addSortKey(rc + 1, true);
        if (g.then_sort.items.len > 0 and sub.item("Clear the Extra Columns", .{})) g.clearSortKeys();
    }
}

/// The cells chosen, as tab-separated lines.
pub fn copySelection(g: *Grid, c: *ui.Context, rs: *const @import("driver.zig").ResultSet) void {
    const sel = g.state.selected orelse return;
    const anchor = g.state.anchor orelse sel;
    const cols = g.state.cols orelse [2]usize{ 0, rs.columns.len };
    var lo_c = @min(cols[0], cols[1]);
    const hi_c = @min(@max(cols[0], cols[1]), rs.columns.len);
    if (lo_c == 0) lo_c = 1;
    var out: std.ArrayList(u8) = .empty;
    const a = c.alloc();
    for (@min(sel, anchor)..@max(sel, anchor) + 1) |shown| {
        if (shown >= g.order.items.len) break;
        const row = g.order.items[shown];
        if (row >= rs.row_count) continue;
        var first = true;
        var col = lo_c;
        while (col <= hi_c) : (col += 1) {
            if (!first) out.append(a, '\t') catch return;
            first = false;
            const cell = rs.cell(row, col - 1);
            out.appendSlice(a, if (cell.is_null) "NULL" else cell.text) catch return;
        }
        out.append(a, '\n') catch return;
    }
    if (out.items.len > 0) c.clipboard.write(c.clipboard.ctx, out.items[0 .. out.items.len - 1]);
}
