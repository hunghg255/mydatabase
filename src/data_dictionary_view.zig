//! Exporting the data dictionary: a dialog for what to write and where, and a
//! job that reads the tables one by one on a connection of its own, since a
//! big schema can take minutes, and writes the file.
const std = @import("std");
const builtin = @import("builtin");
const myzig = @import("myzig");
const ui = myzig.ui;
const driver = @import("driver.zig");
const connect = @import("connect.zig");
const dict = @import("data_dictionary.zig");
const calendar = @import("calendar.zig");
const Env = @import("env.zig").Env;

const mainthread = if (builtin.os.tag == .wasi) struct {
    pub fn init() !void {}
    pub fn post(_: ?*anyopaque, _: *const fn (?*anyopaque) callconv(.c) void) bool {
        return false;
    }
} else @import("mainthread");

pub const Job = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    arena: std.heap.ArenaAllocator,
    conn: driver.Conn,
    /// The job closes `conn` when it is freed.
    owns_conn: bool,
    format: dict.Format,
    path: []const u8,
    title: []const u8,
    engine: []const u8,
    schema: []const u8,
    generated: []const u8,
    tables: []const driver.TableInfo,
    table_comments: []const driver.ColumnComment = &.{},
    progress: std.atomic.Value(usize) = .init(0),
    cancelled: std.atomic.Value(bool) = .init(false),
    /// Why it failed, once done; null when the file was written.
    failure: ?[]const u8 = null,
    wrote: bool = false,
    on_done: ?*const fn (ctx: *anyopaque, job: *Job) void,
    ctx: *anyopaque,

    pub const Spec = struct {
        conn: driver.Conn,
        owns_conn: bool,
        format: dict.Format,
        path: []const u8,
        title: []const u8,
        engine: []const u8,
        schema: []const u8,
        generated: []const u8,
        tables: []const driver.TableInfo,
    };

    pub fn create(gpa: std.mem.Allocator, io: std.Io, s: Spec, ctx: *anyopaque, on_done: *const fn (*anyopaque, *Job) void) !*Job {
        const job = try gpa.create(Job);
        errdefer gpa.destroy(job);
        job.* = .{
            .gpa = gpa,
            .io = io,
            .arena = .init(gpa),
            .conn = s.conn,
            .owns_conn = s.owns_conn,
            .format = s.format,
            .path = s.path,
            .title = s.title,
            .engine = s.engine,
            .schema = s.schema,
            .generated = s.generated,
            .tables = s.tables,
            .on_done = on_done,
            .ctx = ctx,
        };
        errdefer job.arena.deinit();
        const a = job.arena.allocator();
        job.path = try a.dupe(u8, s.path);
        job.title = try a.dupe(u8, s.title);
        job.engine = try a.dupe(u8, s.engine);
        job.schema = try a.dupe(u8, s.schema);
        job.generated = try a.dupe(u8, s.generated);
        const copies = try a.dupe(driver.TableInfo, s.tables);
        for (copies) |*t| t.name = try a.dupe(u8, t.name);
        job.tables = copies;
        return job;
    }

    pub fn destroy(job: *Job) void {
        if (job.owns_conn) job.conn.close();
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
        if (!mainthread.post(job, finished)) std.log.warn("the data dictionary's job couldn't reach the main thread", .{});
    }

    fn work(job: *Job) void {
        job.write() catch |e| {
            job.failure = std.fmt.allocPrint(job.arena.allocator(), "{s}", .{@errorName(e)}) catch "It failed";
        };
    }

    fn write(job: *Job) !void {
        const a = job.arena.allocator();
        const comments = job.conn.tableComments(a) catch &.{};
        const docs = try a.alloc(dict.TableDoc, job.tables.len);
        for (job.tables, docs, 0..) |t, *doc, i| {
            if (job.cancelled.load(.acquire)) return;
            doc.* = try dict.read(a, job.conn, t, driver.commentOf(comments, t.name));
            job.progress.store(i + 1, .release);
        }
        if (job.cancelled.load(.acquire)) return;
        const text = try dict.render(a, .{ .title = job.title, .engine = job.engine, .schema = job.schema, .generated = job.generated, .tables = docs }, job.format);
        try std.Io.Dir.cwd().writeFile(job.io, .{ .sub_path = job.path, .data = text });
        job.wrote = true;
    }

    fn finished(ctx: ?*anyopaque) callconv(.c) void {
        const job: *Job = @ptrCast(@alignCast(ctx.?));
        if (job.on_done) |f| f(job.ctx, job) else job.destroy();
    }

    pub fn cancel(job: *Job) void {
        job.cancelled.store(true, .release);
        job.conn.interrupt();
    }
};

