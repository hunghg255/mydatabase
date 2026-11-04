//! A query plan as a tree: the steps out of whatever each engine's EXPLAIN
//! returns, with those that read a whole table marked. The rows stay available
//! as they came.
const std = @import("std");
const ui = @import("myzig").ui;
const driver = @import("driver.zig");

pub const Step = struct {
    depth: u32,
    text: []const u8,
    /// Reads a whole table, the usual reason a query is slow.
    hot: bool = false,
    /// A note on the step above, not a step itself.
    detail: bool = false,
};

/// The statement asks for a plan.
pub fn isExplain(sql: []const u8) bool {
    const t = std.mem.trimStart(u8, sql, " \t\r\n");
    return t.len >= 7 and std.ascii.eqlIgnoreCase(t[0..7], "explain");
}

pub fn parse(a: std.mem.Allocator, kind: driver.Kind, rs: *const driver.ResultSet) error{OutOfMemory}![]Step {
    if (kind == .sqlite and rs.columnIndex("detail") != null) return sqlite(a, rs);
    if (kind == .mysql and rs.columnIndex("select_type") != null) return mysql(a, rs);
    if (kind == .oracle and rs.columns.len == 1) return oracle(a, rs);
    if (rs.columns.len == 1) return indented(a, rs);
    return &.{};
}

fn sqlite(a: std.mem.Allocator, rs: *const driver.ResultSet) error{OutOfMemory}![]Step {
    const out = try a.alloc(Step, rs.row_count);
    const id_col = rs.columnIndex("id") orelse 0;
    const parent_col = rs.columnIndex("parent") orelse 1;
    const detail_col = rs.columnIndex("detail").?;
    for (out, 0..) |*o, row| {
        const text = rs.cell(row, detail_col).text;
        var depth: u32 = 0;
        var parent = rs.cell(row, parent_col).text;
        // Up through the parents, which come before their children.
        var at = row;
        while (at > 0 and !std.mem.eql(u8, parent, "0")) {
            at -= 1;
            if (!std.mem.eql(u8, rs.cell(at, id_col).text, parent)) continue;
            depth += 1;
            parent = rs.cell(at, parent_col).text;
        }
        const scan = std.mem.startsWith(u8, text, "SCAN") and std.mem.indexOf(u8, text, "INDEX") == null;
        o.* = .{ .depth = depth, .text = text, .hot = scan };
    }
    return out;
}

fn mysql(a: std.mem.Allocator, rs: *const driver.ResultSet) error{OutOfMemory}![]Step {
    const out = try a.alloc(Step, rs.row_count);
    const text = struct {
        fn of(r: *const driver.ResultSet, row: usize, name: []const u8) []const u8 {
            const col = r.columnIndex(name) orelse return "";
            const cell = r.cell(row, col);
            return if (cell.is_null) "" else cell.text;
        }
    }.of;
    for (out, 0..) |*o, row| {
        const access = text(rs, row, "type");
        o.* = .{
            .depth = 0,
            .text = try std.fmt.allocPrint(a, "{s}: {s}{s}{s} · about {s} rows{s}{s}", .{ text(rs, row, "table"), access, if (text(rs, row, "key").len > 0) " by " else "", text(rs, row, "key"), text(rs, row, "rows"), if (text(rs, row, "Extra").len > 0) " · " else "", text(rs, row, "Extra") }),
            .hot = std.ascii.eqlIgnoreCase(access, "ALL"),
        };
    }
    return out;
}

