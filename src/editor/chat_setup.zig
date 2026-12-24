//! **What stands between a chat and its agent**: when the setup card is up
//! (`agent_card.zig` is the card), what starts the agent once it works, the question
//! whether it is signed in as it starts, and `/login`. Beside it the console cards of
//! the chat, and the Set up Blender card's own steps.
//!
//! Methods of `ChatPane`, re-declared on it (`chat_pane.zig`), so `pane.name()` works as before.

const std = @import("std");
const dvui = @import("dvui");
const ds = @import("dvui_ds");
const agent_card = @import("agent_card.zig");
const conversation = @import("conversation.zig");
const agent_session = @import("agent_session.zig");
const agent_api = @import("../agent/api.zig");
const discover = @import("../agent/discover.zig");
const setup = @import("../agent/setup.zig");
const setup_offers = @import("../agent/setup_offers.zig");
const console_card = @import("../agent/console_process.zig");
const blender_card_mod = @import("blender_card.zig");
const prompt_chips = @import("prompt_chips.zig");
const Context = @import("context.zig").Context;
const AgentSession = agent_session.AgentSession;
const log = @import("../util/log.zig").scoped(.chat);
const chat_pane = @import("chat_pane.zig");
const ChatPane = chat_pane.ChatPane;
const unstick_grace_seconds = chat_pane.unstick_grace_seconds;

/// The setup card, when an agent has to be found, installed or signed in to.
pub fn drawFirstRun(self: *ChatPane, ctx: *Context) void {
    if (!self.setupCardShown()) {
        self.setup_step = null;
        return;
    }
    const card = &self.agent_card;
    const stage = card.stage(self.mode.live);
    // Every step is read from its title, however low the chat is: who has no agent sees
    // nothing else, and the end of a card that grew is no place to begin. Under a talk it
    // stays where the strip under the chat points at.
    const alone = !self.hasUserMessage();
    const step = std.meta.activeTag(stage);
    if (alone and self.setup_step != step) card.bring_into_view = true;
    self.setup_step = step;
    const comes = card.bring_into_view;
    const height = card.height;
    if (card.draw(stage, self.isBusy(), self.mayAnswer())) |click| self.queue(.{ .agent_setup = click });
    if (comes or (alone and @abs(card.height - height) >= 1)) {
        self.stick_to_bottom = false;
        self.unstuck_until = ctx.now + unstick_grace_seconds;
    }
}

/// Whether there is no agent to talk to yet: none is here, the active one is not signed
/// in, or one is being set up. Not while zigame still looks for one, nor while another
/// one is set up beside the one that works.
pub fn setupNeeded(self: *const ChatPane) bool {
    const agent = switch (self.mode) {
        .live => |agent| agent,
        .demo => return false,
    };
    return wantsCard(self, agent) and (self.auth_error or !self.agent_card.isBeside(agent));
}

/// How long an empty chat waits with its prompts for the first look at this computer, in
/// seconds. Most are over by then; a program that hangs holds one up for much longer.
pub const prompts_wait = 1.5;

/// Whether an empty chat has its prompts by now. They come with the answer to the first
/// look, for where there is no agent the setup card takes their place; and after
/// `prompts_wait` without one. `now` is the frame's (`Context.now`).
pub fn promptsCome(self: *ChatPane, now: f64) bool {
    const agent = switch (self.mode) {
        .live => |agent| agent,
        .demo => return true,
    };
    const card = &self.agent_card;
    if (!agent.looking or card.computer != null) return true;
    const since = card.waits_since orelse now;
    card.waits_since = since;
    if (now - since >= prompts_wait) return true;
    dvui.refresh(null, @src(), null);
    return false;
}

/// Whether the agent may well answer although the setup card asks for its sign-in
/// (`AgentCard.mayAnswer`): the chat box is as always then.
pub fn mayAnswer(self: *const ChatPane) bool {
    const agent = switch (self.mode) {
        .live => |agent| agent,
        .demo => return false,
    };
    return switch (self.agent_card.stage(agent)) {
        .sign_in, .key => |provider| self.agent_card.mayAnswer(agent, provider, self.auth_error),
        else => false,
    };
}

/// Whether the setup card is up this frame. One card at a time: it waits for the trust
/// card's answer, and folded ("Later") it waits in the chat box.
pub fn setupCardShown(self: *const ChatPane) bool {
    const agent = switch (self.mode) {
        .live => |agent| agent,
        .demo => return false,
    };
    return wantsCard(self, agent) and !self.agent_card.folded and self.trust_prompt == null;
}

