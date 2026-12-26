//! **The history, read and acted on**: the checkpoint list and the sheet's side lists
//! rebuilt when `Session.historyRevision()` moves, and every history click (Undo, Redo,
//! rollbacks, versions, forks, compare) applied after the list has been drawn.
//!
//! Methods of `ChatPane`, re-declared on it (`chat_pane.zig`), so `pane.name()` works as before.

const std = @import("std");
const conversation = @import("conversation.zig");
const history_cards = @import("history_cards.zig");
const GitCard = @import("git_card.zig").GitCard;
const Session = @import("../ops/ops.zig").Session;
const checkpoint_ops = @import("../ops/checkpoint_ops.zig");
const history_background = @import("../ops/history_background.zig");
const log = @import("../util/log.zig").scoped(.chat);
const chat_pane = @import("chat_pane.zig");
const tip_line = @import("tip_line.zig");
const ChatPane = chat_pane.ChatPane;
const ConfirmClick = chat_pane.ConfirmClick;
const Followup = chat_pane.Followup;

/// Re-list the history when `Session.historyRevision()` has moved — the
/// one counter that changes on a checkpoint, an undo, a redo, a rollback,
/// a version, a fork, a switch or a restore, **including one made through
/// the mailbox from another thread**. Costs nothing on a frame where
/// nothing happened: one integer compare.
pub fn refreshHistory(self: *ChatPane) void {
    const revision = self.session.historyRevision();
    if (self.history_revision == null or self.history_revision.? != revision) {
        self.history_revision = revision;
        self.rebuildHistory();
    }
    // **The history moved on without the last turn** (the clean-account
    // live gate, `48-rolled-back.png`: "Undo this turn" still offered after
    // a rollback). Its chips about the turn go, and its row is no longer
    // the checkpoint Undo reverts.
    if (self.turn_revision) |seen| {
        if (seen != revision) {
            self.turn_revision = null;
            self.suggestions.removeTurnScoped();
            self.latest_checkpoint = null;
        }
    }
    // ⚠ **The other three lists are three more `ops` calls, and each one is
    // git.** Measured live on this machine (2026-09-05, instrumented
    // build): a full re-list was 1.2–1.7 s — `ops.history` 320–650 ms and
    // roughly 400 ms each for the versions, the forks and the kept-aside
    // sets — while the undo it is reacting to takes 75–151 ms. That is
    // where "the strip lags a history op by seconds" came from, and it is
    // why only the STRIP's list is rebuilt on every op: nothing but the
    // sheet draws the other three. Each call used to re-open the
    // repository and re-check its health with git; the session keeps the
    // location and the health is read from the git dir now, so the
    // strip's re-list is ONE `git log` (docs/HISTORY.md; `history_sheet_tests.zig` counts it).
    if (self.sheet == null) return;
    if (self.side_revision) |seen| {
        if (seen == revision) return;
    }
    self.rebuildSideLists();
}

/// Build the sheet's three lists now, whatever the sheet is doing —
/// `/versions` says how many there are in the same breath as opening it.
pub fn ensureSideLists(self: *ChatPane) void {
    const revision = self.session.historyRevision();
    if (self.side_revision) |seen| {
        if (seen == revision) return;
    }
    self.rebuildSideLists();
}

/// The named versions, the forks and the kept-aside sets: three `ops`
/// calls into their own arena.
pub fn rebuildSideLists(self: *ChatPane) void {
    self.side_revision = self.session.historyRevision();
    _ = self.side_arena.reset(.retain_capacity);
    const arena = self.side_arena.allocator();
    self.versions = &.{};
    self.forks = &.{};
    self.main_line = "";
    self.aside = &.{};
    self.aside_total = "";
    if (self.history_missing) return;
    const seconds = @divFloor(std.Io.Timestamp.now(self.session.io, .real).toMilliseconds(), 1000);
    const ops = self.session.ops();

    if (ops.listVersions(self.allocator)) |listed| {
        defer listed.deinit();
        self.versions = history_cards.buildVersions(arena, listed, seconds) catch &.{};
    } else |err| log.warn("versions not listed: {s}", .{@errorName(err)});

    if (ops.listForks(self.allocator)) |listed| {
        defer listed.deinit();
        self.forks = history_cards.buildForks(arena, listed, seconds) catch &.{};
        self.main_line = arena.dupe(u8, listed.main_line) catch "";
    } else |err| log.warn("forks not listed: {s}", .{@errorName(err)});

    if (ops.listAside(self.allocator)) |listed| {
        defer listed.deinit();
        self.aside = history_cards.buildAside(arena, listed, seconds) catch &.{};
        self.aside_total = history_cards.asideTotal(arena, listed) catch "";
    } else |err| log.warn("aside sets not listed: {s}", .{@errorName(err)});
}

