//! **Git is the undo stack** (VISION, docs/PROJECT_FORMAT.md -> "Checkpoints
//! and undo"): the `checkpoint` op, the project's git through
//! `util/git_process.zig`, and undo and redo of the last checkpoint — the
//! person's actions, never MCP tools. `Session` wires `checkpoint` into its
//! vtable and keeps `undoLastCheckpoint` / `redoLastUndo` as methods.
const std = @import("std");
const api = @import("api.zig");
const ops_mod = @import("ops.zig");
const scene_ops = @import("scene_ops.zig");
const scene_guard = @import("scene_guard.zig");
const run_lua_ops = @import("run_lua_ops.zig");
const scene_file_ops = @import("scene_file_ops.zig");
const history_mod = @import("../history/history.zig");
const history_git = @import("../history/git.zig");
const history_ops = @import("history_ops.zig");
const left_out = @import("../history/left_out.zig");
const written_over = @import("../history/written_over.zig");
const manifest_sign = @import("../package/manifest_sign.zig");
const scene_set = @import("../scene/scene_set.zig");
const checkpoint_pictures = @import("checkpoint_pictures.zig");
const serialization = @import("../scene/serialization.zig");
const Allocator = std.mem.Allocator;
const log = @import("../util/log.zig").scoped(.ops);

const Session = ops_mod.Session;

fn from(ctx: *anyopaque) *Session {
    return @ptrCast(@alignCast(ctx));
}

/// Log the detail of a failure and return its `api.Error`.
fn fail(comptime what: []const u8, detail: anytype, mapped: api.Error) api.Error {
    log.err(what ++ ": {s}", .{detail});
    return mapped;
}

/// Free a `checkpoint` result.
pub fn freeCheckpointResult(allocator: Allocator, result: api.CheckpointResult) void {
    allocator.free(result.commit);
}

// ─── Git: checkpoints and undo (VISION "git is the undo stack") ────────

/// Commit subject prefix of an agent turn. **Never retyped**: the history
/// model classifies a checkpoint by reading it back off the subject, so
/// there is one spelling of it in the engine (docs/HISTORY.md -> "Subject
/// prefixes"; `history_tests.zig` asserts this equality).
pub const checkpoint_prefix = history_mod.prefix.agent_turn;

/// Commit subject prefix of a person's direct edit in the editor — a gizmo
/// drag, an inspector change, a drop. Same source, same rule.
pub const direct_edit_prefix = history_mod.prefix.direct_edit;

/// The prefix one `CheckpointRequest.kind` writes.
fn prefixOf(kind: api.CheckpointKind) []const u8 {
    return switch (kind) {
        .agent_turn => checkpoint_prefix,
        .direct_edit => direct_edit_prefix,
    };
}

const GitResult = struct { ok: bool, stdout: []u8, stderr: []u8 };
/// `Timeout`: it was ended.
const Failure = api.Error || error{Timeout};

pub const GitIdentity = enum { unknown, configured, fallback };

/// The `-c` pairs that give git an identity when the user configured none
/// (a fresh machine, a CI runner): the same fallback `Project.create` uses
/// for the first commit, so a non-developer never sees "Please tell me who
/// you are" from a checkpoint.
const fallback_identity = [_][]const u8{ "-c", "user.name=zigame", "-c", "user.email=zigame@localhost" };

/// Run `git …` in the project root, adding the fallback identity when the
/// repository has none. `argv[0]` is always "git".
fn git(self: *Session, allocator: Allocator, argv: []const []const u8) api.Error!GitResult {
    return gitWithin(self, allocator, argv, .none) catch |err| return unhurried(err);
}

/// What a git without a limit fails with.
fn unhurried(err: Failure) api.Error {
    return switch (err) {
        error.Timeout => fail("git", "it was ended", error.GitFailed),
        else => |other| other,
    };
}

/// So long the editor waits for a checkpoint's `git commit`. No frame is drawn
/// meanwhile, and the program that signs it (`commit.gpgsign`) or a hook may ask for
/// a password that nobody is there to type. Long enough to type one. A test makes it
/// short.
pub var commit_patience_ms: u32 = 2 * 60 * 1000;

/// A checkpoint's `git commit`, whose message begins with `subject`. A command in a
/// terminal waits as long as it takes: Ctrl+C ends it.
fn gitCommit(self: *Session, allocator: Allocator, argv: []const []const u8, subject: []const u8) api.Error!GitResult {
    if (!self.history_start.host_steps) return git(self, allocator, argv);
    const began = std.Io.Timestamp.now(self.io, .real).toSeconds();
    return gitWithin(self, allocator, argv, .{ .duration = .{ .raw = .fromMilliseconds(commit_patience_ms), .clock = .awake } }) catch |err| switch (err) {
        error.Timeout => {
            if (isMadeSince(self, allocator, subject, began)) {
                log.warn("the checkpoint is made. A program that git starts after a commit (a post-commit hook) had no end, and was ended", .{});
                return .{ .ok = true, .stdout = try allocator.dupe(u8, ""), .stderr = try allocator.dupe(u8, "") };
            }
            tellOfIndexLock(self, allocator);
            return fail("git", "it was still waiting for another program, one that signs commits (commit.gpgsign) or a hook, and was ended. Nothing is lost: the next checkpoint holds what this one would have", error.GitFailed);
        },
        else => |other| other,
    };
}

/// Whether the newest commit is the one that was to be called `subject` and that git
/// was started for at `began`, in seconds. Asked afterwards, so that no checkpoint
/// has one more git to wait for.
fn isMadeSince(self: *Session, allocator: Allocator, subject: []const u8, began: i64) bool {
    const newest = gitRaw(self, allocator, &.{ "git", "log", "-1", "--format=%ct %s", "HEAD" }) catch return false;
    defer freeGitResult(allocator, newest);
    const when, const name = std.mem.cutScalar(u8, trimmed(newest.stdout), ' ') orelse return false;
    const made = std.fmt.parseInt(i64, when, 10) catch return false;
    // Git reads a clock that may be a moment behind.
    return newest.ok and made + 1 >= began and std.mem.startsWith(u8, name, trimmed(std.mem.sliceTo(subject, '\n')));
}

/// A lock that is there once git was ended is left where it is, and named. Git takes
/// its own away when it is asked to end; on Windows it can't, but it has none while it
/// waits for a signing program or a hook. What is there may be another git's, at work
/// now: a hook's, or somebody's `git commit -a` with the editor open. Two that write
/// the index at once can leave an empty one, and nobody can tell whose a lock is.
fn tellOfIndexLock(self: *Session, allocator: Allocator) void {
    const asked = gitRaw(self, allocator, &.{ "git", "rev-parse", "--git-path", "index.lock" }) catch return;
    defer freeGitResult(allocator, asked);
    if (!asked.ok) return;
    const path = std.fs.path.resolve(allocator, &.{ self.project.root, trimmed(asked.stdout) }) catch return;
    defer allocator.free(path);
    std.Io.Dir.cwd().access(self.io, path, .{}) catch return;
    log.warn("{s} is there: another git may be at work, and no checkpoint is made until it is done. When none is running, delete that file", .{path});
}

