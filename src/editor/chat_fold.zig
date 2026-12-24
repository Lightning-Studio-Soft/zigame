//! **Agent events, folded into the conversation**: `fold` maps every `api.Event` to an entry
//! (the module header of `chat_pane.zig` lists the mapping), and the turn's end — its
//! checkpoint, caption, next steps and plan card — plus the tool summaries and the
//! question card's answers.
//!
//! Methods of `ChatPane`, re-declared on it (`chat_pane.zig`), so `pane.name()` works as before.

const std = @import("std");
const ds = @import("dvui_ds");
const conversation = @import("conversation.zig");
const agent_session = @import("agent_session.zig");
const setup_trouble = @import("../agent/setup_trouble.zig");
const agent_api = @import("../agent/api.zig");
const log_buffer = @import("../ops/log_buffer.zig");
const ask_ops = @import("../ops/ask_ops.zig");
const approval_text = @import("approval_text.zig");
const permissions = @import("../project/permissions.zig");
const turn_summary = @import("turn_summary.zig");
const blender_card_mod = @import("blender_card.zig");
const interrupted_text = @import("../agent/stream.zig").interrupted_text;
/// The same for a turn the editor's closing ended: the end of its row in the
/// chat, and its checkpoint's caption in Undo and History.
pub const closed_text = interrupted_text ++ ", the editor was closed";

/// Whether a turn's result says it was stopped rather than that it failed.
pub fn isInterrupted(text: []const u8) bool {
    return std.mem.eql(u8, text, interrupted_text) or std.mem.eql(u8, text, closed_text);
}
const checkpoint_summary = @import("checkpoint_summary.zig");
const Session = @import("../ops/ops.zig").Session;
const edit_trail_ops = @import("../ops/edit_trail_ops.zig");
const checkpoint_ops = @import("../ops/checkpoint_ops.zig");
const AgentSession = agent_session.AgentSession;
const Event = agent_api.Event;
const Stringify = std.json.Stringify;
const log = @import("../util/log.zig").scoped(.chat);
const chat_pane = @import("chat_pane.zig");
const tip_line = @import("tip_line.zig");
const chat_documents = @import("chat_documents.zig");
const chat_pictures = @import("chat_pictures.zig");
const chat_subagents = @import("chat_subagents.zig");
const ChatPane = chat_pane.ChatPane;
const summary_max_len = chat_pane.summary_max_len;
const tool_summary_max_len = chat_pane.tool_summary_max_len;
const tool_result_max_len = chat_pane.tool_result_max_len;
const default_engine_tool_prefix = chat_pane.default_engine_tool_prefix;
const default_provider_name = chat_pane.default_provider_name;
const splitPlan = chat_pane.splitPlan;
const stringField = chat_pane.stringField;
const displayToolName = chat_pane.displayToolName;
const clipLine = chat_pane.clipLine;
const clipBytes = chat_pane.clipBytes;

/// The chat's line when a saved conversation could not be gone on with.
const resumed_fresh_note = "the saved session could not be resumed; started a fresh one";

/// **A turn the CLI starts itself** (a subagent or a command it left running
/// ended, `Capabilities.starts_own_turns`): the person sent nothing, so its
/// first words or call are what says that a turn runs: Stop instead of Send,
/// no suggestions, no restart under it.
fn noteOwnTurn(self: *ChatPane, agent: *AgentSession, event: Event) void {
    if (self.busy or !agent.capabilities().starts_own_turns) return;
    switch (event) {
        .text_delta, .tool_use => {},
        .assistant_text => |text| if (text.len == 0) return,
        else => return,
    }
    self.turn_facts = .{ .log_errors_seen = log_buffer.errorCount() };
    self.turn_started_ms = std.Io.Timestamp.now(self.session.io, .awake).toMilliseconds();
    self.suggestions = .{};
    self.busy = true;
}

