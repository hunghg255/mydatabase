//! The database-neutral layer: what the views ask of a connection, and the
//! shapes of what comes back. Each engine implements `Conn.VTable` in a file
//! of its own (`sqlite_driver.zig`); adding an engine is one such file and
//! one `Kind`.
const std = @import("std");

pub const Kind = enum {
    sqlite,
    postgres,
    mysql,
    redis,
    clickhouse,
    mongodb,
    duckdb,
    cassandra,
    mssql,
    oracle,
    seaweedfs,

    /// A database in a local file (no host, user or password).
    pub fn file(k: Kind) bool {
        return k == .sqlite or k == .duckdb;
    }

    pub fn label(k: Kind) []const u8 {
        return switch (k) {
            .sqlite => "SQLite",
            .postgres => "PostgreSQL",
            .mysql => "MySQL",
            .redis => "Redis",
            .clickhouse => "ClickHouse",
            .mongodb => "MongoDB",
            .duckdb => "DuckDB",
            .cassandra => "Cassandra",
            .mssql => "SQL Server",
            .oracle => "Oracle",
            .seaweedfs => "SeaweedFS",
        };
    }

    /// Speaks SQL (Redis and SeaweedFS take commands).
    pub fn sql(k: Kind) bool {
        return k != .redis and k != .mongodb and k != .seaweedfs;
    }

    /// Tables open as table tabs, paged and edited (CQL can't page by
    /// OFFSET, so Cassandra's open as queries).
    pub fn tableTabs(k: Kind) bool {
        return k.sql() and k != .cassandra;
    }

    /// Takes EXPLAIN before a query (SQL Server has no such statement).
    pub fn explains(k: Kind) bool {
        return k.tableTabs() and k != .mssql;
    }

    /// Engines that have a driver in this build.
    pub fn available(k: Kind) bool {
        _ = k;
        return true;
    }

    pub fn defaultPort(k: Kind) u16 {
        return switch (k) {
            .sqlite, .duckdb => 0,
            .postgres => 5432,
            .mysql => 3306,
            .redis => 6379,
            .clickhouse => 8123,
            .mongodb => 27017,
            .cassandra => 9042,
            .mssql => 1433,
            .oracle => 1521,
            .seaweedfs => 8888,
        };
    }
};

/// One cell of a result, as text for the grid.
pub const Cell = struct {
    text: []const u8,
    is_null: bool = false,
    /// An integer or a real, written bare in JSON and SQL.
    number: bool = false,
};

/// Rows of cells, row-major, owned by its arena.
pub const ResultSet = struct {
    arena: std.heap.ArenaAllocator,
    columns: []const []const u8 = &.{},
    cells: []const Cell = &.{},
    row_count: usize = 0,
    /// Rows a statement without results changed.
    affected: ?i64 = null,
    /// More rows came than `max_rows`; the rest were dropped.
    truncated: bool = false,
    elapsed_ms: i64 = 0,
    /// Per column, whether a mask hides its values (`masking.zig`); empty
    /// when none does.
    masked: []const bool = &.{},

    pub fn init(gpa: std.mem.Allocator) ResultSet {
        return .{ .arena = .init(gpa) };
    }

    pub fn deinit(r: *ResultSet) void {
        r.arena.deinit();
        r.* = undefined;
    }

    pub fn cell(r: *const ResultSet, row: usize, col: usize) Cell {
        return r.cells[row * r.columns.len + col];
    }

    pub fn isMasked(r: *const ResultSet, col: usize) bool {
        return col < r.masked.len and r.masked[col];
    }

    pub fn anyMasked(r: *const ResultSet) bool {
        return r.masked.len > 0;
    }

    pub fn columnIndex(r: *const ResultSet, name: []const u8) ?usize {
        for (r.columns, 0..) |c, i| if (std.mem.eql(u8, c, name)) return i;
        return null;
    }
};

pub const ObjectKind = enum { table, view };

pub const TableInfo = struct {
    name: []const u8,
    kind: ObjectKind,
};

