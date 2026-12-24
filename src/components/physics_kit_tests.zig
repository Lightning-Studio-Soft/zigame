//! The physics kit's components as data (docs/PHYSICS.md → "The physics
//! kit"): their descriptors, their string helpers, and the `broke` event a
//! `Breakable` emits once through the behaviour phase.
const std = @import("std");
const components = @import("mod.zig");
const support = @import("behaviour_test_support.zig");
const Transform = @import("../math/transform.zig").Transform;

const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

test "the kit's components describe every field they save and nothing runtime" {
    try expectEqual(@as(usize, 5), components.active_ragdoll_meta.fields.len);
    try expectEqual(@as(usize, 4), components.grab_meta.fields.len);
    try expectEqual(@as(usize, 5), components.breakable_meta.fields.len);
    try expectEqual(@as(usize, 11), components.rope_meta.fields.len);
    try expectEqual(@as(usize, 9), components.impact_sound_meta.fields.len);
    try expectEqualStrings("Physics", components.active_ragdoll_meta.category);
    try expectEqualStrings("Audio", components.impact_sound_meta.category);
    // The tables: a Breakable's reactions, an ImpactSound's pairs.
    try expectEqual(@as(usize, 1), components.breakable_meta.rows.len);
    try expectEqual(@as(usize, 1), components.impact_sound_meta.rows.len);
    try expectEqualStrings("pairs", components.impact_sound_meta.rows[0].name);
}

test "the string fields keep their text and answer their defaults" {
    var breakable = components.Breakable{};
    breakable.setPieces("assets/wall.glb");
    try expectEqualStrings("assets/wall.glb", breakable.getPieces());
    var rope = components.Rope{};
    try expectEqualStrings("black", rope.getMaterial());
    rope.setMaterial("gold");
    try expectEqualStrings("gold", rope.getMaterial());
    var sound = components.ImpactSound{};
    try expectEqualStrings("default", sound.getMaterial());
    try expectEqualStrings("sfx", sound.getBus());
    sound.setMaterial("wood");
    sound.setClip("assets/thud.wav");
    sound.setBus("world");
    try expectEqualStrings("wood", sound.getMaterial());
    try expectEqualStrings("assets/thud.wav", sound.getClip());
    try expectEqualStrings("world", sound.getBus());
    sound.pairs[0].setOther("Stone");
    sound.pairs[0].setClip("assets/clack.wav");
    sound.pair_count = 1;
    try expect(sound.pairFor("stone") != null);
    try expectEqualStrings("assets/clack.wav", sound.pairFor("stone").?.getClip());
    try expect(sound.pairFor("metal") == null);
}

test "a Breakable or a Joint that is whole again says so when it breaks anew" {
    // A client's player breaks it, the host says no, and breaks it later.
    inline for (.{ components.Breakable, components.Joint }) |Component| {
        var fixture = try support.Fixture.init();
        defer fixture.deinit();
        const thing = try fixture.world.createNamedEntity("Wall");
        try fixture.world.setComponent(thing, Transform, .{});
        try fixture.world.setComponent(thing, Component, .{});
        for (1..3) |times| {
            fixture.world.getComponentMut(thing, Component).?.broken = true;
            fixture.run(3);
            var said: usize = 0;
            for (fixture.recorder.seen.items) |event| said += @intFromBool(std.mem.eql(u8, event.topic(), "broke"));
            try expectEqual(times, said);
            fixture.world.getComponentMut(thing, Component).?.broken = false;
            fixture.run(3);
        }
    }
}

test "a Breakable that broke emits broke once through the behaviour phase" {
    var fixture = try support.Fixture.init();
    defer fixture.deinit();
    const wall = try fixture.world.createNamedEntity("Wall");
    try fixture.world.setComponent(wall, Transform, .{});
    try fixture.world.setComponent(wall, components.Breakable, .{});
    fixture.run(2);
    try expect(!fixture.recorder.sawTopic("broke"));
    // The kit marks it (a hit past the threshold); the phase announces it.
    fixture.world.getComponentMut(wall, components.Breakable).?.broken = true;
    fixture.world.getComponentMut(wall, components.Breakable).?.impulse = 31;
    fixture.run(3);
    try expect(fixture.recorder.sawTopic("broke"));
    var count: usize = 0;
    for (fixture.recorder.seen.items) |event| {
        if (std.mem.eql(u8, event.topic(), "broke")) {
            count += 1;
            try expectEqual(wall, event.source);
            try std.testing.expectApproxEqAbs(@as(f64, 31), event.number, 1e-6);
        }
    }
    try expectEqual(@as(usize, 1), count);
}
