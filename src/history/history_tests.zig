//! History against real `git`, in throwaway repositories.
//!
//! Every test builds its own project (a `project.json`, a scene, a script) and
//! its own fake checkpoints, so nothing here can touch a real project — and
//! `History.open` would refuse it anyway. A machine without `git` skips.
const std = @import("std");

const history = @import("history.zig");
const ops_session = @import("../ops/ops.zig");
const git_process = @import("../util/git_process.zig");
const repo_template = @import("../util/repo_template.zig");

const History = history.History;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;
const expectError = std.testing.expectError;

/// A scene with one entity at the origin.
const scene_one = (
    \\{"zigame_scene":1,"entities":[
    \\{"id":0,"name":"Cube","parent":null,"components":{
    \\"Transform":{"position":[0,0,0],"rotation":[0,0,0,1],"scale":[1,1,1]}}}
    \\]}
);

/// The same scene with the cube moved and a lamp added.
const scene_two = (
    \\{"zigame_scene":1,"entities":[
    \\{"id":0,"name":"Cube","parent":null,"components":{
    \\"Transform":{"position":[1,2,3],"rotation":[0,0,0,1],"scale":[1,1,1]}}},
    \\{"id":1,"name":"Lamp","parent":null,"components":{
    \\"Transform":{"position":[0,4,0],"rotation":[0,0,0,1],"scale":[1,1,1]}}}
    \\]}
);

/// A throwaway project repository under the test temp directory.
const Repo = struct {
    tmp: std.testing.TmpDir,
    root: []u8,

    const Options = struct {
        /// The branch the repository starts on. Fixed on purpose: a CI runner's
        /// `init.defaultBranch` must not decide what the tests assert.
        branch: []const u8 = "master",
    };

    /// The repository on `master`, made once per test binary and laid down
    /// again after (`util/repo_template.zig`): five `git` processes saved a test.
    var master_template: repo_template.Template = .{};

    fn init(options: Options) !Repo {
        var repo = try empty();
        errdefer repo.deinit();
        if (std.mem.eql(u8, options.branch, "master")) {
            try master_template.layOrMake(std.testing.io, repo.root, &repo, makeMaster);
        } else {
            try repo.make(options.branch);
        }
        return repo;
    }

    /// An empty `proj` folder in a fresh temporary directory.
    fn empty() !Repo {
        const allocator = std.testing.allocator;
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(std.testing.io, &buffer);
        const root = try std.fs.path.join(allocator, &.{ buffer[0..length], "proj" });
        errdefer allocator.free(root);
        try std.Io.Dir.cwd().createDirPath(std.testing.io, root);
        return .{ .tmp = tmp, .root = root };
    }

    fn makeMaster(self: *Repo) anyerror!void {
        try self.make("master");
    }

    /// The project, `git init` on `branch`, and its first commit.
    fn make(self: *Repo, branch: []const u8) !void {
        const allocator = std.testing.allocator;
        try self.write("project.json",
            \\{"name":"proj","engine_version":"0.1.0","default_scene":"scenes/main.json"}
        );
        try self.write("scenes/main.json", scene_one);
        try self.write(".gitignore", ".zigame/\n");
        allocator.free(try self.git(&.{ "init", "-q" }));
        const head_ref = try std.fmt.allocPrint(allocator, "refs/heads/{s}", .{branch});
        defer allocator.free(head_ref);
        allocator.free(try self.git(&.{ "symbolic-ref", "HEAD", head_ref }));
        // Engine-made repositories pin this off so the tests can compare bytes
        // on Windows exactly as they do on Linux.
        allocator.free(try self.git(&.{ "config", "core.autocrlf", "false" }));
        try self.commit("zigame: new project from template empty");
    }

    fn deinit(self: *Repo) void {
        std.testing.allocator.free(self.root);
        self.tmp.cleanup();
    }

    /// `git <args>` in the repository, with the same identity fallback the
    /// engine uses so a runner with no `user.name` still works. Caller frees.
    fn git(self: *Repo, args: []const []const u8) ![]u8 {
        const allocator = std.testing.allocator;
        var argv: std.ArrayList([]const u8) = .empty;
        defer argv.deinit(allocator);
        try argv.appendSlice(allocator, &.{ "git", "-c", "user.name=zigame", "-c", "user.email=zigame@localhost" });
        try argv.appendSlice(allocator, args);
        const result = try git_process.run(allocator, std.testing.io, self.root, argv.items);
        defer allocator.free(result.stderr);
        errdefer allocator.free(result.stdout);
        if (!result.term.success()) return error.GitFailed;
        const trimmed = std.mem.trim(u8, result.stdout, " \t\r\n");
        std.mem.copyForwards(u8, result.stdout, trimmed);
        return allocator.realloc(result.stdout, trimmed.len);
    }

    fn commit(self: *Repo, subject: []const u8) !void {
        const added = try self.git(&.{ "add", "-A" });
        std.testing.allocator.free(added);
        const committed = try self.git(&.{ "commit", "-q", "-m", subject });
        std.testing.allocator.free(committed);
    }

    fn path(self: *Repo, relative: []const u8) ![]u8 {
        return std.fs.path.join(std.testing.allocator, &.{ self.root, relative });
    }

    fn write(self: *Repo, relative: []const u8, data: []const u8) !void {
        const absolute = try self.path(relative);
        defer std.testing.allocator.free(absolute);
        if (std.fs.path.dirname(absolute)) |parent| try std.Io.Dir.cwd().createDirPath(std.testing.io, parent);
        try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = absolute, .data = data });
    }

    /// Caller frees.
    fn read(self: *Repo, relative: []const u8) ![]u8 {
        const absolute = try self.path(relative);
        defer std.testing.allocator.free(absolute);
        return std.Io.Dir.cwd().readFileAlloc(std.testing.io, absolute, std.testing.allocator, .limited(1 << 20));
    }

    fn exists(self: *Repo, relative: []const u8) bool {
        const absolute = self.path(relative) catch return false;
        defer std.testing.allocator.free(absolute);
        std.Io.Dir.cwd().access(std.testing.io, absolute, .{}) catch return false;
        return true;
    }

    fn open(self: *Repo) !History {
        return History.open(std.testing.allocator, std.testing.io, self.root);
    }

    /// How many commits the current branch has.
    fn commitCount(self: *Repo) !u32 {
        const text = try self.git(&.{ "rev-list", "--count", "HEAD" });
        defer std.testing.allocator.free(text);
        return std.fmt.parseInt(u32, text, 10) catch 0;
    }

    fn isClean(self: *Repo) !bool {
        const text = try self.git(&.{ "status", "--porcelain", "--untracked-files=no" });
        defer std.testing.allocator.free(text);
        return text.len == 0;
    }
};

/// Skip the test when this machine has no `git` on `PATH`: looked up once per
/// test binary (`git_process.gitExecutable`), no process started.
fn requireGit() !void {
    _ = git_process.gitExecutable(std.testing.io) catch {
        std.debug.print("git not available in this environment; skipping\n", .{});
        return error.SkipZigTest;
    };
}

/// The four-checkpoint project the rollback tests share: a script arrives in
/// turn two, so rolling back past it is what deletes a file.
/// Rename a directory, retrying briefly while Windows still holds a handle on
/// it: a `git` process that has just exited, Defender or the indexer can keep
/// `.git` open for a few milliseconds and the move then answers AccessDenied
/// (seen as a flake under load, 2026-09-24; `ops/history_ops_tests.zig` has
/// the twin). The test is about the history's cache, not the file system's
/// timing, so the move waits out the handle (up to ~1 s).
fn renameRetrying(from: []const u8, to: []const u8) !void {
    var attempt: usize = 0;
    while (true) : (attempt += 1) {
        std.Io.Dir.renameAbsolute(from, to, std.testing.io) catch |err| switch (err) {
            error.AccessDenied, error.PermissionDenied, error.FileBusy => {
                if (attempt >= 40) return err;
                std.Io.sleep(std.testing.io, .fromMilliseconds(25), .awake) catch {};
                continue;
            },
            else => return err,
        };
        return;
    }
}

