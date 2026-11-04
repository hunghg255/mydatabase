//! The platform's library loader (kernel32 or dlopen), as in myzig's sqlite
//! plugin, for drivers that use a library the user has installed.
const std = @import("std");
const builtin = @import("builtin");

pub const windows = builtin.os.tag == .windows;

const impl = if (windows) struct {
    extern "kernel32" fn LoadLibraryExW(name: [*:0]const u16, file: ?*anyopaque, flags: u32) callconv(.winapi) ?*anyopaque;
    extern "kernel32" fn GetProcAddress(lib: *anyopaque, name: [*:0]const u8) callconv(.winapi) ?*anyopaque;
    extern "kernel32" fn GetEnvironmentVariableW(name: [*:0]const u16, buf: [*]u16, size: u32) callconv(.winapi) u32;
    /// A full path's folder is searched for what the library needs.
    const load_with_altered_search_path = 0x8;

    fn open(name: [:0]const u8) ?*anyopaque {
        var wide: [512:0]u16 = undefined;
        const n = std.unicode.utf8ToUtf16Le(&wide, name) catch return null;
        wide[n] = 0;
        const full = std.mem.indexOfAny(u8, name, "\\/") != null;
        return LoadLibraryExW(wide[0..n :0], null, if (full) load_with_altered_search_path else 0);
    }

    fn sym(lib: *anyopaque, name: [:0]const u8) ?*anyopaque {
        return GetProcAddress(lib, name);
    }

    fn env(comptime name: []const u8, buf: *[512:0]u8) ?[:0]const u8 {
        var wide: [512]u16 = undefined;
        const n = GetEnvironmentVariableW(std.unicode.utf8ToUtf16LeStringLiteral(name), &wide, wide.len);
        if (n == 0 or n >= wide.len) return null;
        const len = std.unicode.utf16LeToUtf8(buf, wide[0..n]) catch return null;
        if (len >= buf.len) return null;
        buf[len] = 0;
        return buf[0..len :0];
    }
} else struct {
    fn open(name: [:0]const u8) ?*anyopaque {
        return std.c.dlopen(name, .{ .NOW = true });
    }

    fn sym(lib: *anyopaque, name: [:0]const u8) ?*anyopaque {
        return std.c.dlsym(lib, name);
    }

    fn env(comptime name: []const u8, buf: *[512:0]u8) ?[:0]const u8 {
        const v = std.c.getenv(name) orelse return null;
        const s = std.mem.span(v);
        if (s.len >= buf.len) return null;
        @memcpy(buf[0..s.len], s);
        buf[s.len] = 0;
        return buf[0..s.len :0];
    }
};

pub const open = impl.open;
pub const sym = impl.sym;
pub const env = impl.env;

/// Opens `name` and fills `api`'s function pointers from it; false when the
/// library or one of its functions is missing.
pub fn load(comptime Api: type, api: *Api, name: [:0]const u8) bool {
    const lib = open(name) orelse return false;
    inline for (@typeInfo(Api).@"struct".field_names) |f| {
        const s = sym(lib, f) orelse return false;
        @field(api, f) = @ptrCast(@alignCast(s));
    }
    return true;
}
