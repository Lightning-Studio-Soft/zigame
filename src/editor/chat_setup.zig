//! **The first-run setup card**: each provider's row,
//! Install and Sign in run as console cards, the background probes, Check again, the
//! sign-in help when no browser opens, and the Set up Blender card.
//!
//! Methods of `ChatPane`, re-declared on it (`chat_pane.zig`), so `pane.name()` works as before.

const std = @import("std");
const dvui = @import("dvui");
const ds = @import("dvui_ds");
const layout = @import("layout.zig");
const theme_dvui = @import("theme_dvui.zig");
const conversation = @import("conversation.zig");
const agent_session = @import("agent_session.zig");
const agent_api = @import("../agent/api.zig");
const discover = @import("../agent/discover.zig");
const agent_mod = @import("../agent/agent.zig");
const console_card = @import("console_card.zig");
const blender_card_mod = @import("blender_card.zig");
const Context = @import("context.zig").Context;
const AgentSession = agent_session.AgentSession;
const log = @import("../util/log.zig").scoped(.chat);
const chat_pane = @import("chat_pane.zig");
const ChatPane = chat_pane.ChatPane;
const setup_install_tags = chat_pane.setup_install_tags;
const setup_sign_in_tags = chat_pane.setup_sign_in_tags;
const setup_check_again_tag = chat_pane.setup_check_again_tag;
const setup_copy_command_tag = chat_pane.setup_copy_command_tag;
const console_link_tag = chat_pane.console_link_tag;
const console_open_link_tag = chat_pane.console_open_link_tag;
const console_copy_link_tag = chat_pane.console_copy_link_tag;
const console_code_tag = chat_pane.console_code_tag;
const console_send_tag = chat_pane.console_send_tag;
const LinkRecorder = chat_pane.LinkRecorder;
const confirm_window_seconds = chat_pane.confirm_window_seconds;
const unstick_grace_seconds = chat_pane.unstick_grace_seconds;
const Followup = chat_pane.Followup;
const ProbePurpose = chat_pane.ProbePurpose;
const drawWrapped = chat_pane.drawWrapped;

/// The first-run sheet:
/// no CLI on this machine, or the active one is not signed in.
/// Shown only when the ACTIVE provider needs it, but lists every offered
/// provider (Claude Code first) so the human can install or sign in to any
/// of them — each row's own state decides whether it offers Install or
/// Sign in.
pub fn drawFirstRun(self: *ChatPane, ctx: *Context) void {
    if (!self.setupCardShown()) {
        self.setup_drawn = false;
        return;
    }
    // Read from its title, however tall it is: who has no agent sees nothing else.
    // Under a talk it stays where the strip under the chat points at.
    if (!self.setup_drawn and !self.hasUserMessage()) {
        self.stick_to_bottom = false;
        self.unstuck_until = ctx.now + unstick_grace_seconds;
    }
    self.setup_drawn = true;
    const agent = self.mode.live;
    const theme = ds.tokens.current;

    var card = ds.card(@src()).variant(.outlined).gap(theme.space_sm).padding(theme.space_md).expand(.horizontal).draw();
    defer card.deinit();
    ds.label(@src(), "Set up a coding agent").style(.title).draw();
    theme_dvui.words(@src(), "An agent is the AI that builds what you ask for in the chat. It is another company's program: install one below, sign in to it, then Check again.", .{
        .color_text = .{ .color = theme.text_secondary },
        .font = ds.font(theme.font_size_md),
    });

    // Every provider the editor offers, Claude Code first, so the human
    // can pick. A CLI it does not offer (`api.offered_providers`) gets no
    // row and no command.
    for (agent.allDiscoveries(), 0..) |found, index| {
        if (!agent_api.isOffered(found.provider)) continue;
        self.drawProviderRow(ctx, found, index, found.provider == agent.provider);
    }

    {
        var row = dvui.box(@src(), .{ .dir = .horizontal, .gap = theme.space_sm }, .{ .expand = .horizontal });
        defer row.deinit();
        if (ds.button(@src(), "Copy command").size(.sm).tag(setup_copy_command_tag).draw()) self.queue(.copy_command);
        if (ds.button(@src(), "Check again").variant(.outlined).size(.sm).tag(setup_check_again_tag).draw()) self.queue(.check_again);
    }
    theme_dvui.words(@src(), "Install one, sign in, then Check again: the chat starts once an agent is here and signed in.", .{
        .color_text = .{ .color = theme.text_muted },
        .font = ds.font(theme.font_size_md),
    });
}

