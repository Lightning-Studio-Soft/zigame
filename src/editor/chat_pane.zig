//! Left pane: the conversation rendered with `ds.chat.*` inside a scroll area that
//! follows new content, a session strip on top and the composer at the bottom.
//!
//! Two sources feed the same `Conversation`: the agent host (`AgentSession`,
//! the default — `pumpAgent` folds every `api.Event` into an entry) and the
//! scripted `fake_conversation` (`zigame editor --demo`, the design-system
//! showcase). Nothing here allocates while drawing: entries are borrowed from the
//! conversation's list and card clicks are queued in a fixed array and applied
//! after the list has been drawn (an answer replaces its card with a system note).
//!
//! Event → entry: `init` → the session strip
//! (model, MCP status) and one system note; `text_delta` → the streaming assistant
//! entry; `assistant_text` → finalises it; `tool_use` → a running tool card;
//! `tool_result` → the card's status and details; `permission_request` → an
//! approval card; `question` → a question card; `result` → the turn's checkpoint
//! (`ops.checkpoint` with the reply's first line; "no changes" when nothing was
//! committed), the turn's cost caption and its next-step chips; `thinking` →
//! a collapsed thinking card (the same id updates it); `todo` → one plan
//! checklist, updated in place; `retry` / `exited` → system notes;
//! `stderr_line` → the log drawer.
//!
//! **Cheaper, faster turns**:
//! the strip carries the model
//! picker, "Plan first" and this window's running total; every turn ends in a
//! quiet caption ("$0.04 · 12 s · 3 tools") and two or three chips derived
//! from the turn itself (`turn_summary.zig`) that run a free `ops` door or
//! fill the composer — never a paid turn on their own; and a plan turn's plan
//! arrives as the plan card, whose Approve is the only thing that lets the
//! turn write (`AgentSession.approvePlan`).
//!
//! A third source needs no agent: every frame `pumpScriptErrors` reads
//! `Session.scriptErrors()` and turns each **new** Lua failure into an error
//! card (`conversation.ScriptErrorFeed` owns the dedupe). "Fix it" sends the
//! failure to the agent as a user turn; "Copy" puts the same text on the
//! clipboard.
const std = @import("std");
const dvui = @import("dvui");
const ds = @import("dvui_ds");
const layout = @import("layout.zig");
const theme_dvui = @import("theme_dvui.zig");
const glass_capture = @import("glass_capture.zig");
const conversation = @import("conversation.zig");
const fake = @import("fake_conversation.zig");
const agent_session = @import("agent_session.zig");
const agent_api = @import("../agent/api.zig");
const agent_models = @import("../agent/models.zig");
const discover = @import("../agent/discover.zig");
const agent_mod = @import("../agent/agent.zig");
const console_card = @import("console_card.zig");
const ops_api = @import("../ops/api.zig");
const log_buffer = @import("../ops/log_buffer.zig");
const mentions = @import("mentions.zig");
const slash_commands = @import("slash_commands.zig");
const permission_ops = @import("../ops/permission_ops.zig");
const ask_ops = @import("../ops/ask_ops.zig");
const ui_dump_mod = @import("ui_dump.zig");
const harness_cards = @import("harness_cards.zig");
const console_mod = @import("console.zig");
const script_sheet_mod = @import("script_sheet.zig");
const document_sheet = @import("document_sheet.zig");
const chat_links = @import("chat_links.zig");
const chat_log = @import("chat_log.zig");
const history_cards = @import("history_cards.zig");
const search_field = @import("search_field.zig");
const history_thumbs = @import("history_thumbs.zig");
const prompt_chips = @import("prompt_chips.zig");
const prompts_mod = @import("../project/prompts.zig");
const templates = @import("../project/templates.zig");
const turn_summary = @import("turn_summary.zig");
const trust_card = @import("trust_card.zig");
const blender_card_mod = @import("blender_card.zig");
const tripo_card_mod = @import("tripo_card.zig");
const blender_jobs_card_mod = @import("blender_jobs_card.zig");
const TurnEnd = @import("chat_turn_end.zig").TurnEnd;
const settings_mod = @import("settings.zig");
/// What every adapter calls a turn the person stopped (`stream.interrupted_text`,
/// and the same word in the other adapters).
const interrupted_text = @import("../agent/stream.zig").interrupted_text;
const checkpoint_summary = @import("checkpoint_summary.zig");
const transcript_window = @import("transcript_window.zig");
const transcript_scroll = @import("transcript_scroll.zig");
const Session = @import("../ops/ops.zig").Session;
const context_mod = @import("context.zig");
const Context = @import("context.zig").Context;

const Conversation = conversation.Conversation;
const AgentSession = agent_session.AgentSession;
const Event = agent_api.Event;
const Stringify = std.json.Stringify;
const log = @import("../util/log.zig").scoped(.chat);
const chat_fold = @import("chat_fold.zig");
const chat_top_row = @import("chat_top_row.zig");
const chat_history_strip = @import("chat_history_strip.zig");
const chat_history_sheet = @import("chat_history_sheet.zig");
const chat_transcript = @import("chat_transcript.zig");
const chat_setup = @import("chat_setup.zig");
const chat_history_cards = @import("chat_history_cards.zig");
const chat_history_actions = @import("chat_history_actions.zig");
const chat_play_cards = @import("chat_play_cards.zig");
const chat_followups = @import("chat_followups.zig");
const chat_composer = @import("chat_composer.zig");
const chat_attach = @import("chat_attach.zig");
const chat_model_picker = @import("chat_model_picker.zig");
const chat_turbo = @import("chat_turbo.zig");
const update_notice = @import("update_notice.zig");
const tip_line = @import("tip_line.zig");
const whats_new = @import("whats_new.zig");
const engine_release = @import("../package/engine_release.zig");
const chat_commands = @import("chat_commands.zig");
const chat_mentions = @import("chat_mentions.zig");
const chat_documents = @import("chat_documents.zig");
const chat_subagents = @import("chat_subagents.zig");
const chat_motion = @import("chat_motion.zig");
const chat_pictures = @import("chat_pictures.zig");
const chat_runs = @import("chat_runs.zig");
const tour_steps = @import("tour_steps.zig");

/// Every file the chat pane's code lives in: this one and the siblings its methods
/// moved to. What a test means by "drawn by this pane" when it filters widgets or
/// lint findings by their `src_file`.
pub const source_files = [_][]const u8{
    "chat_pane.zig",
    "chat_fold.zig",
    "chat_top_row.zig",
    "chat_model_picker.zig",
    "chat_history_strip.zig",
    "chat_history_sheet.zig",
    "chat_transcript.zig",
    "chat_setup.zig",
    "chat_history_cards.zig",
    "chat_history_actions.zig",
    "chat_play_cards.zig",
    "chat_followups.zig",
    "chat_composer.zig",
    "chat_commands.zig",
    "chat_mentions.zig",
    "chat_activity.zig",
    "chat_motion.zig",
    "chat_runs.zig",
    "chat_pictures.zig",
    "tip_line.zig",
    "whats_new.zig",
    "search_field.zig",
};

/// Whether `src_file` (a widget's or a lint finding's) is one of `source_files`.
pub fn ownsSourceFile(src_file: []const u8) bool {
    for (source_files) |name| {
        if (std.mem.endsWith(u8, src_file, name)) return true;
    }
    return false;
}

/// What an agent still needs before somebody can talk to it (`ChatPane.agentNeed`).
pub const AgentNeed = enum { nothing, install, sign_in, restart };

/// The composer's text entry (`ds.chat.composer(...).tag`): what `Ctrl+K`
/// focuses from anywhere in the window (`openCommandLine`), and what a test
/// clicks to type a message.
pub const composer_tag = "chat-composer";
/// The composer's paperclip, send button and model pill, by tag.
pub const attach_tag = "chat.attach";
pub const send_tag = "chat.send";
pub const model_pill_tag = "chat.model-pill";
/// The row in the place of the composer while the agent there is does not run
/// (`ChatPane.agentIsDown`).
pub const agent_row_tag = "chat.agent-row";
/// **The chat column's one top row** (`chat_top_row.zig`) and what is in it,
/// by tag: Undo, Redo, the history button and its timeline popover.
pub const top_row_tag = "chat.top-row";
pub const undo_tag = "chat.undo";
pub const redo_tag = "chat.redo";
pub const history_button_tag = "chat.history";
pub const history_popover_tag = "chat.history-popover";
pub const history_all_tag = "chat.history.all";
/// "Start one", in a project that has no history: on the sheet and in the
/// timeline, which may both be open.
pub const history_start_tag = "chat.history.start";
pub const history_popover_start_tag = "chat.history-popover.start";
pub const history_return_tag = "chat.history.return";
/// The timeline's rows, newest first.
pub const history_row_tags = [_][]const u8{ "chat.history.row.0", "chat.history.row.1", "chat.history.row.2", "chat.history.row.3", "chat.history.row.4", "chat.history.row.5", "chat.history.row.6", "chat.history.row.7" };

/// The caption of the person's own checkpoint made before a turn
/// (`chat_fold.noteTurnStart`; docs/HISTORY.md -> "Your changes before a turn").
pub const your_changes_caption = chat_fold.your_changes_caption;

/// Undo, Redo and the history button in the top row — what the first tour points
/// at for "everything can be undone" (`tour_steps.zig`).
pub const checkpoint_strip_tag = "chat-checkpoint-strip";

/// A recording card's **Replay** button — `ops.replay` in a second session.
/// One recording card at a time is what a test
/// presses, so the tag is shared; `idExtra` keeps the buttons apart.
pub const recording_replay_tag = "chat-recording-replay";
/// The newest recording card's controls.
pub const recording_tags: @import("recording_card.zig").Tags = .{
    .watch = "chat-recording-watch",
    .show = "chat-recording-show",
    .attach = "chat-recording-attach",
    .make = "chat-recording-make",
    .corner = recording_replay_tag,
};

/// The newest thinking card's header:
/// what a test clicks to open it.
pub const thinking_tag = "chat-thinking";

/// The message list's visible region (the box around its scroll area): what a
/// test measures "is this card still on screen" against.
pub const messages_tag = "chat-messages";

/// The setup card's per-provider button (Install / Confirm install, or Sign
/// in / Confirm sign in), by `@intFromEnum(provider)` — what a test presses.
pub const setup_install_tags = setupTags("chat-setup-install-");
pub const setup_sign_in_tags = setupTags("chat-setup-sign-in-");
/// The setup card's two global buttons.
pub const setup_check_again_tag = "chat-setup-check-again";
pub const setup_copy_command_tag = "chat-setup-copy-command";

/// The newest sign-in console card's parts:
/// the whole link, its Open and Copy link, the code
/// field and its Send.
pub const console_link_tag = "chat-console-link";
pub const console_open_link_tag = "chat-console-open-link";
pub const console_copy_link_tag = "chat-console-copy-link";
pub const console_code_tag = "chat-console-code";
pub const console_send_tag = "chat-console-send";

/// **Where Open link and Copy link go in a test**: the browser and the
/// clipboard belong to the person whose desktop runs the test, so a test
/// points the pane at one of these and reads the link back
/// (`publish_sheet.Recorder`'s shape).
pub const LinkRecorder = struct {
    opened_buffer: [console_card.max_link_bytes]u8 = undefined,
    opened_len: usize = 0,
    copied_buffer: [console_card.max_link_bytes]u8 = undefined,
    copied_len: usize = 0,

    pub fn opened(self: *const LinkRecorder) []const u8 {
        return self.opened_buffer[0..self.opened_len];
    }

    pub fn copied(self: *const LinkRecorder) []const u8 {
        return self.copied_buffer[0..self.copied_len];
    }

    pub fn keep(buffer: []u8, length: *usize, text: []const u8) void {
        length.* = @min(text.len, buffer.len);
        @memcpy(buffer[0..length.*], text[0..length.*]);
    }
};

fn setupTags(comptime prefix: []const u8) [agent_session.provider_count][]const u8 {
    var tags: [agent_session.provider_count][]const u8 = undefined;
    for (&tags, 0..) |*tag, index| tag.* = std.fmt.comptimePrint("{s}{d}", .{ prefix, index });
    return tags;
}

