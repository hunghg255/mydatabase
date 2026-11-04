//! A table tab's pending changes: edited cells, deleted rows and new rows,
//! kept until Save turns them into statements (one transaction) or
//! Discard drops them; every change can be undone and redone.
//!
//! Rows are the page's rows by index; new rows come after them
//! (`row_count + i`).
const std = @import("std");
const driver = @import("driver.zig");

pub const Val = union(enum) {
    null,
    /// The column's default (new rows only).
    default,
    text: []const u8,

    pub fn eql(a: Val, b: Val) bool {
        return switch (a) {
            .null => b == .null,
            .default => b == .default,
            .text => |t| b == .text and std.mem.eql(u8, t, b.text),
        };
    }

    pub fn param(v: Val) driver.Param {
        return switch (v) {
            .null, .default => .null,
            .text => |t| .{ .text = t },
        };
    }
};

const CellKey = struct { row: usize, col: usize };

const Op = union(enum) {
    /// A cell set to `next`; `prev` null when it had no edit before.
    set: struct { row: usize, col: usize, prev: ?Val, next: Val },
    delete: usize,
    /// A new row added at this index of `inserted`.
    insert: usize,
};

/// What names a row in the statements: the engine's row id (SQLite's
/// rowid, PostgreSQL's ctid), or the table's primary key.
pub const Key = struct {
    /// The SQL of each part: "rowid", or a quoted column.
    exprs: []const []const u8,
    /// The result's column that holds each part.
    cols: []const usize,
    /// What each part's parameter is cast with ("::tid").
    cast: []const u8 = "",
    /// The parts bind as integers (SQLite's rowid); otherwise as text.
    integer: bool = false,

    fn param(k: Key, text: []const u8) driver.Param {
        if (k.integer) return .{ .integer = std.fmt.parseInt(i64, text, 10) catch -1 };
        return .{ .text = text };
    }

    /// " WHERE a = $n AND b = $n+1", its parameters appended.
    fn where(k: Key, a: std.mem.Allocator, conn: driver.Conn, rs: *const driver.ResultSet, row: usize, sql: *std.ArrayList(u8), params: *std.ArrayList(driver.Param)) !void {
        try sql.appendSlice(a, " WHERE ");
        for (k.exprs, k.cols, 0..) |e, col, i| {
            if (i > 0) try sql.appendSlice(a, " AND ");
            const cell = rs.cell(row, col);
            if (cell.is_null) {
                try sql.print(a, "{s} IS NULL", .{e});
                continue;
            }
            try sql.print(a, "{s} = {s}{s}", .{ e, try conn.placeholder(a, params.items.len + 1), k.cast });
            try params.append(a, k.param(cell.text));
        }
    }
};

pub const Statement = struct {
    sql: []const u8,
    params: []const driver.Param,
};

