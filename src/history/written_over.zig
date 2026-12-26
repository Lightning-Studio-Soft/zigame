//! **What is on this disk alone, where the history's files go** (docs/HISTORY.md →
//! "What is in no checkpoint").
//!
//! A rollback, a switch, an Undo and a Redo write the files of a checkpoint. Where
//! one of them goes there may be something that no checkpoint holds: a file made anew
//! under an old name, one that `.gitignore` names, a folder with such files in it. Git
//! writes over it, or deletes it, without a word. So it is moved out of the way first,
//! into a set under `.zigame/aside/`, as what a rollback deletes is for whoever wants that,
//! and whoever asked is told its name. It goes back by itself once the project is at that
//! checkpoint again (`comeBack`): after a return to latest, a Redo, or the switch back.
//!
//! What Discard throws away is kept too, and comes back only when somebody asks for the
//! set: they chose to be rid of it.
//!
//! **Moved, never copied**, where both are on one disk: a folder that Git leaves alone can
//! hold gigabytes. The set stays until somebody restores or deletes it, so its size is
//! told before (`Plan.written_over_bytes`) and in the list of the sets.
//!
//! A `.env` is not among them: git is kept from writing one (`left_out.onlyHere`).
const std = @import("std");
const builtin = @import("builtin");
const git = @import("git.zig");
const history_mod = @import("history.zig");
const left_out = @import("left_out.zig");
const copy_file = @import("../util/copy_file.zig");
const cut_off = @import("cut_off.zig");
const folder_walk = @import("../util/folder_walk.zig");
const held_file = @import("../util/held_file.zig");
const manifest_mod = @import("../project/manifest.zig");
const manifest_sign = @import("../package/manifest_sign.zig");
const rename_running = @import("../package/rename_running.zig");
const whole_file = @import("../util/whole_file.zig");

/// Where `Notes.txt` and `notes.txt` are one file.
const ignores_case = builtin.os.tag == .windows or builtin.os.tag.isDarwin();

const Allocator = std.mem.Allocator;
const Dir = std.Io.Dir;
const Error = history_mod.Error;
const History = history_mod.History;
const log = @import("../util/log.zig").scoped(.history);

/// Why a set is there, as its manifest says it.
pub const reason_over = "written over";
pub const reason_discarded = "discarded";

/// The files of one set, for the person whose they are.
pub const Kept = struct {
    /// What `History.restoreAside` takes.
    id: []const u8,
    files: []const []const u8,

    /// So many are named.
    const most_named = 3;

    /// `notes.txt and data/x.bin`, `a, b, c and 4 more`.
    pub fn format(self: Kept, out: *std.Io.Writer) std.Io.Writer.Error!void {
        const named = self.files[0..@min(self.files.len, most_named)];
        for (named, 1..) |file, count| {
            if (count > 1) try out.writeAll(if (count == self.files.len) " and " else ", ");
            try out.writeAll(file);
        }
        if (self.files.len > named.len) try out.print(" and {d} more", .{self.files.len - named.len});
    }
};

/// What an operation kept of the person's before it wrote.
pub const Both = struct {
    over: ?Kept = null,
    discarded: ?Kept = null,

    /// "notes.txt was in no checkpoint, and the history has another one there", and what
    /// was discarded; "" for nothing. Where to get it back is for whoever says it to add.
    pub fn format(self: Both, out: *std.Io.Writer) std.Io.Writer.Error!void {
        if (self.over) |one| try out.print("{f} {s} in no checkpoint, and the history has {s} there", .{
            one,
            if (one.files.len == 1) "was" else "were",
            if (one.files.len == 1) "another one" else "others",
        });
        if (self.discarded) |one| try out.print("{s}what you discarded of {f}", .{ if (self.over == null) "" else "; ", one });
    }

    pub fn any(self: Both) bool {
        return self.over != null or self.discarded != null;
    }

    /// Git could not do it: everything is as it was before.
    pub fn putBack(self: Both, history: *History, arena: Allocator) void {
        for ([_]?Kept{ self.over, self.discarded }) |one| if (one) |kept| putBackSet(history, arena, kept);
    }

    /// `putBack`, but for what would go over one of `stuck`: that stays in its set.
    pub fn putBackBut(self: Both, history: *History, arena: Allocator, stuck: []const []const u8) void {
        if (stuck.len == 0) return self.putBack(history, arena);
        for ([_]?Kept{ self.over, self.discarded }) |one| if (one) |kept| {
            for (kept.files) |file| {
                const is_free = for (stuck) |other| {
                    if (isOneName(file, other) or isIn(file, other) or isIn(other, file)) break false;
                } else true;
                if (!is_free) {
                    log.err("{s} stays kept aside as {s}: another one is in its place", .{ file, kept.id });
                } else bringBack(history, arena, kept.id, file) catch |err| {
                    log.err("{s} could not be put back ({s}): it is kept aside as {s}", .{ file, @errorName(err), kept.id });
                };
            }
        };
    }

    /// Git did it: what lies there now as it did before was not lost, and what is of
    /// where the project is now goes back.
    pub fn settle(self: *Both, history: *History, arena: Allocator) void {
        for ([_]*?Kept{ &self.over, &self.discarded }) |one| if (one.*) |kept| {
            // At worst there is a copy too many.
            one.* = withoutTheSame(history, arena, kept) catch kept;
        };
        comeBack(history, arena) catch |err| log.warn("what was kept aside could not go back by itself ({s})", .{@errorName(err)});
        // Where the project is as it was, this one is back as well.
        if (self.over) |kept| if (!history.hasAside(arena, kept.id)) {
            self.over = null;
        };
        if (self.any()) log.warn("kept aside: {f}", .{self.*});
    }
};

