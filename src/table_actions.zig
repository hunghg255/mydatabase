//! What a table tab does with its rows: the grid's overlay of pending
//! changes, the cell menu's actions, the keys (Delete, ⌘V, ⌘J, ⌘S, ⌘Z),
//! the bar of pending changes, and Save.
const std = @import("std");
const myzig = @import("myzig");
const ui = myzig.ui;
const driver = @import("driver.zig");
const grid_mod = @import("grid.zig");
const changes_mod = @import("changes.zig");
const formats = @import("formats.zig");
const edit = @import("table_edit.zig");
const TableTab = @import("table_tab.zig").TableTab;
const Val = changes_mod.Val;

pub fn overlay(t: *TableTab) grid_mod.Overlay {
    return .{
        .ctx = t,
        .extra_rows = t.changes.inserted.items.len,
        .cell = cellOf,
        .row_state = rowState,
        .is_key = isKey,
    };
}

fn cellOf(ctx: *anyopaque, row: usize, col: usize) ?driver.Cell {
    const t: *TableTab = @ptrCast(@alignCast(ctx));
    const v = t.changes.value(row, col) orelse return null;
    return switch (v) {
        .null => .{ .text = "NULL", .is_null = true },
        .default => .{ .text = "DEFAULT", .is_null = true },
        .text => |s| .{ .text = s },
    };
}

fn rowState(ctx: *anyopaque, row: usize) grid_mod.RowState {
    const t: *TableTab = @ptrCast(@alignCast(ctx));
    if (t.changes.isInserted(row)) return .inserted;
    if (t.changes.isDeleted(row)) return .deleted;
    return .normal;
}

fn isKey(ctx: *anyopaque, col: usize) bool {
    const t: *TableTab = @ptrCast(@alignCast(ctx));
    return t.foreignKey(col) != null;
}

/// The value a cell holds in the database (null for new rows).
fn original(t: *TableTab, row: usize, col: usize) ?Val {
    const rs = if (t.rs) |*r| r else return null;
    if (row >= rs.row_count) return null;
    const cell = rs.cell(row, col);
    return if (cell.is_null) .null else .{ .text = cell.text };
}

/// Sets a cell's pending value (never the row id's).
pub fn stage(t: *TableTab, row: usize, col: usize, v: Val) void {
    if (!t.editable()) return;
    if (t.rowIdColumn()) |rid| if (rid == col) return;
    if (t.changes.isDeleted(row)) return;
    t.changes.set(row, col, v, original(t, row, col));
}

/// Adds a new row (a copy of `from`'s values when given, without its row
/// id) and edits its first cell.
pub fn addRow(t: *TableTab, c: *ui.Context, from: ?usize) void {
    const rs = if (t.rs) |*r| r else return;
    const rid = t.rowIdColumn();
    var values: ?[]Val = null;
    if (from) |src| {
        const vals = c.alloc().alloc(Val, rs.columns.len) catch return;
        for (vals, 0..) |*v, col| {
            if (rid != null and rid.? == col) {
                v.* = .default;
                continue;
            }
            const cell = grid_mod.Grid.cellAt(rs, .{ .overlay = overlay(t) }, src, col);
            v.* = if (cell.is_null) (if (std.mem.eql(u8, cell.text, "DEFAULT")) .default else .null) else .{ .text = cell.text };
        }
        // The primary key is the database's to give.
        for (vals, 0..) |*v, col| if (t.isAutoKey(col)) {
            v.* = .default;
        };
        values = vals;
    }
    const row = t.changes.insert(values);
    // The first column the user gives: not the row id, not the key.
    var first: usize = 0;
    while (first < rs.columns.len and ((rid != null and rid.? == first) or t.isAutoKey(first))) first += 1;
    // New rows show first: scroll to the top, and edit the first cell.
    t.grid.state.reveal = 0;
    t.grid.state.selected = 0;
    if (first < rs.columns.len) t.grid.beginEdit(rs, .{ .overlay = overlay(t) }, row, first);
    c.changed = true;
}

