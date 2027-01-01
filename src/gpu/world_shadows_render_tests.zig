//! **A picture lit through the kept shadow maps is the picture with every map
//! drawn anew** (docs/RENDERING.md → "Kept shadow maps"). Two renderers draw one
//! world, one of them with `keep_shadow_maps` off, while casters come, go, move
//! and change under lights that stand still; and in a frame where nothing did,
//! no map is drawn at all. `kept_draws_render_tests.zig` holds the kept maps to
//! the old ones too, through its table of changes and its flights.
const std = @import("std");
const headless = @import("headless.zig");
const reference_picture = @import("reference_picture.zig");
const shadow_casters = @import("shadow_casters.zig");
const world_renderer = @import("world_renderer.zig");
const World = @import("../ecs/world.zig").World;
const Entity = @import("../ecs/world.zig").Entity;
const components = @import("../components/mod.zig");
const Transform = @import("../math/transform.zig").Transform;
const math = @import("../math/vec.zig");

const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const WorldRenderer = world_renderer.WorldRenderer;

const width = 160;
const height = 120;

const Rig = struct {
    device: *headless.HeadlessDevice,
    world: World,
    /// `[0]` keeps its maps, `[1]` keeps none, and `[2]` looks shadows up where
    /// `[0]` does but draws every map whole. In `[3]` the GPU alone says which casters
    /// are in a map, however few, and brings every changed row.
    renderers: [4]WorldRenderer,
    targets: [4]world_renderer.ColorTarget,
    /// The camera moved: the maps `[1]` draws are fitted to it anew, and their
    /// texels are not to the last digit where they were.
    flown: bool = false,
    view: world_renderer.EntityCamera = .lookingAt(.{ 0, 7, 11, 1 }, .{ 0, 0, 0, 1 }),
    time: f32 = 0,
    sun: Entity = undefined,
    crates: [24]Entity = undefined,
    environment: ?Entity = null,

    fn create() !*Rig {
        const device = try headless.sharedDevice();
        const rig = try allocator.create(Rig);
        errdefer allocator.destroy(rig);
        rig.* = .{ .device = device, .world = World.init(allocator), .renderers = undefined, .targets = undefined };
        for (&rig.renderers, &rig.targets) |*renderer, *target| {
            renderer.* = WorldRenderer.init(allocator, device.device, device.queue);
            target.* = try .create(device.device, width, height);
        }
        rig.renderers[1].keep_shadow_maps = false;
        rig.renderers[2].shadow_maps.whole = true;
        rig.renderers[3].warmShadowMaps();
        rig.renderers[3].shadow_maps.drawer.?.few = 0;
        rig.renderers[3].kept.gather.?.most_near = 0;
        return rig;
    }

    fn destroy(self: *Rig) void {
        for (&self.renderers) |*renderer| renderer.deinit();
        for (&self.targets) |*target| target.deinit();
        self.world.deinit();
        allocator.destroy(self);
    }

    fn mesh(self: *Rig, name: []const u8, position: [3]f32, scale: [3]f32) !Entity {
        const entity = try self.world.createEntity();
        try self.world.setComponent(entity, Transform, .{
            .position = math.vec3(position[0], position[1], position[2]),
            .scale = math.vec3(scale[0], scale[1], scale[2]),
        });
        var renderer = components.MeshRenderer{};
        renderer.setMesh(name);
        renderer.setMaterial("white");
        try self.world.setComponent(entity, components.MeshRenderer, renderer);
        return entity;
    }

    fn light(self: *Rig, position: [3]f32, of: components.LightComponent) !Entity {
        const entity = try self.world.createEntity();
        var made = of;
        made.cast_shadows = true;
        var place = Transform.ident.withRotation(math.vec3(1, 0, 0), -std.math.pi / 2.0);
        place.position = math.vec3(position[0], position[1], position[2]);
        try self.world.setComponent(entity, Transform, place);
        try self.world.setComponent(entity, components.LightComponent, made);
        return entity;
    }

    /// A floor with crates on it under a sun, two lamps and a spot.
    fn furnish(self: *Rig, cascades: u32) !void {
        _ = try self.mesh("cube", .{ 0, -0.25, 0 }, .{ 24, 0.5, 24 });
        for (&self.crates, 0..) |*crate, index| {
            const across: f32 = @floatFromInt(index % 6);
            const along: f32 = @floatFromInt(index / 6);
            crate.* = try self.mesh(if (index % 2 == 0) "cube" else "sphere", .{ across * 2 - 5, 0.6, along * 2.4 - 4 }, .{ 0.8, 1.2, 0.8 });
        }
        self.sun = try self.light(.{ 0, 0, 0 }, .{ .kind = .directional, .intensity = 1.5, .shadow_cascades = cascades });
        self.placeOf(self.sun).* = Transform.ident.withRotation(math.vec3(1, 0.3, 0), -1.0);
        _ = try self.light(.{ -3.1, 3, 0.3 }, .{ .kind = .point, .intensity = 12, .range = 9 });
        _ = try self.light(.{ 3.2, 2.5, 2.1 }, .{ .kind = .point, .intensity = 12, .range = 9 });
        _ = try self.light(.{ 0.4, 5, -1.2 }, .{ .kind = .spot, .intensity = 25, .range = 12 });
    }

    /// Megabytes for the maps' second pictures.
    fn allow(self: *Rig, memory: u32) !void {
        if (self.environment == null) self.environment = try self.world.createEntity();
        try self.world.setComponent(self.environment.?, components.Environment, .{ .shadow_memory = memory });
    }

    fn placeOf(self: *Rig, entity: Entity) *Transform {
        return self.world.getComponentMut(entity, Transform).?;
    }

    fn move(self: *Rig, entity: Entity, by: [3]f32) void {
        const place = self.placeOf(entity);
        place.position += math.vec3(by[0], by[1], by[2]);
    }

    fn look(self: *Rig, from: [3]f32, at: [3]f32) void {
        self.flown = true;
        self.view = .lookingAt(.{ from[0], from[1], from[2], 1 }, .{ at[0], at[1], at[2], 1 });
    }

    /// Draw the world both ways. The kept maps' passes that were drawn.
    fn draw(self: *Rig, pictures: *[4][]u8) !u64 {
        const before = self.renderers[0].shadow_maps.drawnPasses();
        self.time += 1.0 / 60.0;
        for (&self.renderers, &self.targets, pictures) |*renderer, *target, *picture| {
            try renderer.renderWithSettings(&self.world, self.view.camera(), target, self.time, .{});
            picture.* = try headless.readback(allocator, self.device.instance, self.device.device, self.device.queue, target);
        }
        return self.renderers[0].shadow_maps.drawnPasses() - before;
    }

    fn frame(self: *Rig, what: []const u8) !u64 {
        var pictures: [4][]u8 = undefined;
        const passes = try self.draw(&pictures);
        defer for (pictures) |picture| allocator.free(picture);
        errdefer std.debug.print("\n[kept shadows] {s}\n", .{what});
        try reference_picture.expectSame(pictures[0], pictures[2]);
        try reference_picture.expectExact(self.device.repeats, pictures[0], pictures[3]);
        if (!self.flown) {
            try reference_picture.expectSame(pictures[0], pictures[1]);
        } else try reference_picture.expectClose(.{ .pixels = pictures[0], .width = width, .height = height }, .{ .pixels = pictures[1], .width = width, .height = height });
        return passes;
    }

    fn settle(self: *Rig) !void {
        for (0..shadow_casters.rest_frames + 16) |_| if (try self.frame("settling") == 0) return;
        return error.NeverSettled;
    }
};

