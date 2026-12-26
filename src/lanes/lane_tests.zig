//! A lane's folder, branch, record and register (`lane.zig`), on scratch
//! repositories made by `Project.create` (git through `util/git_process.zig`).
const std = @import("std");
const test_project = @import("../project/test_project.zig");
const lane = @import("lane.zig");
const Project = @import("../project/project.zig").Project;
const git_mod = @import("../history/git.zig");

const testing = std.testing;
const expect = testing.expect;
const expectEqual = testing.expectEqual;
const expectEqualStrings = testing.expectEqualStrings;

/// A project in a temporary folder, with its first commit.
const Repo = struct {
    tmp: testing.TmpDir,
    root: []u8,
    arena: std.heap.ArenaAllocator,

    fn init(with_git: bool) !Repo {
        var tmp = testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(testing.io, &buffer);
        const root = try std.fs.path.join(testing.allocator, &.{ buffer[0..length], "proj" });
        errdefer testing.allocator.free(root);
        if (with_git) {
            try test_project.createWithGit(root, "empty", "proj");
        } else {
            var project = try Project.createWithOptions(testing.allocator, root, "empty", "proj", .{ .git = false });
            project.deinit();
        }
        return .{ .tmp = tmp, .root = root, .arena = .init(testing.allocator) };
    }

    fn deinit(self: *Repo) void {
        self.arena.deinit();
        testing.allocator.free(self.root);
        self.tmp.cleanup();
    }

    fn a(self: *Repo) std.mem.Allocator {
        return self.arena.allocator();
    }

    /// `git <args>` at `where` (the root unless given); its trimmed stdout.
    fn git(self: *Repo, where: ?[]const u8, args: []const []const u8) ![]const u8 {
        var runner: git_mod.Runner = .{ .io = testing.io, .root = where orelse self.root };
        return runner.output(self.a(), args);
    }

    fn exists(self: *Repo, relative: []const u8) bool {
        const path = std.fs.path.join(self.a(), &.{ self.root, relative }) catch return false;
        std.Io.Dir.accessAbsolute(testing.io, path, .{}) catch return false;
        return true;
    }
};

/// `error.SkipZigTest` unless git made the first commit here.
fn requireGit(repo: *Repo) !void {
    _ = repo.git(null, &.{ "rev-parse", "HEAD" }) catch {
        std.debug.print("git not available in this environment; skipping\n", .{});
        return error.SkipZigTest;
    };
}

test "lane_new makes a linked worktree under .claude/worktrees on lane/<name>, named from its task, from HEAD, with its record" {
    var repo = try Repo.init(true);
    defer repo.deinit();
    try requireGit(&repo);
    const head = try repo.git(null, &.{ "rev-parse", "HEAD" });

    const made = try lane.make(repo.a(), testing.io, repo.root, .{ .agent_id = "a1b2c3", .label = "Try a red sky", .now = 1765400000 });
    try expectEqualStrings("try-a-red-sky", made.name);
    try expectEqualStrings("lane/try-a-red-sky", made.branch);
    try expectEqualStrings(head, made.head);
    try expect(repo.exists(".claude/worktrees/try-a-red-sky/project.json"));
    try expect(repo.exists(".claude/worktrees/try-a-red-sky/.zigame/lane.json"));
    // Its own branch, checked out in its own folder.
    try expectEqualStrings("lane/try-a-red-sky", try repo.git(made.path, &.{ "rev-parse", "--abbrev-ref", "HEAD" }));
    // The main copy is untouched: same HEAD, same branch, nothing to commit
    // (the lane's folder is ignored through info/exclude, no tracked file).
    try expectEqualStrings(head, try repo.git(null, &.{ "rev-parse", "HEAD" }));
    try expectEqualStrings("", try repo.git(null, &.{ "status", "--porcelain" }));
    const record = lane.readRecord(repo.a(), testing.io, made.path);
    try expectEqualStrings("a1b2c3", record.agent_id);
    try expectEqualStrings("Try a red sky", record.label);
    try expectEqualStrings(head, record.base);
    try expectEqual(@as(i64, 1765400000), record.created_at);
}

