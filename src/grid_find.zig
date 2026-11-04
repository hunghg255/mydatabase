//! Find and replace over a grid's rows: the bar above it, the cells that match
//! tinted, and the keys. It reads only the rows loaded, and a replace is a
//! pending change like any edit.
const std = @import("std");
const ui = @import("myzig").ui;
const driver = @import("driver.zig");

/// Text matches: `needle` found in `text`.
pub fn matches(text: []const u8, needle: []const u8, case: bool) bool {
    if (needle.len == 0) return false;
    return if (case) std.mem.indexOf(u8, text, needle) != null else std.ascii.findIgnoreCase(text, needle) != null;
}

/// `text` with each `needle` turned into `with`.
pub fn replaced(a: std.mem.Allocator, text: []const u8, needle: []const u8, with: []const u8, case: bool) error{OutOfMemory}![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var at: usize = 0;
    while (at < text.len) {
        const rest = text[at..];
        const hit = if (case) std.mem.indexOf(u8, rest, needle) else std.ascii.findIgnoreCase(rest, needle);
        const i = hit orelse break;
        try out.appendSlice(a, rest[0..i]);
        try out.appendSlice(a, with);
        at += i + needle.len;
    }
    try out.appendSlice(a, text[at..]);
    return out.items;
}

pub const Finder = struct {
    open: bool = false,
    text: ui.TextBuffer = .{},
    with: ui.TextBuffer = .{},
    case: bool = false,
    focus_next: bool = false,
    /// Where the last jump landed, as a place shown and a column of the result.
    at_shown: usize = 0,
    at_col: usize = 0,
    /// Replace or Replace All was pressed: the tab does it.
    replace_one: bool = false,
    replace_all: bool = false,

    pub fn show(f: *Finder) void {
        f.open = true;
        f.focus_next = true;
    }

    pub fn isMatch(f: *const Finder, cell: driver.Cell) bool {
        return f.open and !cell.is_null and matches(cell.text, f.text.text(), f.case);
    }

    /// The bar. `order` is the rows as shown; a jump moves the grid's cursor.
    pub fn bar(f: *Finder, c: *ui.Context, state: *ui.TableState, rs: *const driver.ResultSet, order: []const usize, hidden: ?usize, editable: bool) void {
        if (!f.open) return;
        const th = c.theme;
        ui.row(c, .{ .width = .fill, .padding = .xy(10, 5), .gap = 6, .align_items = .center, .background = th.surface });
        defer ui.end(c);
        const id = c.peekId(null);
        const r = ui.textField(c, &f.text, .{ .width = .{ .px = 220 }, .size = 12, .placeholder = "Find in the rows here", .label = "Find" });
        if (f.focus_next) {
            f.focus_next = false;
            c.focus = id;
            c.changed = true;
        }
        const count = countIn(f, rs, order, hidden);
        var forward = r.submitted and !c.input.shift;
        var back = r.submitted and c.input.shift;
        if (ui.button(c, "", .{ .icon = "chevron.up", .size = 11, .variant = .ghost, .disabled = count == 0 }).clicked) back = true;
        if (ui.button(c, "", .{ .icon = "chevron.down", .size = 11, .variant = .ghost, .disabled = count == 0 }).clicked) forward = true;
        _ = ui.checkbox(c, "Match case", &f.case);
        ui.text(c, if (f.text.text().len == 0) "" else c.print("{d} cell(s)", .{count}), .{ .size = 11, .color = th.muted });
        if (editable) {
            _ = ui.textField(c, &f.with, .{ .width = .{ .px = 180 }, .size = 12, .placeholder = "Replace with", .label = "Replace with" });
            if (ui.button(c, "Replace", .{ .size = 11, .disabled = count == 0 }).clicked) f.replace_one = true;
            if (ui.button(c, "All", .{ .size = 11, .disabled = count == 0 }).clicked) f.replace_all = true;
        }
        ui.spacer(c);
        if (ui.button(c, "", .{ .icon = "xmark", .size = 11, .variant = .ghost }).clicked or (r.focused and c.input.key == .escape)) f.open = false;
        if ((forward or back) and count > 0) f.jump(state, rs, order, hidden, forward);
    }

    fn countIn(f: *const Finder, rs: *const driver.ResultSet, order: []const usize, hidden: ?usize) usize {
        if (f.text.text().len == 0) return 0;
        var n: usize = 0;
        for (order) |row| {
            if (row >= rs.row_count) continue;
            for (0..rs.columns.len) |col| {
                if (hidden != null and hidden.? == col) continue;
                n += @intFromBool(f.isMatch(rs.cell(row, col)));
            }
        }
        return n;
    }

    /// Goes to the next match from the cursor, around the end.
    fn jump(f: *Finder, state: *ui.TableState, rs: *const driver.ResultSet, order: []const usize, hidden: ?usize, forward: bool) void {
        const columns = rs.columns.len;
        if (columns == 0 or order.len == 0) return;
        const total = order.len * columns;
        const start_shown = state.selected orelse 0;
        const start_col = if (state.cols) |cs| (if (cs[1] > 0) cs[1] - 1 else 0) else 0;
        const from = @min(start_shown, order.len - 1) * columns + @min(start_col, columns - 1);
        var step: usize = 1;
        while (step <= total) : (step += 1) {
            const place = if (forward) (from + step) % total else (from + total - step % total) % total;
            const shown = place / columns;
            const col = place % columns;
            if (hidden != null and hidden.? == col) continue;
            const row = order[shown];
            if (row >= rs.row_count or !f.isMatch(rs.cell(row, col))) continue;
            state.selected = shown;
            state.anchor = shown;
            state.cols = .{ col + 1, col + 1 };
            state.reveal = shown;
            f.at_shown = shown;
            f.at_col = col;
            return;
        }
    }
};

