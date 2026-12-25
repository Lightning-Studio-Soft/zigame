//! The stage carries an effect the way it wants to be carried, and a second
//! look sees the same thing.
const std = @import("std");
const stage_mod = @import("stage.zig");
const format = @import("format.zig");
const played = @import("played.zig");
const Transform = @import("../math/transform.zig").Transform;

const testing = std.testing;
const Stage = stage_mod.Stage;

fn put(stage: *Stage, name: []const u8, text: []const u8) !void {
    var why: format.Diag = .{};
    _ = stage.system.library.put(name, text, &why) catch |err| {
        std.debug.print("{s} refused: {s}\n", .{ name, why.message() });
        return err;
    };
}

test "effects: a stage swings a blade's effect, throws one that leaves a trail and keeps the rest still" {
    const stage = try Stage.create(testing.allocator, "", .day, 2);
    defer stage.destroy();
    try put(stage, "slash",
        \\{ "length": 0.5, "ribbons": [ { "name": "blade", "to": [0, 0.9, 0] } ] }
    );
    try put(stage, "comet",
        \\{ "length": 1, "loop": true, "emitters": [ { "name": "trail", "per_metre": 20, "life": 0.4 } ] }
    );
    try put(stage, "pop",
        \\{ "length": 0.2, "emitters": [ { "name": "bits", "burst": 12, "life": 0.4 } ] }
    );
    try testing.expect(!stage.begin("nothing", &.{}, 1, .auto, null));

    try testing.expect(stage.begin("slash", &.{}, 1, .auto, null));
    try testing.expectEqual(stage_mod.Motion.swing, stage.motion);
    const before = stage.world.getComponent(stage.carrier, Transform).?.position;
    stage.run(0.4);
    const after = stage.world.getComponent(stage.carrier, Transform).?.position;
    try testing.expect(before[1] > stage.height and after[1] < stage.height);
    try testing.expect(after[0] > 0.3 and before[0] < 0);

    try testing.expect(stage.begin("comet", &.{}, 1, .auto, null));
    try testing.expectEqual(stage_mod.Motion.fly, stage.motion);
    stage.run(0.5);
    try testing.expect(stage.world.getComponent(stage.carrier, Transform).?.position[0] > 0.5);
    try testing.expect(stage.goes());

    try testing.expect(stage.begin("pop", &.{}, 1, .auto, null));
    try testing.expectEqual(stage_mod.Motion.still, stage.motion);
    try testing.expectApproxEqAbs(@as(f32, 1.1), stage.height, 1e-6);
    stage.run(0.1);
    try testing.expect(stage.goes());
    stage.run(3);
    try testing.expect(!stage.goes());
}

test "effects: a rock from the sky is aimed at the ground, and a shower of them looked at from outside, in the light its blasts want" {
    const stage = try Stage.create(testing.allocator, "", .day, 2);
    defer stage.destroy();
    const known = &stage.system.library;
    try put(stage, "blast",
        \\{ "length": 0.3, "emitters": [ { "name": "fire", "burst": 1, "life": 1, "size": 3, "glow": 8 } ] }
    );
    try put(stage, "rock",
        \\{ "length": 0.1, "emitters": [ { "name": "rock", "burst": 1, "life": 2, "offset": [0, 12, 0], "speed": -10, "collide": "ground",
        \\  "on_hit": "die", "plays": { "effect": "blast", "size": [1, 2] } } ] }
    );
    try put(stage, "shower",
        \\{ "length": 2, "loop": true, "emitters": [ { "name": "sky", "rate": 2, "life": 0.05, "size": 0,
        \\  "shape": { "kind": "disc", "radius": 9 }, "plays": { "effect": "rock", "on": "birth" } } ] }
    );
    try put(stage, "rain",
        \\{ "length": 2, "loop": true, "emitters": [ { "name": "drops", "rate": 200, "life": 1, "size": 0.02,
        \\  "shape": { "kind": "disc", "radius": 9 } } ] }
    );
    const blast, const rock, const shower, const rain = .{ known.get("blast").?, known.get("rock").?, known.get("shower").?, known.get("rain").? };
    try testing.expectEqual(@as(f32, 0), stage_mod.heightFor(rock.definition, .still));
    // A ray comes out of a hand, not out of the floor.
    try testing.expect(stage_mod.heightFor(known.get("laser").?.definition, .still) > 1);
    try testing.expect(stage_mod.surrounds(rain.definition));
    try testing.expect(!stage_mod.surrounds(shower.definition));
    try testing.expectEqual(stage_mod.Light.day, stage_mod.lightFor(shower.definition));
    try testing.expectEqual(stage_mod.Light.dusk, stage_mod.lightOf(known, shower, 0));
    try testing.expectEqual(stage_mod.Light.day, stage_mod.lightOf(known, rain, 0));
    // As far and as long as all that follows from it.
    const whole = played.wholeOf(known, shower);
    try testing.expectApproxEqAbs(shower.reach + rock.reach + 2 * blast.reach, whole.reach, 1e-3);
    try testing.expectApproxEqAbs(shower.moves + rock.moves + blast.moves, whole.moves, 1e-3);
    // It is kept, and worked out anew when what it plays is another.
    const before = blast.moves;
    try put(stage, "blast",
        \\{ "length": 0.3, "emitters": [ { "name": "fire", "burst": 1, "life": 4, "size": 3, "glow": 8 } ] }
    );
    try testing.expectApproxEqAbs(whole.moves - before + known.get("blast").?.moves, played.wholeOf(known, shower).moves, 1e-3);
}

test "effects: a setting and a height given to the stage are used" {
    const stage = try Stage.create(testing.allocator, "", .bare, 2);
    defer stage.destroy();
    try testing.expect(stage.begin("fire", &.{.{ .name = "size", .value = .{ .number = 2 } }}, 7, .auto, 0.5));
    stage.run(0.1);
    const instance = stage.system.instances.items[0];
    try testing.expectEqual(@as(f32, 2), instance.size);
    try testing.expectEqual(@as(u32, 7), instance.seed);
    try testing.expectApproxEqAbs(@as(f32, 0.5), instance.place.position[1], 1e-6);
}
