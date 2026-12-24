//! Tests for a film and somebody who falls (docs/STORY.md → "Somebody who falls",
//! `story/film_falls.zig`): who has the last word of a character, that one skipped
//! leaves them where one watched does, and that a rollback and a save in the middle
//! have them where they were.
const std = @import("std");
const animation = @import("../animation/animation.zig");
const climb = @import("../animation/climb_fixture.zig");
const components = @import("../components/mod.zig");
const math = @import("../math/vec.zig");
const ops_mod = @import("ops.zig");
const ragdoll_control = @import("../physics/ragdoll_control.zig");
const story_ops = @import("story_ops.zig");
const test_project = @import("../net/state_sync_test_project.zig");
const world_matrices = @import("../scene/world_matrices.zig");
const StateSnapshot = @import("../net/state_snapshot.zig").StateSnapshot;

const Ragdoll = components.Ragdoll;
const Session = ops_mod.Session;
const Timeline = components.Timeline;
const Transform = components.Transform;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectApprox = std.testing.expectApproxEqAbs;

const path = "timelines/film.timeline.json";

/// A character on a floor, and a film that has not begun.
const Stage = struct {
    project: test_project.Created,
    session: *Session,

    /// `saved` is what each of the three has besides, as JSON after a comma.
    fn open(film: []const u8, comptime ragdoll: []const u8, comptime saved: [2][]const u8) !Stage {
        const glb = try climb.climberGlb(allocator);
        defer allocator.free(glb);
        var project = try test_project.createWith(.{
            .players = 0,
            .crates = 0,
            .dropper = false,
            .extra = &.{
                .{ .name = "Hero", .json = "{\"Transform\":{\"position\":[0,0.9,-4]},\"CharacterBody\":{\"height\":1.8,\"radius\":0.3}" ++ saved[0] ++ "}" },
                .{ .name = "Model", .parent = "Hero", .json = "{\"Transform\":{\"position\":[0,-0.9,0]},\"MeshRenderer\":{\"mesh\":\"assets/climber.glb\"},\"Animator\":{\"clip\":\"Idle\"},\"Ragdoll\":{" ++ ragdoll ++ "}" ++ saved[0] ++ "}" },
                .{ .name = "Film", .json = "{\"Timeline\":{\"file\":\"" ++ path ++ "\"}" ++ saved[1] ++ "}" },
            },
            .files = &.{ .{ "assets/climber.glb", glb }, .{ path, film } },
        });
        errdefer project.deinit();
        const session = try Session.open(allocator, std.testing.io, project.root);
        errdefer session.deinit();
        try session.loadDefaultScene();
        try session.ops().setPlayState(.playing);
        try session.ops().step(5);
        return .{ .project = project, .session = session };
    }

    fn deinit(self: *Stage) void {
        self.session.deinit();
        self.project.deinit();
    }

    fn find(self: *const Stage, name: []const u8) u32 {
        return self.session.findEntityByName(name).?;
    }

    fn step(self: *Stage, frames: u32) !void {
        try self.session.ops().step(frames);
    }

    fn line(self: *Stage) *Timeline {
        return self.session.world.getComponentMut(self.find("Film"), Timeline).?;
    }

    fn doll(self: *Stage) *Ragdoll {
        return self.session.world.getComponentMut(self.find("Model"), Ragdoll).?;
    }

    fn place(self: *const Stage) math.Vec {
        return self.session.world.getComponent(self.find("Hero"), Transform).?.position;
    }

    fn character(self: *Stage) !ragdoll_control.Character {
        return ragdoll_control.of(&self.session.world, &self.session.animation_library, self.find("Hero")) orelse error.NoCharacter;
    }

    /// A blow in the chest that fells anybody: whether it did.
    fn strike(self: *Stage) !bool {
        const struck = try self.character();
        return ragdoll_control.push(&self.session.world, self.session.physics.?, &struck, .{ .impulse = math.vec3(0, 40, -500), .part = struck.partNamed("Chest") orelse 0 });
    }

    fn digest(self: *Stage) !u64 {
        const bytes = try self.session.physics.?.saveState(allocator);
        defer allocator.free(bytes);
        return std.hash.Wyhash.hash(self.session.stateDigest(), bytes);
    }

    /// Down on the ground, and still.
    fn layDown(self: *Stage) !void {
        self.doll().fall();
        for (0..600) |_| {
            try self.step(1);
            if (self.doll().settled) return;
        }
        return error.NeverStill;
    }
};

/// Two seconds: a metre a second along the wall, breathing.
const walk =
    \\{ "length": 2,
    \\  "keys": [ { "at": 0, "entity": "Hero", "field": "Transform.position", "value": [0, 0.9, -4] },
    \\            { "at": 2, "entity": "Hero", "field": "Transform.position", "value": [2, 0.9, -4], "ease": "linear" } ],
    \\  "clips": [ { "at": 0, "entity": "Model", "clip": "Idle", "loop": true } ] }