pub const Changes = struct {
    gpa: std.mem.Allocator,
    /// Every value's text; reset when the changes are saved or dropped.
    arena: std.heap.ArenaAllocator,
    edits: std.AutoArrayHashMapUnmanaged(CellKey, Val) = .empty,
    deleted: std.AutoArrayHashMapUnmanaged(usize, void) = .empty,
    inserted: std.ArrayList([]Val) = .empty,
    undo_ops: std.ArrayList(Op) = .empty,
    redo_ops: std.ArrayList(Op) = .empty,
    /// Rows of the page they are for.
    row_count: usize = 0,
    columns: usize = 0,

    pub fn init(gpa: std.mem.Allocator) Changes {
        return .{ .gpa = gpa, .arena = .init(gpa) };
    }

    pub fn deinit(ch: *Changes) void {
        ch.edits.deinit(ch.gpa);
        ch.deleted.deinit(ch.gpa);
        ch.inserted.deinit(ch.gpa);
        ch.undo_ops.deinit(ch.gpa);
        ch.redo_ops.deinit(ch.gpa);
        ch.arena.deinit();
    }

    /// Drops every change, for a page of `rows` rows of `cols` columns.
    pub fn reset(ch: *Changes, rows: usize, cols: usize) void {
        ch.edits.clearRetainingCapacity();
        ch.deleted.clearRetainingCapacity();
        ch.inserted.clearRetainingCapacity();
        ch.undo_ops.clearRetainingCapacity();
        ch.redo_ops.clearRetainingCapacity();
        _ = ch.arena.reset(.retain_capacity);
        ch.row_count = rows;
        ch.columns = cols;
    }

    pub fn dirty(ch: *const Changes) bool {
        return ch.edits.count() > 0 or ch.deleted.count() > 0 or ch.inserted.items.len > 0;
    }

    pub fn count(ch: *const Changes) usize {
        return ch.edits.count() + ch.deleted.count() + ch.inserted.items.len;
    }

    pub fn canUndo(ch: *const Changes) bool {
        return ch.undo_ops.items.len > 0;
    }
    pub fn canRedo(ch: *const Changes) bool {
        return ch.redo_ops.items.len > 0;
    }

    fn own(ch: *Changes, v: Val) Val {
        return switch (v) {
            .text => |t| .{ .text = ch.arena.allocator().dupe(u8, t) catch @panic("OOM") },
            else => v,
        };
    }

    /// The pending value of a cell, if any (a new row's always).
    pub fn value(ch: *const Changes, row: usize, col: usize) ?Val {
        if (row >= ch.row_count) {
            const i = row - ch.row_count;
            if (i < ch.inserted.items.len and col < ch.inserted.items[i].len) return ch.inserted.items[i][col];
            return null;
        }
        return ch.edits.get(.{ .row = row, .col = col });
    }

    pub fn isDeleted(ch: *const Changes, row: usize) bool {
        return ch.deleted.contains(row);
    }

    pub fn isInserted(ch: *const Changes, row: usize) bool {
        return row >= ch.row_count;
    }

    fn rawSet(ch: *Changes, row: usize, col: usize, v: ?Val) void {
        if (row >= ch.row_count) {
            const i = row - ch.row_count;
            if (i < ch.inserted.items.len) ch.inserted.items[i][col] = v orelse .default;
            return;
        }
        if (v) |val| {
            ch.edits.put(ch.gpa, .{ .row = row, .col = col }, val) catch @panic("OOM");
        } else _ = ch.edits.orderedRemove(.{ .row = row, .col = col });
    }

    fn record(ch: *Changes, op: Op) void {
        ch.undo_ops.append(ch.gpa, op) catch @panic("OOM");
        ch.redo_ops.clearRetainingCapacity();
    }

    /// Sets a cell; `original` is what the database holds (a set back to it
    /// drops the edit).
    pub fn set(ch: *Changes, row: usize, col: usize, v: Val, original: ?Val) void {
        const prev = ch.value(row, col);
        const next = ch.own(v);
        if (prev != null and prev.?.eql(next)) return;
        if (prev == null and original != null and original.?.eql(next)) return;
        ch.record(.{ .set = .{ .row = row, .col = col, .prev = prev, .next = next } });
        if (row < ch.row_count and original != null and original.?.eql(next)) {
            ch.rawSet(row, col, null);
        } else ch.rawSet(row, col, next);
    }

    /// Deletes a row: a page's row is marked, a new row goes.
    pub fn delete(ch: *Changes, row: usize) void {
        if (row >= ch.row_count) {
            // A new row is simply removed; it cannot come back by undo
            // past later inserts, so only the last one is undoable cleanly.
            const i = row - ch.row_count;
            if (i >= ch.inserted.items.len) return;
            _ = ch.inserted.orderedRemove(i);
            ch.undo_ops.clearRetainingCapacity();
            ch.redo_ops.clearRetainingCapacity();
            return;
        }
        if (ch.deleted.contains(row)) return;
        ch.deleted.put(ch.gpa, row, {}) catch @panic("OOM");
        ch.record(.{ .delete = row });
    }

    /// Adds a new row of `values` (copied; DEFAULT where null), returning
    /// its row.
    pub fn insert(ch: *Changes, values: ?[]const Val) usize {
        const row = ch.arena.allocator().alloc(Val, ch.columns) catch @panic("OOM");
        for (row, 0..) |*v, i| v.* = if (values) |vs| (if (i < vs.len) ch.own(vs[i]) else .default) else .default;
        ch.inserted.append(ch.gpa, row) catch @panic("OOM");
        ch.record(.{ .insert = ch.inserted.items.len - 1 });
        return ch.row_count + ch.inserted.items.len - 1;
    }

    pub fn undo(ch: *Changes) void {
        const op = ch.undo_ops.pop() orelse return;
        switch (op) {
            .set => |s| ch.rawSet(s.row, s.col, s.prev),
            .delete => |r| _ = ch.deleted.orderedRemove(r),
            .insert => |i| if (i < ch.inserted.items.len) {
                _ = ch.inserted.orderedRemove(i);
            },
        }
        ch.redo_ops.append(ch.gpa, op) catch @panic("OOM");
    }

    pub fn redo(ch: *Changes) void {
        const op = ch.redo_ops.pop() orelse return;
        switch (op) {
            .set => |s| ch.rawSet(s.row, s.col, s.next),
            .delete => |r| ch.deleted.put(ch.gpa, r, {}) catch @panic("OOM"),
            .insert => {
                const row = ch.arena.allocator().alloc(Val, ch.columns) catch @panic("OOM");
                @memset(row, .default);
                ch.inserted.append(ch.gpa, row) catch @panic("OOM");
            },
        }
        ch.undo_ops.append(ch.gpa, op) catch @panic("OOM");
    }

    /// The statements that make the changes: deletes, then updates (one
    /// per row), then inserts. `key` names a page's rows in `rs`; `skip`
    /// is the row id's column, never written.
    pub fn statements(ch: *const Changes, a: std.mem.Allocator, conn: driver.Conn, table: []const u8, rs: *const driver.ResultSet, skip: ?usize, key: Key) ![]Statement {
        var out: std.ArrayList(Statement) = .empty;
        const names = rs.columns;
        const t = try conn.quoteIdent(a, table);
        for (ch.deleted.keys()) |row| {
            var sql: std.ArrayList(u8) = .empty;
            var params: std.ArrayList(driver.Param) = .empty;
            try sql.print(a, "DELETE FROM {s}", .{t});
            try key.where(a, conn, rs, row, &sql, &params);
            try out.append(a, .{ .sql = sql.items, .params = params.items });
        }
        // Updates, a row at a time, in the order rows were first edited.
        var rows: std.ArrayList(usize) = .empty;
        for (ch.edits.keys()) |k| {
            if (ch.deleted.contains(k.row)) continue;
            if (std.mem.indexOfScalar(usize, rows.items, k.row) == null) try rows.append(a, k.row);
        }
        for (rows.items) |row| {
            var sql: std.ArrayList(u8) = .empty;
            var params: std.ArrayList(driver.Param) = .empty;
            try sql.print(a, "UPDATE {s} SET ", .{t});
            for (ch.edits.keys(), ch.edits.values()) |k, v| if (k.row == row) {
                if (params.items.len > 0) try sql.appendSlice(a, ", ");
                try sql.print(a, "{s} = {s}", .{ try conn.quoteIdent(a, names[k.col]), try conn.placeholder(a, params.items.len + 1) });
                try params.append(a, v.param());
            };
            try key.where(a, conn, rs, row, &sql, &params);
            try out.append(a, .{ .sql = sql.items, .params = params.items });
        }
        for (ch.inserted.items) |vals| {
            var cols: std.ArrayList(u8) = .empty;
            var marks: std.ArrayList(u8) = .empty;
            var params: std.ArrayList(driver.Param) = .empty;
            for (vals, 0..) |v, col| {
                if (v == .default or (skip != null and skip.? == col)) continue;
                if (params.items.len > 0) {
                    try cols.appendSlice(a, ", ");
                    try marks.appendSlice(a, ", ");
                }
                try cols.appendSlice(a, try conn.quoteIdent(a, names[col]));
                try marks.appendSlice(a, try conn.placeholder(a, params.items.len + 1));
                try params.append(a, v.param());
            }
            const sql = if (params.items.len == 0)
                try std.fmt.allocPrint(a, "INSERT INTO {s} {s}", .{ t, if (conn.dialect.quote == '`') "() VALUES ()" else "DEFAULT VALUES" })
            else
                try std.fmt.allocPrint(a, "INSERT INTO {s} ({s}) VALUES ({s})", .{ t, cols.items, marks.items });
            try out.append(a, .{ .sql = sql, .params = params.items });
        }
        return out.toOwnedSlice(a);
    }
};

