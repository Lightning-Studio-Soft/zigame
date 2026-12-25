//! **What a game changes about somebody who falls or lies** (docs/PHYSICS.md →
//! "A character that falls"): what it weighs, the layer it is on, what carries
//! it. The body is the same body, so it goes on as it went.
const std = @import("std");
const math = @import("../math/vec.zig");
const components = @import("../components/mod.zig");
const hierarchy = @import("../scene/hierarchy.zig");
const layers = @import("layers.zig");
const world_matrices = @import("../scene/world_matrices.zig");
const Stage = @import("ragdoll_fixture.zig").Stage;
const Who = @import("ragdoll_fixture.zig").Who;

const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const Transform = components.Transform;

const Change = enum {
    /// It weighs what the game says from here on.
    weight,
    /// Corpses are on a layer of their own.
    layer,
    /// The game takes the capsule off it.
    capsule,
    /// The player is destroyed, and its model stays where it is.
    hero,

    fn make(self: Change, stage: *Stage) !void {
        switch (self) {
            .weight => stage.ragdoll().mass = 140,
            .layer => setLayer(stage.ragdoll(), "corpses"),
            .capsule => stage.world.removeComponent(stage.hero, components.CharacterBody),
            .hero => {
                const stands = try hierarchy.reparentPlan(&stage.world, stage.model, null, true);
                stage.world.clearParent(stage.model);
                stage.world.getComponentMut(stage.model, Transform).?.* = stands;
                stage.world.destroyEntity(stage.hero);
            },
        }
    }
};

fn setLayer(ragdoll: *components.Ragdoll, name: []const u8) void {
    @memcpy(ragdoll.layer[0..name.len], name);
    ragdoll.layer_len = @intCast(name.len);
}

/// How far the parts of the two are apart at most, metres.
fn apart(one: *Stage, other: *Stage) f32 {
    var most: f32 = 0;
    const mine = one.record();
    const theirs = other.record();
    for (mine.places[0..mine.entry.plan.count], theirs.places[0..mine.entry.plan.count]) |here, there| most = @max(most, math.length3(here.at - there.at)[0]);
    return most;
}

test "one in the air falls on as its twin does when its weight, its layer or what carries it is another" {
    for ([_]Who{ .climber, .fox }) |who| for (std.enums.values(Change)) |change| {
        errdefer std.debug.print("\n{s}, {s}\n", .{ @tagName(who), @tagName(change) });
        const twin = try Stage.init(who);
        defer twin.deinit();
        const stage = try Stage.init(who);
        defer stage.deinit();
        for ([_]*Stage{ twin, stage }) |one| {
            one.world.getComponentMut(one.hero, Transform).?.position = math.vec3(0, 12, 0);
            one.run(3);
            one.ragdoll().fall();
            one.run(45);
        }
        const before = stage.record().places[0].at;
        try change.make(stage);
        var most: f32 = 0;
        for (0..30) |_| {
            for ([_]*Stage{ twin, stage }) |one| one.tick();
            most = @max(most, apart(twin, stage));
        }
        // Half a second at eight metres a second and more.
        try expect(before[1] - stage.record().places[0].at[1] > 4);
        if (most > 0.01) std.debug.print("\n{d:.3} m from its twin\n", .{most});
        try expect(most < 0.01);

        // It lands, lies and gets up.
        stage.run(400);
        try expect(stage.ragdoll().settled);
        stage.ragdoll().rise();
        stage.run(240);
        try expectEqual(components.RagdollState.animated, stage.ragdoll().state);
        try expect(try stage.lowestJoint() > -0.1);
    };
}

test "one that lies still sleeps on when its weight or what carries it is another" {
    for ([_]Change{ .weight, .capsule, .hero }) |change| {
        errdefer std.debug.print("\n{s}\n", .{@tagName(change)});
        const stage = try Stage.init(.climber);
        defer stage.deinit();
        stage.run(3);
        stage.ragdoll().fall();
        stage.run(400);
        try expect(stage.ragdoll().settled);
        const lay = stage.record().places;
        const count = stage.record().count;
        try change.make(stage);
        for (0..60) |_| {
            stage.tick();
            try expect(stage.ragdoll().settled);
            for (stage.record().parts[0..count]) |part| try expect(!part.body.isActive());
        }
        for (lay[0..count], stage.record().places[0..count]) |before, after| try expect(math.length3(before.at - after.at)[0] < 1e-3);
        // The body is what the game says it is by now.
        if (change == .weight) {
            var mass: f32 = 0;
            for (stage.record().parts[0..count]) |part| mass += 1 / part.body.getMotionProperties().getInverseMass();
            try std.testing.expectApproxEqRel(@as(f32, 140), mass, 0.01);
        }
        if (change == .hero) try expect(math.length3(world_matrices.positionOf(&stage.world, stage.model) - lay[0].at)[0] < 2);
    }
}

test "one that lies on a floor its new layer passes through falls through it" {
    const stage = try Stage.init(.climber);
    defer stage.deinit();
    var matrix = layers.fromManifest(std.testing.allocator,
        \\{"collision":{"layers":["default","corpses","ghosts"],"ignore":[["ghosts","default"]]}}
    );
    try expect(!matrix.collide(matrix.indexOf("ghosts").?, 0));
    stage.jolt().configure(stage.root(), matrix);
    stage.run(3);
    stage.ragdoll().fall();
    stage.run(400);
    try expect(stage.ragdoll().settled);
    setLayer(stage.ragdoll(), "corpses");
    stage.run(60);
    const lies = stage.record().places[0].at[1];
    try expect(lies > 0);
    setLayer(stage.ragdoll(), "ghosts");
    stage.run(60);
    try expect(stage.record().places[0].at[1] < lies - 2);
}
