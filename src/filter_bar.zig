//! A table tab's filters: rules of a column, an operator and a value,
//! matched all or any, with a raw WHERE fragment beside them; together
//! they make the WHERE the page is read with.
const std = @import("std");
const ui = @import("myzig").ui;
const driver = @import("driver.zig");
const literal = @import("table_edit.zig").literal;
const NarrowOp = @import("grid.zig").NarrowOp;

pub const max_rules = 8;

pub const Op = enum {
    eq,
    ne,
    gt,
    ge,
    lt,
    le,
    contains,
    not_contains,
    starts,
    ends,
    in,
    is_null,
    not_null,
    /// Last: engines without regular expressions don't offer it.
    regex,

    pub fn label(o: Op) []const u8 {
        return switch (o) {
            .eq => "=",
            .ne => "≠",
            .gt => ">",
            .ge => "≥",
            .lt => "<",
            .le => "≤",
            .contains => "contains",
            .not_contains => "doesn't contain",
            .starts => "starts with",
            .ends => "ends with",
            .in => "in (a, b, …)",
            .is_null => "is NULL",
            .not_null => "is not NULL",
            .regex => "matches regex",
        };
    }

    pub fn takesValue(o: Op) bool {
        return o != .is_null and o != .not_null;
    }
};

const ops = std.enums.values(Op);
const op_labels = blk: {
    var out: [ops.len][]const u8 = undefined;
    for (ops, 0..) |o, i| out[i] = o.label();
    break :blk out;
};

pub const Rule = struct {
    column: usize = 0,
    op: usize = 0,
    value: ui.TextBuffer = .{},
    column_box: ui.SelectState = .{},
    op_box: ui.SelectState = .{},
};