/// **Move `files` into a set of their own**, before anything writes there. An operation
/// that can't have them out of the way does not go on, and everything is where it was.
/// `target` names the set, and `from` is where it comes from. Null for none. The set is
/// unfinished until the caller ends `History.unfinished` (`cut_off.zig`).
pub fn keep(history: *History, arena: Allocator, files: []const []const u8, reason: []const u8, target: []const u8, from: []const u8) Error!?Kept {
    var there: std.ArrayList(history_mod.AsideFile) = .empty;
    var names: std.ArrayList([]const u8) = .empty;
    for (files) |file| {
        const stat = Dir.cwd().statFile(history.io, try history.projectPath(arena, file), .{ .follow_symlinks = false }) catch |err| switch (err) {
            error.FileNotFound, error.NotDir => continue,
            else => return notMoved(file, err),
        };
        // A repository of its own, or new files where the history has one: git leaves both alone.
        if (stat.kind == .directory) continue;
        try there.append(arena, .{ .path = file, .size = stat.size });
        try names.append(arena, file);
    }
    if (names.items.len == 0) return null;
    try history.unfinished.begin(history, arena);
    const kept: Kept = .{ .id = try history.newAsideId(arena, history_mod.shortOf(target)), .files = names.items };
    // The list goes first: should the computer stop half-way, the set says what is in it.
    startSet(history, arena, .{ .id = kept.id, .reason = reason, .target = target, .from = from, .created = 0, .files = there.items }) catch |err| {
        log.err("{s} could not be written, so {f} can't be kept aside ({s})", .{ history_mod.aside_root, kept, @errorName(err) });
        history.forgetAside(arena, kept.id);
        return err;
    };
    for (names.items) |file| {
        const set = try inSet(history, arena, kept.id, file);
        const place = try history.projectPath(arena, file);
        (if (try mustStay(history, arena, file)) copyTo(history.io, place, set) else move(arena, history.io, place, set)) catch |err| {
            putBackSet(history, arena, kept);
            return notMoved(file, err);
        };
    }
    cut_off.moved();
    log.info("kept {d} file(s) aside in {s}/{s}", .{ names.items.len, history_mod.aside_root, kept.id });
    return kept;
}

/// Without its `project.json` there is no project to open after a crash. So that one is
/// copied where git tracks it: then git writes over it and does not stop there.
fn mustStay(history: *History, arena: Allocator, file: []const u8) Error!bool {
    const name = manifest_mod.file_name;
    if (!std.mem.eql(u8, file, name)) return false;
    const stat = Dir.cwd().statFile(history.io, try history.projectPath(arena, file), .{ .follow_symlinks = false }) catch return false;
    return stat.kind == .file and try history.runner.probe(arena, &.{ "ls-files", "--error-unmatch", "--", ":(top,literal)" ++ name }) != null;
}

fn startSet(history: *History, arena: Allocator, set: history_mod.AsideSet) Error!void {
    try history.unfinished.mark(history, arena, set.id);
    try history.writeAsideManifest(arena, history.madeNow(set));
}

