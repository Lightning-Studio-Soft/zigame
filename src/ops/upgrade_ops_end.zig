//! **How a take ends** (`upgrade_ops.zig`, take): with the upgrade in a
//! checkpoint, or with the project as it was. Whatever stopped it (a file that
//! could not be written, git, zigame itself ended midway), the same is asked in
//! the same order, by the take and by the next look at the try:
//!
//! 1. **Is it in a checkpoint?** What a checkpoint made since has is the
//!    project's, and stays.
//! 2. **Has git's index some of it?** That goes first. A file put back under an
//!    index that still has the upgrade's would go into the person's next commit
//!    as the upgrade wrote it. So while another git has the index, nothing is
//!    put back yet.
//! 3. **The files**, each as it was before the take (`Files.putBack`).
//! 4. **The note** that they were being written, last: until it is gone, every
//!    look asks again.
const std = @import("std");
const api = @import("api.zig");
const git = @import("../history/git.zig");
const upgrade_ops = @import("upgrade_ops.zig");
const git_words = @import("upgrade_ops_git.zig");
const take_mod = @import("upgrade_ops_take.zig");

const Allocator = std.mem.Allocator;
const Patience = git_words.Patience;

/// How a take that did not get through ended.
pub const Ended = union(enum) {
    /// A checkpoint made since the take began has the upgrade, this one:
    /// nothing was touched.
    in_checkpoint: []const u8,
    /// The project has its own files again, and git's index too.
    back: take_mod.Files.Left,
    /// Not everything is as it was yet, and why: the next look tries again.
    not_yet: []const u8,
};

/// **See to a take that did not get through.** `state` is its note.
pub fn end(files: *const take_mod.Files, state: upgrade_ops.State, runner: *git.Runner, patience: Patience) api.Error!Ended {
    const arena = files.arena;
    const paths = try upgrade_ops.pathsOf(arena, files.changes);
    var saved: []const []const u8 = &.{};
    var rounds: usize = 0;
    while (true) : (rounds += 1) {
        const head = switch (try git_words.headOf(arena, runner)) {
            .commit => |commit| commit,
            .refused => |why| return .{ .not_yet = try cannotSay(arena, why) },
        };
        switch (try savedSince(files, runner, state, head, paths)) {
            .whole => |commit| return .{ .in_checkpoint = commit },
            .some => |some| saved = some,
            .refused => |why| return .{ .not_yet = try cannotSay(arena, why) },
        }
        const refused = try git_words.unstage(arena, runner, try without(arena, paths, saved), patience);
        // Whoever had the index may have made this very checkpoint: a git that
        // goes on after the zigame that started it was ended.
        const now = switch (try git_words.headOf(arena, runner)) {
            .commit => |commit| commit,
            .refused => |why| return .{ .not_yet = try cannotSay(arena, why) },
        };
        if (!std.mem.eql(u8, now, head) and rounds < 4) continue;
        const why = refused orelse break;
        return .{ .not_yet = try std.fmt.allocPrint(arena, "git's index has the upgrade still, so nothing is put back yet: {s}. Ask again once no other git is at it", .{why}) };
    }

    const left = try files.putBack(saved);
    if (left.stuck.len > 0) return .{ .not_yet = try std.fmt.allocPrint(
        arena,
        "{s} could not be put back as it was before the upgrade.{s} Ask again once the project's files can be read and written; what they were is kept in {s}",
        .{ try upgrade_ops.someOf(arena, left.stuck), try backWords(arena, left), try files.keptPath() },
    ) };
    if (upgrade_ops.clearNote(files, state)) try files.forget();
    return .{ .back = left };
}

fn cannotSay(arena: Allocator, why: []const u8) Allocator.Error![]const u8 {
    return std.fmt.allocPrint(arena, "git cannot say how far it came: {s}", .{why});
}

/// What checkpoints made since a take began have of the files it writes.
const Saved = union(enum) {
    /// All of it: this one is the upgrade's.
    whole: []const u8,
    /// These, whatever is in them.
    some: []const []const u8,
    refused: []const u8,
};

fn savedSince(files: *const take_mod.Files, runner: *git.Runner, state: upgrade_ops.State, head: []const u8, paths: []const []const u8) Allocator.Error!Saved {
    const arena = files.arena;
    if (std.mem.eql(u8, head, state.taken_on)) return .{ .some = &.{} };
    if (!git_words.isRepository(arena, runner)) return .{ .some = &.{} };
    var saved: []const []const u8 = undefined;
    if (try git_words.knows(arena, runner, state.taken_on)) {
        // zigame's own checkpoint of it, whatever was made of its files since.
        if (try git_words.commitCalled(arena, runner, state.taken_on, head, try upgrade_ops.subjectOf(arena, state))) |commit| return .{ .whole = commit };
        saved = switch (try git_words.changedBetween(arena, runner, state.taken_on, head, paths)) {
            .paths => |changed| changed,
            .refused => |why| return .{ .refused = why },
        };
    } else {
        // The history was made anew since. It has what was on the disk then,
        // which is the project's own of a file the take had not come to.
        const unsaved = switch (try git_words.unsavedOf(arena, runner, paths)) {
            .paths => |some| some,
            .refused => |why| return .{ .refused = why },
        };
        saved = try files.moved(try without(arena, paths, unsaved));
    }
    // Somebody's own checkpoint of everything.
    return if (saved.len == paths.len) .{ .whole = head } else .{ .some = saved };
}

/// `paths` but for those of `taken_out`.
fn without(arena: Allocator, paths: []const []const u8, taken_out: []const []const u8) Allocator.Error![]const []const u8 {
    if (taken_out.len == 0) return paths;
    var gone: std.StringHashMapUnmanaged(void) = .empty;
    for (taken_out) |path| try gone.put(arena, path, {});
    var rest: std.ArrayList([]const u8) = .empty;
    for (paths) |path| if (!gone.contains(path)) try rest.append(arena, path);
    return rest.items;
}

fn backWords(arena: Allocator, left: take_mod.Files.Left) Allocator.Error![]const u8 {
    if (left.back.len == 0) return "";
    return std.fmt.allocPrint(arena, " Put back as before the upgrade: {s}.", .{try upgrade_ops.someOf(arena, left.back)});
}

/// What a look put back that a zigame ended midway had left, and what it did
/// not, for a person; null when there was nothing.
pub fn putBackWords(arena: Allocator, left: take_mod.Files.Left) Allocator.Error!?[]const u8 {
    if (left.back.len + left.changed.len + left.saved.len == 0) return null;
    var words: std.ArrayList(u8) = .empty;
    try words.appendSlice(arena, "zigame was closed while it was writing this upgrade into the project.");
    try words.appendSlice(arena, try backWords(arena, left));
    if (left.changed.len > 0) try words.print(arena, " Changed since, so left as you have it: {s} (the checkpoint before has what it was).", .{try upgrade_ops.someOf(arena, left.changed)});
    if (left.saved.len > 0) try words.print(arena, " In a checkpoint made since, so left as it is: {s}.", .{try upgrade_ops.someOf(arena, left.saved)});
    return words.items;
}