;

test "whom a film moves is on their feet, and no push fells them before it is over or stopped" {
    var stage = try Stage.open(walk, "", .{ "", "" });
    defer stage.deinit();
    const world = &stage.session.world;
    for ([_]bool{ false, true }) |stops| {
        try stage.layDown();
        try expect(stage.doll().position[1] < 0.5);
        stage.line().state = .playing;
        var rocked = false;
        for (1..if (stops) 61 else 121) |tick| {
            if (tick == 20) {
                try expect(!try stage.strike());
                const struck = try stage.character();
                try expect(!ragdoll_control.fall(world, stage.session.physics.?, &struck, null));
                try expect(!ragdoll_control.getUp(world, &struck));
            }
            // What a script writes itself.
            if (tick == 40) stage.doll().state = .limp;
            try stage.step(1);
            errdefer std.debug.print("\n{d} steps into the film\n", .{tick});
            try expectEqual(components.RagdollState.animated, stage.doll().state);
            try expectEqual(components.ragdoll_mod.Told.stands, stage.doll().told);
            try expectApprox(@as(f32, @floatFromInt(tick)) / 60, stage.place()[0], 1e-3);
            try expectApprox(@as(f32, 0.9), stage.place()[1], 1e-3);
            if (animation.body_pose.of(world, stage.find("Model"))) |pose| {
                try expectEqual(animation.body_pose.Hold.none, pose.hold);
                rocked = rocked or pose.rocked != 0;
            }
        }
        try expect(rocked);
        const left = stage.place();
        if (stops) stage.line().state = .stopped;
        try stage.step(3);
        try expect(stage.line().state != .playing);
        try expectEqual(components.RagdollState.animated, stage.doll().state);
        try expectApprox(left[0], stage.place()[0], 1e-3);
        // The game's again.
        try stage.step(60);
        try expect(try stage.strike());
        try stage.step(30);
        try expectEqual(components.RagdollState.limp, stage.doll().state);
    }
}

/// Four seconds of the same way, but they are shot after the first.
const shot =
    \\{ "length": 4,
    \\  "keys": [ { "at": 0, "entity": "Hero", "field": "Transform.position", "value": [0, 0.9, -4] },
    \\            { "at": 4, "entity": "Hero", "field": "Transform.position", "value": [4, 0.9, -4], "ease": "linear" },
    \\            { "at": 0, "entity": "Model", "field": "Ragdoll.state", "value": "animated" },
    \\            { "at": 1, "entity": "Model", "field": "Ragdoll.state", "value": "limp" } ] }
;

test "whom a film has fall does so at its mark and lies where the body does, watched or skipped" {
    var watched = try Stage.open(shot, "\"get_up_after\":0.5", .{ "", "" });
    defer watched.deinit();
    watched.line().state = .playing;
    try watched.step(59);
    try expectEqual(components.RagdollState.animated, watched.doll().state);
    try expectApprox(@as(f32, 59.0 / 60.0), watched.place()[0], 1e-3);
    try watched.step(181);
    try expectEqual(components.timeline_mod.State.done, watched.line().state);
    // Not dragged along to where the keys go on to, and not up of their own accord.
    const lies = watched.place();
    try expectEqual(components.RagdollState.limp, watched.doll().state);
    try expect(watched.doll().settled);
    try expect(lies[0] > 0.3 and lies[0] < 2.2 and watched.doll().position[1] < 0.5);

    for ([_]components.timeline_mod.Skip{ .run, .jump }) |how| {
        var skipped = try Stage.open(shot, "\"get_up_after\":0.5", .{ "", "" });
        defer skipped.deinit();
        skipped.line().state = .playing;
        skipped.line().skip = how;
        try skipped.step(20);
        skipped.line().skipping = true;
        // All there is of it, however long this machine takes for that.
        if (how == .run) story_ops.hurryToEnd(skipped.session) else try skipped.step(1);
        try expectEqual(components.timeline_mod.State.done, skipped.line().state);
        if (how == .run) {
            try expectEqual(try watched.digest(), try skipped.digest());
        } else {
            // They fall now, from the same mark.
            try expectApprox(@as(f32, 1), skipped.place()[0], 0.05);
            try expectEqual(components.RagdollState.limp, skipped.doll().state);
        }
    }
    // It is over, and what the character does by itself goes on.
    for (0..240) |_| {
        try watched.step(1);
        if (watched.doll().state == .animated) break;
    } else return error.NeverUp;
    try expectApprox(lies[0], watched.place()[0], 1);
}