fn notMoved(file: []const u8, err: anyerror) Error {
    if (err == error.OutOfMemory) return error.OutOfMemory;
    log.err("{s} can't be moved into {s} ({s}): is it open in another program?", .{ file, history_mod.aside_root, @errorName(err) });
    return error.IoFailed;
}

/// `from` is `to` now, in place of what is there. By its name alone where both are on one
/// disk, however large it is; a link stays the link that it was.
fn move(arena: Allocator, io: std.Io, from: []const u8, to: []const u8) !void {
    if (std.fs.path.dirname(to)) |folder| try Dir.cwd().createDirPath(io, folder);
    var tries: held_file.Tries = .{};
    while (true) return rename_running.rename(arena, io, from, to) catch |err| {
        if (tries.again(io, err)) continue;
        return if (err == error.CrossDevice) moveAcross(io, from, to) else err;
    };
}

/// `move` where `to` is on another disk: a copy, and then the first goes.
pub fn moveAcross(io: std.Io, from: []const u8, to: []const u8) !void {
    const stat = try Dir.cwd().statFile(io, from, .{ .follow_symlinks = false });
    if (stat.kind == .sym_link) {
        var buffer: [Dir.max_path_bytes]u8 = undefined;
        const leads_to = buffer[0..try Dir.cwd().readLink(io, from, &buffer)];
        Dir.cwd().deleteFile(io, to) catch |err| if (err != error.FileNotFound) return err;
        try Dir.cwd().symLink(io, leads_to, to, .{});
    } else try copyTo(io, from, to);
    Dir.cwd().deleteFile(io, from) catch |err| {
        Dir.cwd().deleteFile(io, to) catch {};
        return err;
    };
}

/// `to` is on the disk when this is through, for `from` goes next.
fn copyTo(io: std.Io, from: []const u8, to: []const u8) !void {
    try copy_file.copyFile(.cwd(), from, .cwd(), to, io, .{ .make_path = true, .replace = true });
    // Windows flushes only what may be written.
    const copy = Dir.cwd().openFile(io, to, .{ .mode = if (builtin.os.tag == .windows) .write_only else .read_only }) catch return;
    defer copy.close(io);
    try whole_file.flush(io, copy);
}

/// What stands in the way: by name, and how much it is.
pub const InTheWay = struct {
    files: []const []const u8 = &.{},
    bytes: u64 = 0,
};

/// **Every file that stands where one of `paths` goes and that git does not track**:
/// that file itself, all in a folder of that name, or a file where a folder of the path
/// has to be. By name, all of it `arena`'s. Git is asked only when something is there.
/// `trees` are the commits the paths are from: a repository inside the project is a
/// path there too, and git leaves its folder alone.
pub fn inTheWay(arena: Allocator, runner: *git.Runner, paths: []const []const u8, trees: []const []const u8) Error!InTheWay {
    var look: Look = .{ .arena = arena, .io = runner.io, .root = runner.root };
    for (paths) |path| {
        // The update key is held by whoever writes (`manifest_sign.HeldSecret`).
        if (!isOneName(path, manifest_sign.secret_path)) try look.at(path);
    }
    for (try whereFilesGo(arena, runner, look.standing.items, trees)) |folder| try look.allIn(folder);
    if (look.found.count() == 0) return .{};
    var tracked: std.StringHashMapUnmanaged(void) = .empty;
    try listed(arena, runner, &.{ "ls-files", "-z", "--cached", "--" }, look.places.items, &tracked);
    var files: std.ArrayList([]const u8) = .empty;
    var bytes: u64 = 0;
    for (look.found.keys(), look.found.values()) |file, size| {
        // A checkpoint has it, or somebody was asked about the change.
        if (tracked.contains(try sameName(arena, file))) continue;
        try files.append(arena, file);
        bytes +|= size;
    }
    std.mem.sort([]const u8, files.items, {}, byName);
    return .{ .files = files.items, .bytes = bytes };
}

