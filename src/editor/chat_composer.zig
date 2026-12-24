//! **The composer** at the bottom of the pane and **sending a turn**: the footer, the
//! next-step chips over it, submit, the context block, the script view's buttons and
//! Stop.
//!
//! Methods of `ChatPane`, re-declared on it (`chat_pane.zig`), so `pane.name()` works as before.

const std = @import("std");
const agent_card = @import("agent_card.zig");
const prompt_chips = @import("prompt_chips.zig");
const dvui = @import("dvui");
const ds = @import("dvui_ds");
const layout = @import("layout.zig");
const ops_api = @import("../ops/api.zig");
const log_buffer = @import("../ops/log_buffer.zig");
const mentions = @import("mentions.zig");
const script_sheet_mod = @import("script_sheet.zig");
const history_cards = @import("history_cards.zig");
const turn_summary = @import("turn_summary.zig");
const log = @import("../util/log.zig").scoped(.chat);
const chat_pane = @import("chat_pane.zig");
const tip_line = @import("tip_line.zig");
const chat_turbo = @import("chat_turbo.zig");
const chat_model_picker = @import("chat_model_picker.zig");
const chat_activity = @import("chat_activity.zig");
const model_names = @import("../agent/model_names.zig");
const permissions_skipped = @import("permissions_skipped.zig");
const shortcuts = @import("shortcuts.zig");
const ChatPane = chat_pane.ChatPane;
const Context = @import("context.zig").Context;
const composer_tag = chat_pane.composer_tag;
const context_error_lines = chat_pane.context_error_lines;
const Followup = chat_pane.Followup;

/// **For the shell.** True when nothing has been typed in the composer.
/// With the pointer back over the picture that is what lets the preview
/// take the keyboard without a click.
pub fn composerIsEmpty(self: *const ChatPane) bool {
    return std.mem.sliceTo(&self.composer_buffer, 0).len == 0;
}

/// **`Ctrl+K`, from anywhere in the window** (`window_keys.claim`): put
/// the keyboard in the composer with `/` typed, which is what opens the
/// command completion on the next frame.
///
/// Called at the TOP of the frame, before any widget draws, so the
/// composer is found by the tag it registered LAST frame. The `/` is a
/// text event aimed at the entry rather than a write into the buffer: the
/// entry then puts it where its caret is and moves the caret past it, so
/// the next letter typed lands after the slash (a buffer write leaves the
/// caret at 0 and "cam" becomes "cam/").
///
/// ⚠ **A half-written message is never touched.** With text already in
/// the composer the chord only focuses it: prepending a `/` would turn the
/// message into an unknown command, and replacing it would lose it.
/// Answers false when there is no composer to focus (the agent is not
/// running, or the pane has not drawn one yet).
pub fn openCommandLine(self: *ChatPane) bool {
    const tagged = focusComposer() orelse return false;
    if (!self.composerIsEmpty()) return true;
    _ = dvui.currentWindow().addEventText(.{ .text = "/", .target_id = tagged }) catch return false;
    return true;
}

/// The keyboard in the composer: its widget's id, or null when there is none
/// (or no frame is being drawn).
pub fn focusComposer() ?dvui.Id {
    if (dvui.current_window == null) return null;
    const tagged = dvui.tagGet(composer_tag) orelse return null;
    // The chat column is in the base window, and another subwindow (the
    // drawer, a sheet) may hold the keyboard: focus the base first, or the
    // entry is "focused" in a subwindow nobody is typing into.
    const base = dvui.currentWindow().data().id;
    dvui.focusSubwindow(base, null);
    dvui.focusWidget(tagged.id, base, null);
    return tagged.id;
}

/// Whether the composer has the keyboard.
pub fn hasKeyboard() bool {
    const tagged = dvui.tagGet(composer_tag) orelse return false;
    return dvui.focusedSubwindowId() == dvui.currentWindow().data().id and dvui.focusedWidgetId() == tagged.id;
}

