//! **What changes a lamp's shadow in the atlas, and what contact shadows darken**
//! (docs/RENDERING.md → "More lights with shadows", "Contact shadows"), asked the way
//! `shadow_changes_render_tests.zig` asks the maps that are kept.
const std = @import("std");
const headless = @import("headless.zig");
const shadow_atlas = @import("shadow_atlas.zig");
const shadows = @import("shadow_changes_render_tests.zig");
const WorldRenderer = @import("world_renderer.zig").WorldRenderer;
const Entity = @import("../ecs/world.zig").Entity;
const components = @import("../components/mod.zig");

const allocator = std.testing.allocator;
const Stage = shadows.Stage;
const farOff = shadows.farOff;
const held = shadows.held;
const say = shadows.say;

// ─── The lamps' atlas ───────────────────────────────────────────────────────

fn underMany(stage: *Stage, asked: *components.Environment) void {
    asked.shadow_lights = shadow_atlas.most_lights;
    // Or the two would wait for their turn at different times.
    for (&stage.renderers) |*renderer| renderer.shadow_maps.budget = std.math.maxInt(u64);
}

test "whatever is done under many lamps, a kept map of the atlas is that map drawn whole" {
    var right = true;
    for (0..shadows.seeds) |seed| right = try shadows.anything(seed, .whole, underMany) and right;
    try held(right);
}

test "each side of a lamp is looked up in its own map" {
    const stage = try Stage.create("a lamp in a room", .{});
    defer stage.destroy();
    _ = try stage.environment(.{ .sky = .color, .sky_color = .{ 0.02, 0.02, 0.03, 1 }, .shadow_lights = 64 });
    // A floor, a roof and four walls; three lamps and two spots, and a post to each side of a lamp.
    for ([_][2][3]f32{
        .{ .{ 0, -0.1, 0 }, .{ 10, 0.2, 10 } }, .{ .{ 0, 4.1, 0 }, .{ 10, 0.2, 10 } },
        .{ .{ -5.1, 2, 0 }, .{ 0.2, 4, 10 } },  .{ .{ 5.1, 2, 0 }, .{ 0.2, 4, 10 } },
        .{ .{ 0, 2, -5.1 }, .{ 10, 4, 0.2 } },  .{ .{ 0, 2, 5.1 }, .{ 10, 4, 0.2 } },
    }) |wall| _ = try stage.thing("cube", wall[0], wall[1]);
    for ([_][3]f32{ .{ 0, 2, 0 }, .{ -3, 1.7, 2.6 }, .{ 3.1, 2.3, -2.4 } }, [_]f32{ 14, 6, 6 }) |at, intensity| {
        _ = try stage.lamp(.point, at, intensity, 12);
        for ([_][3]f32{ .{ 0.9, 0.1, 0.3 }, .{ -0.8, -0.2, -0.25 }, .{ 0.3, 0.9, 0.2 }, .{ -0.25, -0.9, 0.3 }, .{ 0.2, -0.3, 0.9 }, .{ -0.3, 0.25, -0.9 } }, 0..) |by, number| {
            const wide = 0.14 + @as(f32, @floatFromInt(number)) * 0.05;
            _ = try stage.thing(if (number % 2 == 0) "cube" else "sphere", .{ at[0] + by[0], at[1] + by[1], at[2] + by[2] }, .{ wide, wide * 1.6, wide });
        }
    }
    for ([_][3]f32{ .{ 2.5, 3.8, 2.5 }, .{ -2.5, 3.8, -2.5 } }) |at| {
        _ = try stage.lamp(.spot, at, 20, 8);
        _ = try stage.thing("cube", .{ at[0] + 0.2, 1.5, at[2] - 0.1 }, .{ 0.4, 0.4, 0.4 });
    }
    for ([_][2][3]f32{ .{ .{ 4.4, 3.4, 4.4 }, .{ -3, 0.8, -3 } }, .{ .{ -4.4, 0.7, -4.4 }, .{ 3, 2.6, 3 } }, .{ .{ 4.4, 0.7, -4.4 }, .{ -3, 3, 3 } } }, 0..) |view, number| {
        stage.look(view[0], view[1]);
        for (0..2) |_| try stage.frame("a corner", .any);
        const one = try stage.picture(0);
        defer allocator.free(one);
        const other = try stage.picture(1);
        defer allocator.free(other);
        const off = try farOff(one, other, stage.width, 30);
        say("a lamp in a room, corner {d}: the atlas is {d} pixels off the lamps' own maps, {d} in blots", .{ number, off.pixels, off.blots });
        var buffer: [32]u8 = undefined;
        try stage.save(try std.fmt.bufPrint(&buffer, "corner {d} atlas", .{number}), one);
        try stage.save(try std.fmt.bufPrint(&buffer, "corner {d} own maps", .{number}), other);
        // One map in another's place is some thousand.
        stage.wrong += @intFromBool(off.blots > 40);
    }
    try held(stage.told());
}

