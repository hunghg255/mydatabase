//! The AI assistant's requests: the Claude API's Messages endpoint or OpenAI's
//! Chat Completions, over `std.http.Client` (HTTPS), run in a thread and handed
//! back to the main thread as the query worker does. The conversation carries
//! the editor's SQL and the schema of the tables it names; it never carries
//! rows.
const std = @import("std");
const builtin = @import("builtin");

const mainthread = if (builtin.os.tag == .wasi) struct {
    pub fn init() !void {}
    pub fn post(_: ?*anyopaque, _: *const fn (?*anyopaque) callconv(.c) void) bool {
        return false;
    }
} else @import("mainthread");

pub const Provider = @import("store.zig").AiProvider;

/// The providers' names, in `Provider`'s order.
pub const provider_labels = [_][]const u8{ "Anthropic (Claude)", "OpenAI", "Ollama (on this machine)", "Custom (OpenAI-compatible)" };

pub const default_model = "claude-opus-5-5";
pub const openai_default_model = "gpt-6-astra";
pub const endpoint = "https://api.anthropic.com/v1/messages";
pub const openai_endpoint = "https://api.openai.com/v1/chat/completions";
pub const ollama_endpoint = "http://localhost:11434/v1/chat/completions";
pub const ollama_default_model = "llama3.2";

pub fn defaultModel(p: Provider) []const u8 {
    return switch (p) {
        .anthropic => default_model,
        .openai => openai_default_model,
        .ollama => ollama_default_model,
        .custom => "",
    };
}

/// Where `p` answers, given what the settings say ("" for the default).
pub fn endpointOf(p: Provider, setting: []const u8) []const u8 {
    return switch (p) {
        .anthropic => endpoint,
        .openai => openai_endpoint,
        .ollama => if (setting.len > 0) setting else ollama_endpoint,
        .custom => setting,
    };
}

/// A key is a must: the others may run without one.
pub fn needsKey(p: Provider) bool {
    return p == .anthropic or p == .openai;
}

/// The address is this machine, so nothing leaves it.
pub fn isLocal(url: []const u8) bool {
    const uri = std.Uri.parse(url) catch return false;
    const host = uri.host orelse return false;
    var buf: [256]u8 = undefined;
    const name = host.toRaw(&buf) catch return false;
    return std.ascii.eqlIgnoreCase(name, "localhost") or std.mem.startsWith(u8, name, "127.") or std.mem.eql(u8, name, "::1") or std.mem.eql(u8, name, "[::1]");
}
pub const api_version = "2026-10-21";
/// Refusals are retried by the API on a fallback model it picks.
pub const fallback_beta = "server-side-fallback-2026-07-01";

pub const Role = enum { user, assistant };

pub const Turn = struct {
    role: Role,
    text: []const u8,
};

/// The request body: model, system prompt and turns.
pub fn body(a: std.mem.Allocator, model: []const u8, system: []const u8, turns: []const Turn) ![]u8 {
    const Msg = struct { role: []const u8, content: []const u8 };
    const msgs = try a.alloc(Msg, turns.len);
    for (turns, msgs) |t, *m| m.* = .{ .role = @tagName(t.role), .content = t.text };
    return std.json.Stringify.valueAlloc(a, .{
        .model = model,
        .max_tokens = 16000,
        .system = system,
        .messages = msgs,
        .fallbacks = "default",
    }, .{});
}

/// The request body for Chat Completions: the system prompt is its first
/// message. It sets no token limit: the name of that field differs by model.
pub fn openaiBody(a: std.mem.Allocator, model: []const u8, system: []const u8, turns: []const Turn) ![]u8 {
    const Msg = struct { role: []const u8, content: []const u8 };
    const msgs = try a.alloc(Msg, turns.len + 1);
    msgs[0] = .{ .role = "system", .content = system };
    for (turns, msgs[1..]) |t, *m| m.* = .{ .role = @tagName(t.role), .content = t.text };
    return std.json.Stringify.valueAlloc(a, .{ .model = model, .messages = msgs }, .{});
}

/// The body `provider` takes.
pub fn requestBody(a: std.mem.Allocator, provider: Provider, model: []const u8, system: []const u8, turns: []const Turn) ![]u8 {
    return switch (provider) {
        .anthropic => body(a, model, system, turns),
        .openai, .ollama, .custom => openaiBody(a, model, system, turns),
    };
}