/// **Every file in `folder` as no checkpoint at hand has it**: the new ones, ignored or not,
/// and those that changed since HEAD. A `.env` is not named (the top of this file).
/// One that `is_as_fetched` has nothing of theirs but what its hash leaves out: a link, and
/// a repository that somebody made of it, of which git says nothing.
pub fn onlyOnDisk(arena: Allocator, runner: *git.Runner, folder: []const u8, is_as_fetched: bool) Error![]const []const u8 {
    const place = try std.mem.concat(arena, u8, &.{ ":(top,literal)", folder });
    var look: Look = .{ .arena = arena, .io = runner.io, .root = runner.root, .wants = if (is_as_fetched) .links else .all };
    for ([_][]const []const u8{
        &.{ "ls-files", "-z", "--others", "--", place },
        &.{ "diff", "--name-only", "--no-renames", "-z", "HEAD", "--", place },
    }) |args| {
        var names = std.mem.tokenizeScalar(u8, try runner.list(arena, args), 0);
        // Git names a repository of its own in there as one folder.
        while (names.next()) |name| if (left_out.envIn(name) == null) try look.at(std.mem.trimEnd(u8, name, "/"));
    }
    if (!is_as_fetched) for (try unseen(arena, runner, folder, .all, &.{})) |file| try look.at(file);
    for (look.standing.items) |inside| try look.allIn(inside);
    look.wants = .repositories;
    if (try look.statOf(folder)) |stat| if (stat.kind == .directory) try look.allIn(folder);
    const files = look.found.keys();
    std.mem.sort([]const u8, files, {}, byName);
    return files;
}

/// Which of the files that `unseen` finds are written over.
pub const WrittenOver = enum {
    /// All: their folder goes.
    all,
    /// By `git checkout <commit> -- .`: one that is skipped only where another one comes.
    checkout,
    /// Those alone that are named.
    named,
};

/// **Changes that git was told not to look at** (`git update-index --assume-unchanged`, or
/// `--skip-worktree`): a setting for this computer alone, say. Git says nothing of them, and
/// writes over them. Those in `folder`, or anywhere for "". `named` are the paths that git writes.
pub fn unseen(arena: Allocator, runner: *git.Runner, folder: []const u8, which: WrittenOver, named: []const []const u8) Error![]const []const u8 {
    var args: std.ArrayList([]const u8) = .empty;
    try args.appendSlice(arena, &.{ "ls-files", "-v", "-z" });
    if (folder.len > 0) try args.appendSlice(arena, &.{ "--", try std.mem.concat(arena, u8, &.{ ":(top,literal)", folder }) });
    var goes: std.StringHashMapUnmanaged(void) = .empty;
    for (named) |path| try goes.put(arena, try sameName(arena, path), {});
    var look: Look = .{ .arena = arena, .io = runner.io, .root = runner.root };
    var marked: std.ArrayList([]const u8) = .empty;
    var entries = std.mem.tokenizeScalar(u8, try runner.list(arena, args.items), 0);
    while (entries.next()) |entry| {
        // `H a.txt`: as every other file. A small letter: never looked at. An S: skipped.
        const is_skipped = std.ascii.toUpper(entry[0]) == 'S';
        if (entry.len < 3 or !(is_skipped or std.ascii.isLower(entry[0]))) continue;
        const path = entry[2..];
        const is_named = goes.contains(try sameName(arena, path));
        if (!is_named and (which == .named or (which == .checkout and is_skipped))) continue;
        const stat = try look.statOf(path) orelse continue;
        if (stat.kind == .file or stat.kind == .sym_link) try marked.append(arena, path);
    }
    var changed: std.ArrayList([]const u8) = .empty;
    var start: usize = 0;
    while (start < marked.items.len) : (start += most_by_name) {
        const some = marked.items[start..@min(start + most_by_name, marked.items.len)];
        var held: std.StringHashMapUnmanaged([]const u8) = .empty;
        var places: std.ArrayList([]const u8) = .empty;
        for (some) |path| try places.append(arena, try std.mem.concat(arena, u8, &.{ ":(top,literal)", path }));
        // `100644 <number> 0\ta.txt`
        var listing = std.mem.tokenizeScalar(u8, try runner.list(arena, try std.mem.concat(arena, []const u8, &.{ &.{ "ls-files", "-s", "-z", "--" }, places.items })), 0);
        while (listing.next()) |entry| {
            const tab = std.mem.indexOfScalar(u8, entry, '\t') orelse continue;
            var words = std.mem.tokenizeScalar(u8, entry[0..tab], ' ');
            _ = words.next();
            try held.put(arena, entry[tab + 1 ..], words.next() orelse continue);
        }
        // Where one can't be read, all are taken for changed: at worst one is kept too many.
        const numbers = try runner.probe(arena, try std.mem.concat(arena, []const u8, &.{ &.{ "hash-object", "--" }, some })) orelse "";
        var here = std.mem.tokenizeAny(u8, numbers, "\r\n");
        for (some) |path| {
            const number = here.next();
            if (number != null and std.mem.eql(u8, number.?, held.get(path) orelse "")) continue;
            try changed.append(arena, path);
        }
    }
    return changed.items;
}

