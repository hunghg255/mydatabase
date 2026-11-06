//! Statements run off the main thread: a `Job` runs a list of statements
//! on a connection of its own in a thread, and hands its outcomes back to
//! the main thread (`mainthread.post`), which redraws the window. `cancel`
//! interrupts the statement running, from the main thread.
const std = @import("std");
const builtin = @import("builtin");
const driver = @import("driver.zig");

pub const mainthread = if (builtin.os.tag == .wasi) struct {
    pub fn init() !void {}
    pub fn post(_: ?*anyopaque, _: *const fn (?*anyopaque) callconv(.c) void) bool {
        return false;
    }
} else @import("mainthread");

pub const Outcome = struct {
    sql: []u8,
    rs: ?driver.ResultSet = null,
    err: ?[]u8 = null,
    elapsed_ms: i64 = 0,
    /// What the server printed while it ran.
    output: ?[]u8 = null,
    /// A new run leaves it in place.
    pinned: bool = false,

    pub fn deinit(o: *Outcome, gpa: std.mem.Allocator) void {
        gpa.free(o.sql);
        if (o.output) |text| gpa.free(text);
        if (o.rs) |*rs| rs.deinit();
        if (o.err) |e| gpa.free(e);
    }
};

pub const Job = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    conn: driver.Conn,
    /// The job closes `conn` when it is freed (its tab closed while it ran).
    owns_conn: bool = false,
    /// An error doesn't stop the statements after it.
    keep_going: bool = false,
    /// The rows each statement keeps.
    row_limit: usize = driver.max_rows,
    /// Asks the server what each statement printed.
    collect_output: bool = false,
    /// What the owner needs back, for a redraw.
    ctx_env: ?*anyopaque = null,
    stmts: [][]u8,
    /// Filled by the worker; read on the main thread once `done`.
    outcomes: std.ArrayList(Outcome) = .empty,
    done: std.atomic.Value(bool) = .init(false),
    cancelled: std.atomic.Value(bool) = .init(false),
    started: std.Io.Timestamp,
    elapsed_ms: i64 = 0,
    /// Main thread only: whoever waits for it, told when it is done. Null
    /// once that one went away; the job then frees itself.
    on_done: ?*const fn (ctx: *anyopaque, job: *Job) void,
    ctx: *anyopaque,

    pub fn create(gpa: std.mem.Allocator, io: std.Io, conn: driver.Conn, stmts: []const []const u8, ctx: *anyopaque, on_done: *const fn (*anyopaque, *Job) void) !*Job {
        const job = try gpa.create(Job);
        errdefer gpa.destroy(job);
        const copies = try gpa.alloc([]u8, stmts.len);
        for (stmts, copies) |s, *c| c.* = try gpa.dupe(u8, s);
        job.* = .{
            .gpa = gpa,
            .io = io,
            .conn = conn,
            .stmts = copies,
            .started = std.Io.Timestamp.now(io, .awake),
            .on_done = on_done,
            .ctx = ctx,
        };
        return job;
    }

    pub fn destroy(job: *Job) void {
        const gpa = job.gpa;
        for (job.outcomes.items) |*o| o.deinit(gpa);
        job.outcomes.deinit(gpa);
        for (job.stmts) |s| gpa.free(s);
        gpa.free(job.stmts);
        if (job.owns_conn) job.conn.close();
        gpa.destroy(job);
    }

    /// Runs the job in a thread; with `background` false (headless runs,
    /// or no main-thread queue), right here.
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
        if (!mainthread.post(job, finished)) {
            // No queue to hand it to: leave it done; the owner reads `done`.
            std.log.warn("query finished but the main thread queue refused it", .{});
        }
    }

    fn work(job: *Job) void {
        // Headless runs work on the main thread, which goes on after.
        driver.setRowLimit(job.row_limit);
        defer driver.setRowLimit(driver.max_rows);
        for (job.stmts) |stmt| {
            if (job.cancelled.load(.acquire)) break;
            const t0 = std.Io.Timestamp.now(job.io, .awake);
            var o: Outcome = .{ .sql = job.gpa.dupe(u8, stmt) catch break };
            if (job.conn.run(job.gpa, stmt, &.{})) |rs| {
                o.rs = rs;
            } else |_| {
                const msg = if (job.cancelled.load(.acquire)) "Query cancelled" else job.conn.lastError();
                o.err = job.gpa.dupe(u8, msg) catch null;
            }
            if (job.collect_output) o.output = job.conn.takeOutput(job.gpa);
            o.elapsed_ms = t0.untilNow(job.io, .awake).toMilliseconds();
            if (o.rs) |*rs| rs.elapsed_ms = o.elapsed_ms;
            const failed = o.err != null;
            job.outcomes.append(job.gpa, o) catch {
                o.deinit(job.gpa);
                break;
            };
            if (failed and !job.keep_going) break;
        }
        job.elapsed_ms = job.started.untilNow(job.io, .awake).toMilliseconds();
        job.done.store(true, .release);
    }

    fn finished(ctx: ?*anyopaque) callconv(.c) void {
        const job: *Job = @ptrCast(@alignCast(ctx.?));
        if (job.on_done) |f| f(job.ctx, job) else job.destroy();
    }

    /// Stops the statement running and the ones after it.
    pub fn cancel(job: *Job) void {
        job.cancelled.store(true, .release);
        job.conn.interrupt();
    }

    pub fn runningMs(job: *const Job) i64 {
        return job.started.untilNow(job.io, .awake).toMilliseconds();
    }

    /// The owner goes away while the job runs: it frees itself (and the
    /// connection, when `close_conn`) once done.
    pub fn abandon(job: *Job, close_conn: bool) void {
        job.on_done = null;
        job.owns_conn = close_conn;
        job.cancel();
    }
};

