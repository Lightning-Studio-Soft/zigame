//! **What a game hears of those who fall** (docs/PHYSICS.md → "Collision
//! events"): what touches a character is told of once as it begins and once as
//! it ends, whether the capsule it walks in does the touching or the body it
//! lies with, and whether that body sleeps or not.
const std = @import("std");
const math = @import("../math/vec.zig");
const world_mod = @import("../ecs/world.zig");
const components = @import("../components/mod.zig");
const fixture = @import("ragdoll_fixture.zig");

const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const Entity = world_mod.Entity;
const Stage = fixture.Stage;
const Transform = components.Transform;
const Vec = math.Vec;

/// What a script that listens hears of two things that touch.
const Ear = struct {
    one: Entity,
    other: Entity,
    began: u32 = 0,
    ended: u32 = 0,
    /// The step it last heard something in.
    at: u32 = 0,
    /// Words that don't follow from the one before: twice in, or twice out.
    twice: u32 = 0,

    fn listen(self: *Ear, stage: *Stage) void {
        for (stage.simulation.events()) |event| {
            const ours = (event.a == self.one and event.b == self.other) or (event.a == self.other and event.b == self.one);
            if (!ours) continue;
            self.at = stage.steps;
            if (event.began != (self.began == self.ended)) self.twice += 1;
            if (event.began) self.began += 1 else self.ended += 1;
        }
    }

    fn run(self: *Ear, stage: *Stage, count: usize) void {
        for (0..count) |_| {
            stage.tick();
            self.listen(stage);
        }
    }

    fn hears(self: *const Ear, began: u32, ended: u32) !void {
        if (self.began == began and self.ended == ended and self.twice == 0) return;
        std.debug.print("\n[touch] in {d}, out {d}, {d} of them twice, the last in step {d}; wanted in {d}, out {d}\n", .{ self.began, self.ended, self.twice, self.at, began, ended });
        return error.TestUnexpectedResult;
    }
};

/// A place that pushes nothing and tells who is in it.
fn addZone(stage: *Stage, at: Vec, half: Vec) !Entity {
    const zone = try stage.addBlock(at, half);
    stage.world.getComponentMut(zone, components.RigidBody).?.is_trigger = true;
    return zone;
}

test "who falls, sleeps and gets up in a zone went into it once, and comes out of it once" {
    for ([_]fixture.Who{ .climber, .fox }) |who| {
        const stage = try Stage.init(who);
        defer stage.deinit();
        const zone = try addZone(stage, math.vec3(0, 1, 0), math.vec3(3, 1.5, 3));
        var ear = Ear{ .one = zone, .other = stage.hero };
        ear.run(stage, 30);
        stage.ragdoll().fall();
        ear.run(stage, 370);
        try expect(stage.ragdoll().settled);
        try expect(stage.simulation.overlaps(zone, stage.hero));
        // A push wakes it where it lies.
        try expect(stage.simulation.applyImpulse(stage.hero, math.vec3(0, 20, 0)));
        ear.run(stage, 5);
        try expect(!stage.ragdoll().settled);
        ear.run(stage, 300);
        try expect(stage.ragdoll().settled);
        try ear.hears(1, 0);
        stage.ragdoll().rise();
        ear.run(stage, 240);
        try expectEqual(components.ragdoll_mod.State.animated, stage.ragdoll().state);
        try expect(stage.simulation.overlaps(zone, stage.hero));
        try ear.hears(1, 0);
        stage.world.getComponentMut(stage.hero, Transform).?.position = math.vec3(20, 0.9, 0);
        ear.run(stage, 5);
        try expect(!stage.simulation.overlaps(zone, stage.hero));
        try ear.hears(1, 1);
    }
}

test "who falls out of a zone is told out of it once, and in again on the way up" {
    const stage = try Stage.init(.climber);
    defer stage.deinit();
    // At its head's height, and not much wider.
    const zone = try addZone(stage, math.vec3(0, 1.65, 0), math.vec3(0.3, 0.15, 0.3));
    var ear = Ear{ .one = zone, .other = stage.hero };
    ear.run(stage, 10);
    try ear.hears(1, 0);
    stage.ragdoll().fall();
    ear.run(stage, 240);
    try expect(!stage.simulation.overlaps(zone, stage.hero));
    try ear.hears(1, 1);
    stage.ragdoll().rise();
    ear.run(stage, 240);
    try expect(stage.simulation.overlaps(zone, stage.hero));
    try ear.hears(2, 1);
}

test "a body with no capsule is told out of a zone as it stands up, and in as it falls" {
    const stage = try Stage.initBare(.climber);
    defer stage.deinit();
    const zone = try addZone(stage, math.vec3(0, 1, 0), math.vec3(3, 1.5, 3));
    var ear = Ear{ .one = zone, .other = stage.hero };
    ear.run(stage, 10);
    // Standing it is nothing to the simulation.
    try ear.hears(0, 0);
    stage.ragdoll().fall();
    ear.run(stage, 240);
    try ear.hears(1, 0);
    stage.ragdoll().rise();
    ear.run(stage, 240);
    try ear.hears(1, 1);
}