/// `ms` since 1970 as a UTC date and time.
fn dateText(a: std.mem.Allocator, ms: i64) []const u8 {
    const secs = @divFloor(ms, 1000);
    const day = calendar.civil(@divFloor(secs, 86400));
    const rest = @mod(secs, 86400);
    return std.fmt.allocPrint(a, "{d}-{d:0>2}-{d:0>2} {d:0>2}:{d:0>2} UTC", .{ @abs(day.y), day.m, day.d, @abs(@divFloor(rest, 3600)), @abs(@divFloor(@mod(rest, 3600), 60)) }) catch "";
}

/// The tables whose names hold `filter`, ignoring case.
fn matching(a: std.mem.Allocator, tables: []const driver.TableInfo, filter: []const u8) ![]const driver.TableInfo {
    var out: std.ArrayList(driver.TableInfo) = .empty;
    for (tables) |t| if (filter.len == 0 or std.ascii.findIgnoreCase(t.name, filter) != null) try out.append(a, t);
    return out.items;
}

pub const Exporter = struct {
    gpa: std.mem.Allocator,
    dialog: ui.OverlayState = .{},
    format: usize = 0,
    format_box: ui.SelectState = .{},
    filter: ui.TextBuffer = .{},
    job: ?*Job = null,
    env: ?*Env = null,

    pub fn init(gpa: std.mem.Allocator) Exporter {
        return .{ .gpa = gpa };
    }

    pub fn deinit(e: *Exporter) void {
        // It frees itself, and its connection, once it stops.
        if (e.job) |j| {
            j.on_done = null;
            j.cancel();
        }
    }

    pub fn show(e: *Exporter) void {
        e.dialog.show();
    }

    fn finished(ctx: *anyopaque, job: *Job) void {
        const e: *Exporter = @ptrCast(@alignCast(ctx));
        e.job = null;
        defer job.destroy();
        const env = e.env orelse return;
        e.dialog.close();
        if (job.failure) |why| {
            _ = env.toasts.add(.{ .title = "Couldn't write the data dictionary", .description = why, .kind = .@"error", .timeout = 10 });
        } else if (job.wrote) {
            _ = env.toasts.add(.{ .title = "Data dictionary written", .description = job.path, .kind = .success, .timeout = 8 });
        }
        env.redraw();
    }

    fn begin(e: *Exporter, env: *Env, a: std.mem.Allocator, tables: []const driver.TableInfo, format: dict.Format) void {
        const path = (myzig.dialog.save(a, .{
            .title = "Export Data Dictionary",
            .name = std.fmt.allocPrint(a, "{s}-data-dictionary.{s}", .{ env.name, dict.extension(format) }) catch "data-dictionary",
            .extensions = &.{dict.extension(format)},
        }) catch null) orelse return;
        // Off the main thread only on a connection of its own.
        var conn = env.conn;
        var own = false;
        if (connect.canOpenTwice(env.saved)) {
            var why: connect.Failure = .{};
            const c = connect.open(e.gpa, env.io, env.saved, null, &why) orelse {
                _ = env.toasts.add(.{ .title = "Couldn't connect", .description = why.text(), .kind = .@"error", .timeout = 10 });
                return;
            };
            if (env.schema().len > 0) c.useSchema(env.schema()) catch {};
            conn = c;
            own = true;
        }
        e.env = env;
        const job = Job.create(e.gpa, env.io, .{
            .conn = conn,
            .owns_conn = own,
            .format = format,
            .path = path,
            .title = env.name,
            .engine = env.saved.kind.label(),
            .schema = env.schema(),
            .generated = dateText(a, env.wallMs()),
            .tables = tables,
        }, e, finished) catch {
            if (own) conn.close();
            return;
        };
        e.job = job;
        job.start(env.background and own);
    }

    pub fn view(e: *Exporter, c: *ui.Context, env: *Env, tables: []const driver.TableInfo) void {
        const d = ui.dialog(c, &e.dialog, .{ .width = .{ .px = 480 }, .dismissible = e.job == null }) orelse return;
        defer d.end();
        const th = c.theme;
        ui.text(c, "Export Data Dictionary", .{ .size = 15, .weight = .bold });
        if (e.job) |job| {
            const done = job.progress.load(.acquire);
            const total = job.tables.len;
            ui.text(c, c.print("Reading table {d} of {d}…", .{ done, total }), .{ .size = 13 });
            ui.progress(c, if (total > 0) @as(f32, @floatFromInt(done)) / @as(f32, @floatFromInt(total)) else 1, .fill);
            ui.row(c, .{ .width = .fill, .justify = .end });
            if (ui.button(c, if (job.cancelled.load(.acquire)) "Stopping…" else "Stop", .{ .disabled = job.cancelled.load(.acquire) }).clicked) job.cancel();
            ui.end(c);
            c.frameIn(0.2);
            return;
        }
        ui.text(c, "Writes the tables, views, columns, keys, indexes and comments to one file. It holds the schema and no rows.", .{ .size = 12, .color = th.muted, .wrap = true });
        var form = ui.form(c, .{});
        {
            const f = form.field("Format", .{});
            _ = ui.select(c, &e.format, &dict.format_labels, &e.format_box, .{ .width = .{ .px = 160 } });
            f.end();
        }
        {
            const f = form.field("Only names with", .{});
            _ = ui.textField(c, &e.filter, .{ .width = .{ .px = 240 }, .placeholder = "All tables", .label = "Only names with" });
            f.end();
        }
        form.end();
        const a = c.alloc();
        const chosen = matching(a, tables, std.mem.trim(u8, e.filter.text(), " ")) catch return;
        ui.text(c, c.print("{d} of {d} tables and views. Each takes a few queries, so a big schema can take minutes.", .{ chosen.len, tables.len }), .{ .size = 12, .color = th.muted, .wrap = true });
        ui.row(c, .{ .width = .fill, .gap = 8, .justify = .end });
        defer ui.end(c);
        if (ui.button(c, "Cancel", .{}).clicked) e.dialog.close();
        if (ui.button(c, "Save As…", .{ .variant = .primary, .disabled = chosen.len == 0 }).clicked) {
            e.begin(env, a, chosen, @enumFromInt(@min(e.format, dict.format_labels.len - 1)));
        }
    }
};

