//! **What a script or a stranger's file may do to a character that falls**
//! (docs/PHYSICS.md → "Hostile numbers"): the last one is gone and its number
//! is a crate's, its model is another since the last step, a clip has a key that
//! is no number, a bone stands a light year away. The game goes on, and what can
//! be simulated is.
const std = @import("std");
const math = @import("../math/vec.zig");
const components = @import("../components/mod.zig");
const bones_fixture = @import("../animation/bones_fixture.zig");
const limb_ik = @import("../animation/limb_ik.zig");
const world_matrices = @import("../scene/world_matrices.zig");
const fixture = @import("ragdoll_fixture.zig");
const types = @import("types.zig");
const zphy = @import("zphysics");

const Stage = fixture.Stage;
const Track = bones_fixture.Track;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectApproxEqAbs = std.testing.expectApproxEqAbs;

fn addCrate(stage: *Stage, at: math.Vec) !u32 {
    const crate = try stage.world.createNamedEntity("Crate");
    try stage.world.setComponent(crate, components.Transform, .{ .position = at });
    try stage.world.setComponent(crate, components.RigidBody, .{ .mass = 5 });
    try stage.world.setComponent(crate, components.Collider, .{ .shape = .box, .size = math.vec3(0.2, 0.2, 0.2) });
    return crate;
}

/// What a character is doing when something happens to it.
const Doing = enum { plays, lies, stands };

fn started(doing: Doing) !*Stage {
    const stage = try Stage.init(.climber);
    errdefer stage.deinit();
    if (doing == .stands) try stage.world.setComponent(stage.model, components.ActiveRagdoll, .{});
    stage.run(10);
    if (doing == .lies) stage.ragdoll().fall();
    stage.run(20);
    return stage;
}

test "the last one is gone and crates have its numbers in the same step: they fall, and a ray meets them" {
    for (std.enums.values(Doing)) |doing| {
        errdefer std.debug.print("\n[one that {t}]\n", .{doing});
        const stage = try started(doing);
        defer stage.deinit();
        const gone = [_]u32{ stage.hero, stage.model };
        stage.world.destroyEntity(stage.model);
        stage.world.destroyEntity(stage.hero);
        var crates: [2]u32 = undefined;
        for (&crates, 0..) |*crate, index| {
            crate.* = try addCrate(stage, math.vec3(@as(f32, @floatFromInt(index)) * 2, 3, 0));
            try expect(std.mem.indexOfScalar(u32, &gone, crate.*) != null);
        }
        stage.tick();
        for (crates) |crate| {
            try expect(stage.simulation.hasBody(crate));
            const at = world_matrices.positionOf(&stage.world, crate);
            const hit = stage.simulation.raycast(at + math.vec3(0, 1, 0), math.vec3(0, -1, 0), 3) orelse return error.NothingMet;
            try expectEqual(crate, hit.entity);
        }
        stage.run(90);
        for (crates) |crate| try expectApproxEqAbs(0.2, world_matrices.positionOf(&stage.world, crate)[1], 0.02);
        try expectEqual(0, stage.jolt().skeletons.body_count);
    }
}

test "a ray in the step in which a character became another meets its capsule, and its new body from the next on" {
    // Whether or not another ray had asked for its pose in that step already.
    for ([_]bool{ false, true }) |asked| {
        errdefer std.debug.print("\n[asked before: {}]\n", .{asked});
        const stage = try Stage.init(.climber);
        defer stage.deinit();
        const fox = fixture.Who.fox;
        try stage.write(fox.file(), try fox.glb(stage.arena.allocator()));
        stage.run(5);
        const at = stage.heroAt() + math.vec3(0, -0.45, 3);
        const forward = math.vec3(0, 0, -1);
        if (asked) try expect(stage.simulation.raycast(at + math.vec3(0.1, 0, 0), forward, 10).?.part != types.no_part);
        // As a script does it, after the physics of this step. The fox has
        // fewer bones than the climber.
        stage.world.getComponentMut(stage.model, components.MeshRenderer).?.setMesh(fox.file());
        for ([_]f32{ 1, fox.scale() }) |scale| {
            stage.world.getComponentMut(stage.model, components.Transform).?.scale = math.splat3(scale);
            const capsule = stage.simulation.raycast(at, forward, 10) orelse return error.NothingMet;
            try expectEqual(stage.hero, capsule.entity);
            try expectEqual(types.no_part, capsule.part);
        }
        stage.run(2);
        const body = stage.simulation.raycast(at, forward, 10) orelse return error.NothingMet;
        try expect(body.part != types.no_part);
        try expectEqual(stage.model, body.owner);
    }
}

