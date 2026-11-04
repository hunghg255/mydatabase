//! Connections from another app's file: DBeaver's data-sources.json. Passwords
//! aren't in there in clear, so they stay to be typed. Nothing that could run a
//! command is taken from a file.
const std = @import("std");
const driver = @import("driver.zig");
const Saved = @import("store.zig").Saved;

fn kindOf(provider: []const u8, driver_id: []const u8) ?driver.Kind {
    const table = [_]struct { []const u8, driver.Kind }{
        .{ "postgres", .postgres },
        .{ "cockroach", .postgres },
        .{ "mysql", .mysql },
        .{ "mariadb", .mysql },
        .{ "sqlite", .sqlite },
        .{ "oracle", .oracle },
        .{ "mssql", .mssql },
        .{ "sqlserver", .mssql },
        .{ "clickhouse", .clickhouse },
        .{ "duckdb", .duckdb },
        .{ "cassandra", .cassandra },
        .{ "mongo", .mongodb },
        .{ "redis", .redis },
    };
    for (table) |t| if (std.ascii.findIgnoreCase(driver_id, t[0]) != null or std.ascii.findIgnoreCase(provider, t[0]) != null) return t[1];
    return null;
}

fn text(o: std.json.ObjectMap, key: []const u8) []const u8 {
    const v = o.get(key) orelse return "";
    return if (v == .string) v.string else "";
}

/// Whether `bytes` looks like DBeaver's file: connections are an object by id.
pub fn isDbeaver(a: std.mem.Allocator, bytes: []const u8) bool {
    const root = std.json.parseFromSliceLeaky(std.json.Value, a, bytes, .{}) catch return false;
    if (root != .object) return false;
    const conns = root.object.get("connections") orelse return false;
    return conns == .object;
}

/// The connections in the file with engines this app knows. `skipped` counts
/// the others.
pub fn parseDbeaver(a: std.mem.Allocator, bytes: []const u8, skipped: *usize) ![]const Saved {
    const root = try std.json.parseFromSliceLeaky(std.json.Value, a, bytes, .{});
    if (root != .object) return error.NotDbeaver;
    const conns = root.object.get("connections") orelse return error.NotDbeaver;
    if (conns != .object) return error.NotDbeaver;
    var out: std.ArrayList(Saved) = .empty;
    var it = conns.object.iterator();
    while (it.next()) |entry| {
        const c = entry.value_ptr.*;
        if (c != .object) continue;
        const kind = kindOf(text(c.object, "provider"), text(c.object, "driver")) orelse {
            skipped.* += 1;
            continue;
        };
        const conf_v = c.object.get("configuration");
        const conf = if (conf_v != null and conf_v.? == .object) conf_v.?.object else {
            skipped.* += 1;
            continue;
        };
        const port = std.fmt.parseInt(u16, text(conf, "port"), 10) catch 0;
        const database = text(conf, "database");
        const name = text(c.object, "name");
        var saved: Saved = .{ .id = 0, .name = if (name.len > 0) name else "Imported", .kind = kind, .port = port, .user = text(conf, "user"), .group = "Imported from DBeaver" };
        if (kind.file()) {
            saved.path = database;
        } else {
            saved.host = text(conf, "host");
            saved.database = database;
        }
        try out.append(a, saved);
    }
    return out.items;
}

test "DBeaver's connections, and only the engines known" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const file =
        \\{"folders":{},"connections":{
        \\ "postgres-jdbc-1":{"provider":"postgresql","driver":"postgres-jdbc","name":"Prod","configuration":{"host":"db.lan","port":"5433","database":"app","user":"me"}},
        \\ "sqlite-1":{"provider":"generic","driver":"sqlite_jdbc","name":"Local","configuration":{"database":"C:/x.db"}},
        \\ "other-1":{"provider":"generic","driver":"exasol","name":"Nope","configuration":{}}
        \\}}
    ;
    try std.testing.expect(isDbeaver(a, file));
    try std.testing.expect(!isDbeaver(a, "{\"connections\":[]}"));
    var skipped: usize = 0;
    const got = try parseDbeaver(a, file, &skipped);
    try std.testing.expectEqual(@as(usize, 2), got.len);
    try std.testing.expectEqual(@as(usize, 1), skipped);
    try std.testing.expectEqual(driver.Kind.postgres, got[0].kind);
    try std.testing.expectEqual(@as(u16, 5433), got[0].port);
    try std.testing.expectEqualStrings("db.lan", got[0].host);
    try std.testing.expectEqual(driver.Kind.sqlite, got[1].kind);
    try std.testing.expectEqualStrings("C:/x.db", got[1].path);
}
