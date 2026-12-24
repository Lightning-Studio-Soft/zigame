//! **Card clicks, applied after the list has been drawn**: the queue, the agent host's
//! followups (approvals, questions, the trust and plan cards, next-step chips, the model
//! picker) and the demo's.
//!
//! Methods of `ChatPane`, re-declared on it (`chat_pane.zig`), so `pane.name()` works as before.

const std = @import("std");
const dvui = @import("dvui");
const conversation = @import("conversation.zig");
const agent_session = @import("agent_session.zig");
const agent_api = @import("../agent/api.zig");
const ask_ops = @import("../ops/ask_ops.zig");
const turn_summary = @import("turn_summary.zig");
const trust_card = @import("trust_card.zig");
const Session = @import("../ops/ops.zig").Session;
const AgentSession = agent_session.AgentSession;
const log = @import("../util/log.zig").scoped(.chat);
const chat_pane = @import("chat_pane.zig");
const tip_line = @import("tip_line.zig");
const chat_turbo = @import("chat_turbo.zig");
const chat_model_picker = @import("chat_model_picker.zig");
const ChatPane = chat_pane.ChatPane;
const Followup = chat_pane.Followup;
const composer_bytes = chat_pane.composer_bytes;
const ownWords = ChatPane.ownWords;

/// True when a turn can be sent right now (the demo answers its own cards).
pub fn agentIsRunning(self: *ChatPane) bool {
    return switch (self.mode) {
        .demo => true,
        .live => |agent| agent.isRunning(),
    };
}

pub fn queue(self: *ChatPane, followup: Followup) void {
    if (self.followup_count == self.followups.len) return;
    self.followups[self.followup_count] = followup;
    self.followup_count += 1;
}

pub fn applyFollowups(self: *ChatPane) void {
    defer self.followup_count = 0;
    for (self.followups[0..self.followup_count]) |followup| {
        if (self.answerSlash(followup)) {
            self.stick_to_bottom = true;
            continue;
        }
        // A file or a picture opened from the chat: the pane's own, with or
        // without an agent behind it (`chat_documents.zig`).
        if (self.applyDocument(followup)) continue;
        // The trust card is the pane's with or without an agent behind it.
        if (followup == .trust) {
            self.answerTrust(followup.trust) catch |err| log.err("could not apply the trust answer: {s}", .{@errorName(err)});
            self.stick_to_bottom = true;
            continue;
        }
        switch (self.mode) {
            .live => |agent| self.applyLive(agent, followup) catch |err| log.err("could not apply the click: {s}", .{@errorName(err)}),
            .demo => self.applyDemo(followup) catch |err| log.err("could not append note: {s}", .{@errorName(err)}),
        }
        if (followup.movesToLiveEnd()) self.stick_to_bottom = true;
    }
}

/// **The trust card's answer** (`trust_card.answer`): remembered or not,
/// the Session trusted or not, the agent started either way; the card goes
/// and the chat says what was chosen.
pub fn answerTrust(self: *ChatPane, choice: trust_card.Choice) !void {
    const prompt = self.trust_prompt orelse return;
    const agent: ?*AgentSession = switch (self.mode) {
        .live => |live| live,
        .demo => null,
    };
    const note = trust_card.answer(prompt, choice, self.session, agent);
    // The project's own files count from here, its saved chat among them.
    if (choice == .trust) self.restoreChat();
    self.trust_prompt = null;
    prompt.destroy();
    self.announced = false;
    try self.convo.appendSystem(note);
}