/// What came back: the reply's text, or why there is none.
pub const Reply = union(enum) {
    text: []const u8,
    refused: []const u8,
    failed: []const u8,
};

/// Reads a Messages response (or an error response) into a reply.
pub fn parse(a: std.mem.Allocator, status: u16, bytes: []const u8) Reply {
    const Block = struct { type: []const u8 = "", text: ?[]const u8 = null };
    const Err = struct { type: []const u8 = "", message: []const u8 = "" };
    const Details = struct { category: ?[]const u8 = null, explanation: ?[]const u8 = null };
    const Resp = struct {
        content: []const Block = &.{},
        stop_reason: ?[]const u8 = null,
        stop_details: ?Details = null,
        @"error": ?Err = null,
    };
    const r = std.json.parseFromSliceLeaky(Resp, a, bytes, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch {
        return .{ .failed = std.fmt.allocPrint(a, "HTTP {d}: the reply isn't JSON", .{status}) catch "Bad reply" };
    };
    if (r.@"error") |e| return .{ .failed = std.fmt.allocPrint(a, "{s}: {s}", .{ e.type, e.message }) catch e.message };
    if (r.stop_reason) |sr| if (std.mem.eql(u8, sr, "refusal")) {
        const why = if (r.stop_details) |d| d.explanation orelse d.category orelse "" else "";
        return .{ .refused = if (why.len > 0) why else "The model declined this request." };
    };
    var out: std.ArrayList(u8) = .empty;
    for (r.content) |b| if (std.mem.eql(u8, b.type, "text")) if (b.text) |t| {
        out.appendSlice(a, t) catch {};
    };
    if (out.items.len == 0) return .{ .failed = "The reply has no text" };
    return .{ .text = out.items };
}

/// Reads a Chat Completions response (or an error response) into a reply.
pub fn parseOpenai(a: std.mem.Allocator, status: u16, bytes: []const u8) Reply {
    const Message = struct { content: ?[]const u8 = null, refusal: ?[]const u8 = null };
    const Choice = struct { message: Message = .{} };
    const Err = struct { type: ?[]const u8 = null, message: []const u8 = "" };
    const Resp = struct { choices: []const Choice = &.{}, @"error": ?Err = null };
    const r = std.json.parseFromSliceLeaky(Resp, a, bytes, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch {
        return .{ .failed = std.fmt.allocPrint(a, "HTTP {d}: the reply isn't JSON", .{status}) catch "Bad reply" };
    };
    if (r.@"error") |e| return .{ .failed = if (e.type) |t| std.fmt.allocPrint(a, "{s}: {s}", .{ t, e.message }) catch e.message else e.message };
    if (r.choices.len == 0) return .{ .failed = "The reply has no text" };
    const m = r.choices[0].message;
    if (m.refusal) |why| return .{ .refused = why };
    const text = m.content orelse return .{ .failed = "The reply has no text" };
    if (text.len == 0) return .{ .failed = "The reply has no text" };
    return .{ .text = text };
}

/// The SQL of a reply's fenced code blocks (```sql ... ```), in order.
pub fn codeBlocks(a: std.mem.Allocator, text: []const u8) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var at: usize = 0;
    while (std.mem.indexOfPos(u8, text, at, "```")) |open| {
        const line_end = std.mem.indexOfScalarPos(u8, text, open, '\n') orelse break;
        const close = std.mem.indexOfPos(u8, text, line_end + 1, "```") orelse break;
        try out.append(a, std.mem.trim(u8, text[line_end + 1 .. close], "\r\n"));
        at = close + 3;
    }
    return out.items;
}

/// One request in a thread.
pub const Job = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    arena: std.heap.ArenaAllocator,
    provider: Provider,
    url: []u8,
    payload: []u8,
    key: []u8,
    reply: Reply = .{ .failed = "" },
    on_done: ?*const fn (ctx: *anyopaque, job: *Job) void,
    ctx: *anyopaque,

    pub fn create(gpa: std.mem.Allocator, io: std.Io, provider: Provider, url: []const u8, key: []const u8, payload: []const u8, ctx: *anyopaque, on_done: *const fn (*anyopaque, *Job) void) !*Job {
        const job = try gpa.create(Job);
        job.* = .{
            .gpa = gpa,
            .io = io,
            .arena = .init(gpa),
            .provider = provider,
            .url = try gpa.dupe(u8, url),
            .payload = try gpa.dupe(u8, payload),
            .key = try gpa.dupe(u8, key),
            .on_done = on_done,
            .ctx = ctx,
        };
        return job;
    }

    pub fn destroy(job: *Job) void {
        const gpa = job.gpa;
        std.crypto.secureZero(u8, job.key);
        gpa.free(job.key);
        gpa.free(job.url);
        gpa.free(job.payload);
        job.arena.deinit();
        gpa.destroy(job);
    }

    pub fn start(job: *Job, background: bool) void {
        if (background and builtin.os.tag != .wasi) {
            mainthread.init() catch return job.runHere();
            if (std.Thread.spawn(.{}, threadMain, .{job})) |t| {
                t.detach();
                return;
            } else |_| {}
        }
        job.runHere();
    }

    fn runHere(job: *Job) void {
        job.work();
        finished(job);
    }

    fn threadMain(job: *Job) void {
        job.work();
        if (!mainthread.post(job, finished)) std.log.warn("the AI reply couldn't reach the main thread", .{});
    }

    fn work(job: *Job) void {
        const a = job.arena.allocator();
        var client: std.http.Client = .{ .allocator = job.gpa, .io = job.io };
        defer client.deinit();
        var out: std.Io.Writer.Allocating = .init(a);
        const openai = job.provider != .anthropic;
        const keyed = openai and job.key.len > 0;
        const bearer = if (keyed) std.fmt.allocPrint(a, "Bearer {s}", .{job.key}) catch return else "";
        defer if (keyed) std.crypto.secureZero(u8, @constCast(bearer));
        const result = client.fetch(.{
            .location = .{ .url = job.url },
            .method = .POST,
            .payload = job.payload,
            .response_writer = &out.writer,
            .headers = .{ .content_type = .{ .override = "application/json" } },
            .privileged_headers = if (keyed) &.{
                .{ .name = "authorization", .value = bearer },
            } else if (openai) &.{} else &.{
                .{ .name = "x-api-key", .value = job.key },
            },
            .extra_headers = if (openai) &.{} else &.{
                .{ .name = "anthropic-version", .value = api_version },
                .{ .name = "anthropic-beta", .value = fallback_beta },
            },
        }) catch |e| {
            job.reply = .{ .failed = std.fmt.allocPrint(a, "Couldn't reach the API ({s})", .{@errorName(e)}) catch "Couldn't reach the API" };
            return;
        };
        const status: u16 = @intFromEnum(result.status);
        job.reply = if (openai) parseOpenai(a, status, out.written()) else parse(a, status, out.written());
    }

    fn finished(ctx: ?*anyopaque) callconv(.c) void {
        const job: *Job = @ptrCast(@alignCast(ctx.?));
        if (job.on_done) |f| f(job.ctx, job) else job.destroy();
    }
};

