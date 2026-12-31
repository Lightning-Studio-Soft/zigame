//! **Turbo mode in the chat** (the rules are
//! `agent/turbo.zig`, the session's half `agent/turbo_run.zig`). With no one
//! at the keyboard, the policy answers every prompt and no card is raised;
//! the chat shows that Turbo mode is on, one line per answer it gave
//! (allowed once per tool, every refusal and decision), and a summary when
//! the run ends.
//!
//! - **On**: Settings > Permissions' Turn on (`permissions_turbo.zig`, through
//!   `snapshot` and `answer`), `/turbo <name>` (alone, the built-in `safe`: a
//!   click on its row in the `/` list, then Enter) or `zigame editor --turbo
//!   <name>`. **Off**: the page's Turn off, `/turbo off`, or the Turbo line's
//!   Turn off.
//! - **A run** starts with the next message sent while Turbo mode is on (the
//!   person's, `--say`'s, the driver's), and ends on its time, money, token or
//!   turn limit, when a turn ends with the work done, when the project's trust
//!   digest changed (a trust card is the person's), or when the CLI exits. A
//!   turn cut off at its step limit is carried on for the agent.
//!
//! Functions of `ChatPane` (`chat_pane.zig` calls them).
const std = @import("std");
const dvui = @import("dvui");
const ds = @import("dvui_ds");
const layout = @import("layout.zig");
const chat_pane = @import("chat_pane.zig");
const chat_composer = @import("chat_composer.zig");
const agent_mod = @import("../agent/agent.zig");
const trust = @import("../project/trust.zig");
const permissions_turbo = @import("permissions_turbo.zig");
const codex_lanes = @import("../lanes/codex_lanes.zig");
const AgentSession = @import("agent_session.zig").AgentSession;
const ChatPane = chat_pane.ChatPane;

const api = agent_mod.api;
const turbo = agent_mod.turbo;
const turbo_run = agent_mod.turbo_run;
const isInterrupted = @import("chat_fold.zig").isInterrupted;

/// The line's tag, and its Turn off's.
pub const line_tag = "chat.turbo";
pub const off_tag = "chat.turbo.off";
/// The word `/turbo` takes to turn Turbo mode off.
pub const off_word = "off";
/// What `/turbo` alone turns on: the built-in policy.
pub const default_policy = turbo.safe_name;

/// The chat's own Turbo state.
pub const State = struct {
    /// The project's trust digest when the run began.
    digest: ?[64]u8 = null,
    /// The run is past a limit and its turn was interrupted.
    interrupted_for: ?turbo.End = null,
    /// Where the policies are read and the run logs written, when not this
    /// user's own folders (`turbo.policiesDir`, `logsDir`): a test's sandbox.
    folders: ?Folders = null,
    /// The last turn ended with lanes' Codex sessions working: once they
    /// have all ended, the chat sends the run's next turn (Claude Code
    /// starts its own when a subagent ends; Codex does not).
    lanes_waited: bool = false,

    /// A new run, or none: what the last one noted goes.
    fn clearRun(self: *State) void {
        self.digest = null;
        self.interrupted_for = null;
        self.lanes_waited = false;
    }
};

pub const Folders = struct {
    policies: []const u8,
    logs: []const u8,
};

fn policiesDir(self: *ChatPane) ?[]u8 {
    if (self.turbo.folders) |folders| return self.allocator.dupe(u8, folders.policies) catch null;
    return turbo.policiesDir(self.allocator);
}

fn logsDir(self: *ChatPane) ?[]u8 {
    if (self.turbo.folders) |folders| return self.allocator.dupe(u8, folders.logs) catch null;
    return turbo.logsDir(self.allocator);
}

fn liveAgent(self: *ChatPane) ?*AgentSession {
    return switch (self.mode) {
        .live => |agent| agent,
        .demo => null,
    };
}

