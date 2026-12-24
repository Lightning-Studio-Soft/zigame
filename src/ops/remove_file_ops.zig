//! **Take one file out of the project** (docs/PROJECT_FORMAT.md → "Removing a
//! file"): the `remove_file` op, behind the agent's tool, `zigame remove-file`
//! and `/remove_file`. It keeps two promises:
//!
//! - **nothing breaks**: a file something uses is refused with the names of its
//!   users (`assets/usage.zig`, which `/assets` and `zigame asset rm` ask too),
//!   and so is one zigame reads by its name;
//! - **nothing is lost**: a file the history does not have as it stands is
//!   committed first, and one Git leaves out is refused. Undo brings back what the
//!   person had; what the agent itself wrote since the last checkpoint goes back
//!   with its turn (`whose`).
//!
//! What is the person's work or their record stays theirs (`neverRemoved`): a
//! scene, a play test, a saved game. They have `/scenes` and `/assets` for those.
const std = @import("std");
const api = @import("api.zig");
const asset_ops = @import("asset_ops.zig");
const asset_path = @import("../assets/asset_path.zig");
const checkpoint_ops = @import("checkpoint_ops.zig");
const credits_mod = @import("../assets/credits.zig");
const edit_trail_ops = @import("edit_trail_ops.zig");
const hot_reload_ops = @import("hot_reload_ops.zig");
const languages = @import("../ui/languages.zig");
const ops_mod = @import("ops.zig");
const prefab_ops = @import("prefab_ops.zig");
const scene_file_ops = @import("scene_file_ops.zig");
const usage = @import("../assets/usage.zig");
const watcher_mod = @import("../project/watcher.zig");
const log = @import("../util/log.zig").scoped(.ops);

const Allocator = std.mem.Allocator;
const Session = ops_mod.Session;

/// Users named in the sentence; past these, how many more there are.
const max_said: usize = 6;

/// Who takes the file away.
const Remover = enum { person, agent };

/// The `removeFile` op: `Session.ops()` calls it through the vtable.
pub fn opRemoveFile(ctx: *anyopaque, allocator: Allocator, request: api.RemoveFileRequest) api.Error!api.RemovedFile {
    return answer(ctx, allocator, request, .person);
}

/// The same for the agent (`Session.agentOps`).
pub fn opAgentRemoveFile(ctx: *anyopaque, allocator: Allocator, request: api.RemoveFileRequest) api.Error!api.RemovedFile {
    return answer(ctx, allocator, request, .agent);
}

fn answer(ctx: *anyopaque, allocator: Allocator, request: api.RemoveFileRequest, by: Remover) api.Error!api.RemovedFile {
    const session: *Session = @ptrCast(@alignCast(ctx));
    var result: api.RemovedFile = .{ .arena = try api.newArena(allocator) };
    errdefer api.freeArena(result.arena);
    result.refused = try remove(session, result.arena.allocator(), request.path, by, &result) orelse "";
    return result;
}

/// Null when the file is gone, else why it is not. Nothing is written before the
/// last reason to refuse.
fn remove(session: *Session, arena: Allocator, given: []const u8, by: Remover, result: *api.RemovedFile) api.Error!?[]const u8 {
    if (session.play_state != .stopped) return "stop the game first: it may read the file while it plays.";
    const asked = try relativePath(session, arena, given) orelse return try std.fmt.allocPrint(arena, "\"{s}\" is not a file of this project.", .{given});
    if (neverRemoved(asked)) |why| return try std.fmt.allocPrint(arena, "{s} stays, because {s}.", .{ asked, why });
    const absolute = session.project.resolve(arena, asked) catch return error.OutOfMemory;
    const stat = std.Io.Dir.cwd().statFile(session.io, absolute, .{ .follow_symlinks = false }) catch
        return try std.fmt.allocPrint(arena, "there is no {s}.", .{asked});
    if (stat.kind == .directory) return try std.fmt.allocPrint(arena, "{s} is a folder: name one file.", .{asked});

    // The agent's call waits for the end of it (`history_background.zig`).
    if (session.history_start.busy()) return "this project's history is only beginning, and nothing could bring the file back before it is there: try again in a moment.";
    // What Undo can bring back is what Git keeps.
    const files = try checkpoint_ops.keptFiles(session, arena) orelse
        return "this project has no Git history, so nothing could bring the file back: the person can delete it by hand.";
    const path = try spelled(session, arena, files, asked, stat.inode) orelse
        return try std.fmt.allocPrint(arena, "Git leaves {s} out (.gitignore), so Undo could not bring it back: the person can delete it by hand.", .{asked});
    result.path = path;

    // The scenes as they are open: the thing that used it may be gone already,
    // and its file is saved with the turn.
    const use = try usage.useOf(arena, &session.project, try scene_file_ops.openScenes(session, arena, false), path);
    result.users = try use.lines(arena);
    // A Blender file that nothing names is kept only where it would be lost.
    if (use.times != 0 and use.how != .source) return try usedSentence(arena, path, &use, result.users);

    var with: std.ArrayList([]const u8) = .empty;
    for (files) |file| if (usage.describes(file, path) and session.project.exists(file)) try with.append(arena, file);
    var credits = asset_ops.creditsWithout(session, path);
    defer if (credits) |*list| list.deinit();

    keepFirst(session, arena, path, with.items, credits != null, by, result) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return try std.fmt.allocPrint(arena, "Git could not keep {s} as it is first (the log says why), so Undo could not bring it back.", .{path}),
    };

    std.Io.Dir.cwd().deleteFile(session.io, absolute) catch |err|
        return try std.fmt.allocPrint(arena, "{s} could not be deleted ({s}).", .{ path, @errorName(err) });
    result.bytes = stat.size;
    result.with = with.items;
    for (with.items) |file| {
        const beside = session.project.resolve(arena, file) catch return error.OutOfMemory;
        std.Io.Dir.cwd().deleteFile(session.io, beside) catch |err| log.warn("remove_file: {s} stays ({s})", .{ file, @errorName(err) });
    }
    if (credits) |*list| credits_mod.write(session.allocator, &session.project, list) catch |err|
        log.warn("remove_file: the credit of {s} stays ({s})", .{ path, @errorName(err) });
    try letGo(session, arena, path, with.items);
    log.info("removed {s} ({d} bytes): nothing used it", .{ path, stat.size });
    return null;
}

