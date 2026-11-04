//! Preferences: the page size, the editor's font size, the history, the
//! bulk delete question, restoring the session, and light or dark.
const std = @import("std");
const ui = @import("myzig").ui;
const store_mod = @import("store.zig");
const TableTab = @import("table_tab.zig").TableTab;
const editor_keys = @import("editor_keys.zig");
const keymap = @import("keymap.zig");

const page_labels = [_][]const u8{ "50", "100", "200", "500", "1000", "5000" };

pub const PrefsView = struct {
    dialog: ui.OverlayState = .{},
    /// The MCP server's state, as the app tells it (for the dialog).
    mcp_running: bool = false,
    mcp_url: [64]u8 = undefined,
    mcp_url_len: usize = 0,
    mcp_token: [64]u8 = undefined,
    /// The view asked to start, stop or restart the MCP server.
    mcp_changed: bool = false,
    page_box: ui.SelectState = .{},
    theme_box: ui.SelectState = .{},
    keys: keymap.Dialog = .{},
    page: usize = 0,
    size: f64 = 13,
    /// For the links' registration.
    io: ?std.Io = null,
    link_note: []const u8 = "",

    pub fn show(p: *PrefsView, store: *store_mod.Store) void {
        for (TableTab.page_sizes, 0..) |n, i| if (n == store.prefs.rows_per_page) {
            p.page = i;
        };
        p.size = store.prefs.editor_size;
        p.dialog.show();
    }

    /// Applies the theme chosen, first in the view.
    pub fn applyTheme(store: *const store_mod.Store, c: *ui.Context) void {
        switch (store.prefs.theme) {
            .system => {},
            .light => ui.themes.apply(c, ui.Theme.light),
            .dark => ui.themes.apply(c, ui.Theme.dark_theme),
        }
    }

    pub fn view(p: *PrefsView, c: *ui.Context, store: *store_mod.Store) void {
        const th = c.theme;
        const d = ui.dialog(c, &p.dialog, .{ .width = .{ .px = 460 } }) orelse return;
        defer d.end();
        ui.text(c, "Preferences", .{ .size = 16, .weight = .bold });
        const prefs = &store.prefs;
        var changed = false;
        var form = ui.form(c, .{});
        {
            const f = form.field("Appearance", .{});
            var theme: usize = @intFromEnum(prefs.theme);
            if (ui.segmented(c, &.{ "System", "Light", "Dark" }, &theme)) {
                prefs.theme = @enumFromInt(theme);
                changed = true;
            }
            f.end();
        }
        {
            const f = form.field("Rows per page", .{});
            if (ui.select(c, &p.page, &page_labels, &p.page_box, .{ .width = .{ .px = 140 } }).changed) {
                prefs.rows_per_page = TableTab.page_sizes[@min(p.page, TableTab.page_sizes.len - 1)];
                changed = true;
            }
            f.end();
        }
        {
            const f = form.field("Editor font size", .{});
            ui.row(c, .{ .gap = 8, .align_items = .center });
            ui.textf(c, .{ .size = 13, .mono = true }, "{d} pt", .{@as(u32, @intFromFloat(p.size))});
            if (ui.stepper(c, &p.size, .{ .min = 9, .max = 28, .step = 1 })) {
                prefs.editor_size = @floatCast(p.size);
                changed = true;
            }
            ui.end(c);
            f.end();
        }
        {
            const f = form.field("Editor colors", .{});
            var theme: usize = @intFromEnum(prefs.syntax_theme);
            if (ui.select(c, &theme, &editor_keys.theme_labels, &p.theme_box, .{ .width = .{ .px = 140 } }).changed) {
                prefs.syntax_theme = @enumFromInt(theme);
                changed = true;
            }
            f.end();
        }
        form.end();
        if (ui.toggle(c, "Vim keys in the SQL editor", &prefs.vim)) {
            if (prefs.vim) prefs.emacs = false;
            changed = true;
        }
        if (ui.toggle(c, "Emacs keys in the SQL editor", &prefs.emacs)) {
            if (prefs.emacs) prefs.vim = false;
            changed = true;
        }
        if (ui.toggle(c, "One click shows a table in a tab the next click reuses", &prefs.preview_tabs)) changed = true;
        if (ui.toggle(c, "Keep a query history", &prefs.history)) changed = true;
        if (ui.toggle(c, "Ask before deleting 10 rows or more", &prefs.confirm_bulk_delete)) changed = true;
        if (ui.toggle(c, "Reopen the last connection and its tabs at launch", &prefs.restore_session)) changed = true;
        if (ui.toggle(c, "Notify when a long query finishes in the background", &prefs.notify)) changed = true;
        ui.row(c, .{ .gap = 8, .align_items = .center });
        if (ui.button(c, "Keyboard Shortcuts…", .{ .size = 12 }).clicked) p.keys.show();
        if (@import("builtin").os.tag == .windows and ui.button(c, "Open mydatabase:// Links Here", .{ .size = 12 }).clicked) registerLinks(c, p);
        ui.end(c);
        if (p.link_note.len > 0) ui.text(c, p.link_note, .{ .size = 11, .color = th.muted, .wrap = true });
        ui.divider(c);
        if (ui.toggle(c, "MCP server for AI clients (read-only, this computer only)", &prefs.mcp)) {
            changed = true;
            p.mcp_changed = true;
        }
        if (prefs.mcp and p.mcp_running) {
            const url = p.mcp_url[0..p.mcp_url_len];
            ui.textf(c, .{ .size = 12, .mono = true }, "{s}", .{url});
            ui.row(c, .{ .gap = 8 });
            if (ui.button(c, "Copy Token", .{ .size = 12 }).clicked) c.clipboard.write(c.clipboard.ctx, &p.mcp_token);
            if (ui.button(c, "Copy Client Config", .{ .size = 12 }).clicked) {
                c.clipboard.write(c.clipboard.ctx, c.print("{{\"mcpServers\":{{\"mydatabase\":{{\"type\":\"http\",\"url\":\"{s}\",\"headers\":{{\"Authorization\":\"Bearer {s}\"}}}}}}}}", .{ url, &p.mcp_token }));
            }
            if (ui.button(c, "Restart", .{ .size = 12, .variant = .ghost }).clicked) p.mcp_changed = true;
            ui.end(c);
            ui.text(c, "Clients see the saved connections by name and may only read. Restart after adding connections.", .{ .size = 11, .color = th.muted, .wrap = true });
        } else if (prefs.mcp) ui.text(c, "The server isn't running (the port may be in use).", .{ .size = 11, .color = th.danger, .wrap = true });
        ui.text(c, "The page size applies to tables opened from now on.", .{ .size = 11, .color = th.muted, .wrap = true });
        if (changed) store.save();
        ui.row(c, .{ .gap = 8, .justify = .end, .width = .fill });
        defer ui.end(c);
        if (ui.button(c, "Done", .{ .variant = .primary }).clicked) p.dialog.close();
        p.keys.view(c, store);
    }
};

/// Writes the links' registry keys, for this user alone.
fn registerLinks(c: *ui.Context, p: *PrefsView) void {
    const a = c.alloc();
    const exe = std.process.executablePathAlloc(p.io orelse return, a) catch {
        p.link_note = "Couldn't find this program's path.";
        return;
    };
    @import("cli.zig").registerScheme(a, p.io.?, exe) catch {
        p.link_note = "Windows refused the change.";
        return;
    };
    p.link_note = "mydatabase://connect/NAME now opens a saved connection here. A link can't run a statement.";
}
