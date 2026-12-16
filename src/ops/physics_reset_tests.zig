//! **Play, Stop, Play: the second Play is the same game as the first**, through
//! the Session (docs/PHYSICS.md → "A reset world is a fresh world",
//! docs/TESTING.md → "Frame numbering, and what Stop resets").
//!
//! The editor's Record button does a real Stop-then-Play before it records,
//! and the `replay` op reproduces the file in a SECOND Session, whose physics
//! world is new. So every recording a person makes after playing once is made
//! on a physics world that was reset, and checked on one that never was. This
//! drives exactly that through the doors: a scene of bodies, a player on a
//! `PlayerController`, joints, a car, a pool and a tile map floor; Play, input,
//! Stop; Play again with the recorder on and a digest row on EVERY frame; then
//! `replay` of that file — which must agree on every frame, in both engines.
//! `restart_from_checkpoint` (a scene load under a running game) gets the same
//! test; `play_from_here` is a Stop and a Play like the first one, plus a
//! camera move no replay makes, so the first test is its guarantee.
const std = @import("std");
const ops_mod = @import("ops.zig");
const harness = @import("../harness/harness.zig");
const manifest_mod = @import("../project/manifest.zig");
const Transform = @import("../math/transform.zig").Transform;

const Session = ops_mod.Session;
const Project = ops_mod.Project;
const allocator = std.testing.allocator;
const expect = std.testing.expect;

/// Frames the recorded Play runs.
const recorded_frames = 240;

/// Sixty cells of floor, one row.
const level_map = "1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1," ++
    "1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1\n";

/// Every entity of the scene, as `spawn` takes it.
const scene_entities = [_]struct { name: []const u8, json: []const u8 }{
    .{ .name = "Level", .json = "{\"Transform\":{\"position\":[-30,0,0]},\"Tilemap\":{\"map\":\"assets/level.map\",\"solid\":\"filled\",\"cell_size\":[1,1],\"solid_depth\":60}}" },
    .{ .name = "Box00", .json = "{\"Transform\":{\"position\":[0,0.35,0]},\"RigidBody\":{\"mass\":2,\"restitution\":0.1},\"Collider\":{\"shape\":\"box\",\"size\":[0.3,0.3,0.3]}}" },
    .{ .name = "Box01", .json = "{\"Transform\":{\"position\":[0,1.0,0]},\"RigidBody\":{\"mass\":2,\"restitution\":0.1},\"Collider\":{\"shape\":\"box\",\"size\":[0.3,0.3,0.3]}}" },
    .{ .name = "Box02", .json = "{\"Transform\":{\"position\":[0,1.65,0]},\"RigidBody\":{\"mass\":2,\"restitution\":0.1},\"Collider\":{\"shape\":\"box\",\"size\":[0.3,0.3,0.3]}}" },
    .{ .name = "Box10", .json = "{\"Transform\":{\"position\":[0.7,0.35,0]},\"RigidBody\":{\"mass\":2,\"restitution\":0.1},\"Collider\":{\"shape\":\"box\",\"size\":[0.3,0.3,0.3]}}" },
    .{ .name = "Box11", .json = "{\"Transform\":{\"position\":[0.7,1.0,0]},\"RigidBody\":{\"mass\":2,\"restitution\":0.1},\"Collider\":{\"shape\":\"box\",\"size\":[0.3,0.3,0.3]}}" },
    .{ .name = "Ball", .json = "{\"Transform\":{\"position\":[0.35,4,0]},\"RigidBody\":{\"mass\":3},\"Collider\":{\"shape\":\"sphere\",\"radius\":0.3}}" },
    .{ .name = "Player", .json = "{\"Transform\":{\"position\":[-9,1,0]},\"CharacterBody\":{},\"PlayerController\":{\"preset\":\"platformer\",\"speed\":3}}" },
    .{ .name = "Crate", .json = "{\"Transform\":{\"position\":[-6,0.5,0]},\"RigidBody\":{\"mass\":5},\"Collider\":{\"shape\":\"box\",\"size\":[0.5,0.5,0.5]}}" },
    .{ .name = "Bob", .json = "{\"Transform\":{\"position\":[-14,5,0]},\"RigidBody\":{},\"Collider\":{\"shape\":\"sphere\",\"radius\":0.25},\"Joint\":{\"kind\":\"point\",\"anchor\":[-1.5,0,0]}}" },
    .{ .name = "Bar", .json = "{\"Transform\":{\"position\":[-19,5,0]},\"RigidBody\":{},\"Collider\":{\"shape\":\"box\",\"size\":[1,0.1,0.1]},\"Joint\":{\"kind\":\"hinge\",\"anchor\":[-1,0,0],\"axis\":[0,0,1],\"limited\":true,\"limit_min\":-40,\"limit_max\":10}}" },
    // Its own driver: the default actions would steer it with the player's keys.
    .{ .name = "Car", .json = "{\"Transform\":{\"position\":[8,1,0]},\"RigidBody\":{\"mass\":1200},\"Collider\":{\"shape\":\"box\",\"size\":[0.9,0.3,2.0]},\"Vehicle\":{\"throttle\":0.8,\"steering\":0.2,\"throttle_action\":\"\",\"steer_action\":\"\",\"brake_action\":\"\",\"handbrake_action\":\"\"}}" },
    .{ .name = "Pool", .json = "{\"Transform\":{\"position\":[24,1,0]},\"Buoyancy\":{\"size\":[3,1,3],\"buoyancy\":1.8,\"flow\":[0.3,0,0]}}" },
    .{ .name = "Float", .json = "{\"Transform\":{\"position\":[23,4,0]},\"RigidBody\":{\"mass\":2},\"Collider\":{\"shape\":\"box\",\"size\":[0.4,0.3,0.4]}}" },
};