/// Seconds after a wheel-up during which the list stays unstuck even if the
/// scroll offset has not moved yet (dvui animates wheel scrolling).
pub const unstick_grace_seconds: f64 = 0.5;
/// Longest commit subject the checkpoint takes from a reply.
pub const summary_max_len = 72;
/// Longest one-line summary on a tool or approval card.
pub const tool_summary_max_len = 96;
/// Longest tool result kept in a card's details.
pub const tool_result_max_len = 4096;
/// How often a chat is written while a turn runs (`saveChat`).
const chat_save_every_ms: i64 = 30_000;
/// Most recent error lines the context block carries.
pub const context_error_lines = 3;
/// The MCP tool-name prefix of the engine's own tools under Claude Code. Every
/// provider spells it differently (`api.Capabilities.tool_name_prefix`), so this
/// is only the fallback used by the scripted demo, which has no host to ask.
pub const default_engine_tool_prefix = "mcp__zigame__";
/// What the pane calls the agent when there is no host to ask (the demo).
pub const default_provider_name = "the agent";
/// Bytes of console output one card copies out per draw (`ConsoleProcess.
/// copyLines`). The ring itself holds `max_lines` x `max_line_len` = 200 KB
/// worst case; 32 KB is ~400 lines of ordinary output, and what does not fit is
/// the OLDEST, reported as "... N earlier lines".
const console_scratch_bytes = 32 * 1024;
/// How long an armed Install/Sign-in button on the first-run card stays
/// armed before a second click is required again (`InspectDrawer`'s "Delete
/// entity" arm-then-confirm pattern).
pub const confirm_window_seconds: f64 = 4.0;
/// Caption bytes on a checkpoint chip in the strip. A chip is a place, not a
/// sentence; the full caption is in its hover and in `/history`.
const chip_caption_max: usize = 16;
/// The narrowest and widest picture in the sheet's rows, in logical pixels
/// (16:9; the widest at 200 % is what `history_cards.thumb_width` writes).
pub const thumb_row_min: f32 = 112;
pub const thumb_row_max: f32 = 176;
/// Widest the `/history` sheet grows, in logical pixels. A wide chat column
/// gets a readable sheet, not a stretched one; a narrow one gets the column
/// minus its margin.
pub const sheet_max_width: f32 = 560;

/// A history target copied OUT of the model before a click is queued: a full
/// sha (40), a fork branch or an aside id. The model lives in an arena that is
/// reset whenever `Session.historyRevision()` moves, so a queued followup may
/// never hold a pointer into it.
const HistoryRef = struct {
    bytes: [64]u8 = @splat(0),
    len: usize = 0,

    pub fn from(text: []const u8) HistoryRef {
        var ref: HistoryRef = .{};
        ref.len = @min(text.len, ref.bytes.len);
        @memcpy(ref.bytes[0..ref.len], text[0..ref.len]);
        return ref;
    }

    pub fn slice(self: *const HistoryRef) []const u8 {
        return self.bytes[0..self.len];
    }
};

/// Which button on a confirmation card was pressed. Every one of them is a
/// *click*, not an operation: the operation happens in `applyHistoryConfirm`,
/// after the list has been drawn.
pub const ConfirmClick = enum {
    /// Delete the files the target does not have.
    delete_files,
    /// Copy them to `.zigame/aside/<id>/` first.
    keep_aside,
    /// Commit the uncommitted work as `edit: …` first.
    save_first,
    /// Throw the uncommitted work away.
    discard,
    /// Do it.
    confirm,
    /// Do nothing; the card becomes a note.
    cancel,
    /// The op refused while the game was playing: stop it, then ask again.
    stop_play,
};

/// The `/history` sheet's three tabs.
const HistoryTab = enum { checkpoints, versions, forks };

/// What the `/history` sheet's inline name field is naming.
pub const NamingKind = enum {
    /// Save version: a tag on the checkpoint (`save_version`).
    version,
    /// Fork from here: a branch off the checkpoint (`fork`).
    fork,
};

/// The transient `/history` sheet over the message list (D10 — never chrome),
/// closed by Esc, its own `×` or the strip's button.
/// What `/assets` asked for, on its way from the chat to the preview pane.
/// Fixed storage: it lives in the pane and is taken exactly once.
pub const AssetsRequest = struct {
    filter: [64]u8 = @splat(0),

    pub fn filterText(self: *const AssetsRequest) []const u8 {
        return std.mem.sliceTo(&self.filter, 0);
    }
};

/// Which sheet over the PICTURE the chat asked for, on its way to the preview
/// pane. `/assets` has carried its own request since Phase 9; `/input` and
/// `/settings` are the same handoff, one field wider.
pub const SheetRequest = struct {
    which: enum { input, settings, permissions, theme, style, screens, camera, prefabs, scenes, publish, sounds, upgrade, graph, features, news },
    filter: [64]u8 = @splat(0),

    pub fn filterText(self: *const SheetRequest) []const u8 {
        return std.mem.sliceTo(&self.filter, 0);
    }
};

pub const HistorySheet = struct {
    tab: HistoryTab = .checkpoints,
    /// The words the tab is searched for, and the row the keys are on.
    search: search_field.Search = .{},
    /// The tab that search was made on: another one starts with its own.
    searched: HistoryTab = .checkpoints,
    /// The row the inline name field ("Save version", "Fork from here") is
    /// open on, by short sha.
    naming: ?HistoryRef = null,
    /// What that field names.
    naming_kind: NamingKind = .version,
    /// That field's text; starts as the checkpoint's own caption.
    name: [64]u8 = @splat(0),
    /// Whether that field held the keyboard last frame. False is a REQUEST:
    /// the field asks for focus (and selects its text) until dvui says it has
    /// it — focus is applied at the end of a frame, so one ask is not enough.
    name_focused: bool = false,
    /// The version whose Delete is armed (arm-then-confirm, like the drawer's
    /// "Delete entity"), and until when.
    delete_armed: ?HistoryRef = null,
    delete_armed_until: f64 = 0,
    /// The row whose **What changed** list is open, by full sha
    /// (`ChatPane.row_changes` holds it).
    changes_open: ?HistoryRef = null,
};

/// A click on a card, applied after the list is drawn: appending while iterating
/// would move the entries under the widgets that borrow them.
pub const Followup = union(enum) {
    switch_provider: agent_api.Provider,
    approval: struct { index: usize, choice: conversation.ApprovalChoice },
    /// A verdict on the plan card at `index`.
    plan: struct { index: usize, choice: conversation.PlanChoice },
    /// A next-step chip (`turn_summary.Action`): a free `ops` door, or text
    /// for the composer.
    suggestion: turn_summary.Action,
    /// A model or reasoning effort picked in the agent picker.
    agent_choice: chat_model_picker.Choice,
    /// "Plan first" switched in the agent picker.
    toggle_plan_first,
    question: usize,
    /// "Fix it" on the error card at this index.
    fix: usize,
    /// "Copy" / "Copy all" on the error card at this index.
    copy_error: usize,
    /// "View script" on the error card at this index: the read-only script
    /// view, with the entity selected.
    view_script: usize,
    /// A button on the open script view.
    script_action: script_sheet_mod.Action,
    undo: usize,
    /// A click on the picture card at this entry: enlarge it in the
    /// document sheet.
    screenshot: usize,
    /// A path a tool card or a reply links to: open it in the document
    /// sheet (project-relative or absolute; outside the project, refused).
    open_document: []const u8,
    /// A click on the open document sheet.
    document_action: document_sheet.Action,
    restart,
    copy_command,
    check_again,
    /// The Set up Blender card's buttons.
    blender_install,
    blender_check_again,
    blender_close,
    /// A console card (Install / Sign in / a replay run) finished running.
    console_exited: usize,
    /// The sign-in card at this entry: send its code field to the child.
    console_send: usize,
    /// The sign-in card at this entry: open its link in the browser.
    console_open_link: usize,
    /// The sign-in card at this entry: its link on the clipboard.
    console_copy_link: usize,
    /// Keep (or discard) the edits made while the scene was playing.
    play_changes: struct { index: usize, keep: bool },
    /// "Fix it" on one failing case of the test card at `card`.
    test_fix: struct { card: usize, row: usize },
    /// A click on a failing case: select the entity its event tail names.
    test_select: struct { card: usize, row: usize },
    /// "Select <name>" on the perf warning card at this entry.
    perf_select: usize,
    /// "Fix it" on the perf warning card at this entry.
    perf_fix: usize,
    /// "Attach to chat" on a recording card: the path goes in the composer.
    recording_attach: usize,
    /// "Replay" on a recording card: `ops.replay` in a second session.
    recording_replay: usize,
    // ─── The history ──────────────────────────
    /// Plan a rollback / a return-to-latest / a fork switch and put the
    /// confirmation card up. **Nothing is written**: `planRollback` and
    /// `planSwitch` are read-only, which is what makes clicking a chip safe.
    history_plan: struct { target: HistoryRef, action: history_cards.Action },
    /// A button on the confirmation card at this entry.
    history_confirm: struct { index: usize, click: ConfirmClick },
    /// Name the checkpoint at `target` (`saveVersion`); the name is in the
    /// sheet's inline field.
    history_save_version: HistoryRef,
    /// Delete a named version (the checkpoint stays).
    history_delete_version: HistoryRef,
    /// Branch off the checkpoint at `target` without switching (`fork`).
    history_fork: HistoryRef,
    /// Put a kept-aside set back — through the same confirmation card.
    history_restore_aside: HistoryRef,
    /// `compare` this checkpoint (or fork, or version) with where the tree is.
    history_compare: HistoryRef,
    /// Promote the checked-out fork to the main line.
    history_make_main: HistoryRef,
    /// "Keep both": report the two lines, change nothing.
    history_keep_both: HistoryRef,
    /// Begin the history of a project that has none (`startHistory`).
    history_start,
    /// Undo / redo from the strip's two buttons.
    history_undo,
    history_redo,
    /// Open (or re-open) the `/history` sheet on a tab.
    history_open: HistoryTab,
    /// The person answered the first-open trust card (`trust_card.zig`).
    trust: trust_card.Choice,

    /// **Whether applying this sends the chat to its live end.** Most clicks
    /// start something to watch there (a turn, an answer the agent continues
    /// from, a command's output). The setup card's own buttons and a console
    /// card's exit do not: the person scrolled up to the card to read and
    /// press it, and a note arriving at the bottom must not take it away
    /// (the clean-account live gate, 2026-09-27). An action that appends a
    /// card to watch — a console card, a confirmation card — sets the flag
    /// itself.
    pub fn movesToLiveEnd(self: Followup) bool {
        return switch (self) {
            .copy_command, .check_again, .console_exited, .copy_error, .console_send, .console_open_link, .console_copy_link => false,
            // A file or a picture opened from a card the person scrolled to.
            .screenshot, .open_document, .document_action => false,
            .blender_check_again, .blender_close => false,
            // The two chips after a sign-in error lead to the setup card.
            .suggestion => |action| action != .sign_in and action != .check_again,
            else => true,
        };
    }
};

/// What a running `console_card.Probe`'s answer is for. Both questions block
/// (a PATH scan; a child process with a 20-second budget) and used to be asked
/// from the draw path — see `Probe`'s doc comment.
pub const ProbePurpose = union(enum) {
    /// "Install" was confirmed for a provider that needs npm: run the install
    /// command if npm is there, explain if it is not.
    install: agent_api.Provider,
    /// A sign-in console card exited: say what the provider's own status
    /// command reports.
    sign_in: agent_api.Provider,
    /// An install just found the CLI: is it signed in already (a reinstall)?
    after_install: agent_api.Provider,
    /// **Check again** on the setup card while it is up for signing in: the
    /// agent starts once the CLI's own status says it is signed in.
    check_again: agent_api.Provider,
    /// **The agent just started** (`checkSignInAtStart`): signed out, the
    /// setup card comes up with its Sign in before the person types.
    at_start: agent_api.Provider,
};

/// What feeds the conversation.
const Mode = union(enum) {
    /// The scripted conversation (`--demo`).
    demo: fake.Script,
    /// The real agent host.
    live: *AgentSession,
};