test "what is unsaved in a lane: a .env wherever it is, a moved file once, and nothing else that git ignores" {
    var repo = try Repo.init(true);
    defer repo.deinit();
    try requireGit(&repo);
    const made = try lane.make(repo.a(), testing.io, repo.root, .{ .name = "sky" });
    const ignored = try std.fs.path.join(repo.a(), &.{ repo.root, ".git", "info", "exclude" });
    try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = ignored, .data = ".env\n.env.*\n/cache/\n*.log\n" });
    for ([_][]const u8{ ".env", "a \u{e9}/.env.local", "tools/.env/lib/site.py", "cache/.env", "run.log", "notes.txt" }) |file| {
        const path = try std.fs.path.join(repo.a(), &.{ made.path, file });
        try std.Io.Dir.cwd().createDirPath(testing.io, std.fs.path.dirname(path).?);
        try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = path, .data = "mine\n" });
    }
    _ = try repo.git(made.path, &.{ "mv", "project.json", "moved.json" });
    const found = try lane.unsaved(repo.a(), testing.io, made.path);
    try expectEqualStrings(".env|a \u{e9}/.env.local|tools/.env", try std.mem.join(repo.a(), "|", found.env));
    // Those, the notes and the file that was moved.
    try expectEqual(@as(usize, 5), found.count);
}

test "a lane's checkpoint moves only its own branch; the main copy's files and HEAD stay" {
    var repo = try Repo.init(true);
    defer repo.deinit();
    try requireGit(&repo);
    const head = try repo.git(null, &.{ "rev-parse", "HEAD" });
    const made = try lane.make(repo.a(), testing.io, repo.root, .{ .name = "red sky" });
    try expectEqualStrings("red-sky", made.name);

    const note = try std.fs.path.join(repo.a(), &.{ made.path, "scripts", "only_here.lua" });
    try std.Io.Dir.cwd().createDirPath(testing.io, std.fs.path.dirname(note).?);
    try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = note, .data = "-- lane only\n" });
    try expectEqual(@as(usize, 1), try lane.unsavedCount(repo.a(), testing.io, made.path));
    _ = try repo.git(made.path, &.{ "add", "-A" });
    _ = try repo.git(made.path, &.{ "-c", "user.name=t", "-c", "user.email=t@t", "commit", "-q", "-m", "agent: lane only" });
    try expectEqual(@as(usize, 0), try lane.unsavedCount(repo.a(), testing.io, made.path));

    try expectEqualStrings(head, try repo.git(null, &.{ "rev-parse", "HEAD" }));
    try expect(!repo.exists("scripts/only_here.lua"));
    try expect(!std.mem.eql(u8, head, try repo.git(null, &.{ "rev-parse", "lane/red-sky" })));
    try expectEqualStrings("", try repo.git(null, &.{ "status", "--porcelain" }));
}

test "a taken name gets -2, and the register lists only lanes, each with its record" {
    var repo = try Repo.init(true);
    defer repo.deinit();
    try requireGit(&repo);
    const first = try lane.make(repo.a(), testing.io, repo.root, .{ .label = "Boss fight" });
    const second = try lane.make(repo.a(), testing.io, repo.root, .{ .label = "Boss fight" });
    const plain = try lane.make(repo.a(), testing.io, repo.root, .{});
    try expectEqualStrings("boss-fight", first.name);
    try expectEqualStrings("boss-fight-2", second.name);
    try expectEqualStrings("lane", plain.name);
    // A worktree that is not a lane: another branch, another folder.
    const elsewhere = try std.fs.path.join(repo.a(), &.{ repo.root, "..", "elsewhere" });
    _ = try repo.git(null, &.{ "worktree", "add", "-q", "-b", "other", elsewhere });

    const lanes = try lane.list(repo.a(), testing.io, repo.root);
    try expectEqual(@as(usize, 3), lanes.len);
    var seen_second = false;
    for (lanes) |found| {
        try expect(!found.missing);
        try expect(std.mem.startsWith(u8, found.branch, "lane/"));
        if (std.mem.eql(u8, found.name, "boss-fight-2")) {
            seen_second = true;
            try expectEqualStrings("Boss fight", found.record.label);
        }
    }
    try expect(seen_second);
    try expect((try lane.find(repo.a(), testing.io, repo.root, "nope")) == null);
    try expect((try lane.find(repo.a(), testing.io, repo.root, "lane")) != null);
}

