//! The line under a grid while several cells are chosen: how many, and the sum,
//! average, least and greatest of those that are numbers. Decimals add exactly,
//! as money should, until a value can't be held so. Masked values aren't read.
const std = @import("std");
const ui = @import("myzig").ui;
const driver = @import("driver.zig");

/// Decimals kept when adding exactly.
const places = 12;
const unit: i128 = std.math.powi(i128, 10, places) catch unreachable;
/// Up to this many cells are added again each frame, so an edit shows at once.
const always_cells = 20_000;

pub const Number = union(enum) {
    exact: i128,
    approx: f64,

    fn float(n: Number) f64 {
        return switch (n) {
            .exact => |v| @as(f64, @floatFromInt(v)) / @as(f64, @floatFromInt(unit)),
            .approx => |v| v,
        };
    }

    fn less(a: Number, b: Number) bool {
        if (a == .exact and b == .exact) return a.exact < b.exact;
        return a.float() < b.float();
    }
};

/// The number `text` says, or null for anything else, `nan` and `inf` too.
pub fn parse(text: []const u8) ?Number {
    if (text.len == 0 or text.len > 400) return null;
    for (text) |ch| if (!std.ascii.isDigit(ch) and std.mem.indexOfScalar(u8, "+-.eE", ch) == null) return null;
    const float = std.fmt.parseFloat(f64, text) catch return null;
    if (!std.math.isFinite(float)) return null;
    return if (exact(text)) |v| .{ .exact = v } else .{ .approx = float };
}

fn exact(text: []const u8) ?i128 {
    var i: usize = 0;
    const negative = text[0] == '-';
    if (text[0] == '-' or text[0] == '+') i = 1;
    var value: i128 = 0;
    var decimals: usize = 0;
    var dot = false;
    while (i < text.len) : (i += 1) {
        const ch = text[i];
        if (ch == '.') {
            dot = true;
            continue;
        }
        if (!std.ascii.isDigit(ch)) return null;
        if (dot) {
            if (decimals == places) {
                if (ch != '0') return null;
                continue;
            }
            decimals += 1;
        }
        const times = @mulWithOverflow(value, 10);
        if (times[1] != 0) return null;
        const plus = @addWithOverflow(times[0], ch - '0');
        if (plus[1] != 0) return null;
        value = plus[0];
    }
    for (decimals..places) |_| {
        const times = @mulWithOverflow(value, 10);
        if (times[1] != 0) return null;
        value = times[0];
    }
    return if (negative) -value else value;
}

pub const Stats = struct {
    cells: usize = 0,
    numeric: usize = 0,
    empty: usize = 0,
    masked: usize = 0,
    sum_exact: ?i128 = 0,
    sum_float: f64 = 0,
    min: ?Number = null,
    max: ?Number = null,

    pub fn add(s: *Stats, cell: driver.Cell, masked: bool) void {
        s.cells += 1;
        if (masked) {
            s.masked += 1;
            return;
        }
        if (cell.is_null or cell.text.len == 0) {
            s.empty += 1;
            return;
        }
        const n = parse(cell.text) orelse return;
        s.numeric += 1;
        s.sum_float += n.float();
        s.sum_exact = switch (n) {
            .approx => null,
            .exact => |v| if (s.sum_exact) |total| blk: {
                const r = @addWithOverflow(total, v);
                break :blk if (r[1] == 0) r[0] else null;
            } else null,
        };
        if (s.min == null or n.less(s.min.?)) s.min = n;
        if (s.max == null or s.max.?.less(n)) s.max = n;
    }

    pub fn sum(s: *const Stats) Number {
        return if (s.sum_exact) |v| .{ .exact = v } else .{ .approx = s.sum_float };
    }

    /// The average, when something is a number.
    pub fn average(s: *const Stats) ?Number {
        if (s.numeric == 0) return null;
        const count: i128 = @intCast(s.numeric);
        if (s.sum_exact) |v| return .{ .exact = @divTrunc(v + (if (v < 0) -@divTrunc(count, 2) else @divTrunc(count, 2)), count) };
        return .{ .approx = s.sum_float / @as(f64, @floatFromInt(s.numeric)) };
    }
};