/// The `@`/`/` completion popup (`mentions.zig`), recomputed each frame from
/// the composer's current text (`ChatPane.refreshMentionState`); `ChatPane.mention`
/// is null whenever no trigger is active, which is the "no allocation while
/// closed" rule for the whole feature.
pub const MentionPopup = struct {
    kind: mentions.TriggerKind,
    /// Byte offset of the trigger char (`@`/`/`) in the composer buffer.
    start: usize,
    /// What has been typed after the sigil, as of the frame the popup was
    /// built. Enter on a query that already IS a candidate runs the message
    /// rather than completing it (`mentions.queryIsExact`).
    query: []const u8 = "",
    candidates: [mentions.max_candidates]mentions.Candidate = undefined,
    count: usize = 0,
    /// How many candidates MATCHED, which is not how many fit
    /// (`mentions.max_candidates`). The difference is drawn as one more row,
    /// `N more — keep typing`, so a bare `/` cannot go on presenting eight of
    /// fourteen commands as the whole set.
    total: usize = 0,
    selected: usize = 0,
    /// The trigger's kind, start and query, hashed as of the frame the popup
    /// was built. `query` aliases the composer's buffer, so it cannot say what
    /// it WAS; this can, and the highlight carries over to the next frame only
    /// while it has not changed (`refreshMentionState`).
    query_key: u64 = 0,

    /// `query_key` for a trigger.
    pub fn keyOf(trigger: mentions.Trigger) u64 {
        var hash = std.hash.Wyhash.init(0);
        hash.update(&.{@backingInt(trigger.kind)});
        hash.update(std.mem.asBytes(&trigger.start));
        hash.update(trigger.query);
        return hash.final();
    }
};

/// **The composer's text as it will stand when its entry reaches a key**: the
/// text as of last frame, plus the letters typed (and the backspaces pressed)
/// in front of that key THIS frame.
///
/// ⚠ The popup takes its keys BEFORE the composer draws — that ordering is the
/// whole trick it rests on (`consumeMentionKeys`) — so the entry has not
/// applied this frame's letters yet when the popup decides what Enter means.
/// Judged on last frame's text alone, a last letter and an Enter landing in
/// one frame had the popup read `/histor`, complete it to `/history ` and
/// spend the Enter: `/history` "took two Enters" (Phase 7.5 drive). Anything
/// this cannot follow — a caret move, a paste, an IME selection — sets
/// `lost`, and the popup judges last frame's text exactly as it used to.
pub const TypedAhead = struct {
    text: [composer_bytes]u8 = undefined,
    len: usize = 0,
    /// The events folded into `text`, so a pick that already contains them
    /// can take them from the entry (which would otherwise apply them again).
    events: [max_events]*dvui.Event = undefined,
    event_count: usize = 0,
    lost: bool = false,

    const max_events = 32;

    pub fn init(current: []const u8) TypedAhead {
        var ahead: TypedAhead = .{};
        if (current.len > ahead.text.len) {
            ahead.lost = true;
            return ahead;
        }
        @memcpy(ahead.text[0..current.len], current);
        ahead.len = current.len;
        return ahead;
    }

    /// Whether anything is queued in front of the key being judged.
    pub fn pending(self: *const TypedAhead) bool {
        return self.event_count > 0;
    }

    pub fn now(self: *const TypedAhead) []const u8 {
        return self.text[0..self.len];
    }

    pub fn remember(self: *TypedAhead, event: *dvui.Event) bool {
        if (self.event_count == max_events) {
            self.lost = true;
            return false;
        }
        self.events[self.event_count] = event;
        self.event_count += 1;
        return true;
    }

    /// A text event: letters appended at the end, where the trigger is.
    pub fn typed(self: *TypedAhead, event: *dvui.Event) void {
        if (self.lost) return;
        const letters = switch (event.evt.text.action) {
            .value => |value| value.txt,
            .selection => {
                self.lost = true;
                return;
            },
        };
        if (self.len + letters.len > self.text.len) {
            self.lost = true;
            return;
        }
        if (!self.remember(event)) return;
        @memcpy(self.text[self.len..][0..letters.len], letters);
        self.len += letters.len;
    }

    /// A backspace: the last code point goes.
    pub fn backspace(self: *TypedAhead, event: *dvui.Event) void {
        if (self.lost or self.len == 0) return;
        if (!self.remember(event)) return;
        var start = self.len - 1;
        while (start > 0 and self.text[start] & 0xC0 == 0x80) start -= 1;
        self.len = start;
    }

    /// Put the text into the composer's buffer and take the events it came
    /// from, so the entry does not apply them a second time.
    pub fn commit(self: *const TypedAhead, buffer: []u8) void {
        if (self.len >= buffer.len) return;
        @memcpy(buffer[0..self.len], self.text[0..self.len]);
        @memset(buffer[self.len..], 0);
        for (self.events[0..self.event_count]) |event| event.handled = true;
    }
};

/// The composer's buffer size (`ChatPane.composer_buffer`).
pub const composer_bytes: usize = 2048;
/// Tools a turn says "ran without asking" about by name (`pumpAlwaysAllowed`);
/// past it a tool is said again rather than never.
const max_always_allowed_said: usize = 16;
/// Longest tool name that line remembers.
const always_allowed_name_bytes: usize = 64;

/// The perf warning card and its two buttons, by tag (a test presses them).
pub const perf_card_tag = "chat.perf-warning";
pub const perf_select_tag = "chat.perf-warning.select";
pub const perf_fix_tag = "chat.perf-warning.fix";