/// Whether the setup card is up this frame: a live pane whose CLI is
/// missing, failed to sign in, or was just installed and is not yet
/// signed in. The strip under the chat and the example chips step aside
/// for it.
pub fn setupCardShown(self: *const ChatPane) bool {
    const agent = switch (self.mode) {
        .live => |agent| agent,
        .demo => return false,
    };
    return !agent.available() or self.auth_error or self.setup_open;
}

/// A CLI's name as a person reads it — the chat header's, capitalised
/// ("Claude Code", "Codex"); `agent_session.providerName` is the tag that
/// names its files and logs (the first-hour walk, 2026-12-05: the card
/// said "claude").
pub fn rowName(provider: agent_api.Provider) []const u8 {
    return switch (provider) {
        .claude => "Claude Code",
        .codex => "Codex",
        .gemini => "Gemini CLI",
        .antigravity => "Antigravity CLI",
    };
}

/// What a newcomer needs before the CLI does anything, and what it costs: an
/// account or a key with that CLI's maker, whose plan or credits the agent's work
/// spends. The same in README.md, in docs/EDITOR.md and in `project/facts.zig`.
pub fn accountSentence(provider: agent_api.Provider) []const u8 {
    return switch (provider) {
        // Outside: https://code.claude.com/docs/en/setup, checked 2026-12-22
        .claude => "Needs a paid Claude plan or an Anthropic API key; the agent's work uses your plan or API credits.",
        // Outside: https://help.openai.com/en/articles/11369540, checked 2026-12-22
        .codex => "Works with a ChatGPT account, a free one too, with small limits; or an OpenAI API key. The agent's work uses your plan or API credits.",
        // Outside: https://developers.google.com/gemini-code-assist/resources/faqs, checked 2026-12-22
        .gemini => "Needs a paid Gemini API key, or your company's Gemini Code Assist licence. Google closed it to personal accounts in June 2026.",
        // Outside: https://antigravity.google/docs/plans.md, checked 2026-12-23
        .antigravity => "Works with a personal Google account, a free one too, with a quota refilled every week; a paid Google AI plan has more.",
    };
}

