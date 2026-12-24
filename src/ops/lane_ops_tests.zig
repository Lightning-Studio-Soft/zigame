//! `lane_new`, `lane_ls`, `lane_stop` and `lane_rm` on a Session over a
//! scratch git project, with a stand-in worker host (`Fake`) that records what
//! it was asked: the real one spawns processes (`lanes/workers.zig`).
const std = @import("std");
const test_project = @import("../project/test_project.zig");
const api = @import("api.zig");
const ops_mod = @import("ops.zig");
const Project = @import("../project/project.zig").Project;
const git_mod = @import("../history/git.zig");
const whole_file_testing = @import("../util/whole_file_testing.zig");

const Session = ops_mod.Session;
const testing = std.testing;
const expect = testing.expect;
const expectEqual = testing.expectEqual;
const expectEqualStrings = testing.expectEqualStrings;

/// A worker host that runs nothing and remembers every call.
const Fake = struct {
    starts: u32 = 0,
    stops: u32 = 0,
    last_name: [64]u8 = undefined,
    last_name_len: usize = 0,
    last_trusted: bool = false,
    running: bool = false,

    const vtable: api.LaneWorkers.VTable = .{ .start = start, .stop = stop, .status = status };

    fn workers(self: *Fake) api.LaneWorkers {
        return .{ .ctx = self, .vtable = &vtable };
    }
    fn lastName(self: *const Fake) []const u8 {
        return self.last_name[0..self.last_name_len];
    }
    fn start(ctx: *anyopaque, name: []const u8, folder: []const u8, trusted: bool) error{ OutOfMemory, SpawnFailed }!void {
        const self: *Fake = @ptrCast(@alignCast(ctx));
        std.debug.assert(std.mem.endsWith(u8, folder, name));
        self.starts += 1;
        self.last_name_len = @min(name.len, self.last_name.len);
        @memcpy(self.last_name[0..self.last_name_len], name[0..self.last_name_len]);
        self.last_trusted = trusted;
        self.running = true;
    }
    fn stop(ctx: *anyopaque, name: []const u8) bool {
        _ = name;
        const self: *Fake = @ptrCast(@alignCast(ctx));
        self.stops += 1;
        defer self.running = false;
        return self.running;
    }
    fn status(ctx: *anyopaque, allocator: std.mem.Allocator, name: []const u8) error{OutOfMemory}!api.LaneWorkerStatus {
        const self: *Fake = @ptrCast(@alignCast(ctx));
        if (!std.mem.eql(u8, name, self.lastName())) return .{};
        return .{ .state = if (self.running) .running else .stopped, .pid = 4242, .trusted = self.last_trusted, .last_tool = try allocator.dupe(u8, "spawn") };
    }
};

const Fixture = struct {
    tmp: testing.TmpDir,
    root: []u8,
    session: *Session,
    fake: Fake = .{},

    /// A git project with its first commit; null (the test skips) without git.
    fn init(self: *Fixture) !void {
        const allocator = testing.allocator;
        self.tmp = testing.tmpDir(.{});
        errdefer self.tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try self.tmp.dir.realPath(testing.io, &buffer);
        self.root = try std.fs.path.join(allocator, &.{ buffer[0..length], "proj" });
        errdefer allocator.free(self.root);
        try test_project.createWithGit(self.root, "empty", "proj");
        var runner: git_mod.Runner = .{ .io = testing.io, .root = self.root };
        if (!(runner.succeeds(allocator, &.{ "rev-parse", "--verify", "--quiet", "HEAD" }) catch false)) {
            std.debug.print("git not available in this environment; skipping\n", .{});
            return error.SkipZigTest;
        }
        self.session = try Session.open(allocator, testing.io, self.root);
        self.fake = .{};
        self.session.lanes = .{ .workers = self.fake.workers(), .now = 1765400000 };
    }

    fn deinit(self: *Fixture) void {
        self.session.deinit();
        testing.allocator.free(self.root);
        self.tmp.cleanup();
    }

    fn ops(self: *Fixture) api.Ops {
        return self.session.ops();
    }

    fn write(self: *Fixture, relative: []const u8, data: []const u8) !void {
        const path = try std.fs.path.join(testing.allocator, &.{ self.root, relative });
        defer testing.allocator.free(path);
        try std.Io.Dir.cwd().createDirPath(testing.io, std.fs.path.dirname(path).?);
        try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = path, .data = data });
    }

    /// A project file's bytes ("" when it is not there), in `arena`.
    fn read(self: *Fixture, arena: std.mem.Allocator, relative: []const u8) ![]const u8 {
        const path = try std.fs.path.join(arena, &.{ self.root, relative });
        return std.Io.Dir.cwd().readFileAlloc(testing.io, path, arena, .limited(1 << 20)) catch |err| switch (err) {
            error.FileNotFound => "",
            else => err,
        };
    }

    /// `git <args>` in the main copy; its trimmed stdout, in `arena`.
    fn git(self: *Fixture, arena: std.mem.Allocator, args: []const []const u8) ![]const u8 {
        var runner: git_mod.Runner = .{ .io = testing.io, .root = self.root };
        return runner.output(arena, args);
    }
};

