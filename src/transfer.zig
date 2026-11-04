//! Copying a table's rows to another connection: columns matched by name, in one
//! transaction, in a thread with Stop, into a table there or one made for them.
//! Masked rows are refused, since their masks would be written as data.
const std = @import("std");
const builtin = @import("builtin");
const ui = @import("myzig").ui;
const driver = @import("driver.zig");
const connect = @import("connect.zig");
const store_mod = @import("store.zig");
const Env = @import("env.zig").Env;

const mainthread = if (builtin.os.tag == .wasi) struct {
    pub fn init() !void {}
    pub fn post(_: ?*anyopaque, _: *const fn (?*anyopaque) callconv(.c) void) bool {
        return false;
    }
} else @import("mainthread");

/// How a copy ended.
pub const Outcome = struct {
    rows: usize = 0,
    /// Columns only the source has.
    skipped: usize = 0,
    truncated: bool = false,
    stopped: bool = false,
    failure: ?[]const u8 = null,
};

/// Inserts `rs`'s rows into `table` of `dst` in one transaction. On anything
/// going wrong nothing stays.
pub fn copyRows(a: std.mem.Allocator, gpa: std.mem.Allocator, dst: driver.Conn, table: []const u8, rs: *const driver.ResultSet, progress: *std.atomic.Value(usize), cancelled: *const std.atomic.Value(bool)) error{OutOfMemory}!Outcome {
    var out: Outcome = .{ .truncated = rs.truncated };
    if (rs.anyMasked()) {
        out.failure = "A mask hides columns of this table: its masks would be written as data. Remove the rule first.";
        return out;
    }
    const target = dst.columns(a, table) catch {
        out.failure = try a.dupe(u8, dst.lastError());
        return out;
    };
    var names: std.ArrayList(u8) = .empty;
    var marks: std.ArrayList(u8) = .empty;
    var used: std.ArrayList(usize) = .empty;
    for (rs.columns, 0..) |name, col| {
        var found: ?[]const u8 = null;
        for (target) |t| if (std.ascii.eqlIgnoreCase(t.name, name)) {
            found = t.name;
        };
        const real = found orelse {
            out.skipped += 1;
            continue;
        };
        if (used.items.len > 0) {
            try names.appendSlice(a, ", ");
            try marks.appendSlice(a, ", ");
        }
        try names.appendSlice(a, try dst.quoteIdent(a, real));
        try marks.appendSlice(a, try dst.placeholder(a, used.items.len + 1));
        try used.append(a, col);
    }
    if (used.items.len == 0) {
        out.failure = "No column of the target table has a name the source has.";
        return out;
    }
    const sql = try std.fmt.allocPrint(a, "INSERT INTO {s} ({s}) VALUES ({s})", .{ try dst.quoteIdent(a, table), names.items, marks.items });
    var begun = dst.run(gpa, "BEGIN", &.{}) catch {
        out.failure = try a.dupe(u8, dst.lastError());
        return out;
    };
    begun.deinit();
    const params = try a.alloc(driver.Param, used.items.len);
    for (0..rs.row_count) |row| {
        if (cancelled.load(.acquire)) {
            out.stopped = true;
            rollback(dst, gpa);
            out.rows = 0;
            return out;
        }
        for (used.items, params) |col, *p| {
            const cell = rs.cell(row, col);
            p.* = if (cell.is_null) .null else .{ .text = cell.text };
        }
        var r = dst.run(gpa, sql, params) catch {
            out.failure = try std.fmt.allocPrint(a, "Row {d}: {s}. Nothing was kept.", .{ row + 1, dst.lastError() });
            rollback(dst, gpa);
            out.rows = 0;
            return out;
        };
        r.deinit();
        out.rows += 1;
        progress.store(out.rows, .release);
    }
    var done = dst.run(gpa, "COMMIT", &.{}) catch {
        out.failure = try a.dupe(u8, dst.lastError());
        rollback(dst, gpa);
        out.rows = 0;
        return out;
    };
    done.deinit();
    return out;
}

fn rollback(dst: driver.Conn, gpa: std.mem.Allocator) void {
    var r = dst.run(gpa, "ROLLBACK", &.{}) catch return;
    r.deinit();
}

