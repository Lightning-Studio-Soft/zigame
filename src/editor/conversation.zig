//! The chat pane's model: an ordered list of entries, one variant per message kind.
//!
//! Immediate-mode friendly: entries live in an `ArrayList` owned by the
//! conversation and are borrowed by the `ds.chat.*` widgets every frame; nothing is
//! allocated while drawing. Text that arrives at runtime (composer input, an agent
//! stream) is copied into the conversation's arena so the caller's buffer can be
//! reused; literal text is borrowed as is. A reply that streams in from the agent
//! host grows a per-entry buffer (`appendAssistantDelta`) until `finishAssistant`.
const std = @import("std");
const dvui = @import("dvui");
const ds = @import("dvui_ds");
const script_errors = @import("../scripting/errors.zig");
const World = @import("../ecs/world.zig").World;
const console_card = @import("console_card.zig");
const drawable_text = @import("drawable_text.zig");
const follow_scroll = @import("follow_scroll.zig");
const harness_cards = @import("harness_cards.zig");
const history_cards = @import("history_cards.zig");
const change_summary = @import("../history/change_summary.zig");
const ops_api = @import("../ops/api.zig");
const agent_api = @import("../agent/api.zig");

/// A script failure as the runtime recorded it (`src/scripting/errors.zig`).
pub const ScriptError = script_errors.ScriptError;
pub const Phase = script_errors.Phase;

/// A running (or finished) console command (Install / Sign in). Re-exported so callers need import only `conversation.zig`.
pub const ConsoleProcess = console_card.ConsoleProcess;

/// The harness cards, re-exported so
/// the pane needs import only this file: `/test`'s result, `/events`'s peek and
/// the card a finished overlay-bar recording leaves behind.
pub const TestRun = harness_cards.TestRun;
pub const TestFailure = harness_cards.Failure;
pub const EventsCard = harness_cards.EventsCard;
pub const Recording = harness_cards.Recording;
/// A sustained breach of the frame budget.
pub const PerfWarning = harness_cards.PerfWarning;
const perf = @import("../harness/perf.zig");

/// The history cards,
/// re-exported for the same reason: the pane imports this file.
/// `HistoryConfirm` is the one card that stands between a person and a call
/// that rewrites their working tree.
pub const HistoryConfirm = history_cards.Confirm;
pub const HistoryAction = history_cards.Action;
pub const ComparisonCard = history_cards.ComparisonCard;

pub const ToolStatus = ds.chat.ToolStatus;
pub const ApprovalChoice = ds.chat.ApprovalChoice;
pub const PlanChoice = ds.chat.PlanChoice;
pub const Question = ds.chat.Question;
pub const Selection = ds.chat.Selection;

/// Most questions an `AskUserQuestion` card carries.
pub const max_questions = 4;

/// How many bytes each question's own words hold: a short paragraph (a look
/// described, a level idea).
pub const own_words_bytes = 512;

/// Error cards drawn per play session before the rest collapse into one
/// "N more script errors" row.
pub const max_error_cards: u32 = 5;

/// One item in the message stream.
pub const Entry = union(enum) {
    user: User,
    assistant: Assistant,
    system: System,
    tool: Tool,
    approval: Approval,
    question: QuestionEntry,
    screenshot: Screenshot,
    plan: Plan,
    err: Error,
    checkpoint: Checkpoint,
    console: Console,
    play_changes: PlayChanges,
    /// `/test`'s answer: a count line and one row per failing case.
    test_run: TestRun,
    /// `/events`'s answer: the last events, compactly.
    events: EventsCard,
    /// A finished overlay-bar recording, with Attach to chat and Replay.
    recording: Recording,
    /// The confirmation a rollback, a "return to latest", a fork switch or an
    /// aside restore must pass through: what changes, what is **deleted**, what
    /// comes back, and the two choices the plan demands. No mutating history
    /// op is ever called without one.
    history_confirm: HistoryConfirm,
    /// `compare`'s answer: files added, removed and modified with their sizes,
    /// then per scene the entities and the fields that differ.
    comparison: ComparisonCard,
    /// The perf monitor's warning: the system over the budget, the entity
    /// behind it, Select and Fix it.
    perf_warning: PerfWarning,
    /// The agent's reasoning (Codex `reasoning` items), collapsed to its
    /// title until clicked.
    thinking: Thinking,
    /// The agent's plan as a checklist (Codex `todo_list`), one card updated
    /// in place however often the plan changes.
    todo: Todo,

    /// **Whether it waits for the person**: a card that asks and was not answered,
    /// or a program that runs for them (an install, a sign-in).
    pub fn waits(self: *const Entry) bool {
        return switch (self.*) {
            .approval => |*card| card.choice == .none,
            .question => |*card| !card.submitted,
            .plan => |*card| card.choice == .none,
            .play_changes => |*card| !card.answered,
            .history_confirm => |*card| !card.answered,
            .console => |*card| !card.handled_exit,
            .user, .assistant, .system, .tool, .screenshot, .err, .checkpoint, .test_run, .events, .recording, .comparison, .perf_warning, .thinking, .todo => false,
        };
    }
};

