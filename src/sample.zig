//! A sample database to try the app on: a small shop's customers,
//! products and orders.
const std = @import("std");
const driver = @import("driver.zig");

const schema =
    \\CREATE TABLE IF NOT EXISTS customers (
    \\  id INTEGER PRIMARY KEY,
    \\  name TEXT NOT NULL,
    \\  email TEXT UNIQUE,
    \\  city TEXT,
    \\  created_at TEXT DEFAULT (datetime('now'))
    \\);
    \\CREATE TABLE IF NOT EXISTS products (
    \\  id INTEGER PRIMARY KEY,
    \\  sku TEXT NOT NULL UNIQUE,
    \\  name TEXT NOT NULL,
    \\  price REAL NOT NULL CHECK (price >= 0),
    \\  stock INTEGER NOT NULL DEFAULT 0
    \\);
    \\CREATE TABLE IF NOT EXISTS orders (
    \\  id INTEGER PRIMARY KEY,
    \\  customer_id INTEGER NOT NULL REFERENCES customers(id),
    \\  status TEXT NOT NULL DEFAULT 'pending',
    \\  ordered_at TEXT NOT NULL,
    \\  note TEXT
    \\);
    \\CREATE TABLE IF NOT EXISTS order_items (
    \\  order_id INTEGER NOT NULL REFERENCES orders(id),
    \\  product_id INTEGER NOT NULL REFERENCES products(id),
    \\  quantity INTEGER NOT NULL,
    \\  PRIMARY KEY (order_id, product_id)
    \\) WITHOUT ROWID;
    \\CREATE INDEX IF NOT EXISTS orders_by_customer ON orders(customer_id);
    \\CREATE TRIGGER IF NOT EXISTS stock_after_item AFTER INSERT ON order_items BEGIN UPDATE products SET stock = max(0, stock - NEW.quantity) WHERE id = NEW.product_id; END;
    \\CREATE VIEW IF NOT EXISTS order_totals AS
    \\  SELECT o.id AS order_id, c.name AS customer, o.status,
    \\         round(sum(i.quantity * p.price), 2) AS total
    \\  FROM orders o
    \\  JOIN customers c ON c.id = o.customer_id
    \\  JOIN order_items i ON i.order_id = o.id
    \\  JOIN products p ON p.id = i.product_id
    \\  GROUP BY o.id;
;

const first = [_][]const u8{ "Ada", "Grace", "Alan", "Linh", "Minh", "Hoa", "Edsger", "Barbara", "Donald", "Mai", "Tuan", "Lan", "Ken", "Yuki", "Sofia", "Omar" };
const last = [_][]const u8{ "Lovelace", "Hopper", "Turing", "Nguyen", "Tran", "Le", "Dijkstra", "Liskov", "Knuth", "Pham", "Hoang", "Vu", "Thompson", "Sato", "Rossi", "Haddad" };
const cities = [_][]const u8{ "Hanoi", "Ho Chi Minh City", "Da Nang", "London", "Paris", "Tokyo", "Berlin", "New York" };
const items = [_][]const u8{ "Keyboard", "Mouse", "Monitor", "Laptop Stand", "USB-C Hub", "Webcam", "Headphones", "Desk Lamp", "Notebook", "Pen Set", "Chair Mat", "Cable Box" };
const statuses = [_][]const u8{ "pending", "paid", "shipped", "delivered", "cancelled" };

