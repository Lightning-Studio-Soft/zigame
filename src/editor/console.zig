//! **The console in the log drawer**:
//! one input line under the log, a
//! strip of watch expressions over it, and three kinds of line.
//!
//! | Typed | Runs | Door it shares |
//! | --- | --- | --- |
//! | `/play`, `/test coin`, … | the chat's own `/` command, by the same function | the composer |
//! | `get_entity {"entity": 3}` | the op, by name, with JSON arguments | the MCP tool of that name (`mcp/tools.call`) |
//! | anything else | Lua in the running world's state, **allowed to write** | the `eval` op (read-only for everyone else) |
//! | `:watch <expr>` / `:unwatch <n>` | a watch, re-evaluated every frame, read-only | `Session.watch` |
//!
//! Everything a line prints goes into the log itself (`log_buffer`, scope
//! `console`): the echo, the answer, the error — so the console reads in time
//! order with what the engine logged around it, and the agent's `logs` tool
//! sees what the person typed. An error is a `warn` line (drawn red), not an
//! `err`: a typo in the console is not an engine error and must not count as
//! one in the strip or in the agent's "recent engine errors".
//!
//! **A write is an edit like any other**. A Lua line or a mutating op
//! that changes the world while the game plays is recorded as play-mode edits
//! (`eval_ops.keep`), so the Keep card offers it back at Stop; stopped, the
//! pane records ONE direct edit — `Console: <line>` — and its checkpoint
//! follows the usual quiet interval. Ops that drive the simulation rather than
//! edit it (`play`, `step`, `inject_input`, `load_scene`, …) are never edits.
//!
//! Nothing here draws per-frame allocations: the input, the history and the
//! watches are fixed buffers, and a watch renders into its own.
const std = @import("std");
const dvui = @import("dvui");
const ds = @import("dvui_ds");
const layout = @import("layout.zig");
const theme_dvui = @import("theme_dvui.zig");
const inspect_drawer = @import("inspect_drawer.zig");
const api = @import("../ops/api.zig");
const ops_mod = @import("../ops/ops.zig");
const log_buffer = @import("../ops/log_buffer.zig");
const world_changes = @import("../ops/world_changes.zig");
const eval_ops = @import("../ops/eval_ops.zig");
const mcp_tools = @import("../mcp/tools.zig");

const Session = ops_mod.Session;

/// The input line's dvui tag (what a test clicks to type).
pub const input_tag = "log-console-input";
/// The whole row the line is in.
pub const row_tag = "log-console-row";
/// The "Watch" button beside it: the typed line becomes a watch.
pub const watch_tag = "log-console-watch";
/// The first watch's remove button.
pub const unwatch_tag = "log-console-unwatch";
/// The scope every console line is logged under.
pub const log_scope = "console";

pub const max_watches: usize = 8;
pub const history_len: usize = 32;
/// Longest line the input holds.
pub const line_bytes: usize = 512;
/// Most lines of one answer the log gets; the rest are counted.
pub const max_answer_lines: usize = 24;
/// Longest caption an edit carries into the checkpoint.
pub const caption_bytes: usize = 72;

/// The chat's `/` commands, as the shell hands them over each frame: run the
/// line exactly as the composer would and answer what to echo here.
pub const CommandRunner = struct {
    ctx: *anyopaque,
    run: *const fn (ctx: *anyopaque, line: []const u8) []const u8,
};

/// What a line turned out to be.
pub const Kind = union(enum) {
    empty,
    command,
    op: struct { name: []const u8, arguments: []const u8 },
    watch: []const u8,
    unwatch: usize,
    lua,
};

/// Read a line the way the console will run it. Pure.
pub fn classify(raw: []const u8) Kind {
    const line = std.mem.trim(u8, raw, " \t\r\n");
    if (line.len == 0) return .empty;
    if (line[0] == '/') return .command;
    if (std.mem.startsWith(u8, line, ":watch ")) {
        const source = std.mem.trim(u8, line[":watch ".len..], " \t");
        return if (source.len == 0) .empty else .{ .watch = source };
    }
    if (std.mem.startsWith(u8, line, ":unwatch")) {
        const rest = std.mem.trim(u8, line[":unwatch".len..], " \t");
        const number = std.fmt.parseInt(usize, rest, 10) catch return .lua;
        return .{ .unwatch = number };
    }
    const end = std.mem.indexOfAny(u8, line, " \t{") orelse line.len;
    const name = line[0..end];
    const rest = std.mem.trim(u8, line[end..], " \t");
    if (isTool(name) and (rest.len == 0 or rest[0] == '{')) return .{ .op = .{ .name = name, .arguments = rest } };
    return .lua;
}

