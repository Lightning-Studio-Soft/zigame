//! `merge.plan` and `merge.apply` over scratch repositories with real lane
//! branches: a lane merged with the main line unmoved, a three-way merge of
//! disjoint scene edits with an added id renumbered, a field both changed as a
//! conflict and each choice, a text file merged by git, a binary taken whole,
//! a plan that writes nothing, unsaved work saved first, several lanes one
//! after another, taking only some files or entities, and a removal against a
//! change.
const std = @import("std");
const merge = @import("merge.zig");
const history = @import("history.zig");
const serialization = @import("../scene/serialization.zig");
const components = @import("../components/mod.zig");
const git_process = @import("../util/git_process.zig");
const repo_template = @import("../util/repo_template.zig");

const testing = std.testing;
const expect = testing.expect;
const expectEqual = testing.expectEqual;
const expectEqualStrings = testing.expectEqualStrings;
const World = serialization.World;
const Entity = serialization.Entity;

const scene_path = "scenes/main.json";

fn scene(comptime entities: []const u8) []const u8 {
    return "{\"zigame_scene\":1,\"entities\":[" ++ entities ++ "]}\n";
}

const camera =
    \\{"id":0,"name":"Camera","parent":null,"components":{"Transform":{"position":[0,2,6]}}}
;

fn cube(comptime position: []const u8) []const u8 {
    return "{\"id\":1,\"name\":\"Cube\",\"parent\":null,\"components\":{\"Transform\":{\"position\":" ++ position ++ "}}}";
}

fn named(comptime id: []const u8, comptime name: []const u8) []const u8 {
    return "{\"id\":" ++ id ++ ",\"name\":\"" ++ name ++ "\",\"parent\":null,\"components\":{\"Transform\":{}}}";
}

const base_scene = scene(camera ++ "," ++ cube("[0,0,0]"));
const base_script = "-- one\n-- two\n-- three\n-- four\n-- five\n";
const base_binary = "\x00\x01\x02 bin v1";

