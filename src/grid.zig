//! The data grid: a result set in a virtualized, sortable, resizable
//! table with row numbers, cells chosen as a spreadsheet's, a context menu
//! per cell and copying as tab-separated text.
const std = @import("std");
const ui = @import("myzig").ui;
const driver = @import("driver.zig");
const formats = @import("formats.zig");
const summary_mod = @import("grid_summary.zig");
const cell_view = @import("cell_view.zig");
const Finder = @import("grid_find.zig").Finder;
const marks = @import("grid_marks.zig");

pub const CellAction = enum {
    copy_value,
    copy_row,
    copy_insert,
    /// Edit in a dialog (long or multi-line values).
    edit,
    /// The inline editor's text (`Grid.edit_buf`) for the cell.
    commit,
    set_null,
    set_empty,
    set_default,
    set_uuid,
    /// Choose a foreign key's value from the table it points at.
    pick_key,
    delete_row,
    duplicate_row,
    filter_value,
    /// Adds a condition on the cell's value to the filter there is.
    narrow,
    open_referenced,
    related_rows,
};

/// How a cell's value narrows the rows.
pub const NarrowOp = enum { eq, ne, gt, lt, is_null, not_null };

pub const Action = struct {
    kind: CellAction,
    narrow: NarrowOp = .eq,
    /// The row in the result set (not the order shown); rows past the
    /// result's are the overlay's new rows.
    row: usize,
    col: usize,
};

pub const RowState = enum { normal, deleted, inserted };

/// Pending changes drawn over the result: values, new rows, deleted rows.
pub const Overlay = struct {
    ctx: *anyopaque,
    /// New rows, after the result's.
    extra_rows: usize = 0,
    /// The pending value of a cell, or null for the result's.
    cell: *const fn (ctx: *anyopaque, row: usize, col: usize) ?driver.Cell,
    row_state: *const fn (ctx: *anyopaque, row: usize) RowState,
    /// Columns that point at another table (a foreign key).
    is_key: ?*const fn (ctx: *anyopaque, col: usize) bool = null,
};

pub const Options = struct {
    /// Columns of the result not shown (the row id).
    hidden: ?usize = null,
    /// The table's own rows: Edit, Set NULL and Delete in the menu.
    editable: bool = false,
    /// Sorting is the app's (ORDER BY) rather than the grid's.
    server_sort: bool = false,
    /// What the first row is numbered, for pages after the first.
    first_number: usize = 1,
    /// The table Copy as INSERT names.
    table: []const u8 = "table",
    quote: u8 = '"',
    overlay: ?Overlay = null,
    /// What the columns' comments say, shown over their headers.
    comments: []const driver.ColumnComment = &.{},
    /// What colors the rows of this table.
    highlights: []const marks.Rule = &.{},
};

pub const Result = struct {
    sorted: bool = false,
    action: ?Action = null,
    /// The table has the keyboard.
    focused: bool = false,
    /// A column's width changed (a drag or the keys).
    resized: bool = false,
};

/// A column as a layout keeps it: by name.
pub const ColumnLayout = struct {
    name: []const u8,
    width: f32,
    hidden: bool = false,
    display: cell_view.Display = .stored,
    /// The last of the columns kept in view when scrolling sideways.
    frozen: bool = false,
};