/// **The keyboard in the composer, after the words already in it**: what is
/// typed next follows them. A write into the buffer moves no caret (it stays
/// where the entry last had it, 0 in one never clicked), so the entry is sent
/// its own "end of the text" chord, whatever this platform's is.
///
/// Between two frames, where the shell hands over what the preview asked for, no
/// window is there to ask: `giveCaret` does it.
pub fn focusComposerEnd(self: *ChatPane) void {
    if (dvui.current_window == null) {
        self.caret_wanted = .soon;
        return;
    }
    _ = focusComposer() orelse return;
    const window = dvui.currentWindow();
    const chord = window.keybinds.get("text_end") orelse return;
    var mod: u16 = 0;
    if (chord.control orelse false) mod |= @backingInt(dvui.enums.Mod.lcontrol);
    if (chord.command orelse false) mod |= @backingInt(dvui.enums.Mod.lcommand);
    if (chord.alt orelse false) mod |= @backingInt(dvui.enums.Mod.lalt);
    if (chord.shift orelse false) mod |= @backingInt(dvui.enums.Mod.lshift);
    // Nobody is holding these: the next click must not read as a Ctrl+click.
    const held = window.modifiers;
    defer window.modifiers = held;
    _ = window.addEventKey(.{ .code = chord.key orelse return, .action = .down, .mod = @fromBackingInt(mod) }) catch return;
}

/// When the composer gets the keyboard that was asked for between two frames.
pub const CaretWanted = enum {
    no,
    /// After one more draw: a sheet that comes up with the words takes the
    /// keyboard as it first draws.
    soon,
    now,
};

/// The keyboard that is owed to the composer, at the top of the column's draw:
/// before its entry reads the keys of this frame.
pub fn giveCaret(self: *ChatPane, ctx: *const Context) void {
    switch (self.caret_wanted) {
        .no => {},
        .soon => self.caret_wanted = .now,
        .now => if (ctx.settle_pass) {
            self.caret_wanted = .no;
            focusComposerEnd(self);
        },
    }
}

/// Put `text` at the end of the composer (with a space) and the keyboard
/// after it, the way "Attach to chat" hands a `.replay` path to the next
/// message and a lane view's "Ask about this copy" its name. What has no room
/// there changes nothing, and the chat says so.
pub fn insertIntoComposer(self: *ChatPane, text: []const u8) void {
    const typed = std.mem.sliceTo(&self.composer_buffer, 0).len;
    const space: []const u8 = if (typed > 0) " " else "";
    // A zero ends the words in the buffer, and one follows them always.
    if (typed + space.len + text.len + " ".len >= self.composer_buffer.len) {
        sayOnce(self, no_room);
        self.stick_to_bottom = true;
        return;
    }
    const added = std.fmt.bufPrint(self.composer_buffer[typed..], "{s}{s} ", .{ space, text }) catch unreachable;
    @memset(self.composer_buffer[typed + added.len ..], 0);
    focusComposerEnd(self);
}

/// Said when something was to go into a chat box that is full.
pub const no_room = "That did not fit into the chat box: send what is written there, or shorten it, and try again.";

/// A line of the chat's own, unless it is the last thing there: Enter pressed a
/// second time says nothing new.
pub fn sayOnce(self: *ChatPane, text: []const u8) void {
    const entries = self.convo.entries.items;
    if (entries.len > 0) switch (entries[entries.len - 1]) {
        .system => |last| if (std.mem.eql(u8, last.text, text)) return,
        else => {},
    };
    self.convo.appendSystem(text) catch |err| log.err("could not show a note: {s}", .{@errorName(err)});
}

/// "Restart agent", in the place of the chat box.
pub const restart_tag = "chat.restart-agent";