/// `n` with at most `decimals` places. What couldn't be added exactly starts
/// with `≈`.
pub fn format(buf: []u8, n: Number, decimals: u8) []const u8 {
    var w: std.Io.Writer = .fixed(buf);
    switch (n) {
        .approx => |v| w.print("≈{d}", .{v}) catch {},
        .exact => |v| {
            const step = std.math.powi(u128, 10, places - @min(decimals, places)) catch 1;
            const size = (@as(u128, @abs(v)) + step / 2) / step * step;
            const whole = size / @as(u128, @intCast(unit));
            const part = size % @as(u128, @intCast(unit));
            if (v < 0 and size != 0) w.writeByte('-') catch {};
            w.print("{d}", .{whole}) catch {};
            if (part != 0) {
                var digits: [places]u8 = undefined;
                _ = std.fmt.bufPrint(&digits, "{d:0>12}", .{part}) catch {};
                w.print(".{s}", .{std.mem.trimEnd(u8, &digits, "0")}) catch {};
            }
        },
    }
    return w.buffered();
}

/// A grid's kept figures, for a choice too large to add each frame.
pub const Cache = struct {
    key: u64 = 0,
    stats: Stats = .{},
};

/// The bar for what `g` has chosen; nothing for a cell or none.
pub fn bar(g: anytype, c: *ui.Context, rs: *const driver.ResultSet, opts: anytype) void {
    const sel = g.state.selected orelse return;
    const anchor = g.state.anchor orelse sel;
    const cols = g.state.cols orelse [2]usize{ 0, rs.columns.len };
    const lo_row = @min(sel, anchor);
    const hi_row = @min(@max(sel, anchor), g.order.items.len -| 1);
    if (lo_row >= g.order.items.len) return;
    const lo_col = @max(@min(cols[0], cols[1]), 1);
    const hi_col = @min(@max(cols[0], cols[1]), rs.columns.len);
    if (hi_col < lo_col) return;
    const cells = (hi_row - lo_row + 1) * (hi_col - lo_col + 1);
    if (cells < 2) return;

    var h: std.hash.Wyhash = .init(cells);
    h.update(std.mem.asBytes(&[_]usize{ @intFromPtr(rs.cells.ptr), rs.row_count, lo_row, hi_row, lo_col, hi_col }));
    h.update(std.mem.asBytes(&rs.elapsed_ms));
    if (g.state.sort) |sort| h.update(std.mem.asBytes(&[_]usize{ sort.column, @intFromBool(sort.descending) }));
    const key = h.final();
    if (cells <= always_cells or key != g.summary.key) {
        g.summary.key = key;
        g.summary.stats = compute(g, rs, opts, lo_row, hi_row, lo_col, hi_col);
    }
    const s = &g.summary.stats;
    if (s.cells < 2) return;

    const th = c.theme;
    ui.divider(c);
    ui.row(c, .{ .width = .fill, .padding = .xy(10, 3), .gap = 12, .align_items = .center, .background = th.surface });
    defer ui.end(c);
    figure(c, "Count", c.print("{d}", .{s.cells}));
    if (s.empty > 0) figure(c, "Empty", c.print("{d}", .{s.empty}));
    if (s.masked > 0) figure(c, "Masked", c.print("{d}", .{s.masked}));
    if (s.numeric > 0) {
        figure(c, "Numeric", c.print("{d}", .{s.numeric}));
        const sum_text = number(c, s.sum());
        figure(c, "Sum", sum_text);
        figure(c, "Average", number(c, s.average().?));
        figure(c, "Min", number(c, s.min.?));
        figure(c, "Max", number(c, s.max.?));
        ui.spacer(c);
        if (ui.button(c, "Copy Sum", .{ .size = 11, .variant = .ghost, .icon = "doc.on.doc" }).clicked) c.clipboard.write(c.clipboard.ctx, std.mem.trimStart(u8, sum_text, "≈"));
    }
}