fn say(self: *ChatPane, comptime format: []const u8, args: anytype) void {
    self.convo.appendSystemFmt(format, args) catch {};
    self.stick_to_bottom = true;
}

/// **Turn Turbo mode on** under the policy `name`; the chat says what
/// happened. Answers whether it is on.
pub fn turnOn(self: *ChatPane, name: []const u8) bool {
    const agent = liveAgent(self) orelse {
        say(self, "Turbo mode needs the agent: this pane has none", .{});
        return false;
    };
    const dir = policiesDir(self);
    defer if (dir) |path| self.allocator.free(path);
    var loaded = turbo.load(self.allocator, self.session.io, dir, name) catch {
        say(self, "Turbo mode is off: out of memory", .{});
        return false;
    };
    const policy = switch (loaded) {
        .problem => |text| {
            defer loaded.deinit(self.allocator);
            say(self, "Turbo mode is off: {s}", .{text});
            return false;
        },
        .policy => |policy| policy,
    };
    const minutes = policy.max_minutes;
    const caps = agent.capabilities();
    // Written before `startTurbo` takes the policy: it says why it cannot start, too.
    var money_buffer: [turbo.money_text_bytes]u8 = undefined;
    const money = if (caps.reports_cost) null else policy.moneyText(&money_buffer, caps.display_name);
    // The policy it was under goes first, with its run's summary: a
    // policy that cannot start leaves Turbo mode off, as the chat says.
    if (agent.turboMode()) |old| {
        if (old.isRunning()) sayEnded(self, old, .turned_off);
        _ = agent.stopTurbo();
    }
    self.turbo.clearRun();
    const logs = logsDir(self);
    const logged = logs != null;
    agent.startTurbo(policy, logs) catch |err| {
        switch (err) {
            error.NoBridge => say(self, "Turbo mode is off: {s} " ++ permissions_turbo.no_bridge_reason, .{caps.display_name}),
            error.InexactCalls => say(self, "Turbo mode is off: {s} " ++ permissions_turbo.inexact_reason, .{caps.display_name}),
            error.NotCovered => say(self, "Turbo mode is off: the policy '{s}' does not name this project in its \"projects\"", .{name}),
            error.MoneyOnly => say(self, "Turbo mode is off: {s}", .{money orelse "money is its only limit"}),
            error.OutOfMemory => say(self, "Turbo mode is off: out of memory", .{}),
        }
        return false;
    };
    const mode = agent.turboMode().?;
    say(self, "Turbo mode on under the policy '{s}': no card is raised, the policy answers and questions are left to the agent. The next message starts a run of at most {d} minutes. /turbo off ends it.", .{ mode.policy.name, minutes });
    if (money) |text| say(self, "{s}", .{text});
    if (!logged) say(self, "This machine names no state folder: the run's answers are not logged.", .{});
    return true;
}

/// **Turn Turbo mode off**: the run going ends, with its summary.
pub fn turnOff(self: *ChatPane) void {
    const agent = liveAgent(self) orelse return;
    const mode = agent.turboMode() orelse {
        say(self, "Turbo mode is not on", .{});
        return;
    };
    const was_running = mode.isRunning();
    if (was_running) sayEnded(self, mode, .turned_off);
    _ = agent.stopTurbo();
    self.turbo.clearRun();
    say(self, "Turbo mode off: the next prompt raises a card again.", .{});
}

/// **The CLI changed while Turbo mode was on** (`AgentSession.takeOver`): it stays on, and a
/// money limit the new one cannot be held to is said; or it went off, and why.
pub fn sayCarriedOver(self: *ChatPane, agent: *AgentSession) void {
    const caps = agent.capabilities();
    if (agent.turboMode()) |mode| {
        if (caps.reports_cost) return;
        var buffer: [turbo.money_text_bytes]u8 = undefined;
        if (mode.policy.moneyText(&buffer, caps.display_name)) |text| say(self, "Turbo mode stays on. {s}", .{text});
        return;
    }
    self.turbo.clearRun();
    if (!caps.exact_calls)
        say(self, "Turbo mode off: {s} " ++ permissions_turbo.inexact_reason ++ ". The next prompt raises a card.", .{caps.display_name})
    else
        say(self, "Turbo mode off: {s} reports no money, and money is the policy's only limit. The next prompt raises a card.", .{caps.display_name});
}