pub const Job = struct {
    gpa: std.mem.Allocator,
    arena: std.heap.ArenaAllocator,
    src: driver.Conn,
    owns_src: bool,
    dst: driver.Conn,
    select: []const u8,
    table: []const u8,
    /// The tunnel the target goes through.
    tunnel: ?connect.Tunnel = null,
    io: std.Io,
    /// Makes the table on the target when it has none.
    create: bool = false,
    source_table: []const u8 = "",
    source_kind: driver.Kind = .sqlite,
    target_kind: driver.Kind = .sqlite,
    outcome: Outcome = .{},
    progress: std.atomic.Value(usize) = .init(0),
    read_rows: std.atomic.Value(usize) = .init(0),
    cancelled: std.atomic.Value(bool) = .init(false),
    on_done: ?*const fn (ctx: *anyopaque, job: *Job) void,
    ctx: *anyopaque,

    pub fn destroy(job: *Job) void {
        if (job.owns_src) job.src.close();
        job.dst.close();
        if (job.tunnel) |*t| t.stop(job.io);
        job.arena.deinit();
        job.gpa.destroy(job);
    }

    pub fn start(job: *Job, background: bool) void {
        if (background and builtin.os.tag != .wasi) {
            mainthread.init() catch return job.runHere();
            if (std.Thread.spawn(.{}, threadMain, .{job})) |t| {
                t.detach();
                return;
            } else |_| {}
        }
        job.runHere();
    }

    fn runHere(job: *Job) void {
        job.work();
        finished(job);
    }

    fn threadMain(job: *Job) void {
        job.work();
        if (!mainthread.post(job, finished)) std.log.warn("the transfer couldn't reach the main thread", .{});
    }

    fn finished(ctx: ?*anyopaque) callconv(.c) void {
        const job: *Job = @ptrCast(@alignCast(ctx.?));
        if (job.on_done) |f| f(job.ctx, job) else job.destroy();
    }

    pub fn cancel(job: *Job) void {
        job.cancelled.store(true, .release);
        job.src.interrupt();
    }

    fn work(job: *Job) void {
        const a = job.arena.allocator();
        driver.setRowLimit(driver.fetch_all_rows);
        defer driver.setRowLimit(driver.max_rows);
        var rs = job.src.run(job.gpa, job.select, &.{}) catch {
            job.outcome.failure = a.dupe(u8, job.src.lastError()) catch "Couldn't read the rows";
            return;
        };
        defer rs.deinit();
        job.read_rows.store(rs.row_count, .release);
        if (rs.anyMasked()) {
            job.outcome.failure = "A mask hides columns of this table: its masks would be written as data. Remove the rule first.";
            return;
        }
        const made = job.makeTable(a) catch |e| {
            job.outcome.failure = if (e == error.Failed) a.dupe(u8, job.dst.lastError()) catch "Couldn't make the table" else @errorName(e);
            return;
        };
        job.outcome = copyRows(a, job.gpa, job.dst, job.table, &rs, &job.progress, &job.cancelled) catch .{ .failure = "Out of memory" };
        // A table made for rows that didn't arrive goes too.
        if (made and (job.outcome.failure != null or job.outcome.stopped)) {
            const drop = std.fmt.allocPrint(a, "DROP TABLE {s}", .{job.dst.quoteIdent(a, job.table) catch return}) catch return;
            var r = job.dst.run(job.gpa, drop, &.{}) catch return;
            r.deinit();
        }
    }

    /// True when it made the table.
    fn makeTable(job: *Job, a: std.mem.Allocator) !bool {
        if (!job.create) return false;
        const there = job.dst.columns(a, job.table) catch &.{};
        if (there.len > 0) return false;
        const columns = try job.src.columns(a, job.source_table);
        const sql = try @import("transfer_ddl.zig").createTable(a, job.source_kind, job.target_kind, job.dst.dialect.quote, job.table, columns);
        var r = try job.dst.run(job.gpa, sql, &.{});
        r.deinit();
        return true;
    }
};