test "removing a lane keeps its work as fork/<name>, discard deletes it, unsaved work is refused unless forced" {
    var repo = try Repo.init(true);
    defer repo.deinit();
    try requireGit(&repo);
    const kept = try lane.make(repo.a(), testing.io, repo.root, .{ .name = "keep" });
    const gone = try lane.make(repo.a(), testing.io, repo.root, .{ .name = "gone" });

    const scratch = try std.fs.path.join(repo.a(), &.{ kept.path, "notes.txt" });
    try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = scratch, .data = "unsaved\n" });
    try testing.expectError(error.Unsaved, lane.remove(repo.a(), testing.io, repo.root, "keep", .{}));
    try expect(repo.exists(".claude/worktrees/keep/notes.txt"));

    const removed = try lane.remove(repo.a(), testing.io, repo.root, "keep", .{ .force = true });
    try expectEqualStrings("fork/keep", removed.kept_as.?);
    try expect(!repo.exists(".claude/worktrees/keep"));
    _ = try repo.git(null, &.{ "rev-parse", "--verify", "fork/keep" });

    const discarded = try lane.remove(repo.a(), testing.io, repo.root, "gone", .{ .discard = true });
    try expect(discarded.kept_as == null);
    var runner: git_mod.Runner = .{ .io = testing.io, .root = repo.root };
    try expect((try runner.probe(repo.a(), &.{ "rev-parse", "--verify", "--quiet", "refs/heads/lane/gone" })) == null);
    try expect(!repo.exists(".claude/worktrees/gone"));
    _ = gone;
    try expectEqual(@as(usize, 0), (try lane.list(repo.a(), testing.io, repo.root)).len);
    try testing.expectError(error.NotFound, lane.remove(repo.a(), testing.io, repo.root, "gone", .{}));
}

test "a project with no checkpoint yet has no lane to make" {
    var repo = try Repo.init(false);
    defer repo.deinit();
    var runner: git_mod.Runner = .{ .io = testing.io, .root = repo.root };
    const initialized = runner.succeeds(repo.a(), &.{ "init", "-q" }) catch return error.SkipZigTest;
    if (!initialized) return error.SkipZigTest;
    try testing.expectError(error.NoCheckpoint, lane.make(repo.a(), testing.io, repo.root, .{}));
    try expect(!repo.exists(".claude/worktrees"));
}

test "the exclude line is added once, after whatever the file held" {
    var repo = try Repo.init(true);
    defer repo.deinit();
    try requireGit(&repo);
    const exclude = try std.fs.path.join(repo.a(), &.{ repo.root, ".git", "info", "exclude" });
    try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = exclude, .data = "*.log" });
    try lane.ensureExcluded(repo.a(), testing.io, repo.root);
    try lane.ensureExcluded(repo.a(), testing.io, repo.root);
    const text = try std.Io.Dir.cwd().readFileAlloc(testing.io, exclude, repo.a(), .limited(1 << 16));
    try expect(std.mem.startsWith(u8, text, "*.log\n"));
    try expectEqual(@as(usize, 1), std.mem.count(u8, text, lane.exclude_line));
}

test "names: an agent id, a label, a name asked for; nothing usable is refused" {
    const allocator = testing.allocator;
    const by_agent = try lane.baseName(allocator, .{ .agent_id = "AbC_123" });
    defer allocator.free(by_agent);
    try expectEqualStrings("agent-abc-123", by_agent);
    // A subagent's lane is named from its task.
    const by_task = try lane.baseName(allocator, .{ .agent_id = "AbC_123", .label = "Make the fox pack" });
    defer allocator.free(by_task);
    try expectEqualStrings("make-the-fox-pack", by_task);
    // A task with no letter or digit zigame can name: the agent id.
    const unnamed = try lane.baseName(allocator, .{ .agent_id = "AbC_123", .label = "狐の群れ" });
    defer allocator.free(unnamed);
    try expectEqualStrings("agent-abc-123", unnamed);
    const by_label = try lane.baseName(allocator, .{ .label = "Make the jump floatier!" });
    defer allocator.free(by_label);
    try expectEqualStrings("make-the-jump-floatier", by_label);
    const fallback = try lane.baseName(allocator, .{ .label = "!!!" });
    defer allocator.free(fallback);
    try expectEqualStrings("lane", fallback);
    try testing.expectError(error.InvalidName, lane.baseName(allocator, .{ .name = "../.." }));
}

test "names from a task are short, lowercase and a legal ref: cut on a word, never mid-dash" {
    const allocator = testing.allocator;
    const cases = [_][2][]const u8{
        .{ "Paint the sky", "paint-the-sky" },
        .{ "Fox pack: variant A (smaller, faster)", "fox-pack-variant-a" },
        .{ "Build the whole snowy mountain level", "build-the-whole-snowy" },
        .{ "Supercalifragilisticexpialidocious level", "supercalifragilisticexpi" },
        .{ "  Ünïcode cafés -- Ok  ", "n-code-caf-s-ok" },
    };
    for (cases) |case| {
        const made = try lane.taskName(allocator, case[0]);
        defer allocator.free(made);
        try expectEqualStrings(case[1], made);
        try expect(made.len <= lane.task_name_max_len);
        try expect(@import("../history/slug.zig").isSlug(made));
    }
    try testing.expectError(error.InvalidName, lane.taskName(allocator, "!!!"));
}

