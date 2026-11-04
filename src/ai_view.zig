//! The AI assistant's pane beside the tabs: a conversation with Claude or
//! OpenAI about the connection's SQL, replies in Markdown with each SQL block
//! openable in a query tab. It asks once per session and provider before
//! anything of the connection leaves the machine, and sends the schema (table
//! and column names) and the editor's SQL, never rows. Each provider's API key
//! is kept in the system's credential store.
const std = @import("std");
const myzig = @import("myzig");
const ui = myzig.ui;
const ai = @import("ai_client.zig");
const commands = @import("ai_commands.zig");
const Env = @import("env.zig").Env;

const secret_service = "mydatabase";

fn secretAccount(provider: ai.Provider) []const u8 {
    return switch (provider) {
        .anthropic => "anthropic-api-key",
        .openai => "openai-api-key",
        .ollama => "ollama-api-key",
        .custom => "custom-api-key",
    };
}

fn providerName(provider: ai.Provider) []const u8 {
    return switch (provider) {
        .anthropic => "Anthropic",
        .openai => "OpenAI",
        .ollama => "Ollama",
        .custom => "the custom server",
    };
}

fn savedModel(env: *const Env, provider: ai.Provider) []const u8 {
    const prefs = &env.store.prefs;
    const model = switch (provider) {
        .anthropic => prefs.ai_model_anthropic,
        .openai => prefs.ai_model_openai,
        .ollama => prefs.ai_model_ollama,
        .custom => prefs.ai_model_custom,
    };
    return if (model.len > 0) model else ai.defaultModel(provider);
}

/// Where the settings say `provider` answers.
fn savedUrl(env: *const Env, provider: ai.Provider) []const u8 {
    const prefs = &env.store.prefs;
    return ai.endpointOf(provider, switch (provider) {
        .ollama => prefs.ai_url_ollama,
        .custom => prefs.ai_url_custom,
        else => "",
    });
}

/// Nothing leaves the machine, so nothing needs agreeing to.
fn staysHere(env: *const Env, provider: ai.Provider) bool {
    return !ai.needsKey(provider) and ai.isLocal(savedUrl(env, provider));
}

const Message = struct {
    role: ai.Role,
    text: []u8,
    md: ui.Markdown,
};