/// A tool the console runs by name: every row of `api.tools` but the approval
/// bridge, which is not a capability anybody calls, and the agent's
/// `ask_person` — a question for the person, who is the one typing here.
pub fn isTool(name: []const u8) bool {
    if (std.mem.eql(u8, name, "approve") or std.mem.eql(u8, name, "ask_person")) return false;
    for (api.tools) |tool| {
        if (std.mem.eql(u8, tool.name, name)) return true;
    }
    return false;
}

/// Ops a person uses to DRIVE the game rather than to change it: never a
/// direct edit, never a play-mode edit, whatever they did to the world.
pub fn drivesSimulation(name: []const u8) bool {
    const drivers = [_][]const u8{
        "play",          "pause",             "stop",        "step",        "load_scene", "inject_input",   "rumble",
        "load_snapshot", "snapshot",          "load_game",   "save_game",   "run_tests",  "bench",          "replay",
        "checkpoint",    "keep_play_changes", "show_screen", "hide_screen", "play_sound", "set_bus_volume", "select",
        "controllers",   "play_look",
    };
    for (drivers) |driver| {
        if (std.mem.eql(u8, driver, name)) return true;
    }
    return false;
}

fn toolMutates(name: []const u8) bool {
    for (api.tools) |tool| {
        if (std.mem.eql(u8, tool.name, name)) return tool.mutates;
    }
    return false;
}

/// One watch expression and what it read last frame.
pub const Watch = struct {
    source: [160]u8 = @splat(0),
    source_len: usize = 0,
    value: [256]u8 = @splat(0),
    value_len: usize = 0,
    ok: bool = true,

    pub fn sourceText(self: *const Watch) []const u8 {
        return self.source[0..self.source_len];
    }

    pub fn valueText(self: *const Watch) []const u8 {
        return self.value[0..self.value_len];
    }
};

/// An edit a line made while the scene was stopped: the pane turns it into a
/// direct edit (a note, a line of the agent's context, one checkpoint).
pub const Edit = struct {
    caption: [caption_bytes]u8 = @splat(0),
    len: usize = 0,

    pub fn text(self: *const Edit) []const u8 {
        return self.caption[0..self.len];
    }
};