/// A throwaway project with a `master` line, and lanes as `lane/<name>`
/// branches made from it (what `lane_new` makes, without the worktree).
const Repo = struct {
    tmp: testing.TmpDir,
    arena_state: std.heap.ArenaAllocator,
    root: []const u8,
    registry: serialization.ComponentRegistry,

    fn init(self: *Repo) !void {
        self.tmp = testing.tmpDir(.{});
        self.arena_state = .init(testing.allocator);
        self.registry = .init(testing.allocator);
        errdefer self.deinit();
        try components.registerBuiltins(&self.registry);
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try self.tmp.dir.realPath(testing.io, &buffer);
        self.root = try std.fs.path.join(self.arena(), &.{ buffer[0..length], "proj" });
        try template.layOrMake(testing.io, self.root, self, make);
    }

    /// The repository `init` makes, made once per test binary and laid down
    /// again after (`util/repo_template.zig`): five `git` processes saved a test.
    var template: repo_template.Template = .{};

    fn make(self: *Repo) anyerror!void {
        try std.Io.Dir.cwd().createDirPath(testing.io, self.root);
        try self.write("project.json",
            \\{"name":"proj","engine_version":"0.1.0","default_scene":"scenes/main.json"}
        );
        try self.write(".gitignore", ".zigame/\n");
        try self.write(scene_path, base_scene);
        try self.write("scripts/a.lua", base_script);
        try self.write("scripts/old.lua", "-- old\n");
        try self.write("assets/x.bin", base_binary);
        _ = try self.git(&.{ "init", "-q" });
        _ = try self.git(&.{ "symbolic-ref", "HEAD", "refs/heads/master" });
        _ = try self.git(&.{ "config", "core.autocrlf", "false" });
        try self.commit("zigame: new project from template empty");
    }

    fn deinit(self: *Repo) void {
        self.registry.deinit();
        self.arena_state.deinit();
        self.tmp.cleanup();
    }

    fn arena(self: *Repo) std.mem.Allocator {
        return self.arena_state.allocator();
    }

    /// `git <args>` in the project, trimmed stdout; a failure fails the test.
    fn git(self: *Repo, args: []const []const u8) ![]const u8 {
        var argv: std.ArrayList([]const u8) = .empty;
        try argv.appendSlice(self.arena(), &.{ "git", "-c", "user.name=zigame", "-c", "user.email=zigame@localhost" });
        try argv.appendSlice(self.arena(), args);
        const result = try git_process.run(self.arena(), testing.io, self.root, argv.items);
        if (!result.term.success()) {
            std.debug.print("git {s} failed: {s}\n", .{ args[0], result.stderr });
            return error.GitFailed;
        }
        return std.mem.trim(u8, result.stdout, " \t\r\n");
    }

    fn commit(self: *Repo, subject: []const u8) !void {
        _ = try self.git(&.{ "add", "-A" });
        _ = try self.git(&.{ "commit", "-q", "-m", subject });
    }

    fn write(self: *Repo, relative: []const u8, data: []const u8) !void {
        const absolute = try std.fs.path.join(self.arena(), &.{ self.root, relative });
        if (std.fs.path.dirname(absolute)) |parent| try std.Io.Dir.cwd().createDirPath(testing.io, parent);
        try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = absolute, .data = data });
    }

    fn read(self: *Repo, relative: []const u8) ![]const u8 {
        const absolute = try std.fs.path.join(self.arena(), &.{ self.root, relative });
        return std.Io.Dir.cwd().readFileAlloc(testing.io, absolute, self.arena(), .limited(1 << 20));
    }

    fn exists(self: *Repo, relative: []const u8) bool {
        const absolute = std.fs.path.join(self.arena(), &.{ self.root, relative }) catch return false;
        std.Io.Dir.cwd().access(testing.io, absolute, .{}) catch return false;
        return true;
    }

    /// Make `lane/<name>` at the main line's HEAD.
    fn lane(self: *Repo, name: []const u8) !void {
        _ = try self.git(&.{ "branch", try std.fmt.allocPrint(self.arena(), "lane/{s}", .{name}) });
    }

    /// Go to a branch to make its commits; `onMain` comes back.
    fn on(self: *Repo, name: []const u8) !void {
        _ = try self.git(&.{ "switch", "-q", try std.fmt.allocPrint(self.arena(), "lane/{s}", .{name}) });
    }

    /// `lane` then `on`, in one `git`: make `lane/<name>` at HEAD and go to it.
    fn onNewLane(self: *Repo, name: []const u8) !void {
        _ = try self.git(&.{ "switch", "-q", "-c", try std.fmt.allocPrint(self.arena(), "lane/{s}", .{name}) });
    }

    fn onMain(self: *Repo) !void {
        _ = try self.git(&.{ "switch", "-q", "master" });
    }

    fn plan(self: *Repo, name: []const u8, options: PlanOptions) !merge.Plan {
        return merge.plan(testing.allocator, testing.io, self.root, .{
            .lane = name,
            .branch = try std.fmt.allocPrint(self.arena(), "lane/{s}", .{name}),
            .choices = options.choices,
            .files = options.files,
            .entities = options.entities,
            .registry = &self.registry,
        });
    }

    fn apply(self: *Repo, merge_plan: *const merge.Plan) !merge.Applied {
        return merge.apply(self.arena(), testing.io, self.root, merge_plan);
    }

    /// The scene file loaded with the real loader.
    fn world(self: *Repo) !World {
        var loaded = World.init(self.arena());
        try serialization.worldFromJson(self.arena(), &loaded, &self.registry, try self.read(scene_path));
        return loaded;
    }

    fn position(self: *Repo, loaded: *const World, id: Entity) ![]const u8 {
        const meta = self.registry.getMetaByName("Transform").?;
        const ptr = loaded.getComponentByMeta(id, meta) orelse return "";
        var out: std.Io.Writer.Allocating = .init(self.arena());
        var json: serialization.Stringify = .{ .writer = &out.writer };
        try serialization.writeField(&json, meta.field("position").?, ptr);
        return out.written();
    }

    /// Nothing changed, nothing untracked, nothing left in `.zigame/merge`.
    fn expectClean(self: *Repo) !void {
        try expectEqualStrings("", try self.git(&.{ "status", "--porcelain", "--untracked-files=all" }));
        try expect(!self.exists(merge.scratch_folder));
    }
};

const PlanOptions = struct {
    choices: merge.Choices = .{},
    files: []const []const u8 = &.{},
    entities: []const []const u8 = &.{},
};

test "these tests' repository starts no git after the first: it is laid down again, clean, on master" {
    var first: Repo = undefined;
    try first.init();
    defer first.deinit();
    const before = git_process.spawnCount();
    var again: Repo = undefined;
    try again.init();
    defer again.deinit();
    try expectEqual(before, git_process.spawnCount());
    try expectEqualStrings("master", try again.git(&.{ "symbolic-ref", "--short", "HEAD" }));
    try again.expectClean();
}

