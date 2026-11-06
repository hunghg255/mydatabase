//! What every tab of a session shares: the connection, the store, the
//! window's toasts and the clock.
const std = @import("std");
const myzig = @import("myzig");
const ui = myzig.ui;
const store_mod = @import("store.zig");
const driver = @import("driver.zig");
const Store = @import("store.zig").Store;

pub const Env = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    conn: driver.Conn,
    store: *Store,
    toasts: *ui.Toasts,
    /// The connection's name, for the history.
    name: []const u8,
    /// A tab changed the schema: the sidebar reads it again.
    schema_dirty: bool = false,
    /// The connection's settings, to open more connections (a query
    /// tab's own, an export's).
    saved: store_mod.Saved = .{ .id = 0, .name = "" },
    /// Redrawn when work off the main thread finishes.
    window: ?*myzig.Window = null,
    /// Work runs in threads (false in headless runs, so a script sees it).
    background: bool = true,

    /// Opens a table's tab (with a WHERE filter), from another tab.
    opener: ?Opener = null,
    /// The schema's tables and views, for completion (the session's).
    tables: []const driver.TableInfo = &.{},
    /// Columns read for completion, by table; dropped with the schema.
    column_cache: std.StringHashMapUnmanaged([]const driver.ColumnInfo) = .empty,
    column_arena: ?std.heap.ArenaAllocator = null,
    /// Asks the assistant, from a tab (Explain, Optimize, Fix).
    assistant: ?Assistant = null,
    /// Sends a system notification (the app's).
    notifier: ?Notifier = null,
    /// The schema (or database) chosen in the sidebar, "" for the default;
    /// the connections tabs open use it too.
    schema_buf: [128]u8 = undefined,
    schema_len: usize = 0,
    /// The session's table tabs (`TableTab.node`), main thread only.
    table_tabs: std.DoublyLinkedList = .{},

    pub fn schema(e: *const Env) []const u8 {
        return e.schema_buf[0..e.schema_len];
    }

    pub const Opener = struct {
        ctx: *anyopaque,
        open: *const fn (ctx: *anyopaque, table: []const u8, filter: []const u8) void,
    };

    pub const Notifier = struct {
        ctx: *anyopaque,
        func: *const fn (ctx: *anyopaque, title: []const u8, body: []const u8) void,
    };

    /// Tells the user that work finished, when they look elsewhere.
    pub fn notifyDone(e: *Env, title: []const u8, body: []const u8) void {
        if (!e.background or !e.store.prefs.notify) return;
        if (e.window) |w| if (w.isFocused()) return;
        if (e.notifier) |n| n.func(n.ctx, title, body);
    }

    pub const Assistant = struct {
        ctx: *anyopaque,
        ask: *const fn (ctx: *anyopaque, prompt: []const u8) void,
    };

    pub fn askAssistant(e: *Env, prompt: []const u8) void {
        if (e.assistant) |a| a.ask(a.ctx, prompt);
    }

    pub fn openTable(e: *Env, table: []const u8, filter: []const u8) void {
        if (e.opener) |o| o.open(o.ctx, table, filter);
    }

    /// A table's columns, read once until the schema changes.
    pub fn columnsOf(e: *Env, table: []const u8) []const driver.ColumnInfo {
        if (e.column_cache.get(table)) |cols| return cols;
        if (e.column_arena == null) e.column_arena = .init(e.gpa);
        const a = e.column_arena.?.allocator();
        const cols = e.conn.columns(a, table) catch &.{};
        const key = a.dupe(u8, table) catch return cols;
        e.column_cache.put(e.gpa, key, cols) catch {};
        return cols;
    }

    pub fn columnsOfOpaque(ctx: *anyopaque, table: []const u8) []const driver.ColumnInfo {
        const e: *Env = @ptrCast(@alignCast(ctx));
        return e.columnsOf(table);
    }

    /// Forgets the columns read (the schema changed).
    pub fn dropColumns(e: *Env) void {
        e.column_cache.clearRetainingCapacity();
        if (e.column_arena) |*ar| _ = ar.reset(.retain_capacity);
    }

    pub fn deinit(e: *Env) void {
        e.column_cache.deinit(e.gpa);
        if (e.column_arena) |*ar| ar.deinit();
    }

    pub fn redraw(e: *Env) void {
        if (e.window) |w| w.redraw();
    }

    pub fn now(e: *const Env) std.Io.Timestamp {
        return std.Io.Timestamp.now(e.io, .awake);
    }

    pub fn since(e: *const Env, t: std.Io.Timestamp) i64 {
        return t.untilNow(e.io, .awake).toMilliseconds();
    }

    pub fn wallMs(e: *const Env) i64 {
        return std.Io.Timestamp.now(e.io, .real).toMilliseconds();
    }

    pub fn fail(e: *Env, title: []const u8) void {
        _ = e.toasts.add(.{ .title = title, .description = e.conn.lastError(), .kind = .@"error", .timeout = 8 });
    }

    pub fn info(e: *Env, title: []const u8) void {
        _ = e.toasts.add(.{ .title = title, .kind = .success });
    }

    /// Stops what the table tabs count, before a write (`table_load.zig`).
    pub fn stopCounts(e: *Env) void {
        @import("table_load.zig").stopCounts(e);
    }

    /// Runs `sql` and records it in the history.
    pub fn run(e: *Env, sql: []const u8, params: []const driver.Param) driver.Conn.Error!driver.ResultSet {
        const t0 = e.now();
        const r = e.conn.run(e.gpa, sql, params);
        const ms = e.since(t0);
        e.store.record(.{ .sql = sql, .connection = e.name, .at_ms = e.wallMs(), .ok = !std.meta.isError(r), .elapsed_ms = ms });
        if (r) |rs| {
            var out = rs;
            out.elapsed_ms = ms;
            return out;
        } else |err| return err;
    }

    /// Runs a statement whose rows don't matter.
    pub fn exec(e: *Env, sql: []const u8, params: []const driver.Param) bool {
        var r = e.run(sql, params) catch return false;
        r.deinit();
        return true;
    }
};