pub const Console = struct {
    input: [line_bytes]u8 = @splat(0),
    history: [history_len][line_bytes]u8 = undefined,
    history_lens: [history_len]usize = @splat(0),
    history_count: usize = 0,
    /// Where Up/Down is in the history; `history_count` is "the new line".
    recall: usize = 0,
    watches: [max_watches]Watch = @splat(.{}),
    watch_count: usize = 0,
    /// The chat's commands; null in a host with no chat (a test of the pane
    /// alone), where a `/` line says so.
    commands: ?CommandRunner = null,
    /// Keep asking for the keyboard until the field has it (after a run).
    refocus: bool = false,

    /// The text a watch showed last frame (its value, or its error).
    pub fn watchText(self: *const Console, index: usize) []const u8 {
        if (index >= self.watch_count) return "";
        return self.watches[index].valueText();
    }

    /// Add a watch; a full strip drops nothing and says so in the log.
    pub fn addWatch(self: *Console, source: []const u8) void {
        const trimmed = std.mem.trim(u8, source, " \t\r\n");
        if (trimmed.len == 0) return;
        if (self.watch_count == max_watches) {
            log_buffer.pushScoped(.warn, log_scope, "the watch strip is full; :unwatch one first");
            return;
        }
        const watch = &self.watches[self.watch_count];
        watch.* = .{};
        const length = @min(trimmed.len, watch.source.len);
        @memcpy(watch.source[0..length], trimmed[0..length]);
        watch.source_len = length;
        self.watch_count += 1;
    }

    pub fn removeWatch(self: *Console, index: usize) void {
        if (index >= self.watch_count) return;
        var cursor = index;
        while (cursor + 1 < self.watch_count) : (cursor += 1) self.watches[cursor] = self.watches[cursor + 1];
        self.watch_count -= 1;
    }

    /// Re-read every watch from the live world (read-only, no allocation).
    pub fn refreshWatches(self: *Console, session: *Session) void {
        for (self.watches[0..self.watch_count]) |*watch| {
            const answer = session.watch(watch.sourceText(), &watch.value);
            watch.ok = answer.ok;
            watch.value_len = answer.text.len;
        }
    }

    /// Run one line. Answers the direct edit it made while stopped, if any.
    pub fn run(self: *Console, allocator: std.mem.Allocator, session: *Session, raw: []const u8) ?Edit {
        const line = std.mem.trim(u8, raw, " \t\r\n");
        if (line.len == 0) return null;
        self.remember(line);
        echo(line);
        switch (classify(line)) {
            .empty => return null,
            .command => {
                const runner = self.commands orelse {
                    log_buffer.pushScoped(.warn, log_scope, "no chat in this window to run / commands");
                    return null;
                };
                pushLines(.info, runner.run(runner.ctx, line));
                return null;
            },
            .watch => |source| {
                self.addWatch(source);
                return null;
            },
            .unwatch => |number| {
                if (number == 0 or number > self.watch_count) {
                    log_buffer.pushScoped(.warn, log_scope, "no watch with that number (they count from 1)");
                } else self.removeWatch(number - 1);
                return null;
            },
            .op => |op| return runOp(allocator, session, line, op.name, op.arguments),
            .lua => return runLua(allocator, session, line),
        }
    }

    fn remember(self: *Console, line: []const u8) void {
        if (self.history_count > 0) {
            const last = self.history_count - 1;
            if (std.mem.eql(u8, self.history[last][0..self.history_lens[last]], line)) {
                self.recall = self.history_count;
                return;
            }
        }
        if (self.history_count == history_len) {
            var index: usize = 1;
            while (index < history_len) : (index += 1) {
                self.history[index - 1] = self.history[index];
                self.history_lens[index - 1] = self.history_lens[index];
            }
            self.history_count -= 1;
        }
        const length = @min(line.len, line_bytes - 1);
        @memcpy(self.history[self.history_count][0..length], line[0..length]);
        self.history_lens[self.history_count] = length;
        self.history_count += 1;
        self.recall = self.history_count;
    }

    /// Up (`older = true`) or Down through what was run, into the input.
    pub fn recallHistory(self: *Console, older: bool) void {
        if (self.history_count == 0) return;
        if (older) {
            if (self.recall > 0) self.recall -= 1;
        } else if (self.recall < self.history_count) {
            self.recall += 1;
        }
        @memset(&self.input, 0);
        if (self.recall == self.history_count) return;
        const length = self.history_lens[self.recall];
        @memcpy(self.input[0..length], self.history[self.recall][0..length]);
    }

    // ─── Drawing (inside the log drawer) ────────────────────────────────

    /// The watch strip: one row per watch — the expression, what it reads,
    /// and a remove button. Nothing at all while there is no watch.
    pub fn drawWatches(self: *Console, session: *Session) void {
        if (self.watch_count == 0) return;
        self.refreshWatches(session);
        const theme = ds.tokens.current;
        var strip = dvui.box(@src(), .{ .dir = .vertical }, .{
            .expand = .horizontal,
            .padding = ds.paddingXY(layout.snap(theme.space_md), 0),
            .background = true,
            .color_fill = .{ .color = theme.surface_1 },
            .border = .{ .h = layout.snap(theme.border_width) },
            .color_border = .{ .color = theme.border_subtle },
        });
        defer strip.deinit();
        var remove: ?usize = null;
        for (self.watches[0..self.watch_count], 0..) |*watch, index| {
            var row = dvui.box(@src(), .{ .dir = .horizontal, .gap = layout.snap(theme.space_sm) }, .{
                .id_extra = index,
                .expand = .horizontal,
                .min_size_content = .{ .w = 0, .h = layout.control_height },
                .max_size_content = .{ .w = dvui.max_float_safe, .h = layout.control_height },
            });
            defer row.deinit();
            {
                // First and from the right, or a long value leaves it no room.
                var corner = dvui.box(@src(), .{}, .{ .id_extra = index, .gravity_x = 1, .gravity_y = 0.5 });
                defer corner.deinit();
                var close = ds.iconButton(@src(), "unwatch", ds.icons.x).variant(.ghost).size(.sm).idExtra(index);
                if (index == 0) close = close.tag(unwatch_tag);
                if (close.draw()) remove = index;
            }
            // Either may end in "…": a watch on a part of the value shows the rest.
            theme_dvui.oneLine(@src(), watch.sourceText(), .{}, .{
                .id_extra = index,
                .font = ds.fontMono(theme.font_size_sm),
                .color_text = .{ .color = theme.text_muted },
                .gravity_y = 0.5,
                .max_size_content = .{ .w = 260, .h = dvui.max_float_safe },
            });
            theme_dvui.oneLine(@src(), watch.valueText(), .{}, .{
                .id_extra = index,
                .font = ds.fontMono(theme.font_size_sm),
                .color_text = .{ .color = if (watch.ok) theme.text_primary else theme.destructive },
                .gravity_y = 0.5,
                .expand = .horizontal,
            });
        }
        if (remove) |index| self.removeWatch(index);
    }

    /// The input row: a prompt, the line, and Watch, at the foot of the box it
    /// is drawn in (draw it first there). Enter runs the line; Up and Down walk
    /// the history while the line has the keyboard.
    pub fn drawInput(self: *Console, allocator: std.mem.Allocator, session: *Session) ?Edit {
        const theme = ds.tokens.current;
        // The field brings its own 4 px margin (`inspect_drawer.value_margin`),
        // so a 4 px gap puts the prompt and Watch 8 px from it: on the grid.
        var row = dvui.box(@src(), .{ .dir = .horizontal, .gap = layout.snap(theme.space_2xs) }, .{
            .expand = .horizontal,
            .gravity_y = 1,
            .tag = row_tag,
            .padding = ds.paddingXY(layout.snap(theme.space_md), 0),
            .border = .{ .y = layout.snap(theme.border_width) },
            .color_border = .{ .color = theme.border_subtle },
            .background = true,
            .color_fill = .{ .color = theme.surface_0 },
        });
        defer row.deinit();
        dvui.labelNoFmt(@src(), "›", .{}, .{
            .font = ds.fontMono(theme.font_size_md),
            .color_text = .{ .color = theme.accent },
            .gravity_y = 0.5,
        });
        const field = inspect_drawer.textFieldEx(@src(), 0x7c0, &self.input, .{
            .placeholder = "Lua, an op (get_state), or /command — Enter runs",
            .tag = input_tag,
            .focus_now = self.refocus,
            .gives_way = true,
        });
        if (field.focused) self.refocus = false;
        var edit: ?Edit = null;
        if (field.enter_pressed) {
            var line: [line_bytes]u8 = undefined;
            const typed = std.mem.sliceTo(&self.input, 0);
            @memcpy(line[0..typed.len], typed);
            @memset(&self.input, 0);
            edit = self.run(allocator, session, line[0..typed.len]);
            self.refocus = true;
        }
        if (field.focused) {
            for (dvui.events()) |*event| {
                if (event.handled or event.evt != .key) continue;
                const key = event.evt.key;
                if (key.action != .down and key.action != .repeat) continue;
                switch (key.code) {
                    .up => {
                        event.handled = true;
                        self.recallHistory(true);
                    },
                    .down => {
                        event.handled = true;
                        self.recallHistory(false);
                    },
                    else => {},
                }
            }
        }
        var watch_wrap = dvui.box(@src(), .{}, .{ .tag = watch_tag, .gravity_y = 0.5 });
        const watch_pressed = layout.button(@src(), "Watch", .ghost).draw();
        watch_wrap.deinit();
        if (watch_pressed) {
            self.addWatch(std.mem.sliceTo(&self.input, 0));
            @memset(&self.input, 0);
        }
        return edit;
    }
};