test "kept shadows: a world that stands still draws no shadow map, whatever changed it before" {
    for ([_]u32{ 1, 3 }) |cascades| {
        const rig = try Rig.create();
        defer rig.destroy();
        try rig.furnish(cascades);
        // The sun's cascades, two lamps' faces and the spot.
        try expectEqual(cascades + 13, try rig.frame("the first frame"));
        try expectEqual(0, try rig.frame("the second"));
        try expectEqual(0, try rig.frame("the third"));

        rig.move(rig.crates[8], .{ 0.4, 0, 0.3 });
        try expect(try rig.frame("one moved") > 0);
        try rig.settle();
        rig.world.getComponentMut(rig.crates[9], components.MeshRenderer).?.visible = false;
        try expect(try rig.frame("one is hidden") > 0);
        try expectEqual(0, try rig.frame("and stays so"));
        rig.world.getComponentMut(rig.crates[9], components.MeshRenderer).?.visible = true;
        try expect(try rig.frame("it shows again") > 0);
        rig.world.destroyEntity(rig.crates[10]);
        try expect(try rig.frame("one is gone") > 0);
        const other = try rig.mesh("cylinder", .{ 1, 1.4, 0.2 }, .{ 1, 1, 1 });
        try expect(try rig.frame("another came") > 0);
        rig.world.getComponentMut(other, components.MeshRenderer).?.setMesh("cube");
        try expect(try rig.frame("it has another mesh") > 0);
        rig.world.getComponentMut(other, components.MeshRenderer).?.cast_shadows = false;
        try expect(try rig.frame("it throws none") > 0);
        try rig.settle();
        // Away, a caster changes unseen, and back.
        rig.look(.{ 0, 7, 11 }, .{ 0, 9, 40 });
        _ = try rig.frame("looking away");
        rig.move(rig.crates[2], .{ 0, 0.9, 0 });
        _ = try rig.frame("one moved behind the camera");
        rig.look(.{ 0, 7, 11 }, .{ 0, 0, 0 });
        _ = try rig.frame("looking back");
        try rig.settle();
    }
}

test "kept shadows: a lamp that moves draws its own maps alone" {
    const rig = try Rig.create();
    defer rig.destroy();
    try rig.furnish(1);
    _ = try rig.frame("the first frame");
    const lamp = try rig.light(.{ 0, 2.4, 3 }, .{ .kind = .point, .intensity = 9, .range = 8 });
    try expectEqual(6, try rig.frame("a third lamp"));
    rig.move(lamp, .{ 0.3, 0, 0 });
    try expectEqual(6, try rig.frame("it moved"));
    // The nearest lamp matters most, and comes first: each keeps its own maps.
    for (0..12) |step| {
        const angle = @as(f32, @floatFromInt(step)) * 0.5;
        rig.look(.{ @sin(angle) * 11, 7, @cos(angle) * 11 }, .{ 0, 0, 0 });
        try expect(try rig.frame("the camera goes round") <= 1);
    }
}