/// A throwaway project (the `empty` template) holding the scene, saved, and
/// opened in a Session.
const Game = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    session: *Session,

    fn init(two_d: bool) !Game {
        return initWith(two_d, false);
    }

    /// `git`: the project gets a repository, so it can be checkpointed.
    fn initWith(two_d: bool, git: bool) !Game {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(std.testing.io, &buffer);
        const root = try std.fs.path.join(allocator, &.{ buffer[0..length], "game" });
        errdefer allocator.free(root);
        var project = try Project.createWithOptions(allocator, root, "empty", "Again", .{ .git = git });
        try project.writeFile("assets/level.map", level_map);
        project.deinit();
        const session = try Session.open(allocator, std.testing.io, root);
        errdefer session.deinit();
        try session.loadDefaultScene();
        const ops = session.ops();
        if (two_d) try ops.setPhysicsSettings("{\"mode\":\"2d\"}");
        for (scene_entities) |entity| _ = try ops.spawn(.{ .name = entity.name, .components_json = entity.json });
        // On disk: the replay's second Session loads the scene from the file.
        try ops.saveScene("scenes/main.json");
        return .{ .tmp = tmp, .root = root, .session = session };
    }

    fn deinit(self: *Game) void {
        self.session.deinit();
        allocator.free(self.root);
        self.tmp.cleanup();
    }

    /// The player runs right, jumps once, and keeps running.
    fn drive(self: *Game, frame: u64) !void {
        const ops = self.session.ops();
        if (frame == 0) try ops.injectInput(.{ .kind = .key, .name = "D", .phase = .hold });
        if (frame == 45) try ops.injectInput(.{ .kind = .key, .name = "Space", .phase = .press, .frames = 6 });
    }

    /// Where the player is along x.
    fn playerX(self: *Game) !f32 {
        const player = self.session.findEntityByName("Player") orelse return error.EntityMissing;
        return self.session.world.getComponent(player, Transform).?.position[0];
    }

    /// Record a Play the Record button's way (docs/TESTING.md → "The recorder
    /// seam"): the recorder set, the input, a digest checkpoint before every
    /// frame and one at the end; written under `replays/`. Answers how far the
    /// player ran, measured before the closing Stop puts it back.
    fn record(self: *Game, path: []const u8) !f32 {
        const start = try self.playerX();
        const scene = self.session.scene_path orelse self.session.project.defaultScenePath();
        var recording = try harness.Replay.init(allocator, .{
            .project = self.session.project.manifest().name,
            .project_hash = harness.replay.hashProject(self.session.io, self.session.project.root, scene),
            .scene = scene,
            .seed = self.session.seed,
            .step = Session.fixed_dt,
            .engine = manifest_mod.engine_version,
            .viewport = .{ self.session.ui_width, self.session.ui_height },
        });
        defer recording.deinit();
        self.session.setRecorder(&recording);
        defer self.session.setRecorder(null);

        try self.session.ops().setPlayState(.playing);
        for (0..recorded_frames) |_| {
            const frame = self.session.frame;
            try self.drive(frame);
            if (frame > 0) try recording.addDigest(frame, self.session.stateDigest());
            try self.session.ops().step(1);
        }
        try recording.addDigest(self.session.frame, self.session.stateDigest());
        const ran = try self.playerX() - start;
        const text = try recording.toOwnedText(allocator);
        defer allocator.free(text);
        try self.session.project.writeFile(path, text);
        try self.session.ops().setPlayState(.stopped);
        return ran;
    }
};