/// The composer, or the "Restart agent" row when the agent is gone.
pub fn drawFooter(self: *ChatPane) void {
    const theme = ds.tokens.current;
    const footer_src = @src();
    const footer_pad = layout.snap(theme.space_md);
    const footer_rule = layout.snap(theme.border_width);
    var footer = dvui.box(footer_src, .{ .dir = .vertical }, .{
        .expand = .horizontal,
        // The composer sizes itself from its font; the footer rounds that up
        // to a whole physical pixel, so its TOP edge — which is the bottom
        // of the message list — is on the grid.
        .min_size_content = .{ .w = 0, .h = layout.snappedHeight(footer_src, 0, 2 * footer_pad + footer_rule) },
        .padding = ds.padding(footer_pad),
        .background = true,
        .color_fill = .{ .color = theme.surface_0 },
        .border = .{ .y = footer_rule },
        .color_border = .{ .color = theme.border_subtle },
    });
    defer footer.deinit();
    // While a turn runs, a thin bar moves along the footer's top edge
    // (`chat_activity.zig`); it takes no room.
    chat_activity.drawActivityBar(self, footer.data().borderRectScale().r);

    if (self.mode == .live) {
        const agent = self.mode.live;
        if (self.agentIsDown() and !self.setupNeeded()) {
            var row = dvui.box(@src(), .{ .dir = .horizontal, .gap = theme.space_sm }, .{ .expand = .horizontal, .tag = chat_pane.agent_row_tag });
            defer row.deinit();
            var status_buffer: [64]u8 = undefined;
            // Held back by the trust card: nothing to restart yet.
            const waiting = agent.trust == .pending;
            const starting = self.agent_card.isStartingAgain();
            const status: []const u8 = if (waiting)
                "The agent starts once the trust card is answered"
            else if (starting)
                "The agent is starting…"
            else if (agent.status == .exited)
                std.fmt.bufPrint(&status_buffer, "Agent exited (code {d})", .{agent.exit_code orelse -1}) catch "Agent exited"
            else
                "Agent not running";
            // A status caption (12 px): the longest, the trust card's wait,
            // is 299 px at the body size and the chat column at interface
            // size 1.5 gives it 293.
            dvui.labelNoFmt(@src(), status, .{}, .{
                .color_text = .{ .color = theme.text_secondary },
                .font = ds.font(theme.font_size_sm),
                .gravity_y = 0.5,
            });
            ds.spacer(@src());
            if (!waiting and !starting and ds.button(@src(), "Restart agent").tag(restart_tag).size(.sm).draw()) self.queue(.restart);
            // No composer, so nothing to complete.
            self.mention = null;
            return;
        }
    }

    // Recompute the popup from the buffer as of last frame and let it
    // steal this frame's navigation keys before the composer's own entry
    // sees them — BEFORE `ds.chat.composer` below, which is what makes the
    // key interception work.
    // The popup itself is drawn by `draw`, over the whole column, from the
    // footer's top edge kept here: drawn inside the footer it hung outside
    // its own parent and sat beside the composer as a sibling, two `ui
    // lint` findings on every completion.
    self.refreshMentionState();
    if (self.mention != null) self.consumeMentionKeys();
    self.popup_anchor = footer.data().rectScale().r;

    self.drawSuggestions();
    // Something zigame could do about it, once (`tips.zig`).
    tip_line.draw(self);
    // Both outlive the `if` below: the composer reads them in `draw`.
    var pill_buffer: [pill_max_len]u8 = undefined;
    var tooltip_buffer: [512]u8 = undefined;
    // Without an agent the box stays, for its commands: it says what is missing, and
    // its pill is the way there.
    const missing = missingAgent(self);
    const invitation: []const u8 = if (self.planFirstOn()) "Plan it first… (@ files, / commands)" else "Ask anything… (@ files, / commands)";
    var composer = ds.chat.composer(@src(), &self.composer_buffer)
        .tag(composer_tag)
        // No longer than the usual invitation: a placeholder that wraps
        // grows the entry to two lines at the compact width.
        .placeholder(if (missing) |now| now.words orelse invitation else invitation)
        .busy(self.isBusy())
        .attachTag(chat_pane.attach_tag)
        .sendTag(chat_pane.send_tag);
    if (missing) |now| {
        if (now.button.len > 0) composer = composer.modelLabel(now.button).modelTag(chat_pane.model_pill_tag);
    } else if (self.modelPillLabel(&pill_buffer)) |label| {
        const skipped = permissions_skipped.shown(self);
        composer = composer.modelLabel(label)
            .modelTag(chat_pane.model_pill_tag)
            .modelDanger(skipped)
            .modelIcon(if (skipped)
                ds.Source.namedIcon("shield-off", ds.icons.shield_off)
            else if (self.planFirstOn())
                ds.Source.namedIcon("list-checks", ds.icons.list_checks)
            else
                null)
            // Not while the picker it opened hangs over it: that says it all.
            .modelTooltip(if (self.picker.open) "" else self.modelPillTooltip(&tooltip_buffer));
    }
    const result = composer.draw();
    if (result.submitted) self.submit();
    if (result.interrupted) self.interrupt();
    // The picker opens from `draw`, which has the window.
    if (result.attach_clicked) self.attach_clicked = true;
    if (result.model_clicked) {
        if (missing) |now| self.queue(.{ .agent_setup = now.click }) else self.toggleAgentPicker(if (result.model_anchor) |anchor| .cast(anchor) else null);
    }
}