test "lane_new puts the .gitignore line in once, as an edit: checkpoint of .gitignore alone; the person's unsaved work stays theirs" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // The person's own unsaved work: a file no checkpoint holds.
    try fixture.write("notes.txt", "mine\n");
    const status_before = try fixture.git(arena, &.{ "status", "--porcelain" });
    try expectEqualStrings("?? notes.txt", status_before);
    const head_before = try fixture.git(arena, &.{ "rev-parse", "HEAD" });

    const made = try fixture.ops().laneNew(testing.allocator, .{ .name = "one" });
    defer made.deinit();
    try expectEqualStrings("", made.refused);

    const ignore = try fixture.read(arena, ".gitignore");
    try expectEqual(@as(usize, 1), std.mem.count(u8, ignore, "\n/.claude/worktrees/\n"));
    // What the project's .gitignore held before is still there, first.
    try expect(std.mem.startsWith(u8, ignore, "# zigame engine cache"));
    // One engine checkpoint on top of the old HEAD, holding .gitignore alone.
    try expectEqualStrings(head_before, try fixture.git(arena, &.{ "rev-parse", "HEAD~1" }));
    try expectEqualStrings("edit: Kept lane copies out of the game (.gitignore)", try fixture.git(arena, &.{ "log", "-1", "--format=%s" }));
    try expectEqualStrings(".gitignore", try fixture.git(arena, &.{ "show", "--name-only", "--format=", "HEAD" }));
    // Nothing new is unsaved: no "Your changes" commit would be made before a turn.
    try expectEqualStrings(status_before, try fixture.git(arena, &.{ "status", "--porcelain" }));

    // A second lane adds nothing.
    const head_after = try fixture.git(arena, &.{ "rev-parse", "HEAD" });
    const two = try fixture.ops().laneNew(testing.allocator, .{ .name = "two" });
    defer two.deinit();
    try expectEqualStrings("", two.refused);
    try expectEqualStrings(head_after, try fixture.git(arena, &.{ "rev-parse", "HEAD" }));
    try expectEqual(@as(usize, 1), std.mem.count(u8, try fixture.read(arena, ".gitignore"), "/.claude/worktrees/"));
    try expectEqualStrings(status_before, try fixture.git(arena, &.{ "status", "--porcelain" }));
}

test "a .gitignore with the person's unsaved edits is left to them: the line waits for a clean one, and the exclude line keeps the lanes out meanwhile" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const theirs = try std.fmt.allocPrint(arena, "{s}*.tmp\n", .{try fixture.read(arena, ".gitignore")});
    try fixture.write(".gitignore", theirs);
    const head_before = try fixture.git(arena, &.{ "rev-parse", "HEAD" });

    const made = try fixture.ops().laneNew(testing.allocator, .{ .name = "wait" });
    defer made.deinit();
    try expectEqualStrings("", made.refused);
    try expectEqualStrings(theirs, try fixture.read(arena, ".gitignore"));
    try expectEqualStrings(head_before, try fixture.git(arena, &.{ "rev-parse", "HEAD" }));
    try expectEqualStrings("M .gitignore", try fixture.git(arena, &.{ "status", "--porcelain" }));

    // Saved by the person, the next lane puts the line in.
    _ = try fixture.git(arena, &.{ "commit", "-q", "-am", "edit: mine" });
    const next = try fixture.ops().laneNew(testing.allocator, .{ .name = "next" });
    defer next.deinit();
    const ignore = try fixture.read(arena, ".gitignore");
    try expect(std.mem.indexOf(u8, ignore, "*.tmp\n") != null);
    try expectEqual(@as(usize, 1), std.mem.count(u8, ignore, "/.claude/worktrees/"));
    try expectEqualStrings("", try fixture.git(arena, &.{ "status", "--porcelain" }));
}

