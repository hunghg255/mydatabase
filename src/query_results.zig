//! A query tab's lower half: the result tabs, then the chosen outcome's error,
//! count or rows, with what the server printed beside them.
const std = @import("std");
const ui = @import("myzig").ui;
const driver = @import("driver.zig");
const safety = @import("safety.zig");
const table_edit = @import("table_edit.zig");
const explain_plan = @import("explain_plan.zig");
const QueryTab = @import("query_tab.zig").QueryTab;

pub fn view(q: *QueryTab, c: *ui.Context) void {
    const th = c.theme;
    ui.column(c, .{ .width = .fill, .height = .fill });
    defer ui.end(c);
    if (q.outcomes.items.len == 0) {
        ui.column(c, .{ .width = .fill, .grow = 1, .align_items = .center, .justify = .center, .gap = 6 });
        ui.icon(c, "terminal", .{ .size = 28, .color = th.muted });
        ui.text(c, "Run a query to see its results here", .{ .color = th.muted, .size = 13 });
        ui.end(c);
        return;
    }
    if (q.outcomes.items.len > 1) {
        const labels = c.alloc().alloc([]const u8, q.outcomes.items.len) catch return;
        for (q.outcomes.items, 0..) |o, i| labels[i] = c.print("{s}{s}{d}", .{ if (o.pinned) "◆ " else "", if (o.err != null) "✕ " else "", i + 1 });
        const before = q.shown;
        _ = ui.tabs(c, labels, &q.shown, .{ .size = 12 });
        if (before != q.shown) q.grid.reset();
        ui.divider(c);
    }
    const shown = @min(q.shown, q.outcomes.items.len - 1);
    const o = &q.outcomes.items[shown];
    if (o.err) |e| {
        ui.scroll(c, .{ .width = .fill, .grow = 1, .padding = .all(14), .gap = 6 });
        ui.row(c, .{ .gap = 6, .align_items = .center });
        ui.icon(c, "xmark.octagon", .{ .size = 16, .color = th.danger });
        ui.text(c, "Error", .{ .weight = .semibold, .color = th.danger });
        ui.end(c);
        ui.text(c, e, .{ .size = 13, .mono = true, .wrap = true });
        ui.text(c, o.sql, .{ .size = 12, .mono = true, .wrap = true, .color = th.muted });
        // Only the error and the statement go to the assistant: what a
        // procedure printed can hold rows.
        if (!std.mem.eql(u8, e, "Query cancelled") and ui.button(c, "Fix with AI", .{ .size = 12, .icon = "sparkles" }).clicked) {
            q.env.askAssistant(c.print("This SQL failed with the error below. Explain why and give the fixed SQL.\n\nError: {s}\n\n```sql\n{s}\n```", .{ e, o.sql }));
        }
        if (o.output) |text| output(c, text);
        ui.end(c);
        return;
    }
    const rs = if (o.rs) |*r| r else return;
    if (rs.columns.len == 0) {
        ui.scroll(c, .{ .width = .fill, .grow = 1, .padding = .all(14), .gap = 6 });
        ui.row(c, .{ .gap = 6, .align_items = .center });
        ui.icon(c, "checkmark.circle.fill", .{ .size = 16, .color = th.success });
        ui.textf(c, .{ .weight = .semibold }, "{d} row(s) affected · {d} ms", .{ rs.affected orelse 0, rs.elapsed_ms });
        ui.end(c);
        ui.text(c, o.sql, .{ .size = 12, .mono = true, .wrap = true, .color = th.muted });
        if (o.output) |text| output(c, text);
        ui.end(c);
        return;
    }
    if (o.output != null) {
        var mode: usize = @intFromBool(q.show_output);
        ui.row(c, .{ .width = .fill, .padding = .xy(10, 4) });
        if (ui.segmented(c, &.{ "Data", "Output" }, &mode)) q.show_output = mode == 1;
        ui.end(c);
    }
    const steps: []const explain_plan.Step = if (explain_plan.isExplain(o.sql)) explain_plan.parse(c.alloc(), q.env.saved.kind, rs) catch &.{} else &.{};
    if (steps.len > 0) {
        var mode: usize = @intFromBool(q.plan_rows);
        ui.row(c, .{ .width = .fill, .padding = .xy(10, 4) });
        if (ui.segmented(c, &.{ "Plan", "Rows" }, &mode)) q.plan_rows = mode == 1;
        ui.end(c);
    }
    if (o.output != null and q.show_output) {
        ui.scroll(c, .{ .width = .fill, .grow = 1, .padding = .all(14), .gap = 6 });
        output(c, o.output.?);
        ui.end(c);
    } else if (steps.len > 0 and !q.plan_rows) {
        explain_plan.view(c, steps);
    } else {
        ui.column(c, .{ .width = .fill, .grow = 1, .height = .fill });
        const r = q.grid.view(c, rs, .{ .quote = q.env.conn.dialect.quote });
        ui.end(c);
        if (r.action) |act| {
            const cell = rs.cell(act.row, act.col);
            switch (act.kind) {
                .copy_value => c.clipboard.write(c.clipboard.ctx, if (cell.is_null) "NULL" else cell.text),
                .copy_row => c.clipboard.write(c.clipboard.ctx, table_edit.rowAsTsv(c.alloc(), rs, act.row, null)),
                .copy_insert => c.clipboard.write(c.clipboard.ctx, table_edit.rowAsInsert(c.alloc(), q.env.conn, "table", rs, act.row, null)),
                else => {},
            }
        }
    }
    ui.divider(c);
    ui.row(c, .{ .width = .fill, .padding = .xy(10, 3), .gap = 10, .align_items = .center });
    ui.textf(c, .{ .size = 11, .color = th.muted }, "{d} rows · {d} ms", .{ rs.row_count, rs.elapsed_ms });
    if (rs.truncated) {
        ui.badge(c, c.print("first {d} rows", .{rs.row_count}), th.warning);
        if (canFetchAll(rs, o.sql) and ui.button(c, "Fetch All", .{ .size = 11, .icon = "arrow.right", .variant = .ghost, .disabled = q.job != null }).clicked) q.fetchAll(shown);
    }
    ui.spacer(c);
    if (ui.button(c, if (o.pinned) "Unpin" else "Pin", .{ .size = 11, .icon = "paperclip", .variant = .ghost }).clicked) o.pinned = !o.pinned;
    const others = otherResults(q, c, shown);
    if (others.labels.len > 0 and ui.button(c, "Compare…", .{ .size = 11, .variant = .ghost }).clicked) q.compare.show();
    if (ui.button(c, "Export", .{ .size = 11, .icon = "arrow.up", .variant = .ghost }).clicked) q.exporter.show();
    ui.end(c);
    q.compare.view(c, rs, others.labels, others.rows);
    q.exporter.view(c, q.env, .{
        .rs = rs,
        .table = "query",
        // Every row: the statement again, when it only reads.
        .all_sql = if (rs.truncated and safety.isRead(o.sql)) o.sql else null,
    });
}

