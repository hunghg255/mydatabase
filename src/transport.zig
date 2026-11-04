//! A connection's bytes: a TCP stream of `std.Io`, and over it, once the
//! protocol asks for it, TLS (`std.crypto.tls.Client`). The drivers read
//! and write through `reader()` and `writer()` whichever it is.
const std = @import("std");
const net = std.Io.net;
const tls = std.crypto.tls;
const Certificate = std.crypto.Certificate;

pub const Mode = enum {
    /// Plain TCP.
    off,
    /// TLS when the server offers it, without checking its certificate.
    prefer,
    /// TLS or no connection, without checking the certificate.
    require,
    /// TLS with a certificate the system trusts, for the host's name.
    verify,

    pub fn label(m: Mode) []const u8 {
        return switch (m) {
            .off => "Off",
            .prefer => "Prefer",
            .require => "Require",
            .verify => "Verify",
        };
    }
};

pub const mode_labels = [_][]const u8{ "Off", "Prefer", "Require", "Verify (full)" };

const buf_len = tls.Client.min_buffer_len + 1024;

pub const Transport = struct {
    io: std.Io,
    stream: net.Stream,
    sock_rbuf: [buf_len]u8 = undefined,
    sock_wbuf: [buf_len]u8 = undefined,
    sock_reader: net.Stream.Reader = undefined,
    sock_writer: net.Stream.Writer = undefined,
    tls_rbuf: [buf_len]u8 = undefined,
    tls_wbuf: [buf_len]u8 = undefined,
    client: ?tls.Client = null,
    bundle: ?Certificate.Bundle = null,
    lock: std.Io.RwLock = .init,
    /// A writer between TLS and the socket (TDS's packets), flushed first.
    inner: ?*std.Io.Writer = null,

    /// Connects to `host:port` (its fields set in place: it must not move).
    pub fn connect(t: *Transport, io: std.Io, host: []const u8, port: u16) !void {
        t.* = .{ .io = io, .stream = undefined };
        const name = try net.HostName.init(host);
        t.stream = try name.connect(io, port, .{ .mode = .stream });
        t.sock_reader = t.stream.reader(io, &t.sock_rbuf);
        t.sock_writer = t.stream.writer(io, &t.sock_wbuf);
    }

    pub fn reader(t: *Transport) *std.Io.Reader {
        if (t.client) |*c| return &c.reader;
        return &t.sock_reader.interface;
    }

    pub fn writer(t: *Transport) *std.Io.Writer {
        if (t.client) |*c| return &c.writer;
        return &t.sock_writer.interface;
    }

    /// Writes what is buffered, through TLS to the socket.
    pub fn flush(t: *Transport) !void {
        if (t.client) |*c| try c.writer.flush();
        if (t.inner) |w| try w.flush();
        try t.sock_writer.interface.flush();
    }

    /// The TLS handshake, over the stream as it is now.
    pub fn startTls(t: *Transport, gpa: std.mem.Allocator, host: []const u8, mode: Mode) !void {
        return t.startTlsOver(gpa, host, mode, &t.sock_reader.interface, &t.sock_writer.interface, null);
    }

    /// The TLS handshake over `input` and `output`, which sit between it and
    /// the socket (`inner` is flushed before the socket).
    pub fn startTlsOver(t: *Transport, gpa: std.mem.Allocator, host: []const u8, mode: Mode, input: *std.Io.Reader, output: *std.Io.Writer, inner: ?*std.Io.Writer) !void {
        t.inner = inner;
        var entropy: [tls.Client.Options.entropy_len]u8 = undefined;
        t.io.random(&entropy);
        const verify = mode == .verify;
        if (verify) {
            t.bundle = .empty;
            try t.bundle.?.rescan(gpa, t.io, std.Io.Timestamp.now(t.io, .real));
        }
        t.client = try tls.Client.init(input, output, .{
            .host = if (verify) .{ .explicit = host } else .no_verification,
            .ca = if (verify) .{ .bundle = .{ .gpa = gpa, .io = t.io, .lock = &t.lock, .bundle = &t.bundle.? } } else .no_verification,
            .read_buffer = &t.tls_rbuf,
            .write_buffer = &t.tls_wbuf,
            .entropy = &entropy,
            .realtime_now = std.Io.Timestamp.now(t.io, .real),
        });
    }

    pub fn close(t: *Transport, gpa: std.mem.Allocator) void {
        if (t.client) |*c| {
            c.end() catch {};
            if (t.inner) |w| w.flush() catch {};
            t.sock_writer.interface.flush() catch {};
        }
        if (t.bundle) |*b| b.deinit(gpa);
        t.stream.close(t.io);
    }
};
