//! The dialog of a table's highlight rules, kept per connection and table.
const std = @import("std");
const ui = @import("myzig").ui;
const marks = @import("grid_marks.zig");
const TableTab = @import("table_tab.zig").TableTab;

pub const Dialog = struct {
    dialog: ui.OverlayState = .{},
    column: usize = 0,
    column_box: ui.SelectState = .{},
    op: usize = 0,
    op_box: ui.SelectState = .{},
    color: usize = 0,
    color_box: ui.SelectState = .{},
    row: bool = false,
    value: ui.TextBuffer = .{},

    pub fn show(d: *Dialog) void {
        d.dialog.show();
    }

    pub fn view(d: *Dialog, c: *ui.Context, t: *TableTab) void {
        const dlg = ui.dialog(c, &d.dialog, .{ .width = .{ .px = 620 } }) orelse return;
        defer dlg.end();
        const th = c.theme;
        const store = t.env.store;
        const id = t.env.saved.id;
        ui.text(c, c.print("Highlight Rules of “{s}”", .{t.name}), .{ .size = 15, .weight = .bold });
        ui.text(c, "The first rule that matches gives the color. Rules look only at the rows showing, and leave masked columns alone.", .{ .size = 12, .color = th.muted, .wrap = true });
        var remove: ?usize = null;
        var any = false;
        for (store.highlights.items, 0..) |r, i| {
            if (r.connection != id or !std.mem.eql(u8, r.table, t.name)) continue;
            any = true;
            ui.keyed(c, i);
            ui.row(c, .{ .width = .fill, .gap = 8, .align_items = .center });
            _ = c.leaf(.{ .width = .{ .px = 12 }, .height = .{ .px = 12 }, .radius = 3, .background = ui.Color.hex(marks.color_hex[@min(r.color, marks.color_hex.len - 1)]) }, .none, null);
            ui.text(c, c.print("{s} {s} {s}", .{ r.column, r.op.label(), r.value }), .{ .size = 12, .mono = true });
            if (r.row) ui.badge(c, "row", th.accent);
            ui.spacer(c);
            if (ui.button(c, "", .{ .icon = "xmark", .size = 10, .variant = .ghost }).clicked) remove = i;
            ui.end(c);
        }
        if (!any) ui.text(c, "No rules yet.", .{ .size = 12, .color = th.muted });
        if (remove) |i| {
            store.removeHighlight(i);
            c.changed = true;
        }
        ui.divider(c);
        const rs = if (t.rs) |*r| r else return;
        const skip = t.rowIdColumn();
        var names: std.ArrayList([]const u8) = .empty;
        for (rs.columns, 0..) |name, i| if (skip == null or skip.? != i) names.append(c.alloc(), name) catch break;
        ui.row(c, .{ .width = .fill, .gap = 6, .align_items = .center });
        if (names.items.len > 0) _ = ui.select(c, &d.column, names.items, &d.column_box, .{ .width = .{ .px = 170 }, .size = 12 });
        _ = ui.select(c, &d.op, &marks.op_labels, &d.op_box, .{ .width = .{ .px = 110 }, .size = 12 });
        const op = std.enums.values(marks.Op)[@min(d.op, marks.op_labels.len - 1)];
        if (op.takesValue()) _ = ui.textField(c, &d.value, .{ .width = .fill, .size = 12, .placeholder = "value", .label = "Value" }) else ui.spacer(c);
        _ = ui.select(c, &d.color, &marks.color_names, &d.color_box, .{ .width = .{ .px = 90 }, .size = 12 });
        ui.end(c);
        ui.row(c, .{ .width = .fill, .gap = 8, .align_items = .center });
        _ = ui.checkbox(c, "Color the whole row", &d.row);
        ui.spacer(c);
        const ready = names.items.len > 0 and (!op.takesValue() or d.value.text().len > 0);
        if (ui.button(c, "Add Rule", .{ .size = 12, .icon = "plus", .disabled = !ready }).clicked) {
            store.addHighlight(.{ .connection = id, .table = t.name, .column = names.items[@min(d.column, names.items.len - 1)], .op = op, .value = if (op.takesValue()) d.value.text() else "", .color = @intCast(d.color), .row = d.row });
            d.value.set("");
            c.changed = true;
        }
        if (ui.button(c, "Done", .{ .size = 12, .variant = .primary }).clicked) d.dialog.close();
        ui.end(c);
    }
};