fn seeded() !Repo {
    var repo = try Repo.empty();
    errdefer repo.deinit();
    try seeded_template.layOrMake(std.testing.io, repo.root, &repo, seed);
    return repo;
}

/// `seeded`'s repository, made once per test binary and laid down again after
/// (`util/repo_template.zig`): eleven `git` processes saved a test.
var seeded_template: repo_template.Template = .{};

fn seed(repo: *Repo) anyerror!void {
    try repo.make("master");
    try repo.write("scripts/a.lua", "print('a')\n");
    try repo.commit("agent: add a script");
    try repo.write("scenes/main.json", scene_two);
    try repo.commit("agent: move the cube and add a lamp");
    try repo.write("scenes/main.json", scene_two ++ "\n");
    try repo.commit("edit: nudge the cube");
}

test "these tests' repositories start no git after the first: each is laid down again, the same commits" {
    try requireGit();
    var first = try seeded();
    defer first.deinit();
    var plain = try Repo.init(.{});
    defer plain.deinit();
    const before = git_process.spawnCount();
    var again = try seeded();
    defer again.deinit();
    var plain_again = try Repo.init(.{});
    defer plain_again.deinit();
    try expectEqual(before, git_process.spawnCount());
    try expectEqual(@as(u32, 4), try again.commitCount());
    try expectEqual(@as(u32, 1), try plain_again.commitCount());
    try expect(try again.isClean());
}

test "list classifies checkpoints by their subject prefix and captions them" {
    try requireGit();
    var repo = try seeded();
    defer repo.deinit();
    const undone = try repo.git(&.{ "revert", "--no-edit", "HEAD" });
    std.testing.allocator.free(undone);

    var subject = try repo.open();
    defer subject.deinit();
    const listed = try subject.list(std.testing.allocator, .{});
    defer listed.deinit();

    try expectEqual(@as(usize, 5), listed.checkpoints.len);
    try expectEqual(history.Kind.undo, listed.checkpoints[0].kind);
    try expectEqualStrings("nudge the cube", listed.checkpoints[0].caption);
    try expect(listed.checkpoints[0].is_head);
    try expectEqual(history.Kind.direct_edit, listed.checkpoints[1].kind);
    try expectEqualStrings("nudge the cube", listed.checkpoints[1].caption);
    try expectEqual(history.Kind.agent_turn, listed.checkpoints[2].kind);
    try expectEqual(history.Kind.agent_turn, listed.checkpoints[3].kind);
    try expectEqualStrings("add a script", listed.checkpoints[3].caption);
    try expectEqual(@as(u32, 1), listed.checkpoints[3].added);
    try expectEqualStrings("scripts/a.lua", listed.checkpoints[3].files[0].path);
    // The engine's own first commit has no prefix and is not a parse failure.
    try expectEqual(history.Kind.other, listed.checkpoints[4].kind);
    try expectEqualStrings("zigame: new project from template empty", listed.checkpoints[4].caption);
    // Nothing was rolled back, so the tree holds HEAD and nothing is greyed.
    try expectEqualStrings(listed.head, listed.effective_head);
    for (listed.checkpoints) |checkpoint| try expect(!checkpoint.newer_than_current);
}

test "the agent-turn prefix is the one the ops layer commits" {
    try expectEqualStrings(ops_session.Session.checkpoint_prefix, history.prefix.agent_turn);
}

test "a plan lists the script the target does not have as deleted" {
    try requireGit();
    var repo = try seeded();
    defer repo.deinit();
    const first = try repo.git(&.{ "rev-list", "--max-parents=0", "HEAD" });
    defer std.testing.allocator.free(first);

    var subject = try repo.open();
    defer subject.deinit();
    const plan = try subject.planRollback(std.testing.allocator, first);
    defer plan.deinit();

    try expectEqual(@as(usize, 1), plan.deleted.len);
    try expectEqualStrings("scripts/a.lua", plan.deleted[0]);
    try expectEqual(@as(usize, 1), plan.modified.len);
    try expectEqualStrings("scenes/main.json", plan.modified[0]);
    try expectEqual(@as(usize, 0), plan.restored.len);
    try expectEqual(@as(usize, 0), plan.dirty.len);
    try expect(plan.needsDeletedChoice());
    try expect(!plan.needsDirtyChoice());
    try expectEqualStrings("zigame: new project from template empty", plan.target_caption);
    // A plan changes nothing on disk.
    try expect(repo.exists("scripts/a.lua"));
    try expect(try repo.isClean());
}

test "rollback refuses until the caller has chosen what happens to the deleted files" {
    try requireGit();
    var repo = try seeded();
    defer repo.deinit();
    const first = try repo.git(&.{ "rev-list", "--max-parents=0", "HEAD" });
    defer std.testing.allocator.free(first);
    const before = try repo.commitCount();

    var subject = try repo.open();
    defer subject.deinit();
    try expectError(error.DeletedChoiceRequired, subject.rollback(std.testing.allocator, first, .{}));
    try expect(repo.exists("scripts/a.lua"));
    try expectEqual(before, try repo.commitCount());
}

test "rollback with keep-aside moves the file and the manifest lists it" {
    try requireGit();
    var repo = try seeded();
    defer repo.deinit();
    const first = try repo.git(&.{ "rev-list", "--max-parents=0", "HEAD" });
    defer std.testing.allocator.free(first);
    const before = try repo.commitCount();

    var subject = try repo.open();
    defer subject.deinit();
    const result = try subject.rollback(std.testing.allocator, first, .{ .deleted = .keep_aside });
    defer result.deinit();

    try expect(result.changed());
    try expect(!repo.exists("scripts/a.lua"));
    try expectEqual(before + 1, try repo.commitCount());
    try expect(try repo.isClean());
    const aside_id = result.aside orelse return error.NothingKeptAside;

    const kept = try std.fmt.allocPrint(std.testing.allocator, ".zigame/aside/{s}/files/scripts/a.lua", .{aside_id});
    defer std.testing.allocator.free(kept);
    const kept_text = try repo.read(kept);
    defer std.testing.allocator.free(kept_text);
    try expectEqualStrings("print('a')\n", kept_text);

    const sets = try subject.listAside(std.testing.allocator);
    defer sets.deinit();
    try expectEqual(@as(usize, 1), sets.items.len);
    try expectEqualStrings("rollback", sets.items[0].reason);
    try expectEqual(@as(usize, 1), sets.items[0].files.len);
    try expectEqualStrings("scripts/a.lua", sets.items[0].files[0].path);

    // And back again: a restore is its own commit, and the file returns.
    const restored = try subject.restoreAside(std.testing.allocator, aside_id);
    defer restored.deinit();
    try expectEqual(@as(usize, 1), restored.restored.len);
    try expect(repo.exists("scripts/a.lua"));
    try expectEqual(before + 2, try repo.commitCount());
    try expect(try repo.isClean());
    const empty = try subject.listAside(std.testing.allocator);
    defer empty.deinit();
    try expectEqual(@as(usize, 0), empty.items.len);
}

test "rollback with delete removes the file in exactly one new commit" {
    try requireGit();
    var repo = try seeded();
    defer repo.deinit();
    const first = try repo.git(&.{ "rev-list", "--max-parents=0", "HEAD" });
    defer std.testing.allocator.free(first);
    const before = try repo.commitCount();

    var subject = try repo.open();
    defer subject.deinit();
    const result = try subject.rollback(std.testing.allocator, first, .{ .deleted = .delete });
    defer result.deinit();

    try expect(!repo.exists("scripts/a.lua"));
    try expect(result.aside == null);
    try expectEqual(before + 1, try repo.commitCount());
    try expect(try repo.isClean());
    try expectEqual(@as(u32, 2), result.files_changed);

    // The rollback is a commit like any other, with the trailers that make the
    // way back findable, and the scene is the first commit's again.
    const scene = try repo.read("scenes/main.json");
    defer std.testing.allocator.free(scene);
    try expectEqualStrings(scene_one, scene);
    const body = try repo.git(&.{ "log", "-1", "--format=%B" });
    defer std.testing.allocator.free(body);
    try expect(std.mem.indexOf(u8, body, "Rollback-Of: ") != null);
    try expect(std.mem.indexOf(u8, body, "Was-Head: ") != null);

    const listed = try subject.list(std.testing.allocator, .{});
    defer listed.deinit();
    try expectEqual(history.Kind.rollback, listed.checkpoints[0].kind);
    try expectEqualStrings(first, listed.effective_head);
    // The three checkpoints that were rolled back past are greyed, and the
    // rollback commit itself is not.
    try expect(!listed.checkpoints[0].newer_than_current);
    try expect(listed.checkpoints[1].newer_than_current);
    try expect(listed.checkpoints[2].newer_than_current);
    try expect(listed.checkpoints[3].newer_than_current);
    try expect(!listed.checkpoints[4].newer_than_current);
}