/// Fills an empty database with the sample's tables and rows.
pub fn fill(gpa: std.mem.Allocator, conn: driver.Conn) !void {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var it = std.mem.splitSequence(u8, schema, ";\n");
    while (it.next()) |stmt| {
        if (std.mem.trim(u8, stmt, " \n").len == 0) continue;
        try exec(gpa, conn, stmt, &.{});
    }
    var existing = try conn.run(gpa, "SELECT count(*) FROM customers", &.{});
    defer existing.deinit();
    if (!std.mem.eql(u8, existing.cell(0, 0).text, "0")) return;

    var prng: std.Random.DefaultPrng = .init(42);
    const r = prng.random();
    try exec(gpa, conn, "BEGIN", &.{});
    errdefer exec(gpa, conn, "ROLLBACK", &.{}) catch {};
    for (0..240) |i| {
        const f = first[r.uintLessThan(usize, first.len)];
        const l = last[r.uintLessThan(usize, last.len)];
        const name = try std.fmt.allocPrint(a, "{s} {s}", .{ f, l });
        const email = try std.fmt.allocPrint(a, "{s}.{s}{d}@example.com", .{ f, l, i });
        for (email) |*ch| ch.* = std.ascii.toLower(ch.*);
        const city: driver.Param = if (r.uintLessThan(u8, 10) == 0) .null else .{ .text = cities[r.uintLessThan(usize, cities.len)] };
        try exec(gpa, conn, "INSERT INTO customers (name, email, city) VALUES (?, ?, ?)", &.{ .{ .text = name }, .{ .text = email }, city });
    }
    for (items, 0..) |item, i| {
        const sku = try std.fmt.allocPrint(a, "SKU-{d:0>4}", .{1000 + i * 7});
        const price = try std.fmt.allocPrint(a, "{d}.{d:0>2}", .{ 5 + r.uintLessThan(u32, 300), r.uintLessThan(u32, 100) });
        try exec(gpa, conn, "INSERT INTO products (sku, name, price, stock) VALUES (?, ?, CAST(? AS REAL), ?)", &.{ .{ .text = sku }, .{ .text = item }, .{ .text = price }, .{ .integer = @as(i64, r.uintLessThan(u32, 500)) } });
    }
    for (1..1201) |i| {
        const at = try std.fmt.allocPrint(a, "2026-{d:0>2}-{d:0>2} {d:0>2}:{d:0>2}:00", .{ 1 + r.uintLessThan(u8, 10), 1 + r.uintLessThan(u8, 28), r.uintLessThan(u8, 24), r.uintLessThan(u8, 60) });
        const note: driver.Param = if (r.uintLessThan(u8, 6) == 0) .{ .text = "Gift wrap, please" } else .null;
        try exec(gpa, conn, "INSERT INTO orders (customer_id, status, ordered_at, note) VALUES (?, ?, ?, ?)", &.{
            .{ .integer = 1 + @as(i64, r.uintLessThan(u32, 240)) },
            .{ .text = statuses[r.uintLessThan(usize, statuses.len)] },
            .{ .text = at },
            note,
        });
        var used: u16 = 0;
        for (0..1 + r.uintLessThan(usize, 4)) |_| {
            const p = r.uintLessThan(u4, @intCast(items.len));
            if (used & (@as(u16, 1) << p) != 0) continue;
            used |= @as(u16, 1) << p;
            try exec(gpa, conn, "INSERT INTO order_items VALUES (?, ?, ?)", &.{ .{ .integer = @intCast(i) }, .{ .integer = @as(i64, p) + 1 }, .{ .integer = 1 + @as(i64, r.uintLessThan(u32, 5)) } });
        }
    }
    try exec(gpa, conn, "COMMIT", &.{});
}

fn exec(gpa: std.mem.Allocator, conn: driver.Conn, sql: []const u8, params: []const driver.Param) !void {
    var r = conn.run(gpa, sql, params) catch |e| {
        std.log.err("sample: {s}: {s}", .{ sql, conn.lastError() });
        return e;
    };
    r.deinit();
}

test "sample fills a database" {
    const gpa = std.testing.allocator;
    var msg: []const u8 = "";
    const conn = @import("sqlite_driver.zig").SqliteConn.open(gpa, ":memory:", false, &msg) catch return error.SkipZigTest;
    defer conn.close();
    try fill(gpa, conn);
    var r = try conn.run(gpa, "SELECT count(*) FROM order_totals", &.{});
    defer r.deinit();
    try std.testing.expect(!std.mem.eql(u8, r.cell(0, 0).text, "0"));
}
