//! mydatabase: a native database client in Zig, drawn by myzig. The
//! connections window, then a workspace per connection: tables in a
//! sidebar, their rows in a grid, an SQL editor and the query history.
//!
//!     zig build run
//!     zig-out/bin/mydatabase --myzig-snapshot=shot.png
const std = @import("std");
const myzig = @import("myzig");
const mcp = @import("mcp_server.zig");
const app_window = @import("app_window.zig");

const Shared = app_window.Shared;
const Win = app_window.Win;

const App = struct {
    shared: Shared,
    app: *myzig.App,
    windows: std.ArrayList(*Win) = .empty,
    mcp_server: ?*mcp.Server = null,

    fn from(shared: *Shared) *App {
        return @alignCast(@fieldParentPtr("shared", shared));
    }

    /// A window of its own: the connections, then a session.
    fn openWindow(shared: *Shared) void {
        const a = from(shared);
        _ = a.newWindow() catch |e| std.log.warn("new window: {s}", .{@errorName(e)});
    }

    fn newWindow(a: *App) !*Win {
        const w = try Win.create(&a.shared);
        errdefer w.destroy();
        try a.windows.append(a.shared.gpa, w);
        w.window = try a.app.newWindow(.{
            .title = "mydatabase",
            .width = 1200,
            .height = 760,
            .min_width = 720,
            .min_height = 460,
            .content = .{ .view = .init(w, Win.view) },
            .on_close = .{ .ctx = w, .func = closed },
        });
        return w;
    }

    fn closed(ctx: *anyopaque, _: *myzig.Window) void {
        const w: *Win = @ptrCast(@alignCast(ctx));
        const a = from(w.shared);
        for (a.windows.items, 0..) |x, i| if (x == w) {
            _ = a.windows.swapRemove(i);
            break;
        };
        w.destroy();
    }

    fn notify(shared: *Shared, title: []const u8, body: []const u8) void {
        const a = from(shared);
        a.app.notify(.{ .id = "query-done", .title = title, .body = body }) catch |e| std.log.warn("notify: {s}", .{@errorName(e)});
    }

    /// Starts (or with the preference off, stops) the MCP server.
    fn syncMcp(shared: *Shared) void {
        const a = from(shared);
        if (a.mcp_server) |s| s.stop();
        a.mcp_server = null;
        shared.mcp_running = false;
        if (!shared.store.prefs.mcp) return;
        const gpa = shared.gpa;
        var token = mcp.newToken(shared.io);
        if (myzig.secrets.get(gpa, "mydatabase", "mcp-token") catch null) |kept| {
            defer gpa.free(kept);
            if (kept.len == token.len) @memcpy(&token, kept);
        } else myzig.secrets.set(gpa, "mydatabase", "mcp-token", &token) catch {};
        const s = mcp.Server.start(gpa, shared.io, shared.store.prefs.mcp_port, &token, shared.store.connections.items) catch |e| {
            std.log.warn("mcp server: {s}", .{@errorName(e)});
            return;
        };
        a.mcp_server = s;
        shared.mcp_running = true;
        shared.mcp_token = token;
        const url = std.fmt.bufPrint(&shared.mcp_url, "http://127.0.0.1:{d}/mcp", .{s.port}) catch "";
        shared.mcp_url_len = url.len;
    }

    fn deinit(a: *App) void {
        if (a.mcp_server) |s| s.stop();
        // Closing a window frees its Win (on_close); one that doesn't close
        // at once is freed here.
        while (a.windows.items.len > 0) {
            const n = a.windows.items.len;
            const w = a.windows.items[n - 1];
            if (w.window) |win| win.close();
            if (a.windows.items.len == n) {
                _ = a.windows.pop();
                w.destroy();
            }
        }
        a.windows.deinit(a.shared.gpa);
        a.shared.store.deinit();
    }
};