test "merge: with the main line unmoved, the main copy's tree becomes the lane's, as one linear commit" {
    var repo: Repo = undefined;
    try repo.init();
    defer repo.deinit();
    try repo.onNewLane("l1");
    try repo.write(scene_path, scene(camera ++ "," ++ cube("[1,0,0]")));
    try repo.write("scripts/a.lua", "-- ONE\n-- two\n-- three\n-- four\n-- five\n");
    try repo.write("assets/new.bin", "\x00new");
    _ = try repo.git(&.{ "rm", "-q", "scripts/old.lua" });
    try repo.commit("agent: moved the cube");
    try repo.onMain();
    const before = try repo.git(&.{ "rev-parse", "HEAD" });

    var merge_plan = try repo.plan("l1", .{});
    defer merge_plan.deinit();
    try expect(merge_plan.main_unmoved);
    try expectEqual(@as(usize, 0), merge_plan.open());
    try expectEqual(@as(usize, 4), merge_plan.changes.len);
    for (merge_plan.changes) |change| try expectEqual(merge.How.whole, change.how);
    try expectEqualStrings("moved the cube", merge_plan.caption);

    const applied = try repo.apply(&merge_plan);
    try expectEqual(@as(u32, 4), applied.files);
    // Read once: the lane's tree, the main line's tree and HEAD's one parent.
    var revisions = std.mem.tokenizeAny(u8, try repo.git(&.{ "rev-parse", "lane/l1^{tree}", "HEAD^{tree}", "HEAD^" }), "\r\n");
    try expectEqualStrings(revisions.next().?, revisions.next().?);
    // Linear: one parent, the main line's HEAD before.
    try expectEqualStrings(before, revisions.next().?);
    // And the commit's subject and trailers, in one `log`.
    var said = std.mem.splitScalar(u8, try repo.git(&.{ "log", "-1", "--format=%s%x00%(trailers:key=Lane,valueonly)%x00%(trailers:key=Lane-Tip,valueonly)" }), 0);
    try expectEqualStrings("merge: l1: moved the cube", said.next().?);
    try expectEqualStrings("l1", std.mem.trim(u8, said.next().?, " \r\n"));
    try expectEqualStrings(merge_plan.tip, std.mem.trim(u8, said.next().?, " \r\n"));
    try expect(said.next() == null);
    try expectEqualStrings("", try repo.git(&.{ "rev-list", "--min-parents=2", "HEAD" }));
    try repo.expectClean();
    // The lane stays until removed.
    _ = try repo.git(&.{ "rev-parse", "--verify", "lane/l1" });
}

test "merge: disjoint scene edits are both kept, and an id both sides added is renumbered on the lane's side" {
    var repo: Repo = undefined;
    try repo.init();
    defer repo.deinit();
    try repo.onNewLane("l1");
    try repo.write(scene_path, scene(camera ++ "," ++ cube("[0,0,0]") ++ "," ++ named("2", "Enemy")));
    try repo.commit("agent: added an enemy");
    try repo.onMain();
    try repo.write(scene_path, scene(camera ++ "," ++ cube("[0,5,0]") ++ "," ++ named("2", "Lamp")));
    try repo.commit("edit: a lamp, and the cube up");

    var merge_plan = try repo.plan("l1", .{});
    defer merge_plan.deinit();
    try expect(!merge_plan.main_unmoved);
    try expectEqual(@as(usize, 0), merge_plan.open());
    try expectEqual(@as(usize, 1), merge_plan.changes.len);
    try expectEqual(merge.How.scene, merge_plan.changes[0].how);
    try expectEqual(@as(usize, 1), merge_plan.renumbered.len);
    try expectEqual(@as(Entity, 2), merge_plan.renumbered[0].from);
    try expectEqual(@as(Entity, 3), merge_plan.renumbered[0].to);
    try expectEqualStrings("Enemy", merge_plan.renumbered[0].name);

    _ = try repo.apply(&merge_plan);
    const merged = try repo.world();
    try expectEqualStrings("Lamp", merged.getName(2).?);
    try expectEqualStrings("Enemy", merged.getName(3).?);
    try expectEqualStrings("[0, 5, 0]", try repo.position(&merged, 1));
    try repo.expectClean();
}