/// Card clicks routed to the agent host, the session and the first-run sheet.
pub fn applyLive(self: *ChatPane, agent: *AgentSession, followup: Followup) !void {
    switch (followup) {
        .switch_provider => |provider| {
            if (self.isBusy() or provider == agent.provider) return;
            const turbo_was_on = agent.turboMode() != null;
            try agent.switchProvider(provider);
            self.announced = false;
            self.auth_error = false;
            self.setup_open = false;
            self.model = null;
            self.mcp_connected = false;
            // The strip's running total is per agent: a new one starts at 0.
            self.session_turns = 0;
            self.session_cost_usd = 0;
            self.session_tokens = 0;
            self.suggestions = .{};
            // Plan first is offered only where the new CLI has a plan step.
            if (!agent.capabilities().plan_turns) self.plan_first = false;
            if (turbo_was_on and agent.turboMode() == null) chat_turbo.sayLeftBehind(self, agent);
            try self.convo.appendSystemFmt("Using {s}. Each agent keeps its own conversation; both work on this project.", .{agent.capabilities().display_name});
            if (agent.available() and agent.trust != .pending) agent.spawn() catch |err| {
                try self.convo.appendSystemFmt("Could not start {s}: {s}. Use Restart agent to try again.", .{ agent.capabilities().display_name, @errorName(err) });
            };
        },
        .approval => |answer| {
            const approval = switch (self.convo.entries.items[answer.index]) {
                .approval => |*approval| approval,
                else => return,
            };
            const note = std.mem.trim(u8, std.mem.sliceTo(&approval.note, 0), " \t\r\n");
            const decision: agent_api.PermissionDecision = switch (answer.choice) {
                .allow_once => .{ .allow = .{} },
                .allow_always => .{ .allow = .{ .persist = true } },
                .deny => .{ .deny = .{ .message = if (note.len > 0) note else "The user denied this action." } },
                .none => return,
            };
            agent.answerPermission(approval.request_id, decision) catch |err| {
                try self.convo.appendSystemFmt("the answer did not reach the agent: {s}", .{@errorName(err)});
                return;
            };
            const verb: []const u8 = switch (answer.choice) {
                .allow_once => "Allowed once",
                .allow_always => "Always allowed in this project",
                else => "Denied",
            };
            const words = try approval.words(self.convo.arena.allocator());
            const text = if (note.len > 0 and answer.choice == .deny)
                try self.convo.ownFmt("{s} — {s} — \"{s}\"", .{ verb, words, note })
            else
                try self.convo.ownFmt("{s} — {s}", .{ verb, words });
            self.convo.replaceWithSystem(answer.index, text);
            if (answer.choice == .allow_always) try answerCoveredCards(self, agent);
        },
        .question => |index| {
            const question = switch (self.convo.entries.items[index]) {
                .question => |*question| question,
                else => return,
            };
            // The agent stopped waiting for this card: its answers are the
            // person's next message.
            if (question.expired) return self.sendLateAnswers(agent, index);
            const answers = try self.questionAnswersJson(question);
            defer self.allocator.free(answers);
            agent.answerQuestion(question.request_id, answers) catch |err| switch (err) {
                // ...and it stopped between the click and here.
                error.UnknownRequest => return self.sendLateAnswers(agent, index),
                else => {
                    try self.convo.appendSystemFmt("the answer did not reach the agent: {s}", .{@errorName(err)});
                    return;
                },
            };
            self.convo.replaceWithSystem(index, try answeredSummary(self, question));
        },
        .undo => |index| {
            if (self.latest_checkpoint != index) {
                try self.convo.appendSystem("only the latest checkpoint can be undone (git reverts the last commit)");
                return;
            }
            const result = self.session.undoLastCheckpoint(self.allocator) catch |err| {
                const reason: []const u8 = switch (err) {
                    error.NotAnAgentCheckpoint => "the last commit is not an agent checkpoint",
                    error.GitFailed => "git could not revert it (unsaved edits to the same files? see the log drawer)",
                    else => @errorName(err),
                };
                try self.convo.appendSystemFmt("undo failed: {s}", .{reason});
                return;
            };
            defer Session.freeUndoResult(self.allocator, result);
            tip_line.noteUndo(self);
            const subject = if (std.mem.startsWith(u8, result.subject, Session.checkpoint_prefix)) result.subject[Session.checkpoint_prefix.len..] else result.subject;
            self.convo.replaceWithSystem(index, try self.convo.ownFmt("Undone — \"{s}\" ({d} file{s} reverted, scene reloaded)", .{
                subject,
                result.files_changed,
                if (result.files_changed == 1) "" else "s",
            }));
            self.latest_checkpoint = null;
        },
        .play_changes => |answer| try self.applyPlayChanges(answer.index, answer.keep),
        .restart => {
            agent.restart() catch |err| {
                try self.convo.appendSystemFmt("the agent could not be restarted: {s}", .{@errorName(err)});
                return;
            };
            self.announced = false;
            self.auth_error = false;
            try self.convo.appendSystemFmt("restarting {s}…", .{agent.capabilities().display_name});
        },
        .copy_command => {
            // Signed out: the command is the CLI itself. Missing: the
            // install command for the provider we would use.
            dvui.clipboardTextSet(if (agent.available())
                (agent.discovery().executable orelse agent.discovery().install_hint)
            else
                agent.discovery().install_hint);
            try self.convo.appendSystem("copied to the clipboard");
        },
        .check_again => try self.checkAgain(agent),
        .blender_install => try self.startBlenderSetup(),
        .blender_check_again => {
            self.blender_card.refresh(self.session, self.allocator);
            try self.noteBlenderStatus();
        },
        .blender_close => self.blender_card.close(),
        .fix => |index| {
            const prompt = self.errorPrompt(index) orelse return;
            // `sendTurn` copies it into the conversation before the entries
            // can move; it also adds the context block and shows the turn.
            self.sendTurn(prompt);
        },
        .copy_error => |index| {
            const prompt = self.errorPrompt(index) orelse return;
            dvui.clipboardTextSet(prompt);
            try self.convo.appendSystem("copied to the clipboard");
        },
        .view_script, .script_action => try self.applyScript(followup),
        // Answered before the mode is asked (`applyFollowups`).
        .screenshot, .open_document, .document_action => {},
        .plan => |verdict| try self.answerPlan(agent, verdict.index, verdict.choice),
        .suggestion => |action| if (action == .check_again) {
            self.suggestions.remove(action);
            try self.checkAgain(agent);
        } else try self.runSuggestion(action),
        .agent_choice => |choice| try chat_model_picker.apply(self, agent, choice),
        // During a turn too: it is about the messages sent from now on.
        .toggle_plan_first => {
            self.plan_first = !self.plan_first and agent.capabilities().plan_turns;
            try self.convo.appendSystem(if (self.plan_first)
                "Plan first is on: the agent plans each message you send, and nothing changes until you approve the plan."
            else
                "Plan first is off: the next message is done straight away.");
        },
        .console_exited => |index| try self.consoleExited(agent, index),
        .console_send => |index| try self.sendConsoleCode(index),
        .console_open_link, .console_copy_link => try self.handOverLink(followup),
        // Answered before the mode is asked (`applyFollowups`).
        .trust => {},
        // The harness cards are Session operations, not agent ones; only
        // "Fix it" needs a live agent, and it goes through `sendTurn`.
        .test_fix => |where| {
            const prompt = self.testPrompt(where.card, where.row) orelse return;
            self.sendTurn(prompt);
        },
        .perf_fix => |index| {
            const card = self.convo.perfWarningAt(index) orelse return;
            self.sendTurn(card.prompt);
        },
        .test_select, .perf_select, .recording_attach, .recording_replay => try self.applyHarness(followup),
        // Every history action is a Session operation and the person's
        // own, never the agent's (docs/HISTORY.md → "Which capabilities
        // may be agent tools"), so they route the same way in both modes.
        .history_plan,
        .history_confirm,
        .history_save_version,
        .history_delete_version,
        .history_fork,
        .history_restore_aside,
        .history_compare,
        .history_make_main,
        .history_keep_both,
        .history_start,
        .history_undo,
        .history_redo,
        .history_open,
        => try self.applyHistory(followup),
    }
}

