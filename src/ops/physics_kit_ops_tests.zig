//! The physics kit's two ops on a real Session (docs/PHYSICS.md → "The
//! physics kit"): `break_now` shatters a `Breakable` into its pieces at once,
//! `ragdoll_pose` sets an active ragdoll's strength, balance, limp and pose —
//! and the Session ticks the kit itself, so a rope built at Play holds its
//! crate and a hit past the threshold shatters a wall with no test rig.
const std = @import("std");
const api = @import("api.zig");
const ops_mod = @import("ops.zig");
const components = @import("../components/mod.zig");
const fixtures = @import("../assets/fixtures.zig");
const math = @import("../math/vec.zig");
const Transform = @import("../math/transform.zig").Transform;

const Session = ops_mod.Session;
const Project = ops_mod.Project;
const Entity = api.Entity;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectError = std.testing.expectError;

/// A throwaway `empty` project with `assets/wall.glb` (the fractured box).
const Scene = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    session: *Session,

    fn init() !Scene {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(std.testing.io, &buffer);
        const root = try std.fs.path.join(allocator, &.{ buffer[0..length], "game" });
        errdefer allocator.free(root);
        var project = try Project.createWithOptions(allocator, root, "empty", "Kit", .{ .git = false });
        project.deinit();
        const assets = try std.fs.path.join(allocator, &.{ root, "assets" });
        defer allocator.free(assets);
        try std.Io.Dir.cwd().createDirPath(std.testing.io, assets);
        const wall_path = try std.fs.path.join(allocator, &.{ root, "assets", "wall.glb" });
        defer allocator.free(wall_path);
        const wall = try fixtures.fracturedBoxGlb(allocator, .{ 0.15, 1, 1 }, 6, 7);
        defer allocator.free(wall);
        try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = wall_path, .data = wall });
        const session = try Session.open(allocator, std.testing.io, root);
        errdefer session.deinit();
        try session.loadDefaultScene();
        return .{ .tmp = tmp, .root = root, .session = session };
    }

    fn deinit(self: *Scene) void {
        self.session.deinit();
        allocator.free(self.root);
        self.tmp.cleanup();
    }

    fn spawn(self: *Scene, name: []const u8, json: []const u8) !Entity {
        return self.session.ops().spawn(.{ .name = name, .components_json = json });
    }

    fn write(self: *Scene, path: []const u8, bytes: []const u8) !void {
        const full = try std.fs.path.join(allocator, &.{ self.root, path });
        defer allocator.free(full);
        try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = full, .data = bytes });
    }

    /// Half the height of the tallest of `wall`'s pieces.
    fn tallestPiece(self: *Scene, wall: []const u8) f32 {
        var most: f32 = 0;
        for (self.session.world.entitiesWith(components.Collider)) |entity| {
            const name = self.session.world.getName(entity) orelse continue;
            if (!std.mem.startsWith(u8, name, wall)) continue;
            most = @max(most, self.session.world.getComponent(entity, components.Collider).?.size[1]);
        }
        return most;
    }

    fn count(self: *Scene, comptime Component: type) usize {
        return self.session.world.entitiesWith(Component).len;
    }
};

const wall_json = "{\"Transform\":{\"position\":[0,1,0]},\"RigidBody\":{\"motion\":\"static\"},\"Collider\":{\"shape\":\"box\",\"size\":[0.15,1,1]},\"MeshRenderer\":{\"mesh\":\"cube\"},\"Breakable\":{\"pieces\":\"assets/wall.glb\",\"threshold\":20,\"despawn_after\":0}}";