test "a copy git cannot make commits nothing on the main copy: the .gitignore line waits for a lane that is made" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Where the copies go is a file, kept out of git: `git worktree add` fails.
    try fixture.write(".claude/worktrees", "not a folder");
    try fixture.write(".git/info/exclude", "/.claude/\n");
    const head_before = try fixture.git(arena, &.{ "rev-parse", "HEAD" });
    const ignore_before = try fixture.read(arena, ".gitignore");
    const status_before = try fixture.git(arena, &.{ "status", "--porcelain" });

    const failed = try fixture.ops().laneNew(testing.allocator, .{ .name = "nope" });
    defer failed.deinit();
    try expect(failed.refused.len > 0);
    try expectEqual(@as(u32, 0), fixture.fake.starts);
    // No commit, no .gitignore line, nothing new unsaved.
    try expectEqualStrings(head_before, try fixture.git(arena, &.{ "rev-parse", "HEAD" }));
    try expectEqualStrings(ignore_before, try fixture.read(arena, ".gitignore"));
    try expectEqualStrings(status_before, try fixture.git(arena, &.{ "status", "--porcelain" }));

    // Once a copy can be made, the line comes with it, as its own checkpoint.
    const path = try std.fs.path.join(arena, &.{ fixture.root, ".claude", "worktrees" });
    try std.Io.Dir.cwd().deleteFile(testing.io, path);
    const made = try fixture.ops().laneNew(testing.allocator, .{ .name = "yes" });
    defer made.deinit();
    try expectEqualStrings("", made.refused);
    try expectEqualStrings(head_before, try fixture.git(arena, &.{ "rev-parse", "HEAD~1" }));
    try expectEqualStrings("edit: Kept lane copies out of the game (.gitignore)", try fixture.git(arena, &.{ "log", "-1", "--format=%s" }));
    try expectEqualStrings(status_before, try fixture.git(arena, &.{ "status", "--porcelain" }));
}

test "a rollback to before the .gitignore line still leaves the lanes out of the main copy's checkpoints" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const first = try fixture.git(arena, &.{ "rev-parse", "HEAD" });
    const made = try fixture.ops().laneNew(testing.allocator, .{ .name = "stay" });
    defer made.deinit();
    try expectEqualStrings("", made.refused);
    try expect(std.mem.indexOf(u8, try fixture.read(arena, ".gitignore"), "/.claude/worktrees/") != null);

    // Back to the first commit, whose .gitignore has no such line.
    const back = try fixture.ops().rollback(testing.allocator, .{ .id = first });
    defer back.deinit();
    try expect(std.mem.indexOf(u8, try fixture.read(arena, ".gitignore"), "/.claude/worktrees/") == null);
    try expectEqualStrings("", try fixture.git(arena, &.{ "status", "--porcelain" }));

    try fixture.write("notes.txt", "after\n");
    const saved = try fixture.ops().checkpoint(testing.allocator, .{ .summary = "after the rollback", .kind = .direct_edit });
    defer testing.allocator.free(saved.commit);
    try expectEqualStrings("notes.txt", try fixture.git(arena, &.{ "show", "--name-only", "--format=", "HEAD" }));
}