pub const FilterBar = struct {
    raw: ui.TextBuffer = .{},
    rules: [max_rules]Rule = @splat(.{}),
    count: usize = 0,
    match_any: bool = false,
    /// The rules' rows show under the bar.
    open: bool = false,
    /// A rule's row asked for the filter to apply (in the next pass).
    apply_now: bool = false,
    presets_open: ui.OverlayState = .{},
    preset_name: ui.TextBuffer = .{},
    /// Whose words a regular expression is written in.
    kind: driver.Kind = .sqlite,

    pub fn setRaw(f: *FilterBar, sql: []const u8) void {
        f.raw.set(sql);
        f.count = 0;
    }

    /// The bar's own controls; returns the WHERE to apply, when asked.
    pub fn bar(f: *FilterBar, c: *ui.Context, t: anytype) ?[]const u8 {
        const th = c.theme;
        var apply = f.apply_now;
        f.apply_now = false;
        const label = if (f.count > 0) c.print("Filters ({d})", .{f.count}) else "Filters";
        if (ui.button(c, label, .{ .size = 12, .icon = "slider.horizontal.3", .variant = if (f.open) .secondary else .ghost }).clicked) {
            f.open = !f.open;
            if (f.open and f.count == 0) f.add();
        }
        const presets = ui.button(c, "", .{ .size = 12, .icon = "star.fill", .variant = .ghost });
        if (presets.clicked) f.presets_open.toggle();
        if (f.presetsPopover(c, t, presets)) |kept| return kept;
        ui.text(c, "WHERE", .{ .size = 12, .weight = .semibold, .color = th.muted, .mono = true });
        const r = ui.textField(c, &f.raw, .{ .width = .fill, .size = 13, .placeholder = "e.g. id > 10 AND name LIKE '%a%'", .label = "WHERE" });
        if (r.submitted) apply = true;
        if (ui.button(c, "Apply", .{ .size = 12 }).clicked) apply = true;
        if ((f.raw.text().len > 0 or f.count > 0) and ui.button(c, "Clear", .{ .size = 12, .variant = .ghost }).clicked) {
            f.raw.set("");
            f.count = 0;
            apply = true;
        }
        if (!apply) return null;
        return f.where(c.alloc(), t.env.conn, columnsOf(t));
    }

    /// The filters kept for this table: choosing one applies it.
    fn presetsPopover(f: *FilterBar, c: *ui.Context, t: anytype, anchor: ui.Interaction) ?[]const u8 {
        const p = ui.popover(c, &f.presets_open, anchor, .{ .width = .{ .px = 300 } }) orelse return null;
        defer p.end();
        const th = c.theme;
        const store = t.env.store;
        const id = t.env.saved.id;
        var chosen: ?[]const u8 = null;
        var remove: ?usize = null;
        var any = false;
        ui.scroll(c, .{ .width = .fill, .max_height = 220, .gap = 2 });
        for (store.presets.items, 0..) |preset, i| {
            if (preset.connection != id or !std.mem.eql(u8, preset.table, t.name)) continue;
            any = true;
            ui.keyed(c, i);
            ui.row(c, .{ .width = .fill, .gap = 4, .align_items = .center });
            const it = ui.pressable(c, .{ .direction = .column, .grow = 1, .padding = .xy(6, 3), .radius = 4, .clip = true }, th.surface_hover);
            ui.text(c, preset.name, .{ .size = 12, .weight = .medium });
            ui.text(c, preset.where, .{ .size = 11, .mono = true, .color = th.muted });
            ui.end(c);
            if (it.clicked) chosen = preset.where;
            if (ui.button(c, "", .{ .icon = "xmark", .size = 10, .variant = .ghost }).clicked) remove = i;
            ui.end(c);
        }
        if (!any) ui.text(c, "No filters kept for this table.", .{ .size = 12, .color = th.muted });
        ui.end(c);
        ui.row(c, .{ .width = .fill, .gap = 6, .align_items = .center });
        _ = ui.textField(c, &f.preset_name, .{ .width = .fill, .size = 12, .placeholder = "Name for this filter", .label = "Preset name" });
        const current = f.where(c.alloc(), t.env.conn, columnsOf(t));
        const name = std.mem.trim(u8, f.preset_name.text(), " ");
        if (ui.button(c, "Keep", .{ .size = 12, .disabled = name.len == 0 or current.len == 0 }).clicked) {
            store.savePreset(.{ .connection = id, .table = t.name, .name = name, .where = current });
            f.preset_name.set("");
            c.changed = true;
        }
        ui.end(c);
        if (remove) |i| {
            store.removePreset(i);
            c.changed = true;
        }
        const out = chosen orelse return null;
        const copy = c.alloc().dupe(u8, out) catch return null;
        f.setRaw(copy);
        f.presets_open.close();
        return copy;
    }

    /// The rules' rows, while open.
    pub fn rows(f: *FilterBar, c: *ui.Context, t: anytype) void {
        if (!f.open) return;
        const th = c.theme;
        const names = columnsOf(t);
        f.kind = t.env.saved.kind;
        const offered = if (hasRegex(f.kind)) op_labels[0..] else op_labels[0 .. op_labels.len - 1];
        ui.column(c, .{ .width = .fill, .padding = .{ .left = 10, .right = 10, .bottom = 6 }, .gap = 4, .background = th.surface });
        defer ui.end(c);
        var remove: ?usize = null;
        for (f.rules[0..f.count], 0..) |*rule, i| {
            ui.keyed(c, i);
            ui.row(c, .{ .width = .fill, .gap = 6, .align_items = .center });
            ui.text(c, if (i == 0) "where" else if (f.match_any) "or" else "and", .{ .size = 12, .color = th.muted, .mono = true });
            if (names.len > 0) _ = ui.select(c, &rule.column, names, &rule.column_box, .{ .width = .{ .px = 180 }, .size = 12 });
            _ = ui.select(c, &rule.op, offered, &rule.op_box, .{ .width = .{ .px = 150 }, .size = 12 });
            const op = ops[@min(rule.op, ops.len - 1)];
            if (op.takesValue()) {
                if (ui.textField(c, &rule.value, .{ .width = .fill, .size = 12, .placeholder = "value", .label = "Value" }).submitted) f.apply_now = true;
            } else ui.spacer(c);
            if (ui.button(c, "", .{ .icon = "xmark", .size = 11, .variant = .ghost }).clicked) remove = i;
            ui.end(c);
        }
        ui.row(c, .{ .gap = 8, .align_items = .center });
        if (f.count < max_rules and ui.button(c, "Add Filter", .{ .size = 12, .icon = "plus", .variant = .ghost }).clicked) f.add();
        var any: usize = @intFromBool(f.match_any);
        if (ui.segmented(c, &.{ "Match all", "Match any" }, &any)) f.match_any = any == 1;
        if (ui.button(c, "Apply Filters", .{ .size = 12, .variant = .primary }).clicked) {
            f.apply_now = true;
            c.changed = true;
        }
        ui.end(c);
        const sql = f.where(c.alloc(), t.env.conn, names);
        if (sql.len > 0) ui.text(c, c.print("WHERE {s}", .{sql}), .{ .size = 11, .mono = true, .color = th.muted, .wrap = true });
        if (remove) |i| {
            for (i..f.count - 1) |j| f.rules[j] = f.rules[j + 1];
            f.count -= 1;
            f.rules[f.count] = .{};
            c.changed = true;
        }
    }

    /// Adds `cond` to the raw fragment, which every rule's outcome must also
    /// meet, and returns the WHERE to apply.
    pub fn narrow(f: *FilterBar, a: std.mem.Allocator, t: anytype, cond: []const u8) []const u8 {
        const old = std.mem.trim(u8, f.raw.text(), " \t\r\n");
        const joined = if (old.len == 0)
            cond
        else if (hasOr(old))
            std.fmt.allocPrint(a, "({s}) AND {s}", .{ old, cond }) catch return f.where(a, t.env.conn, columnsOf(t))
        else
            std.fmt.allocPrint(a, "{s} AND {s}", .{ old, cond }) catch return f.where(a, t.env.conn, columnsOf(t));
        f.raw.set(joined);
        return f.where(a, t.env.conn, columnsOf(t));
    }

    fn add(f: *FilterBar) void {
        if (f.count >= max_rules) return;
        f.rules[f.count] = .{};
        f.count += 1;
    }

    /// The WHERE of the rules and the raw fragment ("" for none).
    pub fn where(f: *const FilterBar, a: std.mem.Allocator, conn: driver.Conn, names: []const []const u8) []const u8 {
        var out: std.ArrayList(u8) = .empty;
        var parts: usize = 0;
        for (f.rules[0..f.count]) |*rule| {
            if (rule.column >= names.len) continue;
            const op = ops[@min(rule.op, ops.len - 1)];
            const v = rule.value.text();
            if (op.takesValue() and v.len == 0) continue;
            const cond = condition(a, conn, f.kind, names[rule.column], op, v) orelse continue;
            if (parts > 0) out.appendSlice(a, if (f.match_any) " OR " else " AND ") catch {};
            out.appendSlice(a, cond) catch {};
            parts += 1;
        }
        const raw = std.mem.trim(u8, f.raw.text(), " \t\r\n");
        if (raw.len == 0) return out.items;
        if (parts == 0) return raw;
        return std.fmt.allocPrint(a, "({s}) AND ({s})", .{ out.items, raw }) catch raw;
    }
};