pub fn fold(self: *ChatPane, agent: *AgentSession, event: Event) !void {
    // A subagent's news, calls and answers fold under its Agent call.
    if (try chat_subagents.fold(self, agent, event)) return;
    noteOwnTurn(self, agent, event);
    switch (event) {
        .init => |info| {
            // A start-up line that names no model (Claude Code's answer
            // before its `system/init`, a resumed session) keeps the name.
            if (info.model.len > 0 and (self.model == null or !std.mem.eql(u8, self.model.?, info.model)))
                self.model = try self.convo.own(info.model);
            self.mcp_connected = info.mcp_connected;
            // Not under the card that says what it still needs: it starts anew after that.
            if (!self.announced and !self.setupNeeded()) {
                self.announced = true;
                // A provider that does not report MCP health (Codex, Google's
                // two) must not be shown as if it had confirmed the connection.
                const caps = agent.capabilities();
                const mcp: []const u8 = if (!caps.reports_mcp_status)
                    "configured"
                else if (info.mcp_connected) "connected" else "not connected";
                if (info.tool_count > 0) {
                    try self.convo.appendSystemFmt("{s} · MCP {s} · {d} tools", .{
                        caps.display_name, mcp, info.tool_count,
                    });
                } else {
                    try self.convo.appendSystemFmt("{s} · MCP {s}", .{
                        caps.display_name, mcp,
                    });
                }
            }
            if (agent.takeResumeFallback()) try self.convo.appendSystem(resumed_fresh_note);
        },
        .text_delta => |delta| {
            const index = self.streaming_index orelse blk: {
                const index = try self.convo.appendAssistantLive();
                self.streaming_index = index;
                break :blk index;
            };
            try self.convo.appendAssistantDelta(index, delta);
        },
        .assistant_text => |text| {
            if (self.streaming_index) |index| {
                try self.convo.finishAssistant(index, text);
                self.streaming_index = null;
            } else if (text.len > 0) {
                try self.convo.appendAssistantOwned(text);
            }
        },
        .tool_use => |use| {
            // The agent acts until this tool answers: a file it writes in that
            // time is its own, never the person's (docs/HISTORY.md → "The edit
            // trail"). The CLI's own Write and Bash reach no MCP call.
            beginToolWindow(self, use.id, use.name, use.input_json);
            try self.closeStream();
            self.turn_facts.noteToolUse(displayToolName(self.toolPrefix(), use.name), use.input_json);
            try self.convo.append(.{ .tool = .{
                .name = try self.convo.own(displayToolName(self.toolPrefix(), use.name)),
                .raw_name = try self.convo.own(use.name),
                .id = try self.convo.own(use.id),
                .summary = try self.toolSummary(use.name, use.input_json),
                .status = .running,
                .details = try self.toolDetails(use.name, use.input_json),
                .path = chat_documents.toolPath(self, use.input_json),
            } });
            // A lane subagent's `Agent` call is its group from now on.
            try chat_subagents.onAgentCall(self, agent, use.id, use.name, use.input_json);
        },
        .tool_result => |result| {
            self.session.edit_trail.agentEnd(toolWindowKey(result.tool_use_id), edit_trail_ops.nowMs(self.session.io));
            const tool = self.convo.toolById(result.tool_use_id) orelse return;
            tool.status = if (result.is_error) .failed else .ok;
            self.turn_facts.noteToolResult(tool.name, result.content, result.is_error, log_buffer.errorCount());
            tip_line.noteTool(self, tool.name, result.content, result.is_error);
            // A Blender tool refused for want of Blender: the person's
            // card comes up, since only they can set it up.
            if (result.is_error and blender_card_mod.mentionsMissingBlender(result.content) and !self.blender_card.open) self.openBlenderCard();
            const content = std.mem.trim(u8, result.content, " \t\r\n");
            if (content.len > 0) {
                const shown = clipBytes(content, tool_result_max_len);
                tool.details = try self.convo.ownFmt("{s}\n\n— result{s} —\n{s}", .{
                    tool.details,
                    if (result.is_error) " (error)" else "",
                    try self.convo.ownDrawable(shown),
                });
            }
            if (!result.is_error) {
                // An engine result naming a project file (a screenshot's PNG)
                // links to it as a Write's card does.
                if (tool.path.len == 0) tool.path = chat_documents.resultPath(self, result.content);
                self.noteToolResult(tool.raw_name, result.content);
            }
            // The pictures the result carried, as cards the person can open:
            // several are a strip (`chat_pictures.zig`). Last: appending moves
            // the entries `tool` points into.
            const caption = if (tool.path.len > 0) tool.path else tool.name;
            if (result.image.len > 0) {
                chat_pictures.noteResult(self, caption, result.image_caption, result.content, result.image);
                for (result.more_images) |more| chat_pictures.noteResult(self, caption, more.caption, "", more.image);
            } else if (!result.is_error) {
                // Codex's MCP results arrive as text: the saved files instead.
                if (tool.path.len > 0 and self.isEngineTool(tool.raw_name, "screenshot")) {
                    chat_documents.notePictureFile(self, caption, chat_pictures.label(self, caption, "", result.content), tool.path);
                } else if (self.isEngineTool(tool.raw_name, "play_look")) {
                    chat_pictures.noteNamedFiles(self, result.content);
                }
            }
        },
        .permission_request => |request| {
            try self.closeStream();
            // A plan turn's request to leave plan mode is the PLAN CARD,
            // not an approval: its body is the plan the person reads.
            if (std.mem.eql(u8, request.tool_name, agent_api.plan_tool_name)) {
                try self.appendPlanCard(request.id, request.input_json);
                return;
            }
            var asked = try approvalText(self, request.tool_name, request.input_json);
            if (try chat_subagents.laneOfApproval(self, agent, request.id)) |lane| {
                try chat_subagents.markLane(self, &asked, lane);
                try chat_subagents.noteAsking(self, request.id, lane);
            }
            asked.request_id = try self.convo.own(request.id);
            try self.convo.append(.{ .approval = asked });
        },
        .question => |question| {
            try self.closeStream();
            const questions = self.parseQuestions(question.questions_json) catch |err| {
                log.warn("AskUserQuestion payload not understood ({s}); denied", .{@errorName(err)});
                agent.answerPermission(question.id, .{ .deny = .{ .message = "the editor could not display the question" } }) catch {};
                try self.convo.appendSystem("the agent asked a question the editor could not display; it was denied");
                return;
            };
            try self.convo.append(.{ .question = .{
                .questions = questions,
                .words = try self.convo.wordBuffers(questions.len),
                .request_id = try self.convo.own(question.id),
                .questions_json = try self.convo.own(question.questions_json),
            } });
        },
        .result => |result| {
            // A turn that ended leaves no tool acting, answered or not.
            self.session.edit_trail.agentEndAll(edit_trail_ops.nowMs(self.session.io));
            try self.closeStream();
            self.busy = false;
            self.plan_turn = false;
            self.turn += 1;
            // The next turn says again what ran without asking.
            self.always_allowed_said_count = 0;
            const interrupted = isInterrupted(result.text);
            if (result.ok) {
                self.has_answered = true;
                // A turn that worked is signed in: no setup card, unless it is about another agent.
                if (self.agent_card.noteWorks(agent.provider)) self.rememberAnswered(agent.provider, true);
                if (!self.agent_card.isBeside(agent)) self.setup_open = false;
                self.auth_error = false;
            }
            if (!result.ok) {
                if (result.turn_limit) {
                    // A budget ran out, nothing failed: say which one and
                    // how to raise it; the checkpoint below keeps the work.
                    var note_buffer: [320]u8 = undefined;
                    try self.convo.appendSystemOwned(turnLimitNote(&note_buffer, agent.options.max_turns));
                } else if (agent_session.isAuthError(result.text)) {
                    self.noteSignInFailed(agent.provider);
                    try self.convo.appendSystemFmt("sign-in needed: {s}", .{result.text});
                } else {
                    try self.convo.appendSystemFmt("turn ended: {s}", .{result.text});
                }
                if (!interrupted and !result.turn_limit) self.turn_facts.noteFailedTurn(result.text);
            }
            // What the turn cost: this turn's own numbers, as the
            // provider reported them — and this window's running total.
            const caps = agent.capabilities();
            const cost: ?f64 = if (caps.reports_cost) result.turn_cost_usd else null;
            const tokens: ?u64 = if (result.usage) |usage| usage.total() else null;
            self.session_turns +|= 1;
            if (cost) |value| self.session_cost_usd += value;
            if (tokens) |value| self.session_tokens +|= value;
            var caption_buffer: [96]u8 = undefined;
            const duration_ms = if (result.duration_ms > 0) result.duration_ms else self.measuredTurnMs();
            tip_line.noteEnd(self, duration_ms);
            const caption = turn_summary.caption(&caption_buffer, .{
                .cost_usd = cost,
                .reports_cost = caps.reports_cost,
                .duration_ms = duration_ms,
                .tools = self.turn_facts.tools,
                .tokens = tokens,
            });
            const files_changed = try self.checkpointTurn(result.text, caption);
            self.offerNextSteps(files_changed, result.ok, interrupted, result.turn_limit);
            self.saveChat();
        },
        .thinking => |thinking| {
            // Reasoning is not the answer: a card of its own, collapsed.
            try self.closeStream();
            self.newest_thinking = try self.convo.upsertThinking(thinking.id, thinking.text);
        },
        .todo => |todo| {
            // One card per plan, updated where it first appeared: a new
            // plan closes the reply streaming above it, an update does not.
            if (self.convo.todoById(todo.id) == null) try self.closeStream();
            _ = try self.convo.upsertTodo(todo.id, todo.items);
        },
        .retry => |retry| try self.convo.appendSystemFmt("retrying the API call ({d}/{d}): {s}", .{ retry.attempt, retry.max_retries, retry.error_kind }),
        .stderr_line => |line| {
            log_buffer.pushScoped(.warn, agent_session.providerName(agent.provider), line);
            if (agent_session.isAuthError(line)) self.noteSignInFailed(agent.provider);
            // Until its first answer: then it knew everything it was asked.
            if (agent.status != .ready and setup_trouble.saysTooOld(line)) self.agent_too_old = true;
        },
        // A subagent's own news: folded above (`chat_subagents.zig`).
        .subagent => {},
        .exited => |exit| {
            try self.closeStream();
            // A turn the fresh session was sent again is still running.
            const resent = agent.resume_fallback and agent.resent_turns;
            // Nobody is left to use what Blender makes for it, or to hear an answer.
            if (!resent) self.session.stopAgentsWork();
            self.busy = self.busy and resent;
            self.plan_turn = self.plan_turn and resent;
            self.announced = false;
            if (agent.takeResumeFallback()) {
                try self.convo.appendSystem(resumed_fresh_note);
            } else if (exit.reason.len > 0) {
                // The adapter says what to do, which a number would not.
                try self.convo.appendSystemOwned(exit.reason);
                if (agent_session.isAuthError(exit.reason)) self.noteSignInFailed(agent.provider);
            } else if (self.agent_too_old) {
                self.agent_card.noteTooOld(self, agent, agent.provider);
            } else {
                try self.convo.appendSystemFmt("{s} ended by itself (code {d}). Restart agent, in the chat box, starts it again.", .{ agent.capabilities().display_name, exit.code });
            }
            self.agent_too_old = false;
        },
    }
}

