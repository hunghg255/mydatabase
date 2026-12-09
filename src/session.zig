//! An open connection's workspace: the tables in a sidebar, and tabs of
//! tables, queries and the history beside it.
const std = @import("std");
const myzig = @import("myzig");
const ui = myzig.ui;
const driver = @import("driver.zig");
const store_mod = @import("store.zig");
const Env = @import("env.zig").Env;
const TableTab = @import("table_tab.zig").TableTab;
const QueryTab = @import("query_tab.zig").QueryTab;
const History = @import("history_view.zig").History;
const Importer = @import("import_view.zig").Importer;
const StructEdit = @import("structure_edit.zig").Editor;
const ErView = @import("er_view.zig").ErView;
const AiPane = @import("ai_view.zig").Pane;
const KeyTab = @import("key_tab.zig").KeyTab;
const Dashboard = @import("dashboard_view.zig").Dashboard;
const DictExporter = @import("data_dictionary_view.zig").Exporter;
const SearchView = @import("db_search_view.zig").SearchView;
const tabs_mod = @import("session_tabs.zig");
const object_sql = @import("object_sql.zig");
const JoinBuilder = @import("join_builder.zig").Builder;
const Transfer = @import("transfer.zig").Dialog;
const TestRows = @import("test_rows.zig").Dialog;
const backup = @import("backup.zig");
const keymap = @import("keymap.zig");

pub const Tab = union(enum) {
    table: *TableTab,
    query: *QueryTab,
    history,
    er,
    key: *KeyTab,
    dashboard,
    search,
};

