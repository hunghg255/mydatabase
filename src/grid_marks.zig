//! What a grid adds to a result's rows: more columns to sort by, rules that
//! color cells, and new UUIDs.
const std = @import("std");
const driver = @import("driver.zig");

/// A column sorted by after the header's, as the table's column number.
pub const SortKey = struct {
    column: usize,
    descending: bool = false,
};

pub const max_sort_keys = 4;

/// What a rule asks of a value.
pub const Op = enum {
    eq,
    ne,
    contains,
    gt,
    lt,
    is_null,
    not_null,

    pub fn label(o: Op) []const u8 {
        return switch (o) {
            .eq => "=",
            .ne => "≠",
            .contains => "contains",
            .gt => ">",
            .lt => "<",
            .is_null => "is NULL",
            .not_null => "is not NULL",
        };
    }

    pub fn takesValue(o: Op) bool {
        return o != .is_null and o != .not_null;
    }
};

pub const op_labels = blk: {
    const all = std.enums.values(Op);
    var out: [all.len][]const u8 = undefined;
    for (all, 0..) |o, i| out[i] = o.label();
    break :blk out;
};

pub const color_names = [_][]const u8{ "Red", "Orange", "Green", "Blue", "Purple" };
pub const color_hex = [_]u24{ 0xef4444, 0xf59e0b, 0x22c55e, 0x3b82f6, 0xa855f7 };

/// A rule of a table: `column` holding what `op` and `value` say gets `color`.
pub const Rule = struct {
    connection: u64,
    table: []const u8,
    column: []const u8,
    op: Op = .eq,
    value: []const u8 = "",
    color: u8 = 0,
    /// The whole row, not the cell alone.
    row: bool = false,
};

/// Whether a cell's value meets a rule. Numbers compare as numbers when both
/// sides are, and a NULL meets only `is_null`.
pub fn matches(r: Rule, cell: driver.Cell) bool {
    switch (r.op) {
        .is_null => return cell.is_null,
        .not_null => return !cell.is_null,
        else => if (cell.is_null) return false,
    }
    return switch (r.op) {
        .eq => std.mem.eql(u8, cell.text, r.value),
        .ne => !std.mem.eql(u8, cell.text, r.value),
        .contains => std.ascii.findIgnoreCase(cell.text, r.value) != null,
        .gt => order(cell.text, r.value) == .gt,
        .lt => order(cell.text, r.value) == .lt,
        .is_null, .not_null => unreachable,
    };
}

fn order(a: []const u8, b: []const u8) std.math.Order {
    const x = std.fmt.parseFloat(f64, a) catch null;
    const y = std.fmt.parseFloat(f64, b) catch null;
    if (x != null and y != null) return std.math.order(x.?, y.?);
    return std.mem.order(u8, a, b);
}

/// The color a rule gives the cell of `row` and `col`: the first rule that says
/// so, for the cell or its row. Masked columns meet no rule: their values aren't
/// what a rule was written about.
pub fn colorOf(rules: []const Rule, rs: *const driver.ResultSet, row: usize, col: usize) ?u24 {
    for (rules) |r| {
        const at = rs.columnIndex(r.column) orelse continue;
        if (!r.row and at != col) continue;
        if (rs.isMasked(at)) continue;
        if (matches(r, rs.cell(row, at))) return color_hex[@min(r.color, color_hex.len - 1)];
    }
    return null;
}

/// A random UUID (version 4) in `buf`.
pub fn uuid4(io: std.Io, buf: *[36]u8) []const u8 {
    var raw: [16]u8 = undefined;
    io.random(&raw);
    return formatUuid(&raw, buf);
}

pub fn formatUuid(raw: *[16]u8, buf: *[36]u8) []const u8 {
    raw[6] = (raw[6] & 0x0f) | 0x40;
    raw[8] = (raw[8] & 0x3f) | 0x80;
    const hex = std.fmt.bytesToHex(raw.*, .lower);
    _ = std.fmt.bufPrint(buf, "{s}-{s}-{s}-{s}-{s}", .{ hex[0..8], hex[8..12], hex[12..16], hex[16..20], hex[20..32] }) catch unreachable;
    return buf;
}

test "rules meet the values they speak of" {
    const r: Rule = .{ .connection = 1, .table = "t", .column = "c", .op = .gt, .value = "9" };
    try std.testing.expect(matches(r, .{ .text = "10" }));
    try std.testing.expect(!matches(r, .{ .text = "8" }));
    try std.testing.expect(!matches(r, .{ .text = "", .is_null = true }));
    var n = r;
    n.op = .is_null;
    try std.testing.expect(matches(n, .{ .text = "", .is_null = true }));
    var has = r;
    has.op = .contains;
    has.value = "AB";
    try std.testing.expect(matches(has, .{ .text = "xabx" }));
}

test "a uuid is version 4" {
    var raw: [16]u8 = @splat(0xff);
    var buf: [36]u8 = undefined;
    try std.testing.expectEqualStrings("ffffffff-ffff-4fff-bfff-ffffffffffff", formatUuid(&raw, &buf));
}