/// **Before a message goes out** (`sendTurnAs`): in Turbo mode with no run
/// going, the run begins with it. False: the message is not sent.
pub fn beforeSend(self: *ChatPane, agent: *AgentSession) bool {
    const mode = agent.turboMode() orelse return true;
    if (mode.isRunning()) return true;
    agent.beginTurboRun() catch |err| {
        switch (err) {
            error.TrustPending => say(self, "The Turbo run did not start: Turbo mode runs only in a project you trust (reopen it and answer its trust card)", .{}),
            else => say(self, "The Turbo run did not start: {s}", .{@errorName(err)}),
        }
        return false;
    };
    self.turbo.clearRun();
    self.turbo.digest = trustDigest(self);
    var limits_buffer: [160]u8 = undefined;
    say(self, "Turbo run started under '{s}' ({s}). No one answers: the agent decides and writes its decisions into DESIGN.md.", .{ mode.policy.name, limitsText(&limits_buffer, &mode.policy, agent.capabilities().reports_cost) });
    return true;
}

fn limitsText(buffer: []u8, policy: *const turbo.Policy, reports_cost: bool) []const u8 {
    var writer: std.Io.Writer = .fixed(buffer);
    writer.print("{d} min", .{policy.max_minutes}) catch {};
    if (reports_cost) if (policy.max_cost_usd) |cost| writer.print(", ${d:.2}", .{cost}) catch {};
    if (policy.max_tokens) |tokens| writer.print(", {d} tokens", .{tokens}) catch {};
    writer.print(", {d} turns", .{policy.max_turns}) catch {};
    return writer.buffered();
}

/// **Each frame, after the agent's events** (`pumpAgent`): the answers the
/// policy gave, the turn that ended, the clock.
pub fn pump(self: *ChatPane, agent: *AgentSession, events: []const api.Event) void {
    const mode = agent.turboMode() orelse {
        if (agent.codex_lanes) |lanes| {
            lanes.setRun(null);
            startEndedTurn(self, agent, lanes);
        }
        return;
    };
    noteAnswers(self, mode);
    for (events) |event| switch (event) {
        .result => |result| {
            afterResult(self, mode, result);
            if (agent.codex_lanes) |lanes| {
                if (result.subagents > 0) self.turbo.lanes_waited = mode.isRunning() and lanes.working() > 0;
            }
        },
        .exited => if (mode.isRunning()) {
            sayEnded(self, mode, .exited);
            _ = mode.finish(.exited);
        },
        else => {},
    };
    if (agent.codex_lanes) |lanes| pumpLanes(self, mode, lanes);
    // A run past its time (or its money, between turns) ends: a turn still
    // going is interrupted, and the run ends with it.
    const end = mode.overLimit() orelse return;
    if (self.busy) {
        if (self.turbo.interrupted_for != null) return;
        self.turbo.interrupted_for = end;
        say(self, "Turbo: the run reached its {s}; stopping the turn", .{end.text()});
        chat_composer.interrupt(self);
    } else {
        sayEnded(self, mode, end);
        _ = mode.finish(end);
    }
}

