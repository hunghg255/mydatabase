//! What the command line asks for: a saved connection by name, or a file to open;
//! `mydatabase://connect/NAME` links arrive the same way. A link opens things and
//! never runs a statement.
const std = @import("std");

pub const scheme = "mydatabase://";

pub const Command = union(enum) {
    none,
    connect: []const u8,
    open: []const u8,
    help,
    version,
    /// An option or link this app doesn't know. It opens nothing for one, since a
    /// mistyped `--help` must not reach a server.
    unknown: []const u8,
};

pub const version = "0.1.0";

pub const usage =
    \\mydatabase, a desktop database client.
    \\
    \\  mydatabase                  open the app
    \\  mydatabase FILE             open a database or data file
    \\  mydatabase --connect NAME   open a saved connection
    \\  mydatabase://connect/NAME   the same, as a link
    \\  mydatabase --help           show this and leave
    \\  mydatabase --version        show the version and leave
    \\
;

/// Arguments the system adds when it starts the app.
fn fromSystem(arg: []const u8) bool {
    return std.ascii.eqlIgnoreCase(arg, "-ToastActivated") or std.mem.startsWith(u8, arg, "-psn_");
}

/// `%20` and the like in a link.
pub fn percentDecode(a: std.mem.Allocator, s: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < s.len) : (i += 1) {
        if (s[i] == '%' and i + 2 < s.len + 0 and i + 2 <= s.len - 1) {
            if (std.fmt.parseInt(u8, s[i + 1 .. i + 3], 16)) |b| {
                try out.append(a, b);
                i += 2;
                continue;
            } else |_| {}
        }
        try out.append(a, s[i]);
    }
    return out.items;
}

/// The command in the program's arguments, without its own name.
pub fn parse(a: std.mem.Allocator, args: []const []const u8) !Command {
    var found: Command = .none;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.startsWith(u8, arg, "--myzig-")) continue;
        if (fromSystem(arg)) continue;
        if (eqlAny(arg, &.{ "--help", "-h", "/?" })) return .help;
        if (eqlAny(arg, &.{ "--version", "-V" })) return .version;
        if (std.mem.eql(u8, arg, "--connect")) {
            i += 1;
            if (i == args.len) return .{ .unknown = arg };
            if (found == .none) found = .{ .connect = args[i] };
            continue;
        }
        if (std.mem.startsWith(u8, arg, scheme)) {
            const rest = arg[scheme.len..];
            const path = "connect/";
            if (std.mem.startsWith(u8, rest, path)) {
                const name = std.mem.trimEnd(u8, rest[path.len..], "/");
                if (name.len > 0) {
                    if (found == .none) found = .{ .connect = try percentDecode(a, name) };
                    continue;
                }
            }
            return .{ .unknown = arg };
        }
        if (std.mem.startsWith(u8, arg, "-")) return .{ .unknown = arg };
        if (found == .none) found = .{ .open = arg };
    }
    return found;
}

fn eqlAny(arg: []const u8, list: []const []const u8) bool {
    for (list) |x| if (std.mem.eql(u8, arg, x)) return true;
    return false;
}

/// A file's kind by its extension.
pub const FileKind = enum { database, duckdb, data, other };

pub fn fileKind(path: []const u8) FileKind {
    const ext = std.fs.path.extension(path);
    const has = struct {
        fn any(e: []const u8, list: []const []const u8) bool {
            for (list) |x| if (std.ascii.eqlIgnoreCase(e, x)) return true;
            return false;
        }
    }.any;
    if (has(ext, &.{ ".db", ".sqlite", ".sqlite3", ".db3" })) return .database;
    if (has(ext, &.{ ".duckdb", ".ddb" })) return .duckdb;
    if (has(ext, &.{ ".csv", ".tsv", ".txt", ".json", ".jsonl", ".ndjson", ".xlsx" })) return .data;
    return .other;
}

/// Makes `mydatabase://` links open this program, for this Windows user.
pub fn registerScheme(a: std.mem.Allocator, io: std.Io, exe: []const u8) !void {
    const key = "HKCU\\Software\\Classes\\mydatabase";
    const open_with = try std.fmt.allocPrint(a, "\"{s}\" \"%1\"", .{exe});
    const steps = [_][]const []const u8{
        &.{ "reg.exe", "add", key, "/ve", "/d", "URL:mydatabase", "/f" },
        &.{ "reg.exe", "add", key, "/v", "URL Protocol", "/d", "", "/f" },
        &.{ "reg.exe", "add", key ++ "\\shell\\open\\command", "/ve", "/d", open_with, "/f" },
    };
    for (steps) |argv| {
        const r = try std.process.run(a, io, .{ .argv = argv, .create_no_window = true });
        if (r.term != .exited or r.term.exited != 0) return error.RegistryRefused;
    }
}

test "what the command line says" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqual(Command.none, try parse(a, &.{}));
    try std.testing.expectEqual(Command.none, try parse(a, &.{"--myzig-snapshot=x.png"}));
    try std.testing.expectEqualStrings("Prod", (try parse(a, &.{ "--connect", "Prod" })).connect);
    try std.testing.expectEqualStrings("My DB", (try parse(a, &.{"mydatabase://connect/My%20DB/"})).connect);
    try std.testing.expectEqualStrings("mydatabase://run/DROP", (try parse(a, &.{"mydatabase://run/DROP"})).unknown);
    try std.testing.expectEqual(Command.help, try parse(a, &.{"--help"}));
    try std.testing.expectEqual(Command.help, try parse(a, &.{ "--myzig-snapshot=x.png", "--help" }));
    try std.testing.expectEqual(Command.help, try parse(a, &.{ "--connect", "Prod", "-h" }));
    try std.testing.expectEqual(Command.version, try parse(a, &.{ "a.csv", "--version" }));
    try std.testing.expectEqualStrings("--hepl", (try parse(a, &.{"--hepl"})).unknown);
    try std.testing.expectEqualStrings("--hepl", (try parse(a, &.{ "--connect", "Prod", "--hepl" })).unknown);
    try std.testing.expectEqualStrings("--connect", (try parse(a, &.{"--connect"})).unknown);
    try std.testing.expectEqual(Command.none, try parse(a, &.{"-ToastActivated"}));
    try std.testing.expectEqualStrings("a.csv", (try parse(a, &.{ "--myzig-hidden", "a.csv" })).open);
    try std.testing.expectEqual(FileKind.data, fileKind("x/A.CSV"));
    try std.testing.expectEqual(FileKind.database, fileKind("x.sqlite"));
    try std.testing.expectEqual(FileKind.other, fileKind("x.exe"));
}
