//! **A write of the history that was cut off** (docs/HISTORY.md → "What is in no
//! checkpoint"). First what somebody has where git writes is moved into a set
//! (`written_over.keep`), and then git writes. When zigame or the computer stops between
//! the two, the files are in the set alone, and the next checkpoint would take in that
//! they are gone.
//!
//! So a set is **unfinished** until git is through: a file of that name lies in it, with
//! the commit that the project was at. Who opens the project after that has the files put
//! back where they were (`mend`), never over something that is there.
//!
//! Another window may be at it just now. Whoever moves files holds a lock until all is
//! settled (`Unfinished`), many at the same time; who mends has it alone or lets it be. It
//! is the system's file lock, so a zigame that stopped holds nothing.
const std = @import("std");
const builtin = @import("builtin");
const history_mod = @import("history.zig");
const written_over = @import("written_over.zig");
const project_mod = @import("../project/project.zig");
const held_file = @import("../util/held_file.zig");
const patient_lock = @import("../util/patient_lock.zig");
const shared_file = @import("../util/shared_file.zig");
const whole_file = @import("../util/whole_file.zig");

const Allocator = std.mem.Allocator;
const Dir = std.Io.Dir;
const Error = history_mod.Error;
const History = history_mod.History;
const log = @import("../util/log.zig").scoped(.history);

const lock_path = history_mod.aside_root ++ "/.lock";
/// In the folder of a set. Last to go, by its name alone: a full disk is no hindrance.
const mark_name = "unfinished";

/// So long is a git waited for that goes on although its zigame was stopped. A test makes it short.
pub var git_ms: u32 = 10_000;

/// What a test does once files are in a set and git has not begun: to look at the
/// project as a crash there leaves it.
pub var on_moved: ?*const fn () void = null;

/// `History.unfinished`: the sets that one operation makes. `end` it whatever comes of it.
pub const Unfinished = struct {
    lock: ?std.Io.File = null,
    /// The commit the project is at.
    head: []const u8 = "",
    began: bool = false,
    /// The caller's arena has them.
    ids: [4][]const u8 = undefined,
    count: usize = 0,

    /// Before the first file goes: nothing is mended from here on. Once is enough.
    pub fn begin(self: *Unfinished, history: *History, arena: Allocator) Error!void {
        if (self.began) return;
        const folder = try history.projectPath(arena, history_mod.aside_root);
        if (project_mod.linkOnTheWay(history.io, history.root, folder)) {
            log.err("{s} is, or is in, a link to another place: nothing can be kept aside there. Put a folder of the project in its place first", .{history_mod.aside_root});
            return error.IoFailed;
        }
        try history.keepOutOfGit(arena);
        const file = shared_file.create(.cwd(), history.io, try history.projectPath(arena, lock_path), .{}) catch |err| {
            log.err("{s} can't be written ({s})", .{ lock_path, @errorName(err) });
            return error.IoFailed;
        };
        errdefer file.close(history.io);
        if (patient_lock.take(history.io, file, .shared, &.{.{ .path = folder, .inside = true }})) |has| {
            if (!has) {
                log.err("another zigame is putting files of {s} back and does not get on: close it, and do this again", .{history_mod.aside_root});
                return error.IoFailed;
            }
            self.head = try history.headSha(arena) orelse return error.NotFound;
            self.lock = file;
        } else |err| {
            // On such a disk nobody can tell a crash from a window that is at it: then nothing is mended.
            log.debug("no lock on {s} ({s})", .{ lock_path, @errorName(err) });
            file.close(history.io);
        }
        self.began = true;
    }

    /// The set `id`, whose folder is there, is not done.
    pub fn mark(self: *Unfinished, history: *History, arena: Allocator, id: []const u8) Error!void {
        if (self.lock == null) return;
        std.debug.assert(self.count < self.ids.len);
        self.ids[self.count] = id;
        self.count += 1;
        whole_file.replace(history.io, try markOf(history, arena, id), self.head, .{ .flushed = true }) catch return error.IoFailed;
    }

    /// Git is through, or all is where it was. What a set has now stays in it.
    pub fn end(self: *Unfinished, history: *History, arena: Allocator) void {
        for (self.ids[0..self.count]) |id| finish(history, arena, id);
        if (self.lock) |file| file.close(history.io);
        self.* = .{};
    }
};

fn markOf(history: *History, arena: Allocator, id: []const u8) Error![]u8 {
    return history.projectPath(arena, try std.fmt.allocPrint(arena, "{s}/{s}/{s}", .{ history_mod.aside_root, id, mark_name }));
}

fn finish(history: *History, arena: Allocator, id: []const u8) void {
    // One that stays is settled when the project is opened: HEAD is another one, or there is nothing to put back.
    const mark = markOf(history, arena, id) catch return;
    var tries: held_file.Tries = .{};
    while (true) return Dir.cwd().deleteFile(history.io, mark) catch |err| {
        if (err == error.FileNotFound or err == error.NotDir) return;
        if (tries.again(history.io, err)) continue;
        return log.warn("{s} could not be deleted ({s})", .{ mark, @errorName(err) });
    };
}