/// One provider's row on the first-run card: name, the command/path,
/// Install or Sign in (whichever applies), and the arm-then-confirm
/// explanation line while armed.
pub fn drawProviderRow(self: *ChatPane, ctx: *Context, found: agent_api.Discovery, index: usize, active: bool) void {
    const theme = ds.tokens.current;
    // A 4 px gap, not 2: every line of the row sits on the 4 px grid
    // (`ui_lint.grid`; the setup card was first linted by
    // agent_parity_tests.zig, which found the 2 px one).
    var row = dvui.box(@src(), .{ .dir = .vertical, .gap = theme.space_2xs }, .{ .id_extra = index, .expand = .horizontal });
    defer row.deinit();
    // Gemini signs in from a terminal only: the row says how, with no button.
    const sign_in = discover.signInCommand(found.provider);
    const signs_in_here = sign_in.args != null;
    // The "Sign in" chip after a sign-in error: this row, armed for its
    // confirming click and brought on screen (once drawn, below).
    const open_here = self.open_sign_in and active and found.executable != null;
    if (open_here and signs_in_here) self.sign_in_armed_until[index] = ctx.now + confirm_window_seconds;
    defer if (open_here) {
        self.open_sign_in = false;
        // And held there while it is armed. The row is often in view
        // already, so the scroll does not move: the list was still at its
        // bottom, its follow-the-stream rule stuck it again that frame, and
        // the armed row's explanation, laid out a frame later, pushed the
        // row above the list (`firstrun_chat_tests`: 12 px above at 1.0,
        // once the card's sentences wrapped instead of being cut).
        self.stick_to_bottom = false;
        self.unstuck_until = ctx.now + confirm_window_seconds;
        dvui.scrollTo(.{ .screen_rect = row.data().rectScale().r });
    };

    {
        var header = dvui.box(@src(), .{ .dir = .horizontal, .gap = theme.space_sm }, .{ .expand = .horizontal });
        defer header.deinit();
        dvui.labelNoFmt(@src(), rowName(found.provider), .{}, .{
            .font = ds.fontMedium(theme.font_size_md),
            .color_text = .{ .color = theme.text_primary },
            .gravity_y = 0.5,
        });
        ds.spacer(@src());
        if (found.executable == null) {
            self.drawInstallButton(ctx, found.provider, index);
        } else if (self.sign_in_status[index] == .signed_in) {
            // Its own status command said so: nothing to press here, and
            // Check again below starts it.
            dvui.labelNoFmt(@src(), "Signed in", .{}, .{
                .font = ds.fontMedium(theme.font_size_md),
                .color_text = .{ .color = theme.success },
                .gravity_y = 0.5,
                .min_size_content = .{ .w = 0, .h = layout.control_height },
            });
        } else if (signs_in_here) {
            self.drawSignInButton(ctx, found.provider, index);
        }
    }
    const line: []const u8 = found.executable orelse found.install_hint;
    // The program the editor will run, or the command that installs one: read
    // whole, so it wraps (a path with no space breaks anywhere). On one line
    // a CLI in a worktree lost 242 px of its path, program name and all
    // (`ui_lint.wordsCut`, 2026-12-11).
    theme_dvui.words(@src(), line, commandStyle(theme));
    // What it needs and what it spends; how it asks for approval, in words —
    // including when it cannot; and how to sign in, where a button here cannot.
    var other_buffer: [1024]u8 = undefined;
    const sentences = [_][]const u8{
        discover.otherProgramText(found, &other_buffer),
        accountSentence(found.provider),
        agent_session.approvalsSentence(agent_mod.capabilitiesOf(found.provider)),
        if (found.executable != null and !signs_in_here) sign_in.explanation else "",
    };
    for (sentences, 0..) |text, line_index| {
        if (text.len == 0) continue;
        var sentence = dvui.textLayout(@src(), .{ .break_lines = true }, .{
            .id_extra = line_index,
            .expand = .horizontal,
            .background = false,
            .padding = dvui.Rect.all(0),
            .margin = dvui.Rect.all(0),
            .font = ds.font(theme.font_size_md),
            .color_text = .{ .color = theme.text_muted },
        });
        sentence.addText(text, .{});
        sentence.deinit();
    }

    const install_armed = self.install_armed_until[index] > ctx.now;
    const sign_in_armed = self.sign_in_armed_until[index] > ctx.now;
    if (install_armed or sign_in_armed) {
        var confirm_buffer: [192]u8 = undefined;
        var argv_buffer: [discover.max_install_argv][]const u8 = undefined;
        const command = if (install_armed)
            discover.installCommand(found.provider, self.fakeInstall(), &argv_buffer).display
        else
            sign_in.display;
        const text = std.fmt.bufPrint(&confirm_buffer, "This runs `{s}` on your machine.", .{command}) catch "This runs a command on your machine.";
        // Whole, whatever the command's length: it is what the click is for.
        theme_dvui.words(@src(), text, .{
            .color_text = .{ .color = theme.text_muted },
            .font = ds.font(theme.font_size_md),
        });
    }
}

pub fn drawInstallButton(self: *ChatPane, ctx: *Context, provider: agent_api.Provider, index: usize) void {
    const armed = self.install_armed_until[index] > ctx.now;
    const label = if (armed) "Confirm install" else "Install";
    if (ds.button(@src(), label).size(.sm).variant(if (armed) .filled else .outlined).tag(setup_install_tags[index]).draw()) {
        if (armed) {
            self.install_armed_until[index] = 0;
            self.startInstall(provider);
        } else {
            self.install_armed_until[index] = ctx.now + confirm_window_seconds;
        }
    }
}

pub fn drawSignInButton(self: *ChatPane, ctx: *Context, provider: agent_api.Provider, index: usize) void {
    const armed = self.sign_in_armed_until[index] > ctx.now;
    const label = if (armed) "Confirm sign in" else "Sign in";
    if (ds.button(@src(), label).size(.sm).variant(if (armed) .filled else .outlined).tag(setup_sign_in_tags[index]).draw()) {
        if (armed) {
            self.sign_in_armed_until[index] = 0;
            self.startSignIn(provider);
        } else {
            self.sign_in_armed_until[index] = ctx.now + confirm_window_seconds;
        }
    }
}

/// "Install" confirmed. A CLI that npm installs (`discover.installsWithNpm`)
/// needs `npm`, and looking for it is a PATH scan — off the frame, on a
/// `console_card.Probe`; `pumpProbe` picks the answer up and either runs the
/// install or shows the Node.js download link.
pub fn startInstall(self: *ChatPane, provider: agent_api.Provider) void {
    if (!discover.installsWithNpm(provider)) {
        self.runInstallCommand(provider);
        return;
    }
    if (!self.startProbe(.npm, .{ .install = provider })) return;
    self.convo.appendSystemFmt("looking for npm, which {s} installs with...", .{rowName(provider)}) catch |err| {
        log.err("could not show the npm-check note: {s}", .{@errorName(err)});
    };
}

