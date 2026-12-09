//! The session's sidebar: the schema chooser, the tables (or keys) with
//! their menu, the routines and triggers, and dropping a table.
const std = @import("std");
const myzig = @import("myzig");
const ui = myzig.ui;
const driver = @import("driver.zig");
const Session = @import("session.zig").Session;
const object_sql = @import("object_sql.zig");
const tabs_mod = @import("session_tabs.zig");

pub fn sidebar(s: *Session, c: *ui.Context) void {
    const th = c.theme;
    ui.column(c, .{ .width = .fill, .height = .fill, .background = th.surface });
    defer ui.end(c);
    if (s.schemas.names.len > 1) {
        ui.row(c, .{ .width = .fill, .padding = .{ .left = 10, .right = 10, .top = 8 } });
        if (ui.select(c, &s.schema_choice, s.schemas.names, &s.schema_box, .{ .width = .fill, .size = 13, .label = "Schema" }).changed) s.useSchema(s.schemas.names[s.schema_choice]);
        ui.end(c);
    }
    ui.row(c, .{ .width = .fill, .padding = .xy(10, 8) });
    _ = ui.textField(c, &s.table_search, .{ .width = .fill, .size = 13, .placeholder = "Filter tables", .label = "Filter tables" });
    ui.end(c);
    if (s.schema_error.len > 0) {
        ui.column(c, .{ .padding = .all(12) });
        ui.text(c, s.schema_error, .{ .size = 12, .color = th.danger, .wrap = true });
        ui.end(c);
    }
    const q = s.table_search.text();
    var shown: std.ArrayList(usize) = .empty;
    for (s.tables, 0..) |t, i| {
        if (q.len > 0 and std.ascii.findIgnoreCase(t.name, q) == null) continue;
        shown.append(c.alloc(), i) catch break;
    }
    if (s.saved.kind.sql() and q.len == 0) shortcutRows(s, c);
    ui.row(c, .{ .width = .fill, .padding = .{ .left = 12, .right = 8, .bottom = 4 }, .align_items = .center });
    ui.textf(c, .{ .size = 11, .weight = .semibold, .color = th.muted }, "{s} · {d}", .{ if (s.saved.kind.sql()) "TABLES" else if (s.saved.kind == .seaweedfs) "FILES" else "KEYS", shown.items.len });
    ui.spacer(c);
    if (!s.saved.read_only and s.saved.kind.tableTabs() and ui.button(c, "", .{ .icon = "plus", .size = 11, .variant = .ghost }).clicked) s.creator.startCreate(s.env.conn.dialect);
    ui.end(c);
    const active_name: []const u8 = if (s.active < s.tabs.items.len and s.tabs.items[s.active] == .table) s.tabs.items[s.active].table.name else "";
    var rows = ui.list(c, .{ .count = shown.items.len, .row_height = 28 });
    while (rows.next()) |row| {
        const t = s.tables[shown.items[row]];
        const current = std.mem.eql(u8, t.name, active_name);
        ui.key(c, t.name);
        const it = ui.pressable(c, .{
            .direction = .row,
            .width = .fill,
            .height = .{ .px = 28 },
            .padding = .xy(12, 0),
            .gap = 8,
            .align_items = .center,
            .radius = 6,
            .background = if (current) th.accent.alpha(0.16) else null,
        }, th.surface_hover);
        ui.icon(c, if (t.kind == .view) "doc.text" else "square.grid.3x3", .{ .size = 13, .color = if (t.kind == .view) th.warning else th.accent });
        ui.text(c, t.name, .{ .size = 13 });
        ui.end(c);
        if (it.clicked) tabs_mod.preview(s, t.name, t.kind);
        if (it.double_clicked) tabs_mod.keepTab(s, t.name);
        if (ui.contextMenu(c, &s.table_menu, it)) |m| {
            defer m.end();
            if (m.item("Open", .{})) s.openTable(t.name, t.kind, false);
            if (!s.saved.kind.sql()) {
                if (m.item("Copy Name", .{ .icon = "doc.on.doc" })) c.clipboard.write(c.clipboard.ctx, t.name);
                continue;
            }
            if (m.item("Structure", .{})) s.openTable(t.name, t.kind, true);
            if (m.item("New Query", .{ .icon = "square.and.pencil" })) {
                const name = s.env.conn.quoteIdent(c.alloc(), t.name) catch t.name;
                const limit = s.env.store.prefs.rows_per_page;
                const sql = switch (s.env.conn.dialect.paging) {
                    .limit => c.print("SELECT * FROM {s} LIMIT {d};", .{ name, limit }),
                    .offset_fetch => c.print("SELECT TOP {d} * FROM {s};", .{ limit, name }),
                    .fetch_first, .rownum => c.print("SELECT * FROM {s} WHERE ROWNUM <= {d};", .{ name, limit }),
                };
                s.newQuery(sql);
            }
            if (s.saved.kind.tableTabs() and m.item("Build Join…", .{ .icon = "arrow.triangle.branch" })) s.join.open(&s.env, t.name);
            if (s.saved.kind.tableTabs() and m.item("Copy to Another Connection…", .{ .icon = "arrow.right.square" })) s.transfer.open(t.name);
            if (m.item("Copy Name", .{ .icon = "doc.on.doc" })) c.clipboard.write(c.clipboard.ctx, t.name);
            if (m.item(if (s.env.store.isFavorite(s.saved.id, t.name)) "Remove from Favorites" else "Add to Favorites", .{ .icon = "star.fill" })) s.env.store.toggleFavorite(s.saved.id, t.name);
            if (m.item("Show CREATE", .{ .icon = "chevron.left.forwardslash.chevron.right" })) {
                if (s.env.conn.ddl(c.alloc(), t.name) catch null) |text| s.newQuery(c.print("{s};", .{text}));
            }
            if (!s.saved.read_only) {
                m.separator();
                if (t.kind == .table and s.saved.kind.tableTabs() and m.item("Import Data…", .{ .icon = "doc.text" })) s.importer.start(&s.env, t.name);
                if (t.kind == .table and s.saved.kind.tableTabs()) {
                    const quoted = s.env.conn.quoteIdent(c.alloc(), t.name) catch t.name;
                    if (m.item("New View from This Table", .{})) s.newQuery(object_sql.createView(c.alloc(), quoted) catch "");
                    if (m.item("Generate Test Rows…", .{})) s.test_rows.open(s.env.gpa, t.name);
                    const upkeep = object_sql.maintenance(c.alloc(), s.saved.kind, t.name, quoted) catch &.{};
                    if (upkeep.len > 0) if (m.submenu("Maintenance")) |sub| {
                        defer sub.end();
                        for (upkeep) |item| if (sub.item(item.label, .{})) s.newQuery(item.sql);
                    };
                    if (m.item("Empty the Table…", .{ .icon = "trash" })) s.newQuery(object_sql.truncate(c.alloc(), s.saved.kind, quoted) catch "");
                }
                if (m.item(if (t.kind == .view) "Drop View…" else "Drop Table…", .{ .icon = "trash" })) {
                    s.drop_name.clearRetainingCapacity();
                    s.drop_name.appendSlice(s.env.gpa, t.name) catch {};
                    s.drop_alert.show();
                }
            }
        }
    }
    rows.end();
    _ = s.creator.newTableDialog(c, &s.env);
    _ = s.creator.reviewDialog(c, &s.env);
    routinesList(s, c, q);
    dropDialog(s, c);
    if (s.importer.view(c, &s.env)) {
        for (s.tabs.items) |t| if (t == .table and std.mem.eql(u8, t.table.name, s.importer.table)) t.table.reload();
    }
}