/// Read the checkpoints into the history arena: one `ops` call — one
/// `git log` — only ever on a revision change.
pub fn rebuildHistory(self: *ChatPane) void {
    _ = self.history_arena.reset(.retain_capacity);
    const arena = self.history_arena.allocator();
    self.history = .{};
    self.history_problem = "";
    self.history_missing = false;
    // An open "What changed" list lived in the arena just reset.
    self.row_changes = .{};
    if (self.sheet) |*sheet| sheet.changes_open = null;

    const seconds = @divFloor(std.Io.Timestamp.now(self.session.io, .real).toMilliseconds(), 1000);
    const ops = self.session.ops();

    // No main line: the strip draws the branch, never the main line, and
    // reading it is a `git config` process of its own.
    // One more than is listed: it only tells whether there are older ones.
    const log_result = ops.history(self.allocator, .{ .limit = history_cards.list_limit + 1, .main_line = false }) catch |err| {
        nameProblem(self, err);
        return;
    };
    defer log_result.deinit();
    if (log_result.head.len == 0) {
        // A repository with no commit in it: the same to a person.
        nameProblem(self, error.NotARepository);
    } else self.git_card.fault = null;
    var listed = log_result;
    listed.checkpoints = listed.checkpoints[0..@min(listed.checkpoints.len, history_cards.list_limit)];
    self.history = history_cards.build(arena, listed, seconds) catch |err| {
        log.err("history model: {s}", .{@errorName(err)});
        return;
    };
    self.history.older = log_result.checkpoints.len > listed.checkpoints.len;
}

/// A detached HEAD or a half-finished merge is a state to NAME, not an empty
/// strip: the person can act on the words. So is a Git that is not there or
/// does not work.
fn nameProblem(self: *ChatPane, err: anyerror) void {
    self.history_problem = self.git_card.whatIsWrong(self, err) orelse whyNoHistory(err, self.git_card.isHere(self));
    self.history_missing = err == error.NotARepository or GitCard.isNeeded(self);
}

/// What every refusal comes from on a computer without git.
pub const no_git = "undo and the history need Git, a free program (git-scm.com)";

/// What the strip says where the history cannot be read. `has_git` is null when
/// nobody could look.
pub fn whyNoHistory(err: anyerror, has_git: ?bool) []const u8 {
    return if (has_git orelse true) historyProblemText(err) else no_git;
}

/// What a history refusal says in the strip. Every one of these is a state
/// a person can get out of, so each is named rather than logged.
pub fn historyProblemText(err: anyerror) []const u8 {
    return switch (err) {
        error.NotARepository => "this project has no history yet",
        error.NotAProject => "no project.json here",
        error.DetachedHead => "git is on a detached HEAD; check a branch out to use the history",
        error.OperationInProgress => "git is mid-merge or mid-rebase; finish or abort it first",
        error.GitFailed => "git could not read the history (see the log drawer)",
        else => "the history is unavailable (see the log drawer)",
    };
}