pub const ColumnInfo = struct {
    name: []const u8,
    type_name: []const u8,
    not_null: bool,
    default: ?[]const u8,
    primary_key: bool,
    /// MySQL states a column whole to change it, so what the fields above
    /// don't say is kept here: the character set and collation, as SQL, and
    /// what comes after the default (AUTO_INCREMENT, ON UPDATE, COMMENT).
    charset_sql: []const u8 = "",
    tail_sql: []const u8 = "",
    /// Its value is computed, and it can't be stated with a default.
    generated: bool = false,
};

pub const IndexInfo = struct {
    name: []const u8,
    unique: bool,
    columns: []const u8,
};

/// A column pointing at another table's (one column of a key).
pub const ForeignKey = struct {
    column: []const u8,
    ref_table: []const u8,
    ref_column: []const u8,
};

/// A column another table's foreign key names (one column of a key).
pub const Reference = struct {
    /// The table with the foreign key, and its column.
    table: []const u8,
    column: []const u8,
    /// The column it points at, in the table asked about.
    ref_column: []const u8,
};

/// What a column's comment says.
pub const ColumnComment = struct {
    column: []const u8,
    comment: []const u8,
};

/// The comment of `column`, or "".
pub fn commentOf(comments: []const ColumnComment, column: []const u8) []const u8 {
    for (comments) |c| if (std.mem.eql(u8, c.column, column)) return c.comment;
    return "";
}

/// Rows of table, column, referenced column, copied to `arena`.
pub fn referencesFrom(arena: std.mem.Allocator, r: *const ResultSet) error{OutOfMemory}![]Reference {
    const out = try arena.alloc(Reference, r.row_count);
    for (out, 0..) |*o, i| o.* = .{ .table = try arena.dupe(u8, r.cell(i, 0).text), .column = try arena.dupe(u8, r.cell(i, 1).text), .ref_column = try arena.dupe(u8, r.cell(i, 2).text) };
    return out;
}

/// Rows of column, comment, copied to `arena`.
pub fn commentsFrom(arena: std.mem.Allocator, r: *const ResultSet) error{OutOfMemory}![]ColumnComment {
    const out = try arena.alloc(ColumnComment, r.row_count);
    for (out, 0..) |*o, i| o.* = .{ .column = try arena.dupe(u8, r.cell(i, 0).text), .comment = try arena.dupe(u8, r.cell(i, 1).text) };
    return out;
}

/// Triggers and other things kept by name with a definition.
pub const Routine = struct {
    name: []const u8,
    kind: []const u8,
    /// The table a trigger fires on.
    table: []const u8 = "",
    definition: []const u8 = "",
};

/// A value bound to a statement's parameter.
pub const Param = union(enum) {
    null,
    text: []const u8,
    integer: i64,
};

/// How an engine writes SQL.
pub const Dialect = struct {
    quote: u8 = '"',
    /// A hidden column that names a row for updates (SQLite's rowid), or
    /// null where rows are named by their primary key.
    row_id: ?[]const u8 = null,
    /// What the row id's parameter is cast with ("::tid" for PostgreSQL's
    /// ctid, bound as text); "" binds it as an integer.
    row_id_cast: []const u8 = "",
    /// The parameter placeholder: `?` (SQLite, MySQL) or `$` numbered
    /// (PostgreSQL).
    numbered_params: bool = false,
    paging: Paging = .limit,
    /// The row id's parameter binds as text with no cast (Oracle's ROWID).
    row_id_text: bool = false,
    /// `*` can't sit beside the row id unless the table has an alias.
    row_id_qualified: bool = false,
    /// The row id names only rows of tables with no primary key.
    key_first: bool = false,
    /// count(*) reads the whole table, so it runs only when asked for.
    counts_slowly: bool = false,
    /// How schema changes are written (`ddl.zig`).
    ddl: DdlStyle = .standard,
    /// A backslash escapes in a string (MySQL, ClickHouse).
    backslash_escapes: bool = false,
    /// What a string with characters of any language starts with ("N").
    string_prefix: []const u8 = "",
};

