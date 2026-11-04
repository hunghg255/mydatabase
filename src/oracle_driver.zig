//! The Oracle driver, over OCI from the user's Instant Client
//! (`oracle_api.zig`). Statements commit on success unless a transaction was
//! asked for, as elsewhere; a Read-Only connection runs each in a read-only
//! transaction. Users are the schemas. `?` is written in as a literal.
const std = @import("std");
const driver = @import("driver.zig");
const oci = @import("oracle_api.zig");
const sql_text = @import("oracle_sql.zig");
const output = @import("oracle_output.zig");

const Conn = driver.Conn;
const Error = Conn.Error;
const H = oci.H;

pub const Options = struct {
    host: []const u8 = "localhost",
    port: u16 = 1521,
    user: []const u8 = "",
    password: []const u8 = "",
    /// The service name, or `sid:NAME`.
    service: []const u8 = "",
    read_only: bool = false,
    /// TCPS, which needs the client's wallet.
    tcps: bool = false,
};

/// The text a column of a type that can't be read as text shows.
const opaque_text = "(not shown)";
/// What a CLOB or LONG cell holds at most, and a BLOB's bytes.
const long_len = 256 * 1024;
const blob_len = 4096;

/// The session's formats: dates and numbers read and written the same way
/// on every connection, whatever the client's locale.
const session_setup = [_][]const u8{
    "ALTER SESSION SET NLS_DATE_FORMAT = 'YYYY-MM-DD HH24:MI:SS'",
    "ALTER SESSION SET NLS_TIMESTAMP_FORMAT = 'YYYY-MM-DD HH24:MI:SS.FF'",
    "ALTER SESSION SET NLS_TIMESTAMP_TZ_FORMAT = 'YYYY-MM-DD HH24:MI:SS.FF TZH:TZM'",
    "ALTER SESSION SET NLS_NUMERIC_CHARACTERS = '.,'",
};

const current_schema = "SYS_CONTEXT('USERENV', 'CURRENT_SCHEMA')";

/// Marks this app's rows in PLAN_TABLE.
const plan_id = "MYDB_PLAN";