/// What `mend` did, for the person whose project it is.
pub const Mended = struct {
    /// Where they were again.
    back: []const []const u8 = &.{},
    /// The sets that keep the rest, for something else is in its place.
    left: []const written_over.Kept = &.{},
    /// The sets that are as they were, for a git may still write.
    waiting: []const written_over.Kept = &.{},
    /// The sets of an operation that git was through with, or that somebody went on from:
    /// they stay, and whoever was to be told of them was not.
    stay: []const written_over.Kept = &.{},

    pub fn any(self: Mended) bool {
        return self.back.len + self.left.len + self.waiting.len + self.stay.len > 0;
    }

    /// Whether `/history` has a set of it.
    pub fn keeps(self: Mended) bool {
        return self.left.len + self.waiting.len + self.stay.len > 0;
    }

    /// One line, or "" for nothing.
    pub fn format(self: Mended, out: *std.Io.Writer) std.Io.Writer.Error!void {
        if (!self.any()) return;
        try out.writeAll("zigame was stopped while it wrote files of the history.");
        if (self.back.len > 0) try out.print(" Back where {s}: {f}.", .{
            if (self.back.len == 1) "it was" else "they were",
            written_over.Kept{ .id = "", .files = self.back },
        });
        for (self.left) |one| try out.print(" Kept aside as {s}, for there is another one in its place: {f}.", .{ one.id, one });
        for (self.stay) |one| try out.print(" Kept aside as {s}: {f}.", .{ one.id, one });
        for (self.waiting) |one| try out.print(" Kept aside as {s} until the project is opened once Git is through: {f}.", .{ one.id, one });
        if (self.waiting.len > 0) try out.writeAll(" If no Git is running, delete index.lock in the project's .git folder.");
    }
};

/// **Put back what a write of the history that was cut off had moved aside**, before the
/// project in `dir` is opened. Null: there was nothing to do, or another zigame is at it.
/// Whatever cannot be done now is done the next time. All of it is `arena`'s.
pub fn mend(arena: Allocator, io: std.Io, dir: []const u8) ?Mended {
    return tryMend(arena, io, dir) catch |err| {
        log.warn("what is in {s} could not be put back ({s})", .{ history_mod.aside_root, @errorName(err) });
        return null;
    };
}

fn tryMend(arena: Allocator, io: std.Io, dir: []const u8) Error!?Mended {
    if ((try marked(arena, io, dir)).len == 0) return null;
    var history = try History.open(arena, io, dir);
    defer history.deinit();
    if (project_mod.linkOnTheWay(io, history.root, try history.projectPath(arena, history_mod.aside_root))) return null;
    const lock = shared_file.create(.cwd(), io, try history.projectPath(arena, lock_path), .{}) catch return error.IoFailed;
    defer lock.close(io);
    if (!(lock.tryLock(io, .exclusive) catch return null)) return null;

    // Somebody may have been through with one in between.
    const ids = try marked(arena, io, history.root);
    // Before HEAD is read: what git is at may be the commit.
    const through = ids.len == 0 or try gitIsThrough(&history, arena);
    const head = try history.headSha(arena) orelse return null;
    var sets: std.ArrayList(history_mod.AsideSet) = .empty;
    var over: std.ArrayList(history_mod.AsideSet) = .empty;
    for (ids) |id| {
        const text = Dir.cwd().readFileAlloc(io, try markOf(&history, arena, id), arena, .limited(256)) catch continue;
        // Git was through, or somebody went on from there. A mark that is torn says neither.
        if (history_mod.isFullSha(text) and !std.mem.eql(u8, text, head)) {
            if (history.readAsideManifest(arena, id)) |set| try over.append(arena, set) else |_| {}
            finish(&history, arena, id);
            continue;
        }
        const set = history.readAsideManifest(arena, id) catch |err| {
            // Stopped before the list was there, and that comes before the first file.
            if (try isEmpty(&history, arena, id)) history.forgetAside(arena, id) else log.warn("{s}/{s} has no list of its files that can be read ({s})", .{ history_mod.aside_root, id, @errorName(err) });
            continue;
        };
        try sets.append(arena, set);
    }
    // After two crashes in a row two may have a file of one name: the later one is what was there last.
    std.mem.sort(history_mod.AsideSet, sets.items, {}, history_mod.newestAsideFirst);
    std.mem.sort(history_mod.AsideSet, over.items, {}, history_mod.newestAsideFirst);
    const stay = try whatTheyHold(&history, arena, over.items);
    if (!through) {
        const mended: Mended = .{ .waiting = try whatTheyHold(&history, arena, sets.items), .stay = stay };
        if (mended.any()) log.warn("{f}", .{mended});
        return mended;
    }

    var back: std.ArrayList([]const u8) = .empty;
    var left: std.ArrayList(written_over.Kept) = .empty;
    for (sets.items) |set| {
        var rest: std.ArrayList([]const u8) = .empty;
        for (set.files) |file| {
            const was_gone = isGone(&history, try history.projectPath(arena, file.path));
            if (!try written_over.goesBack(&history, arena, set.id, file.path)) {
                try rest.append(arena, file.path);
            } else if (was_gone) try back.append(arena, file.path);
        }
        if (rest.items.len == 0) {
            history.forgetAside(arena, set.id);
            continue;
        }
        if (rest.items.len < set.files.len) try history.keepOnly(arena, set.id, rest.items);
        finish(&history, arena, set.id);
        try left.append(arena, .{ .id = set.id, .files = rest.items });
    }
    const mended: Mended = .{ .back = back.items, .left = left.items, .stay = stay };
    if (mended.any()) log.warn("{f}", .{mended});
    return mended;
}