test "merge: a field both sides changed is a conflict that changes nothing, then each choice takes its side" {
    var repo: Repo = undefined;
    try repo.init();
    defer repo.deinit();
    try repo.onNewLane("l1");
    try repo.write(scene_path, scene(camera ++ "," ++ cube("[1,0,0]")));
    try repo.write("scripts/a.lua", "-- ONE\n-- two\n-- three\n-- four\n-- five\n");
    try repo.commit("agent: cube right");
    try repo.onMain();
    try repo.write(scene_path, scene(camera ++ "," ++ cube("[2,0,0]")));
    try repo.commit("edit: cube further right");
    const before = try repo.git(&.{ "rev-parse", "HEAD" });

    {
        var merge_plan = try repo.plan("l1", .{});
        defer merge_plan.deinit();
        try expectEqual(@as(usize, 1), merge_plan.open());
        const conflict = merge_plan.conflicts[0];
        try expectEqualStrings("scenes/main.json#1.Transform.position", conflict.item);
        try expectEqualStrings("Cube", conflict.name);
        try expectEqualStrings("[1, 0, 0]", conflict.lane.?);
        try expectEqualStrings("[2, 0, 0]", conflict.main.?);
        try expectEqualStrings("[0, 0, 0]", conflict.base.?);
        try testing.expectError(error.OpenConflicts, repo.apply(&merge_plan));
        try expectEqualStrings(before, try repo.git(&.{ "rev-parse", "HEAD" }));
        try repo.expectClean();
    }
    {
        var merge_plan = try repo.plan("l1", .{ .choices = .{ .all = .lane } });
        defer merge_plan.deinit();
        try expectEqual(@as(usize, 0), merge_plan.open());
        _ = try repo.apply(&merge_plan);
        try expectEqualStrings("[1, 0, 0]", try repo.position(&try repo.world(), 1));
        try expectEqualStrings("-- ONE\n-- two\n-- three\n-- four\n-- five\n", try repo.read("scripts/a.lua"));
    }
    _ = try repo.git(&.{ "reset", "-q", "--hard", before });
    {
        const choices: []const merge.Choice = &.{.{ .item = "scenes/main.json#1", .take = .main }};
        var merge_plan = try repo.plan("l1", .{ .choices = .{ .items = choices } });
        defer merge_plan.deinit();
        try expectEqual(@as(usize, 0), merge_plan.open());
        _ = try repo.apply(&merge_plan);
        try expectEqualStrings("[2, 0, 0]", try repo.position(&try repo.world(), 1));
        // The rest of the lane still came.
        try expectEqualStrings("-- ONE\n-- two\n-- three\n-- four\n-- five\n", try repo.read("scripts/a.lua"));
        try repo.expectClean();
    }
}

test "merge: a text file both changed goes through git's three-way merge; the same lines are a conflict, never markers" {
    var repo: Repo = undefined;
    try repo.init();
    defer repo.deinit();
    try repo.onNewLane("l1");
    try repo.write("scripts/a.lua", "-- ONE\n-- two\n-- three (lane)\n-- four\n-- five\n");
    try repo.commit("agent: script");
    try repo.onMain();
    try repo.write("scripts/a.lua", "-- one\n-- two\n-- three (main)\n-- four\n-- FIVE\n");
    try repo.commit("edit: script");
    const before = try repo.git(&.{ "rev-parse", "HEAD" });

    {
        var merge_plan = try repo.plan("l1", .{});
        defer merge_plan.deinit();
        try expectEqual(@as(usize, 1), merge_plan.open());
        try expectEqualStrings("scripts/a.lua", merge_plan.conflicts[0].item);
        try expectEqual(@as(?Entity, null), merge_plan.conflicts[0].entity);
        // Each side says where, in words the merge sheet shows as they are.
        try expectEqualStrings("its lines in 1 place", merge_plan.conflicts[0].lane.?);
        try expectEqualStrings("its lines in 1 place", merge_plan.conflicts[0].main.?);
        try repo.expectClean();
    }
    for ([_]merge.Side{ .lane, .main }) |side| {
        _ = try repo.git(&.{ "reset", "-q", "--hard", before });
        var merge_plan = try repo.plan("l1", .{ .choices = .{ .all = side } });
        defer merge_plan.deinit();
        try expectEqual(@as(usize, 0), merge_plan.open());
        _ = try repo.apply(&merge_plan);
        const text = try repo.read("scripts/a.lua");
        try expect(std.mem.indexOf(u8, text, "<<<<<<<") == null);
        // Both sides' changes elsewhere; the chosen side's lines where both changed.
        const expected = if (side == .lane)
            "-- ONE\n-- two\n-- three (lane)\n-- four\n-- FIVE\n"
        else
            "-- ONE\n-- two\n-- three (main)\n-- four\n-- FIVE\n";
        try expectEqualStrings(expected, text);
        try repo.expectClean();
    }

    // Changes to different lines merge with no question.
    _ = try repo.git(&.{ "reset", "-q", "--hard", before });
    try repo.onNewLane("l2");
    try repo.write("scripts/a.lua", "-- one\n-- two (l2)\n-- three (main)\n-- four\n-- FIVE\n");
    try repo.commit("agent: line two");
    try repo.onMain();
    try repo.write("scripts/a.lua", "-- one\n-- two\n-- three (main)\n-- four (main)\n-- FIVE\n");
    try repo.commit("edit: line four");
    var merge_plan = try repo.plan("l2", .{});
    defer merge_plan.deinit();
    try expectEqual(@as(usize, 0), merge_plan.open());
    try expectEqual(merge.How.text, merge_plan.changes[0].how);
    _ = try repo.apply(&merge_plan);
    try expectEqualStrings("-- one\n-- two (l2)\n-- three (main)\n-- four (main)\n-- FIVE\n", try repo.read("scripts/a.lua"));
}