/// Those of `files`, which git does not track, that no ignore rule names: git stops at one
/// of them, where it writes over an ignored one.
pub fn notIgnored(arena: Allocator, runner: *git.Runner, files: []const []const u8) Error![]const []const u8 {
    var new: std.StringHashMapUnmanaged(void) = .empty;
    try listed(arena, runner, &.{ "ls-files", "-z", "--others", "--exclude-standard", "--" }, files, &new);
    var found: std.ArrayList([]const u8) = .empty;
    for (files) |file| if (new.contains(try sameName(arena, file))) try found.append(arena, file);
    return found.items;
}

/// Those of `folders` that git takes away for a file. Where the history has a repository
/// of its own at that path (`git add` of a folder with a `.git` in it), it does not.
fn whereFilesGo(arena: Allocator, runner: *git.Runner, folders: []const []const u8, trees: []const []const u8) Error![]const []const u8 {
    if (folders.len == 0) return folders;
    var files: std.StringHashMapUnmanaged(void) = .empty;
    var repositories: std.StringHashMapUnmanaged(void) = .empty;
    for (trees) |tree| {
        var start: usize = 0;
        while (start < folders.len) : (start += most_by_name) {
            var argv: std.ArrayList([]const u8) = .empty;
            try argv.appendSlice(arena, &.{ "ls-tree", "-z", tree, "--" });
            for (folders[start..@min(start + most_by_name, folders.len)]) |folder| try argv.append(arena, try std.mem.concat(arena, u8, &.{ ":(top,literal)", folder }));
            var entries = std.mem.tokenizeScalar(u8, try runner.probe(arena, argv.items) orelse continue, 0);
            while (entries.next()) |entry| {
                const tab = std.mem.indexOfScalar(u8, entry, '\t') orelse continue;
                try (if (std.mem.startsWith(u8, entry, "160000 ")) &repositories else &files).put(arena, entry[tab + 1 ..], {});
            }
        }
    }
    var rest: std.ArrayList([]const u8) = .empty;
    for (folders) |folder| if (files.contains(folder) or !repositories.contains(folder)) try rest.append(arena, folder);
    return rest.items;
}

/// So many places are asked about by name in one command.
const most_by_name = 48;

/// Every file that `git <args>` names at `places` or in a folder of that name, as `sameName`.
/// Where there are many it is every file git names: one git, however many they are.
fn listed(arena: Allocator, runner: *git.Runner, args: []const []const u8, places: []const []const u8, names: *std.StringHashMapUnmanaged(void)) Error!void {
    if (places.len == 0) return;
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(arena, args);
    if (places.len <= most_by_name) for (places) |place| {
        try argv.append(arena, try std.mem.concat(arena, u8, &.{ if (ignores_case) ":(top,literal,icase)" else ":(top,literal)", place }));
    };
    var words = std.mem.tokenizeScalar(u8, try runner.list(arena, argv.items), 0);
    while (words.next()) |name| try names.put(arena, try sameName(arena, name), {});
}

/// `name` in the one spelling that two names of one file share.
fn sameName(arena: Allocator, name: []const u8) Allocator.Error![]const u8 {
    return if (ignores_case) std.ascii.allocLowerString(arena, name) else name;
}

/// Whether two names are one file here.
fn isOneName(one: []const u8, other: []const u8) bool {
    return if (ignores_case) std.ascii.eqlIgnoreCase(one, other) else std.mem.eql(u8, one, other);
}

fn isIn(path: []const u8, folder: []const u8) bool {
    return path.len > folder.len and path[folder.len] == '/' and isOneName(path[0..folder.len], folder);
}

