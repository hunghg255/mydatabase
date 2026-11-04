//! Backing a database up to a file and restoring it: SQLite by VACUUM INTO, and
//! PostgreSQL and MySQL by their own tools (pg_dump, psql, mysqldump, mysql) in a
//! thread, with the password in the child's environment. A restore writes, so a
//! Read-Only connection doesn't offer it.
const std = @import("std");
const builtin = @import("builtin");
const myzig = @import("myzig");
const ui = myzig.ui;
const driver = @import("driver.zig");
const connect = @import("connect.zig");
const Env = @import("env.zig").Env;
const Saved = @import("store.zig").Saved;

pub const Mode = enum { backup, restore };

pub fn supported(kind: driver.Kind, mode: Mode) bool {
    return switch (kind) {
        .postgres, .mysql => true,
        .sqlite => mode == .backup,
        else => false,
    };
}

/// The command for a mode, with `file` the dump. Never holds the password.
pub fn command(a: std.mem.Allocator, s: Saved, mode: Mode, file: []const u8) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    const port = try std.fmt.allocPrint(a, "{d}", .{if (s.port > 0) s.port else s.kind.defaultPort()});
    const host = if (s.host.len > 0) s.host else "localhost";
    switch (s.kind) {
        .postgres => {
            try out.append(a, if (mode == .backup) "pg_dump" else "psql");
            try out.appendSlice(a, &.{ "-h", host, "-p", port });
            if (s.user.len > 0) try out.appendSlice(a, &.{ "-U", s.user });
            try out.append(a, "-w");
            if (s.database.len > 0) try out.appendSlice(a, &.{ "-d", s.database });
            if (mode == .restore) try out.appendSlice(a, &.{ "-v", "ON_ERROR_STOP=1", "-1" });
            try out.appendSlice(a, &.{ "-f", file });
        },
        .mysql => {
            try out.append(a, if (mode == .backup) "mysqldump" else "mysql");
            try out.appendSlice(a, &.{ "-h", host, "-P", port });
            if (s.user.len > 0) try out.appendSlice(a, &.{ "-u", s.user });
            if (mode == .backup) {
                try out.appendSlice(a, &.{ "--single-transaction", try std.fmt.allocPrint(a, "--result-file={s}", .{file}) });
                if (s.database.len > 0) try out.append(a, s.database);
            } else {
                if (s.database.len > 0) try out.append(a, s.database);
                // Quoted as the client's own command line wants.
                try out.appendSlice(a, &.{ "-e", try std.fmt.allocPrint(a, "source {s}", .{file}) });
            }
        },
        else => return error.Unsupported,
    }
    return out.items;
}

/// The statement SQLite backs up with.
pub fn vacuumInto(a: std.mem.Allocator, file: []const u8) ![]const u8 {
    return std.fmt.allocPrint(a, "VACUUM INTO {s}", .{try driver.quote(a, file, '\'')});
}

const Job = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    arena: std.heap.ArenaAllocator,
    argv: []const []const u8,
    /// The variable and value that hand the password over.
    env_name: []const u8 = "",
    env_value: []const u8 = "",
    done: std.atomic.Value(bool) = .init(false),
    failed: std.atomic.Value(bool) = .init(false),
    message: []const u8 = "",
    environ: *const std.process.Environ.Map,

    fn work(job: *Job) void {
        defer job.done.store(true, .release);
        const a = job.arena.allocator();
        var env = job.environ.clone(a) catch {
            job.message = "Out of memory";
            job.failed.store(true, .release);
            return;
        };
        if (job.env_name.len > 0) env.put(job.env_name, job.env_value) catch {};
        const run = std.process.run(a, job.io, .{ .argv = job.argv, .environ_map = &env, .create_no_window = true }) catch |e| {
            job.message = if (e == error.FileNotFound) std.fmt.allocPrint(a, "{s} isn't on the PATH", .{job.argv[0]}) catch "The tool wasn't found" else @errorName(e);
            job.failed.store(true, .release);
            return;
        };
        if (run.term != .exited or run.term.exited != 0) {
            job.message = if (run.stderr.len > 0) run.stderr[0..@min(run.stderr.len, 1000)] else "The tool failed";
            job.failed.store(true, .release);
        }
    }
};

