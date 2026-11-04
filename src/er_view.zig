//! The ER diagram: the schema's tables as cards of their columns, their
//! foreign keys as lines (a fork at the referencing side, crow's foot
//! notation), laid out in columns by what references what. Cards drag;
//! Reset Layout places them again; Export SVG writes the picture.
const std = @import("std");
const myzig = @import("myzig");
const ui = myzig.ui;
const driver = @import("driver.zig");
const Env = @import("env.zig").Env;

const card_w: f32 = 230;
const head_h: f32 = 30;
const row_h: f32 = 20;
const max_rows = 18;
const gap_x: f32 = 90;
const gap_y: f32 = 36;

const Card = struct {
    name: []const u8,
    columns: []driver.ColumnInfo,
    keys: []driver.ForeignKey,
    x: f32 = 0,
    y: f32 = 0,

    fn height(c: Card) f32 {
        return head_h + row_h * @as(f32, @floatFromInt(@min(c.columns.len, max_rows))) + (if (c.columns.len > max_rows) row_h else 0) + 6;
    }

    /// The y of a column's row, from the card's top (its middle).
    fn rowY(c: Card, column: []const u8) f32 {
        for (c.columns[0..@min(c.columns.len, max_rows)], 0..) |col, i| {
            if (std.mem.eql(u8, col.name, column)) return head_h + row_h * (@as(f32, @floatFromInt(i)) + 0.5);
        }
        return head_h / 2;
    }
};

