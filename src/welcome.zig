//! The connections window: the saved connections, and the dialog that
//! makes or edits one.
const std = @import("std");
const myzig = @import("myzig");
const ui = myzig.ui;
const driver = @import("driver.zig");
const store_mod = @import("store.zig");
const session_mod = @import("session.zig");
const safety = @import("safety.zig");
const masking = @import("masking.zig");
const transport = @import("transport.zig");

pub const Request = union(enum) {
    none,
    connect: store_mod.Saved,
    /// From the dialog: save it, and connect when `connect`.
    save: struct { saved: store_mod.Saved, connect: bool, password: []const u8 = "", ssh_password: []const u8 = "", proxy_password: []const u8 = "" },
    /// Test the dialog's connection, without saving.
    test_connection: struct { saved: store_mod.Saved, password: []const u8 },
    open_file,
    open_data,
    sample,
    prefs,
    import_connections,
    export_connections,
};

/// The groups of the connections, named ones first (sorted), "" last.
fn groupsOf(a: std.mem.Allocator, store: *store_mod.Store) []const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var ungrouped = false;
    for (store.connections.items) |s| {
        if (s.group.len == 0) {
            ungrouped = true;
            continue;
        }
        for (out.items) |g| {
            if (std.mem.eql(u8, g, s.group)) break;
        } else out.append(a, s.group) catch {};
    }
    std.mem.sort([]const u8, out.items, {}, struct {
        fn less(_: void, x: []const u8, y: []const u8) bool {
            return std.ascii.lessThanIgnoreCase(x, y);
        }
    }.less);
    if (ungrouped or out.items.len == 0) out.append(a, "") catch {};
    return out.items;
}

const kinds = [_]driver.Kind{ .sqlite, .postgres, .mysql, .oracle, .mssql, .redis, .clickhouse, .mongodb, .duckdb, .cassandra, .seaweedfs };
const kind_labels = [_][]const u8{ "SQLite", "PostgreSQL", "MySQL / MariaDB", "Oracle", "SQL Server", "Redis", "ClickHouse", "MongoDB", "DuckDB", "Cassandra", "SeaweedFS" };

const max_mask_rules = 32;
const conn_url = @import("conn_url.zig");