pub const ChatPane = struct {
    allocator: std.mem.Allocator,
    session: *Session,
    convo: Conversation,
    mode: Mode,
    composer_buffer: [composer_bytes]u8 = @splat(0),
    /// Words were put into it between two frames, and the keyboard follows them.
    caret_wanted: chat_composer.CaretWanted = .no,
    /// The paperclip's file picker (`chat_attach`): SDL's, or a test's.
    attach_opener: chat_attach.Opener = chat_attach.system_opener,
    /// The paperclip was clicked this frame; `draw` opens the picker.
    attach_clicked: bool = false,
    /// The picker is up and its answer has not come yet.
    attach_waiting: bool = false,
    /// The agent and model picker (`chat_model_picker`).
    picker: chat_model_picker.State = .{},
    /// The chat column's top edge (window logical coordinates): where the
    /// picker hangs when nothing else names a place.
    top_anchor: dvui.Rect = .{},
    /// Follow the newest entry; the person's own moves turn it off and on
    /// (`transcript_scroll.zig`), and setting it is "take them to the end".
    stick_to_bottom: bool = true,
    /// The keyboard was on a widget in the transcript last frame (Phase 16):
    /// following the stream pauses while it is, and resumes when it leaves.
    keyboard_in_transcript: bool = false,
    /// The widget it was on (`.zero`: none in the transcript), null before the
    /// first pass: where the keyboard stands when a chat opens says nothing.
    transcript_focus: ?dvui.Id = null,
    unstuck_until: f64 = 0,
    followups: [8]Followup = undefined,
    followup_count: usize = 0,

    // ─── Live-stream state ───────────────────────────────────────────────────
    /// The assistant entry the current text block streams into.
    streaming_index: ?usize = null,
    /// The newest thinking card, which carries `thinking_tag` (one tag, one card).
    newest_thinking: ?usize = null,
    /// A user turn is in flight (send → result).
    busy: bool = false,
    /// Keeps the turn's result until Blender is done with what it asked for.
    turn_end: TurnEnd = .{},
    /// The editor is closing (`keepLast`): checkpoints commit what is on disk.
    closing: bool = false,
    /// Turns completed in this pane.
    turn: u32 = 0,
    /// **Answers from cards the agent stopped waiting on**, oldest first: each
    /// goes as the person's next message once the running turn ends
    /// (`chat_followups.sendLateAnswers`).
    late_answers: std.ArrayList(chat_followups.LateAnswer) = .empty,
    /// Files the agent's own `checkpoint` calls committed during the turn.
    turn_files_changed: u32 = 0,
    /// **Tools the person always allows that ran without a card this turn**
    /// (`AgentSession.takeAutoAllowed`): each gets ONE quiet line per
    /// turn, however often the agent calls it. Emptied by the turn's result.
    always_allowed_said: [max_always_allowed_said][always_allowed_name_bytes]u8 = undefined,
    always_allowed_said_len: [max_always_allowed_said]u8 = undefined,
    always_allowed_said_count: usize = 0,

    // ─── Cheaper, faster turns ────────
    /// What the chat saw during the turn in flight: its tools, its errors,
    /// whether it looked or played. Reset by every send; read at its `result`
    /// for the caption and the next steps.
    turn_facts: turn_summary.TurnFacts = .{},
    /// **Each subagent's group** under its Agent call (`chat_subagents.zig`).
    subagents: chat_subagents.Groups = .{},
    /// When the turn in flight was sent (ms, awake clock) — its duration when
    /// the provider reports none.
    turn_started_ms: ?i64 = null,
    /// **This window's running total**, the strip's: the turns folded since the
    /// editor opened (or the provider changed), the known turn costs summed and
    /// the reported tokens summed. Never the CLI's own conversation total,
    /// which also counts turns from before a resume.
    session_turns: u32 = 0,
    session_cost_usd: f64 = 0,
    session_tokens: u64 = 0,
    /// The next-step chips after the last turn; empty once a turn is sent or
    /// a chip is used.
    suggestions: turn_summary.Suggestions = .{},
    /// The facts the chips were derived from ("Fix the error" quotes them).
    suggestion_facts: turn_summary.TurnFacts = .{},
    /// `Session.historyRevision()` right after the last turn's checkpoint.
    /// When the history moves past it — a rollback, an undo, a switch, a
    /// person's edit — the chips about that turn go (`turn_summary.Action.
    /// isTurnScoped`) and its row is no longer the one Undo reverts
    /// (`refreshHistory`).
    turn_revision: ?u32 = null,
    /// The "Sign in" chip was pressed: the setup card scrolls its active
    /// provider's Sign in row into view and arms it (`drawProviderRow`).
    open_sign_in: bool = false,
    /// **"Plan first"** (the agent picker's switch): every turn the person
    /// sends is a plan turn (`api.Turn.plan`) until they turn it off. Read it
    /// through `planFirstOn`: not every CLI, nor Turbo mode, has one.
    plan_first: bool = false,
    /// A plan turn is in flight: its transcript note has been shown.
    plan_turn: bool = false,
    /// From `init`: the model (arena) and whether the engine's MCP server connected.
    model: ?[]const u8 = null,
    mcp_connected: bool = false,
    /// The first `init` of a spawn has been announced with a system note.
    announced: bool = false,
    /// The CLI reported a sign-in failure: the first-run sheet says so.
    auth_error: bool = false,
    /// **The setup card stays up for signing in** (the clean-account live
    /// gate, 2026-09-27): an Install found the CLI, a sign-in was started, or
    /// Check again found a CLI installed by hand. It goes when Check again
    /// finds the CLI signed in (`discover.checkSignedIn`, on a probe) and
    /// starts the agent, or when a turn succeeds. Without it the card vanished
    /// the moment the CLI existed, and the note under it named a Sign in and
    /// a Check again that were nowhere.
    setup_open: bool = false,
    /// The setup card stood in the last frame: when it comes up it is shown from
    /// its title (`chat_setup.drawFirstRun`).
    setup_drawn: bool = false,
    /// **The Set up Blender card**:
    /// `/blender`, the Settings sheet, or a Blender tool the agent
    /// called while Blender was missing open it; its Close closes it.
    blender_card: blender_card_mod.BlenderCard = .{},
    /// **Turbo mode** (`chat_turbo.zig`): the
    /// run's trust digest, and the limit whose turn is being stopped.
    turbo: chat_turbo.State = .{},
    /// **The Tripo card**: one card
    /// per Tripo job, whose network steps run in the background; `pumpAgent`
    /// steps them once a frame.
    tripo_card: tripo_card_mod.TripoCard = .{},
    /// The Blender card (`blender_jobs_card.zig`): one for every Blender step the
    /// agent has under way off the frame; `pumpAgent` answers the finished.
    blender_jobs_card: blender_jobs_card_mod.BlenderJobsCard = .{},
    /// What each provider's own status command last said
    /// (`discover.checkSignedIn`, by `@intFromEnum(provider)`); null before
    /// anything asked. The setup card's row shows "Signed in" for `.signed_in`.
    sign_in_status: [agent_session.provider_count]?discover.SignInStatus = @splat(null),
    /// **Ask the CLI's own sign-in status each time it starts**
    /// (`checkSignInAtStart`). The editor's shell turns it on; a test over a
    /// stand-in CLI that does not answer `auth status` leaves it off.
    check_sign_in_at_start: bool = false,
    /// `AgentSession.spawns` the status was last asked for.
    sign_in_checked_spawns: u32 = 0,
    /// The one checkpoint Undo can revert (git reverts HEAD only).
    latest_checkpoint: ?usize = null,
    /// The checkpoint the tree was at when the turn was sent, so the turn's
    /// card says what the WHOLE turn changed — the agent's own mid-turn
    /// checkpoints included (`noteTurnStart`).
    turn_base: HistoryRef = .{},
    /// What the `/history` row named by `HistorySheet.changes_open` changed,
    /// in the history arena (dropped with it on every re-list).
    row_changes: checkpoint_summary.Summary = .{},
    /// Script failures already turned into cards (the dedupe rule).
    script_errors: conversation.ScriptErrorFeed = .{},
    /// Perf warnings already turned into cards (by the monitor's `seq`).
    perf_warnings: conversation.PerfWarningFeed = .{},
    /// Play state seen last frame: Stop (and a scene load, which stops too)
    /// clears the engine's failure list, so the feed starts a fresh session.
    last_play_state: ops_api.PlayState = .stopped,
    /// Context for the next turn: the last screenshot (arena) and the selected
    /// entity's name (nothing sets it yet; the inspect drawer will).
    last_screenshot: ?[]const u8 = null,
    selected_entity: ?[]const u8 = null,
    /// The last few things the human did with the mouse, in the words the
    /// checkpoints used - appended to the turn context beside the selection so
    /// the agent can answer "what did I just do" without a screenshot
    ///. Owned by the preview pane; `Shell.update` copies
    /// the pointer every frame, as it does the selection label.
    direct_edits: ?*context_mod.DirectEdits = null,
    /// The preview's recordings, with their pictures and videos (`Shell.update`).
    recordings: ?*@import("recordings.zig").Shelf = null,
    /// The shared selection (`context.Selection`), so clicking a failing test
    /// case selects the entity its event tail names — the preview outlines it
    /// and the drawer shows it, with no search. The preview pane owns it;
    /// `Shell.update` copies the pointer every frame like the two above.
    selection: ?*context_mod.Selection = null,
    /// The editor's own settings (the shell's store, its pointer copied every
    /// frame like the three above), so `pumpAgent` hands the agent the
    /// person's compaction window each frame:
    /// a change reaches an idle CLI at once; and so that "New in 1.1" can keep
    /// that it was seen (`whats_new.zig`).
    settings_store: ?*settings_mod.Store = null,
    /// The newest `/test` card, so a later PASSING run of the same suite turns
    /// that card green where the reader last saw it instead of appending a
    /// second one (`harness_cards.flipsInPlace`).
    test_card: ?usize = null,
    /// The newest recording card, whose Replay carries `recording_replay_tag`.
    latest_recording: ?usize = null,
    /// **The read-only script view** over the chat column, or null
    /// (`script_sheet.zig`).
    script_sheet: ?script_sheet_mod.Sheet = null,
    /// **The document sheet** over the chat column, or null: a project file
    /// a card or a reply linked to, or a picture the agent saw
    /// (`document_sheet.zig`).
    document: ?document_sheet.Sheet = null,
    /// Which words of the replies are project files, remembered between
    /// frames (`chat_links.Cache`).
    links_cache: chat_links.Cache = .{},
    /// The pictures the replies show (`chat_pictures.zig`).
    reply_pictures: chat_pictures.ReplyPictures = .{},
    /// The view has been opened on its own once this play session (the first
    /// runtime error opens it; the rest only add cards).
    script_sheet_shown: bool = false,
    /// The open view is the one a failure opened on its own (not View
    /// script): a new run or a scene reload closes it.
    script_sheet_auto: bool = false,
    /// `Session.runs` and `Session.reloads` seen last frame.
    seen_runs: u32 = 0,
    seen_reloads: u32 = 0,
    /// The newest script error card, whose View script carries
    /// `view_script_tag`.
    latest_script_card: ?usize = null,
    /// **What the transcript remembers of each entry's row between passes**
    /// (`transcript_window.zig`): its measured height, so an entry out of
    /// sight is a spacer of that height instead of its widgets.
    transcript_heights: transcript_window.Heights = .{},
    /// The heights could be kept on this pass (memory), and the two boxes the rows
    /// were in on the last one: their ids, so they can be read before they are made,
    /// and the width a row has.
    transcript_kept: bool = false,
    transcript_column: ?dvui.Id = null,
    transcript_list: ?dvui.Id = null,
    transcript_room: f32 = 0,
    /// Where its first row started on the last pass, logical px from the top of
    /// what scrolls.
    transcript_top: f32 = 0,
    /// **Who moves the transcript** (`transcript_scroll.zig`), the scroll it
    /// writes and the one its bar shows.
    scroll: transcript_scroll.Scroll = .{},
    scroll_info: dvui.ScrollInfo = .{},
    scroll_bar: dvui.ScrollInfo = .{},
    /// Lay out every entry on every pass, as the chat did before it drew only
    /// what is in view. The reference a test holds the windowed layout to;
    /// also what the pane falls back to when the heights cannot be kept.
    draw_whole_transcript: bool = false,
    /// Entries the last pass laid out in full (the rest were spacers): what
    /// a test reads to see the window working.
    transcript_drawn: usize = 0,
    /// **The chat in motion** (`chat_motion.zig`): the follow, the glide,
    /// rows easing in, words revealed, the turn's activity line.
    motion: chat_motion.Motion = .{},
    /// **Calls to one tool in a row, one card** (`chat_runs.zig`).
    runs: chat_runs.Runs = .{},
    /// The `@`/`/` completion popup, or null when closed (`mentions.zig`).
    mention: ?MentionPopup = null,
    /// The footer's rect this frame, physical: the popup stands on its top edge.
    popup_anchor: dvui.Rect.Physical = .{},
    /// First-run card: "Install"/"Sign in" arm-then-confirm state, indexed by
    /// `@intFromEnum(provider)` — a timestamp (`ctx.now`) the button stays
    /// armed until; a second click within the window runs the command.
    install_armed_until: [agent_session.provider_count]f64 = @splat(0),
    sign_in_armed_until: [agent_session.provider_count]f64 = @splat(0),
    /// **Install runs the harmless `echo installed`** — what
    /// `ZIGAME_FAKE_INSTALL` does for a live drive, set directly by a test
    /// (a test cannot give its own process an environment variable).
    force_fake_install: bool = false,
    /// Where Open link / Copy link go instead of the browser and the
    /// clipboard — a test's (`LinkRecorder`); null is the real ones.
    link_recorder: ?*LinkRecorder = null,
    /// The newest sign-in console card, by entry index: the one that carries
    /// the tags (a tag is unique in a frame). Found each frame before the list.
    newest_sign_in: ?usize = null,
    /// The newest console card of any kind, the same way: its output's tag.
    newest_console: ?usize = null,
    /// Backing storage for `mention.candidates[i].name`/`.entity` while the
    /// trigger is `.mention`, plus the per-entity "another entity shares this
    /// name" flags. Filled from `ops.listEntities` when a `@` popup OPENS (or
    /// when the world's entity count has changed since), not once per
    /// keystroke: it used to be rebuilt on every frame the popup was open.
    /// Freed when the popup closes and once more in `deinit`; untouched (empty,
    /// no allocation) while the popup is closed or showing `/` commands.
    mention_entities: []ops_api.EntitySummary = &.{},
    mention_duplicate: []bool = &.{},
    /// The one background question in flight, and what its answer is for
    /// (`pumpProbe` polls it once per frame). One at a time: both are started
    /// by a button the card hides while it is armed, and a second click while
    /// one is running is answered with a note instead of a second thread.
    probe: ?*console_card.Probe = null,
    probe_purpose: ProbePurpose = .{ .sign_in = .claude },
    /// Where a console card copies its lines to for drawing, so the process's
    /// mutex is held for a memcpy and not for a card's worth of widgets. A
    /// field, not a local: 32 KB does not belong on the frame's stack, and one
    /// card is drawn at a time.
    console_bytes: [console_scratch_bytes]u8 = undefined,
    console_spans: [console_card.max_lines]console_card.ConsoleProcess.LineSpan = undefined,
    /// `World.entityCount()` when `mention_entities` was filled. A spawn or a
    /// destroy while the popup is open refreshes it; a *rename* does not (the
    /// count is unchanged), which costs one stale row until the popup reopens.
    mention_entity_count: usize = 0,

    // ─── The checkpoint history ───────────────
    /// The checkpoints, versions and forks as the strip and the `/history`
    /// sheet draw them. Rebuilt **only** when `Session.historyRevision()`
    /// moves — a checkpoint, an undo, a rollback, a fork — and borrowed every
    /// frame in between. There is no push and no subscription.
    history: history_cards.Model = .{},
    versions: []const history_cards.VersionRow = &.{},
    forks: []const history_cards.ForkRow = &.{},
    /// The branch every fork is measured against (`ForkList.main_line`), in
    /// `side_arena`: the Forks tab's first row, and the way back from a fork.
    main_line: []const u8 = "",
    /// Files a rollback or a switch kept instead of deleting. Listed at the
    /// top of the sheet, because a set nobody can see is a set nobody restores.
    aside: []const history_cards.AsideRow = &.{},
    /// Owns every string in the checkpoint model; reset on each rebuild.
    history_arena: std.heap.ArenaAllocator,
    /// Owns the versions, the forks and the kept-aside sets. A second arena so
    /// the two can be rebuilt independently — the strip needs the checkpoints
    /// on every history op, and the other three only when the sheet is open.
    side_arena: std.heap.ArenaAllocator,
    /// The revision the model was built from; null before the first build.
    history_revision: ?u32 = null,
    /// The revision the sheet's three lists were built from.
    side_revision: ?u32 = null,
    /// What `history` refused with, in words, or "" — a detached HEAD or a
    /// half-finished merge is a state the strip must NAME rather than draw an
    /// empty list for (`History.checkHealth`, docs/HISTORY.md → "Safety").
    history_problem: []const u8 = "",
    /// The problem is that this project has no history, and one can begin
    /// (`chat_history_sheet.drawNoHistory`).
    history_missing: bool = false,
    /// Why the last try to begin one did not work, or "".
    history_start_problem: []const u8 = "",
    /// `/ui-dump`: the pending capture of the editor's own layout
    /// (docs/TESTING.md -> "The UI dump and lint"). Idle unless the command
    /// armed it.
    ui_dump: ui_dump_mod.LiveDump = .{},
    /// The `/history` sheet, or null when it is closed.
    sheet: ?HistorySheet = null,
    /// **`/assets` asked for**, waiting for `Shell.update` to hand it to the
    /// preview pane, which owns the sheet (it floats over the PICTURE, not over
    /// the chat column). Same shape as the recording offer: the chat records
    /// what was asked for and the shell moves it across.
    assets_request: ?AssetsRequest = null,
    /// `/input` or `/settings`, waiting to be taken by the shell.
    sheet_request: ?SheetRequest = null,
    /// The subwindow the sheet floats OVER, remembered while it is open. dvui
    /// focuses subwindows, so the frame the sheet goes away has to give the
    /// keyboard back to this one (`draw`).
    sheet_subwindow: ?dvui.Id = null,
    /// The checkpoint timeline is open (`chat_top_row.drawHistoryPopover`),
    /// hanging from the history button's rect (window logical coordinates).
    history_popover_open: bool = false,
    history_anchor: dvui.Rect = .{},
    /// Thumbnail PNG bytes by short sha, loaded on demand and never evicted
    /// (`history_thumbs.Cache` — dvui keys its texture cache on the bytes'
    /// pointer, so a cache that reallocated would show the wrong picture).
    thumbs: history_thumbs.Cache,
    /// **The project's example prompts** (`prompts.json`), offered as chips
    /// while the chat is empty (`prompt_chips.zig`). Read when the pane opens
    /// and again on `/clear`.
    example_prompts: prompts_mod.Prompts = .{},
    /// When the chat was last written (`saveChat`), on the awake clock.
    chat_saved_ms: i64 = 0,
    /// `/tour` asked for a walk of the tour, waiting for the shell, which owns
    /// it (`tour.zig`).
    tour_requested: ?tour_steps.Request = null,
    /// **The first-open trust card**, until the person answers it
    /// (`trust_card.zig`): the project
    /// runtime hands it over; the agent CLI starts only once it is answered.
    trust_prompt: ?*trust_card.Prompt = null,
    /// **The editor's version check** (`update_notice.zig`): its `editor.json`
    /// state, handed over by the shell every frame; null (a test's pane, the
    /// UI dump) shows neither the question nor the line.
    update_check: ?*engine_release.State = null,
    /// The first launch's question is up for this run (it was marked asked
    /// the moment it showed).
    update_question: bool = false,
    /// **The offers over the composer** (`tip_line.zig`): the moments seen so
    /// far and the line on screen.
    tip_watch: tip_line.Watch = .{},
    /// "New in 1.1" is up for this run (`whats_new.zig`; it was kept as seen
    /// the moment it showed).
    news_card: whats_new.Card = .none,

    /// Build the pane over the agent host.
    pub fn initLive(allocator: std.mem.Allocator, session: *Session, agent: *AgentSession) ChatPane {
        var pane: ChatPane = .{
            .allocator = allocator,
            .session = session,
            .convo = Conversation.init(allocator),
            .mode = .{ .live = agent },
            // What was logged before there was a chat is no turn's.
            .turn_facts = .{ .log_errors_seen = log_buffer.errorCount() },
            .history_arena = .init(allocator),
            .side_arena = .init(allocator),
            .thumbs = .init(allocator),
        };
        pane.loadPrompts();
        return pane;
    }

    /// Build the pane with the scripted conversation.
    pub fn initDemo(allocator: std.mem.Allocator, session: *Session) !ChatPane {
        var pane: ChatPane = .{
            .allocator = allocator,
            .session = session,
            .convo = Conversation.init(allocator),
            .mode = .{ .demo = .{} },
            .history_arena = .init(allocator),
            .side_arena = .init(allocator),
            .thumbs = .init(allocator),
        };
        errdefer pane.convo.deinit();
        try pane.mode.demo.populate(allocator, &pane.convo);
        pane.loadPrompts();
        return pane;
    }

    /// Read the project's `prompts.json` into `example_prompts`. A missing
    /// or unusable file is no chips (`zigame check` says why), and so is a
    /// template's three in a game that is no longer that template
    /// (`templates.outgrownPrompts`): never another game's suggestions.
    pub fn loadPrompts(self: *ChatPane) void {
        self.example_prompts = .{};
        const bytes = self.session.project.readFile(self.allocator, prompts_mod.file_name, prompts_mod.max_file_bytes) catch return;
        defer self.allocator.free(bytes);
        const held = prompts_mod.parse(self.allocator, bytes) catch return;
        const outgrown = templates.outgrownPrompts(self.allocator, &held, self.session.project.defaultScenePath()) catch return;
        if (outgrown == null) self.example_prompts = held;
    }

    /// Whether anyone has written in this pane yet (the chips' "empty chat").
    pub fn hasUserMessage(self: *const ChatPane) bool {
        for (self.convo.entries.items) |entry| {
            if (entry == .user) return true;
        }
        return false;
    }

    /// **Put an example prompt in the composer**, and the keyboard with it —
    /// never send it: that is the person's Enter (`prompt_chips.zig`). Only
    /// into an EMPTY composer, which is also the only time a chip is drawn.
    pub fn fillComposer(self: *ChatPane, text: []const u8) void {
        if (!self.composerIsEmpty()) return;
        if (text.len >= self.composer_buffer.len) return;
        @memcpy(self.composer_buffer[0..text.len], text);
        @memset(self.composer_buffer[text.len..], 0);
        chat_composer.focusComposerEnd(self);
    }

    /// Whether there is an agent to talk to, and whether Claude Code is one that
    /// could be chosen: what the sheet "What zigame can do" says of them.
    pub fn agentsHere(self: *const ChatPane) struct { any: bool, claude_code: bool } {
        const agent = switch (self.mode) {
            .live => |agent| agent,
            .demo => return .{ .any = true, .claude_code = true },
        };
        return .{ .any = agent.available(), .claude_code = self.providerExecutable(agent, .claude) != null };
    }

    /// What the person still has to do before there is an agent to talk to: the
    /// card in the chat is where they do it (`chat_setup.zig`).
    pub fn agentNeed(self: *const ChatPane) AgentNeed {
        if (!self.agentsHere().any) return .install;
        if (self.setupCardShown()) return .sign_in;
        return if (self.agentIsDown()) .restart else .nothing;
    }

    /// Whether there is an agent and it does not run: a row in the place of the
    /// chat box says so, and starts it again (`chat_composer.drawFooter`).
    pub fn agentIsDown(self: *const ChatPane) bool {
        const agent = switch (self.mode) {
            .live => |agent| agent,
            .demo => return false,
        };
        return agent.available() and (agent.status == .exited or agent.status == .stopped);
    }

    /// **Words the tour offers, in the chat box**: as they are in an empty one,
    /// else after what is typed there. Never sent: that is the person's Enter.
    pub fn offerWords(self: *ChatPane, text: []const u8) void {
        if (self.composerIsEmpty()) self.fillComposer(text) else self.insertIntoComposer(text);
    }

    /// **The editor is closing**: what the agent said since the last frame
    /// joins the chat, and the chat is written.
    pub fn keepLast(self: *ChatPane) void {
        const agent = switch (self.mode) {
            .live => |agent| agent,
            .demo => return,
        };
        agent.closing = true;
        self.closing = true;
        defer self.turn_end.free(agent, self.allocator);
        while (true) {
            const kept = self.turn_end.waits();
            const events = self.turn_end.take(agent, self.allocator, false) catch |err| break log.warn("the agent's last words were not read: {s}", .{@errorName(err)});
            for (events) |event| self.fold(agent, event) catch |err| log.err("agent event not applied: {s}", .{@errorName(err)});
            if (!kept) break;
        }
        self.saveChat();
    }

    /// **The turn the editor closed in the middle of ends**, once the agent has
    /// stopped: as Stop ends one, so what it changed has its checkpoint.
    pub fn endClosedTurn(self: *ChatPane) void {
        const agent = switch (self.mode) {
            .live => |agent| agent,
            .demo => return,
        };
        if (!self.busy) return;
        self.fold(agent, .{ .result = .{
            .ok = false,
            .text = chat_fold.closed_text,
            .num_turns = 0,
            .cost_usd = 0,
            .duration_ms = 0,
            .session_id = "",
        } }) catch |err| log.err("the turn the editor closed in was not checkpointed: {s}", .{@errorName(err)});
    }

    /// **Put back what was said before the project was closed**
    /// (`chat_log.zig`). The caller has seen that the project is trusted.
    pub fn restoreChat(self: *ChatPane) void {
        if (self.mode != .live) return;
        self.turn = @max(self.turn, chat_log.restore(self.allocator, &self.session.project, &self.convo));
    }

    /// Write the chat where `restoreChat` finds it.
    pub fn saveChat(self: *ChatPane) void {
        if (self.mode != .live) return;
        self.chat_saved_ms = std.Io.Timestamp.now(self.session.io, .awake).toMilliseconds();
        chat_log.save(self.allocator, &self.session.project, &self.convo, self.turn);
    }

    /// What the tour was asked for since the last call (`Tour.follow`).
    pub fn takeTourRequest(self: *ChatPane) ?tour_steps.Request {
        defer self.tour_requested = null;
        return self.tour_requested;
    }

    /// Release the conversation (and the demo's image).
    pub fn deinit(self: *ChatPane) void {
        self.saveChat();
        switch (self.mode) {
            .demo => |*script| script.deinit(self.allocator),
            .live => |agent| self.turn_end.free(agent, self.allocator),
        }
        self.clearMentionEntities();
        self.closeScriptSheet();
        self.closeDocument();
        if (self.probe) |probe| probe.destroy();
        self.probe = null;
        if (self.trust_prompt) |prompt| prompt.destroy();
        self.trust_prompt = null;
        self.blender_card.deinit();
        self.thumbs.deinit();
        self.history_arena.deinit();
        self.side_arena.deinit();
        self.transcript_heights.deinit(self.allocator);
        self.runs.deinit(self.allocator);
        self.reply_pictures.deinit(self.allocator);
        for (self.late_answers.items) |late| {
            self.allocator.free(late.shown);
            self.allocator.free(late.text);
        }
        self.late_answers.deinit(self.allocator);
        self.subagents.deinit(self.allocator);
        self.convo.deinit();
    }

    /// Advance the scripted stream (the live stream needs no animation: text
    /// shows as it arrives).
    pub fn update(self: *ChatPane, dt: f32) void {
        switch (self.mode) {
            .demo => |*script| script.update(&self.convo, dt) catch |err| log.err("stream update failed: {s}", .{@errorName(err)}),
            .live => {},
        }
    }

    /// Drain the agent host and the session's script failures, folding both into
    /// the conversation (once per frame, after the session pumped the mailbox
    /// and the watcher).
    pub fn pumpAgent(self: *ChatPane) void {
        self.pumpScriptErrors();
        // Tripo's jobs: the last click on their card, then one step each.
        self.tripo_card.pump(self.session);
        // `/test` too: its card, when the suite is done.
        self.pumpTests();
        // A recording another zigame made and plays: its verdict.
        self.pumpReplay();
        self.pumpPerfWarnings();
        self.pumpProbe();
        chat_history_actions.pumpHistoryStart(self);
        self.refreshHistory();
        const agent = switch (self.mode) {
            .live => |agent| agent,
            .demo => return,
        };
        if (self.settings_store) |store| agent.followAutoCompact(store.current.agent_compact_tokens, self.isBusy());
        // The person's permission lists: an idle CLI restarts in step.
        agent.followPermissions(self.isBusy());
        // A model or effort chosen through any door (`state_file.writeChoice`).
        _ = agent.followChoice(self.isBusy());
        // A CLI that just started (any of the doors above, or the shell's
        // own spawn): is it signed in? Asked off the frame, once per start.
        self.checkSignInAtStart(agent);
        const events = self.turn_end.take(agent, self.allocator, self.session.blender_jobs.agentCount() > 0) catch |err| {
            log.err("agent poll failed: {s}", .{@errorName(err)});
            return;
        };
        // Before the events: a tool answered from the store is answered before
        // its result arrives, and the line belongs above that result.
        self.pumpAlwaysAllowed(agent);
        self.pumpChosenStyles(agent);
        for (events) |event| self.fold(agent, event) catch |err| log.err("agent event not applied: {s}", .{@errorName(err)});
        // Turbo mode: the policy's answers, the turn that ended, the clock.
        chat_turbo.pump(self, agent, events);
        // A long turn is saved as it goes: closing the editor is not the only
        // way it ends.
        if (self.busy and std.Io.Timestamp.now(self.session.io, .awake).toMilliseconds() - self.chat_saved_ms > chat_save_every_ms) self.saveChat();
        // After the events: the card a wait was for is in the transcript by
        // now, and a turn that just ended frees the agent for late answers.
        self.pumpExpired(agent);
        self.flushLateAnswers(agent);
    }

    /// **The quiet line for what the person always allows**: a tool the
    /// approve bridge answered from the per-user store ran without a card, and
    /// the chat says so — once per tool per turn — with the door to change it.
    fn pumpAlwaysAllowed(self: *ChatPane, agent: *AgentSession) void {
        const names = agent.takeAutoAllowed(self.allocator) catch return;
        defer {
            for (names) |name| self.allocator.free(name);
            self.allocator.free(names);
        }
        for (names) |name| {
            if (self.alreadySaidAlwaysAllowed(name)) continue;
            if (self.always_allowed_said_count < max_always_allowed_said and name.len <= always_allowed_name_bytes) {
                const slot = self.always_allowed_said_count;
                @memcpy(self.always_allowed_said[slot][0..name.len], name);
                self.always_allowed_said_len[slot] = @intCast(name.len);
                self.always_allowed_said_count += 1;
            }
            self.convo.appendSystemFmt("{s} ran without asking: you always allow it in this project (/permissions to change that)", .{name}) catch {};
            self.stick_to_bottom = true;
        }
    }

    /// **A style the person chose, applied without a card**:
    /// one line each time.
    fn pumpChosenStyles(self: *ChatPane, agent: *AgentSession) void {
        const labels = agent.takeChosenStyles(self.allocator) catch return;
        defer self.allocator.free(labels);
        for (labels) |label| {
            self.convo.appendSystemFmt("Applying the art style you chose: {s}", .{label}) catch {};
            self.stick_to_bottom = true;
        }
    }

    fn alreadySaidAlwaysAllowed(self: *const ChatPane, name: []const u8) bool {
        for (0..self.always_allowed_said_count) |index| {
            if (std.mem.eql(u8, self.always_allowed_said[index][0..self.always_allowed_said_len[index]], name)) return true;
        }
        return false;
    }

    /// Turn every script failure the session has not shown yet into an error
    /// card. Stop (and a scene load, which stops first) clears the engine's
    /// list; the feed starts over so the next play session numbers its cards
    /// from one. Costs one slice read and no allocation while nothing fails.
    fn pumpScriptErrors(self: *ChatPane) void {
        // A new run, or the scene reloaded: the view a failure opened on its
        // own is about a world that is gone, so it closes (Run 9: it stayed
        // up, Fix it and all, through every later play). Its card stays in
        // the transcript, and the new run's first failure opens the view
        // again. Before the poll, so that failure is not the one closed.
        const session = self.session;
        if (session.runs != self.seen_runs or session.reloads != self.seen_reloads) {
            self.seen_runs = session.runs;
            self.seen_reloads = session.reloads;
            self.script_sheet_shown = false;
            if (self.script_sheet_auto) self.closeScriptSheet();
        }
        const play_state = self.session.play_state;
        if (play_state != self.last_play_state) {
            self.last_play_state = play_state;
            if (play_state == .stopped) {
                self.script_errors.reset();
                self.script_sheet_shown = false;
            }
        }
        const before = self.convo.entries.items.len;
        self.script_errors.poll(&self.convo, self.session.scriptErrors(), &self.session.world) catch |err| {
            log.err("script error not shown: {s}", .{@errorName(err)});
        };
        if (self.convo.entries.items.len == before) return;
        // The newest card that is one script's failure: its View script is
        // the tagged one, and the FIRST of a play session opens the view on
        // its own — without the keyboard, which the game is still using.
        var index = self.convo.entries.items.len;
        while (index > before) {
            index -= 1;
            const card = switch (self.convo.entries.items[index]) {
                .err => |*value| value,
                else => continue,
            };
            if (card.script == null) continue;
            self.latest_script_card = index;
            if (!self.script_sheet_shown and self.sheet == null and self.script_sheet == null) {
                self.script_sheet_shown = true;
                self.openScriptSheet(index, false);
            }
            break;
        }
    }

    /// Open the read-only script view on the error card at `index`, and
    /// select the entity it failed on — the tree highlights it and the drawer
    /// shows it.
    pub fn openScriptSheet(self: *ChatPane, index: usize, focus: bool) void {
        const card = switch (self.convo.entries.items[index]) {
            .err => |*value| value,
            else => return,
        };
        const script = card.script orelse return;
        self.closeScriptSheet();
        self.sheet = null;
        var sheet = script_sheet_mod.Sheet.open(self.allocator, &self.session.project, .{
            .path = script.path,
            .line = script.line,
            .message = card.message,
            .context = card.context,
            .entity = script.entity,
            .entity_name = script.entity_name,
            .prompt = card.prompt,
        }) catch |err| {
            log.err("script view not opened: {s}", .{@errorName(err)});
            return;
        };
        sheet.focus_on_open = focus;
        sheet.fix_requested = card.fix_requested;
        self.script_sheet = sheet;
        // Only a failure opens it without the keyboard; View script focuses.
        self.script_sheet_auto = !focus;
        // Selected either way — the error opening it on its own too: the
        // preview outlines the entity and the drawer shows it. Only the
        // KEYBOARD is left where it was when nobody clicked.
        if (self.selection) |selection| selection.set(script.entity);
    }

    pub fn closeScriptSheet(self: *ChatPane) void {
        if (self.script_sheet) |*sheet| sheet.deinit();
        self.script_sheet = null;
        self.script_sheet_auto = false;
    }

    /// Turn every perf warning the session raised and this pane has not shown
    /// into a card. One slice read and
    /// no allocation on a frame without a new warning.
    fn pumpPerfWarnings(self: *ChatPane) void {
        self.perf_warnings.poll(&self.convo, self.session.perf.warningList()) catch |err| {
            log.err("perf warning not shown: {s}", .{@errorName(err)});
        };
    }

    // ─── The checkpoint history (docs/HISTORY.md → "What the editor polls") ──

    // The history, read and acted on: `chat_history_actions.zig`.
    const refreshHistory = chat_history_actions.refreshHistory;
    pub const ensureSideLists = chat_history_actions.ensureSideLists;
    pub const rebuildSideLists = chat_history_actions.rebuildSideLists;
    pub const rebuildHistory = chat_history_actions.rebuildHistory;
    const historyProblemText = chat_history_actions.historyProblemText;
    pub const applyHistory = chat_history_actions.applyHistory;
    pub const planHistory = chat_history_actions.planHistory;
    pub const planRestoreAside = chat_history_actions.planRestoreAside;
    pub const applyHistoryConfirm = chat_history_actions.applyHistoryConfirm;
    pub const runHistoryAction = chat_history_actions.runHistoryAction;
    const asidePrefix = chat_history_actions.asidePrefix;
    pub const reportHistoryFailure = chat_history_actions.reportHistoryFailure;
    pub const applyStartHistory = chat_history_actions.applyStartHistory;
    pub const applyRedo = chat_history_actions.applyRedo;
    pub const applyUndo = chat_history_actions.applyUndo;
    pub const applySaveVersion = chat_history_actions.applySaveVersion;
    pub const applyDeleteVersion = chat_history_actions.applyDeleteVersion;
    pub const applyFork = chat_history_actions.applyFork;
    pub const applyCompare = chat_history_actions.applyCompare;
    pub const applyMakeMainLine = chat_history_actions.applyMakeMainLine;
    pub const applyKeepBoth = chat_history_actions.applyKeepBoth;
    const versionProblemText = chat_history_actions.versionProblemText;

    /// A screenshot was taken (by the preview's button or the agent): the next
    /// turn's context names it.
    pub fn noteScreenshot(self: *ChatPane, path: []const u8) void {
        self.last_screenshot = self.convo.own(path) catch null;
    }

    /// Submit `text` as if typed (`zigame editor --say`).
    pub fn say(self: *ChatPane, text: []const u8) void {
        self.sendTurn(std.mem.trim(u8, text, " \t\r\n"));
    }

    /// True while a turn is in flight (the composer shows Stop).
    pub fn isBusy(self: *const ChatPane) bool {
        return switch (self.mode) {
            .demo => |*script| script.isStreaming(),
            .live => self.busy,
        };
    }

    // ─── Events → entries ────────────────────────────────────────────────────

    // Agent events folded into the conversation: `chat_fold.zig`.
    pub const fold = chat_fold.fold;
    pub const turnLimitNote = chat_fold.turnLimitNote;
    pub const closeStream = chat_fold.closeStream;
    pub const checkpointTurn = chat_fold.checkpointTurn;
    pub const measuredTurnMs = chat_fold.measuredTurnMs;
    pub const offerNextSteps = chat_fold.offerNextSteps;
    pub const projectHasPlayTests = chat_fold.projectHasPlayTests;
    pub const appendPlanCard = chat_fold.appendPlanCard;
    pub const noteTurnStart = chat_fold.noteTurnStart;
    pub const toolPrefix = chat_fold.toolPrefix;
    pub const providerName = chat_fold.providerName;
    pub const noteToolResult = chat_fold.noteToolResult;
    pub const toolSummary = chat_fold.toolSummary;
    pub const prettyJson = chat_fold.prettyJson;
    pub const toolDetails = chat_fold.toolDetails;
    pub const isEngineTool = chat_fold.isEngineTool;
    pub const parseQuestions = chat_fold.parseQuestions;
    pub const questionAnswersJson = chat_fold.questionAnswersJson;
    pub const ownWords = chat_fold.ownWords;
    pub const foldEventForTest = chat_fold.foldEventForTest;
    /// The subagent groups and the lane views, joined (`shell.zig`, each frame).
    pub const joinLaneViews = chat_subagents.joinViews;

    // ─── Drawing ─────────────────────────────────────────────────────────────

    // The composer and sending a turn: `chat_composer.zig`.
    pub const composerIsEmpty = chat_composer.composerIsEmpty;
    pub const openCommandLine = chat_composer.openCommandLine;
    pub const insertIntoComposer = chat_composer.insertIntoComposer;
    pub const toggleAgentPicker = chat_model_picker.toggleAgentPicker;
    const drawFooter = chat_composer.drawFooter;
    pub const suggestion_tags = chat_composer.suggestion_tags;
    pub const drawSuggestions = chat_composer.drawSuggestions;
    const suggestionBudget = chat_composer.suggestionBudget;
    pub const submit = chat_composer.submit;
    pub const sendTurn = chat_composer.sendTurn;
    const TurnKind = chat_composer.TurnKind;
    pub const sendTurnAs = chat_composer.sendTurnAs;
    const scriptAvailability = chat_composer.scriptAvailability;
    pub const demo_explain_reply = chat_composer.demo_explain_reply;
    pub const applyScript = chat_composer.applyScript;
    pub const interrupt = chat_composer.interrupt;
    pub const playStateLine = chat_composer.playStateLine;
    pub const withContext = chat_composer.withContext;

    /// Draw the pane into the current dvui parent.
    pub fn draw(self: *ChatPane, ctx: *Context) void {
        // ⚠ **Here, not only in `pumpAgent`.** The revision is read once at the
        // top of the frame, before either pane draws — and `Ctrl+Z`, `Ctrl+Y`,
        // a rollback and a checkpoint all happen in the PREVIEW's draw, which
        // runs after the chat's. So the frame that performs a history op drew
        // its strip from the model as it was before the op, and the change
        // appeared on the next frame at the earliest (later still if the frame
        // that follows is the one dvui spends settling a layout). One integer
        // compare in front of the strip closes it: the editor draws every frame
        // twice — a settle pass and a visible one — so re-reading it here means
        // the VISIBLE pass of the very frame the op completed already has the
        // new row.
        self.convo.flushStaleTextures();
        self.refreshHistory();
        self.pollUiDump();
        chat_composer.giveCaret(self, ctx);
        // The paperclip: its picker's answer, and a click last frame.
        chat_attach.poll(self);
        if (self.attach_clicked) {
            self.attach_clicked = false;
            chat_attach.open(self, ctx);
        }
        const theme = ds.tokens.current;
        var root = dvui.box(@src(), .{ .dir = .vertical }, .{
            .expand = .both,
            .background = true,
            .color_fill = .{ .color = theme.surface_0 },
            .border = .{ .w = layout.snap(theme.border_width) },
            .color_border = .{ .color = theme.border_subtle },
        });
        defer root.deinit();
        {
            // Where the agent picker hangs when opened by its key: the column's top.
            const top = dvui.windowRectScale().rectFromPhysical(root.data().rectScale().r);
            self.top_anchor = .{ .x = top.x + 8, .y = top.y, .w = 0, .h = 0 };
        }
        // Esc, before ANY widget of this pane draws — the composer's entry and
        // the sheet's filter both claim navigation keys the moment they have
        // focus (the same rule that keeps Home/End from reaching the preview's
        // handler), so the only place a pane-level key can be taken is ahead of
        // all of them.
        self.consumeSheetKeys();
        self.consumeDocumentKeys();
        // One overlay over the WHOLE column, so a transient sheet floats over
        // the strip and the composer too (never chrome). It used to wrap
        // only the message list, which left the sheet the message area's height
        // — about 44 logical pixels of list in a 411-pixel-tall window, seen
        // live. A sheet that cannot show a row is not a sheet.
        var area = dvui.overlay(@src(), .{ .expand = .both });
        // The column's own rect, in physical pixels: the sheet is a subwindow
        // (see `drawHistorySheet`) and a subwindow is placed by hand, not by
        // the layout that contains it.
        const column_rect = area.data().rectScale().r;
        defer area.deinit();
        // ⚠ **The column is drawn INSIDE the glass bracket, and the sheet after
        // it but still inside** (ds `widgets/glass.zig`): an open bracket is
        // what makes dvui defer the backdrop's drawing, so a panel drawn after
        // `scene.end()` is painted first and then covered by the replayed
        // background — invisible, with no error.
        var scene_plan = ds.glassScene(@src()).witness(self.glassWitness());
        if (theme_dvui.backdropCapture() and (self.sheet != null or self.script_sheet != null or self.document != null)) {
            scene_plan = scene_plan.rect(dvui.windowRectScale().rectFromPhysical(column_rect));
        }
        const glass = glass_capture.begin(scene_plan);
        const scene = glass.handle;
        {
            var column = dvui.box(@src(), .{ .dir = .vertical }, .{ .expand = .both });
            defer column.deinit();
            self.drawTopRow();
            // The lines over the conversation, in a stack of their own: the
            // top row is a tool bar of their height, and as three siblings
            // ui_lint's column rule read them as rows of one grid.
            if (chat_turbo.lineShown(self) or update_notice.lineShown(self)) {
                var lines = dvui.box(@src(), .{ .dir = .vertical }, .{ .expand = .horizontal });
                defer lines.deinit();
                // Turbo mode: no one at the keyboard, and what the policy did.
                chat_turbo.drawLine(self);
                // A newer zigame is out (the daily check is on), last and quiet.
                update_notice.drawLine(self);
            }
            self.drawMessages(ctx);
            self.drawFooter();
        }
        // The completion popup floats over the column, above the composer.
        if (self.mention != null) self.drawMentionPopup(self.popup_anchor, column_rect);
        // The popovers float over everything: the timeline under the history
        // button, the agent picker under whatever opened it.
        self.drawHistoryPopover();
        self.drawAgentPicker();
        if (self.sheet != null) {
            self.drawHistorySheet(ctx, column_rect, scene);
        } else if (self.script_sheet) |*script| {
            const column_window = dvui.subwindowCurrentId();
            const action = script_sheet_mod.draw(script, column_rect, scene, self.scriptAvailability());
            if (action != .none) self.queue(.{ .script_action = action });
            // Only a view that HAS the keyboard hands it back when it closes:
            // one an error opened on its own never took it from the game.
            if (dvui.focusedSubwindowId() != column_window) self.sheet_subwindow = column_window;
        } else if (self.document != null) {
            self.drawDocument(column_rect, scene);
        } else if (self.sheet_subwindow) |parent| {
            // The sheet closed: hand the keyboard back to the column, or every
            // key goes to a subwindow that no longer exists and the composer
            // silently stops typing (dvui targets keys at the FOCUSED
            // subwindow's focused widget).
            dvui.focusSubwindow(parent, null);
            self.sheet_subwindow = null;
        }
        glass.end();
        self.applyFollowups();
    }

    /// What re-blurs the sheet's backdrop at once: a card more in the column, a
    /// checkpoint more in the strip. A reply that streams in is in the blur a
    /// moment later (`glass_capture.zig`: no capture gets old).
    fn glassWitness(self: *const ChatPane) u64 {
        var hash = std.hash.Wyhash.init(0);
        const revision = self.history_revision orelse 0;
        hash.update(std.mem.asBytes(&revision));
        const cards = self.convo.entries.items.len;
        hash.update(std.mem.asBytes(&cards));
        return hash.final();
    }

    // The top row and its timeline: `chat_top_row.zig`; the agent and model
    // picker: `chat_model_picker.zig`; the history controls:
    // `chat_history_strip.zig`.
    const drawTopRow = chat_top_row.drawTopRow;
    const drawHistoryPopover = chat_top_row.drawHistoryPopover;
    pub const modelPillLabel = chat_composer.modelPillLabel;
    pub const modelPillTooltip = chat_composer.modelPillTooltip;
    pub const planFirstOn = chat_composer.planFirstOn;
    const drawAgentPicker = chat_model_picker.drawAgentPicker;
    pub const historyIcon = chat_history_strip.historyIcon;
    const pointerOver = chat_history_strip.pointerOver;
    pub const drawUndoRedo = chat_history_strip.drawUndoRedo;
    const drawStripDivider = chat_history_strip.drawStripDivider;
    pub const drawThumbnail = chat_history_strip.drawThumbnail;

    // ─── The `/history` sheet ────────────────────────────────────────────────

    // The history sheet: `chat_history_sheet.zig`.
    const drawHistorySheet = chat_history_sheet.drawHistorySheet;
    pub const focusSheet = chat_history_sheet.focusSheet;
    const consumeSheetKeys = chat_history_sheet.consumeSheetKeys;

    // ─── Files and pictures in the chat ──────────────────────────────────────

    // The document sheet and the links that open it: `chat_documents.zig`.
    pub const openDocument = chat_documents.openDocument;
    pub const openScreenshot = chat_documents.openScreenshot;
    pub const closeDocument = chat_documents.closeDocument;
    const consumeDocumentKeys = chat_documents.consumeDocumentKeys;
    const drawDocument = chat_documents.drawDocument;
    pub const applyDocument = chat_documents.applyDocument;
    pub const drawNoHistory = chat_history_sheet.drawNoHistory;
    pub const drawCheckpointRows = chat_history_sheet.drawCheckpointRows;
    pub const drawAsideRows = chat_history_sheet.drawAsideRows;
    pub const drawCheckpointRow = chat_history_sheet.drawCheckpointRow;
    const rowTag = chat_history_sheet.rowTag;
    pub const history_row_changes_tag = chat_history_sheet.history_row_changes_tag;
    pub const history_filter_tag = chat_history_sheet.history_filter_tag;
    const rowChangesOpen = chat_history_sheet.rowChangesOpen;
    pub const toggleRowChanges = chat_history_sheet.toggleRowChanges;
    const openNameField = chat_history_sheet.openNameField;
    const drawRowBadges = chat_history_sheet.drawRowBadges;
    pub const drawVersionField = chat_history_sheet.drawVersionField;
    pub const drawVersionRows = chat_history_sheet.drawVersionRows;
    pub const drawForkRows = chat_history_sheet.drawForkRows;
    pub const drawMainLineRow = chat_history_sheet.drawMainLineRow;

    // The transcript: `chat_transcript.zig`.
    const drawMessages = chat_transcript.drawMessages;
    pub const snappedCell = chat_transcript.snappedCell;
    pub const drawEntries = chat_transcript.drawEntries;
    const TranscriptRows = chat_transcript.TranscriptRows;
    const entryRowSrc = chat_transcript.entryRowSrc;
    pub const entryRow = chat_transcript.entryRow;
    pub const drawEntry = chat_transcript.drawEntry;
    pub const drawThinkingCard = chat_transcript.drawThinkingCard;
    const drawTodoCard = chat_transcript.drawTodoCard;
    const error_lead_width = chat_transcript.error_lead_width;
    pub const drawErrorCard = chat_transcript.drawErrorCard;

    // The setup card and its console cards: `chat_setup.zig`.
    pub const drawFirstRun = chat_setup.drawFirstRun;
    pub const setupCardShown = chat_setup.setupCardShown;
    pub const drawProviderRow = chat_setup.drawProviderRow;
    pub const drawInstallButton = chat_setup.drawInstallButton;
    pub const drawSignInButton = chat_setup.drawSignInButton;
    pub const startInstall = chat_setup.startInstall;
    pub const fakeInstall = chat_setup.fakeInstall;
    pub const runInstallCommand = chat_setup.runInstallCommand;
    pub const startProbe = chat_setup.startProbe;
    const pumpProbe = chat_setup.pumpProbe;
    const signInAnswer = chat_setup.signInAnswer;
    pub const startSignIn = chat_setup.startSignIn;
    pub const startConsole = chat_setup.startConsole;
    const commandStyle = chat_setup.commandStyle;
    pub const drawConsoleCard = chat_setup.drawConsoleCard;
    pub const drawSignInHelp = chat_setup.drawSignInHelp;
    pub const consoleExited = chat_setup.consoleExited;
    pub const openBlenderCard = chat_setup.openBlenderCard;
    pub const startBlenderSetup = chat_setup.startBlenderSetup;
    pub const noteBlenderStatus = chat_setup.noteBlenderStatus;
    pub const sendConsoleCode = chat_setup.sendConsoleCode;
    pub const handOverLink = chat_setup.handOverLink;
    pub const providerExecutable = chat_setup.providerExecutable;
    pub const checkAgain = chat_setup.checkAgain;
    pub const startAgentFromCard = chat_setup.startAgentFromCard;
    pub const checkSignInAtStart = chat_setup.checkSignInAtStart;
    pub const signInAgain = chat_setup.signInAgain;
    pub const noteSignInFailed = chat_setup.noteSignInFailed;

    // ─── Thinking and plan cards ─

    // ─── The confirmation card (docs/HISTORY.md → "The confirmation card") ───

    // The history cards in the transcript: `chat_history_cards.zig`.
    pub const drawHistoryConfirmCard = chat_history_cards.drawHistoryConfirmCard;
    const confirmIcon = chat_history_cards.confirmIcon;
    const drawConfirmFiles = chat_history_cards.drawConfirmFiles;
    pub const drawComparisonCard = chat_history_cards.drawComparisonCard;
    const drawSceneEntityLine = chat_history_cards.drawSceneEntityLine;

    // The play-test cards: `chat_play_cards.zig`.
    pub const drawTestRunCard = chat_play_cards.drawTestRunCard;
    pub const drawTestFailure = chat_play_cards.drawTestFailure;
    pub const drawPerfWarningCard = chat_play_cards.drawPerfWarningCard;
    pub const drawEventsCard = chat_play_cards.drawEventsCard;
    pub const isNewestRecording = chat_play_cards.isNewestRecording;
    pub const drawRecordingCard = chat_play_cards.drawRecordingCard;
    pub const drawPlayChangesCard = chat_play_cards.drawPlayChangesCard;
    pub const keep_button_tag = chat_play_cards.keep_button_tag;
    pub const test_select_tag = chat_play_cards.test_select_tag;
    pub const test_fix_tag = chat_play_cards.test_fix_tag;
    pub const view_script_tag = chat_play_cards.view_script_tag;
    pub const takeSheetRequest = chat_play_cards.takeSheetRequest;
    pub const takeAssetsRequest = chat_play_cards.takeAssetsRequest;
    pub const offerKeepChanges = chat_play_cards.offerKeepChanges;
    pub const applyPlayChanges = chat_play_cards.applyPlayChanges;
    pub const applyHarness = chat_play_cards.applyHarness;
    pub const testPrompt = chat_play_cards.testPrompt;

    // Card clicks, applied: `chat_followups.zig`.
    pub const agentIsRunning = chat_followups.agentIsRunning;
    pub const queue = chat_followups.queue;
    const applyFollowups = chat_followups.applyFollowups;
    pub const answerTrust = chat_followups.answerTrust;
    pub const applyLive = chat_followups.applyLive;
    pub const plan_rejected_message = chat_followups.plan_rejected_message;
    pub const expired_question_note = chat_followups.expired_question_note;
    pub const late_answers_queued = chat_followups.late_answers_queued;
    pub const late_answers_sent = chat_followups.late_answers_sent;
    pub const sendLateAnswers = chat_followups.sendLateAnswers;
    pub const flushLateAnswers = chat_followups.flushLateAnswers;
    pub const pumpExpired = chat_followups.pumpExpired;
    pub const lateAnswerText = chat_followups.lateAnswerText;
    pub const plan_edit_message = chat_followups.plan_edit_message;
    pub const answerPlan = chat_followups.answerPlan;
    pub const runSuggestion = chat_followups.runSuggestion;
    pub const replaceComposer = chat_followups.replaceComposer;
    pub const errorPrompt = chat_followups.errorPrompt;
    pub const applyDemo = chat_followups.applyDemo;

    // ─── Cheaper, faster turns ─

    // ─── The history followups ─────────────────

    // ─── `/` commands ────────────────────────────────────────────────────────
    // Run directly against `Session`/`ops`, regardless of `mode`: no agent turn,
    // no API cost, and — since they need no live agent — exercised by `--demo`.

    // The built-in and `/` commands: `chat_commands.zig`.
    const pollUiDump = chat_commands.pollUiDump;
    pub const runCommand = chat_commands.runCommand;
    pub const executeCommand = chat_commands.executeCommand;
    pub const runTests = chat_commands.runTests;
    const pumpTests = chat_commands.pumpTests;
    pub const showEvents = chat_commands.showEvents;
    pub const max_replay_cards = chat_commands.max_replay_cards;
    pub const showReplays = chat_commands.showReplays;
    pub const offerRecording = chat_commands.offerRecording;
    pub const followRecordings = chat_commands.followRecordings;
    pub const runReplay = chat_commands.runReplay;
    pub const replayElsewhere = chat_commands.replayElsewhere;
    const pumpReplay = chat_commands.pumpReplay;
    pub const consoleCommands = chat_commands.consoleCommands;
    const runConsoleCommand = chat_commands.runConsoleCommand;
    pub const runLine = chat_commands.runLine;
    pub const slash_request_prefix = chat_commands.slash_request_prefix;
    pub const runSlash = chat_commands.runSlash;
    pub const showSlashDone = chat_commands.showSlashDone;
    pub const answerSlash = chat_commands.answerSlash;
    pub const commandListText = chat_commands.commandListText;

    // ─── The harness in the chat ──

    // ─── `@`/`/` completion popup (mentions.zig) ────────────────────────────

    // The completion popup and mention chips: `chat_mentions.zig`.
    pub const refreshMentionState = chat_mentions.refreshMentionState;
    pub const popupFor = chat_mentions.popupFor;
    pub const refreshMentionEntities = chat_mentions.refreshMentionEntities;
    pub const clearMentionEntities = chat_mentions.clearMentionEntities;
    pub const consumeMentionKeys = chat_mentions.consumeMentionKeys;
    pub const applyPick = chat_mentions.applyPick;
    const drawMentionPopup = chat_mentions.drawMentionPopup;
    const popup_max_width = chat_mentions.popup_max_width;
    const popupLabel = chat_mentions.popupLabel;
    const fitText = chat_mentions.fitText;
    pub const drawMentionChips = chat_mentions.drawMentionChips;
};