/// What the agent thought before it acted, apart from its answer.
pub const Thinking = struct {
    /// The provider's item id: another event with it replaces the text ("" when
    /// the provider gave none, and then every event is its own card).
    id: []const u8,
    /// The first line without its markdown emphasis — all a collapsed card shows.
    title: []const u8,
    /// The rest (or all of it when there is no rest), markdown, shown expanded.
    body: []const u8,
    /// Widget-owned expansion state (immediate mode); starts collapsed.
    expanded: bool = false,
};

/// One step of a plan (`agent.api.TodoItem`).
pub const TodoItem = agent_api.TodoItem;

/// The agent's plan.
pub const Todo = struct {
    /// The provider's item id, which every update of the plan repeats.
    id: []const u8,
    /// The latest whole list, in the arena.
    items: []const TodoItem,

    /// How many steps are done.
    pub fn doneCount(self: *const Todo) usize {
        var done: usize = 0;
        for (self.items) |item| {
            if (item.done) done += 1;
        }
        return done;
    }
};

/// A reasoning text's title: its first non-empty line with markdown heading
/// marks and emphasis stripped (`**Planning the change**` → `Planning the
/// change`). Borrows from `text`.
pub fn thinkingTitle(text: []const u8) []const u8 {
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r#*_`");
        if (line.len > 0) return line;
    }
    return "";
}

/// A reasoning text without its title line (trimmed), or the whole text when
/// the title is all there is. Borrows from `text`.
pub fn thinkingBody(text: []const u8) []const u8 {
    const trimmed = std.mem.trim(u8, text, " \t\r\n");
    const newline = std.mem.indexOfScalar(u8, trimmed, '\n') orelse return trimmed;
    const rest = std.mem.trim(u8, trimmed[newline + 1 ..], " \t\r\n");
    return if (rest.len > 0) rest else trimmed;
}

/// What the human typed.
pub const User = struct {
    text: []const u8,
};

/// Assistant text, possibly still arriving.
pub const Assistant = struct {
    /// The full text (grows only through `Conversation` helpers).
    text: []const u8,
    /// Bytes of `text` revealed so far; always a UTF-8 boundary.
    visible: usize,
    /// More text is expected (caret + stable height in the widget).
    streaming: bool,
    /// Owns `text` while a live reply streams in (`appendAssistantDelta`);
    /// null for borrowed or arena-owned text.
    buffer: ?std.ArrayList(u8) = null,

    /// The part to draw this frame.
    pub fn shown(self: *const Assistant) []const u8 {
        return self.text[0..self.visible];
    }

    /// Reveal one more code point. Returns false once everything is visible
    /// (and clears `streaming`).
    pub fn revealOne(self: *Assistant) bool {
        if (self.visible >= self.text.len) {
            self.streaming = false;
            return false;
        }
        const seq_len = std.unicode.utf8ByteSequenceLength(self.text[self.visible]) catch 1;
        self.visible = @min(self.text.len, self.visible + seq_len);
        if (self.visible >= self.text.len) self.streaming = false;
        return true;
    }

    /// Show everything at once.
    pub fn revealAll(self: *Assistant) void {
        self.visible = self.text.len;
        self.streaming = false;
    }
};

/// A muted status note ("session resumed").
pub const System = struct {
    text: []const u8,
    /// The pane's own answer to what the person asked (`/help trailer`): Markdown,
    /// and drawn like a reply.
    answer: bool = false,
    /// What they asked, as they would type it, shown over the answer ("": not shown).
    question: []const u8 = "",
};

/// One tool call.
pub const Tool = struct {
    name: []const u8,
    summary: []const u8,
    status: ToolStatus,
    /// Arguments / result, shown when expanded.
    details: []const u8 = "",
    /// Widget-owned expansion state lives here (immediate mode).
    expanded: bool = false,
    /// The provider's tool_use id, so the result finds its card ("" in the demo).
    id: []const u8 = "",
    /// The provider's raw tool name (`mcp__zigame__spawn`); `name` is the display form.
    raw_name: []const u8 = "",
    /// The project file the call names (a Write's, a Read's, a screenshot's),
    /// project-relative with `/` separators: the card's link to the document
    /// sheet. "" when it names none inside the project.
    path: []const u8 = "",
};

/// A permission prompt.
pub const Approval = struct {
    title: []const u8,
    /// A plain sentence under the title ("" for none): what a `/` command does.
    about: []const u8 = "",
    /// **Everything that was asked for**, as the card shows it: nothing in it is
    /// cut or can hide (`approval_text.request`).
    detail: []const u8 = "",
    /// The one line the card becomes once it is answered ("" for `detail`).
    summary: []const u8 = "",
    /// What Always allow would cover ("every Bash call"); "" says nothing.
    always: []const u8 = "",
    choice: ApprovalChoice = .none,
    /// "Tell it what you want instead" buffer.
    note: [256]u8 = @splat(0),
    /// The host's request id the answer goes back to ("" in the demo).
    request_id: []const u8 = "",
    /// Whether the driver was given the whole of it (`driver_chat.decide`).
    given_whole: bool = false,
    /// The rows `detail` is drawn in, at this many columns (`approval_card.zig`).
    rows: std.ArrayList(u32) = .empty,
    rows_columns: u32 = 0,
    scroll: dvui.ScrollInfo = .{},

    /// What the card asked, for the line it becomes: "Bash: Make a folder · mkdir fox".
    pub fn words(self: *const Approval, arena: std.mem.Allocator) ![]const u8 {
        const asked = if (std.mem.startsWith(u8, self.title, "Allow ")) self.title["Allow ".len..] else self.title;
        const what = std.mem.trimEnd(u8, asked, "?");
        const line = if (self.summary.len > 0) self.summary else self.detail;
        if (line.len == 0) return what;
        return std.fmt.allocPrint(arena, "{s} \u{b7} {s}", .{ what, line });
    }
};

