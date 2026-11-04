//! What the app keeps between launches: the saved connections and the
//! query history, as one JSON file in the app's data directory.
const std = @import("std");
const driver = @import("driver.zig");
const safety = @import("safety.zig");

pub const Saved = struct {
    id: u64,
    name: []const u8,
    kind: driver.Kind = .sqlite,
    /// SQLite: the database file.
    path: []const u8 = "",
    host: []const u8 = "",
    port: u16 = 0,
    user: []const u8 = "",
    database: []const u8 = "",
    read_only: bool = false,
    /// A color tag, as an index into `tag_colors` (0: none).
    tag: u8 = 0,
    safe_mode: safety.Level = .off,
    /// An SSH tunnel to the database's host (through the system's ssh).
    ssh: bool = false,
    ssh_host: []const u8 = "",
    ssh_port: u16 = 22,
    ssh_user: []const u8 = "",
    ssh_key: []const u8 = "",
    /// TLS for network engines.
    tls: @import("transport.zig").Mode = .prefer,
    /// A SOCKS5 proxy on the way to the database.
    proxy: bool = false,
    proxy_host: []const u8 = "",
    proxy_port: u16 = 1080,
    proxy_user: []const u8 = "",
    /// A program that listens on {port} and reaches the database. It is never
    /// taken from an imported file.
    tunnel_command: []const u8 = "",
    /// A group of connections in the list ("" for none).
    group: []const u8 = "",
    /// What hides values on this connection (`masking.zig`).
    masks: []const @import("masking.zig").Rule = &.{},

    /// The Safe Mode level, Read-Only when the connection opens read-only.
    pub fn level(s: Saved) safety.Level {
        return if (s.read_only) .read_only else s.safe_mode;
    }
};

pub const HistoryEntry = struct {
    sql: []const u8,
    connection: []const u8,
    at_ms: i64,
    ok: bool,
    elapsed_ms: i64 = 0,
};

pub const max_history = 1000;

/// Who answers the AI assistant.
pub const AiProvider = enum { anthropic, openai, ollama, custom };

/// The app's preferences.
pub const Prefs = struct {
    ai_provider: AiProvider = .anthropic,
    /// The model chosen for each provider, "" for its default.
    ai_model_anthropic: []const u8 = "",
    ai_model_openai: []const u8 = "",
    ai_model_ollama: []const u8 = "",
    ai_model_custom: []const u8 = "",
    /// Where a provider on the user's own terms answers, "" for its default.
    ai_url_ollama: []const u8 = "",
    ai_url_custom: []const u8 = "",
    /// Rows a table tab reads at a time. (A new name: files that held the
    /// old one's 200 start at the new default.)
    rows_per_page: usize = 50,
    /// Deleting 10 rows or more asks first.
    confirm_bulk_delete: bool = true,
    /// Statements run are kept in the history.
    history: bool = true,
    /// Vim keys in the SQL editor.
    vim: bool = false,
    /// Emacs keys in the SQL editor.
    emacs: bool = false,
    /// The SQL editor's colors.
    syntax_theme: @import("editor_keys.zig").Theme = .standard,
    /// The SQL editor's font size.
    editor_size: f32 = 13,
    /// The connections and tabs open at quit open at launch.
    restore_session: bool = true,
    /// A system notification when a query of 5 seconds or more finishes
    /// while the window is in the background.
    notify: bool = true,
    /// The MCP server for Claude Desktop, Cursor and the like (127.0.0.1).
    mcp: bool = false,
    mcp_port: u16 = 23711,
    /// One click in the sidebar shows a table in a tab the next click reuses.
    preview_tabs: bool = false,
    /// light, dark or system.
    theme: enum { system, light, dark } = .system,
};

/// A query kept by name, for a connection (or all: "").
pub const SavedQuery = struct {
    name: []const u8,
    sql: []const u8,
    connection: []const u8 = "",
};

/// A table's column layout in its tab: widths and hidden columns.
pub const Layout = struct {
    connection: u64,
    table: []const u8,
    columns: []const @import("grid.zig").ColumnLayout = &.{},
};

/// A table of a connection: a favorite, or one opened lately.
pub const TableRef = struct {
    connection: u64,
    table: []const u8,
};

/// A filter kept by name, for a table.
pub const FilterPreset = struct {
    connection: u64,
    table: []const u8,
    name: []const u8,
    where: []const u8,
};

