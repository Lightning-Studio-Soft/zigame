//! Kept copies (`keep.zig`): the mark, the limit, the upload and the settings,
//! on scratch repositories made by `Project.create`; the "remote" is another
//! scratch repository reached by its path, never the network.
const std = @import("std");
const test_project = @import("../project/test_project.zig");
const keep = @import("keep.zig");
const lane = @import("lane.zig");
const Project = @import("../project/project.zig").Project;
const git_mod = @import("../history/git.zig");
const git_process = @import("../util/git_process.zig");

const testing = std.testing;
const expect = testing.expect;
const expectEqual = testing.expectEqual;
const expectEqualStrings = testing.expectEqualStrings;

/// A folder of scratch projects; `make` adds one with its first commit.
const Scratch = struct {
    tmp: testing.TmpDir,
    base: []const u8,
    arena: std.heap.ArenaAllocator,

    fn init() !Scratch {
        var tmp = testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        errdefer arena.deinit();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(testing.io, &buffer);
        return .{ .tmp = tmp, .base = try arena.allocator().dupe(u8, buffer[0..length]), .arena = arena };
    }

    fn deinit(self: *Scratch) void {
        self.arena.deinit();
        self.tmp.cleanup();
    }

    fn a(self: *Scratch) std.mem.Allocator {
        return self.arena.allocator();
    }

    /// A project at `<base>/<name>` with its first commit; skips without git.
    fn make(self: *Scratch, name: []const u8) ![]const u8 {
        const root = try std.fs.path.join(self.a(), &.{ self.base, name });
        try test_project.createWithGit(root, "empty", name);
        _ = self.git(root, &.{ "rev-parse", "HEAD" }) catch {
            std.debug.print("git not available in this environment; skipping\n", .{});
            return error.SkipZigTest;
        };
        return root;
    }

    fn git(self: *Scratch, root: []const u8, args: []const []const u8) ![]const u8 {
        var runner: git_mod.Runner = .{ .io = testing.io, .root = root };
        return runner.output(self.a(), args);
    }

    fn has(self: *Scratch, root: []const u8, ref: []const u8) !bool {
        var runner: git_mod.Runner = .{ .io = testing.io, .root = root };
        return (try runner.probe(self.a(), &.{ "rev-parse", "--verify", "--quiet", ref })) != null;
    }

    /// Make lane `name` and take it away at `now`, keeping its fork.
    fn keepLane(self: *Scratch, root: []const u8, name: []const u8, label: []const u8, now: i64) ![]const u8 {
        _ = try lane.make(self.a(), testing.io, root, .{ .name = name, .label = label });
        const removed = try lane.remove(self.a(), testing.io, root, name, .{ .now = now });
        return removed.kept_as.?;
    }
};

fn branches(kept: []const keep.Kept, arena: std.mem.Allocator) ![]const u8 {
    var names: std.ArrayList([]const u8) = .empty;
    for (kept) |one| try names.append(arena, one.branch);
    return std.mem.join(arena, " ", names.items);
}

