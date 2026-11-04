//! Connecting off the main thread: a network connection (and its SSH
//! tunnel) can take seconds, so it opens in a thread while the window
//! shows "Connecting…" with Cancel, and hands the connection back to the
//! main thread. A canceled job closes what it opened when it finishes.
const std = @import("std");
const builtin = @import("builtin");
const driver = @import("driver.zig");
const store_mod = @import("store.zig");
const connector = @import("connect.zig");

const mainthread = if (builtin.os.tag == .wasi) struct {
    pub fn init() !void {}
    pub fn post(_: ?*anyopaque, _: *const fn (?*anyopaque) callconv(.c) void) bool {
        return false;
    }
} else @import("mainthread");

pub const Purpose = enum { open, test_only };

pub const Job = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    arena: std.heap.ArenaAllocator,
    purpose: Purpose,
    saved: store_mod.Saved,
    password: ?[]const u8,
    // Results, read on the main thread once finished.
    conn: ?driver.Conn = null,
    tunnel: ?connector.Tunnel = null,
    effective: store_mod.Saved = undefined,
    failure: connector.Failure = .{},
    /// For a test: what it found.
    summary: [128]u8 = undefined,
    summary_len: usize = 0,
    canceled: bool = false,
    on_done: *const fn (ctx: *anyopaque, job: *Job) void,
    ctx: *anyopaque,

    /// A job for `saved` (its strings copied).
    pub fn create(gpa: std.mem.Allocator, io: std.Io, saved: store_mod.Saved, password: ?[]const u8, purpose: Purpose, ctx: *anyopaque, on_done: *const fn (*anyopaque, *Job) void) !*Job {
        const job = try gpa.create(Job);
        job.* = .{ .gpa = gpa, .io = io, .arena = .init(gpa), .purpose = purpose, .saved = saved, .password = null, .on_done = on_done, .ctx = ctx };
        const a = job.arena.allocator();
        inline for (.{ "name", "path", "host", "user", "database", "group", "ssh_host", "ssh_user", "ssh_key" }) |f| {
            @field(job.saved, f) = try a.dupe(u8, @field(saved, f));
        }
        if (password) |p| job.password = try a.dupe(u8, p);
        return job;
    }

    pub fn destroy(job: *Job) void {
        job.arena.deinit();
        job.gpa.destroy(job);
    }

    /// Closes what the job opened and hasn't handed over.
    pub fn release(job: *Job) void {
        if (job.conn) |c| c.close();
        job.conn = null;
        if (job.tunnel) |*t| t.stop(job.io);
        job.tunnel = null;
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
        if (!mainthread.post(job, finished)) std.log.warn("a connection finished but couldn't reach the main thread", .{});
    }

    fn work(job: *Job) void {
        job.effective = job.saved;
        job.conn = connector.openTunneled(job.gpa, job.io, job.saved, job.password, &job.failure, &job.tunnel, &job.effective);
        if (job.purpose == .test_only) if (job.conn) |c| {
            var arena: std.heap.ArenaAllocator = .init(job.gpa);
            defer arena.deinit();
            if (c.tables(arena.allocator())) |ts| {
                const s = std.fmt.bufPrint(&job.summary, "Connected: {d} tables and views.", .{ts.len}) catch "Connected.";
                job.summary_len = s.len;
            } else |_| {
                job.failure.set(c.lastError());
                job.summary_len = 0;
            }
            job.release();
        };
    }

    fn finished(ctx: ?*anyopaque) callconv(.c) void {
        const job: *Job = @ptrCast(@alignCast(ctx.?));
        if (job.canceled) {
            job.release();
            job.destroy();
            return;
        }
        job.on_done(job.ctx, job);
    }

    pub fn summaryText(job: *const Job) []const u8 {
        return job.summary[0..job.summary_len];
    }
};