/// `git`, ended once `limit` is over.
fn gitWithin(self: *Session, allocator: Allocator, argv: []const []const u8, limit: std.Io.Timeout) Failure!GitResult {
    if (self.git_identity == .unknown) self.git_identity = detectGitIdentity(self, allocator);
    if (self.git_identity == .fallback) {
        var with_identity: std.ArrayList([]const u8) = .empty;
        defer with_identity.deinit(allocator);
        with_identity.append(allocator, argv[0]) catch return error.OutOfMemory;
        with_identity.appendSlice(allocator, &fallback_identity) catch return error.OutOfMemory;
        with_identity.appendSlice(allocator, argv[1..]) catch return error.OutOfMemory;
        return gitRawWithin(self, allocator, with_identity.items, limit);
    }
    return gitRawWithin(self, allocator, argv, limit);
}

fn gitRaw(self: *Session, allocator: Allocator, argv: []const []const u8) api.Error!GitResult {
    return gitRawWithin(self, allocator, argv, .none) catch |err| return unhurried(err);
}

fn gitRawWithin(self: *Session, allocator: Allocator, argv: []const []const u8, limit: std.Io.Timeout) Failure!GitResult {
    const result = @import("../util/git_process.zig").runWith(allocator, self.io, self.project.root, argv, .{ .timeout = limit }) catch |err| switch (err) {
        error.OutOfMemory, error.Timeout => |known| return known,
        else => return fail("git", @errorName(err), error.GitFailed),
    };
    return .{ .ok = result.term.success(), .stdout = result.stdout, .stderr = result.stderr };
}

/// `git config user.email` answers non-empty when any level configured one.
fn detectGitIdentity(self: *Session, allocator: Allocator) GitIdentity {
    const probe = gitRaw(self, allocator, &.{ "git", "config", "user.email" }) catch return .fallback;
    defer freeGitResult(allocator, probe);
    if (probe.ok and trimmed(probe.stdout).len > 0) return .configured;
    log.info("git has no user identity here; checkpoints commit as zigame <zigame@localhost>", .{});
    return .fallback;
}

fn freeGitResult(allocator: Allocator, result: GitResult) void {
    allocator.free(result.stdout);
    allocator.free(result.stderr);
}

fn trimmed(text: []const u8) []const u8 {
    return std.mem.trim(u8, text, " \r\n");
}

/// HEAD's full sha AND how many files its commit touches, in ONE `git`.
///
/// It used to be `rev-parse` plus `diff-tree`. On Windows a `git` process
/// costs about 31 ms before it does anything at all (measured: `git
/// --version` inside a project is 30.6 ms), and a checkpoint sits on the
/// path of every direct edit, so one fewer process is 31 ms off every gizmo
/// drag. `--name-only` is machine-readable and locale-independent, which
/// parsing `git commit`'s own "1 file changed" line would not be.
const HeadInfo = struct { sha: []u8, files_changed: u32 };

pub fn headShaAndFiles(self: *Session, allocator: Allocator) api.Error!HeadInfo {
    const head = try git(self, allocator, &.{ "git", "log", "-1", "--root", "--format=%H", "--name-only", "HEAD" });
    defer freeGitResult(allocator, head);
    if (!head.ok) return fail("git log", trimmed(head.stderr), error.GitFailed);

    var lines = std.mem.splitScalar(u8, head.stdout, '\n');
    var sha: []const u8 = "";
    var files_changed: u32 = 0;
    while (lines.next()) |raw| {
        const line = trimmed(raw);
        if (line.len == 0) continue;
        // The format line comes first, then one path per file.
        if (sha.len == 0) sha = line else files_changed += 1;
    }
    if (sha.len == 0) return fail("git log", "HEAD has no commit", error.GitFailed);
    return .{ .sha = allocator.dupe(u8, sha) catch return error.OutOfMemory, .files_changed = files_changed };
}

/// HEAD's full sha, or null when git has none to give (no repository, no
/// commit); not a failure worth a line. Caller frees.
pub fn headSha(self: *Session, allocator: Allocator) ?[]u8 {
    const head = git(self, allocator, &.{ "git", "rev-parse", "--verify", "-q", "HEAD" }) catch return null;
    defer freeGitResult(allocator, head);
    const sha = trimmed(head.stdout);
    if (!head.ok or sha.len == 0) return null;
    return allocator.dupe(u8, sha) catch null;
}

/// Write the open scene back to its file exactly as `save_scene` does (so the
/// watcher does not reload the engine's own write). False when no scene is open.
///
/// A scene file that does not load (an agent's half-finished edit by hand) is
/// left as it is and the checkpoint goes on: the file is what there is to keep,
/// and a checkpoint that failed here would leave no way back.
pub fn saveOpenScene(self: *Session) api.Error!bool {
    var save: Save = .{};
    return saveOpen(self, &save);
}

/// One save of what is open: what it is for, and how it went.
const Save = struct {
    /// A person's own edit is in it: one that its file cannot take is kept as
    /// `scene_guard.unsaved`. An agent's is the agent's own file half written.
    by_hand: bool = false,
    closing: bool = false,
    all_saved: bool = true,

    fn missed(self: *Save, session: *Session, path: []const u8, why: []const u8) void {
        if (!self.by_hand) return;
        session.scene_files.unsaved.note(path, why);
        self.all_saved = false;
    }
};

/// **The editor is closing**: the open scene goes to its file now, and the
/// commit comes later (`commitFiles`), once the window is gone. False when it
/// did not get there; `scene_guard.unsaved` then says why.
///
/// A file changed on disk a moment ago and not read here yet stays as it is:
/// the reload that was coming would have put it in the place of what is open.
/// One that no longer opens stays too, and is a failed save only when a
/// person's own edit waits behind it.
pub fn saveForClosing(self: *Session, by_hand: bool) bool {
    if (!self.project.side_files) return true;
    var save: Save = .{ .by_hand = by_hand, .closing = true };
    _ = saveOpen(self, &save) catch |err| {
        if (scene_guard.unsaved(self) == null) scene_guard.noteFailedWrite(self, self.snapshot_scene_path orelse self.scene_path orelse "", err);
        return false;
    };
    return save.all_saved;
}

