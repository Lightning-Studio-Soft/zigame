//! The ops contract's types for the project itself: diagnostics and `check`, checkpoints, the
//! play-mode edit log, native code builds, the agent guide, the checkpoint history.
//!
//! Part of the ops contract, split out of `api.zig`, which re-exports every public name here:
//! callers say `api.<Name>`.
const api = @import("../api.zig");
const private_files = @import("../../project/private_files.zig");

const Entity = api.Entity;
const Error = api.Error;

pub const Severity = enum { err, warn, info };

pub const Diagnostic = struct {
    severity: Severity,
    message: []const u8,
    /// Project-relative file, when the diagnostic points at one.
    path: ?[]const u8 = null,
    line: ?u32 = null,
};

pub const CheckResult = struct {
    ok: bool,
    diagnostics: []const Diagnostic,
};

/// What made a checkpoint, and so which subject prefix it carries
/// (`history.prefix`): a completed agent turn (`agent: `) or a person's direct
/// edit in the editor — a gizmo drag, an inspector change, a drop (`edit: `).
/// The history model reads the kind back off the subject, so these two strings
/// are the only ones the engine may write (docs/HISTORY.md → "Subject prefixes").
pub const CheckpointKind = enum { agent_turn, direct_edit };

pub const CheckpointRequest = struct {
    /// One-line summary used as the commit subject, after the kind's prefix.
    summary: []const u8,
    /// Who is checkpointing. The default keeps every existing caller writing
    /// `agent: <summary>` byte for byte.
    kind: CheckpointKind = .agent_turn,
    /// The picture the History list shows for it: a picture file in the project
    /// (a screenshot already taken), `game`, `editor`, or a saved camera view's
    /// name or slot. Empty: the engine takes one (docs/HISTORY.md → "Pictures").
    /// With nothing left to commit it becomes the last checkpoint's.
    picture: []const u8 = "",
};

/// What became of `CheckpointRequest.picture`. A checkpoint never fails over
/// its picture.
pub const CheckpointPicture = enum {
    /// None was named: the engine takes its own, where there is a GPU.
    automatic,
    /// The named one is the checkpoint's.
    used,
    /// No such file in the project.
    missing,
    /// The file is not a picture this engine reads.
    unreadable,
    /// Neither a picture file nor a saved camera view.
    unknown_view,
    /// A camera was named, and this session has no GPU to draw it.
    no_renderer,

    /// Why the named one was not used, as a sentence for whoever named it;
    /// empty when there is nothing to say. It promises no other picture: the
    /// engine takes its own only where there is a GPU.
    pub fn sentence(self: CheckpointPicture) []const u8 {
        return switch (self) {
            .automatic, .used => "",
            .missing => "no such file in the project, so it was not used",
            .unreadable => "not a PNG or JPEG the engine reads, so it was not used",
            .unknown_view => "not used: name a picture file in the project, game, editor or a saved camera view",
            .no_renderer => "no GPU in this session to draw a camera; name a picture file instead",
        };
    }
};

pub const CheckpointResult = struct {
    /// Full commit sha, or empty when there was nothing to commit.
    commit: []const u8,
    files_changed: u32,
    picture: CheckpointPicture = .automatic,
    /// Only where a history begins: what it leaves out because a key may be in it.
    kept_out: private_files.KeptOut = .{},
};

// ─── Keep what you tuned while playing ─────────────────────
//
// Stop restores the world; what a PERSON tuned in the editor while the scene
// ran (a drawer field, a gizmo drag, a component added or removed) is kept in
// a list on the session, and these three ops settle it. There is no CLI door:
// the list is live session state, like the selection, so one `zigame` process
// could never see the edits another made.

/// Whether a play-mode change writes some fields or takes a component off.
pub const PlayChangeKind = enum { set, remove };

/// One thing a person changed while the scene was playing.
pub const PlayChange = struct {
    entity: Entity,
    /// The entity's name in the world as it is now, or "" when it is gone.
    name: []const u8,
    /// Registered component name ("RigidBody").
    component: []const u8,
    kind: PlayChangeKind,
    /// The partial update `set_component` takes (`{"restitution":0.8}`), or ""
    /// for a removal.
    fields_json: []const u8,
};

/// `list_play_changes`'s answer. Free with `Session.freePlayChanges`.
pub const PlayChangeList = struct {
    /// The scene is still playing (or paused), so the list is still growing;
    /// false is "Stop has happened and this is what Keep would re-apply".
    playing: bool,
    /// More distinct changes were made than the session keeps; the extra ones
    /// reached the live world but cannot be kept.
    overflowed: bool,
    changes: []const PlayChange,
};