test "lane_new makes the copy and starts its worker, trusted as the main copy is; asked again by agent id it keeps the lane" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    const made = try fixture.ops().laneNew(testing.allocator, .{ .agent_id = "f00d", .label = "Make the jump floatier" });
    defer made.deinit();
    try expectEqualStrings("", made.refused);
    try expect(!made.existed);
    const row = made.lane.?;
    try expectEqualStrings("make-the-jump-floatier", row.name);
    try expectEqualStrings(".claude/worktrees/make-the-jump-floatier", row.folder);
    try expectEqualStrings("lane/make-the-jump-floatier", row.branch);
    try expectEqualStrings("f00d", row.agent_id);
    try expectEqualStrings("Make the jump floatier", row.label);
    try expectEqual(@as(i64, 1765400000), row.created_at);
    try expectEqual(api.LaneWorkerState.running, row.worker.state);
    try expectEqual(@as(u32, 1), fixture.fake.starts);
    try expectEqualStrings("make-the-jump-floatier", fixture.fake.lastName());
    try expect(fixture.fake.last_trusted);

    const again = try fixture.ops().laneNew(testing.allocator, .{ .agent_id = "f00d" });
    defer again.deinit();
    try expect(again.existed);
    try expectEqualStrings("make-the-jump-floatier", again.lane.?.name);
    try expectEqual(@as(u32, 2), fixture.fake.starts);

    // Two lanes asked for by label only are two lanes.
    const one = try fixture.ops().laneNew(testing.allocator, .{ .label = "Boss" });
    defer one.deinit();
    const two = try fixture.ops().laneNew(testing.allocator, .{ .label = "Boss" });
    defer two.deinit();
    try expectEqualStrings("boss-2", two.lane.?.name);

    const list = try fixture.ops().laneLs(testing.allocator);
    defer list.deinit();
    try expect(list.served);
    try expectEqual(@as(usize, 3), list.lanes.len);
}

test "a lane is untrusted when the main copy is, or when the main copy's code changed since its checkpoint" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    try fixture.write(".claude/agents/helper.md", "---\nname: helper\n---\nnot in a checkpoint\n");
    const changed = try fixture.ops().laneNew(testing.allocator, .{ .name = "changed" });
    defer changed.deinit();
    try expectEqualStrings("", changed.refused);
    try expect(!fixture.fake.last_trusted);

    fixture.session.trusted = false;
    const untrusted = try fixture.ops().laneNew(testing.allocator, .{ .name = "changed" });
    defer untrusted.deinit();
    try expect(untrusted.existed);
    try expect(!fixture.fake.last_trusted);
}

test "lane_stop and lane_rm name the lanes there are; lane_rm keeps unsaved work unless forced, and keeps the branch as a fork" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    const made = try fixture.ops().laneNew(testing.allocator, .{ .name = "sky" });
    defer made.deinit();

    const unknown = try fixture.ops().laneStop(testing.allocator, "sea");
    defer unknown.deinit();
    try expectEqualStrings("no lane 'sea'; the lanes are: sky", unknown.refused);
    try expectEqual(@as(usize, 1), unknown.names.len);

    const stopped = try fixture.ops().laneStop(testing.allocator, "sky");
    defer stopped.deinit();
    try expectEqualStrings("", stopped.refused);
    try expectEqual(api.LaneWorkerState.stopped, stopped.lane.?.worker.state);

    try fixture.write(".claude/worktrees/sky/notes.txt", "unsaved\n");
    const kept = try fixture.ops().laneRm(testing.allocator, .{ .name = "sky" });
    defer kept.deinit();
    try std.testing.expectStringStartsWith(kept.refused, "lane 'sky' has 1 file(s) not in a checkpoint");
    try expectEqual(@as(u32, 1), kept.lane.?.unsaved);

    const removed = try fixture.ops().laneRm(testing.allocator, .{ .name = "sky", .force = true });
    defer removed.deinit();
    try expectEqualStrings("", removed.refused);
    try expectEqualStrings("fork/sky", removed.kept_as);
    try expectEqual(@as(u32, 2), fixture.fake.stops);

    const none = try fixture.ops().laneStop(testing.allocator, "sky");
    defer none.deinit();
    try expectEqualStrings("no lane 'sky': there are no lanes yet (lane_new makes one)", none.refused);
}