/// What the chat box says while there is no agent to talk to, or null. The trust card
/// comes first: until it is answered nothing is missing but the answer.
fn missingAgent(self: *ChatPane) ?agent_card.InTheBox {
    const agent = switch (self.mode) {
        .live => |agent| agent,
        .demo => return null,
    };
    if (self.trust_prompt != null) return null;
    // Over an empty chat a line says it already (`agent_card.drawReady`).
    if (agent.looking) return .{ .words = if (prompt_chips.shouldShow(self.hasUserMessage(), self.composerIsEmpty())) null else agent_card.looking_words };
    return if (self.setupNeeded()) self.agent_card.inTheBox(agent, self.mayAnswer()) else null;
}

/// Room for the pill's text: a model's name, its effort and "Plan first".
pub const pill_max_len = model_names.max_len + 48;

/// **"Plan first" as the next message meets it**: on, for a CLI that has a
/// plan step, with a person there to approve the plan (not Turbo mode).
pub fn planFirstOn(self: *const ChatPane) bool {
    return switch (self.mode) {
        .live => |agent| self.plan_first and agent.capabilities().plan_turns and agent.turboMode() == null,
        .demo => false,
    };
}

/// **The composer's agent pill**: the model the next turn uses by its name
/// ("Opus 5.6"), its effort when one is chosen, and "Plan first" before them
/// while that is on; null before a CLI exists.
pub fn modelPillLabel(self: *ChatPane, buffer: *[pill_max_len]u8) ?[]const u8 {
    if (self.mode != .live) return null;
    const agent = self.mode.live;
    if (agent.status == .no_cli) return null;
    var name_buffer: [model_names.max_len]u8 = undefined;
    var writer: std.Io.Writer = .fixed(buffer);
    if (self.planFirstOn()) writer.writeAll(plan_first_label ++ " · ") catch {};
    writer.writeAll(agent.modelName(&name_buffer) orelse "Default model") catch {};
    if (agent.effort_choice) |level| writer.print(" · {s}", .{chat_model_picker.effortLabel(level)}) catch {};
    return writer.buffered();
}

/// What the pill, the picker's switch and the chat's lines call a plan turn.
pub const plan_first_label = "Plan first";

/// **The pill on hover**: what it opens, what is on, and the exact model (the
/// slug the CLI runs), which the pill itself names for people.
pub fn modelPillTooltip(self: *ChatPane, buffer: []u8) []const u8 {
    if (self.mode != .live) return "";
    const agent = self.mode.live;
    var writer: std.Io.Writer = .fixed(buffer);
    if (permissions_skipped.shown(self)) writer.writeAll(permissions_skipped.pill_text ++ "\n") catch {};
    if (self.planFirstOn()) writer.writeAll("Plan first is on: nothing changes until you approve the agent's plan.\n") catch {};
    var title_buffer: [256]u8 = undefined;
    writer.writeAll(agent.accounts.titleOf(agent.provider, agent.capabilities().display_name, &title_buffer)) catch {};
    if (agent.titleModel()) |slug| writer.print(" · {s}", .{slug}) catch {};
    if (agent.effort_choice) |level| writer.print(" · {s} reasoning", .{chat_model_picker.effortLabel(level)}) catch {};
    var key_buffer: [32]u8 = undefined;
    writer.print("\nAgent, model, reasoning and permissions ({s})", .{shortcuts.chordText(&key_buffer, .agent_picker)}) catch {};
    return writer.buffered();
}

