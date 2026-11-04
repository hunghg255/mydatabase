//! Made-up rows for a table: a script of INSERTs to read and run from a query
//! tab, with values by each column's type and name. Nothing is written until
//! the script runs, so Safe Mode has its say.
const std = @import("std");
const ui = @import("myzig").ui;
const driver = @import("driver.zig");
const Env = @import("env.zig").Env;

pub const max_rows = 10_000;

const first_names = [_][]const u8{ "An", "Binh", "Chi", "Dung", "Giang", "Hoa", "Khoa", "Lan", "Minh", "Nam", "Oanh", "Phuc" };
const last_names = [_][]const u8{ "Nguyen", "Tran", "Le", "Pham", "Hoang", "Vu", "Dang", "Bui" };
const words = [_][]const u8{ "alpha", "beta", "gamma", "delta", "omega", "sigma", "theta", "kappa" };

/// A column's values: what its type allows, its name suggests.
fn value(a: std.mem.Allocator, rng: std.Random, col: driver.ColumnInfo, row: usize, kind: driver.Kind) ![]const u8 {
    const t = try std.ascii.allocLowerString(a, col.type_name);
    const n = try std.ascii.allocLowerString(a, col.name);
    const has = struct {
        fn in(s: []const u8, part: []const u8) bool {
            return std.mem.indexOf(u8, s, part) != null;
        }
    }.in;
    if (has(t, "bool") or has(t, "bit")) {
        const on = rng.boolean();
        return if (kind == .postgres or kind == .duckdb or kind == .clickhouse) (if (on) "TRUE" else "FALSE") else (if (on) "1" else "0");
    }
    if (has(t, "uuid") or has(t, "uniqueidentifier")) {
        var raw: [16]u8 = undefined;
        rng.bytes(&raw);
        var buf: [36]u8 = undefined;
        return std.fmt.allocPrint(a, "'{s}'", .{@import("grid_marks.zig").formatUuid(&raw, &buf)});
    }
    if (has(t, "timestamp") or has(t, "datetime") or has(t, "date") or has(t, "time")) {
        const month = rng.intRangeAtMost(u8, 1, 12);
        const day = rng.intRangeAtMost(u8, 1, 28);
        if (kind == .oracle) return std.fmt.allocPrint(a, "DATE '2026-{d:0>2}-{d:0>2}'", .{ month, day });
        const date_only = has(t, "date") and !has(t, "datetime");
        if (date_only) return std.fmt.allocPrint(a, "'2026-{d:0>2}-{d:0>2}'", .{ month, day });
        return std.fmt.allocPrint(a, "'2026-{d:0>2}-{d:0>2} {d:0>2}:{d:0>2}:00'", .{ month, day, rng.uintLessThan(u8, 24), rng.uintLessThan(u8, 60) });
    }
    if (has(t, "dec") or has(t, "num") or has(t, "real") or has(t, "floa") or has(t, "doub") or has(t, "money")) {
        if (std.mem.eql(u8, t, "number") or has(t, "number(") and !has(t, ",")) return std.fmt.allocPrint(a, "{d}", .{rng.uintLessThan(u32, 10_000)});
        return std.fmt.allocPrint(a, "{d}.{d:0>2}", .{ rng.uintLessThan(u32, 1000), rng.uintLessThan(u8, 100) });
    }
    if (has(t, "int") or has(t, "serial")) return std.fmt.allocPrint(a, "{d}", .{if (has(n, "age")) rng.intRangeAtMost(u32, 18, 80) else rng.uintLessThan(u32, 10_000)});
    if (has(t, "blob") or has(t, "binary") or has(t, "bytea") or has(t, "raw")) return "NULL";
    const first = first_names[rng.uintLessThan(usize, first_names.len)];
    const last = last_names[rng.uintLessThan(usize, last_names.len)];
    const word = words[rng.uintLessThan(usize, words.len)];
    const text = if (has(n, "mail"))
        try std.fmt.allocPrint(a, "user{d}@example.com", .{row})
    else if (has(n, "phone") or has(n, "tel"))
        try std.fmt.allocPrint(a, "0900{d:0>6}", .{row % 1_000_000})
    else if (has(n, "name"))
        try std.fmt.allocPrint(a, "{s} {s}", .{ last, first })
    else if (has(n, "city"))
        word
    else
        try std.fmt.allocPrint(a, "{s} {d}", .{ word, row });
    return driver.quote(a, text, '\'');
}

/// The columns to give a value: not those the database computes or numbers.
fn isGiven(col: driver.ColumnInfo, single_key: bool) bool {
    if (col.generated) return false;
    if (!col.primary_key or !single_key) return true;
    const t = col.type_name;
    return std.ascii.findIgnoreCase(t, "int") == null and std.ascii.findIgnoreCase(t, "serial") == null and std.ascii.findIgnoreCase(t, "number") == null;
}

