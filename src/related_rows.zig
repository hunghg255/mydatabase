//! Related Rows: from one row of a table, the rows its foreign keys point to
//! and the tables whose foreign keys point at it, each a click from a tab
//! filtered to them. A composite key shows one line per column, and each
//! line filters by that column alone.
const std = @import("std");
const ui = @import("myzig").ui;
const driver = @import("driver.zig");
const TableTab = @import("table_tab.zig").TableTab;

/// The filter for rows whose `column` holds `cell`'s value.
pub fn whereFor(a: std.mem.Allocator, conn: driver.Conn, column: []const u8, cell: driver.Cell) ![]const u8 {
    return std.fmt.allocPrint(a, "{s} = {s}", .{ try conn.quoteIdent(a, column), try driver.literal(a, conn.dialect, cell.text) });
}

pub const Related = struct {
    dialog: ui.OverlayState = .{},
    row: usize = 0,
    arena: ?std.heap.ArenaAllocator = null,
    /// Tables whose foreign keys point here; null until read.
    incoming: ?[]const driver.Reference = null,

    pub fn deinit(r: *Related) void {
        if (r.arena) |*a| a.deinit();
    }

    pub fn open(r: *Related, row: usize) void {
        r.row = row;
        r.dialog.show();
    }

    /// Who references `t`'s table, read once.
    fn references(r: *Related, t: *TableTab) []const driver.Reference {
        if (r.incoming) |known| return known;
        if (r.arena == null) r.arena = .init(t.env.gpa);
        const found = t.env.conn.referencing(r.arena.?.allocator(), t.name) catch &.{};
        r.incoming = found;
        return found;
    }

    /// One line: its table and how it connects; true when clicked.
    fn line(c: *ui.Context, key: usize, table: []const u8, how: []const u8) bool {
        const th = c.theme;
        ui.keyed(c, key);
        const it = ui.pressable(c, .{ .direction = .row, .width = .fill, .padding = .xy(10, 7), .gap = 8, .radius = 6, .align_items = .center }, th.surface_hover);
        ui.icon(c, "square.grid.3x3", .{ .size = 13, .color = th.accent });
        ui.text(c, table, .{ .size = 13, .weight = .medium });
        ui.text(c, how, .{ .size = 12, .mono = true, .color = th.muted });
        ui.spacer(c);
        ui.icon(c, "arrow.right.square", .{ .size = 13, .color = th.muted });
        ui.end(c);
        return it.clicked;
    }

    pub fn view(r: *Related, c: *ui.Context, t: *TableTab) void {
        const d = ui.dialog(c, &r.dialog, .{ .width = .{ .px = 620 } }) orelse return;
        defer d.end();
        const th = c.theme;
        const rs = if (t.rs) |*x| x else return;
        if (r.row >= rs.row_count) {
            r.dialog.close();
            return;
        }
        const a = c.alloc();
        const conn = t.env.conn;
        ui.text(c, c.print("Rows Related to This Row of {s}", .{t.name}), .{ .size = 15, .weight = .bold });
        var target: ?struct { table: []const u8, where: []const u8 } = null;
        var hidden_by_mask = false;
        var lines: usize = 0;
        ui.scroll(c, .{ .width = .fill, .max_height = @max(180, c.size.h - 220), .gap = 2 });

        ui.text(c, "This row points to", .{ .size = 11, .weight = .semibold, .color = th.muted });
        for (t.foreign, 0..) |fk, i| {
            const col = rs.columnIndex(fk.column) orelse continue;
            if (rs.isMasked(col)) {
                hidden_by_mask = true;
                continue;
            }
            const cell = rs.cell(r.row, col);
            if (cell.is_null) continue;
            lines += 1;
            if (line(c, i, fk.ref_table, c.print("{s} = {s}", .{ fk.ref_column, cell.text }))) {
                target = .{ .table = fk.ref_table, .where = whereFor(a, conn, fk.ref_column, cell) catch return };
            }
        }
        if (lines == 0) ui.text(c, "Nothing: no foreign key of this row has a value.", .{ .size = 12, .color = th.muted });

        var incoming: usize = 0;
        ui.text(c, "Points to this row", .{ .size = 11, .weight = .semibold, .color = th.muted });
        for (r.references(t), 0..) |ref, i| {
            const col = rs.columnIndex(ref.ref_column) orelse continue;
            if (rs.isMasked(col)) {
                hidden_by_mask = true;
                continue;
            }
            const cell = rs.cell(r.row, col);
            if (cell.is_null) continue;
            incoming += 1;
            if (line(c, 1000 + i, ref.table, c.print("{s} = {s}", .{ ref.column, cell.text }))) {
                target = .{ .table = ref.table, .where = whereFor(a, conn, ref.column, cell) catch return };
            }
        }
        if (incoming == 0) ui.text(c, "Nothing: no foreign key in this schema points at this table.", .{ .size = 12, .color = th.muted });
        ui.end(c);
        if (hidden_by_mask) ui.text(c, "Masked columns aren't followed: their values can't find rows.", .{ .size = 11, .color = th.warning });
        ui.text(c, "This follows the foreign keys the database declares. Tables linked only by convention don't show.", .{ .size = 11, .color = th.muted, .wrap = true });
        ui.row(c, .{ .width = .fill, .justify = .end });
        if (ui.button(c, "Close", .{ .size = 12 }).clicked) r.dialog.close();
        ui.end(c);
        if (target) |to| {
            r.dialog.close();
            t.env.openTable(to.table, to.where);
        }
    }
};

test "the filter holds a literal of the value" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const conn: driver.Conn = .{ .ptr = undefined, .vtable = undefined, .dialect = .{ .quote = '`', .backslash_escapes = true } };
    try std.testing.expectEqualStrings("`a``b` = 'o''k\\\\'", try whereFor(a, conn, "a`b", .{ .text = "o'k\\" }));
}

test "who references a table, on SQLite" {
    const gpa = std.testing.allocator;
    var msg: []const u8 = "";
    const conn = @import("sqlite_driver.zig").SqliteConn.open(gpa, ":memory:", false, &msg) catch return error.SkipZigTest;
    defer conn.close();
    for ([_][]const u8{
        "CREATE TABLE parent (id INTEGER PRIMARY KEY, code TEXT UNIQUE)",
        "CREATE TABLE child (id INTEGER PRIMARY KEY, parent_id INTEGER REFERENCES parent)",
        "CREATE TABLE other (id INTEGER PRIMARY KEY, parent_code TEXT REFERENCES parent(code))",
        "CREATE TABLE lonely (id INTEGER PRIMARY KEY)",
    }) |sql| {
        var r = try conn.run(gpa, sql, &.{});
        r.deinit();
    }
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const refs = try conn.referencing(arena.allocator(), "parent");
    try std.testing.expectEqual(@as(usize, 2), refs.len);
    try std.testing.expectEqualStrings("child", refs[0].table);
    try std.testing.expectEqualStrings("parent_id", refs[0].column);
    try std.testing.expectEqualStrings("id", refs[0].ref_column);
    try std.testing.expectEqualStrings("other", refs[1].table);
    try std.testing.expectEqualStrings("code", refs[1].ref_column);
    try std.testing.expectEqual(@as(usize, 0), (try conn.referencing(arena.allocator(), "lonely")).len);
}