const Look = struct {
    arena: Allocator,
    io: std.Io,
    root: []const u8,
    /// What is taken in of all there is. `.links` are repositories too.
    wants: enum { all, links, repositories } = .all,
    /// Every file and its size.
    found: std.StringArrayHashMapUnmanaged(u64) = .empty,
    /// The files and the folders that they are, or are in.
    places: std.ArrayList([]const u8) = .empty,
    /// Paths where a folder stands. What is in one is looked for with `allIn`.
    standing: std.ArrayList([]const u8) = .empty,
    /// Folders on the way that are folders.
    folders: std.StringHashMapUnmanaged(void) = .empty,

    fn at(self: *Look, path: []const u8) Error!void {
        var start: usize = 0;
        while (std.mem.indexOfScalarPos(u8, path, start, '/')) |slash| : (start = slash + 1) {
            const folder = path[0..slash];
            if (self.folders.contains(folder)) continue;
            const stat = try self.statOf(folder) orelse return;
            if (stat.kind != .directory) return self.standsAt(folder, stat);
            try self.folders.put(self.arena, folder, {});
        }
        const stat = try self.statOf(path) orelse return;
        // A set stays where it is.
        if (stat.kind != .directory) return if (isIn(path, history_mod.aside_root)) {} else self.standsAt(path, stat);
        // With all that was ever kept in it.
        if (isOneName(path, manifest_sign.key_dir) or isOneName(path, history_mod.aside_root) or isIn(path, history_mod.aside_root)) {
            log.err("the history has a file called {s}, where zigame keeps its own: it cannot go there", .{path});
            return error.IoFailed;
        }
        try self.standing.append(self.arena, path);
    }

    /// All that is in the folder at `path`.
    fn allIn(self: *Look, path: []const u8) Error!void {
        try self.places.append(self.arena, path);
        var dir = Dir.cwd().openDir(self.io, try self.absolute(path), .{ .iterate = true }) catch return self.unreadable(path);
        defer dir.close(self.io);
        var walker = dir.walk(self.arena) catch return error.OutOfMemory;
        defer folder_walk.end(&walker, self.io);
        while (walker.next(self.io) catch return self.unreadable(path)) |entry| {
            if (entry.kind == .directory) continue;
            const inside = try std.mem.concat(self.arena, u8, &.{ path, "/", entry.path });
            // Elsewhere a name may have one in it.
            if (builtin.os.tag == .windows) std.mem.replaceScalar(u8, inside, '\\', '/');
            const file = entry.dir.statFile(self.io, entry.basename, .{ .follow_symlinks = false }) catch |err| switch (err) {
                error.FileNotFound => continue,
                else => return self.unreadable(inside),
            };
            try self.add(inside, file);
        }
    }

    fn absolute(self: *Look, path: []const u8) Error![]u8 {
        return std.fs.path.join(self.arena, &.{ self.root, path });
    }

    /// Null: nothing is there.
    fn statOf(self: *Look, path: []const u8) Error!?std.Io.File.Stat {
        return Dir.cwd().statFile(self.io, try self.absolute(path), .{ .follow_symlinks = false }) catch |err| switch (err) {
            error.FileNotFound, error.NotDir => null,
            else => self.unreadable(path),
        };
    }

    fn standsAt(self: *Look, path: []const u8, stat: std.Io.File.Stat) Error!void {
        try self.places.append(self.arena, path);
        try self.add(path, stat);
    }

    fn add(self: *Look, path: []const u8, stat: std.Io.File.Stat) Error!void {
        if (self.wants != .all and !(self.wants == .links and stat.kind == .sym_link)) {
            var parts = std.mem.tokenizeScalar(u8, path, '/');
            while (parts.next()) |part| {
                if (std.ascii.eqlIgnoreCase(part, ".git")) break;
            } else return;
        }
        switch (stat.kind) {
            // Git takes a link and leaves what it leads to.
            .file, .sym_link => try self.found.put(self.arena, path, stat.size),
            // A pipe or a device holds nothing.
            else => {},
        }
    }

    /// Nobody can say what would be lost.
    fn unreadable(_: *Look, path: []const u8) Error {
        log.err("{s} is where a file of the history goes, and cannot be read: move it out of the project first", .{path});
        return error.IoFailed;
    }
};

/// `kept` but for what is on the disk as it was. A set of nothing is taken away.
fn withoutTheSame(history: *History, arena: Allocator, kept: Kept) Error!?Kept {
    var rest: std.ArrayList([]const u8) = .empty;
    var same: std.ArrayList([]const u8) = .empty;
    for (kept.files) |file| {
        const set = try inSet(history, arena, kept.id, file);
        if (isSame(history.io, set, try history.projectPath(arena, file))) {
            try same.append(arena, set);
        } else try rest.append(arena, file);
    }
    if (rest.items.len == kept.files.len) return kept;
    if (rest.items.len == 0) {
        history.forgetAside(arena, kept.id);
        return null;
    }
    try history.keepOnly(arena, kept.id, rest.items);
    for (same.items) |file| Dir.cwd().deleteFile(history.io, file) catch {};
    return .{ .id = kept.id, .files = rest.items };
}