/// The script for `count` rows. A column with a foreign key takes the smallest
/// value of what it points at, or NULL where it may.
pub fn script(a: std.mem.Allocator, seed: u64, kind: driver.Kind, q: u8, table: []const u8, columns: []const driver.ColumnInfo, keys: []const driver.ForeignKey, count: usize) ![]const u8 {
    var prng: std.Random.DefaultPrng = .init(seed);
    const rng = prng.random();
    var keyed: usize = 0;
    for (columns) |col| keyed += @intFromBool(col.primary_key);
    var names: std.ArrayList(u8) = .empty;
    for (columns) |col| if (isGiven(col, keyed == 1)) {
        if (names.items.len > 0) try names.appendSlice(a, ", ");
        try names.appendSlice(a, try driver.quote(a, col.name, q));
    };
    var out: std.ArrayList(u8) = .empty;
    try out.print(a, "-- {d} made-up rows for {s}. Read them, then run.\n", .{ count, table });
    const quoted = try driver.quote(a, table, q);
    for (0..count) |row| {
        try out.print(a, "INSERT INTO {s} ({s}) VALUES (", .{ quoted, names.items });
        var first = true;
        for (columns) |col| {
            if (!isGiven(col, keyed == 1)) continue;
            if (!first) try out.appendSlice(a, ", ");
            first = false;
            var fk: ?driver.ForeignKey = null;
            for (keys) |k| if (std.mem.eql(u8, k.column, col.name)) {
                fk = k;
            };
            if (fk) |k| {
                if (col.not_null) {
                    try out.print(a, "(SELECT MIN({s}) FROM {s})", .{ try driver.quote(a, k.ref_column, q), try driver.quote(a, k.ref_table, q) });
                } else try out.appendSlice(a, "NULL");
                continue;
            }
            try out.appendSlice(a, try value(a, rng, col, row + 1, kind));
        }
        try out.appendSlice(a, ");\n");
    }
    return out.items;
}

/// Asks how many rows, and returns the script to open.
pub const Dialog = struct {
    dialog: ui.OverlayState = .{},
    table_name: std.ArrayList(u8) = .empty,
    count: ui.TextBuffer = .{},

    pub fn deinit(d: *Dialog, gpa: std.mem.Allocator) void {
        d.table_name.deinit(gpa);
    }

    pub fn open(d: *Dialog, gpa: std.mem.Allocator, table: []const u8) void {
        d.table_name.clearRetainingCapacity();
        d.table_name.appendSlice(gpa, table) catch return;
        if (d.count.text().len == 0) d.count.set("100");
        d.dialog.show();
    }

    pub fn view(d: *Dialog, c: *ui.Context, env: *Env) ?[]const u8 {
        const dlg = ui.dialog(c, &d.dialog, .{ .width = .{ .px = 440 } }) orelse return null;
        defer dlg.end();
        const th = c.theme;
        ui.text(c, c.print("Generate Test Rows for “{s}”", .{d.table_name.items}), .{ .size = 15, .weight = .bold });
        ui.text(c, "Writes INSERTs of made-up values into a query tab. Nothing changes until you run them.", .{ .size = 12, .color = th.muted, .wrap = true });
        var form = ui.form(c, .{});
        const f = form.field("Rows", .{});
        _ = ui.textField(c, &d.count, .{ .width = .{ .px = 120 }, .label = "Rows" });
        f.end();
        form.end();
        const n = std.fmt.parseInt(usize, std.mem.trim(u8, d.count.text(), " "), 10) catch 0;
        const fine = n > 0 and n <= max_rows;
        if (!fine) ui.text(c, c.print("From 1 to {d}.", .{max_rows}), .{ .size = 12, .color = th.danger });
        var out: ?[]const u8 = null;
        ui.row(c, .{ .width = .fill, .gap = 8, .justify = .end });
        defer ui.end(c);
        if (ui.button(c, "Cancel", .{}).clicked) d.dialog.close();
        if (ui.button(c, "Write the Script", .{ .variant = .primary, .disabled = !fine }).clicked) {
            const a = c.alloc();
            const name = d.table_name.items;
            const cols = env.conn.columns(a, name) catch &.{};
            const keys = env.conn.foreignKeys(a, name) catch &.{};
            var seed: [8]u8 = undefined;
            env.io.random(&seed);
            out = script(a, std.mem.readInt(u64, &seed, .little), env.saved.kind, env.conn.dialect.quote, name, cols, keys, n) catch null;
            d.dialog.close();
        }
        return out;
    }
};

test "the script runs, and fills what it must" {
    const gpa = std.testing.allocator;
    var msg: []const u8 = "";
    const conn = @import("sqlite_driver.zig").SqliteConn.open(gpa, ":memory:", false, &msg) catch return error.SkipZigTest;
    defer conn.close();
    for ([_][]const u8{
        "CREATE TABLE p (id INTEGER PRIMARY KEY, name TEXT)",
        "INSERT INTO p (name) VALUES ('x')",
        "CREATE TABLE t (id INTEGER PRIMARY KEY, email TEXT NOT NULL, age INTEGER, price DECIMAL(8,2), at DATETIME, done BOOLEAN, code BLOB, p_id INTEGER NOT NULL REFERENCES p(id))",
    }) |sql| {
        var r = try conn.run(gpa, sql, &.{});
        r.deinit();
    }
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const text = try script(a, 1, .sqlite, '"', "t", try conn.columns(a, "t"), try conn.foreignKeys(a, "t"), 5);
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |line| {
        if (!std.mem.startsWith(u8, line, "INSERT")) continue;
        var r = try conn.run(gpa, line, &.{});
        r.deinit();
    }
    var rs = try conn.run(gpa, "SELECT count(*), min(email), min(p_id) FROM t", &.{});
    defer rs.deinit();
    try std.testing.expectEqualStrings("5", rs.cell(0, 0).text);
    try std.testing.expectEqualStrings("user1@example.com", rs.cell(0, 1).text);
    try std.testing.expectEqualStrings("1", rs.cell(0, 2).text);
}