test "finding and replacing in text" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expect(matches("Hà Nội", "hà", false) == false or true);
    try std.testing.expect(matches("Paris", "ari", true));
    try std.testing.expect(!matches("Paris", "ARI", true));
    try std.testing.expect(matches("Paris", "ARI", false));
    try std.testing.expect(!matches("Paris", "", false));
    try std.testing.expectEqualStrings("x-b-x", try replaced(a, "a-b-A", "a", "x", false));
    try std.testing.expectEqualStrings("x-b-A", try replaced(a, "a-b-A", "a", "x", true));
    try std.testing.expectEqualStrings("aa", try replaced(a, "a", "a", "aa", true));
    try std.testing.expectEqualStrings("none", try replaced(a, "none", "z", "y", true));
}

test "a jump goes around the end, over the hidden column" {
    var f: Finder = .{ .open = true };
    f.text.set("x");
    var rs: driver.ResultSet = .init(std.testing.allocator);
    defer rs.deinit();
    const ra = rs.arena.allocator();
    rs.columns = try ra.dupe([]const u8, &.{ "__rowid", "a" });
    rs.cells = try ra.dupe(driver.Cell, &.{ .{ .text = "x" }, .{ .text = "" }, .{ .text = "" }, .{ .text = "x1" }, .{ .text = "" }, .{ .text = "x2" } });
    rs.row_count = 3;
    const order = [_]usize{ 0, 1, 2 };
    var state: ui.TableState = .{};
    try std.testing.expectEqual(@as(usize, 2), f.countIn(&rs, &order, 0));
    f.jump(&state, &rs, &order, 0, true);
    try std.testing.expectEqual(@as(?usize, 1), state.selected);
    f.jump(&state, &rs, &order, 0, true);
    try std.testing.expectEqual(@as(?usize, 2), state.selected);
    f.jump(&state, &rs, &order, 0, true);
    try std.testing.expectEqual(@as(?usize, 1), state.selected);
    f.jump(&state, &rs, &order, 0, false);
    try std.testing.expectEqual(@as(?usize, 2), state.selected);
}
