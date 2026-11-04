//! Choosing a foreign key's value from the rows of the table it points at.
const std = @import("std");
const ui = @import("myzig").ui;
const driver = @import("driver.zig");
const literal = @import("table_edit.zig").literal;
const Env = @import("env.zig").Env;

/// Rows a search shows at most.
const shown_rows = 200;

/// Reads the referenced rows matching `text`, in the engine's way of paging.
pub fn statement(a: std.mem.Allocator, d: driver.Dialect, table: []const u8, key: []const u8, columns: []const driver.ColumnInfo, text: []const u8, limit: usize) ![]const u8 {
    var where: std.ArrayList(u8) = .empty;
    const needle = std.mem.trim(u8, text, " ");
    if (needle.len > 0) {
        const pattern = try std.fmt.allocPrint(a, "%{s}%", .{needle});
        var n: usize = 0;
        for (columns) |col| {
            const lower = try std.ascii.allocLowerString(a, col.type_name);
            const is_text = std.mem.indexOf(u8, lower, "char") != null or std.mem.indexOf(u8, lower, "text") != null or std.mem.indexOf(u8, lower, "clob") != null;
            if (!is_text) continue;
            if (n > 0) try where.appendSlice(a, " OR ");
            try where.print(a, "{s} LIKE {s}", .{ try driver.quote(a, col.name, d.quote), try driver.quote(a, pattern, '\'') });
            n += 1;
        }
        const k = try driver.quote(a, key, d.quote);
        if (n == 0) {
            try where.print(a, "{s} = {s}", .{ k, literal(a, needle) });
        } else if (std.fmt.parseInt(i64, needle, 10)) |_| {
            try where.print(a, " OR {s} = {s}", .{ k, needle });
        } else |_| {}
    }
    const t = try driver.quote(a, table, d.quote);
    const filter = if (where.items.len > 0) try std.fmt.allocPrint(a, " WHERE {s}", .{where.items}) else "";
    return switch (d.paging) {
        .limit => std.fmt.allocPrint(a, "SELECT * FROM {s}{s} LIMIT {d}", .{ t, filter, limit }),
        .offset_fetch => std.fmt.allocPrint(a, "SELECT TOP {d} * FROM {s}{s}", .{ limit, t, filter }),
        .fetch_first => std.fmt.allocPrint(a, "SELECT * FROM {s}{s} FETCH FIRST {d} ROWS ONLY", .{ t, filter, limit }),
        .rownum => if (filter.len > 0)
            std.fmt.allocPrint(a, "SELECT * FROM {s} WHERE ROWNUM <= {d} AND ({s})", .{ t, limit, where.items })
        else
            std.fmt.allocPrint(a, "SELECT * FROM {s} WHERE ROWNUM <= {d}", .{ t, limit }),
    };
}