/// Whether Install runs the harmless `echo installed` instead of the real
/// installer (`ZIGAME_FAKE_INSTALL`, or a test's `force_fake_install`).
pub fn fakeInstall(self: *const ChatPane) bool {
    return self.force_fake_install or discover.fakeInstallRequested(self.allocator);
}

/// Run the provider's install command in a console card (npm already
/// settled, or not needed).
pub fn runInstallCommand(self: *ChatPane, provider: agent_api.Provider) void {
    const fake_install = self.fakeInstall();
    var argv_buffer: [discover.max_install_argv][]const u8 = undefined;
    const command = discover.installCommand(provider, fake_install, &argv_buffer);
    self.startConsole(command.argv, command.display, .install, agent_session.providerName(provider), "");
}

/// Ask `request` on a background thread. False when one is already in
/// flight or the thread could not be started — either way the caller has
/// already been told why, so it just returns.
pub fn startProbe(self: *ChatPane, request: console_card.ProbeRequest, purpose: ProbePurpose) bool {
    if (self.probe != null) {
        // The start's own question, still out, answers Check again too.
        switch (self.probe_purpose) {
            .at_start => |asked| switch (purpose) {
                .check_again => |wanted| if (asked == wanted) {
                    self.probe_purpose = purpose;
                    return true;
                },
                else => {},
            },
            else => {},
        }
        self.convo.appendSystem("still checking; give it a moment") catch {};
        return false;
    }
    self.probe = console_card.Probe.start(self.allocator, request) catch |err| {
        self.convo.appendSystemFmt("could not run the check: {s}", .{@errorName(err)}) catch {};
        return false;
    };
    self.probe_purpose = purpose;
    return true;
}

/// The one background question, polled once per frame (`pumpAgent`). Never
/// blocks: `poll` is a mutex and a copy.
pub fn pumpProbe(self: *ChatPane) void {
    const probe = self.probe orelse return;
    const answer = probe.poll() orelse return;
    const purpose = self.probe_purpose;
    self.probe = null;
    probe.destroy();
    switch (purpose) {
        .install => |provider| {
            if (answer == .npm and answer.npm) {
                self.runInstallCommand(provider);
            } else {
                self.convo.appendSystemFmt(
                    "{s} installs with npm, which was not found on this machine. Install Node.js from {s}, then Check again.",
                    .{ rowName(provider), discover.node_download_url },
                ) catch |err| log.err("could not show the npm-missing note: {s}", .{@errorName(err)});
            }
        },
        .sign_in => |provider| {
            const status = signInAnswer(answer);
            self.sign_in_status[@backingInt(provider)] = status;
            // The card is up (a sign-in keeps it up), so the words may
            // name its buttons.
            const text: []const u8 = switch (status) {
                .signed_in => "Signed in. Click Check again.",
                .signed_out => "Still not signed in — Sign in again once you've completed it in the browser.",
                .unknown => "Sign-in finished. Click Check again.",
            };
            self.convo.appendSystem(text) catch |err| log.err("could not show the sign-in note: {s}", .{@errorName(err)});
        },
        .after_install => |provider| {
            const status = signInAnswer(answer);
            self.sign_in_status[@backingInt(provider)] = status;
            if (status == .signed_in) {
                self.convo.appendSystemFmt("{s} is already signed in. Click Check again to start it.", .{rowName(provider)}) catch |err| log.err("could not show the sign-in note: {s}", .{@errorName(err)});
            }
        },
        .check_again => |provider| {
            const status = signInAnswer(answer);
            self.sign_in_status[@backingInt(provider)] = status;
            const agent = switch (self.mode) {
                .live => |live| live,
                .demo => return,
            };
            if (status == .signed_out) {
                self.convo.appendSystemFmt("{s} is not signed in yet: press Sign in above, finish in the browser, then Check again.", .{rowName(provider)}) catch |err| log.err("could not show the sign-in note: {s}", .{@errorName(err)});
                return;
            }
            // Signed in — or a CLI whose status cannot say, which the
            // reactive check (a turn's sign-in error) still covers.
            self.startAgentFromCard(agent) catch |err| log.err("could not start the agent: {s}", .{@errorName(err)});
            // Just asked: the start this made need not ask again.
            self.sign_in_checked_spawns = agent.spawns;
        },
        .at_start => |provider| {
            const status = signInAnswer(answer);
            self.sign_in_status[@backingInt(provider)] = status;
            if (status != .signed_out) return;
            const agent = switch (self.mode) {
                .live => |live| live,
                .demo => return,
            };
            // Another CLI by now: its own start asks again.
            if (agent.provider != provider) return;
            // Up already, for this: its own notes said what to do.
            if (self.setupCardShown()) return;
            self.setup_open = true;
            self.convo.appendSystemFmt("{s} is not signed in: press Sign in on the card above, finish in the browser, then Check again.", .{rowName(provider)}) catch |err| log.err("could not show the sign-in note: {s}", .{@errorName(err)});
        },
    }
}