/// A floor with lamps over it and a post by each. `turned` mirrors where they are.
fn lampYard(stage: *Stage, count: usize, turned: bool, range: f32) !void {
    _ = try stage.environment(.{ .sky = .color, .sky_color = .{ 0.02, 0.02, 0.03, 1 }, .shadow_lights = 64 });
    _ = try stage.thing("cube", .{ 0, -0.25, 0 }, .{ 20, 0.5, 20 });
    const side: f32 = if (turned) -1 else 1;
    for (0..count) |index| {
        const across = @as(f32, @floatFromInt(index % 4)) * 2.6 - 4.2;
        const along = @as(f32, @floatFromInt(index / 4)) * 2.6 - 3.2;
        _ = try stage.lamp(.point, .{ (across + 0.5) * side, 1.8, along * side }, 3, range);
        _ = try stage.thing("cube", .{ across * side + 0.6, 0.6, along * side + 0.5 }, .{ 0.4, 1.2, 0.4 });
    }
}

test "the lamps of another world are not looked up in the maps of the world before" {
    const stage = try Stage.create("another world's lamps", .{ .against = .fresh });
    defer stage.destroy();
    // Reaching so far their maps are large, and a frame draws two or three lamps' anew.
    try lampYard(stage, 12, false, 16);
    stage.here = 1;
    try lampYard(stage, 12, true, 16);
    // One renderer drew another world before, as after a change of level.
    stage.here = 0;
    try stage.rest(5);
    stage.here = 1;
    var first: ?usize = null;
    for (0..60) |number| {
        const before = stage.wrong;
        try stage.frame("the new world", .close);
        if (stage.wrong == before) {
            first = number + 1;
            break;
        }
    }
    say("another world's lamps: right from frame {?d} on", .{first});
    try held(stage.told());
}

test "lamps have their shadows once a scene asks for eight of each again" {
    var right = true;
    for ([_][]const u8{ "eight again, no mirror", "eight again, a mirror of every frame", "eight again, a new mirror" }, 0..) |name, kind| {
        const stage = try Stage.create(name, .{});
        defer stage.destroy();
        const world = stage.current();
        _ = try stage.thing("cube", .{ 0, -0.25, 0 }, .{ 20, 0.5, 20 });
        const sky = try stage.environment(.{ .sky = .color, .sky_color = .{ 0.02, 0.02, 0.03, 1 }, .shadow_lights = 64 });
        for (0..4) |index| {
            const across = @as(f32, @floatFromInt(index)) * 2.4 - 3.6;
            _ = try stage.lamp(.point, .{ across + 0.6, 1.8, 0 }, 5, 6);
            _ = try stage.thing("cube", .{ across, 0.6, 0.5 }, .{ 0.4, 1.2, 0.4 });
            _ = try stage.lamp(.spot, .{ across, 4, -2 }, 12, 7);
            _ = try stage.thing("sphere", .{ across + 0.1, 1.4, -2 }, .{ 0.6, 0.6, 0.6 });
        }
        const mirror = try stage.thing("sphere", .{ 0, 1, 2.6 }, .{ 1.6, 1.6, 1.6 });
        try world.setComponent(mirror, components.MaterialComponent, .{ .metallic = 1, .roughness = 0.05 });
        const probe = components.ReflectionProbe{ .size = .{ 30, 30, 30, 0 }, .resolution = 64, .realtime = kind == 1 };
        if (kind == 1) try world.setComponent(mirror, components.ReflectionProbe, probe);
        for (0..4) |_| try stage.frame("while it asks for more", .any);
        stage.settings(sky).shadow_lights = 0;
        // Or as in another level: there is a mirror nobody has looked into yet.
        if (kind == 2) try world.setComponent(mirror, components.ReflectionProbe, probe);
        for (0..5) |_| try stage.frame("eight of each again", .same);
        right = stage.told() and right;
    }
    try held(right);
}