/// Each file of `kept` where it came from, over what git left there.
pub fn putBackSet(history: *History, arena: Allocator, kept: Kept) void {
    var all = true;
    for (kept.files) |file| {
        if (!holds(history, arena, kept.id, file)) continue;
        bringBack(history, arena, kept.id, file) catch |err| {
            // The set stays: it is all there is of this one.
            log.err("{s} could not be put back ({s}): it is kept aside as {s}", .{ file, @errorName(err), kept.id });
            all = false;
        };
    }
    if (all) history.forgetAside(arena, kept.id);
}

/// **The project is at a checkpoint again**: what was written over there comes back,
/// where nothing else is by now.
pub fn comeBack(history: *History, arena: Allocator) Error!void {
    const sets = try history.listAside(arena);
    var from: std.ArrayList([]const u8) = .empty;
    for (sets.items) |set| if (std.mem.eql(u8, set.reason, reason_over) and history_mod.isFullSha(set.from)) try from.append(arena, set.from);
    const here = try withTheFilesOfHead(arena, &history.runner, from.items);
    for (sets.items) |set| {
        if (!std.mem.eql(u8, set.reason, reason_over) or !here.contains(set.from)) continue;
        // What another window moves just now is not ours to put back.
        if (cut_off.isOfAnother(history, arena, set.id)) continue;
        var back: std.ArrayList([]const u8) = .empty;
        var rest: std.ArrayList([]const u8) = .empty;
        for (set.files) |file| try (if (try goesBack(history, arena, set.id, file.path)) &back else &rest).append(arena, file.path);
        if (back.items.len > 0) log.info("back where it was, in no checkpoint: {f}", .{Kept{ .id = set.id, .files = back.items }});
        if (rest.items.len == 0) {
            history.forgetAside(arena, set.id);
            continue;
        }
        if (back.items.len > 0) try history.keepOnly(arena, set.id, rest.items);
        log.info("not all that is kept aside as {s} could go back by itself", .{set.id});
    }
}

/// Those of `commits` whose files are the ones of HEAD: a rollback to a checkpoint is
/// another commit with the same. One that git does not have any more is none.
fn withTheFilesOfHead(arena: Allocator, runner: *git.Runner, commits: []const []const u8) Error!std.StringHashMapUnmanaged(void) {
    // So many fit into a command line of Windows.
    const at_once = 400;
    var same: std.StringHashMapUnmanaged(void) = .empty;
    var start: usize = 0;
    while (start < commits.len) : (start += at_once) {
        var argv: std.ArrayList([]const u8) = .empty;
        // In the order they are asked for, so HEAD's comes first.
        try argv.appendSlice(arena, &.{ "rev-list", "--no-walk=unsorted", "--ignore-missing", "--format=%T", "HEAD" });
        try argv.appendSlice(arena, commits[start..@min(start + at_once, commits.len)]);
        var lines = std.mem.tokenizeScalar(u8, try runner.output(arena, argv.items), '\n');
        var files_of_head: ?[]const u8 = null;
        while (lines.next()) |line| {
            const commit = std.mem.cutPrefix(u8, line, "commit ") orelse continue;
            const files = lines.next() orelse break;
            if (files_of_head == null) files_of_head = files;
            if (std.mem.eql(u8, files_of_head.?, files)) try same.put(arena, commit, {});
        }
    }
    return same;
}

/// Whether `path` of the set `id` is where it was: put there, or there already.
pub fn goesBack(history: *History, arena: Allocator, id: []const u8, path: []const u8) Error!bool {
    if (!try history.mayGoBack(arena, id, path)) return false;
    const place = try history.projectPath(arena, path);
    if (Dir.cwd().statFile(history.io, place, .{ .follow_symlinks = false })) |_| {
        const set = try inSet(history, arena, id, path);
        // It never left, if the set has none of it.
        if (!holds(history, arena, id, path)) return true;
        if (!isSame(history.io, set, place)) return false;
        Dir.cwd().deleteFile(history.io, set) catch {};
        return true;
    } else |err| if (err != error.FileNotFound and err != error.NotDir) return false;
    bringBack(history, arena, id, path) catch return false;
    return true;
}