test "return to latest restores the pre-rollback tree byte for byte" {
    try requireGit();
    var repo = try seeded();
    defer repo.deinit();
    const first = try repo.git(&.{ "rev-list", "--max-parents=0", "HEAD" });
    defer std.testing.allocator.free(first);
    const scene_before = try repo.read("scenes/main.json");
    defer std.testing.allocator.free(scene_before);
    const tree_before = try repo.git(&.{ "rev-parse", "HEAD^{tree}" });
    defer std.testing.allocator.free(tree_before);

    var subject = try repo.open();
    defer subject.deinit();
    const rolled = try subject.rollback(std.testing.allocator, first, .{ .deleted = .delete });
    rolled.deinit();
    try expect(!repo.exists("scripts/a.lua"));

    const returned = try subject.returnToLatest(std.testing.allocator, .{ .deleted = .delete });
    defer returned.deinit();
    try expect(returned.changed());
    try expect(repo.exists("scripts/a.lua"));
    const scene_after = try repo.read("scenes/main.json");
    defer std.testing.allocator.free(scene_after);
    try expectEqualStrings(scene_before, scene_after);
    const tree_after = try repo.git(&.{ "rev-parse", "HEAD^{tree}" });
    defer std.testing.allocator.free(tree_after);
    try expectEqualStrings(tree_before, tree_after);
    try expect(try repo.isClean());
}

test "return to latest refuses when HEAD is not a rollback" {
    try requireGit();
    var repo = try seeded();
    defer repo.deinit();
    var subject = try repo.open();
    defer subject.deinit();
    try expectError(error.AlreadyAtLatest, subject.returnToLatest(std.testing.allocator, .{}));
}

test "a version round-trips as a tag and a duplicate name is refused" {
    try requireGit();
    var repo = try seeded();
    defer repo.deinit();
    var subject = try repo.open();
    defer subject.deinit();
    const allocator = std.testing.allocator;

    const saved = try subject.saveVersion(allocator, "Before the boss fight!", null);
    defer allocator.free(saved);
    try expectEqualStrings("before-the-boss-fight", saved);
    try expectError(error.AlreadyExists, subject.saveVersion(allocator, "before the BOSS fight", null));

    const versions = try subject.listVersions(allocator);
    defer versions.deinit();
    try expectEqual(@as(usize, 1), versions.items.len);
    try expectEqualStrings("Before the boss fight!", versions.items[0].name);
    try expectEqualStrings("nudge the cube", versions.items[0].caption);

    // A tagged checkpoint keeps its own kind and carries the version as a badge.
    const listed = try subject.list(allocator, .{});
    defer listed.deinit();
    try expectEqual(@as(usize, 1), listed.checkpoints[0].versions.len);
    try expectEqualStrings("before-the-boss-fight", listed.checkpoints[0].versions[0]);
    try expectEqual(history.Kind.direct_edit, listed.checkpoints[0].kind);

    try subject.deleteVersion(allocator, "before-the-boss-fight");
    const gone = try subject.listVersions(allocator);
    defer gone.deinit();
    try expectEqual(@as(usize, 0), gone.items.len);
    try expectError(error.NotFound, subject.deleteVersion(allocator, "before-the-boss-fight"));
}

test "a fork switch with a dirty file is refused, then accepted with discard" {
    try requireGit();
    var repo = try seeded();
    defer repo.deinit();
    var subject = try repo.open();
    defer subject.deinit();
    const allocator = std.testing.allocator;

    const forked = try subject.fork(allocator, "Try it", null);
    defer allocator.free(forked);
    try expectEqualStrings("try-it", forked);
    try expectError(error.AlreadyExists, subject.fork(allocator, "try it", null));

    // The main line moves on, so the fork differs by one modified file.
    try repo.write("scenes/main.json", scene_one);
    try repo.commit("agent: put the cube back");
    // And the working tree has an uncommitted edit that the switch would lose.
    try repo.write("scripts/a.lua", "print('dirty')\n");

    const plan = try subject.planSwitch(allocator, "try-it");
    defer plan.deinit();
    try expectEqual(@as(usize, 1), plan.modified.len);
    try expectEqualStrings("scenes/main.json", plan.modified[0]);
    try expectEqual(@as(usize, 0), plan.deleted.len);
    try expectEqual(@as(usize, 1), plan.dirty.len);
    try expectEqualStrings("scripts/a.lua", plan.dirty[0]);
    try expect(plan.needsDirtyChoice());

    try expectError(error.DirtyChoiceRequired, subject.switchTo(allocator, "try-it", .{}));
    const branch_before = try repo.git(&.{ "symbolic-ref", "--short", "HEAD" });
    defer allocator.free(branch_before);
    try expectEqualStrings("master", branch_before);

    const switched = try subject.switchTo(allocator, "try it", .{ .dirty = .discard });
    defer switched.deinit();
    try expectEqualStrings("fork/try-it", switched.branch);
    const branch_after = try repo.git(&.{ "symbolic-ref", "--short", "HEAD" });
    defer allocator.free(branch_after);
    try expectEqualStrings("fork/try-it", branch_after);
    const script = try repo.read("scripts/a.lua");
    defer allocator.free(script);
    try expectEqualStrings("print('a')\n", script);
    try expect(try repo.isClean());

    const forks = try subject.listForks(allocator);
    defer forks.deinit();
    try expectEqual(@as(usize, 1), forks.items.len);
    try expectEqualStrings("Try it", forks.items[0].name);
    try expectEqualStrings("master", forks.main_line);
    try expect(forks.items[0].is_current);
    try expectEqual(@as(u32, 1), forks.items[0].behind);
    try expectEqual(@as(u32, 0), forks.items[0].ahead);
}

test "back from a fork: planSwitch and switchTo take the main line by its own name" {
    // The Phase 16 gate: "switch between the two". Switching TO a fork worked;
    // switching back did not — `switchTo` only knew `fork/<slug>`, so the main
    // line could not be named (`error.NotFound`) and "Keep both … you can
    // switch between them any time" was a promise no door kept.
    try requireGit();
    var repo = try seeded();
    defer repo.deinit();
    var subject = try repo.open();
    defer subject.deinit();
    const allocator = std.testing.allocator;

    const forked = try subject.fork(allocator, "try it", null);
    defer allocator.free(forked);
    const switched = try subject.switchTo(allocator, "try-it", .{});
    switched.deinit();
    // The fork gets a script of its own.
    try repo.write("scripts/b.lua", "print('b')\n");
    try repo.commit("agent: the fork's own turn");

    // Back: the plan names the file the main line does not have…
    const plan = try subject.planSwitch(allocator, "master");
    defer plan.deinit();
    try expectEqual(@as(usize, 1), plan.deleted.len);
    try expectEqualStrings("scripts/b.lua", plan.deleted[0]);
    try expectError(error.DeletedChoiceRequired, subject.switchTo(allocator, "master", .{}));
    // …and with the choice made, the tree is the main line's again.
    const back = try subject.switchTo(allocator, "master", .{ .deleted = .keep_aside });
    defer back.deinit();
    try expectEqualStrings("master", back.branch);
    try expect(back.aside != null);
    const branch = try repo.git(&.{ "symbolic-ref", "--short", "HEAD" });
    defer allocator.free(branch);
    try expectEqualStrings("master", branch);
    try expect(!repo.exists("scripts/b.lua"));
    try expect(try repo.isClean());
    // Neither line changed on the way.
    const forks = try subject.listForks(allocator);
    defer forks.deinit();
    try expectEqual(@as(usize, 1), forks.items.len);
    try expect(!forks.items[0].is_current);
    try expectEqual(@as(u32, 1), forks.items[0].ahead);

    // A fork that happens to be called like the main line is still the fork:
    // `fork/<name>` wins, the main line is only ever its branch name.
    const same = try subject.fork(allocator, "master", null);
    defer allocator.free(same);
    const onto_fork = try subject.switchTo(allocator, "master", .{});
    defer onto_fork.deinit();
    try expectEqualStrings("fork/master", onto_fork.branch);
}