/// What the chat header says about the agent, right-hand side.
pub const AgentCaption = struct {
    mcp: []const u8,
    /// This window's known turn costs, summed (`ChatPane.session_cost_usd`).
    cost_usd: f64 = 0,
    /// Turns this window has seen end.
    turns: u32 = 0,
    /// Only a provider that reports money gets a money column.
    reports_cost: bool = false,
    /// This window's reported tokens, summed — shown only where there is no
    /// money column and the provider reported any.
    tokens: u64 = 0,
};

/// "MCP connected · $0.38 · 1 turn", or
/// "MCP configured · 58.9k tokens · 2 turns". The model is not in it: the title
/// bar's caption and the composer's pill, which are where it is chosen, name it.
///
/// The plural is the point: the header read "1 turns" for the whole of the
/// Phase 7 gate, and a line that cannot count to one is read as sloppiness
/// about the numbers beside it. Pure, so the wording is a test rather than a
/// screenshot.
pub fn agentCaption(buffer: []u8, caption: AgentCaption) []const u8 {
    const turns_word: []const u8 = if (caption.turns == 1) "turn" else "turns";
    if (caption.turns == 0) return caption.mcp;
    var writer = std.Io.Writer.fixed(buffer);
    writer.print("{s} · ", .{caption.mcp}) catch return caption.mcp;
    if (caption.reports_cost) {
        turn_summary.writeMoney(&writer, caption.cost_usd) catch return caption.mcp;
        writer.writeAll(" · ") catch return caption.mcp;
    } else if (caption.tokens > 0) {
        turn_summary.writeTokens(&writer, caption.tokens) catch return caption.mcp;
        writer.writeAll(" · ") catch return caption.mcp;
    }
    writer.print("{d} {s}", .{ caption.turns, turns_word }) catch return caption.mcp;
    return writer.buffered();
}

