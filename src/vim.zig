//! Vim keys for the SQL editor (off by default, in Preferences): normal,
//! insert and visual modes over the code editor's text area. Motions
//! h j k l w b e 0 ^ $ gg G with counts; operators d y c with a motion
//! or doubled (dd yy cc); x X D C J r p P u (Ctrl+R redo); i a I A o O;
//! v for a visual selection; and a command line (`:w`, `:q`, `:wq`, `:42`).
const std = @import("std");
const ui = @import("myzig").ui;
const textarea = struct {
    fn isWordByte(b: u8) bool {
        return std.ascii.isAlphanumeric(b) or b == '_' or b >= 0x80;
    }
};

pub const Mode = enum { normal, insert, visual, command };

/// What a key asks of the tab beyond the text.
pub const Command = enum { none, write, quit, write_quit, run };

pub const Vim = struct {
    mode: Mode = .normal,
    /// A count typed before a command (0: none).
    count: usize = 0,
    /// An operator waiting for its motion: d, y, c; or g, r.
    pending: u8 = 0,
    /// The unnamed register, and whether it holds whole lines.
    register: std.ArrayList(u8) = .empty,
    linewise: bool = false,
    /// Visual mode's other end.
    anchor: usize = 0,
    /// The command line being typed after `:`.
    line: [64]u8 = undefined,
    line_len: usize = 0,

    pub fn deinit(v: *Vim, gpa: std.mem.Allocator) void {
        v.register.deinit(gpa);
    }

    pub fn commandLine(v: *const Vim) []const u8 {
        return v.line[0..v.line_len];
    }

    pub fn label(v: *const Vim) []const u8 {
        return switch (v.mode) {
            .normal => if (v.pending != 0) "NORMAL (pending)" else "NORMAL",
            .insert => "INSERT",
            .visual => "VISUAL",
            .command => "COMMAND",
        };
    }

    fn times(v: *Vim) usize {
        const n = if (v.count == 0) 1 else v.count;
        v.count = 0;
        return @min(n, 10_000);
    }

    // Motions: where the caret goes from `at`.
    fn lineOf(ta: *const ui.TextArea, at: usize) usize {
        return ta.doc.lineOf(at);
    }

    fn lineStart(ta: *const ui.TextArea, at: usize) usize {
        return ta.doc.lineStart(lineOf(ta, at));
    }

    fn lineEnd(ta: *const ui.TextArea, at: usize) usize {
        return ta.doc.lineEnd(lineOf(ta, at));
    }

    fn firstNonBlank(ta: *const ui.TextArea, at: usize) usize {
        var i = lineStart(ta, at);
        const e = lineEnd(ta, at);
        while (i < e and (ta.doc.byteAt(i) == ' ' or ta.doc.byteAt(i) == '\t')) i += 1;
        return i;
    }

    /// The same column on line `line` (or its end).
    fn onLine(ta: *const ui.TextArea, at: usize, line: usize) usize {
        const col = at - lineStart(ta, at);
        const s = ta.doc.lineStart(line);
        const e = ta.doc.lineEnd(line);
        return @min(s + col, e);
    }

    fn motion(v: *Vim, ta: *const ui.TextArea, ch: u21, at: usize, n: usize) ?usize {
        _ = v;
        var p = at;
        const lines = ta.doc.lineCount();
        switch (ch) {
            'h', ui.Shortcut.left => for (0..n) |_| {
                if (p > lineStart(ta, p)) p = ta.prevChar(p);
            },
            'l', ui.Shortcut.right => for (0..n) |_| {
                if (p < lineEnd(ta, p)) p = ta.nextChar(p);
            },
            'j', ui.Shortcut.down => p = onLine(ta, p, @min(lineOf(ta, p) + n, lines -| 1)),
            'k', ui.Shortcut.up => p = onLine(ta, p, lineOf(ta, p) -| n),
            'w' => for (0..n) |_| {
                // The start of the next word: past this one, then the blanks.
                if (p < ta.len() and textarea.isWordByte(ta.doc.byteAt(p))) p = ta.nextWord(p) else if (p < ta.len() and !std.ascii.isWhitespace(ta.doc.byteAt(p))) p = ta.nextChar(p);
                while (p < ta.len() and std.ascii.isWhitespace(ta.doc.byteAt(p))) p += 1;
            },
            'b' => for (0..n) |_| {
                p = ta.prevWord(p);
            },
            'e' => for (0..n) |_| {
                // On the word's last character.
                var q = ta.nextChar(p);
                while (q < ta.len() and std.ascii.isWhitespace(ta.doc.byteAt(q))) q += 1;
                const end = ta.wordAt(q)[1];
                p = if (end > q) ta.prevChar(end) else q;
            },
            '0' => p = lineStart(ta, p),
            '^' => p = firstNonBlank(ta, p),
            // On the last character, as normal mode's caret is on one.
            '$' => p = if (lineEnd(ta, p) > lineStart(ta, p)) ta.prevChar(lineEnd(ta, p)) else lineStart(ta, p),
            'G' => p = ta.doc.lineStart(if (n > 1) @min(n - 1, lines -| 1) else lines -| 1),
            else => return null,
        }
        return p;
    }

    /// Handles a typed character or key in normal, visual or command mode;
    /// false when it isn't Vim's (insert mode, or a key it leaves alone).
    pub fn key(v: *Vim, gpa: std.mem.Allocator, ta: *ui.TextArea, ch: u21, cmd: *Command) bool {
        switch (v.mode) {
            .insert => {
                if (ch == ui.Shortcut.escape) {
                    v.mode = .normal;
                    if (ta.sel.caret > lineStart(ta, ta.sel.caret)) ta.collapse(ta.prevChar(ta.sel.caret));
                    return true;
                }
                return false;
            },
            .command => {
                if (ch == ui.Shortcut.escape) {
                    v.mode = .normal;
                } else if (ch == ui.Shortcut.enter) {
                    cmd.* = v.runLine(ta);
                    v.mode = .normal;
                    v.line_len = 0;
                } else if (ch == ui.Shortcut.backspace) {
                    if (v.line_len == 0) v.mode = .normal else v.line_len -= 1;
                } else if (ch < 128 and v.line_len < v.line.len) {
                    v.line[v.line_len] = @intCast(ch);
                    v.line_len += 1;
                }
                return true;
            },
            .normal, .visual => return v.normalKey(gpa, ta, ch, cmd),
        }
    }

    fn runLine(v: *Vim, ta: *ui.TextArea) Command {
        const l = std.mem.trim(u8, v.commandLine(), " ");
        if (std.mem.eql(u8, l, "w")) return .write;
        if (std.mem.eql(u8, l, "q") or std.mem.eql(u8, l, "q!")) return .quit;
        if (std.mem.eql(u8, l, "wq") or std.mem.eql(u8, l, "x")) return .write_quit;
        if (std.mem.eql(u8, l, "run") or std.mem.eql(u8, l, "r")) return .run;
        if (std.fmt.parseInt(usize, l, 10)) |n| {
            const lines = ta.doc.lineCount();
            ta.collapse(ta.doc.lineStart(@min(n -| 1, lines -| 1)));
        } else |_| {}
        return .none;
    }

    fn yank(v: *Vim, gpa: std.mem.Allocator, ta: *const ui.TextArea, a: usize, b: usize, linewise: bool) void {
        v.register.clearRetainingCapacity();
        const s = ta.doc.slice(gpa, a, b);
        defer gpa.free(s);
        v.register.appendSlice(gpa, s) catch {};
        v.linewise = linewise;
    }

    /// The range of `n` whole lines from the caret's, with their newline.
    fn linesRange(ta: *const ui.TextArea, at: usize, n: usize) [2]usize {
        const first = lineOf(ta, at);
        const last = @min(first + n - 1, ta.doc.lineCount() -| 1);
        const a = ta.doc.lineStart(first);
        var b = ta.doc.lineEnd(last);
        if (b < ta.len()) b += 1;
        return .{ a, b };
    }

    fn operate(v: *Vim, gpa: std.mem.Allocator, ta: *ui.TextArea, op: u8, a: usize, b: usize, linewise: bool) void {
        const lo = @min(a, b);
        const hi = @max(a, b);
        v.yank(gpa, ta, lo, hi, linewise);
        switch (op) {
            'y' => ta.collapse(lo),
            'd' => ta.replaceRange(lo, hi, "", .other),
            'c' => {
                // A changed line keeps its newline.
                const end = if (linewise and hi > lo and ta.doc.byteAt(hi - 1) == '\n') hi - 1 else hi;
                ta.replaceRange(lo, end, "", .other);
                v.mode = .insert;
            },
            else => {},
        }
    }

    fn normalKey(v: *Vim, gpa: std.mem.Allocator, ta: *ui.TextArea, ch: u21, cmd: *Command) bool {
        const at = ta.sel.caret;
        if (ch == ui.Shortcut.escape) {
            v.pending = 0;
            v.count = 0;
            if (v.mode == .visual) {
                v.mode = .normal;
                ta.collapse(at);
            }
            return true;
        }
        // r<c>: replace the character under the caret.
        if (v.pending == 'r') {
            v.pending = 0;
            if (ch < 128 and at < lineEnd(ta, at)) {
                var buf = [1]u8{@intCast(ch)};
                ta.replaceRange(at, ta.nextChar(at), &buf, .other);
                ta.collapse(at);
            }
            return true;
        }
        if (ch >= '1' and ch <= '9' or (ch == '0' and v.count > 0)) {
            v.count = v.count * 10 + (ch - '0');
            return true;
        }
        if (v.pending == 'g') {
            v.pending = 0;
            if (ch == 'g') v.moveTo(ta, ta.doc.lineStart(if (v.count > 0) @min(v.count - 1, ta.doc.lineCount() -| 1) else 0));
            v.count = 0;
            return true;
        }
        const op = v.pending;
        if (op == 'd' or op == 'y' or op == 'c') {
            v.pending = 0;
            const n = v.times();
            if (ch == op) {
                const r = linesRange(ta, at, n);
                v.operate(gpa, ta, op, r[0], r[1], true);
                return true;
            }
            const to = v.motion(ta, if (ch == 'w' and op == 'c') 'e' else ch, at, n) orelse return true;
            const linewise = ch == 'j' or ch == 'k' or ch == 'G';
            if (linewise) {
                const a = linesRange(ta, @min(at, to), 1)[0];
                const b = linesRange(ta, @max(at, to), 1)[1];
                v.operate(gpa, ta, op, a, b, true);
            } else v.operate(gpa, ta, op, at, if (ch == 'e' or ch == '$' or (ch == 'w' and op == 'c')) ta.nextChar(to) else to, false);
            return true;
        }
        const n = v.times();
        if (v.motion(ta, ch, at, n)) |to| {
            v.moveTo(ta, to);
            return true;
        }
        if (v.mode == .visual) switch (ch) {
            'd', 'x', 'y', 'c' => {
                const lo = @min(v.anchor, at);
                const hi = ta.nextChar(@max(v.anchor, at));
                v.mode = .normal;
                v.operate(gpa, ta, if (ch == 'x') 'd' else @intCast(ch), lo, hi, false);
                return true;
            },
            else => {},
        };
        switch (ch) {
            'i' => v.mode = .insert,
            'a' => {
                if (at < lineEnd(ta, at)) ta.collapse(ta.nextChar(at));
                v.mode = .insert;
            },
            'I' => {
                ta.collapse(firstNonBlank(ta, at));
                v.mode = .insert;
            },
            'A' => {
                ta.collapse(lineEnd(ta, at));
                v.mode = .insert;
            },
            'o' => {
                const e = lineEnd(ta, at);
                ta.replaceRange(e, e, "\n", .other);
                v.mode = .insert;
            },
            'O' => {
                const s = lineStart(ta, at);
                ta.replaceRange(s, s, "\n", .other);
                ta.collapse(s);
                v.mode = .insert;
            },
            'v' => {
                v.mode = .visual;
                v.anchor = at;
            },
            'x' => {
                const e = @min(lineEnd(ta, at), blk: {
                    var p = at;
                    for (0..n) |_| p = ta.nextChar(p);
                    break :blk p;
                });
                if (e > at) v.operate(gpa, ta, 'd', at, e, false);
            },
            'X' => {
                var p = at;
                for (0..n) |_| if (p > lineStart(ta, p)) {
                    p = ta.prevChar(p);
                };
                if (p < at) v.operate(gpa, ta, 'd', p, at, false);
            },
            'D' => v.operate(gpa, ta, 'd', at, lineEnd(ta, at), false),
            'C' => v.operate(gpa, ta, 'c', at, lineEnd(ta, at), false),
            'J' => {
                const e = lineEnd(ta, at);
                if (e < ta.len()) {
                    var b = e + 1;
                    while (b < ta.len() and (ta.doc.byteAt(b) == ' ' or ta.doc.byteAt(b) == '\t')) b += 1;
                    ta.replaceRange(e, b, " ", .other);
                    ta.collapse(e);
                }
            },
            'p', 'P' => v.put(ta, ch == 'p', at),
            'u' => for (0..n) |_| ta.undo(),
            'd', 'y', 'c', 'g', 'r' => v.pending = @intCast(ch),
            ':' => {
                v.mode = .command;
                v.line_len = 0;
            },
            ui.Shortcut.enter => cmd.* = .none,
            else => return ch < 128, // other letters do nothing in normal mode
        }
        return true;
    }

    fn put(v: *Vim, ta: *ui.TextArea, after: bool, at: usize) void {
        if (v.register.items.len == 0) return;
        const text = v.register.items;
        if (v.linewise) {
            var p = if (after) linesRange(ta, at, 1)[1] else lineStart(ta, at);
            // At the last line without a newline, start one.
            if (after and p == ta.len() and (p == 0 or ta.doc.byteAt(p - 1) != '\n')) {
                ta.replaceRange(p, p, "\n", .other);
                p += 1;
            }
            ta.replaceRange(p, p, text, .other);
            ta.collapse(p);
        } else {
            const p = if (after and at < lineEnd(ta, at)) ta.nextChar(at) else at;
            ta.replaceRange(p, p, text, .other);
            ta.collapse(p + text.len -| 1);
        }
    }

    fn moveTo(v: *Vim, ta: *ui.TextArea, to: usize) void {
        if (v.mode == .visual) ta.select(v.anchor, to) else ta.collapse(to);
    }

    /// Ctrl+R: redo.
    pub fn redo(_: *Vim, ta: *ui.TextArea) void {
        ta.redo();
    }
};