fn saveOpen(self: *Session, save: *Save) api.Error!bool {
    // Several scenes loaded: every one to its own file.
    if (!scene_file_ops.sceneSavesWholeWorld(self)) {
        // Not while the game plays: that membership is the running game's
        // (`opSaveScene`). The checkpoint commits the other files, and the
        // scenes are written by the first checkpoint after Stop.
        if (self.play_state != .stopped) {
            log.info("checkpoint while playing: several scenes are loaded, so they are saved once the game stops", .{});
            return false;
        }
        var saved = false;
        for (0..self.scene_set.count) |index| {
            var buffer: [scene_set.max_path_len]u8 = undefined;
            const loaded = self.scene_set.scenes[index].getPath();
            const target = buffer[0..loaded.len];
            @memcpy(target, loaded);
            if (try keepsFile(self, target, save)) continue;
            scene_ops.saveLoaded(self, index, target) catch |err| {
                if (!save.closing) return err;
                // The others are still worth writing.
                save.all_saved = false;
                continue;
            };
            saved = true;
        }
        return saved;
    }
    // While playing, the scene Stop returns to (a door may have swapped
    // the live one for another level).
    const current = (if (self.play_state != .stopped) self.snapshot_scene_path else null) orelse self.scene_path orelse {
        save.missed(self, "", "It has no scene file to go to.");
        return false;
    };
    // `opSaveScene` replaces `scene_path`; keep our own copy of the name.
    const path = self.allocator.dupe(u8, current) catch return error.OutOfMemory;
    defer self.allocator.free(path);
    if (try keepsFile(self, path, save)) return false;
    try scene_file_ops.opSaveScene(self, path);
    return true;
}

/// Whether the file at `path` is one a save may not replace; says so once.
fn keepsFile(self: *Session, path: []const u8, save: *Save) error{OutOfMemory}!bool {
    var refusal = scene_guard.Refusal{};
    if (try scene_guard.refuses(self, path, &refusal)) {
        log.warn("the checkpoint keeps the file on disk: {s}", .{refusal.text()});
        save.missed(self, path, refusal.words);
        return true;
    }
    if (!save.closing) return false;
    const bytes = self.project.readFile(self.allocator, path, serialization.max_scene_bytes) catch return false;
    defer self.allocator.free(bytes);
    if (!self.scene_files.changedSince(path, bytes)) return false;
    log.info("{s} was just changed on disk: closing leaves it as it is", .{path});
    return true;
}

/// The `checkpoint` op: `Session.ops()` calls it through the vtable.
pub fn opCheckpoint(ctx: *anyopaque, allocator: Allocator, request: api.CheckpointRequest) api.Error!api.CheckpointResult {
    const self = from(ctx);
    // `spawn` / `set_component` / `destroy` only touch the live World; the
    // checkpoint is what makes a piece of work persist, so the open scene is
    // written before git looks at the tree.
    var save: Save = .{ .by_hand = request.kind == .direct_edit };
    const scene_saved = try saveOpen(self, &save);
    return commitFiles(self, allocator, request, if (scene_saved) " (scene saved)" else "");
}

/// **Nothing in `.zigame/` gets into a commit**, the key that signs the game's
/// updates least of all. A project's own `.gitignore` may bring back in what the
/// repository leaves out (`!*.*`); one in the folder itself outranks both. What
/// somebody staged of it before is staged no more, and stays on the disk.
pub fn keepOwnFolderOut(self: *Session) !void {
    const path = ".zigame/.gitignore";
    if (self.project.readFile(self.allocator, path, 1 << 12)) |text| {
        defer self.allocator.free(text);
        if (left_out.hasLine(text, "*")) return;
    } else |_| {}
    // First: when git cannot do it now, the next checkpoint asks again.
    if (self.project.exists(".git")) {
        const unstaged = try git(self, self.allocator, &.{ "git", "reset", "-q", "--", ".zigame" });
        defer freeGitResult(self.allocator, unstaged);
        if (!unstaged.ok) return fail("git reset", trimmed(unstaged.stderr), error.GitFailed);
    }
    try self.project.writeFile(path, "*\n");
}

/// `keepOwnFolderOut` before a commit, which is made all the same without it.
pub fn keepOwnFolderOutOfCommit(self: *Session) void {
    if (!self.project.exists(".zigame")) return;
    keepOwnFolderOut(self) catch |err| log.warn("no .zigame/.gitignore ({s}): the checkpoint may take in files that are not the game", .{@errorName(err)});
}

/// The commit half of a checkpoint: the project's files as they are on disk.
/// `saved_note` is for the log.
pub fn commitFiles(self: *Session, allocator: Allocator, request: api.CheckpointRequest, saved_note: []const u8) api.Error!api.CheckpointResult {
    if (self.history_start.busy()) {
        log.info("no checkpoint while the history begins: the next one holds \"{s}\"{s}", .{ request.summary, saved_note });
        return .{ .commit = try allocator.dupe(u8, ""), .files_changed = 0 };
    }
    keepOwnFolderOutOfCommit(self);
    {
        var scratch: std.heap.ArenaAllocator = .init(allocator);
        defer scratch.deinit();
        left_out.ensure(scratch.allocator(), self.io, self.project.root) catch |err| log.warn(left_out.not_told, .{@errorName(err)});
    }
    const add = try git(self, allocator, &.{ "git", "add", "-A" });
    defer freeGitResult(allocator, add);
    if (!add.ok) return fail("git add", trimmed(add.stderr), error.GitFailed);

    const subject = try std.fmt.allocPrint(allocator, "{s}{s}", .{ prefixOf(request.kind), request.summary });
    defer allocator.free(subject);
    // The body names every `run_lua` chunk whose change this commit holds.
    var body_buffer: [run_lua_ops.Notes.body_capacity]u8 = undefined;
    const body = self.lua_notes.body(&body_buffer);
    const empty = if (self.kept_since_checkpoint) "--allow-empty" else "--no-allow-empty";
    const commit = if (body.len > 0)
        try gitCommit(self, allocator, &.{ "git", "commit", "-q", empty, "-m", subject, "-m", body }, subject)
    else
        try gitCommit(self, allocator, &.{ "git", "commit", "-q", empty, "-m", subject }, subject);
    defer freeGitResult(allocator, commit);
    if (!commit.ok) {
        if (std.mem.indexOf(u8, commit.stdout, "nothing to commit") != null or std.mem.indexOf(u8, commit.stderr, "nothing to commit") != null) {
            log.info("checkpoint: nothing to commit{s}", .{saved_note});
            self.lua_notes.clear();
            self.edit_trail.noteCheckpoint();
            return .{ .commit = try allocator.dupe(u8, ""), .files_changed = 0, .picture = pictureLast(self, allocator, request.picture) };
        }
        return fail("git commit", trimmed(commit.stderr), error.GitFailed);
    }
    self.lua_notes.clear();
    self.edit_trail.noteCheckpoint();
    self.kept_since_checkpoint = false;

    const head = try headShaAndFiles(self, allocator);
    const sha = head.sha;
    errdefer allocator.free(sha);
    const files_changed = head.files_changed;
    self.noteHistoryChanged();
    self.event_log.recordFmt(.checkpoint, null, "", "{{\"commit\":\"{s}\",\"files\":{d}}}", .{ sha[0..@min(sha.len, 7)], files_changed });
    log.info("checkpoint {s}: {d} files{s}", .{ sha[0..@min(sha.len, 7)], files_changed, saved_note });
    const picture = checkpoint_pictures.forCheckpoint(self, sha, request.picture, true);
    return .{ .commit = sha, .files_changed = files_changed, .picture = picture };
}

/// **The files Git has or would take**, as it spells them: none that
/// `.gitignore` leaves out. Null when the project has no repository of its own.
pub fn keptFiles(self: *Session, arena: Allocator) error{OutOfMemory}!?[]const []const u8 {
    return keptFilesIn(self, arena, &.{});
}