/// What a sign-in probe said (`.unknown` for an answer of the wrong kind).
pub fn signInAnswer(answer: console_card.ProbeAnswer) discover.SignInStatus {
    return switch (answer) {
        .sign_in => |status| status,
        else => .unknown,
    };
}

/// "Sign in" confirmed: run `discover.signInCommand` in a console card
/// against the already-found executable, or — when the provider has no
/// sign-in command of its own (Gemini) — show how it is done as a note
/// instead of spawning anything.
pub fn startSignIn(self: *ChatPane, provider: agent_api.Provider) void {
    const agent = switch (self.mode) {
        .live => |agent| agent,
        .demo => return,
    };
    var executable: ?[]const u8 = null;
    for (agent.allDiscoveries()) |found| {
        if (found.provider == provider) executable = found.executable;
    }
    const found_executable = executable orelse return;
    const sign_in = discover.signInCommand(provider);
    // The card (and its Check again) stays up until the sign-in is known.
    self.setup_open = true;
    const args = sign_in.args orelse {
        self.convo.appendSystem(sign_in.explanation) catch |err| log.err("could not show the sign-in note: {s}", .{@errorName(err)});
        return;
    };
    var argv_buffer: [8][]const u8 = undefined;
    if (args.len + 1 > argv_buffer.len) {
        self.convo.appendSystem("sign-in command too long to run") catch {};
        return;
    }
    argv_buffer[0] = found_executable;
    for (args, 0..) |arg, arg_index| argv_buffer[arg_index + 1] = arg;
    self.convo.appendSystemOwned(sign_in.explanation) catch |err| log.err("could not show the sign-in note: {s}", .{@errorName(err)});
    self.startConsole(argv_buffer[0 .. args.len + 1], sign_in.display, .sign_in, agent_session.providerName(provider), "");
}