pub const Session = struct {
    env: Env,
    saved: store_mod.Saved,
    /// The saved connection's strings, and the schema's.
    strings: std.heap.ArenaAllocator,
    schema: std.heap.ArenaAllocator,
    tables: []driver.TableInfo = &.{},
    routines: []driver.Routine = &.{},
    /// Open Quickly (`quick_open.zig`).
    quick: ui.CommandState = .{},
    schemas: driver.Conn.Schemas = .{},
    schema_choice: usize = 0,
    schema_box: ui.SelectState = .{},
    routines_open: bool = true,
    routine_menu: ui.Menu = .{},
    schema_error: []const u8 = "",
    tabs: std.ArrayList(Tab) = .empty,
    active: usize = 0,
    table_search: ui.TextBuffer = .{},
    sidebar_width: f32 = 250,
    table_menu: ui.Menu = .{},
    tab_menu: ui.Menu = .{},
    tools_menu: ui.Menu = .{},
    /// Tabs closed, to open again.
    closed: std.ArrayList(tabs_mod.Closed) = .empty,
    /// The tabs looked at, for Back and Forward.
    nav: std.ArrayList(usize) = .empty,
    nav_at: usize = 0,
    drop_alert: ui.OverlayState = .{},
    drop_name: std.ArrayList(u8) = .empty,
    history: History = .{},
    dashboard: Dashboard,
    dictionary: DictExporter,
    search: SearchView,
    join: JoinBuilder,
    transfer: Transfer,
    test_rows: TestRows = .{},
    backups: backup.Dialog,
    /// The other connections of the window, and a query tab to send to one.
    peers: []const []const u8 = &.{},
    moved_to: ?usize = null,
    moved_tab: usize = 0,
    importer: Importer,
    creator: StructEdit = .{},
    er: ErView,
    ai: AiPane,
    /// The view asked to go back to the connections.
    disconnect: bool = false,
    /// The view asked for the preferences.
    want_prefs: bool = false,
    /// The SSH tunnel the connection goes through, stopped with the session.
    tunnel: ?@import("ssh_tunnel.zig").Tunnel = null,
    queries_made: usize = 0,

    pub const Host = struct {
        gpa: std.mem.Allocator,
        io: std.Io,
        store: *store_mod.Store,
        toasts: *ui.Toasts,
        window: ?*myzig.Window,
        background: bool,
        notifier: ?Env.Notifier = null,
    };

    pub fn create(host: Host, conn: driver.Conn, saved: store_mod.Saved) *Session {
        const gpa = host.gpa;
        const s = gpa.create(Session) catch @panic("OOM");
        s.* = .{
            .env = .{ .gpa = gpa, .io = host.io, .conn = conn, .store = host.store, .toasts = host.toasts, .name = "", .window = host.window, .background = host.background, .notifier = host.notifier },
            .saved = saved,
            .strings = .init(gpa),
            .schema = .init(gpa),
            .importer = .init(gpa),
            .er = .init(gpa),
            .dashboard = .init(gpa),
            .dictionary = .init(gpa),
            .search = .init(gpa),
            .join = .init(gpa),
            .transfer = .init(gpa),
            .backups = .init(gpa),
            .ai = .init(gpa),
        };
        const a = s.strings.allocator();
        s.saved.name = a.dupe(u8, saved.name) catch @panic("OOM");
        s.saved.path = a.dupe(u8, saved.path) catch @panic("OOM");
        s.saved.host = a.dupe(u8, saved.host) catch @panic("OOM");
        s.saved.user = a.dupe(u8, saved.user) catch @panic("OOM");
        s.saved.database = a.dupe(u8, saved.database) catch @panic("OOM");
        s.env.name = s.saved.name;
        s.env.saved = s.saved;
        s.env.opener = .{ .ctx = s, .open = openFromTab };
        s.env.assistant = .{ .ctx = s, .ask = askFromTab };
        s.reloadSchema();
        return s;
    }

    pub fn destroy(s: *Session) void {
        const gpa = s.env.gpa;
        for (s.tabs.items) |t| destroyTab(t);
        s.tabs.deinit(gpa);
        tabs_mod.deinit(s);
        s.nav.deinit(gpa);
        s.drop_name.deinit(gpa);
        s.history.deinit(gpa);
        s.importer.deinit();
        s.creator.deinit(gpa);
        s.er.deinit();
        s.dashboard.deinit();
        s.dictionary.deinit();
        s.search.deinit();
        s.join.deinit();
        s.transfer.deinit();
        s.test_rows.deinit(gpa);
        s.backups.deinit();
        s.ai.deinit();
        s.env.deinit();
        s.env.conn.close();
        if (s.tunnel) |*t| t.stop(s.env.io);
        s.schema.deinit();
        s.strings.deinit();
        gpa.destroy(s);
    }

    fn destroyTab(t: Tab) void {
        switch (t) {
            .table => |tt| tt.destroy(),
            .query => |q| q.destroy(),
            .key => |k| k.destroy(),
            .history, .er, .dashboard, .search => {},
        }
    }

    /// What is open, for the next launch (strings in `a`).
    pub fn snapshot(s: *Session, a: std.mem.Allocator) store_mod.LastSession {
        const tabs = a.alloc(store_mod.OpenTab, s.tabs.items.len) catch return .{};
        for (s.tabs.items, tabs) |t, *o| o.* = switch (t) {
            .table => |tt| .{ .kind = .table, .text = tt.name, .pinned = tt.pinned },
            .query => |q| .{ .kind = .query, .text = q.code.area.text(a), .pinned = q.pinned },
            .history => .{ .kind = .history },
            .er => .{ .kind = .er },
            .dashboard => .{ .kind = .dashboard },
            .search => .{ .kind = .search },
            .key => |k| .{ .kind = .table, .text = k.name },
        };
        return .{ .connection = s.saved.id, .tabs = tabs, .active = s.active };
    }

    /// Opens the tabs of a snapshot again.
    pub fn restore(s: *Session, last: store_mod.LastSession) void {
        for (last.tabs) |t| switch (t.kind) {
            .table => {
                for (s.tables) |info| if (std.mem.eql(u8, info.name, t.text)) {
                    s.openTable(info.name, info.kind, false);
                    if (s.tabs.items[s.active] == .table) s.tabs.items[s.active].table.pinned = t.pinned;
                };
            },
            .query => {
                s.newQuery(t.text);
                s.tabs.items[s.tabs.items.len - 1].query.want_focus = false;
                s.tabs.items[s.tabs.items.len - 1].query.pinned = t.pinned;
            },
            .history => s.tabs.append(s.env.gpa, .history) catch return,
            .er => s.tabs.append(s.env.gpa, .er) catch return,
            // They log in again to read: only when asked for.
            .dashboard, .search => {},
        };
        s.active = @min(last.active, s.tabs.items.len -| 1);
    }

    pub fn reloadSchema(s: *Session) void {
        _ = s.schema.reset(.retain_capacity);
        s.schema_error = "";
        s.tables = s.env.conn.tables(s.schema.allocator()) catch blk: {
            s.schema_error = s.schema.allocator().dupe(u8, s.env.conn.lastError()) catch "";
            break :blk &.{};
        };
        s.routines = s.env.conn.routines(s.schema.allocator()) catch &.{};
        s.schemas = s.env.conn.schemas(s.schema.allocator()) catch .{};
        for (s.schemas.names, 0..) |n, i| if (std.mem.eql(u8, n, s.schemas.current)) {
            s.schema_choice = i;
        };
        s.env.tables = s.tables;
        s.env.dropColumns();
        s.env.schema_dirty = false;
    }

    pub fn openTable(s: *Session, name: []const u8, kind: driver.ObjectKind, structure: bool) void {
        if (s.saved.kind == .mongodb) {
            // A collection: its documents in a query tab, run at once.
            var buf: [512]u8 = undefined;
            s.newQuery(std.fmt.bufPrint(&buf, "db.getCollection(\"{s}\").find({{}})", .{name}) catch "db.find({})");
            const q = s.tabs.items[s.tabs.items.len - 1].query;
            q.want_focus = false;
            q.run(.all);
            return;
        }
        if (s.saved.kind == .seaweedfs) {
            // A folder is listed and a file shown, in a query tab, run at once.
            var arena: std.heap.ArenaAllocator = .init(s.env.gpa);
            defer arena.deinit();
            const a = arena.allocator();
            const line = @import("seaweed_command.zig").opening(a, s.schemas.current, name) catch return;
            // Opened before: its tab, read again.
            for (s.tabs.items, 0..) |t, i| if (t == .query and std.mem.eql(u8, t.query.code.area.text(a), line)) {
                s.active = i;
                return t.query.run(.all);
            };
            s.newQuery(line);
            const q = s.tabs.items[s.tabs.items.len - 1].query;
            q.want_focus = false;
            q.run(.all);
            return;
        }
        if (s.saved.kind == .cassandra) {
            // A table: its rows in a query tab, run at once.
            const q_name = s.env.conn.quoteIdent(s.env.gpa, name) catch return;
            defer s.env.gpa.free(q_name);
            var buf: [512]u8 = undefined;
            s.newQuery(std.fmt.bufPrint(&buf, "SELECT * FROM {s} LIMIT {d};", .{ q_name, s.env.store.prefs.rows_per_page }) catch "SELECT 1;");
            const q = s.tabs.items[s.tabs.items.len - 1].query;
            q.want_focus = false;
            if (!structure) q.run(.all);
            return;
        }
        if (!s.saved.kind.sql()) {
            for (s.tabs.items, 0..) |t, i| if (t == .key and std.mem.eql(u8, t.key.name, name)) {
                s.active = i;
                return;
            };
            s.tabs.append(s.env.gpa, .{ .key = KeyTab.create(&s.env, name) }) catch return;
            s.active = s.tabs.items.len - 1;
            return;
        }
        for (s.tabs.items, 0..) |t, i| if (t == .table and std.mem.eql(u8, t.table.name, name)) {
            s.active = i;
            if (structure) t.table.mode = .structure;
            return;
        };
        const tt = TableTab.create(&s.env, name, kind);
        if (structure) tt.mode = .structure;
        s.tabs.append(s.env.gpa, .{ .table = tt }) catch return;
        s.active = s.tabs.items.len - 1;
        // A data file has no saved connection to remember it under.
        if (s.saved.id != 0) s.env.store.touchRecent(s.saved.id, name);
    }

    /// A read from the Tools menu, in a query tab, run at once.
    fn runTool(s: *Session, sql: []const u8) void {
        s.newQuery(sql);
        const q = s.tabs.items[s.tabs.items.len - 1].query;
        q.want_focus = false;
        q.run(.all);
    }

    fn askFromTab(ctx: *anyopaque, prompt: []const u8) void {
        const s: *Session = @ptrCast(@alignCast(ctx));
        s.ai.ask(&s.env, prompt);
    }

    fn openFromTab(ctx: *anyopaque, name: []const u8, filter: []const u8) void {
        const s: *Session = @ptrCast(@alignCast(ctx));
        var kind: driver.ObjectKind = .table;
        for (s.tables) |t| if (std.mem.eql(u8, t.name, name)) {
            kind = t.kind;
        };
        // A tab of its own for the referenced rows.
        const tt = TableTab.create(&s.env, name, kind);
        tt.setFilter(filter);
        s.tabs.append(s.env.gpa, .{ .table = tt }) catch return;
        s.active = s.tabs.items.len - 1;
        s.env.redraw();
    }

    /// Opens a .sql file in a new query tab.
    pub fn openSqlFile(s: *Session) void {
        var arena: std.heap.ArenaAllocator = .init(s.env.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const paths = (myzig.dialog.open(a, .{ .title = "Open SQL File", .extensions = &.{ "sql", "txt" } }) catch null) orelse return;
        if (paths.len == 0) return;
        const text = std.Io.Dir.cwd().readFileAlloc(s.env.io, paths[0], a, .limited(32 << 20)) catch |e| {
            _ = s.env.toasts.add(.{ .title = "Couldn't read the file", .description = @errorName(e), .kind = .@"error" });
            return;
        };
        s.newQuery(text);
        const q = s.tabs.items[s.tabs.items.len - 1].query;
        q.tools.path.appendSlice(s.env.gpa, paths[0]) catch {};
    }

    pub fn newQuery(s: *Session, sql: []const u8) void {
        s.queries_made += 1;
        s.tabs.append(s.env.gpa, .{ .query = QueryTab.create(&s.env, sql) }) catch return;
        s.active = s.tabs.items.len - 1;
    }

    pub fn showDashboard(s: *Session) void {
        for (s.tabs.items, 0..) |t, i| if (t == .dashboard) {
            s.active = i;
            return;
        };
        s.tabs.append(s.env.gpa, .dashboard) catch return;
        s.active = s.tabs.items.len - 1;
    }

    pub fn showSearch(s: *Session) void {
        for (s.tabs.items, 0..) |t, i| if (t == .search) {
            s.active = i;
            return;
        };
        s.tabs.append(s.env.gpa, .search) catch return;
        s.active = s.tabs.items.len - 1;
    }

    pub fn showEr(s: *Session) void {
        for (s.tabs.items, 0..) |t, i| if (t == .er) {
            s.active = i;
            return;
        };
        s.er.loaded = false;
        s.tabs.append(s.env.gpa, .er) catch return;
        s.active = s.tabs.items.len - 1;
    }

    pub fn showHistory(s: *Session) void {
        for (s.tabs.items, 0..) |t, i| if (t == .history) {
            s.active = i;
            return;
        };
        s.tabs.append(s.env.gpa, .history) catch return;
        s.active = s.tabs.items.len - 1;
    }

    pub fn closeTab(s: *Session, i: usize) void {
        if (i >= s.tabs.items.len) return;
        if (s.tabs.items[i] == .dashboard) s.dashboard.close();
        destroyTab(s.tabs.orderedRemove(i));
        if (s.active >= s.tabs.items.len and s.active > 0) s.active = s.tabs.items.len - 1;
        if (i < s.active) s.active -= 1;
    }

    /// Uses another schema (database): the sidebar reads it, open table
    /// tabs close (their tables are another schema's), query tabs reopen
    /// their connections in it.
    pub fn useSchema(s: *Session, name: []const u8) void {
        const copy = s.env.gpa.dupe(u8, name) catch return;
        defer s.env.gpa.free(copy);
        s.env.conn.useSchema(copy) catch {
            s.env.fail("Couldn't switch the schema");
            return;
        };
        s.env.schema_len = @min(copy.len, s.env.schema_buf.len);
        @memcpy(s.env.schema_buf[0..s.env.schema_len], copy[0..s.env.schema_len]);
        var i = s.tabs.items.len;
        while (i > 0) {
            i -= 1;
            switch (s.tabs.items[i]) {
                .table => s.closeTab(i),
                .query => |q| q.dropConnection(),
                else => {},
            }
        }
        s.er.loaded = false;
        s.reloadSchema();
    }

    /// Opens the connection again after it was lost: tabs keep their
    /// state and read through the new one.
    pub fn reconnect(s: *Session) void {
        var why: @import("connect.zig").Failure = .{};
        const conn = @import("connect.zig").open(s.env.gpa, s.env.io, s.env.saved, null, &why) orelse {
            _ = s.env.toasts.add(.{ .title = "Couldn't reconnect", .description = why.text(), .kind = .@"error", .timeout = 8 });
            return;
        };
        s.env.conn.close();
        s.env.conn = conn;
        if (s.env.schema().len > 0) conn.useSchema(s.env.schema()) catch {};
        for (s.tabs.items) |t| switch (t) {
            .table => |tt| {
                tt.loaded = false;
                tt.dropConnection();
            },
            .key => |k| k.loaded = false,
            .query => |q| q.dropConnection(),
            else => {},
        };
        s.reloadSchema();
        s.env.info("Reconnected");
    }

    fn lostBanner(s: *Session, c: *ui.Context) void {
        if (s.env.conn.alive()) return;
        const th = c.theme;
        ui.row(c, .{ .width = .fill, .padding = .xy(12, 6), .gap = 8, .align_items = .center, .background = th.danger.alpha(0.16) });
        defer ui.end(c);
        ui.icon(c, "exclamationmark.triangle", .{ .size = 14, .color = th.danger });
        ui.text(c, c.print("The connection to “{s}” was lost.", .{s.saved.name}), .{ .size = 13, .weight = .medium });
        ui.spacer(c);
        if (ui.button(c, "Reconnect", .{ .size = 12, .variant = .primary }).clicked) s.reconnect();
    }

    pub fn view(s: *Session, c: *ui.Context) void {
        if (s.env.schema_dirty) s.reloadSchema();
        s.shortcuts(c);
        tabs_mod.track(s);
        ui.column(c, .{ .width = .fill, .height = .fill });
        defer ui.end(c);
        s.topBar(c);
        s.lostBanner(c);
        var sp = ui.split(c, &s.sidebar_width, .{ .min = 160 });
        @import("session_sidebar.zig").sidebar(s, c);
        sp.second();
        ui.row(c, .{ .width = .fill, .height = .fill, .align_items = .stretch });
        ui.column(c, .{ .width = .fill, .height = .fill, .clip = true });
        s.main(c);
        ui.end(c);
        if (s.ai.open) {
            _ = c.leaf(.{ .width = .{ .px = 1 }, .height = .fill, .background = c.theme.border }, .none, null);
            if (s.ai.view(c, &s.env)) |sql| s.newQuery(c.alloc().dupe(u8, sql) catch sql);
        }
        ui.end(c);
        _ = sp.end();
        @import("quick_open.zig").view(s, c);
        s.dictionary.view(c, &s.env, s.tables);
        if (s.join.view(c, &s.env)) |sql| s.newQuery(sql);
        s.transfer.view(c, &s.env);
        s.backups.view(c, &s.env);
        if (s.test_rows.view(c, &s.env)) |sql| s.newQuery(sql);
    }

    fn shortcuts(s: *Session, c: *ui.Context) void {
        const kept = s.env.store.keys.items;
        if (c.shortcut(keymap.of(kept, .quick_open))) s.quick.toggle();
        if (c.shortcut(keymap.of(kept, .back))) tabs_mod.go(s, -1);
        if (c.shortcut(keymap.of(kept, .forward))) tabs_mod.go(s, 1);
        if (c.shortcut(keymap.of(kept, .new_query))) s.newQuery("");
        if (c.shortcut(keymap.of(kept, .reopen_tab))) tabs_mod.reopen(s);
        if (c.shortcut(keymap.of(kept, .close_tab))) tabs_mod.closeByUser(s, s.active);
        if (c.shortcut(keymap.of(kept, .reload_schema))) s.reloadSchema();
        if (c.shortcut(keymap.of(kept, .history))) s.showHistory();
        if (c.shortcut(keymap.of(kept, .open_file))) s.openSqlFile();
        if (c.shortcut(keymap.of(kept, .assistant))) s.ai.open = !s.ai.open;
        var n: u8 = 1;
        while (n <= 9) : (n += 1) if (c.shortcut(.{ .key = '0' + @as(u21, n), .cmd = true })) {
            if (n - 1 < s.tabs.items.len) s.active = n - 1;
        };
    }

    fn topBar(s: *Session, c: *ui.Context) void {
        const th = c.theme;
        var tb = ui.toolbar(c, .{ .height = 44 });
        ui.row(c, .{ .gap = 8, .align_items = .center, .padding = .{ .left = 6, .right = 10 } });
        ui.icon(c, "internaldrive", .{ .size = 16, .color = tagColor(th, s.saved.tag) });
        ui.text(c, s.saved.name, .{ .size = 14, .weight = .semibold });
        ui.badge(c, s.saved.kind.label(), th.accent);
        if (s.saved.read_only) ui.badge(c, "read-only", th.warning);
        ui.end(c);
        tb.separator();
        if (tb.button("New Query", .{ .icon = "square.and.pencil" })) s.newQuery("");
        if (tb.button("", .{ .icon = "magnifyingglass" })) s.quick.show();
        if (tb.button("Open…", .{ .icon = "folder" })) s.openSqlFile();
        if (tb.button("History", .{ .icon = "list.bullet" })) s.showHistory();
        if (s.saved.kind.sql() and tb.button("ER Diagram", .{ .icon = "rectangle.split.2x1" })) s.showEr();
        if (s.saved.kind.tableTabs() and tb.button("Search Data", .{ .icon = "magnifyingglass" })) s.showSearch();
        if (s.saved.kind.sql()) if (ui.menuButton(c, "Tools", &s.tools_menu, .{})) |m| {
            defer m.end();
            if (@import("dashboard_sql.zig").spec(s.saved.kind) != null and m.item("Server Dashboard", .{ .icon = "gauge.with.dots.needle.33percent" })) s.showDashboard();
            if (m.item("Data Dictionary…", .{ .icon = "doc.text" })) s.dictionary.show();
            const tools = object_sql.health(s.saved.kind);
            if (tools.len > 0) m.separator();
            for (tools) |tool| if (m.item(tool.label, .{})) s.runTool(tool.sql);
            const more = object_sql.browse(s.saved.kind);
            if (more.len > 0) if (m.submenu("Objects and Activity")) |sub| {
                defer sub.end();
                for (more) |tool| if (sub.item(tool.label, .{})) s.runTool(tool.sql);
            };
            const written = object_sql.templates(s.saved.kind);
            if (written.len > 0 and !s.saved.read_only) if (m.submenu("Write SQL For")) |sub| {
                defer sub.end();
                for (written) |tool| if (sub.item(tool.label, .{})) s.newQuery(tool.sql);
            };
            if (backup.supported(s.saved.kind, .backup) or backup.supported(s.saved.kind, .restore)) m.separator();
            if (backup.supported(s.saved.kind, .backup) and m.item("Back Up…", .{})) s.backups.open(.backup);
            if (backup.supported(s.saved.kind, .restore) and !s.saved.read_only and m.item("Restore…", .{})) s.backups.open(.restore);
        };
        if (tb.toggleIcon("Assistant", "sparkles", &s.ai.open)) {}
        if (tb.button("Refresh", .{ .icon = "arrow.clockwise" })) s.reloadSchema();
        if (tb.button("", .{ .icon = "slider.horizontal.3" })) s.want_prefs = true;
        tb.spacer();
        if (tb.button("Disconnect", .{ .icon = "xmark.square" })) s.disconnect = true;
        tb.end();
    }

    fn main(s: *Session, c: *ui.Context) void {
        const th = c.theme;
        ui.column(c, .{ .width = .fill, .height = .fill });
        defer ui.end(c);
        tabs_mod.bar(s, c);
        ui.divider(c);
        if (s.tabs.items.len == 0) {
            ui.column(c, .{ .width = .fill, .grow = 1, .align_items = .center, .justify = .center, .gap = 10 });
            ui.icon(c, "square.grid.3x3", .{ .size = 34, .color = th.muted });
            ui.text(c, "Choose a table, or start a query", .{ .size = 15, .color = th.muted });
            if (ui.button(c, "New Query", .{ .variant = .primary, .icon = "square.and.pencil" }).clicked) s.newQuery("");
            ui.text(c, c.print("{s}T new query · {s}W close tab · {s}Y history · {s}P open quickly", .{ cmd(), cmd(), cmd(), cmd() }), .{ .size = 12, .color = th.muted });
            ui.end(c);
            return;
        }
        s.active = @min(s.active, s.tabs.items.len - 1);
        switch (s.tabs.items[s.active]) {
            .table => |t| {
                ui.keyed(c, @intFromPtr(t));
                t.view(c);
            },
            .query => |q| {
                ui.keyed(c, @intFromPtr(q));
                q.view(c);
                if (q.want_close) s.closeTab(s.active);
            },
            .key => |k| {
                ui.keyed(c, @intFromPtr(k));
                k.view(c);
            },
            .dashboard => s.dashboard.view(c, &s.env),
            .search => s.search.view(c, &s.env, s.tables),
            .er => if (s.er.view(c, &s.env)) |name| {
                for (s.tables) |t| if (std.mem.eql(u8, t.name, name)) s.openTable(t.name, t.kind, false);
            },
            .history => if (s.history.view(c, s.env.gpa, s.env.store, s.saved.name, s.env.io)) |sql| {
                const copy = c.alloc().dupe(u8, sql) catch return;
                s.newQuery(copy);
            },
        }
    }
};

fn cmd() []const u8 {
    return if (@import("builtin").os.tag == .macos) "⌘" else "Ctrl+";
}

pub const tag_names = [_][]const u8{ "None", "Red", "Orange", "Green", "Blue", "Purple" };

pub fn tagColor(th: ui.Theme, tag: u8) ui.Color {
    return switch (tag) {
        1 => .hex(0xef4444),
        2 => .hex(0xf59e0b),
        3 => .hex(0x22c55e),
        4 => .hex(0x3b82f6),
        5 => .hex(0xa855f7),
        else => th.muted,
    };
}