// ─── Running a line ──────────────────────────────────────────────────────

fn echo(line: []const u8) void {
    var buffer: [log_buffer.max_line_len]u8 = undefined;
    const text = std.fmt.bufPrint(&buffer, "› {s}", .{line}) catch line;
    log_buffer.pushScoped(.debug, log_scope, text);
}

/// `text` into the log, one entry per line, at most `max_answer_lines`.
fn pushLines(level: std.log.Level, text: []const u8) void {
    var lines = std.mem.splitScalar(u8, std.mem.trimEnd(u8, text, "\r\n"), '\n');
    var count: usize = 0;
    var total: usize = 0;
    while (lines.next()) |raw| {
        total += 1;
        if (count == max_answer_lines) continue;
        log_buffer.pushScoped(level, log_scope, std.mem.trimEnd(u8, raw, "\r"));
        count += 1;
    }
    if (total > count) {
        var buffer: [64]u8 = undefined;
        log_buffer.pushScoped(level, log_scope, std.fmt.bufPrint(&buffer, "… {d} more lines", .{total - count}) catch "…");
    }
}

fn caption(line: []const u8) Edit {
    var edit: Edit = .{};
    const text = std.fmt.bufPrint(&edit.caption, "Console: {s}", .{line}) catch blk: {
        // Too long: cut at a UTF-8 boundary and say so.
        const room = edit.caption.len - "Console: ".len - "…".len;
        var cut = @min(line.len, room);
        while (cut > 0 and (line[cut] & 0xC0) == 0x80) cut -= 1;
        break :blk std.fmt.bufPrint(&edit.caption, "Console: {s}…", .{line[0..cut]}) catch "Console";
    };
    edit.len = text.len;
    return edit;
}

