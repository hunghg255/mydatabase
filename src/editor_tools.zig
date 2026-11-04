//! What a query tab's editor adds to the code editor: completion in a
//! popover at the caret (↑↓ to choose, ↵ or ⇥ to take, ⎋ to close),
//! Format SQL (⇧⌘F), Toggle Comment (⌘/), files (⌘O, ⌘S, ⇧⌘S) and saving
//! the query by name.
const std = @import("std");
const myzig = @import("myzig");
const ui = myzig.ui;
const driver = @import("driver.zig");
const completion = @import("completion.zig");
const sqlformat = @import("sqlformat.zig");
const Env = @import("env.zig").Env;

const max_items = 10;

pub const Tools = struct {
    popup: ui.OverlayState = .{},
    arena: std.heap.ArenaAllocator,
    items: []completion.Item = &.{},
    chosen: usize = 0,
    /// The caret as the editor drew it, in window points.
    caret: ?ui.Rect = null,
    /// The file the tab was opened from or saved to.
    path: std.ArrayList(u8) = .empty,
    name_dialog: ui.OverlayState = .{},
    query_name: ui.TextBuffer = .{},

    pub fn init(gpa: std.mem.Allocator) Tools {
        return .{ .arena = .init(gpa) };
    }

    pub fn deinit(t: *Tools, gpa: std.mem.Allocator) void {
        t.arena.deinit();
        t.path.deinit(gpa);
    }

    fn close(t: *Tools) void {
        t.popup.close();
        t.items = &.{};
    }

    /// Before the editor: the popover's keys, taken from it.
    pub fn keys(t: *Tools, c: *ui.Context, code: *ui.CodeEditor) void {
        if (!t.popup.open or t.items.len == 0) return;
        const k = c.input.key orelse return;
        switch (k) {
            .up => t.chosen = if (t.chosen == 0) t.items.len - 1 else t.chosen - 1,
            .down => t.chosen = (t.chosen + 1) % t.items.len,
            .enter, .tab => t.accept(code, t.chosen),
            .escape => t.close(),
            else => return,
        }
        c.input.key = null;
        c.input.shortcut = null;
        // The editor would also act on the commands these keys make.
        var kept: std.ArrayList(ui.TextOp) = .empty;
        for (c.input.ops) |op| {
            if (op == .command) switch (op.command) {
                .move_up, .move_down, .insert_newline, .insert_tab, .cancel => continue,
                else => {},
            };
            kept.append(c.alloc(), op) catch return;
        }
        c.input.ops = kept.items;
        c.changed = true;
    }

    fn accept(t: *Tools, code: *ui.CodeEditor, i: usize) void {
        if (i >= t.items.len) return;
        const ta = &code.area;
        var scratch: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
        defer scratch.deinit();
        const text = ta.text(scratch.allocator());
        const w = completion.wordAt(text, ta.sel.caret);
        ta.replaceRange(w.start, ta.sel.caret, t.items[i].text(), .other);
        t.close();
    }

    /// After the editor: the suggestions for what was typed, and the
    /// popover.
    pub fn after(t: *Tools, c: *ui.Context, code: *ui.CodeEditor, changed: bool, env: *Env) void {
        if (c.focused_text) |ft| if (ft.id == code.area.id) {
            t.caret = ft.caret_rect;
        };
        const typed = c.input.chars;
        const named = typed.len > 0 and (std.ascii.isAlphanumeric(typed[typed.len - 1]) or typed[typed.len - 1] == '_' or typed[typed.len - 1] == '.');
        if (!env.saved.kind.sql()) return;
        if (changed and (named or t.popup.open)) {
            t.suggest(code, env);
        } else if (changed and !named) t.close();
        t.draw(c, code);
    }

    fn suggest(t: *Tools, code: *ui.CodeEditor, env: *Env) void {
        _ = t.arena.reset(.retain_capacity);
        const a = t.arena.allocator();
        const ta = &code.area;
        const text = ta.text(a);
        const w = completion.wordAt(text, ta.sel.caret);
        if (w.prefix.len == 0 and w.qualifier.len == 0) return t.close();
        // The statement around the caret names the tables.
        const ranges = @import("sqlsplit.zig").split(a, text) catch return;
        const stmt = if (@import("sqlsplit.zig").at(ranges, ta.sel.caret)) |r| text[r.start..@max(r.end, @min(ta.sel.caret, text.len))] else text;
        const found = completion.items(a, stmt, w, env.tables, .{ .ctx = env, .of = Env.columnsOfOpaque }, max_items) catch return;
        if (found.len == 0) return t.close();
        // One that is exactly the word adds nothing.
        if (found.len == 1 and std.ascii.eqlIgnoreCase(found[0].text(), w.prefix)) return t.close();
        t.items = found;
        t.chosen = 0;
        t.popup.show();
    }

    fn draw(t: *Tools, c: *ui.Context, code: *ui.CodeEditor) void {
        if (!t.popup.open or t.items.len == 0) return;
        const rect = t.caret orelse return;
        const th = c.theme;
        const anchor: ui.Interaction = .{ .id = code.area.id, .rect = rect, .hovered = false, .pressed = false, .clicked = false, .focused = false };
        const p = ui.popover(c, &t.popup, anchor, .{ .width = .{ .px = 340 }, .padding = .all(4), .gap_children = 0, .gap = 2 }) orelse {
            t.items = &.{};
            return;
        };
        defer p.end();
        var take: ?usize = null;
        for (t.items, 0..) |item, i| {
            ui.keyed(c, i);
            const row = ui.pressable(c, .{
                .direction = .row,
                .width = .fill,
                .padding = .xy(8, 4),
                .gap = 8,
                .radius = 5,
                .align_items = .center,
                .background = if (i == t.chosen) th.accent.alpha(0.18) else null,
            }, th.surface_hover);
            ui.icon(c, switch (item.kind) {
                .keyword => "textformat",
                .table => "square.grid.3x3",
                .view => "doc.text",
                .column => "list.bullet",
                .snippet => "wand.and.stars",
            }, .{ .size = 12, .color = switch (item.kind) {
                .column => th.success,
                .table, .view => th.accent,
                .snippet => th.warning,
                .keyword => th.muted,
            } });
            ui.text(c, item.label, .{ .size = 12, .mono = true });
            ui.spacer(c);
            if (item.detail.len > 0) ui.text(c, item.detail, .{ .size = 11, .color = th.muted });
            ui.end(c);
            if (row.clicked) take = i;
        }
        if (take) |i| {
            t.accept(code, i);
            c.focus = code.area.id;
            c.changed = true;
        }
    }

    /// Formats the selection, or the whole text.
    pub fn formatSql(_: *Tools, code: *ui.CodeEditor, gpa: std.mem.Allocator) void {
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const ta = &code.area;
        const text = ta.text(a);
        const lo = ta.sel.lo();
        const hi = @min(ta.sel.hi(), text.len);
        const whole = lo == hi;
        const src = if (whole) text else text[lo..hi];
        const out = sqlformat.format(a, src) catch return;
        if (whole) ta.replaceRange(0, text.len, out, .other) else ta.replaceRange(lo, hi, out, .other);
    }

    /// Comments the selected lines (or the caret's) out, or back in.
    pub fn toggleComment(_: *Tools, code: *ui.CodeEditor, gpa: std.mem.Allocator) void {
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const ta = &code.area;
        const first = ta.doc.lineOf(ta.sel.lo());
        const last = ta.doc.lineOf(ta.sel.hi());
        const start = ta.doc.lineStart(first);
        const end = ta.doc.lineEnd(last);
        const lines = ta.doc.slice(a, start, end);
        const out = sqlformat.toggleComment(a, lines) catch return;
        ta.replaceRange(start, end, out, .other);
    }

    pub fn fileName(t: *const Tools) ?[]const u8 {
        if (t.path.items.len == 0) return null;
        return std.fs.path.basename(t.path.items);
    }

    /// Writes the text to the tab's file, asking for one the first time
    /// (or always, with `as`).
    pub fn saveFile(t: *Tools, code: *ui.CodeEditor, env: *Env, as: bool) void {
        var arena: std.heap.ArenaAllocator = .init(env.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        if (as or t.path.items.len == 0) {
            const path = (myzig.dialog.save(a, .{ .title = "Save SQL", .name = t.fileName() orelse "query.sql", .extensions = &.{"sql"} }) catch null) orelse return;
            t.path.clearRetainingCapacity();
            t.path.appendSlice(env.gpa, path) catch return;
        }
        const text = code.area.text(a);
        std.Io.Dir.cwd().writeFile(env.io, .{ .sub_path = t.path.items, .data = text }) catch |e| {
            _ = env.toasts.add(.{ .title = "Couldn't save the file", .description = @errorName(e), .kind = .@"error" });
            return;
        };
        _ = env.toasts.add(.{ .title = "Saved", .description = t.path.items, .kind = .success });
    }

    /// The dialog that names the query to keep.
    pub fn nameDialog(t: *Tools, c: *ui.Context, code: *ui.CodeEditor, env: *Env) void {
        const d = ui.dialog(c, &t.name_dialog, .{ .width = .{ .px = 380 } }) orelse return;
        defer d.end();
        ui.text(c, "Save Query", .{ .size = 15, .weight = .bold });
        ui.textf(c, .{ .size = 12, .color = c.theme.muted }, "Kept for “{s}”, under Saved in the history tab.", .{env.name});
        const f = ui.textField(c, &t.query_name, .{ .width = .fill, .placeholder = "Monthly revenue", .label = "Name" });
        ui.row(c, .{ .gap = 8, .justify = .end, .width = .fill });
        defer ui.end(c);
        if (ui.button(c, "Cancel", .{}).clicked) t.name_dialog.close();
        if ((ui.button(c, "Save", .{ .variant = .primary }).clicked or f.submitted) and t.query_name.text().len > 0) {
            env.store.saveQuery(.{ .name = t.query_name.text(), .sql = code.area.text(c.alloc()), .connection = env.name });
            env.info("Query saved");
            t.name_dialog.close();
        }
    }
};