/// The next-step chips, by tag: `suggestion_tags[n]` is the n-th drawn.
pub const suggestion_tags = [turn_summary.max_suggestions][]const u8{ "chat.next.0", "chat.next.1", "chat.next.2" };

/// **The next steps** over the composer: the chips `offerNextSteps` chose,
/// as many as fit the column's width (the first ones matter most). A free
/// one is outlined; the one that only fills the composer is quieter.
pub fn drawSuggestions(self: *ChatPane) void {
    if (self.suggestions.count == 0 or self.isBusy()) return;
    const theme = ds.tokens.current;
    var row = dvui.box(@src(), .{ .dir = .horizontal, .gap = layout.snap(theme.space_2xs) }, .{
        .expand = .horizontal,
        .min_size_content = .{ .w = 0, .h = layout.control_height },
        .margin = .{ .h = layout.snap(theme.space_sm) },
    });
    // A horizontal box wider than its parent does not shrink — its LAST
    // children vanish past the edge. So the chips are budgeted against the
    // width this row was given, like the checkpoint strip's.
    const width = row.data().contentRect().w;
    defer row.deinit();
    const actions = self.suggestions.slice();
    const shown = suggestionBudget(actions, width);
    for (actions[0..shown], 0..) |action, index| {
        const pressed = layout.button(@src(), action.label(), if (action.isFree()) .outlined else .ghost)
            .tag(suggestion_tags[index])
            .idExtra(index)
            .draw();
        if (pressed) self.queue(.{ .suggestion = action });
    }
}

/// How many of `actions` fit in `width` logical pixels, first first. A
/// width that is not a number fits none (`@max` would call NaN "plenty").
pub fn suggestionBudget(actions: []const turn_summary.Action, width: f32) usize {
    if (!std.math.isFinite(width) or width <= 0) return 0;
    const theme = ds.tokens.current;
    const font = ds.fontBold(theme.font_size_sm);
    // `ds.button` at `sm`: `space_md` either side of the label, a border
    // either side, the row's gap between chips — and a pixel of slack so a
    // rounding up never pushes the last one out.
    const frame = 2 * layout.snap(theme.space_md) + 2 * layout.snap(theme.border_width) + 1;
    var used: f32 = 0;
    for (actions, 0..) |action, index| {
        const chip = font.textSize(action.label()).w + frame;
        const next = used + (if (index > 0) layout.snap(theme.space_2xs) else 0) + chip;
        if (next > width) return index;
        used = next;
    }
    return actions.len;
}

pub fn submit(self: *ChatPane) void {
    const raw = std.mem.sliceTo(&self.composer_buffer, 0);
    const text = std.mem.trim(u8, raw, " \t\r\n");
    if (text.len == 0) return;
    if (mentions.parseCommand(text) != null) {
        self.runLine(text);
        @memset(&self.composer_buffer, 0);
        self.mention = null;
        self.stick_to_bottom = true;
        return;
    }
    switch (self.mode) {
        .demo => |*script| {
            self.convo.appendUser(text) catch |err| {
                log.err("could not append message: {s}", .{@errorName(err)});
                return;
            };
            script.reply(&self.convo) catch |err| log.err("could not reply: {s}", .{@errorName(err)});
        },
        // "Plan first" makes what the person typed a plan turn. What nobody got is
        // still theirs: it stays in the box, under the line that says why.
        .live => {
            if (!trySend(self, text, text, if (self.planFirstOn()) .plan else .normal)) {
                self.stick_to_bottom = true;
                return;
            }
        },
    }
    tip_line.noteWords(self, text);
    @memset(&self.composer_buffer, 0);
    self.stick_to_bottom = true;
}

/// Send a user turn to the agent (with the context block) and show it.
pub fn sendTurn(self: *ChatPane, text: []const u8) void {
    self.sendTurnAs(text, text, .normal);
}