pub const Pane = struct {
    gpa: std.mem.Allocator,
    open: bool = false,
    messages: std.ArrayList(*Message) = .empty,
    input: ui.TextArea,
    job: ?*ai.Job = null,
    /// Who the user agreed to send this connection's schema and SQL to.
    consent: ?ai.Provider = null,
    consent_alert: ui.OverlayState = .{},
    /// A message waiting for the consent.
    queued: ?[]u8 = null,
    key_dialog: ui.OverlayState = .{},
    key: ui.TextBuffer = .{},
    model: ui.TextBuffer = .{},
    url: ui.TextBuffer = .{},
    /// The settings dialog's provider, and whether it has a key kept.
    choice: usize = 0,
    choice_box: ui.SelectState = .{},
    key_kept: bool = false,
    width: f32 = 380,

    pub fn init(gpa: std.mem.Allocator) Pane {
        return .{ .gpa = gpa, .input = .init(gpa, "") };
    }

    pub fn deinit(p: *Pane) void {
        if (p.job) |j| j.on_done = null;
        p.clear();
        p.messages.deinit(p.gpa);
        p.input.deinit();
        if (p.queued) |q| p.gpa.free(q);
    }

    fn clear(p: *Pane) void {
        for (p.messages.items) |m| {
            p.gpa.free(m.text);
            m.md.deinit();
            p.gpa.destroy(m);
        }
        p.messages.clearRetainingCapacity();
    }

    fn add(p: *Pane, role: ai.Role, text: []const u8) void {
        const m = p.gpa.create(Message) catch return;
        m.* = .{ .role = role, .text = p.gpa.dupe(u8, text) catch return, .md = .init(p.gpa) };
        p.messages.append(p.gpa, m) catch {};
    }

    /// Opens the pane and asks `prompt` (Explain, Optimize, Fix from a
    /// query tab).
    pub fn ask(p: *Pane, env: *Env, prompt: []const u8) void {
        p.open = true;
        p.send(env, prompt);
    }

    fn apiKey(a: std.mem.Allocator, provider: ai.Provider) ?[]u8 {
        return myzig.secrets.get(a, secret_service, secretAccount(provider)) catch null;
    }

    /// Shows what the settings say for `provider`.
    fn loadChoice(p: *Pane, env: *const Env, provider: ai.Provider) void {
        p.choice = @intFromEnum(provider);
        p.model.set(savedModel(env, provider));
        p.url.set(savedUrl(env, provider));
        var arena: std.heap.ArenaAllocator = .init(p.gpa);
        defer arena.deinit();
        const key = apiKey(arena.allocator(), provider);
        p.key_kept = key != null;
        if (key) |k| std.crypto.secureZero(u8, k);
    }

    fn openSettings(p: *Pane, env: *const Env) void {
        p.key.set("");
        p.loadChoice(env, env.store.prefs.ai_provider);
        p.key_dialog.show();
    }

    /// A message from the input: a command, or a question.
    fn submit(p: *Pane, c: *ui.Context, env: *Env, text: []const u8) void {
        switch (commands.parse(c.alloc(), text) catch .plain) {
            .plain => p.send(env, text),
            .clear => p.clear(),
            .help => p.add(.assistant, commands.help_text),
            .needs_sql => env.info("Write the SQL after the command"),
            .unknown => env.info("No such command: /help lists them"),
            .ask => |question| p.send(env, question),
        }
    }

    /// The tables that complete the `@` being written.
    fn mentions(p: *Pane, c: *ui.Context, env: *Env) void {
        const text = p.input.text(c.alloc());
        const typed = commands.mentionAtEnd(text) orelse return;
        ui.row(c, .{ .width = .fill, .gap = 4, .scroll = true, .scrollbar = false });
        defer ui.end(c);
        var shown: usize = 0;
        for (env.tables) |t| {
            if (typed.len > 0 and std.ascii.findIgnoreCase(t.name, typed) == null) continue;
            ui.keyed(c, shown);
            if (ui.button(c, t.name, .{ .size = 11, .variant = .secondary }).clicked) {
                p.input.setText(commands.completeMention(c.alloc(), text, t.name) catch text);
                c.focus = p.input.id;
            }
            shown += 1;
            if (shown == 6) break;
        }
    }

    fn send(p: *Pane, env: *Env, text: []const u8) void {
        if (p.job != null or text.len == 0) return;
        const provider = env.store.prefs.ai_provider;
        if (p.consent != provider and !staysHere(env, provider)) {
            if (p.queued) |q| p.gpa.free(q);
            p.queued = p.gpa.dupe(u8, text) catch null;
            p.consent_alert.show();
            return;
        }
        var arena: std.heap.ArenaAllocator = .init(p.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const url = savedUrl(env, provider);
        const model = savedModel(env, provider);
        const key = apiKey(a, provider) orelse blk: {
            if (!ai.needsKey(provider) and url.len > 0 and model.len > 0) break :blk @constCast("");
            if (p.queued) |q| p.gpa.free(q);
            p.queued = p.gpa.dupe(u8, text) catch null;
            p.openSettings(env);
            return;
        };
        defer std.crypto.secureZero(u8, key);
        if (url.len == 0 or model.len == 0) {
            p.openSettings(env);
            return;
        }
        p.add(.user, text);
        const turns = a.alloc(ai.Turn, p.messages.items.len) catch return;
        for (p.messages.items, turns) |m, *t| t.* = .{ .role = m.role, .text = m.text };
        const payload = ai.requestBody(a, provider, model, systemPrompt(a, env, text), turns) catch return;
        const job = ai.Job.create(p.gpa, env.io, provider, url, key, payload, p, finished) catch return;
        p.job = job;
        job.start(env.background);
    }

    fn finished(ctx: *anyopaque, job: *ai.Job) void {
        const p: *Pane = @ptrCast(@alignCast(ctx));
        p.job = null;
        switch (job.reply) {
            .text => |t| p.add(.assistant, t),
            .refused => |why| p.add(.assistant, std.fmt.allocPrint(job.arena.allocator(), "_The model declined this request: {s}_", .{why}) catch "_Declined._"),
            .failed => |why| p.add(.assistant, std.fmt.allocPrint(job.arena.allocator(), "**Error:** {s}", .{why}) catch "**Error**"),
        }
        job.destroy();
    }

    /// Returns SQL to open in a new query tab, when one was asked for.
    pub fn view(p: *Pane, c: *ui.Context, env: *Env) ?[]const u8 {
        const th = c.theme;
        var open_sql: ?[]const u8 = null;
        ui.column(c, .{ .width = .{ .px = p.width }, .height = .fill, .background = th.surface });
        defer ui.end(c);
        ui.row(c, .{ .width = .fill, .padding = .xy(12, 8), .gap = 6, .align_items = .center });
        ui.icon(c, "sparkles", .{ .size = 14, .color = th.accent });
        ui.text(c, "Assistant", .{ .size = 14, .weight = .semibold });
        ui.spacer(c);
        if (ui.button(c, "", .{ .icon = "square.and.pencil", .size = 11, .variant = .ghost }).clicked) p.clear();
        if (ui.button(c, "", .{ .icon = "slider.horizontal.3", .size = 11, .variant = .ghost }).clicked) p.openSettings(env);
        if (ui.button(c, "", .{ .icon = "xmark", .size = 11, .variant = .ghost }).clicked) p.open = false;
        ui.end(c);
        ui.divider(c);

        ui.scroll(c, .{ .width = .fill, .grow = 1, .padding = .all(12), .gap = 10, .follow_end = true });
        if (p.messages.items.len == 0) {
            ui.text(c, "Ask about this database: write a query, explain one, find why it's slow. The schema and the editor's SQL go with each question; rows never do.", .{ .size = 12, .color = th.muted, .wrap = true });
        }
        for (p.messages.items, 0..) |m, i| {
            ui.keyed(c, i);
            const mine = m.role == .user;
            ui.column(c, .{ .width = .fill, .padding = .all(10), .radius = 10, .gap = 6, .background = if (mine) th.accent.alpha(0.12) else th.background });
            if (mine) {
                ui.text(c, m.text, .{ .size = 13, .wrap = true });
            } else {
                const r = ui.markdown(c, m.text, .{ .state = &m.md });
                if (r.link) |url| _ = myzig.shell.openUrl(url);
                const blocks = ai.codeBlocks(c.alloc(), m.text) catch &.{};
                for (blocks, 0..) |sql, bi| {
                    ui.keyed(c, bi);
                    if (ui.button(c, c.print("Open SQL {d} in a Query Tab", .{bi + 1}), .{ .size = 11, .icon = "square.and.pencil", .variant = .ghost }).clicked) open_sql = sql;
                }
            }
            ui.end(c);
        }
        if (p.job != null) {
            ui.row(c, .{ .gap = 8, .align_items = .center });
            ui.spinner(c, .{ .size = 14 });
            ui.text(c, "Thinking…", .{ .size = 12, .color = th.muted });
            ui.end(c);
            c.animationFrame();
        }
        ui.end(c);

        ui.divider(c);
        ui.column(c, .{ .width = .fill, .padding = .all(10), .gap = 6 });
        _ = ui.textArea(c, &p.input, .{ .lines = .{ 2, 6 }, .size = 13, .placeholder = "Ask about your data, /help for commands, @table for its columns (⌘↵ sends)" });
        p.mentions(c, env);
        ui.row(c, .{ .width = .fill, .gap = 6, .align_items = .center });
        const provider = env.store.prefs.ai_provider;
        ui.text(c, if (staysHere(env, provider)) "Schema + SQL stay on this machine" else if (p.consent == provider) c.print("Sending schema + SQL to {s}", .{providerName(provider)}) else c.print("{s}: asks before sending", .{providerName(provider)}), .{ .size = 11, .color = th.muted });
        ui.spacer(c);
        const send_now = ui.button(c, "Send", .{ .size = 12, .variant = .primary, .disabled = p.job != null }).clicked or
            (c.focus == p.input.id and c.shortcut(.{ .key = ui.Shortcut.enter, .cmd = true }));
        ui.end(c);
        ui.end(c);
        if (send_now) {
            const text = p.input.text(c.alloc());
            const t = std.mem.trim(u8, text, " \r\n\t");
            if (t.len > 0) {
                p.submit(c, env, t);
                if ((p.consent == provider or staysHere(env, provider)) and p.queued == null) p.input.setText("");
            }
        }
        p.dialogs(c, env);
        return open_sql;
    }

    fn dialogs(p: *Pane, c: *ui.Context, env: *Env) void {
        const provider = env.store.prefs.ai_provider;
        switch (ui.alertDialog(c, &p.consent_alert, c.print("Send this connection's schema to {s}?", .{providerName(provider)}), c.print("Questions about “{s}” go to {s}'s API with its table and column names and the editor's SQL. Rows are never sent.", .{ env.name, providerName(provider) }), &.{ "Cancel", "Allow for This Session" })) {
            .chosen => |b| if (b == 1) {
                p.consent = provider;
                if (p.queued) |q| {
                    p.queued = null;
                    defer p.gpa.free(q);
                    p.send(env, q);
                    p.input.setText("");
                }
            } else p.dropQueued(),
            .dismissed => p.dropQueued(),
            .none => {},
        }
        if (ui.dialog(c, &p.key_dialog, .{ .width = .{ .px = 440 } })) |d| {
            defer d.end();
            ui.text(c, "Assistant Settings", .{ .size = 15, .weight = .bold });
            if (ui.select(c, &p.choice, &ai.provider_labels, &p.choice_box, .{ .width = .fill }).changed) {
                p.key.set("");
                p.loadChoice(env, @enumFromInt(@min(p.choice, ai.provider_labels.len - 1)));
            }
            const chosen: ai.Provider = @enumFromInt(@min(p.choice, ai.provider_labels.len - 1));
            ui.text(c, switch (chosen) {
                .anthropic => "Your Claude API key, from platform.claude.com. It is kept in the system's credential store.",
                .openai => "Your OpenAI API key, from platform.openai.com. It is kept in the system's credential store.",
                .ollama => "Ollama on this machine: nothing leaves it. Pull a model first (ollama pull llama3.2). No key is needed.",
                .custom => "Any server that speaks OpenAI's Chat Completions: LM Studio, llama.cpp, vLLM, a router. Questions go to the address below; a key is kept in the system's credential store if it takes one.",
            }, .{ .size = 12, .color = c.theme.muted, .wrap = true });
            _ = ui.textField(c, &p.key, .{ .width = .fill, .password = true, .placeholder = if (p.key_kept) "A key is kept. Leave empty to keep it." else switch (chosen) {
                .anthropic => "sk-ant-…",
                .openai => "sk-…",
                .ollama, .custom => "No key",
            }, .label = "API key" });
            _ = ui.textField(c, &p.model, .{ .width = .fill, .placeholder = if (chosen == .custom) "The model's name" else ai.defaultModel(chosen), .label = "Model" });
            if (!ai.needsKey(chosen)) _ = ui.textField(c, &p.url, .{ .width = .fill, .placeholder = "http://localhost:1234/v1/chat/completions", .label = "Address" });
            ui.row(c, .{ .gap = 8, .justify = .end, .width = .fill });
            defer ui.end(c);
            if (ui.button(c, "Cancel", .{}).clicked) {
                p.key_dialog.close();
                p.dropQueued();
            }
            if (ui.button(c, "Save", .{ .variant = .primary }).clicked) {
                const k = std.mem.trim(u8, p.key.text(), " ");
                if (k.len > 0) myzig.secrets.set(p.gpa, secret_service, secretAccount(chosen), k) catch {
                    _ = env.toasts.add(.{ .title = "Couldn't keep the key", .kind = .@"error" });
                };
                p.key.set("");
                const m = std.mem.trim(u8, p.model.text(), " ");
                const address = std.mem.trim(u8, p.url.text(), " ");
                env.store.keepAi(chosen, if (std.mem.eql(u8, m, ai.defaultModel(chosen))) "" else m, if (std.mem.eql(u8, address, ai.ollama_endpoint)) "" else address);
                p.key_dialog.close();
                if (p.queued) |q| {
                    p.queued = null;
                    defer p.gpa.free(q);
                    p.send(env, q);
                    p.input.setText("");
                }
            }
        }
    }

    fn dropQueued(p: *Pane) void {
        if (p.queued) |q| p.gpa.free(q);
        p.queued = null;
    }
};

/// The system prompt: what the assistant is, the engine, and the schema
/// (every table's name; the columns of the tables the question names).
fn systemPrompt(a: std.mem.Allocator, env: *Env, question: []const u8) []const u8 {
    var out: std.ArrayList(u8) = .empty;
    out.print(a,
        \\You help a developer with SQL inside mydatabase, a database client. The connection is {s} ("{s}").
        \\Answer briefly. Put SQL in ```sql fenced blocks, one statement per block when you can, written for this engine.
        \\You see the schema, not the data. Say so when an answer depends on the data.
        \\
        \\Tables and views:
        \\
    , .{ env.saved.kind.label(), env.name }) catch return "";
    for (env.tables[0..@min(env.tables.len, 300)]) |t| {
        out.print(a, "- {s}{s}", .{ t.name, if (t.kind == .view) " (view)" else "" }) catch break;
        // Columns for the tables the question (with its SQL) names.
        if (std.ascii.findIgnoreCase(question, t.name) != null) {
            out.appendSlice(a, ": ") catch break;
            for (env.columnsOf(t.name), 0..) |col, i| {
                if (i > 0) out.appendSlice(a, ", ") catch break;
                out.print(a, "{s} {s}{s}", .{ col.name, col.type_name, if (col.primary_key) " PK" else "" }) catch break;
            }
        }
        out.append(a, '\n') catch break;
    }
    return out.items;
}
