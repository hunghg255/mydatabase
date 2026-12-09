//! Reads a connection URL (`postgres://user:pw@host:5432/db?sslmode=require`)
//! into a connection's fields.
const std = @import("std");
const driver = @import("driver.zig");
const Mode = @import("transport.zig").Mode;

pub const Parsed = struct {
    kind: driver.Kind,
    host: []const u8 = "",
    port: u16 = 0,
    user: []const u8 = "",
    password: []const u8 = "",
    /// The database, service or keyspace.
    database: []const u8 = "",
    /// A file engine's path.
    path: []const u8 = "",
    tls: ?Mode = null,
};

const schemes = [_]struct { name: []const u8, kind: driver.Kind }{
    .{ .name = "postgres", .kind = .postgres },
    .{ .name = "postgresql", .kind = .postgres },
    .{ .name = "mysql", .kind = .mysql },
    .{ .name = "mariadb", .kind = .mysql },
    .{ .name = "redis", .kind = .redis },
    .{ .name = "rediss", .kind = .redis },
    .{ .name = "clickhouse", .kind = .clickhouse },
    .{ .name = "mongodb", .kind = .mongodb },
    .{ .name = "cassandra", .kind = .cassandra },
    .{ .name = "mssql", .kind = .mssql },
    .{ .name = "sqlserver", .kind = .mssql },
    .{ .name = "oracle", .kind = .oracle },
    .{ .name = "seaweedfs", .kind = .seaweedfs },
    .{ .name = "sqlite", .kind = .sqlite },
    .{ .name = "duckdb", .kind = .duckdb },
};

/// `s` with its %XX written out; null when one is malformed.
fn decoded(a: std.mem.Allocator, s: []const u8) !?[]const u8 {
    if (std.mem.indexOfScalar(u8, s, '%') == null) return s;
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < s.len) : (i += 1) {
        if (s[i] != '%') {
            try out.append(a, s[i]);
            continue;
        }
        if (i + 2 >= s.len) return null;
        try out.append(a, std.fmt.parseInt(u8, s[i + 1 .. i + 3], 16) catch return null);
        i += 2;
    }
    return out.items;
}

fn tlsOf(name: []const u8, value: []const u8) ?Mode {
    if (std.ascii.eqlIgnoreCase(name, "sslmode")) {
        if (std.ascii.eqlIgnoreCase(value, "disable")) return .off;
        if (std.ascii.eqlIgnoreCase(value, "allow") or std.ascii.eqlIgnoreCase(value, "prefer")) return .prefer;
        if (std.ascii.eqlIgnoreCase(value, "require")) return .require;
        if (std.ascii.eqlIgnoreCase(value, "verify-ca") or std.ascii.eqlIgnoreCase(value, "verify-full")) return .verify;
        return null;
    }
    if (std.ascii.eqlIgnoreCase(name, "tls") or std.ascii.eqlIgnoreCase(name, "ssl")) {
        if (std.ascii.eqlIgnoreCase(value, "true")) return .require;
        if (std.ascii.eqlIgnoreCase(value, "false")) return .off;
    }
    return null;
}