test "a job runs its statements and stops at an error" {
    const gpa = std.testing.allocator;
    var msg: []const u8 = "";
    const conn = @import("sqlite_driver.zig").SqliteConn.open(gpa, ":memory:", false, &msg) catch return error.SkipZigTest;
    defer conn.close();
    const Ctx = struct {
        calls: usize = 0,
        fn done(ctx: *anyopaque, job: *Job) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.calls += 1;
            _ = job;
        }
    };
    var ctx: Ctx = .{};
    const job = try Job.create(gpa, std.testing.io, conn, &.{ "select 1", "select nope", "select 2" }, &ctx, Ctx.done);
    defer job.destroy();
    job.start(false);
    try std.testing.expectEqual(@as(usize, 1), ctx.calls);
    try std.testing.expectEqual(@as(usize, 2), job.outcomes.items.len);
    try std.testing.expect(job.outcomes.items[1].err != null);
}

test "a job keeps the rows it was told to, and what the server printed" {
    const gpa = std.testing.allocator;
    var msg: []const u8 = "";
    const conn = @import("sqlite_driver.zig").SqliteConn.open(gpa, ":memory:", false, &msg) catch return error.SkipZigTest;
    defer conn.close();
    const Ctx = struct {
        fn done(_: *anyopaque, _: *Job) void {}
    };
    // A connection that prints, around the real one.
    const Printing = struct {
        fn takeOutput(_: *anyopaque, g: std.mem.Allocator) ?[]u8 {
            return g.dupe(u8, "printed") catch null;
        }
    };
    var vtable = conn.vtable.*;
    vtable.take_output = Printing.takeOutput;
    const printing: driver.Conn = .{ .ptr = conn.ptr, .vtable = &vtable, .dialect = conn.dialect };
    var dummy: u8 = 0;
    const rows = "WITH RECURSIVE c(x) AS (SELECT 1 UNION ALL SELECT x + 1 FROM c WHERE x < 5) SELECT x FROM c";
    const job = try Job.create(gpa, std.testing.io, printing, &.{rows}, &dummy, Ctx.done);
    defer job.destroy();
    job.row_limit = 3;
    job.collect_output = true;
    job.start(false);
    const o = job.outcomes.items[0];
    try std.testing.expectEqual(@as(usize, 3), o.rs.?.row_count);
    try std.testing.expect(o.rs.?.truncated);
    try std.testing.expectEqualStrings("printed", o.output.?);
    // The limit doesn't outlast the job.
    try std.testing.expectEqual(@as(usize, driver.max_rows), driver.rowLimit());
}

test "cancel interrupts a long statement" {
    const gpa = std.testing.allocator;
    var msg: []const u8 = "";
    const conn = @import("sqlite_driver.zig").SqliteConn.open(gpa, ":memory:", false, &msg) catch return error.SkipZigTest;
    defer conn.close();
    const Ctx = struct {
        fn done(_: *anyopaque, _: *Job) void {}
    };
    var dummy: u8 = 0;
    const slow = "WITH RECURSIVE c(x) AS (SELECT 1 UNION ALL SELECT x + 1 FROM c WHERE x < 500000000) SELECT count(*) FROM c";
    const job = try Job.create(gpa, std.testing.io, conn, &.{slow}, &dummy, Ctx.done);
    defer job.destroy();
    const t = try std.Thread.spawn(.{}, Job.work, .{job});
    std.Io.sleep(std.testing.io, .fromMilliseconds(100), .awake) catch {};
    job.cancel();
    t.join();
    try std.testing.expect(job.done.load(.acquire));
    try std.testing.expectEqualStrings("Query cancelled", job.outcomes.items[0].err.?);
}