/// **What the chat says when a turn stops at its step limit** (docs/):
/// which limit, that the
/// work is kept, and how to go on. `max_turns` is this run's cap
/// (`zigame editor --max-turns`, 40 for a `--say` run); null when the
/// CLI stopped at a limit of its own.
pub fn turnLimitNote(buffer: []u8, max_turns: ?u32) []const u8 {
    const fallback = "The turn stopped at its step limit before the agent said it was done.";
    if (max_turns) |steps| {
        return std.fmt.bufPrint(buffer, "The turn stopped at its step limit, {d} steps (--max-turns {d}), before the agent said it was done. What it built is in the checkpoint below; Carry on picks it up from there, and zigame editor --max-turns <more> raises the limit for a run.", .{ steps, steps }) catch fallback;
    }
    return std.fmt.bufPrint(buffer, "The turn stopped at the agent CLI's own step limit before it said it was done. What it built is in the checkpoint below; Carry on picks it up from there (zigame editor --max-turns <steps> sets the limit for a run).", .{}) catch fallback;
}

/// End the streaming assistant entry, if one is open.
pub fn closeStream(self: *ChatPane) !void {
    const index = self.streaming_index orelse return;
    self.streaming_index = null;
    try self.convo.finishAssistant(index, null);
}

/// The turn boundary: commit what the turn changed (the reply's first line is
/// the subject) and show the checkpoint row, or "no changes" — each with
/// the turn's cost `caption` under it. The row says what changed in words,
/// from where the turn started (`turn_base`) to the new commit — a
/// `summary_only` compare. Answers how
/// many files the turn changed. Public so a test can end a turn without a
/// CLI behind the pane.
pub fn checkpointTurn(self: *ChatPane, reply: []const u8, caption: []const u8) !u32 {
    const base = self.turn_base;
    self.turn_base = .{};
    const agent_files = self.turn_files_changed;
    self.turn_files_changed = 0;
    if (self.session.history_start.busy()) {
        try self.convo.appendSystemFmt("Turn {d} · no checkpoint: this project's history is still beginning. What the turn changed is in its first checkpoint or in the next one", .{self.turn});
        if (caption.len > 0) try self.convo.appendSystemOwned(caption);
        return agent_files;
    }
    const first = agent_session.firstLine(reply, summary_max_len);
    var fallback_buffer: [24]u8 = undefined;
    const summary = if (first.len > 0) first else std.fmt.bufPrint(&fallback_buffer, "turn {d}", .{self.turn}) catch "turn";
    // Closing, the scene is in its file already (`closing_question.zig`), and
    // the agent may have written that file since.
    const made = if (self.closing)
        checkpoint_ops.commitFiles(self.session, self.allocator, .{ .summary = summary }, "")
    else
        self.session.ops().checkpoint(self.allocator, .{ .summary = summary });
    const result = made catch |err| {
        try self.convo.appendSystemFmt("checkpoint failed: {s} (see the log drawer)", .{@errorName(err)});
        if (caption.len > 0) try self.convo.appendSystemOwned(caption);
        return agent_files;
    };
    defer Session.freeCheckpointResult(self.allocator, result);
    const total = result.files_changed + agent_files;
    if (total == 0) {
        try self.convo.appendSystemFmt("Turn {d} · no changes", .{self.turn});
        // The quiet caption, the row under the boundary it belongs to.
        if (caption.len > 0) try self.convo.appendSystemOwned(caption);
        return 0;
    }
    // The agent's own checkpoints may have committed everything, leaving
    // this one empty: the turn then ends at the HEAD the strip holds.
    const commit = if (result.commit.len > 0) result.commit else self.history.head;
    self.latest_checkpoint = self.convo.count();
    try self.convo.append(.{ .checkpoint = .{
        .label = try self.convo.ownFmt("Turn {d} · {d} file{s} changed", .{ self.turn, total, if (total == 1) "" else "s" }),
        .turn = self.turn,
        .files_changed = total,
        .changes = checkpoint_summary.compute(self.session.ops(), self.allocator, self.convo.arena.allocator(), base.slice(), commit),
    } });
    // The quiet caption as the row right under the boundary: its own row,
    // so the list's gap — on the grid — separates the two, not the
    // boundary's design-system margin.
    if (caption.len > 0) try self.convo.appendSystemOwned(caption);
    return total;
}

