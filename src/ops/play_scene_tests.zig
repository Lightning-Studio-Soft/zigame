//! **The scene while the game plays** (found by the Phase 16 gate, `editor/gate16_tests.zig`).
//!
//! Two rules, each pinned here through the ops:
//!
//!   1. **A save never writes the running frame.** While the scene plays, the
//!      open scene's file is written as the world Stop will restore — never
//!      the simulation mid-bounce. The chat pane checkpoints every agent turn,
//!      and a turn sent while the game plays ends while it still plays: its
//!      checkpoint used to commit the ball wherever physics had it on that
//!      frame (the gate read the "make it blue" checkpoint's ball at y = 0.98;
//!      it starts at 3).
//!   2. **An agent's edit while the game plays is an edit to the scene.** What
//!      the agent's door — the mailbox every other thread calls through, the
//!      editor's MCP server — changes on an entity that was there at Play
//!      (`set_component`, `remove_component`, `rename`) reaches the running
//!      game AND the world Stop restores. "Make it blue", sent while the ball
//!      bounces, turns the bouncing ball blue at once and leaves it blue after
//!      Stop. The PERSON's own edits keep their rule: a drawer or gizmo change
//!      while playing is the running game's, and the Keep card offers it back.
const std = @import("std");
const api = @import("api.zig");
const ops_mod = @import("ops.zig");
const components = @import("../components/mod.zig");

const Session = ops_mod.Session;
const Project = ops_mod.Project;
const Entity = api.Entity;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;
const expectError = std.testing.expectError;

const ground_json =
    \\{"Transform":{"position":[0,0,0]},"MeshRenderer":{"mesh":"plane","material":"ground"},"RigidBody":{"motion":"static"},"Collider":{"shape":"plane"}}
;
const ball_json =
    \\{"Transform":{"position":[0,3,0]},"MeshRenderer":{"mesh":"sphere","material":"red"},"RigidBody":{"motion":"dynamic","restitution":0.8},"Collider":{"shape":"sphere","radius":0.5}}
;
const start_y: f64 = 3;

/// A ground and a red ball three metres up, saved (and committed with `git`).
const Fixture = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    session: *Session,
    ball: Entity,

    fn init(git: bool) !Fixture {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(std.testing.io, &buffer);
        const root = try std.fs.path.join(allocator, &.{ buffer[0..length], "game" });
        errdefer allocator.free(root);
        var project = try Project.createWithOptions(allocator, root, "empty", "Play", .{ .git = git });
        project.deinit();
        const session = try Session.open(allocator, std.testing.io, root);
        errdefer session.deinit();
        try session.loadDefaultScene();
        _ = try session.ops().spawn(.{ .name = "Ground", .components_json = ground_json });
        const ball = try session.ops().spawn(.{ .name = "Ball", .components_json = ball_json });
        try session.ops().saveScene("scenes/main.json");
        return .{ .tmp = tmp, .root = root, .session = session, .ball = ball };
    }

    fn deinit(self: *Fixture) void {
        self.session.deinit();
        allocator.free(self.root);
        self.tmp.cleanup();
    }

    /// Play, and a second of simulation: the ball is well on its way down.
    fn playASecond(self: *Fixture) !void {
        try self.session.ops().setPlayState(.playing);
        try self.session.ops().step(45);
        try expect(self.liveY() < 2);
    }

    fn liveY(self: *Fixture) f32 {
        return self.session.world.getComponent(self.ball, components.Transform).?.position[1];
    }

    fn liveMaterial(self: *Fixture) []const u8 {
        return self.session.world.getComponent(self.ball, components.MeshRenderer).?.getMaterial();
    }

    /// The Ball entry of a scene file's text, parsed into `arena`.
    fn savedBall(arena: std.mem.Allocator, text: []const u8) !std.json.ObjectMap {
        const scene = try std.json.parseFromSliceLeaky(std.json.Value, arena, text, .{ .allocate = .alloc_always });
        for (scene.object.get("entities").?.array.items) |value| {
            const name = value.object.get("name") orelse continue;
            if (name == .string and std.mem.eql(u8, name.string, "Ball")) return value.object.get("components").?.object;
        }
        return error.NoBall;
    }

    fn fileBall(self: *Fixture, arena: std.mem.Allocator) !std.json.ObjectMap {
        const text = try self.session.project.readFile(arena, "scenes/main.json", 1 << 20);
        return savedBall(arena, text);
    }
};

