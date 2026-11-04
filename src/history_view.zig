//! The query history and the saved queries. History: every statement run,
//! newest first, searched by its text, filtered by connection and status,
//! exported as SQL. Saved: queries kept by name. A double click (or
//! Enter) opens one in a new query tab.
const std = @import("std");
const myzig = @import("myzig");
const ui = myzig.ui;
const store_mod = @import("store.zig");
const Store = store_mod.Store;

pub const History = struct {
    page: usize = 0,
    search: ui.TextBuffer = .{},
    table: ui.TableState = .{},
    saved_table: ui.TableState = .{},
    /// Rows shown, as indexes into the history (or the saved queries).
    rows: std.ArrayList(usize) = .empty,
    clear_alert: ui.OverlayState = .{},
    status: usize = 0,
    every_connection: bool = false,

    pub fn deinit(h: *History, gpa: std.mem.Allocator) void {
        h.rows.deinit(gpa);
    }

    /// Returns the SQL to open in a new tab, when one was chosen.
    pub fn view(h: *History, c: *ui.Context, gpa: std.mem.Allocator, store: *Store, connection: []const u8, io: std.Io) ?[]const u8 {
        const th = c.theme;
        ui.column(c, .{ .width = .fill, .height = .fill });
        defer ui.end(c);
        ui.row(c, .{ .width = .fill, .padding = .xy(10, 6), .gap = 8, .align_items = .center, .background = th.surface });
        _ = ui.segmented(c, &.{ "History", "Saved" }, &h.page);
        _ = ui.textField(c, &h.search, .{ .width = .fill, .size = 13, .placeholder = "Search", .label = "Search" });
        if (h.page == 0) {
            _ = ui.segmented(c, &.{ "All", "OK", "Failed" }, &h.status);
            _ = ui.checkbox(c, "Every connection", &h.every_connection);
            if (ui.button(c, "Export…", .{ .size = 12, .variant = .ghost, .icon = "arrow.up" }).clicked) h.exportSql(c, store, connection, io);
            if (ui.button(c, "Clear…", .{ .size = 12, .variant = .ghost, .icon = "trash" }).clicked) h.clear_alert.show();
        }
        ui.end(c);
        ui.divider(c);
        const open = if (h.page == 0) h.historyList(c, gpa, store, connection) else h.savedList(c, gpa, store, connection);
        switch (ui.alertDialog(c, &h.clear_alert, "Clear the query history?", "Every connection's history will be deleted.", &.{ "Cancel", "Clear" })) {
            .chosen => |b| if (b == 1) store.clearHistory(),
            else => {},
        }
        ui.divider(c);
        ui.row(c, .{ .width = .fill, .padding = .xy(10, 4) });
        ui.text(c, if (h.page == 0) "Double-click or press Enter to open a query in a new tab." else "Enter opens a query in a new tab; Delete removes it.", .{ .size = 11, .color = th.muted });
        ui.end(c);
        return open;
    }

    fn matches(h: *History, e: store_mod.HistoryEntry, connection: []const u8) bool {
        if (!h.every_connection and !std.mem.eql(u8, e.connection, connection)) return false;
        if (h.status == 1 and !e.ok) return false;
        if (h.status == 2 and e.ok) return false;
        const q = h.search.text();
        return q.len == 0 or std.ascii.findIgnoreCase(e.sql, q) != null;
    }

    fn historyList(h: *History, c: *ui.Context, gpa: std.mem.Allocator, store: *Store, connection: []const u8) ?[]const u8 {
        const th = c.theme;
        h.rows.clearRetainingCapacity();
        var i = store.history.items.len;
        while (i > 0) {
            i -= 1;
            if (h.matches(store.history.items[i], connection)) h.rows.append(gpa, i) catch break;
        }
        if (h.rows.items.len == 0) {
            const empty = ui.empty(c, "No queries", "Statements you run show here.", .{});
            empty.end();
            return null;
        }
        const cols = [_]ui.TableColumn{
            .{ .title = "", .width = 28 },
            .{ .title = "Query", .width = 0, .min_width = 200 },
            .{ .title = "Connection", .width = if (h.every_connection) 140 else 0, .hidden = !h.every_connection },
            .{ .title = "Time", .width = 70, .alignment = .end },
            .{ .title = "When", .width = 140 },
        };
        var t = ui.table(c, &h.table, &cols, h.rows.items.len, .{ .row_height = 26 });
        while (t.next()) |row| {
            const e = store.history.items[h.rows.items[row]];
            while (t.cell()) |col| switch (col) {
                0 => ui.icon(c, if (e.ok) "checkmark" else "xmark", .{ .size = 12, .color = if (e.ok) th.success else th.danger }),
                1 => ui.text(c, oneLine(c, e.sql), .{ .size = 12, .mono = true, .color = t.textColor() }),
                2 => ui.text(c, e.connection, .{ .size = 11, .color = th.muted }),
                3 => ui.text(c, c.print("{d} ms", .{e.elapsed_ms}), .{ .size = 11, .color = th.muted }),
                else => ui.text(c, when(c, e.at_ms), .{ .size = 11, .color = th.muted }),
            };
        }
        const r = t.end();
        if (r.submitted) if (h.table.selected) |sel| if (sel < h.rows.items.len) return store.history.items[h.rows.items[sel]].sql;
        return null;
    }

    fn savedList(h: *History, c: *ui.Context, gpa: std.mem.Allocator, store: *Store, connection: []const u8) ?[]const u8 {
        const th = c.theme;
        h.rows.clearRetainingCapacity();
        const q = h.search.text();
        // This connection's first, then the others'.
        for (0..2) |pass| for (store.queries.items, 0..) |sq, i| {
            const mine = std.mem.eql(u8, sq.connection, connection) or sq.connection.len == 0;
            if (mine != (pass == 0)) continue;
            if (q.len > 0 and std.ascii.findIgnoreCase(sq.name, q) == null and std.ascii.findIgnoreCase(sq.sql, q) == null) continue;
            h.rows.append(gpa, i) catch break;
        };
        if (h.rows.items.len == 0) {
            const empty = ui.empty(c, "No saved queries", "Save one from a query tab with Save Query….", .{});
            empty.end();
            return null;
        }
        // "Folder/Name": a folder's queries stay together.
        std.mem.sort(usize, h.rows.items, store, struct {
            fn less(st: *Store, x: usize, y: usize) bool {
                return std.ascii.lessThanIgnoreCase(st.queries.items[x].name, st.queries.items[y].name);
            }
        }.less);
        const cols = [_]ui.TableColumn{
            .{ .title = "Folder", .width = 120 },
            .{ .title = "Name", .width = 200 },
            .{ .title = "Query", .width = 0, .min_width = 200 },
            .{ .title = "Connection", .width = 160 },
        };
        var remove: ?usize = null;
        var t = ui.table(c, &h.saved_table, &cols, h.rows.items.len, .{ .row_height = 26 });
        while (t.next()) |row| {
            const sq = store.queries.items[h.rows.items[row]];
            while (t.cell()) |col| switch (col) {
                0 => ui.text(c, if (std.mem.lastIndexOfScalar(u8, sq.name, '/')) |i| sq.name[0..i] else "", .{ .size = 12, .color = th.muted }),
                1 => ui.text(c, if (std.mem.lastIndexOfScalar(u8, sq.name, '/')) |i| sq.name[i + 1 ..] else sq.name, .{ .size = 13, .weight = .medium, .color = t.textColor() }),
                2 => ui.text(c, oneLine(c, sq.sql), .{ .size = 12, .mono = true, .color = t.textColor() }),
                else => ui.text(c, if (sq.connection.len > 0) sq.connection else "any", .{ .size = 11, .color = th.muted }),
            };
        }
        const r = t.end();
        if (h.saved_table.selected) |sel| if (sel < h.rows.items.len) {
            if (c.shortcut(.{ .key = ui.Shortcut.delete }) or c.shortcut(.{ .key = ui.Shortcut.backspace })) remove = h.rows.items[sel];
        };
        if (remove) |i| store.removeQuery(i);
        if (r.submitted) if (h.saved_table.selected) |sel| if (sel < h.rows.items.len) return store.queries.items[h.rows.items[sel]].sql;
        return null;
    }

    /// Writes the history shown as an SQL file, one statement a line.
    fn exportSql(h: *History, c: *ui.Context, store: *Store, connection: []const u8, io: std.Io) void {
        const a = c.alloc();
        var out: std.ArrayList(u8) = .empty;
        for (store.history.items) |e| if (h.matches(e, connection)) {
            out.print(a, "-- {s} · {s}\n{s};\n\n", .{ when(c, e.at_ms), e.connection, e.sql }) catch return;
        };
        const path = (myzig.dialog.save(a, .{ .title = "Export History", .name = "history.sql", .extensions = &.{"sql"} }) catch null) orelse return;
        std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = out.items }) catch {};
    }
};

fn oneLine(c: *ui.Context, sql: []const u8) []const u8 {
    const out = c.alloc().alloc(u8, @min(sql.len, 200)) catch return sql;
    for (out, sql[0..out.len]) |*o, ch| o.* = if (ch == '\n' or ch == '\r' or ch == '\t') ' ' else ch;
    return out;
}

/// A wall-clock time as a date and time (UTC).
fn when(c: *ui.Context, at_ms: i64) []const u8 {
    const secs: u64 = @intCast(@max(0, @divFloor(at_ms, 1000)));
    const es: std.time.epoch.EpochSeconds = .{ .secs = secs };
    const day = es.getEpochDay().calculateYearDay();
    const md = day.calculateMonthDay();
    const ds = es.getDaySeconds();
    return c.print("{d}-{d:0>2}-{d:0>2} {d:0>2}:{d:0>2}", .{ day.year, md.month.numeric(), md.day_index + 1, ds.getHoursIntoDay(), ds.getMinutesIntoHour() });
}