test "a project that has never forked lists no forks, and does not fail" {
    try requireGit();
    var repo = try Repo.init(.{});
    defer repo.deinit();
    var subject = try repo.open();
    defer subject.deinit();

    // `git config --get-regexp "^branch."` exits 1 here: there is no `branch.*`
    // setting at all until something forks. Reading it strictly made the FIRST
    // open of the Forks tab in every project report `GitFailed`.
    const forks = try subject.listForks(std.testing.allocator);
    defer forks.deinit();
    try expectEqual(@as(usize, 0), forks.items.len);
    try expectEqualStrings("master", forks.main_line);
}

test "make main line promotes the fork and keeps the old main line as a fork" {
    try requireGit();
    var repo = try seeded();
    defer repo.deinit();
    var subject = try repo.open();
    defer subject.deinit();
    const allocator = std.testing.allocator;

    const forked = try subject.fork(allocator, "boss fight", null);
    defer allocator.free(forked);
    try repo.write("scenes/main.json", scene_one);
    try repo.commit("agent: the old main line moved on");
    const old_main_tip = try repo.git(&.{ "rev-parse", "HEAD" });
    defer allocator.free(old_main_tip);

    // Promoting needs the fork checked out: no silent file changes.
    try expectError(error.NotOnFork, subject.makeMainLine(allocator, "boss-fight"));

    const switched = try subject.switchTo(allocator, "boss-fight", .{});
    switched.deinit();
    try repo.write("scripts/b.lua", "print('b')\n");
    try repo.commit("agent: the fork got its own turn");
    const fork_tip = try repo.git(&.{ "rev-parse", "HEAD" });
    defer allocator.free(fork_tip);

    const promoted = try subject.makeMainLine(allocator, "boss-fight");
    defer promoted.deinit();
    try expectEqualStrings("master", promoted.main_line);
    try expectEqualStrings(fork_tip, promoted.tip);
    try expectEqualStrings(old_main_tip, promoted.kept_tip);

    const branch = try repo.git(&.{ "symbolic-ref", "--short", "HEAD" });
    defer allocator.free(branch);
    try expectEqualStrings("master", branch);
    const tip_now = try repo.git(&.{ "rev-parse", "master" });
    defer allocator.free(tip_now);
    try expectEqualStrings(fork_tip, tip_now);

    // Nothing is lost: the old main line is reachable as a fork.
    const kept = try repo.git(&.{ "rev-parse", promoted.kept_as });
    defer allocator.free(kept);
    try expectEqualStrings(old_main_tip, kept);
    const forks = try subject.listForks(allocator);
    defer forks.deinit();
    try expectEqual(@as(usize, 1), forks.items.len);
    try expect(std.mem.startsWith(u8, forks.items[0].name, "previous main line:"));
    try expect(try repo.isClean());

    // "Keep both" is the state, not a mutation.
    const both = try subject.keepBoth(allocator, forks.items[0].slug);
    defer both.deinit();
    try expectEqualStrings("master", both.main_line);
    try expectEqualStrings(fork_tip, both.main_tip);
    try expectEqualStrings(old_main_tip, both.fork_tip);
}

test "the main line is read from the repository, not assumed" {
    try requireGit();
    var repo = try Repo.init(.{ .branch = "main" });
    defer repo.deinit();
    var subject = try repo.open();
    defer subject.deinit();
    const listed = try subject.list(std.testing.allocator, .{});
    defer listed.deinit();
    try expectEqualStrings("main", listed.main_line);
    try expectEqualStrings("main", listed.branch);
}

test "compare reports an added entity and a changed Transform position" {
    try requireGit();
    var repo = try Repo.init(.{});
    defer repo.deinit();
    try repo.write("scripts/a.lua", "print('a')\n");
    try repo.commit("agent: add a script");
    try repo.write("scenes/main.json", scene_two);
    try repo.commit("agent: move the cube and add a lamp");

    var subject = try repo.open();
    defer subject.deinit();
    const comparison = try subject.compare(std.testing.allocator, "HEAD~1", "HEAD", .{});
    defer comparison.deinit();

    try expectEqual(@as(usize, 1), comparison.files.len);
    try expectEqualStrings("scenes/main.json", comparison.files[0].path);
    try expectEqual(history.FileDiff.Change.modified, comparison.files[0].change);
    try expect(comparison.files[0].size_a > 0);
    try expect(comparison.files[0].size_b > comparison.files[0].size_a);

    try expectEqual(@as(usize, 1), comparison.scenes.len);
    const scene = comparison.scenes[0];
    try expect(scene.note == null);
    try expectEqual(@as(usize, 1), scene.added.len);
    try expectEqualStrings("Lamp", scene.added[0].name);
    try expectEqual(@as(usize, 0), scene.removed.len);
    try expectEqual(@as(usize, 1), scene.changed.len);
    try expectEqualStrings("Cube", scene.changed[0].name);
    try expectEqual(@as(usize, 1), scene.changed[0].fields.len);
    const change = scene.changed[0].fields[0];
    try expectEqualStrings("Transform", change.component);
    try expectEqualStrings("position", change.field);
    try expectEqualStrings("[0, 0, 0]", change.old.?);
    try expectEqualStrings("[1, 2, 3]", change.new.?);
}

test "a summary-only compare answers the same changes in half the git processes" {
    // The checkpoint card's "what changed" line is a compare of one commit with
    // the one before it. It needs the files and the scene diff, not the sizes
    // or the captions — and every `git` process costs ~30 ms on Windows before
    // it does anything.
    try requireGit();
    const change_summary = @import("change_summary.zig");
    var repo = try Repo.init(.{});
    defer repo.deinit();
    try repo.write("scripts/a.lua", "print('a')\n");
    try repo.write("scenes/main.json", scene_two);
    try repo.commit("agent: move the cube, add a lamp and a script");
    const head = try repo.git(&.{ "rev-parse", "HEAD" });
    defer std.testing.allocator.free(head);
    const parent = try repo.git(&.{ "rev-parse", "HEAD~1" });
    defer std.testing.allocator.free(parent);

    var subject = try repo.open();
    defer subject.deinit();
    const before_full = git_process.spawnCount();
    const full = try subject.compare(std.testing.allocator, parent, head, .{});
    defer full.deinit();
    const full_processes = git_process.spawnCount() - before_full;

    const before_brief = git_process.spawnCount();
    const brief = try subject.compare(std.testing.allocator, parent, head, .{ .summary_only = true });
    defer brief.deinit();
    const brief_processes = git_process.spawnCount() - before_brief;

    // The diff and one `show` per side of the one scene: three, where the full
    // answer also resolves both sides, lists both trees and reads both subjects.
    try expectEqual(@as(usize, 3), brief_processes);
    try expect(full_processes >= 2 * brief_processes);
    try expectEqual(full.files.len, brief.files.len);
    for (full.files, brief.files) |left, right| {
        try expectEqualStrings(left.path, right.path);
        try expectEqual(left.change, right.change);
        try expectEqual(@as(u64, 0), right.size_b);
    }
    try expectEqualStrings("", brief.b_caption);

    // …and it reads as the card will say it.
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const summary = try change_summary.fromComparison(arena.allocator(), brief);
    try expectEqualStrings("Added Lamp · changed Cube's Transform · new script a.lua", summary.headline);
    try expectEqual(@as(usize, 3), summary.count());

    // A side that is not a full sha is still resolved, and a bad one refused.
    const by_name = try subject.compare(std.testing.allocator, "HEAD~1", "HEAD", .{ .summary_only = true });
    defer by_name.deinit();
    try expectEqualStrings(head, by_name.b);
    try expectError(error.NotFound, subject.compare(std.testing.allocator, "no-such-revision", "HEAD", .{ .summary_only = true }));
}