/// The fields of `url`, which `a` owns or `url` holds; null when it isn't one
/// this app can read.
pub fn parse(a: std.mem.Allocator, url: []const u8) !?Parsed {
    const text = std.mem.trim(u8, url, " \t\r\n\"'");
    const colon = std.mem.indexOfScalar(u8, text, ':') orelse return null;
    const scheme = text[0..colon];
    var out: Parsed = .{ .kind = for (schemes) |s| {
        if (std.ascii.eqlIgnoreCase(s.name, scheme)) break s.kind;
    } else return null };
    if (std.ascii.eqlIgnoreCase(scheme, "rediss")) out.tls = .require;

    var rest = text[colon + 1 ..];
    if (out.kind.file()) {
        if (std.mem.startsWith(u8, rest, "//")) rest = rest[2..];
        // sqlite:///C:/x.db is the file C:/x.db.
        if (rest.len >= 3 and rest[0] == '/' and std.ascii.isAlphabetic(rest[1]) and rest[2] == ':') rest = rest[1..];
        out.path = (try decoded(a, rest)) orelse return null;
        return if (out.path.len > 0) out else null;
    }
    if (!std.mem.startsWith(u8, rest, "//")) return null;
    rest = rest[2..];

    var query: []const u8 = "";
    if (std.mem.indexOfScalar(u8, rest, '?')) |q| {
        query = rest[q + 1 ..];
        rest = rest[0..q];
    }
    var authority = rest;
    if (std.mem.indexOfScalar(u8, rest, '/')) |slash| {
        authority = rest[0..slash];
        out.database = (try decoded(a, rest[slash + 1 ..])) orelse return null;
    }
    // A password can hold an unescaped `@`: the last one ends it.
    if (std.mem.lastIndexOfScalar(u8, authority, '@')) |at| {
        const who = authority[0..at];
        authority = authority[at + 1 ..];
        const split = std.mem.indexOfScalar(u8, who, ':');
        out.user = (try decoded(a, if (split) |s| who[0..s] else who)) orelse return null;
        if (split) |s| out.password = (try decoded(a, who[s + 1 ..])) orelse return null;
    }
    var port_text: []const u8 = "";
    if (authority.len > 0 and authority[0] == '[') {
        const close = std.mem.indexOfScalar(u8, authority, ']') orelse return null;
        out.host = authority[1..close];
        const after = authority[close + 1 ..];
        if (after.len > 0) {
            if (after[0] != ':') return null;
            port_text = after[1..];
        }
    } else if (std.mem.lastIndexOfScalar(u8, authority, ':')) |c| {
        out.host = authority[0..c];
        port_text = authority[c + 1 ..];
    } else out.host = authority;
    if (out.host.len == 0) return null;
    if (port_text.len > 0) out.port = std.fmt.parseInt(u16, port_text, 10) catch return null;

    var params = std.mem.tokenizeScalar(u8, query, '&');
    while (params.next()) |p| {
        const eq = std.mem.indexOfScalar(u8, p, '=') orelse continue;
        const name = p[0..eq];
        const value = p[eq + 1 ..];
        if (tlsOf(name, value)) |mode| out.tls = mode;
        if (out.kind == .oracle and std.ascii.eqlIgnoreCase(name, "sid")) out.database = try std.fmt.allocPrint(a, "sid:{s}", .{value});
        if (out.kind == .mssql and out.database.len == 0 and std.ascii.eqlIgnoreCase(name, "database")) out.database = value;
    }
    return out;
}

const testing = std.testing;

test "connection urls" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const pg = (try parse(a, " postgres://me:p%40ss@db.example.com:5433/shop?sslmode=verify-full\n")).?;
    try testing.expectEqual(driver.Kind.postgres, pg.kind);
    try testing.expectEqualStrings("me", pg.user);
    try testing.expectEqualStrings("p@ss", pg.password);
    try testing.expectEqualStrings("db.example.com", pg.host);
    try testing.expectEqual(@as(u16, 5433), pg.port);
    try testing.expectEqualStrings("shop", pg.database);
    try testing.expectEqual(Mode.verify, pg.tls.?);

    const ora = (try parse(a, "oracle://scott:ti@ger@10.0.0.5:1521/orclpdb")).?;
    try testing.expectEqual(driver.Kind.oracle, ora.kind);
    try testing.expectEqualStrings("ti@ger", ora.password);
    try testing.expectEqualStrings("orclpdb", ora.database);
    try testing.expectEqualStrings("sid:ORCL", (try parse(a, "oracle://h/?sid=ORCL")).?.database);

    const six = (try parse(a, "mysql://root@[::1]:3307")).?;
    try testing.expectEqualStrings("::1", six.host);
    try testing.expectEqual(@as(u16, 3307), six.port);
    try testing.expectEqualStrings("", six.password);

    try testing.expectEqual(Mode.require, (try parse(a, "rediss://h")).?.tls.?);
    try testing.expectEqualStrings("master", (try parse(a, "sqlserver://h:1433?database=master")).?.database);
    try testing.expectEqualStrings("C:/data/x.db", (try parse(a, "sqlite:///C:/data/x.db")).?.path);
    try testing.expectEqualStrings("/data/x.db", (try parse(a, "sqlite:///data/x.db")).?.path);

    const weed = (try parse(a, "seaweedfs://filer:8888/buckets/photos")).?;
    try testing.expectEqual(driver.Kind.seaweedfs, weed.kind);
    try testing.expectEqualStrings("buckets/photos", weed.database);

    try testing.expect((try parse(a, "http://example.com")) == null);
    try testing.expect((try parse(a, "not a url")) == null);
    try testing.expect((try parse(a, "postgres://")) == null);
    try testing.expect((try parse(a, "postgres://h:notaport/db")) == null);
    try testing.expect((try parse(a, "postgres://u:%zz@h/db")) == null);
}
