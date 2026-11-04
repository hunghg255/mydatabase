//! The connection form's ways of reaching a database that can't be reached
//! directly: SSH (with a password or saved profile), a SOCKS5 proxy, or a command.
const std = @import("std");
const ui = @import("myzig").ui;
const store_mod = @import("store.zig");
const Welcome = @import("welcome.zig").Welcome;

pub fn view(w: *Welcome, c: *ui.Context, form: anytype, store: *store_mod.Store) void {
    const th = c.theme;
    _ = ui.checkbox(c, "Connect through an SSH tunnel", &w.ssh);
    if (w.ssh) {
        if (store.ssh_profiles.items.len > 0) {
            var names: std.ArrayList([]const u8) = .empty;
            for (store.ssh_profiles.items) |p| names.append(c.alloc(), p.name) catch break;
            const f = form.field("Profile", .{});
            if (ui.select(c, &w.ssh_profile, names.items, &w.ssh_profile_box, .{ .width = .{ .px = 300 } }).changed) {
                const p = store.ssh_profiles.items[@min(w.ssh_profile, store.ssh_profiles.items.len - 1)];
                w.ssh_host.set(p.host);
                var buf: [8]u8 = undefined;
                w.ssh_port.set(std.fmt.bufPrint(&buf, "{d}", .{p.port}) catch "22");
                w.ssh_user.set(p.user);
                w.ssh_key.set(p.key);
            }
            f.end();
        }
        inline for (.{ .{ "SSH host", "ssh_host", "bastion.example.com" }, .{ "SSH port", "ssh_port", "22" }, .{ "SSH user", "ssh_user", "from ~/.ssh/config" }, .{ "Private key", "ssh_key", "empty: the agent's keys" } }) |p| {
            const f = form.field(p[0], .{});
            _ = ui.textField(c, &@field(w, p[1]), .{ .width = .{ .px = 300 }, .label = p[0], .placeholder = p[2] });
            f.end();
        }
        {
            const f = form.field("SSH password", .{});
            _ = ui.textField(c, &w.ssh_password, .{ .width = .{ .px = 300 }, .label = "SSH password", .password = true, .placeholder = "empty: the key or the agent" });
            f.end();
        }
        ui.row(c, .{ .gap = 8, .align_items = .center });
        _ = ui.textField(c, &w.profile_name, .{ .width = .{ .px = 200 }, .size = 12, .label = "Profile name", .placeholder = "Name for these settings" });
        if (ui.button(c, "Keep as a Profile", .{ .size = 12, .disabled = std.mem.trim(u8, w.profile_name.text(), " ").len == 0 }).clicked) {
            store.keepSshProfile(.{
                .name = std.mem.trim(u8, w.profile_name.text(), " "),
                .host = std.mem.trim(u8, w.ssh_host.text(), " "),
                .port = std.fmt.parseInt(u16, w.ssh_port.text(), 10) catch 22,
                .user = std.mem.trim(u8, w.ssh_user.text(), " "),
                .key = std.mem.trim(u8, w.ssh_key.text(), " \""),
            });
            w.profile_name.set("");
            c.changed = true;
        }
        ui.end(c);
        ui.text(c, "Runs the system's ssh (OpenSSH); host and port above are as the SSH host sees them. A password goes to ssh through its askpass and stays in the credential store. Profiles keep no password.", .{ .size = 11, .color = th.muted, .wrap = true });
    }
    _ = ui.checkbox(c, "Connect through a SOCKS5 proxy", &w.proxy);
    if (w.proxy) {
        inline for (.{ .{ "Proxy host", "proxy_host", "proxy.example.com" }, .{ "Proxy port", "proxy_port", "1080" }, .{ "Proxy user", "proxy_user", "empty: no login" } }) |p| {
            const f = form.field(p[0], .{});
            _ = ui.textField(c, &@field(w, p[1]), .{ .width = .{ .px = 300 }, .label = p[0], .placeholder = p[2] });
            f.end();
        }
        const f = form.field("Proxy password", .{});
        _ = ui.textField(c, &w.proxy_password, .{ .width = .{ .px = 300 }, .label = "Proxy password", .password = true });
        f.end();
    }
    {
        const f = form.field("Tunnel command", .{});
        _ = ui.textField(c, &w.tunnel_command, .{ .width = .{ .px = 300 }, .label = "Tunnel command", .placeholder = "optional: a program listening on {port}" });
        f.end();
        if (w.tunnel_command.text().len > 0) ui.text(c, "Runs this program when connecting, with {port} as a free local port, then connects to that port. It runs without a shell, as you. Imported connections never bring a command along.", .{ .size = 11, .color = th.warning, .wrap = true });
    }
}
