//! A session's tab bar: switching, closing, pinning, and opening again what was
//! closed. Pinned tabs sit first and survive every closing command.
const std = @import("std");
const ui = @import("myzig").ui;
const Session = @import("session.zig").Session;
const Tab = @import("session.zig").Tab;

/// What a closed tab needs to open again.
pub const Closed = struct {
    query: bool,
    /// The table's name, or the query's text.
    text: []u8,
    /// The table's filter.
    filter: []u8,
};

const max_closed = 20;
/// The most characters a tab's name shows.
const label_chars = 36;

pub fn pinnedOf(t: Tab) ?*bool {
    return switch (t) {
        .table => |tt| &tt.pinned,
        .query => |q| &q.pinned,
        else => null,
    };
}

fn isPinned(t: Tab) bool {
    return if (pinnedOf(t)) |p| p.* else false;
}

fn remember(s: *Session, t: Tab) void {
    const gpa = s.env.gpa;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const closed: Closed = switch (t) {
        .table => |tt| .{ .query = false, .text = gpa.dupe(u8, tt.name) catch return, .filter = gpa.dupe(u8, tt.applied.items) catch return },
        .query => |q| blk: {
            const text = q.code.area.text(arena.allocator());
            if (std.mem.trim(u8, text, " \t\r\n").len == 0) return;
            break :blk .{ .query = true, .text = gpa.dupe(u8, text) catch return, .filter = &.{} };
        },
        else => return,
    };
    if (s.closed.items.len >= max_closed) free(s, s.closed.orderedRemove(0));
    s.closed.append(gpa, closed) catch free(s, closed);
}

fn free(s: *Session, c: Closed) void {
    s.env.gpa.free(c.text);
    s.env.gpa.free(c.filter);
}

pub fn deinit(s: *Session) void {
    for (s.closed.items) |c| free(s, c);
    s.closed.deinit(s.env.gpa);
}

/// Closes a tab because the user asked: a pinned one stays.
pub fn closeByUser(s: *Session, i: usize) void {
    if (i >= s.tabs.items.len or isPinned(s.tabs.items[i])) return;
    remember(s, s.tabs.items[i]);
    s.closeTab(i);
}

/// Closes every tab that isn't pinned and isn't `keep`.
fn closeOthers(s: *Session, keep: ?usize) void {
    const kept = if (keep) |k| (if (k < s.tabs.items.len) s.tabs.items[k] else null) else null;
    var i = s.tabs.items.len;
    while (i > 0) {
        i -= 1;
        const t = s.tabs.items[i];
        if (kept != null and std.meta.eql(kept.?, t)) continue;
        closeByUser(s, i);
    }
    if (kept) |k| for (s.tabs.items, 0..) |t, n| if (std.meta.eql(k, t)) {
        s.active = n;
    };
}

/// Pins or unpins a tab, moving it to the end of the pinned ones.
pub fn togglePin(s: *Session, i: usize) void {
    if (i >= s.tabs.items.len) return;
    const t = s.tabs.items[i];
    const p = pinnedOf(t) orelse return;
    const active = if (s.active < s.tabs.items.len) s.tabs.items[s.active] else t;
    p.* = !p.*;
    if (t == .table) t.table.preview = false;
    _ = s.tabs.orderedRemove(i);
    var at: usize = 0;
    while (at < s.tabs.items.len and isPinned(s.tabs.items[at])) at += 1;
    s.tabs.insert(s.env.gpa, at, t) catch return;
    for (s.tabs.items, 0..) |o, n| if (std.meta.eql(o, active)) {
        s.active = n;
    };
}

/// Opens the tab closed last.
pub fn reopen(s: *Session) void {
    const c = s.closed.pop() orelse return;
    defer free(s, c);
    if (c.query) {
        s.newQuery(c.text);
        return;
    }
    for (s.tables) |info| if (std.mem.eql(u8, info.name, c.text)) {
        s.openTable(info.name, info.kind, false);
        if (c.filter.len > 0 and s.tabs.items[s.active] == .table) s.tabs.items[s.active].table.setFilter(c.filter);
        return;
    };
}