pub const Grid = struct {
    gpa: std.mem.Allocator,
    state: ui.TableState = .{},
    details: @import("row_details.zig").RowDetails,
    widths: std.ArrayList(f32) = .empty,
    /// The result's columns the user hid (parallel to its columns).
    hide: std.ArrayList(bool) = .empty,
    /// The order rows show in, when the grid sorts them itself.
    order: std.ArrayList(usize) = .empty,
    /// The result the widths and order were made for.
    shape: u64 = 0,
    sorted_for: ?ui.TableSort = null,
    pending: ?Action = null,
    /// A Copy As chosen in the menu, for the rows of `copy_row`.
    copy_as: ?formats.Format = null,
    copy_row: usize = 0,
    copy_col: usize = 0,
    menu_opts: Options = .{},
    /// The result's column names (for the menu), and a name to copy.
    view_columns: []const []const u8 = &.{},
    copy_name: ?[]const u8 = null,
    /// The cell being edited in place, and its text.
    editing: ?struct { row: usize, col: usize } = null,
    edit_buf: ui.TextBuffer = .{},
    edit_focus: bool = false,
    /// Frames left to bring the edited cell into view.
    edit_tries: u8 = 0,
    /// The table's id, to give it the keyboard back after an edit.
    table_id: u64 = 0,
    /// After an edit, the next cell (Tab) to edit.
    edit_next: ?struct { row: usize, col: usize } = null,
    /// The rows of the result last shown (new rows come after).
    result_rows: usize = 0,
    summary: summary_mod.Cache = .{},
    find: Finder = .{},
    /// How each column shows (parallel to the result's columns), and a choice
    /// from the menu to apply.
    display: std.ArrayList(cell_view.Display) = .empty,
    /// The layout changed from the menu: the tab keeps it.
    display_changed: bool = false,
    /// The table's last column kept in view when scrolling sideways.
    frozen: ?usize = null,
    frozen_menu: ui.Menu = .{},
    /// Columns sorted by after the header's.
    then_sort: std.ArrayList(marks.SortKey) = .empty,
    /// The grid's own order must be made again.
    order_stale: bool = false,
    /// The extra columns changed: the rows come in another order.
    keys_changed: bool = false,

    pub fn init(gpa: std.mem.Allocator) Grid {
        return .{ .gpa = gpa, .details = .{ .gpa = gpa } };
    }

    pub fn deinit(g: *Grid) void {
        g.widths.deinit(g.gpa);
        g.hide.deinit(g.gpa);
        g.order.deinit(g.gpa);
        g.display.deinit(g.gpa);
        g.then_sort.deinit(g.gpa);
        g.details.deinit();
    }

    /// Forgets the widths and the choice, for a result of another query.
    pub fn reset(g: *Grid) void {
        g.shape = 0;
        g.state.selected = null;
        g.state.anchor = null;
        g.state.cols = null;
        g.frozen = null;
        g.then_sort.clearRetainingCapacity();
    }

    /// Keeps the columns up to the table's `col` in view.
    pub fn setFrozen(g: *Grid, col: ?usize) void {
        g.frozen = col;
        g.display_changed = true;
    }

    /// Sorts by the table's `col` after the columns there are.
    pub fn addSortKey(g: *Grid, col: usize, descending: bool) void {
        for (g.then_sort.items) |*k| if (k.column == col) {
            k.descending = descending;
            g.keys_changed = true;
            return;
        };
        if (g.then_sort.items.len >= marks.max_sort_keys) return;
        g.then_sort.append(g.gpa, .{ .column = col, .descending = descending }) catch return;
        g.keys_changed = true;
    }

    pub fn clearSortKeys(g: *Grid) void {
        g.then_sort.clearRetainingCapacity();
        g.keys_changed = true;
    }

    fn shapeOf(rs: *const driver.ResultSet) u64 {
        var h: std.hash.Wyhash = .init(rs.columns.len);
        for (rs.columns) |name| h.update(name);
        return h.final();
    }

    pub fn fit(g: *Grid, rs: *const driver.ResultSet) void {
        const shape = shapeOf(rs);
        if (shape != g.shape or g.widths.items.len != rs.columns.len + 1) {
            g.shape = shape;
            g.widths.resize(g.gpa, rs.columns.len + 1) catch @panic("OOM");
            g.widths.items[0] = numberWidth(rs.row_count);
            for (rs.columns, 0..) |name, col| {
                var chars: usize = name.len + 3;
                for (0..@min(rs.row_count, 60)) |row| chars = @max(chars, @min(rs.cell(row, col).text.len, 48));
                const w: f32 = @floatFromInt(chars);
                g.widths.items[col + 1] = std.math.clamp(w * 7.6 + 20, 70, 380);
            }
            g.sorted_for = null;
            g.hide.resize(g.gpa, rs.columns.len) catch @panic("OOM");
            @memset(g.hide.items, false);
            g.display.resize(g.gpa, rs.columns.len) catch @panic("OOM");
            @memset(g.display.items, .stored);
        }
        g.widths.items[0] = @max(g.widths.items[0], numberWidth(rs.row_count));
    }

    /// Gives the columns their kept widths and hidden state, by name.
    pub fn applyLayout(g: *Grid, rs: *const driver.ResultSet, kept: []const ColumnLayout) void {
        g.fit(rs);
        for (kept) |l| if (rs.columnIndex(l.name)) |col| {
            if (l.width > 0) g.widths.items[col + 1] = l.width;
            g.hide.items[col] = l.hidden;
            g.display.items[col] = l.display;
            if (l.frozen) g.frozen = col + 1;
        };
    }

    /// The columns' widths and hidden state, to keep (names `a` owns).
    pub fn layout(g: *const Grid, a: std.mem.Allocator, rs: *const driver.ResultSet) []ColumnLayout {
        if (g.widths.items.len != rs.columns.len + 1) return &.{};
        const out = a.alloc(ColumnLayout, rs.columns.len) catch return &.{};
        for (out, rs.columns, 0..) |*o, name, col| o.* = .{
            .name = a.dupe(u8, name) catch name,
            .width = g.widths.items[col + 1],
            .hidden = col < g.hide.items.len and g.hide.items[col],
            .display = if (col < g.display.items.len) g.display.items[col] else .stored,
            .frozen = g.frozen != null and g.frozen.? == col + 1,
        };
        return out;
    }

    /// The column menu's state: whether a column shows.
    pub fn isShown(g: *const Grid, col: usize) bool {
        return !(col < g.hide.items.len and g.hide.items[col]);
    }

    fn numberWidth(rows: usize) f32 {
        var digits: f32 = 1;
        var n = rows;
        while (n >= 10) : (n /= 10) digits += 1;
        return @max(44, digits * 8 + 22);
    }

    fn sortRows(g: *Grid, rs: *const driver.ResultSet, server: bool, extra: usize) void {
        const want = if (server) null else g.state.sort;
        if (g.order.items.len == rs.row_count + extra and std.meta.eql(want, g.sorted_for) and !g.order_stale) return;
        g.order_stale = false;
        g.order.resize(g.gpa, rs.row_count + extra) catch @panic("OOM");
        // New rows show first, newest on top, then the result's.
        for (g.order.items[0..extra], 0..) |*o, i| o.* = rs.row_count + extra - 1 - i;
        for (g.order.items[extra..], 0..) |*o, i| o.* = i;
        g.sorted_for = want;
        const sort = want orelse return;
        if (sort.column == 0 or sort.column > rs.columns.len) return;
        const Ctx = struct {
            rs: *const driver.ResultSet,
            col: usize,
            desc: bool,
            then: []const marks.SortKey,
            fn less(cx: @This(), a: usize, b: usize) bool {
                const o = compareCells(cx.rs.cell(a, cx.col), cx.rs.cell(b, cx.col));
                if (o != .eq) return if (cx.desc) o == .gt else o == .lt;
                for (cx.then) |k| {
                    if (k.column == 0 or k.column > cx.rs.columns.len) continue;
                    const t = compareCells(cx.rs.cell(a, k.column - 1), cx.rs.cell(b, k.column - 1));
                    if (t != .eq) return if (k.descending) t == .gt else t == .lt;
                }
                return a < b;
            }
        };
        std.mem.sort(usize, g.order.items[extra..], Ctx{ .rs = rs, .col = sort.column - 1, .desc = sort.descending, .then = g.then_sort.items }, Ctx.less);
    }

    /// The result set's column under the table's column `col` (0 is the
    /// row numbers).
    pub fn columnOf(col: usize) ?usize {
        return if (col == 0) null else col - 1;
    }

    pub fn view(g: *Grid, c: *ui.Context, rs: *const driver.ResultSet, opts: Options) Result {
        var result: Result = .{};
        g.fit(rs);
        g.result_rows = rs.row_count;
        const extra = if (opts.overlay) |o| o.extra_rows else 0;
        g.sortRows(rs, opts.server_sort, extra);
        const t = c.theme;
        const escape = c.input.key == .escape;

        const columns = c.alloc().alloc(ui.TableColumn, rs.columns.len + 1) catch @panic("OOM");
        columns[0] = .{ .title = "#", .row_header = true, .alignment = .end, .min_width = 36 };
        for (rs.columns, 1..) |name, i| columns[i] = .{
            .title = g.columnTitle(c, rs, name, i),
            .tooltip = driver.commentOf(opts.comments, name),
            .sortable = true,
            .min_width = 50,
            .max_width = 1200,
            .hidden = (opts.hidden != null and opts.hidden.? == i - 1) or !g.isShown(i - 1),
        };
        var total: f32 = 2;
        for (columns, g.widths.items) |col, w| {
            if (!col.hidden) total += w;
        }

        g.pending = null;
        g.menu_opts = opts;
        g.view_columns = rs.columns;
        g.find.bar(c, &g.state, rs, g.order.items, opts.hidden, opts.editable);
        const sort_was = g.state.sort;
        // A row that scrolls sideways around a table as wide as its columns.
        const scroller = c.peekId(null);
        ui.row(c, .{ .width = .fill, .grow = 1, .height = .fill, .scroll = true, .align_items = .stretch });
        var table = ui.table(c, &g.state, columns, g.order.items.len, .{
            .width = .{ .px = total },
            .height = .fill,
            .row_height = 26,
            .header_height = 28,
            .cells = true,
            .column_widths = g.widths.items,
            .cell_menu = .{ .ctx = g, .build = @import("grid_menu.zig").build },
        });
        while (table.next()) |shown| {
            const row = g.order.items[shown];
            const state: RowState = if (opts.overlay) |o| o.row_state(o.ctx, row) else .normal;
            while (table.cell()) |col| {
                const box = c.node(table.cell_box);
                if (box.style.background == null) box.style.background = switch (state) {
                    .normal => null,
                    .deleted => t.danger.alpha(0.16),
                    .inserted => t.success.alpha(0.14),
                };
                if (col == 0) {
                    const label = switch (state) {
                        .inserted => "+",
                        .deleted => "-",
                        .normal => c.print("{d}", .{opts.first_number + shown -| extra}),
                    };
                    ui.text(c, label, .{ .size = 11, .color = t.muted, .mono = true });
                    continue;
                }
                const rcol = col - 1;
                if (g.editing) |e| if (e.row == row and e.col == rcol) {
                    // Tab takes the value and edits the next cell.
                    const tab = c.input.key == .tab and !c.input.shift;
                    if (tab) c.input.key = null;
                    const fid = c.peekId(null);
                    const f = ui.textField(c, &g.edit_buf, .{ .width = .fill, .size = 12, .bare = true, .label = rs.columns[rcol] });
                    if (g.edit_focus) {
                        g.edit_focus = false;
                        c.focus = fid;
                        c.changed = true;
                    } else if (escape and !f.focused) {
                        g.editing = null;
                        c.focus = g.table_id;
                        c.changed = true;
                    } else if (f.submitted or tab or !f.focused) {
                        g.pending = .{ .kind = .commit, .row = row, .col = rcol };
                        g.editing = null;
                        if (f.submitted or tab) c.focus = g.table_id;
                        if (tab) {
                            var next = rcol + 1;
                            if (opts.hidden) |h| if (next == h) {
                                next += 1;
                            };
                            if (next < rs.columns.len) g.edit_next = .{ .row = row, .col = next };
                            if (g.state.cols) |_| g.state.cols = .{ next + 1, next + 1 };
                        }
                        c.changed = true;
                    }
                    continue;
                };
                const pending = if (opts.overlay) |o| o.cell(o.ctx, row, rcol) else null;
                if (pending != null and state == .normal and box.style.background == null) box.style.background = t.warning.alpha(0.22);
                const cell = pending orelse (if (row < rs.row_count) rs.cell(row, rcol) else driver.Cell{ .text = "", .is_null = true });
                const key = if (opts.overlay) |o| (if (o.is_key) |f| f(o.ctx, rcol) else false) else false;
                if (box.style.background == null and row < rs.row_count) if (marks.colorOf(opts.highlights, rs, row, rcol)) |hex| {
                    box.style.background = ui.Color.hex(hex).alpha(0.25);
                };
                if (box.style.background == null and g.find.isMatch(cell)) box.style.background = t.warning.alpha(0.3);
                if (cell.is_null) {
                    ui.text(c, if (std.mem.eql(u8, cell.text, "DEFAULT")) "DEFAULT" else "NULL", .{ .size = 12, .italic = true, .color = t.muted.alpha(0.7), .mono = true });
                } else {
                    const fg = table.textColor();
                    const shown_as = if (rcol < g.display.items.len and !rs.isMasked(rcol)) g.display.items[rcol] else .stored;
                    ui.text(c, preview(cell_view.format(c.alloc(), shown_as, cell.text)), .{ .size = 12, .mono = true, .color = if (key and std.meta.eql(fg, t.text)) t.accent else fg });
                }
            }
        }
        g.table_id = table.id;
        const r = table.end();
        if (c.rects.get(scroller)) |box| @import("grid_frozen.zig").overlay(g, c, rs, opts, columns, c.scroll.get(scroller) orelse 0, box.h);
        ui.end(c);
        summary_mod.bar(g, c, rs, opts);
        if (g.edit_next) |n| if (g.pending == null or g.pending.?.kind != .commit) {
            g.edit_next = null;
            g.beginEdit(rs, opts, n.row, n.col);
            c.changed = true;
        };
        // The cell to edit wasn't built (out of view, or the view changed
        // height in this frame): show its row and build again.
        if (g.edit_focus and g.edit_tries > 0) if (g.editing) |e| {
            g.edit_tries -= 1;
            if (std.mem.indexOfScalar(usize, g.order.items, e.row)) |shown_at| {
                g.state.reveal = shown_at;
                c.changed = true;
            }
        };
        result.focused = r.focused;
        result.resized = r.resized;
        if (r.sorted) {
            // Shift adds the column to the sort; else it alone sorts.
            const clicked = g.state.sort;
            if (c.input.shift and sort_was != null and clicked != null and clicked.?.column != sort_was.?.column) {
                g.state.sort = sort_was;
                g.addSortKey(clicked.?.column, keyDirection(g, clicked.?.column));
            } else g.then_sort.clearRetainingCapacity();
            g.order_stale = true;
            result.sorted = true;
            c.changed = true;
        }
        if (g.keys_changed) {
            g.keys_changed = false;
            g.order_stale = true;
            result.sorted = true;
            c.changed = true;
        }
        if (r.submitted and g.editing == null) if (g.cursorCell()) |cell| {
            if (opts.editable) {
                g.beginEdit(rs, opts, cell.row, cell.col);
            } else result.action = .{ .kind = .copy_value, .row = cell.row, .col = cell.col };
        };
        if (r.focused and c.shortcut(.{ .key = 'c', .cmd = true })) @import("grid_menu.zig").copySelection(g, c, rs);
        if (r.focused and c.shortcut(.{ .key = 'i', .cmd = true })) if (g.state.selected) |shown| g.showDetails(shown, rs);
        if (r.focused and c.shortcut(.{ .key = 'f', .cmd = true })) g.find.show();
        if (g.details.view(c, rs, g.order.items, opts)) |change| g.pending = change;
        if (g.pending) |p| result.action = p;
        if (g.copy_name) |n| {
            g.copy_name = null;
            c.clipboard.write(c.clipboard.ctx, n);
        }
        if (g.copy_as) |f| {
            g.copy_as = null;
            g.copyAs(c, rs, opts, f);
        }
        return result;
    }

    /// A header's text: masked columns are marked, and extra sort columns say
    /// their place.
    fn columnTitle(g: *const Grid, c: *ui.Context, rs: *const driver.ResultSet, name: []const u8, i: usize) []const u8 {
        const shown = if (rs.isMasked(i - 1)) c.print("• {s}", .{name}) else name;
        for (g.then_sort.items, 0..) |k, n| if (k.column == i) return c.print("{s} {s}{d}", .{ shown, if (k.descending) "↓" else "↑", n + 2 });
        return shown;
    }

    /// Shift-clicking a column already sorted by turns it round.
    fn keyDirection(g: *const Grid, col: usize) bool {
        for (g.then_sort.items) |k| if (k.column == col) return !k.descending;
        return false;
    }

    /// The value a cell shows: its pending one, or the result's.
    pub fn cellAt(rs: *const driver.ResultSet, opts: Options, row: usize, col: usize) driver.Cell {
        if (opts.overlay) |o| if (o.cell(o.ctx, row, col)) |p| return p;
        return if (row < rs.row_count) rs.cell(row, col) else .{ .text = "", .is_null = true };
    }

    /// Edits a cell in place, or asks for a dialog when its value is long
    /// or of several lines.
    pub fn beginEdit(g: *Grid, rs: *const driver.ResultSet, opts: Options, row: usize, col: usize) void {
        const cell = cellAt(rs, opts, row, col);
        if (cell.text.len > 900 or std.mem.indexOfAny(u8, cell.text, "\r\n") != null) {
            g.pending = .{ .kind = .edit, .row = row, .col = col };
            return;
        }
        g.edit_buf.set(if (cell.is_null) "" else cell.text);
        g.editing = .{ .row = row, .col = col };
        g.edit_focus = true;
        g.edit_tries = 4;
    }

    /// The cell under the cursor, in the result's rows and columns.
    pub fn cursorCell(g: *const Grid) ?struct { row: usize, col: usize } {
        const shown = g.state.selected orelse return null;
        if (shown >= g.order.items.len) return null;
        const cols = g.state.cols orelse return null;
        const col = columnOf(cols[1]) orelse return null;
        return .{ .row = g.order.items[shown], .col = col };
    }

    fn showDetails(g: *Grid, shown: usize, rs: *const driver.ResultSet) void {
        if (shown < g.order.items.len and g.order.items[shown] < rs.row_count) g.details.open(shown);
    }

    /// The rows chosen (as the result's rows), or the one right-clicked
    /// when it is outside them.
    pub fn chosenRows(g: *const Grid, a: std.mem.Allocator, clicked: usize) []usize {
        const sel = g.state.selected orelse clicked;
        const anchor = g.state.anchor orelse sel;
        var lo = @min(sel, anchor);
        var hi = @max(sel, anchor);
        if (clicked < lo or clicked > hi) {
            lo = clicked;
            hi = clicked;
        }
        hi = @min(hi, g.order.items.len -| 1);
        var out: std.ArrayList(usize) = .empty;
        for (lo..hi + 1) |shown| {
            const row = g.order.items[shown];
            // New rows are not in the result yet.
            if (row < g.result_rows) out.append(a, row) catch break;
        }
        return out.items;
    }

    fn copyAs(g: *Grid, c: *ui.Context, rs: *const driver.ResultSet, opts: Options, f: formats.Format) void {
        if (g.order.items.len == 0) return;
        const rows = g.chosenRows(c.alloc(), g.copy_row);
        const text = formats.toOwned(c.alloc(), .{
            .rs = rs,
            .rows = rows,
            .skip = opts.hidden,
            .only = if (f == .in_list) g.copy_col else null,
            .table = opts.table,
            .quote = opts.quote,
        }, f) catch return;
        c.clipboard.write(c.clipboard.ctx, text);
    }
};

