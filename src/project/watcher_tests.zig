//! Tests for the polling watcher: baseline, debounce, deletion confirmation,
//! self-write suppression (consumed once, expiring), nested paths, and the
//! background thread with its wake callback. Scans are driven by `scanOnce` so
//! the rules are exercised deterministically; one test runs the real thread.
const std = @import("std");
const watcher_mod = @import("watcher.zig");
const Patience = @import("../harness/patience.zig").Patience;

const Watcher = watcher_mod.Watcher;
const Change = watcher_mod.Change;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

/// A temp directory with a `scenes/` folder, plus helpers to touch files in it.
const Sandbox = struct {
    tmp: std.testing.TmpDir,
    buffer: [std.Io.Dir.max_path_bytes]u8,
    len: usize,

    fn init() !Sandbox {
        var sandbox: Sandbox = .{ .tmp = std.testing.tmpDir(.{}), .buffer = undefined, .len = 0 };
        errdefer sandbox.tmp.cleanup();
        sandbox.len = try sandbox.tmp.dir.realPath(std.testing.io, &sandbox.buffer);
        try sandbox.tmp.dir.createDirPath(std.testing.io, "scenes");
        return sandbox;
    }

    fn deinit(self: *Sandbox) void {
        self.tmp.cleanup();
    }

    fn root(self: *const Sandbox) []const u8 {
        return self.buffer[0..self.len];
    }

    fn write(self: *Sandbox, rel: []const u8, data: []const u8) !void {
        if (std.fs.path.dirname(rel)) |parent| try self.tmp.dir.createDirPath(std.testing.io, parent);
        try self.tmp.dir.writeFile(std.testing.io, .{ .sub_path = rel, .data = data });
    }

    fn delete(self: *Sandbox, rel: []const u8) !void {
        try self.tmp.dir.deleteFile(std.testing.io, rel);
    }

    /// A watcher over the sandbox whose thread stays asleep (huge interval
    /// AND settle), so only `scanOnce` advances it.
    fn watch(self: *Sandbox, options: watcher_mod.Options) !*Watcher {
        return self.watchThrough(std.testing.io, options);
    }

    fn watchThrough(self: *Sandbox, io: std.Io, options: watcher_mod.Options) !*Watcher {
        var manual = options;
        manual.interval_ms = 60 * 60 * 1000;
        manual.settle_ms = 60 * 60 * 1000;
        return Watcher.init(std.testing.allocator, io, self.root(), manual);
    }

    /// The engine writes the scene, as `save_scene` does.
    fn save(self: *Sandbox, watcher: *Watcher, data: []const u8) !void {
        try watcher.expectWrite("scenes/main.json");
        try self.write("scenes/main.json", data);
        try watcher.confirmWrite("scenes/main.json");
    }
};

/// The engine saves the scene while a scan is under way: once the scan has been through
/// the folders and comes to project.json, and before it reports anything.
const MidScan = struct {
    const Save = struct { sandbox: *Sandbox, watcher: *Watcher, data: []const u8 };

    var next: ?Save = null;

    fn io(vtable: *std.Io.VTable) std.Io {
        vtable.* = std.testing.io.vtable.*;
        vtable.dirStatFile = statFile;
        return .{ .userdata = std.testing.io.userdata, .vtable = vtable };
    }

    fn statFile(ctx: ?*anyopaque, dir: std.Io.Dir, path: []const u8, options: std.Io.Dir.StatFileOptions) std.Io.Dir.StatFileError!std.Io.File.Stat {
        if (next) |one| if (std.mem.endsWith(u8, path, "project.json")) {
            next = null;
            one.sandbox.save(one.watcher, one.data) catch |err| std.debug.panic("the save in the scan: {t}", .{err});
        };
        return std.testing.io.vtable.dirStatFile(ctx, dir, path, options);
    }
};

/// Drain and expect exactly one change.
fn expectOne(watcher: *Watcher, path: []const u8, kind: watcher_mod.Kind) !void {
    const changes = try watcher.drain(std.testing.allocator);
    defer Watcher.freeChanges(std.testing.allocator, changes);
    try expectEqual(@as(usize, 1), changes.len);
    try expectEqualStrings(path, changes[0].path);
    try expectEqual(kind, changes[0].kind);
}

/// Drain and expect nothing.
fn expectNone(watcher: *Watcher) !void {
    const changes = try watcher.drain(std.testing.allocator);
    defer Watcher.freeChanges(std.testing.allocator, changes);
    try expectEqual(@as(usize, 0), changes.len);
}

test "existing files are the baseline, never reported as created" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    try sandbox.write("scenes/main.json", "{}");
    const watcher = try sandbox.watch(.{});
    defer watcher.deinit();
    try expectEqual(@as(u64, 1), watcher.scanCount());
    watcher.scanOnce();
    watcher.scanOnce();
    try expectNone(watcher);
}