/// What kind of turn a send is.
pub const TurnKind = enum {
    normal,
    /// No write permission at all (Explain): `api.Turn.read_only`.
    read_only,
    /// Read-only until the person approves its plan: `api.Turn.plan`.
    plan,
};

/// Send `text` as a turn and show `shown` for it in the transcript. A
/// `read_only` turn (Explain) runs with no write permission at all -- the
/// CLI's own mode or sandbox, and the engine's tool gate
/// (`api.Turn.read_only`, `AgentSession.toolGate`); a `plan` turn runs the
/// same way until its plan card is approved.
pub fn sendTurnAs(self: *ChatPane, shown: []const u8, text: []const u8, kind: TurnKind) void {
    _ = trySend(self, shown, text, kind);
}

/// Said to somebody who writes with no agent on the computer: where to get one,
/// and that their words are still in the box.
pub const no_agent_yet = "Not sent: there is no agent yet. Set one up on the card above.";
/// …with one that is here and not signed in…
pub const not_signed_in = "Not sent: sign in to your agent first, on the card above.";
/// …with an account that can't be used…
pub const no_account = "Not sent: choose which account to use first, on the card above.";
/// …while zigame is still looking which one is here…
pub const still_looking = "Not sent yet: zigame is still looking for your coding agent. Press Enter again in a moment.";
/// …and with one that was there and ended.
pub const agent_stopped = "Not sent: the agent stopped.";

/// `sendTurnAs`, and whether the message went out. When it did not, the chat says
/// why.
fn trySend(self: *ChatPane, shown: []const u8, text: []const u8, kind: TurnKind) bool {
    const agent = switch (self.mode) {
        .live => |agent| agent,
        .demo => return false,
    };
    if (text.len == 0) return false;
    if (self.trust_prompt != null) {
        sayOnce(self, "Answer the trust card above first: the agent starts once you choose.");
        return false;
    }
    if (!agent.isRunning()) {
        const missing = self.setupNeeded();
        sayOnce(self, if (agent.looking) still_looking else if (agent.accountStopped() != null) no_account else if (!agent.available()) no_agent_yet else if (missing) not_signed_in else agent_stopped);
        // Folded away or scrolled past, the card is what they need now.
        if (missing) self.queue(.{ .agent_setup = .show });
        return false;
    }
    // Turbo mode (`chat_turbo.zig`): its run begins with this message, and
    // with no one to approve a plan, a plan turn is an ordinary one.
    if (!chat_turbo.beforeSend(self, agent)) return false;
    const turn_kind: TurnKind = if (kind == .plan and agent.turboMode() != null) .normal else kind;
    // The person's own changes become their own checkpoint BEFORE the agent
    // can write anything (docs/HISTORY.md -> "Your changes before a turn").
    self.noteTurnStart();
    const message = self.withContext(text) catch |err| {
        log.err("could not build the message: {s}", .{@errorName(err)});
        return false;
    };
    defer self.allocator.free(message);
    agent.send(.{ .text = message, .read_only = turn_kind == .read_only, .plan = turn_kind == .plan }) catch |err| {
        self.convo.appendSystemFmt("the message did not reach the agent: {s}", .{@errorName(err)}) catch {};
        return false;
    };
    self.convo.appendUser(shown) catch |err| log.err("could not append message: {s}", .{@errorName(err)});
    if (turn_kind == .plan) {
        self.plan_turn = true;
        self.convo.appendSystem("Plan first — the agent plans; nothing changes until you approve the plan.") catch {};
    }
    // A new turn: its own facts, its own clock, and the last turn's chips go.
    // The status bar's errors so far are not the turn's.
    self.turn_facts = .{ .log_errors_seen = log_buffer.errorCount() };
    self.turn_started_ms = std.Io.Timestamp.now(self.session.io, .awake).toMilliseconds();
    self.suggestions = .{};
    tip_line.noteStart(self);
    self.news_card = .none;
    self.busy = true;
    self.stick_to_bottom = true;
    self.scroll.answer = null;
    self.saveChat();
    return true;
}

