//! A Redis key's tab: its type, length and expiry over its value laid out
//! by type (a string's text, a hash's fields, a list by index, a set's
//! members, a sorted set with scores, a stream's entries), 500 at a time
//! with Load More. A string can be edited; any key deleted or given a TTL.
const std = @import("std");
const ui = @import("myzig").ui;
const driver = @import("driver.zig");
const Env = @import("env.zig").Env;
const Grid = @import("grid.zig").Grid;

const page = 500;

pub const KeyTab = struct {
    env: *Env,
    name: []u8,
    kind: []const u8 = "",
    ttl: i64 = -1,
    length: i64 = 0,
    rs: ?driver.ResultSet = null,
    loaded: bool = false,
    limit: usize = page,
    grid: Grid,
    value: ?ui.TextArea = null,
    error_text: std.ArrayList(u8) = .empty,
    ttl_buf: ui.TextBuffer = .{},
    delete_alert: ui.OverlayState = .{},
    arena: std.heap.ArenaAllocator,

    pub fn create(env: *Env, name: []const u8) *KeyTab {
        const t = env.gpa.create(KeyTab) catch @panic("OOM");
        t.* = .{ .env = env, .name = env.gpa.dupe(u8, name) catch @panic("OOM"), .grid = .init(env.gpa), .arena = .init(env.gpa) };
        return t;
    }

    pub fn destroy(t: *KeyTab) void {
        const gpa = t.env.gpa;
        if (t.rs) |*r| r.deinit();
        if (t.value) |*v| v.deinit();
        t.grid.deinit();
        t.error_text.deinit(gpa);
        t.arena.deinit();
        gpa.free(t.name);
        gpa.destroy(t);
    }

    fn one(t: *KeyTab, line: []const u8) ?driver.ResultSet {
        return t.env.conn.run(t.env.gpa, line, &.{.{ .text = t.name }}) catch {
            t.error_text.clearRetainingCapacity();
            t.error_text.appendSlice(t.env.gpa, t.env.conn.lastError()) catch {};
            return null;
        };
    }

    fn scalar(t: *KeyTab, line: []const u8) []const u8 {
        var r = t.one(line) orelse return "";
        defer r.deinit();
        if (r.row_count == 0) return "";
        return t.arena.allocator().dupe(u8, r.cell(0, r.columns.len - 1).text) catch "";
    }

    pub fn reload(t: *KeyTab) void {
        t.loaded = true;
        t.error_text.clearRetainingCapacity();
        _ = t.arena.reset(.retain_capacity);
        t.kind = t.scalar("TYPE ?");
        t.ttl = std.fmt.parseInt(i64, t.scalar("TTL ?"), 10) catch -1;
        var buf: [64]u8 = undefined;
        const end = std.fmt.bufPrint(&buf, "{d}", .{t.limit - 1}) catch "499";
        const a = t.arena.allocator();
        const k = t.kind;
        const line: []const u8 = if (std.mem.eql(u8, k, "string"))
            "GET ?"
        else if (std.mem.eql(u8, k, "hash"))
            "HGETALL ?"
        else if (std.mem.eql(u8, k, "list"))
            std.fmt.allocPrint(a, "LRANGE ? 0 {s}", .{end}) catch "LRANGE ? 0 499"
        else if (std.mem.eql(u8, k, "set"))
            "SMEMBERS ?"
        else if (std.mem.eql(u8, k, "zset"))
            std.fmt.allocPrint(a, "ZRANGE ? 0 {s} WITHSCORES", .{end}) catch "ZRANGE ? 0 499 WITHSCORES"
        else if (std.mem.eql(u8, k, "stream"))
            std.fmt.allocPrint(a, "XRANGE ? - + COUNT {d}", .{t.limit}) catch "XRANGE ? - + COUNT 500"
        else
            "TYPE ?";
        const len_cmd: []const u8 = if (std.mem.eql(u8, k, "string")) "STRLEN ?" else if (std.mem.eql(u8, k, "hash")) "HLEN ?" else if (std.mem.eql(u8, k, "list")) "LLEN ?" else if (std.mem.eql(u8, k, "set")) "SCARD ?" else if (std.mem.eql(u8, k, "zset")) "ZCARD ?" else if (std.mem.eql(u8, k, "stream")) "XLEN ?" else "EXISTS ?";
        t.length = std.fmt.parseInt(i64, t.scalar(len_cmd), 10) catch 0;
        if (t.rs) |*old| old.deinit();
        t.rs = t.one(line);
        t.grid.reset();
        if (std.mem.eql(u8, k, "string")) {
            if (t.value) |*v| v.deinit();
            const v = if (t.rs) |*r| (if (r.row_count > 0) r.cell(0, 0).text else "") else "";
            t.value = .init(t.env.gpa, v);
        }
        var tb: [32]u8 = undefined;
        t.ttl_buf.set(if (t.ttl >= 0) std.fmt.bufPrint(&tb, "{d}", .{t.ttl}) catch "" else "");
    }

    fn writes(t: *KeyTab) bool {
        if (t.env.saved.level() == .read_only) {
            _ = t.env.toasts.add(.{ .title = "Read-only connection", .kind = .@"error" });
            return false;
        }
        return true;
    }

    pub fn view(t: *KeyTab, c: *ui.Context) void {
        if (!t.loaded) t.reload();
        const th = c.theme;
        ui.column(c, .{ .width = .fill, .height = .fill });
        defer ui.end(c);
        ui.row(c, .{ .width = .fill, .padding = .xy(10, 6), .gap = 10, .align_items = .center, .background = th.surface });
        ui.badge(c, if (t.kind.len > 0) t.kind else "?", th.accent);
        ui.text(c, t.name, .{ .size = 13, .weight = .semibold, .mono = true });
        ui.textf(c, .{ .size = 12, .color = th.muted }, "{d} {s}", .{ t.length, if (std.mem.eql(u8, t.kind, "string")) "bytes" else "items" });
        ui.spacer(c);
        ui.text(c, "TTL", .{ .size = 12, .color = th.muted });
        const f = ui.textField(c, &t.ttl_buf, .{ .width = .{ .px = 90 }, .size = 12, .placeholder = "none", .label = "TTL in seconds" });
        if (f.submitted and t.writes()) {
            const v = std.mem.trim(u8, t.ttl_buf.text(), " ");
            const line = if (v.len == 0) "PERSIST ?" else c.print("EXPIRE ? {s}", .{v});
            if (!t.env.exec(line, &.{.{ .text = t.name }})) t.env.fail("Couldn't set the TTL");
            t.reload();
        }
        if (ui.button(c, "", .{ .size = 12, .icon = "arrow.clockwise", .variant = .ghost }).clicked) t.reload();
        if (ui.button(c, "Delete…", .{ .size = 12, .icon = "trash", .variant = .ghost }).clicked) t.delete_alert.show();
        ui.end(c);
        ui.divider(c);
        if (t.error_text.items.len > 0) ui.text(c, t.error_text.items, .{ .size = 12, .color = th.danger, .wrap = true });
        if (std.mem.eql(u8, t.kind, "string")) {
            if (t.value) |*v| {
                ui.column(c, .{ .width = .fill, .grow = 1, .padding = .all(10), .gap = 8 });
                _ = ui.textArea(c, v, .{ .height = .fill, .mono = true, .size = 13 });
                if (ui.button(c, "Save", .{ .size = 12, .variant = .primary }).clicked and t.writes()) {
                    // SET keeps no TTL: KEEPTTL keeps it.
                    if (t.env.exec("SET ? ? KEEPTTL", &.{ .{ .text = t.name }, .{ .text = v.text(c.alloc()) } })) t.env.info("Saved") else t.env.fail("Couldn't save");
                    t.reload();
                }
                ui.end(c);
            }
        } else if (t.rs) |*rs| {
            ui.column(c, .{ .width = .fill, .grow = 1, .height = .fill });
            _ = t.grid.view(c, rs, .{});
            ui.end(c);
            if (t.length > @as(i64, @intCast(rs.row_count)) and !std.mem.eql(u8, t.kind, "hash") and !std.mem.eql(u8, t.kind, "set")) {
                ui.row(c, .{ .padding = .xy(10, 6), .gap = 8, .align_items = .center });
                ui.textf(c, .{ .size = 12, .color = th.muted }, "{d} of {d} shown", .{ rs.row_count, t.length });
                if (ui.button(c, "Load More", .{ .size = 12 }).clicked) {
                    t.limit += page;
                    t.reload();
                }
                ui.end(c);
            }
        }
        switch (ui.alertDialog(c, &t.delete_alert, c.print("Delete “{s}”?", .{t.name}), "The key and its value will be deleted.", &.{ "Cancel", "Delete" })) {
            .chosen => |b| if (b == 1 and t.writes()) {
                if (t.env.exec("DEL ?", &.{.{ .text = t.name }})) {
                    t.env.info("Deleted");
                    t.env.schema_dirty = true;
                } else t.env.fail("Couldn't delete");
                t.reload();
            },
            else => {},
        }
    }
};