/// How long the turn in flight has run, by the editor's own clock — the
/// duration of a turn whose provider reports none.
pub fn measuredTurnMs(self: *const ChatPane) u64 {
    const started = self.turn_started_ms orelse return 0;
    const now = std.Io.Timestamp.now(self.session.io, .awake).toMilliseconds();
    return if (now > started) @intCast(now - started) else 0;
}

/// **The next steps** after a turn (`turn_summary.suggest`): from what the
/// turn did, never from another call to the agent.
pub fn offerNextSteps(self: *ChatPane, files_changed: u32, ok: bool, interrupted: bool, turn_limit: bool) void {
    self.suggestion_facts = self.turn_facts;
    self.suggestions = turn_summary.suggest(&self.suggestion_facts, .{
        .files_changed = files_changed,
        .ok = ok,
        .interrupted = interrupted,
        .has_tests = self.projectHasPlayTests(),
        .playing = self.session.play_state != .stopped,
        .can_undo = files_changed > 0 and self.latest_checkpoint != null,
        .auth_error = !ok and self.auth_error,
        .turn_limit = turn_limit,
        .new_log_errors = self.turn_facts.newLogErrors(log_buffer.errorCount()),
    });
    // The chips (and the Undo on the turn's row) are about the history as
    // it stands right after this turn's checkpoint.
    self.turn_revision = self.session.historyRevision();
}

/// Whether the project has `tests/*.lua` play tests (what `zigame test`
/// runs). One directory listing, once per turn.
pub fn projectHasPlayTests(self: *ChatPane) bool {
    const path = self.session.project.resolve(self.allocator, "tests") catch return false;
    defer self.allocator.free(path);
    var dir = std.Io.Dir.cwd().openDir(self.session.io, path, .{ .iterate = true }) catch return false;
    defer dir.close(self.session.io);
    var entries = dir.iterate();
    while (entries.next(self.session.io) catch return false) |entry| {
        if (entry.kind == .file and std.mem.endsWith(u8, entry.name, ".lua")) return true;
    }
    return false;
}

