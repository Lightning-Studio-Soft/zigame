//! `merge_lane` on a Session over a scratch git project with a real lane (a
//! worktree from `lane_new`, no worker): the merge lands as one commit and
//! the open scene follows it, Undo puts the main copy back exactly (digest
//! and tree), a conflict changes nothing until a choice, unsaved live edits
//! are saved first, and an unknown lane or a playing game is refused.
const std = @import("std");
const api = @import("api.zig");
const ops_mod = @import("ops.zig");
const harness_ops = @import("harness_ops.zig");
const serialization = @import("../scene/serialization.zig");
const Project = @import("../project/project.zig").Project;
const git_mod = @import("../history/git.zig");
const history = @import("../history/history.zig");

const Session = ops_mod.Session;
const testing = std.testing;
const expect = testing.expect;
const expectEqual = testing.expectEqual;
const expectEqualStrings = testing.expectEqualStrings;
const Value = std.json.Value;

const scene_path = "scenes/main.json";

pub const Fixture = struct {
    tmp: testing.TmpDir,
    arena_state: std.heap.ArenaAllocator,
    root: []const u8,
    session: *Session,

    pub fn init(self: *Fixture) !void {
        self.tmp = testing.tmpDir(.{});
        errdefer self.tmp.cleanup();
        self.arena_state = .init(testing.allocator);
        errdefer self.arena_state.deinit();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try self.tmp.dir.realPath(testing.io, &buffer);
        self.root = try std.fs.path.join(self.arena(), &.{ buffer[0..length], "proj" });
        var project = try Project.createWithOptions(testing.allocator, self.root, "empty", "proj", .{ .git = true });
        project.deinit();
        var runner: git_mod.Runner = .{ .io = testing.io, .root = self.root };
        if (!(runner.succeeds(self.arena(), &.{ "rev-parse", "--verify", "--quiet", "HEAD" }) catch false)) {
            std.debug.print("git not available in this environment; skipping\n", .{});
            return error.SkipZigTest;
        }
        self.session = try Session.open(testing.allocator, testing.io, self.root);
        self.session.lanes = .{ .now = 1765400000 };
        try self.session.loadDefaultScene();
    }

    pub fn deinit(self: *Fixture) void {
        self.session.deinit();
        self.arena_state.deinit();
        self.tmp.cleanup();
    }

    pub fn arena(self: *Fixture) std.mem.Allocator {
        return self.arena_state.allocator();
    }

    pub fn ops(self: *Fixture) api.Ops {
        return self.session.ops();
    }

    pub fn laneFolder(self: *Fixture, name: []const u8) ![]const u8 {
        return std.fs.path.join(self.arena(), &.{ self.root, ".claude", "worktrees", name });
    }

    pub fn newLane(self: *Fixture, name: []const u8) ![]const u8 {
        const made = try self.ops().laneNew(testing.allocator, .{ .name = name });
        defer made.deinit();
        try expectEqualStrings("", made.refused);
        return self.laneFolder(name);
    }

    /// `git <args>` in `dir`, trimmed stdout.
    pub fn git(self: *Fixture, dir: []const u8, args: []const []const u8) ![]const u8 {
        var runner: git_mod.Runner = .{ .io = testing.io, .root = dir };
        return runner.output(self.arena(), args);
    }

    /// A checkpoint in the lane's folder, as its worker makes one.
    pub fn laneCheckpoint(self: *Fixture, folder: []const u8, subject: []const u8) !void {
        _ = try self.git(folder, &.{ "add", "-A" });
        _ = try self.git(folder, &.{ "commit", "-q", "-m", subject });
    }

    /// The main copy's checkpoint, through the op.
    pub fn checkpoint(self: *Fixture, summary: []const u8) !void {
        _ = try self.ops().checkpoint(self.arena(), .{ .summary = summary, .kind = .direct_edit });
    }

    pub fn sceneDoc(self: *Fixture, dir: []const u8) !Value {
        const path = try std.fs.path.join(self.arena(), &.{ dir, scene_path });
        const text = try std.Io.Dir.cwd().readFileAlloc(testing.io, path, self.arena(), .limited(1 << 20));
        return std.json.parseFromSliceLeaky(Value, self.arena(), text, .{});
    }

    pub fn writeDoc(self: *Fixture, dir: []const u8, doc: Value) !void {
        const path = try std.fs.path.join(self.arena(), &.{ dir, scene_path });
        const text = try std.json.Stringify.valueAlloc(self.arena(), doc, .{ .whitespace = .indent_2 });
        try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = path, .data = text });
    }

    /// Set one entity's `Transform.position` in the scene file under `dir`.
    pub fn setPosition(self: *Fixture, dir: []const u8, id: i64, value: []const u8) !void {
        const doc = try self.sceneDoc(dir);
        for (doc.object.get("entities").?.array.items) |*entry| {
            if (entry.object.get("id").?.integer != id) continue;
            const comps = entry.object.getPtr("components").?;
            const transform = comps.object.getPtr("Transform").?;
            try transform.object.put(self.arena(), "position", try std.json.parseFromSliceLeaky(Value, self.arena(), value, .{}));
        }
        try self.writeDoc(dir, doc);
    }

    /// Add an entry to the scene file under `dir`.
    pub fn addEntity(self: *Fixture, dir: []const u8, entry: []const u8) !void {
        var doc = try self.sceneDoc(dir);
        try doc.object.getPtr("entities").?.array.append(try std.json.parseFromSliceLeaky(Value, self.arena(), entry, .{}));
        try self.writeDoc(dir, doc);
    }

    pub fn named(self: *Fixture, name: []const u8) ?u32 {
        var entities = self.session.world.entityIterator();
        while (entities.next()) |id| {
            if (std.mem.eql(u8, self.session.world.getName(id) orelse "", name)) return id;
        }
        return null;
    }

    pub fn position(self: *Fixture, id: u32) ![]const u8 {
        const meta = self.session.registry.getMetaByName("Transform").?;
        const ptr = self.session.world.getComponentByMeta(id, meta) orelse return "";
        var out: std.Io.Writer.Allocating = .init(self.arena());
        var json: serialization.Stringify = .{ .writer = &out.writer };
        try serialization.writeField(&json, meta.field("position").?, ptr);
        return out.written();
    }

    pub fn head(self: *Fixture) ![]const u8 {
        return self.git(self.root, &.{ "rev-parse", "HEAD" });
    }
};

