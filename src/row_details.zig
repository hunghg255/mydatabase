//! One row in a dialog: every column with its whole value, JSON set out on
//! lines, with buttons to step through the rows and copy.
const std = @import("std");
const ui = @import("myzig").ui;
const driver = @import("driver.zig");
const formats = @import("formats.zig");
const cell_view = @import("cell_view.zig");
const grid_mod = @import("grid.zig");

/// What a value shows at most.
const shown_bytes = 32 * 1024;

/// `text` set out on lines, when it is a JSON object or array.
pub fn prettyJson(a: std.mem.Allocator, text: []const u8) ?[]const u8 {
    const s = std.mem.trim(u8, text, " \t\r\n");
    if (s.len < 2 or s.len > shown_bytes or (s[0] != '{' and s[0] != '[')) return null;
    // Numbers stay as written, whatever their size.
    const value = std.json.parseFromSliceLeaky(std.json.Value, a, s, .{ .parse_numbers = false }) catch return null;
    return std.json.Stringify.valueAlloc(a, value, .{ .whitespace = .indent_2 }) catch null;
}

pub const RowDetails = struct {
    dialog: ui.OverlayState = .{},
    /// The row, as a place in the order shown.
    shown: usize = 0,
    /// Values of JSON show as a tree (else as text set out on lines).
    json_tree: bool = true,
    tree: cell_view.JsonTree = .{},
    gpa: std.mem.Allocator,

    pub fn deinit(d: *RowDetails) void {
        d.tree.deinit(d.gpa);
    }

    pub fn open(d: *RowDetails, shown: usize) void {
        d.shown = shown;
        d.dialog.show();
    }

    /// `order` is the rows as shown, some of them new rows past the result's.
    /// Returns a change to a cell the user asked for.
    pub fn view(d: *RowDetails, c: *ui.Context, rs: *const driver.ResultSet, order: []const usize, opts: grid_mod.Options) ?grid_mod.Action {
        const dlg = ui.dialog(c, &d.dialog, .{ .width = .{ .px = 680 } }) orelse return null;
        defer dlg.end();
        const hidden = opts.hidden;
        const comments = opts.comments;
        var change: ?grid_mod.Action = null;
        const th = c.theme;
        if (d.shown >= order.len or order[d.shown] >= rs.row_count) {
            d.dialog.close();
            return null;
        }
        ui.row(c, .{ .width = .fill, .gap = 8, .align_items = .center });
        ui.text(c, c.print("Row {d} of {d}", .{ d.shown + 1, order.len }), .{ .size = 15, .weight = .bold });
        ui.spacer(c);
        if (ui.button(c, "Previous", .{ .size = 12, .disabled = d.shown == 0 }).clicked) d.shown -= 1;
        const more = d.shown + 1 < order.len and order[d.shown + 1] < rs.row_count;
        if (ui.button(c, "Next", .{ .size = 12, .disabled = !more }).clicked) d.shown += 1;
        ui.end(c);
        const row = order[d.shown];
        const rows = [_]usize{row};
        ui.scroll(c, .{ .width = .fill, .max_height = @max(200, c.size.h - 200), .gap = 10 });
        for (rs.columns, 0..) |name, col| {
            if (hidden != null and hidden.? == col) continue;
            const cell = grid_mod.Grid.cellAt(rs, opts, row, col);
            ui.keyed(c, col);
            ui.column(c, .{ .width = .fill, .gap = 2 });
            ui.row(c, .{ .width = .fill, .gap = 6, .align_items = .center });
            ui.text(c, if (rs.isMasked(col)) c.print("• {s}", .{name}) else name, .{ .size = 11, .weight = .semibold, .color = th.muted });
            const comment = driver.commentOf(comments, name);
            if (comment.len > 0) ui.text(c, comment, .{ .size = 11, .color = th.muted, .wrap = true });
            ui.spacer(c);
            if (opts.editable) {
                if (ui.button(c, "", .{ .icon = "pencil", .size = 10, .variant = .ghost }).clicked) change = .{ .kind = .edit, .row = row, .col = col };
                if (!cell.is_null and ui.button(c, "NULL", .{ .size = 10, .variant = .ghost }).clicked) change = .{ .kind = .set_null, .row = row, .col = col };
            }
            if (!cell.is_null and ui.button(c, "", .{ .icon = "doc.on.doc", .size = 10, .variant = .ghost }).clicked) c.clipboard.write(c.clipboard.ctx, cell.text);
            ui.end(c);
            if (cell.is_null) {
                ui.text(c, "NULL", .{ .size = 12, .italic = true, .color = th.muted });
            } else {
                if (!rs.isMasked(col) and specialValue(d, c, name, cell.text)) {
                    ui.end(c);
                    continue;
                }
                const text = prettyJson(c.alloc(), cell.text) orelse cell.text;
                const cut = text.len > shown_bytes;
                ui.text(c, if (cut) c.print("{s}…", .{utf8Start(text, shown_bytes)}) else text, .{ .size = 12, .mono = true, .wrap = true });
                if (cut) ui.text(c, c.print("Showing the start of {d} bytes. Copy takes it all.", .{text.len}), .{ .size = 11, .color = th.muted });
            }
            ui.end(c);
        }
        ui.end(c);
        ui.row(c, .{ .width = .fill, .gap = 8, .justify = .end });
        defer ui.end(c);
        _ = ui.checkbox(c, "JSON as a tree", &d.json_tree);
        ui.spacer(c);
        if (ui.button(c, "Copy as JSON", .{ .size = 12 }).clicked) {
            if (formats.toOwned(c.alloc(), .{ .rs = rs, .rows = &rows, .skip = hidden }, .json)) |json| c.clipboard.write(c.clipboard.ctx, json) else |_| {}
        }
        if (ui.button(c, "Close", .{ .size = 12, .variant = .primary }).clicked) d.dialog.close();
        return change;
    }
};