test "break_now while stopped leaves rubble in the scene for good, and refuses what is not a Breakable" {
    var scene = try Scene.init();
    defer scene.deinit();
    const ops = scene.session.ops();
    // A wall that would despawn its pieces 5 s after a hit in a game.
    const wall = try scene.spawn("Wall", "{\"Transform\":{\"position\":[0,1,0]},\"RigidBody\":{\"motion\":\"static\"},\"Collider\":{\"shape\":\"box\",\"size\":[0.15,1,1]},\"MeshRenderer\":{\"mesh\":\"cube\"},\"Breakable\":{\"pieces\":\"assets/wall.glb\",\"threshold\":20,\"despawn_after\":5}}");
    const plain = try scene.spawn("Crate", "{\"Transform\":{},\"RigidBody\":{},\"Collider\":{}}");
    try expectError(error.InvalidComponent, ops.breakNow(plain));
    try expectError(error.NotFound, ops.breakNow(9999));

    const before = scene.session.world.entityCount();
    const pieces = try ops.breakNow(wall);
    try expectEqual(@as(u32, 6), pieces);
    try expectEqual(before + 6, scene.session.world.entityCount());
    try expect(scene.session.world.getComponent(wall, components.MeshRenderer) == null);
    try expect(scene.session.world.getComponent(wall, components.RigidBody) == null);
    // Every piece draws one node of the file and is a dynamic convex body —
    // and, laid down in an edit, it is the scene's rubble: no Lifetime takes
    // it away 5 s into the next Play.
    var drawn: usize = 0;
    for (scene.session.world.entitiesWith(components.MeshRenderer)) |entity| {
        const renderer = scene.session.world.getComponent(entity, components.MeshRenderer).?;
        if (!std.mem.startsWith(u8, renderer.getMesh(), "assets/wall.glb#Piece")) continue;
        try expectEqual(components.ColliderShape.convex, scene.session.world.getComponent(entity, components.Collider).?.shape);
        try expectEqual(components.MotionType.dynamic, scene.session.world.getComponent(entity, components.RigidBody).?.motion);
        try expect(scene.session.world.getComponent(entity, components.Lifetime) == null);
        drawn += 1;
    }
    try expectEqual(@as(usize, 6), drawn);
    // The wall is rubble now, so it is no longer a Breakable: `broken` is not
    // saved, and a Breakable left on it would shatter into a second set of
    // pieces after the scene was saved and opened again.
    try expect(scene.session.world.getComponent(wall, components.Breakable) == null);
    try expectError(error.InvalidComponent, ops.breakNow(wall));
}

test "break_now while playing breaks the running wall once, and Stop puts it back" {
    var scene = try Scene.init();
    defer scene.deinit();
    const ops = scene.session.ops();
    const wall = try scene.spawn("Wall", wall_json);
    const before = scene.session.world.entityCount();
    try ops.setPlayState(.playing);
    try ops.step(1);
    try expectEqual(@as(u32, 6), try ops.breakNow(wall));
    try expect(scene.session.world.getComponent(wall, components.Breakable).?.broken);
    try expectError(error.InvalidField, ops.breakNow(wall));
    // The pieces are bodies at once: a second later they have fallen.
    try ops.step(60);
    var lowest: f32 = std.math.inf(f32);
    for (scene.session.world.entitiesWith(components.MeshRenderer)) |entity| {
        const renderer = scene.session.world.getComponent(entity, components.MeshRenderer).?;
        if (!std.mem.startsWith(u8, renderer.getMesh(), "assets/wall.glb#Piece")) continue;
        lowest = @min(lowest, scene.session.world.getComponent(entity, Transform).?.position[1]);
    }
    try expect(lowest < 0.5);
    try ops.setPlayState(.stopped);
    try expectEqual(before, scene.session.world.entityCount());
    try expect(scene.session.world.getComponent(wall, components.MeshRenderer) != null);
    try expect(!scene.session.world.getComponent(wall, components.Breakable).?.broken);
}