/// `text` as a string in the engine's SQL.
pub fn literal(a: std.mem.Allocator, d: Dialect, text: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, d.string_prefix);
    try out.append(a, '\'');
    for (text) |ch| {
        if (ch == '\'' or (ch == '\\' and d.backslash_escapes)) try out.append(a, ch);
        try out.append(a, ch);
    }
    try out.append(a, '\'');
    return out.items;
}

/// The start of a page's SELECT, with the row id as `name` when `row_id`.
pub fn selectFrom(a: std.mem.Allocator, d: Dialect, table: []const u8, row_id: bool, name: []const u8) ![]const u8 {
    if (!row_id) return std.fmt.allocPrint(a, "SELECT * FROM {s}", .{table});
    if (d.row_id_qualified) return std.fmt.allocPrint(a, "SELECT t__.{s} AS \"{s}\", t__.* FROM {s} t__", .{ d.row_id.?, name, table });
    return std.fmt.allocPrint(a, "SELECT {s} AS {s}, * FROM {s}", .{ d.row_id.?, name, table });
}

/// Whose syntax changes a schema.
pub const DdlStyle = enum { standard, oracle, mysql, mssql };

/// How an engine reads a page of a table.
pub const Paging = enum {
    /// LIMIT n OFFSET m.
    limit,
    /// SQL Server: OFFSET ... FETCH, which needs an ORDER BY, and TOP.
    offset_fetch,
    /// Oracle 12c and later: OFFSET ... FETCH, without one.
    fetch_first,
    /// Oracle before 12c: ROWNUM around the query (`pageByRownum`).
    rownum,
};

/// The column `pageByRownum` adds, which the driver leaves out of the result.
pub const rownum_column = "MYDB_RN__";

/// `inner`'s rows after the first `offset`, at most `count`, by ROWNUM.
pub fn pageByRownum(a: std.mem.Allocator, inner: []const u8, offset: usize, count: usize) ![]const u8 {
    return std.fmt.allocPrint(a, "SELECT * FROM (SELECT q__.*, ROWNUM AS {s} FROM ({s}) q__ WHERE ROWNUM <= {d}) WHERE {s} > {d}", .{ rownum_column, inner, offset + count, rownum_column, offset });
}

/// The rows a statement keeps, unless more are asked for.
pub const max_rows = 50_000;
/// The rows it keeps when every row is asked for: all of them must fit in memory.
pub const fetch_all_rows = 1_000_000;

/// What the statements of this thread keep.
threadlocal var row_limit: usize = max_rows;

pub fn rowLimit() usize {
    return row_limit;
}

pub fn setRowLimit(n: usize) void {
    row_limit = n;
}