/// Four lamps and four spots around a mirror that is captured every frame.
fn mirrorYard(stage: *Stage) !void {
    const world = stage.current();
    _ = try stage.environment(.{ .sky = .color, .sky_color = .{ 0.02, 0.02, 0.03, 1 }, .shadow_lights = 64 });
    _ = try stage.thing("cube", .{ 0, -0.25, 0 }, .{ 20, 0.5, 20 });
    for (0..4) |index| {
        const angle = @as(f32, @floatFromInt(index)) * std.math.pi / 2.0 + 0.5;
        _ = try stage.lamp(.point, .{ @sin(angle) * 4.4, 2, @cos(angle) * 4.4 }, 7, 8);
        _ = try stage.thing("cube", .{ @sin(angle) * 3.4, 0.9, @cos(angle) * 3.4 }, .{ 0.5, 1.8, 0.5 });
        _ = try stage.lamp(.spot, .{ @sin(angle + 0.8) * 3, 4, @cos(angle + 0.8) * 3 }, 14, 8);
        _ = try stage.thing("sphere", .{ @sin(angle + 0.8) * 3, 1.6, @cos(angle + 0.8) * 3 }, .{ 0.7, 0.7, 0.7 });
    }
    const mirror = try stage.thing("sphere", .{ 0, 1.4, 0 }, .{ 2.6, 2.6, 2.6 });
    try world.setComponent(mirror, components.MaterialComponent, .{ .metallic = 1, .roughness = 0.02 });
    try world.setComponent(mirror, components.ReflectionProbe, .{ .size = .{ 30, 30, 30, 0 }, .resolution = 128, .realtime = true });
    stage.look(.{ 0, 3.4, 5 }, .{ 0, 1, 0 });
}

test "a mirror captured every frame leaves the lamps' maps as they are" {
    const stage = try Stage.create("a mirror that looks into the atlas", .{ .against = .fresh });
    defer stage.destroy();
    // The first light there is, and it throws no shadow.
    const candle = try stage.lamp(.point, .{ 0, 0.4, 3.5 }, 0.01, 0.5);
    stage.light(candle).cast_shadows = false;
    try mirrorYard(stage);
    try stage.rest(3);
    const before = stage.passes();
    try stage.rest(5);
    try std.testing.expectEqual(0, stage.passes() - before);
    // It goes, and every lamp has another number, in the mirror's pictures first.
    stage.current().destroyEntity(candle);
    const one = try stage.picture(0);
    defer allocator.free(one);
    try std.testing.expectEqual(0, stage.passes() - before);
    // One that never drew: its mirror's lamps have maps of their own.
    const other = try stage.picture(1);
    defer allocator.free(other);
    const off = try farOff(one, other, stage.width, 30);
    stage.frames += 1;
    stage.worst = off;
    stage.wrong += @intFromBool(off.blots > 40);
    try stage.save("atlas", one);
    try stage.save("own maps", other);
    try held(stage.told());
}

test "a mirror captured every frame shows lamps' shadows as it did at first" {
    const stage = try Stage.create("a mirror under many lamps", .{ .against = .fresh });
    defer stage.destroy();
    try mirrorYard(stage);
    const first = try stage.picture(0);
    defer allocator.free(first);
    for (0..4) |_| {
        stage.frames += 1;
        const before = stage.passes();
        const next = try stage.picture(0);
        defer allocator.free(next);
        _ = try stage.hold("nothing moved", .close, next, first);
        say("a mirror under many lamps: {d} passes into the maps of a world that stands still", .{stage.passes() - before});
    }
    try held(stage.told());
}