/// The favorites and the tables opened lately, above the list of all. Only
/// tables of the schema showing appear.
fn shortcutRows(s: *Session, c: *ui.Context) void {
    const store = s.env.store;
    const id = s.saved.id;
    var any = false;
    for (store.favorites.items) |f| if (f.connection == id and shownInfo(s, f.table) != null) {
        if (!any) heading(c, "FAVORITES");
        any = true;
        tableRow(s, c, f.table, "fav-", "star.fill");
    };
    any = false;
    var i = store.recents.items.len;
    var count: usize = 0;
    while (i > 0 and count < 5) {
        i -= 1;
        const r = store.recents.items[i];
        if (r.connection != id or store.isFavorite(id, r.table) or shownInfo(s, r.table) == null) continue;
        if (!any) heading(c, "RECENT");
        any = true;
        count += 1;
        tableRow(s, c, r.table, "rec-", "arrow.clockwise");
    }
}

fn shownInfo(s: *Session, name: []const u8) ?driver.TableInfo {
    for (s.tables) |t| if (std.mem.eql(u8, t.name, name)) return t;
    return null;
}

fn heading(c: *ui.Context, text: []const u8) void {
    ui.row(c, .{ .width = .fill, .padding = .{ .left = 12, .right = 8, .top = 2, .bottom = 2 } });
    ui.text(c, text, .{ .size = 11, .weight = .semibold, .color = c.theme.muted });
    ui.end(c);
}

