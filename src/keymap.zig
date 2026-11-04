//! The app's keys a user can change, and the dialog that changes them. Keys are
//! kept in the store by command name; what isn't kept is the default.
const std = @import("std");
const ui = @import("myzig").ui;
const store_mod = @import("store.zig");

pub const Command = enum {
    run_statement,
    run_all,
    new_query,
    close_tab,
    reopen_tab,
    back,
    forward,
    quick_open,
    history,
    open_file,
    assistant,
    reload_schema,
    format_sql,
    save_file,

    pub fn label(k: Command) []const u8 {
        return switch (k) {
            .run_statement => "Run the Statement",
            .run_all => "Run All",
            .new_query => "New Query",
            .close_tab => "Close Tab",
            .reopen_tab => "Reopen Closed Tab",
            .back => "Back",
            .forward => "Forward",
            .quick_open => "Open Quickly",
            .history => "History",
            .open_file => "Open SQL File",
            .assistant => "Assistant",
            .reload_schema => "Refresh the Schema",
            .format_sql => "Format SQL",
            .save_file => "Save File",
        };
    }

    pub fn default(k: Command) ui.Shortcut {
        return switch (k) {
            .run_statement => .{ .key = ui.Shortcut.enter, .cmd = true },
            .run_all => .{ .key = ui.Shortcut.enter, .cmd = true, .shift = true },
            .new_query => .{ .key = 't', .cmd = true },
            .close_tab => .{ .key = 'w', .cmd = true },
            .reopen_tab => .{ .key = 't', .cmd = true, .shift = true },
            .back => .{ .key = ui.Shortcut.left, .alt = true },
            .forward => .{ .key = ui.Shortcut.right, .alt = true },
            .quick_open => .{ .key = 'p', .cmd = true },
            .history => .{ .key = 'y', .cmd = true },
            .open_file => .{ .key = 'o', .cmd = true },
            .assistant => .{ .key = 'a', .cmd = true, .alt = true },
            .reload_schema => .{ .key = 'r', .cmd = true, .shift = true },
            .format_sql => .{ .key = 'f', .cmd = true, .shift = true },
            .save_file => .{ .key = 's', .cmd = true },
        };
    }
};

/// A key a user chose.
pub const Binding = struct {
    command: Command,
    key: u21,
    cmd: bool = false,
    ctrl: bool = false,
    alt: bool = false,
    shift: bool = false,
};

/// The shortcut of a command now.
pub fn of(kept: []const Binding, k: Command) ui.Shortcut {
    for (kept) |b| if (b.command == k) return .{ .key = b.key, .cmd = b.cmd, .ctrl = b.ctrl, .alt = b.alt, .shift = b.shift };
    return k.default();
}

/// How a shortcut is written.
pub fn format(a: std.mem.Allocator, s: ui.Shortcut) []const u8 {
    var out: std.ArrayList(u8) = .empty;
    if (s.cmd or s.ctrl) out.appendSlice(a, "Ctrl+") catch {};
    if (s.alt) out.appendSlice(a, "Alt+") catch {};
    if (s.shift) out.appendSlice(a, "Shift+") catch {};
    const name: ?[]const u8 = switch (s.key) {
        ui.Shortcut.enter => "Enter",
        ui.Shortcut.left => "Left",
        ui.Shortcut.right => "Right",
        ui.Shortcut.up => "Up",
        ui.Shortcut.down => "Down",
        else => null,
    };
    if (name) |n| {
        out.appendSlice(a, n) catch {};
    } else {
        var buf: [4]u8 = undefined;
        const n = std.unicode.utf8Encode(std.ascii.toUpper(@intCast(@min(s.key, 127))), &buf) catch 0;
        out.appendSlice(a, buf[0..n]) catch {};
    }
    return out.items;
}

/// Who else has this shortcut.
pub fn clash(kept: []const Binding, k: Command, s: ui.Shortcut) ?Command {
    for (std.enums.values(Command)) |other| {
        if (other == k) continue;
        if (std.meta.eql(of(kept, other), s)) return other;
    }
    return null;
}

pub const Dialog = struct {
    dialog: ui.OverlayState = .{},
    /// The command whose next key press becomes its shortcut.
    waiting: ?Command = null,

    pub fn show(d: *Dialog) void {
        d.waiting = null;
        d.dialog.show();
    }

    pub fn view(d: *Dialog, c: *ui.Context, store: *store_mod.Store) void {
        const dlg = ui.dialog(c, &d.dialog, .{ .width = .{ .px = 500 } }) orelse return;
        defer dlg.end();
        const th = c.theme;
        ui.text(c, "Keyboard Shortcuts", .{ .size = 15, .weight = .bold });
        if (d.waiting) |k| if (c.input.shortcut) |sc| {
            c.input.shortcut = null;
            c.changed = true;
            d.waiting = null;
            if (clash(store.keys.items, k, sc)) |other| {
                ui.text(c, c.print("That key belongs to {s}.", .{other.label()}), .{ .size = 12, .color = th.danger });
            } else store.keepKey(k, sc);
        };
        ui.scroll(c, .{ .width = .fill, .max_height = 420, .gap = 2 });
        for (std.enums.values(Command), 0..) |k, i| {
            ui.keyed(c, i);
            ui.row(c, .{ .width = .fill, .gap = 8, .align_items = .center, .padding = .xy(2, 2) });
            ui.text(c, k.label(), .{ .size = 13 });
            ui.spacer(c);
            const waiting = d.waiting != null and d.waiting.? == k;
            if (ui.button(c, if (waiting) "Press a key…" else format(c.alloc(), of(store.keys.items, k)), .{ .size = 12, .variant = if (waiting) .primary else .secondary }).clicked) d.waiting = k;
            ui.end(c);
        }
        ui.end(c);
        ui.row(c, .{ .width = .fill, .gap = 8, .justify = .end });
        defer ui.end(c);
        if (ui.button(c, "Use the Defaults", .{ .variant = .ghost }).clicked) store.clearKeys();
        if (ui.button(c, "Done", .{ .variant = .primary }).clicked) d.dialog.close();
    }
};

test "kept keys win over the defaults, and clashes are found" {
    const kept = [_]Binding{.{ .command = .history, .key = 'h', .cmd = true }};
    try std.testing.expectEqual(@as(u21, 'h'), of(&kept, .history).key);
    try std.testing.expectEqual(@as(u21, 't'), of(&kept, .new_query).key);
    try std.testing.expectEqual(Command.new_query, clash(&kept, .history, .{ .key = 't', .cmd = true }).?);
    try std.testing.expect(clash(&kept, .history, .{ .key = 'j', .cmd = true }) == null);
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectEqualStrings("Ctrl+Shift+Enter", format(arena.allocator(), Command.run_all.default()));
}