fn runLua(allocator: std.mem.Allocator, session: *Session, line: []const u8) ?Edit {
    const result = session.ops().eval(allocator, .{ .source = line, .allow_writes = true }) catch |err| {
        log_buffer.pushScoped(.warn, log_scope, mcp_tools.describeOpsError(err));
        return null;
    };
    defer Session.freeEvalResult(allocator, result);
    if (result.err.len > 0) {
        pushLines(.warn, result.err);
    } else if (result.value.len > 0) {
        pushLines(.info, result.value);
    }
    return settle(session, line, result.changed, result.kept);
}

/// Tell the person what a write became, and hand a stopped-scene edit back.
fn settle(session: *Session, line: []const u8, changed: bool, kept: u32) ?Edit {
    if (!changed) return null;
    if (session.play_state == .stopped) return caption(line);
    var buffer: [128]u8 = undefined;
    const note = if (kept > 0)
        std.fmt.bufPrint(&buffer, "changed the running game: {d} change{s} on the Keep card at Stop", .{ kept, if (kept == 1) "" else "s" }) catch "changed the running game"
    else
        "changed the running game; Stop restores it (an entity made or removed here is not kept)";
    log_buffer.pushScoped(.info, log_scope, note);
    return null;
}

fn runOp(allocator: std.mem.Allocator, session: *Session, line: []const u8, name: []const u8, arguments_text: []const u8) ?Edit {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var arguments: ?std.json.ObjectMap = null;
    if (arguments_text.len > 0) {
        const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, arguments_text, .{}) catch {
            log_buffer.pushScoped(.warn, log_scope, "the arguments are not JSON: write them as an object, {\"entity\": 3}");
            return null;
        };
        if (parsed != .object) {
            log_buffer.pushScoped(.warn, log_scope, "the arguments must be a JSON object, {\"entity\": 3}");
            return null;
        }
        arguments = parsed.object;
    }

    // An edit is only an edit when the op edits: driving the simulation is
    // play, not tuning.
    const edits = toolMutates(name) and !drivesSimulation(name);
    var snapshot: ?world_changes.Snapshot = if (edits)
        world_changes.Snapshot.take(allocator, &session.world, &session.registry) catch null
    else
        null;
    defer if (snapshot) |*taken| taken.deinit();

    var document: std.Io.Writer.Allocating = .init(arena);
    var out: std.json.Stringify = .{ .writer = &document.writer };
    var problem: []const u8 = "";
    const ctx: mcp_tools.Context = .{
        .arena = arena,
        .io = session.io,
        .ops = session.ops(),
        .project_dir = session.project.root,
    };
    mcp_tools.call(ctx, name, arguments, &out, &problem) catch |err| {
        switch (err) {
            error.InvalidParams => pushLines(.warn, problem),
            error.UnknownTool => log_buffer.pushScoped(.warn, log_scope, "no op by that name"),
            else => log_buffer.pushScoped(.warn, log_scope, @errorName(err)),
        }
        return null;
    };
    reportToolResult(arena, document.written());

    const before = snapshot orelse return null;
    var changes = before.diff(allocator, &session.world, &session.registry) catch return null;
    defer changes.deinit();
    const kept = if (session.play_state == .stopped) 0 else eval_ops.keep(session, changes.items);
    return settle(session, line, changes.items.len > 0, kept);
}

/// The MCP result's text, pretty when it is JSON, red when it is an error.
fn reportToolResult(arena: std.mem.Allocator, result_json: []const u8) void {
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, result_json, .{}) catch {
        pushLines(.info, result_json);
        return;
    };
    const failed = if (parsed.object.get("isError")) |flag| flag == .bool and flag.bool else false;
    const content = parsed.object.get("content") orelse return;
    for (content.array.items) |block| {
        const text = (block.object.get("text") orelse continue);
        if (text != .string) continue;
        const pretty = prettyJson(arena, text.string) orelse text.string;
        pushLines(if (failed) .warn else .info, pretty);
    }
}

fn prettyJson(arena: std.mem.Allocator, text: []const u8) ?[]const u8 {
    const trimmed = std.mem.trim(u8, text, " \r\n");
    if (trimmed.len == 0 or (trimmed[0] != '{' and trimmed[0] != '[')) return null;
    const value = std.json.parseFromSliceLeaky(std.json.Value, arena, trimmed, .{}) catch return null;
    return std.json.Stringify.valueAlloc(arena, value, .{ .whitespace = .indent_2 }) catch null;
}

test {
    _ = @import("console_tests.zig");
}