test "merge: a binary file is taken whole, and one both changed is a conflict a choice takes whole" {
    var repo: Repo = undefined;
    try repo.init();
    defer repo.deinit();
    try repo.onNewLane("l1");
    try repo.write("assets/x.bin", "\x00\x01\x02 bin from the lane");
    try repo.commit("agent: new texture");
    try repo.onMain();
    try repo.write("scripts/a.lua", "-- main\n");
    try repo.commit("edit: main moved on");
    const before = try repo.git(&.{ "rev-parse", "HEAD" });

    {
        var merge_plan = try repo.plan("l1", .{});
        defer merge_plan.deinit();
        try expectEqual(@as(usize, 1), merge_plan.changes.len);
        try expectEqual(merge.How.whole, merge_plan.changes[0].how);
        _ = try repo.apply(&merge_plan);
        try expectEqualStrings("\x00\x01\x02 bin from the lane", try repo.read("assets/x.bin"));
    }

    _ = try repo.git(&.{ "reset", "-q", "--hard", before });
    try repo.write("assets/x.bin", "\x00\x01\x02 bin from main");
    try repo.commit("edit: main's texture");
    const both = try repo.git(&.{ "rev-parse", "HEAD" });
    {
        var merge_plan = try repo.plan("l1", .{});
        defer merge_plan.deinit();
        try expectEqual(@as(usize, 1), merge_plan.open());
        try expectEqualStrings("assets/x.bin", merge_plan.conflicts[0].item);
    }
    {
        var merge_plan = try repo.plan("l1", .{ .choices = .{ .all = .main } });
        defer merge_plan.deinit();
        try expectEqual(@as(usize, 0), merge_plan.changes.len);
        try expectEqualStrings("", (try repo.apply(&merge_plan)).commit);
        try expectEqualStrings(both, try repo.git(&.{ "rev-parse", "HEAD" }));
    }
    {
        var merge_plan = try repo.plan("l1", .{ .choices = .{ .all = .lane } });
        defer merge_plan.deinit();
        _ = try repo.apply(&merge_plan);
        try expectEqualStrings("\x00\x01\x02 bin from the lane", try repo.read("assets/x.bin"));
        try repo.expectClean();
    }
}

test "merge: a plan writes nothing, even with text merges and conflicts to work out" {
    var repo: Repo = undefined;
    try repo.init();
    defer repo.deinit();
    try repo.onNewLane("l1");
    try repo.write(scene_path, scene(camera ++ "," ++ cube("[1,0,0]") ++ "," ++ named("2", "Enemy")));
    try repo.write("scripts/a.lua", "-- ONE\n-- two\n-- three\n-- four\n-- five\n");
    try repo.write("assets/new.bin", "\x00new");
    try repo.commit("agent: lots");
    try repo.onMain();
    try repo.write(scene_path, scene(camera ++ "," ++ cube("[2,0,0]")));
    try repo.write("scripts/a.lua", "-- one\n-- two\n-- three\n-- four\n-- FIVE\n");
    try repo.commit("edit: some");
    const head = try repo.git(&.{ "rev-parse", "HEAD" });
    const scene_before = try repo.read(scene_path);

    var merge_plan = try repo.plan("l1", .{});
    defer merge_plan.deinit();
    try expectEqual(@as(usize, 1), merge_plan.open());
    try expectEqualStrings(head, try repo.git(&.{ "rev-parse", "HEAD" }));
    try expectEqualStrings(scene_before, try repo.read(scene_path));
    try expect(!repo.exists("assets/new.bin"));
    try repo.expectClean();
}