test "kept shadows: things that move all the time are over those that don't" {
    // With a second picture of what stands still, with none for want of
    // memory, and with none because it isn't worth it.
    for ([_]u64{ 1, 1, std.math.maxInt(u64) }, [_]u32{ 1024, 0, 1024 }) |worth, memory| {
        const rig = try Rig.create();
        defer rig.destroy();
        rig.renderers[0].shadow_maps.worth_a_back = worth;
        try rig.furnish(2);
        try rig.allow(memory);
        for (0..rig.crates.len * 3) |step| {
            const angle = @as(f32, @floatFromInt(step)) * 0.21;
            rig.move(rig.crates[7], .{ @sin(angle) * 0.2, 0, @cos(angle) * 0.2 });
            rig.move(rig.crates[14], .{ 0, @sin(angle) * 0.1, 0 });
            if (step == 20) rig.world.destroyEntity(rig.crates[15]);
            if (step == 40) rig.move(rig.crates[1], .{ 0.5, 0, 0 });
            _ = try rig.frame("two on the move");
        }
        try expectEqual(worth == 1 and memory > 0, rig.renderers[0].shadow_maps.backBytes() > 0);
    }
}

test "kept shadows: a light that goes away gives back the second pictures of its maps" {
    const rig = try Rig.create();
    defer rig.destroy();
    const maps = &rig.renderers[0].shadow_maps;
    maps.worth_a_back = 1;
    maps.rest = 3;
    try rig.furnish(1);
    try rig.allow(1024);
    const lamp = try rig.light(.{ -3, 3.5, -1.5 }, .{ .kind = .point, .intensity = 12, .range = 9 });
    for (0..6) |step| {
        rig.move(rig.crates[7], .{ if (step % 2 == 0) 0.1 else -0.1, 0, 0 });
        _ = try rig.frame("under three lamps");
    }
    const lit = maps.backBytes();
    rig.world.destroyEntity(lamp);
    for (0..8) |step| {
        rig.move(rig.crates[7], .{ if (step % 2 == 0) 0.1 else -0.1, 0, 0 });
        _ = try rig.frame("one lamp is gone");
    }
    const left = maps.backBytes();
    try expect(left > 0 and left < lit);
    // And maps that are not kept any more need none at all.
    rig.renderers[0].keep_shadow_maps = false;
    for (0..5) |_| _ = try rig.frame("nothing is kept");
    try expectEqual(0, maps.backBytes());
}

test "kept shadows: the second pictures stay within their memory, the sun's near cascades first" {
    const rig = try Rig.create();
    defer rig.destroy();
    const maps = &rig.renderers[0].shadow_maps;
    maps.worth_a_back = 1;
    try rig.furnish(2);
    var first: usize = 0;
    // One map of the sun's takes 64 MB.
    for ([_]u32{ 1024, 64, 0, 64 }) |memory| {
        try rig.allow(memory);
        for (0..4) |step| {
            rig.move(rig.crates[7], .{ if (step % 2 == 0) 0.1 else -0.1, 0, 0 });
            _ = try rig.frame("with so much memory");
            try expect(maps.backBytes() <= @as(u64, memory) << 20);
        }
        if (memory == 1024) {
            first = for (&maps.backs, 0..) |*back, map| {
                if (back.* != null) break map;
            } else return error.NoSecondPicture;
            try expect(first < 2 and maps.backBytes() > 64 << 20);
        } else try expectEqual(memory == 64, maps.backs[first] != null);
    }
}

test "kept shadows: the lists of a crowded frame are given back" {
    const rig = try Rig.create();
    defer rig.destroy();
    const maps = &rig.renderers[0].shadow_maps;
    maps.rest = 3;
    try rig.furnish(2);
    for (0..40) |index| {
        const across: f32 = @floatFromInt(index % 10);
        const along: f32 = @floatFromInt(index / 10);
        _ = try rig.mesh("cube", .{ across - 4.5, 0.15, along * 1.7 - 3 }, .{ 0.3, 0.3, 0.3 });
    }
    _ = try rig.frame("all of it is new");
    try expect(maps.drawer.?.listed.capacity > 256);
    try rig.settle();
    for (0..6) |_| _ = try rig.frame("nothing moves");
    try expectEqual(0, maps.drawer.?.listed.capacity);
    rig.move(rig.crates[3], .{ 0.2, 0, 0 });
    try expect(try rig.frame("something moves again") > 0);
}

test "kept shadows: casters past the first 256 have their shadows too" {
    const rig = try Rig.create();
    defer rig.destroy();
    const maps = &rig.renderers[0].shadow_maps;
    try rig.furnish(1);
    for (0..280) |index| {
        const across: f32 = @floatFromInt(index % 20);
        const along: f32 = @floatFromInt(index / 20);
        _ = try rig.mesh("cube", .{ across * 0.6 - 5.7, 0.2, along * 0.7 - 4.5 }, .{ 0.15, 0.4, 0.15 });
    }
    try rig.settle();
    try expect(maps.drawer.?.groups.items.len > 1);
    maps.forget();
    _ = try rig.frame("every map anew, of two groups");
    for (0..3) |_| {
        rig.move(rig.crates[7], .{ 0.1, 0, 0 });
        _ = try rig.frame("one moves among them");
    }
}

