//! The Search Data tab: a value, which tables to look in, and the tables that
//! hold it, each opening with the matching rows. Where counting is slow, a
//! table filter is asked for first, since every table is read.
const std = @import("std");
const ui = @import("myzig").ui;
const driver = @import("driver.zig");
const connect = @import("connect.zig");
const search = @import("db_search.zig");
const Env = @import("env.zig").Env;

pub const SearchView = struct {
    gpa: std.mem.Allocator,
    value: ui.TextBuffer = .{},
    filter: ui.TextBuffer = .{},
    /// 0: contains, 1: the whole value.
    mode: usize = 0,
    mode_set: bool = false,
    views: bool = false,
    job: ?*search.Job = null,
    /// The search that ended, to show its hits.
    last: ?*search.Job = null,

    pub fn init(gpa: std.mem.Allocator) SearchView {
        return .{ .gpa = gpa };
    }

    pub fn deinit(s: *SearchView) void {
        if (s.job) |j| {
            j.on_done = null;
            j.cancel();
        }
        s.job = null;
        s.dropLast();
    }

    fn dropLast(s: *SearchView) void {
        if (s.last) |j| j.destroy();
        s.last = null;
    }

    fn finished(ctx: *anyopaque, job: *search.Job) void {
        const s: *SearchView = @ptrCast(@alignCast(ctx));
        s.job = null;
        s.dropLast();
        s.last = job;
        if (job.ctx_window) |w| {
            const env: *Env = @ptrCast(@alignCast(w));
            env.redraw();
        }
    }

    fn chosen(s: *SearchView, a: std.mem.Allocator, tables: []const driver.TableInfo) []const []const u8 {
        const f = std.mem.trim(u8, s.filter.text(), " ");
        var out: std.ArrayList([]const u8) = .empty;
        for (tables) |t| {
            if (t.kind == .view and !s.views) continue;
            if (f.len > 0 and std.ascii.findIgnoreCase(t.name, f) == null) continue;
            out.append(a, t.name) catch break;
        }
        return out.items;
    }

    fn begin(s: *SearchView, env: *Env, value: []const u8, tables: []const []const u8) void {
        var conn = env.conn;
        var own = false;
        if (connect.canOpenTwice(env.saved)) {
            var why: connect.Failure = .{};
            conn = connect.open(s.gpa, env.io, env.saved, null, &why) orelse {
                _ = env.toasts.add(.{ .title = "Couldn't connect", .description = why.text(), .kind = .@"error", .timeout = 10 });
                return;
            };
            if (env.schema().len > 0) conn.useSchema(env.schema()) catch {};
            own = true;
        }
        s.dropLast();
        const job = search.Job.create(s.gpa, .{
            .conn = conn,
            .owns_conn = own,
            .kind = env.saved.kind,
            .value = value,
            .mode = if (s.mode == 1) .exact else .contains,
            .tables = tables,
            .masks = env.saved.masks,
        }, s, finished) catch {
            if (own) conn.close();
            return;
        };
        job.ctx_window = env;
        s.job = job;
        job.start(env.background and own);
    }

    pub fn view(s: *SearchView, c: *ui.Context, env: *Env, tables: []const driver.TableInfo) void {
        const th = c.theme;
        // Scanning text is slow where the tables are big: the whole value first.
        if (!s.mode_set) {
            s.mode_set = true;
            if (env.conn.dialect.counts_slowly) s.mode = 1;
        }
        ui.column(c, .{ .width = .fill, .height = .fill });
        defer ui.end(c);
        const a = c.alloc();
        const names = s.chosen(a, tables);
        const value = std.mem.trim(u8, s.value.text(), " \t\r\n");
        const needs_filter = env.conn.dialect.counts_slowly and std.mem.trim(u8, s.filter.text(), " ").len == 0;

        ui.column(c, .{ .width = .fill, .padding = .all(12), .gap = 8, .background = th.surface });
        ui.row(c, .{ .width = .fill, .gap = 8, .align_items = .center });
        const go = ui.textField(c, &s.value, .{ .width = .fill, .size = 13, .placeholder = "The value to find", .label = "Value" }).submitted;
        _ = ui.segmented(c, &.{ "Contains", "Whole value" }, &s.mode);
        var clicked = false;
        if (s.job) |job| {
            if (ui.button(c, "Stop", .{ .icon = "stop.circle" }).clicked) job.cancel();
        } else {
            clicked = ui.button(c, "Search", .{ .icon = "magnifyingglass", .variant = .primary, .disabled = value.len == 0 or names.len == 0 or needs_filter }).clicked;
        }
        ui.end(c);
        ui.row(c, .{ .width = .fill, .gap = 8, .align_items = .center });
        ui.text(c, "Tables with", .{ .size = 12, .color = th.muted });
        _ = ui.textField(c, &s.filter, .{ .width = .{ .px = 240 }, .size = 12, .placeholder = if (needs_filter) "Required here, e.g. BM_" else "Every table", .label = "Tables with" });
        _ = ui.checkbox(c, "Views too", &s.views);
        ui.spacer(c);
        ui.text(c, c.print("{d} of {d} tables", .{ names.len, tables.len }), .{ .size = 12, .color = th.muted });
        ui.end(c);
        ui.text(c, c.print("Reads each table with up to {d} matches. Columns a mask hides aren't searched. On a big table this scans every row, so it can load the server.", .{search.rows_per_table}), .{ .size = 11, .color = th.muted, .wrap = true });
        ui.end(c);
        ui.divider(c);
        if ((clicked or go) and s.job == null and value.len > 0 and names.len > 0 and !needs_filter) s.begin(env, value, names);

        const job = s.job orelse s.last;
        const shown = job orelse {
            ui.column(c, .{ .width = .fill, .grow = 1, .align_items = .center, .justify = .center, .gap = 6 });
            ui.icon(c, "magnifyingglass", .{ .size = 28, .color = th.muted });
            ui.text(c, "Find which tables hold a value", .{ .size = 13, .color = th.muted });
            ui.end(c);
            return;
        };
        const done = shown.progress.load(.acquire);
        const total = shown.tables.len;
        const hits = shown.hits[0..shown.hit_count.load(.acquire)];
        ui.row(c, .{ .width = .fill, .padding = .xy(12, 6), .gap = 8, .align_items = .center });
        if (s.job != null) {
            ui.spinner(c, .{ .size = 14 });
            c.frameIn(0.2);
        }
        ui.text(c, c.print("{s}{d} of {d} tables read · {d} with “{s}”", .{ if (s.job == null and done < total) "Stopped: " else "", done, total, countFound(hits), shown.value }), .{ .size = 12, .color = th.muted });
        ui.end(c);
        ui.scroll(c, .{ .width = .fill, .grow = 1, .padding = .xy(12, 4), .gap = 4 });
        defer ui.end(c);
        for (hits, 0..) |hit, i| {
            ui.keyed(c, i);
            ui.row(c, .{ .width = .fill, .padding = .all(8), .gap = 10, .align_items = .center, .radius = 6, .border = th.border });
            ui.icon(c, if (hit.failed != null) "exclamationmark.triangle" else "square.grid.3x3", .{ .size = 13, .color = if (hit.failed != null) th.warning else th.accent });
            ui.column(c, .{ .grow = 1, .gap = 2, .clip = true });
            ui.text(c, hit.table, .{ .size = 13, .weight = .semibold });
            if (hit.failed) |why| {
                ui.text(c, why, .{ .size = 11, .color = th.muted, .wrap = true });
            } else {
                ui.text(c, c.print("{d}{s} row(s){s}{s}", .{ hit.rows, if (hit.more) "+" else "", if (hit.columns.len > 0) " in " else "", hit.columns }), .{ .size = 11, .color = th.muted });
                if (hit.sample.len > 0) ui.text(c, hit.sample, .{ .size = 12, .mono = true });
            }
            ui.end(c);
            if (hit.failed == null and ui.button(c, "Open", .{ .size = 12, .icon = "arrow.right.square" }).clicked) env.openTable(hit.table, hit.where);
            ui.end(c);
        }
    }
};

fn countFound(hits: []const search.Hit) usize {
    var n: usize = 0;
    for (hits) |h| n += @intFromBool(h.failed == null);
    return n;
}