test "a rollback in the middle of a film has who falls in it as they were, and what follows is the same" {
    var stage = try Stage.open(shot, "", .{ "", "" });
    defer stage.deinit();
    stage.line().state = .playing;
    // Before they fall, as they do, on the ground, and over the end.
    for ([_]u32{ 45, 30, 70, 70 }) |steps| {
        try stage.step(steps);
        const kept = try StateSnapshot.capture(allocator, stage.session);
        defer kept.destroy(stage.session);
        const before = try stage.digest();
        var after: [40]u64 = undefined;
        for (&after) |*digest| {
            try stage.step(1);
            digest.* = try stage.digest();
        }
        try kept.restore(stage.session);
        try expectEqual(before, try stage.digest());
        for (after, 1..) |digest, tick| {
            try stage.step(1);
            errdefer std.debug.print("\n{d} steps after going back\n", .{tick});
            try expectEqual(digest, try stage.digest());
        }
        try kept.restore(stage.session);
    }
}

test "saved while a film has somebody fall, they lie where the save says; one the save knows nothing of falls at the mark again" {
    inline for ([_][2][]const u8{ .{ ",\"Persist\":{}", ",\"Persist\":{}" }, .{ "", ",\"Persist\":{}" } }) |saved| {
        var stage = try Stage.open(shot, "", saved);
        defer stage.deinit();
        stage.line().state = .playing;
        try stage.step(150);
        const at = stage.place();
        try expectEqual(components.RagdollState.limp, stage.doll().state);
        try stage.session.ops().saveGame(.{ .slot = "middle" });
        try stage.step(120);
        try stage.session.ops().loadGame("middle");
        try expectEqual(components.timeline_mod.State.playing, stage.line().state);
        try stage.step(2);
        try expectEqual(components.RagdollState.limp, stage.doll().state);
        if (saved[0].len > 0) {
            try expectApprox(at[0], stage.place()[0], 0.05);
            try expectApprox(at[1], stage.place()[1], 0.05);
        } else try expectApprox(@as(f32, 1), stage.place()[0], 0.1);
        try stage.step(120);
        try expectEqual(components.timeline_mod.State.done, stage.line().state);
        try expectEqual(components.RagdollState.limp, stage.doll().state);
        try expect(stage.doll().position[1] < 0.5);
    }
}

test "a close-up of somebody who lies looks at the face where it lies" {
    var stage = try Stage.open(
        \\{ "length": 9, "shots": [ { "at": 0, "frame": ["Hero"], "size": "close", "side": 0 } ] }
    , "", .{ "", "" });
    defer stage.deinit();
    const session = stage.session;
    try stage.layDown();
    stage.line().state = .playing;
    try stage.step(2);
    const model = stage.find("Model");
    const entry = session.animation_library.get("assets/climber.glb").?;
    const plan = animation.layers.planOf(session.animation_library.frameAllocator(), &session.world, model, &entry.model).?;
    var pose = try animation.layers.evaluate(allocator, &entry.model, &plan);
    defer pose.deinit(allocator);
    const bone = animation.body_pose.nodeMatrix(&entry.model, &pose, animation.face.headOf(&entry.model).?);
    const head = math.mul(math.mul(bone, entry.import_root), world_matrices.worldOf(&session.world, model))[3];
    const camera = session.world.getComponent(stage.find("Film"), Transform).?;
    const way = math.vec3(head[0], head[1], head[2]) - camera.position;
    const along = math.dot3(way, math.rotate(camera.rotation, math.vec3_forward))[0];
    try expect(head[1] < 0.6 and along > 0.2);
    try expect(@sqrt(@max(math.dot3(way, way)[0] - along * along, 0)) < 0.35);
}

test "a film bends a bone that is turned by hand, and it stays as the film left it" {
    var stage = try Stage.open(
        \\{ "length": 1, "keys": [
        \\  { "at": 0, "entity": "Model", "field": "PosedBones.bones.LeftUpperArm.turn", "value": [0, 0, 0] },
        \\  { "at": 1, "entity": "Model", "field": "PosedBones.bones.LeftUpperArm.turn", "value": [0, 0, 60], "ease": "linear" } ] }
    , "", .{ "", "" });
    defer stage.deinit();
    const model = stage.find("Model");
    var bones: components.PosedBones = .{};
    try bones.set("LeftUpperArm", .{ .turn = .{ 0, 0, 0 } }, 0);
    try stage.session.world.setComponent(model, components.PosedBones, bones);
    stage.line().state = .playing;
    try stage.step(30);
    try expectApprox(@as(f32, 30), stage.session.world.getComponent(model, components.PosedBones).?.list()[0].turn[2], 0.1);
    try stage.step(40);
    try expectEqual(components.timeline_mod.State.done, stage.line().state);
    try expectApprox(@as(f32, 60), stage.session.world.getComponent(model, components.PosedBones).?.list()[0].turn[2], 1e-3);
}
