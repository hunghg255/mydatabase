//! Changing a table's structure from its Structure tab (and making new
//! tables from the sidebar): dialogs for a column, an index, a table's
//! name and a new table, each building statements that are reviewed
//! before they run.
const std = @import("std");
const ui = @import("myzig").ui;
const driver = @import("driver.zig");
const ddl = @import("ddl.zig");
const Env = @import("env.zig").Env;

const max_new_columns = 24;
const max_index_columns = 64;

const NewColumn = struct {
    name: ui.TextBuffer = .{},
    type_name: ui.TextBuffer = .{},
    primary_key: bool = false,
    not_null: bool = false,
    default: ui.TextBuffer = .{},
};

pub const Editor = struct {
    // A column: added, or changed.
    column_dialog: ui.OverlayState = .{},
    editing: ?usize = null,
    col_name: ui.TextBuffer = .{},
    col_type: ui.TextBuffer = .{},
    col_not_null: bool = false,
    col_unique: bool = false,
    col_default: ui.TextBuffer = .{},
    // An index.
    index_dialog: ui.OverlayState = .{},
    index_name: ui.TextBuffer = .{},
    index_cols: [max_index_columns]bool = @splat(false),
    index_unique: bool = false,
    // The table's name.
    rename_dialog: ui.OverlayState = .{},
    new_name: ui.TextBuffer = .{},
    // A new table.
    table_dialog: ui.OverlayState = .{},
    table_name: ui.TextBuffer = .{},
    new_cols: [max_new_columns]NewColumn = @splat(.{}),
    new_count: usize = 0,
    // Dropping.
    drop_alert: ui.OverlayState = .{},
    drop_what: enum { column, index } = .column,
    drop_name: ui.TextBuffer = .{},
    // The review of what will run.
    review: ui.OverlayState = .{},
    stmts: std.ArrayList([]u8) = .empty,
    rebuilds: bool = false,
    /// The name a rename proposed, and once it ran, the table's new name
    /// (for its tab to follow).
    proposed_name: std.ArrayList(u8) = .empty,
    renamed_to: std.ArrayList(u8) = .empty,

    /// A dialog's first field takes the keyboard as it opens.
    want_focus: bool = false,
    /// The type a further column of a new table starts with.
    text_type: []const u8 = "TEXT",

    /// Asks again until the field has it: a dialog drops the focus in the
    /// frame it opens.
    fn focusFirst(e: *Editor, c: *ui.Context, id: u64, focused: bool) void {
        if (!e.want_focus) return;
        if (focused) {
            e.want_focus = false;
            return;
        }
        c.focus = id;
        c.changed = true;
    }

    pub fn deinit(e: *Editor, gpa: std.mem.Allocator) void {
        e.clearStatements(gpa);
        e.stmts.deinit(gpa);
        e.proposed_name.deinit(gpa);
        e.renamed_to.deinit(gpa);
    }

    fn clearStatements(e: *Editor, gpa: std.mem.Allocator) void {
        for (e.stmts.items) |s| gpa.free(s);
        e.stmts.clearRetainingCapacity();
    }

    pub fn startAddColumn(e: *Editor, d: driver.Dialect) void {
        e.editing = null;
        e.col_name.set("");
        e.col_type.set(ddl.startTypes(d).text);
        e.col_not_null = false;
        e.col_unique = false;
        e.col_default.set("");
        e.want_focus = true;
        e.column_dialog.show();
    }

    pub fn startEditColumn(e: *Editor, i: usize, c: driver.ColumnInfo) void {
        e.editing = i;
        e.col_name.set(c.name);
        e.col_type.set(c.type_name);
        e.col_not_null = c.not_null;
        e.col_unique = false;
        e.col_default.set(c.default orelse "");
        e.want_focus = true;
        e.column_dialog.show();
    }

    pub fn startDrop(e: *Editor, what: @TypeOf(e.drop_what), name: []const u8) void {
        e.drop_what = what;
        e.drop_name.set(name);
        e.drop_alert.show();
    }

    pub fn startIndex(e: *Editor, table: []const u8) void {
        var buf: [128]u8 = undefined;
        e.index_name.set(std.fmt.bufPrint(&buf, "{s}_idx", .{table}) catch "new_idx");
        e.index_cols = @splat(false);
        e.index_unique = false;
        e.want_focus = true;
        e.index_dialog.show();
    }

    pub fn startRename(e: *Editor, table: []const u8) void {
        e.new_name.set(table);
        e.want_focus = true;
        e.rename_dialog.show();
    }

    pub fn startCreate(e: *Editor, d: driver.Dialect) void {
        const types = ddl.startTypes(d);
        e.text_type = types.text;
        e.table_name.set("");
        e.new_cols = @splat(.{});
        e.new_cols[0].name.set("id");
        e.new_cols[0].type_name.set(types.integer);
        e.new_cols[0].primary_key = true;
        e.new_cols[1].name.set("name");
        e.new_cols[1].type_name.set(types.text);
        e.new_cols[2].name.set("created_at");
        e.new_cols[2].type_name.set(types.time);
        e.new_cols[2].default.set("CURRENT_TIMESTAMP");
        e.new_count = 3;
        e.want_focus = true;
        e.table_dialog.show();
    }

    fn propose(e: *Editor, gpa: std.mem.Allocator, stmts: []const []const u8, rebuilds: bool) void {
        e.clearStatements(gpa);
        e.proposed_name.clearRetainingCapacity();
        for (stmts) |s| e.stmts.append(gpa, gpa.dupe(u8, s) catch return) catch return;
        e.rebuilds = rebuilds;
        e.review.show();
    }

    fn columnDef(e: *Editor) ddl.ColumnDef {
        return .{
            .name = std.mem.trim(u8, e.col_name.text(), " "),
            .type_name = std.mem.trim(u8, e.col_type.text(), " "),
            .not_null = e.col_not_null,
            .unique = e.col_unique,
            .default = std.mem.trim(u8, e.col_default.text(), " "),
        };
    }

    /// The dialogs of `table` (`cols`, `indexes`, `fks` as the Structure
    /// tab read them); true once statements ran (read it again).
    pub fn dialogs(e: *Editor, c: *ui.Context, env: *Env, table: []const u8, cols: []const driver.ColumnInfo, indexes: []const driver.IndexInfo, fks: []const driver.ForeignKey) bool {
        const a = c.alloc();
        const conn = env.conn;
        if (ui.dialog(c, &e.column_dialog, .{ .width = .{ .px = 440 } })) |d| {
            defer d.end();
            ui.text(c, if (e.editing == null) "Add Column" else "Edit Column", .{ .size = 15, .weight = .bold });
            var form = ui.form(c, .{});
            inline for (.{ .{ "Name", "col_name" }, .{ "Type", "col_type" }, .{ "Default", "col_default" } }) |f| {
                const fld = form.field(f[0], .{});
                const id = c.peekId(null);
                const fr = ui.textField(c, &@field(e, f[1]), .{ .width = .{ .px = 300 }, .label = f[0], .placeholder = if (std.mem.eql(u8, f[1], "col_default")) "e.g. 'pending', 0, CURRENT_TIMESTAMP" else "" });
                if (comptime std.mem.eql(u8, f[1], "col_name")) e.focusFirst(c, id, fr.focused);
                fld.end();
            }
            form.end();
            _ = ui.checkbox(c, "NOT NULL", &e.col_not_null);
            if (e.editing == null) _ = ui.checkbox(c, "UNIQUE", &e.col_unique);
            if (e.editing != null) ui.text(c, if (env.saved.kind == .sqlite) "Changing the type, NOT NULL or the default rebuilds the table, keeping its rows." else if (conn.dialect.ddl == .oracle) "Changes run as ALTER TABLE, and Oracle commits each one on its own." else if (conn.dialect.ddl == .mysql) "Changes run as one ALTER TABLE, which keeps AUTO_INCREMENT, ON UPDATE, the comment and the character set." else "Changes run as ALTER TABLE in one transaction.", .{ .size = 11, .color = c.theme.muted, .wrap = true });
            ui.row(c, .{ .gap = 8, .justify = .end, .width = .fill });
            defer ui.end(c);
            if (ui.button(c, "Cancel", .{}).clicked) e.column_dialog.close();
            if (ui.button(c, "Review…", .{ .variant = .primary, .disabled = e.columnDef().name.len == 0 }).clicked) {
                e.column_dialog.close();
                const def = e.columnDef();
                if (e.editing) |i| {
                    if (i >= cols.len) return false;
                    const old = cols[i];
                    const same_shape = std.mem.eql(u8, old.type_name, def.type_name) and old.not_null == def.not_null and
                        std.mem.eql(u8, old.default orelse "", def.default);
                    if (same_shape) {
                        if (!std.mem.eql(u8, old.name, def.name)) e.propose(env.gpa, &.{ddl.renameColumn(a, conn, table, old.name, def.name) catch return false}, false);
                    } else if (old.generated) {
                        env.info("This column is computed: change it with SQL in a query tab");
                    } else if (env.saved.kind != .sqlite) {
                        e.propose(env.gpa, ddl.alterColumn(a, conn, table, old, def) catch return false, false);
                    } else {
                        var new = def;
                        new.primary_key = old.primary_key;
                        var idx_sql: std.ArrayList([]const u8) = .empty;
                        for (indexes) |ix| if (indexSql(a, env, ix.name)) |s| idx_sql.append(a, s) catch {};
                        const stmts = ddl.rebuild(a, conn, table, cols, i, new, fks, idx_sql.items) catch return false;
                        e.propose(env.gpa, stmts, true);
                    }
                } else e.propose(env.gpa, &.{ddl.addColumn(a, conn, table, def) catch return false}, false);
            }
        }
        if (ui.dialog(c, &e.index_dialog, .{ .width = .{ .px = 420 } })) |d| {
            defer d.end();
            ui.text(c, "Add Index", .{ .size = 15, .weight = .bold });
            const iid = c.peekId(null);
            const ir = ui.textField(c, &e.index_name, .{ .width = .fill, .label = "Name" });
            e.focusFirst(c, iid, ir.focused);
            ui.text(c, "Columns, in order:", .{ .size = 12, .color = c.theme.muted });
            ui.scroll(c, .{ .width = .fill, .max_height = 220, .gap = 2 });
            for (cols[0..@min(cols.len, max_index_columns)], 0..) |col, i| {
                ui.keyed(c, i);
                _ = ui.checkbox(c, col.name, &e.index_cols[i]);
            }
            ui.end(c);
            _ = ui.checkbox(c, "Unique", &e.index_unique);
            ui.row(c, .{ .gap = 8, .justify = .end, .width = .fill });
            defer ui.end(c);
            if (ui.button(c, "Cancel", .{}).clicked) e.index_dialog.close();
            if (ui.button(c, "Review…", .{ .variant = .primary }).clicked) {
                var names: std.ArrayList([]const u8) = .empty;
                for (cols[0..@min(cols.len, max_index_columns)], 0..) |col, i| if (e.index_cols[i]) names.append(a, col.name) catch {};
                if (names.items.len > 0) {
                    e.index_dialog.close();
                    e.propose(env.gpa, &.{ddl.createIndex(a, conn, table, e.index_name.text(), names.items, e.index_unique) catch return false}, false);
                }
            }
        }
        if (ui.dialog(c, &e.rename_dialog, .{ .width = .{ .px = 380 } })) |d| {
            defer d.end();
            ui.text(c, "Rename Table", .{ .size = 15, .weight = .bold });
            const rid = c.peekId(null);
            const f = ui.textField(c, &e.new_name, .{ .width = .fill, .label = "Name" });
            e.focusFirst(c, rid, f.focused);
            ui.row(c, .{ .gap = 8, .justify = .end, .width = .fill });
            defer ui.end(c);
            if (ui.button(c, "Cancel", .{}).clicked) e.rename_dialog.close();
            if ((ui.button(c, "Review…", .{ .variant = .primary }).clicked or f.submitted) and e.new_name.text().len > 0) {
                e.rename_dialog.close();
                e.propose(env.gpa, &.{ddl.renameTable(a, conn, table, e.new_name.text()) catch return false}, false);
                e.proposed_name.appendSlice(env.gpa, ddl.newName(a, conn, e.new_name.text()) catch e.new_name.text()) catch {};
            }
        }
        if (e.newTableDialog(c, env)) {}
        switch (ui.alertDialog(c, &e.drop_alert, c.print("Drop “{s}”?", .{e.drop_name.text()}), if (e.drop_what == .column) "The column and its values will be deleted." else "The index will be deleted; the rows stay.", &.{ "Cancel", "Review…" })) {
            .chosen => |b| if (b == 1) {
                const s = if (e.drop_what == .column) ddl.dropColumn(a, conn, table, e.drop_name.text()) else ddl.dropIndex(a, conn, table, e.drop_name.text());
                e.propose(env.gpa, &.{s catch return false}, false);
            },
            else => {},
        }
        return e.reviewDialog(c, env);
    }

    /// The dialog of a new table; it proposes its CREATE TABLE.
    pub fn newTableDialog(e: *Editor, c: *ui.Context, env: *Env) bool {
        const th = c.theme;
        const d = ui.dialog(c, &e.table_dialog, .{ .width = .{ .px = 640 } }) orelse return false;
        defer d.end();
        ui.text(c, "New Table", .{ .size = 15, .weight = .bold });
        const tid = c.peekId(null);
        const tr = ui.textField(c, &e.table_name, .{ .width = .fill, .label = "Table name", .placeholder = "Table name" });
        e.focusFirst(c, tid, tr.focused);
        ui.row(c, .{ .width = .fill, .gap = 8 });
        inline for (.{ .{ "Name", 160 }, .{ "Type", 120 }, .{ "Key", 40 }, .{ "Not null", 60 }, .{ "Default", 0 } }) |h| {
            ui.column(c, .{ .width = if (h[1] > 0) .{ .px = h[1] } else .fill });
            ui.text(c, h[0], .{ .size = 11, .weight = .semibold, .color = th.muted });
            ui.end(c);
        }
        ui.end(c);
        var remove: ?usize = null;
        ui.scroll(c, .{ .width = .fill, .max_height = 300, .gap = 4 });
        for (e.new_cols[0..e.new_count], 0..) |*col, i| {
            ui.keyed(c, i);
            ui.row(c, .{ .width = .fill, .gap = 8, .align_items = .center });
            _ = ui.textField(c, &col.name, .{ .width = .{ .px = 160 }, .size = 13, .label = "Column name" });
            _ = ui.textField(c, &col.type_name, .{ .width = .{ .px = 120 }, .size = 13, .label = "Type" });
            ui.column(c, .{ .width = .{ .px = 40 } });
            _ = ui.checkbox(c, "", &col.primary_key);
            ui.end(c);
            ui.column(c, .{ .width = .{ .px = 60 } });
            _ = ui.checkbox(c, "", &col.not_null);
            ui.end(c);
            _ = ui.textField(c, &col.default, .{ .width = .fill, .size = 13, .label = "Default" });
            if (ui.button(c, "", .{ .icon = "xmark", .size = 11, .variant = .ghost }).clicked) remove = i;
            ui.end(c);
        }
        ui.end(c);
        if (remove) |i| {
            for (i..e.new_count - 1) |j| e.new_cols[j] = e.new_cols[j + 1];
            e.new_count -= 1;
            e.new_cols[e.new_count] = .{};
        }
        ui.row(c, .{ .gap = 8, .width = .fill, .align_items = .center });
        defer ui.end(c);
        if (e.new_count < max_new_columns and ui.button(c, "Add Column", .{ .size = 12, .icon = "plus", .variant = .ghost }).clicked) {
            e.new_cols[e.new_count] = .{};
            e.new_cols[e.new_count].type_name.set(e.text_type);
            e.new_count += 1;
        }
        ui.spacer(c);
        if (ui.button(c, "Cancel", .{}).clicked) e.table_dialog.close();
        if (ui.button(c, "Review…", .{ .variant = .primary, .disabled = e.table_name.text().len == 0 }).clicked) {
            var defs: std.ArrayList(ddl.ColumnDef) = .empty;
            for (e.new_cols[0..e.new_count]) |*col| {
                const name = std.mem.trim(u8, col.name.text(), " ");
                if (name.len == 0) continue;
                defs.append(c.alloc(), .{ .name = name, .type_name = std.mem.trim(u8, col.type_name.text(), " "), .primary_key = col.primary_key, .not_null = col.not_null, .default = std.mem.trim(u8, col.default.text(), " ") }) catch {};
            }
            if (defs.items.len > 0) {
                e.table_dialog.close();
                e.propose(env.gpa, &.{ddl.createTable(c.alloc(), env.conn, e.table_name.text(), defs.items, &.{}) catch return false}, false);
            }
        }
        return false;
    }

    /// The review; true once the statements ran.
    pub fn reviewDialog(e: *Editor, c: *ui.Context, env: *Env) bool {
        const th = c.theme;
        const d = ui.dialog(c, &e.review, .{ .width = .{ .px = 620 }, .dismissible = false }) orelse return false;
        defer d.end();
        ui.text(c, "Review the change", .{ .size = 15, .weight = .bold });
        if (e.rebuilds) ui.text(c, "SQLite can't change this column in place: the table is made again with its rows, indexes and foreign keys, in one transaction. CHECK constraints and triggers on it are not carried over.", .{ .size = 12, .color = th.warning, .wrap = true });
        if (env.conn.dialect.ddl == .oracle and e.stmts.items.len > 1) ui.text(c, "Oracle commits each statement on its own: if one fails, the ones before it stay.", .{ .size = 12, .color = th.warning, .wrap = true });
        ui.scroll(c, .{ .width = .fill, .max_height = 300, .padding = .all(10), .gap = 4, .background = th.surface, .radius = 6, .border = th.border });
        for (e.stmts.items) |s| ui.text(c, c.print("{s};", .{s}), .{ .size = 12, .mono = true, .wrap = true });
        ui.end(c);
        ui.row(c, .{ .gap = 8, .justify = .end, .width = .fill });
        defer ui.end(c);
        if (ui.button(c, "Cancel", .{}).clicked) e.review.close();
        if (ui.button(c, "Run", .{ .variant = .primary, .disabled = env.saved.level() == .read_only }).clicked) {
            e.review.close();
            return e.run(env);
        }
        return false;
    }

    fn run(e: *Editor, env: *Env) bool {
        env.stopCounts();
        var in_tx = false;
        for (e.stmts.items) |s| {
            if (std.ascii.eqlIgnoreCase(s, "BEGIN")) in_tx = true;
            if (std.ascii.eqlIgnoreCase(s, "COMMIT")) in_tx = false;
            if (!env.exec(s, &.{})) {
                const msg = env.gpa.dupe(u8, env.conn.lastError()) catch "";
                defer env.gpa.free(msg);
                if (in_tx) _ = env.exec("ROLLBACK", &.{});
                if (env.saved.kind == .sqlite) _ = env.exec("PRAGMA foreign_keys = ON", &.{});
                _ = env.toasts.add(.{ .title = if (env.conn.dialect.ddl == .oracle) "The change failed at this statement" else "The change failed; nothing was kept", .description = msg, .kind = .@"error", .timeout = 10 });
                return false;
            }
        }
        env.schema_dirty = true;
        env.info("Structure changed");
        if (e.proposed_name.items.len > 0) {
            e.renamed_to.clearRetainingCapacity();
            e.renamed_to.appendSlice(env.gpa, e.proposed_name.items) catch {};
        }
        return true;
    }
};

/// An index's CREATE statement, as SQLite keeps it (null for the ones a
/// constraint makes).
fn indexSql(a: std.mem.Allocator, env: *Env, name: []const u8) ?[]const u8 {
    var r = env.conn.run(env.gpa, "SELECT sql FROM sqlite_schema WHERE type = 'index' AND name = ? AND sql IS NOT NULL", &.{.{ .text = name }}) catch return null;
    defer r.deinit();
    if (r.row_count == 0) return null;
    return a.dupe(u8, r.cell(0, 0).text) catch null;
}