/// Spawn `argv` in the project's root and append it as a console card.
pub fn startConsole(self: *ChatPane, argv: []const []const u8, display: []const u8, purpose: conversation.ConsolePurpose, provider_name: []const u8, subject: []const u8) void {
    // A sign-in may wait for "Paste code here if prompted >" (the manual
    // code flow, when no browser opened): its stdin is a pipe the card's
    // code field writes to. Nothing else gets one.
    const stdin: console_card.StdinMode = if (purpose == .sign_in) .pipe else .ignore;
    const process = console_card.ConsoleProcess.startWith(self.allocator, argv, self.session.project.root, display, .{ .stdin = stdin, .whole_tree = purpose != .sign_in }) catch |err| {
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

/// The monospace block the setup card shows a command in.
pub fn commandStyle(theme: anytype) dvui.Options {
    return .{
        .font = ds.fontMono(theme.font_size_sm),
        .color_text = .{ .color = theme.text_primary },
        .background = true,
        .color_fill = .{ .color = theme.surface_0 },
        .corners = dvui.CornerRect.round(theme.radius_sm),
        .padding = ds.paddingXY(theme.space_sm, theme.space_xs),
        .expand = .horizontal,
    };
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

    // Under the output: the bottom of the card is what a chat following
    // the stream shows.
    if (console.purpose == .sign_in) self.drawSignInHelp(console, index, info);

    if (!console.handled_exit and info.status != .running) {
        console.handled_exit = true;
        self.queue(.{ .console_exited = index });
    }
}

/// **Signing in when no browser opens** (the clean-account live gate,
/// 2026-09-27, `27-chat-bottom.png`): `claude auth login` prints "If the
/// browser didn't open, visit: <url>" and waits for "Paste code here if
/// prompted >". The link is drawn WHOLE (wrapped — a console line is cut
/// at the card's width) with **Open link** and **Copy link**, and while the
/// child runs, a code field whose **Send** (or Enter) writes the code and a
/// newline to its stdin (`ConsoleProcess.sendLine`; a sign-in's stdin is a
/// pipe). Clicks are queued like every card's.
pub fn drawSignInHelp(self: *ChatPane, console: *conversation.Console, index: usize, info: console_card.StatusInfo) void {
    const theme = ds.tokens.current;
    const tagged = self.newest_sign_in == index;
    var link_buffer: [console_card.max_link_bytes]u8 = undefined;
    const link = console.process.linkText(&link_buffer);
    const takes_code = info.status == .running and console.process.acceptsInput();
    if (link.len == 0 and !takes_code) return;
    // Two groups, each a box of its own: `ui_lint.column` compares the
    // rows stacked in one container, and a row of two link buttons over a
    // field with its Send share no columns.
    var block = dvui.box(@src(), .{ .dir = .vertical, .gap = theme.space_sm }, .{ .id_extra = index, .expand = .horizontal });
    defer block.deinit();
    if (link.len > 0) {
        var group = dvui.box(@src(), .{ .dir = .vertical, .gap = theme.space_2xs }, .{ .id_extra = index, .expand = .horizontal });
        defer group.deinit();
        drawWrapped(@src(), "No browser opened? Open this link, or copy it into one:", ds.font(theme.font_size_md), theme.text_secondary);
        // The whole link. It has no spaces, so the layout breaks it where
        // the card's width runs out rather than cutting it off.
        var text_layout = dvui.textLayout(@src(), .{ .break_lines = true }, .{
            .id_extra = index,
            .expand = .horizontal,
            .background = false,
            .padding = dvui.Rect.all(0),
            .margin = dvui.Rect.all(0),
            .font = ds.fontMono(theme.font_size_sm),
            .color_text = .{ .color = theme.text_primary },
            .tag = if (tagged) console_link_tag else null,
        });
        text_layout.addText(link, .{});
        text_layout.deinit();
        var row = dvui.box(@src(), .{ .dir = .horizontal, .gap = theme.space_sm }, .{ .id_extra = index, .expand = .horizontal });
        defer row.deinit();
        var open = layout.button(@src(), "Open link", .outlined).idExtra(index);
        if (tagged) open = open.tag(console_open_link_tag);
        if (open.draw()) self.queue(.{ .console_open_link = index });
        var copy = layout.button(@src(), "Copy link", .ghost).idExtra(index);
        if (tagged) copy = copy.tag(console_copy_link_tag);
        if (copy.draw()) self.queue(.{ .console_copy_link = index });
    }
    if (takes_code) {
        var group = dvui.box(@src(), .{ .dir = .vertical, .gap = theme.space_2xs }, .{ .id_extra = index, .expand = .horizontal });
        defer group.deinit();
        drawWrapped(@src(), "If the browser shows a code, paste it here and press Send:", ds.font(theme.font_size_md), theme.text_secondary);
        var row = dvui.box(@src(), .{ .dir = .horizontal, .gap = theme.space_sm }, .{ .id_extra = index, .expand = .horizontal });
        defer row.deinit();
        var cell = dvui.box(@src(), .{}, .{ .id_extra = index, .expand = .horizontal, .gravity_y = 0.5, .tag = if (tagged) console_code_tag else null });
        const field = ds.textInput(@src(), &console.code)
            .size(.sm)
            .idExtra(index)
            .placeholder("Paste the code")
            .expand(.horizontal)
            .draw();
        cell.deinit();
        var send = layout.button(@src(), "Send", .outlined).idExtra(index).gravityY(0.5);
        if (tagged) send = send.tag(console_send_tag);
        if (send.draw() or field.enter_pressed) self.queue(.{ .console_send = index });
    }
}

/// A console card (Install / Sign in) is done: for an install, re-run
/// discovery so the row updates and say what was found; for a sign-in,
/// run the cheap whoami/status probe where the provider has one
///  and say what it reported. Either way "Check
/// again" is still the human's next step — this never spawns the agent on
/// its own.
pub fn consoleExited(self: *ChatPane, agent: *AgentSession, index: usize) !void {
    const console = switch (self.convo.entries.items[index]) {
        .console => |*console| console,
        else => return,
    };
    const info = console.process.snapshotStatus();
    const provider = agent_session.providerFromName(console.provider_name);
    switch (console.purpose) {
        .install => {
            if (info.status == .exited and info.exit_code == 0) {
                agent.rediscover() catch |err| log.warn("rediscover after install failed: {s}", .{@errorName(err)});
                var found_now = false;
                if (provider) |wanted| {
                    for (agent.allDiscoveries()) |discovery| {
                        if (discovery.provider == wanted and discovery.executable != null) found_now = true;
                    }
                }
                if (found_now) {
                    // The card stays up — with this CLI's Sign in row and
                    // Check again — until the CLI says it is signed in.
                    self.setup_open = true;
                    try self.convo.appendSystemFmt("{s} installed. Sign in on the card above, then Check again.", .{rowName(provider.?)});
                    // A reinstall may already be signed in: ask its own
                    // status command, off the frame.
                    if (self.providerExecutable(agent, provider.?)) |executable| {
                        _ = self.startProbe(.{ .sign_in = .{ .provider = provider.?, .executable = executable } }, .{ .after_install = provider.? });
                    }
                } else {
                    try self.convo.appendSystem("install finished but the CLI was still not found; see the output above");
                }
            } else {
                try self.convo.appendSystemFmt("install did not finish ({s}); see the output above", .{@tagName(info.status)});
            }
        },
        .sign_in => {
            // The provider's own status command is a child process with a
            // 20-second budget: asked on a probe, never here (this runs in
            // the frame, right after the conversation was drawn).
            const executable: ?[]const u8 = if (provider) |wanted| self.providerExecutable(agent, wanted) else null;
            if (provider != null and executable != null) {
                if (self.startProbe(.{ .sign_in = .{ .provider = provider.?, .executable = executable.? } }, .{ .sign_in = provider.? })) return;
            }
            try self.convo.appendSystem("Sign-in finished. Click Check again.");
        },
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

/// **Send a sign-in card's code field** to its child's stdin (the manual
/// code flow: "Paste code here if prompted >"), then empty the field. The
/// card's own exit, and the status probe after it, say how it went.
pub fn sendConsoleCode(self: *ChatPane, index: usize) !void {
    if (index >= self.convo.entries.items.len) return;
    const console = switch (self.convo.entries.items[index]) {
        .console => |*console| console,
        else => return,
    };
    const code = std.mem.trim(u8, std.mem.sliceTo(&console.code, 0), " \t\r\n");
    if (code.len == 0) {
        try self.convo.appendSystem("paste the code the browser shows into the field first");
        return;
    }
    console.process.sendLine(code) catch |err| {
        const why: []const u8 = switch (err) {
            error.NotRunning => "the sign-in has already ended; press Sign in to start again",
            error.NoInput, error.WriteFailed => "it could not take the code; press Sign in to start again",
        };
        try self.convo.appendSystemFmt("The code was not sent: {s}.", .{why});
        return;
    };
    @memset(&console.code, 0);
    try self.convo.appendSystemFmt("Sent the code to `{s}`.", .{console.process.commandText()});
}

/// **Open link / Copy link** on a sign-in card: the whole link its output
/// printed, to the browser or the clipboard (or a test's recorder).
pub fn handOverLink(self: *ChatPane, followup: Followup) !void {
    const index = switch (followup) {
        .console_open_link, .console_copy_link => |at| at,
        else => return,
    };
    if (index >= self.convo.entries.items.len) return;
    const console = switch (self.convo.entries.items[index]) {
        .console => |*console| console,
        else => return,
    };
    var buffer: [console_card.max_link_bytes]u8 = undefined;
    const link = console.process.linkText(&buffer);
    if (link.len == 0) return;
    const open = followup == .console_open_link;
    if (self.link_recorder) |recorder| {
        if (open) LinkRecorder.keep(&recorder.opened_buffer, &recorder.opened_len, link) else LinkRecorder.keep(&recorder.copied_buffer, &recorder.copied_len, link);
    } else if (open) {
        if (!dvui.openURL(.{ .url = link })) {
            try self.convo.appendSystem("the browser could not be opened from here; use Copy link and paste it into one");
            return;
        }
    } else {
        dvui.clipboardTextSet(link);
    }
    try self.convo.appendSystem(if (open) "opened the sign-in link in your browser" else "copied the sign-in link to the clipboard");
}

/// The CLI discovery found for `provider`, or null.
pub fn providerExecutable(self: *const ChatPane, agent: *AgentSession, provider: agent_api.Provider) ?[]const u8 {
    _ = self;
    for (agent.allDiscoveries()) |discovery| {
        if (discovery.provider == provider) return discovery.executable;
    }
    return null;
}

/// **Check again** — the setup card's button and the chip after a sign-in
/// error: find a CLI installed since, and start the agent once its own
/// status says it is signed in (asked off the frame, `pumpProbe`).
pub fn checkAgain(self: *ChatPane, agent: *AgentSession) anyerror!void {
    if (!agent.available()) {
        try agent.rediscover();
        if (!agent.available()) {
            try self.convo.appendSystem("still not found; install it, then check again");
            return;
        }
        try self.convo.appendSystemFmt("found {s} ({s})", .{
            agent.discovery().executable.?,
            rowName(agent.provider),
        });
        // Installed by hand: it still has to be signed in.
        self.setup_open = true;
    }
    if (self.setup_open or self.auth_error) {
        if (agent.discovery().executable) |executable| {
            if (self.startProbe(.{ .sign_in = .{ .provider = agent.provider, .executable = executable } }, .{ .check_again = agent.provider })) {
                try self.convo.appendSystemFmt("checking that {s} is signed in…", .{rowName(agent.provider)});
            }
            return;
        }
    }
    try self.startAgentFromCard(agent);
}

/// **Start the agent from the setup card** — Check again found the CLI
/// signed in (or its status cannot say): the card goes and the CLI starts.
pub fn startAgentFromCard(self: *ChatPane, agent: *AgentSession) anyerror!void {
    self.setup_open = false;
    self.auth_error = false;
    // The sign-in error's chips are answered, whichever button did it: the
    // card's own Check again left the "Check again" chip offered.
    self.suggestions.remove(.sign_in);
    self.suggestions.remove(.check_again);
    agent.restart() catch |err| {
        try self.convo.appendSystemFmt("the agent could not be started: {s}", .{@errorName(err)});
        return;
    };
    self.announced = false;
    try self.convo.appendSystemFmt("starting {s}…", .{agent.capabilities().display_name});
}

/// **As the agent starts, ask whether its CLI is signed in**:
/// once per start (`AgentSession.spawns`), with the
/// CLI's own status command off the frame — never a model call. Signed out,
/// the setup card comes up with its Sign in before the person types
/// (`pumpProbe`'s `.at_start`). Called every frame from `pumpAgent`.
pub fn checkSignInAtStart(self: *ChatPane, agent: *AgentSession) void {
    if (!self.check_sign_in_at_start) return;
    if (agent.spawns == self.sign_in_checked_spawns) return;
    // Another question is out (an install, a sign-in): ask once it is in.
    if (self.probe != null) return;
    self.sign_in_checked_spawns = agent.spawns;
    // A CLI with no status command (Gemini) has nothing to ask.
    if (discover.signInCommand(agent.provider).args == null) return;
    const executable = agent.discovery().executable orelse return;
    self.probe = console_card.Probe.start(self.allocator, .{ .sign_in = .{ .provider = agent.provider, .executable = executable } }) catch |err| {
        // Quiet: a turn's own sign-in error still catches a signed-out CLI.
        log.warn("could not ask the agent's sign-in status: {s}", .{@errorName(err)});
        return;
    };
    self.probe_purpose = .{ .at_start = agent.provider };
}

/// **Sign the agent in again, on purpose** — `/login` (`/signin`) and
/// Settings → Agent → "Sign in again…":
/// the setup card's own sign-in, with no error first. Typing or
/// clicking it is the deliberate act, so no arming click: the CLI's sign-in
/// starts in a console card at once and the card stays up for Check again.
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
    if (!agent.available()) {
        self.setup_open = true;
        self.convo.appendSystemFmt("{s} is not installed here: press Install on the card above first.", .{name}) catch |err| log.err("could not show the sign-in note: {s}", .{@errorName(err)});
        return;
    }
    for (self.convo.entries.items) |*entry| switch (entry.*) {
        .console => |*card| if (card.purpose == .sign_in and !card.handled_exit) {
            noteOrLog(self, "A sign-in is already running in the console card above: finish it in the browser, then Check again.");
            return;
        },
        else => {},
    };
    // Whatever was known before is not known now.
    self.sign_in_status[@backingInt(agent.provider)] = null;
    self.stick_to_bottom = true;
    self.startSignIn(agent.provider);
}

fn noteOrLog(self: *ChatPane, text: []const u8) void {
    self.convo.appendSystem(text) catch |err| log.err("could not show the sign-in note: {s}", .{@errorName(err)});
}

/// **A turn failed to sign in** (`agent_session.isAuthError`): the setup card
/// comes up with Sign in and Check again — and the status remembered for this
/// CLI is forgotten. An expired login's credentials are still on disk, so its
/// status said "signed in" at the start, and the row showed that label with
/// no Sign in button beside a note asking to sign in.
pub fn noteSignInFailed(self: *ChatPane, provider: agent_api.Provider) void {
    self.auth_error = true;
    self.sign_in_status[@backingInt(provider)] = null;
}