/// Every history click, applied after the list has been drawn. All of them
/// are `Session` operations and none of them is an agent one, so this runs
/// the same with a live agent, in `--demo` and with no agent at all.
///
/// The rule the whole feature turns on: **the four calls that rewrite the
/// working tree are reached only through the confirmation card.** A click
/// on a chip or a row PLANS (read-only); the card collects the choices; the
/// card's own button is the only place `rollback`, `returnToLatest`,
/// `switchTo` or `restoreAside` is called. So is `deleteAside`.
pub fn applyHistory(self: *ChatPane, followup: Followup) !void {
    switch (followup) {
        .history_open => |tab| {
            if (self.sheet) |*sheet| {
                sheet.tab = tab;
            } else {
                self.sheet = .{ .tab = tab };
            }
        },
        .history_plan => |request| try self.planHistory(request.target.slice(), request.action),
        .history_confirm => |click| try self.applyHistoryConfirm(click.index, click.click),
        .history_undo => try self.applyUndo(),
        .history_redo => try self.applyRedo(),
        .history_save_version => |ref| try self.applySaveVersion(ref.slice()),
        .history_delete_version => |ref| try self.applyDeleteVersion(ref.slice()),
        .history_fork => |ref| try self.applyFork(ref.slice()),
        .history_restore_aside => |ref| try self.planAside(ref.slice(), .restore_aside),
        .history_delete_aside => |ref| try self.planAside(ref.slice(), .delete_aside),
        .history_compare => |ref| try self.applyCompare(ref.slice()),
        .history_make_main => |ref| try self.applyMakeMainLine(ref.slice()),
        .history_keep_both => |ref| try self.applyKeepBoth(ref.slice()),
        .history_start => try self.applyStartHistory(),
        else => {},
    }
}

/// Plan a rollback (or a fork switch) and put the confirmation card up.
/// `planRollback` / `planSwitch` touch nothing: this is what makes clicking
/// a chip safe.
pub fn planHistory(self: *ChatPane, target: []const u8, action: conversation.HistoryAction) !void {
    if (target.len == 0) {
        try self.convo.appendSystem("there is nothing newer to return to");
        return;
    }
    const ops = self.session.ops();
    const plan = switch (action) {
        .switch_fork => ops.planSwitch(self.allocator, target),
        else => ops.planRollback(self.allocator, target),
    } catch |err| {
        try self.convo.appendSystemFmt("could not plan it: {s}", .{historyProblemText(err)});
        return;
    };
    defer plan.deinit();
    _ = try self.convo.appendHistoryConfirm(plan, action, if (action == .switch_fork) target else "");
    self.stick_to_bottom = true;
    self.sheet = null;
}

/// Put the same confirmation card up for a kept-aside set. The set is
/// re-read from disk rather than remembered: `restoreAside` removes it on
/// success, so a stale copy would offer a set that is no longer there.
pub fn planAside(self: *ChatPane, id: []const u8, action: conversation.HistoryAction) !void {
    const sets = self.session.ops().listAside(self.allocator) catch |err| {
        try self.convo.appendSystemFmt("could not read the kept-aside files: {s}", .{historyProblemText(err)});
        return;
    };
    defer sets.deinit();
    const set = sets.find(id) orelse {
        try self.convo.appendSystemFmt("there is no kept-aside set called {s} any more", .{id});
        return;
    };
    _ = try self.convo.appendAsideConfirm(set, action);
    self.stick_to_bottom = true;
    self.sheet = null;
}

/// A button on a confirmation card. The choices are recorded on the card;
/// only `.confirm` calls anything that writes.
pub fn applyHistoryConfirm(self: *ChatPane, index: usize, click: ConfirmClick) !void {
    const card = self.convo.historyConfirmAt(index) orelse return;
    if (card.answered) return;
    switch (click) {
        .delete_files => {
            card.deleted_choice = .delete;
            return;
        },
        .keep_aside => {
            card.deleted_choice = .keep_aside;
            return;
        },
        .save_first => {
            card.dirty_choice = .save_first;
            return;
        },
        .discard => {
            card.dirty_choice = .discard;
            return;
        },
        .stop_play => {
            self.session.ops().setPlayState(.stopped) catch |err| {
                card.problem = try self.convo.ownFmt("could not stop the game: {s}", .{@errorName(err)});
                return;
            };
            card.playing = false;
            card.problem = "";
            return;
        },
        .cancel => {
            card.answered = true;
            self.convo.replaceWithSystem(index, "Cancelled — nothing was changed");
            return;
        },
        .confirm => {},
    }
    if (!card.ready()) return;
    try self.runHistoryAction(index, card);
}