/// `keptFiles` at or under one of `places` alone; none: everywhere.
pub fn keptFilesIn(self: *Session, arena: Allocator, places: []const []const u8) error{OutOfMemory}!?[]const []const u8 {
    const look = [_][]const u8{ "git", "ls-files", "-z", "--cached", "--others", "--exclude-standard", "--" };
    const listed = gitRaw(self, arena, try std.mem.concat(arena, []const u8, &.{ &look, places })) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    return if (listed.ok) try namesIn(arena, listed.stdout) else null;
}

/// The names in what Git printed with `-z`.
fn namesIn(arena: Allocator, text: []const u8) error{OutOfMemory}![]const []const u8 {
    var found: std.ArrayList([]const u8) = .empty;
    var names = std.mem.splitScalar(u8, text, 0);
    while (names.next()) |name| if (name.len > 0) try found.append(arena, name);
    return found.items;
}

/// **What `paths` hold goes into the history as it stands**, alone, before
/// `remove_file` takes `path` away; `kind` says whose it was, which decides what
/// Undo does with it (`history.keptUnder`). Answers the paths the last commit did
/// not have like this: with none of them, there is no commit.
pub fn keepFiles(self: *Session, arena: Allocator, paths: []const []const u8, path: []const u8, kind: api.CheckpointKind) api.Error![]const []const u8 {
    const look = [_][]const u8{ "git", "--literal-pathspecs", "status", "--porcelain", "-z", "--no-renames", "--untracked-files=all", "--" };
    const status = try gitRaw(self, arena, try std.mem.concat(arena, []const u8, &.{ &look, paths }));
    if (!status.ok) return fail("git status", trimmed(status.stderr), error.GitFailed);
    // One `XY path` each.
    var changed: std.ArrayList([]const u8) = .empty;
    var entries = std.mem.splitScalar(u8, status.stdout, 0);
    while (entries.next()) |entry| if (entry.len > 3) try changed.append(arena, entry[3..]);
    if (changed.items.len == 0) return &.{};

    const add = try git(self, arena, try std.mem.concat(arena, []const u8, &.{ &.{ "git", "--literal-pathspecs", "add", "--" }, changed.items }));
    if (!add.ok) return fail("git add", trimmed(add.stderr), error.GitFailed);
    const subject = try std.mem.concat(arena, u8, &.{ prefixOf(kind), history_mod.kept_head, path, history_mod.kept_tail });
    const only = [_][]const u8{ "git", "--literal-pathspecs", "commit", "-q", "--only", "-m", subject, "--" };
    const commit = try git(self, arena, try std.mem.concat(arena, []const u8, &.{ &only, changed.items }));
    if (!commit.ok) return fail("git commit", trimmed(commit.stderr), error.GitFailed);
    for (changed.items) |file| self.edit_trail.noteKept(file);
    self.kept_since_checkpoint = true;
    self.noteHistoryChanged();
    return changed.items;
}

/// Nothing to commit, and a picture was named: every edit since was
/// checkpointed by the tool that made it, so the picture is for the last of
/// those. Without a name there is nothing to do.
fn pictureLast(self: *Session, allocator: Allocator, picture: []const u8) api.CheckpointPicture {
    if (picture.len == 0) return .automatic;
    const sha = headSha(self, allocator) orelse return .automatic;
    defer allocator.free(sha);
    return checkpoint_pictures.forCheckpoint(self, sha, picture, false);
}

// ─── Keep what you tuned while playing ──────────────

/// The set of what an Undo or a Redo would have written over (`history/written_over.zig`).
pub const Aside = struct {
    /// What `restore_aside` takes, or "".
    id: []const u8 = "",
    /// "notes.txt", "notes.txt and data/x.bin", or "".
    names: []const u8 = "",
    /// "notes.txt was in no checkpoint, and the history has another one there", or "".
    note: []const u8 = "",

    fn dupe(self: Aside, allocator: Allocator) Allocator.Error!Aside {
        const id = try allocator.dupe(u8, self.id);
        errdefer allocator.free(id);
        const names = try allocator.dupe(u8, self.names);
        errdefer allocator.free(names);
        return .{ .id = id, .names = names, .note = try allocator.dupe(u8, self.note) };
    }

    fn deinit(self: Aside, allocator: Allocator) void {
        for ([_][]const u8{ self.id, self.names, self.note }) |text| allocator.free(text);
    }
};

/// What `undoLastCheckpoint` did. Free with `freeUndoResult`.
pub const UndoResult = struct {
    /// Full sha of the checkpoint commit that was reverted.
    reverted_sha: []u8,
    /// Its subject (`agent: <summary>`).
    subject: []u8,
    /// Full sha of the new revert commit (HEAD afterwards).
    revert_sha: []u8,
    /// Files the revert commit touches.
    files_changed: u32,
    /// What was in no checkpoint, and is kept aside now.
    aside: Aside = .{},

    /// What was undone, in the words the person wrote it in: the subject
    /// with its `agent: ` / `edit: ` prefix removed ("Rotated Cube by
    /// 45°"). The editor's status strip says "Undid: <this>" and `zigame
    /// undo` prints it. Borrowed from `subject`; it frees with the result.
    pub fn caption(self: UndoResult) []const u8 {
        return history_mod.captionOf(self.subject);
    }
};

pub const UndoError = error{
    /// The undo stack is empty: every `agent: ` / `edit: ` checkpoint back
    /// to the project's first commit (or to the nearest rollback, which
    /// ends the run) has already been undone. Nothing was changed.
    NotAnAgentCheckpoint,
    /// A new file that no checkpoint has and no ignore rule names is where a file
    /// comes back. The log names it. Nothing was changed.
    FileInTheWay,
} || api.Error;

/// What to do about `error.FileInTheWay`, for whoever pressed Undo or Redo. A checkpoint
/// would end the redo run.
pub const in_the_way_of_undo = "a new file of yours is where one comes back (the log names it): move it away or make a checkpoint, then undo again";
pub const in_the_way_of_redo = "a new file of yours is where one comes back (the log names it): move it away, then redo again";

/// What a commit subject does to the project, once its `Revert "` and
/// `Reapply "` wrappers are peeled off. **The reading lives in
/// `history.read`** — the strip's buttons, `/history`'s rows, `Ctrl+Z` and
/// `zigame undo` all share it, so none of them can disagree about what a
/// commit is.
pub const CommitDirection = history_mod.Direction;

/// Read one commit subject (`history.read`). To decide whether Undo or Redo
/// is *available*, read the RUN of subjects instead — `api.historyStack` or
/// `history.Log.stack` — because after the first undo the answer stopped
/// being a property of HEAD alone.
pub fn commitDirection(subject: []const u8) CommitDirection {
    return history_mod.read(subject).direction;
}

/// How far back Undo and Redo look for their target. Two hundred commits is
/// more undo than a git-backed stack is for, and it bounds the one `git log`
/// each of them runs.
const stack_depth = "200";

