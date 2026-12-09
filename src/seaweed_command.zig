//! The command lines of a SeaweedFS connection: read into what they ask,
//! with whole paths, and judged by whether they only read.
const std = @import("std");
const safety = @import("safety.zig");

pub const help = "Commands: ls [folder] [pattern], stat <path>, cat <file>, mkdir <folder>, mv <from> <to>, rm [-r] <path>, upload <local file> <path>, download <file> <local file>";

pub const Command = union(enum) {
    ls: struct { path: []const u8, pattern: []const u8 },
    stat: []const u8,
    cat: []const u8,
    mkdir: []const u8,
    mv: struct { from: []const u8, to: []const u8 },
    rm: struct { path: []const u8, recursive: bool },
    upload: struct { local: []const u8, remote: []const u8 },
    download: struct { remote: []const u8, local: []const u8 },
};

/// Splits a line into words. Quotes keep spaces in; a backslash is only
/// itself, as Windows paths have them.
fn words(a: std.mem.Allocator, line: []const u8) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var i: usize = 0;
    while (true) {
        while (i < line.len and std.ascii.isWhitespace(line[i])) i += 1;
        if (i >= line.len) return out.items;
        const start = i;
        if (line[i] == '"' or line[i] == '\'') {
            const end = std.mem.indexOfScalarPos(u8, line, start + 1, line[start]) orelse line.len;
            try out.append(a, line[start + 1 .. end]);
            i = @min(end + 1, line.len);
        } else {
            while (i < line.len and !std.ascii.isWhitespace(line[i])) i += 1;
            try out.append(a, line[start..i]);
        }
    }
}

/// `path` from `folder`, whole: no `.`, `..` or slash at the end.
pub fn resolve(a: std.mem.Allocator, folder: []const u8, path: []const u8) error{OutOfMemory}![]const u8 {
    return std.fs.path.resolvePosix(a, &.{ "/", folder, path });
}

pub fn parse(a: std.mem.Allocator, folder: []const u8, line: []const u8) error{ OutOfMemory, Unknown, Root }!Command {
    const w = try words(a, line);
    if (w.len == 0) return error.Unknown;
    const is = std.ascii.eqlIgnoreCase;
    const verb = w[0];
    const args = w[1..];
    if (is(verb, "ls") and args.len <= 2) return .{ .ls = .{
        .path = try resolve(a, folder, if (args.len > 0) args[0] else ""),
        .pattern = if (args.len > 1) args[1] else "",
    } };
    if (args.len == 1) {
        const path = try resolve(a, folder, args[0]);
        if (is(verb, "stat")) return .{ .stat = path };
        if (is(verb, "cat")) return .{ .cat = path };
        if (is(verb, "mkdir")) return .{ .mkdir = path };
    }
    if (is(verb, "rm") and args.len > 0) {
        const recursive = is(args[0], "-r") or is(args[0], "-rf");
        if (args.len != @as(usize, if (recursive) 2 else 1)) return error.Unknown;
        const path = try resolve(a, folder, args[args.len - 1]);
        if (std.mem.eql(u8, path, "/")) return error.Root;
        return .{ .rm = .{ .path = path, .recursive = recursive } };
    }
    if (args.len != 2) return error.Unknown;
    if (is(verb, "mv")) {
        const from = try resolve(a, folder, args[0]);
        const to = try resolve(a, folder, args[1]);
        if (std.mem.eql(u8, from, "/") or std.mem.eql(u8, to, "/")) return error.Root;
        return .{ .mv = .{ .from = from, .to = to } };
    }
    if (is(verb, "upload")) {
        // To a folder (a slash at the end): the file keeps its name.
        const name = if (std.mem.endsWith(u8, args[1], "/")) std.fs.path.basenameWindows(args[0]) else "";
        const remote = try resolve(a, try resolve(a, folder, args[1]), name);
        if (std.mem.eql(u8, remote, "/")) return error.Root;
        return .{ .upload = .{ .local = args[0], .remote = remote } };
    }
    if (is(verb, "download")) return .{ .download = .{ .remote = try resolve(a, folder, args[0]), .local = args[1] } };
    return error.Unknown;
}

fn first(line: []const u8) []const u8 {
    var it = std.mem.tokenizeAny(u8, line, " \t\r\n");
    return it.next() orelse "";
}

/// Commands that change nothing on the filer.
pub fn isRead(line: []const u8) bool {
    for ([_][]const u8{ "ls", "stat", "cat", "download" }) |r| if (std.ascii.eqlIgnoreCase(first(line), r)) return true;
    return false;
}