/// `OR` as a word: what holds one needs brackets beside an AND.
fn hasOr(s: []const u8) bool {
    var i: usize = 0;
    while (i + 2 <= s.len) : (i += 1) {
        if (!std.ascii.eqlIgnoreCase(s[i .. i + 2], "or")) continue;
        const before = i == 0 or !(std.ascii.isAlphanumeric(s[i - 1]) or s[i - 1] == '_');
        const after = i + 2 == s.len or !(std.ascii.isAlphanumeric(s[i + 2]) or s[i + 2] == '_');
        if (before and after) return true;
    }
    return false;
}

/// The condition a cell's value makes, on the quoted column `name`; null when
/// its value can't be compared (a NULL is neither greater nor less).
pub fn cellCondition(a: std.mem.Allocator, name: []const u8, op: NarrowOp, cell: driver.Cell) ?[]const u8 {
    const v = if (cell.is_null) "" else literal(a, cell.text);
    return switch (op) {
        .is_null => std.fmt.allocPrint(a, "{s} IS NULL", .{name}),
        .not_null => std.fmt.allocPrint(a, "{s} IS NOT NULL", .{name}),
        .eq => if (cell.is_null) std.fmt.allocPrint(a, "{s} IS NULL", .{name}) else std.fmt.allocPrint(a, "{s} = {s}", .{ name, v }),
        .ne => if (cell.is_null) std.fmt.allocPrint(a, "{s} IS NOT NULL", .{name}) else std.fmt.allocPrint(a, "{s} <> {s}", .{ name, v }),
        .gt => if (cell.is_null) return null else std.fmt.allocPrint(a, "{s} > {s}", .{ name, v }),
        .lt => if (cell.is_null) return null else std.fmt.allocPrint(a, "{s} < {s}", .{ name, v }),
    } catch null;
}

