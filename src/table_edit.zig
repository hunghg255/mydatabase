//! A table tab's editing: the dialog for long values, Save (with a review
//! of its statements when Safe Mode asks, or many rows are deleted), and
//! the question before leaving a page with unsaved changes. The changes
//! themselves are `changes.zig`'s.
const std = @import("std");
const ui = @import("myzig").ui;
const driver = @import("driver.zig");
const Env = @import("env.zig").Env;
const changes_mod = @import("changes.zig");

/// Deleting this many rows asks first.
pub const bulk_delete = 10;

pub const Editor = struct {
    // A long value, edited in a dialog.
    edit_dialog: ui.OverlayState = .{},
    edit_area: ?ui.TextArea = null,
    edit_row: usize = 0,
    edit_col: usize = 0,
    edit_null: bool = false,
    // Save's review.
    review: ui.OverlayState = .{},
    review_text: std.ArrayList(u8) = .empty,
    // Leaving the page with changes.
    leave_alert: ui.OverlayState = .{},

    pub fn deinit(e: *Editor, gpa: std.mem.Allocator) void {
        if (e.edit_area) |*a| a.deinit();
        e.review_text.deinit(gpa);
    }

    pub fn startEdit(e: *Editor, gpa: std.mem.Allocator, row: usize, col: usize, cell: driver.Cell) void {
        if (e.edit_area) |*a| a.deinit();
        e.edit_area = .init(gpa, if (cell.is_null) "" else cell.text);
        e.edit_null = cell.is_null;
        e.edit_row = row;
        e.edit_col = col;
        e.edit_dialog.show();
    }

    /// Shows the statements Save would run, for `tab.saveNow()`.
    pub fn startReview(e: *Editor, gpa: std.mem.Allocator, stmts: []const changes_mod.Statement) void {
        e.review_text.clearRetainingCapacity();
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        for (stmts) |st| {
            const line = changes_mod.printable(arena.allocator(), st) catch continue;
            e.review_text.appendSlice(gpa, line) catch return;
            e.review_text.appendSlice(gpa, ";\n") catch return;
        }
        e.review.show();
    }

    /// Builds the dialogs that are open; `tab` is the TableTab.
    pub fn dialogs(e: *Editor, c: *ui.Context, tab: anytype) void {
        const th = c.theme;
        if (ui.dialog(c, &e.edit_dialog, .{ .width = .{ .px = 520 } })) |d| {
            defer d.end();
            const name = tab.columnName(e.edit_col);
            ui.text(c, c.print("Edit “{s}”", .{name}), .{ .size = 15, .weight = .bold });
            if (e.edit_area) |*a| _ = ui.textArea(c, a, .{ .height = .{ .px = 220 }, .mono = true, .size = 13 });
            _ = ui.checkbox(c, "NULL", &e.edit_null);
            ui.row(c, .{ .gap = 8, .justify = .end, .width = .fill });
            defer ui.end(c);
            if (ui.button(c, "Cancel", .{}).clicked) e.edit_dialog.close();
            if (ui.button(c, "Apply", .{ .variant = .primary }).clicked) {
                const v: changes_mod.Val = if (e.edit_null) .null else .{ .text = if (e.edit_area) |*a| a.text(c.alloc()) else "" };
                tab.stage(e.edit_row, e.edit_col, v);
                e.edit_dialog.close();
            }
        }
        if (ui.dialog(c, &e.review, .{ .width = .{ .px = 620 }, .dismissible = false })) |d| {
            defer d.end();
            ui.row(c, .{ .gap = 8, .align_items = .center });
            ui.icon(c, "exclamationmark.triangle", .{ .size = 18, .color = th.warning });
            ui.text(c, "Review changes", .{ .size = 15, .weight = .bold });
            ui.end(c);
            ui.textf(c, .{ .size = 12, .color = th.muted, .wrap = true }, "These statements run in one transaction on “{s}”.", .{tab.env.name});
            ui.scroll(c, .{ .width = .fill, .max_height = 300, .padding = .all(10), .background = th.surface, .radius = 6, .border = th.border });
            ui.text(c, e.review_text.items, .{ .size = 12, .mono = true, .wrap = true });
            ui.end(c);
            ui.row(c, .{ .gap = 8, .justify = .end, .width = .fill });
            defer ui.end(c);
            if (ui.button(c, "Copy SQL", .{ .variant = .ghost }).clicked) c.clipboard.write(c.clipboard.ctx, e.review_text.items);
            if (ui.button(c, "Cancel", .{}).clicked) e.review.close();
            if (ui.button(c, "Save", .{ .variant = .primary }).clicked) {
                e.review.close();
                tab.saveNow();
            }
        }
        switch (ui.alertDialog(c, &e.leave_alert, "Discard unsaved changes?", c.print("“{s}” has {d} unsaved change(s).", .{ tab.name, tab.changes.count() }), &.{ "Cancel", "Discard" })) {
            .chosen => |i| if (i == 1) tab.leave(true) else tab.leave(false),
            .dismissed => tab.leave(false),
            .none => {},
        }
    }
};

/// A value as an SQL literal: a number as itself, else a quoted string.
pub fn literal(a: std.mem.Allocator, text: []const u8) []const u8 {
    if (text.len > 0 and text.len < 32) {
        if (std.fmt.parseInt(i64, text, 10)) |_| return text else |_| {}
        if (std.fmt.parseFloat(f64, text)) |_| if (std.mem.indexOfAny(u8, text, "nN") == null) return text else {} else |_| {}
    }
    return driver.quote(a, text, '\'') catch "''";
}

pub fn rowAsTsv(a: std.mem.Allocator, rs: *const driver.ResultSet, row: usize, skip: ?usize) []const u8 {
    if (row >= rs.row_count) return "";
    var out: std.ArrayList(u8) = .empty;
    var first = true;
    for (0..rs.columns.len) |col| {
        if (skip != null and skip.? == col) continue;
        if (!first) out.append(a, '\t') catch {};
        first = false;
        const cell = rs.cell(row, col);
        out.appendSlice(a, if (cell.is_null) "NULL" else cell.text) catch {};
    }
    return out.items;
}

pub fn rowAsInsert(a: std.mem.Allocator, conn: driver.Conn, table: []const u8, rs: *const driver.ResultSet, row: usize, skip: ?usize) []const u8 {
    if (row >= rs.row_count) return "";
    var names: std.ArrayList(u8) = .empty;
    var vals: std.ArrayList(u8) = .empty;
    var first = true;
    for (rs.columns, 0..) |name, col| {
        if (skip != null and skip.? == col) continue;
        if (!first) {
            names.appendSlice(a, ", ") catch {};
            vals.appendSlice(a, ", ") catch {};
        }
        first = false;
        names.appendSlice(a, conn.quoteIdent(a, name) catch name) catch {};
        const cell = rs.cell(row, col);
        vals.appendSlice(a, if (cell.is_null) "NULL" else literal(a, cell.text)) catch {};
    }
    return std.fmt.allocPrint(a, "INSERT INTO {s} ({s}) VALUES ({s});", .{ conn.quoteIdent(a, table) catch table, names.items, vals.items }) catch "";
}

test "literal" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("42", literal(a, "42"));
    try std.testing.expectEqualStrings("1.5", literal(a, "1.5"));
    try std.testing.expectEqualStrings("'it''s'", literal(a, "it's"));
    try std.testing.expectEqualStrings("'nan'", literal(a, "nan"));
}
