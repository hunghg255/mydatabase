//! BSON for the MongoDB driver: documents written from JSON (relaxed as
//! mongosh takes it: bare keys, single quotes, ObjectId("…"), ISODate("…")
//! and extended JSON's $oid, $date, $numberLong), and read back into
//! values shown as JSON text.
const std = @import("std");

/// mongosh's relaxed syntax as strict JSON: bare keys quoted, single
/// quotes made double, ObjectId("x") as {"$oid":"x"}, ISODate("x") and
/// new Date("x") as {"$date":"x"}, NumberLong(n) as {"$numberLong":"n"}.
pub fn relaxed(a: std.mem.Allocator, src: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < src.len) {
        const ch = src[i];
        if (ch == '"' or ch == '\'') {
            // A string: copied, single quotes turned double.
            try out.append(a, '"');
            i += 1;
            while (i < src.len and src[i] != ch) : (i += 1) {
                if (src[i] == '\\' and i + 1 < src.len) {
                    try out.appendSlice(a, src[i .. i + 2]);
                    i += 1;
                } else if (src[i] == '"' and ch == '\'') {
                    try out.appendSlice(a, "\\\"");
                } else try out.append(a, src[i]);
            }
            try out.append(a, '"');
            i += 1;
        } else if (std.ascii.isAlphabetic(ch) or ch == '_' or ch == '$') {
            const s = i;
            while (i < src.len and (std.ascii.isAlphanumeric(src[i]) or src[i] == '_' or src[i] == '$' or src[i] == '.')) i += 1;
            const word = src[s..i];
            var j = i;
            while (j < src.len and src[j] == ' ') j += 1;
            if (std.mem.eql(u8, word, "true") or std.mem.eql(u8, word, "false") or std.mem.eql(u8, word, "null")) {
                try out.appendSlice(a, word);
            } else if (j < src.len and src[j] == '(') {
                // A constructor: its one argument, as extended JSON.
                const close = std.mem.indexOfScalarPos(u8, src, j, ')') orelse return error.BadSyntax;
                var arg = std.mem.trim(u8, src[j + 1 .. close], " ");
                if (arg.len >= 2 and (arg[0] == '"' or arg[0] == '\'')) arg = arg[1 .. arg.len - 1];
                const key = if (std.mem.eql(u8, word, "ObjectId")) "$oid" else if (std.mem.eql(u8, word, "ISODate") or std.mem.eql(u8, word, "Date") or std.mem.eql(u8, word, "new Date")) "$date" else if (std.mem.eql(u8, word, "NumberLong")) "$numberLong" else return error.BadSyntax;
                try out.print(a, "{{\"{s}\":\"{s}\"}}", .{ key, arg });
                i = close + 1;
            } else if (std.mem.eql(u8, word, "new")) {
                continue; // `new Date(...)`: the constructor follows
            } else {
                try out.print(a, "\"{s}\"", .{word});
            }
        } else {
            try out.append(a, ch);
            i += 1;
        }
    }
    return out.items;
}

pub const WriteError = error{ OutOfMemory, BadObjectId, BadDate };

/// Writes a JSON object (from `relaxed`) as a BSON document.
pub fn fromJson(a: std.mem.Allocator, json: []const u8) ![]u8 {
    const v = try std.json.parseFromSliceLeaky(std.json.Value, a, json, .{});
    if (v != .object) return error.NotADocument;
    var out: std.ArrayList(u8) = .empty;
    try writeDoc(a, &out, v.object, false);
    return out.items;
}

/// Writes `obj` (an array when `array`, its keys "0", "1"...).
pub fn writeDoc(a: std.mem.Allocator, out: *std.ArrayList(u8), obj: std.json.ObjectMap, array: bool) WriteError!void {
    _ = array;
    const start = out.items.len;
    try out.appendNTimes(a, 0, 4);
    var it = obj.iterator();
    while (it.next()) |e| try writeElement(a, out, e.key_ptr.*, e.value_ptr.*);
    try out.append(a, 0);
    std.mem.writeInt(i32, out.items[start..][0..4], @intCast(out.items.len - start), .little);
}

fn writeArray(a: std.mem.Allocator, out: *std.ArrayList(u8), items: []const std.json.Value) WriteError!void {
    const start = out.items.len;
    try out.appendNTimes(a, 0, 4);
    var buf: [20]u8 = undefined;
    for (items, 0..) |item, i| try writeElement(a, out, std.fmt.bufPrint(&buf, "{d}", .{i}) catch unreachable, item);
    try out.append(a, 0);
    std.mem.writeInt(i32, out.items[start..][0..4], @intCast(out.items.len - start), .little);
}

