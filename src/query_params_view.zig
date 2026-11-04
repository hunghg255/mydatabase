//! The panel of a query tab's `:name` parameters: raised by the first run,
//! its values written into the statements by the next.
const std = @import("std");
const ui = @import("myzig").ui;
const driver = @import("driver.zig");
const params = @import("query_params.zig");

const Param = struct {
    name: []u8,
    value: ui.TextBuffer = .{},
    kind: usize = 0,
    box: ui.SelectState = .{},
};

pub const Panel = struct {
    items: std.ArrayList(*Param) = .empty,
    open: bool = false,
    want_focus: bool = false,
    /// Why the last run didn't go.
    problem_buf: [160]u8 = undefined,
    problem_len: usize = 0,

    pub fn deinit(p: *Panel, gpa: std.mem.Allocator) void {
        for (p.items.items) |it| {
            gpa.free(it.name);
            gpa.destroy(it);
        }
        p.items.deinit(gpa);
    }

    /// The panel holds `wanted`, in that order, keeping the values it has;
    /// true when a name is new.
    fn sync(p: *Panel, gpa: std.mem.Allocator, wanted: []const []const u8) !bool {
        var added = false;
        var kept: std.ArrayList(*Param) = .empty;
        errdefer kept.deinit(gpa);
        for (wanted) |name| {
            const have = for (p.items.items) |it| {
                if (std.mem.eql(u8, it.name, name)) break it;
            } else null;
            if (have) |it| {
                try kept.append(gpa, it);
                continue;
            }
            const it = try gpa.create(Param);
            errdefer gpa.destroy(it);
            it.* = .{ .name = try gpa.dupe(u8, name) };
            try kept.append(gpa, it);
            added = true;
        }
        for (p.items.items) |it| if (std.mem.indexOfScalar(*Param, kept.items, it) == null) {
            gpa.free(it.name);
            gpa.destroy(it);
        };
        p.items.deinit(gpa);
        p.items = kept;
        return added;
    }

    fn problem(p: *Panel, comptime fmt: []const u8, args: anytype) void {
        const said = std.fmt.bufPrint(&p.problem_buf, fmt, args) catch return;
        p.problem_len = said.len;
    }

    const Lookup = struct {
        literals: []const []const u8,
        panel: *const Panel,

        fn of(l: Lookup, name: []const u8) []const u8 {
            for (l.panel.items.items, l.literals) |it, literal| if (std.mem.eql(u8, it.name, name)) return literal;
            return "NULL";
        }
    };

    /// `stmts` ready to run, their values in; null when the panel needs the
    /// user first (it has just opened, or a value is missing).
    pub fn prepare(p: *Panel, gpa: std.mem.Allocator, a: std.mem.Allocator, d: driver.Dialect, stmts: []const []const u8) ?[]const []const u8 {
        p.problem_len = 0;
        const wanted = params.names(a, stmts) catch return null;
        if (wanted.len == 0) {
            p.open = false;
            return stmts;
        }
        const added = p.sync(gpa, wanted) catch return null;
        if (!p.open or added) {
            p.open = true;
            p.want_focus = true;
            return null;
        }
        const literals = a.alloc([]const u8, p.items.items.len) catch return null;
        for (p.items.items, literals) |it, *literal| {
            const kind: params.Kind = @enumFromInt(@min(it.kind, params.kind_labels.len - 1));
            if (kind != .null and it.value.text().len == 0) {
                p.problem("Missing value for parameter :{s}", .{it.name});
                return null;
            }
            literal.* = (params.literalOf(a, d, kind, it.value.text()) catch return null) orelse {
                p.problem("The value of :{s} isn't a number", .{it.name});
                return null;
            };
        }
        const out = a.alloc([]const u8, stmts.len) catch return null;
        for (stmts, out) |sql, *o| o.* = params.substitute(a, sql, Lookup{ .literals = literals, .panel = p }, Lookup.of) catch return null;
        return out;
    }

    /// True when the user asked to run from the panel.
    pub fn view(p: *Panel, c: *ui.Context) bool {
        if (!p.open) return false;
        const th = c.theme;
        var run = false;
        ui.column(c, .{ .width = .fill, .padding = .xy(10, 6), .gap = 4, .background = th.surface });
        defer ui.end(c);
        ui.scroll(c, .{ .width = .fill, .max_height = 132, .gap = 4 });
        for (p.items.items, 0..) |it, i| {
            ui.keyed(c, @intFromPtr(it));
            ui.row(c, .{ .width = .fill, .gap = 8, .align_items = .center });
            ui.column(c, .{ .width = .{ .px = 140 } });
            ui.text(c, c.print(":{s}", .{it.name}), .{ .size = 12, .mono = true });
            ui.end(c);
            const id = c.peekId(null);
            const f = ui.textField(c, &it.value, .{ .width = .fill, .size = 12, .label = it.name, .placeholder = "Value" });
            if (i == 0 and p.want_focus) {
                if (f.focused) {
                    p.want_focus = false;
                } else {
                    c.focus = id;
                    c.changed = true;
                }
            }
            if (f.submitted) run = true;
            _ = ui.select(c, &it.kind, &params.kind_labels, &it.box, .{ .width = .{ .px = 100 }, .size = 12 });
            ui.end(c);
        }
        ui.end(c);
        ui.row(c, .{ .width = .fill, .gap = 8, .align_items = .center });
        defer ui.end(c);
        if (p.problem_len > 0) {
            ui.text(c, p.problem_buf[0..p.problem_len], .{ .size = 11, .color = th.danger });
        } else ui.text(c, "Run again to use these values.", .{ .size = 11, .color = th.muted });
        ui.spacer(c);
        if (ui.button(c, "Clear All", .{ .size = 11, .variant = .ghost }).clicked) {
            for (p.items.items) |it| it.value.set("");
            c.changed = true;
        }
        if (ui.button(c, "Run With Values", .{ .size = 11, .icon = "play.fill" }).clicked) run = true;
        return run;
    }
};

