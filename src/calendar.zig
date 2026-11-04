//! Calendar dates from day numbers, for drivers that send dates as days.
const std = @import("std");

pub const Ymd = struct { y: i64, m: u32, d: u32 };

/// The calendar date `days` after 1970-01-01 (Howard Hinnant's algorithm).
pub fn civil(days: i64) Ymd {
    const z = days + 719468;
    const era = @divFloor(z, 146097);
    const doe: i64 = z - era * 146097;
    const yoe = @divFloor(doe - @divFloor(doe, 1460) + @divFloor(doe, 36524) - @divFloor(doe, 146096), 365);
    const doy = doe - (365 * yoe + @divFloor(yoe, 4) - @divFloor(yoe, 100));
    const mp = @divFloor(5 * doy + 2, 153);
    const d: u32 = @intCast(doy - @divFloor(153 * mp + 2, 5) + 1);
    const m: u32 = @intCast(if (mp < 10) mp + 3 else mp - 9);
    return .{ .y = era * 400 + yoe + @intFromBool(m <= 2), .m = m, .d = d };
}

test "civil dates" {
    const d = civil(19782);
    try std.testing.expectEqual(@as(i64, 2024), d.y);
    try std.testing.expectEqual(@as(u32, 2), d.m);
    try std.testing.expectEqual(@as(u32, 29), d.d);
    try std.testing.expectEqual(@as(i64, 1), civil(-719162).y);
}