test "a new file is reported as created once its signature was stable for one scan" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const watcher = try sandbox.watch(.{});
    defer watcher.deinit();
    try sandbox.write("scenes/level.json", "{\"zigame_scene\":1}");
    watcher.scanOnce();
    try expectNone(watcher); // first sight: pending
    watcher.scanOnce();
    try expectOne(watcher, "scenes/level.json", .created);
    watcher.scanOnce();
    try expectNone(watcher); // reported once
}

test "a modified file is reported once, and not while it keeps changing" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    try sandbox.write("scenes/main.json", "v1");
    const watcher = try sandbox.watch(.{});
    defer watcher.deinit();

    try sandbox.write("scenes/main.json", "v2 longer");
    watcher.scanOnce();
    try expectNone(watcher);
    // Still being written: a different size restarts the wait.
    try sandbox.write("scenes/main.json", "v3 longer still");
    watcher.scanOnce();
    try expectNone(watcher);
    watcher.scanOnce();
    try expectOne(watcher, "scenes/main.json", .modified);
    watcher.scanOnce();
    try expectNone(watcher);
}

test "a deleted file is reported once it has been absent for two scans" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    try sandbox.write("scenes/main.json", "{}");
    const watcher = try sandbox.watch(.{});
    defer watcher.deinit();
    try sandbox.delete("scenes/main.json");
    watcher.scanOnce();
    try expectNone(watcher);
    watcher.scanOnce();
    try expectOne(watcher, "scenes/main.json", .deleted);
    // Re-creating it afterwards is a fresh `created`.
    try sandbox.write("scenes/main.json", "{}");
    watcher.scanOnce();
    watcher.scanOnce();
    try expectOne(watcher, "scenes/main.json", .created);
}

test "a file that vanishes and comes back within an interval is one modified" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    try sandbox.write("scenes/main.json", "old");
    const watcher = try sandbox.watch(.{});
    defer watcher.deinit();
    try sandbox.delete("scenes/main.json");
    watcher.scanOnce(); // absent once
    try sandbox.write("scenes/main.json", "new content");
    watcher.scanOnce(); // back with a new signature: pending
    watcher.scanOnce();
    try expectOne(watcher, "scenes/main.json", .modified);
}

test "a file created and deleted before it was stable is never reported" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const watcher = try sandbox.watch(.{});
    defer watcher.deinit();
    try sandbox.write("scenes/tmp.json", "{}");
    watcher.scanOnce();
    try sandbox.delete("scenes/tmp.json");
    watcher.scanOnce();
    watcher.scanOnce();
    watcher.scanOnce();
    try expectNone(watcher);
}

test "expectWrite swallows the next change to that path, once" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    try sandbox.write("scenes/main.json", "{}");
    const watcher = try sandbox.watch(.{});
    defer watcher.deinit();

    // Any separator style names the same file.
    try watcher.expectWrite("scenes\\main.json");
    try sandbox.write("scenes/main.json", "saved by the engine");
    watcher.scanOnce();
    watcher.scanOnce();
    try expectNone(watcher);

    // The suppression was consumed: the user's next edit is reported.
    try sandbox.write("scenes/main.json", "edited by the user afterwards");
    watcher.scanOnce();
    watcher.scanOnce();
    try expectOne(watcher, "scenes/main.json", .modified);
}

test "an unconsumed expectWrite expires after suppress_scans scans" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    try sandbox.write("scenes/main.json", "{}");
    const watcher = try sandbox.watch(.{ .suppress_scans = 3 });
    defer watcher.deinit();
    try watcher.expectWrite("scenes/main.json");
    watcher.scanOnce();
    watcher.scanOnce();
    watcher.scanOnce();
    // The write never happened; a real edit now must not be hidden.
    try sandbox.write("scenes/main.json", "a real edit");
    watcher.scanOnce();
    watcher.scanOnce();
    try expectOne(watcher, "scenes/main.json", .modified);
}

test "expectWrite for a path that is not written stays harmless for other files" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const watcher = try sandbox.watch(.{});
    defer watcher.deinit();
    try watcher.expectWrite("scenes/other.json");
    try sandbox.write("scenes/main.json", "{}");
    watcher.scanOnce();
    watcher.scanOnce();
    try expectOne(watcher, "scenes/main.json", .created);
}