/// A plan's card title and body: its first line when that is a markdown
/// heading (the title, without the `#`s), else "The agent's plan" over the
/// whole text.
pub fn splitPlan(plan: []const u8) struct { title: []const u8, body: []const u8 } {
    const default_title = "The agent's plan";
    const trimmed = std.mem.trim(u8, plan, " \t\r\n");
    const end = std.mem.indexOfScalar(u8, trimmed, '\n') orelse trimmed.len;
    const first = std.mem.trimEnd(u8, trimmed[0..end], " \t\r");
    if (!std.mem.startsWith(u8, first, "#")) return .{ .title = default_title, .body = trimmed };
    const heading = std.mem.trim(u8, std.mem.trimStart(u8, first, "#"), " \t");
    const rest = std.mem.trim(u8, trimmed[end..], " \t\r\n");
    return .{ .title = if (heading.len > 0) heading else default_title, .body = rest };
}

/// Plain text that wraps instead of ellipsizing (a dvui label does the latter);
/// error messages and Lua tracebacks are both longer than the pane is wide.
pub fn drawWrapped(src: std.builtin.SourceLocation, text: []const u8, text_font: dvui.Font, color: dvui.Color) void {
    var wrapped = dvui.textLayout(src, .{ .break_lines = true }, .{
        .expand = .horizontal,
        .background = false,
        .padding = dvui.Rect.all(0),
        .margin = dvui.Rect.all(0),
        .font = text_font,
        .color_text = .{ .color = color },
    });
    defer wrapped.deinit();
    wrapped.addText(text, .{});
}