fn wantsCard(self: *const ChatPane, agent: *const AgentSession) bool {
    return !agent.looking and (!agent.available() or self.auth_error or self.setup_open or agent.accountStopped() != null);
}

/// A CLI's name as a person reads it ("Claude Code", "Codex");
/// `agent_session.providerName` is the tag that names its files and logs.
pub fn rowName(provider: agent_api.Provider) []const u8 {
    return setup_offers.of(provider).name;
}

/// Whether Install runs the harmless `echo installed` instead of the real
/// installer (`ZIGAME_FAKE_INSTALL`, or a test's `force_fake_install`).
pub fn fakeInstall(self: *const ChatPane) bool {
    return self.force_fake_install or discover.fakeInstallRequested(self.allocator);
}

/// **Use `provider` from here on**: it works, so the card goes, the CLI starts and one
/// line says so.
pub fn useAgent(self: *ChatPane, agent: *AgentSession, provider: agent_api.Provider) !void {
    if (agent.provider != provider) try self.changeAgent(agent, provider);
    self.setup_open = false;
    self.auth_error = false;
    // The sign-in error's chips are answered, whichever button did it.
    self.suggestions.remove(.sign_in);
    self.suggestions.remove(.check_again);
    self.announced = false;
    // The trust card's answer starts it, and the choice of an account.
    if (agent.trust == .pending or agent.accountStopped() != null) return;
    try agent.restart();
    // Asked just now: this start need not ask again.
    self.sign_in_checked_spawns = agent.spawns;
    // The line over an empty chat says it already (`agent_card.drawReady`).
    if (prompt_chips.shouldShow(self.hasUserMessage(), self.composerIsEmpty())) return;
    var buffer: [128]u8 = undefined;
    try self.convo.appendSystemFmt("{s}", .{setup.readyWords(&buffer, provider)});
}

/// **Start the agent again**, on its own conversation, and say so. "Restart agent" comes here
/// once the setup card has seen that it can answer (`AgentCard.startAgain`).
pub fn restartAgent(self: *ChatPane, agent: *AgentSession) !void {
    agent.restart() catch |err| {
        try self.convo.appendSystemFmt("the agent could not be restarted: {s}", .{@errorName(err)});
        return;
    };
    // Asked just now: this start need not ask again.
    self.sign_in_checked_spawns = agent.spawns;
    self.announced = false;
    self.auth_error = false;
    try self.convo.appendSystemFmt("restarting {s}…", .{agent.capabilities().display_name});
}

/// Whether the account `provider` runs with here has answered this person although its own
/// status says "signed out".
pub fn answeredSignedOut(self: *const ChatPane, provider: agent_api.Provider) bool {
    const store = self.settings_store orelse return false;
    return store.current.accounts_that_answer.has(accountInUse(self, provider));
}

pub fn rememberAnswered(self: *ChatPane, provider: agent_api.Provider, did: bool) void {
    const store = self.settings_store orelse return;
    const id = accountInUse(self, provider);
    if (did) store.current.accounts_that_answer.add(id) else store.current.accounts_that_answer.remove(id);
}

/// The id of the account `provider` runs with in this project; its own name: the usual one.
fn accountInUse(self: *const ChatPane, provider: agent_api.Provider) []const u8 {
    const own = @tagName(provider);
    return switch (self.mode) {
        .live => |agent| agent.accounts.idOf(provider) orelse own,
        .demo => own,
    };
}

/// The one background question, polled once per frame (`pumpAgent`). Never
/// blocks: `poll` is a mutex and a copy.
pub fn pumpProbe(self: *ChatPane) void {
    const probe = self.probe orelse return;
    const answer = probe.poll() orelse return;
    const provider = self.probe_provider;
    self.probe = null;
    probe.destroy();
    if (answer != .signed_out) return;
    const agent = switch (self.mode) {
        .live => |live| live,
        .demo => return,
    };
    // Another CLI by now: its own start asks again. Up already, for this: it said so.
    if (agent.provider != provider or self.setupNeeded()) return;
    // It has answered before in spite of that.
    if (self.answeredSignedOut(provider)) return;
    self.setup_open = true;
    self.agent_card.noteSignedOut(self, agent, provider);
}

