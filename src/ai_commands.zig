//! The assistant's slash commands and `@table` mentions.
const std = @import("std");

pub const Parsed = union(enum) {
    /// A question as it is.
    plain,
    clear,
    help,
    /// A command without the SQL it needs.
    needs_sql,
    unknown,
    /// What to ask.
    ask: []const u8,
};

pub const help_text =
    \\Commands:
    \\/explain SQL: what a statement does
    \\/optimize SQL: how to make it faster
    \\/review SQL: risks and mistakes
    \\/fix SQL: correct a statement
    \\/clear: start the conversation again
    \\
    \\Write @table to send that table's columns with your question.
;

/// What a message asks for.
pub fn parse(a: std.mem.Allocator, text: []const u8) !Parsed {
    if (text.len == 0 or text[0] != '/') return .plain;
    const end = std.mem.indexOfAny(u8, text, " \t\r\n") orelse text.len;
    const word = text[1..end];
    const rest = std.mem.trim(u8, text[end..], " \t\r\n");
    if (std.ascii.eqlIgnoreCase(word, "clear")) return .clear;
    if (std.ascii.eqlIgnoreCase(word, "help")) return .help;
    const asks = [_]struct { []const u8, []const u8 }{
        .{ "explain", "Explain what this SQL does, step by step, and point out anything risky or slow" },
        .{ "optimize", "Make this SQL faster. Say which indexes or rewrites would help and why" },
        .{ "review", "Review this SQL for mistakes, risks and edge cases" },
        .{ "fix", "This SQL doesn't work. Correct it and say what was wrong" },
    };
    for (asks) |entry| if (std.ascii.eqlIgnoreCase(word, entry[0])) {
        if (rest.len == 0) return .needs_sql;
        return .{ .ask = try std.fmt.allocPrint(a, "{s}:\n\n```sql\n{s}\n```", .{ entry[1], rest }) };
    };
    return .unknown;
}

/// The word being written at the end of `text`, when it starts with `@`.
pub fn mentionAtEnd(text: []const u8) ?[]const u8 {
    const start = if (std.mem.lastIndexOfAny(u8, text, " \t\r\n")) |i| i + 1 else 0;
    const word = text[start..];
    if (word.len == 0 or word[0] != '@') return null;
    return word[1..];
}

/// `text` with the mention at its end replaced by `@table `.
pub fn completeMention(a: std.mem.Allocator, text: []const u8, table: []const u8) ![]const u8 {
    const typed = mentionAtEnd(text) orelse return a.dupe(u8, text);
    return std.fmt.allocPrint(a, "{s}@{s} ", .{ text[0 .. text.len - typed.len - 1], table });
}

test "commands and what they need" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqual(Parsed.plain, try parse(a, "why is this slow?"));
    try std.testing.expectEqual(Parsed.clear, try parse(a, "/clear"));
    try std.testing.expectEqual(Parsed.needs_sql, try parse(a, "/explain  "));
    try std.testing.expectEqual(Parsed.unknown, try parse(a, "/nope x"));
    const asked = try parse(a, "/review SELECT 1");
    try std.testing.expect(std.mem.indexOf(u8, asked.ask, "```sql\nSELECT 1\n```") != null);
}

test "mentions at the end of what is written" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("ord", mentionAtEnd("look at @ord").?);
    try std.testing.expect(mentionAtEnd("look at @ord x") == null);
    try std.testing.expect(mentionAtEnd("a@b.c d") == null);
    try std.testing.expectEqualStrings("look at @orders ", try completeMention(a, "look at @ord", "orders"));
}