test "the Session's own tick shatters a wall a ball hits past the threshold, and Stop puts it back" {
    var scene = try Scene.init();
    defer scene.deinit();
    const ops = scene.session.ops();
    _ = try scene.spawn("Ground", "{\"Transform\":{},\"RigidBody\":{\"motion\":\"static\"},\"Collider\":{\"shape\":\"plane\"}}");
    const wall = try scene.spawn("Wall", wall_json);
    const ball = try scene.spawn("Ball", "{\"Transform\":{\"position\":[3,1,0]},\"RigidBody\":{\"mass\":4,\"gravity_scale\":0},\"Collider\":{\"shape\":\"sphere\",\"radius\":0.25}}");
    const entities_before = scene.session.world.entityCount();
    try ops.setPlayState(.playing);
    // One frame for the bodies, then the ball is thrown.
    try ops.step(1);
    try expect(scene.session.physics.?.setVelocity(ball, math.vec3(-12, 0, 0)));
    try ops.step(60);
    try expect(scene.session.world.getComponent(wall, components.Breakable).?.broken);
    try expectEqual(entities_before + 6, scene.session.world.entityCount());
    // The behaviour phase announced `broke` (once: the flag it sets).
    try expect(scene.session.world.getComponent(wall, components.Breakable).?.reported);
    // Stop restores the intact wall.
    try ops.setPlayState(.stopped);
    try expect(!scene.session.world.getComponent(wall, components.Breakable).?.broken);
    try expect(scene.session.world.getComponent(wall, components.MeshRenderer) != null);
    try expectEqual(entities_before, scene.session.world.entityCount());
}

test "a pieces file whose import settings or contents change reaches the next break" {
    var scene = try Scene.init();
    defer scene.deinit();
    const ops = scene.session.ops();
    const tall = "{\"Transform\":{\"position\":[0,1,0]},\"Breakable\":{\"pieces\":\"assets/wall.glb\"}}";

    // Broken once, so the file's pieces have been measured and kept.
    try expectEqual(@as(u32, 6), try ops.breakNow(try scene.spawn("First", tall)));
    const tallest = scene.tallestPiece("First");
    try expect(tallest > 0.2);

    // The sidecar doubles it, the way the watcher reports the save.
    try scene.write("assets/wall.glb.import.json", "{\"scale\": 2}\n");
    scene.session.onAssetChanged("assets/wall.glb.import.json", .modified);
    try expectEqual(@as(u32, 6), try ops.breakNow(try scene.spawn("Second", tall)));
    try std.testing.expectApproxEqAbs(2 * tallest, scene.tallestPiece("Second"), 1e-3);

    // The file itself cut again, into three.
    const again = try fixtures.fracturedBoxGlb(allocator, .{ 0.15, 1, 1 }, 3, 7);
    defer allocator.free(again);
    try scene.write("assets/wall.glb", again);
    scene.session.onAssetChanged("assets/wall.glb", .modified);
    try expectEqual(@as(u32, 3), try ops.breakNow(try scene.spawn("Third", tall)));
}

test "ragdoll_pose sets strength, balance, limp and the pose on a ragdoll's root, adding the component when missing" {
    var scene = try Scene.init();
    defer scene.deinit();
    const ops = scene.session.ops();
    const root = try ops.makeRagdoll(.{ .name = "Worker" });
    try expect(scene.session.world.getComponent(root, components.ActiveRagdoll) == null);
    try ops.ragdollPose(.{ .entity = root, .strength = 0.7, .limp = false });
    const doll = scene.session.world.getComponent(root, components.ActiveRagdoll).?;
    try std.testing.expectApproxEqAbs(@as(f32, 0.7), doll.strength, 1e-6);
    try expect(!doll.limp);

    try ops.ragdollPose(.{ .entity = root, .pose_json = "{\"ForearmLeft\": 90, \"UpperArmRight\": [0, 60, 0]}" });
    const posed = scene.session.world.getComponent(root, components.ActiveRagdoll).?;
    try expect(posed.pose[5].set);
    try expectEqual(@as(f32, 90), posed.pose[5].angle);
    try expect(posed.pose[4].set);

    try ops.ragdollPose(.{ .entity = root, .limp = true, .balance = 0.5 });
    try expect(scene.session.world.getComponent(root, components.ActiveRagdoll).?.limp);

    try expectError(error.NotFound, ops.ragdollPose(.{ .entity = 9999 }));
    try expectError(error.InvalidField, ops.ragdollPose(.{ .entity = root, .strength = -1 }));
    try expectError(error.InvalidField, ops.ragdollPose(.{ .entity = root, .pose_json = "{\"Tail\": 1}" }));
    try expectError(error.InvalidField, ops.ragdollPose(.{ .entity = root, .pose_json = "nonsense" }));
    // Not a ragdoll root (no jointed children): refused.
    const crate = try scene.spawn("Crate", "{\"Transform\":{},\"RigidBody\":{},\"Collider\":{}}");
    try expectError(error.InvalidComponent, ops.ragdollPose(.{ .entity = crate, .strength = 1 }));
}