test "a lane's kept fork is marked as the lane's; the limit deletes the oldest kept first and never the person's own fork" {
    var scratch = try Scratch.init();
    defer scratch.deinit();
    const root = try scratch.make("proj");

    // The person's own forks: one as history makes them, one by plain git.
    _ = try scratch.git(root, &.{ "branch", "fork/mine" });
    _ = try scratch.git(root, &.{ "config", "branch.fork/mine.description", "My idea" });
    _ = try scratch.git(root, &.{ "config", "branch.fork/mine.zigame-created", "1" });
    _ = try scratch.git(root, &.{ "branch", "fork/plain" });

    // Kept out of name order: c first, then a, then b.
    try expectEqualStrings("fork/c", try scratch.keepLane(root, "c", "Try the boss fight", 100));
    try expectEqualStrings("fork/a", try scratch.keepLane(root, "a", "", 200));
    try expectEqualStrings("fork/b", try scratch.keepLane(root, "b", "", 300));
    // The history panel's name and time for it.
    try expectEqualStrings("Try the boss fight", try scratch.git(root, &.{ "config", "branch.fork/c.description" }));
    try expectEqualStrings("lane a", try scratch.git(root, &.{ "config", "branch.fork/a.description" }));
    try expectEqualStrings("100", try scratch.git(root, &.{ "config", "branch.fork/c.zigame-created" }));

    // Three `git` processes however many forks: the marks, every fork's tip, the worktrees.
    const before_list = git_process.spawnCount();
    const kept = try keep.listKept(scratch.a(), testing.io, root);
    try expectEqual(@as(usize, 3), git_process.spawnCount() - before_list);
    try expectEqualStrings("fork/c fork/a fork/b", try branches(kept, scratch.a()));
    try expectEqualStrings("c", kept[0].lane);
    try expectEqual(@as(i64, 100), kept[0].kept_at);

    const at_limit = try keep.prune(scratch.a(), testing.io, root, .{ .max_kept = 3 });
    try expectEqual(@as(usize, 0), at_limit.deleted.len);

    const pruned = try keep.prune(scratch.a(), testing.io, root, .{ .max_kept = 1 });
    try expectEqualStrings("fork/c fork/a", try std.mem.join(scratch.a(), " ", pruned.deleted));
    try expect(!try scratch.has(root, "refs/heads/fork/c"));
    try expect(!try scratch.has(root, "refs/heads/fork/a"));
    try expect(try scratch.has(root, "refs/heads/fork/b"));
    // Deleted with its branch: no mark is left behind.
    var runner: git_mod.Runner = .{ .io = testing.io, .root = root };
    try expectEqualStrings("", try runner.configMatching(scratch.a(), "^branch\\.fork/c\\."));

    const none = try keep.prune(scratch.a(), testing.io, root, .{ .max_kept = 0 });
    try expectEqualStrings("fork/b", try std.mem.join(scratch.a(), " ", none.deleted));
    try expect(try scratch.has(root, "refs/heads/fork/mine"));
    try expect(try scratch.has(root, "refs/heads/fork/plain"));
    try expectEqual(@as(usize, 0), (try keep.listKept(scratch.a(), testing.io, root)).len);
}

test "a kept fork the person built on, or is on, is theirs: never counted, never deleted" {
    var scratch = try Scratch.init();
    defer scratch.deinit();
    const root = try scratch.make("proj");

    const built = try scratch.keepLane(root, "built", "", 10);
    const on = try scratch.keepLane(root, "on", "", 20);
    _ = try scratch.keepLane(root, "plain", "", 30);

    // The person moved one fork on (a commit of their own on it)…
    const tree = try scratch.git(root, &.{ "rev-parse", "HEAD^{tree}" });
    const tip = try scratch.git(root, &.{ "rev-parse", built });
    const theirs = try scratch.git(root, &.{ "-c", "user.name=t", "-c", "user.email=t@localhost", "commit-tree", tree, "-p", tip, "-m", "edit: mine now" });
    _ = try scratch.git(root, &.{ "update-ref", "refs/heads/fork/built", theirs });
    // …and switched the project to another.
    _ = try scratch.git(root, &.{ "switch", "-q", on });

    const kept = try keep.listKept(scratch.a(), testing.io, root);
    try expectEqualStrings("fork/plain", try branches(kept, scratch.a()));
    const pruned = try keep.prune(scratch.a(), testing.io, root, .{ .max_kept = 0 });
    try expectEqualStrings("fork/plain", try std.mem.join(scratch.a(), " ", pruned.deleted));
    try expect(try scratch.has(root, "refs/heads/fork/built"));
    try expect(try scratch.has(root, "refs/heads/fork/on"));
}