test "kept shadows: casters that don't fit in one buffer of lists are drawn in rounds" {
    const rig = try Rig.create();
    defer rig.destroy();
    const maps = &rig.renderers[0].shadow_maps;
    try rig.furnish(2);
    try rig.settle();
    rig.move(rig.crates[7], .{ 0.1, 0, 0 });
    _ = try rig.frame("one moves");
    var drawn: [2]u64 = undefined;
    for (&drawn, [_]usize{ maps.drawer.?.most_listed, 1 }) |*passes, most| {
        maps.drawer.?.most_listed = most;
        maps.forget();
        rig.move(rig.crates[7], .{ 0.1, 0, 0 });
        passes.* = try rig.frame("every map anew");
    }
    // What moves in a map is drawn in a pass after what stands still there.
    try expect(drawn[1] > drawn[0]);
    maps.worth_a_back = 1;
    for (0..4) |_| {
        rig.move(rig.crates[7], .{ 0.1, 0, 0 });
        _ = try rig.frame("over a second picture, in rounds");
    }
}

/// Ask for so many lamps with shadows (`Environment.shadow_lights`).
fn askFor(rig: *Rig, count: u32) !Entity {
    const entity = try rig.world.createEntity();
    try rig.world.setComponent(entity, components.Environment, .{ .shadow_lights = count });
    // Every light gets what it needs at once, so both ways draw the same ones.
    for (&rig.renderers) |*renderer| renderer.shadow_maps.budget = std.math.maxInt(u64);
    return entity;
}

/// How bright the picture is at `x`, `y`, both from 0 to 1.
fn brightness(picture: []const u8, x: f32, y: f32) u32 {
    const column: usize = @intFromFloat(x * width);
    const row: usize = @intFromFloat(y * height);
    const pixel = picture[(row * width + column) * 4 ..][0..3];
    return @as(u32, pixel[0]) + pixel[1] + pixel[2];
}

test "shadow atlas: the tenth lamp and spot have their shadow when a scene asks for more" {
    for ([_]components.LightKind{ .point, .spot }) |kind| {
        const rig = try Rig.create();
        defer rig.destroy();
        // As in a program: a picture that is taken once has to have them.
        for (&rig.renderers) |*renderer| renderer.kept.patient = true;
        _ = try rig.mesh("cube", .{ 0, -0.25, 0 }, .{ 60, 0.5, 60 });
        // A plate under the light in the middle, and nine lamps that matter more.
        _ = try rig.mesh("cube", .{ 0, 1.5, 0 }, .{ 1.5, 0.1, 1.5 });
        _ = try rig.light(.{ 0, 4, 0 }, .{ .kind = kind, .intensity = 10, .range = 9, .outer_cone = 40 });
        for (0..9) |index| {
            const angle = @as(f32, @floatFromInt(index)) * 0.7;
            _ = try rig.light(.{ @sin(angle) * 20, 2, @cos(angle) * 20 }, .{ .kind = kind, .intensity = 9000, .range = 8, .outer_cone = 40 });
        }
        rig.look(.{ 0, 9, 6 }, .{ 0, 0, 0 });
        var lit: [2]u32 = undefined;
        for (&lit, [_]u32{ 0, 64 }) |*value, count| {
            _ = try askFor(rig, count);
            var pictures: [4][]u8 = undefined;
            _ = try rig.draw(&pictures);
            defer for (pictures) |picture| allocator.free(picture);
            value.* = brightness(pictures[0], 0.5, 0.5);
            rig.world.destroyEntity(rig.world.entitiesWith(components.Environment)[0]);
        }
        errdefer std.debug.print("\n[shadow atlas] {t}: {d} without, {d} with\n", .{ kind, lit[0], lit[1] });
        try expect(lit[1] + 60 < lit[0]);
    }
}

test "shadow atlas: a few lamps look as they do in maps of their own" {
    const rig = try Rig.create();
    defer rig.destroy();
    try rig.furnish(1);
    const lone = try askFor(rig, 64);
    var pictures: [4][]u8 = undefined;
    _ = try rig.draw(&pictures);
    defer for (pictures) |picture| allocator.free(picture);
    try reference_picture.expectSame(pictures[0], pictures[2]);
    try reference_picture.expectExact(rig.device.repeats, pictures[0], pictures[3]);
    // `[1]` keeps no maps, so it has no atlas: the cube maps, one tap each.
    var far: usize = 0;
    for (0..width * height) |pixel| {
        var most: u32 = 0;
        for (pictures[0][pixel * 4 ..][0..3], pictures[1][pixel * 4 ..][0..3]) |one, other| most = @max(most, @max(one, other) - @min(one, other));
        far += @intFromBool(most > 48);
    }
    errdefer std.debug.print("\n{d} of {d} pixels are far off\n", .{ far, width * height });
    try expect(far < width * height / 100);
    // And without it everything is as it was.
    rig.world.destroyEntity(lone);
    _ = try rig.frame("eight of each again");
}

