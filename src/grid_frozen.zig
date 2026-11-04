//! Frozen columns: once the grid has scrolled sideways, the row numbers and the
//! columns up to the frozen one are drawn again over its left edge.
const std = @import("std");
const ui = @import("myzig").ui;
const driver = @import("driver.zig");
const grid_mod = @import("grid.zig");
const Grid = grid_mod.Grid;

const row_height = 26;
const header_height = 28;

/// Draws them over the grid, whose sideways scroll is `x`. It goes inside the row
/// that scrolls, after the table, and only while `x` is past nothing.
pub fn overlay(g: *Grid, c: *ui.Context, rs: *const driver.ResultSet, opts: grid_mod.Options, columns: []const ui.TableColumn, x: f32, height: f32) void {
    const last = g.frozen orelse return;
    if (x <= 0 or last >= columns.len) return;
    const t = c.theme;
    var width: f32 = 1;
    for (columns[0 .. last + 1], g.widths.items[0 .. last + 1]) |col, w| {
        if (!col.hidden) width += w;
    }
    ui.column(c, .{ .absolute = true, .offset = .{ .x = x }, .width = .{ .px = width }, .height = .{ .px = height }, .clip = true, .background = t.background });
    defer ui.end(c);
    ui.row(c, .{ .height = .{ .px = header_height }, .align_items = .stretch });
    for (columns[0 .. last + 1], 0..) |col, i| {
        if (col.hidden) continue;
        ui.keyed(c, i);
        ui.row(c, .{ .width = .{ .px = g.widths.items[i] }, .align_items = .center, .padding = .xy(8, 0), .clip = true, .justify = if (i == 0) .end else .start });
        ui.text(c, col.title, .{ .size = 12, .weight = .semibold, .color = t.muted });
        ui.end(c);
    }
    ui.end(c);
    ui.divider(c);

    const extra = if (opts.overlay) |o| o.extra_rows else 0;
    const y = c.scroll.get(g.table_id) orelse 0;
    const first: usize = @intFromFloat(@max(0, @floor(y / row_height)));
    const shown_rows: usize = @intFromFloat(@ceil(height / row_height) + 1);
    // The rows' tops line up with those of the table under them.
    const shift = @as(f32, @floatFromInt(first)) * row_height - y;
    ui.column(c, .{ .width = .fill, .grow = 1, .clip = true, .offset = .{ .y = shift } });
    defer ui.end(c);
    var shown = first;
    while (shown < g.order.items.len and shown < first + shown_rows) : (shown += 1) {
        const row = g.order.items[shown];
        ui.keyed(c, row);
        ui.row(c, .{ .height = .{ .px = row_height }, .align_items = .stretch, .background = if (shown % 2 == 1) t.text.alpha(0.03) else null });
        for (columns[0 .. last + 1], 0..) |col, i| {
            if (col.hidden) continue;
            ui.keyed(c, i);
            const chosen = g.state.cellChosen(shown, i);
            const box = ui.pressable(c, .{ .direction = .row, .width = .{ .px = g.widths.items[i] }, .align_items = .center, .padding = .xy(8, 0), .clip = true, .justify = if (i == 0) .end else .start, .background = if (chosen) t.accent else null }, null);
            if (i == 0) {
                ui.text(c, c.print("{d}", .{opts.first_number + shown -| extra}), .{ .size = 11, .color = t.muted, .mono = true });
            } else {
                const cell = Grid.cellAt(rs, opts, row, i - 1);
                if (cell.is_null) {
                    ui.text(c, "NULL", .{ .size = 12, .italic = true, .color = t.muted.alpha(0.7), .mono = true });
                } else ui.text(c, grid_mod.preview(cell.text), .{ .size = 12, .mono = true, .color = if (chosen) t.background else t.text });
            }
            ui.end(c);
            if (box.clicked) {
                g.state.selected = shown;
                g.state.anchor = shown;
                g.state.cols = .{ i, i };
                c.focus = g.table_id;
                c.changed = true;
            }
            if (ui.contextMenu(c, &g.frozen_menu, box)) |m| {
                defer m.end();
                @import("grid_menu.zig").items(g, m, shown, i);
            }
        }
        ui.end(c);
    }
}
