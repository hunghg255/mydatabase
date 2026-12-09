//! A query tab: an SQL editor over the results of what it ran. ⌘↵ runs the
//! selection or the statement under the caret, ⇧⌘↵ the whole script; each
//! statement's outcome gets a result tab of its own.
const std = @import("std");
const ui = @import("myzig").ui;
const driver = @import("driver.zig");
const Env = @import("env.zig").Env;
const Grid = @import("grid.zig").Grid;
const sqlsplit = @import("sqlsplit.zig");

const worker = @import("worker.zig");
const connect = @import("connect.zig");
const safety = @import("safety.zig");
const Exporter = @import("export_view.zig").Exporter;
const Tools = @import("editor_tools.zig").Tools;
const vim_mod = @import("vim.zig");
const Outcome = worker.Outcome;
const ParamsPanel = @import("query_params_view.zig").Panel;
const results = @import("query_results.zig");
const CompareView = @import("result_compare.zig").CompareView;

pub const QueryTab = struct {
    env: *Env,
    code: ui.CodeEditor,
    outcomes: std.ArrayList(Outcome) = .empty,
    shown: usize = 0,
    grid: Grid,
    split: f32 = 45,
    ran_ms: i64 = 0,
    /// A new tab gives its editor the keyboard once it is built.
    want_focus: bool = true,
    /// The tab's own connection, so its statements run beside the
    /// sidebar's and the table tabs' (opened at the first run).
    conn: ?driver.Conn = null,
    job: ?*worker.Job = null,
    /// Statements Safe Mode asks about before they run.
    confirm: ui.OverlayState = .{},
    pending: std.ArrayList([]u8) = .empty,
    exporter: Exporter = .{},
    tools: Tools,
    vim: vim_mod.Vim = .{},
    /// Vim's :q asked for the tab to close (the session reads it).
    want_close: bool = false,
    /// The `:name` parameters, and what the panel's Run runs.
    params: ParamsPanel = .{},
    params_scope: Scope = .current,
    /// The results show what the server printed instead of their rows.
    show_output: bool = false,
    /// The outcome a Fetch All running will replace.
    refetch: ?usize = null,
    pinned: bool = false,
    /// The results show a plan as a tree instead of its rows.
    plan_rows: bool = false,
    ai_menu: ui.Menu = .{},
    compare: CompareView,
    /// What Ctrl+K took, for Ctrl+Y.
    killed: std.ArrayList(u8) = .empty,

    pub fn create(env: *Env, sql: []const u8) *QueryTab {
        const q = env.gpa.create(QueryTab) catch @panic("OOM");
        q.* = .{ .env = env, .code = .init(env.gpa, sql, "query.sql"), .grid = .init(env.gpa), .tools = .init(env.gpa), .compare = .init(env.gpa) };
        return q;
    }

    pub fn destroy(q: *QueryTab) void {
        const gpa = q.env.gpa;
        if (q.job) |job| {
            // It frees itself, and the tab's connection, once it stops.
            job.abandon(q.conn != null);
            q.conn = null;
        } else if (q.conn) |c| c.close();
        q.exporter.deinit(gpa);
        q.compare.deinit();
        q.killed.deinit(gpa);
        q.clearPending();
        q.pending.deinit(gpa);
        q.params.deinit(gpa);
        for (q.outcomes.items) |*o| o.pinned = false;
        q.clearOutcomes();
        q.outcomes.deinit(gpa);
        q.grid.deinit();
        q.tools.deinit(gpa);
        q.vim.deinit(gpa);
        q.code.deinit();
        gpa.destroy(q);
    }

    fn clearOutcomes(q: *QueryTab) void {
        const gpa = q.env.gpa;
        var kept: usize = 0;
        for (q.outcomes.items) |*o| {
            if (o.pinned) {
                q.outcomes.items[kept] = o.*;
                kept += 1;
            } else o.deinit(gpa);
        }
        q.outcomes.shrinkRetainingCapacity(kept);
        q.shown = 0;
        q.grid.reset();
    }

    /// A title for the tab: the start of the first statement.
    pub fn title(q: *QueryTab, a: std.mem.Allocator) []const u8 {
        if (q.tools.fileName()) |name| return name;
        const text = q.code.area.text(a);
        const t = std.mem.trim(u8, text, " \t\r\n");
        if (t.len == 0) return "Query";
        const end = std.mem.indexOfAny(u8, t, "\r\n") orelse t.len;
        return t[0..@min(end, 24)];
    }

    pub fn running(q: *const QueryTab) bool {
        return q.job != null;
    }

    pub const Scope = enum { current, all };

    /// The statements a run would send: the selection's, the one under the
    /// caret, or every one. Allocated with `a`.
    pub fn statements(q: *QueryTab, a: std.mem.Allocator, scope: Scope) []const []const u8 {
        const text = q.code.area.text(a);
        const sel = q.code.area.sel;
        // Redis and SeaweedFS: a command a line.
        if (q.env.saved.kind == .redis or q.env.saved.kind == .seaweedfs) return redisLines(a, text, sel, scope);
        var src = text;
        if (scope == .current and sel.hi() > sel.lo()) src = text[sel.lo()..@min(sel.hi(), text.len)];
        const all = (if (q.env.saved.kind == .oracle) @import("oracle_sql.zig").split(a, src) else sqlsplit.split(a, src)) catch return &.{};
        var chosen: []const sqlsplit.Range = all;
        var one: [1]sqlsplit.Range = undefined;
        if (scope == .current and sel.hi() == sel.lo()) {
            one[0] = sqlsplit.at(all, sel.caret) orelse return &.{};
            chosen = &one;
        }
        const out = a.alloc([]const u8, chosen.len) catch return &.{};
        for (chosen, out) |r, *o| o.* = src[r.start..r.end];
        return out;
    }

    /// Runs the statements chosen, in a thread on the tab's connection.
    pub fn run(q: *QueryTab, scope: Scope) void {
        var arena: std.heap.ArenaAllocator = .init(q.env.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        q.params_scope = scope;
        q.runStatements(q.bound(a, q.statements(a, scope)) orelse return);
    }

    /// `stmts` with their parameters' values in; null when the panel needs
    /// the user first. Only SQL has them.
    fn bound(q: *QueryTab, a: std.mem.Allocator, stmts: []const []const u8) ?[]const []const u8 {
        if (!q.env.saved.kind.sql()) return stmts;
        return q.params.prepare(q.env.gpa, a, q.env.conn.dialect, stmts);
    }

    fn clearPending(q: *QueryTab) void {
        for (q.pending.items) |p| q.env.gpa.free(p);
        q.pending.clearRetainingCapacity();
    }

    /// Runs `stmts` once Safe Mode lets them: at once, after asking, or
    /// never.
    pub fn runStatements(q: *QueryTab, stmts: []const []const u8) void {
        if (q.job != null or stmts.len == 0) return;
        const verdict = switch (q.env.saved.kind) {
            .redis => redisVerdict(q.env.saved.level(), stmts),
            .seaweedfs => @import("seaweed_command.zig").verdict(q.env.saved.level(), stmts),
            .mongodb => mongoVerdict(q.env.saved.level(), stmts),
            else => safety.verdictAll(q.env.saved.level(), stmts),
        };
        switch (verdict) {
            .run => q.runNow(stmts),
            .refuse => _ = q.env.toasts.add(.{
                .title = "Read-only connection",
                .description = "Safe Mode refuses statements that write.",
                .kind = .@"error",
            }),
            .confirm => {
                q.clearPending();
                for (stmts) |st| q.pending.append(q.env.gpa, q.env.gpa.dupe(u8, st) catch return) catch return;
                q.confirm.show();
            },
        }
    }

    fn runNow(q: *QueryTab, stmts: []const []const u8) void {
        if (q.job != null or stmts.len == 0) return;
        const env = q.env;
        const conn = q.connection();
        q.clearOutcomes();
        const job = worker.Job.create(env.gpa, env.io, conn, stmts, q, finished) catch return;
        job.collect_output = true;
        q.job = job;
        // Off the main thread only on a connection of its own.
        job.start(env.background and q.conn != null);
    }

    /// Runs an outcome's statement again for all its rows; until it ends, the
    /// rows there are stay, and they stay if it fails.
    pub fn fetchAll(q: *QueryTab, index: usize) void {
        if (q.job != null or index >= q.outcomes.items.len) return;
        const env = q.env;
        const conn = q.connection();
        const job = worker.Job.create(env.gpa, env.io, conn, &.{q.outcomes.items[index].sql}, q, finished) catch return;
        job.row_limit = driver.fetch_all_rows;
        q.refetch = index;
        q.job = job;
        job.start(env.background and q.conn != null);
    }

    fn refetched(q: *QueryTab, index: usize, job: *worker.Job) void {
        const env = q.env;
        if (job.outcomes.items.len == 0 or index >= q.outcomes.items.len) return;
        const got = &job.outcomes.items[0];
        env.store.record(.{ .sql = got.sql, .connection = env.name, .at_ms = env.wallMs(), .ok = got.err == null, .elapsed_ms = got.elapsed_ms });
        if (got.err) |e| {
            if (std.mem.eql(u8, e, "Query cancelled")) {
                _ = env.toasts.add(.{ .title = "Fetch All stopped; the rows here stay" });
            } else _ = env.toasts.add(.{ .title = "Fetch All failed; the rows here stay", .description = e, .kind = .@"error", .timeout = 8 });
            return;
        }
        // A larger result under the same columns: the choice no longer fits.
        q.grid.reset();
        got.pinned = q.outcomes.items[index].pinned;
        std.mem.swap(Outcome, &q.outcomes.items[index], got);
    }

    /// The tab's own connection, or the session's where a second one
    /// would see another database (SQLite's :memory:).
    fn connection(q: *QueryTab) driver.Conn {
        if (q.conn) |c| {
            if (c.alive()) return c;
            c.close();
            q.conn = null;
        }
        if (connect.canOpenTwice(q.env.saved)) {
            var why: connect.Failure = .{};
            if (connect.open(q.env.gpa, q.env.io, q.env.saved, null, &why)) |c| {
                if (q.env.schema().len > 0) c.useSchema(q.env.schema()) catch {};
                q.conn = c;
                return c;
            }
        }
        return q.env.conn;
    }

    /// Forgets the tab's own connection (lost, or the session reconnected);
    /// the next run opens another.
    pub fn dropConnection(q: *QueryTab) void {
        if (q.job != null) return;
        if (q.conn) |c| c.close();
        q.conn = null;
    }

    pub fn stop(q: *QueryTab) void {
        if (q.job) |job| job.cancel();
    }

    fn finished(ctx: *anyopaque, job: *worker.Job) void {
        const q: *QueryTab = @ptrCast(@alignCast(ctx));
        const env = q.env;
        q.job = null;
        if (q.refetch) |index| {
            q.refetch = null;
            q.refetched(index, job);
            job.destroy();
            env.redraw();
            return;
        }
        q.ran_ms = job.elapsed_ms;
        // The outcomes move to the tab, after any pinned; the history records
        // them here, on the main thread.
        const first_new = q.outcomes.items.len;
        for (job.outcomes.items) |o| {
            var moved = o;
            q.outcomes.append(env.gpa, o) catch moved.deinit(env.gpa);
        }
        job.outcomes.clearRetainingCapacity();
        job.destroy();
        const now = env.wallMs();
        for (q.outcomes.items[first_new..]) |o| env.store.record(.{ .sql = o.sql, .connection = env.name, .at_ms = now, .ok = o.err == null, .elapsed_ms = o.elapsed_ms });
        if (q.outcomes.items.len > 0) {
            if (q.outcomes.items[q.outcomes.items.len - 1].err) |e| if (std.mem.eql(u8, e, "Query cancelled")) {
                _ = env.toasts.add(.{ .title = "Query cancelled" });
            };
        }
        q.showBest();
        if (job.elapsed_ms >= 5000) {
            var buf: [160]u8 = undefined;
            const failed = q.outcomes.items.len > 0 and q.outcomes.items[q.outcomes.items.len - 1].err != null;
            env.notifyDone(if (failed) "Query failed" else "Query finished", std.fmt.bufPrint(&buf, "{s} · {d:.1}s", .{ env.name, @as(f64, @floatFromInt(job.elapsed_ms)) / 1000 }) catch env.name);
        }
        for (q.outcomes.items[first_new..]) |o| if (changesSchema(o.sql)) {
            env.schema_dirty = true;
        };
        env.redraw();
    }

    /// Shows the last result with rows, else the last outcome.
    fn showBest(q: *QueryTab) void {
        if (q.outcomes.items.len == 0) return;
        q.shown = q.outcomes.items.len - 1;
        var i = q.outcomes.items.len;
        while (i > 0) {
            i -= 1;
            const o = q.outcomes.items[i];
            if (o.err != null) {
                q.shown = i;
                break;
            }
            if (o.rs) |rs| if (rs.columns.len > 0) {
                q.shown = i;
                break;
            };
        }
    }

    fn redisLines(a: std.mem.Allocator, text: []const u8, sel: ui.TextSel, scope: Scope) []const []const u8 {
        var out: std.ArrayList([]const u8) = .empty;
        var at: usize = 0;
        var it = std.mem.splitScalar(u8, text, '\n');
        while (it.next()) |raw| {
            const start = at;
            at += raw.len + 1;
            const line = std.mem.trim(u8, raw, " \t\r");
            if (line.len == 0 or line[0] == '#') continue;
            if (scope == .current) {
                const lo = sel.lo();
                const hi = sel.hi();
                const touches = if (lo == hi) lo >= start and lo <= start + raw.len else hi > start and lo <= start + raw.len;
                if (!touches) continue;
            }
            out.append(a, line) catch break;
        }
        return out.items;
    }

    fn mongoVerdict(level: safety.Level, stmts: []const []const u8) safety.Verdict {
        const mongo = @import("mongo_driver.zig");
        var v: safety.Verdict = .run;
        for (stmts) |st| {
            if (mongo.isRead(st) or std.mem.startsWith(u8, std.mem.trim(u8, st, " "), "use ")) continue;
            const call = mongo.parseCall(std.mem.trim(u8, st, " \t\r\n;"));
            const dangerous = if (call) |cl| std.mem.eql(u8, cl.method, "drop") or
                ((std.mem.eql(u8, cl.method, "deleteMany") or std.mem.eql(u8, cl.method, "updateMany")) and (std.mem.eql(u8, std.mem.trim(u8, cl.args, " "), "{}") or std.mem.startsWith(u8, std.mem.trim(u8, cl.args, " "), "{},")))
            else
                true;
            const this: safety.Verdict = switch (level) {
                .read_only => .refuse,
                .confirm_writes => .confirm,
                .off => if (dangerous) .confirm else .run,
            };
            v = @enumFromInt(@max(@intFromEnum(v), @intFromEnum(this)));
        }
        return v;
    }

    fn redisVerdict(level: safety.Level, stmts: []const []const u8) safety.Verdict {
        const redis = @import("redis_driver.zig");
        var v: safety.Verdict = .run;
        for (stmts) |st| {
            if (redis.isRead(st)) continue;
            const this: safety.Verdict = switch (level) {
                .read_only => .refuse,
                .confirm_writes => .confirm,
                .off => blk: {
                    var it = std.mem.tokenizeAny(u8, st, " \t");
                    const cmd = it.next() orelse "";
                    const dangerous = [_][]const u8{ "FLUSHALL", "FLUSHDB", "DEL", "UNLINK", "SHUTDOWN" };
                    for (dangerous) |d| if (std.ascii.eqlIgnoreCase(cmd, d)) break :blk .confirm;
                    break :blk .run;
                },
            };
            v = @enumFromInt(@max(@intFromEnum(v), @intFromEnum(this)));
        }
        return v;
    }

    /// Vim's keys, before the editor sees them, while the editor has the
    /// keyboard: in normal, visual and command modes Vim takes what is
    /// typed; in insert mode only Escape.
    fn vimKeys(q: *QueryTab, c: *ui.Context) void {
        if (!q.env.store.prefs.vim or c.focus != q.code.area.id) return;
        const v = &q.vim;
        const ta = &q.code.area;
        var cmd: vim_mod.Command = .none;
        // Control and Command combinations stay the app's (⌘↵, ⌘S...),
        // but Ctrl+R redoes in normal mode.
        if (c.input.shortcut) |sc| if (sc.cmd or sc.ctrl) {
            if (v.mode == .normal and sc.key == 'r' and sc.ctrl) {
                v.redo(ta);
                c.input.shortcut = null;
                c.changed = true;
            }
            return;
        };
        var took = false;
        if (c.input.key) |k| {
            const code: ?u21 = switch (k) {
                .escape => ui.Shortcut.escape,
                .enter => ui.Shortcut.enter,
                .backspace => ui.Shortcut.backspace,
                .left => ui.Shortcut.left,
                .right => ui.Shortcut.right,
                .up => ui.Shortcut.up,
                .down => ui.Shortcut.down,
                else => null,
            };
            if (code) |ch| if (v.mode != .insert or ch == ui.Shortcut.escape) {
                if (v.key(q.env.gpa, ta, ch, &cmd)) took = true;
            };
        }
        if (v.mode != .insert or took) {
            const typed = std.unicode.Utf8View.init(c.input.chars) catch std.unicode.Utf8View.initUnchecked("");
            var it = typed.iterator();
            const was_insert = v.mode == .insert;
            while (it.nextCodepoint()) |cp| {
                if (v.mode == .insert) {
                    // Typed after i, a, o in this same event: the editor's.
                    var buf: [4]u8 = undefined;
                    const n = std.unicode.utf8Encode(cp, &buf) catch continue;
                    if (!was_insert) ta.insert(buf[0..n]);
                    continue;
                }
                _ = v.key(q.env.gpa, ta, cp, &cmd);
                took = true;
            }
        }
        if (took) {
            c.input.key = null;
            c.input.shortcut = null;
            c.input.chars = "";
            c.input.ops = &.{};
            c.changed = true;
        }
        switch (cmd) {
            .none => {},
            .write => q.tools.saveFile(&q.code, q.env, false),
            .quit => q.want_close = true,
            .write_quit => {
                q.tools.saveFile(&q.code, q.env, false);
                q.want_close = true;
            },
            .run => q.run(.current),
        }
    }

    /// Sends the statement under the caret (or the selection) to the
    /// assistant with `what` to do with it.
    pub fn askAi(q: *QueryTab, c: *ui.Context, what: []const u8) void {
        const stmts = q.statements(c.alloc(), .current);
        const sql = if (stmts.len > 0) std.mem.join(c.alloc(), ";\n", stmts) catch "" else q.code.area.text(c.alloc());
        if (std.mem.trim(u8, sql, " \r\n\t").len == 0) return;
        q.env.askAssistant(c.print("{s}:\n\n```sql\n{s}\n```", .{ what, sql }));
    }

    /// Runs the statement under the caret as the engine's EXPLAIN.
    pub fn explain(q: *QueryTab) void {
        var arena: std.heap.ArenaAllocator = .init(q.env.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const stmts = q.bound(a, q.statements(a, .current)) orelse return;
        if (stmts.len == 0) return;
        const prefix = switch (q.env.saved.kind) {
            .sqlite => "EXPLAIN QUERY PLAN ",
            .oracle => "EXPLAIN PLAN FOR ",
            else => "EXPLAIN ",
        };
        const sql = std.fmt.allocPrint(a, "{s}{s}", .{ prefix, stmts[0] }) catch return;
        q.runNow(&.{sql});
    }

    fn changesSchema(stmt: []const u8) bool {
        var it = std.mem.tokenizeAny(u8, stmt, " \t\r\n");
        const first = it.next() orelse return false;
        inline for (.{ "create", "drop", "alter" }) |kw| if (std.ascii.eqlIgnoreCase(first, kw)) return true;
        return false;
    }

    pub fn view(q: *QueryTab, c: *ui.Context) void {
        const th = c.theme;
        ui.column(c, .{ .width = .fill, .height = .fill });
        defer ui.end(c);

        var tb = ui.toolbar(c, .{ .height = 36 });
        if (q.job) |job| {
            if (tb.button("Stop", .{ .icon = "stop.circle" })) q.stop();
            tb.separator();
            ui.row(c, .{ .gap = 6, .align_items = .center, .padding = .xy(6, 0) });
            ui.spinner(c, .{ .size = 14 });
            ui.textf(c, .{ .size = 12, .color = th.muted }, "Running… {d:.1}s", .{@as(f64, @floatFromInt(job.runningMs())) / 1000});
            ui.end(c);
            c.animationFrame();
        } else {
            if (tb.button("Run", .{ .icon = "play.fill" })) q.run(.current);
            if (tb.button("Run All", .{ .icon = "list.bullet" })) q.run(.all);
        }
        tb.separator();
        if (tb.button("Format", .{ .icon = "text.cursor" })) q.tools.formatSql(&q.code, q.env.gpa);
        if (tb.button("Comment", .{ .icon = "chevron.left.forwardslash.chevron.right" })) q.tools.toggleComment(&q.code, q.env.gpa);
        if (q.env.saved.kind.explains() and tb.button("Explain", .{ .icon = "gauge.with.dots.needle.33percent" })) q.explain();
        if (ui.menuButton(c, "Ask AI", &q.ai_menu, .{})) |m| {
            defer m.end();
            if (m.item("Explain", .{ .icon = "sparkles" })) q.askAi(c, "Explain what this SQL does, step by step, and point out anything risky or slow");
            if (m.item("Optimize", .{ .icon = "wand.and.stars" })) q.askAi(c, "Make this SQL faster. Suggest indexes if they would help, and give the rewritten SQL");
            if (m.item("Review", .{ .icon = "checklist" })) q.askAi(c, "Review this SQL. List the problems you find, the worst first, each with a fix: wrong results, missing WHERE or JOIN conditions, slow patterns, risky writes");
        }
        tb.separator();
        if (tb.button("Save Query…", .{ .icon = "star.fill" })) q.tools.name_dialog.show();
        if (tb.button("Save File", .{ .icon = "arrow.up" })) q.tools.saveFile(&q.code, q.env, false);
        if (tb.button("Clear", .{ .icon = "clear" })) {
            q.code.area.setText("");
            c.changed = true;
        }
        tb.spacer();
        tb.end();
        if (q.params.view(c)) q.run(q.params_scope);
        const kept = q.env.store.keys.items;
        const keymap = @import("keymap.zig");
        if (c.shortcut(keymap.of(kept, .format_sql))) q.tools.formatSql(&q.code, q.env.gpa);
        if (c.shortcut(.{ .key = '/', .cmd = true })) q.tools.toggleComment(&q.code, q.env.gpa);
        if (c.shortcut(.{ .key = 's', .cmd = true, .shift = true })) q.tools.saveFile(&q.code, q.env, true);
        if (c.shortcut(keymap.of(kept, .save_file))) q.tools.saveFile(&q.code, q.env, false);
        q.tools.keys(c, &q.code);
        q.vimKeys(c);
        const editor_keys = @import("editor_keys.zig");
        if (q.env.store.prefs.emacs and c.focus == q.code.area.id) editor_keys.handle(c, &q.code.area, q.env.gpa, &q.killed);
        editor_keys.applyTheme(&q.code, q.env.store.prefs.syntax_theme, c.theme.dark);

        // The keys run before the editor would take Enter.
        if (c.shortcut(keymap.of(kept, .run_all))) q.run(.all);
        if (c.shortcut(keymap.of(kept, .run_statement))) q.run(.current);

        var sp = ui.split(c, &q.split, .{ .vertical = true, .percent = true, .min = 80 });
        const ed = ui.codeEditor(c, &q.code, .{ .size = q.env.store.prefs.editor_size, .placeholder = "Write SQL. ⌘↵ runs the statement under the caret, ⇧⌘↵ runs all." });
        q.tools.after(c, &q.code, ed.changed, q.env);
        if (q.want_focus and q.code.area.id != 0) {
            q.want_focus = false;
            c.focus = q.code.area.id;
            c.changed = true;
        }
        sp.second();
        results.view(q, c);
        _ = sp.end();
        q.confirmDialog(c);
        q.tools.nameDialog(c, &q.code, q.env);

        ui.divider(c);
        ui.row(c, .{ .width = .fill, .padding = .xy(10, 4), .gap = 12, .align_items = .center, .background = th.surface });
        defer ui.end(c);
        const ta = &q.code.area;
        const line = ta.caretLine();
        const col = ta.sel.caret - ta.doc.lineStart(line);
        ui.textf(c, .{ .size = 12, .color = th.muted }, "Ln {d}, Col {d}", .{ line + 1, col + 1 });
        if (q.env.store.prefs.vim) {
            ui.badge(c, q.vim.label(), if (q.vim.mode == .insert) th.success else th.accent);
            if (q.vim.mode == .command) ui.textf(c, .{ .size = 12, .mono = true }, ":{s}", .{q.vim.commandLine()});
        }
        ui.spacer(c);
        if (q.outcomes.items.len > 0) ui.textf(c, .{ .size = 12, .color = th.muted }, "{d} statement(s) · {d} ms", .{ q.outcomes.items.len, q.ran_ms });
    }

    fn confirmDialog(q: *QueryTab, c: *ui.Context) void {
        const th = c.theme;
        const d = ui.dialog(c, &q.confirm, .{ .width = .{ .px = 560 }, .dismissible = false }) orelse return;
        defer d.end();
        ui.row(c, .{ .gap = 8, .align_items = .center });
        ui.icon(c, "exclamationmark.triangle", .{ .size = 18, .color = th.warning });
        ui.text(c, "Run these statements?", .{ .size = 15, .weight = .bold });
        ui.end(c);
        ui.textf(c, .{ .size = 12, .color = th.muted, .wrap = true }, "Safe Mode ({s}) on “{s}” asks before statements that write or lose data.", .{ q.env.saved.level().label(), q.env.name });
        ui.scroll(c, .{ .width = .fill, .max_height = 240, .padding = .all(10), .gap = 6, .background = th.surface, .radius = 6, .border = th.border });
        for (q.pending.items) |st| {
            const danger = safety.isDangerous(st);
            ui.text(c, st, .{ .size = 12, .mono = true, .wrap = true, .color = if (danger) th.danger else th.text });
        }
        ui.end(c);
        ui.row(c, .{ .width = .fill, .gap = 8, .justify = .end });
        defer ui.end(c);
        if (ui.button(c, "Cancel", .{}).clicked) {
            q.confirm.close();
            q.clearPending();
        }
        if (ui.button(c, "Run", .{ .variant = .danger }).clicked) {
            q.confirm.close();
            const stmts = c.alloc().alloc([]const u8, q.pending.items.len) catch return;
            for (q.pending.items, stmts) |p, *o| o.* = c.alloc().dupe(u8, p) catch return;
            q.clearPending();
            q.runNow(stmts);
        }
    }
};
