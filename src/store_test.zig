//! The store's tests.
const std = @import("std");
const store_mod = @import("store.zig");
const Store = store_mod.Store;
const max_recents = store_mod.max_recents;

test "favorites, recent tables, filter presets" {
    const gpa = std.testing.allocator;
    var s: Store = .init(gpa, std.testing.io, null);
    defer s.deinit();
    s.toggleFavorite(1, "a");
    try std.testing.expect(s.isFavorite(1, "a"));
    try std.testing.expect(!s.isFavorite(2, "a"));
    s.toggleFavorite(1, "a");
    try std.testing.expect(!s.isFavorite(1, "a"));
    for (0..max_recents + 2) |i| {
        var buf: [8]u8 = undefined;
        s.touchRecent(1, std.fmt.bufPrint(&buf, "t{d}", .{i}) catch unreachable);
    }
    s.touchRecent(2, "other");
    s.touchRecent(1, "t3");
    try std.testing.expectEqual(@as(usize, max_recents + 1), s.recents.items.len);
    try std.testing.expectEqualStrings("t3", s.recents.items[s.recents.items.len - 1].table);
    s.savePreset(.{ .connection = 1, .table = "a", .name = "n", .where = "x = 1" });
    s.savePreset(.{ .connection = 1, .table = "a", .name = "n", .where = "x = 2" });
    try std.testing.expectEqual(@as(usize, 1), s.presets.items.len);
    try std.testing.expectEqualStrings("x = 2", s.presets.items[0].where);
    // What is open can be noted as often as it changes.
    s.remember(.{ .connection = 1, .tabs = &.{.{ .kind = .query, .text = "one", .pinned = true }} });
    s.remember(.{ .connection = 1, .tabs = &.{.{ .kind = .query, .text = "two" }} });
    try std.testing.expectEqualStrings("two", s.last.tabs[0].text);
}

test "an import can't bring a command to run" {
    const gpa = std.testing.allocator;
    var s: Store = .init(gpa, std.testing.io, null);
    defer s.deinit();
    const id = s.put(.{ .id = 0, .name = "Mine", .host = "h", .kind = .postgres, .tunnel_command = "mine {port}" });
    _ = try s.importConnections(gpa, "{\"connections\":[{\"id\":99,\"name\":\"Bad\",\"kind\":\"postgres\",\"tunnel_command\":\"evil\"}]}");
    try std.testing.expectEqualStrings("", s.connections.items[1].tunnel_command);
    var buf: [128]u8 = undefined;
    const same = try std.fmt.bufPrint(&buf, "{{\"connections\":[{{\"id\":{d},\"name\":\"Mine\",\"kind\":\"postgres\",\"host\":\"h\",\"tunnel_command\":\"evil\"}}]}}", .{id});
    _ = try s.importConnections(gpa, same);
    try std.testing.expectEqualStrings("mine {port}", s.find(id).?.tunnel_command);
}

test "connections export and import" {
    const gpa = std.testing.allocator;
    var a: Store = .init(gpa, std.testing.io, null);
    defer a.deinit();
    _ = a.put(.{ .id = 0, .name = "One", .path = "one.db", .group = "Work" });
    const json = try a.exportConnections(gpa);
    defer gpa.free(json);
    var b: Store = .init(gpa, std.testing.io, null);
    defer b.deinit();
    try std.testing.expectEqual(@as(usize, 1), try b.importConnections(gpa, json));
    try std.testing.expectEqualStrings("Work", b.connections.items[0].group);
    // Again: the same one is updated, not added.
    try std.testing.expectEqual(@as(usize, 1), try b.importConnections(gpa, json));
    try std.testing.expectEqual(@as(usize, 1), b.connections.items.len);
}

test "store keeps connections and history" {
    const gpa = std.testing.allocator;
    var s: Store = .init(gpa, std.testing.io, null);
    defer s.deinit();
    const id = s.put(.{ .id = 0, .name = "Local", .path = "a.db" });
    try std.testing.expectEqual(@as(usize, 1), s.connections.items.len);
    _ = s.put(.{ .id = id, .name = "Renamed", .path = "a.db" });
    try std.testing.expectEqualStrings("Renamed", s.find(id).?.name);
    s.record(.{ .sql = " select 1 ", .connection = "Local", .at_ms = 1, .ok = true });
    s.record(.{ .sql = "select 1", .connection = "Local", .at_ms = 2, .ok = true });
    try std.testing.expectEqual(@as(usize, 1), s.history.items.len);
    try std.testing.expectEqual(@as(i64, 2), s.history.items[0].at_ms);
    s.remove(id);
    try std.testing.expectEqual(@as(usize, 0), s.connections.items.len);
}