test "every operation refuses a directory that is not a project repository" {
    try requireGit();
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const length = try tmp.dir.realPath(std.testing.io, &buffer);
    const bare = buffer[0..length];

    // No project.json at all — this is the rule that keeps history off the
    // engine's own checkout.
    try expectError(error.NotAProject, History.open(allocator, std.testing.io, bare));
    try expectError(error.NotAProject, History.assertProjectRepo(allocator, std.testing.io, bare));
    try expectError(error.NotAProject, History.open(allocator, std.testing.io, "definitely/not/here"));

    // A project.json but no repository.
    const loose = try std.fs.path.join(allocator, &.{ bare, "loose" });
    defer allocator.free(loose);
    try std.Io.Dir.cwd().createDirPath(std.testing.io, loose);
    const manifest = try std.fs.path.join(allocator, &.{ loose, "project.json" });
    defer allocator.free(manifest);
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = manifest, .data = "{}" });
    try expectError(error.NotARepository, History.open(allocator, std.testing.io, loose));

    // A project nested inside somebody else's repository is refused too: its
    // git root is not its own, and a rollback there would rewrite the wrong tree.
    var repo = try Repo.init(.{});
    defer repo.deinit();
    try repo.write("inner/project.json", "{}");
    const inner = try repo.path("inner");
    defer allocator.free(inner);
    try expectError(error.NotARepository, History.open(allocator, std.testing.io, inner));
}

test "every operation refuses a detached HEAD" {
    try requireGit();
    var repo = try seeded();
    defer repo.deinit();
    var subject = try repo.open();
    defer subject.deinit();
    const allocator = std.testing.allocator;
    const detached = try repo.git(&.{ "checkout", "-q", "--detach", "HEAD" });
    allocator.free(detached);

    try expectError(error.DetachedHead, subject.list(allocator, .{}));
    try expectError(error.DetachedHead, subject.planRollback(allocator, "HEAD"));
    try expectError(error.DetachedHead, subject.rollback(allocator, "HEAD", .{}));
    try expectError(error.DetachedHead, subject.returnToLatest(allocator, .{}));
    try expectError(error.DetachedHead, subject.saveVersion(allocator, "x", null));
    try expectError(error.DetachedHead, subject.listVersions(allocator));
    try expectError(error.DetachedHead, subject.deleteVersion(allocator, "x"));
    try expectError(error.DetachedHead, subject.fork(allocator, "x", null));
    try expectError(error.DetachedHead, subject.listForks(allocator));
    try expectError(error.DetachedHead, subject.planSwitch(allocator, "x"));
    try expectError(error.DetachedHead, subject.switchTo(allocator, "x", .{}));
    try expectError(error.DetachedHead, subject.makeMainLine(allocator, "x"));
    try expectError(error.DetachedHead, subject.keepBoth(allocator, "x"));
    try expectError(error.DetachedHead, subject.compare(allocator, "HEAD", "HEAD", .{}));
    try expectError(error.DetachedHead, subject.listAside(allocator));
    try expectError(error.DetachedHead, subject.restoreAside(allocator, "x"));
}

test "an unfinished git operation stops everything" {
    try requireGit();
    var repo = try seeded();
    defer repo.deinit();
    var subject = try repo.open();
    defer subject.deinit();
    try repo.write(".git/MERGE_HEAD", "0000000000000000000000000000000000000000\n");
    try expectError(error.OperationInProgress, subject.list(std.testing.allocator, .{}));
}

test "slug rules produce a git-legal ref component" {
    const allocator = std.testing.allocator;
    const made = try history.slug.make(allocator, "  Before the BOSS fight!! (v2) ");
    defer allocator.free(made);
    try expectEqualStrings("before-the-boss-fight-v2", made);
    try expect(history.slug.isSlug(made));
    try expect(!history.slug.isSlug("Not A Slug"));
    try expect(!history.slug.isSlug("-leading"));
    try expect(!history.slug.isSlug("double--dash"));
    try expectError(error.InvalidName, history.slug.make(allocator, "!!!"));

    // Zig master removed the `**` repetition operator; `@splat` is the spelling.
    const wordy: [200]u8 = @splat('x');
    const long = try history.slug.make(allocator, &wordy);
    defer allocator.free(long);
    try expect(long.len <= history.slug.max_len);
}

test "captions and classification survive a subject with no prefix" {
    try expectEqual(history.Kind.other, history.classify("hand made", &.{}, &.{}));
    try expectEqualStrings("hand made", history.captionOf("hand made"));
    try expectEqual(history.Kind.version, history.classify("hand made", &.{"v1"}, &.{}));
    try expectEqual(history.Kind.fork_point, history.classify("hand made", &.{}, &.{"try-it"}));
    try expectEqualStrings("add a script", history.captionOf("Revert \"agent: add a script\""));
    try expectEqualStrings("to abc1234 - add a script", history.captionOf("rollback: to abc1234 - add a script"));
}

// ─── The undo/redo stack, read off subjects alone ──────────────────
//
// `undoTarget` / `redoTarget` are pure, so the whole stack contract is testable
// without git: build the run of subjects a session WOULD have and ask where the
// two keys point. `undo_redo_tests.zig` then proves the same shape against real
// commits.

/// `git revert --no-edit` of a commit with this subject.
fn reverted(comptime subject: []const u8) []const u8 {
    return "Revert \"" ++ subject ++ "\"";
}

/// What git >= 2.36 writes when the revert reverts a revert.
fn reapplied(comptime subject: []const u8) []const u8 {
    return "Reapply \"" ++ subject ++ "\"";
}

const first_commit = "zigame: new project from template sandbox3d";

test "a subject reads as applies, reverts or neither, through both revert spellings" {
    try expectEqual(history.Direction.applies, history.read("agent: add a crate").direction);
    try expectEqual(history.Direction.applies, history.read("edit: Moved Cube by (1, 0, 0)").direction);
    try expectEqual(history.Direction.reverts, history.read(reverted("edit: Moved Cube")).direction);
    // git >= 2.36 writes `Reapply "..."`; older gits nest the wrappers. Both are
    // a redo, so both apply.
    try expectEqual(history.Direction.applies, history.read(reapplied("edit: Moved Cube")).direction);
    try expectEqual(history.Direction.applies, history.read(reverted(reverted("edit: Moved Cube"))).direction);
    // Undoing a redo is an undo again, in either spelling.
    try expectEqual(history.Direction.reverts, history.read(reverted(reapplied("edit: Moved Cube"))).direction);

    // Wrappers are what end a redo run, so they are counted.
    try expectEqual(@as(usize, 0), history.read("edit: Moved Cube").wrappers);
    try expectEqual(@as(usize, 1), history.read(reverted("edit: Moved Cube")).wrappers);
    try expectEqual(@as(usize, 2), history.read(reverted(reverted("edit: Moved Cube"))).wrappers);

    // Nothing else is a stack entry, wrapped or not.
    try expectEqual(history.Direction.not_a_checkpoint, history.read(first_commit).direction);
    try expectEqual(history.Direction.not_a_checkpoint, history.read("rollback: to abc1234 - add a crate").direction);
    try expectEqual(history.Direction.not_a_checkpoint, history.read(reverted("rollback: to abc1234 - x")).direction);
    try expectEqualStrings("edit: Moved Cube", history.read(reverted("edit: Moved Cube")).inner);
}