/// Whether the set `id` has `file` in it: the list goes first, so one that was
/// interrupted names files that never left. In doubt it has.
pub fn holds(history: *History, arena: Allocator, id: []const u8, file: []const u8) bool {
    const set = inSet(history, arena, id, file) catch return true;
    _ = Dir.cwd().statFile(history.io, set, .{ .follow_symlinks = false }) catch |err| return err != error.FileNotFound and err != error.NotDir;
    return true;
}

/// `file` of the set `id` where it was, in place of what is there.
pub fn bringBack(history: *History, arena: Allocator, id: []const u8, file: []const u8) !void {
    const place = try history.projectPath(arena, file);
    try removeEmpty(arena, history.io, place);
    try move(arena, history.io, try inSet(history, arena, id, file), place);
    // An empty folder is in no set, and without these two git does not know the repository again.
    if (std.mem.endsWith(u8, file, "/.git/HEAD")) for ([_][]const u8{ "refs", "objects" }) |name| {
        try Dir.cwd().createDirPath(history.io, try std.fs.path.join(arena, &.{ std.fs.path.dirname(place).?, name }));
    };
}

/// Take the folder `path` away if there are only folders in it: a file goes there, and
/// what was in it has been moved.
pub fn removeEmpty(arena: Allocator, io: std.Io, path: []const u8) Allocator.Error!void {
    const stat = Dir.cwd().statFile(io, path, .{ .follow_symlinks = false }) catch return;
    if (stat.kind != .directory) return;
    {
        var dir = Dir.cwd().openDir(io, path, .{ .iterate = true, .follow_symlinks = false }) catch return;
        defer dir.close(io);
        var entries = dir.iterate();
        while (entries.next(io) catch return) |entry| {
            if (entry.kind != .directory) return;
            try removeEmpty(arena, io, try std.fs.path.join(arena, &.{ path, entry.name }));
        }
    }
    Dir.cwd().deleteDir(io, path) catch {};
}

/// `bringBack` the other way.
pub fn takeAgain(history: *History, arena: Allocator, id: []const u8, file: []const u8) !void {
    try move(arena, history.io, try history.projectPath(arena, file), try inSet(history, arena, id, file));
}

/// Where the set `id` has `file`.
fn inSet(history: *History, arena: Allocator, id: []const u8, file: []const u8) Error![]u8 {
    return history.projectPath(arena, try std.fmt.allocPrint(arena, "{s}/{s}/files/{s}", .{ history_mod.aside_root, id, file }));
}

/// Whether both are there and one is as the other: links that lead to the same place, or
/// files that are one to the last byte.
fn isSame(io: std.Io, one: []const u8, other: []const u8) bool {
    var kinds: [2]std.Io.File.Kind = undefined;
    for ([_][]const u8{ one, other }, &kinds) |path, *kind| kind.* = (Dir.cwd().statFile(io, path, .{ .follow_symlinks = false }) catch return false).kind;
    if (kinds[0] != kinds[1]) return false;
    if (kinds[0] != .sym_link) return sameBytes(io, one, other);
    var buffers: [2][Dir.max_path_bytes]u8 = undefined;
    var lead: [2][]const u8 = undefined;
    for ([_][]const u8{ one, other }, &buffers, &lead) |path, *buffer, *to| to.* = buffer[0 .. Dir.cwd().readLink(io, path, buffer) catch return false];
    return std.mem.eql(u8, lead[0], lead[1]);
}

/// Whether both can be read and are one to the last byte.
fn sameBytes(io: std.Io, one: []const u8, other: []const u8) bool {
    const left = Dir.cwd().openFile(io, one, .{}) catch return false;
    defer left.close(io);
    const right = Dir.cwd().openFile(io, other, .{}) catch return false;
    defer right.close(io);
    const size = (left.stat(io) catch return false).size;
    if (size != (right.stat(io) catch return false).size) return false;
    var offset: u64 = 0;
    while (true) {
        var bytes: [2][8192]u8 = undefined;
        const len = left.readPositionalAll(io, &bytes[0], offset) catch return false;
        if (len != right.readPositionalAll(io, &bytes[1], offset) catch return false) return false;
        if (!std.mem.eql(u8, bytes[0][0..len], bytes[1][0..len])) return false;
        if (len < bytes[0].len) return true;
        offset += len;
    }
}

fn byName(_: void, one: []const u8, other: []const u8) bool {
    return std.mem.lessThan(u8, one, other);
}

test {
    _ = @import("written_over_tests.zig");
}