/// An `AskUserQuestion` card.
pub const QuestionEntry = struct {
    questions: []const Question,
    selections: [max_questions]Selection = @splat(.{}),
    submitted: bool = false,
    /// Each question's own words: what its "Other…" field holds, one buffer
    /// per question (`own_words_bytes` each, in the conversation's arena —
    /// `Conversation.wordBuffers`). A question with an empty slice has no Other.
    words: [max_questions][]u8 = @splat(&.{}),
    /// The host's request id ("" in the demo).
    request_id: []const u8 = "",
    /// The questions exactly as the provider sent them; echoed back in the answer.
    questions_json: []const u8 = "[]",
    /// The agent stopped waiting for this card (the bridge's wait ended): it
    /// stays answerable, says so in a line, and its Submit is the person's
    /// next message.
    expired: bool = false,
};

/// A picture the agent saw: a frame it captured, a PNG it read.
pub const Screenshot = struct {
    caption: []const u8,
    /// The few words under it in a strip (`chat_pictures.label`): the moment or
    /// the frame it shows; "" when only its file's name says so.
    label: []const u8 = "",
    /// What the card shows: a thumbnail at most `chat_images.max_thumbnail_side`
    /// on its longer side (the demo's own pixels in the demo).
    image: ds.Source,
    /// The picture's file as the agent saw it (PNG bytes, in the arena),
    /// decoded again at its full size when the card is clicked; "" when there
    /// is none (the demo, a reopened project), and the sheet shows `image`.
    png: []const u8 = "",
    /// The thumbnail's name beside the saved chat (`chat_log.keepPicture`).
    kept: []const u8 = "",
};

/// The agent's plan awaiting a verdict.
pub const Plan = struct {
    title: []const u8,
    body: []const u8,
    choice: PlanChoice = .none,
    /// Whether the driver was given the whole of it (`driver_chat.decide`).
    given_whole: bool = false,
    /// The host's request id the verdict goes back to — a plan turn's
    /// `ExitPlanMode` prompt ("" in the demo).
    request_id: []const u8 = "",
};

/// An engine / build / script error.
pub const Error = struct {
    /// The failure itself, without the `path:line:` prefix `location` repeats.
    message: []const u8,
    /// The card's title: `scripts/coin.lua:12` (the line when the runtime knew
    /// one). Null on the grouped row, whose title is `message`.
    location: ?[]const u8,
    /// Where it happened in words: `on_update · Coin`.
    context: []const u8 = "",
    /// The expandable block: a Lua traceback, one line per failure behind a
    /// grouped row, or a replay run's verdict lines.
    details: []const u8 = "",
    /// What the fold is called. "Traceback" is right for a script failure and
    /// wrong for everything else, and a label that lies about its contents is
    /// worse than no fold.
    details_label: []const u8 = "Traceback",
    /// Widget-owned expansion state (immediate mode).
    expanded: bool = false,
    /// Exactly what "Fix it" sends and "Copy" puts on the clipboard.
    prompt: []const u8 = "",
    /// "Fix it" has been pressed for this card.
    fix_requested: bool = false,
    /// 0 on a normal card; on the collapsed row, the failures it stands for.
    grouped: u32 = 0,
    /// The script and entity a runtime failure came from, so the card can
    /// open the read-only script view on it.
    /// Null for a card that is not one script's failure.
    script: ?ScriptRef = null,
};

/// Where one script failure happened, as the card and the script view need it.
pub const ScriptRef = struct {
    path: []const u8,
    line: ?u32,
    entity: script_errors.Entity,
    /// "" when the entity carries no name.
    entity_name: []const u8,
};

/// "You changed 3 things while playing — Keep · Discard" (the plan,
/// "Keep what you tuned while playing"). Stop has already restored the world;
/// this is the offer to re-apply what the person tuned to the edit-mode scene
/// as one checkpoint. Styled like `Checkpoint` — a hairline row, not a bubble —
/// because it is the same kind of thing: a boundary with one decision on it.
pub const PlayChanges = struct {
    /// Distinct (entity, component, field) edits on offer.
    count: u32,
    /// Answered: the row is replaced by a system note, so it can never be
    /// applied twice.
    answered: bool = false,
};

/// A turn boundary with Undo.
pub const Checkpoint = struct {
    label: []const u8,
    /// The turn number the label names (0 in the demo).
    turn: u32 = 0,
    files_changed: u32 = 0,
    /// **What changed, in words**: the
    /// headline under the row and the list it opens. Its strings live in the
    /// conversation's arena; empty when the history could not say (no git, a
    /// first commit), and then the row is drawn as it always was.
    changes: change_summary.Summary = .{},
    /// The list under the headline is open (widget state, immediate mode).
    expanded: bool = false,
};

/// What a console card's command is for, so the pane can react once it exits
/// (Install re-runs discovery and offers Sign in;
/// Sign in runs the whoami probe) without this module knowing about agent
/// providers.
pub const ConsolePurpose = enum {
    install,
    sign_in,
    /// `zigame blender <dir> setup` from the Set up Blender card.
    blender_setup,
    generic,
};