/// **The lanes' Codex sessions in a run** (`lanes/codex_lanes.zig`): held
/// to what the run has left, their tokens counted toward it, stopped when it
/// ends, and the run's next turn sent once the last one it waited for ended.
fn pumpLanes(self: *ChatPane, mode: *turbo_run.Mode, lanes: *codex_lanes.CodexLanes) void {
    mode.addTokens(lanes.takeSpent());
    if (!mode.isRunning()) {
        lanes.stopRun();
        lanes.setRun(null);
        self.turbo.lanes_waited = false;
        return;
    }
    const run = mode.lastRun();
    const ms_left = run.msLeft(&mode.policy, mode.now());
    lanes.setRun(.{
        .max_minutes = @intCast(@max(1, @min(std.math.maxInt(u32), @divFloor(ms_left + std.time.ms_per_min - 1, std.time.ms_per_min)))),
        .max_tokens = @max(1, if (mode.policy.max_tokens) |limit| limit -| run.tokens else codex_lanes.run_default_tokens),
    });
    if (!self.turbo.lanes_waited or self.busy or lanes.working() > 0) return;
    self.turbo.lanes_waited = false;
    chat_composer.sendTurnAs(self, "Go on (Turbo: the lane sessions ended)", codex_lanes.ended_turn_text, .normal);
}

/// **The main agent's turn for lane sessions that ended**, with Turbo mode
/// off:
/// once no turn runs, one turn for every session that ended meanwhile
/// (`CodexLanes.takeEndedTurn`). With Turbo mode on, sending would begin a
/// run, so the run's own turn above does this instead.
fn startEndedTurn(self: *ChatPane, agent: *AgentSession, lanes: *codex_lanes.CodexLanes) void {
    if (self.trust_prompt != null or !agent.isRunning()) return;
    var arena_state = std.heap.ArenaAllocator.init(self.allocator);
    defer arena_state.deinit();
    const turn = (lanes.takeEndedTurn(arena_state.allocator(), self.busy) catch return) orelse return;
    chat_composer.sendTurnAs(self, turn.shown, turn.text, .normal);
}

fn afterResult(self: *ChatPane, mode: *turbo_run.Mode, result: anytype) void {
    if (!mode.isRunning()) return;
    // What the project could run changed during the turn: the trust card
    // is the person's, so the run stops here.
    if (self.turbo.digest) |before| {
        if (trustDigest(self)) |now| if (!std.mem.eql(u8, &before, &now)) {
            say(self, "Turbo: what this project could run changed during the turn (a hook, a server, a tools file, a package or native code). Trusting it again is yours, so the run stops.", .{});
            sayEnded(self, mode, .trust);
            _ = mode.finish(.trust);
            return;
        };
    }
    const next = mode.afterTurn(.{
        .ok = result.ok,
        .turn_limit = result.turn_limit,
        .budget_limit = result.budget_limit,
        .interrupted = isInterrupted(result.text),
        .cost_usd = result.turn_cost_usd orelse 0,
        .tokens = if (result.usage) |usage| usage.total() else 0,
        .subagents = result.subagents,
    }) orelse return;
    switch (next) {
        .go_on => {
            var buffer: [320]u8 = undefined;
            const text = turbo.carryOnText(&buffer, mode.lastRun().turns + 1, mode.policy.max_turns);
            chat_composer.sendTurnAs(self, "Go on (Turbo: the turn reached its step limit)", text, .normal);
        },
        // Subagents still work: each finished one starts its own turn,
        // which comes back here.
        .wait => say(self, "Turbo: waiting for {d} subagent{s} to finish", .{ result.subagents, if (result.subagents == 1) "" else "s" }),
        .end => |end| sayEnded(self, mode, end),
    }
}

/// The summary line, with where the log is.
fn sayEnded(self: *ChatPane, mode: *turbo_run.Mode, end: turbo.End) void {
    const run = mode.lastRun();
    var buffer: [320]u8 = undefined;
    const text = turbo.summaryText(&buffer, &run, end, mode.now(), mode.reports_cost);
    if (mode.log_path) |path| {
        say(self, "{s}. Log: {s}", .{ text, path });
    } else {
        say(self, "{s}.", .{text});
    }
    self.turbo.interrupted_for = null;
}