test "a subagent's lane is found again by its agent id, whatever its name; two with one task get -2" {
    var repo = try Repo.init(true);
    defer repo.deinit();
    try requireGit(&repo);
    const fox = try lane.make(repo.a(), testing.io, repo.root, .{ .agent_id = "a1", .label = "Make the fox pack" });
    try expectEqualStrings("make-the-fox-pack", fox.name);
    const twin = try lane.make(repo.a(), testing.io, repo.root, .{ .agent_id = "a2", .label = "Make the fox pack" });
    try expectEqualStrings("make-the-fox-pack-2", twin.name);
    try expectEqualStrings("lane/make-the-fox-pack-2", twin.branch);
    try expectEqualStrings("make-the-fox-pack", (try lane.findAgent(repo.a(), testing.io, repo.root, "a1")).?.name);
    try expectEqualStrings("make-the-fox-pack-2", (try lane.findAgent(repo.a(), testing.io, repo.root, "a2")).?.name);
    try expectEqual(@as(?lane.Lane, null), try lane.findAgent(repo.a(), testing.io, repo.root, "a3"));
}

test "why no lane can be made: no checkpoint yet; none with a commit" {
    var repo = try Repo.init(false);
    defer repo.deinit();
    var runner: git_mod.Runner = .{ .io = testing.io, .root = repo.root };
    const initialized = runner.succeeds(repo.a(), &.{ "init", "-q" }) catch return error.SkipZigTest;
    if (!initialized) return error.SkipZigTest;
    try expect(std.mem.indexOf(u8, (try lane.whyNoLane(repo.a(), testing.io, repo.root)).?, "no checkpoint yet") != null);
    var with_commit = try Repo.init(true);
    defer with_commit.deinit();
    try requireGit(&with_commit);
    try expectEqual(@as(?[]const u8, null), try lane.whyNoLane(with_commit.a(), testing.io, with_commit.root));
}

test "the register's entries: only lane/* branches inside .claude/worktrees, either separator" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const found = (try lane.parseEntry(a, "worktree /p/.claude/worktrees/x\nHEAD 0123\nbranch refs/heads/lane/x")).?;
    try expectEqualStrings("x", found.name);
    try expectEqualStrings("lane/x", found.branch);
    try expect(!found.missing);
    try expect((try lane.parseEntry(a, "worktree C:/g/.claude/worktrees/y\r\nHEAD 1\r\nbranch refs/heads/lane/y\r\nprunable gitdir file points to non-existent location")).?.missing);
    try expect((try lane.parseEntry(a, "worktree /p\nHEAD 1\nbranch refs/heads/master")) == null);
    try expect((try lane.parseEntry(a, "worktree /elsewhere/x\nHEAD 1\nbranch refs/heads/lane/x")) == null);
    try expect((try lane.parseEntry(a, "worktree /p/.claude/worktrees/x\nHEAD 1\nbranch refs/heads/lane/y")) == null);
    try expect((try lane.parseEntry(a, "worktree /p/.claude/worktrees/x\nHEAD 1\ndetached")) == null);
    try expect((try lane.parseEntry(a, "worktree /p/.claude/worktrees/..\nHEAD 1\nbranch refs/heads/lane/..")) == null);
    try expect(lane.inLaneFolder("D:\\g\\.claude\\worktrees\\z\\", "z"));
    try expect(lane.isLanePath(".claude/worktrees/z/assets/a.png"));
    try expect(lane.isLanePath(".claude\\worktrees"));
    try expect(!lane.isLanePath(".claude/agents/a.md"));
    try expect(!lane.isLanePath("assets/.claude/worktrees"));
}

test "a lane's record is read as hostile: wrong types, huge text and junk are ignored" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const odd = lane.parseRecord(a, "{\"agent_id\":7,\"label\":[\"x\"],\"created_at\":\"soon\",\"base\":\"abc\"}");
    try expectEqualStrings("", odd.agent_id);
    try expectEqualStrings("", odd.label);
    try expectEqual(@as(i64, 0), odd.created_at);
    try expectEqualStrings("abc", odd.base);
    const long = try a.alloc(u8, 1000);
    @memset(long, 'x');
    const json = try std.fmt.allocPrint(a, "{{\"label\":\"{s}\"}}", .{long});
    try expectEqual(lane.max_text_len, lane.parseRecord(a, json).label.len);
    try expectEqualStrings("", lane.parseRecord(a, "not json").label);
    try expectEqualStrings("", lane.parseRecord(a, "[]").label);
    // A colour past the eight, or not a number, is none: the name's is worn.
    try expectEqual(@as(?u8, 3), lane.parseRecord(a, "{\"colour\":3}").colour);
    try expectEqual(@as(?u8, null), lane.parseRecord(a, "{\"colour\":8}").colour);
    try expectEqual(@as(?u8, null), lane.parseRecord(a, "{\"colour\":-1}").colour);
    try expectEqual(@as(?u8, null), lane.parseRecord(a, "{\"colour\":\"red\"}").colour);
}