test "any number of lamps may be asked for while a game runs, and half of them may leave" {
    const stage = try Stage.create("so many lamps", .{ .against = .fresh });
    defer stage.destroy();
    stage.light(try stage.sunlight(.{ 0.4, -1, -0.3 }, 1)).intensity = 0.3;
    const sky = try stage.environment(.{ .sky = .color, .sky_color = .{ 0.02, 0.02, 0.03, 1 } });
    _ = try stage.thing("cube", .{ 0, -0.25, 0 }, .{ 24, 0.5, 24 });
    // More than there can be shadows for, one in eight of them a spot.
    var lamps: [72]Entity = undefined;
    for (&lamps, 0..) |*one, index| {
        const across = @as(f32, @floatFromInt(index % 10)) * 1.6 - 7.2;
        const along = @as(f32, @floatFromInt(index / 10)) * 1.8 - 7;
        one.* = try stage.lamp(if (index % 8 == 3) .spot else .point, .{ across, 1.6, along }, 1.2 + @as(f32, @floatFromInt(index % 5)) * 0.1, 2.4);
        if (index % 2 == 0) _ = try stage.thing("cube", .{ across + 0.4, 0.5, along + 0.3 }, .{ 0.25, 1, 0.25 });
    }
    for ([_]u32{ 64, 1, 65, std.math.maxInt(u32), 9, 0, 64, 64, 64 }, 0..) |asked, number| {
        stage.settings(sky).shadow_lights = asked;
        if (number == 7) for (lamps[0..36]) |one| stage.current().destroyEntity(one);
        if (number == 8) for (lamps[0..36], 0..) |*one, index| {
            one.* = try stage.lamp(.point, .{ @as(f32, @floatFromInt(index % 7)) * 2 - 6, 1.4, @as(f32, @floatFromInt(index / 7)) * 2 - 6 }, 1.3, 2.4);
        };
        try stage.rest(50);
        const one = try stage.picture(0);
        defer allocator.free(one);
        // One that never drew anything else.
        const fresh = try allocator.create(WorldRenderer);
        defer allocator.destroy(fresh);
        fresh.* = WorldRenderer.init(allocator, stage.device.device, stage.device.queue);
        defer fresh.deinit();
        for (0..2) |_| try fresh.renderWithSettings(stage.current(), stage.view.camera(), &stage.target, stage.time, .{});
        const other = try headless.readback(allocator, stage.device.instance, stage.device.device, stage.device.queue, &stage.target);
        defer allocator.free(other);
        stage.frames += 1;
        const off = try farOff(one, other, stage.width, 30);
        stage.worst = .{ .pixels = @max(stage.worst.pixels, off.pixels), .blots = @max(stage.worst.blots, off.blots) };
        var drawn: u32 = 0;
        if (stage.renderers[0].shadow_maps.atlas) |atlas| for (&atlas.slots) |*slot| {
            drawn += @intFromBool(slot.used and slot.drawn);
        };
        const burning: u32 = if (number == 7) 36 else 72;
        say("so many lamps, {d} asked for (step {d}): {d} have their maps; {d} pixels off a fresh renderer's, {d} in blots", .{ asked, number, drawn, off.pixels, off.blots });
        try std.testing.expectEqual(@min(asked, burning, shadow_atlas.most_lights), drawn);
        // Its maps may be of another size than one's that never had others: edges lie elsewhere.
        if (off.blots <= 60) continue;
        stage.wrong += 1;
        if (stage.wrong > 1) continue;
        try stage.save("is", one);
        try stage.save("should be", other);
    }
    try held(stage.told());
}