/// The first line of a value, cut to what a cell can show.
pub fn preview(s: []const u8) []const u8 {
    var end = std.mem.indexOfAny(u8, s, "\r\n") orelse s.len;
    if (end > 160) {
        end = 160;
        while (end > 0 and (s[end] & 0xC0) == 0x80) end -= 1;
    }
    return s[0..end];
}

/// NULLs first, then numbers by value, then text.
pub fn compareCells(a: driver.Cell, b: driver.Cell) std.math.Order {
    if (a.is_null or b.is_null) return std.math.order(@intFromBool(!a.is_null), @intFromBool(!b.is_null));
    const fa = std.fmt.parseFloat(f64, a.text) catch null;
    const fb = std.fmt.parseFloat(f64, b.text) catch null;
    if (fa != null and fb != null) return std.math.order(fa.?, fb.?);
    if (fa != null) return .lt;
    if (fb != null) return .gt;
    return std.mem.order(u8, a.text, b.text);
}

test "compareCells orders nulls, numbers, then text" {
    try std.testing.expectEqual(std.math.Order.lt, compareCells(.{ .text = "", .is_null = true }, .{ .text = "1" }));
    try std.testing.expectEqual(std.math.Order.lt, compareCells(.{ .text = "9" }, .{ .text = "10" }));
    try std.testing.expectEqual(std.math.Order.lt, compareCells(.{ .text = "10" }, .{ .text = "abc" }));
}

test "preview keeps the first line" {
    try std.testing.expectEqualStrings("one", preview("one\ntwo"));
}