test "a host without workers makes and lists lanes and runs none" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    fixture.session.lanes.workers = null;

    const made = try fixture.ops().laneNew(testing.allocator, .{ .name = "quiet" });
    defer made.deinit();
    try expectEqualStrings("", made.refused);
    try expectEqual(api.LaneWorkerState.none, made.lane.?.worker.state);
    const list = try fixture.ops().laneLs(testing.allocator);
    defer list.deinit();
    try expect(!list.served);
    try expectEqual(@as(usize, 1), list.lanes.len);
    const stop = try fixture.ops().laneStop(testing.allocator, "quiet");
    defer stop.deinit();
    try expectEqualStrings(ops_mod.lane_ops.no_workers_sentence, stop.refused);
}

test "lane_new refuses a name with no letter or digit and starts nothing" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const bad = try fixture.ops().laneNew(testing.allocator, .{ .name = "../.." });
    defer bad.deinit();
    try expectEqualStrings("a lane's name needs a letter or a digit", bad.refused);
    try expectEqual(@as(u32, 0), fixture.fake.starts);
}

test "lane_rm keeps at most the person's limit of lane copies: the oldest go, the person's own fork stays, and the answer says which" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const settings_file = try std.fs.path.join(arena, &.{ fixture.root, "..", "config", "lanes.json" });
    try fixture.write("../config/lanes.json", "{\"max_kept\": 2}");
    fixture.session.lanes.settings_file = settings_file;
    const mine = try fixture.ops().fork(testing.allocator, .{ .name = "My own idea" });
    defer testing.allocator.free(mine);

    for ([_][]const u8{ "a", "b", "c" }, 0..) |name, index| {
        fixture.session.lanes.now = 1765400000 + @as(i64, @intCast(index));
        const made = try fixture.ops().laneNew(testing.allocator, .{ .name = name });
        defer made.deinit();
        const removed = try fixture.ops().laneRm(testing.allocator, .{ .name = name });
        defer removed.deinit();
        try expectEqualStrings("", removed.refused);
        try expectEqual(@as(u32, 2), removed.max_kept);
        if (index < 2) try expectEqual(@as(usize, 0), removed.pruned.len);
        if (index == 2) {
            try expectEqual(@as(usize, 1), removed.pruned.len);
            try expectEqualStrings("fork/a", removed.pruned[0]);
            try expectEqualStrings(
                "removed; its work is kept on the branch fork/c; past the limit of 2 kept lane copies, deleted the oldest: fork/a",
                try ops_mod.lane_ops.removedText(arena, removed),
            );
        }
    }
    const forks = try fixture.ops().listForks(testing.allocator);
    defer forks.deinit();
    var names: std.ArrayList(u8) = .empty;
    for (forks.items) |fork| try names.print(arena, "{s}{s} ", .{ fork.branch, if (fork.lane.len > 0) "(lane)" else "" });
    try expectEqualStrings("fork/b(lane) fork/c(lane) fork/my-own-idea ", try sortedWords(arena, names.items));
}