pub const ErView = struct {
    arena: std.heap.ArenaAllocator,
    cards: []Card = &.{},
    loaded: bool = false,
    dragging: ?usize = null,
    last: ui.Point = .{},
    hover_line: bool = false,
    theme: ui.Theme = ui.Theme.light,

    pub fn init(gpa: std.mem.Allocator) ErView {
        return .{ .arena = .init(gpa) };
    }

    pub fn deinit(e: *ErView) void {
        e.arena.deinit();
    }

    fn find(e: *const ErView, name: []const u8) ?usize {
        for (e.cards, 0..) |c, i| if (std.ascii.eqlIgnoreCase(c.name, name)) return i;
        return null;
    }

    pub fn load(e: *ErView, env: *Env) void {
        e.loaded = true;
        _ = e.arena.reset(.retain_capacity);
        const a = e.arena.allocator();
        const tables = env.conn.tables(a) catch return;
        var cards: std.ArrayList(Card) = .empty;
        for (tables) |t| if (t.kind == .table) {
            cards.append(a, .{
                .name = t.name,
                .columns = env.conn.columns(a, t.name) catch &.{},
                .keys = env.conn.foreignKeys(a, t.name) catch &.{},
            }) catch return;
        };
        e.cards = cards.items;
        e.layout();
    }

    /// Columns by depth: a table goes right of every table it references.
    pub fn layout(e: *ErView) void {
        const n = e.cards.len;
        var depth: [512]usize = @splat(0);
        // Relax a few times (cycles stop at the bound).
        for (0..@min(n, 8)) |_| for (e.cards[0..@min(n, 512)], 0..) |card, i| {
            for (card.keys) |fk| if (e.find(fk.ref_table)) |j| if (j != i and j < 512) {
                depth[i] = @max(depth[i], depth[j] + 1);
            };
        };
        var col_y: [32]f32 = @splat(24);
        for (e.cards[0..@min(n, 512)], 0..) |*card, i| {
            const d = @min(depth[i], 31);
            card.x = 24 + @as(f32, @floatFromInt(d)) * (card_w + gap_x);
            card.y = col_y[d];
            col_y[d] += card.height() + gap_y;
        }
    }

    fn extent(e: *const ErView) ui.Size {
        var w: f32 = 400;
        var h: f32 = 300;
        for (e.cards) |c| {
            w = @max(w, c.x + card_w + 40);
            h = @max(h, c.y + c.height() + 40);
        }
        return .{ .w = w, .h = h };
    }

    pub fn view(e: *ErView, c: *ui.Context, env: *Env) ?[]const u8 {
        if (!e.loaded) e.load(env);
        const th = c.theme;
        e.theme = th;
        var open: ?[]const u8 = null;
        ui.column(c, .{ .width = .fill, .height = .fill });
        defer ui.end(c);
        ui.row(c, .{ .width = .fill, .padding = .xy(10, 6), .gap = 8, .align_items = .center, .background = th.surface });
        ui.textf(c, .{ .size = 13, .weight = .semibold }, "{d} tables", .{e.cards.len});
        ui.text(c, "Drag the cards; double-click one to open it.", .{ .size = 12, .color = th.muted });
        ui.spacer(c);
        if (ui.button(c, "Reset Layout", .{ .size = 12, .variant = .ghost, .icon = "square.grid.2x2" }).clicked) e.layout();
        if (ui.button(c, "Reload", .{ .size = 12, .variant = .ghost, .icon = "arrow.clockwise" }).clicked) e.load(env);
        if (ui.button(c, "Export SVG…", .{ .size = 12, .icon = "arrow.up" }).clicked) e.exportSvg(c, env);
        ui.end(c);
        ui.divider(c);

        const size = e.extent();
        // Scrolls both ways: a column around a row around the drawing.
        ui.scroll(c, .{ .width = .fill, .grow = 1, .height = .fill });
        ui.row(c, .{ .width = .fill, .scroll = true });
        ui.column(c, .{ .width = .{ .px = size.w }, .height = .{ .px = size.h } });
        ui.column(c, .{ .absolute = true });
        _ = ui.canvas(c, size, .{}, e, drawLines);
        ui.end(c);
        // Drags move the card held, by the pointer's moves.
        if (e.dragging) |i| {
            if (c.input.down and i < e.cards.len) {
                e.cards[i].x = @max(0, e.cards[i].x + c.input.mouse.x - e.last.x);
                e.cards[i].y = @max(0, e.cards[i].y + c.input.mouse.y - e.last.y);
                e.last = c.input.mouse;
                c.wants_moves = true;
            } else e.dragging = null;
        }
        for (e.cards, 0..) |card, i| {
            ui.keyed(c, i);
            const it = ui.pressable(c, .{
                .absolute = true,
                .offset = .{ .x = card.x, .y = card.y },
                .width = .{ .px = card_w },
                .radius = 8,
                .background = th.surface,
                .border = if (e.dragging == i) th.accent else th.border,
                .shadow = .{ .color = th.shadow.alpha(0.6), .blur = 10, .y = 3 },
                .clip = true,
            }, null);
            ui.row(c, .{ .width = .fill, .height = .{ .px = head_h }, .padding = .xy(10, 0), .gap = 6, .align_items = .center, .background = th.accent.alpha(0.14) });
            ui.icon(c, "square.grid.3x3", .{ .size = 12, .color = th.accent });
            ui.text(c, card.name, .{ .size = 13, .weight = .semibold });
            ui.end(c);
            for (card.columns[0..@min(card.columns.len, max_rows)]) |col| {
                ui.row(c, .{ .width = .fill, .height = .{ .px = row_h }, .padding = .xy(10, 0), .gap = 6, .align_items = .center });
                var is_fk = false;
                for (card.keys) |fk| is_fk = is_fk or std.mem.eql(u8, fk.column, col.name);
                ui.text(c, if (col.primary_key) "PK" else if (is_fk) "FK" else "", .{ .size = 9, .weight = .bold, .color = if (col.primary_key) th.warning else th.accent });
                ui.text(c, col.name, .{ .size = 12, .mono = true, .weight = if (col.primary_key) .semibold else .regular });
                ui.spacer(c);
                ui.text(c, col.type_name, .{ .size = 10, .color = th.muted, .mono = true });
                ui.end(c);
            }
            if (card.columns.len > max_rows) ui.text(c, c.print("  … {d} more", .{card.columns.len - max_rows}), .{ .size = 11, .color = th.muted });
            ui.end(c);
            if (it.pressed and c.input.pressed) {
                e.dragging = i;
                e.last = c.input.mouse;
            }
            if (it.double_clicked) open = card.name;
        }
        ui.end(c);
        ui.end(c);
        ui.end(c);
        return open;
    }

    fn drawLines(e: *ErView, p: *ui.Painter) void {
        const color = e.theme.accent.alpha(0.75);
        for (e.cards) |from| for (from.keys) |fk| {
            const j = e.find(fk.ref_table) orelse continue;
            const to = e.cards[j];
            const left_to_right = to.x + card_w / 2 < from.x + card_w / 2;
            // From the referencing column to the referenced one.
            const fx = if (left_to_right) from.x else from.x + card_w;
            const fy = from.y + from.rowY(fk.column);
            const tx = if (left_to_right) to.x + card_w else to.x;
            const ty = to.y + to.rowY(fk.ref_column);
            const dir: f32 = if (left_to_right) -1 else 1;
            var line = p.path();
            line.moveTo(fx, fy);
            const bend = @max(40, @abs(tx - fx) / 2);
            line.cubicTo(fx + dir * bend, fy, tx - dir * bend, ty, tx, ty);
            p.stroke(&line, .color(color), .{ .width = 1.5 });
            // Many: a crow's foot at the referencing card.
            p.line(fx + dir * 12, fy, fx, fy - 6, 1.5, color);
            p.line(fx + dir * 12, fy, fx, fy + 6, 1.5, color);
            // One: a bar at the referenced card.
            p.line(tx - dir * 8, ty - 6, tx - dir * 8, ty + 6, 1.5, color);
        };
    }

    fn exportSvg(e: *ErView, c: *ui.Context, env: *Env) void {
        const a = c.alloc();
        const size = e.extent();
        var out: std.ArrayList(u8) = .empty;
        out.print(a, "<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"{d}\" height=\"{d}\" font-family=\"sans-serif\">\n<rect width=\"100%\" height=\"100%\" fill=\"#ffffff\"/>\n", .{ size.w, size.h }) catch return;
        for (e.cards) |from| for (from.keys) |fk| {
            const j = e.find(fk.ref_table) orelse continue;
            const to = e.cards[j];
            const ltr = to.x + card_w / 2 < from.x + card_w / 2;
            const fx = if (ltr) from.x else from.x + card_w;
            const tx = if (ltr) to.x + card_w else to.x;
            const fy = from.y + from.rowY(fk.column);
            const ty = to.y + to.rowY(fk.ref_column);
            const dir: f32 = if (ltr) -1 else 1;
            const bend = @max(40, @abs(tx - fx) / 2);
            out.print(a, "<path d=\"M{d:.1} {d:.1} C{d:.1} {d:.1} {d:.1} {d:.1} {d:.1} {d:.1}\" stroke=\"#0a84ff\" fill=\"none\" stroke-width=\"1.5\"/>\n", .{ fx, fy, fx + dir * bend, fy, tx - dir * bend, ty, tx, ty }) catch return;
        };
        for (e.cards) |card| {
            out.print(a, "<g transform=\"translate({d:.1},{d:.1})\">\n<rect width=\"{d}\" height=\"{d:.1}\" rx=\"8\" fill=\"#fff\" stroke=\"#d2d2d7\"/>\n<rect width=\"{d}\" height=\"{d}\" rx=\"8\" fill=\"#e6f1ff\"/>\n", .{ card.x, card.y, card_w, card.height(), card_w, head_h }) catch return;
            out.print(a, "<text x=\"10\" y=\"20\" font-size=\"13\" font-weight=\"bold\">{s}</text>\n", .{xmlSafe(a, card.name)}) catch return;
            for (card.columns[0..@min(card.columns.len, max_rows)], 0..) |col, i| {
                const y = head_h + row_h * @as(f32, @floatFromInt(i)) + 14;
                out.print(a, "<text x=\"10\" y=\"{d:.1}\" font-size=\"11\" font-family=\"monospace\">{s}{s}</text><text x=\"{d}\" y=\"{d:.1}\" font-size=\"10\" fill=\"#6e6e73\" text-anchor=\"end\">{s}</text>\n", .{ y, if (col.primary_key) "🔑 " else "", xmlSafe(a, col.name), card_w - 10, y, xmlSafe(a, col.type_name) }) catch return;
            }
            out.appendSlice(a, "</g>\n") catch return;
        }
        out.appendSlice(a, "</svg>\n") catch return;
        const path = (myzig.dialog.save(a, .{ .title = "Export ER Diagram", .name = "schema.svg", .extensions = &.{"svg"} }) catch null) orelse return;
        std.Io.Dir.cwd().writeFile(env.io, .{ .sub_path = path, .data = out.items }) catch return;
        _ = env.toasts.add(.{ .title = "Exported", .description = path, .kind = .success });
    }
};

fn xmlSafe(a: std.mem.Allocator, s: []const u8) []const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (s) |ch| switch (ch) {
        '<' => out.appendSlice(a, "&lt;") catch {},
        '>' => out.appendSlice(a, "&gt;") catch {},
        '&' => out.appendSlice(a, "&amp;") catch {},
        '"' => out.appendSlice(a, "&quot;") catch {},
        else => out.append(a, ch) catch {},
    };
    return out.items;
}
