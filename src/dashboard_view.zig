//! The Server Dashboard: the server's sessions, who blocks whom, and a way to
//! stop one. It reads on a connection of its own, off the main thread, so a
//! slow server doesn't hold the window.
const std = @import("std");
const ui = @import("myzig").ui;
const driver = @import("driver.zig");
const connect = @import("connect.zig");
const worker = @import("worker.zig");
const sql = @import("dashboard_sql.zig");
const Env = @import("env.zig").Env;
const Grid = @import("grid.zig").Grid;

/// Seconds between reads while Auto is on.
const auto_seconds = 5;

pub const Dashboard = struct {
    gpa: std.mem.Allocator,
    env: ?*Env = null,
    grid: Grid,
    conn: ?driver.Conn = null,
    job: ?*worker.Job = null,
    /// What the last read brought back: the sessions, then the numbers.
    outcomes: std.ArrayList(worker.Outcome) = .empty,
    connect_error: std.ArrayList(u8) = .empty,
    loaded: bool = false,
    auto: bool = false,
    last_read: f64 = 0,
    /// What Stop's question is about.
    stop_alert: ui.OverlayState = .{},
    stop_how: sql.Stop = .terminate,
    stop_key: std.ArrayList(u8) = .empty,
    stop_who: std.ArrayList(u8) = .empty,
    /// The session chosen before a read, to choose again once it's drawn:
    /// rows move between reads, and Stop must not land on another session.
    keep_key: std.ArrayList(u8) = .empty,

    pub fn init(gpa: std.mem.Allocator) Dashboard {
        return .{ .gpa = gpa, .grid = .init(gpa) };
    }

    pub fn deinit(d: *Dashboard) void {
        const gpa = d.gpa;
        if (d.job) |job| {
            // It frees itself, and the connection, once it stops.
            job.abandon(d.conn != null);
            d.conn = null;
        } else if (d.conn) |c| c.close();
        d.clearOutcomes();
        d.outcomes.deinit(gpa);
        d.connect_error.deinit(gpa);
        d.stop_key.deinit(gpa);
        d.stop_who.deinit(gpa);
        d.keep_key.deinit(gpa);
        d.grid.deinit();
    }

    /// The tab closed: nothing reads until it opens again.
    pub fn close(d: *Dashboard) void {
        d.auto = false;
        d.loaded = false;
    }

    fn clearOutcomes(d: *Dashboard) void {
        for (d.outcomes.items) |*o| o.deinit(d.gpa);
        d.outcomes.clearRetainingCapacity();
    }

    /// Reads again, unless a read is going.
    fn read(d: *Dashboard, env: *Env, s: sql.Spec) void {
        if (d.job != null) return;
        d.env = env;
        d.loaded = true;
        d.connect_error.clearRetainingCapacity();
        if (d.conn) |c| if (!c.alive()) {
            c.close();
            d.conn = null;
        };
        if (d.conn == null) {
            var why: connect.Failure = .{};
            d.conn = connect.open(d.gpa, env.io, env.saved, null, &why) orelse {
                d.connect_error.appendSlice(d.gpa, why.text()) catch {};
                return;
            };
        }
        const stmts = [_][]const u8{ s.sessions, s.metrics };
        const job = worker.Job.create(d.gpa, env.io, d.conn.?, &stmts, d, finished) catch return;
        d.job = job;
        job.keep_going = true;
        job.start(env.background);
    }

    fn finished(ctx: *anyopaque, job: *worker.Job) void {
        const d: *Dashboard = @ptrCast(@alignCast(ctx));
        d.job = null;
        d.keep_key.clearRetainingCapacity();
        if (d.selectedKey()) |key| d.keep_key.appendSlice(d.gpa, key) catch {};
        d.grid.state.selected = null;
        d.grid.state.anchor = null;
        d.clearOutcomes();
        std.mem.swap(std.ArrayList(worker.Outcome), &d.outcomes, &job.outcomes);
        job.destroy();
        if (d.env) |env| env.redraw();
    }

    fn tile(c: *ui.Context, label: []const u8, value: []const u8, color: ?ui.Color) void {
        const th = c.theme;
        ui.column(c, .{ .padding = .xy(12, 6), .gap = 1, .radius = 6, .background = th.surface, .border = th.border });
        ui.text(c, label, .{ .size = 10, .color = th.muted });
        ui.text(c, value, .{ .size = 14, .weight = .semibold, .color = color orelse th.text });
        ui.end(c);
    }

    pub fn view(d: *Dashboard, c: *ui.Context, env: *Env) void {
        const th = c.theme;
        const s = sql.spec(env.saved.kind) orelse return;
        if (!d.loaded) d.read(env, s);
        if (d.auto and d.job == null) {
            if (c.time - d.last_read >= auto_seconds) {
                d.last_read = c.time;
                d.read(env, s);
            } else c.frameIn(@floatCast(auto_seconds - (c.time - d.last_read)));
        }
        ui.column(c, .{ .width = .fill, .height = .fill });
        defer ui.end(c);
        const rows = d.sessions();
        var tb = ui.toolbar(c, .{ .height = 36 });
        if (tb.button("Refresh", .{ .icon = "arrow.clockwise" })) d.read(env, s);
        ui.row(c, .{ .padding = .xy(8, 0), .align_items = .center });
        if (ui.checkbox(c, "Auto", &d.auto)) d.last_read = c.time;
        ui.end(c);
        if (d.job != null) ui.spinner(c, .{ .size = 14 });
        tb.separator();
        const key = d.selectedKey();
        const can_stop = key != null and env.saved.level() != .read_only;
        if (s.cancels and tb.button("Cancel Query", .{ .icon = "stop.circle", .disabled = !can_stop })) d.askStop(.cancel);
        if (tb.button("End Session", .{ .icon = "xmark.octagon", .disabled = !can_stop })) d.askStop(.terminate);
        tb.spacer();
        tb.end();
        ui.divider(c);
        d.stopDialog(c, env, s);

        if (d.connect_error.items.len > 0) return problem(c, d.connect_error.items, "");
        if (d.outcomes.items.len == 0) {
            ui.column(c, .{ .width = .fill, .grow = 1, .align_items = .center, .justify = .center });
            ui.spinner(c, .{ .size = 20 });
            ui.end(c);
            return;
        }
        if (d.outcomes.items[0].err) |e| return problem(c, e, s.needs);
        const rs = rows orelse return;

        const sum = sql.summarize(rs);
        ui.row(c, .{ .width = .fill, .padding = .xy(10, 8), .gap = 8, .scroll = true, .scrollbar = false, .align_items = .stretch });
        tile(c, "Sessions", c.print("{d}", .{sum.sessions}), null);
        tile(c, "Active", c.print("{d}", .{sum.active}), null);
        if (s.blocks) {
            tile(c, "Blocked", c.print("{d}", .{sum.blocked}), if (sum.blocked > 0) th.danger else null);
            tile(c, "Blocking Others", c.print("{d}", .{sum.roots}), if (sum.roots > 0) th.warning else null);
        }
        if (d.outcomes.items.len > 1) if (d.outcomes.items[1].rs) |*m| if (m.row_count > 0) {
            for (m.columns, 0..) |name, col| {
                ui.keyed(c, col);
                const cell = m.cell(0, col);
                tile(c, name, if (cell.is_null) "–" else cell.text, null);
            }
        };
        ui.end(c);
        if (s.blocks and sum.blocked > 0) {
            ui.row(c, .{ .width = .fill, .padding = .xy(12, 0) });
            ui.text(c, "Blocked By names the session a row waits on. Look first at sessions others wait on that nothing blocks.", .{ .size = 11, .color = th.muted, .wrap = true });
            ui.end(c);
        }
        ui.column(c, .{ .width = .fill, .grow = 1, .height = .fill });
        const hidden = rs.columnIndex(sql.key_column);
        _ = d.grid.view(c, rs, .{ .hidden = hidden, .quote = env.conn.dialect.quote });
        ui.end(c);
        d.chooseAgain(rs, hidden);
    }

    fn chooseAgain(d: *Dashboard, rs: *const driver.ResultSet, key_col: ?usize) void {
        defer d.keep_key.clearRetainingCapacity();
        const col = key_col orelse return;
        if (d.keep_key.items.len == 0) return;
        for (d.grid.order.items, 0..) |row, shown| {
            if (row >= rs.row_count or !std.mem.eql(u8, rs.cell(row, col).text, d.keep_key.items)) continue;
            d.grid.state.selected = shown;
            d.grid.state.anchor = shown;
            return;
        }
    }

    fn sessions(d: *Dashboard) ?*const driver.ResultSet {
        if (d.outcomes.items.len == 0) return null;
        if (d.outcomes.items[0].rs) |*rs| return rs;
        return null;
    }

    /// The key of the row chosen in the grid.
    fn selectedKey(d: *Dashboard) ?[]const u8 {
        const rs = d.sessions() orelse return null;
        const shown = d.grid.state.selected orelse return null;
        if (shown >= d.grid.order.items.len) return null;
        const row = d.grid.order.items[shown];
        const col = rs.columnIndex(sql.key_column) orelse return null;
        if (row >= rs.row_count) return null;
        return rs.cell(row, col).text;
    }

    fn askStop(d: *Dashboard, how: sql.Stop) void {
        const key = d.selectedKey() orelse return;
        d.stop_how = how;
        d.stop_key.clearRetainingCapacity();
        d.stop_key.appendSlice(d.gpa, key) catch return;
        d.stop_who.clearRetainingCapacity();
        const rs = d.sessions().?;
        const row = d.grid.order.items[d.grid.state.selected.?];
        if (rs.columnIndex("User")) |col| d.stop_who.appendSlice(d.gpa, rs.cell(row, col).text) catch {};
        d.stop_alert.show();
    }

    fn stopDialog(d: *Dashboard, c: *ui.Context, env: *Env, s: sql.Spec) void {
        const title = if (d.stop_how == .cancel) "Cancel this session's statement?" else "End this session?";
        const message = c.print("Session {s} of {s}, on {s}. {s}", .{
            d.stop_key.items,
            d.stop_who.items,
            env.saved.name,
            if (d.stop_how == .cancel) "Its statement stops and rolls back." else "Its work in progress rolls back, and whatever it was doing for its user fails.",
        });
        switch (ui.alertDialog(c, &d.stop_alert, title, message, &.{ "Keep It", if (d.stop_how == .cancel) "Cancel Query" else "End Session" })) {
            .chosen => |b| if (b == 1) {
                const stop = (sql.stopSql(c.alloc(), env.saved.kind, d.stop_how, d.stop_key.items) catch null) orelse return env.info("This session can't be stopped that way");
                if (env.saved.level() == .read_only) return;
                if (env.exec(stop, &.{})) env.info("Sent to the server") else env.fail("The server refused");
                d.read(env, s);
            },
            else => {},
        }
    }
};

fn problem(c: *ui.Context, message: []const u8, hint: []const u8) void {
    const th = c.theme;
    ui.column(c, .{ .width = .fill, .grow = 1, .padding = .all(16), .gap = 6 });
    defer ui.end(c);
    ui.text(c, "Couldn't read the server's sessions", .{ .weight = .semibold, .color = th.danger });
    ui.text(c, message, .{ .size = 13, .mono = true, .wrap = true });
    if (hint.len > 0) ui.text(c, hint, .{ .size = 12, .color = th.muted, .wrap = true });
}