test "merge: the main copy's unsaved changes to a lane's path are named, and saved first as a checkpoint of their own" {
    var repo: Repo = undefined;
    try repo.init();
    defer repo.deinit();
    try repo.onNewLane("l1");
    try repo.write("scripts/a.lua", "-- ONE\n-- two\n-- three\n-- four\n-- five\n");
    try repo.commit("agent: line one");
    try repo.onMain();
    try repo.write("scripts/a.lua", "-- one\n-- two\n-- three\n-- four\n-- FIVE (unsaved)\n");
    try repo.write("notes.txt", "not the lane's\n");

    var merge_plan = try repo.plan("l1", .{});
    defer merge_plan.deinit();
    const dirty = try merge.unsaved(repo.arena(), testing.io, repo.root, &merge_plan);
    try expectEqual(@as(usize, 1), dirty.len);
    try expectEqualStrings("scripts/a.lua", dirty[0]);

    _ = try merge.saveFirst(repo.arena(), testing.io, repo.root, "l1", dirty);
    try expectEqualStrings("edit: saved before merging l1", try repo.git(&.{ "log", "-1", "--format=%s" }));
    var again = try repo.plan("l1", .{});
    defer again.deinit();
    try expectEqual(@as(usize, 0), (try merge.unsaved(repo.arena(), testing.io, repo.root, &again)).len);
    _ = try repo.apply(&again);
    try expectEqualStrings("-- ONE\n-- two\n-- three\n-- four\n-- FIVE (unsaved)\n", try repo.read("scripts/a.lua"));
    // What the lane never touched stays unsaved, out of both commits.
    try expectEqualStrings("?? notes.txt", try repo.git(&.{ "status", "--porcelain" }));
}

test "merge: several lanes merged one after another all land, the second renumbered past the first" {
    var repo: Repo = undefined;
    try repo.init();
    defer repo.deinit();
    try repo.lane("trees");
    try repo.lane("rocks");
    try repo.on("trees");
    try repo.write(scene_path, scene(camera ++ "," ++ cube("[0,0,0]") ++ "," ++ named("2", "Tree")));
    try repo.write("scripts/a.lua", "-- ONE\n-- two\n-- three\n-- four\n-- five\n");
    try repo.commit("agent: a tree");
    try repo.on("rocks");
    try repo.write(scene_path, scene(camera ++ "," ++ cube("[0,0,0]") ++ "," ++ named("2", "Rock")));
    try repo.write("scripts/a.lua", "-- one\n-- two\n-- three\n-- four\n-- FIVE\n");
    try repo.commit("agent: a rock");
    try repo.onMain();

    for ([_][]const u8{ "trees", "rocks" }) |name| {
        var merge_plan = try repo.plan(name, .{});
        defer merge_plan.deinit();
        try expectEqual(@as(usize, 0), merge_plan.open());
        _ = try repo.apply(&merge_plan);
    }
    const merged = try repo.world();
    try expectEqualStrings("Tree", merged.getName(2).?);
    try expectEqualStrings("Rock", merged.getName(3).?);
    try expectEqualStrings("-- ONE\n-- two\n-- three\n-- four\n-- FIVE\n", try repo.read("scripts/a.lua"));
    try expectEqualStrings("merge: rocks: a rock\nmerge: trees: a tree\nzigame: new project from template empty", try repo.git(&.{ "log", "--format=%s" }));
    try repo.expectClean();
}

test "merge: only the files or entities asked for are taken, and the commit says so" {
    var repo: Repo = undefined;
    try repo.init();
    defer repo.deinit();
    try repo.onNewLane("l1");
    try repo.write(scene_path, scene(camera ++ "," ++ cube("[1,0,0]") ++ "," ++ named("2", "Enemy") ++ "," ++ named("3", "Coin")));
    try repo.write("scripts/a.lua", "-- ONE\n-- two\n-- three\n-- four\n-- five\n");
    try repo.commit("agent: an enemy, a coin, a script");
    try repo.onMain();

    {
        var merge_plan = try repo.plan("l1", .{ .files = &.{"scripts/a.lua"} });
        defer merge_plan.deinit();
        try expectEqual(@as(usize, 1), merge_plan.changes.len);
        try expectEqual(@as(u32, 1), merge_plan.left_out);
        _ = try repo.apply(&merge_plan);
        try expectEqualStrings("-- ONE\n-- two\n-- three\n-- four\n-- five\n", try repo.read("scripts/a.lua"));
        try expectEqualStrings(base_scene, try repo.read(scene_path));
        const body = try repo.git(&.{ "log", "-1", "--format=%b" });
        try expect(std.mem.indexOf(u8, body, "Took only part of the lane: scripts/a.lua.") != null);
    }
    {
        var merge_plan = try repo.plan("l1", .{ .entities = &.{"scenes/main.json#Coin"} });
        defer merge_plan.deinit();
        try expectEqual(@as(usize, 1), merge_plan.changes.len);
        _ = try repo.apply(&merge_plan);
        const merged = try repo.world();
        try expectEqualStrings("Coin", merged.getName(3).?);
        try expect(!merged.isAlive(2));
        try expectEqualStrings("[0, 0, 0]", try repo.position(&merged, 1));
    }
    {
        var merge_plan = try repo.plan("l1", .{ .entities = &.{ "scenes/main.json#1", "scenes/main.json#2" } });
        defer merge_plan.deinit();
        _ = try repo.apply(&merge_plan);
        const merged = try repo.world();
        try expectEqualStrings("Enemy", merged.getName(2).?);
        try expectEqualStrings("[1, 0, 0]", try repo.position(&merged, 1));
        try repo.expectClean();
    }
}