test "shadow atlas: a map is looked up where it lies, in a column that is not its row" {
    for ([_]components.LightKind{ .point, .spot }) |kind| {
        const rig = try Rig.create();
        defer rig.destroy();
        _ = try rig.mesh("cube", .{ 0, -0.25, 0 }, .{ 60, 0.5, 60 });
        _ = try rig.mesh("cube", .{ 0, 1.5, 0 }, .{ 1.5, 0.1, 1.5 });
        _ = try askFor(rig, 64);
        // In a scene without any light a light of the engine's own stands in,
        // and nothing is looked up in an atlas: a sun that gives none.
        _ = try rig.light(.{ 0, 0, 0 }, .{ .kind = .directional, .intensity = 0 });
        rig.look(.{ 0, 9, 6 }, .{ 0, 0, 0 });
        var pictures: [4][]u8 = undefined;
        _ = try rig.draw(&pictures);
        for (pictures) |picture| allocator.free(picture);
        // `[2]` has the upper half of the first page taken before the light comes.
        const atlas = rig.renderers[2].shadow_maps.atlas orelse return error.NoAtlas;
        for (0..2) |_| _ = atlas.pages.take(512) orelse return error.NoRoom;
        _ = try rig.light(.{ 0, 4, 0 }, .{ .kind = kind, .intensity = 20, .range = 9, .outer_cone = 40 });
        _ = try rig.draw(&pictures);
        defer for (pictures) |picture| allocator.free(picture);
        // The map that looks down: a corner told the wrong way round is another.
        const place = atlas.slots[0].now[if (kind == .point) 3 else 0] orelse return error.NoPlace;
        try expect(place.x != place.y);
        // `[1]` has no atlas: the light's own maps.
        for (pictures, [_][]const u8{ "in the first place", "with maps of its own", "in a place further on", "as the GPU sorts" }) |picture, what| {
            const under = brightness(picture, 0.5, 0.5);
            const beside = brightness(picture, 0.646, 0.5);
            errdefer std.debug.print("\n[shadow atlas] {t} {s}: {d} under the plate, {d} beside it\n", .{ kind, what, under, beside });
            try expect(under + 60 < beside);
        }
    }
}

test "shadow atlas: maps that are kept are the maps drawn whole, while things move and lights come and go" {
    const rig = try Rig.create();
    defer rig.destroy();
    try rig.furnish(1);
    _ = try askFor(rig, 64);
    rig.flown = true;
    var lamps: [12]Entity = undefined;
    for (&lamps, 0..) |*lamp, index| {
        const angle = @as(f32, @floatFromInt(index)) * 0.5236;
        lamp.* = try rig.light(.{ @sin(angle) * 6, 2.2, @cos(angle) * 6 }, .{ .kind = if (index % 3 == 0) .spot else .point, .intensity = 6, .range = 7 });
    }
    const only = struct {
        fn same(which: *Rig, what: []const u8) !u64 {
            var pictures: [4][]u8 = undefined;
            const passes = try which.draw(&pictures);
            defer for (pictures) |picture| allocator.free(picture);
            errdefer std.debug.print("\n[shadow atlas] {s}\n", .{what});
            try reference_picture.expectSame(pictures[0], pictures[2]);
            try reference_picture.expectExact(which.device.repeats, pictures[0], pictures[3]);
            return passes;
        }
    }.same;
    try expect(try only(rig, "the first frame") > 0);
    try expectEqual(0, try only(rig, "the second"));
    try expectEqual(0, try only(rig, "the third"));
    for (0..30) |step| {
        rig.move(rig.crates[7], .{ 0.05, 0, 0.02 });
        if (step == 3) rig.move(lamps[2], .{ 0.4, 0, 0 });
        if (step == 6) rig.world.destroyEntity(lamps[5]);
        if (step == 9) rig.world.destroyEntity(rig.crates[3]);
        if (step == 12) lamps[5] = try rig.light(.{ 0, 2, 5 }, .{ .kind = .point, .intensity = 6, .range = 7 });
        if (step == 15) rig.world.getComponentMut(lamps[3], components.LightComponent).?.outer_cone = 50;
        // Nearer, so the maps grow, and away again.
        if (step >= 18) rig.look(.{ 0, 7 - @as(f32, @floatFromInt(step - 18)) * 0.4, 11 - @as(f32, @floatFromInt(step - 18)) * 0.6 }, .{ 0, 0, 0 });
        _ = try only(rig, "a step");
    }
    for (0..shadow_casters.rest_frames + 40) |_| if (try only(rig, "settling") == 0) break;
    try expectEqual(0, try only(rig, "nothing moves"));
}