/// The files go into the history as they stand, those of the person and the
/// agent's own work apart: Undo brings back the first and takes back the second.
fn keepFirst(session: *Session, arena: Allocator, path: []const u8, with: []const []const u8, credits: bool, by: Remover, result: *api.RemovedFile) api.Error!void {
    for ([_]api.CheckpointKind{ .direct_edit, .agent_turn }) |kind| {
        var files: std.ArrayList([]const u8) = .empty;
        if (whose(session, path, by) == kind) {
            try files.append(arena, path);
            // Its settings and its recipe go where it goes.
            try files.appendSlice(arena, with);
        }
        if (credits) for ([_][]const u8{ credits_mod.file_name, credits_mod.markdown_name }) |list| {
            if (whose(session, list, by) == kind) try files.append(arena, list);
        };
        if (files.items.len == 0) continue;
        const kept = try checkpoint_ops.keepFiles(session, arena, files.items, path, kind);
        if (kept.len > 0) result.kept_first = true;
        if (kind == .agent_turn) for (kept) |file| if (std.mem.eql(u8, file, path)) {
            result.own_work = true;
        };
    }
}

/// Whose work `path` holds since the last checkpoint. The agent's, unless the
/// person takes it away or the edit trail knows of somebody else who wrote it.
fn whose(session: *Session, path: []const u8, by: Remover) api.CheckpointKind {
    if (by == .person) return .direct_edit;
    return if (session.edit_trail.othersWrote(edit_trail_ops.nowMs(session.io), path)) .direct_edit else .agent_turn;
}

/// The session forgets the files, once: the watcher does not report them again.
fn letGo(session: *Session, arena: Allocator, path: []const u8, with: []const []const u8) error{OutOfMemory}!void {
    const gone = try std.mem.concat(arena, []const u8, &.{ &.{path}, with });
    if (session.watcher) |watcher| watcher.settleFiles(gone) catch |err| log.warn("remove_file: the watcher may report {s} again ({s})", .{ path, @errorName(err) });
    const changes = try arena.alloc(watcher_mod.Change, gone.len);
    for (gone, changes) |file, *change| change.* = .{ .path = try arena.dupe(u8, file), .kind = .deleted };
    hot_reload_ops.applyWritten(session, changes);
    // `applyWritten` leaves the prefabs to its caller.
    if (std.mem.startsWith(u8, path, "prefabs/")) prefab_ops.onPrefabChanged(session, path, .deleted);
}

/// `given` as the project writes its paths, or null when it is not in it.
fn relativePath(session: *const Session, arena: Allocator, given: []const u8) error{OutOfMemory}!?[]const u8 {
    const root = session.project.root;
    const absolute = session.project.resolve(arena, std.mem.trim(u8, given, " \t\r\n")) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.PathEscapesProject => return null,
    };
    if (absolute.len <= root.len + 1) return null;
    const relative = absolute[root.len + 1 ..];
    std.mem.replaceScalar(u8, relative, '\\', '/');
    return if (asset_path.escapesProject(relative)) null else relative;
}