/// One commit as the undo stack reads it; the slices point into the text
/// `readStack` returns beside them.
const StackEntry = struct { sha: []const u8, subject: []const u8 };

/// The last `stack_depth` commits, newest first. The one the history begins with
/// is not among them, whatever it is called: taking it back would take every file away.
/// Both halves are the caller's to free (`freeStack`), and `text` must outlive `entries`.
const Stack = struct { text: []u8, entries: []StackEntry };

fn readStack(self: *Session, allocator: Allocator, comptime what: []const u8) api.Error!Stack {
    // No history yet (`history_background.zig`), so nothing in it to take back.
    if (self.history_start.busy()) return .{ .text = try allocator.dupe(u8, ""), .entries = try allocator.alloc(StackEntry, 0) };
    const result = try git(self, allocator, &.{ "git", "log", "-n", stack_depth, "--min-parents=1", "--format=%H %s", "HEAD" });
    errdefer allocator.free(result.stdout);
    defer allocator.free(result.stderr);
    if (!result.ok) return fail(what, trimmed(result.stderr), error.GitFailed);

    var entries: std.ArrayList(StackEntry) = .empty;
    errdefer entries.deinit(allocator);
    var lines = std.mem.splitScalar(u8, result.stdout, '\n');
    while (lines.next()) |raw| {
        const line = trimmed(raw);
        // `%H` is 40 hex characters; a shorter line is not a commit.
        if (line.len < 40) continue;
        const subject = if (line.len > 40) trimmed(line[40..]) else "";
        entries.append(allocator, .{ .sha = line[0..40], .subject = subject }) catch return error.OutOfMemory;
    }
    return .{ .text = result.stdout, .entries = entries.toOwnedSlice(allocator) catch return error.OutOfMemory };
}

fn freeStack(allocator: Allocator, stack: Stack) void {
    allocator.free(stack.entries);
    allocator.free(stack.text);
}

/// The subjects of `entries`, newest first, as `history.undoTarget` and
/// `history.redoTarget` take them. Caller frees.
fn subjectsOf(allocator: Allocator, entries: []const StackEntry) api.Error![][]const u8 {
    const subjects = allocator.alloc([]const u8, entries.len) catch return error.OutOfMemory;
    for (entries, 0..) |entry, index| subjects[index] = entry.subject;
    return subjects;
}

/// The commits `lists` point at, in their order.
fn shasOf(arena: Allocator, entries: []const StackEntry, lists: []const []const usize) error{OutOfMemory}![]const []const u8 {
    const indices = try std.mem.concat(arena, usize, lists);
    const shas = try arena.alloc([]const u8, indices.len);
    for (indices, shas) |index, *sha| sha.* = entries[index].sha;
    return shas;
}

/// A commit of which only `files` go back, to what they were before it.
const FilesOf = struct { sha: []const u8, files: []const []const u8 };

/// **Take commits back, newest first, as ONE commit** named after `subject`:
/// all of `shas`, then `by_file`. Null when it is done, else what Git said, with
/// the project as it was. A `.env` that no checkpoint at hand holds stays as it is.
/// Any other such file is kept aside before git writes there (`history/written_over.zig`),
/// and `aside` says so, but for a new one that nobody ignores: then nothing is done, and
/// what is said begins with `new_file_there`.
fn revertAsOne(self: *Session, arena: Allocator, shas: []const []const u8, by_file: []const FilesOf, subject: []const u8, aside: *Aside) api.Error!?[]const u8 {
    var touched: std.ArrayList([]const u8) = .empty;
    // Where a commit deleted a file its revert writes one that HEAD has not.
    var made: std.ArrayList([]const u8) = .empty;
    for (shas) |sha| try changedAndDeletedIn(self, arena, sha, &touched, &made);
    for (by_file) |commit| for ([_]*std.ArrayList([]const u8){ &touched, &made }) |list| try list.appendSlice(arena, commit.files);
    const only_here = left_out.onlyHere(arena, self.io, self.project.root, touched.items) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.GitFailed, error.IoFailed => return fail("undo: a .env that no checkpoint holds", @errorName(err), error.GitFailed),
    };
    for (only_here) |file| log.info("{s} stays as it is on the disk: no checkpoint at hand holds it", .{file});

    var runner: history_git.Runner = .{ .io = self.io, .root = self.project.root };
    // What a commit deleted is in the one before it.
    var before: std.ArrayList([]const u8) = .empty;
    for (shas) |sha| try before.append(arena, try std.mem.concat(arena, u8, &.{ sha, "^" }));
    for (by_file) |commit| try before.append(arena, try std.mem.concat(arena, u8, &.{ commit.sha, "^" }));
    const own = (written_over.inTheWay(arena, &runner, try left_out.others(arena, only_here, made.items), before.items) catch |err| return asGitFailed(err)).files;
    const new = written_over.notIgnored(arena, &runner, own) catch |err| return asGitFailed(err);
    if (new.len > 0) return try std.fmt.allocPrint(arena, "{s}: {f}", .{ new_file_there, written_over.Kept{ .id = "", .files = new } });
    // With nothing in the way, and no set that a Redo could bring back, git is all there is to it.
    if (own.len == 0 and !self.project.exists(history_mod.aside_root)) return revertNow(self, arena, shas, by_file, subject, only_here);

    var history = history_ops.openHistory(self) catch |err| return asGitFailed(err);
    defer history.deinit();
    const was = headSha(self, arena) orelse return fail("undo", "HEAD has no commit", error.GitFailed);
    defer history.unfinished.end(&history, arena);
    var kept: written_over.Both = .{ .over = written_over.keep(&history, arena, own, written_over.reason_over, if (shas.len > 0) shas[0] else by_file[0].sha, was) catch |err| return asGitFailed(err) };
    errdefer kept.putBack(&history, arena);
    if (try revertNow(self, arena, shas, by_file, subject, only_here)) |problem| {
        kept.putBack(&history, arena);
        return problem;
    }
    kept.settle(&history, arena);
    if (kept.over) |one| aside.* = .{
        .id = one.id,
        .names = try std.fmt.allocPrint(arena, "{f}", .{one}),
        .note = try std.fmt.allocPrint(arena, "{f}", .{kept}),
    };
    return null;
}

const new_file_there = "a new file, in no checkpoint, is where one comes back";

/// Whether `problem` is that, and in the log.
fn isInTheWay(what: []const u8, problem: []const u8) bool {
    if (!std.mem.startsWith(u8, problem, new_file_there)) return false;
    log.err("{s}: {s}. Move it away first; nothing was changed", .{ what, problem });
    return true;
}

fn asGitFailed(err: anyerror) api.Error {
    if (err == error.OutOfMemory) return error.OutOfMemory;
    return fail("undo: a file that no checkpoint holds", @errorName(err), error.GitFailed);
}