pub fn stringField(object: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    const value = object.get(key) orelse return null;
    return switch (value) {
        .string => |string| string,
        else => null,
    };
}

/// The engine's own tools lose their prefix; another server's keep the server
/// in the name; built-ins are unchanged. `prefix` is the live provider's
/// (`api.Capabilities.tool_name_prefix`): `mcp__zigame__spawn` → `spawn` under
/// Claude Code and Antigravity, `zigame__spawn` → `spawn` under Codex and Gemini.
pub fn displayToolName(prefix: []const u8, raw: []const u8) []const u8 {
    if (prefix.len > 0 and std.mem.startsWith(u8, raw, prefix)) return raw[prefix.len..];
    if (std.mem.startsWith(u8, raw, "mcp__")) {
        const rest = raw["mcp__".len..];
        // Codex's PermissionRequest hook names an engine tool the Claude way
        // (`mcp__zigame__destroy`) although its stream says `zigame__destroy`.
        if (prefix.len > 0 and std.mem.startsWith(u8, rest, prefix) and rest.len > prefix.len) return rest[prefix.len..];
        if (std.mem.indexOf(u8, rest, "__")) |split| {
            if (split > 0 and split + 2 < rest.len) return raw["mcp__".len..];
        }
    }
    return raw;
}

/// `text` on one line (newlines and tabs become spaces), at most `max_len`
/// bytes with an ellipsis, cut at a code point boundary. Allocated from `arena`.
pub fn clipLine(arena: std.mem.Allocator, text: []const u8, max_len: usize) ![]const u8 {
    const clipped = clipBytes(text, max_len);
    const out = try arena.alloc(u8, clipped.len + if (clipped.len < text.len) "…".len else 0);
    for (clipped, 0..) |byte, index| out[index] = if (byte == '\n' or byte == '\r' or byte == '\t') ' ' else byte;
    if (clipped.len < text.len) @memcpy(out[clipped.len..], "…");
    return out;
}