/// Whether no git is writing in the project. One that a stopped zigame had started goes on,
/// and would write over what comes back. Its `index.lock` is there until it is through, or
/// for ever where the computer stopped: one that is older than `git_ms` is not waited for.
fn gitIsThrough(history: *History, arena: Allocator) Error!bool {
    const given = try history.runner.output(arena, &.{ "rev-parse", "--git-path", "index.lock" });
    const index_lock = if (std.fs.path.isAbsolute(given)) given else try history.projectPath(arena, given);
    const since: std.Io.Timestamp = .now(history.io, .awake);
    while (true) {
        const stat = Dir.cwd().statFile(history.io, index_lock, .{ .follow_symlinks = false }) catch |err| return err == error.FileNotFound;
        if (stat.mtime.durationTo(.now(history.io, .real)).toMilliseconds() >= git_ms) return false;
        if (since.durationTo(.now(history.io, .awake)).toMilliseconds() >= git_ms) return false;
        std.Io.sleep(history.io, .fromMilliseconds(20), .awake) catch return false;
    }
}

/// Each of `sets` with the files that are in it: a list can name one that never left.
fn whatTheyHold(history: *History, arena: Allocator, sets: []const history_mod.AsideSet) Error![]const written_over.Kept {
    var holding: std.ArrayList(written_over.Kept) = .empty;
    for (sets) |set| {
        var files: std.ArrayList([]const u8) = .empty;
        for (set.files) |file| if (written_over.holds(history, arena, set.id, file.path)) try files.append(arena, file.path);
        if (files.items.len > 0) try holding.append(arena, .{ .id = set.id, .files = files.items });
    }
    return holding.items;
}

/// Whether the set `id` surely has no file.
fn isEmpty(history: *History, arena: Allocator, id: []const u8) Error!bool {
    return isGone(history, try history.projectPath(arena, try std.fmt.allocPrint(arena, "{s}/{s}/files", .{ history_mod.aside_root, id })));
}

/// Whether there is surely nothing at `path`.
fn isGone(history: *History, path: []const u8) bool {
    _ = Dir.cwd().statFile(history.io, path, .{ .follow_symlinks = false }) catch |err| return err == error.FileNotFound or err == error.NotDir;
    return false;
}

/// Whether the set `id` is not done, and another one than `history` made it: a window that
/// is at it now, or one that stopped.
pub fn isOfAnother(history: *History, arena: Allocator, id: []const u8) bool {
    for (history.unfinished.ids[0..history.unfinished.count]) |own| if (std.mem.eql(u8, own, id)) return false;
    Dir.cwd().access(history.io, markOf(history, arena, id) catch return true, .{}) catch return false;
    return true;
}

/// Whether another window is at the set `id` just now: its git writes next where the files
/// were. One that stopped is at nothing.
pub fn isInUse(history: *History, arena: Allocator, id: []const u8) bool {
    if (!isOfAnother(history, arena, id)) return false;
    const lock = shared_file.create(.cwd(), history.io, history.projectPath(arena, lock_path) catch return true, .{}) catch return false;
    defer lock.close(history.io);
    return !(lock.tryLock(history.io, .exclusive) catch return false);
}

/// The sets of the project in `dir` that are not done.
fn marked(arena: Allocator, io: std.Io, dir: []const u8) Error![]const []const u8 {
    var folder = Dir.cwd().openDir(io, try std.fs.path.join(arena, &.{ dir, history_mod.aside_root }), .{ .iterate = true }) catch return &.{};
    defer folder.close(io);
    var ids: std.ArrayList([]const u8) = .empty;
    var entries = folder.iterate();
    while (entries.next(io) catch null) |entry| {
        if (entry.kind != .directory) continue;
        folder.access(io, try std.fs.path.join(arena, &.{ entry.name, mark_name }), .{}) catch continue;
        try ids.append(arena, try arena.dupe(u8, entry.name));
    }
    return ids.items;
}

/// For `written_over.keep`: the files of a set are in it.
pub fn moved() void {
    if (builtin.is_test) if (on_moved) |look| look();
}

test {
    _ = @import("cut_off_tests.zig");
}
