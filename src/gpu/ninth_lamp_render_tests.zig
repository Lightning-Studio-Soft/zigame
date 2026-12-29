//! **A ninth lamp doesn't shine through the walls** where light bounces, with nothing set
//! (docs/RENDERING.md → "More lights with shadows"; `lamp_count.zig`).
const std = @import("std");
const components = @import("../components/mod.zig");
const math = @import("../math/vec.zig");
const Entity = @import("../ecs/world.zig").Entity;
const Live = @import("light_follow_tests.zig").Live;
const Studio = @import("effects_studio.zig").Studio;
const painted = @import("light_follow_tests.zig").painted;
const Transform = @import("../math/transform.zig").Transform;

const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

/// A room with a doorway, a weak lamp in it and `outside` strong ones around it, under a night sky.
const Room = struct {
    live: *Live,
    sky: Entity,
    lamps: [16]Entity = undefined,

    fn init(outside: usize) !Room {
        const live = try Live.init();
        errdefer live.deinit();
        const plaster = painted(.{ 0.75, 0.72, 0.68 }, 0.95);
        _ = try live.build(.{ -18, -0.3, -18 }, .{ 18, 0, 18 }, painted(.{ 0.3, 0.29, 0.26 }, 0.95));
        for ([_][2][3]f32{
            .{ .{ -3.2, 0, -6.2 }, .{ -3, 2.8, 0.2 } }, .{ .{ 3, 0, -6.2 }, .{ 3.2, 2.8, 0.2 } },
            .{ .{ -3, 0, -6.2 }, .{ 3, 2.8, -6 } },     .{ .{ -3.2, 2.8, -6.2 }, .{ 3.2, 3, 0.2 } },
            .{ .{ -3, 0, 0 }, .{ -0.5, 2.8, 0.2 } },    .{ .{ 0.5, 0, 0 }, .{ 3, 2.8, 0.2 } },
            .{ .{ -0.5, 2.1, 0 }, .{ 0.5, 2.8, 0.2 } },
        }) |wall| _ = try live.build(wall[0], wall[1], plaster);
        var room = Room{ .live = live, .sky = try live.world.createEntity() };
        try live.world.setComponent(room.sky, components.Environment, .{ .sky = .color, .sky_color = .{ 0.005, 0.005, 0.01, 1 }, .bounced_light = .low });
        room.lamps[0] = try room.lamp(.{ 1.5, 2.4, -4.5 }, 3);
        for (room.lamps[1..][0..outside], 0..) |*one, index| {
            const angle = @as(f32, @floatFromInt(index)) * std.math.tau / @as(f32, @floatFromInt(outside));
            one.* = try room.lamp(.{ @cos(angle) * 6, 2.4, @sin(angle) * 6 - 3 }, 12);
        }
        room.stand(0);
        return room;
    }

    fn deinit(self: *Room) void {
        self.live.deinit();
    }

    fn lamp(self: *Room, at: [3]f32, intensity: f32) !Entity {
        const entity = try self.live.lampAt(at, .{ 1, 0.85, 0.65 }, intensity);
        const light = self.live.world.getComponentMut(entity, components.LightComponent).?;
        light.range = 14;
        light.cast_shadows = true;
        return entity;
    }

    /// From the far wall towards the door, 0 to 1.
    fn stand(self: *Room, way: f32) void {
        self.live.from = .lookingAt(math.vec3(0.4 - 0.2 * way, 1.6 - 0.1 * way, -5.4 + 2.4 * way), math.vec3(0.7 * way, 1.1 + 0.5 * way, 0));
    }

    /// How many lamps have their maps in the atlas; null: all have maps of their own.
    fn inAtlas(self: *Room) !?usize {
        try self.live.frames(1);
        const maps = &self.live.renderer.shadow_maps;
        return if (maps.atlas_active) maps.lamps.len else null;
    }

    fn settings(self: *Room) *components.Environment {
        return self.live.world.getComponentMut(self.sky, components.Environment).?;
    }
};

test "nine lamps around a room: no wall jumps while the camera walks to the door" {
    var room = try Room.init(8);
    defer room.deinit();
    try room.live.frames(90);
    const steps = 48;
    var last = try room.live.shown();
    defer allocator.free(last);
    var most: usize = 0;
    var at: usize = 0;
    for (1..steps + 1) |step| {
        room.stand(@as(f32, @floatFromInt(step)) / steps);
        try room.live.frames(1);
        const now = try room.live.shown();
        var jumped: usize = 0;
        for (0..now.len / 4) |pixel| {
            var far: u8 = 0;
            for (now[pixel * 4 ..][0..3], last[pixel * 4 ..][0..3]) |one, other| far = @max(far, @max(one, other) - @min(one, other));
            jumped += @intFromBool(far > 10);
        }
        if (jumped > most) {
            most = jumped;
            at = step;
        }
        allocator.free(last);
        last = now;
    }
    const share = @as(f32, @floatFromInt(most)) / @as(f32, @floatFromInt(last.len / 4));
    errdefer std.debug.print("\nstep {d} of {d}: {d:.1} % of the picture jump by more than 10 of 255\n", .{ at, steps, share * 100 });
    // The edges of what the camera walks past. A lamp that begins to shine through a wall is half of it.
    try expect(share < 0.15);
}