/// Spawn `argv` in the project's root and append it as a console card.
pub fn startConsole(self: *ChatPane, argv: []const []const u8, display: []const u8, purpose: conversation.ConsolePurpose, provider_name: []const u8, subject: []const u8) void {
    const process = console_card.ConsoleProcess.startWith(self.allocator, argv, self.session.project.root, display, .{ .whole_tree = true }) catch |err| {
        self.convo.appendSystemFmt("could not start `{s}`: {s}", .{ display, @errorName(err) }) catch {};
        return;
    };
    _ = self.convo.appendConsole(process, purpose, provider_name, subject) catch |err| {
        process.destroy();
        log.err("console card not shown: {s}", .{@errorName(err)});
        return;
    };
    self.stick_to_bottom = true;
}

/// The width of the widest count up to 999.9 seconds, whichever digit is the
/// widest in `font`.
fn elapsedWidth(font: dvui.Font) f32 {
    var widest: f32 = 0;
    for ("0123456789") |digit| {
        const text = [_]u8{ digit, digit, digit, '.', digit, 's' };
        widest = @max(widest, font.textSize(&text).w);
    }
    return widest;
}

/// The box the newest console card's output scrolls in.
pub const console_output_tag = "chat-console-output";

pub fn drawConsoleCard(self: *ChatPane, console: *conversation.Console, index: usize) void {
    const theme = ds.tokens.current;
    var card = dvui.box(@src(), .{ .dir = .vertical, .gap = theme.space_2xs }, .{
        .id_extra = index,
        .expand = .horizontal,
        .background = true,
        .color_fill = .{ .color = theme.surface_0 },
        .color_border = .{ .color = theme.border_subtle },
        .border = dvui.Rect.all(theme.border_width),
        .corners = dvui.CornerRect.round(theme.radius_md),
        .padding = ds.padding(theme.space_sm),
    });
    defer card.deinit();

    const info = console.process.snapshotStatus();

    {
        var header = dvui.box(@src(), .{ .dir = .horizontal, .gap = theme.space_sm }, .{ .expand = .horizontal });
        defer header.deinit();
        dvui.labelNoFmt(@src(), console.process.commandText(), .{ .ellipsize = true }, .{
            .font = ds.fontMono(theme.font_size_sm),
            .color_text = .{ .color = theme.text_primary },
            .gravity_y = 0.5,
            .expand = .horizontal,
        });
        if (info.status == .running) {
            var elapsed_buffer: [32]u8 = undefined;
            const elapsed = std.fmt.bufPrint(&elapsed_buffer, "{d:.1}s", .{@as(f64, @floatFromInt(info.elapsed_ms)) / 1000.0}) catch "";
            // Room for the longest count from the start: a row is laid out from
            // the frame before, so a number that grew ("9.9s" to "10.0s") cut
            // the Stop button beside it for a frame.
            const font = ds.font(theme.font_size_md);
            dvui.labelNoFmt(@src(), elapsed, .{ .align_x = 1 }, .{
                .color_text = .{ .color = theme.text_muted },
                .font = font,
                .min_size_content = .{ .w = elapsedWidth(font) },
                .gravity_y = 0.5,
            });
            ds.loader(@src()).size(.sm).draw();
            if (ds.button(@src(), "Stop").variant(.ghost).size(.sm).draw()) console.process.stop();
        } else {
            var status_buffer: [48]u8 = undefined;
            const ok = info.status == .exited and info.exit_code == 0;
            const text: []const u8 = switch (info.status) {
                .running => unreachable,
                .exited => std.fmt.bufPrint(&status_buffer, "exit {d}", .{info.exit_code orelse -1}) catch "exited",
                .stopped => "stopped",
                .failed_to_start => "failed to start",
            };
            dvui.labelNoFmt(@src(), text, .{}, .{
                .color_text = .{ .color = if (ok) theme.text_muted else theme.destructive },
                .font = ds.fontMedium(theme.font_size_md),
                .gravity_y = 0.5,
            });
        }
    }

    {
        // Copy under the lock, draw outside it: the reader threads must not
        // wait on this card's layout, and an early return inside the loop
        // must not be able to leave the mutex held.
        const copy = console.process.copyLines(&self.console_bytes, &self.console_spans);
        var output = dvui.box(@src(), .{}, .{
            .expand = .horizontal,
            .min_size_content = .{ .h = 160 },
            .max_size_content = .{ .w = dvui.max_float_safe, .h = 160 },
            .background = true,
            .color_fill = .{ .color = theme.surface_1 },
            .corners = dvui.CornerRect.round(theme.radius_sm),
            .padding = ds.padding(theme.space_xs),
            .tag = if (self.newest_console == index) console_output_tag else null,
        });
        defer output.deinit();
        // Its lines are numbered from the first the command ever wrote, so a
        // place in them holds while the oldest are dropped.
        const oldest = copy.dropped + copy.skipped;
        const line_src = @src();
        var scroll = console.follow.open(@src(), index, console.follow.lost(line_src, oldest));
        defer scroll.deinit();
        var lines_box = dvui.box(@src(), .{ .dir = .vertical }, .{ .expand = .horizontal });
        console.follow.drew(lines_box.data().id, oldest);
        if (copy.skipped > 0) {
            var earlier_buffer: [48]u8 = undefined;
            const earlier = std.fmt.bufPrint(&earlier_buffer, "... {d} earlier lines", .{copy.skipped}) catch "... earlier lines";
            dvui.labelNoFmt(@src(), earlier, .{ .ellipsize = true }, .{
                .font = ds.fontMono(theme.font_size_sm),
                .color_text = .{ .color = theme.text_muted },
                .padding = dvui.Rect.all(0),
                .margin = dvui.Rect.all(0),
            });
        }
        for (copy.spans, 0..) |span, line_index| {
            // Wrapped, not cut at the card's edge: an installer's path and
            // a sign-in's link are longer than the card is wide, and the
            // live gate could read neither (`20-check-again.png`,
            // `27-chat-bottom.png`).
            var line = dvui.textLayout(line_src, .{ .break_lines = true }, .{
                .id_extra = @intCast(oldest + line_index),
                .expand = .horizontal,
                .background = false,
                .font = ds.fontMono(theme.font_size_sm),
                .color_text = .{ .color = theme.text_secondary },
                .padding = dvui.Rect.all(0),
                .margin = dvui.Rect.all(0),
            });
            line.addText(self.console_bytes[span.start..][0..span.len], .{});
            line.deinit();
        }
        lines_box.deinit();
    }

    if (!console.handled_exit and info.status != .running) {
        console.handled_exit = true;
        self.queue(.{ .console_exited = index });
    }
}