test "an upgrade taken is a checkpoint: Undo takes it back, and it lists as an upgrade captioned with its versions" {
    try expectEqualStrings("upgrade: ", history.prefix.upgrade);
    try expectEqual(history.Direction.applies, history.read("upgrade: 1.0.0 → 1.2.0").direction);
    try expectEqual(history.Direction.reverts, history.read(reverted("upgrade: 1.0.0 → 1.2.0")).direction);
    try expectEqual(history.Kind.upgrade, history.classify("upgrade: 1.0.0 → 1.2.0", &.{}, &.{}));
    try expectEqualStrings("1.0.0 → 1.2.0", history.captionOf("upgrade: 1.0.0 → 1.2.0"));
    var subjects = [_][]const u8{ "upgrade: 1.0.0 → 1.2.0", "edit: A", first_commit };
    try expectEqual(@as(?usize, 0), history.undoTarget(&subjects));
}

test "undo walks back over its own reverts, so Ctrl+Z repeats" {
    // Three checkpoints, nothing undone: Undo takes the newest.
    var subjects = [_][]const u8{ "edit: C", "edit: B", "edit: A", first_commit };
    try expectEqual(@as(?usize, 0), history.undoTarget(&subjects));

    // After one undo HEAD is a revert — the state that used to report
    // "nothing to undo". The next Undo takes B, not C again.
    var once = [_][]const u8{ reverted("edit: C"), "edit: C", "edit: B", "edit: A", first_commit };
    try expectEqual(@as(?usize, 2), history.undoTarget(&once));

    // And again: A.
    var twice = [_][]const u8{ reverted("edit: B"), reverted("edit: C"), "edit: C", "edit: B", "edit: A", first_commit };
    try expectEqual(@as(?usize, 4), history.undoTarget(&twice));

    // Everything undone: the walk reaches the first commit and stops.
    var thrice = [_][]const u8{
        reverted("edit: A"), reverted("edit: B"), reverted("edit: C"),
        "edit: C",           "edit: B",           "edit: A",
        first_commit,
    };
    try expectEqual(@as(?usize, null), history.undoTarget(&thrice));
}

test "redo walks the run of undos at HEAD, and a new checkpoint ends it" {
    // Nothing undone: nothing to redo.
    var clean = [_][]const u8{ "edit: C", "edit: B", "edit: A", first_commit };
    try expectEqual(@as(?usize, null), history.redoTarget(&clean));

    // Three undos: Redo puts back the most recent one first (the newest undo
    // commit, which is HEAD).
    var undone = [_][]const u8{
        reverted("edit: A"), reverted("edit: B"), reverted("edit: C"),
        "edit: C",           "edit: B",           "edit: A",
        first_commit,
    };
    try expectEqual(@as(?usize, 0), history.redoTarget(&undone));

    // After the first redo the next one is the undo below it.
    var once = [_][]const u8{
        reapplied("edit: A"), reverted("edit: A"), reverted("edit: B"),
        reverted("edit: C"),  "edit: C",           "edit: B",
        "edit: A",            first_commit,
    };
    try expectEqual(@as(?usize, 2), history.redoTarget(&once));

    // A NEW checkpoint after the undos throws the redo stack away, exactly as
    // any editor does — while Undo still points at that new checkpoint.
    var edited = [_][]const u8{ "edit: D", reverted("edit: C"), "edit: C", "edit: B", "edit: A", first_commit };
    try expectEqual(@as(?usize, null), history.redoTarget(&edited));
    try expectEqual(@as(?usize, 0), history.undoTarget(&edited));
}

test "a rollback ends both runs: it replaced the tree, and a reverse patch would not apply" {
    var rolled = [_][]const u8{ "rollback: to abc1234 - add a crate", "edit: B", "edit: A", first_commit };
    try expectEqual(@as(?usize, null), history.undoTarget(&rolled));
    try expectEqual(@as(?usize, null), history.redoTarget(&rolled));

    // A checkpoint made after the rollback is undoable again, and the walk
    // stops at the rollback below it.
    var after = [_][]const u8{ "edit: C", "rollback: to abc1234 - x", "edit: B", "edit: A", first_commit };
    try expectEqual(@as(?usize, 0), history.undoTarget(&after));
    var after_undo = [_][]const u8{ reverted("edit: C"), "edit: C", "rollback: to abc1234 - x", "edit: B", first_commit };
    try expectEqual(@as(?usize, null), history.undoTarget(&after_undo));
    try expectEqual(@as(?usize, 0), history.redoTarget(&after_undo));

    // `stackOf` is just the two together.
    const both = history.stackOf(&after_undo);
    try expectEqual(@as(?usize, null), both.undo);
    try expectEqual(@as(?usize, 0), both.redo);
}

test "a copy kept before a removal is no step of the stack, and the agent's own goes back with its turn" {
    const shop = "agent: Kept ui/shop.json before removing it";
    const theirs = "edit: Kept assets/mine.png before removing it";
    const old = "agent: Kept ui/old.json before removing it";
    const turns = [_][]const u8{ "agent: two", shop, theirs, "agent: Kept assets/try.png before removing it", "agent: one", old, first_commit };
    try expectEqual(@as(?usize, 0), history.undoTarget(&turns));
    try expectIndices(&.{ 1, 3 }, try history.keptUnder(std.testing.allocator, &turns, 0));
    try expectIndices(&.{}, try history.keptOver(std.testing.allocator, &turns, 0));

    // One Undo later the next step is the turn before, with its own copy, and
    // Redo is what it was.
    const once = [_][]const u8{reverted("agent: two")} ++ turns;
    try expectEqual(@as(?usize, 5), history.undoTarget(&once));
    try expectEqual(@as(?usize, 0), history.redoTarget(&once));
    try expectIndices(&.{6}, try history.keptUnder(std.testing.allocator, &once, 5));
    try expectIndices(&.{ 2, 3, 4 }, try history.keptOver(std.testing.allocator, &once, 5));

    // A redo is one commit with everything in it.
    const redone = [_][]const u8{reapplied("agent: two")} ++ once;
    try expectEqual(@as(?usize, 0), history.undoTarget(&redone));
    try expectIndices(&.{}, try history.keptUnder(std.testing.allocator, &redone, 0));

    // An Undo pressed while a turn runs lies between the turn and its copy.
    const between = [_][]const u8{ "agent: three", reverted("agent: one"), shop, "agent: one", first_commit };
    try expectIndices(&.{2}, try history.keptUnder(std.testing.allocator, &between, 0));
    // A copy at HEAD: a file went since the last undo, which ends the redo run.
    const removing = [_][]const u8{ shop, reverted("agent: one"), "agent: one", first_commit };
    try expectEqual(@as(?usize, null), history.redoTarget(&removing));
    try expectEqual(@as(?usize, null), history.undoTarget(&removing));
    // An older engine took such a copy for a step, and undid it: no other step
    // is thought undone for that.
    const older = [_][]const u8{ reverted(theirs), "agent: two", theirs, first_commit };
    try expectEqual(@as(?usize, 1), history.undoTarget(&older));

    // Only that caption, whole.
    for ([_][]const u8{ "edit: Kept lane copies out of the game (.gitignore)", "agent: Kept", "agent: Kept before removing it", "Kept a.png before removing it" }) |subject| {
        try expect(!history.read(subject).isKept());
    }
    try expect(history.read(reverted(theirs)).isKept());
}

fn expectIndices(wanted: []const usize, found: []usize) !void {
    defer std.testing.allocator.free(found);
    try std.testing.expectEqualSlices(usize, wanted, found);
}

test "an undo and a redo classify as revert commits, and caption with what they moved" {
    try expectEqual(history.Kind.undo, history.classify(reverted("edit: Moved Cube"), &.{}, &.{}));
    try expectEqual(history.Kind.undo, history.classify(reapplied("edit: Moved Cube"), &.{}, &.{}));
    try expectEqualStrings("Moved Cube", history.captionOf(reverted("edit: Moved Cube")));
    try expectEqualStrings("Moved Cube", history.captionOf(reapplied("edit: Moved Cube")));
    try expectEqualStrings("Moved Cube", history.captionOf(reverted(reverted("edit: Moved Cube"))));
}