test "shadow atlas: a budget puts lights off, and each has its turn" {
    const rig = try Rig.create();
    defer rig.destroy();
    try rig.furnish(1);
    _ = try askFor(rig, 64);
    var lamps: [8]Entity = undefined;
    for (&lamps, 0..) |*lamp, index| {
        const angle = @as(f32, @floatFromInt(index)) * 0.7854;
        lamp.* = try rig.light(.{ @sin(angle) * 5, 2.2, @cos(angle) * 5 }, .{ .kind = .point, .intensity = 6, .range = 7 });
    }
    var pictures: [4][]u8 = undefined;
    _ = try rig.draw(&pictures);
    for (pictures) |picture| allocator.free(picture);
    const maps = &rig.renderers[0].shadow_maps;
    maps.budget = 1;
    for (0..30) |_| {
        // Every lamp moves: one is drawn a frame, and none waits for ever.
        for (lamps) |lamp| rig.move(lamp, .{ 0.01, 0, 0 });
        _ = try rig.draw(&pictures);
        for (pictures) |picture| allocator.free(picture);
        for (&maps.atlas.?.slots) |*slot| try expect(!slot.used or slot.waited <= lamps.len);
    }
    // Once they rest, all of them catch up.
    for (0..lamps.len + 1) |_| {
        _ = try rig.draw(&pictures);
        for (pictures) |picture| allocator.free(picture);
    }
    _ = try rig.draw(&pictures);
    defer for (pictures) |picture| allocator.free(picture);
    try reference_picture.expectSame(pictures[0], pictures[2]);
    try reference_picture.expectExact(rig.device.repeats, pictures[0], pictures[3]);
}

test "shadow atlas: a film's shadows are the same whatever was drawn before it and between its pictures" {
    const rig = try Rig.create();
    defer rig.destroy();
    try rig.furnish(2);
    _ = try askFor(rig, 64);
    for (0..8) |index| {
        const angle = @as(f32, @floatFromInt(index)) * std.math.tau / 8;
        _ = try rig.light(.{ @sin(angle) * 6, 2.2, @cos(angle) * 6 }, .{ .kind = .point, .intensity = 6, .range = 7 });
    }
    const renderer = &rig.renderers[0];
    // Where the sun's maps were begun and how many texels a lamp's have: few pixels tell of
    // an edge that lies elsewhere, too few for a card that doesn't draw the same bytes twice.
    const Maps = struct { suns: [2]math.Vec, sides: [11]u32 };
    const Shot = struct { picture: []u8, maps: Maps };
    const Way = struct {
        /// The picture from `step`: a little to the side, and then down to the crates.
        fn picture(which: *Rig, step: usize) ![]u8 {
            const down: f32 = @floatFromInt(step -| 1);
            const aside: f32 = if (step == 0) 0 else 0.3;
            const from: world_renderer.EntityCamera = .lookingAt(.{ aside + down, 16 - down * 2, 24 - down * 3, 1 }, .{ aside, 0, 0, 1 });
            return headless.renderToPixels(allocator, &which.renderers[0], which.device.instance, &which.world, from.camera(), width, height, 0, null);
        }
    };
    var first: [8]Shot = undefined;
    var shots: usize = 0;
    defer for (first[0..shots]) |shot| allocator.free(shot.picture);
    for ([_]u64{ 1, 2 }) |number| for (&first, 0..) |*was, step| {
        if (number == 2 and step == 2) {
            // A lamp on its way from one size to the next would be there at once after this.
            for (&renderer.shadow_maps.atlas.?.slots) |*slot| try expect(slot.before[0] == null);
            // A still and a frame of the window, both from elsewhere.
            allocator.free(try Way.picture(rig, 7));
            try renderer.renderWithSettings(&rig.world, rig.view.camera(), &rig.targets[0], 0, .{});
        }
        renderer.film = true;
        renderer.film_number = number;
        defer renderer.film = false;
        var shot = Shot{ .picture = try Way.picture(rig, step), .maps = undefined };
        for (&shot.maps.suns, renderer.shadow_maps.suns[0..2]) |*begun, sun| begun.* = sun.?.anchor.center;
        for (&shot.maps.sides, renderer.shadow_maps.atlas.?.slots[0..11]) |*side, *slot| side.* = slot.side;
        if (number == 1) {
            was.* = shot;
            shots += 1;
            continue;
        }
        defer allocator.free(shot.picture);
        errdefer std.debug.print("\n[shadow atlas] the second film's picture {d}\n", .{step});
        try expectEqual(was.maps, shot.maps);
        try reference_picture.expectExact(rig.device.repeats, was.picture, shot.picture);
    };
    // Lamps did change their size on the way.
    try expect(!std.meta.eql(first[1].maps.sides, first[7].maps.sides));
}

test "shadow atlas: a renderer is no larger for it, since renderers are handed on by value" {
    try expect(@sizeOf(@FieldType(WorldRenderer, "shadow_maps")) < 48 << 10);
}