test "lanes take the eight colours in the order they are made, keep theirs from the record, and a freed one goes to the next" {
    var repo = try Repo.init(true);
    defer repo.deinit();
    try requireGit(&repo);
    const a = repo.a();

    // Two names whose hashes once gave both lanes the same colour.
    try expectEqual(lane.nameColour("make-the-fox-pack"), lane.nameColour("paint-the-sky"));
    const fox = try lane.make(a, testing.io, repo.root, .{ .name = "make-the-fox-pack" });
    const sky = try lane.make(a, testing.io, repo.root, .{ .name = "paint-the-sky" });
    try expectEqual(@as(u8, 0), lane.colourOf(fox));
    try expectEqual(@as(u8, 1), lane.colourOf(sky));
    // Six more: the first eight all differ.
    for (2..lane.colour_count) |index| {
        const one = try lane.make(a, testing.io, repo.root, .{ .name = try std.fmt.allocPrint(a, "more-{d}", .{index}) });
        try expectEqual(@as(u8, @intCast(index)), lane.colourOf(one));
    }
    // Read back from each record, as after a restart.
    for (try lane.list(a, testing.io, repo.root)) |one| {
        if (std.mem.eql(u8, one.name, "paint-the-sky")) try expectEqual(@as(?u8, 1), one.record.colour);
    }
    // A ninth, with all eight taken, shares the first colour fewest have.
    const ninth = try lane.make(a, testing.io, repo.root, .{ .name = "ninth" });
    try expectEqual(@as(u8, 0), lane.colourOf(ninth));
    // One removed: its colour goes to the next lane made.
    _ = try lane.remove(a, testing.io, repo.root, "paint-the-sky", .{ .discard = true, .force = true });
    const next = try lane.make(a, testing.io, repo.root, .{ .name = "next" });
    try expectEqual(@as(u8, 1), lane.colourOf(next));
}

test "a lane is never part of the game: the web archive and the watcher pass over .claude/worktrees" {
    const watcher_mod = @import("../project/watcher.zig");
    const web_archive = @import("../package/web_archive.zig");
    var repo = try Repo.init(true);
    defer repo.deinit();
    try requireGit(&repo);
    // A watcher that scans only when told (watcher_tests.zig's `Sandbox.watch`).
    const watcher = try watcher_mod.Watcher.init(testing.allocator, testing.io, repo.root, .{ .interval_ms = 60 * 60 * 1000, .settle_ms = 60 * 60 * 1000 });
    defer watcher.deinit();
    watcher.scanOnce();
    watcher_mod.Watcher.freeChanges(testing.allocator, try watcher.drain(testing.allocator));

    const made = try lane.make(repo.a(), testing.io, repo.root, .{ .name = "sky", .now = 1765400000 });
    var folder = try std.Io.Dir.openDirAbsolute(testing.io, made.path, .{});
    defer folder.close(testing.io);
    try folder.createDirPath(testing.io, "assets");
    try folder.createDirPath(testing.io, "scenes");
    try folder.writeFile(testing.io, .{ .sub_path = "assets/lane_only.txt", .data = "only in the lane" });
    try folder.writeFile(testing.io, .{ .sub_path = "scenes/lane_only.json", .data = "{}" });

    watcher.scanOnce();
    const changes = try watcher.drain(testing.allocator);
    defer watcher_mod.Watcher.freeChanges(testing.allocator, changes);
    for (changes) |change| try expect(!std.mem.startsWith(u8, change.path, ".claude"));

    const out = try std.fs.path.join(repo.a(), &.{ repo.root, "..", "game.tar" });
    _ = try web_archive.write(.{ .allocator = testing.allocator, .io = testing.io, .project_dir = repo.root, .launch_json = "{\"zigame_launch\":1,\"project\":\"game\"}\n", .out_path = out, .rule = .{} });
    const archive = try std.Io.Dir.cwd().readFileAlloc(testing.io, out, repo.a(), .limited(64 * 1024 * 1024));
    try expect(std.mem.indexOf(u8, archive, "game/project.json") != null);
    try expect(std.mem.indexOf(u8, archive, "lane_only") == null);
    try expect(std.mem.indexOf(u8, archive, ".claude") == null);
}