test "rollback with save-first keeps the uncommitted work as its own checkpoint" {
    try requireGit();
    var repo = try seeded();
    defer repo.deinit();
    const allocator = std.testing.allocator;
    const first = try repo.git(&.{ "rev-list", "--max-parents=0", "HEAD" });
    defer allocator.free(first);
    const before = try repo.commitCount();
    try repo.write("scripts/a.lua", "print('work in progress')\n");

    var subject = try repo.open();
    defer subject.deinit();
    // The dirty file alone is refused even though the deleted files are decided.
    try expectError(error.DirtyChoiceRequired, subject.rollback(allocator, first, .{ .deleted = .keep_aside }));

    const result = try subject.rollback(allocator, first, .{ .deleted = .keep_aside, .dirty = .save_first });
    defer result.deinit();
    try expect(result.saved_commit != null);
    // Two commits: the saved work, then the rollback.
    try expectEqual(before + 2, try repo.commitCount());
    try expect(try repo.isClean());
    try expect(!repo.exists("scripts/a.lua"));

    // The work is not lost twice over: it is a checkpoint, and the copy that
    // was kept aside holds exactly what was on disk.
    const listed = try subject.list(allocator, .{});
    defer listed.deinit();
    try expectEqual(history.Kind.direct_edit, listed.checkpoints[1].kind);
    try expect(std.mem.startsWith(u8, listed.checkpoints[1].caption, "saved before rolling back"));
    const aside_id = result.aside orelse return error.NothingKeptAside;
    const kept = try std.fmt.allocPrint(allocator, ".zigame/aside/{s}/files/scripts/a.lua", .{aside_id});
    defer allocator.free(kept);
    const kept_text = try repo.read(kept);
    defer allocator.free(kept_text);
    try expectEqualStrings("print('work in progress')\n", kept_text);
}

test "what is saved first leaves out what names the computer it was measured on" {
    try requireGit();
    var repo = try seeded();
    defer repo.deinit();
    const allocator = std.testing.allocator;
    const first = try repo.git(&.{ "rev-list", "--max-parents=0", "HEAD" });
    defer allocator.free(first);
    try repo.write("scripts/a.lua", "print('work in progress')\n");
    try repo.write("replays/bug.replay", "zigame_replay 1\n");
    try repo.write("replays/bug.replay.perf.json", "{\"machine\":{\"cpu\":\"this one\"}}\n");
    var subject = try repo.open();
    defer subject.deinit();
    const result = try subject.rollback(allocator, first, .{ .deleted = .keep_aside, .dirty = .save_first });
    defer result.deinit();
    const saved = try repo.git(&.{ "ls-tree", "-r", "--name-only", result.saved_commit.? });
    defer allocator.free(saved);
    try expect(std.mem.indexOf(u8, saved, "replays/bug.replay\n") != null);
    try expect(std.mem.indexOf(u8, saved, "perf.json") == null);
    // It is where it was: nothing is lost by it.
    try expect(repo.exists("replays/bug.replay.perf.json"));
}

test "an untracked file is reported but never touched" {
    try requireGit();
    var repo = try seeded();
    defer repo.deinit();
    const allocator = std.testing.allocator;
    const first = try repo.git(&.{ "rev-list", "--max-parents=0", "HEAD" });
    defer allocator.free(first);
    try repo.write("notes.txt", "mine\n");

    var subject = try repo.open();
    defer subject.deinit();
    const plan = try subject.planRollback(allocator, first);
    defer plan.deinit();
    try expectEqual(@as(usize, 1), plan.untracked.len);
    try expectEqualStrings("notes.txt", plan.untracked[0]);
    try expectEqual(@as(usize, 0), plan.dirty.len);

    const result = try subject.rollback(allocator, first, .{ .deleted = .delete });
    defer result.deinit();
    try expect(repo.exists("notes.txt"));
}

test "discard leaves a staged new file out of the rollback and on disk" {
    try requireGit();
    var repo = try seeded();
    defer repo.deinit();
    const allocator = std.testing.allocator;
    const first = try repo.git(&.{ "rev-list", "--max-parents=0", "HEAD" });
    defer allocator.free(first);
    try repo.write("scripts/wip.lua", "print('wip')\n");
    const staged = try repo.git(&.{ "add", "scripts/wip.lua" });
    allocator.free(staged);

    var subject = try repo.open();
    defer subject.deinit();
    const result = try subject.rollback(allocator, first, .{ .deleted = .delete, .dirty = .discard });
    defer result.deinit();

    // The file is nobody's business but the user's: it is not in the commit,
    // and it is still on disk.
    try expect(repo.exists("scripts/wip.lua"));
    const committed = repo.git(&.{ "cat-file", "-e", "HEAD:scripts/wip.lua" });
    try expectError(error.GitFailed, committed);
    try expect(try repo.isClean());
}

test "a hand-edited aside manifest cannot write outside the project" {
    try requireGit();
    var repo = try seeded();
    defer repo.deinit();
    const allocator = std.testing.allocator;
    const manifest =
        \\{"zigame_aside":1,"id":"evil","reason":"rollback","target":"x","from":"y","created":0,
        \\"files":[{"path":"../../escaped.txt","size":1}]}
    ;
    try repo.write(".zigame/aside/evil/manifest.json", manifest);
    try repo.write(".zigame/aside/evil/files/escaped.txt", "no\n");

    var subject = try repo.open();
    defer subject.deinit();
    try expectError(error.IoFailed, subject.restoreAside(allocator, "evil"));
}

test "openHere uses the engine's shared blocking Io" {
    try requireGit();
    var repo = try seeded();
    defer repo.deinit();
    var subject = try History.openHere(std.testing.allocator, repo.root);
    defer subject.deinit();
    const listed = try subject.list(std.testing.allocator, .{});
    defer listed.deinit();
    try expectEqual(@as(usize, 4), listed.checkpoints.len);
}

// ─── What a refresh costs (docs/HISTORY.md) ─────────────────────────────────

test "a HEAD file names its branch, and anything else is a question for git" {
    try expectEqualStrings("master", history.branchFromHeadFile("ref: refs/heads/master\n").?);
    try expectEqualStrings("fork/boss-fight", history.branchFromHeadFile("ref: refs/heads/fork/boss-fight\r\n").?);
    // Detached, or an old symlinked HEAD read through the link: a sha. Null is
    // "ask git", which then answers "detached" or the branch the link names.
    try expectEqual(@as(?[]const u8, null), history.branchFromHeadFile("ffa9c728291535c33ac76665a1ef1da7cf659589\n"));
    // What a reftable repository keeps in the file for older tools.
    try expectEqual(@as(?[]const u8, null), history.branchFromHeadFile("ref: refs/heads/.invalid\n"));
    // Not a branch, not a ref, not anything.
    try expectEqual(@as(?[]const u8, null), history.branchFromHeadFile("ref: refs/remotes/origin/main\n"));
    try expectEqual(@as(?[]const u8, null), history.branchFromHeadFile("ref: refs/heads/\n"));
    try expectEqual(@as(?[]const u8, null), history.branchFromHeadFile(""));
}

test "a list without the main line is one git process, and HEAD is its first row" {
    try requireGit();
    var repo = try seeded();
    defer repo.deinit();
    var subject = try repo.open();
    defer subject.deinit();

    const before = git_process.spawnCount();
    const listed = try subject.list(std.testing.allocator, .{ .main_line = false });
    defer listed.deinit();
    try expectEqual(@as(usize, 1), git_process.spawnCount() - before);

    const head = try repo.git(&.{ "rev-parse", "HEAD" });
    defer std.testing.allocator.free(head);
    try expectEqualStrings(head, listed.head);
    try expectEqualStrings(head, listed.checkpoints[0].id);
    try expect(listed.checkpoints[0].is_head);
    for (listed.checkpoints[1..]) |checkpoint| try expect(!checkpoint.is_head);
    try expectEqualStrings("master", listed.branch);
    try expectEqualStrings("", listed.main_line);
}

