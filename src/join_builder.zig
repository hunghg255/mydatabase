//! Building a SELECT from a table's foreign keys: its relations to tick, in
//! both directions, and a statement to open in a query tab.
const std = @import("std");
const ui = @import("myzig").ui;
const driver = @import("driver.zig");
const Env = @import("env.zig").Env;

/// A foreign key in or out of the base table.
pub const Relation = struct {
    table: []const u8,
    /// The column on the base table's side, and on the other's.
    base_column: []const u8,
    other_column: []const u8,
    /// The base table holds the key.
    outgoing: bool,
    on: bool = false,
};

pub const join_kinds = [_][]const u8{ "LEFT JOIN", "INNER JOIN" };

/// The SELECT of `base` with the relations ticked, up to `limit` rows.
pub fn statement(a: std.mem.Allocator, d: driver.Dialect, base: []const u8, relations: []const Relation, join: []const u8, limit: usize) ![]const u8 {
    var picks: std.ArrayList(u8) = .empty;
    try picks.appendSlice(a, "t0.*");
    var joins: std.ArrayList(u8) = .empty;
    var n: usize = 0;
    for (relations) |r| if (r.on) {
        n += 1;
        try picks.print(a, ",\n       t{d}.*", .{n});
        try joins.print(a, "\n{s} {s} t{d} ON t{d}.{s} = t0.{s}", .{ join, try driver.quote(a, r.table, d.quote), n, n, try driver.quote(a, r.other_column, d.quote), try driver.quote(a, r.base_column, d.quote) });
    };
    const table = try driver.quote(a, base, d.quote);
    return switch (d.paging) {
        .limit => std.fmt.allocPrint(a, "SELECT {s}\nFROM {s} t0{s}\nLIMIT {d};", .{ picks.items, table, joins.items, limit }),
        .offset_fetch => std.fmt.allocPrint(a, "SELECT TOP {d} {s}\nFROM {s} t0{s};", .{ limit, picks.items, table, joins.items }),
        .fetch_first => std.fmt.allocPrint(a, "SELECT {s}\nFROM {s} t0{s}\nFETCH FIRST {d} ROWS ONLY;", .{ picks.items, table, joins.items, limit }),
        .rownum => std.fmt.allocPrint(a, "SELECT {s}\nFROM {s} t0{s}\nWHERE ROWNUM <= {d};", .{ picks.items, table, joins.items, limit }),
    };
}

pub const Builder = struct {
    gpa: std.mem.Allocator,
    dialog: ui.OverlayState = .{},
    arena: std.heap.ArenaAllocator,
    base: []const u8 = "",
    relations: []Relation = &.{},
    kind: usize = 0,
    kind_box: ui.SelectState = .{},

    pub fn init(gpa: std.mem.Allocator) Builder {
        return .{ .gpa = gpa, .arena = .init(gpa) };
    }

    pub fn deinit(b: *Builder) void {
        b.arena.deinit();
    }

    /// Reads `table`'s keys and shows the dialog.
    pub fn open(b: *Builder, env: *Env, table: []const u8) void {
        _ = b.arena.reset(.retain_capacity);
        const a = b.arena.allocator();
        b.base = a.dupe(u8, table) catch return;
        var out: std.ArrayList(Relation) = .empty;
        for (env.conn.foreignKeys(a, table) catch &.{}) |fk| out.append(a, .{ .table = fk.ref_table, .base_column = fk.column, .other_column = fk.ref_column, .outgoing = true }) catch return;
        for (env.conn.referencing(a, table) catch &.{}) |r| out.append(a, .{ .table = r.table, .base_column = r.ref_column, .other_column = r.column, .outgoing = false }) catch return;
        b.relations = out.items;
        b.dialog.show();
    }

    /// Returns the statement to open, when asked.
    pub fn view(b: *Builder, c: *ui.Context, env: *Env) ?[]const u8 {
        const d = ui.dialog(c, &b.dialog, .{ .width = .{ .px = 560 } }) orelse return null;
        defer d.end();
        const th = c.theme;
        ui.text(c, c.print("Join from “{s}”", .{b.base}), .{ .size = 15, .weight = .bold });
        if (b.relations.len == 0) {
            ui.text(c, "This table has no foreign keys, and none point at it.", .{ .size = 13, .color = th.muted, .wrap = true });
        } else {
            ui.text(c, "Choose what to join. Each key column is a relation of its own, so tick all the columns of a key made of several, then check the ON in the editor.", .{ .size = 12, .color = th.muted, .wrap = true });
            ui.scroll(c, .{ .width = .fill, .max_height = 320, .gap = 4 });
            for (b.relations, 0..) |*r, i| {
                ui.keyed(c, i);
                _ = ui.checkbox(c, c.print("{s}  ({s} {s} {s})", .{ r.table, r.base_column, if (r.outgoing) "→" else "←", r.other_column }), &r.on);
            }
            ui.end(c);
        }
        var result: ?[]const u8 = null;
        ui.row(c, .{ .width = .fill, .gap = 8, .align_items = .center });
        defer ui.end(c);
        _ = ui.select(c, &b.kind, &join_kinds, &b.kind_box, .{ .width = .{ .px = 140 }, .size = 12 });
        ui.spacer(c);
        if (ui.button(c, "Cancel", .{}).clicked) b.dialog.close();
        var any = false;
        for (b.relations) |r| any = any or r.on;
        if (ui.button(c, "Open in a Query Tab", .{ .variant = .primary, .disabled = !any }).clicked) {
            result = statement(c.alloc(), env.conn.dialect, b.base, b.relations, join_kinds[@min(b.kind, join_kinds.len - 1)], env.store.prefs.rows_per_page) catch null;
            b.dialog.close();
        }
        return result;
    }
};