pub const Dialog = struct {
    /// Makes the table on the target when it has none.
    create: bool = false,
    gpa: std.mem.Allocator,
    dialog: ui.OverlayState = .{},
    source: std.ArrayList(u8) = .empty,
    target: ui.TextBuffer = .{},
    choice: usize = 0,
    choice_box: ui.SelectState = .{},
    job: ?*Job = null,
    env: ?*Env = null,

    pub fn init(gpa: std.mem.Allocator) Dialog {
        return .{ .gpa = gpa };
    }

    pub fn deinit(d: *Dialog) void {
        d.source.deinit(d.gpa);
        if (d.job) |j| {
            j.on_done = null;
            j.cancel();
        }
    }

    pub fn open(d: *Dialog, table: []const u8) void {
        d.source.clearRetainingCapacity();
        d.source.appendSlice(d.gpa, table) catch return;
        d.target.set(table);
        d.choice = 0;
        d.dialog.show();
    }

    fn finished(ctx: *anyopaque, job: *Job) void {
        const d: *Dialog = @ptrCast(@alignCast(ctx));
        d.job = null;
        defer job.destroy();
        const env = d.env orelse return;
        const o = job.outcome;
        if (o.failure) |why| {
            _ = env.toasts.add(.{ .title = "Nothing was copied", .description = why, .kind = .@"error", .timeout = 12 });
        } else if (o.stopped) {
            _ = env.toasts.add(.{ .title = "Stopped; nothing was kept" });
        } else {
            var buf: [160]u8 = undefined;
            _ = env.toasts.add(.{ .title = std.fmt.bufPrint(&buf, "Copied {d} rows{s}", .{ o.rows, if (o.truncated) ": only the first rows were read" else "" }) catch "Copied", .kind = if (o.truncated) .@"error" else .success, .timeout = 10 });
        }
        d.dialog.close();
        env.redraw();
    }

    fn begin(d: *Dialog, env: *Env, saved: store_mod.Saved) void {
        var why: connect.Failure = .{};
        var tunnel: ?connect.Tunnel = null;
        var effective: store_mod.Saved = saved;
        const dst = connect.openTunneled(d.gpa, env.io, saved, null, &why, &tunnel, &effective) orelse {
            _ = env.toasts.add(.{ .title = "Couldn't connect to the target", .description = why.text(), .kind = .@"error", .timeout = 10 });
            return;
        };
        var src = env.conn;
        var own = false;
        if (connect.canOpenTwice(env.saved)) {
            var src_why: connect.Failure = .{};
            src = connect.open(d.gpa, env.io, env.saved, null, &src_why) orelse {
                dst.close();
                if (tunnel) |*t| t.stop(env.io);
                _ = env.toasts.add(.{ .title = "Couldn't connect", .description = src_why.text(), .kind = .@"error", .timeout = 10 });
                return;
            };
            if (env.schema().len > 0) src.useSchema(env.schema()) catch {};
            own = true;
        }
        const job = d.gpa.create(Job) catch {
            dst.close();
            if (tunnel) |*t| t.stop(env.io);
            if (own) src.close();
            return;
        };
        job.* = .{ .gpa = d.gpa, .io = env.io, .tunnel = tunnel, .arena = .init(d.gpa), .src = src, .owns_src = own, .dst = dst, .select = "", .table = "", .on_done = finished, .ctx = d, .create = d.create, .source_kind = env.saved.kind, .target_kind = saved.kind };
        const a = job.arena.allocator();
        const quoted = src.quoteIdent(a, d.source.items) catch "";
        job.select = std.fmt.allocPrint(a, "SELECT * FROM {s}", .{quoted}) catch "";
        job.source_table = a.dupe(u8, d.source.items) catch "";
        job.table = a.dupe(u8, std.mem.trim(u8, d.target.text(), " ")) catch "";
        d.env = env;
        d.job = job;
        job.start(env.background and own);
    }

    pub fn view(d: *Dialog, c: *ui.Context, env: *Env) void {
        const dlg = ui.dialog(c, &d.dialog, .{ .width = .{ .px = 500 }, .dismissible = d.job == null }) orelse return;
        defer dlg.end();
        const th = c.theme;
        ui.text(c, c.print("Copy “{s}” to Another Connection", .{d.source.items}), .{ .size = 15, .weight = .bold });
        if (d.job) |job| {
            const read = job.read_rows.load(.acquire);
            const done = job.progress.load(.acquire);
            ui.text(c, if (read == 0) "Reading the rows…" else c.print("Writing row {d} of {d}…", .{ done, read }), .{ .size = 13 });
            ui.progress(c, if (read > 0) @as(f32, @floatFromInt(done)) / @as(f32, @floatFromInt(read)) else 0, .fill);
            ui.row(c, .{ .width = .fill, .justify = .end });
            if (ui.button(c, "Stop", .{ .icon = "stop.circle", .disabled = job.cancelled.load(.acquire) }).clicked) job.cancel();
            ui.end(c);
            c.frameIn(0.2);
            return;
        }
        const a = c.alloc();
        var targets: std.ArrayList(store_mod.Saved) = .empty;
        var labels: std.ArrayList([]const u8) = .empty;
        for (env.store.connections.items) |saved| {
            if (!saved.kind.tableTabs() or saved.level() == .read_only) continue;
            targets.append(a, saved) catch return;
            labels.append(a, c.print("{s} ({s})", .{ saved.name, saved.kind.label() })) catch return;
        }
        if (targets.items.len == 0) {
            ui.text(c, "There is no saved connection that can be written to. Read-Only ones aren't offered.", .{ .size = 12, .color = th.muted, .wrap = true });
            ui.row(c, .{ .width = .fill, .justify = .end });
            if (ui.button(c, "Close", .{}).clicked) d.dialog.close();
            ui.end(c);
            return;
        }
        var form = ui.form(c, .{});
        {
            const f = form.field("To", .{});
            _ = ui.select(c, &d.choice, labels.items, &d.choice_box, .{ .width = .fill });
            f.end();
        }
        {
            const f = form.field("Table there", .{});
            _ = ui.textField(c, &d.target, .{ .width = .{ .px = 300 }, .label = "Table there" });
            f.end();
        }
        form.end();
        const chosen = targets.items[@min(d.choice, targets.items.len - 1)];
        const target_name = std.mem.trim(u8, d.target.text(), " ");
        const onto_itself = chosen.id == env.saved.id and std.mem.eql(u8, target_name, d.source.items);
        if (onto_itself) ui.text(c, "That is this table itself. Choose another connection or table.", .{ .size = 12, .color = th.danger, .wrap = true });
        _ = ui.checkbox(c, "Make the table there if it doesn't exist", &d.create);
        ui.text(c, c.print("Adds every row of “{s}” to that table on “{s}”, by column name, in one transaction. Rows there stay. A table made here gets the columns and the primary key, not the indexes, defaults or foreign keys. Up to {d} rows, all held in memory first.", .{ d.source.items, chosen.name, driver.fetch_all_rows }), .{ .size = 12, .color = th.warning, .wrap = true });
        ui.row(c, .{ .width = .fill, .gap = 8, .justify = .end });
        defer ui.end(c);
        if (ui.button(c, "Cancel", .{}).clicked) d.dialog.close();
        if (ui.button(c, "Copy Rows", .{ .variant = .danger, .disabled = target_name.len == 0 or onto_itself }).clicked) d.begin(env, chosen);
    }
};