/// The one place a working-tree rewrite is called from.
pub fn runHistoryAction(self: *ChatPane, index: usize, card: *conversation.HistoryConfirm) !void {
    const ops = self.session.ops();
    // The card's own strings die with the entry it is replaced by, so the
    // target is copied before anything can move the conversation.
    var target_buffer: [128]u8 = undefined;
    const length = @min(card.target.len, target_buffer.len);
    @memcpy(target_buffer[0..length], card.target[0..length]);
    const target = target_buffer[0..length];
    const choices = card.choices();
    const action = card.action;

    switch (action) {
        .restore_aside => {
            const result = ops.restoreAside(self.allocator, target) catch |err| return self.reportHistoryFailure(index, err);
            defer result.deinit();
            card.answered = true;
            self.convo.replaceWithSystem(index, try self.convo.ownFmt("Restored {d} file{s} from {s}{f}", .{
                result.restored.len,
                if (result.restored.len == 1) "" else "s",
                target,
                history_cards.AsideNote{ .note = try self.convo.ownFmt("{f}", .{result.kept}) },
            }));
        },
        .delete_aside => {
            const deleted = ops.deleteAside(self.allocator, target) catch |err| return self.reportHistoryFailure(index, err);
            card.answered = true;
            var size: [32]u8 = undefined;
            self.convo.replaceWithSystem(index, try self.convo.ownFmt("Deleted {d} file{s}, {s}, kept aside as {s}", .{
                deleted.files,
                if (deleted.files == 1) "" else "s",
                history_cards.writeSize(&size, deleted.bytes),
                target,
            }));
        },
        .switch_fork => {
            const result = ops.switchTo(self.allocator, .{ .fork = target, .choices = choices }) catch |err| return self.reportHistoryFailure(index, err);
            defer result.deinit();
            card.answered = true;
            self.convo.replaceWithSystem(index, try self.convo.ownFmt("Switched to {s} at {s} \"{s}\"{f}", .{
                result.branch,
                history_cards.clip(result.tip, 7),
                result.tip_caption,
                history_cards.AsideNote{ .deleted = result.aside != null, .note = try self.convo.ownFmt("{f}", .{result.kept}) },
            }));
        },
        .rollback, .return_to_latest => {
            const result = (if (action == .return_to_latest)
                ops.returnToLatest(self.allocator, choices)
            else
                ops.rollback(self.allocator, .{ .id = target, .choices = choices })) catch |err| return self.reportHistoryFailure(index, err);
            defer result.deinit();
            card.answered = true;
            self.convo.replaceWithSystem(index, try self.convo.ownFmt("{s} {s} \"{s}\" — {d} file{s}{f}", .{
                if (action == .return_to_latest) "Returned to" else "Rolled back to",
                history_cards.clip(result.target, 7),
                result.target_caption,
                result.files_changed,
                if (result.files_changed == 1) "" else "s",
                history_cards.AsideNote{ .deleted = result.aside != null, .note = try self.convo.ownFmt("{f}", .{result.kept}) },
            }));
        },
    }
    self.stick_to_bottom = true;
}

/// A refused history call, said on the card rather than logged: every one
/// of these is something the person can act on.
pub fn reportHistoryFailure(self: *ChatPane, index: usize, err: anyerror) !void {
    const card = self.convo.historyConfirmAt(index) orelse return;
    if (err == error.PlayInProgress) {
        card.playing = true;
        card.problem = "";
        return;
    }
    const is_set = card.action == .restore_aside or card.action == .delete_aside;
    card.problem = if (is_set and err == error.NotFound)
        "that set of files is not there any more"
    else if (card.action == .delete_aside and err == error.IoFailed)
        "not all of it could be deleted: is a file of it open in another program? (see the log drawer)"
    else switch (err) {
        error.DeletedChoiceRequired => "choose what happens to the deleted files first",
        error.DirtyChoiceRequired => "choose what happens to your unsaved edits first",
        error.AlreadyAtLatest => "you are already at the latest checkpoint",
        error.NotFound => "that checkpoint is not in this project's history any more",
        error.TreeNotClean => "git left the tree unclean; see the log drawer",
        error.EnvInTheWay => "it would write over a .env that no checkpoint holds: move that file out of the project first (the log drawer names it)",
        else => try self.convo.ownFmt("it did not run: {s}", .{historyProblemText(err)}),
    };
}

/// "Start one": what is in the project now becomes its first checkpoint. Git
/// works at it off the frame; `pumpHistoryStart` says how it ended.
pub fn applyStartHistory(self: *ChatPane) !void {
    self.history_start_problem = "";
    if (self.session.history_start.background()) {
        const begins = history_background.start(self.session) catch |err| return historyDidNotStart(self, err);
        // Begun somewhere else in the meantime: the list is read again.
        if (!begins) self.history_revision = null;
        return;
    }
    const first = self.session.ops().startHistory(self.allocator) catch |err| return historyDidNotStart(self, err);
    defer Session.freeCheckpointResult(self.allocator, first);
    self.history_revision = null;
    if (first.commit.len > 0) try historyStarted(self, .{ .files = first.files_changed, .kept_out = first.kept_out });
}