test "nested files use forward slashes; files outside the watched subdirs are ignored" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const watcher = try sandbox.watch(.{ .subdirs = &.{ "scenes", "assets" } });
    defer watcher.deinit();
    try sandbox.write("scenes/levels/one.json", "{}");
    try sandbox.write("assets/textures/wall.png", "png");
    // A root file that is not one of `root_files` (project.json is one since
    // 2026-10-13: see the tests at the end).
    try sandbox.write("notes.txt", "{}");
    try sandbox.write("scripts/hero.lua", "return 1");
    watcher.scanOnce();
    watcher.scanOnce();
    const changes = try watcher.drain(std.testing.allocator);
    defer Watcher.freeChanges(std.testing.allocator, changes);
    try expectEqual(@as(usize, 2), changes.len);
    var seen_scene = false;
    var seen_asset = false;
    for (changes) |change| {
        try expectEqual(watcher_mod.Kind.created, change.kind);
        if (std.mem.eql(u8, change.path, "scenes/levels/one.json")) seen_scene = true;
        if (std.mem.eql(u8, change.path, "assets/textures/wall.png")) seen_asset = true;
    }
    try expect(seen_scene and seen_asset);
}

test "what Git writes in a repository inside assets/ is no change of the game's" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const watcher = try sandbox.watch(.{ .subdirs = &.{"assets"} });
    defer watcher.deinit();
    try sandbox.write("assets/kit/.git/index", "one");
    try sandbox.write("assets/kit/wall.png", "png");
    watcher.scanOnce();
    watcher.scanOnce();
    try expectOne(watcher, "assets/kit/wall.png", .created);
}

test "a missing watched subdirectory is not an error" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const watcher = try sandbox.watch(.{ .subdirs = &.{ "scenes", "nope" } });
    defer watcher.deinit();
    try sandbox.write("scenes/main.json", "{}");
    watcher.scanOnce();
    watcher.scanOnce();
    try expectOne(watcher, "scenes/main.json", .created);
}

test "drain returns changes oldest first and empties the queue" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const watcher = try sandbox.watch(.{});
    defer watcher.deinit();
    try sandbox.write("scenes/a.json", "{}");
    watcher.scanOnce();
    watcher.scanOnce();
    try sandbox.write("scenes/first.json", "{}");
    watcher.scanOnce();
    watcher.scanOnce();
    const changes = try watcher.drain(std.testing.allocator);
    defer Watcher.freeChanges(std.testing.allocator, changes);
    try expectEqual(@as(usize, 2), changes.len);
    try expectEqualStrings("scenes/a.json", changes[0].path);
    try expectEqualStrings("scenes/first.json", changes[1].path);
    try expectNone(watcher);
}

const WakeFlag = struct {
    hits: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),

    fn call(ctx: *anyopaque) void {
        const self: *WakeFlag = @ptrCast(@alignCast(ctx));
        _ = self.hits.fetchAdd(1, .release);
    }
};

test "a file saved again before anyone looked is one change, and still two when it was deleted between" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    try sandbox.write("scenes/main.json", "{}");
    const watcher = try sandbox.watch(.{});
    defer watcher.deinit();

    // A save that empties the file and then fills it, seen settled at both: a busy machine can hold
    // the program that writes it back between the two for longer than the watcher waits.
    try sandbox.write("scenes/main.json", "");
    watcher.scanOnce();
    watcher.scanOnce();
    try sandbox.write("scenes/main.json", "{\"entities\": []}");
    watcher.scanOnce();
    watcher.scanOnce();
    try expectOne(watcher, "scenes/main.json", .modified);

    // Made and then written again: whoever drains hears of a new file.
    try sandbox.write("scenes/new.json", "{}");
    watcher.scanOnce();
    watcher.scanOnce();
    try sandbox.write("scenes/new.json", "{\"entities\": []}");
    watcher.scanOnce();
    watcher.scanOnce();
    try expectOne(watcher, "scenes/new.json", .created);

    // Drained in between, each save is a change of its own.
    try sandbox.write("scenes/new.json", "{\"entities\": [], \"a\": 1}");
    watcher.scanOnce();
    watcher.scanOnce();
    try expectOne(watcher, "scenes/new.json", .modified);

    // Gone and back: the file it was and the file it is are two things.
    try sandbox.delete("scenes/new.json");
    watcher.scanOnce();
    watcher.scanOnce();
    try sandbox.write("scenes/new.json", "{}");
    watcher.scanOnce();
    watcher.scanOnce();
    const changes = try watcher.drain(std.testing.allocator);
    defer Watcher.freeChanges(std.testing.allocator, changes);
    try expectEqual(@as(usize, 2), changes.len);
    try expectEqual(watcher_mod.Kind.deleted, changes[0].kind);
    try expectEqual(watcher_mod.Kind.created, changes[1].kind);
}