/// What `revertAsOne` has git do; `only_here` is what it must not write.
fn revertNow(self: *Session, arena: Allocator, shas: []const []const u8, by_file: []const FilesOf, subject: []const u8, only_here: []const []const u8) api.Error!?[]const u8 {
    if (shas.len == 1 and by_file.len == 0 and only_here.len == 0) {
        const revert = try git(self, arena, &.{ "git", "revert", "--no-edit", shas[0] });
        if (revert.ok) return null;
        // Leave no revert in progress behind (best effort).
        if (git(self, arena, &.{ "git", "revert", "--abort" })) |_| {} else |_| {}
        // The undo of a turn that changed nothing in the end is an empty commit,
        // which `git revert` does not take back.
        const before = try std.mem.concat(arena, u8, &.{ shas[0], "^" });
        const nothing = try git(self, arena, &.{ "git", "diff", "--quiet", before, shas[0] });
        if (!nothing.ok) return trimmed(revert.stderr);
        const commit = try git(self, arena, &.{ "git", "commit", "-q", "--only", "--allow-empty", "--no-verify", "-m", try inverseSubject(arena, subject), "-m", try revertBody(arena, shas) });
        return if (commit.ok) null else trimmed(commit.stderr);
    }
    // `git revert` of one commit refuses over staged work; of several without a
    // commit it would take that work along.
    const clean = try git(self, arena, &.{ "git", "diff", "--cached", "--quiet" });
    if (!clean.ok) return "something is staged";
    // A revert refuses over edits that are not committed; a restore would not.
    for (by_file) |commit| {
        const files = try left_out.others(arena, only_here, commit.files);
        if (files.len == 0) continue;
        const same = try git(self, arena, try std.mem.concat(arena, []const u8, &.{ &.{ "git", "--literal-pathspecs", "diff", "--quiet", "HEAD", "--" }, files }));
        if (!same.ok) return "a file has edits that are not committed";
    }
    if (only_here.len > 0) {
        if (try revertAllBut(self, arena, shas, only_here)) |said| {
            if (git(self, arena, &.{ "git", "reset", "-q", "--merge" })) |_| {} else |_| {}
            return said;
        }
    } else {
        const revert = try git(self, arena, try std.mem.concat(arena, []const u8, &.{ &.{ "git", "revert", "--no-commit" }, shas }));
        if (!revert.ok) {
            if (git(self, arena, &.{ "git", "revert", "--abort" })) |_| {} else |_| {}
            return trimmed(revert.stderr);
        }
    }
    const all = try arena.alloc([]const u8, shas.len + by_file.len);
    @memcpy(all[0..shas.len], shas);
    const problem = for (by_file, all[shas.len..]) |commit, *sha| {
        sha.* = commit.sha;
        const files = try left_out.others(arena, only_here, commit.files);
        if (files.len == 0) continue;
        const before = try std.mem.concat(arena, u8, &.{ "--source=", commit.sha, "^" });
        const restore = try git(self, arena, try std.mem.concat(arena, []const u8, &.{ &.{ "git", "--literal-pathspecs", "restore", before, "--staged", "--worktree", "--" }, files }));
        if (!restore.ok) break trimmed(restore.stderr);
    } else done: {
        // A turn that made a file and took it away again changes nothing here.
        const commit = try git(self, arena, &.{ "git", "commit", "-q", "--allow-empty", "--no-verify", "-m", try inverseSubject(arena, subject), "-m", try revertBody(arena, all) });
        break :done if (commit.ok) return null else trimmed(commit.stderr);
    };
    // Only the revert is staged: this takes it out and leaves the rest alone.
    if (git(self, arena, &.{ "git", "reset", "-q", "--merge" })) |_| {} else |_| {}
    return problem;
}

/// `git revert --no-commit` of `shas`, but for `files`: a revert writes the
/// history's own over an ignored file, and one that is given up deletes it. Null
/// when it is done, else what Git said, with some of it staged.
fn revertAllBut(self: *Session, arena: Allocator, shas: []const []const u8, files: []const []const u8) api.Error!?[]const u8 {
    const patch = ".zigame/undo.patch";
    const absolute = try std.fs.path.join(arena, &.{ self.project.root, patch });
    const folder = std.fs.path.dirname(absolute).?;
    const cwd = std.Io.Dir.cwd();
    cwd.createDirPath(self.io, folder) catch |err| return @errorName(err);
    // A project can come with links of its own, and git writes through one.
    const there = cwd.statFile(self.io, folder, .{ .follow_symlinks = false }) catch |err| return @errorName(err);
    if (there.kind == .sym_link) return ".zigame is a link, so what Undo has to write cannot go there";
    cwd.deleteFile(self.io, absolute) catch |err| if (err != error.FileNotFound) return @errorName(err);
    defer cwd.deleteFile(self.io, absolute) catch {};
    for (shas) |sha| {
        const before = try std.mem.concat(arena, u8, &.{ sha, "^" });
        const look = [_][]const u8{ "git", "diff-tree", "-p", "--binary", "--full-index", "--no-renames", "--output=" ++ patch, sha, before };
        const made = try git(self, arena, try left_out.allBut(arena, &look, files));
        if (!made.ok) return trimmed(made.stderr);
        const stat = cwd.statFile(self.io, absolute, .{}) catch |err| return @errorName(err);
        // It changed nothing else, which `git apply` calls an error.
        if (stat.size == 0) continue;
        // `git apply` takes a file for changed that was only written again.
        _ = try git(self, arena, &.{ "git", "update-index", "-q", "--refresh" });
        const applied = try git(self, arena, &.{ "git", "apply", "--index", "--3way", "--whitespace=nowarn", patch });
        if (!applied.ok) return trimmed(applied.stderr);
    }
    return null;
}

/// **Undo the checkpoint `entries[target]` as ONE commit**, and with it the
/// copies of what the agent made and then removed (`history.keptUnder`). Null
/// when it is done, else what Git said, with the project as it was.
fn takeBack(self: *Session, arena: Allocator, entries: []const StackEntry, subjects: []const []const u8, target: usize, aside: *Aside) api.Error!?[]const u8 {
    const under = try history_mod.keptUnder(arena, subjects, target);
    const over = try history_mod.keptOver(arena, subjects, target);
    var problem: ?[]const u8 = null;
    // Git's own way first. Where somebody wrote a file again that the agent had
    // made and removed, their copy stands over the agent's, and Git refuses to
    // take back the one below: then the copies go back file by file.
    for ([_]bool{ false, true }) |by_file| {
        if (by_file and under.len == 0) break;
        // A file this checkpoint wrote was changed again and removed since, and
        // Undo passed over the copy: then the two go back together.
        for ([_]bool{ false, true }) |with_over| {
            if (with_over and over.len == 0) break;
            const shas = try shasOf(arena, entries, &.{ if (with_over) over else &.{}, &.{target}, if (by_file) &.{} else under });
            const files: []const FilesOf = if (by_file) try agentsFiles(self, arena, entries, target, under, if (with_over) &.{} else over) else &.{};
            const said = try revertAsOne(self, arena, shas, files, subjects[target], aside) orelse return null;
            if (problem == null) problem = said;
        }
    }
    return problem;
}