test "where a provider answers, and what stays on this machine" {
    try std.testing.expectEqualStrings(ollama_endpoint, endpointOf(.ollama, ""));
    try std.testing.expectEqualStrings("http://x:1/v1", endpointOf(.ollama, "http://x:1/v1"));
    try std.testing.expectEqualStrings(endpoint, endpointOf(.anthropic, "http://ignored"));
    try std.testing.expect(isLocal(ollama_endpoint));
    try std.testing.expect(isLocal("http://127.0.0.1:8000/v1/chat/completions"));
    try std.testing.expect(!isLocal("https://api.openai.com/v1/chat/completions"));
    try std.testing.expect(!isLocal("http://localhost.example.org/"));
    try std.testing.expect(!isLocal(""));
    try std.testing.expect(!needsKey(.ollama) and needsKey(.openai));
}

test "a local server answers over plain HTTP, with no key" {
    const net = std.Io.net;
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    const addr = try net.IpAddress.parse("127.0.0.1", 0);
    var listener = try addr.listen(io, .{ .reuse_address = true });
    defer listener.deinit(io);
    const Serve = struct {
        fn run(l: *net.Server, i: std.Io) void {
            const stream = l.accept(i) catch return;
            defer stream.close(i);
            var rbuf: [8192]u8 = undefined;
            var wbuf: [4096]u8 = undefined;
            var sr = stream.reader(i, &rbuf);
            var sw = stream.writer(i, &wbuf);
            var http: std.http.Server = .init(&sr.interface, &sw.interface);
            var req = http.receiveHead() catch return;
            var keyed = false;
            var it = req.iterateHeaders();
            while (it.next()) |h| keyed = keyed or std.ascii.eqlIgnoreCase(h.name, "authorization");
            const reply = if (keyed) "{\"choices\":[{\"message\":{\"content\":\"had a key\"}}]}" else "{\"choices\":[{\"message\":{\"content\":\"xin chao\"}}]}";
            req.respond(reply, .{ .extra_headers = &.{.{ .name = "content-type", .value = "application/json" }} }) catch {};
        }
    };
    const thread = try std.Thread.spawn(.{}, Serve.run, .{ &listener, io });
    defer thread.join();
    const url = try std.fmt.allocPrint(gpa, "http://127.0.0.1:{d}/v1/chat/completions", .{listener.socket.address.getPort()});
    defer gpa.free(url);
    const Done = struct {
        fn done(_: *anyopaque, _: *Job) void {}
    };
    var ctx: u8 = 0;
    const job = try Job.create(gpa, io, .ollama, url, "", "{\"model\":\"m\",\"messages\":[]}", &ctx, Done.done);
    defer job.destroy();
    job.start(false);
    try std.testing.expectEqualStrings("xin chao", job.reply.text);
}