test "under a flat camera a lamp's maps are as large as the lamp looks" {
    var sides: [2]u32 = undefined;
    for ([_][]const u8{ "a lamp through a lens", "a lamp under a flat camera" }, [_]components.ProjectionMode{ .perspective, .orthographic }, &sides) |name, mode, *side| {
        const stage = try Stage.create(name, .{ .width = 640, .height = 480 });
        defer stage.destroy();
        _ = try stage.environment(.{ .sky = .color, .sky_color = .{ 0.02, 0.02, 0.03, 1 }, .shadow_lights = 64 });
        _ = try stage.thing("cube", .{ 0, -0.25, 0 }, .{ 24, 0.5, 24 });
        for (0..6) |index| _ = try stage.thing("cube", .{ @as(f32, @floatFromInt(index % 3)) * 2 - 2, 0.6, @as(f32, @floatFromInt(index / 3)) * 3 - 1.5 }, .{ 0.15, 1.2, 0.15 });
        _ = try stage.lamp(.point, .{ 0, 2.2, 0 }, 14, 6);
        // From thirty metres away, ten metres of the world from the top of the picture to its foot.
        stage.look(.{ 0, 21, 21 }, .{ 0, 0, 0 });
        stage.view.mode = mode;
        stage.view.ortho_size = 5;
        stage.view.fov_y = 2 * std.math.atan(@as(f32, 5.0 / 29.7));
        try stage.rest(30);
        const one = try stage.picture(0);
        defer allocator.free(one);
        const other = try stage.picture(1);
        defer allocator.free(other);
        const off = try farOff(one, other, stage.width, 30);
        side.* = for (&stage.renderers[0].shadow_maps.atlas.?.slots) |*slot| {
            if (slot.used) break slot.side;
        } else 0;
        try stage.save("atlas", one);
        try stage.save("its own map", other);
        say("{s}: maps of {d} texels, {d} pixels off the lamp's own map, {d} in blots", .{ name, side.*, off.pixels, off.blots });
    }
    try std.testing.expectEqual(sides[0], sides[1]);
}

test "a lamp has its shadow however many lights a scene has" {
    // Three hundred lights that throw none, and one lamp that does, made last.
    const stage = try Stage.create("three hundred lights", .{ .against = .fresh });
    defer stage.destroy();
    const sky = try stage.environment(.{ .sky = .color, .sky_color = .{ 0.02, 0.02, 0.03, 1 } });
    _ = try stage.thing("cube", .{ 0, -0.25, 0 }, .{ 24, 0.5, 24 });
    for (0..300) |index| {
        const one = try stage.lamp(.point, .{ @as(f32, @floatFromInt(index % 20)) * 0.6 - 6, 0.3, @as(f32, @floatFromInt(index / 20)) * 0.6 - 5 }, 0.01, 0.5);
        stage.light(one).cast_shadows = false;
    }
    _ = try stage.lamp(.point, .{ 0, 4, 0 }, 25, 12);
    _ = try stage.thing("cube", .{ 0, 1.5, 0 }, .{ 2, 0.1, 2 });
    const eight = try stage.picture(0);
    defer allocator.free(eight);
    stage.settings(sky).shadow_lights = 64;
    try stage.rest(3);
    const many = try stage.picture(0);
    defer allocator.free(many);
    stage.frames += 1;
    _ = try stage.hold("64 asked for", .close, many, eight);
    try held(stage.told());
}

test "a body that walks by a lamp leaves no second shadow while the lamp's maps change size" {
    const stage = try Stage.create("a walk by a lamp", .{});
    defer stage.destroy();
    _ = try stage.environment(.{ .sky = .color, .sky_color = .{ 0.02, 0.02, 0.03, 1 }, .shadow_lights = 64 });
    _ = try stage.thing("cube", .{ 0, -0.25, 0 }, .{ 40, 0.5, 40 });
    const walker = try stage.thing("cube", .{ -3, 0.8, 1 }, .{ 0.5, 1.6, 0.5 });
    _ = try stage.lamp(.point, .{ 0, 2.4, -0.5 }, 14, 8);
    for (0..60) |step| {
        const along: f32 = @floatFromInt(step);
        stage.place(walker).position[0] = -3 + along * 0.1;
        // From far to near: its maps grow several times.
        stage.look(.{ 0, 4, 30 - along * 0.42 }, .{ 0, 0.5, 0 });
        stage.time += 1.0 / 60.0;
        const one = try stage.picture(0);
        defer allocator.free(one);
        const other = try stage.picture(1);
        defer allocator.free(other);
        const slot = for (&stage.renderers[0].shadow_maps.atlas.?.slots) |*each| {
            if (each.used) break each;
        } else return error.NoLamp;
        const off = try farOff(one, other, stage.width, 30);
        stage.worst = .{ .pixels = @max(stage.worst.pixels, off.pixels), .blots = @max(stage.worst.blots, off.blots) };
        if (off.blots > 60) say("a walk by a lamp, step {d}: maps of {d}{s}, {d} pixels off, {d} in blots", .{ step, slot.side, if (slot.before[0] != null) " and of the size before" else "", off.pixels, off.blots });
        stage.frames += 1;
        stage.wrong += @intFromBool(off.blots > 60);
        if (off.blots > 60 and stage.wrong == 1) {
            try stage.save("two sizes", one);
            try stage.save("own maps", other);
        }
    }
    try held(stage.told());
}