/// A console card is done: what Blender's setup left is read, and said.
pub fn consoleExited(self: *ChatPane, index: usize) !void {
    const console = switch (self.convo.entries.items[index]) {
        .console => |*console| console,
        else => return,
    };
    const info = console.process.snapshotStatus();
    switch (console.purpose) {
        .blender_setup => {
            // `zigame blender <dir> setup` ended: read what it left.
            self.blender_card.installing = false;
            self.blender_card.refresh(self.session, self.allocator);
            if (info.status == .exited and info.exit_code == 0) {
                try self.noteBlenderStatus();
            } else {
                try self.convo.appendSystemFmt("Blender's setup did not finish ({s}); the card above says what it left, and its output says why", .{@tagName(info.status)});
            }
        },
        .generic => {},
    }
}

/// Open the Set up Blender card and read the status it shows.
pub fn openBlenderCard(self: *ChatPane) void {
    self.blender_card.show(self.session, self.allocator);
    self.stick_to_bottom = false;
}

/// "Install" / "Enable add-on" confirmed: `zigame blender <dir> setup` in
/// a console card (or the harmless `echo installed` under the fake-install
/// switch), so the download and its checks are watched and stoppable.
pub fn startBlenderSetup(self: *ChatPane) !void {
    var exe_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    var argv_buffer: [blender_card_mod.max_argv][]const u8 = undefined;
    var display_buffer: [std.Io.Dir.max_path_bytes + 32]u8 = undefined;
    const command = blender_card_mod.setupCommand(self.session.io, self.fakeInstall(), self.session.project.root, &exe_buffer, &argv_buffer, &display_buffer) orelse {
        try self.convo.appendSystem("could not find this zigame's own executable to run the setup with");
        return;
    };
    self.blender_card.installing = true;
    self.startConsole(command.argv, command.display, .blender_setup, "Blender", "");
}

/// One line for what the Blender card last read.
pub fn noteBlenderStatus(self: *ChatPane) !void {
    const status = self.blender_card.status orelse return;
    if (!status.found) {
        try self.convo.appendSystem("Blender is still not found: Install on the card above, or put one on PATH and Check again.");
        return;
    }
    try self.convo.appendSystemFmt("Blender {s} found ({s}){s}.", .{
        if (status.version.len > 0) status.version else "(version unknown)",
        blender_card_mod.sourceWords(status.source),
        if (status.addon_installed) ", zigame's add-on enabled" else "; Enable add-on on the card above writes zigame's add-on",
    });
}