pub const Dialog = struct {
    gpa: std.mem.Allocator,
    dialog: ui.OverlayState = .{},
    confirm: bool = false,
    mode: Mode = .backup,
    file: ui.TextBuffer = .{},
    job: ?*Job = null,

    pub fn init(gpa: std.mem.Allocator) Dialog {
        return .{ .gpa = gpa };
    }

    pub fn deinit(d: *Dialog) void {
        // A tool still running ends on its own, and its job stays allocated.
        if (d.job) |j| if (j.done.load(.acquire)) free(d, j);
    }

    fn free(d: *Dialog, j: *Job) void {
        j.arena.deinit();
        d.gpa.destroy(j);
        d.job = null;
    }

    pub fn open(d: *Dialog, mode: Mode) void {
        d.mode = mode;
        d.confirm = false;
        d.dialog.show();
    }

    fn begin(d: *Dialog, env: *Env) void {
        const file = std.mem.trim(u8, d.file.text(), " \"");
        if (env.saved.kind == .sqlite) {
            var arena: std.heap.ArenaAllocator = .init(d.gpa);
            defer arena.deinit();
            const sql = vacuumInto(arena.allocator(), file) catch return;
            if (env.conn.run(d.gpa, sql, &.{})) |res| {
                var r = res;
                r.deinit();
                env.info("Backed up");
                d.dialog.close();
            } else |_| _ = env.toasts.add(.{ .title = "The backup failed", .description = env.conn.lastError(), .kind = .@"error", .timeout = 10 });
            return;
        }
        const environ = @import("ssh_tunnel.zig").environ orelse return env.fail("The environment isn't known");
        const job = d.gpa.create(Job) catch return;
        job.* = .{ .gpa = d.gpa, .io = env.io, .arena = .init(d.gpa), .argv = &.{}, .environ = environ };
        const a = job.arena.allocator();
        job.argv = command(a, env.saved, d.mode, a.dupe(u8, file) catch file) catch return;
        if (connect.password(a, env.saved.id)) |pw| {
            job.env_name = if (env.saved.kind == .postgres) "PGPASSWORD" else "MYSQL_PWD";
            job.env_value = pw;
        }
        d.job = job;
        if (!env.background) {
            job.work();
            return;
        }
        const t = std.Thread.spawn(.{}, Job.work, .{job}) catch {
            job.work();
            return;
        };
        t.detach();
    }

    pub fn view(d: *Dialog, c: *ui.Context, env: *Env) void {
        const dlg = ui.dialog(c, &d.dialog, .{ .width = .{ .px = 560 }, .dismissible = d.job == null }) orelse return;
        defer dlg.end();
        const th = c.theme;
        const restoring = d.mode == .restore;
        ui.text(c, if (restoring) "Restore from a File" else "Back Up to a File", .{ .size = 15, .weight = .bold });
        if (d.job) |job| {
            if (!job.done.load(.acquire)) {
                ui.text(c, c.print("Running {s}…", .{job.argv[0]}), .{ .size = 13 });
                ui.spinner(c, .{ .size = 16 });
                c.frameIn(0.2);
                return;
            }
            if (job.failed.load(.acquire)) {
                _ = env.toasts.add(.{ .title = if (restoring) "The restore failed" else "The backup failed", .description = c.alloc().dupe(u8, job.message) catch "", .kind = .@"error", .timeout = 12 });
            } else {
                env.info(if (restoring) "Restored" else "Backed up");
                if (restoring) env.schema_dirty = true;
                d.dialog.close();
            }
            free(d, job);
            return;
        }
        ui.row(c, .{ .width = .fill, .gap = 8, .align_items = .center });
        _ = ui.textField(c, &d.file, .{ .width = .fill, .size = 13, .placeholder = "Path of the file", .label = "File" });
        if (ui.button(c, "Choose…", .{ .size = 12 }).clicked) {
            if (restoring) {
                if (myzig.dialog.open(c.alloc(), .{ .title = "Choose a dump", .extensions = &.{ "sql", "dump", "txt" } }) catch null) |paths| if (paths.len > 0) d.file.set(paths[0]);
            } else if (myzig.dialog.save(c.alloc(), .{ .title = "Back up to", .name = "backup.sql", .extensions = &.{"sql"} }) catch null) |path| d.file.set(path);
        }
        ui.end(c);
        const file = std.mem.trim(u8, d.file.text(), " \"");
        if (env.saved.kind == .sqlite) {
            ui.text(c, "Writes a clean copy of the whole database with VACUUM INTO. The file must not exist yet.", .{ .size = 12, .color = th.muted, .wrap = true });
        } else if (command(c.alloc(), env.saved, d.mode, if (file.len > 0) file else "<file>")) |argv| {
            ui.text(c, std.mem.join(c.alloc(), " ", argv) catch "", .{ .size = 11, .mono = true, .color = th.muted, .wrap = true });
            ui.text(c, "Runs that tool from your PATH. The password goes to it through its environment.", .{ .size = 12, .color = th.muted, .wrap = true });
        } else |_| {}
        if (restoring) {
            ui.text(c, c.print("This runs the file's statements on “{s}”. They can overwrite data, and Safe Mode can't check them.", .{env.name}), .{ .size = 12, .color = th.warning, .wrap = true });
            _ = ui.checkbox(c, "I understand what this file will do", &d.confirm);
        }
        ui.row(c, .{ .width = .fill, .gap = 8, .justify = .end });
        defer ui.end(c);
        if (ui.button(c, "Cancel", .{}).clicked) d.dialog.close();
        const ready = file.len > 0 and (!restoring or (d.confirm and env.saved.level() != .read_only));
        if (ui.button(c, if (restoring) "Restore" else "Back Up", .{ .variant = if (restoring) .danger else .primary, .disabled = !ready }).clicked) d.begin(env);
    }
};