/// **Always allow answers the other cards it covers**.
/// Claude Code's subagent asks
/// about one tool several times at once — nine WebFetch cards in the
/// first-hour walk, 2026-12-05 — and a person who pressed Always allow on one
/// of them has said yes to the rest: each open card whose request is now
/// always allowed is answered and becomes the same quiet line. A card about
/// another tool, a question and a slash command's card wait as before.
fn answerCoveredCards(self: *ChatPane, agent: *AgentSession) !void {
    // By index: a failed answer appends a line, which may move the list.
    var index: usize = 0;
    while (index < self.convo.entries.items.len) : (index += 1) {
        const approval = switch (self.convo.entries.items[index]) {
            .approval => |approval| approval,
            else => continue,
        };
        if (approval.choice != .none or approval.request_id.len == 0) continue;
        if (!agent.alwaysAllowsAsked(approval.request_id)) continue;
        agent.answerPermission(approval.request_id, .{ .allow = .{} }) catch |err| {
            try self.convo.appendSystemFmt("the answer did not reach the agent: {s}", .{@errorName(err)});
            continue;
        };
        const words = try approval.words(self.convo.arena.allocator());
        self.convo.replaceWithSystem(index, try self.convo.ownFmt("Always allowed in this project — {s}", .{words}));
    }
}