pub const Picker = struct {
    gpa: std.mem.Allocator,
    dialog: ui.OverlayState = .{},
    arena: std.heap.ArenaAllocator,
    table: []const u8 = "",
    key: []const u8 = "",
    /// The cell to fill.
    row: usize = 0,
    col: usize = 0,
    search: ui.TextBuffer = .{},
    info: []driver.ColumnInfo = &.{},
    rs: ?driver.ResultSet = null,
    state: ui.TableState = .{},
    err: []const u8 = "",

    pub fn init(gpa: std.mem.Allocator) Picker {
        return .{ .gpa = gpa, .arena = .init(gpa) };
    }

    pub fn deinit(p: *Picker) void {
        if (p.rs) |*r| r.deinit();
        p.arena.deinit();
    }

    /// Shows the rows of `table` for the cell of `row` and `col`.
    pub fn open(p: *Picker, env: *Env, table: []const u8, key: []const u8, row: usize, col: usize) void {
        _ = p.arena.reset(.retain_capacity);
        const a = p.arena.allocator();
        p.table = a.dupe(u8, table) catch return;
        p.key = a.dupe(u8, key) catch return;
        p.row = row;
        p.col = col;
        p.search.set("");
        p.info = env.conn.columns(a, table) catch &.{};
        p.read(env);
        p.dialog.show();
    }

    fn read(p: *Picker, env: *Env) void {
        if (p.rs) |*r| r.deinit();
        p.rs = null;
        p.state = .{};
        p.err = "";
        var arena: std.heap.ArenaAllocator = .init(p.gpa);
        defer arena.deinit();
        const sql = statement(arena.allocator(), env.conn.dialect, p.table, p.key, p.info, p.search.text(), shown_rows) catch return;
        p.rs = env.conn.run(p.gpa, sql, &.{}) catch {
            p.err = p.arena.allocator().dupe(u8, env.conn.lastError()) catch "";
            return;
        };
    }

    /// Returns the value chosen, while the result lasts.
    pub fn view(p: *Picker, c: *ui.Context, env: *Env) ?[]const u8 {
        const d = ui.dialog(c, &p.dialog, .{ .width = .{ .px = 720 } }) orelse return null;
        defer d.end();
        const th = c.theme;
        ui.text(c, c.print("Choose a Row of “{s}”", .{p.table}), .{ .size = 15, .weight = .bold });
        ui.row(c, .{ .width = .fill, .gap = 8 });
        const f = ui.textField(c, &p.search, .{ .width = .fill, .size = 13, .placeholder = "Search the text columns, or an id", .label = "Search" });
        if (f.submitted or ui.button(c, "Search", .{ .size = 12 }).clicked) p.read(env);
        ui.end(c);
        if (p.err.len > 0) ui.text(c, p.err, .{ .size = 12, .color = th.danger, .wrap = true, .mono = true });
        var picked: ?[]const u8 = null;
        const rs = if (p.rs) |*r| r else null;
        const key_col = if (rs) |r| r.columnIndex(p.key) else null;
        if (rs) |r| {
            const columns = c.alloc().alloc(ui.TableColumn, r.columns.len) catch return null;
            for (columns, r.columns) |*col, name| col.* = .{ .title = name, .width = 150 };
            ui.row(c, .{ .width = .fill, .height = .{ .px = 340 }, .scroll = true });
            var table = ui.table(c, &p.state, columns, r.row_count, .{ .width = .{ .px = 150 * @as(f32, @floatFromInt(r.columns.len)) }, .row_height = 26 });
            while (table.next()) |row| while (table.cell()) |col| {
                const cell = r.cell(row, col);
                ui.text(c, if (cell.is_null) "NULL" else @import("grid.zig").preview(cell.text), .{ .size = 12, .mono = true, .color = if (cell.is_null) th.muted else table.textColor() });
            };
            const res = table.end();
            ui.end(c);
            if (res.submitted) picked = p.chosen(r, key_col);
        }
        ui.row(c, .{ .width = .fill, .gap = 8, .align_items = .center });
        defer ui.end(c);
        if (rs) |r| ui.textf(c, .{ .size = 12, .color = th.muted }, "{d} row(s), at most {d}", .{ r.row_count, shown_rows });
        ui.spacer(c);
        if (ui.button(c, "Cancel", .{}).clicked) p.dialog.close();
        if (ui.button(c, "Use This Row", .{ .variant = .primary, .disabled = rs == null or p.state.selected == null or key_col == null }).clicked) picked = p.chosen(rs.?, key_col);
        if (picked != null) p.dialog.close();
        return picked;
    }

    fn chosen(p: *const Picker, r: *const driver.ResultSet, key_col: ?usize) ?[]const u8 {
        const col = key_col orelse return null;
        const row = p.state.selected orelse return null;
        if (row >= r.row_count or r.cell(row, col).is_null) return null;
        return r.cell(row, col).text;
    }
};

test "a search looks in the text columns" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cols = [_]driver.ColumnInfo{
        .{ .name = "id", .type_name = "INTEGER", .not_null = true, .default = null, .primary_key = true },
        .{ .name = "name", .type_name = "TEXT", .not_null = false, .default = null, .primary_key = false },
    };
    try std.testing.expectEqualStrings("SELECT * FROM \"p\" LIMIT 5", try statement(a, .{}, "p", "id", &cols, "", 5));
    try std.testing.expectEqualStrings("SELECT * FROM \"p\" WHERE \"name\" LIKE '%o''k%' LIMIT 5", try statement(a, .{}, "p", "id", &cols, "o'k", 5));
    try std.testing.expectEqualStrings("SELECT * FROM \"p\" WHERE \"name\" LIKE '%7%' OR \"id\" = 7 LIMIT 5", try statement(a, .{}, "p", "id", &cols, "7", 5));
    try std.testing.expectEqualStrings("SELECT * FROM \"p\" WHERE ROWNUM <= 5 AND (\"name\" LIKE '%x%')", try statement(a, .{ .paging = .rownum }, "p", "id", &cols, "x", 5));
}