fn head(a: std.mem.Allocator, out: *std.ArrayList(u8), kind: u8, key: []const u8) !void {
    try out.append(a, kind);
    try out.appendSlice(a, key);
    try out.append(a, 0);
}

fn int(a: std.mem.Allocator, out: *std.ArrayList(u8), comptime T: type, v: T) !void {
    var b: [@sizeOf(T)]u8 = undefined;
    std.mem.writeInt(T, &b, v, .little);
    try out.appendSlice(a, &b);
}

pub fn writeString(a: std.mem.Allocator, out: *std.ArrayList(u8), key: []const u8, s: []const u8) !void {
    try head(a, out, 2, key);
    try int(a, out, i32, @intCast(s.len + 1));
    try out.appendSlice(a, s);
    try out.append(a, 0);
}

fn writeElement(a: std.mem.Allocator, out: *std.ArrayList(u8), key: []const u8, v: std.json.Value) WriteError!void {
    switch (v) {
        .null => try head(a, out, 10, key),
        .bool => |b| {
            try head(a, out, 8, key);
            try out.append(a, @intFromBool(b));
        },
        .integer => |n| if (n >= std.math.minInt(i32) and n <= std.math.maxInt(i32)) {
            try head(a, out, 16, key);
            try int(a, out, i32, @intCast(n));
        } else {
            try head(a, out, 18, key);
            try int(a, out, i64, n);
        },
        .float => |f| {
            try head(a, out, 1, key);
            try int(a, out, u64, @bitCast(f));
        },
        .number_string => |s| {
            try head(a, out, 1, key);
            try int(a, out, u64, @bitCast(std.fmt.parseFloat(f64, s) catch 0));
        },
        .string => |s| try writeString(a, out, key, s),
        .array => |arr| {
            try head(a, out, 4, key);
            try writeArray(a, out, arr.items);
        },
        .object => |obj| {
            // Extended JSON's one-key forms.
            if (obj.count() == 1) {
                if (obj.get("$oid")) |o| if (o == .string and o.string.len == 24) {
                    try head(a, out, 7, key);
                    var raw: [12]u8 = undefined;
                    _ = std.fmt.hexToBytes(&raw, o.string) catch return error.BadObjectId;
                    try out.appendSlice(a, &raw);
                    return;
                };
                if (obj.get("$date")) |d| {
                    try head(a, out, 9, key);
                    const ms: i64 = switch (d) {
                        .integer => |n| n,
                        .string => |s| parseIsoMs(s) orelse return error.BadDate,
                        else => return error.BadDate,
                    };
                    try int(a, out, i64, ms);
                    return;
                }
                if (obj.get("$numberLong")) |n| if (n == .string) {
                    try head(a, out, 18, key);
                    try int(a, out, i64, std.fmt.parseInt(i64, n.string, 10) catch 0);
                    return;
                };
            }
            try head(a, out, 3, key);
            try writeDoc(a, out, obj, false);
        },
    }
}

/// "2026-11-04T10:20:30Z" (or with .mmm, or a date alone) as milliseconds.
pub fn parseIsoMs(s: []const u8) ?i64 {
    if (s.len < 10) return null;
    const y = std.fmt.parseInt(i32, s[0..4], 10) catch return null;
    const mo = std.fmt.parseInt(u8, s[5..7], 10) catch return null;
    const d = std.fmt.parseInt(u8, s[8..10], 10) catch return null;
    var secs: i64 = 0;
    var ms: i64 = 0;
    if (s.len >= 19) {
        const h = std.fmt.parseInt(i64, s[11..13], 10) catch return null;
        const mi = std.fmt.parseInt(i64, s[14..16], 10) catch return null;
        const se = std.fmt.parseInt(i64, s[17..19], 10) catch return null;
        secs = h * 3600 + mi * 60 + se;
        if (s.len >= 23 and s[19] == '.') ms = std.fmt.parseInt(i64, s[20..23], 10) catch 0;
    }
    // Days from the civil date (Howard Hinnant's algorithm).
    const yy: i64 = if (mo <= 2) y - 1 else y;
    const era = @divFloor(yy, 400);
    const yoe = yy - era * 400;
    const mp: i64 = if (mo > 2) mo - 3 else mo + 9;
    const doy = @divFloor(153 * mp + 2, 5) + d - 1;
    const doe = yoe * 365 + @divFloor(yoe, 4) - @divFloor(yoe, 100) + doy;
    const days = era * 146097 + doe - 719468;
    return (days * 86400 + secs) * 1000 + ms;
}