/// **The line on a question card the agent stopped waiting on** (its
/// bridge's wait ended): the card stays answerable, and says where its answers
/// go.
pub const expired_question_note = "The agent stopped waiting. Your answers will be sent as your next message.";
/// What the chat says when a late card's answers wait for the running turn.
pub const late_answers_queued = "Your answers will be sent when this turn ends.";

/// ...and when they go at once.
pub const late_answers_sent = "Sent as your next message.";

/// **A late card's answers, waiting for the running turn to end**: the words
/// the chat shows as the person's message, and the text the agent is sent
/// (`ChatPane.late_answers`, each allocated with the pane's allocator).
pub const LateAnswer = struct {
    shown: []u8,
    text: []u8,
};

/// "Answered — Scope: One level — Art style: Toon; "warm"": what a question
/// card becomes once it is answered (in the conversation's arena).
fn answeredSummary(self: *ChatPane, question: *const conversation.QuestionEntry) ![]const u8 {
    var summary: std.Io.Writer.Allocating = .init(self.convo.arena.allocator());
    try summary.writer.writeAll("Answered");
    for (question.questions, 0..) |item, question_index| {
        try summary.writer.print(" — {s}: ", .{item.header});
        var any = false;
        for (item.options, 0..) |option, option_index| {
            if (option_index >= question.selections[question_index].chosen.len) break;
            if (!question.selections[question_index].chosen[option_index]) continue;
            if (any) try summary.writer.writeAll(", ");
            try summary.writer.writeAll(option.label);
            any = true;
        }
        const words = ownWords(question, question_index);
        if (words.len > 0) try summary.writer.print("{s}\"{s}\"", .{ if (any) "; " else "", words });
    }
    return summary.written();
}

/// **The words a late card's answers are sent in**: exactly what
/// `ask_person` answers with (`ask_ops.answerText`), built from the card —
/// each question's picks (without the recommendation mark) and its own words
/// — so the agent reads them the same whether its call was still waiting or
/// not. Caller frees.
pub fn lateAnswerText(allocator: std.mem.Allocator, question: *const conversation.QuestionEntry) ![]u8 {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const count = @min(question.questions.len, conversation.max_questions);
    const asked = try arena.alloc(ask_ops.Question, count);
    const answered = try arena.alloc(ask_ops.Answer, count);
    for (question.questions[0..count], asked, answered, 0..) |item, *one, *answer, index| {
        const options = try arena.alloc(ask_ops.Option, item.options.len);
        var chosen: std.ArrayList([]const u8) = .empty;
        for (item.options, options, 0..) |option, *copy, option_index| {
            const recommended = std.mem.endsWith(u8, option.label, ask_ops.recommended_suffix);
            const label = if (recommended) option.label[0 .. option.label.len - ask_ops.recommended_suffix.len] else option.label;
            copy.* = .{ .label = label, .description = option.description, .recommended = recommended };
            const selection = question.selections[index];
            if (option_index < selection.chosen.len and selection.chosen[option_index]) try chosen.append(arena, label);
        }
        one.* = .{ .question = item.question, .header = item.header, .options = options, .multi_select = item.multi_select };
        answer.* = .{ .chosen = chosen.items, .own_words = ownWords(question, index) };
    }
    return allocator.dupe(u8, try ask_ops.answerText(arena, asked, .{ .answered = answered }));
}