// ─── Contact shadows ────────────────────────────────────────────────────────

/// How many pixels are darker by more than `by` in `after`: in the whole picture, and in its
/// outermost rows and columns.
pub fn darker(before: []const u8, after: []const u8, width: usize, by: i32) [2]usize {
    var found: [2]usize = .{ 0, 0 };
    const height = before.len / 4 / width;
    for (0..before.len / 4) |pixel| {
        if (@as(i32, before[pixel * 4 + 1]) - after[pixel * 4 + 1] <= by) continue;
        found[0] += 1;
        const row = pixel / width;
        const column = pixel % width;
        found[1] += @intFromBool(row == 0 or column == 0 or row == height - 1 or column == width - 1);
    }
    return found;
}

/// Pixels that stand out from six or more of the eight around them.
fn alone(picture: []const u8, width: usize) usize {
    var found: usize = 0;
    const height = picture.len / 4 / width;
    for (1..height - 1) |row| for (1..width - 1) |column| {
        const here: i32 = picture[(row * width + column) * 4 + 1];
        var brighter: u32 = 0;
        var less: u32 = 0;
        for (0..9) |number| {
            const there: i32 = picture[((row + number / 3 - 1) * width + column + number % 3 - 1) * 4 + 1];
            brighter += @intFromBool(here - there > 20);
            less += @intFromBool(there - here > 20);
        }
        found += @intFromBool(brighter >= 6 or less >= 6);
    };
    return found;
}

test "a contact shadow has no dots in it and none at its edge" {
    var right = true;
    for ([_]f32{ 0.3, 1, 0.3 }, [_]?components.PostProcess{ null, null, .{} }, [_][]const u8{ "dots", "dots, a long reach", "dots, light in the picture still" }) |reach, effects, name| {
        const stage = try Stage.create(name, .{ .against = .fresh, .width = 400, .height = 240 });
        defer stage.destroy();
        const world = stage.current();
        const eye = try world.createEntity();
        try world.setComponent(eye, components.CameraComponent, .{ .active = true });
        if (effects) |asked| try world.setComponent(eye, components.PostProcess, asked);
        const sky = try stage.environment(.{ .sky = .color, .sky_color = .{ 0.3, 0.4, 0.6, 1 } });
        _ = try stage.thing("cube", .{ 0, -0.5, 0 }, .{ 20, 1, 20 });
        _ = try stage.thing("cylinder", .{ -0.12, 0.06, 0 }, .{ 0.14, 0.12, 0.14 });
        _ = try stage.thing("cube", .{ 0.16, 0.05, -0.02 }, .{ 0.16, 0.1, 0.1 });
        _ = try stage.thing("sphere", .{ -0.1, 0.015, 0.17 }, .{ 0.03, 0.03, 0.03 });
        _ = try stage.thing("cylinder", .{ 0.05, 0.02, 0.17 }, .{ 0.03, 0.04, 0.03 });
        _ = try stage.sunlight(.{ 0.8, -0.6, -0.1 }, 1);
        stage.look(.{ 0, 0.35, 0.45 }, .{ 0, 0, 0 });
        const plain = try stage.picture(0);
        defer allocator.free(plain);
        stage.settings(sky).contact_shadows = reach;
        const contact = try stage.picture(0);
        defer allocator.free(contact);
        const less = darker(plain, contact, stage.width, 12)[0];
        const dots = [2]usize{ alone(plain, stage.width), alone(contact, stage.width) };
        // With an offset of its own for each pixel there were more than a hundred.
        if (less > 500 and dots[1] <= dots[0] + 20) continue;
        right = false;
        std.debug.print("\n[contact shadows] {s}: {d} pixels darker, {d} stand out, {d} without\n", .{ name, less, dots[1], dots[0] });
        try stage.save("contact", contact);
    }
    try held(right);
}