/// A statement with its parameters written in, for the review.
pub fn printable(a: std.mem.Allocator, st: Statement) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var p: usize = 0;
    var i: usize = 0;
    var in_str = false;
    while (i < st.sql.len) : (i += 1) {
        const ch = st.sql[i];
        if (ch == '\'') in_str = !in_str;
        // `?`, or `$n` (PostgreSQL's), outside strings.
        var numbered = false;
        if (ch == '$' and !in_str and i + 1 < st.sql.len and std.ascii.isDigit(st.sql[i + 1])) {
            var j = i + 1;
            while (j < st.sql.len and std.ascii.isDigit(st.sql[j])) j += 1;
            p = (std.fmt.parseInt(usize, st.sql[i + 1 .. j], 10) catch 1) - 1;
            i = j - 1;
            numbered = true;
        }
        if ((ch == '?' or numbered) and !in_str and p < st.params.len) {
            switch (st.params[p]) {
                .null => try out.appendSlice(a, "NULL"),
                .integer => |n| try out.print(a, "{d}", .{n}),
                .text => |t| try @import("formats.zig").sqlValue(a, &out, .{ .text = t }),
            }
            p += 1;
        } else try out.append(a, ch);
    }
    return out.items;
}

test "changes: set, undo, redo, statements" {
    const gpa = std.testing.allocator;
    var msg: []const u8 = "";
    const conn = @import("sqlite_driver.zig").SqliteConn.open(gpa, ":memory:", false, &msg) catch return error.SkipZigTest;
    defer conn.close();
    var ch: Changes = .init(gpa);
    defer ch.deinit();
    ch.reset(3, 3);
    ch.set(0, 1, .{ .text = "Ada" }, .{ .text = "ada" });
    ch.set(0, 2, .null, .{ .text = "x" });
    ch.set(1, 1, .{ .text = "same" }, .{ .text = "same" }); // no change
    try std.testing.expectEqual(@as(usize, 2), ch.count());
    ch.delete(2);
    const row = ch.insert(null);
    try std.testing.expectEqual(@as(usize, 3), row);
    ch.set(row, 1, .{ .text = "New" }, null);
    try std.testing.expectEqual(@as(usize, 4), ch.count());
    ch.undo(); // the new row's value
    try std.testing.expect(ch.value(row, 1).? == .default);
    ch.redo();
    try std.testing.expectEqualStrings("New", ch.value(row, 1).?.text);

    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var rs: driver.ResultSet = .init(gpa);
    defer rs.deinit();
    rs.columns = &.{ "__rowid", "name", "note" };
    rs.cells = &.{
        .{ .text = "10" }, .{ .text = "ada" }, .{ .text = "x" },
        .{ .text = "11" }, .{ .text = "same" }, .{ .text = "y" },
        .{ .text = "12" }, .{ .text = "z" }, .{ .text = "w" },
    };
    rs.row_count = 3;
    const stmts = try ch.statements(a, conn, "people", &rs, 0, .{ .exprs = &.{"rowid"}, .cols = &.{0}, .integer = true });
    try std.testing.expectEqual(@as(usize, 3), stmts.len);
    try std.testing.expectEqualStrings("DELETE FROM \"people\" WHERE rowid = 12", try printable(a, stmts[0]));
    try std.testing.expectEqualStrings("UPDATE \"people\" SET \"name\" = 'Ada', \"note\" = NULL WHERE rowid = 10", try printable(a, stmts[1]));
    try std.testing.expectEqualStrings("INSERT INTO \"people\" (\"name\") VALUES ('New')", try printable(a, stmts[2]));
}