test "request body" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const b = try body(arena.allocator(), default_model, "sys", &.{.{ .role = .user, .text = "hi \"there\"" }});
    try std.testing.expectEqualStrings(
        "{\"model\":\"claude-opus-5-5\",\"max_tokens\":16000,\"system\":\"sys\",\"messages\":[{\"role\":\"user\",\"content\":\"hi \\\"there\\\"\"}],\"fallbacks\":\"default\"}",
        b,
    );
}

test "openai's request and replies" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings(
        "{\"model\":\"m\",\"messages\":[{\"role\":\"system\",\"content\":\"sys\"},{\"role\":\"user\",\"content\":\"hi\"},{\"role\":\"assistant\",\"content\":\"yes\"}]}",
        try requestBody(a, .openai, "m", "sys", &.{ .{ .role = .user, .text = "hi" }, .{ .role = .assistant, .text = "yes" } }),
    );
    try std.testing.expectEqualStrings("Use an index.", parseOpenai(a, 200, "{\"id\":\"x\",\"choices\":[{\"index\":0,\"message\":{\"role\":\"assistant\",\"content\":\"Use an index.\",\"refusal\":null},\"finish_reason\":\"stop\"}]}").text);
    try std.testing.expectEqualStrings("No.", parseOpenai(a, 200, "{\"choices\":[{\"message\":{\"content\":null,\"refusal\":\"No.\"}}]}").refused);
    try std.testing.expectEqualStrings("invalid_request_error: Incorrect API key", parseOpenai(a, 401, "{\"error\":{\"message\":\"Incorrect API key\",\"type\":\"invalid_request_error\",\"code\":\"invalid_api_key\"}}").failed);
    try std.testing.expectEqualStrings("Too many", parseOpenai(a, 429, "{\"error\":{\"message\":\"Too many\",\"type\":null}}").failed);
    try std.testing.expectEqualStrings("HTTP 502: the reply isn't JSON", parseOpenai(a, 502, "<html>").failed);
    try std.testing.expectEqualStrings("The reply has no text", parseOpenai(a, 200, "{\"choices\":[]}").failed);
}

test "replies" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const ok = parse(a, 200, "{\"content\":[{\"type\":\"thinking\",\"thinking\":\"\"},{\"type\":\"text\",\"text\":\"Use an index.\"}],\"stop_reason\":\"end_turn\"}");
    try std.testing.expectEqualStrings("Use an index.", ok.text);
    const no = parse(a, 200, "{\"content\":[],\"stop_reason\":\"refusal\",\"stop_details\":{\"type\":\"refusal\",\"category\":\"cyber\",\"explanation\":null}}");
    try std.testing.expectEqualStrings("cyber", no.refused);
    const bad = parse(a, 401, "{\"type\":\"error\",\"error\":{\"type\":\"authentication_error\",\"message\":\"invalid x-api-key\"}}");
    try std.testing.expectEqualStrings("authentication_error: invalid x-api-key", bad.failed);
    const blocks = try codeBlocks(a, "Try:\n```sql\nSELECT 1;\n```\nand\n```\nSELECT 2;\n```");
    try std.testing.expectEqual(@as(usize, 2), blocks.len);
    try std.testing.expectEqualStrings("SELECT 1;", blocks[0]);
}