test "merge: a file one side removed while the other changed it is a conflict" {
    var repo: Repo = undefined;
    try repo.init();
    defer repo.deinit();
    try repo.onNewLane("l1");
    _ = try repo.git(&.{ "rm", "-q", "scripts/old.lua" });
    try repo.commit("agent: removed the old script");
    try repo.onMain();
    try repo.write("scripts/old.lua", "-- old, and changed\n");
    try repo.commit("edit: changed the old script");

    {
        var merge_plan = try repo.plan("l1", .{});
        defer merge_plan.deinit();
        try expectEqual(@as(usize, 1), merge_plan.open());
        try expectEqualStrings("scripts/old.lua", merge_plan.conflicts[0].item);
        try expectEqual(@as(?[]const u8, null), merge_plan.conflicts[0].lane);
    }
    var merge_plan = try repo.plan("l1", .{ .choices = .{ .all = .lane } });
    defer merge_plan.deinit();
    _ = try repo.apply(&merge_plan);
    try expect(!repo.exists("scripts/old.lua"));
    try repo.expectClean();
}

test "merge: a lane with nothing since it began has nothing to merge" {
    var repo: Repo = undefined;
    try repo.init();
    defer repo.deinit();
    try repo.lane("l1");
    var merge_plan = try repo.plan("l1", .{});
    defer merge_plan.deinit();
    try expectEqual(@as(usize, 0), merge_plan.changes.len);
    try expect(merge_plan.notes.len > 0);
    try expectEqualStrings("", (try repo.apply(&merge_plan)).commit);
    try testing.expectError(error.NoLane, repo.plan("nope", .{}));
}

test "merge: a merge commit reads as a checkpoint, so Undo takes it back" {
    const reading = history.read("merge: l1: moved the cube");
    try expectEqual(history.Direction.applies, reading.direction);
    try expectEqual(history.Direction.reverts, history.read("Revert \"merge: l1: moved the cube\"").direction);
    try expectEqualStrings("l1: moved the cube", history.captionOf("merge: l1: moved the cube"));
}

test "merge: a plan's own files follow no link a project came with" {
    // Making a link needs a right most Windows accounts don't have.
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const Dir = std.Io.Dir;
    for ([_][]const u8{ ".zigame", ".zigame/merge", ".zigame/merge/main" }) |linked| {
        var repo: Repo = undefined;
        try repo.init();
        defer repo.deinit();
        try repo.onNewLane("l1");
        try repo.write("scripts/a.lua", "-- ONE\n-- two\n-- three\n-- four\n-- five\n");
        try repo.commit("agent: one");
        try repo.onMain();
        try repo.write("scripts/a.lua", "-- one\n-- two\n-- three\n-- four\n-- FIVE\n");
        try repo.commit("edit: five");
        // Somebody's own files, outside the project, where the link leads.
        const outside = try std.fmt.allocPrint(repo.arena(), "{s}-outside", .{repo.root});
        defer Dir.cwd().deleteTree(testing.io, outside) catch {};
        const kept = [_][]const u8{ "main", "merge/main", "merge/notes" };
        for (kept) |name| {
            const path = try std.fs.path.join(repo.arena(), &.{ outside, name });
            try Dir.cwd().createDirPath(testing.io, std.fs.path.dirname(path).?);
            try Dir.cwd().writeFile(testing.io, .{ .sub_path = path, .data = "mine" });
        }
        const link = try std.fs.path.join(repo.arena(), &.{ repo.root, linked });
        try Dir.cwd().deleteTree(testing.io, link);
        try Dir.cwd().createDirPath(testing.io, std.fs.path.dirname(link).?);
        const target = if (std.mem.endsWith(u8, linked, "/main")) try std.fs.path.join(repo.arena(), &.{ outside, "main" }) else outside;
        try Dir.cwd().symLink(testing.io, target, link, .{});

        // A link where the folder goes is refused; one inside it is replaced.
        if (repo.plan("l1", .{})) |answer| {
            var merge_plan = answer;
            merge_plan.deinit();
            try expectEqualStrings(".zigame/merge/main", linked);
        } else |err| try expectEqual(merge.Error.IoFailed, err);
        for (kept) |name| {
            const path = try std.fs.path.join(repo.arena(), &.{ outside, name });
            const words = Dir.cwd().readFileAlloc(testing.io, path, repo.arena(), .limited(100)) catch |err| {
                std.debug.print("{s} through a link at {s}: {t}\n", .{ name, linked, err });
                return err;
            };
            try expectEqualStrings("mine", words);
        }
    }
}