pub fn onAction(t: *TableTab, c: *ui.Context, a: grid_mod.Action, opts: grid_mod.Options) void {
    const rs = if (t.rs) |*r| r else return;
    const cell = grid_mod.Grid.cellAt(rs, opts, a.row, a.col);
    const rid = t.rowIdColumn();
    switch (a.kind) {
        .copy_value => c.clipboard.write(c.clipboard.ctx, if (cell.is_null) "NULL" else cell.text),
        .copy_row => c.clipboard.write(c.clipboard.ctx, edit.rowAsTsv(c.alloc(), rs, a.row, rid)),
        .copy_insert => c.clipboard.write(c.clipboard.ctx, edit.rowAsInsert(c.alloc(), t.env.conn, t.name, rs, a.row, rid)),
        .filter_value => {
            if (rs.isMasked(a.col)) return t.env.info("This column is masked: its value can't be filtered on");
            const name = t.env.conn.quoteIdent(c.alloc(), rs.columns[a.col]) catch return;
            const cond = if (cell.is_null) c.print("{s} IS NULL", .{name}) else c.print("{s} = {s}", .{ name, edit.literal(c.alloc(), cell.text) });
            t.filters.setRaw(cond);
            t.applyFilter(cond);
        },
        .narrow => {
            if (rs.isMasked(a.col)) return t.env.info("This column is masked: its value can't be filtered on");
            const name = t.env.conn.quoteIdent(c.alloc(), rs.columns[a.col]) catch return;
            const cond = @import("filter_bar.zig").cellCondition(c.alloc(), name, a.narrow, cell) orelse return t.env.info("A NULL is neither greater nor less than anything");
            t.applyFilter(t.filters.narrow(c.alloc(), t, cond));
        },
        .edit => t.editor.startEdit(t.env.gpa, a.row, a.col, cell),
        .commit => stage(t, a.row, a.col, .{ .text = t.grid.edit_buf.text() }),
        .set_null => stage(t, a.row, a.col, .null),
        .set_empty => stage(t, a.row, a.col, .{ .text = "" }),
        .set_default => if (t.changes.isInserted(a.row)) stage(t, a.row, a.col, .default),
        .set_uuid => {
            var buf: [36]u8 = undefined;
            stage(t, a.row, a.col, .{ .text = c.alloc().dupe(u8, @import("grid_marks.zig").uuid4(t.env.io, &buf)) catch return });
        },
        .pick_key => if (t.foreignKey(a.col)) |fk| t.picker.open(t.env, fk.ref_table, fk.ref_column, a.row, a.col),
        .delete_row => deleteRows(t, c, a.row),
        .duplicate_row => addRow(t, c, a.row),
        .open_referenced => openReferenced(t, a.row, a.col, cell),
        .related_rows => t.related.open(a.row),
    }
}

fn deleteRows(t: *TableTab, c: *ui.Context, clicked: usize) void {
    if (!t.editable()) return;
    const rows = t.grid.chosenRows(c.alloc(), clicked);
    // New rows among them go at once, from the last so indexes hold.
    var news: std.ArrayList(usize) = .empty;
    if (t.changes.isInserted(clicked) and std.mem.indexOfScalar(usize, rows, clicked) == null) news.append(c.alloc(), clicked) catch {};
    for (rows) |r| t.changes.delete(r);
    std.mem.sort(usize, news.items, {}, std.sort.desc(usize));
    for (news.items) |r| t.changes.delete(r);
    c.changed = true;
}