test "commands name the tools, never the password" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const pg: Saved = .{ .id = 1, .name = "x", .kind = .postgres, .host = "db", .port = 5433, .user = "me", .database = "app" };
    const dump = try command(a, pg, .backup, "x.sql");
    try std.testing.expectEqualStrings("pg_dump -h db -p 5433 -U me -w -d app -f x.sql", try std.mem.join(a, " ", dump));
    const load = try command(a, pg, .restore, "x.sql");
    try std.testing.expectEqualStrings("psql -h db -p 5433 -U me -w -d app -v ON_ERROR_STOP=1 -1 -f x.sql", try std.mem.join(a, " ", load));
    const my: Saved = .{ .id = 2, .name = "y", .kind = .mysql, .host = "h", .user = "u", .database = "d" };
    try std.testing.expectEqualStrings("mysqldump -h h -P 3306 -u u --single-transaction --result-file=f d", try std.mem.join(a, " ", try command(a, my, .backup, "f")));
    try std.testing.expect(!supported(.oracle, .backup));
    try std.testing.expect(!supported(.sqlite, .restore));
}

test "VACUUM INTO copies a SQLite database" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var msg: []const u8 = "";
    const conn = @import("sqlite_driver.zig").SqliteConn.open(gpa, ":memory:", false, &msg) catch return error.SkipZigTest;
    defer conn.close();
    var made = try conn.run(gpa, "CREATE TABLE t (a)", &.{});
    made.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const dir = try tmp.dir.realPathFileAlloc(io, ".", a);
    const file = try std.fs.path.join(a, &.{ dir, "o'copy.db" });
    var r = try conn.run(gpa, try vacuumInto(a, file), &.{});
    r.deinit();
    const copy = @import("sqlite_driver.zig").SqliteConn.open(gpa, file, true, &msg) catch return error.TestUnexpectedResult;
    defer copy.close();
    var rs = try copy.run(gpa, "SELECT name FROM sqlite_master", &.{});
    defer rs.deinit();
    try std.testing.expectEqualStrings("t", rs.cell(0, 0).text);
}