/// One chat line per answer the policy gave: every refusal and decision,
/// and the first time each tool was allowed in the run.
fn noteAnswers(self: *ChatPane, mode: *turbo_run.Mode) void {
    const notes = mode.takeNotes(self.allocator) catch return;
    defer turbo_run.freeNotes(self.allocator, notes);
    for (notes) |note| switch (note.answer) {
        .allow => say(self, "Turbo allowed {s} ({s})", .{ note.tool, note.rule }),
        .refuse => say(self, "Turbo refused {s} ({s}); the agent was told why", .{ note.tool, note.rule }),
        .decide => say(self, "Turbo answered the agent's question: decide it yourself and write down why in DESIGN.md", .{}),
        .approve_plan => say(self, "Turbo approved the agent's plan", .{}),
    };
}

fn trustDigest(self: *ChatPane) ?[64]u8 {
    var report = trust.scan(self.allocator, self.session.io, self.session.project.root) catch return null;
    defer report.deinit();
    return report.digestHex();
}

/// The line is up: Turbo mode is on.
pub fn shown(self: *const ChatPane) bool {
    return switch (self.mode) {
        .live => |agent| agent.turboMode() != null,
        .demo => false,
    };
}

/// The Turbo line is up: a live agent runs in Turbo mode.
pub fn lineShown(self: *ChatPane) bool {
    const agent = liveAgent(self) orelse return false;
    return agent.turboMode() != null;
}

/// **The Turbo line** over the conversation, under the top row: the
/// policy, the clock, what was spent and refused, and Turn off.
pub fn drawLine(self: *ChatPane) void {
    const agent = liveAgent(self) orelse return;
    const mode = agent.turboMode() orelse return;
    if (drawStrip(.{ .policy_name = mode.policy.name, .status = mode.status(), .reports_cost = mode.reports_cost })) turnOff(self);
}

/// What the line has to say.
pub const Strip = struct {
    policy_name: []const u8,
    status: turbo_run.Status,
    reports_cost: bool,
};

/// Draw the line; true when Turn off was pressed. **The words give way, never
/// the button.** dvui hands a row's width out in the order its widgets are
/// drawn, and a label asks for its whole text: drawn after the words, the
/// button of a chat a little too narrow read "...". So it comes first, packed
/// from the right, and the words are the longest of `lineText`'s that fit
/// what is left; the tooltip has them all.
pub fn drawStrip(strip: Strip) bool {
    const theme = ds.tokens.current;
    var line = dvui.box(@src(), .{ .dir = .horizontal, .gap = layout.snap(theme.space_sm) }, .{
        .expand = .horizontal,
        .padding = ds.paddingXY(layout.snap(theme.space_md), layout.snap(theme.space_2xs)),
        .min_size_content = .{ .w = 0, .h = layout.control_height },
        .background = true,
        .color_fill = .{ .color = theme.accentSoft() },
        .border = .{ .h = layout.snap(theme.border_width) },
        .color_border = .{ .color = theme.accent },
        .tag = line_tag,
    });
    defer line.deinit();
    const off = layout.button(@src(), "Turn off", .outlined).tag(off_tag).gravityX(1).gravityY(0.5).draw();

    var room = dvui.box(@src(), .{ .dir = .horizontal }, .{ .expand = .horizontal, .gravity_y = 0.5 });
    defer room.deinit();
    const font = ds.fontMedium(theme.font_size_md);
    const width = room.data().contentRect().w - 2 * words_padding;
    var buffer: [line_lengths][200]u8 = undefined;
    const whole = lineText(&buffer[0], strip, 0);
    var words = whole;
    for (1..line_lengths) |shorter| {
        if (font.textSize(words).w <= width) break;
        words = lineText(&buffer[shorter], strip, shorter);
    }
    dvui.labelNoFmt(@src(), words, .{}, .{
        .expand = .horizontal,
        .gravity_y = 0.5,
        .font = font,
        .padding = ds.paddingXY(words_padding, words_padding),
        .color_text = .{ .color = theme.accentOnSoft() },
    });
    if (words.len < whole.len) ds.tooltip(@src(), room.data().borderRectScale().r).text(whole).draw();
    return off;
}