pub const cloud =
    \\{"id":2,"name":"Cloud","parent":null,"components":{"Transform":{"position":[0,30,0]}}}
;

test "merge_lane merges a lane's checkpoint as one commit, reloads the open scene, and Undo puts the main copy back exactly" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const folder = try fixture.newLane("sky");
    try fixture.addEntity(folder, cloud);
    try fixture.laneCheckpoint(folder, "agent: a cloud");

    // The main copy moved on meanwhile, in the same scene.
    try fixture.setPosition(fixture.root, 0, "[0,9,9]");
    try fixture.session.reloadScene();
    try fixture.checkpoint("camera up");
    const digest_before = harness_ops.stateDigest(fixture.session);
    const tree_before = try fixture.git(fixture.root, &.{ "rev-parse", "HEAD^{tree}" });
    try expect(fixture.named("Cloud") == null);

    const merged = try fixture.ops().mergeLane(testing.allocator, .{ .name = "sky" });
    defer merged.deinit();
    try expectEqualStrings("", merged.refused);
    try expectEqual(@as(usize, 0), merged.open());
    try expect(merged.commit.len > 0);
    try expect(!merged.main_unmoved);
    try expect(merged.reloaded);
    try expectEqualStrings("merge: sky: a cloud", merged.subject);
    try expectEqual(@as(usize, 1), merged.changes.len);
    try expectEqualStrings("scene", merged.changes[0].how);
    // Entity by entity, as the merge sheet lists it.
    try expectEqual(@as(usize, 1), merged.changes[0].entities.len);
    try expectEqual(@as(u32, 2), merged.changes[0].entities[0].id);
    try expectEqualStrings("Cloud", merged.changes[0].entities[0].name);
    try expectEqualStrings("added", merged.changes[0].entities[0].change);
    try expectEqualStrings("merge: sky: a cloud", try fixture.git(fixture.root, &.{ "log", "-1", "--format=%s" }));
    try expectEqualStrings("sky", try fixture.git(fixture.root, &.{ "log", "-1", "--format=%(trailers:key=Lane,valueonly)" }));
    // History lists it as a merge of its own, its lane read back out.
    {
        const log = try fixture.ops().history(testing.allocator, .{ .limit = 1 });
        defer log.deinit();
        try expectEqual(api.HistoryKind.merge, log.checkpoints[0].kind);
        try expectEqualStrings("sky", history.mergeOf(log.checkpoints[0].subject).?.lane);
        try expectEqualStrings("a cloud", history.mergeOf(log.checkpoints[0].subject).?.caption);
    }
    // The live world has both copies' work.
    const id = fixture.named("Cloud") orelse return error.TestExpectedCloud;
    try expectEqualStrings("[0, 30, 0]", try fixture.position(id));
    try expectEqualStrings("[0, 9, 9]", try fixture.position(0));
    try expect(harness_ops.stateDigest(fixture.session) != digest_before);
    // The lane stays.
    const list = try fixture.ops().laneLs(testing.allocator);
    defer list.deinit();
    try expectEqual(@as(usize, 1), list.lanes.len);

    const undone = try fixture.session.undoLastCheckpoint(fixture.arena());
    try expectEqualStrings("merge: sky: a cloud", undone.subject);
    try expectEqual(digest_before, harness_ops.stateDigest(fixture.session));
    try expectEqualStrings(tree_before, try fixture.git(fixture.root, &.{ "rev-parse", "HEAD^{tree}" }));
    try expect(fixture.named("Cloud") == null);
}