test "a Rope on a hook builds its links when Play starts and holds the crate; Stop takes them away" {
    var scene = try Scene.init();
    defer scene.deinit();
    const ops = scene.session.ops();
    const crate = try scene.spawn("Crate", "{\"Transform\":{\"position\":[0,3,0]},\"RigidBody\":{\"mass\":5},\"Collider\":{\"size\":[0.2,0.2,0.2]}}");
    var hook_json: [256]u8 = undefined;
    const hook = try scene.spawn("Hook", try std.fmt.bufPrint(&hook_json, "{{\"Transform\":{{\"position\":[0,6,0]}},\"Rope\":{{\"target\":{d},\"length\":3,\"segments\":6}}}}", .{crate}));
    const before = scene.session.world.entityCount();
    try ops.setPlayState(.playing);
    try ops.step(120);
    try expect(scene.session.world.getComponent(hook, components.Rope).?.built);
    try expectEqual(@as(u8, 6), scene.session.world.getComponent(hook, components.Rope).?.segment_count);
    try expectEqual(before + 6, scene.session.world.entityCount());
    // Held: the crate hangs near 3 m below the hook instead of falling away.
    const hanging = scene.session.world.getComponent(crate, Transform).?.position[1];
    try expect(hanging > 2.4 and hanging < 3.2);
    try ops.setPlayState(.stopped);
    try expectEqual(before, scene.session.world.entityCount());
    try expect(!scene.session.world.getComponent(hook, components.Rope).?.built);
}

test "the Session plays an ImpactSound per hit past its threshold, through its own play_sound, and nothing without one" {
    var scene = try Scene.init();
    defer scene.deinit();
    const ops = scene.session.ops();
    const audio = @import("../audio/audio.zig");
    const clip = try std.fs.path.join(allocator, &.{ scene.root, "assets", "thud.wav" });
    defer allocator.free(clip);
    try audio.wav.writeBlip(allocator, clip, .{ .sample_rate = 48_000, .channels = 1 }, 0.25, 220);
    _ = try scene.spawn("Floor", "{\"Transform\":{},\"RigidBody\":{\"motion\":\"static\"},\"Collider\":{\"shape\":\"box\",\"size\":[5,0.5,5]}}");
    const ball = try scene.spawn("Ball", "{\"Transform\":{\"position\":[0,2,0]},\"RigidBody\":{\"mass\":2,\"restitution\":0},\"Collider\":{\"shape\":\"sphere\",\"radius\":0.25},\"ImpactSound\":{\"clip\":\"assets/thud.wav\",\"threshold\":0.5}}");
    const mixer = scene.session.audio orelse return error.SkipZigTest;

    // Dropped 1.25 m, the ball lands at 10.0 N s on frame 30 and, pushed back
    // out of the floor it sank into, rebounds 10 cm and lands again at 3.0 N s
    // on frame 48 — two hits, 0.3 s apart (past the cooldown): two plays.
    try ops.setPlayState(.playing);
    try ops.step(90);
    try expectEqual(@as(usize, 2), mixer.oneShotCount());
    try ops.setPlayState(.stopped);

    // Stop cuts every sound.
    try expectEqual(@as(usize, 0), mixer.oneShotCount());

    // A threshold between them: the landing plays and the rebound is silent.
    scene.session.world.getComponentMut(ball, components.ImpactSound).?.threshold = 4;
    try ops.setPlayState(.playing);
    try ops.step(90);
    try expectEqual(@as(usize, 1), mixer.oneShotCount());
    try ops.setPlayState(.stopped);

    // The control: the same drop with no ImpactSound is silent.
    scene.session.world.removeComponent(ball, components.ImpactSound);
    try ops.setPlayState(.playing);
    try ops.step(90);
    try expectEqual(@as(usize, 0), mixer.oneShotCount());
}