pub const Welcome = struct {
    /// The form's rules, and what `fromDialog` hands on from them.
    mask_patterns: [max_mask_rules]ui.TextBuffer = @splat(.{}),
    mask_kinds: [max_mask_rules]usize = @splat(0),
    mask_boxes: [max_mask_rules]ui.SelectState = @splat(.{}),
    mask_count: usize = 0,
    mask_out: [max_mask_rules]masking.Rule = undefined,
    /// A pasted URL, cleared once it fills the form: it can hold a password.
    url: ui.TextBuffer = .{},
    search: ui.TextBuffer = .{},
    dialog: ui.OverlayState = .{},
    editing: u64 = 0,
    name: ui.TextBuffer = .{},
    path: ui.TextBuffer = .{},
    host: ui.TextBuffer = .{},
    port: ui.TextBuffer = .{},
    user: ui.TextBuffer = .{},
    database: ui.TextBuffer = .{},
    password: ui.TextBuffer = .{},
    tls: usize = 1,
    ssh: bool = false,
    ssh_host: ui.TextBuffer = .{},
    ssh_port: ui.TextBuffer = .{},
    ssh_user: ui.TextBuffer = .{},
    ssh_key: ui.TextBuffer = .{},
    ssh_password: ui.TextBuffer = .{},
    ssh_profile: usize = 0,
    ssh_profile_box: ui.SelectState = .{},
    profile_name: ui.TextBuffer = .{},
    proxy: bool = false,
    proxy_host: ui.TextBuffer = .{},
    proxy_port: ui.TextBuffer = .{},
    proxy_user: ui.TextBuffer = .{},
    proxy_password: ui.TextBuffer = .{},
    tunnel_command: ui.TextBuffer = .{},
    tls_box: ui.SelectState = .{},
    kind: usize = 0,
    kind_box: ui.SelectState = .{},
    safe_mode: usize = 0,
    safe_box: ui.SelectState = .{},
    group: ui.TextBuffer = .{},
    tag: usize = 0,
    tag_box: ui.SelectState = .{},
    menu: ui.Menu = .{},
    delete_alert: ui.OverlayState = .{},
    delete_id: u64 = 0,
    test_result: std.ArrayList(u8) = .empty,
    test_ok: bool = false,

    pub fn deinit(w: *Welcome, gpa: std.mem.Allocator) void {
        w.test_result.deinit(gpa);
    }

    pub fn startNew(w: *Welcome, path: []const u8) void {
        w.editing = 0;
        w.name.set(if (path.len > 0) std.fs.path.stem(path) else "");
        w.path.set(path);
        w.host.set("localhost");
        w.port.set("");
        w.password.set("");
        w.tls = 1;
        w.ssh = false;
        w.ssh_host.set("");
        w.ssh_port.set("22");
        w.ssh_user.set("");
        w.ssh_key.set("");
        w.ssh_password.set("");
        w.proxy = false;
        w.proxy_host.set("");
        w.proxy_port.set("1080");
        w.proxy_user.set("");
        w.proxy_password.set("");
        w.tunnel_command.set("");
        w.user.set("");
        w.database.set("");
        w.kind = 0;
        w.safe_mode = 0;
        w.group.set("");
        w.tag = 0;
        w.setMasks(&.{});
        w.test_result.clearRetainingCapacity();
        w.dialog.show();
    }

    /// The form's fields from the URL field, which is emptied either way.
    fn fillFromUrl(w: *Welcome, gpa: std.mem.Allocator, a: std.mem.Allocator) void {
        defer w.url.set("");
        w.test_result.clearRetainingCapacity();
        const parsed = (conn_url.parse(a, w.url.text()) catch null) orelse {
            w.test_ok = false;
            w.test_result.appendSlice(gpa, "That isn't a connection URL this app can read, like postgres://user:password@host:5432/db.") catch {};
            return;
        };
        w.kind = std.mem.indexOfScalar(driver.Kind, &kinds, parsed.kind) orelse 0;
        w.path.set(parsed.path);
        w.host.set(parsed.host);
        var buf: [8]u8 = undefined;
        w.port.set(if (parsed.port == 0) "" else std.fmt.bufPrint(&buf, "{d}", .{parsed.port}) catch "");
        w.user.set(parsed.user);
        w.password.set(parsed.password);
        w.database.set(parsed.database);
        if (parsed.tls) |mode| w.tls = @intFromEnum(mode);
        if (std.mem.trim(u8, w.name.text(), " ").len == 0) w.name.set(if (parsed.host.len > 0) parsed.host else std.fs.path.stem(parsed.path));
        w.test_ok = true;
        w.test_result.appendSlice(gpa, "Filled in from the URL.") catch {};
    }

    fn setMasks(w: *Welcome, rules: []const masking.Rule) void {
        w.mask_count = 0;
        w.addMasks(rules);
    }

    /// Adds the rules whose patterns aren't there yet, while there's room.
    fn addMasks(w: *Welcome, rules: []const masking.Rule) void {
        rules: for (rules) |r| {
            if (w.mask_count == max_mask_rules) return;
            for (w.mask_patterns[0..w.mask_count]) |*have| if (std.ascii.eqlIgnoreCase(have.text(), r.pattern)) continue :rules;
            w.mask_patterns[w.mask_count].set(r.pattern);
            w.mask_kinds[w.mask_count] = @intFromEnum(r.mask);
            w.mask_count += 1;
        }
    }

    /// The form's rules that have a pattern.
    fn formMasks(w: *Welcome) []const masking.Rule {
        var n: usize = 0;
        for (w.mask_patterns[0..w.mask_count], w.mask_kinds[0..w.mask_count]) |*p, kind| {
            const pattern = std.mem.trim(u8, p.text(), " ");
            if (pattern.len == 0) continue;
            w.mask_out[n] = .{ .pattern = pattern, .mask = @enumFromInt(@min(kind, masking.mask_labels.len - 1)) };
            n += 1;
        }
        return w.mask_out[0..n];
    }

    fn maskingSection(w: *Welcome, c: *ui.Context) void {
        const th = c.theme;
        ui.text(c, "Masking", .{ .size = 13, .weight = .semibold });
        ui.text(c, "Hides values in the grid, copies, exports and the MCP server, from the next time this connects. A rule is a column name, with * and ?, like *email* or users.ssn. It goes by the name a result reports, so SELECT email AS contact isn't masked, and it doesn't replace the database's permissions.", .{ .size = 11, .color = th.muted, .wrap = true });
        var remove: ?usize = null;
        for (w.mask_patterns[0..w.mask_count], 0..) |*p, i| {
            ui.keyed(c, i);
            ui.row(c, .{ .width = .fill, .gap = 8, .align_items = .center });
            _ = ui.textField(c, p, .{ .width = .{ .px = 220 }, .size = 13, .label = "Column pattern", .placeholder = "*email*" });
            _ = ui.select(c, &w.mask_kinds[i], &masking.mask_labels, &w.mask_boxes[i], .{ .width = .{ .px = 170 }, .size = 12 });
            if (ui.button(c, "", .{ .icon = "xmark", .size = 11, .variant = .ghost }).clicked) remove = i;
            ui.end(c);
        }
        if (remove) |i| {
            for (i..w.mask_count - 1) |j| {
                w.mask_patterns[j].set(w.mask_patterns[j + 1].text());
                w.mask_kinds[j] = w.mask_kinds[j + 1];
            }
            w.mask_count -= 1;
        }
        ui.row(c, .{ .gap = 8 });
        defer ui.end(c);
        if (w.mask_count < max_mask_rules and ui.button(c, "Add Rule", .{ .size = 12, .icon = "plus", .variant = .ghost }).clicked) {
            w.mask_patterns[w.mask_count].set("");
            w.mask_kinds[w.mask_count] = 0;
            w.mask_count += 1;
        }
        if (w.mask_count < max_mask_rules and ui.button(c, "Add Common Rules", .{ .size = 12, .variant = .ghost }).clicked) w.addMasks(&masking.common_rules);
    }

    fn startEdit(w: *Welcome, s: store_mod.Saved) void {
        w.editing = s.id;
        w.name.set(s.name);
        w.path.set(s.path);
        w.host.set(s.host);
        var buf: [8]u8 = undefined;
        w.port.set(if (s.port == 0) "" else std.fmt.bufPrint(&buf, "{d}", .{s.port}) catch "");
        w.password.set("");
        w.tls = @intFromEnum(s.tls);
        w.ssh = s.ssh;
        w.ssh_host.set(s.ssh_host);
        var pbuf: [8]u8 = undefined;
        w.ssh_port.set(std.fmt.bufPrint(&pbuf, "{d}", .{s.ssh_port}) catch "22");
        w.ssh_user.set(s.ssh_user);
        w.ssh_key.set(s.ssh_key);
        w.ssh_password.set("");
        w.proxy = s.proxy;
        w.proxy_host.set(s.proxy_host);
        var proxy_buf: [8]u8 = undefined;
        w.proxy_port.set(std.fmt.bufPrint(&proxy_buf, "{d}", .{s.proxy_port}) catch "1080");
        w.proxy_user.set(s.proxy_user);
        w.proxy_password.set("");
        w.tunnel_command.set(s.tunnel_command);
        w.user.set(s.user);
        w.database.set(s.database);
        w.kind = std.mem.indexOfScalar(driver.Kind, &kinds, s.kind) orelse 0;
        w.safe_mode = @backingInt(s.level());
        w.group.set(s.group);
        w.tag = s.tag;
        w.setMasks(s.masks);
        w.test_result.clearRetainingCapacity();
        w.dialog.show();
    }

    fn fromDialog(w: *Welcome) store_mod.Saved {
        const name = std.mem.trim(u8, w.name.text(), " ");
        return .{
            .id = w.editing,
            .name = if (name.len > 0) name else std.fs.path.stem(w.path.text()),
            .kind = kinds[@min(w.kind, kinds.len - 1)],
            .path = std.mem.trim(u8, w.path.text(), " \""),
            .host = w.host.text(),
            .port = std.fmt.parseInt(u16, w.port.text(), 10) catch 0,
            .user = w.user.text(),
            .database = w.database.text(),
            .read_only = w.safe_mode == @backingInt(safety.Level.read_only),
            .safe_mode = @fromBackingInt(@intCast(@min(w.safe_mode, 2))),
            .group = std.mem.trim(u8, w.group.text(), " "),
            .masks = w.formMasks(),
            .tls = @enumFromInt(@min(w.tls, 3)),
            .ssh = w.ssh,
            .ssh_host = std.mem.trim(u8, w.ssh_host.text(), " "),
            .ssh_port = std.fmt.parseInt(u16, w.ssh_port.text(), 10) catch 22,
            .ssh_user = std.mem.trim(u8, w.ssh_user.text(), " "),
            .ssh_key = std.mem.trim(u8, w.ssh_key.text(), " \""),
            .proxy = w.proxy,
            .proxy_host = std.mem.trim(u8, w.proxy_host.text(), " "),
            .proxy_port = std.fmt.parseInt(u16, w.proxy_port.text(), 10) catch 1080,
            .proxy_user = std.mem.trim(u8, w.proxy_user.text(), " "),
            .tunnel_command = std.mem.trim(u8, w.tunnel_command.text(), " "),
            .tag = @intCast(w.tag),
        };
    }

    pub fn setTestResult(w: *Welcome, gpa: std.mem.Allocator, ok: bool, msg: []const u8) void {
        w.test_ok = ok;
        w.test_result.clearRetainingCapacity();
        w.test_result.appendSlice(gpa, msg) catch {};
    }

    pub fn view(w: *Welcome, c: *ui.Context, store: *store_mod.Store) Request {
        const th = c.theme;
        var req: Request = .none;
        ui.row(c, .{ .width = .fill, .height = .fill, .align_items = .stretch });
        defer ui.end(c);

        // The brand and the ways in.
        ui.column(c, .{ .width = .{ .px = 300 }, .height = .fill, .padding = .all(28), .gap = 14, .background = th.surface });
        _ = ui.image(c, .{ .key = "mydatabase-logo", .bytes = @embedFile("logo.png"), .max_width = 56, .max_height = 56, .radius = 0, .label = "mydatabase" });
        ui.text(c, "mydatabase", .{ .size = 26, .weight = .bold });
        ui.text(c, "A fast, native database client, built with myzig.", .{ .size = 13, .color = th.muted, .wrap = true });
        _ = c.leaf(.{ .height = .{ .px = 12 } }, .none, null);
        if (ui.button(c, "New Connection", .{ .variant = .primary, .icon = "plus", .width = .fill }).clicked) w.startNew("");
        if (ui.button(c, "Open Database File…", .{ .icon = "folder", .width = .fill }).clicked) req = .open_file;
        if (ui.button(c, "Open Data File…", .{ .icon = "doc.text", .width = .fill }).clicked) req = .open_data;
        if (ui.button(c, "Open Sample Database", .{ .icon = "sparkles", .width = .fill }).clicked) req = .sample;
        ui.spacer(c);
        if (ui.button(c, "Preferences", .{ .icon = "slider.horizontal.3", .variant = .ghost, .width = .fill }).clicked) req = .prefs;
        ui.end(c);
        _ = c.leaf(.{ .width = .{ .px = 1 }, .height = .fill, .background = th.border }, .none, null);

        // The saved connections.
        ui.column(c, .{ .width = .fill, .height = .fill, .padding = .all(24), .gap = 12, .clip = true });
        ui.row(c, .{ .width = .fill, .align_items = .center, .gap = 10 });
        ui.text(c, "Connections", .{ .size = 18, .weight = .semibold });
        ui.spacer(c);
        if (ui.button(c, "Import…", .{ .size = 12, .variant = .ghost, .icon = "arrow.clockwise" }).clicked) req = .import_connections;
        if (store.connections.items.len > 0 and ui.button(c, "Export…", .{ .size = 12, .variant = .ghost, .icon = "arrow.up" }).clicked) req = .export_connections;
        _ = ui.textField(c, &w.search, .{ .width = .{ .px = 220 }, .size = 13, .placeholder = "Search", .label = "Search connections" });
        ui.end(c);
        const q = w.search.text();
        var count: usize = 0;
        ui.scroll(c, .{ .width = .fill, .grow = 1, .gap = 8 });
        const groups = groupsOf(c.alloc(), store);
        for (groups) |g| {
            if (groups.len > 1 or g.len > 0) {
                ui.row(c, .{ .padding = .{ .top = 6 }, .gap = 6, .align_items = .center });
                ui.icon(c, "folder", .{ .size = 12, .color = th.muted });
                ui.text(c, if (g.len > 0) g else "Ungrouped", .{ .size = 12, .weight = .semibold, .color = th.muted });
                ui.end(c);
            }
            for (store.connections.items) |s| {
                if (!std.mem.eql(u8, s.group, g)) continue;
                if (q.len > 0 and std.ascii.findIgnoreCase(s.name, q) == null and std.ascii.findIgnoreCase(s.path, q) == null and
                    std.ascii.findIgnoreCase(s.host, q) == null and std.ascii.findIgnoreCase(s.group, q) == null and std.ascii.findIgnoreCase(s.database, q) == null) continue;
                count += 1;
                ui.keyed(c, s.id);
                const card = ui.pressable(c, .{
                    .direction = .row,
                    .width = .fill,
                    .padding = .xy(14, 10),
                    .gap = 12,
                    .align_items = .center,
                    .radius = 10,
                    .background = th.surface,
                    .border = th.border,
                }, th.surface_hover);
                _ = c.leaf(.{ .width = .{ .px = 4 }, .height = .{ .px = 32 }, .radius = 2, .background = session_mod.tagColor(th, s.tag) }, .none, null);
                // A long name or path is cut at the card, whose buttons stay.
                ui.column(c, .{ .width = .fill, .grow = 1, .gap = 2, .clip = true });
                ui.row(c, .{ .gap = 8, .align_items = .center });
                ui.text(c, s.name, .{ .size = 14, .weight = .semibold });
                ui.badge(c, s.kind.label(), th.accent);
                if (s.read_only) ui.badge(c, "read-only", th.warning);
                ui.end(c);
                ui.text(c, if (s.kind.file()) s.path else c.print("{s}@{s}:{d}/{s}", .{ s.user, s.host, s.port, s.database }), .{ .size = 12, .color = th.muted });
                ui.end(c);
                if (ui.button(c, "", .{ .icon = "pencil", .variant = .ghost, .size = 12 }).clicked) w.startEdit(s);
                if (ui.button(c, "Connect", .{ .size = 12, .variant = .primary }).clicked) req = .{ .connect = s };
                ui.end(c);
                if (card.double_clicked) req = .{ .connect = s };
                if (ui.contextMenu(c, &w.menu, card)) |m| {
                    defer m.end();
                    if (m.item("Connect", .{})) req = .{ .connect = s };
                    if (m.item("Edit…", .{ .icon = "pencil" })) w.startEdit(s);
                    if (m.item("Duplicate", .{ .icon = "doc.on.doc" })) {
                        var copy = s;
                        copy.id = 0;
                        copy.name = c.print("{s} copy", .{s.name});
                        _ = store.put(copy);
                    }
                    if (s.kind.file() and m.item("Show in Folder", .{ .icon = "folder" })) myzig.shell.showInFolder(s.path);
                    m.separator();
                    if (m.item("Delete…", .{ .icon = "trash" })) {
                        w.delete_id = s.id;
                        w.delete_alert.show();
                    }
                }
            }
        }
        if (count == 0) {
            const e = ui.empty(c, if (q.len > 0) "No matches" else "No connections yet", "Create a connection, open a database file, or try the sample database.", .{});
            e.end();
        }
        ui.end(c);
        ui.end(c);

        if (w.dialogView(c, store)) |r| req = r;
        switch (ui.alertDialog(c, &w.delete_alert, "Delete this connection?", "Only the saved connection is removed; the database itself stays.", &.{ "Cancel", "Delete" })) {
            .chosen => |b| if (b == 1) store.remove(w.delete_id),
            else => {},
        }
        return req;
    }

    fn dialogView(w: *Welcome, c: *ui.Context, store: *store_mod.Store) ?Request {
        const th = c.theme;
        var req: ?Request = null;
        const d = ui.dialog(c, &w.dialog, .{ .width = .{ .px = 500 } }) orelse return null;
        defer d.end();
        ui.text(c, if (w.editing == 0) "New Connection" else "Edit Connection", .{ .size = 16, .weight = .bold });
        ui.row(c, .{ .width = .fill, .gap = 8, .align_items = .center });
        const url_field = ui.textField(c, &w.url, .{ .width = .fill, .size = 13, .password = true, .label = "Connection URL", .placeholder = "Paste a connection URL (optional)" });
        if ((ui.button(c, "Fill In", .{ .size = 12, .disabled = w.url.text().len == 0 }).clicked or url_field.submitted) and w.url.text().len > 0) w.fillFromUrl(c.gpa, c.alloc());
        ui.end(c);
        // The fields scroll when the window is shorter than they are.
        ui.scroll(c, .{ .width = .fill, .max_height = @max(220, c.size.h - 240), .gap = 10 });
        var form = ui.form(c, .{});
        {
            const f = form.field("Name", .{});
            _ = ui.textField(c, &w.name, .{ .width = .{ .px = 300 }, .placeholder = "My database", .label = "Name" });
            f.end();
        }
        {
            const f = form.field("Type", .{});
            _ = ui.select(c, &w.kind, &kind_labels, &w.kind_box, .{ .width = .fill });
            f.end();
        }
        const kind = kinds[@min(w.kind, kinds.len - 1)];
        if (kind.file()) {
            const f = form.field("File", .{});
            ui.row(c, .{ .width = .fill, .gap = 6 });
            _ = ui.textField(c, &w.path, .{ .width = .fill, .placeholder = "/path/to/database.db", .label = "File" });
            if (ui.button(c, "Browse…", .{ .size = 13 }).clicked) {
                if (myzig.dialog.open(c.alloc(), .{ .title = "Choose a database file", .extensions = if (kind == .duckdb) &.{ "duckdb", "db", "ddb" } else &.{ "db", "sqlite", "sqlite3", "db3" } }) catch null) |paths| {
                    if (paths.len > 0) {
                        w.path.set(paths[0]);
                        if (w.name.text().len == 0) w.name.set(std.fs.path.stem(paths[0]));
                    }
                }
            }
            ui.end(c);
            f.end();
        } else {
            inline for (.{ .{ "Host", "host", "localhost" }, .{ "Port", "port", "5432 or 3306" }, .{ "User", "user", "postgres or root" }, .{ "Database", "database", "the database's name" } }) |p| {
                const f = form.field(p[0], .{});
                _ = ui.textField(c, &@field(w, p[1]), .{ .width = .{ .px = 300 }, .label = p[0], .placeholder = p[2] });
                f.end();
            }
            {
                const f = form.field("Password", .{});
                _ = ui.textField(c, &w.password, .{ .width = .{ .px = 300 }, .label = "Password", .password = true, .placeholder = if (w.editing != 0) "(kept; type to change)" else "" });
                f.end();
            }
            {
                const f = form.field("TLS", .{});
                _ = ui.select(c, &w.tls, &transport.mode_labels, &w.tls_box, .{ .width = .{ .px = 200 } });
                f.end();
            }
            @import("welcome_tunnel.zig").view(w, c, &form, store);
            if (kind == .oracle) ui.text(c, "Database is the service name (orclpdb), or sid:NAME for a SID. Needs Oracle Instant Client (oci.dll). A wrong password counts toward locking the user. TLS Require uses TCPS, with the client's wallet.", .{ .size = 11, .color = th.muted, .wrap = true });
            if (kind == .seaweedfs) ui.text(c, "Host and Port are the filer's (8888). Database is the folder to start in. With User empty, the password is sent as the filer's JWT; a filer without login needs neither.", .{ .size = 11, .color = th.muted, .wrap = true });
            if (!kind.available()) ui.text(c, "This engine's driver isn't in this build yet.", .{ .size = 12, .color = th.warning, .wrap = true });
            ui.text(c, "The password is kept in the system's credential store. Verify checks the server's certificate against the system's trusted roots.", .{ .size = 11, .color = th.muted, .wrap = true });
        }
        {
            const f = form.field("Color", .{});
            _ = ui.select(c, &w.tag, &session_mod.tag_names, &w.tag_box, .{ .width = .{ .px = 160 } });
            f.end();
        }
        {
            const f = form.field("Group", .{});
            _ = ui.textField(c, &w.group, .{ .width = .{ .px = 300 }, .placeholder = "e.g. Production", .label = "Group" });
            f.end();
        }
        {
            const f = form.field("Safe Mode", .{});
            _ = ui.select(c, &w.safe_mode, &safety.level_labels, &w.safe_box, .{ .width = .{ .px = 200 } });
            f.end();
        }
        form.end();
        w.maskingSection(c);
        ui.end(c);
        if (w.test_result.items.len > 0) {
            ui.text(c, w.test_result.items, .{ .size = 12, .wrap = true, .color = if (w.test_ok) th.success else th.danger });
        }
        ui.row(c, .{ .width = .fill, .gap = 8, .align_items = .center });
        defer ui.end(c);
        const usable = kind.available() and (!kind.file() or w.path.text().len > 0);
        if (ui.button(c, "Test", .{ .disabled = !usable }).clicked) req = .{ .test_connection = .{ .saved = w.fromDialog(), .password = w.password.text() } };
        ui.spacer(c);
        if (ui.button(c, "Cancel", .{}).clicked) w.dialog.close();
        if (ui.button(c, "Save", .{ .disabled = !usable }).clicked) req = .{ .save = .{ .saved = w.fromDialog(), .connect = false, .password = w.password.text(), .ssh_password = w.ssh_password.text(), .proxy_password = w.proxy_password.text() } };
        if (ui.button(c, "Connect", .{ .variant = .primary, .disabled = !usable }).clicked) req = .{ .save = .{ .saved = w.fromDialog(), .connect = true, .password = w.password.text(), .ssh_password = w.ssh_password.text(), .proxy_password = w.proxy_password.text() } };
        return req;
    }
};