/// Tables kept per connection in `recents`.
pub const max_recents = 8;

/// What was open at quit, to open again.
pub const OpenTab = struct {
    kind: enum { table, query, history, er, dashboard, search } = .query,
    /// The table's name, or the query's text.
    text: []const u8 = "",
    pinned: bool = false,
};

pub const LastSession = struct {
    connection: u64 = 0,
    tabs: []const OpenTab = &.{},
    active: usize = 0,
};

pub const Highlight = @import("grid_marks.zig").Rule;

/// SSH settings kept by name, for the connection form. No secret goes here.
pub const SshProfile = struct {
    name: []const u8,
    host: []const u8 = "",
    port: u16 = 22,
    user: []const u8 = "",
    key: []const u8 = "",
};

const File = struct {
    connections: []const Saved = &.{},
    history: []const HistoryEntry = &.{},
    prefs: Prefs = .{},
    queries: []const SavedQuery = &.{},
    last: LastSession = .{},
    layouts: []const Layout = &.{},
    favorites: []const TableRef = &.{},
    recents: []const TableRef = &.{},
    presets: []const FilterPreset = &.{},
    highlights: []const Highlight = &.{},
    ssh_profiles: []const SshProfile = &.{},
    keys: []const @import("keymap.zig").Binding = &.{},
};

