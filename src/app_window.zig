//! A window of the app: the connections (`Welcome`) until one opens, then
//! its sessions, one showing at a time, with a strip along the top to switch
//! between them. New Window (⇧⌘N) opens another window. What windows share
//! (the store, the MCP server) is the `Shared` app's.
const std = @import("std");
const driver = @import("driver.zig");
const myzig = @import("myzig");
const ui = myzig.ui;
const store_mod = @import("store.zig");
const SqliteConn = @import("sqlite_driver.zig").SqliteConn;
const Session = @import("session.zig").Session;
const Welcome = @import("welcome.zig").Welcome;
const sample = @import("sample.zig");
const conn_import = @import("conn_import.zig");
const connector = @import("connect.zig");
const PrefsView = @import("prefs_view.zig").PrefsView;
const connect_job = @import("connect_job.zig");
const ConnectJob = connect_job.Job;

/// What the windows share; the app's main keeps it.
pub const Shared = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    data_dir: ?[]const u8,
    store: store_mod.Store,
    /// Queries run in threads; not in headless runs.
    background: bool = true,
    /// Opens another window (the app's main does it).
    open_window: ?*const fn (shared: *Shared) void = null,
    /// The MCP server's state, shown in every window's preferences.
    mcp_running: bool = false,
    mcp_url: [64]u8 = undefined,
    mcp_url_len: usize = 0,
    mcp_token: [64]u8 = undefined,
    /// Sends a system notification (main's).
    notify: ?*const fn (shared: *Shared, title: []const u8, body: []const u8) void = null,
    /// Starts or stops the MCP server as the preference says (main's).
    sync_mcp: ?*const fn (shared: *Shared) void = null,
};

/// How often what is open gets noted.
const autosave_seconds = 15;