/// Once a frame: the history the button began is there, or is not.
pub fn pumpHistoryStart(self: *ChatPane) void {
    const news = self.session.history_start.takeNews() orelse return;
    self.history_revision = null;
    const begun = news catch |err| return historyDidNotStart(self, err);
    historyStarted(self, begun) catch |err| log.err("the history began, and the chat could not say so ({s})", .{@errorName(err)});
}

fn historyStarted(self: *ChatPane, begun: history_background.Jobs.Begun) !void {
    try self.convo.appendSystemFmt("This project has a history now: {d} file{s} in its first checkpoint", .{ begun.files, if (begun.files == 1) "" else "s" });
    if (begun.kept_out.any()) try self.convo.appendSystemFmt("{f}", .{begun.kept_out});
    self.stick_to_bottom = true;
}

/// Said under the button, which stays.
pub fn historyDidNotStart(self: *ChatPane, err: anyerror) void {
    self.history_start_problem = switch (err) {
        error.GitFailed => "Git could not make the first checkpoint (see the log drawer)",
        else => historyProblemText(err),
    };
}

/// Redo from the strip, said in the same words `Ctrl+Y` uses.
pub fn applyRedo(self: *ChatPane) !void {
    const result = self.session.redoLastUndo(self.allocator) catch |err| {
        const reason: []const u8 = switch (err) {
            error.NotAnUndo => "the last commit is not an undo",
            error.WorkingTreeDirty => "save or undo your edits first, then redo",
            error.FileInTheWay => checkpoint_ops.in_the_way_of_redo,
            error.GitFailed => "git could not redo it (see the log drawer)",
            else => @errorName(err),
        };
        try self.convo.appendSystemFmt("redo failed: {s}", .{reason});
        return;
    };
    defer Session.freeRedoResult(self.allocator, result);
    try self.convo.appendSystemFmt("Redone — \"{s}\" ({d} file{s}, scene reloaded){f}", .{
        result.subject,
        result.files_changed,
        if (result.files_changed == 1) "" else "s",
        history_cards.AsideNote{ .note = result.aside.note },
    });
    self.stick_to_bottom = true;
}

/// Undo from the strip: the same `Session.undoLastCheckpoint` the chat's
/// Undo row and `Ctrl+Z` call, said as a note.
pub fn applyUndo(self: *ChatPane) !void {
    const result = self.session.undoLastCheckpoint(self.allocator) catch |err| {
        const reason: []const u8 = switch (err) {
            error.NotAnAgentCheckpoint => "the last commit is not a checkpoint",
            error.FileInTheWay => checkpoint_ops.in_the_way_of_undo,
            error.GitFailed => "git could not revert it (unsaved edits to the same files? see the log drawer)",
            else => @errorName(err),
        };
        try self.convo.appendSystemFmt("undo failed: {s}", .{reason});
        return;
    };
    defer Session.freeUndoResult(self.allocator, result);
    self.latest_checkpoint = null;
    tip_line.noteUndo(self);
    try self.convo.appendSystemFmt("Undone — \"{s}\" ({d} file{s} reverted, scene reloaded){f}", .{
        result.subject,
        result.files_changed,
        if (result.files_changed == 1) "" else "s",
        history_cards.AsideNote{ .note = result.aside.note },
    });
    self.stick_to_bottom = true;
}

pub fn applySaveVersion(self: *ChatPane, target: []const u8) !void {
    const sheet = if (self.sheet) |*value| value else null;
    var name_buffer: [64]u8 = @splat(0);
    const typed = if (sheet) |value| std.mem.trim(u8, std.mem.sliceTo(&value.name, 0), " \t\r\n") else "";
    const length = @min(typed.len, name_buffer.len - 1);
    @memcpy(name_buffer[0..length], typed[0..length]);
    const name = name_buffer[0..length];
    if (name.len == 0) {
        try self.convo.appendSystem("a version needs a name");
        return;
    }
    const slug = self.session.ops().saveVersion(self.allocator, .{ .name = name, .at = target }) catch |err| {
        try self.convo.appendSystemFmt("could not save the version: {s}", .{versionProblemText(err)});
        return;
    };
    defer self.allocator.free(slug);
    try self.convo.appendSystemFmt("Saved version \"{s}\" ({s}) on {s}", .{ name, slug, history_cards.clip(target, 7) });
    self.stick_to_bottom = true;
}