/// The CLI discovery found for `provider`, or null.
pub fn providerExecutable(self: *const ChatPane, agent: *AgentSession, provider: agent_api.Provider) ?[]const u8 {
    _ = self;
    for (agent.allDiscoveries()) |discovery| {
        if (discovery.provider == provider) return discovery.executable;
    }
    return null;
}

/// **Look again**: the chip after a sign-in error. What was installed or signed in
/// since is found, and used.
pub fn checkAgain(self: *ChatPane, agent: *AgentSession) !void {
    self.setup_open = true;
    self.agent_card.folded = false;
    try self.agent_card.apply(self, agent, .look_again);
}

/// **As the agent starts, ask whether its CLI is signed in**:
/// once per start (`AgentSession.spawns`), with the
/// CLI's own status command off the frame — never a model call. Signed out,
/// the setup card comes up with its Sign in before the person types
/// (`pumpProbe`). Called every frame from `pumpAgent`.
pub fn checkSignInAtStart(self: *ChatPane, agent: *AgentSession) void {
    if (!self.check_sign_in_at_start) return;
    if (agent.spawns == self.sign_in_checked_spawns) return;
    if (self.probe != null) return;
    self.sign_in_checked_spawns = agent.spawns;
    // A CLI with no status command (Gemini) has nothing to ask.
    if (discover.signInCommand(agent.provider).args == null) return;
    const executable = agent.discovery().executable orelse return;
    self.probe = console_card.Probe.start(self.allocator, agent.provider, executable, agent.accounts.of(agent.provider)) catch |err| {
        // Quiet: a turn's own sign-in error still catches a signed-out CLI.
        log.warn("could not ask the agent's sign-in status: {s}", .{@errorName(err)});
        return;
    };
    self.probe_provider = agent.provider;
}

/// **Bring the setup card for `provider`** — Settings → Coding agents → "Set up".
pub fn setUpAgent(self: *ChatPane, provider: agent_api.Provider) void {
    const agent = switch (self.mode) {
        .live => |live| live,
        .demo => return noteOrLog(self, "The scripted demo has no agent to set up."),
    };
    // This project's account of it brings a program of its own, and the card would take that
    // one for the answer: the list says how each stands, and changes over to none.
    if (agent.accounts.idOf(provider) != null and agent.accounts.programOf(provider).len > 0) return self.queue(.{ .agent_setup = .list });
    self.queue(.{ .agent_setup = .{ .look_at = provider } });
}

/// **Sign the agent in again, on purpose** — `/login` (`/signin`), Settings → Coding agents →
/// "Sign in again…" and the Sign in chip after a sign-in error: the CLI's own sign-in
/// starts at once, on the setup card, which goes when it is done.
pub fn signInAgain(self: *ChatPane) void {
    const agent = switch (self.mode) {
        .live => |live| live,
        .demo => {
            noteOrLog(self, "The scripted demo has no agent to sign in.");
            return;
        },
    };
    const name = rowName(agent.provider);
    if (self.isBusy()) {
        self.convo.appendSystemFmt("{s} is working: sign in again once the turn ends, or stop it first.", .{name}) catch |err| log.err("could not show the sign-in note: {s}", .{@errorName(err)});
        return;
    }
    const card = &self.agent_card;
    self.setup_open = true;
    card.folded = false;
    card.bring_into_view = true;
    if (card.works()) return; // one is under way, and in view now
    if (!agent.available()) return; // the card says what is missing first
    card.startSignIn(self, agent, agent.provider, discover.signInCommand(agent.provider).args orelse &.{}, null);
}

fn noteOrLog(self: *ChatPane, text: []const u8) void {
    self.convo.appendSystem(text) catch |err| log.err("could not show the sign-in note: {s}", .{@errorName(err)});
}

/// **A turn failed to sign in** (`agent_session.isAuthError`): the setup card
/// comes up with Sign in. An expired login's credentials are still on disk, so its
/// status may say "signed in": what the turn said counts.
pub fn noteSignInFailed(self: *ChatPane, provider: agent_api.Provider) void {
    self.auth_error = true;
    self.rememberAnswered(provider, false);
    const agent = switch (self.mode) {
        .live => |live| live,
        .demo => return,
    };
    self.agent_card.noteSignedOut(self, agent, provider);
}