/// Writes to the terminal. A build without a console has none, which is no error.
fn say(io: std.Io, to: enum { stdout, stderr }, text: []const u8) void {
    const file = if (to == .stdout) std.Io.File.stdout() else std.Io.File.stderr();
    var buf: [256]u8 = undefined;
    var out = file.writer(io, &buf);
    out.interface.writeAll(text) catch return;
    out.interface.flush() catch {};
}

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    // Asked by ssh for a password: say it, and open nothing.
    const tunnel = @import("ssh_tunnel.zig");
    if (init.environ_map.get(tunnel.askpass_variable)) |pw| {
        var buf: [256]u8 = undefined;
        var out = std.Io.File.stdout().writer(init.io, &buf);
        try out.interface.writeAll(pw);
        try out.interface.writeByte('\n');
        try out.interface.flush();
        return;
    }
    tunnel.environ = init.environ_map;

    var command_arena: std.heap.ArenaAllocator = .init(gpa);
    defer command_arena.deinit();
    const ca = command_arena.allocator();
    const cli = @import("cli.zig");
    const args = try init.minimal.args.toSlice(ca);
    const command = cli.parse(ca, args[@min(args.len, 1)..]) catch cli.Command.none;
    // These answer and leave before there is a window, a store or a connection.
    switch (command) {
        .help => return say(init.io, .stdout, cli.usage),
        .version => return say(init.io, .stdout, "mydatabase " ++ cli.version ++ "\n"),
        .unknown => |arg| {
            say(init.io, .stderr, "Unknown option or link: ");
            say(init.io, .stderr, arg);
            say(init.io, .stderr, "\n\n" ++ cli.usage);
            std.process.exit(2);
        },
        else => {},
    }

    const app = try myzig.App.create(init, .{ .name = "mydatabase" });
    defer app.destroy();
    @import("masking.zig").seedHash(init.io);

    const data_dir = myzig.appPath(gpa, .data, "mydatabase") catch null;
    defer if (data_dir) |d| gpa.free(d);
    const store_path = if (data_dir) |d| try std.fs.path.join(gpa, &.{ d, "mydatabase.json" }) else null;
    defer if (store_path) |p| gpa.free(p);

    var state: App = .{
        .app = app,
        .shared = .{
            .gpa = gpa,
            .io = init.io,
            .data_dir = data_dir,
            .store = .init(gpa, init.io, store_path),
            .background = !app.flags.hidden,
            .open_window = App.openWindow,
            .sync_mcp = App.syncMcp,
            .notify = App.notify,
        },
    };
    defer state.deinit();
    state.shared.store.load();

    const first = try state.newWindow();
    first.prefs.io = init.io;
    // Headless runs never connect on their own: they can only see the question.
    if (command == .none) first.restore(!app.flags.hidden);
    if (!app.flags.hidden) App.syncMcp(&state.shared);
    first.runCommand(command);
    try app.run();
}

test {
    _ = @import("driver.zig");
    _ = @import("xlsx.zig");
    _ = @import("grid_marks.zig");
    _ = @import("test_rows.zig");
    _ = @import("parquet.zig");
    _ = @import("socks_tunnel.zig");
    _ = @import("ssh_tunnel.zig");
    _ = @import("conn_import.zig");
    _ = @import("data_open.zig");
    _ = @import("backup.zig");
    _ = @import("editor_keys.zig");
    _ = @import("keymap.zig");
    _ = @import("cli.zig");
    _ = @import("transfer_ddl.zig");
    _ = @import("ai_commands.zig");
    _ = @import("fk_picker.zig");
    _ = @import("explain_plan.zig");
    _ = @import("join_builder.zig");
    _ = @import("result_compare.zig");
    _ = @import("transfer.zig");
    _ = @import("data_file.zig");
    _ = @import("object_sql.zig");
    _ = @import("session_tabs.zig");
    _ = @import("db_search.zig");
    _ = @import("grid_find.zig");
    _ = @import("cell_view.zig");
    _ = @import("grid_summary.zig");
    _ = @import("oracle_output.zig");
    _ = @import("query_results.zig");
    _ = @import("sqlsplit.zig");
    _ = @import("sqlite_driver.zig");
    _ = @import("store.zig");
    _ = @import("store_test.zig");
    _ = @import("grid.zig");
    _ = @import("table_edit.zig");
    _ = @import("sample.zig");
    _ = @import("worker.zig");
    _ = @import("safety.zig");
    _ = @import("formats.zig");
    _ = @import("session.zig");
    _ = @import("import_view.zig");
    _ = @import("changes.zig");
    _ = @import("filter_bar.zig");
    _ = @import("sqlformat.zig");
    _ = @import("completion.zig");
    _ = @import("ddl.zig");
    _ = @import("pg_proto.zig");
    _ = @import("pg_test.zig");
    _ = @import("mysql_proto.zig");
    _ = @import("mysql_driver.zig");
    _ = @import("mysql_test.zig");
    _ = @import("ssh_tunnel.zig");
    _ = @import("ai_client.zig");
    _ = @import("mcp_server.zig");
    _ = @import("redis_driver.zig");
    _ = @import("redis_test.zig");
    _ = @import("seaweed_driver.zig");
    _ = @import("seaweed_command.zig");
    _ = @import("seaweed_test.zig");
    _ = @import("clickhouse_driver.zig");
    _ = @import("vim.zig");
    _ = @import("bson.zig");
    _ = @import("duckdb_driver.zig");
    _ = @import("mongo_driver.zig");
    _ = @import("mongo_test.zig");
    _ = @import("cql_proto.zig");
    _ = @import("cassandra_test.zig");
    _ = @import("calendar.zig");
    _ = @import("tds_proto.zig");
    _ = @import("mssql_driver.zig");
    _ = @import("mssql_test.zig");
    _ = @import("tds_tls.zig");
    _ = @import("oracle_sql.zig");
    _ = @import("oracle_driver.zig");
    _ = @import("masking.zig");
    _ = @import("data_dictionary.zig");
    _ = @import("data_dictionary_view.zig");
    _ = @import("related_rows.zig");
    _ = @import("dashboard_sql.zig");
    _ = @import("conn_url.zig");
    _ = @import("query_params.zig");
    _ = @import("query_params_view.zig");
    _ = @import("row_details.zig");
    _ = @import("table_tab.zig");
    _ = @import("table_tab_test.zig");
    _ = @import("table_load.zig");
    _ = @import("table_load_test.zig");
}