/// DBMS_XPLAN's table: `|*  3 |   TABLE ACCESS FULL| EMP | 14 | 518 | 3 (0)| ...`.
fn oracle(a: std.mem.Allocator, rs: *const driver.ResultSet) error{OutOfMemory}![]Step {
    var out: std.ArrayList(Step) = .empty;
    var name_col: ?usize = null;
    var rows_col: ?usize = null;
    var cost_col: ?usize = null;
    for (0..rs.row_count) |row| {
        const line = rs.cell(row, 0).text;
        if (line.len == 0 or line[0] != '|') continue;
        var fields: std.ArrayList([]const u8) = .empty;
        var it = std.mem.splitScalar(u8, line, '|');
        while (it.next()) |f| try fields.append(a, f);
        if (fields.items.len < 3) continue;
        const id = std.mem.trim(u8, fields.items[1], " *");
        if (std.ascii.eqlIgnoreCase(id, "Id")) {
            for (fields.items, 0..) |f, i| {
                const head = std.mem.trim(u8, f, " ");
                if (std.ascii.eqlIgnoreCase(head, "Name")) name_col = i;
                if (std.ascii.eqlIgnoreCase(head, "Rows")) rows_col = i;
                if (std.ascii.startsWithIgnoreCase(head, "Cost")) cost_col = i;
            }
            continue;
        }
        _ = std.fmt.parseInt(usize, id, 10) catch continue;
        const raw = fields.items[2];
        const trimmed = std.mem.trimStart(u8, raw, " ");
        const op = std.mem.trimEnd(u8, trimmed, " ");
        const indent = raw.len - trimmed.len;
        const field = struct {
            fn of(l: []const []const u8, i: ?usize) []const u8 {
                const n = i orelse return "";
                return if (n < l.len) std.mem.trim(u8, l[n], " ") else "";
            }
        }.of;
        const name = field(fields.items, name_col);
        const rows = field(fields.items, rows_col);
        const cost = field(fields.items, cost_col);
        try out.append(a, .{
            .depth = @intCast(indent -| 1),
            .text = try std.fmt.allocPrint(a, "{s}{s}{s}{s}{s}{s}{s}", .{ op, if (name.len > 0) " " else "", name, if (rows.len > 0) " · rows " else "", rows, if (cost.len > 0) " · cost " else "", cost }),
            .hot = std.mem.indexOf(u8, op, "TABLE ACCESS FULL") != null or std.mem.indexOf(u8, op, "TABLE ACCESS STORAGE FULL") != null,
        });
    }
    return out.items;
}

/// One column of text, indented by depth (PostgreSQL, DuckDB and the like).
fn indented(a: std.mem.Allocator, rs: *const driver.ResultSet) error{OutOfMemory}![]Step {
    var out: std.ArrayList(Step) = .empty;
    for (0..rs.row_count) |row| {
        const line = rs.cell(row, 0).text;
        const trimmed = std.mem.trimStart(u8, line, " ");
        if (trimmed.len == 0) continue;
        const indent: u32 = @intCast(line.len - trimmed.len);
        const arrow = std.mem.startsWith(u8, trimmed, "->");
        const text = if (arrow) std.mem.trimStart(u8, trimmed[2..], " ") else trimmed;
        // PostgreSQL: `->` comes 6 spaces further at each level; a step's notes
        // have no arrow, and are 2 further in than the step.
        const depth = (indent + 4) / 6;
        const note = !arrow and row > 0;
        try out.append(a, .{
            .depth = if (note) depth + 1 else depth,
            .text = text,
            .hot = std.mem.indexOf(u8, text, "Seq Scan") != null or std.mem.indexOf(u8, text, "SEQ_SCAN") != null,
            .detail = note,
        });
    }
    return out.items;
}

pub fn view(c: *ui.Context, steps: []const Step) void {
    const th = c.theme;
    ui.scroll(c, .{ .width = .fill, .grow = 1, .padding = .all(12), .gap = 3 });
    defer ui.end(c);
    var hot: usize = 0;
    for (steps) |s| hot += @intFromBool(s.hot);
    if (hot > 0) ui.text(c, c.print("{d} step(s) read a whole table. An index on what they filter by may help.", .{hot}), .{ .size = 12, .color = th.warning, .wrap = true });
    for (steps, 0..) |s, i| {
        ui.keyed(c, i);
        ui.row(c, .{ .width = .fill, .padding = .{ .left = @as(f32, @floatFromInt(s.depth)) * 18 }, .gap = 6, .align_items = .center });
        if (!s.detail) ui.icon(c, if (s.hot) "exclamationmark.triangle" else "chevron.right", .{ .size = 11, .color = if (s.hot) th.warning else th.muted });
        ui.text(c, s.text, .{ .size = if (s.detail) 11 else 12, .mono = true, .wrap = true, .color = if (s.detail) th.muted else if (s.hot) th.warning else th.text, .weight = if (s.hot) .semibold else .regular });
        ui.end(c);
    }
}