/// `label`, cut short with an ellipsis past `label_chars` characters.
pub fn shortLabel(a: std.mem.Allocator, label: []const u8) []const u8 {
    var chars: usize = 0;
    var i: usize = 0;
    while (i < label.len) : (chars += 1) {
        if (chars == label_chars) return std.fmt.allocPrint(a, "{s}…", .{label[0..i]}) catch label;
        i += std.unicode.utf8ByteSequenceLength(label[i]) catch 1;
    }
    return label;
}

/// What a tab is known by while it is open.
fn tabKey(t: Tab) usize {
    return switch (t) {
        .table => |p| @intFromPtr(p),
        .query => |p| @intFromPtr(p),
        .key => |p| @intFromPtr(p),
        .history => 1,
        .er => 2,
        .dashboard => 3,
        .search => 4,
    };
}

/// Notes the tab showing, for Back and Forward.
pub fn track(s: *Session) void {
    if (s.active >= s.tabs.items.len) return;
    const now = tabKey(s.tabs.items[s.active]);
    if (s.nav_at < s.nav.items.len and s.nav.items[s.nav_at] == now) return;
    const gpa = s.env.gpa;
    if (s.nav.items.len > 0) s.nav.shrinkRetainingCapacity(s.nav_at + 1);
    s.nav.append(gpa, now) catch return;
    s.nav_at = s.nav.items.len - 1;
}

/// Goes to the tab before (`step` -1) or after (1) in what was looked at, past
/// those since closed.
pub fn go(s: *Session, step: i2) void {
    var at: isize = @intCast(s.nav_at);
    while (true) {
        at += step;
        if (at < 0 or at >= s.nav.items.len) return;
        const key = s.nav.items[@intCast(at)];
        for (s.tabs.items, 0..) |t, i| if (tabKey(t) == key) {
            s.nav_at = @intCast(at);
            s.active = i;
            return;
        };
    }
}

pub fn canGo(s: *const Session, step: i2) bool {
    var at: isize = @intCast(s.nav_at);
    while (true) {
        at += step;
        if (at < 0 or at >= s.nav.items.len) return false;
        const key = s.nav.items[@intCast(at)];
        for (s.tabs.items) |t| if (tabKey(t) == key) return true;
    }
}

/// A table from one click: in the preview tab there is, else in a new one.
pub fn preview(s: *Session, name: []const u8, kind: @import("driver.zig").ObjectKind) void {
    if (!s.env.store.prefs.preview_tabs) return s.openTable(name, kind, false);
    for (s.tabs.items, 0..) |t, i| if (t == .table and std.mem.eql(u8, t.table.name, name)) {
        s.active = i;
        return;
    };
    for (s.tabs.items, 0..) |t, i| if (t == .table and t.table.preview) {
        if (t.table.changes.dirty()) {
            t.table.preview = false;
            continue;
        }
        s.closeTab(i);
        break;
    };
    s.openTable(name, kind, false);
    if (s.tabs.items[s.active] == .table) s.tabs.items[s.active].table.preview = true;
}

/// A second click: the tab stays.
pub fn keepTab(s: *Session, name: []const u8) void {
    for (s.tabs.items) |t| if (t == .table and std.mem.eql(u8, t.table.name, name)) {
        t.table.preview = false;
    };
}