/// Jolt's own complaints, counted instead of fatal.
const Complaints = struct {
    var count: usize = 0;

    fn begin() void {
        count = 0;
        zphy.registerAssertFailed(&note);
    }

    fn note(_: ?[*:0]const u8, _: ?[*:0]const u8, _: ?[*:0]const u8, _: u32) callconv(.c) bool {
        count += 1;
        return false;
    }
};

/// Put a model of `bones` with one clip in place of the climber, and play it.
fn dressed(stage: *Stage, bones: []const bones_fixture.Bone, tracks: []const Track) !void {
    const arena = stage.arena.allocator();
    try stage.write("assets/made.glb", try bones_fixture.glb(arena, bones, &.{.{ .name = "Idle", .tracks = tracks }}));
    stage.world.getComponentMut(stage.model, components.MeshRenderer).?.setMesh("assets/made.glb");
    stage.clips().setClip("Idle");
}

fn isFinite(at: math.Vec) bool {
    return std.math.isFinite(at[0]) and std.math.isFinite(at[1]) and std.math.isFinite(at[2]);
}

test "a clip with keys that are no numbers stops nothing: who plays it falls, stands by its strength and gets up" {
    const nan = std.math.nan(f32);
    const bad = [_]struct { what: []const u8, track: Track }{
        .{ .what = "a thigh's turn", .track = .{ .bone = 7, .path = .rotation, .values = &(@as([8]f32, @splat(nan))) } },
        .{ .what = "a thigh's turn, half a second in", .track = .{ .bone = 7, .path = .rotation, .times = &.{ 0, 0.5, 1 }, .values = &.{ 0, 0, 0, 1, nan, nan, nan, nan, 0, 0, 0, 1 } } },
        .{ .what = "the hips' place", .track = .{ .bone = 0, .path = .translation, .values = &(@as([6]f32, @splat(nan))) } },
        .{ .what = "the hips' place, far past the end of the world", .track = .{ .bone = 0, .path = .translation, .values = &(@as([6]f32, @splat(1e30))) } },
        .{ .what = "the spine's size", .track = .{ .bone = 1, .path = .scale, .values = &(@as([6]f32, @splat(nan))) } },
    };
    for (bad) |case| for ([_]Doing{ .lies, .stands }) |doing| {
        errdefer std.debug.print("\n[{s}, one that {t}]\n", .{ case.what, doing });
        const stage = try Stage.init(.climber);
        defer stage.deinit();
        Complaints.begin();
        defer zphy.registerAssertFailed(null);
        try dressed(stage, &bones_fixture.person, &.{case.track});
        if (doing == .stands) try stage.world.setComponent(stage.model, components.ActiveRagdoll, .{});
        stage.run(60);
        if (doing == .lies) {
            stage.ragdoll().fall();
            stage.run(150);
            try expectEqual(.limp, stage.ragdoll().state);
            try expect(stage.ragdoll().settled);
            try expect(isFinite(stage.ragdoll().position) and stage.ragdoll().position[1] < 0.4);
            // It is drawn where it lies.
            try expect(isFinite(limb_ik.positionOf((try stage.drawn())[0])));
            stage.ragdoll().rise();
            stage.run(180);
        }
        try expectEqual(.animated, stage.ragdoll().state);
        try expect(isFinite(stage.heroAt()));
        try expectEqual(0, Complaints.count);
    };
}

test "a model too big for the world has no body, one as big as a town falls, and neither stops the game" {
    const sizes = [_]f32{ 1, 1e2, 1e4, 1e6, 1e9, 1e20, 3e38 };
    for (sizes) |far| {
        errdefer std.debug.print("\n[a shin {e:.0} m away]\n", .{far});
        const stage = try Stage.init(.climber);
        defer stage.deinit();
        Complaints.begin();
        defer zphy.registerAssertFailed(null);
        var bones = bones_fixture.person;
        bones[8].to = .{ 0.1, -far, 0 };
        try dressed(stage, &bones, &.{});
        stage.run(5);
        const has_body = stage.jolt().skeletons.find(stage.model) != null;
        if (far <= 1e4) try expect(has_body);
        if (far >= 1e9) try expect(!has_body);
        stage.ragdoll().fall();
        stage.run(60);
        try expect(isFinite(stage.heroAt()) and isFinite(stage.ragdoll().position));
        try expectEqual(0, Complaints.count);
    }
}