/// `asked`, which is the file `inode` on the disk, as Git spells it, or null
/// when Git does not have it. A disk that takes `UI/Win.json` for `ui/win.json`
/// is no reason to miss a user of it; on another disk those are two files, and
/// what Git has of one brings the other never back.
fn spelled(session: *Session, arena: Allocator, files: []const []const u8, asked: []const u8, inode: std.Io.File.INode) error{OutOfMemory}!?[]const u8 {
    for (files) |file| if (std.mem.eql(u8, file, asked)) return file;
    for (files) |file| {
        if (!std.ascii.eqlIgnoreCase(file, asked)) continue;
        const absolute = session.project.resolve(arena, file) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.PathEscapesProject => continue,
        };
        const stat = std.Io.Dir.cwd().statFile(session.io, absolute, .{ .follow_symlinks = false }) catch continue;
        if (stat.inode == inode) return file;
    }
    return null;
}

/// `users` are the lines of `use`.
fn usedSentence(arena: Allocator, path: []const u8, use: *const usage.Use, users: []const []const u8) error{OutOfMemory}![]const u8 {
    if (use.how == .beside) return std.fmt.allocPrint(arena, "{s} {s}: it may say on which terms. The person can delete it by hand.", .{ path, try use.says(arena) });
    const said = users[0..@min(users.len, max_said)];
    const names = try std.mem.join(arena, ", ", said);
    const more = if (users.len > said.len) try std.fmt.allocPrint(arena, " and {d} more", .{users.len - said.len}) else "";
    const which = if (users.len == 1) "that" else "those";
    // A name that fits every file of a folder may be nothing to change.
    if (use.mayBe()) return std.fmt.allocPrint(arena, "{s} may be used by {s}{s}. Change {s} first, or the person can delete it by hand.", .{ path, names, more, which });
    return std.fmt.allocPrint(arena, "{s} is used by {s}{s}. Change {s} first.", .{ path, names, more, which });
}

const Kept = struct { name: []const u8, why: []const u8 };

/// Files zigame reads, or a person looks for, by name.
const kept_names = [_]Kept{
    .{ .name = "project.json", .why = "it is what makes the folder a game" },
    .{ .name = "strings.json", .why = "zigame reads the game's lines from it" },
    .{ .name = "subtitles.json", .why = "zigame reads the words of the game's sounds from it" },
    .{ .name = "credits.json", .why = "it says where the assets came from" },
    .{ .name = "CREDITS.md", .why = "it says where the assets came from" },
    .{ .name = "prompts.json", .why = "the empty chat offers what it says" },
    .{ .name = "package.json", .why = "it is what makes the folder a package" },
    .{ .name = "AGENTS.md", .why = "every agent reads it" },
    .{ .name = "CLAUDE.md", .why = "every agent reads it" },
    .{ .name = "DESIGN.md", .why = "the game's decisions are in it" },
    .{ .name = "README.md", .why = "people read it" },
    .{ .name = "CHANGELOG.md", .why = "a release writes into it" },
    .{ .name = "src/root.zig", .why = "the native build starts there" },
};

/// Folders of which nothing is removed here.
const kept_folders = [_]Kept{
    .{ .name = "scenes/", .why = "a scene is the person's to delete (/scenes)" },
    .{ .name = "tests/", .why = "a play test is fixed, or the person deletes it" },
    .{ .name = "tools/", .why = "it is one of the project's own tools" },
    .{ .name = "saves/", .why = "it is a player's" },
    .{ .name = "packages/", .why = "it is a package's (remove_package takes out the whole of one)" },
    .{ .name = "art/tripo/", .why = "it is the record of a job that cost credits" },
};

/// **Why `path` is never removed here**, whoever uses it; null when it may be.
/// Pure: `path` is project-relative with `/`.
pub fn neverRemoved(path: []const u8) ?[]const u8 {
    var parts = std.mem.splitScalar(u8, path, '/');
    while (parts.next()) |part| if (std.mem.startsWith(u8, part, ".")) return "Git, zigame and other programs keep their own files under such names";
    for (kept_names) |kept| if (std.ascii.eqlIgnoreCase(path, kept.name)) return kept.why;
    for (kept_folders) |kept| if (std.ascii.startsWithIgnoreCase(path, kept.name)) return kept.why;
    if (std.ascii.endsWithIgnoreCase(path, ".edits.json")) return "it is what was dug and filled on a world";
    if (isLanguage(path)) return "zigame reads the game's lines in that language from it";
    const name = std.fs.path.basenamePosix(path);
    if (credits_mod.isLicenseFileName(name) or std.ascii.eqlIgnoreCase(name, "OFL.txt")) return "it is the licence of the files beside it";
    return null;
}

/// `strings.<tag>.json`, in any case: a disk may take one spelling for another.
fn isLanguage(path: []const u8) bool {
    var buffer: [languages.max_file_len]u8 = undefined;
    return path.len <= buffer.len and languages.tagOfFile(std.ascii.lowerString(&buffer, path)) != null;
}

test {
    _ = @import("remove_file_ops_tests.zig");
}