/// What one engine's run found.
const Verdict = struct {
    /// The replay's first frame that disagreed, or null.
    diverged: ?u64,
    /// Frames the replay stepped.
    frames: u64,
    /// Metres the player ran in the recorded Play.
    ran: f32,
};

/// True when this machine has a usable `git` (CI and the dev box do).
fn hasGit() bool {
    const result = std.process.run(allocator, std.testing.io, .{ .argv = &.{ "git", "--version" } }) catch return false;
    defer allocator.free(result.stdout);
    defer allocator.free(result.stderr);
    return result.term.success();
}

/// Play once, Stop, then record the second Play and replay it.
fn recordSecondPlay(two_d: bool) !Verdict {
    var game = try Game.init(two_d);
    defer game.deinit();
    const ops = game.session.ops();

    // The first Play: the same input, and then some — Stop throws it away.
    try ops.setPlayState(.playing);
    for (0..recorded_frames + 30) |_| {
        try game.drive(game.session.frame);
        try ops.step(1);
    }
    try ops.setPlayState(.stopped);

    const ran = try game.record("replays/again.replay");
    const result = try ops.replay(allocator, .{ .path = "replays/again.replay" });
    defer Session.freeReplayResult(allocator, result);
    return .{ .diverged = result.diverged_frame, .frames = result.frames, .ran = ran };
}

test "Play, Stop, Play: a recording of the second Play replays in a second Session on every frame, in both engines" {
    // Both engines run before the verdict, so a failure names each.
    var parted = false;
    for ([_]bool{ false, true }) |two_d| {
        const verdict = try recordSecondPlay(two_d);
        const engine = if (two_d) "2d" else "3d";
        if (verdict.diverged) |frame| {
            std.debug.print("\n[reset] {s}: the replay of the second Play parted at frame {d} of {d}\n", .{ engine, frame, recorded_frames });
            parted = true;
        }
        try expect(verdict.frames >= recorded_frames);
        // The recorded run went somewhere: the player ran right (a still life
        // is a recording any world would agree with).
        try expect(verdict.ran > 2);
    }
    if (parted) return error.TestExpectedEqual;
}

/// Checkpoint the scene, play it, restart from the checkpoint mid-game, and
/// record and replay the restarted run.
fn recordRestart(two_d: bool) !Verdict {
    var game = try Game.initWith(two_d, true);
    defer game.deinit();
    const ops = game.session.ops();
    // The scene into the history: restart reads the open scene at HEAD.
    const saved = try ops.checkpoint(allocator, .{ .summary = "the scene" });
    defer Session.freeCheckpointResult(allocator, saved);

    try ops.setPlayState(.playing);
    for (0..recorded_frames + 30) |_| {
        try game.drive(game.session.frame);
        try ops.step(1);
    }
    // Still playing: the committed scene comes back under the running game.
    try ops.restartFromCheckpoint();
    try expect(game.session.frame == 0);

    const ran = try game.record("replays/restart.replay");
    const result = try ops.replay(allocator, .{ .path = "replays/restart.replay" });
    defer Session.freeReplayResult(allocator, result);
    return .{ .diverged = result.diverged_frame, .frames = result.frames, .ran = ran };
}

test "restart from the last checkpoint mid-game: the restarted run replays in a second Session on every frame, in both engines" {
    if (!hasGit()) return error.SkipZigTest;
    var parted = false;
    for ([_]bool{ false, true }) |two_d| {
        const verdict = try recordRestart(two_d);
        const engine = if (two_d) "2d" else "3d";
        if (verdict.diverged) |frame| {
            std.debug.print("\n[reset] {s}: the replay of the restarted run parted at frame {d} of {d}\n", .{ engine, frame, recorded_frames });
            parted = true;
        }
        try expect(verdict.frames >= recorded_frames);
        try expect(verdict.ran > 2);
    }
    if (parted) return error.TestExpectedEqual;
}