/// An open connection.
pub const Conn = struct {
    ptr: *anyopaque,
    vtable: *const VTable,
    dialect: Dialect,

    pub const Error = error{ Failed, OutOfMemory, Unsupported };

    pub const VTable = struct {
        close: *const fn (ptr: *anyopaque) void,
        /// Tables and views, by name.
        tables: *const fn (ptr: *anyopaque, arena: std.mem.Allocator) Error![]TableInfo,
        columns: *const fn (ptr: *anyopaque, arena: std.mem.Allocator, table: []const u8) Error![]ColumnInfo,
        indexes: *const fn (ptr: *anyopaque, arena: std.mem.Allocator, table: []const u8) Error![]IndexInfo,
        foreign_keys: *const fn (ptr: *anyopaque, arena: std.mem.Allocator, table: []const u8) Error![]ForeignKey,
        /// Triggers (and functions, where the engine has them).
        routines: *const fn (ptr: *anyopaque, arena: std.mem.Allocator) Error![]Routine,
        /// The statement that makes `table`, when the engine keeps it.
        ddl: *const fn (ptr: *anyopaque, arena: std.mem.Allocator, table: []const u8) Error!?[]const u8,
        /// Runs one statement, with rows or without.
        run: *const fn (ptr: *anyopaque, gpa: std.mem.Allocator, sql: []const u8, params: []const Param) Error!ResultSet,
        /// The message of the last `error.Failed`.
        last_error: *const fn (ptr: *anyopaque) []const u8,
        /// Stops a running statement, from any thread.
        interrupt: *const fn (ptr: *anyopaque) void,
        /// The connection still reaches its server (false once it was lost).
        alive: *const fn (ptr: *anyopaque) bool = alwaysAlive,
        /// The schemas (PostgreSQL) or databases (MySQL) to choose from, and
        /// the one in use; none where the engine has one.
        schemas: *const fn (ptr: *anyopaque, arena: std.mem.Allocator) Error!Schemas = noSchemas,
        /// Makes `name` the one the schema readers and statements use.
        use_schema: *const fn (ptr: *anyopaque, name: []const u8) Error!void = noUse,
        /// The rows the engine's statistics say a table has, if it knows.
        estimate_rows: *const fn (ptr: *anyopaque, table: []const u8) ?usize = noEstimate,
        /// The comments on `table`'s columns, where the engine keeps them.
        comments: *const fn (ptr: *anyopaque, arena: std.mem.Allocator, table: []const u8) Error![]ColumnComment = noComments,
        /// The foreign keys in this schema that point at `table`.
        referencing: *const fn (ptr: *anyopaque, arena: std.mem.Allocator, table: []const u8) Error![]Reference = noReferences,
        /// The comments on the schema's tables: each `column` is a table.
        table_comments: *const fn (ptr: *anyopaque, arena: std.mem.Allocator) Error![]ColumnComment = noTableComments,
        /// What the last statement printed (Oracle's DBMS_OUTPUT), owned by
        /// the caller; null for nothing.
        take_output: *const fn (ptr: *anyopaque, gpa: std.mem.Allocator) ?[]u8 = noOutput,
    };

    pub const Schemas = struct { names: []const []const u8 = &.{}, current: []const u8 = "" };

    fn noSchemas(_: *anyopaque, _: std.mem.Allocator) Error!Schemas {
        return .{};
    }

    fn noUse(_: *anyopaque, _: []const u8) Error!void {
        return error.Unsupported;
    }

    fn noEstimate(_: *anyopaque, _: []const u8) ?usize {
        return null;
    }

    fn noComments(_: *anyopaque, _: std.mem.Allocator, _: []const u8) Error![]ColumnComment {
        return &.{};
    }

    fn noTableComments(_: *anyopaque, _: std.mem.Allocator) Error![]ColumnComment {
        return &.{};
    }

    fn noOutput(_: *anyopaque, _: std.mem.Allocator) ?[]u8 {
        return null;
    }

    pub fn takeOutput(c: Conn, gpa: std.mem.Allocator) ?[]u8 {
        return c.vtable.take_output(c.ptr, gpa);
    }

    pub fn tableComments(c: Conn, arena: std.mem.Allocator) Error![]ColumnComment {
        return c.vtable.table_comments(c.ptr, arena);
    }

    fn noReferences(_: *anyopaque, _: std.mem.Allocator, _: []const u8) Error![]Reference {
        return &.{};
    }

    pub fn comments(c: Conn, arena: std.mem.Allocator, table: []const u8) Error![]ColumnComment {
        return c.vtable.comments(c.ptr, arena, table);
    }

    pub fn referencing(c: Conn, arena: std.mem.Allocator, table: []const u8) Error![]Reference {
        return c.vtable.referencing(c.ptr, arena, table);
    }

    pub fn estimateRows(c: Conn, table: []const u8) ?usize {
        return c.vtable.estimate_rows(c.ptr, table);
    }

    pub fn schemas(c: Conn, arena: std.mem.Allocator) Error!Schemas {
        return c.vtable.schemas(c.ptr, arena);
    }

    pub fn useSchema(c: Conn, name: []const u8) Error!void {
        return c.vtable.use_schema(c.ptr, name);
    }

    fn alwaysAlive(_: *anyopaque) bool {
        return true;
    }

    pub fn alive(c: Conn) bool {
        return c.vtable.alive(c.ptr);
    }

    pub fn close(c: Conn) void {
        c.vtable.close(c.ptr);
    }
    pub fn tables(c: Conn, arena: std.mem.Allocator) Error![]TableInfo {
        return c.vtable.tables(c.ptr, arena);
    }
    pub fn columns(c: Conn, arena: std.mem.Allocator, table: []const u8) Error![]ColumnInfo {
        return c.vtable.columns(c.ptr, arena, table);
    }
    pub fn indexes(c: Conn, arena: std.mem.Allocator, table: []const u8) Error![]IndexInfo {
        return c.vtable.indexes(c.ptr, arena, table);
    }
    pub fn foreignKeys(c: Conn, arena: std.mem.Allocator, table: []const u8) Error![]ForeignKey {
        return c.vtable.foreign_keys(c.ptr, arena, table);
    }
    pub fn routines(c: Conn, arena: std.mem.Allocator) Error![]Routine {
        return c.vtable.routines(c.ptr, arena);
    }
    pub fn ddl(c: Conn, arena: std.mem.Allocator, table: []const u8) Error!?[]const u8 {
        return c.vtable.ddl(c.ptr, arena, table);
    }
    pub fn run(c: Conn, gpa: std.mem.Allocator, sql: []const u8, params: []const Param) Error!ResultSet {
        return c.vtable.run(c.ptr, gpa, sql, params);
    }
    pub fn lastError(c: Conn) []const u8 {
        return c.vtable.last_error(c.ptr);
    }
    pub fn interrupt(c: Conn) void {
        c.vtable.interrupt(c.ptr);
    }

    /// `name` quoted as an identifier, its quotes doubled.
    pub fn quoteIdent(c: Conn, gpa: std.mem.Allocator, name: []const u8) ![]u8 {
        return quote(gpa, name, c.dialect.quote);
    }

    /// The placeholder of parameter `n` (from 1).
    pub fn placeholder(c: Conn, gpa: std.mem.Allocator, n: usize) ![]u8 {
        return if (c.dialect.numbered_params) std.fmt.allocPrint(gpa, "${d}", .{n}) else gpa.dupe(u8, "?");
    }
};