/// `keep_play_changes`'s answer. Free with `Session.freeKeptPlayChanges`.
pub const KeptPlayChanges = struct {
    /// Changes re-applied to the stopped scene.
    kept: u32,
    /// Changes that could not be (the entity or the component is gone).
    skipped: u32,
    /// The checkpoint's caption, `Kept 2 play-mode changes`, without the
    /// `edit: ` prefix.
    summary: []const u8,
    /// The checkpoint's full sha, or "" when nothing was kept or it failed.
    commit: []const u8,
    files_changed: u32,
    /// Why the checkpoint failed (no git in the project, say). The world has
    /// the values either way; only the commit is missing.
    checkpoint_error: ?Error = null,
};

/// `build_native`'s request (docs/PROJECT_FORMAT.md → "Native code").
pub const NativeBuildRequest = struct {
    /// Run the compiler even when `src/` has not changed since the last build.
    force: bool = false,
};

/// One native component in `build_native`'s answer.
pub const NativeComponent = struct {
    name: []const u8,
    /// Its described fields, in order (what the scene file and the inspector show).
    fields: []const []const u8,
};

/// `build_native`'s answer. Free with `Session.freeNativeBuildResult`.
pub const NativeBuildResult = struct {
    /// The project has native code (`src/root.zig`, or a packaged library).
    present: bool,
    /// A library is loaded and the last build succeeded.
    ok: bool,
    /// The compiler ran this time (false: that source was built already).
    compiled: bool,
    /// A new library replaced the loaded one, the world kept.
    reloaded: bool,
    /// Project-relative path of the loaded library; empty when none is.
    library: []const u8,
    /// The compiler the last build ran; empty when none has.
    compiler: []const u8,
    /// How long this build (or cache check) took.
    milliseconds: u64,
    /// What the loaded library registers, in registry order.
    components: []const NativeComponent,
    /// What it runs every fixed step, in order.
    systems: []const []const u8,
    /// The compiler's errors as `path:line` diagnostics, plus a system failure
    /// and a stale-build warning when there is one.
    diagnostics: []const Diagnostic,
    /// The last system failure since Play (empty when none): which system, on
    /// which frame, and the panic message.
    fault: []const u8,
};

/// Where a project's agent guide (`AGENTS.md`, `.claude/CLAUDE.md`) stands
/// against THIS engine's descriptions (docs/PROJECT_FORMAT.md → "The agent
/// guide"). `zigame check` warns on the last three; `write_agent_files` fixes
/// every one of them.
pub const AgentGuideState = enum {
    /// No such file.
    missing,
    /// Its stamp names this engine version and this engine's description digest.
    fresh,
    /// Its stamp names another engine version or another digest.
    stale,
    /// Written by an engine from before guides carried a stamp (the whole file
    /// was generated; the old marker promised it would be overwritten).
    legacy,
    /// A file with no zigame block at all: a person's own. Regenerating adds
    /// the block above it and keeps every byte of theirs.
    no_block,
};

/// `write_agent_files`'s answer. Nothing to free: every field is a value.
pub const AgentFilesResult = struct {
    /// What `AGENTS.md` was before this write.
    before: AgentGuideState,
    /// The MCP port written into `.mcp.json` and the guide (the one
    /// `.mcp.json` already named, else the engine default).
    port: u16,
    /// The digest stamped into the guide: every description it is built from.
    digest: u64,
    /// Bytes of the generated block — what the agent reads every turn.
    guide_bytes: usize,
    /// Bytes of the person's own text kept outside the block, over both guide files.
    kept_bytes: usize,
};

// ─── Checkpoint history (docs/HISTORY.md) ────────────────────────────────────
//
// The vocabulary is the model's own (`src/history/history.zig`): the ops layer
// is a thin adapter over it, and re-typing `Checkpoint`, `Plan` and the rest
// here would be two spellings of one contract that could drift. Only the DATA
// types are re-exported — `History` itself stays behind the ops layer, so
// nothing outside it can point git at a directory of its choosing.
//
// Every result owns an arena and is freed with `result.deinit()`; the two slug
// answers (`saveVersion`, `fork`) are plain allocations the caller frees.
const history_model = @import("../../history/history.zig");

/// What made a listed checkpoint (`agent_turn`, `direct_edit`, `rollback`,
/// `restore`, `undo`, `merge`, `version`, `fork_point`, `other`).
pub const HistoryKind = history_model.Kind;

/// Which way a listed checkpoint moves the project, once its `Revert "` /
/// `Reapply "` wrappers are peeled off: `applies` (a checkpoint or a redo),
/// `reverts` (an undo), `not_a_checkpoint`.
pub const HistoryDirection = history_model.Direction;

