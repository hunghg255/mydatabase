//! A table's structure: its columns, its indexes and the statement that
//! made it.
const std = @import("std");
const ui = @import("myzig").ui;
const driver = @import("driver.zig");
const Env = @import("env.zig").Env;
const StructEdit = @import("structure_edit.zig").Editor;

pub const Structure = struct {
    gpa: std.mem.Allocator,
    arena: std.heap.ArenaAllocator,
    loaded: bool = false,
    columns: []driver.ColumnInfo = &.{},
    indexes: []driver.IndexInfo = &.{},
    foreign: []driver.ForeignKey = &.{},
    foreign_table: ui.TableState = .{},
    ddl: ?ui.CodeEditor = null,
    columns_table: ui.TableState = .{},
    indexes_table: ui.TableState = .{},
    error_text: []const u8 = "",
    edit: StructEdit = .{},
    comments: []const driver.ColumnComment = &.{},
    /// Changes need a table that writes (not a view, not read-only).
    editable: bool = true,

    pub fn init(gpa: std.mem.Allocator) Structure {
        return .{ .gpa = gpa, .arena = .init(gpa) };
    }

    pub fn deinit(s: *Structure) void {
        if (s.ddl) |*d| d.deinit();
        s.edit.deinit(s.gpa);
        s.arena.deinit();
    }

    pub fn load(s: *Structure, env: *Env, table: []const u8) void {
        s.loaded = true;
        _ = s.arena.reset(.retain_capacity);
        const a = s.arena.allocator();
        s.error_text = "";
        s.columns = env.conn.columns(a, table) catch {
            s.error_text = a.dupe(u8, env.conn.lastError()) catch "";
            return;
        };
        s.indexes = env.conn.indexes(a, table) catch &.{};
        s.foreign = env.conn.foreignKeys(a, table) catch &.{};
        s.comments = env.conn.comments(a, table) catch &.{};
        const ddl = (env.conn.ddl(a, table) catch null) orelse "";
        if (s.ddl) |*d| d.deinit();
        s.ddl = .init(s.gpa, ddl, "table.sql");
        s.ddl.?.read_only = true;
        s.ddl.?.wrap = true;
    }

    pub fn view(s: *Structure, c: *ui.Context, env: *Env, table: []const u8) void {
        if (!s.loaded) s.load(env, table);
        const th = c.theme;
        ui.scroll(c, .{ .width = .fill, .grow = 1, .height = .fill, .padding = .all(16), .gap = 10 });
        defer ui.end(c);
        if (s.error_text.len > 0) {
            ui.text(c, s.error_text, .{ .color = th.danger, .wrap = true });
            return;
        }
        ui.row(c, .{ .width = .fill, .align_items = .center });
        ui.text(c, c.print("Columns ({d})", .{s.columns.len}), .{ .size = 14, .weight = .semibold });
        ui.spacer(c);
        const can = s.editable and env.saved.level() != .read_only;
        if (can) {
            if (ui.button(c, "Add Column", .{ .size = 12, .icon = "plus" }).clicked) s.edit.startAddColumn(env.conn.dialect);
            if (ui.button(c, "Add Index", .{ .size = 12, .icon = "list.bullet" }).clicked) s.edit.startIndex(table);
            if (ui.button(c, "Rename Table…", .{ .size = 12, .icon = "pencil" }).clicked) s.edit.startRename(table);
        }
        if (ui.button(c, "Reload", .{ .size = 12, .variant = .ghost, .icon = "arrow.clockwise" }).clicked) s.load(env, table);
        ui.end(c);

        const cols = [_]ui.TableColumn{
            .{ .title = "#", .width = 44, .alignment = .end },
            .{ .title = "Name", .width = 200 },
            .{ .title = "Type", .width = 150 },
            .{ .title = "Nullable", .width = 90 },
            .{ .title = "Default", .width = 150 },
            .{ .title = "Key", .width = 50 },
            .{ .title = "Comment", .width = 0 },
            .{ .title = "", .width = 76, .hidden = !can },
        };
        const h: f32 = @as(f32, @floatFromInt(@min(s.columns.len, 14))) * 26 + 30;
        var t = ui.table(c, &s.columns_table, &cols, s.columns.len, .{ .height = .{ .px = h }, .row_height = 26 });
        while (t.next()) |row| {
            const col = s.columns[row];
            while (t.cell()) |i| switch (i) {
                0 => ui.text(c, c.print("{d}", .{row + 1}), .{ .size = 12, .color = th.muted }),
                1 => ui.text(c, col.name, .{ .size = 13, .weight = .medium, .color = t.textColor() }),
                2 => ui.text(c, if (col.type_name.len > 0) col.type_name else "—", .{ .size = 12, .mono = true, .color = th.accent }),
                3 => ui.text(c, if (col.not_null) "NOT NULL" else "NULL", .{ .size = 12, .color = th.muted }),
                4 => ui.text(c, col.default orelse "", .{ .size = 12, .mono = true, .color = t.textColor() }),
                5 => if (col.primary_key) ui.badge(c, "PK", th.warning),
                6 => ui.text(c, driver.commentOf(s.comments, col.name), .{ .size = 12, .color = th.muted }),
                else => {
                    if (ui.button(c, "", .{ .icon = "pencil", .size = 11, .variant = .ghost }).clicked) s.edit.startEditColumn(row, col);
                    if (ui.button(c, "", .{ .icon = "trash", .size = 11, .variant = .ghost }).clicked) s.edit.startDrop(.column, col.name);
                },
            };
        }
        _ = t.end();

        ui.text(c, c.print("Indexes ({d})", .{s.indexes.len}), .{ .size = 14, .weight = .semibold });
        if (s.indexes.len == 0) {
            ui.text(c, "No indexes.", .{ .size = 12, .color = th.muted });
        } else {
            const icols = [_]ui.TableColumn{
                .{ .title = "Name", .width = 260 },
                .{ .title = "Columns", .width = 0 },
                .{ .title = "Unique", .width = 70 },
                .{ .title = "", .width = 44, .hidden = !can },
            };
            const ih: f32 = @as(f32, @floatFromInt(@min(s.indexes.len, 8))) * 26 + 30;
            var it = ui.table(c, &s.indexes_table, &icols, s.indexes.len, .{ .height = .{ .px = ih }, .row_height = 26 });
            while (it.next()) |row| {
                const ix = s.indexes[row];
                while (it.cell()) |i| switch (i) {
                    0 => ui.text(c, ix.name, .{ .size = 12, .mono = true, .color = it.textColor() }),
                    1 => ui.text(c, ix.columns, .{ .size = 12, .color = it.textColor() }),
                    2 => ui.text(c, if (ix.unique) "yes" else "", .{ .size = 12, .color = it.textColor() }),
                    else => if (!std.mem.startsWith(u8, ix.name, "sqlite_autoindex")) {
                        if (ui.button(c, "", .{ .icon = "trash", .size = 11, .variant = .ghost }).clicked) s.edit.startDrop(.index, ix.name);
                    },
                };
            }
            _ = it.end();
        }

        ui.text(c, c.print("Foreign keys ({d})", .{s.foreign.len}), .{ .size = 14, .weight = .semibold });
        if (s.foreign.len == 0) {
            ui.text(c, "No foreign keys.", .{ .size = 12, .color = th.muted });
        } else {
            const fcols = [_]ui.TableColumn{
                .{ .title = "Column", .width = 220 },
                .{ .title = "References", .width = 0 },
                .{ .title = "", .width = 90 },
            };
            const fh: f32 = @as(f32, @floatFromInt(@min(s.foreign.len, 8))) * 26 + 30;
            var ft = ui.table(c, &s.foreign_table, &fcols, s.foreign.len, .{ .height = .{ .px = fh }, .row_height = 26 });
            var open_ref: ?[]const u8 = null;
            while (ft.next()) |row| {
                const fk = s.foreign[row];
                while (ft.cell()) |i| switch (i) {
                    0 => ui.text(c, fk.column, .{ .size = 12, .mono = true, .color = ft.textColor() }),
                    1 => ui.text(c, c.print("{s}({s})", .{ fk.ref_table, fk.ref_column }), .{ .size = 12, .mono = true, .color = th.accent }),
                    else => if (ui.button(c, "Open", .{ .size = 11, .variant = .ghost }).clicked) {
                        open_ref = fk.ref_table;
                    },
                };
            }
            _ = ft.end();
            if (open_ref) |name| env.openTable(name, "");
        }

        ui.text(c, "Definition", .{ .size = 14, .weight = .semibold });
        if (s.ddl) |*d| {
            ui.column(c, .{ .width = .fill, .height = .{ .px = 220 }, .border = th.border, .radius = 6, .clip = true });
            _ = ui.codeEditor(c, d, .{ .size = 12 });
            ui.end(c);
        }
        if (s.edit.dialogs(c, env, table, s.columns, s.indexes, s.foreign)) {
            // A rename: the tab follows; read it again either way.
            s.loaded = false;
        }
    }
};