/// What the script view's buttons can do right now.
pub fn scriptAvailability(self: *ChatPane) script_sheet_mod.Availability {
    return switch (self.mode) {
        .demo => .{ .fix = true, .explain = true },
        .live => |agent| .{
            .fix = agent.isRunning(),
            .explain = agent.isRunning() and agent.capabilities().read_only_turns,
        },
    };
}

/// What the demo answers an Explain with: the shape of the real answer,
/// and the fact that nothing was sent.
pub const demo_explain_reply = "(demo) The line marked in red asked for something that is not there, so the game stopped running this script and kept everything else going. In the live pane the agent answers here in two sentences, in a turn that is not allowed to change anything.";

/// View script, and the script view's buttons.
pub fn applyScript(self: *ChatPane, followup: Followup) !void {
    switch (followup) {
        .view_script => |index| self.openScriptSheet(index, true),
        .script_action => |action| {
            const sheet = if (self.script_sheet) |*value| value else return;
            switch (action) {
                .none => {},
                .close => self.closeScriptSheet(),
                .select => {
                    const selection = self.selection orelse return;
                    selection.set(sheet.entity);
                    try self.convo.appendSystemFmt("Selected {s} · {d}", .{ sheet.entity_name, sheet.entity });
                },
                .fix => switch (self.mode) {
                    .live => self.sendTurn(sheet.prompt),
                    .demo => try self.convo.appendSystem("fix it: the live pane sends the failure to the agent as a turn"),
                },
                .explain => {
                    const prompt = try sheet.explainPrompt(self.allocator);
                    defer self.allocator.free(prompt);
                    var location_buffer: [320]u8 = undefined;
                    var shown_buffer: [360]u8 = undefined;
                    const shown = std.fmt.bufPrint(&shown_buffer, "Explain {s}", .{sheet.location(&location_buffer)}) catch "Explain this error";
                    switch (self.mode) {
                        .live => self.sendTurnAs(shown, prompt, .read_only),
                        .demo => {
                            try self.convo.appendUser(shown);
                            try self.convo.appendAssistant(demo_explain_reply);
                        },
                    }
                },
            }
        },
        else => {},
    }
}

/// **Stop**: the turn ends, and with it what Blender was still making and the
/// calls that wait for a history to begin.
pub fn interrupt(self: *ChatPane) void {
    const agent = switch (self.mode) {
        .live => |agent| agent,
        .demo => return,
    };
    self.session.stopAgentsWork();
    // The agent had ended its turn already: Blender was all there was to stop.
    if (self.turn_end.waits()) return;
    agent.interrupt() catch |err| log.warn("interrupt failed: {s}", .{@errorName(err)});
}

/// `text` with the context block in front when there is any: the selected
/// entity, the last screenshot, the most recent engine errors, and one
/// section per `@` mention in `text` (`mentions.resolveMentions`).
/// Caller frees.
/// **What a turn's context says about the play state**: stopped in
/// three words; while the game plays (or is paused), that the agent's
/// component edits also reach the saved scene and that it must not stop
/// the game to make a change stick.
pub fn playStateLine(state: ops_api.PlayState) []const u8 {
    return switch (state) {
        .stopped => "the game is stopped",
        .playing => "the game is playing: your set_component, remove_component and rename edits also reach the saved scene, so they stay after Stop; do not stop the game to make a change stick (spawn and destroy change only the running game)",
        .paused => "the game is paused: your set_component, remove_component and rename edits also reach the saved scene, so they stay after Stop; do not stop the game to make a change stick (spawn and destroy change only the running game)",
    };
}