/// Where Undo and Redo point in a run of commit subjects (indices, newest
/// first). `historyStack` is the ONE reading behind the strip's two buttons,
/// `Ctrl+Z`/`Ctrl+Y` and `zigame undo`/`redo`, so a disabled button and a
/// refused key cannot disagree. `HistoryLog.stack` is the same over a `history`
/// answer.
pub const HistoryStack = history_model.Stack;

pub const historyStack = history_model.stackOf;

/// The word a person reads for a checkpoint kind. `HistoryKind` alone cannot say
/// it — an undo and a redo are the same kind of commit — so anything that SPELLS
/// a kind (`zigame history`, the history JSON) goes through this.
pub const historyKindWord = history_model.kindWord;

/// One path in a checkpoint's diff.
pub const HistoryFileChange = history_model.FileChange;

/// One commit, as the checkpoint strip and `/history` show it.
pub const Checkpoint = history_model.Checkpoint;

/// `history`'s answer: the checkpoints plus head/effective-head/branch/main-line.
pub const HistoryLog = history_model.Log;

/// What `history` reads (`limit`).
pub const HistoryOptions = history_model.ListOptions;

/// What happens to files the target does not have: `delete` or `keep_aside`.
pub const DeletedChoice = history_model.DeletedChoice;

/// What happens to uncommitted changes: `save_first` or `discard`.
pub const DirtyChoice = history_model.DirtyChoice;

/// The two answers the confirmation card collects. Both start null; an
/// operation whose plan needs one and does not have it refuses.
pub const RollbackChoices = history_model.Choices;

/// What a rollback or a fork switch would do — what the card renders.
pub const RollbackPlan = history_model.Plan;

pub const RollbackResult = history_model.RollbackResult;

pub const Version = history_model.Version;

pub const VersionList = history_model.VersionList;

pub const Fork = history_model.Fork;

pub const ForkList = history_model.ForkList;

pub const SwitchResult = history_model.SwitchResult;

pub const MakeMainLineResult = history_model.MakeMainLineResult;

pub const KeepBothResult = history_model.KeepBothResult;

pub const AsideFile = history_model.AsideFile;

pub const AsideSet = history_model.AsideSet;

pub const AsideList = history_model.AsideList;

pub const DeletedAside = history_model.DeletedAside;

pub const RestoreResult = history_model.RestoreResult;

pub const FileDiff = history_model.FileDiff;

pub const Comparison = history_model.Comparison;

pub const SceneDiff = history_model.SceneDiff;

/// An entity one side of a `compare` has and the other does not.
pub const SceneEntityRef = history_model.EntityRef;

/// An entity both sides have, with the component fields that differ.
pub const SceneEntityChange = history_model.EntityChange;

/// One differing field. `old` / `new` are the value **as the scene file spells
/// it** — raw JSON, not a string — and null on the side that does not have it.
pub const SceneFieldChange = history_model.FieldChange;

/// What a history op can refuse: `Error` plus the model's typed refusals — the
/// confirmation card has to tell `DeletedChoiceRequired` from `GitFailed` — plus
/// one the ops layer adds of its own.
///
/// `PlayInProgress`: a mutating history op rewrites files under the running
/// game and replaces the live world, so it refuses while Play is on rather than
/// stopping the session behind the person's back. Press Stop and ask again.
pub const HistoryError = Error || history_model.Error || error{PlayInProgress};

/// `rollback`: the checkpoint to restore, and the card's two answers.
pub const RollbackRequest = struct {
    /// Full or short sha of the checkpoint whose tree comes back.
    id: []const u8,
    choices: RollbackChoices = .{},
};

/// `save_version`: the human name, and which checkpoint it names.
pub const SaveVersionRequest = struct {
    name: []const u8,
    /// Checkpoint to tag; null tags HEAD.
    at: ?[]const u8 = null,
};

/// `fork`: the human name, and where the branch starts.
pub const ForkRequest = struct {
    name: []const u8,
    /// Checkpoint to fork from; null forks HEAD.
    from: ?[]const u8 = null,
};

/// `switch_to`: the fork (slug, `fork/<slug>` or the name as typed) — or the
/// main line, by its own branch name (docs/HISTORY.md → "The main line") —
/// and the card's answers.
pub const SwitchRequest = struct {
    fork: []const u8,
    choices: RollbackChoices = .{},
};

/// `compare`: two revisions, each a checkpoint id, a version, a fork or
/// anything else git resolves (`HEAD~3`).
pub const CompareRequest = struct {
    a: []const u8,
    b: []const u8,
    /// Only what changed — no file sizes, no captions, full shas taken as
    /// given: the editor's "what changed" line on a checkpoint card, in a
    /// third of the `git` processes (docs/HISTORY.md → "Compare").
    summary_only: bool = false,
};