/// What the person's own bubble shows for `text` (a `lateAnswerText`): the
/// answers in the first person, without the rule line meant for the agent.
fn lateAnswerShown(allocator: std.mem.Allocator, text: []const u8) ![]u8 {
    const body = if (std.mem.startsWith(u8, text, ask_ops.answered_lead)) text[ask_ops.answered_lead.len..] else text;
    const end = std.mem.lastIndexOf(u8, body, "\n" ++ ask_ops.answered_rule) orelse body.len;
    return std.fmt.allocPrint(allocator, "My answers to your questions:{s}", .{body[0..end]});
}

/// **A card the agent stopped waiting on, answered**:
/// the answers become the person's next
/// message — a turn of its own, in the words `ask_person` answers with — sent
/// now when the agent is free, else when the running turn ends. Nothing the
/// person picked is lost: the card turns into its answered line saying which.
pub fn sendLateAnswers(self: *ChatPane, agent: *AgentSession, index: usize) !void {
    const question = switch (self.convo.entries.items[index]) {
        .question => |*question| question,
        else => return,
    };
    const answers = try self.questionAnswersJson(question);
    defer self.allocator.free(answers);
    // A style chosen here is chosen all the same (`chosen_style`).
    agent.keepAnswers(answers);
    const text = try lateAnswerText(self.allocator, question);
    errdefer self.allocator.free(text);
    const shown = try lateAnswerShown(self.allocator, text);
    errdefer self.allocator.free(shown);
    const summary = try answeredSummary(self, question);
    const now = lateAnswersCanGo(self, agent);
    const line = try self.convo.ownFmt("{s}. {s}", .{ summary, if (now) late_answers_sent else late_answers_queued });
    try self.late_answers.append(self.allocator, .{ .shown = shown, .text = text });
    self.convo.replaceWithSystem(index, line);
    flushLateAnswers(self, agent);
}

/// Whether a late card's answers can go out as a turn right now.
fn lateAnswersCanGo(self: *const ChatPane, agent: *AgentSession) bool {
    return !self.busy and self.trust_prompt == null and agent.isRunning();
}

/// **Send the oldest late answers** once the agent is free (after a turn's
/// result is folded, every frame): one message, one turn.
pub fn flushLateAnswers(self: *ChatPane, agent: *AgentSession) void {
    if (self.late_answers.items.len == 0 or !lateAnswersCanGo(self, agent)) return;
    const late = self.late_answers.orderedRemove(0);
    defer {
        self.allocator.free(late.shown);
        self.allocator.free(late.text);
    }
    self.sendTurnAs(late.shown, late.text, .normal);
}

/// **The cards the agent stopped waiting on** (`AgentSession.takeExpired`):
/// a question card stays answerable and says so in a line; an approval or a
/// plan card the person never answered becomes a line saying it was denied
/// for want of an answer — no card is left looking answerable when it is not.
pub fn pumpExpired(self: *ChatPane, agent: *AgentSession) void {
    const ids = agent.takeExpired(self.allocator) catch return;
    defer agent_session.freeExpired(self.allocator, ids);
    for (ids) |id| expireCard(self, id) catch |err| log.err("could not mark a card expired: {s}", .{@errorName(err)});
}