test "the thread scans on its own interval and wakes the host when it queued a change" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    var flag = WakeFlag{};
    const watcher = try Watcher.init(std.testing.allocator, std.testing.io, sandbox.root(), .{
        .interval_ms = 10,
        .wake = .{ .ctx = &flag, .call = WakeFlag.call },
    });
    defer watcher.deinit();
    try sandbox.write("scenes/main.json", "{}");

    var found: ?Change = null;
    defer if (found) |change| std.testing.allocator.free(change.path);
    var patience: Patience = .start(std.testing.io, "the watcher's thread to report the new scene");
    while (found == null) {
        _ = patience.due();
        const changes = try watcher.drain(std.testing.allocator);
        defer Watcher.freeChanges(std.testing.allocator, changes);
        if (changes.len > 0) found = .{ .path = try std.testing.allocator.dupe(u8, changes[0].path), .kind = changes[0].kind };
        if (found == null) try std.Io.sleep(std.testing.io, .fromMilliseconds(5), .awake);
    }
    try expect(found != null);
    try expectEqualStrings("scenes/main.json", found.?.path);
    try expectEqual(watcher_mod.Kind.created, found.?.kind);
    // The change is there to be drained before its scan has ended: the wake and the count
    // come right after, on the other thread.
    while (flag.hits.load(.acquire) < 1 or watcher.scanCount() < 3) {
        _ = patience.due();
        try std.Io.sleep(std.testing.io, .fromMilliseconds(5), .awake);
    }
}

test "normalizeAlloc and samePath treat separators and dot components alike" {
    const normalized = try watcher_mod.normalizeAlloc(std.testing.allocator, ".\\scenes\\./main.json");
    defer std.testing.allocator.free(normalized);
    try expectEqualStrings("scenes/main.json", normalized);
    try expect(watcher_mod.samePath("scenes/main.json", "./scenes\\main.json"));
    try expect(!watcher_mod.samePath("scenes/main.json", "scenes/other.json"));
    try expect(!watcher_mod.samePath("scenes/main.json", "scenes/main.json/extra"));
    try expect(!watcher_mod.samePath("scenes", ""));
}

test "a confirmed write is swallowed however late the scan sees it" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    try sandbox.write("scenes/main.json", "{}");
    const watcher = try sandbox.watch(.{ .suppress_scans = 2 });
    defer watcher.deinit();
    try watcher.expectWrite("scenes/main.json");
    // The write takes longer than the arm's budget (a slow git revert under load).
    watcher.scanOnce();
    watcher.scanOnce();
    watcher.scanOnce();
    try sandbox.write("scenes/main.json", "written by git, slowly");
    try watcher.confirmWrite("scenes/main.json");
    watcher.scanOnce();
    watcher.scanOnce();
    try expectNone(watcher);

    // A later edit by the user is a real change.
    try sandbox.write("scenes/main.json", "edited by the user afterwards, longer");
    watcher.scanOnce();
    watcher.scanOnce();
    try expectOne(watcher, "scenes/main.json", .modified);
}

// ─── Git refs (Options.git) ─────────────────────────────────────────────
//
// A checkpoint, a version or a fork made by another process — the CLI, a
// terminal agent, plain git — is a moved ref. These lay the refs out by hand
// (what git writes: a 40-hex sha and a newline per loose ref), so the rules
// are tested without a `git` on the machine; `ops/history_ops_tests.zig` runs
// the same path against real git.

const sha_one = "1111111111111111111111111111111111111111\n";
const sha_two = "2222222222222222222222222222222222222222\n";

/// An ordinary repository: `.git/HEAD` on master, one commit.
fn writeRepository(sandbox: *Sandbox) !void {
    try sandbox.write(".git/HEAD", "ref: refs/heads/master\n");
    try sandbox.write(".git/refs/heads/master", sha_one);
}

test "git refs: the repository as it is at start is the baseline, never reported" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    try writeRepository(&sandbox);
    const watcher = try sandbox.watch(.{ .git = true });
    defer watcher.deinit();
    watcher.scanOnce();
    watcher.scanOnce();
    try expectNone(watcher);
}

test "git refs: a commit made elsewhere is ONE change at .git, once it held still for an interval" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    try writeRepository(&sandbox);
    const watcher = try sandbox.watch(.{ .git = true });
    defer watcher.deinit();

    // Same size, possibly the same mtime tick: only the content says it moved.
    try sandbox.write(".git/refs/heads/master", sha_two);
    watcher.scanOnce();
    try expectNone(watcher); // first sight: pending
    watcher.scanOnce();
    try expectOne(watcher, watcher_mod.git_change_path, .modified);
    watcher.scanOnce();
    try expectNone(watcher); // reported once
}