pub const Win = struct {
    shared: *Shared,
    window: ?*myzig.Window = null,
    toasts: ui.Toasts = .{},
    welcome: Welcome = .{},
    prefs: PrefsView = .{},
    connecting: ?*ConnectJob = null,
    restoring: bool = false,
    /// A last connection waiting for the user to say whether to reopen it.
    reopen_id: ?u64 = null,
    saved_at_ms: i64 = 0,
    saved_hash: u64 = 0,
    /// The connections open in this window.
    sessions: std.ArrayList(*Session) = .empty,
    /// Which of them shows; null shows the connections to choose from.
    current: ?usize = null,

    pub fn create(shared: *Shared) !*Win {
        const w = try shared.gpa.create(Win);
        w.* = .{ .shared = shared };
        return w;
    }

    /// The window closes: its session is remembered for the next launch.
    pub fn destroy(w: *Win) void {
        const gpa = w.shared.gpa;
        if (w.connecting) |j| j.canceled = true;
        // The next launch opens the one that was showing.
        if (w.shownSession() orelse lastOf(w.sessions.items)) |s| w.remember(s);
        for (w.sessions.items) |s| s.destroy();
        w.sessions.deinit(gpa);
        w.welcome.deinit(gpa);
        gpa.destroy(w);
    }

    fn lastOf(sessions: []const *Session) ?*Session {
        return if (sessions.len > 0) sessions[sessions.len - 1] else null;
    }

    fn shownSession(w: *const Win) ?*Session {
        const i = w.current orelse return null;
        return if (i < w.sessions.items.len) w.sessions.items[i] else null;
    }

    /// Shows a session, or with null the connections.
    fn show(w: *Win, i: ?usize) void {
        w.current = i;
        if (w.shownSession()) |s| {
            var buf: [160]u8 = undefined;
            w.setTitle(std.fmt.bufPrint(&buf, "{s} — mydatabase", .{s.saved.name}) catch "mydatabase");
        } else w.setTitle("mydatabase");
    }

    /// Closes a session; another shows, or the connections.
    fn closeSession(w: *Win, i: usize) void {
        const s = w.sessions.orderedRemove(i);
        s.destroy();
        if (w.sessions.items.len == 0) {
            // Nothing open: the next launch starts at the connections.
            w.store().remember(.{});
            return w.show(null);
        }
        const shown = w.current orelse return;
        w.show(if (shown > i or shown == w.sessions.items.len) shown - 1 else shown);
    }

    /// The session of a saved connection, if it's open here.
    fn openIndex(w: *const Win, id: u64) ?usize {
        if (id == 0) return null;
        for (w.sessions.items, 0..) |s, i| if (s.saved.id == id) return i;
        return null;
    }

    /// The strip of open connections, and + for another.
    fn strip(w: *Win, c: *ui.Context) void {
        const th = c.theme;
        ui.row(c, .{ .width = .fill, .height = .{ .px = 30 }, .padding = .xy(6, 3), .gap = 4, .scroll = true, .scrollbar = false, .align_items = .stretch, .background = th.surface });
        defer ui.end(c);
        var close: ?usize = null;
        for (w.sessions.items, 0..) |s, i| {
            ui.keyed(c, @intFromPtr(s));
            const active = w.current == i;
            const it = ui.pressable(c, .{ .direction = .row, .padding = .{ .left = 8, .right = 2 }, .gap = 6, .align_items = .center, .radius = 5, .background = if (active) th.background else null, .border = if (active) th.border else null }, if (active) null else th.surface_hover);
            ui.icon(c, "internaldrive", .{ .size = 12, .color = @import("session.zig").tagColor(th, s.saved.tag) });
            ui.text(c, s.saved.name, .{ .size = 12, .weight = if (active) .medium else .regular, .color = if (active) th.text else th.muted });
            if (ui.button(c, "", .{ .icon = "xmark", .size = 9, .variant = .ghost }).clicked) close = i;
            ui.end(c);
            if (it.clicked and close == null) w.show(i);
        }
        const add = ui.button(c, "", .{ .icon = "plus", .size = 11, .variant = .ghost });
        if (add.clicked) w.show(null);
        ui.tooltip(c, add, "Connect to another database");
        // A server with no guard on it should look like one. Local files are the norm.
        if (w.shownSession()) |s| if (s.saved.level() == .off and !s.saved.kind.file()) {
            ui.spacer(c);
            ui.row(c, .{ .align_items = .center, .padding = .{ .right = 4 } });
            ui.badge(c, "Safe Mode Off", th.danger);
            ui.end(c);
        };
        if (close) |i| {
            w.closeSession(i);
            c.changed = true;
        }
    }

    /// The names of the window's connections; "" for the one showing.
    fn peerNames(w: *Win, c: *ui.Context) []const []const u8 {
        if (w.sessions.items.len < 2) return &.{};
        const names = c.alloc().alloc([]const u8, w.sessions.items.len) catch return &.{};
        for (w.sessions.items, names, 0..) |s, *n, i| n.* = if (w.current != null and w.current.? == i) "" else s.saved.name;
        return names;
    }

    /// A query tab asked to go to another connection: its text opens there.
    fn sendTab(w: *Win, s: *Session) void {
        const to = s.moved_to orelse return;
        s.moved_to = null;
        if (to >= w.sessions.items.len or s.moved_tab >= s.tabs.items.len or s.tabs.items[s.moved_tab] != .query) return;
        const gpa = w.shared.gpa;
        const text = s.tabs.items[s.moved_tab].query.code.area.text(gpa);
        defer gpa.free(text);
        w.sessions.items[to].newQuery(text);
        s.closeTab(s.moved_tab);
        w.show(to);
    }

    fn store(w: *Win) *store_mod.Store {
        return &w.shared.store;
    }

    fn remember(w: *Win, s: *Session) void {
        var arena: std.heap.ArenaAllocator = .init(w.shared.gpa);
        defer arena.deinit();
        w.store().remember(s.snapshot(arena.allocator()));
    }

    /// Notes what is open every so often, so that a crash loses little.
    fn autosave(w: *Win, c: *ui.Context, s: *Session) void {
        if (!s.env.background or !w.store().prefs.restore_session) return;
        c.frameIn(autosave_seconds);
        const now = s.env.wallMs();
        if (now - w.saved_at_ms < autosave_seconds * 1000) return;
        w.saved_at_ms = now;
        var arena: std.heap.ArenaAllocator = .init(w.shared.gpa);
        defer arena.deinit();
        const last = s.snapshot(arena.allocator());
        var h: std.hash.Wyhash = .init(last.connection);
        for (last.tabs) |t| {
            h.update(@tagName(t.kind));
            h.update(t.text);
        }
        const hash = h.final();
        if (hash == w.saved_hash) return;
        w.saved_hash = hash;
        w.store().remember(last);
    }

    /// Reopens the last connection and its tabs, on its own only if it is Read-Only.
    /// Reopening logs in, and the tabs read, so anything else asks first.
    pub fn restore(w: *Win, may_connect: bool) void {
        const st = w.store();
        if (!st.prefs.restore_session or st.last.connection == 0) return;
        const saved = st.find(st.last.connection) orelse return;
        if (!may_connect or saved.level() != .read_only) {
            w.reopen_id = saved.id;
            return;
        }
        w.restoring = true;
        w.connect(saved.*);
    }

    /// Asks whether to reopen the last connection, above the list of connections.
    fn reopenBar(w: *Win, c: *ui.Context) void {
        const id = w.reopen_id orelse return;
        const saved = w.store().find(id) orelse {
            w.reopen_id = null;
            return;
        };
        const th = c.theme;
        ui.row(c, .{ .width = .fill, .gap = 8, .align_items = .center, .padding = .{ .left = 14, .right = 14, .top = 8, .bottom = 8 }, .background = th.surface });
        ui.text(c, c.print("Reopen “{s}” and its tabs?", .{saved.name}), .{ .size = 13, .weight = .semibold });
        ui.text(c, c.print("Safe Mode: {s}.{s}", .{ saved.level().label(), if (saved.kind.file()) "" else " This logs in to the server." }), .{ .size = 12, .color = th.muted });
        ui.spacer(c);
        if (ui.button(c, "Reopen", .{ .size = 12, .variant = .primary }).clicked) {
            w.reopen_id = null;
            w.restoring = true;
            w.connect(saved.*);
        }
        if (ui.button(c, "Not Now", .{ .size = 12 }).clicked) w.reopen_id = null;
        ui.end(c);
        ui.divider(c);
    }

    pub fn view(w: *Win, c: *ui.Context) void {
        const st = w.store();
        PrefsView.applyTheme(st, c);
        if (c.shortcut(.{ .key = 'n', .cmd = true, .shift = true })) if (w.shared.open_window) |f| f(w.shared);
        if (w.sessions.items.len > 1) {
            if (c.shortcut(.{ .key = ui.Shortcut.right, .cmd = true, .alt = true })) w.show(((w.current orelse w.sessions.items.len - 1) + 1) % w.sessions.items.len);
            if (c.shortcut(.{ .key = ui.Shortcut.left, .cmd = true, .alt = true })) w.show(((w.current orelse 0) + w.sessions.items.len - 1) % w.sessions.items.len);
        }
        ui.column(c, .{ .width = .fill, .height = .fill });
        if (w.sessions.items.len > 0) w.strip(c);
        if (w.shownSession()) |s| {
            w.reopen_id = null;
            ui.keyed(c, @intFromPtr(s));
            s.peers = w.peerNames(c);
            s.view(c);
            w.sendTab(s);
            w.autosave(c, s);
            if (s.want_prefs) {
                s.want_prefs = false;
                w.prefs.show(st);
            }
            if (s.disconnect) {
                w.closeSession(w.current.?);
                c.changed = true;
            }
        } else {
            w.reopenBar(c);
            switch (w.welcome.view(c, st)) {
                .none => {},
                .connect => |saved| if (w.openIndex(saved.id)) |i| w.show(i) else w.connect(saved),
                .save => |r| {
                    const id = st.put(r.saved);
                    // Passwords go to the system's secret store, by id.
                    if (!r.saved.kind.file()) {
                        connector.savePassword(w.shared.gpa, id, r.password);
                        // Empty keeps what is there: the form doesn't show them.
                        if (r.ssh_password.len > 0) connector.saveTunnelSecret(w.shared.gpa, "ssh", id, r.ssh_password);
                        if (r.proxy_password.len > 0) connector.saveTunnelSecret(w.shared.gpa, "proxy", id, r.proxy_password);
                    }
                    w.welcome.dialog.close();
                    if (r.connect) if (st.find(id)) |s| {
                        // It may have changed: open it again, as it is now.
                        if (w.openIndex(id)) |i| w.closeSession(i);
                        w.connect(s.*);
                    };
                },
                .test_connection => |t| w.testConnection(t.saved, t.password),
                .open_file => w.openFile(),
                .open_data => w.chooseDataFile(),
                .sample => w.openSample(),
                .prefs => w.prefs.show(st),
                .import_connections => w.importConnections(),
                .export_connections => w.exportConnections(),
            }
        }
        ui.end(c);
        w.connectingView(c);
        w.prefs.mcp_running = w.shared.mcp_running;
        w.prefs.mcp_url = w.shared.mcp_url;
        w.prefs.mcp_url_len = w.shared.mcp_url_len;
        w.prefs.mcp_token = w.shared.mcp_token;
        w.prefs.view(c, st);
        if (w.prefs.mcp_changed) {
            w.prefs.mcp_changed = false;
            if (w.shared.sync_mcp) |f| if (w.shared.background) f(w.shared);
        }
        _ = ui.toasts(c, &w.toasts);
    }

    fn setTitle(w: *Win, title: []const u8) void {
        if (w.window) |win| win.setTitle(title);
    }

    fn connectOrShow(w: *Win, saved: store_mod.Saved) void {
        if (w.openIndex(saved.id)) |i| w.show(i) else w.connect(saved);
    }

    pub fn connect(w: *Win, saved: store_mod.Saved) void {
        w.startJob(saved, null, .open);
    }

    fn testConnection(w: *Win, saved: store_mod.Saved, pw: []const u8) void {
        w.welcome.setTestResult(w.shared.gpa, true, "Testing…");
        w.startJob(saved, if (pw.len > 0) pw else null, .test_only);
    }

    fn startJob(w: *Win, saved: store_mod.Saved, pw: ?[]const u8, purpose: connect_job.Purpose) void {
        if (w.connecting != null) return;
        const job = ConnectJob.create(w.shared.gpa, w.shared.io, saved, pw, purpose, w, connected) catch return;
        w.connecting = job;
        // SQLite opens at once; network engines in a thread.
        job.start(w.shared.background and !saved.kind.file());
    }

    fn connected(ctx: *anyopaque, job: *ConnectJob) void {
        const w: *Win = @ptrCast(@alignCast(ctx));
        w.connecting = null;
        defer job.destroy();
        defer if (w.window) |win| win.redraw();
        if (job.purpose == .test_only) {
            if (job.summary_len > 0) w.welcome.setTestResult(w.shared.gpa, true, job.summaryText()) else w.welcome.setTestResult(w.shared.gpa, false, job.failure.text());
            return;
        }
        const conn = job.conn orelse {
            _ = w.toasts.add(.{ .title = "Couldn't connect", .description = job.failure.text(), .kind = .@"error", .timeout = 8 });
            w.restoring = false;
            return;
        };
        job.conn = null;
        w.welcome.dialog.close();
        const session = Session.create(.{
            .gpa = w.shared.gpa,
            .io = w.shared.io,
            .store = w.store(),
            .toasts = &w.toasts,
            .window = w.window,
            .background = w.shared.background,
            .notifier = .{ .ctx = w.shared, .func = notifyShared },
        }, conn, job.effective);
        session.tunnel = job.tunnel;
        job.tunnel = null;
        session.saved.name = session.strings.allocator().dupe(u8, job.saved.name) catch session.saved.name;
        if (w.restoring) session.restore(w.store().last);
        w.sessions.append(w.shared.gpa, session) catch {
            session.destroy();
            w.restoring = false;
            return;
        };
        w.show(w.sessions.items.len - 1);
        w.restoring = false;
    }

    fn notifyShared(ctx: *anyopaque, title: []const u8, body: []const u8) void {
        const shared: *Shared = @ptrCast(@alignCast(ctx));
        if (shared.notify) |f| f(shared, title, body);
    }

    /// "Connecting…" over the window while a connection opens.
    fn connectingView(w: *Win, c: *ui.Context) void {
        const job = w.connecting orelse return;
        if (job.purpose == .test_only) return;
        const th = c.theme;
        ui.column(c, .{ .absolute = true, .width = .fill, .height = .fill, .align_items = .center, .justify = .center, .background = th.background.alpha(0.6) });
        ui.column(c, .{ .padding = .all(24), .gap = 12, .radius = 14, .background = th.surface, .border = th.border, .align_items = .center, .shadow = .{ .blur = 24, .y = 8 } });
        ui.spinner(c, .{ .size = 22 });
        ui.text(c, c.print("Connecting to {s}…", .{job.saved.name}), .{ .size = 14, .weight = .semibold });
        if (job.saved.ssh) ui.text(c, "Opening the SSH tunnel", .{ .size = 12, .color = th.muted });
        if (ui.button(c, "Cancel", .{ .size = 12 }).clicked) {
            // The thread finishes on its own; what it opens is closed then.
            job.canceled = true;
            w.connecting = null;
            w.restoring = false;
        }
        ui.end(c);
        ui.end(c);
        c.animationFrame();
    }

    fn openFile(w: *Win) void {
        var arena: std.heap.ArenaAllocator = .init(w.shared.gpa);
        defer arena.deinit();
        const paths = (myzig.dialog.open(arena.allocator(), .{
            .title = "Open a database file",
            .extensions = &.{ "db", "sqlite", "sqlite3", "db3", "duckdb", "ddb" },
        }) catch null) orelse return;
        if (paths.len == 0) return;
        const path = paths[0];
        const ext = std.fs.path.extension(path);
        const kind: driver.Kind = if (std.mem.eql(u8, ext, ".duckdb") or std.mem.eql(u8, ext, ".ddb")) .duckdb else .sqlite;
        const st = w.store();
        // Reuse the saved connection of that file, or save one.
        for (st.connections.items) |s| if (s.kind == kind and std.mem.eql(u8, s.path, path)) return w.connectOrShow(s);
        const id = st.put(.{ .id = 0, .name = std.fs.path.stem(path), .path = path, .kind = kind });
        if (st.find(id)) |s| w.connect(s.*);
    }

    fn chooseDataFile(w: *Win) void {
        var arena: std.heap.ArenaAllocator = .init(w.shared.gpa);
        defer arena.deinit();
        const paths = (myzig.dialog.open(arena.allocator(), .{ .title = "Open a data file", .extensions = &@import("data_file.zig").extensions }) catch null) orelse return;
        if (paths.len > 0) w.openDataFile(paths[0]);
    }

    /// A file's rows in a table of a private in-memory database.
    pub fn openDataFile(w: *Win, path: []const u8) void {
        const gpa = w.shared.gpa;
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const fail = struct {
            fn say(win: *Win, what: []const u8) void {
                _ = win.toasts.add(.{ .title = "Couldn't open the file", .description = what, .kind = .@"error", .timeout = 8 });
            }
        }.say;
        const bytes = std.Io.Dir.cwd().readFileAlloc(w.shared.io, path, a, .limited(1 << 30)) catch |e| return fail(w, @errorName(e));
        const rows = @import("data_file.zig").parse(a, path, bytes) catch |e| return fail(w, @errorName(e));
        var msg: []const u8 = "";
        const conn = SqliteConn.open(gpa, ":memory:", false, &msg) catch return fail(w, msg);
        const table = @import("data_open.zig").tableName(a, path) catch return conn.close();
        _ = @import("data_open.zig").load(a, gpa, conn, table, rows) catch |e| {
            fail(w, if (e == error.Failed) conn.lastError() else @errorName(e));
            return conn.close();
        };
        const session = Session.create(.{
            .gpa = gpa,
            .io = w.shared.io,
            .store = w.store(),
            .toasts = &w.toasts,
            .window = w.window,
            .background = w.shared.background,
            .notifier = .{ .ctx = w.shared, .func = notifyShared },
        }, conn, .{ .id = 0, .name = std.fs.path.basename(path), .kind = .sqlite, .path = ":memory:" });
        session.openTable(table, .table, false);
        w.sessions.append(gpa, session) catch return session.destroy();
        w.show(w.sessions.items.len - 1);
    }

    /// What the command line asked for.
    pub fn runCommand(w: *Win, command: @import("cli.zig").Command) void {
        const cli = @import("cli.zig");
        const st = w.store();
        switch (command) {
            .none, .help, .version, .unknown => {},
            .connect => |name| {
                for (st.connections.items) |s| if (std.mem.eql(u8, s.name, name)) return w.connect(s);
                _ = w.toasts.add(.{ .title = "No saved connection has that name", .description = name, .kind = .@"error", .timeout = 8 });
            },
            .open => |path| switch (cli.fileKind(path)) {
                .data => w.openDataFile(path),
                .database, .duckdb => {
                    const kind: driver.Kind = if (cli.fileKind(path) == .duckdb) .duckdb else .sqlite;
                    for (st.connections.items) |s| if (s.kind == kind and std.mem.eql(u8, s.path, path)) return w.connect(s);
                    const id = st.put(.{ .id = 0, .name = std.fs.path.stem(path), .path = path, .kind = kind });
                    if (st.find(id)) |s| w.connect(s.*);
                },
                .other => _ = w.toasts.add(.{ .title = "This kind of file can't be opened", .description = path, .kind = .@"error", .timeout = 8 }),
            },
        }
    }

    fn importConnections(w: *Win) void {
        var arena: std.heap.ArenaAllocator = .init(w.shared.gpa);
        defer arena.deinit();
        const paths = (myzig.dialog.open(arena.allocator(), .{ .title = "Import Connections", .extensions = &.{"json"} }) catch null) orelse return;
        if (paths.len == 0) return;
        const bytes = std.Io.Dir.cwd().readFileAlloc(w.shared.io, paths[0], arena.allocator(), .limited(8 << 20)) catch return;
        // Another app's file?
        if (conn_import.isDbeaver(arena.allocator(), bytes)) {
            var skipped: usize = 0;
            const found = conn_import.parseDbeaver(arena.allocator(), bytes, &skipped) catch &.{};
            for (found) |s| _ = w.store().put(s);
            var note: [96]u8 = undefined;
            _ = w.toasts.add(.{ .title = std.fmt.bufPrint(&note, "Imported {d} from DBeaver; {d} of other engines left out. Passwords stay to be typed.", .{ found.len, skipped }) catch "Imported", .kind = .success, .timeout = 8 });
            return;
        }
        const n = w.store().importConnections(w.shared.gpa, bytes) catch {
            _ = w.toasts.add(.{ .title = "That file isn't a connections export", .kind = .@"error" });
            return;
        };
        var buf: [64]u8 = undefined;
        _ = w.toasts.add(.{ .title = std.fmt.bufPrint(&buf, "Imported {d} connection(s)", .{n}) catch "Imported", .kind = .success });
    }

    fn exportConnections(w: *Win) void {
        var arena: std.heap.ArenaAllocator = .init(w.shared.gpa);
        defer arena.deinit();
        const path = (myzig.dialog.save(arena.allocator(), .{ .title = "Export Connections", .name = "connections.json", .extensions = &.{"json"} }) catch null) orelse return;
        const json = w.store().exportConnections(arena.allocator()) catch return;
        std.Io.Dir.cwd().writeFile(w.shared.io, .{ .sub_path = path, .data = json }) catch return;
        _ = w.toasts.add(.{ .title = "Exported", .description = path, .kind = .success });
    }

    fn openSample(w: *Win) void {
        const gpa = w.shared.gpa;
        const dir = w.shared.data_dir orelse ".";
        const path = std.fs.path.join(gpa, &.{ dir, "sample.db" }) catch return;
        defer gpa.free(path);
        var msg: []const u8 = "";
        const conn = SqliteConn.open(gpa, path, false, &msg) catch {
            _ = w.toasts.add(.{ .title = "Couldn't create the sample", .description = msg, .kind = .@"error" });
            return;
        };
        sample.fill(gpa, conn) catch {
            _ = w.toasts.add(.{ .title = "Couldn't fill the sample", .description = conn.lastError(), .kind = .@"error" });
            conn.close();
            return;
        };
        conn.close();
        const st = w.store();
        for (st.connections.items) |s| if (s.kind == .sqlite and std.mem.eql(u8, s.path, path)) return w.connectOrShow(s);
        const id = st.put(.{ .id = 0, .name = "Sample Shop", .path = path, .tag = 3 });
        if (st.find(id)) |s| w.connect(s.*);
    }
};