test "lane_rm with upload on sends the kept fork to the project's remote; a failed push keeps it and says why" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try fixture.write("../config/lanes.json", "{\"upload\": true}");
    fixture.session.lanes.settings_file = try std.fs.path.join(arena, &.{ fixture.root, "..", "config", "lanes.json" });

    // No remote: kept, and says so.
    (try fixture.ops().laneNew(testing.allocator, .{ .name = "lonely" })).deinit();
    const lonely = try fixture.ops().laneRm(testing.allocator, .{ .name = "lonely" });
    defer lonely.deinit();
    try expectEqualStrings("fork/lonely", lonely.kept_as);
    try expectEqualStrings("", lonely.uploaded_to);
    try expectEqualStrings("the project has no git remote to upload to", lonely.upload_failed);

    // A local remote (another scratch repository, by path): it arrives.
    const remote = try std.fs.path.join(arena, &.{ fixture.root, "..", "remote" });
    try test_project.createWithGit(remote, "empty", "remote");
    _ = try fixture.git(arena, &.{ "remote", "add", "origin", remote });
    (try fixture.ops().laneNew(testing.allocator, .{ .name = "sent" })).deinit();
    const sent = try fixture.ops().laneRm(testing.allocator, .{ .name = "sent" });
    defer sent.deinit();
    try expectEqualStrings("origin", sent.uploaded_to);
    try expectEqualStrings("removed; its work is kept on the branch fork/sent, uploaded to origin", try ops_mod.lane_ops.removedText(arena, sent));
    var remote_git: git_mod.Runner = .{ .io = testing.io, .root = remote };
    try expectEqualStrings(try fixture.git(arena, &.{ "rev-parse", "fork/sent" }), try remote_git.output(arena, &.{ "rev-parse", "refs/heads/fork/sent" }));

    // The remote gone: the push fails, the branch stays, the answer says why.
    _ = try fixture.git(arena, &.{ "remote", "set-url", "origin", try std.fs.path.join(arena, &.{ fixture.root, "..", "gone" }) });
    (try fixture.ops().laneNew(testing.allocator, .{ .name = "stranded" })).deinit();
    const stranded = try fixture.ops().laneRm(testing.allocator, .{ .name = "stranded" });
    defer stranded.deinit();
    try expectEqualStrings("fork/stranded", stranded.kept_as);
    try expectEqualStrings("", stranded.uploaded_to);
    try std.testing.expectStringStartsWith(stranded.upload_failed, "git push to origin failed: ");
    _ = try fixture.git(arena, &.{ "rev-parse", "--verify", "fork/stranded" });
}

/// `text`'s space-separated words, sorted, each followed by a space.
fn sortedWords(arena: std.mem.Allocator, text: []const u8) ![]const u8 {
    var words: std.ArrayList([]const u8) = .empty;
    var parts = std.mem.tokenizeScalar(u8, text, ' ');
    while (parts.next()) |word| try words.append(arena, word);
    std.mem.sort([]const u8, words.items, {}, struct {
        fn less(_: void, left: []const u8, right: []const u8) bool {
            return std.mem.order(u8, left, right) == .lt;
        }
    }.less);
    var out: std.ArrayList(u8) = .empty;
    for (words.items) |word| try out.print(arena, "{s} ", .{word});
    return out.items;
}

test "lane_keep reads and changes the person's kept-copies settings, refuses a limit out of range, and names the remote and the kept copies" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // A test build has no file of the person's: the defaults, and no change.
    const bare = try fixture.ops().laneKeep(testing.allocator, .{});
    defer bare.deinit();
    try expectEqual(@as(u32, 20), bare.max_kept);
    try expect(!bare.upload);
    try expectEqualStrings("", bare.file);
    const nowhere = try fixture.ops().laneKeep(testing.allocator, .{ .upload = true });
    defer nowhere.deinit();
    try expectEqualStrings("this host keeps no settings file for lanes, so they stay as they are", nowhere.refused);

    const file = try std.fs.path.join(arena, &.{ fixture.root, "..", "config", "lanes.json" });
    fixture.session.lanes.settings_file = file;
    const first = try fixture.ops().laneKeep(testing.allocator, .{});
    defer first.deinit();
    try expectEqualStrings(file, first.file);
    try expectEqualStrings("", first.remote);
    try expectEqual(@as(usize, 0), first.kept.len);

    const changed = try fixture.ops().laneKeep(testing.allocator, .{ .max_kept = 3, .upload = true });
    defer changed.deinit();
    try expectEqualStrings("", changed.refused);
    try expectEqual(@as(u32, 3), changed.max_kept);
    try expect(changed.upload);
    // Stored: a fresh read says the same.
    const again = try fixture.ops().laneKeep(testing.allocator, .{});
    defer again.deinit();
    try expectEqual(@as(u32, 3), again.max_kept);
    try expect(again.upload);

    // Another zigame changes the limit at the moment this one turns off the
    // upload: both stay.
    const Off = struct {
        ops: @TypeOf(fixture.ops()),

        pub fn run(self: @This(), _: std.Io) !void {
            (try self.ops.laneKeep(std.heap.page_allocator, .{ .upload = false })).deinit();
        }
    };
    try whole_file_testing.whileAnotherWrites(testing.io, file, "{\"version\":1,\"max_kept\":7,\"upload\":true}", Off{ .ops = fixture.ops() });
    const both = try fixture.ops().laneKeep(testing.allocator, .{});
    defer both.deinit();
    try expectEqual(@as(u32, 7), both.max_kept);
    try expect(!both.upload);
    (try fixture.ops().laneKeep(testing.allocator, .{ .max_kept = 3, .upload = true })).deinit();

    const too_many = try fixture.ops().laneKeep(testing.allocator, .{ .max_kept = 5000, .upload = false });
    defer too_many.deinit();
    try expectEqualStrings("the limit of kept lane copies is 0 to 1000", too_many.refused);
    try expectEqual(@as(u32, 3), too_many.max_kept);
    try expect(too_many.upload);

    _ = try fixture.git(arena, &.{ "remote", "add", "origin", "/nowhere/at/all" });
    (try fixture.ops().laneKeep(testing.allocator, .{ .upload = false })).deinit();
    (try fixture.ops().laneNew(testing.allocator, .{ .name = "sky" })).deinit();
    (try fixture.ops().laneRm(testing.allocator, .{ .name = "sky" })).deinit();
    const listed = try fixture.ops().laneKeep(testing.allocator, .{});
    defer listed.deinit();
    try expectEqualStrings("origin", listed.remote);
    try expectEqual(@as(usize, 1), listed.kept.len);
    try expectEqualStrings("fork/sky", listed.kept[0]);
}