test "what a scene holds decides who gets a shadow, and a number that is set wins" {
    var room = try Room.init(7);
    defer room.deinit();
    // Eight: everything as it is without bounced light.
    try expectEqual(null, try room.inAtlas());
    const ninth = try room.lamp(.{ 0, 2.4, 9 }, 12);
    try expectEqual(9, try room.inAtlas());
    // One that goes out keeps its place, or the others' shadows would change with its switch.
    room.live.world.getComponentMut(ninth, components.LightComponent).?.intensity = 0;
    try expectEqual(8, try room.inAtlas());
    // Nor do they when it is gone: the next comes with the next shot, or the next part of the level.
    room.live.world.destroyEntity(ninth);
    try expectEqual(8, try room.inAtlas());
    room.settings().shadow_lights = 3;
    try expectEqual(3, try room.inAtlas());
    room.settings().shadow_lights = 0;
    room.settings().bounced_light = .off;
    try expectEqual(null, try room.inAtlas());
}

/// So many lamps in a row, and a fire on each side: one of its two lights casts shadows.
const Fires = struct {
    studio: Studio,
    const fire =
        \\{"length": 9, "loop": true, "lights": [{"name": "glow", "color": "#ffaa55", "strength": 20, "range": 6}, {"name": "blaze", "strength": 5, "range": 6, "shadows": true}]}
    ;
    const sides = [2]f32{ -3, 3 };

    fn init(lamps: usize, burning: usize) !Fires {
        var studio = try Studio.init(.none);
        errdefer studio.deinit();
        studio.world.getComponentMut(studio.sun, components.Environment).?.bounced_light = .low;
        for (0..lamps) |index| {
            const lamp = try studio.world.createEntity();
            try studio.world.setComponent(lamp, Transform, .{ .position = math.vec3(@as(f32, @floatFromInt(index)) - 4, 3, -2) });
            try studio.world.setComponent(lamp, components.LightComponent, .{ .kind = .point, .intensity = 3, .range = 6 });
        }
        try studio.put("fire", fire);
        for (sides[0..burning]) |side| _ = try studio.play(&.{ .name = "fire", .place = .{ .position = .{ side, 1, 1 } } });
        studio.run(4);
        return .{ .studio = studio };
    }

    fn deinit(self: *Fires) void {
        self.studio.deinit();
    }

    /// Look on from `across`, and say how many lamps have their maps in the atlas.
    fn seenFrom(self: *Fires, across: f32) !?usize {
        self.studio.eye = .lookingAt(math.vec3(across, 2, 7), math.vec3(across / 4, 1, 0));
        for (0..2) |_| try self.studio.frame(64, 48);
        const maps = &self.studio.renderer.shadow_maps;
        return if (maps.atlas_active) maps.lamps.len else null;
    }

    /// Who the light that casts shadows is, of the one fire on that side.
    fn nameOf(self: *Fires, side: f32) !Entity {
        for (self.studio.renderer.shadow_maps.lamps) |*lamp| if (lamp.position[2] > 0 and lamp.position[0] * side > 0) return lamp.entity;
        return error.NoShadow;
    }
};

test "a fire's light doesn't take the lamps' shadows away" {
    // The nine, and the light of the fire that casts shadows.
    var nine = try Fires.init(9, 1);
    defer nine.deinit();
    try expectEqual(10, try nine.seenFrom(0));
}

test "a fire that casts shadows is a ninth lamp beside eight" {
    var eight = try Fires.init(8, 0);
    defer eight.deinit();
    try expectEqual(null, try eight.seenFrom(0));
    _ = try eight.studio.play(&.{ .name = "fire", .place = .{ .position = .{ 0, 1, 1 } } });
    eight.studio.run(4);
    try expectEqual(9, try eight.seenFrom(0));
}

test "a fire keeps its own shadow map, whichever fire is nearer or burns beside it" {
    var fires = try Fires.init(9, 2);
    defer fires.deinit();
    try expectEqual(11, try fires.seenFrom(-4));
    const names = [2]Entity{ try fires.nameOf(-1), try fires.nameOf(1) };
    try expect(names[0] != names[1]);
    // The nearer one comes first in a picture's list of lights.
    try expectEqual(11, try fires.seenFrom(4));
    for (names, Fires.sides) |name, side| try expectEqual(name, try fires.nameOf(side));
    // And a third, nearer than both.
    _ = try fires.studio.play(&.{ .name = "fire", .place = .{ .position = .{ 0, 1, 4 } } });
    fires.studio.run(4);
    try expectEqual(12, try fires.seenFrom(4));
    for (names, Fires.sides) |name, side| try expectEqual(name, try fires.nameOf(side));
}

test "a fire that loops keeps its shadow map from round to round" {
    var fires = try Fires.init(9, 0);
    defer fires.deinit();
    try fires.studio.put("candle",
        \\{"length": 0.5, "loop": true, "lights": [{"name": "flame", "strength": 5, "range": 6, "shadows": true}]}
    );
    _ = try fires.studio.play(&.{ .name = "candle", .place = .{ .position = .{ 2, 1, 1 } } });
    fires.studio.run(4);
    try expectEqual(10, try fires.seenFrom(0));
    const name = try fires.nameOf(1);
    // Four rounds.
    for (0..20) |step| {
        errdefer std.debug.print("\nafter {d} ticks\n", .{(step + 1) * 6});
        fires.studio.run(6);
        try expectEqual(10, try fires.seenFrom(0));
        try expectEqual(name, try fires.nameOf(1));
    }
}