fn tableRow(s: *Session, c: *ui.Context, name: []const u8, prefix: []const u8, icon: []const u8) void {
    const th = c.theme;
    const info = shownInfo(s, name) orelse return;
    ui.key(c, c.print("{s}{s}", .{ prefix, name }));
    const it = ui.pressable(c, .{ .direction = .row, .width = .fill, .height = .{ .px = 26 }, .padding = .xy(12, 0), .gap = 8, .align_items = .center, .radius = 6 }, th.surface_hover);
    ui.icon(c, icon, .{ .size = 12, .color = th.warning });
    ui.text(c, name, .{ .size = 13 });
    ui.end(c);
    if (it.clicked) s.openTable(info.name, info.kind, false);
    if (ui.contextMenu(c, &s.table_menu, it)) |m| {
        defer m.end();
        if (m.item("Open", .{})) s.openTable(info.name, info.kind, false);
        if (m.item(if (s.env.store.isFavorite(s.saved.id, name)) "Remove from Favorites" else "Add to Favorites", .{ .icon = "star.fill" })) s.env.store.toggleFavorite(s.saved.id, name);
    }
}

/// Triggers (and functions, where there are any) under the tables.
fn routinesList(s: *Session, c: *ui.Context, q: []const u8) void {
    if (s.routines.len == 0) return;
    const th = c.theme;
    const head = ui.pressable(c, .{ .direction = .row, .width = .fill, .padding = .{ .left = 12, .right = 12, .top = 8, .bottom = 4 }, .gap = 4, .align_items = .center }, null);
    ui.icon(c, if (s.routines_open) "chevron.down" else "chevron.right", .{ .size = 10, .color = th.muted });
    ui.textf(c, .{ .size = 11, .weight = .semibold, .color = th.muted }, "{s} · {d}", .{ if (s.env.saved.kind == .sqlite) "TRIGGERS" else "ROUTINES & TRIGGERS", s.routines.len });
    ui.end(c);
    if (head.clicked) s.routines_open = !s.routines_open;
    if (!s.routines_open) return;
    ui.column(c, .{ .width = .fill, .max_height = 200, .scroll = true });
    defer ui.end(c);
    for (s.routines) |r| {
        if (q.len > 0 and std.ascii.findIgnoreCase(r.name, q) == null) continue;
        ui.key(c, r.name);
        const it = ui.pressable(c, .{ .direction = .row, .width = .fill, .height = .{ .px = 26 }, .padding = .xy(12, 0), .gap = 8, .align_items = .center, .radius = 6 }, th.surface_hover);
        ui.icon(c, if (std.mem.eql(u8, r.kind, "trigger")) "flame" else "code", .{ .size = 12, .color = th.warning });
        ui.text(c, r.name, .{ .size = 12 });
        if (r.table.len > 0) ui.text(c, c.print("on {s}", .{r.table}), .{ .size = 11, .color = th.muted });
        ui.end(c);
        if (it.double_clicked) s.newQuery(c.print("{s};", .{r.definition}));
        if (ui.contextMenu(c, &s.routine_menu, it)) |m| {
            defer m.end();
            if (m.item("Open in Editor", .{ .icon = "square.and.pencil" })) s.newQuery(c.print("{s};", .{r.definition}));
            if (m.item("Copy Definition", .{ .icon = "doc.on.doc" })) c.clipboard.write(c.clipboard.ctx, r.definition);
            if (r.table.len > 0 and m.item("Open Table", .{})) s.openTable(r.table, .table, false);
        }
    }
}

fn dropDialog(s: *Session, c: *ui.Context) void {
    const name = s.drop_name.items;
    switch (ui.alertDialog(c, &s.drop_alert, c.print("Drop “{s}”?", .{name}), "The table and all of its rows will be deleted. You can't undo this.", &.{ "Cancel", "Drop" })) {
        .chosen => |b| if (b == 1) {
            var kind: driver.ObjectKind = .table;
            for (s.tables) |t| if (std.mem.eql(u8, t.name, name)) {
                kind = t.kind;
            };
            const sql = c.print("DROP {s} {s}", .{ if (kind == .view) "VIEW" else "TABLE", s.env.conn.quoteIdent(c.alloc(), name) catch return });
            s.env.stopCounts();
            if (s.env.exec(sql, &.{})) {
                var i = s.tabs.items.len;
                while (i > 0) {
                    i -= 1;
                    if (s.tabs.items[i] == .table and std.mem.eql(u8, s.tabs.items[i].table.name, name)) s.closeTab(i);
                }
                s.reloadSchema();
                s.env.info("Dropped");
            } else s.env.fail("Couldn't drop it");
        },
        else => {},
    }
}