/// The other results of the tab with rows, to compare with.
fn otherResults(q: *QueryTab, c: *ui.Context, shown: usize) struct { labels: []const []const u8, rows: []const *const driver.ResultSet } {
    const a = c.alloc();
    var labels: std.ArrayList([]const u8) = .empty;
    var rows: std.ArrayList(*const driver.ResultSet) = .empty;
    for (q.outcomes.items, 0..) |*o, i| {
        if (i == shown) continue;
        const rs = if (o.rs) |*r| r else continue;
        if (rs.columns.len == 0) continue;
        labels.append(a, c.print("Result {d}", .{i + 1})) catch break;
        rows.append(a, rs) catch break;
    }
    return .{ .labels = labels.items, .rows = rows.items };
}

/// The statement can run again, as it only reads, and more rows would be kept.
fn canFetchAll(rs: *const driver.ResultSet, sql: []const u8) bool {
    return rs.row_count < driver.fetch_all_rows and safety.isRead(sql);
}

/// What the server printed, to read and to copy.
fn output(c: *ui.Context, text: []const u8) void {
    const th = c.theme;
    ui.row(c, .{ .width = .fill, .gap = 8, .align_items = .center });
    ui.text(c, "Server output", .{ .size = 12, .weight = .semibold, .color = th.muted });
    ui.spacer(c);
    if (ui.button(c, "Copy", .{ .size = 11, .icon = "doc.on.doc", .variant = .ghost }).clicked) c.clipboard.write(c.clipboard.ctx, text);
    ui.end(c);
    ui.column(c, .{ .width = .fill, .padding = .all(10), .background = th.surface, .radius = 6, .border = th.border });
    ui.text(c, text, .{ .size = 12, .mono = true, .wrap = true });
    ui.end(c);
}

test "only a statement that reads can fetch all" {
    var rs: driver.ResultSet = .init(std.testing.allocator);
    defer rs.deinit();
    rs.row_count = driver.max_rows;
    try std.testing.expect(canFetchAll(&rs, "select * from t"));
    try std.testing.expect(!canFetchAll(&rs, "delete from t returning *"));
    rs.row_count = driver.fetch_all_rows;
    try std.testing.expect(!canFetchAll(&rs, "select * from t"));
}