test "lane_rm names a .env that is nowhere else, and says to move it out of the lane; forced, the lane goes" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // The first checkpoint since zigame tells git of it.
    try fixture.write("notes.txt", "mine\n");
    Session.freeCheckpointResult(testing.allocator, try fixture.ops().checkpoint(testing.allocator, .{ .summary = "notes" }));
    (try fixture.ops().laneNew(testing.allocator, .{ .name = "sky" })).deinit();
    const key = "API_KEY=made in the lane\n";
    try fixture.write(".claude/worktrees/sky/server/.env", key);
    // Caches count for nothing, and what is made to be shared is a file like any other.
    try fixture.write(".claude/worktrees/sky/.zigame/cooked/.env", "none\n");
    {
        const kept = try fixture.ops().laneRm(testing.allocator, .{ .name = "sky" });
        defer kept.deinit();
        try expectEqualStrings("lane 'sky' has server/.env, which no checkpoint takes: move it out of the lane first, or remove it anyway with force", kept.refused);
        try expectEqual(@as(u32, 1), kept.lane.?.unsaved);
    }
    try fixture.write(".claude/worktrees/sky/.env.sample", "API_KEY=\n");
    {
        const kept = try fixture.ops().laneRm(testing.allocator, .{ .name = "sky" });
        defer kept.deinit();
        try expectEqualStrings("lane 'sky' has server/.env, which no checkpoint takes: move it out of the lane first, save its 1 other file(s) not in a checkpoint, or remove it anyway with force", kept.refused);
    }
    try expectEqualStrings(key, try fixture.read(arena, ".claude/worktrees/sky/server/.env"));
    const forced = try fixture.ops().laneRm(testing.allocator, .{ .name = "sky", .force = true });
    defer forced.deinit();
    try expectEqualStrings("", forced.refused);
    try expectEqualStrings("fork/sky", forced.kept_as);
}

test "lane_rm removes no lane whose files git cannot tell, unless it is forced" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    (try fixture.ops().laneNew(testing.allocator, .{ .name = "sky" })).deinit();
    try fixture.write(".claude/worktrees/sky/notes.txt", "unsaved\n");
    try fixture.write(".git/worktrees/sky/index", "no index");
    const kept = try fixture.ops().laneRm(testing.allocator, .{ .name = "sky" });
    defer kept.deinit();
    try std.testing.expectStringStartsWith(kept.refused, "git could not say what in lane 'sky' is not in a checkpoint");
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    try expectEqualStrings("unsaved\n", try fixture.read(arena_state.allocator(), ".claude/worktrees/sky/notes.txt"));
    const forced = try fixture.ops().laneRm(testing.allocator, .{ .name = "sky", .force = true });
    defer forced.deinit();
    try expectEqualStrings("", forced.refused);
}
