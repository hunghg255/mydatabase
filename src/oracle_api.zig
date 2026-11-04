//! Oracle's OCI, from the Instant Client the user has: `MYDATABASE_ORACLE`
//! (the folder or the file), the system's search path, then
//! `C:\oracle\instantclient*` and `C:\instantclient*`. Loaded at run time:
//! nothing is compiled or linked.
const std = @import("std");
const builtin = @import("builtin");
const dynlib = @import("dynlib.zig");

pub const H = ?*anyopaque;

pub const htype_env = 1;
pub const htype_error = 2;
pub const htype_svcctx = 3;
pub const htype_stmt = 4;
pub const dtype_param = 53;

pub const attr_data_size = 1;
pub const attr_data_type = 2;
pub const attr_name = 4;
pub const attr_row_count = 9;
pub const attr_prefetch_rows = 11;
pub const attr_param_count = 18;
pub const attr_stmt_type = 24;

pub const success = 0;
pub const success_with_info = 1;
pub const no_data = 100;

pub const threaded = 1;
pub const ntv_syntax = 1;
pub const fetch_next = 2;
pub const commit_on_success = 0x20;
/// AL32UTF8, so text is UTF-8 whatever the database's character set is.
pub const charset_utf8 = 873;

pub const stmt_select = 1;
pub const stmt_update = 2;
pub const stmt_delete = 3;
pub const stmt_insert = 4;
pub const stmt_merge = 16;

/// External types a column is read as.
pub const sqlt_int = 3;
pub const sqlt_str = 5;
pub const sqlt_bin = 23;

/// Types as a column describes itself.
pub const sqlt_num = 2;
pub const sqlt_lng = 8;
pub const sqlt_lbi = 24;
pub const sqlt_ibfloat = 100;
pub const sqlt_ibdouble = 101;
pub const sqlt_nty = 108;
pub const sqlt_ref = 110;
pub const sqlt_clob = 112;
pub const sqlt_blob = 113;
pub const sqlt_bfile = 114;
pub const sqlt_cfile = 115;
pub const sqlt_rset = 116;

pub const Api = struct {
    OCIEnvNlsCreate: *const fn (env: *H, mode: u32, ctx: H, m: H, r: H, f: H, extra: usize, usr: ?*H, charset: u16, ncharset: u16) callconv(.c) i32,
    OCIHandleAlloc: *const fn (parent: H, out: *H, kind: u32, extra: usize, usr: ?*H) callconv(.c) i32,
    OCIHandleFree: *const fn (h: H, kind: u32) callconv(.c) i32,
    OCIErrorGet: *const fn (h: H, record: u32, state: ?[*]u8, code: *i32, buf: [*]u8, size: u32, kind: u32) callconv(.c) i32,
    OCILogon2: *const fn (env: H, err: H, svc: *H, user: [*]const u8, user_len: u32, pw: [*]const u8, pw_len: u32, db: [*]const u8, db_len: u32, mode: u32) callconv(.c) i32,
    OCILogoff: *const fn (svc: H, err: H) callconv(.c) i32,
    OCIServerVersion: *const fn (h: H, err: H, buf: [*]u8, size: u32, kind: u8) callconv(.c) i32,
    OCIBreak: *const fn (h: H, err: H) callconv(.c) i32,
    OCIReset: *const fn (h: H, err: H) callconv(.c) i32,
    OCIStmtPrepare2: *const fn (svc: H, stmt: *H, err: H, text: [*]const u8, len: u32, key: ?[*]const u8, key_len: u32, lang: u32, mode: u32) callconv(.c) i32,
    OCIStmtRelease: *const fn (stmt: H, err: H, key: ?[*]const u8, key_len: u32, mode: u32) callconv(.c) i32,
    OCIStmtExecute: *const fn (svc: H, stmt: H, err: H, iters: u32, off: u32, snap_in: H, snap_out: H, mode: u32) callconv(.c) i32,
    OCIStmtFetch2: *const fn (stmt: H, err: H, rows: u32, orientation: u16, offset: i32, mode: u32) callconv(.c) i32,
    OCIDefineByPos: *const fn (stmt: H, def: *H, err: H, pos: u32, value: ?*anyopaque, size: i32, dty: u16, ind: ?*i16, rlen: ?*u16, rcode: ?*u16, mode: u32) callconv(.c) i32,
    OCIBindByPos: *const fn (stmt: H, bind: *H, err: H, pos: u32, value: ?*anyopaque, size: i32, dty: u16, ind: ?*i16, alen: ?*u16, rcode: ?*u16, maxarr: u32, curele: ?*u32, mode: u32) callconv(.c) i32,
    OCIParamGet: *const fn (h: H, kind: u32, err: H, param: *H, pos: u32) callconv(.c) i32,
    OCIAttrGet: *const fn (h: H, kind: u32, value: ?*anyopaque, size: ?*u32, attr: u32, err: H) callconv(.c) i32,
    OCIAttrSet: *const fn (h: H, kind: u32, value: ?*anyopaque, size: u32, attr: u32, err: H) callconv(.c) i32,
    OCIDescriptorFree: *const fn (h: H, kind: u32) callconv(.c) i32,
};

var api: Api = undefined;
var state: std.atomic.Value(u8) = .init(0);

/// The loaded API, or null when no client is installed.
pub fn load(io: std.Io) ?*const Api {
    // 0 not tried, 1 loading, 2 loaded, 3 missing.
    while (true) switch (state.load(.acquire)) {
        2 => return &api,
        3 => return null,
        0 => if (state.cmpxchgStrong(0, 1, .acquire, .monotonic) == null) {
            state.store(if (loadOnce(io)) 2 else 3, .release);
        },
        else => std.atomic.spinLoopHint(),
    };
}

const file_name = switch (builtin.os.tag) {
    .windows => "oci.dll",
    .macos => "libclntsh.dylib",
    else => "libclntsh.so",
};

fn loadOnce(io: std.Io) bool {
    var custom: [512:0]u8 = undefined;
    if (dynlib.env("MYDATABASE_ORACLE", &custom)) |p| {
        if (std.mem.endsWith(u8, p, file_name)) return dynlib.load(Api, &api, p);
        return inFolder(p);
    }
    if (dynlib.load(Api, &api, file_name)) return true;
    if (!dynlib.windows) return false;
    for ([_][]const u8{ "C:\\oracle", "C:\\" }) |root| {
        var dir = std.Io.Dir.cwd().openDir(io, root, .{ .iterate = true }) catch continue;
        defer dir.close(io);
        var it = dir.iterate();
        while (it.next(io) catch null) |e| {
            if (e.kind != .directory or !std.ascii.startsWithIgnoreCase(e.name, "instantclient")) continue;
            var buf: [512]u8 = undefined;
            const folder = std.fmt.bufPrint(&buf, "{s}\\{s}", .{ std.mem.trimEnd(u8, root, "\\"), e.name }) catch continue;
            if (inFolder(folder)) return true;
        }
    }
    return false;
}

fn inFolder(folder: []const u8) bool {
    var buf: [512]u8 = undefined;
    const path = std.fmt.bufPrintSentinel(&buf, "{s}{c}{s}", .{ folder, std.fs.path.sep, file_name }, 0) catch return false;
    return dynlib.load(Api, &api, path);
}