/// A plan turn's `ExitPlanMode` prompt as the plan card: the plan's own
/// heading as its title when it starts with one, the plan as its body.
pub fn appendPlanCard(self: *ChatPane, request_id: []const u8, input_json: []const u8) !void {
    var arena_state = std.heap.ArenaAllocator.init(self.allocator);
    defer arena_state.deinit();
    var plan_text: []const u8 = "";
    if (std.json.parseFromSliceLeaky(std.json.Value, arena_state.allocator(), input_json, .{})) |root| {
        if (root == .object) plan_text = stringField(root.object, "plan") orelse "";
    } else |_| {}
    const split = splitPlan(plan_text);
    try self.convo.append(.{ .plan = .{
        .title = try self.convo.own(split.title),
        .body = try self.convo.own(if (split.body.len > 0) split.body else "(the agent sent no plan text; ask it to write the plan out)"),
        .request_id = try self.convo.own(request_id),
    } });
    self.stick_to_bottom = true;
}

/// What the person's own checkpoint before a turn is called (`edit: ` and
/// this): the strip reads it as "Your edit · Your changes, saved before the
/// agent's turn".
pub const your_changes_caption = "Your changes, saved before the agent's turn";

/// **A turn starts from a committed tree** (docs/HISTORY.md -> "Your changes
/// before a turn"), called before the message goes to the CLI: changes no
/// checkpoint holds yet (a file edited in another editor, one dropped into
/// the folder) are committed first as the person's own checkpoint, `edit: `
/// and `your_changes_caption`, so the turn's checkpoint holds only what
/// changed while it ran and its Undo leaves them alone. A clean tree makes no
/// commit. Then remember where the turn starts (`checkpointTurn` summarizes
/// from here).
pub fn noteTurnStart(self: *ChatPane) void {
    self.turn_base = .from(self.history.head);
    const saved = self.session.ops().checkpoint(self.allocator, .{ .summary = your_changes_caption, .kind = .direct_edit }) catch |err| {
        log.warn("your changes before the turn were not checkpointed ({s}); the turn's checkpoint will hold them", .{@errorName(err)});
        return;
    };
    defer Session.freeCheckpointResult(self.allocator, saved);
    if (saved.commit.len == 0) return;
    self.turn_base = .from(saved.commit);
}

/// How the live provider prefixes the engine's MCP tools. Asked of the host
/// rather than assumed, so a second adapter cannot silently break the tool
/// cards or the screenshot/checkpoint bookkeeping below.
pub fn toolPrefix(self: *const ChatPane) []const u8 {
    return switch (self.mode) {
        .demo => default_engine_tool_prefix,
        .live => |agent| agent.capabilities().tool_name_prefix,
    };
}

/// The provider's display name for status lines and the setup card.
pub fn providerName(self: *const ChatPane) []const u8 {
    return switch (self.mode) {
        .demo => default_provider_name,
        .live => |agent| agent.capabilities().display_name,
    };
}

/// Engine tool results the pane learns from: the screenshot path (context for
/// the next turn) and the agent's own checkpoints (counted into the turn).
pub fn noteToolResult(self: *ChatPane, raw_name: []const u8, content: []const u8) void {
    const prefix = self.toolPrefix();
    if (!std.mem.startsWith(u8, raw_name, prefix)) return;
    const tool = raw_name[prefix.len..];
    if (!std.mem.eql(u8, tool, "screenshot") and !std.mem.eql(u8, tool, "checkpoint")) return;
    var arena_state = std.heap.ArenaAllocator.init(self.allocator);
    defer arena_state.deinit();
    const root = std.json.parseFromSliceLeaky(std.json.Value, arena_state.allocator(), chat_documents.resultText(content), .{}) catch return;
    if (root != .object) return;
    if (std.mem.eql(u8, tool, "screenshot")) {
        const path = root.object.get("path") orelse return;
        if (path == .string) self.noteScreenshot(path.string);
    } else {
        const files = root.object.get("files_changed") orelse return;
        if (files == .integer and files.integer > 0) self.turn_files_changed += @intCast(@min(files.integer, std.math.maxInt(u32)));
    }
}

/// The longest plain-words description an approval's title carries.
const approval_description_max_len = 48;

/// `text` without the run of full stops, question marks, exclamation marks,
/// ellipses ("…", whole) and spaces it ends with. Never a byte set for the
/// ellipsis: its bytes end other UTF-8 characters too.
fn trimEndPunctuation(text: []const u8) []const u8 {
    var words = text;
    while (true) {
        const before = words.len;
        words = std.mem.trimEnd(u8, words, " \t\r\n.?!");
        if (std.mem.endsWith(u8, words, "…")) words = words[0 .. words.len - "…".len];
        if (words.len == before) return words;
    }
}