test "a .env that the main copy has for itself stays as it is, whatever the lane's checkpoints hold" {
    for ([_]bool{ false, true }) |held_once| {
        errdefer std.debug.print("the main copy's history held it once: {}\n", .{held_once});
        var repo: Repo = undefined;
        try repo.init();
        defer repo.deinit();
        if (held_once) {
            try repo.write(".env", "API_KEY=the first\n");
            try repo.commit("agent: a server");
        }
        try repo.onNewLane("l1");
        try repo.write(".env", "API_KEY=the lane's\n");
        try repo.write("scripts/b.lua", "return {}\n");
        try repo.commit("agent: a server in the lane");
        try repo.onMain();
        if (held_once) {
            _ = try repo.git(&.{ "rm", "-q", "--cached", ".env" });
            _ = try repo.git(&.{ "commit", "-q", "-m", "edit: no key in the history" });
        }
        const mine = "API_KEY=for this person alone\n";
        try repo.write(".env", mine);

        // Also when it is asked for by name.
        for ([_][]const []const u8{ &.{ ".env", "scripts/b.lua" }, &.{} }) |files| {
            var merge_plan = try repo.plan("l1", .{ .files = files });
            defer merge_plan.deinit();
            try expectEqual(@as(usize, 1), merge_plan.changes.len);
            try expectEqualStrings("scripts/b.lua", merge_plan.changes[0].path);
            try expectEqual(@as(usize, 0), merge_plan.conflicts.len);
            try expectEqual(@as(usize, 1), merge_plan.notes.len);
            try expectEqualStrings(".env: stays as it is in the main copy, where it is in no checkpoint", merge_plan.notes[0]);
            // Nor is it saved first, which would take it into the history.
            try expectEqual(@as(usize, 0), (try merge.unsaved(repo.arena(), testing.io, repo.root, &merge_plan)).len);
            if (files.len == 0) _ = try repo.apply(&merge_plan);
        }
        try expectEqualStrings(mine, try repo.read(".env"));
        try expect(repo.exists("scripts/b.lua"));
        try expectEqualStrings("", try repo.git(&.{ "ls-files", "--", ".env" }));
        try repo.expectClean();
    }
}

test "a merge leaves the key that signs updates, which the main copy's history holds and the lane took out of it" {
    var repo: Repo = undefined;
    try repo.init();
    defer repo.deinit();
    const key = ".zigame/update-key.secret";
    try repo.write(key, "for this computer alone");
    _ = try repo.git(&.{ "add", "-f", "--", key });
    try repo.commit("agent: a server");
    try repo.onNewLane("l1");
    _ = try repo.git(&.{ "rm", "-q", key });
    _ = try repo.git(&.{ "commit", "-q", "-m", "edit: no key in the history" });
    try repo.onMain();
    var merge_plan = try repo.plan("l1", .{});
    defer merge_plan.deinit();
    try expectEqual(@as(usize, 1), merge_plan.changes.len);
    _ = try repo.apply(&merge_plan);
    try expectEqualStrings("", try repo.git(&.{ "ls-files", "--", key }));
    try expectEqualStrings("for this computer alone", try repo.read(key));
}

test "a merge leaves a .env that was let go of since the main copy's last checkpoint" {
    var repo: Repo = undefined;
    try repo.init();
    defer repo.deinit();
    try repo.write(".env", "API_KEY=the first\n");
    try repo.commit("agent: a server");
    try repo.onNewLane("l1");
    try repo.write(".env", "API_KEY=the lane's\n");
    try repo.write("scripts/b.lua", "return {}\n");
    try repo.commit("agent: a key in the lane");
    try repo.onMain();
    _ = try repo.git(&.{ "rm", "-q", "--cached", ".env" });
    const mine = "API_KEY=for this person alone\n";
    try repo.write(".env", mine);
    var merge_plan = try repo.plan("l1", .{});
    defer merge_plan.deinit();
    try expectEqual(@as(usize, 1), merge_plan.changes.len);
    try expectEqualStrings("scripts/b.lua", merge_plan.changes[0].path);
    try expectEqual(@as(usize, 0), (try merge.unsaved(repo.arena(), testing.io, repo.root, &merge_plan)).len);
    _ = try repo.apply(&merge_plan);
    try expect(repo.exists("scripts/b.lua"));
    try expectEqualStrings(mine, try repo.read(".env"));
}
