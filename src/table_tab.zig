//! A table's tab: its rows a page at a time, filtered by a WHERE clause,
//! sorted by a header's column (ORDER BY), edited in place with pending
//! changes saved in one transaction (`table_actions.zig`); or its
//! structure (`structure_view.zig`).
const std = @import("std");
const ui = @import("myzig").ui;
const driver = @import("driver.zig");
const Env = @import("env.zig").Env;
const Grid = @import("grid.zig").Grid;
const grid_mod = @import("grid.zig");
const edit = @import("table_edit.zig");
const actions = @import("table_actions.zig");
const Changes = @import("changes.zig").Changes;
const Structure = @import("structure_view.zig").Structure;
const Exporter = @import("export_view.zig").Exporter;
const FilterBar = @import("filter_bar.zig").FilterBar;
const Related = @import("related_rows.zig").Related;
const marks = @import("grid_marks.zig");
const Highlights = @import("highlight_view.zig").Dialog;
const Picker = @import("fk_picker.zig").Picker;

pub const row_id_column = "__rowid";

/// What `TableTab.total` is: the count, the statistics' guess, or the rows
/// seen so far plus one when more may follow.
pub const CountKind = enum { exact, estimate, unknown };

/// What a page of `rows` from `offset` says about a total not counted: a page
/// that isn't full ends the table, and a full one may have rows after it.
fn totalAfterPage(kind: CountKind, total: usize, offset: usize, rows: usize, page_size: usize) struct { kind: CountKind, total: usize } {
    const seen = offset + rows;
    if (rows < page_size) return .{ .kind = .exact, .total = seen };
    return switch (kind) {
        .exact => .{ .kind = .exact, .total = @max(total, seen) },
        else => .{ .kind = kind, .total = @max(total, seen + 1) },
    };
}

test "a page corrects a total that wasn't counted" {
    const one = totalAfterPage(.unknown, 0, 0, 200, 200);
    try std.testing.expectEqual(CountKind.unknown, one.kind);
    try std.testing.expectEqual(@as(usize, 201), one.total);
    const low = totalAfterPage(.estimate, 100, 200, 200, 200);
    try std.testing.expectEqual(CountKind.estimate, low.kind);
    try std.testing.expectEqual(@as(usize, 401), low.total);
    const high = totalAfterPage(.estimate, 1_000_000, 0, 200, 200);
    try std.testing.expectEqual(@as(usize, 1_000_000), high.total);
    const end = totalAfterPage(.estimate, 1_000_000, 400, 17, 200);
    try std.testing.expectEqual(CountKind.exact, end.kind);
    try std.testing.expectEqual(@as(usize, 417), end.total);
}