/// A single sun above a full atlas of stationary spots.
fn lightAtlas(rig: *Rig) !Entity {
    const atlas = @import("shadow_atlas.zig");
    const renderer = &rig.renderers[0];
    renderer.kept.patient = true;
    _ = try rig.mesh("cube", .{ 0, -0.25, 0 }, .{ 24, 0.5, 24 });
    _ = try rig.mesh("cube", .{ 0, 1, 0 }, .{ 2, 2, 2 });
    rig.environment = try askFor(rig, atlas.most_lights);
    const sun = try rig.light(.{ 0, 0, 0 }, .{ .kind = .directional, .intensity = 1.5, .shadow_softness = 1 });
    for (0..atlas.most_lights) |index| {
        const angle = @as(f32, @floatFromInt(index)) * 0.098;
        _ = try rig.light(.{ @sin(angle) * 3, 4, @cos(angle) * 3 }, .{ .kind = .spot, .intensity = 1, .range = 7, .outer_cone = 40 });
    }
    return sun;
}

test "gridshadow keeps every atlas spot, reuses the extra map and frees its page when disabled" {
    const atlas = @import("shadow_atlas.zig");
    const rig = try Rig.create();
    defer rig.destroy();
    const renderer = &rig.renderers[0];
    const sun = try lightAtlas(rig);
    const sky = rig.environment.?;
    const maps = &renderer.shadow_maps;
    const pipeline = &renderer.pipeline;
    for (0..8) |frame| {
        rig.world.shadows_meet_casters = frame != 2;
        rig.world.getComponentMut(sky, components.Environment).?.shadow_quality = if (frame == 3) .low else .high;
        const light = rig.world.getComponentMut(sun, components.LightComponent).?;
        light.shadow_softness = if (frame == 4) 0 else 1;
        light.cast_shadows = frame != 6;
        const before = maps.drawnPasses();
        try renderer.renderWithSettings(&rig.world, rig.view.camera(), &rig.targets[0], 0, .{});
        const picture = try headless.readback(allocator, rig.device.instance, rig.device.device, rig.device.queue, &rig.targets[0]);
        defer allocator.free(picture);
        const enabled = frame < 2 or frame == 5 or frame == 7;
        try expectEqual(enabled, pipeline.sun_under);
        try expectEqual(@as(u32, atlas.pages), pipeline.spot_shadow_layers);
        var count: usize = 0;
        for (&maps.atlas.?.slots) |*slot| if (slot.used and slot.spot and slot.now[0] != null) {
            count += 1;
        };
        try expectEqual(@as(usize, atlas.most_lights), count);
        if (frame == 1) try expectEqual(before, maps.drawnPasses());
    }
}

test "gridshadow sunset leaves all the lamps in their kept maps" {
    const rig = try Rig.create();
    defer rig.destroy();
    const sun = try lightAtlas(rig);
    const renderer = &rig.renderers[0];
    const maps = &renderer.shadow_maps;
    // Warm the atlas, lower the sun out of the page, bring it back,
    // then take it all the way through the horizon.
    for ([_]f32{ 6, 2, 5, 0, -3 }, 0..) |degrees, frame| {
        rig.placeOf(sun).* = Transform.ident.withRotation(math.vec3(1, 0, 0), -std.math.degreesToRadians(degrees));
        const before = if (maps.drawer) |*drawer| drawer.drawn_views else 0;
        try renderer.renderWithSettings(&rig.world, rig.view.camera(), &rig.targets[0], 0, .{});
        allocator.free(try headless.readback(allocator, rig.device.instance, rig.device.device, rig.device.queue, &rig.targets[0]));
        const drawn = maps.drawer.?.drawn_views - before;
        // The main sun map and, only when high enough, the page.
        if (frame != 0) try expectEqual(if (degrees >= 5) @as(u64, 2) else 1, drawn);
        try expect(renderer.pipeline.sun_under);
    }
}

test "gridshadow a crowd under bars beyond the first cascade casts the same shadows with culling" {
    const meets = @import("sun_meets_render_tests.zig");
    const crowd = @import("../crowd/crowd.zig");
    var crowds = crowd.Crowds.init(allocator, std.testing.io);
    defer crowds.deinit();
    var view = world_renderer.EntityCamera.lookingAt(math.vec3(0, 3.2, 3), math.vec3(0, 0, -6.2));
    view.fov_y = std.math.degreesToRadians(@as(f32, 34));
    view.near = 0.05;
    view.far = 300;
    const stage = try meets.Stage.create(view, 640, 360);
    defer stage.destroy();
    _ = try stage.box(.{ 0, -0.5, 0 }, .{ 300, 1, 300 });
    for (0..7) |index| {
        const aside = 0.8 * (@as(f32, @floatFromInt(index)) - 3);
        _ = try stage.box(.{ 4.16 + aside, 10, 4.1 }, .{ 0.12, 0.12, 7 });
        _ = try stage.box(.{ 4.16, 10, 4.1 + aside }, .{ 7, 0.12, 0.12 });
    }
    const swarm = try stage.world.createEntity();
    try stage.world.setComponent(swarm, Transform, .{ .position = math.vec3(0, 0, -6.2) });
    try stage.world.setComponent(swarm, components.Crowd, .{ .capacity = 24, .spawn_at_start = 24, .spawn_radius = 1.4, .region_size = 16, .radius = 0.15, .unit_height = 0.8 });
    try crowds.sync(&stage.world);
    for ([_]u32{ 3, 4 }) |maps| {
        // Exercise the page both in a spare cascade slot and with every
        // cascade in use. Include cards and a distant unit outside all tiles.
        if (maps == 4) {
            stage.renderer.keep_shadow_maps = false;
            stage.world.getComponentMut(swarm, components.Crowd).?.impostor_distance = 9.6;
            crowds.instanceOf(swarm).?.sim.units.x[0] = 32;
        }
        const sun = meets.Sun{ .height = 42, .way = 22, .maps = maps, .far = 40, .softness = 1 };
        stage.renderer.crowd_cascade_slices = true;
        allocator.free(try stage.draw(sun, true));
        const sliced = try stage.draw(sun, true);
        defer allocator.free(sliced);
        const kept = try stage.renderer.crowd_draw.readCountsNow(stage.device.instance, swarm);
        stage.renderer.crowd_cascade_slices = false;
        allocator.free(try stage.draw(sun, true));
        const whole = try stage.draw(sun, true);
        defer allocator.free(whole);
        try reference_picture.expectSame(sliced, whole);
        // The last list of each kind holds the casters for the page.
        const page = kept.shadow.len - 1;
        if (maps == 3) {
            try expect(kept.shadow[page] > kept.shadow[0]);
        } else {
            try expect(kept.shadow[page] > 0 and kept.card_shadow[page] > 0);
            try expectEqual(23, kept.shadow[page] + kept.card_shadow[page]);
        }
    }
}