/// **The agent's copies `under` a checkpoint, by file**, newest first: a file
/// goes back past each of them, and stays as somebody else left it where a newer
/// commit of theirs holds it. `over` are copies above the checkpoint that stay.
fn agentsFiles(self: *Session, arena: Allocator, entries: []const StackEntry, target: usize, under: []const usize, over: []const usize) api.Error![]const FilesOf {
    var theirs: std.StringHashMapUnmanaged(void) = .empty;
    for (over) |index| for (try changedIn(self, arena, entries[index].sha)) |file| try theirs.put(arena, file, {});
    var found: std.ArrayList(FilesOf) = .empty;
    for (target + 1..under[under.len - 1] + 1) |index| {
        const is_agents = std.mem.indexOfScalar(usize, under, index) != null;
        var files: std.ArrayList([]const u8) = .empty;
        for (try changedIn(self, arena, entries[index].sha)) |file| {
            if (theirs.contains(file)) continue;
            if (is_agents) try files.append(arena, file) else try theirs.put(arena, file, {});
        }
        if (files.items.len > 0) try found.append(arena, .{ .sha = entries[index].sha, .files = files.items });
    }
    return found.items;
}

/// The files a commit changed, and those of them that it deleted.
fn changedAndDeletedIn(self: *Session, arena: Allocator, sha: []const u8, changed: *std.ArrayList([]const u8), deleted: *std.ArrayList([]const u8)) api.Error!void {
    const listed = try gitRaw(self, arena, &.{ "git", "diff-tree", "-r", "-z", "--no-commit-id", "--no-renames", "--name-status", sha });
    if (!listed.ok) return fail("git diff-tree", trimmed(listed.stderr), error.GitFailed);
    const words = try namesIn(arena, listed.stdout);
    var index: usize = 0;
    while (index + 1 < words.len) : (index += 2) {
        try changed.append(arena, words[index + 1]);
        if (words[index][0] == 'D') try deleted.append(arena, words[index + 1]);
    }
}

/// The files a commit changed, as Git spells them.
fn changedIn(self: *Session, arena: Allocator, sha: []const u8) api.Error![]const []const u8 {
    const listed = try gitRaw(self, arena, &.{ "git", "diff-tree", "-r", "-z", "--no-commit-id", "--no-renames", "--name-only", sha });
    if (!listed.ok) return fail("git diff-tree", trimmed(listed.stderr), error.GitFailed);
    return namesIn(arena, listed.stdout);
}

/// What `git revert` calls the commit that takes back one called `subject`.
fn inverseSubject(arena: Allocator, subject: []const u8) error{OutOfMemory}![]const u8 {
    if (std.mem.startsWith(u8, subject, revert_prefix)) {
        const undone = subject[revert_prefix.len..];
        if (!std.mem.startsWith(u8, undone, revert_prefix)) return std.mem.concat(arena, u8, &.{ reapply_prefix, undone });
    }
    return std.mem.concat(arena, u8, &.{ revert_prefix, subject, "\"" });
}

fn revertBody(arena: Allocator, shas: []const []const u8) error{OutOfMemory}![]const u8 {
    const lines = try arena.alloc([]const u8, shas.len);
    for (shas, lines) |sha, *line| line.* = try std.mem.concat(arena, u8, &.{ "This reverts commit ", sha, "." });
    return std.mem.join(arena, "\n", lines);
}

/// Undo one checkpoint: revert the newest `agent: ` / `edit: ` commit that
/// is not already undone, then reload the open scene from disk so the live
/// world follows.
///
/// **It is a stack, not a toggle.** History is linear and nothing is ever
/// rewritten, so an undo is a new `git revert` commit — which means HEAD
/// after one undo is a `Revert "…"`, and reading HEAD alone would report
/// "nothing to undo" on the second Ctrl+Z. The target is found by walking
/// back over the run of undos, letting each cancel the checkpoint below it,
/// and taking the first checkpoint left standing (`history.undoTarget`,
/// which is also what the strip's buttons read). Undo is therefore
/// repeatable down to the project's first checkpoint, and a rollback or a
/// restore ends the run — those replace the tree wholesale and a reverse
/// patch across one would not apply. Roll back instead; it reaches any
/// checkpoint.
///
/// The copies of what the agent made and then removed go back with their
/// checkpoint, in the one commit (`history.keptUnder`).
///
/// A revert git cannot apply (uncommitted edits to the same files) is
/// aborted and reported as `GitFailed`; the tree is left as it was. This is
/// the human's action (the editor's Undo, `zigame undo`), deliberately not
/// an MCP tool.
pub fn undoLastCheckpoint(self: *Session, allocator: Allocator) UndoError!UndoResult {
    const update_key: manifest_sign.HeldSecret = try .hold(allocator, self.io, self.project.root);
    defer update_key.putBack();
    const stack = try readStack(self, allocator, "undo: git log");
    defer freeStack(allocator, stack);
    if (stack.entries.len == 0) {
        log.err("undo: nothing to undo: the history has only its first checkpoint", .{});
        return error.NotAnAgentCheckpoint;
    }
    const subjects = try subjectsOf(allocator, stack.entries);
    defer allocator.free(subjects);

    const target = history_mod.undoTarget(subjects) orelse {
        log.err("undo: nothing left to undo from {s} (\"{s}\") — every checkpoint below it is already undone, or the line reaches a rollback", .{
            stack.entries[0].sha[0..7],
            stack.entries[0].subject,
        });
        return error.NotAnAgentCheckpoint;
    };
    const sha = stack.entries[target].sha;
    const subject = stack.entries[target].subject;
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // The revert rewrites the scene file and we reload it ourselves below;
    // keep the watcher from reloading it a second time.
    if (self.scene_path) |scene| {
        if (self.watcher) |watcher| watcher.expectWrite(scene) catch |err| log.warn("undo: self-write not suppressed ({s})", .{@errorName(err)});
    }
    var aside: Aside = .{};
    if (try takeBack(self, arena, stack.entries, subjects, target, &aside)) |problem| {
        if (isInTheWay("undo", problem)) return error.FileInTheWay;
        // Say what git saw: a refused revert is almost always "local changes
        // would be overwritten", and the user (or a flaky-test hunt) needs the
        // file list.
        if (git(self, arena, &.{ "git", "status", "--porcelain", "--untracked-files=no" })) |status| {
            if (trimmed(status.stdout).len > 0) log.warn("undo: uncommitted changes in the project: {s}", .{trimmed(status.stdout)});
        } else |_| {}
        return fail("undo: git revert", problem, error.GitFailed);
    }

    // The scene on disk is the reverted one now: that exact state is ours.
    if (self.scene_path) |scene| {
        if (self.watcher) |watcher| watcher.confirmWrite(scene) catch {};
    }
    const reverted_sha = try allocator.dupe(u8, sha);
    errdefer allocator.free(reverted_sha);
    const subject_copy = try allocator.dupe(u8, subject);
    errdefer allocator.free(subject_copy);
    const head = try headShaAndFiles(self, allocator);
    const revert_sha = head.sha;
    errdefer allocator.free(revert_sha);
    const files_changed = head.files_changed;
    const aside_copy = try aside.dupe(allocator);
    errdefer aside_copy.deinit(allocator);

    // The file is the truth again: bring the live world back to it. A failure
    // (the checkpoint had created the file, say) is logged by `reloadScene`
    // and keeps the previous world; the revert itself is done.
    if (self.scene_path != null) self.reloadScene() catch {};
    self.noteHistoryChanged();
    self.event_log.recordFmt(.undo, null, "", "{{\"reverted\":\"{s}\",\"files\":{d}}}", .{ sha[0..7], files_changed });
    log.info("undo: reverted {s} ({s}, {d} files)", .{ subject, sha[0..7], files_changed });
    return .{ .reverted_sha = reverted_sha, .subject = subject_copy, .revert_sha = revert_sha, .files_changed = files_changed, .aside = aside_copy };
}