test "light goes by behind a pole, and its contact shadow leaves the wall in between alone" {
    const stage = try Stage.create("a pole before a wall", .{ .against = .fresh, .width = 400, .height = 240 });
    defer stage.destroy();
    const sky = try stage.environment(.{ .sky = .color, .sky_color = .{ 0.3, 0.4, 0.6, 1 } });
    _ = try stage.thing("cube", .{ 0, -0.05, 0 }, .{ 6, 0.1, 6 });
    _ = try stage.thing("cube", .{ 0, 1, -0.5 }, .{ 6, 2, 0.1 });
    // Six centimetres thick, twenty before the wall.
    _ = try stage.thing("cylinder", .{ -0.3, 0.5, -0.25 }, .{ 0.06, 1, 0.06 });
    _ = try stage.sunlight(.{ 0.6, -0.45, -0.66 }, 1);
    stage.look(.{ 0, 0.8, 1.6 }, .{ 0, 0.45, -0.4 });
    for ([_]bool{ false, true }) |meets| {
        stage.current().shadows_meet_casters = meets;
        stage.settings(sky).contact_shadows = 0;
        const plain = try stage.picture(0);
        defer allocator.free(plain);
        stage.settings(sky).contact_shadows = 0.3;
        const contact = try stage.picture(0);
        defer allocator.free(contact);
        // Where the sun's own shadow begins at the pole's foot there is next to nothing left for it.
        if (!meets) try std.testing.expect(darker(plain, contact, stage.width, 12)[0] > 10);
        // Between the pole's right side and its shadow on the wall, half way up.
        for (170..175) |column| {
            const pixel = (110 * stage.width + column) * 4 + 1;
            errdefer std.debug.print("\n[contact shadows] beside the pole, column {d}: {d}, {d} without\n", .{ column, contact[pixel], plain[pixel] });
            try std.testing.expect(@as(i32, plain[pixel]) - contact[pixel] <= 12);
        }
    }
}

test "contact shadows under every effect darken what they darken without one" {
    const Case = struct { name: []const u8, effects: ?components.PostProcess };
    for ([_]Case{
        .{ .name = "no effects", .effects = null },
        .{ .name = "light in the picture still", .effects = .{} },
        .{ .name = "glow and a camera that shakes", .effects = .{ .bloom = 0.3, .taa = true, .fxaa = true } },
        .{ .name = "lines, corners and a blur", .effects = .{ .depth_of_field = 0.5, .focus_distance = 1.2, .ssao = 0.6, .edges = 0.8 } },
    }) |case| {
        const stage = try Stage.create(case.name, .{ .against = .fresh, .width = 400, .height = 240 });
        defer stage.destroy();
        const world = stage.current();
        const eye = try world.createEntity();
        try world.setComponent(eye, components.CameraComponent, .{ .active = true });
        if (case.effects) |effects| try world.setComponent(eye, components.PostProcess, effects);
        const sky = try stage.environment(.{ .sky = .color, .sky_color = .{ 0.3, 0.4, 0.6, 1 } });
        _ = try stage.thing("plane", .{ 0, 0, 0 }, .{ 2, 1, 2 });
        for (0..5) |index| {
            const cup = try stage.thing(if (index % 2 == 0) "cylinder" else "cube", .{ @as(f32, @floatFromInt(index)) * 0.2 - 0.4, 0.02, 0 }, .{ 0.08, 0.04, 0.08 });
            if (index == 2) try world.setComponent(cup, components.Outline, .{});
        }
        _ = try stage.sunlight(.{ 0.8, -0.45, 0.1 }, 1);
        stage.look(.{ 0, 0.5, 0.9 }, .{ 0, 0, 0 });
        try stage.rest(12);
        const plain = try stage.picture(0);
        defer allocator.free(plain);
        stage.settings(sky).contact_shadows = 0.3;
        try stage.rest(12);
        const contact = try stage.picture(0);
        defer allocator.free(contact);
        try stage.save("without", plain);
        try stage.save("with", contact);
        const less = darker(plain, contact, stage.width, 12);
        const more = darker(contact, plain, stage.width, 12);
        say("contact shadows, {s}: {d} pixels darker, {d} brighter", .{ case.name, less[0], more[0] });
        try std.testing.expect(less[0] > 100 and less[0] < 12000 and more[0] < less[0] / 4);
    }
}
