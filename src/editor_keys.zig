//! The editor's other ways: Emacs keys, and palettes for its syntax colors.
const std = @import("std");
const ui = @import("myzig").ui;

pub const Theme = enum {
    standard,
    solarized,
    nord,
    monokai,

    pub fn label(t: Theme) []const u8 {
        return switch (t) {
            .standard => "Default",
            .solarized => "Solarized",
            .nord => "Nord",
            .monokai => "Monokai",
        };
    }
};

pub const theme_labels = [_][]const u8{ "Default", "Solarized", "Nord", "Monokai" };

/// Gives the editor a palette (null fields of a theme keep the default).
pub fn applyTheme(code: *ui.CodeEditor, theme: Theme, dark: bool) void {
    const H = ui.Color;
    code.syntax.colors = switch (theme) {
        .standard => null,
        .solarized => .{ .keyword = H.hex(0x859900), .string = H.hex(0x2aa198), .number = H.hex(0xd33682), .comment = H.hex(0x93a1a1), .function = H.hex(0x268bd2), .type = H.hex(0xb58900), .key = H.hex(0xdc322f) },
        .nord => if (dark)
            .{ .keyword = H.hex(0x81a1c1), .string = H.hex(0xa3be8c), .number = H.hex(0xb48ead), .comment = H.hex(0x7b88a1), .function = H.hex(0x88c0d0), .type = H.hex(0x8fbcbb), .key = H.hex(0xbf616a) }
        else
            .{ .keyword = H.hex(0x5e81ac), .string = H.hex(0x4f7a3a), .number = H.hex(0x8f5f8a), .comment = H.hex(0x7b88a1), .function = H.hex(0x2e6f86), .type = H.hex(0x2f7f7c), .key = H.hex(0xa5424b) },
        .monokai => if (dark)
            .{ .keyword = H.hex(0xf92672), .string = H.hex(0xe6db74), .number = H.hex(0xae81ff), .comment = H.hex(0x88846f), .function = H.hex(0xa6e22e), .type = H.hex(0x66d9ef), .key = H.hex(0xfd971f) }
        else
            .{ .keyword = H.hex(0xc2185b), .string = H.hex(0x8a7f00), .number = H.hex(0x6f42c1), .comment = H.hex(0x88846f), .function = H.hex(0x4b8b00), .type = H.hex(0x007c91), .key = H.hex(0xc25e00) },
    };
}

/// What Emacs's keys ask of the editor.
pub const Command = enum { line_start, line_end, forward, backward, next_line, prev_line, kill_line, yank, delete_char, word_forward, word_backward };

/// The Ctrl key's meaning. Ctrl+S, Ctrl+W and the others of the app stay the app's.
pub fn ctrlCommand(key: u21) ?Command {
    return switch (key) {
        'a' => .line_start,
        'e' => .line_end,
        'f' => .forward,
        'b' => .backward,
        'n' => .next_line,
        'p' => .prev_line,
        'k' => .kill_line,
        'y' => .yank,
        'd' => .delete_char,
        else => null,
    };
}

pub fn altCommand(key: u21) ?Command {
    return switch (key) {
        'f' => .word_forward,
        'b' => .word_backward,
        else => null,
    };
}

/// Line starts of `text`: where the line of `at` begins and ends.
pub fn lineBounds(text: []const u8, at: usize) [2]usize {
    const start = if (std.mem.lastIndexOfScalar(u8, text[0..at], '\n')) |n| n + 1 else 0;
    const end = std.mem.indexOfScalarPos(u8, text, at, '\n') orelse text.len;
    return .{ start, end };
}

/// Where a move up or down lands, keeping the column as far as the line goes.
pub fn verticalMove(text: []const u8, at: usize, down: bool) usize {
    const here = lineBounds(text, at);
    const col = at - here[0];
    if (down) {
        if (here[1] >= text.len) return at;
        const next = lineBounds(text, here[1] + 1);
        return next[0] + @min(col, next[1] - next[0]);
    }
    if (here[0] == 0) return at;
    const prev = lineBounds(text, here[0] - 1);
    return prev[0] + @min(col, prev[1] - prev[0]);
}

/// What Ctrl+K takes: to the end of the line, or its line break when at the end.
pub fn killEnd(text: []const u8, at: usize) usize {
    const end = lineBounds(text, at)[1];
    if (end > at) return end;
    return @min(at + 1, text.len);
}

/// Carries out a command in the editor. `killed` is what Ctrl+K and Ctrl+Y share.
pub fn apply(ta: *ui.TextArea, gpa: std.mem.Allocator, cmd: Command, killed: *std.ArrayList(u8)) void {
    const text = ta.text(gpa);
    defer gpa.free(text);
    const at = @min(ta.sel.caret, text.len);
    switch (cmd) {
        .line_start => ta.collapse(lineBounds(text, at)[0]),
        .line_end => ta.collapse(lineBounds(text, at)[1]),
        .forward => ta.collapse(ta.nextChar(at)),
        .backward => ta.collapse(ta.prevChar(at)),
        .next_line => ta.collapse(verticalMove(text, at, true)),
        .prev_line => ta.collapse(verticalMove(text, at, false)),
        .word_forward => ta.collapse(ta.nextWord(at)),
        .word_backward => ta.collapse(ta.prevWord(at)),
        .delete_char => {
            if (at < text.len) ta.replaceRange(at, ta.nextChar(at), "", .other);
        },
        .kill_line => {
            const end = killEnd(text, at);
            killed.clearRetainingCapacity();
            killed.appendSlice(gpa, text[at..end]) catch return;
            ta.replaceRange(at, end, "", .other);
        },
        .yank => if (killed.items.len > 0) ta.insert(killed.items),
    }
}

/// Emacs's keys before the editor sees them, while it has the keyboard.
pub fn handle(c: *ui.Context, ta: *ui.TextArea, gpa: std.mem.Allocator, killed: *std.ArrayList(u8)) void {
    const sc = c.input.shortcut orelse return;
    const cmd = if (sc.ctrl or sc.cmd) ctrlCommand(sc.key) else if (sc.alt) altCommand(sc.key) else null;
    apply(ta, gpa, cmd orelse return, killed);
    c.input.shortcut = null;
    c.input.chars = "";
    c.input.ops = &.{};
    c.changed = true;
}

test "lines are found, and moves keep the column" {
    const s = "abc\nde\nfghi";
    try std.testing.expectEqual([2]usize{ 4, 6 }, lineBounds(s, 5));
    try std.testing.expectEqual([2]usize{ 7, 11 }, lineBounds(s, 11));
    try std.testing.expectEqual(@as(usize, 6), verticalMove(s, 2, true));
    try std.testing.expectEqual(@as(usize, 2), verticalMove(s, 9, false) - 4 + 0 + 0);
    try std.testing.expectEqual(@as(usize, 0), verticalMove(s, 0, false));
    try std.testing.expectEqual(@as(usize, 11), verticalMove(s, 11, true));
}

test "Ctrl+K takes the rest of the line, then the break" {
    const s = "ab\ncd";
    try std.testing.expectEqual(@as(usize, 2), killEnd(s, 0));
    try std.testing.expectEqual(@as(usize, 3), killEnd(s, 2));
    try std.testing.expectEqual(@as(usize, 5), killEnd(s, 5));
}
