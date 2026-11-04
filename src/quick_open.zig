//! Open Quickly: searches the tables, views, routines and saved queries of
//! the connection in one list, and opens the one chosen.
const std = @import("std");
const ui = @import("myzig").ui;
const Session = @import("session.zig").Session;

pub fn view(s: *Session, c: *ui.Context) void {
    if (!s.quick.overlay.open and !s.quick.overlay.shown) return;
    const a = c.alloc();
    const queries = s.env.store.queries.items;
    var items: std.ArrayList(ui.CommandItem) = .empty;
    items.ensureTotalCapacity(a, s.tables.len + s.routines.len + queries.len) catch return;
    for (s.tables) |t| items.appendAssumeCapacity(.{ .title = t.name, .group = if (t.kind == .view) "Views" else "Tables", .icon = if (t.kind == .view) "doc.text" else "square.grid.3x3" });
    for (s.routines) |r| items.appendAssumeCapacity(.{ .title = r.name, .group = "Routines", .keywords = r.kind, .icon = "code" });
    var kept: std.ArrayList(usize) = .empty;
    for (queries, 0..) |q, i| {
        if (q.connection.len > 0 and !std.mem.eql(u8, q.connection, s.saved.name)) continue;
        kept.append(a, i) catch return;
        items.appendAssumeCapacity(.{ .title = q.name, .group = "Saved Queries", .icon = "star.fill" });
    }
    const chosen = ui.commandPalette(c, &s.quick, items.items, .{
        .width = .{ .px = 560 },
        .max_height = 420,
        .label = "Open Quickly",
        .placeholder = "Open a table, routine or saved query…",
        .search_label = "Search tables, routines and saved queries",
        .empty_label = "Nothing has that name.",
    }) orelse return;
    s.quick.close();
    if (chosen < s.tables.len) {
        const t = s.tables[chosen];
        return s.openTable(t.name, t.kind, false);
    }
    const r = chosen - s.tables.len;
    if (r < s.routines.len) return s.newQuery(c.print("{s};", .{s.routines[r].definition}));
    const q = r - s.routines.len;
    if (q < kept.items.len) s.newQuery(queries[kept.items[q]].sql);
}
