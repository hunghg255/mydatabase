//! Opens a saved connection with the driver of its engine, and keeps
//! passwords in the system's secret store (`myzig.secrets`), never in the
//! app's file.
const std = @import("std");
const myzig = @import("myzig");
const driver = @import("driver.zig");
const store_mod = @import("store.zig");
const SqliteConn = @import("sqlite_driver.zig").SqliteConn;
const DuckConn = @import("duckdb_driver.zig").DuckConn;
const PgConn = @import("pg_driver.zig").PgConn;
const MyConn = @import("mysql_driver.zig").MyConn;
pub const Tunnel = @import("ssh_tunnel.zig").Tunnel;
const RedisConn = @import("redis_driver.zig").RedisConn;
const ChConn = @import("clickhouse_driver.zig").ChConn;
const MongoConn = @import("mongo_driver.zig").MongoConn;
const CassConn = @import("cassandra_driver.zig").CassConn;
const MssqlConn = @import("mssql_driver.zig").MssqlConn;
const SeaweedConn = @import("seaweed_driver.zig").SeaweedConn;
const OracleConn = @import("oracle_driver.zig").OracleConn;

const service = "mydatabase";

/// Why a connection didn't open.
pub const Failure = struct {
    buf: [512]u8 = undefined,
    len: usize = 0,

    pub fn text(f: *const Failure) []const u8 {
        return f.buf[0..f.len];
    }

    pub fn set(f: *Failure, msg: []const u8) void {
        f.len = @min(msg.len, f.buf.len);
        @memcpy(f.buf[0..f.len], msg[0..f.len]);
    }
};

fn account(buf: []u8, id: u64) []const u8 {
    return std.fmt.bufPrint(buf, "connection-{d}", .{id}) catch "connection";
}

fn secretOf(gpa: std.mem.Allocator, prefix: []const u8, id: u64) ?[]u8 {
    if (id == 0) return null;
    var buf: [64]u8 = undefined;
    const acct = std.fmt.bufPrint(&buf, "{s}-{d}", .{ prefix, id }) catch return null;
    return myzig.secrets.get(gpa, service, acct) catch null;
}

/// Keeps (or with "", forgets) the SSH or proxy password of a connection.
pub fn saveTunnelSecret(gpa: std.mem.Allocator, prefix: []const u8, id: u64, pw: []const u8) void {
    var buf: [64]u8 = undefined;
    const acct = std.fmt.bufPrint(&buf, "{s}-{d}", .{ prefix, id }) catch return;
    if (pw.len == 0) {
        _ = myzig.secrets.delete(service, acct) catch {};
        return;
    }
    myzig.secrets.set(gpa, service, acct, pw) catch |e| std.log.warn("couldn't keep the password: {s}", .{@errorName(e)});
}

/// The saved password of a connection, if any (`gpa` owns it).
pub fn password(gpa: std.mem.Allocator, id: u64) ?[]u8 {
    if (id == 0) return null;
    var buf: [64]u8 = undefined;
    return myzig.secrets.get(gpa, service, account(&buf, id)) catch null;
}

/// Keeps (or with "", forgets) a connection's password.
pub fn savePassword(gpa: std.mem.Allocator, id: u64, pw: []const u8) void {
    var buf: [64]u8 = undefined;
    const acct = account(&buf, id);
    if (pw.len == 0) {
        _ = myzig.secrets.delete(service, acct) catch {};
        return;
    }
    myzig.secrets.set(gpa, service, acct, pw) catch |e| std.log.warn("couldn't keep the password: {s}", .{@errorName(e)});
}

/// Opens `saved`, with its masks on every result; `pw` is its password, or
/// null for the saved one.
pub fn open(gpa: std.mem.Allocator, io: std.Io, saved: store_mod.Saved, pw: ?[]const u8, failure: *Failure) ?driver.Conn {
    const conn = openEngine(gpa, io, saved, pw, failure) orelse return null;
    if (saved.masks.len == 0) return conn;
    return @import("masking.zig").wrap(gpa, conn, saved.masks) catch {
        conn.close();
        failure.set("Out of memory");
        return null;
    };
}