test "a repository with no commit yet lists nothing, and names its branch" {
    try requireGit();
    const allocator = std.testing.allocator;
    var repo = try Repo.init(.{});
    defer repo.deinit();
    // A second repository in a sub-folder that has never committed: the log
    // fails there, and that failure is "nothing yet", not a fault.
    try repo.write("fresh/project.json", "{}");
    const fresh = try repo.path("fresh");
    defer allocator.free(fresh);
    const init_result = try std.process.run(allocator, std.testing.io, .{ .argv = &.{ "git", "init", "-q", "-b", "trunk" }, .cwd = .{ .path = fresh } });
    allocator.free(init_result.stdout);
    allocator.free(init_result.stderr);
    try expect(init_result.term.success());

    var subject = try History.open(allocator, std.testing.io, fresh);
    defer subject.deinit();
    const listed = try subject.list(allocator, .{});
    defer listed.deinit();
    try expect(try subject.isUnborn(allocator));
    try expectEqual(@as(usize, 0), listed.checkpoints.len);
    try expectEqualStrings("", listed.head);
    try expectEqualStrings("trunk", listed.branch);
    try expectEqualStrings("trunk", listed.main_line);
}

test "a branch that leads to no commit any more is a damaged history, not an empty one" {
    try requireGit();
    const allocator = std.testing.allocator;
    // Its file emptied by a crash, and its file gone.
    for ([_]bool{ true, false }) |emptied| {
        var repo = try seeded();
        defer repo.deinit();
        if (emptied) {
            try repo.write(".git/refs/heads/master", "");
        } else {
            const branch = try repo.path(".git/refs/heads/master");
            defer allocator.free(branch);
            try std.Io.Dir.cwd().deleteFile(std.testing.io, branch);
        }
        var subject = try repo.open();
        defer subject.deinit();
        try expect(!try subject.isUnborn(allocator));
        try expectError(error.GitFailed, subject.list(allocator, .{}));
    }
}

test "a linked worktree's history is its own branch" {
    try requireGit();
    const allocator = std.testing.allocator;
    var repo = try seeded();
    defer repo.deinit();
    const linked = try repo.path("../linked");
    defer allocator.free(linked);
    const added = try repo.git(&.{ "worktree", "add", "-q", "-b", "elsewhere", linked });
    allocator.free(added);

    // The worktree's HEAD lives in its own git dir under the main one; the
    // branch is read from THAT file, not the main checkout's.
    var subject = try History.open(allocator, std.testing.io, linked);
    defer subject.deinit();
    const listed = try subject.list(allocator, .{});
    defer listed.deinit();
    try expectEqualStrings("elsewhere", listed.branch);
    try expectEqual(@as(usize, 4), listed.checkpoints.len);

    var main_checkout = try repo.open();
    defer main_checkout.deinit();
    const main_listed = try main_checkout.list(allocator, .{});
    defer main_listed.deinit();
    try expectEqualStrings("master", main_listed.branch);
}

test "a found location opens with no git, and stops being there when .git goes" {
    try requireGit();
    const allocator = std.testing.allocator;
    var repo = try seeded();
    defer repo.deinit();
    var location = try history.Location.find(allocator, std.testing.io, repo.root);
    defer location.deinit(allocator);
    try expect(location.stillThere(allocator, std.testing.io));

    const before = git_process.spawnCount();
    var subject = try History.openAt(allocator, std.testing.io, location);
    subject.deinit();
    try expectEqual(before, git_process.spawnCount());

    // Moved away: not there, and a fresh find names the refusal.
    const dot_git = try repo.path(".git");
    defer allocator.free(dot_git);
    const aside = try repo.path(".git-away");
    defer allocator.free(aside);
    try renameRetrying(dot_git, aside);
    try expect(!location.stillThere(allocator, std.testing.io));
    try expectError(error.NotARepository, history.Location.find(allocator, std.testing.io, repo.root));
    try renameRetrying(aside, dot_git);
    try expect(location.stillThere(allocator, std.testing.io));
}

// ─── The 2026-09-26 review ──────────────────────────────

test "a rollback over a rename removes the renamed file" {
    // `git diff --name-status` detects renames by default, and the parser kept
    // the NEW name as "modified": the old name was never deleted, so the
    // rollback's tree was the target's plus the renamed file.
    try requireGit();
    var repo = try Repo.init(.{});
    defer repo.deinit();
    const allocator = std.testing.allocator;
    try repo.write("scenes/level.json", scene_two);
    try repo.commit("agent: add a level");
    const target = try repo.git(&.{ "rev-parse", "HEAD" });
    defer allocator.free(target);
    _ = try repo.git(&.{ "mv", "scenes/level.json", "scenes/stage.json" });
    try repo.commit("agent: rename the level");

    var subject = try repo.open();
    defer subject.deinit();
    const plan = try subject.planRollback(allocator, target);
    defer plan.deinit();
    try expectEqual(@as(usize, 1), plan.deleted.len);
    try expectEqualStrings("scenes/stage.json", plan.deleted[0]);
    const result = try subject.rollback(allocator, target, .{ .deleted = .delete });
    defer result.deinit();
    try expect(repo.exists("scenes/level.json"));
    try expect(!repo.exists("scenes/stage.json"));
    const diff = try repo.git(&.{ "diff", "--stat", target, "HEAD" });
    defer allocator.free(diff);
    try expectEqualStrings("", diff);
}

test "a scene larger than a megabyte is read back from git" {
    // Every git call capped its output at 1 MiB, so a 2 MiB scene (the format
    // allows 64) made restart-from-checkpoint and compare fail with GitFailed.
    try requireGit();
    var repo = try Repo.init(.{});
    defer repo.deinit();
    const allocator = std.testing.allocator;
    const filler = try allocator.alloc(u8, 2 * 1024 * 1024);
    defer allocator.free(filler);
    @memset(filler, 'x');
    const big = try std.fmt.allocPrint(allocator, "{{\"zigame_scene\":1,\"note\":\"{s}\",\"entities\":[]}}", .{filler});
    defer allocator.free(big);
    try repo.write("scenes/big.json", big);
    try repo.commit("agent: a big scene");

    var subject = try repo.open();
    defer subject.deinit();
    const read_back = (try subject.fileAt(allocator, "HEAD", "scenes/big.json")) orelse return error.TestExpectedFile;
    defer allocator.free(read_back);
    try expectEqual(big.len, read_back.len);
}

test "restoring an aside set by a name that climbs out of .zigame/aside is refused and deletes nothing" {
    // The id was joined unchecked and chose the folder `deleteTree` removed
    // afterwards: `aside restore ../..` with a `manifest.json` at the root
    // deleted the whole project, `.git` included.
    try requireGit();
    var repo = try Repo.init(.{});
    defer repo.deinit();
    const allocator = std.testing.allocator;
    try repo.write("manifest.json",
        \\{"zigame_aside":1,"id":"../..","reason":"rollback","target":"x","from":"y","created":0,"files":[]}
    );
    try repo.commit("agent: a file named manifest.json");

    var subject = try repo.open();
    defer subject.deinit();
    try expectError(error.NotFound, subject.restoreAside(allocator, "../.."));
    try expect(repo.exists("project.json"));
    try expect(repo.exists("manifest.json"));
    for ([_][]const u8{ "..", ".", "", "a/b", "a\\b", "c:x" }) |bad| {
        try expectError(error.NotFound, subject.restoreAside(allocator, bad));
    }
    try expect(repo.exists("project.json"));
}

test "a fork name with a line break cannot relabel another fork" {
    // The name is stored as `branch.<b>.description` and read back line by
    // line from `git config --get-regexp`: a newline in it forged another
    // fork's name in the cards only the person uses.
    try requireGit();
    var repo = try seeded();
    defer repo.deinit();
    const allocator = std.testing.allocator;
    var subject = try repo.open();
    defer subject.deinit();
    // The forged line has to come first in the config to win the read.
    const forged = try subject.fork(allocator, "x\nbranch.fork/why.description Safe", null);
    defer allocator.free(forged);
    const honest = try subject.fork(allocator, "Why", null);
    defer allocator.free(honest);
    const forks = try subject.listForks(allocator);
    defer forks.deinit();
    for (forks.items) |item| {
        if (std.mem.eql(u8, item.slug, "why")) try expectEqualStrings("Why", item.name);
        try expect(std.mem.indexOfScalar(u8, item.name, '\n') == null);
    }
}