/// A read document: its elements by key, in order.
pub const Doc = struct {
    bytes: []const u8,

    pub const Element = struct { key: []const u8, kind: u8, data: []const u8 };

    pub const Iterator = struct {
        bytes: []const u8,
        at: usize = 4,

        pub fn next(it: *Iterator) ?Element {
            if (it.at >= it.bytes.len or it.bytes[it.at] == 0) return null;
            const kind = it.bytes[it.at];
            const ks = it.at + 1;
            const ke = std.mem.indexOfScalarPos(u8, it.bytes, ks, 0) orelse return null;
            const ds = ke + 1;
            const n = elementLen(kind, it.bytes[ds..]) orelse return null;
            if (ds + n > it.bytes.len) return null;
            it.at = ds + n;
            return .{ .key = it.bytes[ks..ke], .kind = kind, .data = it.bytes[ds .. ds + n] };
        }
    };

    pub fn iterator(d: Doc) Iterator {
        return .{ .bytes = d.bytes };
    }

    pub fn get(d: Doc, key: []const u8) ?Element {
        var it = d.iterator();
        while (it.next()) |e| if (std.mem.eql(u8, e.key, key)) return e;
        return null;
    }
};

fn elementLen(kind: u8, data: []const u8) ?usize {
    const i32At = struct {
        fn f(b: []const u8) ?usize {
            if (b.len < 4) return null;
            return @intCast(std.mem.readInt(i32, b[0..4], .little));
        }
    }.f;
    return switch (kind) {
        1, 9, 17, 18 => 8,
        2, 13, 14 => (i32At(data) orelse return null) + 4,
        3, 4 => i32At(data),
        5 => (i32At(data) orelse return null) + 5,
        7 => 12,
        8 => 1,
        10, 6, 0xff, 0x7f => 0,
        16 => 4,
        19 => 16,
        11 => blk: {
            const a = std.mem.indexOfScalar(u8, data, 0) orelse return null;
            const b = std.mem.indexOfScalarPos(u8, data, a + 1, 0) orelse return null;
            break :blk b + 1;
        },
        else => null,
    };
}

pub fn asString(e: Doc.Element) ?[]const u8 {
    if (e.kind != 2 or e.data.len < 5) return null;
    return e.data[4 .. e.data.len - 1];
}

pub fn asDoc(e: Doc.Element) ?Doc {
    if (e.kind != 3 and e.kind != 4) return null;
    return .{ .bytes = e.data };
}

pub fn asInt(e: Doc.Element) ?i64 {
    return switch (e.kind) {
        16 => std.mem.readInt(i32, e.data[0..4], .little),
        18 => std.mem.readInt(i64, e.data[0..8], .little),
        1 => @intFromFloat(@as(f64, @bitCast(std.mem.readInt(u64, e.data[0..8], .little)))),
        8 => e.data[0],
        else => null,
    };
}

pub fn isNumber(e: Doc.Element) bool {
    return e.kind == 1 or e.kind == 16 or e.kind == 18 or e.kind == 19;
}

/// A value as text: strings as themselves (`quoted` false), others as
/// relaxed JSON (ObjectId("…"), ISODate("…")).
pub fn text(a: std.mem.Allocator, out: *std.ArrayList(u8), e: Doc.Element, quoted: bool) std.mem.Allocator.Error!void {
    switch (e.kind) {
        1 => try out.print(a, "{d}", .{@as(f64, @bitCast(std.mem.readInt(u64, e.data[0..8], .little)))}),
        2 => {
            const s = asString(e) orelse "";
            if (!quoted) return out.appendSlice(a, s);
            try out.append(a, '"');
            for (s) |ch| switch (ch) {
                '"' => try out.appendSlice(a, "\\\""),
                '\\' => try out.appendSlice(a, "\\\\"),
                '\n' => try out.appendSlice(a, "\\n"),
                else => try out.append(a, ch),
            };
            try out.append(a, '"');
        },
        3, 4 => {
            const d: Doc = .{ .bytes = e.data };
            try out.append(a, if (e.kind == 3) '{' else '[');
            var it = d.iterator();
            var first = true;
            while (it.next()) |c| {
                if (!first) try out.appendSlice(a, ", ");
                first = false;
                if (e.kind == 3) try out.print(a, "{s}: ", .{c.key});
                try text(a, out, c, true);
            }
            try out.append(a, if (e.kind == 3) '}' else ']');
        },
        5 => try out.print(a, "BinData({d} bytes)", .{e.data.len -| 5}),
        7 => try out.print(a, "ObjectId(\"{s}\")", .{std.fmt.bytesToHex(e.data[0..12].*, .lower)}),
        8 => try out.appendSlice(a, if (e.data[0] != 0) "true" else "false"),
        9 => {
            const ms = std.mem.readInt(i64, e.data[0..8], .little);
            const secs: u64 = @intCast(@max(0, @divFloor(ms, 1000)));
            const es: std.time.epoch.EpochSeconds = .{ .secs = secs };
            const day = es.getEpochDay().calculateYearDay();
            const md = day.calculateMonthDay();
            const ds = es.getDaySeconds();
            try out.print(a, "ISODate(\"{d}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}Z\")", .{ day.year, md.month.numeric(), md.day_index + 1, ds.getHoursIntoDay(), ds.getMinutesIntoHour(), ds.getSecondsIntoMinute() });
        },
        10 => try out.appendSlice(a, "null"),
        16 => try out.print(a, "{d}", .{std.mem.readInt(i32, e.data[0..4], .little)}),
        18 => try out.print(a, "{d}", .{std.mem.readInt(i64, e.data[0..8], .little)}),
        17 => try out.print(a, "Timestamp({d})", .{std.mem.readInt(u64, e.data[0..8], .little)}),
        19 => try out.appendSlice(a, "NumberDecimal(…)"),
        else => try out.print(a, "<type {d}>", .{e.kind}),
    }
}