fn testRows(a: std.mem.Allocator, columns: []const []const u8, cells: []const []const u8) driver.ResultSet {
    var rs: driver.ResultSet = .init(a);
    const ra = rs.arena.allocator();
    rs.columns = ra.dupe([]const u8, columns) catch unreachable;
    const out = ra.alloc(driver.Cell, cells.len) catch unreachable;
    for (out, cells) |*o, t| o.* = .{ .text = t };
    rs.cells = out;
    rs.row_count = cells.len / columns.len;
    return rs;
}

test "postgres' plan" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var rs = testRows(std.testing.allocator, &.{"QUERY PLAN"}, &.{
        "Hash Join  (cost=1.1..2.2 rows=1 width=8)",
        "  Hash Cond: (a.id = b.id)",
        "  ->  Seq Scan on a  (cost=0.00..1.00 rows=10 width=4)",
        "  ->  Hash  (cost=1.00..1.00 rows=1 width=4)",
        "        ->  Index Scan using b_pk on b  (cost=0.1..1.0 rows=1 width=4)",
    });
    defer rs.deinit();
    const steps = try parse(a, .postgres, &rs);
    try std.testing.expectEqual(@as(usize, 5), steps.len);
    try std.testing.expectEqual(@as(u32, 0), steps[0].depth);
    try std.testing.expect(steps[1].detail);
    try std.testing.expectEqual(@as(u32, 1), steps[2].depth);
    try std.testing.expect(steps[2].hot);
    try std.testing.expectEqualStrings("Seq Scan on a  (cost=0.00..1.00 rows=10 width=4)", steps[2].text);
    try std.testing.expectEqual(@as(u32, 2), steps[4].depth);
    try std.testing.expect(!steps[4].hot);
}

test "oracle's plan" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var rs = testRows(std.testing.allocator, &.{"PLAN_TABLE_OUTPUT"}, &.{
        "Plan hash value: 1",
        "",
        "--------------------------------------------------",
        "| Id  | Operation          | Name | Rows  | Cost (%CPU)| Time     |",
        "--------------------------------------------------",
        "|   0 | SELECT STATEMENT   |      |    14 |     3   (0)| 00:00:01 |",
        "|*  1 |  TABLE ACCESS FULL | EMP  |    14 |     3   (0)| 00:00:01 |",
        "|   2 |  INDEX UNIQUE SCAN | PK   |     1 |     0   (0)| 00:00:01 |",
        "--------------------------------------------------",
        "   1 - filter(\"X\"=1)",
    });
    defer rs.deinit();
    const steps = try parse(a, .oracle, &rs);
    try std.testing.expectEqual(@as(usize, 3), steps.len);
    try std.testing.expectEqualStrings("SELECT STATEMENT · rows 14 · cost 3   (0)", steps[0].text);
    try std.testing.expectEqual(@as(u32, 1), steps[1].depth);
    try std.testing.expect(steps[1].hot);
    try std.testing.expectEqualStrings("TABLE ACCESS FULL EMP · rows 14 · cost 3   (0)", steps[1].text);
    try std.testing.expect(!steps[2].hot);
}

test "sqlite's and mysql's plans" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var lite = testRows(std.testing.allocator, &.{ "id", "parent", "notused", "detail" }, &.{
        "2", "0", "0", "MATERIALIZE x",
        "3", "2", "0", "SCAN t",
        "4", "0", "0", "SEARCH u USING INDEX i (id=?)",
        "5", "0", "0", "SCAN v USING COVERING INDEX j",
    });
    defer lite.deinit();
    const s = try parse(a, .sqlite, &lite);
    try std.testing.expectEqual(@as(u32, 1), s[1].depth);
    try std.testing.expect(s[1].hot);
    try std.testing.expect(!s[2].hot);
    try std.testing.expect(!s[3].hot);
    var my = testRows(std.testing.allocator, &.{ "select_type", "table", "type", "key", "rows", "Extra" }, &.{ "SIMPLE", "t", "ALL", "", "9", "Using where" });
    defer my.deinit();
    const m = try parse(a, .mysql, &my);
    try std.testing.expect(m[0].hot);
    try std.testing.expectEqualStrings("t: ALL · about 9 rows · Using where", m[0].text);
    try std.testing.expect(isExplain(" explain select 1"));
    try std.testing.expect(!isExplain("select 1"));
}