test "rows go across by column name, or not at all" {
    const gpa = std.testing.allocator;
    var msg: []const u8 = "";
    const src = @import("sqlite_driver.zig").SqliteConn.open(gpa, ":memory:", false, &msg) catch return error.SkipZigTest;
    defer src.close();
    const dst = @import("sqlite_driver.zig").SqliteConn.open(gpa, ":memory:", false, &msg) catch return error.SkipZigTest;
    defer dst.close();
    for ([_][]const u8{ "CREATE TABLE t (id INTEGER, Name TEXT, only_here TEXT)", "INSERT INTO t VALUES (1, 'một', 'x'), (2, NULL, 'y')" }) |sql| {
        var r = try src.run(gpa, sql, &.{});
        r.deinit();
    }
    {
        var r = try dst.run(gpa, "CREATE TABLE t (ID INTEGER PRIMARY KEY, name TEXT)", &.{});
        r.deinit();
    }
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var progress: std.atomic.Value(usize) = .init(0);
    var cancelled: std.atomic.Value(bool) = .init(false);
    var rs = try src.run(gpa, "SELECT * FROM t", &.{});
    defer rs.deinit();
    const ok = try copyRows(a, gpa, dst, "t", &rs, &progress, &cancelled);
    try std.testing.expect(ok.failure == null);
    try std.testing.expectEqual(@as(usize, 2), ok.rows);
    try std.testing.expectEqual(@as(usize, 1), ok.skipped);
    {
        var got = try dst.run(gpa, "SELECT name FROM t ORDER BY id", &.{});
        defer got.deinit();
        try std.testing.expectEqualStrings("một", got.cell(0, 0).text);
        try std.testing.expect(got.cell(1, 0).is_null);
    }
    // The same keys again fail on the second table's key, and nothing stays.
    const bad = try copyRows(a, gpa, dst, "t", &rs, &progress, &cancelled);
    try std.testing.expect(bad.failure != null);
    try std.testing.expectEqual(@as(usize, 0), bad.rows);
    {
        var got = try dst.run(gpa, "SELECT count(*) FROM t", &.{});
        defer got.deinit();
        try std.testing.expectEqualStrings("2", got.cell(0, 0).text);
    }
    // A stop takes it all back.
    cancelled.store(true, .release);
    {
        var r = try dst.run(gpa, "DELETE FROM t", &.{});
        r.deinit();
    }
    const stopped = try copyRows(a, gpa, dst, "t", &rs, &progress, &cancelled);
    try std.testing.expect(stopped.stopped);
    // Masked values are refused before anything is touched.
    cancelled.store(false, .release);
    rs.masked = try rs.arena.allocator().dupe(bool, &.{ false, true, false });
    const masked = try copyRows(a, gpa, dst, "t", &rs, &progress, &cancelled);
    try std.testing.expect(std.mem.indexOf(u8, masked.failure.?, "mask") != null);
}