pub fn bar(s: *Session, c: *ui.Context) void {
    const th = c.theme;
    ui.row(c, .{ .width = .fill, .height = .{ .px = 34 }, .align_items = .stretch, .background = th.surface });
    defer ui.end(c);
    ui.row(c, .{ .align_items = .center, .padding = .xy(4, 0) });
    if (ui.button(c, "", .{ .icon = "chevron.left", .size = 11, .variant = .ghost, .disabled = !canGo(s, -1) }).clicked) go(s, -1);
    if (ui.button(c, "", .{ .icon = "chevron.right", .size = 11, .variant = .ghost, .disabled = !canGo(s, 1) }).clicked) go(s, 1);
    ui.end(c);
    ui.row(c, .{ .width = .fill, .height = .fill, .scroll = true, .scrollbar = false, .align_items = .stretch });
    defer ui.end(c);
    var close: ?usize = null;
    const Action = union(enum) { pin: usize, others: usize, all, reopen, send: [2]usize };
    var action: ?Action = null;
    for (s.tabs.items, 0..) |t, i| {
        const active = i == s.active;
        const label, const icon = switch (t) {
            .table => |tt| .{ tt.name, if (tt.kind == .view) "doc.text" else "square.grid.3x3" },
            .query => |q| .{ q.title(c.alloc()), "terminal" },
            .history => .{ "History", "list.bullet" },
            .er => .{ "ER Diagram", "rectangle.split.2x1" },
            .dashboard => .{ "Dashboard", "gauge.with.dots.needle.33percent" },
            .search => .{ "Search Data", "magnifyingglass" },
            .key => |k| .{ k.name, "equal.square" },
        };
        const pinned = isPinned(t);
        ui.keyed(c, i);
        const it = ui.pressable(c, .{
            .direction = .row,
            .height = .fill,
            .padding = .{ .left = 12, .right = 6 },
            .gap = 6,
            .align_items = .center,
            .background = if (active) th.background else null,
        }, if (active) null else th.surface_hover);
        ui.icon(c, if (pinned) "paperclip" else icon, .{ .size = 12, .color = if (active) th.accent else th.muted });
        const shown = shortLabel(c.alloc(), label);
        const previewing = t == .table and t.table.preview;
        ui.text(c, shown, .{ .size = 12, .italic = previewing, .weight = if (active) .medium else .regular, .color = if (active) th.text else th.muted });
        if (!pinned) {
            const x = ui.pressable(c, .{ .padding = .all(3), .radius = 4 }, th.surface_hover);
            ui.icon(c, "xmark", .{ .size = 10, .color = th.muted });
            ui.end(c);
            if (x.clicked) close = i;
        }
        ui.end(c);
        if (it.clicked and close == null) s.active = i;
        if (it.double_clicked and previewing) t.table.preview = false;
        if (shown.len != label.len) ui.tooltip(c, it, label);
        if (ui.contextMenu(c, &s.tab_menu, it)) |m| {
            defer m.end();
            if (pinnedOf(t) != null and m.item(if (pinned) "Unpin Tab" else "Pin Tab", .{ .icon = "paperclip" })) action = .{ .pin = i };
            if (!pinned and m.item("Close Tab", .{ .icon = "xmark" })) close = i;
            if (m.item("Close Other Tabs", .{})) action = .{ .others = i };
            if (m.item("Close All Tabs", .{})) action = .all;
            if (s.closed.items.len > 0 and m.item("Reopen Closed Tab", .{ .shortcut = "⇧⌘T" })) action = .reopen;
            if (t == .query and s.peers.len > 0) if (m.submenu("Move to Connection")) |sub| {
                defer sub.end();
                for (s.peers, 0..) |name, p| {
                    if (name.len > 0 and sub.item(name, .{})) action = .{ .send = .{ i, p } };
                }
            };
        }
        _ = c.leaf(.{ .width = .{ .px = 1 }, .height = .fill, .background = th.border }, .none, null);
    }
    const plus = ui.pressable(c, .{ .padding = .xy(10, 0), .height = .fill, .align_items = .center, .justify = .center }, th.surface_hover);
    ui.icon(c, "plus", .{ .size = 12, .color = th.muted });
    ui.end(c);
    if (plus.clicked) s.newQuery("");
    if (close) |i| {
        closeByUser(s, i);
        c.changed = true;
    }
    if (action) |a| {
        switch (a) {
            .pin => |i| togglePin(s, i),
            .others => |i| closeOthers(s, i),
            .all => closeOthers(s, null),
            .reopen => reopen(s),
            .send => |what| {
                s.moved_tab = what[0];
                s.moved_to = what[1];
            },
        }
        c.changed = true;
    }
}

test "long tab names are cut at a character" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("BM_HIS_TREATMENT_CLASSIFY_LOG", shortLabel(a, "BM_HIS_TREATMENT_CLASSIFY_LOG"));
    const long = "Bảng_điều_trị_phân_loại_nhật_ký_rất_dài_thật_dài";
    const cut = shortLabel(a, long);
    try std.testing.expect(std.unicode.utf8ValidateSlice(cut));
    try std.testing.expect(std.mem.endsWith(u8, cut, "…"));
    try std.testing.expectEqual(@as(usize, label_chars + 1), try std.unicode.utf8CountCodepoints(cut));
}