test "git refs: a new tag, a new branch and a switch are each a change" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    try writeRepository(&sandbox);
    const watcher = try sandbox.watch(.{ .git = true });
    defer watcher.deinit();

    // `save_version` — an annotated tag under refs/tags/v/.
    try sandbox.write(".git/refs/tags/v/before-the-boss", sha_two);
    watcher.scanOnce();
    watcher.scanOnce();
    try expectOne(watcher, watcher_mod.git_change_path, .modified);

    // `fork` — a branch that nobody switched to.
    try sandbox.write(".git/refs/heads/fork/boss-fight", sha_one);
    watcher.scanOnce();
    watcher.scanOnce();
    try expectOne(watcher, watcher_mod.git_change_path, .modified);

    // `switch` — HEAD names another branch; no ref moved at all.
    try sandbox.write(".git/HEAD", "ref: refs/heads/fork/boss-fight\n");
    watcher.scanOnce();
    watcher.scanOnce();
    try expectOne(watcher, watcher_mod.git_change_path, .modified);

    // A deleted version is a change too.
    try sandbox.delete(".git/refs/tags/v/before-the-boss");
    watcher.scanOnce();
    watcher.scanOnce();
    try expectOne(watcher, watcher_mod.git_change_path, .modified);
}

test "git refs: a rewritten packed-refs is a change" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    try writeRepository(&sandbox);
    try sandbox.write(".git/packed-refs", "# pack-refs with: peeled fully-peeled sorted\n");
    const watcher = try sandbox.watch(.{ .git = true });
    defer watcher.deinit();
    try sandbox.write(".git/packed-refs", "# pack-refs with: peeled fully-peeled sorted\n" ++ "2222222222222222222222222222222222222222 refs/tags/v/one\n");
    watcher.scanOnce();
    watcher.scanOnce();
    try expectOne(watcher, watcher_mod.git_change_path, .modified);
}

test "git refs: a burst of ref writes across scans is reported once, when it settles" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    try writeRepository(&sandbox);
    const watcher = try sandbox.watch(.{ .git = true });
    defer watcher.deinit();
    // `make main line`: a branch is made, master moves, the fork goes.
    try sandbox.write(".git/refs/heads/fork/previous", sha_one);
    watcher.scanOnce();
    try sandbox.write(".git/refs/heads/master", sha_two);
    watcher.scanOnce();
    try expectNone(watcher);
    watcher.scanOnce();
    try expectOne(watcher, watcher_mod.git_change_path, .modified);
}

test "git refs: settleGit takes the engine's own move as known, and drops a report still queued" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    try writeRepository(&sandbox);
    const watcher = try sandbox.watch(.{ .git = true });
    defer watcher.deinit();

    // The session committed and bumped its own revision: nothing more to say.
    try sandbox.write(".git/refs/heads/master", sha_two);
    watcher.scanOnce(); // it even caught the move half way (pending)
    watcher.settleGit();
    watcher.scanOnce();
    watcher.scanOnce();
    try expectNone(watcher);

    // A report the scan already queued is covered by the session's own bump…
    try sandbox.write(".git/refs/tags/v/one", sha_one);
    try sandbox.write("scenes/main.json", "{}");
    watcher.scanOnce();
    watcher.scanOnce();
    watcher.settleGit();
    // …while a file change queued beside it survives.
    try expectOne(watcher, "scenes/main.json", .created);

    // And the next move made elsewhere is reported as usual.
    try sandbox.write(".git/refs/heads/master", sha_one);
    watcher.scanOnce();
    watcher.scanOnce();
    try expectOne(watcher, watcher_mod.git_change_path, .modified);
}

test "git refs: a linked worktree is followed — HEAD in its own folder, the refs in the common one" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    // The repository's real git dir elsewhere in the sandbox, and this
    // project's `.git` a FILE pointing into it (`git worktree add` writes this).
    try sandbox.write("repo.git/refs/heads/master", sha_one);
    try sandbox.write("repo.git/HEAD", "ref: refs/heads/master\n");
    try sandbox.write("repo.git/worktrees/proj/HEAD", "ref: refs/heads/wt\n");
    try sandbox.write("repo.git/worktrees/proj/commondir", "../..\n");
    try sandbox.write("repo.git/refs/heads/wt", sha_one);
    const gitdir_line = try std.fmt.allocPrint(std.testing.allocator, "gitdir: {s}/repo.git/worktrees/proj\n", .{sandbox.root()});
    defer std.testing.allocator.free(gitdir_line);
    try sandbox.write(".git", gitdir_line);

    const dirs = (try watcher_mod.GitDirs.find(std.testing.allocator, std.testing.io, sandbox.root())).?;
    defer dirs.deinit(std.testing.allocator);
    try expect(std.mem.endsWith(u8, dirs.head_dir, "proj"));

    const watcher = try sandbox.watch(.{ .git = true });
    defer watcher.deinit();
    // A commit on the worktree's branch lives in the COMMON refs.
    try sandbox.write("repo.git/refs/heads/wt", sha_two);
    watcher.scanOnce();
    watcher.scanOnce();
    try expectOne(watcher, watcher_mod.git_change_path, .modified);
    // A switch inside the worktree rewrites ITS HEAD, not the repository's.
    try sandbox.write("repo.git/worktrees/proj/HEAD", "ref: refs/heads/master\n");
    watcher.scanOnce();
    watcher.scanOnce();
    try expectOne(watcher, watcher_mod.git_change_path, .modified);
}