fn number(c: *ui.Context, n: Number) []const u8 {
    var buf: [96]u8 = undefined;
    return c.print("{s}", .{format(&buf, n, if (n == .exact) 6 else 0)});
}

fn figure(c: *ui.Context, name: []const u8, value: []const u8) void {
    const th = c.theme;
    ui.row(c, .{ .gap = 4, .align_items = .center });
    ui.text(c, name, .{ .size = 11, .color = th.muted });
    ui.text(c, value, .{ .size = 11, .mono = true, .weight = .medium });
    ui.end(c);
}

fn compute(g: anytype, rs: *const driver.ResultSet, opts: anytype, lo_row: usize, hi_row: usize, lo_col: usize, hi_col: usize) Stats {
    var s: Stats = .{};
    for (lo_row..hi_row + 1) |shown| {
        const row = g.order.items[shown];
        if (opts.overlay) |o| if (o.row_state(o.ctx, row) == .deleted) continue;
        for (lo_col..hi_col + 1) |col| {
            const rcol = col - 1;
            if (opts.hidden != null and opts.hidden.? == rcol) continue;
            if (!g.isShown(rcol)) continue;
            var cell: driver.Cell = if (row < rs.row_count) rs.cell(row, rcol) else .{ .text = "", .is_null = true };
            if (opts.overlay) |o| if (o.cell(o.ctx, row, rcol)) |p| {
                cell = p;
            };
            s.add(cell, rs.isMasked(rcol));
        }
    }
    return s;
}

test "decimals add exactly" {
    var s: Stats = .{};
    for (0..10) |_| s.add(.{ .text = "0.1" }, false);
    s.add(.{ .text = "NULL", .is_null = true }, false);
    s.add(.{ .text = "chữ" }, false);
    s.add(.{ .text = "99" }, true);
    try std.testing.expectEqual(@as(usize, 13), s.cells);
    try std.testing.expectEqual(@as(usize, 10), s.numeric);
    try std.testing.expectEqual(@as(usize, 1), s.empty);
    try std.testing.expectEqual(@as(usize, 1), s.masked);
    var buf: [96]u8 = undefined;
    try std.testing.expectEqualStrings("1", format(&buf, s.sum(), 12));
    try std.testing.expectEqualStrings("0.1", format(&buf, s.average().?, 6));
}

test "large and small numbers, and what aren't numbers" {
    var buf: [96]u8 = undefined;
    try std.testing.expectEqualStrings("12345678901234567890", format(&buf, parse("12345678901234567890").?, 6));
    try std.testing.expectEqualStrings("-0.5", format(&buf, parse("-.5").?, 6));
    try std.testing.expectEqualStrings("2.5", format(&buf, parse("2.500").?, 12));
    try std.testing.expectEqualStrings("0.333333", format(&buf, parse("0.3333333").?, 6));
    try std.testing.expect(parse("1e5").? == .approx);
    try std.testing.expect(parse("0.1234567890123").? == .approx);
    for ([_][]const u8{ "", "nan", "inf", "0x10", "2025-01-01", "1.2.3", "-", ".", "1_000" }) |bad| try std.testing.expect(parse(bad) == null);
    var s: Stats = .{};
    s.add(.{ .text = "-3" }, false);
    s.add(.{ .text = "1e2" }, false);
    s.add(.{ .text = "2" }, false);
    try std.testing.expect(s.sum() == .approx);
    try std.testing.expectEqual(@as(i128, -3 * unit), s.min.?.exact);
    try std.testing.expectEqual(@as(f64, 100), s.max.?.approx);
    try std.testing.expectEqual(@as(usize, 3), s.numeric);
}

test "a negative average rounds away from zero as a positive one does" {
    var s: Stats = .{};
    s.add(.{ .text = "-1" }, false);
    s.add(.{ .text = "-2" }, false);
    var buf: [96]u8 = undefined;
    try std.testing.expectEqualStrings("-1.5", format(&buf, s.average().?, 6));
}