pub const Store = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    /// Where the file lives; null keeps everything in memory (tests).
    path: ?[]const u8,
    /// Every string of the connections and history; it only grows while
    /// the app runs, which a list of connections and queries affords.
    strings: std.heap.ArenaAllocator,
    connections: std.ArrayList(Saved) = .empty,
    history: std.ArrayList(HistoryEntry) = .empty,
    queries: std.ArrayList(SavedQuery) = .empty,
    layouts: std.ArrayList(Layout) = .empty,
    favorites: std.ArrayList(TableRef) = .empty,
    recents: std.ArrayList(TableRef) = .empty,
    presets: std.ArrayList(FilterPreset) = .empty,
    highlights: std.ArrayList(Highlight) = .empty,
    ssh_profiles: std.ArrayList(SshProfile) = .empty,
    keys: std.ArrayList(@import("keymap.zig").Binding) = .empty,
    prefs: Prefs = .{},
    last: LastSession = .{},
    /// `last`'s strings: it is written often, and only the latest is kept.
    last_arena: ?std.heap.ArenaAllocator = null,
    next_id: u64 = 1,

    pub fn init(gpa: std.mem.Allocator, io: std.Io, path: ?[]const u8) Store {
        return .{ .gpa = gpa, .io = io, .path = path, .strings = .init(gpa) };
    }

    pub fn deinit(s: *Store) void {
        s.connections.deinit(s.gpa);
        s.history.deinit(s.gpa);
        s.queries.deinit(s.gpa);
        s.layouts.deinit(s.gpa);
        s.favorites.deinit(s.gpa);
        s.recents.deinit(s.gpa);
        s.presets.deinit(s.gpa);
        s.highlights.deinit(s.gpa);
        s.ssh_profiles.deinit(s.gpa);
        s.keys.deinit(s.gpa);
        if (s.last_arena) |*ar| ar.deinit();
        s.strings.deinit();
    }

    /// Reads the file, if there is one; a broken file is left alone and
    /// the app starts empty.
    pub fn load(s: *Store) void {
        const path = s.path orelse return;
        const bytes = std.Io.Dir.cwd().readFileAlloc(s.io, path, s.gpa, .limited(16 << 20)) catch return;
        defer s.gpa.free(bytes);
        const a = s.strings.allocator();
        const file = std.json.parseFromSliceLeaky(File, a, bytes, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch return;
        for (file.connections) |c| {
            s.connections.append(s.gpa, c) catch return;
            s.next_id = @max(s.next_id, c.id + 1);
        }
        s.history.appendSlice(s.gpa, file.history) catch return;
        s.queries.appendSlice(s.gpa, file.queries) catch return;
        s.layouts.appendSlice(s.gpa, file.layouts) catch return;
        s.favorites.appendSlice(s.gpa, file.favorites) catch return;
        s.recents.appendSlice(s.gpa, file.recents) catch return;
        s.presets.appendSlice(s.gpa, file.presets) catch return;
        s.highlights.appendSlice(s.gpa, file.highlights) catch return;
        s.ssh_profiles.appendSlice(s.gpa, file.ssh_profiles) catch return;
        s.keys.appendSlice(s.gpa, file.keys) catch return;
        s.prefs = file.prefs;
        s.last = file.last;
    }

    pub fn save(s: *Store) void {
        const path = s.path orelse return;
        const json = std.json.Stringify.valueAlloc(s.gpa, File{
            .connections = s.connections.items,
            .history = s.history.items,
            .prefs = s.prefs,
            .queries = s.queries.items,
            .last = s.last,
            .layouts = s.layouts.items,
            .favorites = s.favorites.items,
            .recents = s.recents.items,
            .presets = s.presets.items,
            .highlights = s.highlights.items,
            .ssh_profiles = s.ssh_profiles.items,
            .keys = s.keys.items,
        }, .{ .whitespace = .indent_2 }) catch return;
        defer s.gpa.free(json);
        std.Io.Dir.cwd().writeFile(s.io, .{ .sub_path = path, .data = json }) catch |e| {
            std.log.warn("could not save {s}: {s}", .{ path, @errorName(e) });
        };
    }

    /// Keeps who answers the assistant, with which model, and where.
    pub fn keepAi(s: *Store, provider: AiProvider, model: []const u8, url: []const u8) void {
        s.prefs.ai_provider = provider;
        const copy = s.dupe(model);
        switch (provider) {
            .anthropic => s.prefs.ai_model_anthropic = copy,
            .openai => s.prefs.ai_model_openai = copy,
            .ollama => {
                s.prefs.ai_model_ollama = copy;
                s.prefs.ai_url_ollama = s.dupe(url);
            },
            .custom => {
                s.prefs.ai_model_custom = copy;
                s.prefs.ai_url_custom = s.dupe(url);
            },
        }
        s.save();
    }

    pub fn isFavorite(s: *const Store, connection: u64, table: []const u8) bool {
        for (s.favorites.items) |f| if (f.connection == connection and std.mem.eql(u8, f.table, table)) return true;
        return false;
    }

    pub fn toggleFavorite(s: *Store, connection: u64, table: []const u8) void {
        for (s.favorites.items, 0..) |f, i| if (f.connection == connection and std.mem.eql(u8, f.table, table)) {
            _ = s.favorites.orderedRemove(i);
            s.save();
            return;
        };
        s.favorites.append(s.gpa, .{ .connection = connection, .table = s.dupe(table) }) catch return;
        s.save();
    }

    /// Notes that a table was opened: newest last, a few per connection.
    pub fn touchRecent(s: *Store, connection: u64, table: []const u8) void {
        var kept: usize = 0;
        var copy: ?[]const u8 = null;
        for (s.recents.items, 0..) |r, i| if (r.connection == connection and std.mem.eql(u8, r.table, table)) {
            if (i == s.recents.items.len - 1) return;
            copy = r.table;
            _ = s.recents.orderedRemove(i);
            break;
        };
        for (s.recents.items) |r| kept += @intFromBool(r.connection == connection);
        if (kept >= max_recents) for (s.recents.items, 0..) |r, i| if (r.connection == connection) {
            _ = s.recents.orderedRemove(i);
            break;
        };
        s.recents.append(s.gpa, .{ .connection = connection, .table = copy orelse s.dupe(table) }) catch return;
        s.save();
    }

    /// Keeps a filter by name, replacing one of the same name.
    pub fn savePreset(s: *Store, p: FilterPreset) void {
        const copy: FilterPreset = .{ .connection = p.connection, .table = s.dupe(p.table), .name = s.dupe(p.name), .where = s.dupe(p.where) };
        for (s.presets.items) |*e| if (e.connection == p.connection and std.mem.eql(u8, e.table, p.table) and std.mem.eql(u8, e.name, p.name)) {
            e.* = copy;
            s.save();
            return;
        };
        s.presets.append(s.gpa, copy) catch return;
        s.save();
    }

    pub fn removePreset(s: *Store, i: usize) void {
        if (i >= s.presets.items.len) return;
        _ = s.presets.orderedRemove(i);
        s.save();
    }

    pub fn keepSshProfile(s: *Store, p: SshProfile) void {
        const copy: SshProfile = .{ .name = s.dupe(p.name), .host = s.dupe(p.host), .port = p.port, .user = s.dupe(p.user), .key = s.dupe(p.key) };
        for (s.ssh_profiles.items) |*e| if (std.mem.eql(u8, e.name, p.name)) {
            e.* = copy;
            s.save();
            return;
        };
        s.ssh_profiles.append(s.gpa, copy) catch return;
        s.save();
    }

    /// Keeps the key of a command.
    pub fn keepKey(s: *Store, k: @import("keymap.zig").Command, sc: @import("myzig").ui.Shortcut) void {
        const b: @import("keymap.zig").Binding = .{ .command = k, .key = sc.key, .cmd = sc.cmd, .ctrl = sc.ctrl, .alt = sc.alt, .shift = sc.shift };
        for (s.keys.items) |*e| if (e.command == k) {
            e.* = b;
            s.save();
            return;
        };
        s.keys.append(s.gpa, b) catch return;
        s.save();
    }

    pub fn clearKeys(s: *Store) void {
        s.keys.clearRetainingCapacity();
        s.save();
    }

    pub fn addHighlight(s: *Store, r: Highlight) void {
        var copy = r;
        copy.table = s.dupe(r.table);
        copy.column = s.dupe(r.column);
        copy.value = s.dupe(r.value);
        s.highlights.append(s.gpa, copy) catch return;
        s.save();
    }

    pub fn removeHighlight(s: *Store, i: usize) void {
        if (i >= s.highlights.items.len) return;
        _ = s.highlights.orderedRemove(i);
        s.save();
    }

    /// A table's rules (in `a`'s memory).
    pub fn highlightsOf(s: *const Store, a: std.mem.Allocator, connection: u64, table: []const u8) []const Highlight {
        var out: std.ArrayList(Highlight) = .empty;
        for (s.highlights.items) |r| if (r.connection == connection and std.mem.eql(u8, r.table, table)) out.append(a, r) catch break;
        return out.items;
    }

    fn dupe(s: *Store, str: []const u8) []const u8 {
        return s.strings.allocator().dupe(u8, str) catch @panic("OOM");
    }

    /// Adds `c` (its strings copied) with a new id, or replaces the one
    /// with `c.id` when it is not 0; returns its id.
    pub fn put(s: *Store, c: Saved) u64 {
        var copy = c;
        copy.name = s.dupe(c.name);
        copy.path = s.dupe(c.path);
        copy.host = s.dupe(c.host);
        copy.user = s.dupe(c.user);
        copy.database = s.dupe(c.database);
        copy.group = s.dupe(c.group);
        copy.ssh_host = s.dupe(c.ssh_host);
        copy.ssh_user = s.dupe(c.ssh_user);
        copy.ssh_key = s.dupe(c.ssh_key);
        copy.proxy_host = s.dupe(c.proxy_host);
        copy.proxy_user = s.dupe(c.proxy_user);
        copy.tunnel_command = s.dupe(c.tunnel_command);
        const masks = s.strings.allocator().dupe(@import("masking.zig").Rule, c.masks) catch @panic("OOM");
        for (masks) |*m| m.pattern = s.dupe(m.pattern);
        copy.masks = masks;
        if (c.id != 0) if (s.find(c.id)) |existing| {
            existing.* = copy;
            s.save();
            return c.id;
        };
        copy.id = s.next_id;
        s.next_id += 1;
        s.connections.append(s.gpa, copy) catch @panic("OOM");
        s.save();
        return copy.id;
    }

    /// The connections as JSON, for another machine (no secrets: the
    /// store keeps none).
    pub fn exportConnections(s: *Store, gpa: std.mem.Allocator) ![]u8 {
        return std.json.Stringify.valueAlloc(gpa, .{ .connections = s.connections.items }, .{ .whitespace = .indent_2 });
    }

    /// Adds the connections of an export; one with an id and the same
    /// settings as one here updates its name, tag and group. Returns how
    /// many were added or updated.
    pub fn importConnections(s: *Store, gpa: std.mem.Allocator, bytes: []const u8) !usize {
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const Export = struct { connections: []const Saved = &.{} };
        const file = try std.json.parseFromSliceLeaky(Export, arena.allocator(), bytes, .{ .ignore_unknown_fields = true, .allocate = .alloc_always });
        var n: usize = 0;
        for (file.connections) |from_file| {
            // A file can't bring a program to run.
            var c = from_file;
            c.tunnel_command = "";
            if (s.find(c.id)) |existing| if (existing.kind == c.kind and std.mem.eql(u8, existing.path, c.path) and
                std.mem.eql(u8, existing.host, c.host) and existing.port == c.port and std.mem.eql(u8, existing.database, c.database))
            {
                c.tunnel_command = existing.tunnel_command;
                _ = s.put(c);
                n += 1;
                continue;
            };
            var copy = c;
            copy.id = 0;
            _ = s.put(copy);
            n += 1;
        }
        return n;
    }

    pub fn find(s: *Store, id: u64) ?*Saved {
        for (s.connections.items) |*c| if (c.id == id) return c;
        return null;
    }

    pub fn remove(s: *Store, id: u64) void {
        for (s.connections.items, 0..) |c, i| if (c.id == id) {
            _ = s.connections.orderedRemove(i);
            s.save();
            return;
        };
    }

    /// Records a query run, newest last, keeping the last `max_history`.
    pub fn record(s: *Store, e: HistoryEntry) void {
        if (!s.prefs.history) return;
        const sql = std.mem.trim(u8, e.sql, " \t\r\n");
        if (sql.len == 0) return;
        if (s.history.items.len > 0) {
            const last = &s.history.items[s.history.items.len - 1];
            if (std.mem.eql(u8, last.sql, sql) and std.mem.eql(u8, last.connection, e.connection)) {
                last.at_ms = e.at_ms;
                last.ok = e.ok;
                last.elapsed_ms = e.elapsed_ms;
                s.save();
                return;
            }
        }
        if (s.history.items.len >= max_history) _ = s.history.orderedRemove(0);
        var copy = e;
        copy.sql = s.dupe(sql);
        copy.connection = s.dupe(e.connection);
        s.history.append(s.gpa, copy) catch @panic("OOM");
        s.save();
    }

    /// Keeps a query by name, replacing one of the same name.
    pub fn saveQuery(s: *Store, q: SavedQuery) void {
        const copy: SavedQuery = .{ .name = s.dupe(q.name), .sql = s.dupe(q.sql), .connection = s.dupe(q.connection) };
        for (s.queries.items) |*e| if (std.mem.eql(u8, e.name, q.name) and std.mem.eql(u8, e.connection, q.connection)) {
            e.* = copy;
            s.save();
            return;
        };
        s.queries.append(s.gpa, copy) catch @panic("OOM");
        s.save();
    }

    pub fn removeQuery(s: *Store, i: usize) void {
        if (i >= s.queries.items.len) return;
        _ = s.queries.orderedRemove(i);
        s.save();
    }

    pub fn layout(s: *const Store, connection: u64, table: []const u8) ?Layout {
        for (s.layouts.items) |l| if (l.connection == connection and std.mem.eql(u8, l.table, table)) return l;
        return null;
    }

    /// Keeps a table's column layout (its strings copied).
    pub fn keepLayout(s: *Store, connection: u64, table: []const u8, columns: []const @import("grid.zig").ColumnLayout) void {
        const a = s.strings.allocator();
        const cols = a.alloc(@import("grid.zig").ColumnLayout, columns.len) catch return;
        for (columns, cols) |c, *o| o.* = .{ .name = s.dupe(c.name), .width = c.width, .hidden = c.hidden, .display = c.display, .frozen = c.frozen };
        const l: Layout = .{ .connection = connection, .table = s.dupe(table), .columns = cols };
        for (s.layouts.items) |*e| if (e.connection == connection and std.mem.eql(u8, e.table, table)) {
            e.* = l;
            s.save();
            return;
        };
        s.layouts.append(s.gpa, l) catch return;
        s.save();
    }

    /// Remembers what is open, for the next launch.
    pub fn remember(s: *Store, last: LastSession) void {
        var next: std.heap.ArenaAllocator = .init(s.gpa);
        const a = next.allocator();
        const tabs = a.alloc(OpenTab, last.tabs.len) catch return next.deinit();
        for (last.tabs, tabs) |t, *o| o.* = .{ .kind = t.kind, .text = a.dupe(u8, t.text) catch return next.deinit(), .pinned = t.pinned };
        s.last = .{ .connection = last.connection, .tabs = tabs, .active = last.active };
        if (s.last_arena) |*old| old.deinit();
        s.last_arena = next;
        s.save();
    }

    pub fn clearHistory(s: *Store) void {
        s.history.clearRetainingCapacity();
        s.save();
    }
};