pub const OracleConn = struct {
    gpa: std.mem.Allocator,
    a: *const oci.Api,
    env: H = null,
    err: H = null,
    /// Stop's own error handle: it runs on another thread.
    break_err: H = null,
    svc: H = null,
    read_only: bool = false,
    in_tx: bool = false,
    broken: bool = false,
    /// DBMS_OUTPUT's buffer is on.
    output_on: bool = false,
    running: std.atomic.Value(bool) = .init(false),
    err_buf: [1024]u8 = undefined,
    err_len: usize = 0,

    const vtable: Conn.VTable = .{
        .close = close,
        .tables = tables,
        .columns = columns,
        .indexes = indexes,
        .ddl = ddl,
        .foreign_keys = foreignKeys,
        .routines = routines,
        .run = run,
        .last_error = lastError,
        .interrupt = interrupt,
        .alive = alive,
        .schemas = schemas,
        .use_schema = useSchema,
        .estimate_rows = estimateRows,
        .comments = comments,
        .referencing = referencing,
        .table_comments = tableComments,
        .take_output = takeOutput,
    };

    /// Tries to log in once: a wrong password counts toward locking the user.
    pub fn open(gpa: std.mem.Allocator, io: std.Io, o: Options, message: []u8, message_len: *usize) error{ Failed, OutOfMemory }!Conn {
        const say = struct {
            fn say(m: []u8, len: *usize, s: []const u8) error{Failed} {
                len.* = @min(s.len, m.len);
                @memcpy(m[0..len.*], s[0..len.*]);
                return error.Failed;
            }
        }.say;
        const a = oci.load(io) orelse return say(message, message_len, "Oracle Instant Client (oci.dll, x64) wasn't found or couldn't load. Install it with the Visual C++ runtime, in C:\\oracle or on PATH, or set MYDATABASE_ORACLE to its folder.");
        const self = try gpa.create(OracleConn);
        self.* = .{ .gpa = gpa, .a = a, .read_only = o.read_only };
        self.connect(o) catch |e| {
            const why = if (e == error.Failed) self.err_buf[0..self.err_len] else @errorName(e);
            const n = @min(why.len, message.len);
            @memcpy(message[0..n], why[0..n]);
            message_len.* = n;
            self.freeHandles();
            gpa.destroy(self);
            return error.Failed;
        };
        var banner: [256]u8 = undefined;
        @memset(&banner, 0);
        _ = a.OCIServerVersion(self.svc, self.err, &banner, banner.len, oci.htype_svcctx);
        const major = sql_text.majorVersion(std.mem.sliceTo(&banner, 0));
        return .{ .ptr = self, .vtable = &vtable, .dialect = .{
            .quote = '"',
            // OFFSET and FETCH came with 12c; a version not told pages the old way.
            .paging = if (major >= 12) .fetch_first else .rownum,
            .row_id = "ROWID",
            .row_id_text = true,
            .row_id_qualified = true,
            .key_first = true,
            .counts_slowly = true,
            .ddl = .oracle,
        } };
    }

    fn connect(self: *OracleConn, o: Options) !void {
        const a = self.a;
        if (a.OCIEnvNlsCreate(&self.env, oci.threaded, null, null, null, null, 0, null, oci.charset_utf8, oci.charset_utf8) != oci.success)
            return self.failWith("Oracle's client couldn't start (OCIEnvNlsCreate failed)");
        if (a.OCIHandleAlloc(self.env, &self.err, oci.htype_error, 0, null) != oci.success or
            a.OCIHandleAlloc(self.env, &self.break_err, oci.htype_error, 0, null) != oci.success)
            return self.failWith("Oracle's client couldn't start (no error handle)");
        var arena: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena.deinit();
        const db = (try sql_text.descriptor(arena.allocator(), o.host, o.port, o.service, o.tcps)) orelse
            return self.failWith("The host or service name holds a character Oracle can't take");
        const rc = a.OCILogon2(self.env, self.err, &self.svc, o.user.ptr, @intCast(o.user.len), o.password.ptr, @intCast(o.password.len), db.ptr, @intCast(db.len), 0);
        // With info: the password expires soon, and the session is open.
        if (rc != oci.success and rc != oci.success_with_info) {
            self.svc = null;
            return self.failOci();
        }
        for (session_setup) |s| {
            var r = try run(self, self.gpa, s, &.{});
            r.deinit();
        }
        // Being without it costs only the printed lines, not the login.
        for (output.enable_statements) |s| {
            self.exec(s, 0) catch continue;
            self.output_on = true;
            break;
        }
    }

    fn takeOutput(ptr: *anyopaque, gpa: std.mem.Allocator) ?[]u8 {
        const self = from(ptr);
        if (!self.output_on or self.broken) return null;
        return output.read(self.a, self.svc, self.err, gpa);
    }

    fn freeHandles(self: *OracleConn) void {
        if (self.svc != null) _ = self.a.OCILogoff(self.svc, self.err);
        if (self.env != null) _ = self.a.OCIHandleFree(self.env, oci.htype_env);
        self.svc = null;
        self.env = null;
    }

    fn failWith(self: *OracleConn, msg: []const u8) error{Failed} {
        self.err_len = @min(msg.len, self.err_buf.len);
        @memcpy(self.err_buf[0..self.err_len], msg[0..self.err_len]);
        return error.Failed;
    }

    /// The last OCI error as the message; notes a lost connection.
    fn failOci(self: *OracleConn) error{Failed} {
        var code: i32 = 0;
        @memset(&self.err_buf, 0);
        if (self.a.OCIErrorGet(self.err, 1, null, &code, &self.err_buf, self.err_buf.len, oci.htype_error) != oci.success)
            return self.failWith("Oracle reported an error it couldn't describe");
        self.err_len = std.mem.trimEnd(u8, std.mem.sliceTo(&self.err_buf, 0), " \r\n").len;
        switch (code) {
            28, 1012, 1033, 1034, 1089, 1092, 3113, 3114, 3135, 12571 => self.broken = true,
            // Stopped: the next call needs the channel cleared.
            1013 => _ = self.a.OCIReset(self.svc, self.err),
            else => {},
        }
        return error.Failed;
    }

    fn from(ptr: *anyopaque) *OracleConn {
        return @ptrCast(@alignCast(ptr));
    }

    fn close(ptr: *anyopaque) void {
        const self = from(ptr);
        // Whatever a transaction left undone isn't kept.
        self.freeHandles();
        self.gpa.destroy(self);
    }

    fn lastError(ptr: *anyopaque) []const u8 {
        const self = from(ptr);
        return self.err_buf[0..self.err_len];
    }

    fn alive(ptr: *anyopaque) bool {
        return !from(ptr).broken;
    }

    fn interrupt(ptr: *anyopaque) void {
        const self = from(ptr);
        if (self.running.load(.acquire)) _ = self.a.OCIBreak(self.svc, self.break_err);
    }

    /// Executes a statement with no rows to read.
    fn exec(self: *OracleConn, text: []const u8, mode: u32) error{Failed}!void {
        var stmt: H = null;
        if (self.a.OCIStmtPrepare2(self.svc, &stmt, self.err, text.ptr, @intCast(text.len), null, 0, oci.ntv_syntax, 0) != oci.success) return self.failOci();
        defer _ = self.a.OCIStmtRelease(stmt, self.err, null, 0, 0);
        const rc = self.a.OCIStmtExecute(self.svc, stmt, self.err, 1, 0, null, null, mode);
        if (rc != oci.success and rc != oci.success_with_info) return self.failOci();
    }

    fn run(ptr: *anyopaque, gpa: std.mem.Allocator, sql: []const u8, params: []const driver.Param) Error!driver.ResultSet {
        const self = from(ptr);
        if (self.broken) return self.failWith("The connection to the server was lost; reconnect");
        var result: driver.ResultSet = .init(gpa);
        errdefer result.deinit();
        const ar = result.arena.allocator();
        const st = sql_text.statement(try driver.interpolate(ar, sql, params));
        self.running.store(true, .release);
        defer self.running.store(false, .release);
        switch (st.kind) {
            .begin => {
                self.in_tx = true;
                return result;
            },
            .commit, .rollback => self.in_tx = false,
            .other => {},
        }
        if (sql_text.planTarget(st.text)) |target| {
            try self.explainPlan(gpa, target, &result);
            return result;
        }
        // A fresh read-only transaction, so each statement sees current data.
        if (self.read_only) {
            try self.exec("ROLLBACK", 0);
            try self.exec("SET TRANSACTION READ ONLY", 0);
        }
        try self.execute(gpa, st.text, &result);
        return result;
    }

    /// The plan of `target`, which doesn't run, as rows of text. EXPLAIN PLAN
    /// writes to PLAN_TABLE, so it can't sit in a read-only transaction, and
    /// what it wrote is undone here.
    fn explainPlan(self: *OracleConn, gpa: std.mem.Allocator, target: []const u8, result: *driver.ResultSet) Error!void {
        if (self.read_only) try self.exec("ROLLBACK", 0);
        self.exec("SAVEPOINT mydb_plan", 0) catch return self.planFailed();
        defer self.exec(if (self.in_tx) "ROLLBACK TO mydb_plan" else "ROLLBACK", 0) catch {};
        const text = try std.fmt.allocPrint(result.arena.allocator(), "EXPLAIN PLAN SET STATEMENT_ID = '" ++ plan_id ++ "' FOR {s}", .{target});
        self.exec(text, 0) catch return self.planFailed();
        try self.execute(gpa, "SELECT PLAN_TABLE_OUTPUT FROM TABLE(DBMS_XPLAN.DISPLAY(NULL, '" ++ plan_id ++ "', 'TYPICAL'))", result);
    }

    /// The error of EXPLAIN PLAN, said plainly on a standby.
    fn planFailed(self: *OracleConn) error{Failed} {
        if (std.mem.indexOf(u8, self.err_buf[0..self.err_len], "ORA-16000") == null) return error.Failed;
        return self.failWith("EXPLAIN PLAN writes to PLAN_TABLE, which a read-only database or standby can't (ORA-16000). On a standby, DBMS_XPLAN.DISPLAY_CURSOR('sql_id') shows the plan of a statement that has run, with access to V$SQL_PLAN.");
    }

    /// Runs one statement as it is, its rows going into `result`.
    fn execute(self: *OracleConn, gpa: std.mem.Allocator, text: []const u8, result: *driver.ResultSet) Error!void {
        var stmt: H = null;
        if (self.a.OCIStmtPrepare2(self.svc, &stmt, self.err, text.ptr, @intCast(text.len), null, 0, oci.ntv_syntax, 0) != oci.success) return self.failOci();
        defer _ = self.a.OCIStmtRelease(stmt, self.err, null, 0, 0);
        var kind: u16 = 0;
        _ = self.a.OCIAttrGet(stmt, oci.htype_stmt, &kind, null, oci.attr_stmt_type, self.err);
        const select = kind == oci.stmt_select;
        if (select) {
            var prefetch: u32 = 500;
            _ = self.a.OCIAttrSet(stmt, oci.htype_stmt, &prefetch, 0, oci.attr_prefetch_rows, self.err);
        }
        const mode: u32 = if (self.in_tx or self.read_only or select) 0 else oci.commit_on_success;
        const rc = self.a.OCIStmtExecute(self.svc, stmt, self.err, if (select) 0 else 1, 0, null, null, mode);
        if (rc != oci.success and rc != oci.success_with_info) return self.failOci();
        if (select) {
            try self.readRows(gpa, stmt, result);
        } else if (kind == oci.stmt_update or kind == oci.stmt_delete or kind == oci.stmt_insert or kind == oci.stmt_merge) {
            var n: u32 = 0;
            _ = self.a.OCIAttrGet(stmt, oci.htype_stmt, &n, null, oci.attr_row_count, self.err);
            result.affected = n;
        }
    }

    const Column = struct {
        buf: []u8 = &.{},
        ind: i16 = 0,
        rlen: u16 = 0,
        how: enum { text, bytes, none } = .text,
        number: bool = false,
    };

    fn readRows(self: *OracleConn, gpa: std.mem.Allocator, stmt: H, result: *driver.ResultSet) Error!void {
        const a = self.a;
        const ar = result.arena.allocator();
        var scratch: std.heap.ArenaAllocator = .init(gpa);
        defer scratch.deinit();
        var count: u32 = 0;
        if (a.OCIAttrGet(stmt, oci.htype_stmt, &count, null, oci.attr_param_count, self.err) != oci.success) return self.failOci();
        const cols = try scratch.allocator().alloc(Column, count);
        const names = try ar.alloc([]const u8, count);
        for (cols, names, 1..) |*col, *name, pos| {
            col.* = .{};
            var param: H = null;
            if (a.OCIParamGet(stmt, oci.htype_stmt, self.err, &param, @intCast(pos)) != oci.success) return self.failOci();
            defer _ = a.OCIDescriptorFree(param, oci.dtype_param);
            var ty: u16 = 0;
            var size: u16 = 0;
            var name_ptr: ?[*]const u8 = null;
            var name_len: u32 = 0;
            _ = a.OCIAttrGet(param, oci.dtype_param, &ty, null, oci.attr_data_type, self.err);
            _ = a.OCIAttrGet(param, oci.dtype_param, &size, null, oci.attr_data_size, self.err);
            _ = a.OCIAttrGet(param, oci.dtype_param, @ptrCast(&name_ptr), &name_len, oci.attr_name, self.err);
            name.* = if (name_ptr) |p| try ar.dupe(u8, p[0..name_len]) else "?";
            col.number = ty == oci.sqlt_num or ty == oci.sqlt_ibfloat or ty == oci.sqlt_ibdouble;
            var dty: u16 = oci.sqlt_str;
            var len: usize = @max(@as(usize, size) * 4 + 1, 128);
            switch (ty) {
                oci.sqlt_clob, oci.sqlt_lng => len = long_len,
                oci.sqlt_blob, oci.sqlt_lbi => {
                    dty = oci.sqlt_bin;
                    len = blob_len;
                    col.how = .bytes;
                },
                oci.sqlt_bfile, oci.sqlt_cfile, oci.sqlt_nty, oci.sqlt_ref, oci.sqlt_rset => col.how = .none,
                else => {},
            }
            if (col.how == .none) continue;
            col.buf = try scratch.allocator().alloc(u8, len);
        }
        for (cols, 1..) |*col, pos| {
            if (col.how == .none) continue;
            var def: H = null;
            const dty: u16 = if (col.how == .bytes) oci.sqlt_bin else oci.sqlt_str;
            if (a.OCIDefineByPos(stmt, &def, self.err, @intCast(pos), col.buf.ptr, @intCast(col.buf.len), dty, &col.ind, &col.rlen, null, 0) != oci.success) return self.failOci();
        }
        // The paging wrapper's own column isn't the table's.
        const shown = if (count > 0 and std.mem.eql(u8, names[count - 1], driver.rownum_column)) count - 1 else count;
        result.columns = names[0..shown];
        var cells: std.ArrayList(driver.Cell) = .empty;
        while (true) {
            const rc = a.OCIStmtFetch2(stmt, self.err, 1, oci.fetch_next, 0, 0);
            if (rc == oci.no_data) break;
            // With info: a cell was cut short, which its text shows.
            if (rc != oci.success and rc != oci.success_with_info) return self.failOci();
            if (result.row_count >= driver.rowLimit()) {
                result.truncated = true;
                break;
            }
            for (cols[0..shown]) |*col| try cells.append(ar, try cellOf(ar, col));
            result.row_count += 1;
        }
        result.cells = cells.items;
    }

    fn cellOf(ar: std.mem.Allocator, col: *const Column) error{OutOfMemory}!driver.Cell {
        if (col.how == .none) return .{ .text = opaque_text };
        if (col.ind == -1) return .{ .text = "NULL", .is_null = true };
        const cut = col.ind != 0;
        if (col.how == .bytes) {
            const n = @min(col.rlen, col.buf.len);
            return .{ .text = try std.fmt.allocPrint(ar, "0x{X}{s}", .{ col.buf[0..n], if (cut) "…" else "" }) };
        }
        const s = std.mem.sliceTo(col.buf, 0);
        return .{ .text = if (cut) try std.fmt.allocPrint(ar, "{s}…", .{s}) else try ar.dupe(u8, s), .number = col.number };
    }

    fn query(self: *OracleConn, sql: []const u8, params: []const driver.Param) Error!driver.ResultSet {
        return run(self, self.gpa, sql, params);
    }

    /// NUM_ROWS, as of the table's last statistics.
    fn estimateRows(ptr: *anyopaque, table: []const u8) ?usize {
        var r = from(ptr).query("SELECT NUM_ROWS FROM ALL_TABLES WHERE OWNER = " ++ current_schema ++ " AND TABLE_NAME = ?", &.{.{ .text = table }}) catch return null;
        defer r.deinit();
        if (r.row_count == 0 or r.cell(0, 0).is_null) return null;
        return std.fmt.parseInt(usize, r.cell(0, 0).text, 10) catch null;
    }

    /// Tables, views and the schema's synonyms (read only, like views).
    fn tables(ptr: *anyopaque, arena: std.mem.Allocator) Error![]driver.TableInfo {
        var r = try from(ptr).query(
            "SELECT TABLE_NAME, 'T' FROM ALL_TABLES WHERE OWNER = " ++ current_schema ++ " AND NESTED = 'NO' AND SECONDARY = 'N' AND DROPPED = 'NO' AND (IOT_TYPE IS NULL OR IOT_TYPE = 'IOT')" ++
                " UNION ALL SELECT VIEW_NAME, 'V' FROM ALL_VIEWS WHERE OWNER = " ++ current_schema ++
                " UNION ALL SELECT SYNONYM_NAME, 'V' FROM ALL_SYNONYMS WHERE OWNER = " ++ current_schema ++ " ORDER BY 2, 1",
            &.{},
        );
        defer r.deinit();
        const out = try arena.alloc(driver.TableInfo, r.row_count);
        for (out, 0..) |*o, i| o.* = .{ .name = try arena.dupe(u8, r.cell(i, 0).text), .kind = if (std.mem.eql(u8, r.cell(i, 1).text, "V")) .view else .table };
        return out;
    }

    fn columns(ptr: *anyopaque, arena: std.mem.Allocator, table: []const u8) Error![]driver.ColumnInfo {
        var r = try from(ptr).query(
            "SELECT c.COLUMN_NAME, c.DATA_TYPE || CASE WHEN c.DATA_TYPE IN ('VARCHAR2', 'CHAR', 'NVARCHAR2', 'NCHAR') THEN '(' || c.CHAR_LENGTH || ')'" ++
                " WHEN c.DATA_TYPE = 'RAW' THEN '(' || c.DATA_LENGTH || ')'" ++
                " WHEN c.DATA_TYPE = 'NUMBER' AND c.DATA_PRECISION IS NOT NULL THEN '(' || c.DATA_PRECISION || ',' || c.DATA_SCALE || ')' END," ++
                " c.NULLABLE, c.DATA_DEFAULT, CASE WHEN EXISTS (SELECT 1 FROM ALL_CONSTRAINTS k JOIN ALL_CONS_COLUMNS kc ON kc.OWNER = k.OWNER AND kc.CONSTRAINT_NAME = k.CONSTRAINT_NAME" ++
                " WHERE k.CONSTRAINT_TYPE = 'P' AND k.OWNER = c.OWNER AND k.TABLE_NAME = c.TABLE_NAME AND kc.COLUMN_NAME = c.COLUMN_NAME) THEN 1 ELSE 0 END" ++
                " FROM ALL_TAB_COLUMNS c WHERE c.OWNER = " ++ current_schema ++ " AND c.TABLE_NAME = ? ORDER BY c.COLUMN_ID",
            &.{.{ .text = table }},
        );
        defer r.deinit();
        const out = try arena.alloc(driver.ColumnInfo, r.row_count);
        for (out, 0..) |*o, i| {
            const def = std.mem.trim(u8, r.cell(i, 3).text, " \t\r\n");
            o.* = .{
                .name = try arena.dupe(u8, r.cell(i, 0).text),
                .type_name = try arena.dupe(u8, r.cell(i, 1).text),
                .not_null = std.mem.eql(u8, r.cell(i, 2).text, "N"),
                .default = if (r.cell(i, 3).is_null) null else try arena.dupe(u8, def),
                .primary_key = std.mem.eql(u8, r.cell(i, 4).text, "1"),
            };
        }
        return out;
    }

    fn indexes(ptr: *anyopaque, arena: std.mem.Allocator, table: []const u8) Error![]driver.IndexInfo {
        var r = from(ptr).query(
            "SELECT i.INDEX_NAME, i.UNIQUENESS, c.COLUMN_NAME FROM ALL_INDEXES i JOIN ALL_IND_COLUMNS c ON c.INDEX_OWNER = i.OWNER AND c.INDEX_NAME = i.INDEX_NAME" ++
                " WHERE i.TABLE_OWNER = " ++ current_schema ++ " AND i.TABLE_NAME = ? ORDER BY i.INDEX_NAME, c.COLUMN_POSITION",
            &.{.{ .text = table }},
        ) catch return &.{};
        defer r.deinit();
        var out: std.ArrayList(driver.IndexInfo) = .empty;
        for (0..r.row_count) |i| {
            const name = r.cell(i, 0).text;
            const col = r.cell(i, 2).text;
            if (out.items.len > 0 and std.mem.eql(u8, out.items[out.items.len - 1].name, name)) {
                const last = &out.items[out.items.len - 1];
                last.columns = try std.fmt.allocPrint(arena, "{s}, {s}", .{ last.columns, col });
            } else try out.append(arena, .{ .name = try arena.dupe(u8, name), .unique = std.mem.eql(u8, r.cell(i, 1).text, "UNIQUE"), .columns = try arena.dupe(u8, col) });
        }
        return out.items;
    }

    fn foreignKeys(ptr: *anyopaque, arena: std.mem.Allocator, table: []const u8) Error![]driver.ForeignKey {
        var r = from(ptr).query(
            "SELECT c.COLUMN_NAME, rc.TABLE_NAME, rc.COLUMN_NAME FROM ALL_CONSTRAINTS k" ++
                " JOIN ALL_CONS_COLUMNS c ON c.OWNER = k.OWNER AND c.CONSTRAINT_NAME = k.CONSTRAINT_NAME" ++
                " JOIN ALL_CONS_COLUMNS rc ON rc.OWNER = k.R_OWNER AND rc.CONSTRAINT_NAME = k.R_CONSTRAINT_NAME AND rc.POSITION = c.POSITION" ++
                " WHERE k.CONSTRAINT_TYPE = 'R' AND k.OWNER = " ++ current_schema ++ " AND k.TABLE_NAME = ?",
            &.{.{ .text = table }},
        ) catch return &.{};
        defer r.deinit();
        const out = try arena.alloc(driver.ForeignKey, r.row_count);
        for (out, 0..) |*o, i| o.* = .{ .column = try arena.dupe(u8, r.cell(i, 0).text), .ref_table = try arena.dupe(u8, r.cell(i, 1).text), .ref_column = try arena.dupe(u8, r.cell(i, 2).text) };
        return out;
    }

    fn comments(ptr: *anyopaque, arena: std.mem.Allocator, table: []const u8) Error![]driver.ColumnComment {
        var r = from(ptr).query("SELECT COLUMN_NAME, COMMENTS FROM ALL_COL_COMMENTS WHERE OWNER = " ++ current_schema ++ " AND TABLE_NAME = ? AND COMMENTS IS NOT NULL", &.{.{ .text = table }}) catch return &.{};
        defer r.deinit();
        return driver.commentsFrom(arena, &r);
    }

    fn tableComments(ptr: *anyopaque, arena: std.mem.Allocator) Error![]driver.ColumnComment {
        var r = from(ptr).query("SELECT TABLE_NAME, COMMENTS FROM ALL_TAB_COMMENTS WHERE OWNER = " ++ current_schema ++ " AND COMMENTS IS NOT NULL", &.{}) catch return &.{};
        defer r.deinit();
        return driver.commentsFrom(arena, &r);
    }

    fn referencing(ptr: *anyopaque, arena: std.mem.Allocator, table: []const u8) Error![]driver.Reference {
        var r = from(ptr).query(
            "SELECT k.TABLE_NAME, c.COLUMN_NAME, rc.COLUMN_NAME FROM ALL_CONSTRAINTS k" ++
                " JOIN ALL_CONSTRAINTS p ON p.OWNER = k.R_OWNER AND p.CONSTRAINT_NAME = k.R_CONSTRAINT_NAME" ++
                " JOIN ALL_CONS_COLUMNS c ON c.OWNER = k.OWNER AND c.CONSTRAINT_NAME = k.CONSTRAINT_NAME" ++
                " JOIN ALL_CONS_COLUMNS rc ON rc.OWNER = p.OWNER AND rc.CONSTRAINT_NAME = p.CONSTRAINT_NAME AND rc.POSITION = c.POSITION" ++
                " WHERE k.CONSTRAINT_TYPE = 'R' AND k.OWNER = " ++ current_schema ++ " AND p.OWNER = " ++ current_schema ++ " AND p.TABLE_NAME = ? ORDER BY 1, 2",
            &.{.{ .text = table }},
        ) catch return &.{};
        defer r.deinit();
        return driver.referencesFrom(arena, &r);
    }

    /// Names only: a query that reads the source stands for the definition,
    /// since reading every unit's source at connect can be slow.
    fn routines(ptr: *anyopaque, arena: std.mem.Allocator) Error![]driver.Routine {
        var r = from(ptr).query(
            "SELECT o.OBJECT_NAME, o.OBJECT_TYPE, t.TABLE_NAME FROM ALL_OBJECTS o LEFT JOIN ALL_TRIGGERS t ON t.OWNER = o.OWNER AND t.TRIGGER_NAME = o.OBJECT_NAME" ++
                " WHERE o.OWNER = " ++ current_schema ++ " AND o.OBJECT_TYPE IN ('PROCEDURE', 'FUNCTION', 'PACKAGE', 'TRIGGER') ORDER BY o.OBJECT_TYPE, o.OBJECT_NAME",
            &.{},
        ) catch return &.{};
        defer r.deinit();
        const out = try arena.alloc(driver.Routine, r.row_count);
        for (out, 0..) |*o, i| {
            const name = try arena.dupe(u8, r.cell(i, 0).text);
            const kind = r.cell(i, 1).text;
            o.* = .{
                .name = name,
                .kind = try std.ascii.allocLowerString(arena, kind),
                .table = if (r.cell(i, 2).is_null) "" else try arena.dupe(u8, r.cell(i, 2).text),
                .definition = try std.fmt.allocPrint(arena, "SELECT TEXT FROM ALL_SOURCE WHERE OWNER = " ++ current_schema ++ " AND NAME = '{s}' AND TYPE = '{s}' ORDER BY LINE", .{ name, kind }),
            };
        }
        return out;
    }

    fn ddl(ptr: *anyopaque, arena: std.mem.Allocator, table: []const u8) Error!?[]const u8 {
        var r = from(ptr).query(
            "SELECT DBMS_METADATA.GET_DDL(OBJECT_TYPE, OBJECT_NAME, OWNER) FROM ALL_OBJECTS WHERE OWNER = " ++ current_schema ++ " AND OBJECT_NAME = ? AND OBJECT_TYPE IN ('TABLE', 'VIEW')",
            &.{.{ .text = table }},
        ) catch return null;
        defer r.deinit();
        if (r.row_count == 0 or r.cell(0, 0).is_null) return null;
        return try arena.dupe(u8, std.mem.trim(u8, r.cell(0, 0).text, " \t\r\n"));
    }

    fn schemas(ptr: *anyopaque, arena: std.mem.Allocator) Error!Conn.Schemas {
        const self = from(ptr);
        var r = try self.query("SELECT USERNAME FROM ALL_USERS ORDER BY USERNAME", &.{});
        defer r.deinit();
        var cur = try self.query("SELECT " ++ current_schema ++ " FROM DUAL", &.{});
        defer cur.deinit();
        const names = try arena.alloc([]const u8, r.row_count);
        for (names, 0..) |*n, i| n.* = try arena.dupe(u8, r.cell(i, 0).text);
        return .{ .names = names, .current = if (cur.row_count > 0) try arena.dupe(u8, cur.cell(0, 0).text) else "" };
    }

    fn useSchema(ptr: *anyopaque, name: []const u8) Error!void {
        const self = from(ptr);
        const quoted = try driver.quote(self.gpa, name, '"');
        defer self.gpa.free(quoted);
        const sql = try std.fmt.allocPrint(self.gpa, "ALTER SESSION SET CURRENT_SCHEMA = {s}", .{quoted});
        defer self.gpa.free(sql);
        var r = try self.query(sql, &.{});
        r.deinit();
    }
};

test "oracle's client loads and reports a refused connection" {
    var why: [1024]u8 = undefined;
    var len: usize = 0;
    // Nothing listens on this port of this machine: no server is reached.
    if (oci.load(std.testing.io) == null) return error.SkipZigTest;
    const conn = OracleConn.open(std.testing.allocator, std.testing.io, .{ .host = "127.0.0.1", .port = 1, .user = "nobody", .password = "x", .service = "none" }, &why, &len) catch {
        try std.testing.expect(std.mem.indexOf(u8, why[0..len], "ORA-") != null or std.mem.indexOf(u8, why[0..len], "TNS-") != null);
        return;
    };
    conn.close();
    return error.TestUnexpectedResult;
}