test "the panel raises first, then runs with its values" {
    const gpa = std.testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var p: Panel = .{};
    defer p.deinit(gpa);
    const stmts = [_][]const u8{"SELECT * FROM t WHERE id = :id AND s = :s"};

    try std.testing.expect(p.prepare(gpa, a, .{}, &stmts) == null);
    try std.testing.expect(p.open);
    try std.testing.expectEqual(@as(usize, 2), p.items.items.len);

    // A value is missing.
    try std.testing.expect(p.prepare(gpa, a, .{}, &stmts) == null);
    try std.testing.expect(std.mem.indexOf(u8, p.problem_buf[0..p.problem_len], ":id") != null);

    p.items.items[0].value.set("nope");
    p.items.items[0].kind = @intFromEnum(params.Kind.number);
    p.items.items[1].value.set("o'k");
    try std.testing.expect(p.prepare(gpa, a, .{}, &stmts) == null);
    p.items.items[0].value.set("7");
    const out = p.prepare(gpa, a, .{}, &stmts).?;
    try std.testing.expectEqualStrings("SELECT * FROM t WHERE id = 7 AND s = 'o''k'", out[0]);

    // Values stay; a new name raises the panel again.
    const more = [_][]const u8{"SELECT :s, :x"};
    try std.testing.expect(p.prepare(gpa, a, .{}, &more) == null);
    try std.testing.expectEqual(@as(usize, 2), p.items.items.len);
    try std.testing.expectEqualStrings("o'k", p.items.items[0].value.text());

    // No parameters: the panel goes away and the statements run as they are.
    const none = [_][]const u8{"SELECT 1"};
    try std.testing.expectEqualStrings("SELECT 1", p.prepare(gpa, a, .{}, &none).?[0]);
    try std.testing.expect(!p.open);
}
