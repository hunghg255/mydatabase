//! TLS for TDS: SQL Server carries the handshake inside PRELOGIN packets,
//! then speaks TLS straight on the socket. `Shim` is the reader and writer
//! `std.crypto.tls.Client` runs over: framed in packets until `framed` is
//! cleared, then passing bytes through.
const std = @import("std");
const tds = @import("tds_proto.zig");
const tls = std.crypto.tls;
const Reader = std.Io.Reader;
const Writer = std.Io.Writer;

pub const Shim = struct {
    sock_r: *Reader,
    sock_w: *Writer,
    framed: bool = true,
    /// What is left of the packet being read.
    left: usize = 0,
    reader: Reader,
    writer: Writer,
    rbuf: [tls.Client.min_buffer_len]u8 = undefined,
    wbuf: [tls.Client.min_buffer_len]u8 = undefined,

    /// Sets it up in place, over the socket's reader and writer: it must not
    /// move.
    pub fn init(s: *Shim, sock_r: *Reader, sock_w: *Writer) void {
        s.sock_r = sock_r;
        s.sock_w = sock_w;
        s.framed = true;
        s.left = 0;
        s.reader = .{ .vtable = &.{ .stream = stream }, .buffer = &s.rbuf, .seek = 0, .end = 0 };
        s.writer = .{ .vtable = &.{ .drain = drain, .flush = flush }, .buffer = &s.wbuf };
    }

    fn stream(r: *Reader, w: *Writer, limit: std.Io.Limit) Reader.StreamError!usize {
        const s: *Shim = @alignCast(@fieldParentPtr("reader", r));
        if (!s.framed) return s.sock_r.stream(w, limit);
        while (s.left == 0) {
            const h = try s.sock_r.takeArray(tds.header_len);
            const len = std.mem.readInt(u16, h[2..4], .big);
            if (len < tds.header_len) return error.ReadFailed;
            s.left = len - tds.header_len;
        }
        const n = try s.sock_r.stream(w, limit.min(.limited(s.left)));
        s.left -= n;
        return n;
    }

    fn emit(s: *Shim, bytes: []const u8) Writer.Error!void {
        if (!s.framed) return s.sock_w.writeAll(bytes);
        var i: usize = 0;
        while (i < bytes.len) {
            const k = @min(tds.packet_size - tds.header_len, bytes.len - i);
            try s.sock_w.writeAll(&tds.header(.prelogin, k, 1, true));
            try s.sock_w.writeAll(bytes[i..][0..k]);
            i += k;
        }
    }

    fn drain(w: *Writer, data: []const []const u8, splat: usize) Writer.Error!usize {
        const s: *Shim = @alignCast(@fieldParentPtr("writer", w));
        try s.emit(w.buffered());
        w.end = 0;
        var n: usize = 0;
        for (data[0 .. data.len - 1]) |d| {
            try s.emit(d);
            n += d.len;
        }
        const last = data[data.len - 1];
        for (0..splat) |_| {
            try s.emit(last);
            n += last.len;
        }
        return n;
    }

    fn flush(w: *Writer) Writer.Error!void {
        const s: *Shim = @alignCast(@fieldParentPtr("writer", w));
        if (w.end > 0) {
            try s.emit(w.buffered());
            w.end = 0;
        }
        try s.sock_w.flush();
    }
};

test "the shim frames what it writes and unframes what it reads" {
    var sock_out: [256]u8 = undefined;
    var sw: Writer = .fixed(&sock_out);
    const framed_in = tds.header(.reply, 3, 1, true) ++ "abc".* ++ tds.header(.reply, 2, 2, true) ++ "de".*;
    var sr: Reader = .fixed(&framed_in);
    var s: Shim = undefined;
    s.init(&sr, &sw);
    try s.writer.writeAll("hello");
    try s.writer.flush();
    try std.testing.expectEqualSlices(u8, &(tds.header(.prelogin, 5, 1, true) ++ "hello".*), sw.buffered());
    var got: [5]u8 = undefined;
    try s.reader.readSliceAll(&got);
    try std.testing.expectEqualStrings("abcde", &got);
    s.framed = false;
    try s.writer.writeAll("raw");
    try s.writer.flush();
    try std.testing.expect(std.mem.endsWith(u8, sw.buffered(), "raw"));
}