/// A console command running (or finished) in a chat entry
/// (`console_card.ConsoleProcess`): a scrolling mono block with a Stop button.
pub const Console = struct {
    /// Heap-owned; stopped (if still running) and freed by
    /// `Conversation.releaseEntry`.
    process: *ConsoleProcess,
    purpose: ConsolePurpose = .generic,
    /// `agent_session.providerName(...)`, "" for a command that concerns no
    /// provider — a plain string so this module stays independent of `agent/`.
    provider_name: []const u8 = "",
    /// What the command is about when it is not a provider, so the note the
    /// exit produces can name it. "" for a command that is about nothing but
    /// itself.
    subject: []const u8 = "",
    /// The pane already queued its one follow-up for this card's exit
    /// (`ChatPane.applyLive`'s `.console_exited`), so it does not queue a
    /// second one every frame the card sits there finished.
    handled_exit: bool = false,
    /// Whether the output box still follows its newest line: until the person
    /// scrolls up in it, and again once they are back at its end.
    follow: follow_scroll.Follow = .{},
    /// A sign-in card's code field (`\0`-terminated, as every `ds.textInput`
    /// is): what the browser showed, sent to the child's stdin by Send.
    code: [256]u8 = @splat(0),
};

// ─── Script failures → error cards ──────────────────────────────────────────

/// The Lua callback a phase names (`on_update`), or the phase itself when it is
/// not a callback (`load`, `timer`, `event`).
pub fn phaseLabel(phase: Phase) []const u8 {
    return switch (phase) {
        .load => "load",
        .start => "on_start",
        .update => "on_update",
        .destroy => "on_destroy",
        .timer => "timer",
        .event => "event",
    };
}

/// `message` with the `path:` / `path:12:` prefix Lua repeats stripped off, so
/// the card does not say the location twice. Returns `message` unchanged when
/// it carries no such prefix (or when stripping would leave nothing).
pub fn stripLocationPrefix(message: []const u8, path: []const u8) []const u8 {
    if (path.len == 0 or !std.mem.startsWith(u8, message, path)) return message;
    const after_path = message[path.len..];
    if (after_path.len == 0 or after_path[0] != ':') return message;
    const rest = after_path[1..];
    var digits: usize = 0;
    while (digits < rest.len and std.ascii.isDigit(rest[digits])) digits += 1;
    const tail = if (digits == 0)
        rest
    else if (digits < rest.len and rest[digits] == ':')
        rest[digits + 1 ..]
    else
        return message;
    const trimmed = std.mem.trim(u8, tail, " \t\r\n");
    return if (trimmed.len > 0) trimmed else message;
}

/// What the agent is asked to fix, and what Copy puts on the clipboard.
const fix_prompt_head = "Fix this script error:\n```\n";
const fix_prompt_tail = "\n```\nRead the script, fix the cause, then play and check.";
const fix_all_prompt_head = "Fix these script errors:\n```\n";
const fix_all_prompt_tail = "\n```\nRead each script, fix the causes, then play and check.";