test "git refs: without Options.git the refs are never read" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    try writeRepository(&sandbox);
    const watcher = try sandbox.watch(.{});
    defer watcher.deinit();
    try sandbox.write(".git/refs/heads/master", sha_two);
    watcher.scanOnce();
    watcher.scanOnce();
    try expectNone(watcher);
}

test "git refs: a folder with no repository is fingerprint 0 and never a change" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    try expectEqual(@as(u64, 0), try watcher_mod.gitFingerprint(std.testing.allocator, std.testing.io, sandbox.root()));
    const watcher = try sandbox.watch(.{ .git = true });
    defer watcher.deinit();
    watcher.scanOnce();
    watcher.scanOnce();
    try expectNone(watcher);
    // `git init` afterwards is a change: there is a history now.
    try writeRepository(&sandbox);
    watcher.scanOnce();
    watcher.scanOnce();
    try expectOne(watcher, watcher_mod.git_change_path, .modified);
}

test "git refs: the fingerprint is the refs, not the order they were written in" {
    var first = try Sandbox.init();
    defer first.deinit();
    var second = try Sandbox.init();
    defer second.deinit();
    try first.write(".git/HEAD", "ref: refs/heads/master\n");
    try first.write(".git/refs/heads/master", sha_one);
    try first.write(".git/refs/tags/v/a", sha_two);
    try first.write(".git/refs/heads/fork/b", sha_one);
    try second.write(".git/refs/heads/fork/b", sha_one);
    try second.write(".git/refs/tags/v/a", sha_two);
    try second.write(".git/refs/heads/master", sha_one);
    try second.write(".git/HEAD", "ref: refs/heads/master\n");
    const left = try watcher_mod.gitFingerprint(std.testing.allocator, std.testing.io, first.root());
    const right = try watcher_mod.gitFingerprint(std.testing.allocator, std.testing.io, second.root());
    try expect(left != 0);
    try expectEqual(left, right);
    // …and one moved ref makes them differ.
    try second.write(".git/refs/tags/v/a", sha_one);
    try expect(left != try watcher_mod.gitFingerprint(std.testing.allocator, std.testing.io, second.root()));
}

test "two writes of the engine's in a row: the first one's late report does not use up the second's arm" {
    // `merge_lane` saves the open scene (announced, written, confirmed),
    // then a thread announces the merge's own write of it. On the Windows
    // PC git took ~50 ms between the two, so the scan that reported the save
    // could land after the second announcement: it used up that arm, the
    // merged file came back as a stranger's edit, and the reload threw away
    // what the person changed while git worked.
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    try sandbox.write("scenes/main.json", "{}");
    const watcher = try sandbox.watch(.{});
    defer watcher.deinit();
    try watcher.expectWrite("scenes/main.json");
    try sandbox.write("scenes/main.json", "saved by the engine");
    try watcher.confirmWrite("scenes/main.json");
    watcher.scanOnce();
    // The merge announces its write before the scan that reports the save.
    try watcher.expectWrite("scenes/main.json");
    watcher.scanOnce();
    try expectNone(watcher);
    try sandbox.write("scenes/main.json", "the merged scene, written by the merge");
    watcher.scanOnce();
    watcher.scanOnce();
    try expectNone(watcher);
    try watcher.confirmWrite("scenes/main.json");
    watcher.scanOnce();
    try expectNone(watcher);

    // A later edit by the user is a real change.
    try sandbox.write("scenes/main.json", "edited by the user afterwards, which is longer");
    watcher.scanOnce();
    watcher.scanOnce();
    try expectOne(watcher, "scenes/main.json", .modified);
}

test "a save confirmed while a scan is under way does not come back as an edit, whatever the scan had seen before it" {
    // An agent digs fifteen times, and each dig saves the scene. The scan that was sure of
    // one save reported it when the next was confirmed already: it was no longer the write
    // that was awaited, the scene was loaded again, Play stopped, and what was made since
    // the save was gone.
    for ([_]enum { saved, edited, deleted }{ .saved, .edited, .deleted }) |seen| {
        errdefer std.debug.print("the scan had seen the scene {t}\n", .{seen});
        var sandbox = try Sandbox.init();
        defer sandbox.deinit();
        try sandbox.write("scenes/main.json", "{}");
        try sandbox.write("project.json", "{}");
        var vtable: std.Io.VTable = undefined;
        const watcher = try sandbox.watchThrough(MidScan.io(&vtable), .{});
        defer watcher.deinit();
        switch (seen) {
            .saved => try sandbox.save(watcher, "the first save"),
            .edited => try sandbox.write("scenes/main.json", "another program's, soon written over"),
            .deleted => try sandbox.delete("scenes/main.json"),
        }
        watcher.scanOnce();
        try expectNone(watcher);
        MidScan.next = .{ .sandbox = &sandbox, .watcher = watcher, .data = "the save after it, which is there to stay" };
        watcher.scanOnce();
        try expect(MidScan.next == null);
        try expectNone(watcher);
        for (0..2) |_| watcher.scanOnce();
        try expectNone(watcher);

        // An edit after it is a real one.
        try sandbox.write("scenes/main.json", "edited by the user afterwards, which is the longest of them all");
        for (0..2) |_| watcher.scanOnce();
        try expectOne(watcher, "scenes/main.json", .modified);
    }
}