pub fn quote(gpa: std.mem.Allocator, name: []const u8, q: u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.append(gpa, q);
    for (name) |ch| {
        if (ch == q) try out.append(gpa, q);
        try out.append(gpa, ch);
    }
    try out.append(gpa, q);
    return out.toOwnedSlice(gpa);
}

/// `?` outside strings and quoted names written in as SQL literals (quotes
/// doubled), for engines that take no bound parameters.
pub fn interpolate(a: std.mem.Allocator, sql: []const u8, params: []const Param) ![]const u8 {
    if (params.len == 0) return sql;
    var out: std.ArrayList(u8) = .empty;
    var p: usize = 0;
    var in: u8 = 0;
    for (sql) |ch| {
        if (in != 0) {
            try out.append(a, ch);
            if (ch == in) in = 0;
        } else if (ch == '\'' or ch == '"') {
            in = ch;
            try out.append(a, ch);
        } else if (ch == '?' and p < params.len) {
            switch (params[p]) {
                .null => try out.appendSlice(a, "NULL"),
                .integer => |n| try out.print(a, "{d}", .{n}),
                .text => |t| try out.appendSlice(a, try quote(a, t, '\'')),
            }
            p += 1;
        } else try out.append(a, ch);
    }
    return out.items;
}

test "a page's select names the row id as the engine needs" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("SELECT * FROM \"t\"", try selectFrom(a, .{}, "\"t\"", false, "__rowid"));
    try std.testing.expectEqualStrings("SELECT rowid AS __rowid, * FROM \"t\"", try selectFrom(a, .{ .row_id = "rowid" }, "\"t\"", true, "__rowid"));
    try std.testing.expectEqualStrings("SELECT t__.ROWID AS \"__rowid\", t__.* FROM \"T\" t__", try selectFrom(a, .{ .row_id = "ROWID", .row_id_qualified = true }, "\"T\"", true, "__rowid"));
}

test "interpolate" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectEqualStrings("SELECT '?' , 'o''k', NULL", try interpolate(arena.allocator(), "SELECT '?' , ?, ?", &.{ .{ .text = "o'k" }, .null }));
}

test "quote doubles the quote character" {
    const gpa = std.testing.allocator;
    const q = try quote(gpa, "we\"ird", '"');
    defer gpa.free(q);
    try std.testing.expectEqualStrings("\"we\"\"ird\"", q);
}