fn feed(v: *Vim, ta: *ui.TextArea, keys: []const u8) Command {
    var cmd: Command = .none;
    for (keys) |ch| {
        if (v.mode == .insert and ch != 0x1b) {
            var buf = [1]u8{ch};
            ta.insert(&buf);
            continue;
        }
        _ = v.key(std.testing.allocator, ta, if (ch == 0x1b) ui.Shortcut.escape else if (ch == '\n') ui.Shortcut.enter else ch, &cmd);
    }
    return cmd;
}

test "motions, operators and put" {
    const gpa = std.testing.allocator;
    var ta: ui.TextArea = .init(gpa, "select id\nfrom users\nwhere 1");
    defer ta.deinit();
    var v: Vim = .{};
    defer v.deinit(gpa);
    _ = feed(&v, &ta, "jdd");
    {
        const t = ta.text(gpa);
        defer gpa.free(t);
        try std.testing.expectEqualStrings("select id\nwhere 1", t);
    }
    _ = feed(&v, &ta, "P");
    {
        const t = ta.text(gpa);
        defer gpa.free(t);
        try std.testing.expectEqualStrings("select id\nfrom users\nwhere 1", t);
    }
    _ = feed(&v, &ta, "ggdw");
    {
        const t = ta.text(gpa);
        defer gpa.free(t);
        try std.testing.expectEqualStrings("id\nfrom users\nwhere 1", t);
    }
    _ = feed(&v, &ta, "A,name\x1bu");
    {
        const t = ta.text(gpa);
        defer gpa.free(t);
        try std.testing.expectEqualStrings("id\nfrom users\nwhere 1", t);
    }
    _ = feed(&v, &ta, "Gcwtrue\x1b");
    {
        const t = ta.text(gpa);
        defer gpa.free(t);
        try std.testing.expectEqualStrings("id\nfrom users\ntrue 1", t);
    }
    try std.testing.expectEqual(Command.write_quit, feed(&v, &ta, ":wq\n"));
}

test "counts and x" {
    const gpa = std.testing.allocator;
    var ta: ui.TextArea = .init(gpa, "abcdef");
    defer ta.deinit();
    var v: Vim = .{};
    defer v.deinit(gpa);
    _ = feed(&v, &ta, "3x$x");
    const t = ta.text(gpa);
    defer gpa.free(t);
    try std.testing.expectEqualStrings("de", t);
}