fn expireCard(self: *ChatPane, request_id: []const u8) !void {
    for (self.convo.entries.items, 0..) |*item, index| switch (item.*) {
        .question => |*question| if (std.mem.eql(u8, question.request_id, request_id)) {
            if (!question.submitted) question.expired = true;
            return;
        },
        .approval => |approval| if (std.mem.eql(u8, approval.request_id, request_id)) {
            if (approval.choice != .none) return;
            const words = try approval.words(self.convo.arena.allocator());
            self.convo.replaceWithSystem(index, try self.convo.ownFmt("Not answered in time — {s} was denied; the agent stopped waiting", .{words}));
            return;
        },
        .plan => |plan| if (std.mem.eql(u8, plan.request_id, request_id)) {
            if (plan.choice != .none) return;
            self.convo.replaceWithSystem(index, "Not answered in time — the agent stopped waiting for your verdict on its plan, and changed nothing. Say in the chat how to go on.");
            return;
        },
        else => {},
    };
}

/// What the agent reads when its plan is sent back.
pub const plan_rejected_message = "The person rejected this plan. Change nothing; stay in plan mode and ask what they want instead.";

pub const plan_edit_message = "The person wants to change this plan and will send their own version next. Change nothing and stop here.";

/// **A verdict on the plan card.** Approve opens the gate for the rest of
/// the turn (`AgentSession.approvePlan`); Reject and Edit keep it shut, and
/// Edit also puts the plan in the composer for the person to change and
/// send. The card becomes a note saying what was decided.
pub fn answerPlan(self: *ChatPane, agent: *AgentSession, index: usize, choice: conversation.PlanChoice) !void {
    if (index >= self.convo.entries.items.len) return;
    const plan = switch (self.convo.entries.items[index]) {
        .plan => |*value| value,
        else => return,
    };
    if (plan.request_id.len == 0) return;
    const outcome = switch (choice) {
        .none => return,
        .approve => agent.approvePlan(plan.request_id),
        .reject => agent.rejectPlan(plan.request_id, plan_rejected_message),
        .edit => agent.rejectPlan(plan.request_id, plan_edit_message),
    };
    outcome catch |err| {
        try self.convo.appendSystemFmt("the answer did not reach the agent ({s}); the plan's question had ended", .{@errorName(err)});
        return;
    };
    const note: []const u8 = switch (choice) {
        .approve => try self.convo.ownFmt("Plan approved — \"{s}\". The agent builds it now.", .{plan.title}),
        .reject => try self.convo.ownFmt("Plan rejected — \"{s}\". Nothing was changed.", .{plan.title}),
        .edit => try self.convo.ownFmt("Plan sent back — \"{s}\" is in the message box: change it and send.", .{plan.title}),
        .none => unreachable,
    };
    // The plan text is copied out before the card it lives in is replaced.
    if (choice == .edit) self.replaceComposer(plan.body);
    self.convo.replaceWithSystem(index, note);
}

/// **A next-step chip.** A free door runs at once through the same `/`
/// command path a person could type; "Fix the error" only fills the
/// composer. The chip used goes away; the others stay until the next turn
/// is sent (after "Play it", "Take a screenshot" is still the next step).
pub fn runSuggestion(self: *ChatPane, action: turn_summary.Action) !void {
    self.suggestions.remove(action);
    switch (action) {
        .play => self.runCommand(.play),
        .screenshot => self.runCommand(.screenshot),
        .run_tests => self.runTests(""),
        .undo => self.runCommand(.undo),
        .check => self.runCommand(.check),
        .fix_error => {
            var buffer: [composer_bytes]u8 = undefined;
            self.replaceComposer(turn_summary.fixPrompt(&buffer, &self.suggestion_facts));
        },
        .carry_on => self.replaceComposer(turn_summary.carry_on_prompt),
        .sign_in => {
            // The setup card's row: scrolled into view and armed on the
            // next frame (`drawProviderRow`), and the list stops following
            // the stream so it stays there.
            self.open_sign_in = true;
            self.stick_to_bottom = false;
        },
        // A live pane runs it as the card's own Check again (`applyLive`).
        .check_again => {},
    }
}