pub fn applyDeleteVersion(self: *ChatPane, slug: []const u8) !void {
    self.session.ops().deleteVersion(self.allocator, slug) catch |err| {
        try self.convo.appendSystemFmt("could not delete the version: {s}", .{versionProblemText(err)});
        return;
    };
    try self.convo.appendSystemFmt("Deleted the version \"{s}\" — the checkpoint itself is untouched", .{slug});
}

/// Fork from here, named by what the row's field holds (`openNameField`).
pub fn applyFork(self: *ChatPane, target: []const u8) !void {
    const sheet = if (self.sheet) |*value| value else null;
    var name_buffer: [64]u8 = @splat(0);
    const typed = if (sheet) |value| std.mem.trim(u8, std.mem.sliceTo(&value.name, 0), " \t\r\n") else "";
    const length = @min(typed.len, name_buffer.len - 1);
    @memcpy(name_buffer[0..length], typed[0..length]);
    const name = name_buffer[0..length];
    if (name.len == 0) {
        try self.convo.appendSystem("a fork needs a name");
        return;
    }
    const slug = self.session.ops().fork(self.allocator, .{ .name = name, .from = target }) catch |err| {
        try self.convo.appendSystemFmt("could not fork: {s}", .{versionProblemText(err)});
        return;
    };
    defer self.allocator.free(slug);
    try self.convo.appendSystemFmt("Forked \"{s}\" ({s}) from {s} — the main line is untouched; switch to it from /history", .{
        name,
        slug,
        history_cards.clip(target, 7),
    });
    self.stick_to_bottom = true;
}

pub fn applyCompare(self: *ChatPane, target: []const u8) !void {
    const current = if (self.history.effective_head.len > 0) self.history.effective_head else "HEAD";
    const comparison = self.session.ops().compare(self.allocator, .{ .a = target, .b = current }) catch |err| {
        try self.convo.appendSystemFmt("could not compare: {s}", .{historyProblemText(err)});
        return;
    };
    defer comparison.deinit();
    try self.convo.appendComparison(comparison);
    self.stick_to_bottom = true;
    self.sheet = null;
}

pub fn applyMakeMainLine(self: *ChatPane, slug: []const u8) !void {
    const result = self.session.ops().makeMainLine(self.allocator, slug) catch |err| {
        const reason: []const u8 = switch (err) {
            error.NotOnFork => "switch to the fork first, look at it, then promote it",
            error.PlayInProgress => "the game is playing; press Stop first",
            else => historyProblemText(err),
        };
        try self.convo.appendSystemFmt("could not make it the main line: {s}", .{reason});
        return;
    };
    defer result.deinit();
    try self.convo.appendSystemFmt("\"{s}\" is the main line now; the old one is kept as {s}", .{
        result.main_line,
        result.kept_as,
    });
    self.stick_to_bottom = true;
}

pub fn applyKeepBoth(self: *ChatPane, slug: []const u8) !void {
    const result = self.session.ops().keepBoth(self.allocator, slug) catch |err| {
        try self.convo.appendSystemFmt("could not read the two lines: {s}", .{historyProblemText(err)});
        return;
    };
    defer result.deinit();
    try self.convo.appendSystemFmt("Keeping both — {s} at {s} and {s} at {s}. Nothing was merged and nothing was lost.", .{
        result.main_line,
        history_cards.clip(result.main_tip, 7),
        result.fork_branch,
        history_cards.clip(result.fork_tip, 7),
    });
    self.stick_to_bottom = true;
}

/// What a version / fork refusal says.
pub fn versionProblemText(err: anyerror) []const u8 {
    return switch (err) {
        error.AlreadyExists => "there is already one with that name",
        error.InvalidName => "that name has nothing usable in it (letters, digits and dashes)",
        error.NotFound => "that checkpoint is not in this project's history",
        error.PlayInProgress => "the game is playing; press Stop first",
        else => historyProblemText(err),
    };
}
