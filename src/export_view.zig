//! Export: rows to a file, in a format, from the rows shown or every row
//! the query (or the table's filter) gives. Every row is read off the main
//! thread, on a connection of its own, and can be stopped.
const std = @import("std");
const myzig = @import("myzig");
const ui = myzig.ui;
const driver = @import("driver.zig");
const formats = @import("formats.zig");
const xlsx = @import("xlsx.zig");
const worker = @import("worker.zig");
const connect = @import("connect.zig");
const Env = @import("env.zig").Env;

pub const Source = struct {
    rs: *const driver.ResultSet,
    /// The table INSERTs go into.
    table: []const u8,
    skip: ?usize = null,
    /// Every row: a statement that reads them all (no LIMIT), or null
    /// when only the rows shown can be had.
    all_sql: ?[]const u8 = null,
};

const format_labels = blk: {
    var labels: [formats.export_formats.len][]const u8 = undefined;
    for (formats.export_formats, 0..) |f, i| labels[i] = f.label();
    break :blk labels;
};

pub const Exporter = struct {
    dialog: ui.OverlayState = .{},
    format: usize = 0,
    format_box: ui.SelectState = .{},
    every_row: bool = false,
    header: bool = true,
    /// Reading every row, the format they go to, and where: a file (owned),
    /// or the clipboard when null.
    job: ?*worker.Job = null,
    job_format: formats.Format = .csv,
    job_path: ?[]u8 = null,
    read_done: bool = false,

    pub fn show(e: *Exporter) void {
        e.dialog.show();
    }

    /// The tab closes: a read still running frees itself.
    pub fn deinit(e: *Exporter, gpa: std.mem.Allocator) void {
        if (e.job) |job| job.abandon(job.owns_conn);
        e.job = null;
        e.forgetPath(gpa);
    }

    fn forgetPath(e: *Exporter, gpa: std.mem.Allocator) void {
        if (e.job_path) |p| gpa.free(p);
        e.job_path = null;
    }

    pub fn view(e: *Exporter, c: *ui.Context, env: *Env, src: Source) void {
        const th = c.theme;
        if (e.read_done) e.finish(c, env, src);
        const d = ui.dialog(c, &e.dialog, .{ .width = .{ .px = 420 } }) orelse return;
        defer d.end();
        ui.text(c, "Export", .{ .size = 16, .weight = .bold });
        if (e.job) |job| {
            ui.row(c, .{ .gap = 8, .align_items = .center });
            ui.spinner(c, .{ .size = 14 });
            ui.textf(c, .{ .size = 12, .color = th.muted }, "Reading every row… {d:.1}s", .{@as(f64, @floatFromInt(job.runningMs())) / 1000});
            ui.end(c);
            c.animationFrame();
            ui.row(c, .{ .width = .fill, .justify = .end });
            if (ui.button(c, "Stop", .{ .icon = "stop.circle" }).clicked) job.cancel();
            ui.end(c);
            return;
        }
        var form = ui.form(c, .{});
        {
            const f = form.field("Format", .{});
            _ = ui.select(c, &e.format, &format_labels, &e.format_box, .{ .width = .fill });
            f.end();
        }
        form.end();
        const fmt = formats.export_formats[@min(e.format, formats.export_formats.len - 1)];
        if (fmt == .csv or fmt == .tsv or fmt == .xlsx) _ = ui.checkbox(c, "Column names in the first line", &e.header);
        if (src.all_sql != null) {
            var scope: usize = @intFromBool(e.every_row);
            if (ui.segmented(c, &.{ "Rows shown", "Every row" }, &scope)) e.every_row = scope == 1;
        }
        const reads = e.every_row and src.all_sql != null;
        ui.textf(c, .{ .size = 12, .color = th.muted, .wrap = true }, "{s}", .{if (reads) c.print("Runs the query again and keeps up to {d} rows.", .{driver.fetch_all_rows}) else c.print("{d} rows.", .{src.rs.row_count})});
        ui.row(c, .{ .width = .fill, .gap = 8, .justify = .end });
        defer ui.end(c);
        if (ui.button(c, "Cancel", .{}).clicked) e.dialog.close();
        // A workbook is a binary file: there is no text of it to copy.
        if (ui.button(c, "Copy", .{ .disabled = fmt == .xlsx or fmt == .parquet }).clicked) {
            if (reads) {
                e.startRead(env, src.all_sql.?, fmt, null);
            } else if (e.render(c.alloc(), env, src, src.rs, fmt)) |text| {
                c.clipboard.write(c.clipboard.ctx, text);
                env.info("Copied");
                e.dialog.close();
            }
        }
        if (ui.button(c, "Export…", .{ .variant = .primary }).clicked) {
            const name = c.print("{s}.{s}", .{ src.table, fmt.extension() });
            const path = (myzig.dialog.save(c.alloc(), .{ .title = "Export", .name = name, .extensions = &.{fmt.extension()} }) catch null) orelse return;
            if (reads) {
                e.startRead(env, src.all_sql.?, fmt, path);
            } else if (e.render(c.alloc(), env, src, src.rs, fmt)) |text| {
                if (e.writeFile(c.alloc(), env, path, fmt, text)) e.dialog.close();
            }
        }
    }

    /// Reads every row in a thread, on a connection of its own where a second
    /// one would see the same data.
    fn startRead(e: *Exporter, env: *Env, sql: []const u8, fmt: formats.Format, path: ?[]const u8) void {
        var own: ?driver.Conn = null;
        if (connect.canOpenTwice(env.saved)) {
            var why: connect.Failure = .{};
            own = connect.open(env.gpa, env.io, env.saved, null, &why);
            if (own == null) {
                _ = env.toasts.add(.{ .title = "Couldn't open a connection to read the rows", .kind = .@"error" });
                return;
            }
            if (env.schema().len > 0) own.?.useSchema(env.schema()) catch {};
        }
        const job = worker.Job.create(env.gpa, env.io, own orelse env.conn, &.{sql}, e, readFinished) catch {
            if (own) |c| c.close();
            return;
        };
        job.ctx_env = env;
        job.owns_conn = own != null;
        job.row_limit = driver.fetch_all_rows;
        e.forgetPath(env.gpa);
        e.job_format = fmt;
        e.job_path = if (path) |p| env.gpa.dupe(u8, p) catch null else null;
        e.job = job;
        job.start(env.background and own != null);
    }

    fn readFinished(ctx: *anyopaque, job: *worker.Job) void {
        const e: *Exporter = @ptrCast(@alignCast(ctx));
        e.read_done = true;
        if (job.ctx_env) |env| {
            const typed: *Env = @ptrCast(@alignCast(env));
            typed.redraw();
        }
    }

    /// The read is over: writes what it got, on the main thread.
    fn finish(e: *Exporter, c: *ui.Context, env: *Env, src: Source) void {
        e.read_done = false;
        const job = e.job orelse return;
        e.job = null;
        defer job.destroy();
        defer e.forgetPath(env.gpa);
        c.changed = true;
        const o = if (job.outcomes.items.len > 0) &job.outcomes.items[0] else return;
        if (o.err) |msg| {
            if (std.mem.eql(u8, msg, "Query cancelled")) {
                _ = env.toasts.add(.{ .title = "Export stopped" });
            } else _ = env.toasts.add(.{ .title = "Couldn't read the rows", .description = msg, .kind = .@"error", .timeout = 8 });
            return;
        }
        const rs = if (o.rs) |*r| r else return;
        const text = e.render(c.alloc(), env, src, rs, e.job_format) orelse return;
        if (e.job_path) |path| {
            if (!e.writeFile(c.alloc(), env, path, e.job_format, text)) return;
        } else {
            c.clipboard.write(c.clipboard.ctx, text);
            env.info("Copied");
        }
        // Said last, so that a success's toast doesn't hide it.
        if (rs.truncated) _ = env.toasts.add(.{ .title = c.print("Only the first {d} rows were kept", .{rs.row_count}), .kind = .@"error", .timeout = 10 });
        e.dialog.close();
    }

    fn writeFile(e: *Exporter, a: std.mem.Allocator, env: *Env, path: []const u8, fmt: formats.Format, text: []const u8) bool {
        _ = e;
        const data = std.mem.concat(a, u8, &.{ formats.filePrefix(fmt), text }) catch return false;
        std.Io.Dir.cwd().writeFile(env.io, .{ .sub_path = path, .data = data }) catch |err| {
            _ = env.toasts.add(.{ .title = "Couldn't write the file", .description = @errorName(err), .kind = .@"error" });
            return false;
        };
        _ = env.toasts.add(.{ .title = "Exported", .description = path, .kind = .success });
        return true;
    }

    /// `rs`, the rows shown or those read, in the format.
    fn render(e: *Exporter, a: std.mem.Allocator, env: *Env, src: Source, rs: *const driver.ResultSet, fmt: formats.Format) ?[]const u8 {
        const skip = if (rs != src.rs) (if (src.skip) |s| (if (s < src.rs.columns.len) rs.columnIndex(src.rs.columns[s]) else null) else null) else src.skip;
        const sel: formats.Selection = .{
            .rs = rs,
            .skip = skip,
            .header = e.header,
            .table = src.table,
            .quote = env.conn.dialect.quote,
        };
        const text = formats.toOwned(a, sel, fmt) catch |err| {
            _ = env.toasts.add(.{ .title = if (err == error.TooBig) "Too many rows for this format" else "Couldn't write the rows", .kind = .@"error" });
            return null;
        };
        if (fmt == .xlsx) {
            const cut = xlsx.cutCells(sel);
            if (cut > 0) _ = env.toasts.add(.{ .title = std.fmt.allocPrint(a, "{d} long value(s) were cut to fit a cell of Excel", .{cut}) catch "Long values were cut", .kind = .@"error", .timeout = 10 });
        }
        return text;
    }
};