test "relaxed syntax and a round trip" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const j = try relaxed(a, "{name: 'Ada', age: {$gt: 30}, _id: ObjectId(\"65a1b2c3d4e5f60718293a4b\"), at: ISODate('2026-01-02T03:04:05Z'), ok: true}");
    try std.testing.expectEqualStrings("{\"name\": \"Ada\", \"age\": {\"$gt\": 30}, \"_id\": {\"$oid\":\"65a1b2c3d4e5f60718293a4b\"}, \"at\": {\"$date\":\"2026-01-02T03:04:05Z\"}, \"ok\": true}", j);
    const b = try fromJson(a, j);
    const d: Doc = .{ .bytes = b };
    try std.testing.expectEqualStrings("Ada", asString(d.get("name").?).?);
    try std.testing.expectEqual(@as(u8, 7), d.get("_id").?.kind);
    var out: std.ArrayList(u8) = .empty;
    try text(a, &out, d.get("at").?, false);
    try std.testing.expectEqualStrings("ISODate(\"2026-01-02T03:04:05Z\")", out.items);
    out.clearRetainingCapacity();
    try text(a, &out, d.get("age").?, false);
    try std.testing.expectEqualStrings("{$gt: 30}", out.items);
}

/// Builds a document element by element (commands with binary payloads).
pub const Builder = struct {
    out: std.ArrayList(u8) = .empty,
    starts: [8]usize = undefined,
    depth: usize = 0,

    pub fn begin(b: *Builder, a: std.mem.Allocator) !void {
        b.starts[b.depth] = b.out.items.len;
        b.depth += 1;
        try b.out.appendNTimes(a, 0, 4);
    }

    pub fn beginDoc(b: *Builder, a: std.mem.Allocator, key: []const u8) !void {
        try head(a, &b.out, 3, key);
        try b.begin(a);
    }

    pub fn end(b: *Builder, a: std.mem.Allocator) !void {
        try b.out.append(a, 0);
        b.depth -= 1;
        const s = b.starts[b.depth];
        std.mem.writeInt(i32, b.out.items[s..][0..4], @intCast(b.out.items.len - s), .little);
    }

    pub fn string(b: *Builder, a: std.mem.Allocator, key: []const u8, v: []const u8) !void {
        try writeString(a, &b.out, key, v);
    }

    pub fn int32(b: *Builder, a: std.mem.Allocator, key: []const u8, v: i32) !void {
        try head(a, &b.out, 16, key);
        try int(a, &b.out, i32, v);
    }

    pub fn boolean(b: *Builder, a: std.mem.Allocator, key: []const u8, v: bool) !void {
        try head(a, &b.out, 8, key);
        try b.out.append(a, @intFromBool(v));
    }

    pub fn binary(b: *Builder, a: std.mem.Allocator, key: []const u8, v: []const u8) !void {
        try head(a, &b.out, 5, key);
        try int(a, &b.out, i32, @intCast(v.len));
        try b.out.append(a, 0);
        try b.out.appendSlice(a, v);
    }

    /// An element copied from a read document.
    pub fn element(b: *Builder, a: std.mem.Allocator, e: Doc.Element) !void {
        try head(a, &b.out, e.kind, e.key);
        try b.out.appendSlice(a, e.data);
    }

    /// A raw document (another builder's, or `fromJson`'s) under `key`.
    pub fn raw(b: *Builder, a: std.mem.Allocator, key: []const u8, kind: u8, doc: []const u8) !void {
        try head(a, &b.out, kind, key);
        try b.out.appendSlice(a, doc);
    }
};

pub fn asBinary(e: Doc.Element) ?[]const u8 {
    if (e.kind != 5 or e.data.len < 5) return null;
    return e.data[5..];
}