/// dvui's own inset around a label's words.
const words_padding: f32 = 6;

/// **What Settings → Permissions shows of Turbo mode**, handed to the page
/// each frame by the shell (`Shell.handOverSheets`).
pub fn snapshot(self: *ChatPane) permissions_turbo.Now {
    var now: permissions_turbo.Now = .{};
    const agent = liveAgent(self) orelse return now;
    const caps = agent.capabilities();
    now.agent = true;
    now.bridge = caps.approvals_via_mcp;
    now.exact_calls = caps.exact_calls;
    now.reports_cost = caps.reports_cost;
    now.setCli(caps.display_name);
    if (agent.turboMode()) |mode| {
        now.on = true;
        now.setPolicy(mode.policy.name);
        now.status = mode.status();
    }
    return now;
}

/// **The page's Turn on or Turn off**, carried over by the shell: the chat
/// does what `/turbo <policy>` and `/turbo off` do, and answers its own last
/// line, which the page shows (valid until the chat says something else).
pub fn answer(self: *ChatPane, request: permissions_turbo.Request) []const u8 {
    if (request.on) {
        _ = turnOn(self, request.name());
    } else turnOff(self);
    const entries = self.convo.entries.items;
    if (entries.len == 0) return "";
    return switch (entries[entries.len - 1]) {
        .system => |note| note.text,
        else => "",
    };
}

/// What the driver's `editor_status` says while Turbo mode is on (the
/// line's own words); null when it is off.
pub fn statusText(self: *ChatPane, buffer: []u8) ?[]const u8 {
    const agent = liveAgent(self) orelse return null;
    const mode = agent.turboMode() orelse return null;
    return lineText(buffer, .{ .policy_name = mode.policy.name, .status = mode.status(), .reports_cost = mode.reports_cost }, 0);
}

/// How many lengths `lineText` has, the whole line counted.
pub const line_lengths = 4;

/// What the Turbo line says: all of it for `shorter` 0, and with each step up
/// it leaves out what can wait. What stays longest is that the mode is on, and
/// the time left of a run going.
pub fn lineText(buffer: []u8, strip: Strip, shorter: usize) []const u8 {
    const status = strip.status;
    if (!status.running) return switch (shorter) {
        0 => std.fmt.bufPrint(buffer, "Turbo mode · {s} · no one is asked; the next message starts a run", .{strip.policy_name}) catch "Turbo mode",
        1 => std.fmt.bufPrint(buffer, "Turbo mode · {s} · no one is asked", .{strip.policy_name}) catch "Turbo mode",
        2 => std.fmt.bufPrint(buffer, "Turbo mode · {s}", .{strip.policy_name}) catch "Turbo mode",
        else => "Turbo mode",
    };
    const minutes_left = @divFloor(status.ms_left + 59_999, 60_000);
    var spent_buffer: [32]u8 = undefined;
    const spent = if (strip.reports_cost)
        std.fmt.bufPrint(&spent_buffer, "${d:.2}", .{status.cost_usd}) catch ""
    else
        std.fmt.bufPrint(&spent_buffer, "{d} tokens", .{status.tokens}) catch "";
    return switch (shorter) {
        0 => std.fmt.bufPrint(buffer, "Turbo · {s} · {d} min left · {s} · {d} refused", .{ strip.policy_name, minutes_left, spent, status.refused }) catch "Turbo",
        1 => std.fmt.bufPrint(buffer, "Turbo · {d} min left · {s} · {d} refused", .{ minutes_left, spent, status.refused }) catch "Turbo",
        2 => std.fmt.bufPrint(buffer, "Turbo · {d} min left · {s}", .{ minutes_left, spent }) catch "Turbo",
        else => std.fmt.bufPrint(buffer, "Turbo · {d} min left", .{minutes_left}) catch "Turbo",
    };
}

test {
    _ = @import("chat_turbo_tests.zig");
}