fn openEngine(gpa: std.mem.Allocator, io: std.Io, saved: store_mod.Saved, pw: ?[]const u8, failure: *Failure) ?driver.Conn {
    switch (saved.kind) {
        .sqlite => {
            var msg: []const u8 = "";
            return SqliteConn.open(gpa, saved.path, saved.read_only, &msg) catch {
                failure.set(msg);
                return null;
            };
        },
        .duckdb => {
            var msg: []const u8 = "";
            return DuckConn.open(gpa, saved.path, &msg) catch {
                failure.set(msg);
                return null;
            };
        },
        .postgres => {
            const kept = if (pw == null) password(gpa, saved.id) else null;
            defer if (kept) |k| gpa.free(k);
            var len: usize = 0;
            return PgConn.open(gpa, io, .{
                .host = if (saved.host.len > 0) saved.host else "localhost",
                .port = if (saved.port > 0) saved.port else 5432,
                .user = if (saved.user.len > 0) saved.user else "postgres",
                .password = pw orelse kept orelse "",
                .database = saved.database,
                .read_only = saved.read_only,
                .tls = saved.tls,
            }, &failure.buf, &len) catch {
                failure.len = len;
                return null;
            };
        },
        .oracle => {
            const kept = if (pw == null) password(gpa, saved.id) else null;
            defer if (kept) |k| gpa.free(k);
            var len: usize = 0;
            return OracleConn.open(gpa, io, .{
                .host = if (saved.host.len > 0) saved.host else "localhost",
                .port = if (saved.port > 0) saved.port else 1521,
                .user = saved.user,
                .password = pw orelse kept orelse "",
                .service = saved.database,
                .read_only = saved.read_only,
                .tcps = saved.tls == .require or saved.tls == .verify,
            }, &failure.buf, &len) catch {
                failure.len = len;
                return null;
            };
        },
        .mssql => {
            const kept = if (pw == null) password(gpa, saved.id) else null;
            defer if (kept) |k| gpa.free(k);
            var len: usize = 0;
            return MssqlConn.open(gpa, io, .{
                .host = if (saved.host.len > 0) saved.host else "localhost",
                .port = if (saved.port > 0) saved.port else 1433,
                .user = if (saved.user.len > 0) saved.user else "sa",
                .password = pw orelse kept orelse "",
                .database = saved.database,
                .tls = saved.tls,
            }, &failure.buf, &len) catch {
                failure.len = len;
                return null;
            };
        },
        .cassandra => {
            const kept = if (pw == null) password(gpa, saved.id) else null;
            defer if (kept) |k| gpa.free(k);
            var len: usize = 0;
            return CassConn.open(gpa, io, .{
                .host = if (saved.host.len > 0) saved.host else "localhost",
                .port = if (saved.port > 0) saved.port else 9042,
                .user = saved.user,
                .password = pw orelse kept orelse "",
                .keyspace = saved.database,
                .tls = if (saved.tls == .prefer) .off else saved.tls,
            }, &failure.buf, &len) catch {
                failure.len = len;
                return null;
            };
        },
        .mongodb => {
            const kept = if (pw == null) password(gpa, saved.id) else null;
            defer if (kept) |k| gpa.free(k);
            var len: usize = 0;
            return MongoConn.open(gpa, io, .{
                .host = if (saved.host.len > 0) saved.host else "localhost",
                .port = if (saved.port > 0) saved.port else 27017,
                .user = saved.user,
                .password = pw orelse kept orelse "",
                .database = if (saved.database.len > 0) saved.database else "test",
                .tls = if (saved.tls == .prefer) .off else saved.tls,
            }, &failure.buf, &len) catch {
                failure.len = len;
                return null;
            };
        },
        .clickhouse => {
            const kept = if (pw == null) password(gpa, saved.id) else null;
            defer if (kept) |k| gpa.free(k);
            var len: usize = 0;
            return ChConn.open(gpa, io, .{
                .host = if (saved.host.len > 0) saved.host else "localhost",
                .port = if (saved.port > 0) saved.port else 8123,
                .user = saved.user,
                .password = pw orelse kept orelse "",
                .database = saved.database,
                // HTTPS only when asked: a plain port answers plain HTTP.
                .https = saved.tls == .require or saved.tls == .verify,
            }, &failure.buf, &len) catch {
                failure.len = len;
                return null;
            };
        },
        .seaweedfs => {
            const kept = if (pw == null) password(gpa, saved.id) else null;
            defer if (kept) |k| gpa.free(k);
            var len: usize = 0;
            return SeaweedConn.open(gpa, io, .{
                .host = if (saved.host.len > 0) saved.host else "localhost",
                .port = if (saved.port > 0) saved.port else 8888,
                .user = saved.user,
                .password = pw orelse kept orelse "",
                .folder = saved.database,
                // HTTPS only when asked: a filer by itself speaks plain HTTP.
                .https = saved.tls == .require or saved.tls == .verify,
            }, &failure.buf, &len) catch {
                failure.len = len;
                return null;
            };
        },
        .redis => {
            const kept = if (pw == null) password(gpa, saved.id) else null;
            defer if (kept) |k| gpa.free(k);
            var len: usize = 0;
            return RedisConn.open(gpa, io, .{
                .host = if (saved.host.len > 0) saved.host else "localhost",
                .port = if (saved.port > 0) saved.port else 6379,
                .user = saved.user,
                .password = pw orelse kept orelse "",
                .database = saved.database,
                // Redis servers rarely speak TLS: only when asked.
                .tls = if (saved.tls == .prefer) .off else saved.tls,
            }, &failure.buf, &len) catch {
                failure.len = len;
                return null;
            };
        },
        .mysql => {
            const kept = if (pw == null) password(gpa, saved.id) else null;
            defer if (kept) |k| gpa.free(k);
            var len: usize = 0;
            return MyConn.open(gpa, io, .{
                .host = if (saved.host.len > 0) saved.host else "localhost",
                .port = if (saved.port > 0) saved.port else 3306,
                .user = if (saved.user.len > 0) saved.user else "root",
                .password = pw orelse kept orelse "",
                .database = saved.database,
                .read_only = saved.read_only,
                .tls = saved.tls,
            }, &failure.buf, &len) catch {
                failure.len = len;
                return null;
            };
        },
    }
}

