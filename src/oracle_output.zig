//! What PL/SQL printed with DBMS_OUTPUT. A session's lines wait on the server
//! until read, so `enable` turns the buffer on at login, and `read` takes the
//! lines of the statement just run, one call per line.
const std = @import("std");
const oci = @import("oracle_api.zig");

const H = oci.H;

/// NULL means no limit; before 10gR2 it has to be a size.
pub const enable_statements = [_][]const u8{
    "BEGIN DBMS_OUTPUT.ENABLE(NULL); END;",
    "BEGIN DBMS_OUTPUT.ENABLE(1000000); END;",
};
const purge_statement = "BEGIN DBMS_OUTPUT.DISABLE; DBMS_OUTPUT.ENABLE(NULL); END;";
const get_line = "BEGIN DBMS_OUTPUT.GET_LINE(:1, :2); END;";

const max_lines = 10_000;
const max_bytes = 256 * 1024;
/// A line of DBMS_OUTPUT holds at most this, with room to end it.
const line_size = 32768;

/// Lines gathered up to a limit.
pub const Collector = struct {
    out: std.ArrayList(u8) = .empty,
    lines: usize = 0,
    cut: bool = false,

    /// Adds a line; false once there is no room for more.
    pub fn add(s: *Collector, gpa: std.mem.Allocator, line: []const u8) error{OutOfMemory}!bool {
        if (s.lines >= max_lines or s.out.items.len + line.len + 1 > max_bytes) {
            s.cut = true;
            return false;
        }
        try s.out.appendSlice(gpa, line);
        try s.out.append(gpa, '\n');
        s.lines += 1;
        return true;
    }

    /// The text, owned by the caller; null when nothing was printed.
    pub fn finish(s: *Collector, gpa: std.mem.Allocator) ?[]u8 {
        if (s.cut) s.out.appendSlice(gpa, "… the rest of the output was cut off\n") catch {};
        if (s.lines == 0 and !s.cut) {
            s.out.deinit(gpa);
            return null;
        }
        s.out.shrinkRetainingCapacity(s.out.items.len - 1);
        return s.out.toOwnedSlice(gpa) catch null;
    }
};

/// The lines waiting on this session. A failure ends the reading: what was
/// read still shows, and the statement's own outcome isn't touched.
pub fn read(a: *const oci.Api, svc: H, err: H, gpa: std.mem.Allocator) ?[]u8 {
    var stmt: H = null;
    if (a.OCIStmtPrepare2(svc, &stmt, err, get_line.ptr, get_line.len, null, 0, oci.ntv_syntax, 0) != oci.success) return null;
    defer _ = a.OCIStmtRelease(stmt, err, null, 0, 0);
    const line = gpa.alloc(u8, line_size) catch return null;
    defer gpa.free(line);
    var status: i32 = 0;
    var ind: i16 = 0;
    var bind_line: H = null;
    var bind_status: H = null;
    if (a.OCIBindByPos(stmt, &bind_line, err, 1, line.ptr, line_size, oci.sqlt_str, &ind, null, null, 0, null, 0) != oci.success) return null;
    if (a.OCIBindByPos(stmt, &bind_status, err, 2, &status, @sizeOf(i32), oci.sqlt_int, null, null, null, 0, null, 0) != oci.success) return null;
    var got: Collector = .{};
    while (true) {
        line[0] = 0;
        ind = 0;
        status = 0;
        const rc = a.OCIStmtExecute(svc, stmt, err, 1, 0, null, null, 0);
        if ((rc != oci.success and rc != oci.success_with_info) or status != 0) break;
        const text = if (ind == -1) "" else std.mem.sliceTo(line, 0);
        const more = got.add(gpa, text) catch break;
        if (more) continue;
        // What couldn't be taken mustn't show up with the next statement.
        purge(a, svc, err);
        break;
    }
    return got.finish(gpa);
}

fn purge(a: *const oci.Api, svc: H, err: H) void {
    var stmt: H = null;
    if (a.OCIStmtPrepare2(svc, &stmt, err, purge_statement.ptr, purge_statement.len, null, 0, oci.ntv_syntax, 0) != oci.success) return;
    defer _ = a.OCIStmtRelease(stmt, err, null, 0, 0);
    _ = a.OCIStmtExecute(svc, stmt, err, 1, 0, null, null, 0);
}

test "lines are gathered up to a limit, and none is no output" {
    const gpa = std.testing.allocator;
    var none: Collector = .{};
    try std.testing.expect(none.finish(gpa) == null);

    var two: Collector = .{};
    try std.testing.expect(try two.add(gpa, "một"));
    try std.testing.expect(try two.add(gpa, ""));
    const text = two.finish(gpa).?;
    defer gpa.free(text);
    try std.testing.expectEqualStrings("một\n", text);

    var many: Collector = .{};
    var n: usize = 0;
    while (try many.add(gpa, "x")) n += 1;
    try std.testing.expectEqual(@as(usize, max_lines), n);
    const cut = many.finish(gpa).?;
    defer gpa.free(cut);
    try std.testing.expect(std.mem.endsWith(u8, cut, "cut off"));
}