/// Put `text` in the composer in place of whatever was there, cut to fit
/// on a code point.
pub fn replaceComposer(self: *ChatPane, text: []const u8) void {
    var length = @min(text.len, self.composer_buffer.len - 1);
    while (length > 0 and length < text.len and (text[length] & 0xC0) == 0x80) length -= 1;
    @memcpy(self.composer_buffer[0..length], text[0..length]);
    @memset(self.composer_buffer[length..], 0);
}

/// The prompt of the error card at `index` — what "Fix it" sends and "Copy"
/// copies. Null when the entry is not an error card (or has no prompt).
pub fn errorPrompt(self: *ChatPane, index: usize) ?[]const u8 {
    if (index >= self.convo.entries.items.len) return null;
    const entry = switch (self.convo.entries.items[index]) {
        .err => |*err| err,
        else => return null,
    };
    return if (entry.prompt.len > 0) entry.prompt else null;
}

/// The demo turns card clicks into system notes (Copy really copies).
pub fn applyDemo(self: *ChatPane, followup: Followup) !void {
    if (followup == .copy_error) {
        const prompt = self.errorPrompt(followup.copy_error) orelse return;
        dvui.clipboardTextSet(prompt);
        try self.convo.appendSystem("copied to the clipboard");
        return;
    }
    // Keep/Discard is a session operation, not an agent one: it works the
    // same with no agent behind the pane, which is how it is exercised
    // without spending a turn.
    if (followup == .play_changes) {
        return self.applyPlayChanges(followup.play_changes.index, followup.play_changes.keep);
    }
    // The harness cards run against the Session too, so `/test`, `/events`,
    // Attach to chat and Replay all work with no agent behind the pane.
    // So does the whole history: a rollback is a person's action on their
    // own project, and it must work with no agent at all.
    switch (followup) {
        .test_select, .perf_select, .recording_attach, .recording_replay => return self.applyHarness(followup),
        .view_script, .script_action => return self.applyScript(followup),
        .history_plan,
        .history_confirm,
        .history_save_version,
        .history_delete_version,
        .history_fork,
        .history_restore_aside,
        .history_compare,
        .history_make_main,
        .history_keep_both,
        .history_start,
        .history_undo,
        .history_redo,
        .history_open,
        => return self.applyHistory(followup),
        // The next steps are Session doors (or the composer): no agent.
        .suggestion => |action| return self.runSuggestion(action),
        else => {},
    }
    const note: []const u8 = switch (followup) {
        .approval => |answer| switch (answer.choice) {
            .allow_once => "approval: allowed once (demo)",
            .allow_always => "approval: always allow (demo; the live pane remembers it for this project)",
            .deny => "approval: denied (demo)",
            .none => return,
        },
        .plan => |verdict| switch (verdict.choice) {
            .approve => "plan approved",
            .edit => "plan: edit requested",
            .reject => "plan rejected",
            .none => return,
        },
        .question => "answer recorded (demo)",
        .fix, .test_fix, .perf_fix => "fix it: the live pane sends the failure to the agent as a turn",
        .undo => "undo: the live pane reverts the turn and hot-reloads",
        .screenshot,
        .open_document,
        .document_action,
        .copy_error,
        .view_script,
        .script_action,
        .switch_provider,
        .suggestion,
        .agent_choice,
        .toggle_plan_first,
        .restart,
        .copy_command,
        .check_again,
        .blender_install,
        .blender_check_again,
        .blender_close,
        .console_exited,
        .console_send,
        .console_open_link,
        .console_copy_link,
        .play_changes,
        .test_select,
        .perf_select,
        .recording_attach,
        .recording_replay,
        .history_plan,
        .history_confirm,
        .history_save_version,
        .history_delete_version,
        .history_fork,
        .history_restore_aside,
        .history_compare,
        .history_make_main,
        .history_keep_both,
        .history_start,
        .history_undo,
        .history_redo,
        .history_open,
        .trust,
        => return,
    };
    try self.convo.appendSystem(note);
}