/// The first `max_len` bytes of `text`, cut at a code point boundary.
pub fn clipBytes(text: []const u8, max_len: usize) []const u8 {
    if (text.len <= max_len) return text;
    var cut = max_len;
    while (cut > 0 and (text[cut] & 0xC0) == 0x80) cut -= 1;
    return text[0..cut];
}

test "displayToolName strips whichever prefix the live provider uses" {
    const claude_prefix = default_engine_tool_prefix;
    try std.testing.expectEqualStrings("spawn", displayToolName(claude_prefix, "mcp__zigame__spawn"));
    try std.testing.expectEqualStrings("Bash", displayToolName(claude_prefix, "Bash"));
    try std.testing.expectEqualStrings("other__tool", displayToolName(claude_prefix, "mcp__other__tool"));

    // Codex and Gemini name the same tool without the `mcp__` wrapper.
    try std.testing.expectEqualStrings("spawn", displayToolName("zigame__", "zigame__spawn"));
    // A tool from another server still shows which server it came from.
    try std.testing.expectEqualStrings("other__tool", displayToolName("zigame__", "other__tool"));
    // The Claude prefix must not strip a Codex name, or the card would lie.
    try std.testing.expectEqualStrings("zigame__spawn", displayToolName(claude_prefix, "zigame__spawn"));
    // Codex's PermissionRequest hook names an engine tool the Claude way
    // (captured on 0.155: `mcp__zigame__list_entities`): the approval card
    // still says just the tool.
    try std.testing.expectEqualStrings("destroy", displayToolName("zigame__", "mcp__zigame__destroy"));
    try std.testing.expectEqualStrings("other__tool", displayToolName("zigame__", "mcp__other__tool"));
}

test "the header counts to one" {
    var buffer: [160]u8 = undefined;
    // "1 turns" for a whole gate run.
    try std.testing.expectEqualStrings(
        "MCP connected · $0.38 · 1 turn",
        agentCaption(&buffer, .{ .mcp = "MCP connected", .cost_usd = 0.38, .turns = 1, .reports_cost = true }),
    );
    try std.testing.expectEqualStrings(
        "MCP connected · $1.20 · 2 turns",
        agentCaption(&buffer, .{ .mcp = "MCP connected", .cost_usd = 1.2, .turns = 2, .reports_cost = true }),
    );
    // A provider that reports no money gets no money column…
    try std.testing.expectEqualStrings(
        "MCP configured · 1 turn",
        agentCaption(&buffer, .{ .mcp = "MCP configured", .turns = 1 }),
    );
    // …and before the first turn there is nothing to count.
    try std.testing.expectEqualStrings(
        "MCP configured",
        agentCaption(&buffer, .{ .mcp = "MCP configured" }),
    );
}

test "clipLine flattens newlines and cuts with an ellipsis at a code point boundary" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try std.testing.expectEqualStrings("a b c", try clipLine(arena, "a\nb\tc", 10));
    try std.testing.expectEqualStrings("hé…", try clipLine(arena, "héllo", 3));
    try std.testing.expectEqualStrings("h…", try clipLine(arena, "héllo", 2));
    try std.testing.expectEqualStrings("héllo", try clipLine(arena, "héllo", 6));
}

test {
    // The pane's own draw code, driven through a real dvui frame. A plain
    // `@import` never runs a file's tests and nothing else reaches the
    // harness, so it is named here — and this is the only test in the tree
    // that compiles a pane's `draw` the way `zig build` does.
    _ = @import("pane_test_harness.zig");
    _ = @import("history_sheet_tests.zig");
    // "What changed" on the checkpoint cards (and its pane-harness tests).
    _ = @import("checkpoint_summary.zig");
}

test {
    _ = @import("provider_picker_tests.zig");
    _ = @import("chat_attach_tests.zig");
    _ = @import("chat_commands.zig");
    _ = @import("chat_help_tests.zig");
    _ = @import("chat_top_row_tests.zig");
    _ = @import("chat_model_picker_tests.zig");
    _ = @import("chat_composer_tests.zig");
    _ = @import("agent_parity_tests.zig");
    _ = @import("antigravity_chat_tests.zig");
    // Always allow on the card, kept by the engine across a restart.
    _ = @import("permissions_card_tests.zig");
    // An approval shows everything it approves.
    _ = @import("approval_card_tests.zig");
    _ = @import("approval_text.zig");
    _ = @import("approval_card.zig");
    // The agent's `ask_person` under Codex: the question card, real clicks.
    _ = @import("ask_person_card_tests.zig");
    // A card the bridge stopped waiting on: never left silent.
    _ = @import("expired_card_tests.zig");
}

test {
    // Phase 16's cheaper, faster turns: the model picker, Plan first, the
    // turn's caption and next steps, and a plan turn end to end.
    _ = @import("chat_turn_tests.zig");
    // The setup card as the clean-account live gate met it: Install, sign in.
    _ = @import("setup_card_tests.zig");
    // The next steps after a sign-in error and after a rollback, and what a
    // turn sent while the game plays tells the agent.
    _ = @import("firstrun_chat_tests.zig");
    // Signing the agent in again: at its start, by /login, after a failure.
    _ = @import("reauth_tests.zig");
    // A turn cut off at its step limit: said plainly, checkpointed, Carry on.
    _ = @import("turn_limit_tests.zig");
    // A long turn costs what is on screen: the transcript draws what is in view.
    _ = @import("transcript_window_tests.zig");
    _ = @import("transcript_scroll_tests.zig");
    // The transcript holds still: answers, streams, bursts, resizes.
    _ = @import("chat_scroll_tests.zig");
    _ = @import("chat_scroll_hand_tests.zig");
    _ = @import("chat_scroll_cases_tests.zig");
    _ = @import("chat_motion_tests.zig");
    _ = @import("chat_runs_tests.zig");
    _ = @import("chat_pictures_tests.zig");
}

test {
    // Files and pictures in the chat: the links, the document sheet, the
    // pictures a tool returned.
    _ = @import("chat_viewers_tests.zig");
    _ = @import("document_sheet.zig");
    _ = @import("chat_links.zig");
    _ = @import("chat_images.zig");
    // What was said is there again when the project reopens.
    _ = @import("chat_log.zig");
}

test {
    // Subagents in the chat: each one's group under its Agent call.
    _ = @import("chat_subagents.zig");
}