test "settleFiles: what a merge wrote is never reported — written, created or removed, queued already or not — and an edit after it is" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    try sandbox.write("scenes/main.json", "{}");
    try sandbox.write("scenes/old.json", "{}");
    try sandbox.write("scenes/mine.json", "{}");
    const watcher = try sandbox.watch(.{});
    defer watcher.deinit();
    // The first files have landed and are queued when the rest are written.
    try sandbox.write("scenes/main.json", "the merged scene");
    try sandbox.write("assets/pine.glb", "a pine");
    try sandbox.write("scenes/mine.json", "the person's own edit");
    watcher.scanOnce();
    watcher.scanOnce();
    try sandbox.write("assets/rock.glb", "a rock");
    try sandbox.delete("scenes/old.json");
    watcher.scanOnce();
    try watcher.settleFiles(&.{ "scenes/main.json", "assets/pine.glb", "assets/rock.glb", "scenes/old.json", "docs/not-watched.md" });
    for (0..3) |_| watcher.scanOnce();
    // Only the file the merge did not write.
    try expectOne(watcher, "scenes/mine.json", .modified);

    try sandbox.write("assets/rock.glb", "a rock the person made longer");
    try sandbox.delete("assets/pine.glb");
    for (0..3) |_| watcher.scanOnce();
    const changes = try watcher.drain(std.testing.allocator);
    defer Watcher.freeChanges(std.testing.allocator, changes);
    try expectEqual(@as(usize, 2), changes.len);
    // A file removed by the merge and made again by the person is new.
    try sandbox.write("scenes/old.json", "{}");
    watcher.scanOnce();
    watcher.scanOnce();
    try expectOne(watcher, "scenes/old.json", .created);
}

test "a confirmed write does not hide an edit that landed on top of it" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    try sandbox.write("scenes/main.json", "{}");
    const watcher = try sandbox.watch(.{});
    defer watcher.deinit();
    try watcher.expectWrite("scenes/main.json");
    try sandbox.write("scenes/main.json", "saved by the engine");
    try watcher.confirmWrite("scenes/main.json");
    // Before any scan ran, the user overwrote it with something else.
    try sandbox.write("scenes/main.json", "the user's version, which is longer");
    watcher.scanOnce();
    watcher.scanOnce();
    try expectOne(watcher, "scenes/main.json", .modified);
}

// ─── Latency (docs/TESTING.md → "Targets": hot reload under 100 ms) ─────────

test "a change is confirmed after settle_ms, not after a whole interval" {
    // Hot reload's latency used to be a scan to see a save plus a whole second
    // interval to see it hold still: 250-500 ms at the old 250 ms interval.
    // Now the scan that sees a file change brings the next one forward to
    // `settle_ms`. With an interval of an hour, only that rule can report it.
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const watcher = try Watcher.init(std.testing.allocator, std.testing.io, sandbox.root(), .{
        .interval_ms = 60 * 60 * 1000,
        .settle_ms = 10,
    });
    defer watcher.deinit();
    try sandbox.write("scenes/main.json", "{}");
    // The scan that sees it (as a host's `scanOnce` would, or the thread's
    // own interval): now pending, not yet reported.
    watcher.scanOnce();
    try expectNone(watcher);

    // No deadline: the settle is the watcher thread's, and a busy machine
    // runs it late. With the settle rule broken only the hour's interval
    // would report it, and the hang stop ends the test first.
    var found = false;
    var patience: Patience = .start(std.testing.io, "the watcher's thread to confirm the change");
    while (!found) {
        _ = patience.due();
        const changes = try watcher.drain(std.testing.allocator);
        defer Watcher.freeChanges(std.testing.allocator, changes);
        found = changes.len == 1 and std.mem.eql(u8, changes[0].path, "scenes/main.json");
        if (!found) try std.Io.sleep(std.testing.io, .fromMilliseconds(2), .awake);
    }
    try expect(found);
}