/// Draws a value that reads better than as text: a PNG, the hex of bytes, a
/// tree of JSON. False leaves it to be shown as text.
fn specialValue(d: *RowDetails, c: *ui.Context, name: []const u8, text: []const u8) bool {
    const a = c.alloc();
    if (cell_view.pngBytes(a, text)) |png| {
        if (ui.image(c, .{ .key = c.print("cell-{d}", .{std.hash.Wyhash.hash(0, png)}), .bytes = png, .max_width = 420, .max_height = 300, .label = name })) return true;
    }
    if (text.len >= 2 and std.mem.startsWith(u8, text, "0x")) if (cell_view.hexBytes(a, text)) |bytes| {
        ui.text(c, cell_view.hexDump(a, bytes, 4096), .{ .size = 11, .mono = true });
        return true;
    };
    if (d.json_tree and text.len <= shown_bytes) return d.tree.view(c, d.gpa, text);
    return false;
}

/// The start of `s`, at most `limit` bytes, not cutting a character.
fn utf8Start(s: []const u8, limit: usize) []const u8 {
    var end = @min(limit, s.len);
    while (end > 0 and end < s.len and s[end] & 0xC0 == 0x80) end -= 1;
    return s[0..end];
}

test "json values are set out on lines" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("{\n  \"a\": [\n    1,\n    123456789012345678901234567890\n  ]\n}", prettyJson(a, " {\"a\":[1,123456789012345678901234567890]} ").?);
    try std.testing.expect(prettyJson(a, "plain") == null);
    try std.testing.expect(prettyJson(a, "{not json") == null);
    try std.testing.expect(prettyJson(a, "12") == null);
}

test "cutting text keeps characters whole" {
    try std.testing.expectEqualStrings("a", utf8Start("aệ", 2));
    try std.testing.expectEqualStrings("aệ", utf8Start("aệ", 9));
}