/// The message stream.
pub const Conversation = struct {
    allocator: std.mem.Allocator,
    entries: std.ArrayList(Entry),
    /// Owns runtime text (composer input, streamed replies).
    arena: std.heap.ArenaAllocator,
    /// Texture-cache keys (`dvui.ImageSource.hash`) whose backing pixel buffers
    /// were released or reset; invalidated inside the next `ChatPane.draw` frame
    /// so reused arena/heap addresses never show a previous picture.
    stale_textures: std.ArrayList(u64) = .empty,

    /// Empty conversation.
    pub fn init(allocator: std.mem.Allocator) Conversation {
        return .{
            .allocator = allocator,
            .entries = .empty,
            .arena = std.heap.ArenaAllocator.init(allocator),
        };
    }

    /// Free the entries and every owned string.
    pub fn deinit(self: *Conversation) void {
        for (self.entries.items) |*entry| self.releaseEntry(entry);
        self.entries.deinit(self.allocator);
        self.stale_textures.deinit(self.allocator);
        self.arena.deinit();
    }

    /// Record a freed pixel source so dvui drops its cached GPU texture before
    /// the next frame draws (safe to call outside a dvui frame).
    pub fn queueTextureInvalidation(self: *Conversation, source: dvui.ImageSource) void {
        self.stale_textures.append(self.allocator, source.hash()) catch {};
    }

    /// Invalidate every queued texture key inside an active dvui frame.
    pub fn flushStaleTextures(self: *Conversation) void {
        for (self.stale_textures.items) |key| dvui.textureInvalidateCache(key);
        self.stale_textures.clearRetainingCapacity();
    }

    fn releaseEntry(self: *Conversation, entry: *Entry) void {
        switch (entry.*) {
            .assistant => |*assistant| if (assistant.buffer) |*buffer| {
                buffer.deinit(self.allocator);
                assistant.buffer = null;
            },
            .console => |console| console.process.destroy(),
            .screenshot => |shot| switch (shot.image.kind) {
                .image => |source| self.queueTextureInvalidation(source),
                else => {},
            },
            else => {},
        }
    }

    /// Number of entries.
    pub fn count(self: *const Conversation) usize {
        return self.entries.items.len;
    }

    /// Remove every entry and free their owned strings, keeping the arena's
    /// capacity (the `/clear` command: any index into `entries` held by the
    /// caller — a streaming index, a checkpoint row — is invalid afterwards).
    pub fn clear(self: *Conversation) void {
        for (self.entries.items) |*entry| self.releaseEntry(entry);
        self.entries.clearRetainingCapacity();
        _ = self.arena.reset(.retain_capacity);
    }

    /// Add an entry whose text is borrowed (literals, or strings from `own`).
    pub fn append(self: *Conversation, entry: Entry) !void {
        try self.entries.append(self.allocator, entry);
    }

    /// Copy `text` into the conversation so the caller can reuse its buffer.
    pub fn own(self: *Conversation, text: []const u8) ![]const u8 {
        return self.arena.allocator().dupe(u8, text);
    }

    /// Fresh, zeroed own-words buffers for a question card's first `question_count`
    /// questions (`QuestionEntry.words`), in the conversation's arena.
    pub fn wordBuffers(self: *Conversation, question_count: usize) ![max_questions][]u8 {
        var buffers: [max_questions][]u8 = @splat(&.{});
        for (buffers[0..@min(question_count, max_questions)]) |*buffer| {
            buffer.* = try self.arena.allocator().alloc(u8, own_words_bytes);
            @memset(buffer.*, 0);
        }
        return buffers;
    }

    /// Format into the conversation's arena.
    pub fn ownFmt(self: *Conversation, comptime format: []const u8, format_args: anytype) ![]const u8 {
        return std.fmt.allocPrint(self.arena.allocator(), format, format_args);
    }

    /// Append a user message, copying the text.
    pub fn appendUser(self: *Conversation, text: []const u8) !void {
        const owned = try self.own(text);
        try self.append(.{ .user = .{ .text = owned } });
    }

    /// Append an assistant message that starts hidden and streams in; returns its index.
    pub fn appendAssistantStreaming(self: *Conversation, text: []const u8) !usize {
        try self.append(.{ .assistant = .{ .text = text, .visible = 0, .streaming = true } });
        return self.entries.items.len - 1;
    }

    /// Append a complete assistant message.
    pub fn appendAssistant(self: *Conversation, text: []const u8) !void {
        try self.append(.{ .assistant = .{ .text = text, .visible = text.len, .streaming = false } });
    }

    /// Append a complete assistant message, copying the text.
    pub fn appendAssistantOwned(self: *Conversation, text: []const u8) !void {
        try self.appendAssistant(try self.own(text));
    }

    /// Append an empty assistant message that a live stream fills through
    /// `appendAssistantDelta`; returns its index.
    pub fn appendAssistantLive(self: *Conversation) !usize {
        try self.append(.{ .assistant = .{ .text = "", .visible = 0, .streaming = true, .buffer = .empty } });
        return self.entries.items.len - 1;
    }

    /// Grow the live assistant message at `index` by `delta` (shown at once).
    pub fn appendAssistantDelta(self: *Conversation, index: usize, delta: []const u8) !void {
        const assistant = self.assistantAt(index) orelse return error.NotStreaming;
        if (assistant.buffer == null) return error.NotStreaming;
        try assistant.buffer.?.appendSlice(self.allocator, delta);
        assistant.text = assistant.buffer.?.items;
        assistant.visible = assistant.text.len;
    }

    /// End the live assistant message at `index`. With `final_text` the buffer is
    /// replaced by the provider's complete text (it may differ from the joined
    /// deltas); the caret goes away either way.
    pub fn finishAssistant(self: *Conversation, index: usize, final_text: ?[]const u8) !void {
        const assistant = self.assistantAt(index) orelse return;
        if (final_text) |text| {
            if (assistant.buffer) |*buffer| {
                buffer.clearRetainingCapacity();
                try buffer.appendSlice(self.allocator, text);
                assistant.text = buffer.items;
            } else {
                assistant.text = try self.own(text);
            }
        }
        assistant.visible = assistant.text.len;
        assistant.streaming = false;
    }

    /// Append a console card running `process` (already spawned; the
    /// conversation takes ownership — `releaseEntry` stops and frees it).
    /// `provider_name` and `subject` are copied; pass "" for either when the
    /// command concerns no provider / names no file. Returns the entry's index.
    pub fn appendConsole(self: *Conversation, process: *ConsoleProcess, purpose: ConsolePurpose, provider_name: []const u8, subject: []const u8) !usize {
        const owned_provider = try self.own(provider_name);
        const owned_subject = try self.own(subject);
        try self.append(.{ .console = .{
            .process = process,
            .purpose = purpose,
            .provider_name = owned_provider,
            .subject = owned_subject,
        } });
        return self.entries.items.len - 1;
    }

    /// Append a system note.
    pub fn appendSystem(self: *Conversation, text: []const u8) !void {
        try self.append(.{ .system = .{ .text = text } });
    }

    /// Append the pane's own answer to `question`, in Markdown.
    pub fn appendAnswer(self: *Conversation, question: []const u8, text: []const u8) !void {
        try self.append(.{ .system = .{ .text = text, .answer = true, .question = question } });
    }

    /// Append a system note, copying the text.
    pub fn appendSystemOwned(self: *Conversation, text: []const u8) !void {
        try self.appendSystem(try self.own(text));
    }

    /// Append a formatted system note.
    pub fn appendSystemFmt(self: *Conversation, comptime format: []const u8, format_args: anytype) !void {
        try self.appendSystem(try self.ownFmt(format, format_args));
    }

    /// Turn the entry at `index` into a system note (an answered card collapses
    /// to what was decided).
    pub fn replaceWithSystem(self: *Conversation, index: usize, text: []const u8) void {
        if (index >= self.entries.items.len) return;
        self.releaseEntry(&self.entries.items[index]);
        self.entries.items[index] = .{ .system = .{ .text = text } };
    }

    // ─── The harness cards ───────────────────────────────────────────────

    /// Append `/test`'s answer as a card; returns its index so a later run can
    /// flip it green in place (`markTestRunPassed`) instead of appending a
    /// second card the reader has to compare with the first.
    pub fn appendTestRun(self: *Conversation, result: ops_api.TestRunResult, filter: []const u8) !usize {
        const card = try harness_cards.buildTestRun(self.arena.allocator(), result, filter);
        try self.append(.{ .test_run = card });
        return self.entries.items.len - 1;
    }

    /// The test-run card at `index`, if that entry still is one (the reader may
    /// have run `/clear` between two runs).
    pub fn testRunAt(self: *Conversation, index: usize) ?*TestRun {
        if (index >= self.entries.items.len) return null;
        return switch (self.entries.items[index]) {
            .test_run => |*card| card,
            else => null,
        };
    }

    /// Rewrite the card at `index` for a run that passed.
    pub fn markTestRunPassed(self: *Conversation, index: usize, result: ops_api.TestRunResult) !void {
        const card = self.testRunAt(index) orelse return;
        try harness_cards.markPassed(card, self.arena.allocator(), result);
    }

    /// Append the last events as a compact card.
    pub fn appendEvents(self: *Conversation, records: []const ops_api.EventRecord, filter: []const u8) !void {
        const card = try harness_cards.buildEvents(self.arena.allocator(), records, filter);
        try self.append(.{ .events = card });
    }

    /// What a `replay` answer becomes: one system note when the recording
    /// reproduced, an **error card** when it did not — the same shape a script
    /// failure gets (location, context, an expandable block, Fix it, Copy),
    /// because it is the same kind of report: something happened, here is the
    /// frame, here is the evidence.
    ///
    /// Every number comes from `api.ReplayResult`. The card used to be built by
    /// parsing a child process's stdout for `DIVERGED at frame N`; the op runs
    /// the recording in a second `Session` and answers with the frame and both
    /// digests, so there is nothing left to parse.
    pub fn appendReplay(self: *Conversation, replay_path: []const u8, result: ops_api.ReplayResult) !void {
        var verdict_buffer: [256]u8 = undefined;
        var verdict = std.Io.Writer.fixed(&verdict_buffer);
        harness_cards.writeReplayVerdict(&verdict, replay_path, result) catch {};
        if (result.reproduced()) {
            try self.appendSystemOwned(verdict.buffered());
            return;
        }

        // The evidence block, on the stack: two digests and three notes.
        var detail_buffer: [768]u8 = undefined;
        var detail_writer = std.Io.Writer.fixed(&detail_buffer);
        harness_cards.writeReplayDetail(&detail_writer, replay_path, result) catch {};

        var prompt: std.Io.Writer.Allocating = .init(self.arena.allocator());
        harness_cards.writeReplayPrompt(&prompt.writer, replay_path, result) catch return error.OutOfMemory;
        try self.append(.{
            .err = .{
                .message = "this run is not the recorded one: something the simulation reads is not part of the recorded state",
                // The path may be long enough to ellipsize; the FRAME is the fact
                // that must survive, so it goes on the short line under it.
                .location = try self.own(replay_path),
                .context = try self.ownFmt("replay diverged · frame {d}", .{result.diverged_frame orelse 0}),
                .details = try self.own(detail_writer.buffered()),
                .details_label = "What the run reported",
                .prompt = prompt.written(),
            },
        });
    }

    // ─── The history cards ───────────────────────────────────────────────

    /// Append the confirmation for a rollback / return-to-latest / fork switch
    /// built from its plan; returns the entry's index so the click that
    /// confirms it can find the card again. `target` is what the op takes (a
    /// checkpoint id, a fork name); pass "" to use the plan's own.
    pub fn appendHistoryConfirm(self: *Conversation, plan: ops_api.RollbackPlan, action: HistoryAction, target: []const u8) !usize {
        const card = try history_cards.buildConfirm(self.arena.allocator(), plan, action, target);
        try self.append(.{ .history_confirm = card });
        return self.entries.items.len - 1;
    }

    /// The same card for a kept-aside set, which has no plan: restoring only
    /// ever puts files back, so it asks nothing.
    pub fn appendAsideConfirm(self: *Conversation, set: ops_api.AsideSet) !usize {
        const card = try history_cards.buildAsideConfirm(self.arena.allocator(), set);
        try self.append(.{ .history_confirm = card });
        return self.entries.items.len - 1;
    }

    /// The confirmation card at `index`, if that entry still is one.
    pub fn historyConfirmAt(self: *Conversation, index: usize) ?*HistoryConfirm {
        if (index >= self.entries.items.len) return null;
        return switch (self.entries.items[index]) {
            .history_confirm => |*card| card,
            else => null,
        };
    }

    /// Append a `compare` answer as a card.
    pub fn appendComparison(self: *Conversation, comparison: ops_api.Comparison) !void {
        const card = try history_cards.buildComparison(self.arena.allocator(), comparison);
        try self.append(.{ .comparison = card });
    }

    /// Append a perf warning as a card; every string is copied.
    pub fn appendPerfWarning(self: *Conversation, warning: *const perf.Warning) !void {
        const card = try harness_cards.buildPerfWarning(self.arena.allocator(), warning);
        try self.append(.{ .perf_warning = card });
    }

    /// The perf warning card at `index`, if that entry still is one.
    pub fn perfWarningAt(self: *Conversation, index: usize) ?*PerfWarning {
        if (index >= self.entries.items.len) return null;
        return switch (self.entries.items[index]) {
            .perf_warning => |*card| card,
            else => null,
        };
    }

    /// Append the card a finished recording leaves behind; `path` is copied.
    pub fn appendRecording(self: *Conversation, frames: u64, rows: usize, path: []const u8) !void {
        try self.append(.{ .recording = .{
            .frames = frames,
            .rows = rows,
            .path = try self.own(path),
        } });
    }

    /// The assistant entry at `index`, if it is one.
    pub fn assistantAt(self: *Conversation, index: usize) ?*Assistant {
        if (index >= self.entries.items.len) return null;
        return switch (self.entries.items[index]) {
            .assistant => |*assistant| assistant,
            else => null,
        };
    }

    // ─── Script failures ─────────────────────────────────────────────────

    /// `scripts/coin.lua:12` (or just the path when the runtime knew no line),
    /// in the conversation's arena.
    pub fn ownScriptErrorLocation(self: *Conversation, failure: ScriptError) ![]const u8 {
        if (failure.line) |line| return self.ownFmt("{s}:{d}", .{ failure.path, line });
        return self.own(failure.path);
    }

    /// `scripts/coin.lua:12: on_update: attempt to index a nil value` — the one
    /// line the agent gets, in the conversation's arena.
    pub fn ownScriptErrorHeadline(self: *Conversation, failure: ScriptError) ![]const u8 {
        return self.ownFmt("{s}: {s}: {s}", .{
            try self.ownScriptErrorLocation(failure),
            phaseLabel(failure.phase),
            stripLocationPrefix(failure.message, failure.path),
        });
    }

    /// A copy of `text` without what a font draws as an empty box
    /// (`drawable_text`): a tab, as Lua starts each traceback line with, or a
    /// command's colour codes.
    pub fn ownDrawable(self: *Conversation, text: []const u8) ![]const u8 {
        var out: std.ArrayList(u8) = .empty;
        try drawable_text.append(self.arena.allocator(), &out, text);
        return out.items;
    }

    /// Append one script failure as an error card. `entity_name` is "" when the
    /// entity carries no `Name`. Every string is copied into the arena.
    pub fn appendScriptError(self: *Conversation, failure: ScriptError, entity_name: []const u8) !void {
        const location = try self.ownScriptErrorLocation(failure);
        const headline = try self.ownScriptErrorHeadline(failure);
        const traceback = try self.ownDrawable(std.mem.trim(u8, failure.traceback, " \t\r\n"));
        try self.append(.{ .err = .{
            .script = .{
                .path = try self.own(failure.path),
                .line = failure.line,
                .entity = failure.entity,
                .entity_name = try self.own(entity_name),
            },
            .message = try self.own(stripLocationPrefix(failure.message, failure.path)),
            .location = location,
            .context = if (entity_name.len > 0)
                try self.ownFmt("{s} · {s}", .{ phaseLabel(failure.phase), entity_name })
            else
                try self.own(phaseLabel(failure.phase)),
            .details = traceback,
            .prompt = if (traceback.len > 0)
                try self.ownFmt(fix_prompt_head ++ "{s}\n{s}" ++ fix_prompt_tail, .{ headline, traceback })
            else
                try self.ownFmt(fix_prompt_head ++ "{s}" ++ fix_prompt_tail, .{headline}),
        } });
    }

    /// The most recent tool entry with this provider id.
    pub fn toolById(self: *Conversation, id: []const u8) ?*Tool {
        if (id.len == 0) return null;
        var index = self.entries.items.len;
        while (index > 0) {
            index -= 1;
            switch (self.entries.items[index]) {
                .tool => |*tool| if (std.mem.eql(u8, tool.id, id)) return tool,
                else => {},
            }
        }
        return null;
    }

    /// The thinking card with this provider id, if there is one ("" matches none).
    pub fn thinkingById(self: *Conversation, id: []const u8) ?*Thinking {
        if (id.len == 0) return null;
        for (self.entries.items) |*entry| switch (entry.*) {
            .thinking => |*thinking| if (std.mem.eql(u8, thinking.id, id)) return thinking,
            else => {},
        };
        return null;
    }

    /// The plan card with this provider id, if there is one ("" matches none).
    pub fn todoById(self: *Conversation, id: []const u8) ?*Todo {
        if (id.len == 0) return null;
        for (self.entries.items) |*entry| switch (entry.*) {
            .todo => |*todo| if (std.mem.eql(u8, todo.id, id)) return todo,
            else => {},
        };
        return null;
    }

    /// Add a thinking card, or give the one with this id its new text (it
    /// keeps its place and whether it is open). Returns its index. Every
    /// string is copied into the arena.
    pub fn upsertThinking(self: *Conversation, id: []const u8, text: []const u8) !usize {
        const owned = try self.own(text);
        if (self.thinkingById(id)) |thinking| {
            thinking.title = thinkingTitle(owned);
            thinking.body = thinkingBody(owned);
            return self.indexOf(thinking) orelse self.entries.items.len - 1;
        }
        try self.append(.{ .thinking = .{
            .id = try self.own(id),
            .title = thinkingTitle(owned),
            .body = thinkingBody(owned),
        } });
        return self.entries.items.len - 1;
    }

    /// Add a plan card, or replace the list of the one with this id in place.
    /// Returns whether a new card was added. Every string is copied.
    pub fn upsertTodo(self: *Conversation, id: []const u8, items: []const TodoItem) !bool {
        const copy = try self.arena.allocator().alloc(TodoItem, items.len);
        for (items, copy) |item, *slot| slot.* = .{ .text = try self.own(item.text), .done = item.done };
        if (self.todoById(id)) |todo| {
            todo.items = copy;
            return false;
        }
        try self.append(.{ .todo = .{ .id = try self.own(id), .items = copy } });
        return true;
    }

    /// The index of the entry holding `thinking` (a pointer into `entries`).
    fn indexOf(self: *const Conversation, thinking: *const Thinking) ?usize {
        for (self.entries.items, 0..) |*entry, index| switch (entry.*) {
            .thinking => |*candidate| if (candidate == thinking) return index,
            else => {},
        };
        return null;
    }

    /// True while any assistant entry is still streaming.
    pub fn isStreaming(self: *const Conversation) bool {
        for (self.entries.items) |entry| {
            switch (entry) {
                .assistant => |assistant| if (assistant.streaming) return true,
                else => {},
            }
        }
        return false;
    }
};