test "the wait between scans: the interval, the settle after a change, and never more than a tenth of a core" {
    const options: watcher_mod.Options = .{ .interval_ms = 50, .settle_ms = 20 };
    const ms = std.time.ns_per_ms;
    // A quick scan: the floors.
    try expectEqual(@as(u64, 50 * ms), watcher_mod.waitNs(options, 1 * ms, false));
    try expectEqual(@as(u64, 20 * ms), watcher_mod.waitNs(options, 1 * ms, true));
    // A big project whose walk costs 30 ms: ten times that between scans, so
    // the watcher's thread never takes more than a tenth of a core…
    try expectEqual(@as(u64, 300 * ms), watcher_mod.waitNs(options, 30 * ms, false));
    // …and a settle at least twice the walk.
    try expectEqual(@as(u64, 60 * ms), watcher_mod.waitNs(options, 30 * ms, true));
}

// ─── The project's own files (docs/PROJECT_FORMAT.md → "Hot reload") ───────
//
// Until 2026-10-13 only the subfolders were scanned, so a hand edit of
// `project.json` (the theme, the input map, every setting), of `strings.json`
// or of a screen under `ui/` did nothing until the project was opened again.

test "project.json and strings.json at the root are watched; other root files are not" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    try sandbox.write("project.json", "{\"name\":\"a\"}");
    const watcher = try sandbox.watch(.{});
    defer watcher.deinit();
    try sandbox.write("project.json", "{\"name\":\"renamed by hand\"}");
    try sandbox.write("strings.json", "{\"play\":\"Play\"}");
    try sandbox.write("notes.txt", "not one of the project's files");
    watcher.scanOnce();
    try expectNone(watcher); // seen once: pending, like any file
    watcher.scanOnce();
    const changes = try watcher.drain(std.testing.allocator);
    defer Watcher.freeChanges(std.testing.allocator, changes);
    try expectEqual(@as(usize, 2), changes.len);
    var seen_manifest = false;
    var seen_strings = false;
    for (changes) |change| {
        if (std.mem.eql(u8, change.path, "project.json")) {
            try expectEqual(watcher_mod.Kind.modified, change.kind);
            seen_manifest = true;
        }
        if (std.mem.eql(u8, change.path, "strings.json")) {
            try expectEqual(watcher_mod.Kind.created, change.kind);
            seen_strings = true;
        }
    }
    try expect(seen_manifest and seen_strings);

    // Deleted, it is confirmed on the second scan that misses it, as a file in
    // a folder is.
    try sandbox.delete("strings.json");
    watcher.scanOnce();
    try expectNone(watcher);
    watcher.scanOnce();
    try expectOne(watcher, "strings.json", .deleted);
}

test "a file of another language at the root is watched, whichever language it is" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    try sandbox.write("strings.json", "{\"play\":\"Play\"}");
    const watcher = try sandbox.watch(.{});
    defer watcher.deinit();
    try sandbox.write("strings.pt-BR.json", "{\"play\":\"Jogar\"}");
    try sandbox.write("strings.old copy.json", "{\"play\":\"Play\"}");
    watcher.scanOnce();
    watcher.scanOnce();
    try expectOne(watcher, "strings.pt-BR.json", .created);
    try sandbox.write("strings.pt-BR.json", "{\"play\":\"Jogar agora\"}");
    watcher.scanOnce();
    watcher.scanOnce();
    try expectOne(watcher, "strings.pt-BR.json", .modified);
    // What the engine writes of one (`set_strings`) is not read back as a hand edit.
    try watcher.expectWrite("strings.pt-BR.json");
    try sandbox.write("strings.pt-BR.json", "{\"play\":\"Jogar\",\"quit\":\"Sair\"}");
    watcher.scanOnce();
    watcher.scanOnce();
    try expectNone(watcher);
    try sandbox.delete("strings.pt-BR.json");
    watcher.scanOnce();
    watcher.scanOnce();
    try expectOne(watcher, "strings.pt-BR.json", .deleted);
}

test "ui/ — the game's screens — is one of the folders watched by default" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const watcher = try sandbox.watch(.{});
    defer watcher.deinit();
    try sandbox.write("ui/title.json", "{\"zigame_scene\":1,\"entities\":[]}");
    watcher.scanOnce();
    watcher.scanOnce();
    try expectOne(watcher, "ui/title.json", .created);
}

test "the engine's own write of project.json is swallowed; a hand edit after it is not" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    try sandbox.write("project.json", "{\"name\":\"a\"}");
    const watcher = try sandbox.watch(.{ .suppress_scans = 2 });
    defer watcher.deinit();
    try watcher.expectWrite("project.json");
    try sandbox.write("project.json", "{\"name\":\"a\",\"theme\":{\"font\":\"mono\"}}");
    try watcher.confirmWrite("project.json");
    // However late the scans come (the arm alone would have expired).
    watcher.scanOnce();
    watcher.scanOnce();
    watcher.scanOnce();
    try expectNone(watcher);
    try sandbox.write("project.json", "{\"name\":\"a\",\"theme\":{\"font\":\"sans\"},\"by\":\"hand\"}");
    watcher.scanOnce();
    watcher.scanOnce();
    try expectOne(watcher, "project.json", .modified);
}