pub const TableTab = struct {
    env: *Env,
    name: []u8,
    kind: driver.ObjectKind,
    mode: enum { data, structure } = .data,
    grid: Grid,
    rs: ?driver.ResultSet = null,
    loaded: bool = false,
    page: usize = 1,
    page_size: usize = 50,
    total: usize = 0,
    /// How far `total` can be trusted (engines that count slowly).
    count_kind: CountKind = .unknown,
    /// The next read counts the rows, for `Dialect.counts_slowly`.
    count_wanted: bool = false,
    /// `Dialect.key_first` was applied to `has_row_id`.
    row_id_settled: bool = false,
    filters: FilterBar = .{},
    /// The WHERE the rows were read with.
    applied: std.ArrayList(u8) = .empty,
    /// Rows are named by SQLite's rowid, so they can be edited.
    has_row_id: bool = true,
    error_text: std.ArrayList(u8) = .empty,
    editor: edit.Editor = .{},
    changes: Changes,
    structure: Structure,
    page_menu: ui.SelectState = .{},
    page_choice: usize = 0,
    exporter: Exporter = .{},
    /// The table's foreign keys, by column (read with the first page).
    keys: std.heap.ArenaAllocator,
    foreign: []driver.ForeignKey = &.{},
    /// The table's columns as the engine describes them.
    info: []driver.ColumnInfo = &.{},
    /// What the columns' comments say.
    comments: []driver.ColumnComment = &.{},
    /// The keys, the columns and the comments were read.
    described: bool = false,
    related: Related = .{},
    /// The kept column layout was applied to this shape of result.
    layout_applied: bool = false,
    columns_menu: ui.OverlayState = .{},
    pinned: bool = false,
    /// Shown from one click in the sidebar: the next such click replaces it.
    preview: bool = false,
    highlights: Highlights = .{},
    picker: Picker,
    /// What the view was before a move that waits for the leave question.
    before: ?struct { page: usize, sort: ?ui.TableSort, filter: bool } = null,

    pub fn create(env: *Env, name: []const u8, kind: driver.ObjectKind) *TableTab {
        const t = env.gpa.create(TableTab) catch @panic("OOM");
        t.* = .{
            .env = env,
            .name = env.gpa.dupe(u8, name) catch @panic("OOM"),
            .kind = kind,
            .grid = .init(env.gpa),
            .structure = .init(env.gpa),
            .changes = .init(env.gpa),
            .keys = .init(env.gpa),
            .picker = .init(env.gpa),
            .has_row_id = kind == .table and env.conn.dialect.row_id != null,
        };
        t.page_size = env.store.prefs.rows_per_page;
        for (page_sizes, 0..) |n, i| if (n == t.page_size) {
            t.page_choice = i;
        };
        return t;
    }

    pub fn destroy(t: *TableTab) void {
        const gpa = t.env.gpa;
        t.exporter.deinit(gpa);
        if (t.rs) |*rs| rs.deinit();
        t.grid.deinit();
        t.applied.deinit(gpa);
        t.error_text.deinit(gpa);
        t.structure.deinit();
        t.editor.deinit(gpa);
        t.changes.deinit();
        t.keys.deinit();
        t.related.deinit();
        t.picker.deinit();
        gpa.free(t.name);
        gpa.destroy(t);
    }

    pub const page_sizes = [_]usize{ 50, 100, 200, 500, 1000, 5000 };
    const page_labels = [_][]const u8{ "50 rows", "100 rows", "200 rows", "500 rows", "1000 rows", "5000 rows" };

    /// Opens with a WHERE filter (a referenced row).
    pub fn setFilter(t: *TableTab, where: []const u8) void {
        t.filters.setRaw(where);
        t.applied.clearRetainingCapacity();
        t.applied.appendSlice(t.env.gpa, where) catch {};
        t.page = 1;
        t.loaded = false;
        t.count_kind = .unknown;
    }

    /// Reads the page again, as the filter, the sort and the page say;
    /// pending changes are dropped.
    pub fn reload(t: *TableTab) void {
        const gpa = t.env.gpa;
        t.loaded = true;
        t.error_text.clearRetainingCapacity();
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const conn = t.env.conn;
        const table = conn.quoteIdent(a, t.name) catch return;
        const where = std.mem.trim(u8, t.applied.items, " \t\r\n");
        if (!t.described) {
            t.described = true;
            _ = t.keys.reset(.retain_capacity);
            t.foreign = conn.foreignKeys(t.keys.allocator(), t.name) catch &.{};
            t.info = conn.columns(t.keys.allocator(), t.name) catch &.{};
            t.comments = conn.comments(t.keys.allocator(), t.name) catch &.{};
        }
        if (conn.dialect.key_first and !t.row_id_settled) {
            t.row_id_settled = true;
            for (t.info) |info| if (info.primary_key) {
                t.has_row_id = false;
            };
        }

        const slow = conn.dialect.counts_slowly and !t.count_wanted;
        t.count_wanted = false;
        if (slow) {
            if (t.count_kind != .exact) {
                const estimate = if (where.len == 0) conn.estimateRows(t.name) else null;
                t.total = estimate orelse 0;
                t.count_kind = if (estimate != null) .estimate else .unknown;
            }
        } else {
            // The count first, which also checks the filter.
            const count_sql = if (where.len > 0)
                std.fmt.allocPrint(a, "SELECT count(*) AS mydb_count__ FROM {s} WHERE {s}", .{ table, where }) catch return
            else
                std.fmt.allocPrint(a, "SELECT count(*) AS mydb_count__ FROM {s}", .{table}) catch return;
            if (conn.run(gpa, count_sql, &.{})) |res| {
                var r = res;
                defer r.deinit();
                t.total = if (r.row_count > 0) std.fmt.parseInt(usize, r.cell(0, 0).text, 10) catch 0 else 0;
                t.count_kind = .exact;
            } else |_| {
                t.setError(conn.lastError());
                return;
            }
        }
        if (t.count_kind == .exact) t.page = std.math.clamp(t.page, 1, t.pageCount());

        var sql: std.ArrayList(u8) = .empty;
        sql.appendSlice(a, driver.selectFrom(a, conn.dialect, table, t.has_row_id, row_id_column) catch return) catch return;
        if (where.len > 0) sql.print(a, " WHERE {s}", .{where}) catch return;
        const by = t.orderBy(a);
        if (by) |o| sql.print(a, " ORDER BY {s}", .{o}) catch return;
        const offset = (t.page - 1) * t.page_size;
        switch (conn.dialect.paging) {
            .limit => sql.print(a, " LIMIT {d} OFFSET {d}", .{ t.page_size, offset }) catch return,
            .offset_fetch, .fetch_first => {
                if (by == null and conn.dialect.paging == .offset_fetch) sql.appendSlice(a, " ORDER BY (SELECT NULL)") catch return;
                sql.print(a, " OFFSET {d} ROWS FETCH NEXT {d} ROWS ONLY", .{ offset, t.page_size }) catch return;
            },
            .rownum => {},
        }
        const page_sql = if (conn.dialect.paging == .rownum) driver.pageByRownum(a, sql.items, offset, t.page_size) catch return else sql.items;

        const t0 = t.env.now();
        var res = conn.run(gpa, page_sql, &.{}) catch {
            // A view, or a table WITHOUT ROWID: read it without row ids. A bad
            // filter fails that way too, and says nothing about the row ids.
            if (t.has_row_id) {
                t.has_row_id = false;
                t.reload();
                if (t.error_text.items.len > 0) t.has_row_id = true;
                return;
            }
            t.setError(conn.lastError());
            return;
        };
        res.elapsed_ms = t.env.since(t0);
        if (conn.dialect.counts_slowly) {
            // Past the end, as a high estimate lets a page be: count, and clamp.
            if (res.row_count == 0 and offset > 0 and slow) {
                res.deinit();
                t.count_wanted = true;
                return t.reload();
            }
            const known = totalAfterPage(t.count_kind, t.total, offset, res.row_count, t.page_size);
            t.total = known.total;
            t.count_kind = known.kind;
        }
        if (t.rs) |*old| old.deinit();
        t.rs = res;
        t.changes.reset(res.row_count, res.columns.len);
        t.grid.editing = null;
    }

    /// The ORDER BY of the header's sort, if any.
    fn orderBy(t: *TableTab, a: std.mem.Allocator) ?[]const u8 {
        const s = t.grid.state.sort orelse return null;
        const rs = if (t.rs) |*r| r else return null;
        const col = grid_mod.Grid.columnOf(s.column) orelse return null;
        if (col >= rs.columns.len) return null;
        const conn = t.env.conn;
        var out: std.ArrayList(u8) = .empty;
        out.print(a, "{s} {s}", .{ conn.quoteIdent(a, rs.columns[col]) catch return null, if (s.descending) "DESC" else "ASC" }) catch return null;
        for (t.grid.then_sort.items) |k| {
            if (k.column == 0 or k.column > rs.columns.len or k.column == s.column) continue;
            out.print(a, ", {s} {s}", .{ conn.quoteIdent(a, rs.columns[k.column - 1]) catch return null, if (k.descending) "DESC" else "ASC" }) catch return null;
        }
        return out.items;
    }

    /// Rows can change: a table whose rows have a name (a row id, or a
    /// primary key in the result), on a connection that writes.
    pub fn editable(t: *const TableTab) bool {
        if (t.kind != .table or t.env.saved.level() == .read_only) return false;
        // ClickHouse changes rows by mutations, not UPDATE: read-only here.
        if (t.env.saved.kind == .clickhouse) return false;
        // A mask can't be written back, or find its row.
        if (t.rs) |*rs| if (rs.anyMasked()) return false;
        if (t.has_row_id) return true;
        var arena_buf: [2048]u8 = undefined;
        var fba: std.heap.FixedBufferAllocator = .init(&arena_buf);
        return t.key(fba.allocator()) != null;
    }

    /// What names the page's rows: the row id, or every column of the
    /// primary key (all of them in the result).
    pub fn key(t: *const TableTab, a: std.mem.Allocator) ?@import("changes.zig").Key {
        const rs = if (t.rs) |*r| r else return null;
        const conn = t.env.conn;
        if (t.has_row_id) if (rs.columnIndex(row_id_column)) |col| {
            const cols = a.dupe(usize, &.{col}) catch return null;
            const exprs = a.dupe([]const u8, &.{conn.dialect.row_id.?}) catch return null;
            return .{ .exprs = exprs, .cols = cols, .cast = conn.dialect.row_id_cast, .integer = conn.dialect.row_id_cast.len == 0 and !conn.dialect.row_id_text };
        };
        var exprs: std.ArrayList([]const u8) = .empty;
        var cols: std.ArrayList(usize) = .empty;
        for (t.info) |info| if (info.primary_key) {
            const col = rs.columnIndex(info.name) orelse return null;
            exprs.append(a, conn.quoteIdent(a, info.name) catch return null) catch return null;
            cols.append(a, col) catch return null;
        };
        if (cols.items.len == 0) return null;
        return .{ .exprs = exprs.items, .cols = cols.items };
    }

    pub fn columnName(t: *const TableTab, col: usize) []const u8 {
        const rs = if (t.rs) |*r| r else return "";
        return if (col < rs.columns.len) rs.columns[col] else "";
    }

    pub fn rowIdColumn(t: *const TableTab) ?usize {
        if (!t.has_row_id) return null;
        const rs = if (t.rs) |*r| r else return null;
        return rs.columnIndex(row_id_column);
    }

    fn setError(t: *TableTab, msg: []const u8) void {
        t.error_text.clearRetainingCapacity();
        t.error_text.appendSlice(t.env.gpa, msg) catch {};
    }

    /// Counts the rows under the filter, which can take a while.
    fn countNow(t: *TableTab) void {
        t.count_wanted = true;
        t.moved(t.page, t.grid.state.sort);
    }

    fn pageCount(t: *const TableTab) usize {
        return @max(1, std.math.divCeil(usize, t.total, t.page_size) catch 1);
    }

    /// Applies the filter bar's WHERE.
    pub fn applyFilter(t: *TableTab, where: []const u8) void {
        t.applied.clearRetainingCapacity();
        t.applied.appendSlice(t.env.gpa, where) catch {};
        t.page = 1;
        t.grid.state.selected = null;
        t.count_kind = .unknown;
        t.reload();
    }

    /// A move to another page, sort or filter: with changes pending, asks
    /// first (`leave`).
    fn moved(t: *TableTab, page: usize, sort: ?ui.TableSort) void {
        if (!t.changes.dirty()) return t.reload();
        t.before = .{ .page = page, .sort = sort, .filter = false };
        t.editor.leave_alert.show();
    }

    /// The answer to the leave question.
    pub fn leave(t: *TableTab, discard: bool) void {
        const before = t.before orelse return;
        t.before = null;
        if (discard) return t.reload();
        t.page = before.page;
        t.grid.state.sort = before.sort;
    }

    pub fn view(t: *TableTab, c: *ui.Context) void {
        if (!t.loaded) t.reload();
        const th = c.theme;
        ui.column(c, .{ .width = .fill, .height = .fill });
        defer ui.end(c);

        // The bar: the mode, the filters, refresh, the changes.
        ui.row(c, .{ .width = .fill, .padding = .xy(10, 6), .gap = 8, .align_items = .center, .background = th.surface });
        var mode: usize = @intFromEnum(t.mode);
        if (ui.segmented(c, &.{ "Data", "Structure" }, &mode)) {
            t.mode = @enumFromInt(mode);
            c.changed = true;
        }
        if (t.mode == .data) {
            if (t.filters.bar(c, t)) |where| t.applyFilter(where);
            if (ui.button(c, "", .{ .size = 12, .icon = "arrow.clockwise", .variant = .ghost }).clicked) {
                t.count_kind = .unknown;
                t.moved(t.page, t.grid.state.sort);
            }
            if (t.rs != null and ui.button(c, "Export", .{ .size = 12, .icon = "arrow.up" }).clicked) t.exporter.show();
            const cols_btn = ui.button(c, "Columns", .{ .size = 12, .icon = "list.bullet", .variant = .ghost });
            if (cols_btn.clicked) t.columns_menu.toggle();
            t.columnsPopover(c, cols_btn);
            if (t.editable() and ui.button(c, "Add Row", .{ .size = 12, .icon = "plus" }).clicked) actions.addRow(t, c, null);
        } else ui.spacer(c);
        ui.end(c);
        if (t.mode == .data) t.filters.rows(c, t);
        if (t.mode == .data and t.changes.dirty()) actions.changesBar(t, c);
        ui.divider(c);

        t.structure.editable = t.kind == .table;
        switch (t.mode) {
            .structure => {
                t.structure.view(c, t.env, t.name);
                const renamed = &t.structure.edit.renamed_to;
                if (renamed.items.len > 0) {
                    t.env.gpa.free(t.name);
                    t.name = t.env.gpa.dupe(u8, renamed.items) catch @panic("OOM");
                    renamed.clearRetainingCapacity();
                    t.described = false;
                    t.related.incoming = null;
                    t.loaded = false;
                    t.structure.loaded = false;
                }
                if (!t.structure.loaded) {
                    t.loaded = false;
                    t.described = false;
                }
            },
            .data => t.dataView(c),
        }
        t.editor.dialogs(c, t);
        t.related.view(c, t);
        t.highlights.view(c, t);
        if (t.picker.view(c, t.env)) |value| actions.stage(t, t.picker.row, t.picker.col, .{ .text = value });
        if (t.rs) |*rs| t.exporter.view(c, t.env, .{
            .rs = rs,
            .table = t.name,
            .skip = t.rowIdColumn(),
            .all_sql = t.allRowsSql(c.alloc()),
        });
    }

    /// Every row under the filter and the sort, without the row id.
    fn allRowsSql(t: *TableTab, a: std.mem.Allocator) ?[]const u8 {
        const conn = t.env.conn;
        const table = conn.quoteIdent(a, t.name) catch return null;
        const where = std.mem.trim(u8, t.applied.items, " \t\r\n");
        var sql: std.ArrayList(u8) = .empty;
        sql.print(a, "SELECT * FROM {s}", .{table}) catch return null;
        if (where.len > 0) sql.print(a, " WHERE {s}", .{where}) catch return null;
        if (t.orderBy(a)) |by| sql.print(a, " ORDER BY {s}", .{by}) catch return null;
        return sql.items;
    }

    fn dataView(t: *TableTab, c: *ui.Context) void {
        const th = c.theme;
        if (t.error_text.items.len > 0) {
            ui.column(c, .{ .width = .fill, .padding = .all(16), .gap = 6 });
            ui.text(c, "Query failed", .{ .weight = .semibold, .color = th.danger });
            ui.text(c, t.error_text.items, .{ .size = 13, .wrap = true, .mono = true });
            ui.end(c);
            ui.spacer(c);
            return;
        }
        const rs = if (t.rs) |*r| r else return;
        const page_before = t.page;
        const sort_before = t.grid.state.sort;
        ui.column(c, .{ .width = .fill, .grow = 1, .height = .fill });
        const opts: grid_mod.Options = .{
            .hidden = t.rowIdColumn(),
            .editable = t.editable(),
            .server_sort = true,
            .first_number = (t.page - 1) * t.page_size + 1,
            .table = t.name,
            .quote = t.env.conn.dialect.quote,
            .overlay = actions.overlay(t),
            .comments = t.comments,
            .highlights = t.env.store.highlightsOf(c.alloc(), t.env.saved.id, t.name),
        };
        if (!t.layout_applied) {
            t.layout_applied = true;
            if (t.env.store.layout(t.env.saved.id, t.name)) |l| t.grid.applyLayout(rs, l.columns);
        }
        const r = t.grid.view(c, rs, opts);
        ui.end(c);
        if (r.resized or t.grid.display_changed) t.keepLayout();
        t.grid.display_changed = false;
        actions.replaceFound(t, c, opts);
        if (r.sorted) {
            t.page = 1;
            t.moved(page_before, sort_before);
        }
        if (r.action) |action| actions.onAction(t, c, action, opts);
        if (r.focused) actions.keys(t, c, opts);
        if (t.footer(c)) t.moved(page_before, sort_before);
        actions.shortcuts(t, c);
    }

    /// The pager; true when the page or its size changed.
    fn footer(t: *TableTab, c: *ui.Context) bool {
        const th = c.theme;
        var moved_page = false;
        ui.divider(c);
        ui.row(c, .{ .width = .fill, .padding = .xy(10, 4), .gap = 12, .align_items = .center, .background = th.surface });
        defer ui.end(c);
        const shown = if (t.rs) |*rs| rs.row_count else 0;
        const ms = if (t.rs) |*rs| rs.elapsed_ms else 0;
        switch (t.count_kind) {
            .exact => ui.textf(c, .{ .size = 12, .color = th.muted }, "{d} rows · {d} shown · {d} ms", .{ t.total, shown, ms }),
            .estimate => ui.textf(c, .{ .size = 12, .color = th.muted }, "~{d} rows · {d} shown · {d} ms", .{ t.total, shown, ms }),
            .unknown => ui.textf(c, .{ .size = 12, .color = th.muted }, "{d}+ rows · {d} shown · {d} ms", .{ t.total -| 1, shown, ms }),
        }
        if (t.count_kind != .exact) {
            const count = ui.button(c, "Count", .{ .size = 11, .variant = .ghost });
            if (count.clicked) t.countNow();
            ui.tooltip(c, count, "Runs count(*). On a big table the app waits until it ends.");
        }
        if (!t.editable()) ui.badge(c, "read-only", th.warning);
        if (t.rs) |*rs| if (rs.anyMasked()) ui.badge(c, "masked", th.warning);
        if (t.foreign.len > 0) ui.textf(c, .{ .size = 11, .color = th.accent }, "{d} foreign key(s)", .{t.foreign.len});
        ui.spacer(c);
        if (ui.select(c, &t.page_choice, &page_labels, &t.page_menu, .{ .width = .{ .px = 120 }, .size = 12 }).changed) {
            t.page_size = page_sizes[@min(t.page_choice, page_sizes.len - 1)];
            t.page = 1;
            moved_page = true;
        }
        if (ui.pagination(c, &t.page, .{ .page_count = t.pageCount() })) moved_page = true;
        return moved_page;
    }

    fn keepLayout(t: *TableTab) void {
        const rs = if (t.rs) |*r| r else return;
        var arena: std.heap.ArenaAllocator = .init(t.env.gpa);
        defer arena.deinit();
        t.env.store.keepLayout(t.env.saved.id, t.name, t.grid.layout(arena.allocator(), rs));
    }

    /// Which columns show, and Reset Columns.
    fn columnsPopover(t: *TableTab, c: *ui.Context, anchor: ui.Interaction) void {
        const rs = if (t.rs) |*r| r else return;
        const p = ui.popover(c, &t.columns_menu, anchor, .{ .width = .{ .px = 240 } }) orelse return;
        defer p.end();
        ui.scroll(c, .{ .width = .fill, .max_height = 320, .gap = 2 });
        var changed = false;
        const rid = t.rowIdColumn();
        for (rs.columns, 0..) |name, col| {
            if (rid != null and rid.? == col) continue;
            if (col >= t.grid.hide.items.len) break;
            ui.keyed(c, col);
            var on = !t.grid.hide.items[col];
            if (ui.checkbox(c, name, &on)) {
                t.grid.hide.items[col] = !on;
                changed = true;
            }
        }
        ui.end(c);
        if (ui.button(c, "Highlight Rules…", .{ .size = 12, .variant = .ghost }).clicked) {
            t.columns_menu.close();
            t.highlights.show();
        }
        if (ui.button(c, "Reset Columns", .{ .size = 12, .variant = .ghost }).clicked) {
            t.grid.reset();
            t.grid.fit(rs);
            changed = true;
        }
        if (changed) {
            c.changed = true;
            t.keepLayout();
        }
    }

    /// For the editor's dialogs.
    pub fn stage(t: *TableTab, row: usize, col: usize, v: @import("changes.zig").Val) void {
        actions.stage(t, row, col, v);
    }
    pub fn saveNow(t: *TableTab) void {
        actions.saveNow(t);
    }

    /// Whether a column is the table's own key, given by the database: a
    /// primary key of one integer column.
    pub fn isAutoKey(t: *const TableTab, col: usize) bool {
        var keys: usize = 0;
        for (t.info) |info| keys += @intFromBool(info.primary_key);
        if (keys != 1 or !t.isPrimaryKey(col)) return false;
        const name = t.columnName(col);
        for (t.info) |info| if (std.mem.eql(u8, info.name, name)) {
            return std.ascii.findIgnoreCase(info.type_name, "int") != null or std.ascii.findIgnoreCase(info.type_name, "serial") != null;
        };
        return false;
    }

    /// Whether a column of the result is part of the primary key.
    pub fn isPrimaryKey(t: *const TableTab, col: usize) bool {
        const name = t.columnName(col);
        for (t.info) |info| if (info.primary_key and std.mem.eql(u8, info.name, name)) return true;
        return false;
    }

    /// The foreign key a column is part of.
    pub fn foreignKey(t: *const TableTab, col: usize) ?driver.ForeignKey {
        const name = t.columnName(col);
        for (t.foreign) |fk| if (std.mem.eql(u8, fk.column, name)) return fk;
        return null;
    }
};