fn columnsOf(t: anytype) []const []const u8 {
    const rs = if (t.rs) |*r| r else return &.{};
    if (t.rowIdColumn()) |skip| if (skip == 0 and rs.columns.len > 0) return rs.columns[1..];
    return rs.columns;
}

/// The engines that have regular expressions.
pub fn hasRegex(kind: driver.Kind) bool {
    return switch (kind) {
        .postgres, .mysql, .oracle, .clickhouse, .duckdb => true,
        else => false,
    };
}

/// `name` (quoted) matching the pattern `v`, in the engine's words.
fn regexCondition(a: std.mem.Allocator, kind: driver.Kind, name: []const u8, v: []const u8) ![]const u8 {
    const pattern = try driver.quote(a, v, '\'');
    return switch (kind) {
        .postgres => std.fmt.allocPrint(a, "{s} ~ {s}", .{ name, pattern }),
        .mysql => std.fmt.allocPrint(a, "{s} REGEXP {s}", .{ name, pattern }),
        .oracle => std.fmt.allocPrint(a, "REGEXP_LIKE({s}, {s})", .{ name, pattern }),
        .clickhouse => std.fmt.allocPrint(a, "match({s}, {s})", .{ name, pattern }),
        .duckdb => std.fmt.allocPrint(a, "regexp_matches({s}, {s})", .{ name, pattern }),
        else => error.NoRegex,
    };
}