fn number(value: std.json.Value) f64 {
    return switch (value) {
        .float => |float| float,
        .integer => |integer| @floatFromInt(integer),
        else => std.math.nan(f64),
    };
}

fn savedY(ball: std.json.ObjectMap) f64 {
    return number(ball.get("Transform").?.object.get("position").?.array.items[1]);
}

fn savedMaterial(ball: std.json.ObjectMap) []const u8 {
    return ball.get("MeshRenderer").?.object.get("material").?.string;
}

fn hasGit() bool {
    const result = std.process.run(allocator, std.testing.io, .{ .argv = &.{ "git", "--version" } }) catch return false;
    defer allocator.free(result.stdout);
    defer allocator.free(result.stderr);
    return result.term.success();
}

test "a scene save while the game plays writes the scene Stop returns to, not the running frame" {
    var fixture = try Fixture.init(false);
    defer fixture.deinit();
    try fixture.playASecond();
    const falling = fixture.liveY();

    try fixture.session.ops().saveScene("scenes/main.json");
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const saved = try fixture.fileBall(arena_state.allocator());
    try std.testing.expectApproxEqAbs(start_y, savedY(saved), 1e-6);
    // The save did not touch the game: the ball is where the frame had it.
    try expectEqual(falling, fixture.liveY());
    try expectEqual(api.PlayState.playing, fixture.session.play_state);
}

test "a checkpoint made while the game plays commits where the ball starts" {
    if (!hasGit()) return error.SkipZigTest;
    var fixture = try Fixture.init(true);
    defer fixture.deinit();
    const first = try fixture.session.ops().checkpoint(allocator, .{ .summary = "a red ball" });
    Session.freeCheckpointResult(allocator, first);
    try fixture.playASecond();

    // Something the agent wrote while it plays, so the checkpoint has a file.
    try fixture.session.project.writeFile("scripts/note.lua", "-- a note\n");
    const made = try fixture.session.ops().checkpoint(allocator, .{ .summary = "while playing" });
    defer Session.freeCheckpointResult(allocator, made);
    // One file: the script. The scene did not change, so it is not in it.
    try expectEqual(@as(u32, 1), made.files_changed);
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const saved = try fixture.fileBall(arena_state.allocator());
    try std.testing.expectApproxEqAbs(start_y, savedY(saved), 1e-6);
}

test "the agent's edit while the game plays reaches the running game and the scene Stop returns to" {
    var fixture = try Fixture.init(false);
    defer fixture.deinit();
    try fixture.playASecond();
    const agent = fixture.session.agentOps();
    try agent.setComponent(.{ .entity = fixture.ball, .component = "MeshRenderer", .fields_json = "{\"material\":\"blue\"}" });
    // Live at once: the bouncing ball is blue.
    try expectEqualStrings("blue", fixture.liveMaterial());
    try expect(fixture.liveY() < 2);

    // Saved while it plays: blue, where it starts.
    try fixture.session.ops().saveScene("scenes/main.json");
    {
        var arena_state: std.heap.ArenaAllocator = .init(allocator);
        defer arena_state.deinit();
        const saved = try fixture.fileBall(arena_state.allocator());
        try expectEqualStrings("blue", savedMaterial(saved));
        try std.testing.expectApproxEqAbs(start_y, savedY(saved), 1e-6);
    }

    // Stop: back where it started — and still blue.
    try fixture.session.ops().setPlayState(.stopped);
    try expectEqualStrings("blue", fixture.liveMaterial());
    try std.testing.expectApproxEqAbs(@as(f32, start_y), fixture.liveY(), 1e-6);
}