/// Turns `Session.scriptErrors()` into error cards: one card per failure, never
/// one per frame.
///
/// The engine's list is append-only until Stop or a scene load clears it, so
/// "how many have I turned into a card" is the whole dedupe rule, and a count
/// that dropped is that clear (`reset` covers the case where the host knows
/// about it first — a play-state change). Past `max_error_cards` in one play
/// session the failures collapse into a single row that grows in place, so a
/// script failing on every instance cannot bury the conversation. The engine
/// caps its own list at `Session.max_script_errors`; once it is full the count
/// stops growing and so does the row.
pub const ScriptErrorFeed = struct {
    /// Failures already shown (as a card or counted into the grouped row).
    shown: usize = 0,
    /// Cards appended since the list was last cleared.
    cards: u32 = 0,
    /// Entry index of the "N more script errors" row, once there is one.
    group: ?usize = null,

    /// Forget everything: the next poll starts a fresh play session.
    pub fn reset(self: *ScriptErrorFeed) void {
        self.* = .{};
    }

    /// Fold every failure not shown yet into `convo`. Names come from `world`
    /// (null when there is none). Allocates nothing when nothing changed.
    pub fn poll(self: *ScriptErrorFeed, convo: *Conversation, failures: []const ScriptError, world: ?*const World) !void {
        if (failures.len < self.shown) self.reset();
        if (failures.len == self.shown) return;
        for (failures[self.shown..]) |failure| {
            if (self.cards < max_error_cards) {
                const name = if (world) |live| live.getName(failure.entity) orelse "" else "";
                try convo.appendScriptError(failure, name);
                self.cards += 1;
            } else {
                try self.growGroup(convo, failure);
            }
            self.shown += 1;
        }
    }

    /// Add `failure` to the collapsed row, creating it on the first extra one.
    fn growGroup(self: *ScriptErrorFeed, convo: *Conversation, failure: ScriptError) !void {
        const headline = try convo.ownScriptErrorHeadline(failure);
        const index = self.group orelse blk: {
            try convo.append(.{ .err = .{ .message = "", .location = null } });
            const fresh = convo.count() - 1;
            self.group = fresh;
            break :blk fresh;
        };
        const entry = switch (convo.entries.items[index]) {
            .err => |*err| err,
            else => return,
        };
        entry.grouped += 1;
        entry.details = if (entry.details.len == 0)
            headline
        else
            try convo.ownFmt("{s}\n{s}", .{ entry.details, headline });
        entry.message = try convo.ownFmt("{d} more script error{s}", .{ entry.grouped, if (entry.grouped == 1) "" else "s" });
        entry.prompt = try convo.ownFmt(fix_all_prompt_head ++ "{s}" ++ fix_all_prompt_tail, .{entry.details});
    }
};

/// Turns `Session.perf`'s warnings into cards: **one card per warning, never
/// one per frame.** The monitor already keeps a sustained breach to ONE
/// warning (its latch); this keeps each warning to one card, by its `seq` —
/// which never goes backwards, so a Stop that clears the session's list does
/// not make the next play's first warning look like one already shown.
pub const PerfWarningFeed = struct {
    /// The newest warning already turned into a card.
    shown_seq: u64 = 0,

    /// Fold every warning newer than the last one shown into `convo`.
    /// Allocates nothing when nothing changed.
    pub fn poll(self: *PerfWarningFeed, convo: *Conversation, warnings: []const perf.Warning) !void {
        for (warnings) |*warning| {
            if (warning.seq <= self.shown_seq) continue;
            try convo.appendPerfWarning(warning);
            self.shown_seq = warning.seq;
        }
    }
};

test {
    _ = @import("conversation_tests.zig");
}