test "joins are written for the engine" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const rels = [_]Relation{
        .{ .table = "customers", .base_column = "customer_id", .other_column = "id", .outgoing = true, .on = true },
        .{ .table = "skipped", .base_column = "x", .other_column = "y", .outgoing = true },
        .{ .table = "items", .base_column = "id", .other_column = "order_id", .outgoing = false, .on = true },
    };
    try std.testing.expectEqualStrings(
        "SELECT t0.*,\n       t1.*,\n       t2.*\nFROM \"orders\" t0\nLEFT JOIN \"customers\" t1 ON t1.\"id\" = t0.\"customer_id\"\nLEFT JOIN \"items\" t2 ON t2.\"order_id\" = t0.\"id\"\nLIMIT 50;",
        try statement(a, .{}, "orders", &rels, "LEFT JOIN", 50),
    );
    const top = try statement(a, .{ .paging = .offset_fetch, .quote = '[' }, "o", rels[0..1], "INNER JOIN", 5);
    try std.testing.expect(std.mem.startsWith(u8, top, "SELECT TOP 5 t0.*"));
    try std.testing.expect(std.mem.endsWith(u8, try statement(a, .{ .paging = .rownum }, "o", rels[0..1], "LEFT JOIN", 5), "WHERE ROWNUM <= 5;"));
}

test "the statement runs" {
    const gpa = std.testing.allocator;
    var msg: []const u8 = "";
    const conn = @import("sqlite_driver.zig").SqliteConn.open(gpa, ":memory:", false, &msg) catch return error.SkipZigTest;
    defer conn.close();
    for ([_][]const u8{
        "CREATE TABLE p (id INTEGER PRIMARY KEY, name TEXT)",
        "CREATE TABLE k (id INTEGER PRIMARY KEY, p_id INTEGER REFERENCES p(id))",
        "INSERT INTO p VALUES (1, 'a')",
        "INSERT INTO k VALUES (7, 1)",
    }) |sql| {
        var r = try conn.run(gpa, sql, &.{});
        r.deinit();
    }
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const fk = (try conn.foreignKeys(a, "k"))[0];
    const rels = [_]Relation{.{ .table = fk.ref_table, .base_column = fk.column, .other_column = fk.ref_column, .outgoing = true, .on = true }};
    var rs = try conn.run(gpa, try statement(a, conn.dialect, "k", &rels, "INNER JOIN", 10), &.{});
    defer rs.deinit();
    try std.testing.expectEqual(@as(usize, 1), rs.row_count);
    try std.testing.expectEqualStrings("a", rs.cell(0, rs.columnIndex("name").?).text);
}