test "the job reads the tables and writes the file" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var msg: []const u8 = "";
    const conn = @import("sqlite_driver.zig").SqliteConn.open(gpa, ":memory:", false, &msg) catch return error.SkipZigTest;
    defer conn.close();
    for ([_][]const u8{
        "CREATE TABLE parent (id INTEGER PRIMARY KEY, name TEXT)",
        "CREATE TABLE child (id INTEGER PRIMARY KEY, parent_id INTEGER REFERENCES parent(id))",
        "INSERT INTO parent VALUES (1, 'A row that must stay out of the file')",
    }) |sql| {
        var r = try conn.run(gpa, sql, &.{});
        r.deinit();
    }
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "d.md", .data = "" });
    const path = try tmp.dir.realPathFileAlloc(io, "d.md", gpa);
    defer gpa.free(path);

    const Done = struct {
        ran: bool = false,
        wrote: bool = false,
        fn done(ctx: *anyopaque, job: *Job) void {
            const s: *@This() = @ptrCast(@alignCast(ctx));
            s.ran = true;
            s.wrote = job.wrote;
            job.destroy();
        }
    };
    var done: Done = .{};
    const job = try Job.create(gpa, io, .{
        .conn = conn,
        .owns_conn = false,
        .format = .markdown,
        .path = path,
        .title = "Shop",
        .engine = "SQLite",
        .schema = "",
        .generated = "",
        .tables = &.{ .{ .name = "parent", .kind = .table }, .{ .name = "child", .kind = .table } },
    }, &done, Done.done);
    job.start(false);
    try std.testing.expect(done.ran and done.wrote);

    const text = try tmp.dir.readFileAlloc(io, "d.md", gpa, .limited(1 << 20));
    defer gpa.free(text);
    try std.testing.expect(std.mem.indexOf(u8, text, "## parent") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "FK → parent.id") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "child.parent\\_id → id") != null);
    // Rows never go in.
    try std.testing.expect(std.mem.indexOf(u8, text, "must stay out") == null);
}

test "dates, and which tables are chosen" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("2024-02-29 01:02 UTC", dateText(a, 1709168520000));
    const tables = [_]driver.TableInfo{ .{ .name = "BM_ROOM", .kind = .table }, .{ .name = "orders", .kind = .table } };
    try std.testing.expectEqual(@as(usize, 2), (try matching(a, &tables, "")).len);
    const some = try matching(a, &tables, "bm_");
    try std.testing.expectEqual(@as(usize, 1), some.len);
    try std.testing.expectEqualStrings("BM_ROOM", some[0].name);
}