test "merge_lane with a conflict changes nothing and names it; a plan with a choice writes nothing; the choice then merges" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const folder = try fixture.newLane("sun");
    try fixture.setPosition(folder, 1, "[5,5,5]");
    try fixture.laneCheckpoint(folder, "agent: sun over there");
    try fixture.setPosition(fixture.root, 1, "[7,7,7]");
    try fixture.session.reloadScene();
    try fixture.checkpoint("sun over here");
    const head_before = try fixture.head();

    {
        const answer = try fixture.ops().mergeLane(testing.allocator, .{ .name = "sun" });
        defer answer.deinit();
        try expectEqualStrings("", answer.refused);
        try expectEqual(@as(usize, 1), answer.open());
        try expectEqualStrings("", answer.commit);
        const conflict = answer.conflicts[0];
        try expectEqualStrings("scenes/main.json#1.Transform.position", conflict.item);
        try expectEqualStrings("Sun", conflict.name);
        try expectEqualStrings("Transform", conflict.component);
        try expectEqualStrings("position", conflict.field);
        try expectEqualStrings("[5, 5, 5]", conflict.lane.?);
        try expectEqualStrings("[7, 7, 7]", conflict.main.?);
        try expectEqualStrings(head_before, try fixture.head());
        try expectEqualStrings("[7, 7, 7]", try fixture.position(1));
    }
    {
        const answer = try fixture.ops().mergeLane(testing.allocator, .{ .name = "sun", .plan = true, .take = .lane });
        defer answer.deinit();
        try expect(answer.planned);
        try expectEqual(@as(usize, 0), answer.open());
        try expectEqual(@as(?api.MergeSide, .lane), answer.conflicts[0].chosen);
        try expectEqual(@as(usize, 1), answer.changes.len);
        try expectEqualStrings("", answer.commit);
        try expectEqualStrings(head_before, try fixture.head());
    }
    {
        const choices: []const api.MergeChoice = &.{.{ .item = "scenes/main.json#1", .take = .lane }};
        const answer = try fixture.ops().mergeLane(testing.allocator, .{ .name = "sun", .choices = choices });
        defer answer.deinit();
        try expect(answer.commit.len > 0);
        try expectEqualStrings("[5, 5, 5]", try fixture.position(1));
    }
}

test "merge_lane saves the main copy's unsaved edits to the lane's paths first, as a checkpoint of their own" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const folder = try fixture.newLane("sky");
    try fixture.addEntity(folder, cloud);
    try fixture.laneCheckpoint(folder, "agent: a cloud");
    // An edit the main copy has not checkpointed.
    try fixture.setPosition(fixture.root, 0, "[0,9,9]");
    try fixture.session.reloadScene();
    const head_before = try fixture.head();

    {
        const plan = try fixture.ops().mergeLane(testing.allocator, .{ .name = "sky", .plan = true });
        defer plan.deinit();
        try expectEqual(@as(usize, 1), plan.saved_first.len);
        try expectEqualStrings(head_before, try fixture.head());
    }
    const answer = try fixture.ops().mergeLane(testing.allocator, .{ .name = "sky" });
    defer answer.deinit();
    try expectEqualStrings("", answer.refused);
    try expectEqual(@as(usize, 1), answer.saved_first.len);
    try expectEqualStrings(scene_path, answer.saved_first[0]);
    try expectEqualStrings("merge: sky: a cloud\nedit: saved before merging sky", try fixture.git(fixture.root, &.{ "log", "-2", "--format=%s" }));
    try expect(fixture.named("Cloud") != null);
    try expectEqualStrings("[0, 9, 9]", try fixture.position(0));
}

test "merge_lane names the lanes there are, and waits while the game plays" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    _ = try fixture.newLane("sky");

    const unknown = try fixture.ops().mergeLane(testing.allocator, .{ .name = "sea" });
    defer unknown.deinit();
    try expectEqualStrings("no lane 'sea'; the lanes are: sky", unknown.refused);
    try expectEqual(@as(usize, 1), unknown.names.len);

    fixture.session.play_state = .playing;
    defer fixture.session.play_state = .stopped;
    const playing = try fixture.ops().mergeLane(testing.allocator, .{ .name = "sky" });
    defer playing.deinit();
    try expect(std.mem.startsWith(u8, playing.refused, "the game is playing"));
}