/// **What an approval card says**:
/// "Allow {tool}?" over the WHOLE call, and for a shell command that
/// comes with the agent's own plain words (Claude Code's `description`),
/// "Allow Bash: {those words}?" over the command itself, so a newcomer reads
/// what it is for before the `sed | grep | cut` line (the first-hour walk,
/// 2026-12-05, where the words were clipped off the end). Nothing the agent
/// wrote is cut or can hide: the words are its own, the command is what runs
/// (Run 7, 2026-12-06; `approval_text.zig`).
pub fn approvalText(self: *ChatPane, raw_name: []const u8, input_json: []const u8) !conversation.Approval {
    var arena_state = std.heap.ArenaAllocator.init(self.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const name = try approval_text.visible(arena, displayToolName(self.toolPrefix(), raw_name), .one_line);
    const root: ?std.json.Value = std.json.parseFromSliceLeaky(std.json.Value, arena, input_json, .{}) catch null;
    const object: ?std.json.ObjectMap = if (root) |value| if (value == .object) value.object else null else null;
    var approval: conversation.Approval = .{ .title = "", .always = try alwaysWords(self, arena, raw_name) };

    // The game's network request in the agent's run says what it opens and
    // whose run it is, never a tool name (docs/NETWORKING.md -> "When the
    // agent's run asks"); the request itself is under it when the title could
    // not say all of it.
    if (object) |fields| if (std.mem.eql(u8, name, "allow_game_network")) game: {
        const request = fields.get("request") orelse break :game;
        if (request != .string) break :game;
        const words = try approval_text.visible(arena, std.mem.trim(u8, request.string, " \t\r\n"), .one_line);
        const what = if (std.mem.startsWith(u8, words, "join "))
            words
        else if (std.mem.eql(u8, words, "host 0"))
            "host a match on a free UDP port"
        else if (std.mem.startsWith(u8, words, "host "))
            try std.fmt.allocPrint(arena, "host a match on UDP port {s}", .{words["host ".len..]})
        else
            break :game;
        const short = try clipLine(arena, what, approval_description_max_len);
        approval.title = try self.convo.ownFmt("Allow the game to {s}?", .{short});
        approval.about = "The agent's test run: the game's own code asks to open the network";
        if (fields.count() > 1 or !std.mem.eql(u8, short, what)) approval.detail = try self.convo.own(try approval_text.request(arena, input_json, ""));
        approval.summary = approval.about;
        return approval;
    };

    // The agent's own words for a command. Whatever they end with goes, so the
    // title asks once. Codex words it as a question ("Make a folder outside the
    // sandbox?"), which read "…sandbox??" (`agent_parity_tests.zig`).
    const words: []const u8 = if (object) |fields| stringIn(fields, "description") else "";
    const command: []const u8 = if (object) |fields| stringIn(fields, "command") else "";
    const plain = try approval_text.visible(arena, trimEndPunctuation(std.mem.trim(u8, words, " \t\r\n")), .one_line);
    if (plain.len == 0 or command.len == 0) {
        approval.title = try self.convo.ownFmt("Allow {s}?", .{name});
        approval.detail = try self.convo.own(try approval_text.request(arena, input_json, ""));
        approval.summary = try self.convo.own(try approval_text.visible(arena, try self.toolSummary(raw_name, input_json), .one_line));
        return approval;
    }
    const short = try clipLine(arena, plain, approval_description_max_len);
    approval.title = try self.convo.ownFmt("Allow {s}: {s}?", .{ name, short });
    // Words the title had to clip are whole under the command.
    approval.detail = try self.convo.own(try approval_text.request(arena, input_json, if (std.mem.eql(u8, short, plain)) "description" else ""));
    approval.summary = try self.convo.own(try clipLine(arena, try approval_text.visible(arena, command, .one_line), tool_summary_max_len));
    return approval;
}

fn stringIn(fields: std.json.ObjectMap, key: []const u8) []const u8 {
    const value = fields.get(key) orelse return "";
    return if (value == .string) value.string else "";
}

/// **What Always allow on `raw_name`'s card would cover**: the tool, not the one
/// call, so the card says so; "" for a tool that is never
/// remembered.
fn alwaysWords(self: *ChatPane, arena: std.mem.Allocator, raw_name: []const u8) ![]const u8 {
    const key = permissions.toolKey(raw_name);
    if (!permissions.isRememberable(.{ .tool = key, .digest = 0 })) return "";
    if (std.mem.eql(u8, key, "allow_game_network")) return "every network request the game makes";
    return self.convo.ownFmt("every {s} call", .{try approval_text.visible(arena, displayToolName(self.toolPrefix(), raw_name), .one_line)});
}

/// A one-line summary of a tool call from its input: the fields a human
/// would look for first (command, path, name, …), else the compact JSON.
pub fn toolSummary(self: *ChatPane, raw_name: []const u8, input_json: []const u8) ![]const u8 {
    var arena_state = std.heap.ArenaAllocator.init(self.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const root = std.json.parseFromSliceLeaky(std.json.Value, arena, input_json, .{}) catch
        return self.convo.own(clipLine(arena, input_json, tool_summary_max_len) catch input_json);
    const object = switch (root) {
        .object => |object| object,
        else => return self.convo.own(try clipLine(arena, input_json, tool_summary_max_len)),
    };
    if (object.count() == 0) return "";
    // A question's row names its headers ("Plan · The fox"), and a list of
    // names is the names — never the JSON (the first-hour walk, 2026-12-05:
    // `ask_person {"questions":[{"header":"Plan",…` above the card).
    if (object.get("questions")) |questions| {
        if (try questionHeaders(arena, questions)) |headers| return self.convo.own(try clipLine(arena, headers, tool_summary_max_len));
    }
    // A `play_look`'s row names its moments.
    if (object.get("moments")) |moments| {
        if (try momentNames(arena, moments)) |names| return self.convo.own(try clipLine(arena, names, tool_summary_max_len));
    }
    const preferred = [_][]const u8{ "command", "file_path", "path", "notebook_path", "url", "pattern", "query", "name", "entity", "component", "summary", "description", "prompt", "frames", "max" };
    var out: std.Io.Writer.Allocating = .init(arena);
    var parts: usize = 0;
    for (preferred) |key| {
        if (parts == 2) break;
        const value = object.get(key) orelse continue;
        const text: []const u8 = switch (value) {
            .string => |string| string,
            .integer => |integer| try std.fmt.allocPrint(arena, "{d}", .{integer}),
            .float => |float| try std.fmt.allocPrint(arena, "{d}", .{float}),
            .bool => |flag| if (flag) "true" else "false",
            else => continue,
        };
        if (parts > 0) try out.writer.writeAll(" · ");
        if (std.mem.eql(u8, key, "entity")) try out.writer.writeAll("entity ");
        try out.writer.writeAll(text);
        parts += 1;
    }
    const summary = if (parts > 0) out.written() else (try stringList(arena, object)) orelse input_json;
    _ = raw_name;
    return self.convo.own(try clipLine(arena, summary, tool_summary_max_len));
}

/// "Plan · The fox": each question's header (its words when it has none),
/// or null when `questions` holds none.
fn questionHeaders(arena: std.mem.Allocator, questions: std.json.Value) !?[]const u8 {
    if (questions != .array) return null;
    var out: std.Io.Writer.Allocating = .init(arena);
    for (questions.array.items) |question| {
        if (question != .object) continue;
        const header = question.object.get("header") orelse question.object.get("question") orelse continue;
        if (header != .string or header.string.len == 0) continue;
        if (out.written().len > 0) try out.writer.writeAll(" · ");
        try out.writer.writeAll(header.string);
    }
    return if (out.written().len > 0) out.written() else null;
}

/// "the start · mid-jump": the moments that have a name, or "3 moments" when none has.
fn momentNames(arena: std.mem.Allocator, moments: std.json.Value) !?[]const u8 {
    if (moments != .array or moments.array.items.len == 0) return null;
    var out: std.Io.Writer.Allocating = .init(arena);
    for (moments.array.items) |moment| {
        if (moment != .object) continue;
        const name = moment.object.get("name") orelse continue;
        if (name != .string or name.string.len == 0) continue;
        if (out.written().len > 0) try out.writer.writeAll(" · ");
        try out.writer.writeAll(name.string);
    }
    if (out.written().len > 0) return out.written();
    const count = moments.array.items.len;
    return try std.fmt.allocPrint(arena, "{d} moment{s}", .{ count, if (count == 1) "" else "s" });
}

/// "A, B": the first field that is a list of strings, or null.
fn stringList(arena: std.mem.Allocator, object: std.json.ObjectMap) !?[]const u8 {
    for (object.values()) |value| {
        if (value != .array or value.array.items.len == 0) continue;
        var out: std.Io.Writer.Allocating = .init(arena);
        for (value.array.items) |item| {
            if (item != .string) break;
            if (out.written().len > 0) try out.writer.writeAll(", ");
            try out.writer.writeAll(item.string);
        } else return out.written();
    }
    return null;
}

/// Whether `raw_name` is the engine's own `tool` under the live provider's prefix.
pub fn isEngineTool(self: *const ChatPane, raw_name: []const u8, tool: []const u8) bool {
    const prefix = self.toolPrefix();
    return std.mem.startsWith(u8, raw_name, prefix) and std.mem.eql(u8, raw_name[prefix.len..], tool);
}

/// A tool card's details: a Write's or an Edit's text as the file will hold
/// it (the path, then the content, or what is replaced and with what) —
/// never the JSON-escaped string — and indented JSON for everything else.
/// Long text is cut (`tool_result_max_len`); the document sheet shows the
/// whole file.
pub fn toolDetails(self: *ChatPane, raw_name: []const u8, input_json: []const u8) ![]const u8 {
    const write = std.mem.eql(u8, raw_name, "Write");
    if (!write and !std.mem.eql(u8, raw_name, "Edit")) return self.prettyJson(input_json);
    var arena_state = std.heap.ArenaAllocator.init(self.allocator);
    defer arena_state.deinit();
    const root = std.json.parseFromSliceLeaky(std.json.Value, arena_state.allocator(), input_json, .{}) catch return self.prettyJson(input_json);
    if (root != .object) return self.prettyJson(input_json);
    const path = stringField(root.object, "file_path") orelse return self.prettyJson(input_json);
    if (write) {
        const content = stringField(root.object, "content") orelse return self.prettyJson(input_json);
        return self.convo.ownFmt("{s}\n\n{s}{s}", .{ path, try self.convo.ownDrawable(clipBytes(content, tool_result_max_len)), cutMark(content, tool_result_max_len) });
    }
    const half = tool_result_max_len / 2;
    const before = stringField(root.object, "old_string") orelse return self.prettyJson(input_json);
    const after = stringField(root.object, "new_string") orelse return self.prettyJson(input_json);
    return self.convo.ownFmt("{s}\n\n— before —\n{s}{s}\n\n— after —\n{s}{s}", .{
        path,
        try self.convo.ownDrawable(clipBytes(before, half)),
        cutMark(before, half),
        try self.convo.ownDrawable(clipBytes(after, half)),
        cutMark(after, half),
    });
}

/// "…" on a line of its own when `text` is longer than `max_len`.
fn cutMark(text: []const u8, max_len: usize) []const u8 {
    return if (text.len > max_len) "\n…" else "";
}

/// Indented JSON for a card's details (the raw text when it does not parse).
pub fn prettyJson(self: *ChatPane, json: []const u8) ![]const u8 {
    var arena_state = std.heap.ArenaAllocator.init(self.allocator);
    defer arena_state.deinit();
    const root = std.json.parseFromSliceLeaky(std.json.Value, arena_state.allocator(), json, .{}) catch return self.convo.ownDrawable(json);
    const pretty = try Stringify.valueAlloc(arena_state.allocator(), root, .{ .whitespace = .indent_2 });
    return self.convo.own(pretty);
}

/// The `questions` array of an AskUserQuestion prompt as card questions
/// (strings copied into the conversation's arena).
pub fn parseQuestions(self: *ChatPane, questions_json: []const u8) ![]const conversation.Question {
    var arena_state = std.heap.ArenaAllocator.init(self.allocator);
    defer arena_state.deinit();
    const root = try std.json.parseFromSliceLeaky(std.json.Value, arena_state.allocator(), questions_json, .{});
    if (root != .array) return error.InvalidJson;
    const arena = self.convo.arena.allocator();
    const count = @min(root.array.items.len, conversation.max_questions);
    if (count == 0) return error.InvalidJson;
    const questions = try arena.alloc(conversation.Question, count);
    for (root.array.items[0..count], questions) |item, *question| {
        if (item != .object) return error.InvalidJson;
        const object = item.object;
        const text = stringField(object, "question") orelse return error.InvalidJson;
        const options_value = object.get("options") orelse return error.InvalidJson;
        if (options_value != .array) return error.InvalidJson;
        const option_count = @min(options_value.array.items.len, (conversation.Selection{}).chosen.len);
        const options = try arena.alloc(ds.chat.QuestionOption, option_count);
        for (options_value.array.items[0..option_count], options) |option_value, *option| {
            if (option_value != .object) return error.InvalidJson;
            option.* = .{
                .label = try arena.dupe(u8, stringField(option_value.object, "label") orelse return error.InvalidJson),
                .description = try arena.dupe(u8, stringField(option_value.object, "description") orelse ""),
            };
        }
        const multi = if (object.get("multiSelect")) |flag| flag == .bool and flag.bool else false;
        question.* = .{
            .header = try arena.dupe(u8, stringField(object, "header") orelse "Question"),
            .question = try arena.dupe(u8, text),
            .options = options,
            .multi_select = multi,
        };
    }
    return questions;
}

/// `{"questions":<as received>,"answers":{"<question>":"<answer>"}}`, where
/// each question's answer is its picked labels (joined ", "), its own words,
/// or both — the labels, `ask_ops.own_words_joiner`, the words. Every
/// question has its own "Other…" (`ds.chat.questionCard`), so a question's
/// words are only ever ITS answer (until 2026-10-18 the card had one box,
/// under the last question, and its words rode with that one). Caller frees.
pub fn questionAnswersJson(self: *ChatPane, entry: *const conversation.QuestionEntry) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(self.allocator);
    errdefer out.deinit();
    var json: Stringify = .{ .writer = &out.writer };
    try json.beginObject();
    try json.objectField("questions");
    try json.print("{s}", .{entry.questions_json});
    try json.objectField("answers");
    try json.beginObject();
    for (entry.questions, 0..) |question, index| {
        try json.objectField(question.question);
        var labels: std.Io.Writer.Allocating = .init(self.allocator);
        defer labels.deinit();
        for (question.options, 0..) |option, option_index| {
            if (!entry.selections[index].chosen[option_index]) continue;
            if (labels.written().len > 0) try labels.writer.writeAll(", ");
            try labels.writer.writeAll(option.label);
        }
        const words = ownWords(entry, index);
        if (words.len > 0 and labels.written().len > 0) {
            try labels.writer.print("{s}{s}", .{ ask_ops.own_words_joiner, words });
        }
        try json.write(if (labels.written().len > 0) labels.written() else words);
    }
    try json.endObject();
    try json.endObject();
    return out.toOwnedSlice();
}

/// Question `index`'s own words: what its "Other…" field holds, trimmed — ""
/// while its Other is not chosen (whatever the field still holds).
pub fn ownWords(entry: *const conversation.QuestionEntry, index: usize) []const u8 {
    if (index >= entry.questions.len or index >= conversation.max_questions) return "";
    return ds.chat.questionOwnWords(entry.selections[index], entry.words[index]);
}

/// A test's door to `fold`: one agent event, applied as `pumpAgent`
/// applies them (a demo pane has no agent and ignores it).
pub fn foldEventForTest(self: *ChatPane, event: Event) !void {
    const agent = switch (self.mode) {
        .live => |agent| agent,
        .demo => return,
    };
    try self.fold(agent, event);
}

/// The edit trail's window for one of the CLI's tool calls, from its id:
/// never 0 and never the high bit, which the trail's own windows carry.
pub fn toolWindowKey(tool_use_id: []const u8) u64 {
    return (std.hash.Wyhash.hash(0x7a16, tool_use_id) & ~@as(u64, 1 << 63)) | 1;
}

/// The CLI's own tools that write only the one file their input names:
/// Claude Code's, and those of Gemini and Antigravity under the names their
/// adapters give them. Codex's `apply_patch` is not one: its start can name
/// fewer files than it writes.
const one_file_writers = [_][]const u8{ "Write", "Edit", "MultiEdit", "NotebookEdit" };

/// **The edit trail's window for one of the CLI's tool calls** (docs/HISTORY.md
/// → "The edit trail"): a tool that writes only the project file it names
/// covers that file alone (`EditTrail.agentBeginFile`); any other covers
/// every file.
pub fn beginToolWindow(self: *ChatPane, id: []const u8, raw_name: []const u8, input_json: []const u8) void {
    const trail = &self.session.edit_trail;
    const key = toolWindowKey(id);
    const now_ms = edit_trail_ops.nowMs(self.session.io);
    for (one_file_writers) |writer| {
        if (!std.mem.eql(u8, raw_name, writer)) continue;
        _ = trail.agentBeginFile(key, now_ms, chat_documents.toolPath(self, input_json));
        return;
    }
    _ = trail.agentBegin(key, now_ms);
}