pub fn withContext(self: *ChatPane, text: []const u8) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(self.allocator);
    errdefer out.deinit();
    var any = false;
    if (self.selected_entity) |name| {
        try out.writer.print("Context: selected entity: {s}\n", .{name});
        any = true;
    }
    // **The play state, every turn** (the clean-account live gate,
    // 2026-09-27): asked "make it blue" while the ball bounced, the agent
    // set it blue and then called `stop` itself, "anything changed during
    // play is lost on Stop" — false since its component edits while
    // playing also reach the scene Stop restores. So it is told, where it
    // reads it on every turn.
    try out.writer.print("{s}{s}\n", .{ if (any) "" else "Context: ", playStateLine(self.session.play_state) });
    any = true;
    // Where the project stands: the checkpoint the tree is in, and whether
    // the person has rolled back to it. Without this line "put that back"
    // and "undo that" have no referent (docs/HISTORY.md → "In the editor").
    if (!self.history.isEmpty()) {
        var line_buffer: [220]u8 = undefined;
        var line_writer = std.Io.Writer.fixed(&line_buffer);
        history_cards.writeContextLine(&line_writer, &self.history) catch {};
        const line = line_writer.buffered();
        if (line.len > 0) {
            try out.writer.print("{s}{s}", .{ if (any) "" else "Context: ", line });
            any = true;
        }
    }
    // **Tripo jobs that came to rest** (D44 → 3; docs/ASSETS.md → "Tripo"):
    // their steps ran in the background, on the chat's Tripo card, so the
    // agent hears once, here, what finished, failed or was cancelled.
    if (try self.session.tripo_jobs.writeNews(&out.writer, "")) any = true;
    if (self.direct_edits) |edits| {
        if (edits.count() > 0) {
            // Named as ANSWER MATERIAL, not as background. "the human just
            // did this" read as scene-setting: asked "what did I just do?"
            // the agent went and looked — six tool calls, 13 turns and
            // $0.88 for an answer that was already in the prompt (measured
            // 2026-09-04; the same question off an explicit list cost one
            // turn and $0.39).
            try out.writer.print("{s}the human's own edits, newest first — ANSWER \"what did I just do\" FROM THIS LIST; reach for a tool only to CHANGE something:\n", .{if (any) "" else "Context: "});
            var index: usize = 0;
            while (edits.get(index)) |caption| : (index += 1) {
                try out.writer.print("- {s}\n", .{caption});
            }
            any = true;
        }
    }
    if (self.last_screenshot) |path| {
        try out.writer.print("{s}last screenshot: {s}\n", .{ if (any) "" else "Context: ", path });
        any = true;
    }
    {
        var mention_section: std.Io.Writer.Allocating = .init(self.allocator);
        defer mention_section.deinit();
        _ = mentions.resolveMentions(self.allocator, self.session, text, &mention_section.writer) catch |err| {
            log.warn("mentions not resolved: {s}", .{@errorName(err)});
        };
        const rendered = mention_section.written();
        if (rendered.len > 0) {
            try out.writer.writeAll(if (any) "" else "Context: ");
            try out.writer.writeAll(rendered);
            any = true;
        }
    }
    // This run's errors only: what the
    // status strip counts, so an error a Play or a reload left behind is not
    // handed to the agent as if it were current.
    const log_mark = self.session.log_mark;
    if (log_buffer.errorsSince(log_mark) > 0) {
        var lines: [context_error_lines][]const u8 = undefined;
        var line_buffers: [context_error_lines][log_buffer.max_scope_len + log_buffer.max_line_len + 4]u8 = undefined;
        var count: usize = 0;
        const snapshot = log_buffer.lock();
        var index = snapshot.len();
        while (index > 0 and count < lines.len) {
            index -= 1;
            const entry = snapshot.get(index);
            if (entry.seq < log_mark.seq) break;
            if (entry.level != .err) continue;
            lines[count] = std.fmt.bufPrint(&line_buffers[count], "({s}) {s}", .{ entry.scopeName(), entry.slice() }) catch entry.slice();
            count += 1;
        }
        snapshot.unlock();
        if (count > 0) {
            try out.writer.print("{s}recent engine errors:\n", .{if (any) "" else "Context: "});
            var shown = count;
            while (shown > 0) {
                shown -= 1;
                try out.writer.print("- {s}\n", .{lines[shown]});
            }
            any = true;
        }
    }
    if (any) try out.writer.writeAll("\n");
    try out.writer.writeAll(text);
    return out.toOwnedSlice();
}