/// Opens `saved` through its SSH tunnel when it has one: the tunnel
/// starts, and the connection goes to its local port. `effective` is what
/// the session opens more connections with (the tunnel's port, no SSH).
pub fn openTunneled(gpa: std.mem.Allocator, io: std.Io, saved: store_mod.Saved, pw: ?[]const u8, failure: *Failure, tunnel: *?Tunnel, effective: *store_mod.Saved) ?driver.Conn {
    effective.* = saved;
    tunnel.* = null;
    const direct = saved.tunnel_command.len == 0 and !saved.proxy and !saved.ssh;
    if (direct or saved.kind.file()) return open(gpa, io, saved, pw, failure);
    var why: []const u8 = "";
    const target_host = if (saved.host.len > 0) saved.host else "127.0.0.1";
    const target_port = if (saved.port > 0) saved.port else saved.kind.defaultPort();
    var t: Tunnel = blk: {
        if (saved.tunnel_command.len > 0) break :blk Tunnel.startCommand(gpa, io, saved.tunnel_command, 15_000, &why) catch {
            failure.set(why);
            return null;
        };
        if (saved.proxy) {
            const secret = secretOf(gpa, "proxy", saved.id);
            defer if (secret) |s| gpa.free(s);
            const f = @import("socks_tunnel.zig").Forwarder.start(gpa, io, .{
                .proxy_host = saved.proxy_host,
                .proxy_port = if (saved.proxy_port > 0) saved.proxy_port else 1080,
                .user = saved.proxy_user,
                .password = secret orelse "",
                .target_host = target_host,
                .target_port = target_port,
            }) catch {
                failure.set("Couldn't start the local side of the proxy");
                return null;
            };
            break :blk .{ .forwarder = f, .local_port = f.local_port };
        }
        const secret = secretOf(gpa, "ssh", saved.id);
        defer if (secret) |s| gpa.free(s);
        break :blk Tunnel.start(gpa, io, .{
            .host = saved.ssh_host,
            .port = if (saved.ssh_port > 0) saved.ssh_port else 22,
            .user = saved.ssh_user,
            .key = saved.ssh_key,
            .password = secret orelse "",
            .target_host = target_host,
            .target_port = target_port,
        }, 8_000, &why) catch {
            failure.set(why);
            return null;
        };
    };
    effective.ssh = false;
    effective.proxy = false;
    effective.tunnel_command = "";
    effective.host = "127.0.0.1";
    effective.port = t.local_port;
    // Over the tunnel, TLS is between the two ends of ssh already.
    if (effective.tls == .prefer) effective.tls = .off;
    const conn = open(gpa, io, effective.*, pw, failure) orelse {
        t.stop(io);
        return null;
    };
    tunnel.* = t;
    return conn;
}

/// Whether a second connection to the same database sees the same data
/// (false for SQLite's private in-memory databases).
pub fn canOpenTwice(saved: store_mod.Saved) bool {
    if (saved.kind == .duckdb) return false; // DuckDB locks its file to one database handle.
    if (saved.kind != .sqlite) return true;
    return !std.mem.eql(u8, saved.path, ":memory:") and saved.path.len > 0;
}