test "upload: a kept fork reaches a local remote and is remembered; a failed push keeps the branch and says why; no remote says so" {
    var scratch = try Scratch.init();
    defer scratch.deinit();
    const root = try scratch.make("proj");
    const remote = try scratch.make("remote");

    const lonely = try scratch.keepLane(root, "lonely", "", 5);
    const none = try keep.upload(scratch.a(), testing.io, root, lonely);
    try expectEqualStrings("", none.remote);
    try expectEqualStrings(keep.no_remote_sentence, none.why);

    _ = try scratch.git(root, &.{ "remote", "add", "origin", remote });
    const sent = try keep.upload(scratch.a(), testing.io, root, lonely);
    try expectEqualStrings("", sent.why);
    try expectEqualStrings("origin", sent.remote);
    try expectEqualStrings(try scratch.git(root, &.{ "rev-parse", lonely }), try scratch.git(remote, &.{ "rev-parse", "refs/heads/fork/lonely" }));
    try expectEqualStrings("origin", (try keep.listKept(scratch.a(), testing.io, root))[0].uploaded);

    // A remote that is gone: the push fails, the branch stays, and the limit
    // with upload on keeps a fork it could not upload.
    const gone = try std.fs.path.join(scratch.a(), &.{ scratch.base, "gone" });
    _ = try scratch.git(root, &.{ "remote", "set-url", "origin", gone });
    const stranded = try scratch.keepLane(root, "stranded", "", 6);
    const failed = try keep.upload(scratch.a(), testing.io, root, stranded);
    try expectEqualStrings("", failed.remote);
    try testing.expectStringStartsWith(failed.why, "git push to origin failed: ");
    // Git's own reason, not its advice ("Please make sure you have the correct access rights…").
    try expect(std.mem.indexOf(u8, failed.why, "does not appear to be a git repository") != null);
    try expect(try scratch.has(root, "refs/heads/fork/stranded"));

    const pruned = try keep.prune(scratch.a(), testing.io, root, .{ .max_kept = 0, .upload = true });
    // The uploaded one goes; the one that could not be uploaded stays, saying why.
    try expectEqualStrings("fork/lonely", try std.mem.join(scratch.a(), " ", pruned.deleted));
    try expectEqual(@as(usize, 1), pruned.held.len);
    try testing.expectStringStartsWith(pruned.held[0], "fork/stranded kept: git push to origin failed: ");
    try expect(try scratch.has(root, "refs/heads/fork/stranded"));
    // The remote keeps its copy.
    try expect(try scratch.has(remote, "refs/heads/fork/lonely"));
}

test "the remote a kept fork goes to: the main line's own, else origin, else the first" {
    var scratch = try Scratch.init();
    defer scratch.deinit();
    const root = try scratch.make("proj");
    try expect(try keep.remoteFor(scratch.a(), testing.io, root) == null);
    _ = try scratch.git(root, &.{ "remote", "add", "backup", "/nowhere/backup" });
    try expectEqualStrings("backup", (try keep.remoteFor(scratch.a(), testing.io, root)).?);
    _ = try scratch.git(root, &.{ "remote", "add", "origin", "/nowhere/origin" });
    try expectEqualStrings("origin", (try keep.remoteFor(scratch.a(), testing.io, root)).?);
    const branch = try scratch.git(root, &.{ "symbolic-ref", "--short", "HEAD" });
    _ = try scratch.git(root, &.{ "config", try std.fmt.allocPrint(scratch.a(), "branch.{s}.remote", .{branch}), "backup" });
    try expectEqualStrings("backup", (try keep.remoteFor(scratch.a(), testing.io, root)).?);
}

test "the settings: defaults without a file, a stranger's file read safely and clamped, a round trip" {
    var scratch = try Scratch.init();
    defer scratch.deinit();
    const arena = scratch.a();
    try expectEqual(keep.Settings{}, keep.load(arena, testing.io, null));
    try expectEqual(@as(u32, 20), keep.default_max_kept);
    try expect(!(keep.Settings{}).upload);

    const path = try std.fs.path.join(arena, &.{ scratch.base, "config", "zigame", keep.file_name });
    try expectEqual(keep.Settings{}, keep.load(arena, testing.io, path));
    try keep.save(arena, testing.io, path, .{ .max_kept = 3, .upload = true });
    try expectEqual(keep.Settings{ .max_kept = 3, .upload = true }, keep.load(arena, testing.io, path));

    try expectEqual(keep.Settings{ .max_kept = keep.max_max_kept }, keep.parse(arena, "{\"max_kept\": 99999999}"));
    try expectEqual(keep.Settings{ .max_kept = 0 }, keep.parse(arena, "{\"max_kept\": -4}"));
    try expectEqual(keep.Settings{}, keep.parse(arena, "{\"max_kept\": \"lots\", \"upload\": \"yes\"}"));
    try expectEqual(keep.Settings{}, keep.parse(arena, "[1,2]"));
    try expectEqual(keep.Settings{}, keep.parse(arena, "not json"));
}