/// Commands that can lose data: they ask even with Safe Mode off. An
/// upload can land on a file that is there.
pub fn isDangerous(line: []const u8) bool {
    for ([_][]const u8{ "rm", "upload" }) |r| if (std.ascii.eqlIgnoreCase(first(line), r)) return true;
    return false;
}

/// What Safe Mode says of running `lines`.
pub fn verdict(level: safety.Level, lines: []const []const u8) safety.Verdict {
    var v: safety.Verdict = .run;
    for (lines) |line| {
        if (isRead(line)) continue;
        const this: safety.Verdict = switch (level) {
            .read_only => .refuse,
            .confirm_writes => .confirm,
            .off => if (isDangerous(line)) .confirm else .run,
        };
        v = @enumFromInt(@max(@intFromEnum(v), @intFromEnum(this)));
    }
    return v;
}

/// The command that opens `name` (a folder's ends in a slash) of `folder`.
pub fn opening(a: std.mem.Allocator, folder: []const u8, name: []const u8) ![]const u8 {
    const verb = if (std.mem.endsWith(u8, name, "/")) "ls" else "cat";
    const path = try resolve(a, folder, name);
    const q: u8 = if (std.mem.indexOfScalar(u8, path, '"') == null) '"' else '\'';
    return std.fmt.allocPrint(a, "{s} {c}{s}{c}", .{ verb, q, path, q });
}

fn escapeWith(a: std.mem.Allocator, s: []const u8, slashes: bool) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (s) |ch| {
        if (std.ascii.isAlphanumeric(ch) or std.mem.indexOfScalar(u8, "-._~", ch) != null or (slashes and ch == '/')) {
            try out.append(a, ch);
        } else try out.print(a, "%{X:0>2}", .{ch});
    }
    return out.items;
}

/// A path as a URL writes it.
pub fn escape(a: std.mem.Allocator, path: []const u8) ![]const u8 {
    return escapeWith(a, path, true);
}

/// A value of a URL's query.
pub fn escapeQuery(a: std.mem.Allocator, value: []const u8) ![]const u8 {
    return escapeWith(a, value, false);
}

test "commands with whole paths" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("/photos", (try parse(a, "/photos", "ls")).ls.path);
    const l = (try parse(a, "/", "LS photos/ *.jpg")).ls;
    try std.testing.expectEqualStrings("/photos", l.path);
    try std.testing.expectEqualStrings("*.jpg", l.pattern);
    try std.testing.expectEqualStrings("/a b/c", (try parse(a, "/x", "cat \"/a b/c\"")).cat);
    try std.testing.expectEqualStrings("/y", (try parse(a, "/x", "stat ../y")).stat);
    const up = (try parse(a, "/x", "upload \"C:\\My Files\\a.txt\" sub/")).upload;
    try std.testing.expectEqualStrings("C:\\My Files\\a.txt", up.local);
    try std.testing.expectEqualStrings("/x/sub/a.txt", up.remote);
    try std.testing.expectEqualStrings("/x/b.txt", (try parse(a, "/x", "upload C:\\a.txt b.txt")).upload.remote);
    try std.testing.expect((try parse(a, "/x", "rm -r y")).rm.recursive);
    try std.testing.expectError(error.Root, parse(a, "/x", "rm -r .."));
    try std.testing.expectError(error.Root, parse(a, "/x", "rm /"));
    try std.testing.expectError(error.Unknown, parse(a, "/x", "rm a b"));
    try std.testing.expectError(error.Unknown, parse(a, "/x", "format"));
}

test "what only reads, and what opens an entry" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expect(isRead("LS /"));
    try std.testing.expect(!isRead("rm /x") and isDangerous("rm /x"));
    try std.testing.expect(!isRead("mv a b") and !isDangerous("mv a b"));
    try std.testing.expectEqual(safety.Verdict.run, verdict(.read_only, &.{ "ls /", "cat /x" }));
    try std.testing.expectEqual(safety.Verdict.refuse, verdict(.read_only, &.{ "ls /", "mkdir /x" }));
    try std.testing.expectEqual(safety.Verdict.confirm, verdict(.off, &.{"rm /x"}));
    try std.testing.expectEqualStrings("ls \"/a/b\"", try opening(a, "/a", "b/"));
    try std.testing.expectEqualStrings("cat '/a/\"q\".txt'", try opening(a, "/a", "\"q\".txt"));
    try std.testing.expectEqualStrings("/a%20b/%C3%A9%3F", try escape(a, "/a b/é?"));
    try std.testing.expectEqualStrings("%2Fa%2Bb", try escapeQuery(a, "/a+b"));
}