test "gridshadow what stands under high bars takes its shadow along, and leaves none where it stood" {
    // Everywhere on this ground a part of the sun comes past the bars, so what lies in shadow there says the nearby page.
    const rig = try Rig.create();
    defer rig.destroy();
    rig.view = .lookingAt(.{ 0, 2.6, 3.4, 1 }, .{ 0, 0, 0, 1 });
    rig.environment = try rig.world.createEntity();
    try rig.world.setComponent(rig.environment.?, components.Environment, .{ .shadow_quality = .high });
    _ = try rig.mesh("cube", .{ 0, -0.25, 0 }, .{ 24, 0.5, 24 });
    for (0..13) |index| {
        const aside = 0.5 * (@as(f32, @floatFromInt(index)) - 6);
        _ = try rig.mesh("cube", .{ aside, 10, 8.4 }, .{ 0.12, 0.12, 8 });
        _ = try rig.mesh("cube", .{ 0, 10, 8.4 + aside }, .{ 8, 0.12, 0.12 });
    }
    // The page holds four heights beside each other, and this bar is in the next one.
    _ = try rig.mesh("cube", .{ 0, 5.3, 4.8 }, .{ 3, 0.1, 0.1 });
    const ball = try rig.mesh("sphere", .{ -0.7, 0.3, 0.4 }, .{ 0.5, 0.5, 0.5 });
    const post = try rig.mesh("cube", .{ 0.6, 0.4, 0.2 }, .{ 0.1, 0.8, 0.1 });
    rig.sun = try rig.light(.{ 0, 0, 0 }, .{ .kind = .directional, .intensity = 1.5, .shadow_cascades = 3, .shadow_softness = 1 });
    rig.placeOf(rig.sun).* = Transform.ident.withRotation(math.vec3(1, 0, 0), -std.math.degreesToRadians(50));
    const spot = try rig.light(.{ 0.5, 3, 0.5 }, .{ .kind = .spot, .intensity = 4, .range = 6, .outer_cone = 40 });
    rig.world.getComponentMut(spot, components.LightComponent).?.cast_shadows = false;
    _ = try rig.frame("the first frame");
    try expect(rig.renderers[0].pipeline.sun_under);
    try rig.settle();
    // The spots' maps and the page lie in one texture, which is made anew.
    rig.world.getComponentMut(spot, components.LightComponent).?.cast_shadows = true;
    _ = try rig.frame("a spot throws shadows");
    try rig.settle();

    rig.move(ball, .{ 0.5, 0, -0.5 });
    try expect(try rig.frame("the ball moved") > 0);
    rig.move(ball, .{ 0.1, 0, 0 });
    _ = try rig.frame("and rolls on");
    try rig.settle();
    rig.world.getComponentMut(post, components.MeshRenderer).?.visible = false;
    _ = try rig.frame("the post is hidden");
    rig.world.getComponentMut(post, components.MeshRenderer).?.visible = true;
    _ = try rig.frame("it shows again");
    rig.world.destroyEntity(ball);
    _ = try rig.frame("the ball is gone");
    _ = try rig.mesh("cube", .{ -0.4, 0.2, 0.9 }, .{ 0.8, 0.05, 0.3 });
    _ = try rig.frame("a board came");
    try rig.settle();
    const softness = &rig.world.getComponentMut(rig.sun, components.LightComponent).?.shadow_softness;
    for ([_]f32{ 0, 1 }) |wide| {
        softness.* = wide;
        _ = try rig.frame("the sun has another width");
        try expectEqual(wide > 0, rig.renderers[0].pipeline.sun_under);
        try rig.settle();
    }
    // Each of the four follows the camera by itself, in steps of its own.
    for (1..12) |step| {
        const along = 0.07 * @as(f32, @floatFromInt(step));
        rig.look(.{ along, 2.6, 3.4 - along }, .{ along, 0, -along });
        _ = try rig.frame("the camera walks");
    }
}