/// Free an `undoLastCheckpoint` result.
pub fn freeUndoResult(allocator: Allocator, result: UndoResult) void {
    allocator.free(result.reverted_sha);
    allocator.free(result.subject);
    allocator.free(result.revert_sha);
    result.aside.deinit(allocator);
}

/// The subject prefix `git revert --no-edit` writes, and so the marker that
/// says a commit is an undo. **Never retyped**: same rule as the checkpoint
/// prefixes, one spelling per string in the engine.
pub const revert_prefix = history_mod.prefix.undo;

/// What git 2.36 and later write instead of a nested `Revert "Revert "`: a
/// redo. Same source.
pub const reapply_prefix = history_mod.prefix.redo;

/// What `redoLastUndo` did. Free with `freeRedoResult`.
pub const RedoResult = struct {
    /// Full sha of the commit the redo created (HEAD afterwards).
    commit: []u8,
    /// The checkpoint subject that is back (`agent: …`).
    subject: []u8,
    /// Files the redo commit touches.
    files_changed: u32,
    /// As on `UndoResult`.
    aside: Aside = .{},

    /// What came back, without the prefix — the words the status strip says
    /// after "Redid: ". Borrowed from `subject`.
    pub fn caption(self: RedoResult) []const u8 {
        return history_mod.captionOf(self.subject);
    }
};

pub const RedoError = error{
    /// The redo stack is empty: either nothing was undone, or a new
    /// checkpoint was made after the undos and ended the run (as it does in
    /// any editor). Nothing was changed.
    NotAnUndo,
    /// The project has uncommitted changes; git would refuse the revert
    /// halfway and leave a conflict behind. Nothing was changed.
    WorkingTreeDirty,
    /// As on `UndoError`.
    FileInTheWay,
} || api.Error;

/// Redo the last undo — Ctrl+Y to `undoLastCheckpoint`'s Ctrl+Z.
///
/// `undoLastCheckpoint` reverts a checkpoint by committing its inverse, so
/// redoing is reverting THAT commit: history stays linear and the redo is
/// itself undoable, which is why neither op ever rewrites a commit. Two
/// refusals, both checked before anything is touched: HEAD must be the
/// revert of an `agent:` checkpoint, and the working tree must be clean (a
/// revert over local edits stops in a conflict, and a half-applied redo is
/// the one state a person cannot reason about).
///
/// Like undo this is the human's action — the editor's Ctrl+Y, `zigame
/// redo` — and deliberately not an MCP tool: an agent that wants a change
/// back makes it again.
pub fn redoLastUndo(self: *Session, allocator: Allocator) RedoError!RedoResult {
    const update_key: manifest_sign.HeldSecret = try .hold(allocator, self.io, self.project.root);
    defer update_key.putBack();
    const stack = try readStack(self, allocator, "redo: git log");
    defer freeStack(allocator, stack);
    if (stack.entries.len == 0) {
        log.err("redo: nothing to put back: the history has only its first checkpoint", .{});
        return error.NotAnUndo;
    }
    const subjects = try subjectsOf(allocator, stack.entries);
    defer allocator.free(subjects);

    const target = history_mod.redoTarget(subjects) orelse {
        log.err("redo: nothing to put back — {s} (\"{s}\") is not an undo, so the redo run has ended", .{
            stack.entries[0].sha[0..7],
            stack.entries[0].subject,
        });
        return error.NotAnUndo;
    };
    const sha = stack.entries[target].sha;
    const subject = stack.entries[target].subject;

    const status = try git(self, allocator, &.{ "git", "status", "--porcelain", "--untracked-files=no" });
    defer freeGitResult(allocator, status);
    if (status.ok and trimmed(status.stdout).len > 0) {
        log.err("redo: the project has uncommitted changes, which a revert would collide with: {s}", .{trimmed(status.stdout)});
        return error.WorkingTreeDirty;
    }

    // The revert rewrites the scene file and we reload it ourselves below.
    if (self.scene_path) |scene| {
        if (self.watcher) |watcher| watcher.expectWrite(scene) catch |err| log.warn("redo: self-write not suppressed ({s})", .{@errorName(err)});
    }
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    var aside: Aside = .{};
    if (try revertAsOne(self, arena_state.allocator(), &.{sha}, &.{}, subject, &aside)) |problem|
        return if (isInTheWay("redo", problem)) error.FileInTheWay else fail("redo: git revert", problem, error.GitFailed);
    if (self.scene_path) |scene| {
        if (self.watcher) |watcher| watcher.confirmWrite(scene) catch {};
    }

    // The subject of the checkpoint that is back: what the undone commit
    // was called, i.e. the quoted part of `Revert "agent: …"`.
    const restored = restoredSubject(subject);
    const subject_copy = try allocator.dupe(u8, restored);
    errdefer allocator.free(subject_copy);
    const head = try headShaAndFiles(self, allocator);
    const commit = head.sha;
    errdefer allocator.free(commit);
    const files_changed = head.files_changed;
    const aside_copy = try aside.dupe(allocator);
    errdefer aside_copy.deinit(allocator);
    if (self.scene_path != null) self.reloadScene() catch {};
    self.noteHistoryChanged();
    self.event_log.recordFmt(.undo, null, "", "{{\"redo\":true,\"subject\":{f}}}", .{std.json.fmt(restored, .{})});
    log.info("redo: put back {s} ({s}, {d} files)", .{ restored, commit[0..@min(commit.len, 7)], files_changed });
    return .{ .commit = commit, .subject = subject_copy, .files_changed = files_changed, .aside = aside_copy };
}

/// `Revert "agent: made the ball red"` → `agent: made the ball red`.
fn restoredSubject(subject: []const u8) []const u8 {
    const prefix: []const u8 = if (std.mem.startsWith(u8, subject, revert_prefix))
        revert_prefix
    else if (std.mem.startsWith(u8, subject, reapply_prefix))
        reapply_prefix
    else
        return subject;
    const inner = subject[prefix.len..];
    const end = std.mem.lastIndexOfScalar(u8, inner, '"') orelse return inner;
    return inner[0..end];
}

/// Free a `redoLastUndo` result.
pub fn freeRedoResult(allocator: Allocator, result: RedoResult) void {
    allocator.free(result.commit);
    allocator.free(result.subject);
    result.aside.deinit(allocator);
}