test "the agent's rename and remove_component while the game plays survive Stop" {
    var fixture = try Fixture.init(false);
    defer fixture.deinit();
    try fixture.playASecond();
    const agent = fixture.session.agentOps();
    try agent.rename(fixture.ball, "BlueBall");
    try agent.removeComponent(fixture.ball, "Collider");
    try expect(fixture.session.world.getComponent(fixture.ball, components.Collider) == null);
    try fixture.session.ops().setPlayState(.stopped);
    try expectEqualStrings("BlueBall", fixture.session.world.getName(fixture.ball).?);
    try expect(fixture.session.world.getComponent(fixture.ball, components.Collider) == null);
    // …and an entity the game made while it played is the game's alone: an
    // edit to it lands on the running game and nothing else, without a fault.
    try fixture.session.ops().setPlayState(.playing);
    const spawned = try fixture.session.ops().spawn(.{ .name = "Spark", .components_json = "{\"Transform\":{}}" });
    try agent.setComponent(.{ .entity = spawned, .component = "Transform", .fields_json = "{\"position\":[1,1,1]}" });
    try fixture.session.ops().setPlayState(.stopped);
    try expect(fixture.session.findEntityByName("Spark") == null);
}

test "the person's own edit while the game plays stays the game's: Stop puts the scene back" {
    var fixture = try Fixture.init(false);
    defer fixture.deinit();
    try fixture.playASecond();
    // The drawer's door (the owner thread's ops), as it always was.
    try fixture.session.ops().setComponent(.{ .entity = fixture.ball, .component = "MeshRenderer", .fields_json = "{\"material\":\"blue\"}" });
    try expectEqualStrings("blue", fixture.liveMaterial());
    try fixture.session.ops().saveScene("scenes/main.json");
    {
        var arena_state: std.heap.ArenaAllocator = .init(allocator);
        defer arena_state.deinit();
        try expectEqualStrings("red", savedMaterial(try fixture.fileBall(arena_state.allocator())));
    }
    try fixture.session.ops().setPlayState(.stopped);
    try expectEqualStrings("red", fixture.liveMaterial());
}

test "the mailbox is the agent's door: an edit from another thread while the game plays reaches the scene" {
    var fixture = try Fixture.init(false);
    defer fixture.deinit();
    try fixture.playASecond();
    const Worker = struct {
        finished: std.atomic.Value(bool) = .init(false),
        failed: bool = false,
        fn run(self: *@This(), ops: api.Ops, ball: Entity) void {
            defer self.finished.store(true, .release);
            ops.setComponent(.{ .entity = ball, .component = "MeshRenderer", .fields_json = "{\"material\":\"blue\"}" }) catch {
                self.failed = true;
            };
        }
    };
    var worker: Worker = .{};
    const thread = try std.Thread.spawn(.{}, Worker.run, .{ &worker, fixture.session.threadSafeOps(), fixture.ball });
    while (!worker.finished.load(.acquire)) {
        _ = fixture.session.pump();
        try std.Thread.yield();
    }
    thread.join();
    try expect(!worker.failed);
    try fixture.session.ops().setPlayState(.stopped);
    try expectEqualStrings("blue", fixture.liveMaterial());
}

test "with several scenes loaded, a save while the game plays refuses rather than write the running frame" {
    var fixture = try Fixture.init(false);
    defer fixture.deinit();
    try fixture.session.project.writeFile("scenes/level.json",
        \\{"zigame_scene":1,"entities":[{"id":0,"name":"Crate","parent":null,"components":{"Transform":{"position":[2,0.5,0]}}}]}
    );
    try fixture.session.ops().loadSceneWith(.{ .path = "scenes/level.json", .mode = .additive });
    const before = try fixture.session.project.readFile(allocator, "scenes/main.json", 1 << 20);
    defer allocator.free(before);
    try fixture.playASecond();
    try expectError(error.PlayInProgress, fixture.session.ops().saveScene("scenes/main.json"));
    const after = try fixture.session.project.readFile(allocator, "scenes/main.json", 1 << 20);
    defer allocator.free(after);
    try expectEqualStrings(before, after);
}