fn condition(a: std.mem.Allocator, conn: driver.Conn, kind: driver.Kind, column: []const u8, op: Op, v: []const u8) ?[]const u8 {
    const name = conn.quoteIdent(a, column) catch return null;
    const like = struct {
        fn pattern(al: std.mem.Allocator, pre: []const u8, s: []const u8, post: []const u8) []const u8 {
            const p = std.fmt.allocPrint(al, "{s}{s}{s}", .{ pre, s, post }) catch return "''";
            return driver.quote(al, p, '\'') catch "''";
        }
    };
    return switch (op) {
        .regex => regexCondition(a, kind, name, v),
        .eq => std.fmt.allocPrint(a, "{s} = {s}", .{ name, literal(a, v) }),
        .ne => std.fmt.allocPrint(a, "{s} <> {s}", .{ name, literal(a, v) }),
        .gt => std.fmt.allocPrint(a, "{s} > {s}", .{ name, literal(a, v) }),
        .ge => std.fmt.allocPrint(a, "{s} >= {s}", .{ name, literal(a, v) }),
        .lt => std.fmt.allocPrint(a, "{s} < {s}", .{ name, literal(a, v) }),
        .le => std.fmt.allocPrint(a, "{s} <= {s}", .{ name, literal(a, v) }),
        .contains => std.fmt.allocPrint(a, "{s} LIKE {s}", .{ name, like.pattern(a, "%", v, "%") }),
        .not_contains => std.fmt.allocPrint(a, "{s} NOT LIKE {s}", .{ name, like.pattern(a, "%", v, "%") }),
        .starts => std.fmt.allocPrint(a, "{s} LIKE {s}", .{ name, like.pattern(a, "", v, "%") }),
        .ends => std.fmt.allocPrint(a, "{s} LIKE {s}", .{ name, like.pattern(a, "%", v, "") }),
        .in => blk: {
            var list: std.ArrayList(u8) = .empty;
            var it = std.mem.splitScalar(u8, v, ',');
            var n: usize = 0;
            while (it.next()) |part| {
                const p = std.mem.trim(u8, part, " ");
                if (p.len == 0) continue;
                if (n > 0) list.appendSlice(a, ", ") catch {};
                list.appendSlice(a, literal(a, p)) catch {};
                n += 1;
            }
            break :blk std.fmt.allocPrint(a, "{s} IN ({s})", .{ name, list.items });
        },
        .is_null => std.fmt.allocPrint(a, "{s} IS NULL", .{name}),
        .not_null => std.fmt.allocPrint(a, "{s} IS NOT NULL", .{name}),
    } catch null;
}

test "a cell's value makes a condition" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("\"n\" = 'o''k'", cellCondition(a, "\"n\"", .eq, .{ .text = "o'k" }).?);
    try std.testing.expectEqualStrings("\"n\" > 5", cellCondition(a, "\"n\"", .gt, .{ .text = "5" }).?);
    const nothing: driver.Cell = .{ .text = "NULL", .is_null = true };
    try std.testing.expectEqualStrings("\"n\" IS NULL", cellCondition(a, "\"n\"", .eq, nothing).?);
    try std.testing.expectEqualStrings("\"n\" IS NOT NULL", cellCondition(a, "\"n\"", .ne, nothing).?);
    try std.testing.expect(cellCondition(a, "\"n\"", .lt, nothing) == null);
}

test "regular expressions in each engine's words" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("\"n\" ~ '^a''b'", try regexCondition(a, .postgres, "\"n\"", "^a'b"));
    try std.testing.expectEqualStrings("REGEXP_LIKE(\"N\", 'x')", try regexCondition(a, .oracle, "\"N\"", "x"));
    try std.testing.expectError(error.NoRegex, regexCondition(a, .sqlite, "n", "x"));
    try std.testing.expect(!hasRegex(.sqlite));
}

test "narrowing keeps what a filter said, in brackets where it must" {
    try std.testing.expect(hasOr("a = 1 OR b = 2"));
    try std.testing.expect(hasOr("(a)or(b)"));
    try std.testing.expect(!hasOr("color = 'x' AND floor > 2"));
}

test "filter rules make a WHERE" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var msg: []const u8 = "";
    const conn = @import("sqlite_driver.zig").SqliteConn.open(std.testing.allocator, ":memory:", false, &msg) catch return error.SkipZigTest;
    defer conn.close();
    var f: FilterBar = .{};
    f.count = 2;
    f.rules[0].column = 1;
    f.rules[0].op = @intFromEnum(Op.contains);
    f.rules[0].value.set("ad");
    f.rules[1].column = 0;
    f.rules[1].op = @intFromEnum(Op.in);
    f.rules[1].value.set("1, 2,x");
    const names = [_][]const u8{ "id", "name" };
    try std.testing.expectEqualStrings("\"name\" LIKE '%ad%' AND \"id\" IN (1, 2, 'x')", f.where(a, conn, &names));
    f.raw.set("id > 0");
    f.match_any = true;
    try std.testing.expectEqualStrings("(\"name\" LIKE '%ad%' OR \"id\" IN (1, 2, 'x')) AND (id > 0)", f.where(a, conn, &names));
}
