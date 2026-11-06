//! CSV import into an existing table: the file's columns mapped onto the
//! table's (by header name at first), its rows inserted in one transaction.
const std = @import("std");
const myzig = @import("myzig");
const ui = myzig.ui;
const driver = @import("driver.zig");
const data_file = @import("data_file.zig");
const Env = @import("env.zig").Env;

const max_columns = 64;
const max_bytes = 64 << 20;

pub const Importer = struct {
    gpa: std.mem.Allocator,
    dialog: ui.OverlayState = .{},
    arena: std.heap.ArenaAllocator,
    table: []const u8 = "",
    path: []const u8 = "",
    rows: [][][]const u8 = &.{},
    columns: []driver.ColumnInfo = &.{},
    /// For each CSV column, the table column it fills (0: skip, i + 1:
    /// column i).
    mapping: [max_columns]usize = @splat(0),
    boxes: [max_columns]ui.SelectState = @splat(.{}),
    header: bool = true,
    empty_is_null: bool = true,
    choices: [][]const u8 = &.{},
    preview: ui.TableState = .{},

    pub fn init(gpa: std.mem.Allocator) Importer {
        return .{ .gpa = gpa, .arena = .init(gpa) };
    }

    pub fn deinit(im: *Importer) void {
        im.arena.deinit();
    }

    /// Asks for a file and reads it, then shows the mapping.
    pub fn start(im: *Importer, env: *Env, table: []const u8) void {
        _ = im.arena.reset(.retain_capacity);
        const a = im.arena.allocator();
        const paths = (myzig.dialog.open(a, .{ .title = "Import Data", .extensions = &data_file.extensions }) catch null) orelse return;
        if (paths.len == 0) return;
        im.load(env, table, paths[0]);
    }

    /// Reads the CSV file at `path` for `table` (also for tests).
    pub fn load(im: *Importer, env: *Env, table: []const u8, path: []const u8) void {
        const a = im.arena.allocator();
        im.table = a.dupe(u8, table) catch return;
        im.path = a.dupe(u8, path) catch return;
        const bytes = std.Io.Dir.cwd().readFileAlloc(env.io, path, a, .limited(max_bytes)) catch |e| {
            _ = env.toasts.add(.{ .title = "Couldn't read the file", .description = @errorName(e), .kind = .@"error" });
            return;
        };
        im.rows = data_file.parse(a, path, bytes) catch |e| {
            _ = env.toasts.add(.{ .title = "Couldn't read the rows in this file", .description = @errorName(e), .kind = .@"error", .timeout = 8 });
            return;
        };
        im.header = true;
        im.columns = env.conn.columns(a, table) catch {
            env.fail("Couldn't read the table's columns");
            return;
        };
        im.choices = a.alloc([]const u8, im.columns.len + 1) catch return;
        im.choices[0] = "— skip —";
        for (im.columns, 1..) |col, i| im.choices[i] = col.name;
        // Match the header's names to the table's columns.
        im.mapping = @splat(0);
        if (im.rows.len > 0) for (im.rows[0][0..@min(im.rows[0].len, max_columns)], 0..) |name, i| {
            const trimmed = std.mem.trim(u8, name, " ");
            for (im.columns, 1..) |col, ci| if (std.ascii.eqlIgnoreCase(col.name, trimmed)) {
                im.mapping[i] = ci;
            };
        };
        // No header names matched: map by position.
        var any = false;
        for (im.mapping) |m| any = any or m != 0;
        if (!any and im.rows.len > 0) {
            im.header = false;
            for (0..@min(im.rows[0].len, im.columns.len, max_columns)) |i| im.mapping[i] = i + 1;
        }
        im.dialog.show();
    }

    fn csvColumns(im: *const Importer) usize {
        return if (im.rows.len > 0) @min(im.rows[0].len, max_columns) else 0;
    }

    pub fn view(im: *Importer, c: *ui.Context, env: *Env) bool {
        const th = c.theme;
        var imported = false;
        const d = ui.dialog(c, &im.dialog, .{ .width = .{ .px = 640 } }) orelse return false;
        defer d.end();
        ui.text(c, c.print("Import into “{s}”", .{im.table}), .{ .size = 16, .weight = .bold });
        ui.text(c, im.path, .{ .size = 11, .color = th.muted });
        const data_rows = if (im.header and im.rows.len > 0) im.rows.len - 1 else im.rows.len;
        ui.row(c, .{ .gap = 16 });
        _ = ui.checkbox(c, "First line is column names", &im.header);
        _ = ui.checkbox(c, "Empty fields are NULL", &im.empty_is_null);
        ui.end(c);
        ui.text(c, "Columns", .{ .size = 13, .weight = .semibold });
        ui.scroll(c, .{ .width = .fill, .max_height = 220, .gap = 4 });
        for (0..im.csvColumns()) |i| {
            ui.keyed(c, i);
            ui.row(c, .{ .width = .fill, .gap = 8, .align_items = .center });
            const name = if (im.header) im.rows[0][i] else c.print("Column {d}", .{i + 1});
            const sample = if (im.rows.len > @intFromBool(im.header) and i < im.rows[@intFromBool(im.header)].len) im.rows[@intFromBool(im.header)][i] else "";
            ui.column(c, .{ .width = .{ .px = 260 } });
            ui.text(c, name, .{ .size = 13, .weight = .medium });
            ui.text(c, @import("grid.zig").preview(sample), .{ .size = 11, .color = th.muted, .mono = true });
            ui.end(c);
            ui.icon(c, "arrow.right", .{ .size = 12, .color = th.muted });
            _ = ui.select(c, &im.mapping[i], im.choices, &im.boxes[i], .{ .width = .fill, .size = 13 });
            ui.end(c);
        }
        ui.end(c);
        ui.textf(c, .{ .size = 12, .color = th.muted }, "{d} rows to insert in one transaction.", .{data_rows});
        ui.row(c, .{ .width = .fill, .gap = 8, .justify = .end });
        defer ui.end(c);
        if (ui.button(c, "Cancel", .{}).clicked) im.dialog.close();
        if (ui.button(c, "Import", .{ .variant = .primary, .disabled = data_rows == 0 }).clicked) {
            if (env.saved.level() == .read_only) {
                _ = env.toasts.add(.{ .title = "Read-only connection", .kind = .@"error" });
            } else if (im.run(env)) |n| {
                _ = env.toasts.add(.{ .title = c.print("Imported {d} rows", .{n}), .kind = .success });
                im.dialog.close();
                imported = true;
            }
        }
        return imported;
    }

    /// Inserts the rows; returns how many, or null after an error (rolled back).
    pub fn run(im: *Importer, env: *Env) ?usize {
        var arena: std.heap.ArenaAllocator = .init(env.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        var names: std.ArrayList(u8) = .empty;
        var marks: std.ArrayList(u8) = .empty;
        var used: std.ArrayList(usize) = .empty;
        for (0..im.csvColumns()) |i| if (im.mapping[i] != 0) {
            if (used.items.len > 0) {
                names.appendSlice(a, ", ") catch return null;
                marks.appendSlice(a, ", ") catch return null;
            }
            names.appendSlice(a, env.conn.quoteIdent(a, im.columns[im.mapping[i] - 1].name) catch return null) catch return null;
            marks.appendSlice(a, env.conn.placeholder(a, used.items.len + 1) catch return null) catch return null;
            used.append(a, i) catch return null;
        };
        if (used.items.len == 0) {
            _ = env.toasts.add(.{ .title = "Choose at least one column", .kind = .@"error" });
            return null;
        }
        const sql = std.fmt.allocPrint(a, "INSERT INTO {s} ({s}) VALUES ({s})", .{ env.conn.quoteIdent(a, im.table) catch return null, names.items, marks.items }) catch return null;
        env.stopCounts();
        if (!env.exec("BEGIN", &.{})) {
            env.fail("Couldn't start a transaction");
            return null;
        }
        const params = a.alloc(driver.Param, used.items.len) catch return null;
        var n: usize = 0;
        const first_row: usize = @intFromBool(im.header);
        for (im.rows[@min(first_row, im.rows.len)..], first_row..) |row, line| {
            if (row.len == 1 and row[0].len == 0) continue; // a blank line
            for (used.items, params) |col, *p| {
                const v = if (col < row.len) row[col] else "";
                p.* = if (v.len == 0 and im.empty_is_null) .null else .{ .text = v };
            }
            var r = env.conn.run(env.gpa, sql, params) catch {
                _ = env.toasts.add(.{ .title = std.fmt.allocPrint(a, "Line {d} failed; nothing imported", .{line + 1}) catch "Import failed", .description = env.conn.lastError(), .kind = .@"error", .timeout = 10 });
                _ = env.exec("ROLLBACK", &.{});
                return null;
            };
            r.deinit();
            n += 1;
        }
        if (!env.exec("COMMIT", &.{})) {
            env.fail("Couldn't commit");
            _ = env.exec("ROLLBACK", &.{});
            return null;
        }
        env.store.record(.{ .sql = sql, .connection = env.name, .at_ms = env.wallMs(), .ok = true });
        return n;
    }
};

test "import a CSV file into a table" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var msg: []const u8 = "";
    const conn = @import("sqlite_driver.zig").SqliteConn.open(gpa, ":memory:", false, &msg) catch return error.SkipZigTest;
    defer conn.close();
    var store: @import("store.zig").Store = .init(gpa, io, null);
    defer store.deinit();
    var toasts: ui.Toasts = .{};
    var env: Env = .{ .gpa = gpa, .io = io, .conn = conn, .store = &store, .toasts = &toasts, .name = "test" };
    try std.testing.expect(env.exec("CREATE TABLE people (id INTEGER PRIMARY KEY, name TEXT, city TEXT)", &.{}));

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "p.csv", .data = "Name,City\nAda,London\n\"Hopper, G\",\n" });
    const path = try tmp.dir.realPathFileAlloc(io, "p.csv", gpa);
    defer gpa.free(path);

    var im: Importer = .init(gpa);
    defer im.deinit();
    im.load(&env, "people", path);
    try std.testing.expect(im.header);
    try std.testing.expectEqual(@as(usize, 2), im.mapping[0]); // Name -> name
    try std.testing.expectEqual(@as(?usize, 2), im.run(&env));
    var rs = try conn.run(gpa, "SELECT name, city FROM people ORDER BY id", &.{});
    defer rs.deinit();
    try std.testing.expectEqualStrings("Hopper, G", rs.cell(1, 0).text);
    try std.testing.expect(rs.cell(1, 1).is_null);
}