test "a thing that takes the number of one that is gone is told of anew" {
    const stage = try Stage.init(.climber);
    defer stage.deinit();
    const first = try stage.addBlock(math.vec3(0, 0.1, 0), math.vec3(2, 0.1, 2));
    stage.world.getComponentMut(stage.hero, Transform).?.position = math.vec3(0, 1.1, 0);
    stage.run(5);
    stage.ragdoll().fall();
    var ear = Ear{ .one = first, .other = stage.hero };
    ear.run(stage, 90);
    try expect(ear.began > 0 and stage.simulation.overlaps(first, stage.hero));
    stage.world.destroyEntity(first);
    const second = try stage.addBlock(math.vec3(0, 0.1, 0), math.vec3(2, 0.1, 2));
    try expectEqual(first, second);
    var again = Ear{ .one = second, .other = stage.hero };
    again.run(stage, 30);
    try again.hears(1, 0);
    try expect(stage.simulation.overlaps(second, stage.hero));
    _ = stage.simulation.shiftBody(stage.hero, math.vec3(0, 6, 0));
    stage.world.getComponentMut(stage.hero, Transform).?.position += math.vec3(0, 6, 0);
    again.run(stage, 10);
    try again.hears(1, 1);
}

test "what no longer carries one who fell is told out, and what carries it now in" {
    const stage = try Stage.init(.climber);
    defer stage.deinit();
    const zone = try addZone(stage, math.vec3(0, 1, 0), math.vec3(3, 1.5, 3));
    var hero = Ear{ .one = zone, .other = stage.hero };
    var model = Ear{ .one = zone, .other = stage.model };
    hero.run(stage, 5);
    stage.ragdoll().fall();
    hero.run(stage, 60);
    try hero.hears(1, 0);
    stage.world.removeComponent(stage.hero, components.CharacterBody);
    for (0..5) |_| {
        stage.tick();
        hero.listen(stage);
        model.listen(stage);
    }
    try hero.hears(1, 1);
    try model.hears(1, 0);
}

/// Everything a simulation goes on from: its own state, and what the world has
/// of the one who falls.
const Moment = struct {
    state: []u8,
    ragdoll: components.Ragdoll,
    stands: Transform,
    step: u32,

    fn of(stage: *Stage) !Moment {
        return .{
            .state = try stage.simulation.saveState(allocator),
            .ragdoll = stage.ragdoll().*,
            .stands = stage.world.getComponent(stage.hero, Transform).?.*,
            .step = stage.steps,
        };
    }

    fn back(self: *const Moment, stage: *Stage) !void {
        try stage.simulation.restoreState(self.state);
        stage.ragdoll().* = self.ragdoll;
        stage.world.getComponentMut(stage.hero, Transform).?.* = self.stands;
        stage.steps = self.step;
        const again = try stage.simulation.saveState(allocator);
        defer allocator.free(again);
        try std.testing.expectEqualSlices(u8, self.state, again);
    }
};

test "what is known of who touches what goes back with the simulation" {
    const stage = try Stage.init(.climber);
    defer stage.deinit();
    // One at its head's height, which it falls out of, and one it lies in.
    const high = try addZone(stage, math.vec3(0, 1.65, 0), math.vec3(0.3, 0.15, 0.3));
    const wide = try addZone(stage, math.vec3(0, 1, 0), math.vec3(3, 1.5, 3));
    stage.run(10);
    stage.ragdoll().fall();
    // As its body is there first, and long after it came to rest.
    for ([_]usize{ 2, 380 }, [_]u32{ 0, 1 }) |steps, out| {
        stage.run(steps);
        const then = try Moment.of(stage);
        defer allocator.free(then.state);
        try expect(then.ragdoll.state == .limp and then.ragdoll.settled == (out == 1));
        var heard: [2]u32 = undefined;
        for (&heard) |*at| {
            var falls_out = Ear{ .one = high, .other = stage.hero, .began = 1, .ended = out };
            var lies_in = Ear{ .one = wide, .other = stage.hero, .began = 1 };
            // What sleeps wakes, and meets again what it lies in.
            if (then.ragdoll.settled) try expect(stage.simulation.applyImpulse(stage.hero, math.vec3(0, 20, 0)));
            for (0..120) |_| {
                stage.tick();
                falls_out.listen(stage);
                lies_in.listen(stage);
            }
            try falls_out.hears(1, 1);
            try lies_in.hears(1, 0);
            at.* = falls_out.at;
            try then.back(stage);
        }
        try expectEqual(heard[0], heard[1]);
    }
}