fn openReferenced(t: *TableTab, row: usize, col: usize, cell: driver.Cell) void {
    _ = row;
    const fk = t.foreignKey(col) orelse return;
    if (t.rs) |*rs| if (rs.isMasked(col)) return t.env.info("This column is masked: its value can't find the row");
    var arena: std.heap.ArenaAllocator = .init(t.env.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const name = t.env.conn.quoteIdent(a, fk.ref_column) catch return;
    const where = if (cell.is_null) std.fmt.allocPrint(a, "{s} IS NULL", .{name}) catch return else std.fmt.allocPrint(a, "{s} = {s}", .{ name, edit.literal(a, cell.text) }) catch return;
    t.env.openTable(fk.ref_table, where);
}

/// The find bar's Replace and Replace All, as pending changes.
pub fn replaceFound(t: *TableTab, c: *ui.Context, opts: grid_mod.Options) void {
    const f = &t.grid.find;
    if (!f.replace_one and !f.replace_all) return;
    const all = f.replace_all;
    f.replace_one = false;
    f.replace_all = false;
    const rs = if (t.rs) |*r| r else return;
    if (!t.editable()) return;
    const needle = f.text.text();
    var done: usize = 0;
    const one = t.grid.cursorCell();
    for (t.grid.order.items) |row| {
        if (row >= rs.row_count or t.changes.isDeleted(row)) continue;
        for (0..rs.columns.len) |col| {
            if (t.rowIdColumn()) |rid| if (rid == col) continue;
            if (!all) if (one) |cur| {
                if (cur.row != row or cur.col != col) continue;
            };
            const cell = grid_mod.Grid.cellAt(rs, opts, row, col);
            if (!f.isMatch(cell)) continue;
            const text = @import("grid_find.zig").replaced(c.alloc(), cell.text, needle, f.with.text(), f.case) catch return;
            stage(t, row, col, .{ .text = text });
            done += 1;
        }
    }
    if (done == 0) return t.env.info("The cell under the cursor doesn't match: use the arrows to go to one");
    c.changed = true;
    t.env.info(c.print("{d} cell(s) changed; Save to keep them", .{done}));
}

/// Keys while the grid has the focus.
pub fn keys(t: *TableTab, c: *ui.Context, opts: grid_mod.Options) void {
    const cur = t.grid.cursorCell() orelse return;
    if (t.grid.editing != null) return;
    if (t.editable() and (c.shortcut(.{ .key = ui.Shortcut.delete }) or c.shortcut(.{ .key = ui.Shortcut.backspace }))) deleteRows(t, c, cur.row);
    if (c.shortcut(.{ .key = 'j', .cmd = true })) {
        const rs = if (t.rs) |*r| r else return;
        openReferenced(t, cur.row, cur.col, grid_mod.Grid.cellAt(rs, opts, cur.row, cur.col));
    }
    if (t.editable() and c.shortcut(.{ .key = 'v', .cmd = true })) paste(t, c, cur.row, cur.col);
    if (t.editable() and c.shortcut(.{ .key = 'd', .cmd = true })) addRow(t, c, cur.row);
}

/// Pastes tab-separated text: one value into the cell, or rows into new
/// rows from the cell's column on.
fn paste(t: *TableTab, c: *ui.Context, row: usize, col: usize) void {
    const text = (myzig.clipboard.readText(c.alloc()) catch null) orelse return;
    const trimmed = std.mem.trimEnd(u8, text, "\r\n");
    if (trimmed.len == 0) return;
    const lines = formats.parseCsv(c.alloc(), trimmed, '\t') catch return;
    if (lines.len == 1 and lines[0].len == 1) {
        stage(t, row, col, .{ .text = lines[0][0] });
        return;
    }
    const rs = if (t.rs) |*r| r else return;
    if (lines.len > 1000) _ = t.env.toasts.add(.{ .title = "Pasting the first 1000 rows" });
    for (lines[0..@min(lines.len, 1000)]) |fields| {
        const vals = c.alloc().alloc(Val, rs.columns.len) catch return;
        @memset(vals, .default);
        var target = col;
        for (fields) |f| {
            if (t.rowIdColumn()) |rid| if (target == rid) {
                target += 1;
            };
            if (target >= rs.columns.len) break;
            vals[target] = if (std.mem.eql(u8, f, "NULL")) .null else .{ .text = f };
            target += 1;
        }
        _ = t.changes.insert(vals);
        t.grid.state.reveal = 0;
    }
    c.changed = true;
}

/// ⌘S, ⌘Z and ⇧⌘Z for the tab.
pub fn shortcuts(t: *TableTab, c: *ui.Context) void {
    if (c.shortcut(.{ .key = 's', .cmd = true })) save(t);
    if (c.shortcut(.{ .key = 'z', .cmd = true, .shift = true })) t.changes.redo();
    if (c.shortcut(.{ .key = 'z', .cmd = true })) t.changes.undo();
}

/// The bar under the toolbar while changes wait.
pub fn changesBar(t: *TableTab, c: *ui.Context) void {
    const th = c.theme;
    ui.row(c, .{ .width = .fill, .padding = .xy(10, 5), .gap = 8, .align_items = .center, .background = th.warning.alpha(0.14) });
    defer ui.end(c);
    ui.icon(c, "pencil", .{ .size = 13, .color = th.warning });
    const ch = &t.changes;
    ui.textf(c, .{ .size = 12, .weight = .medium }, "{d} edited · {d} new · {d} deleted", .{ ch.edits.count(), ch.inserted.items.len, ch.deleted.count() });
    ui.spacer(c);
    if (ui.button(c, "Undo", .{ .size = 12, .variant = .ghost, .disabled = !ch.canUndo() }).clicked) ch.undo();
    if (ui.button(c, "Redo", .{ .size = 12, .variant = .ghost, .disabled = !ch.canRedo() }).clicked) ch.redo();
    if (ui.button(c, "Discard", .{ .size = 12 }).clicked) t.reload();
    if (ui.button(c, "Save", .{ .size = 12, .variant = .primary }).clicked) save(t);
}



/// Saves the changes, after a review when Safe Mode asks for one or many
/// rows go.
pub fn save(t: *TableTab) void {
    if (!t.changes.dirty() or t.loading()) return;
    var arena: std.heap.ArenaAllocator = .init(t.env.gpa);
    defer arena.deinit();
    const stmts = statements(t, arena.allocator()) orelse return;
    const review = t.env.saved.level() == .confirm_writes or
        (t.env.store.prefs.confirm_bulk_delete and t.changes.deleted.count() >= edit.bulk_delete);
    if (review) return t.editor.startReview(t.env.gpa, stmts);
    saveNow(t);
}

fn statements(t: *TableTab, a: std.mem.Allocator) ?[]const changes_mod.Statement {
    const rs = if (t.rs) |*r| r else return null;
    const key = t.key(a) orelse return null;
    return t.changes.statements(a, t.env.conn, t.name, rs, t.rowIdColumn(), key) catch {
        _ = t.env.toasts.add(.{ .title = "Couldn't build the statements", .kind = .@"error" });
        return null;
    };
}

/// Runs the changes in one transaction; on an error nothing is kept and
/// the changes stay pending.
pub fn saveNow(t: *TableTab) void {
    const env = t.env;
    t.stopCount();
    env.stopCounts();
    var arena: std.heap.ArenaAllocator = .init(env.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const stmts = statements(t, a) orelse return;
    if (!env.exec("BEGIN", &.{})) return env.fail("Couldn't start a transaction");
    for (stmts) |st| {
        var r = env.conn.run(env.gpa, st.sql, st.params) catch {
            const msg = a.dupe(u8, env.conn.lastError()) catch "";
            _ = env.exec("ROLLBACK", &.{});
            _ = env.toasts.add(.{ .title = "Save failed; nothing was changed", .description = msg, .kind = .@"error", .timeout = 10 });
            return;
        };
        r.deinit();
        env.store.record(.{ .sql = changes_mod.printable(a, st) catch st.sql, .connection = env.name, .at_ms = env.wallMs(), .ok = true });
    }
    if (!env.exec("COMMIT", &.{})) {
        _ = env.exec("ROLLBACK", &.{});
        return env.fail("Couldn't commit");
    }
    _ = env.toasts.add(.{ .title = std.fmt.allocPrint(a, "Saved {d} change(s)", .{stmts.len}) catch "Saved", .kind = .success });
    t.reload();
}
