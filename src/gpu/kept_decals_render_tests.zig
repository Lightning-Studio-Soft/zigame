//! **Decals on draws that are kept** (docs/RENDERING.md → "Decals", "Kept
//! draws"). Whatever becomes of a decal, and of what it lies on, the picture is
//! the one with every draw collected anew, the decals know the same meshes, and
//! nothing is made or moved for it.
const std = @import("std");
const world_renderer = @import("world_renderer.zig");
const kept_tests = @import("kept_draws_render_tests.zig");
const components = @import("../components/mod.zig");
const Entity = @import("../ecs/world.zig").Entity;
const Transform = @import("../math/transform.zig").Transform;
const math = @import("../math/vec.zig");

const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const Decal = components.Decal;
const Change = kept_tests.Change;
const Pair = kept_tests.Pair;
const Stage = kept_tests.Stage;
const Way = kept_tests.Way;

/// A decal with a picture of tiles, under `parent` if there is one.
fn lay(pair: *Pair, name: []const u8, place: Transform, decal: Decal, parent: ?Entity) !void {
    const entity = try pair.world.createNamedEntity(name);
    try pair.world.setComponent(entity, Transform, place);
    var mark = decal;
    mark.setTexture("assets/tiles.png");
    try pair.world.setComponent(entity, Decal, mark);
    if (parent) |above| try pair.world.setParent(entity, above);
}

fn named(pair: *Pair, name: []const u8) Entity {
    for (pair.world.entitiesWith(Decal)) |entity| if (std.mem.eql(u8, pair.world.getName(entity).?, name)) return entity;
    unreachable;
}

fn decalOf(pair: *Pair, name: []const u8) *Decal {
    return pair.world.getComponentMut(named(pair, name), Decal).?;
}

const over_the_boxes = Transform.ident.translate(.{ -1, 0.5, 3.5, 0 });
const from_the_side = world_renderer.EntityCamera.lookingAt(.{ -7, 4, 11, 1 }, .{ -1, 0.5, 4, 1 });

const decal_changes = [_]Change{
    .{ .name = "one over the floor and what stands on it", .make = struct {
        fn make(pair: *Pair, _: *Stage) !void {
            try lay(pair, "Mark", over_the_boxes, .{ .size = .{ 6, 3, 3, 0 }, .color = .{ 0.4, 0.9, 1, 0.9 }, .normal_fade = 0 }, null);
        }
    }.make },
    .{ .name = "it is lit", .make = struct {
        fn make(pair: *Pair, _: *Stage) !void {
            decalOf(pair, "Mark").lit = true;
        }
    }.make },
    .{ .name = "with bumps and a gloss of its own", .make = struct {
        fn make(pair: *Pair, _: *Stage) !void {
            var look = components.MaterialComponent{ .roughness = 0.15, .metallic = 0.6 };
            look.setNormalTexture("assets/tiles.png");
            try pair.world.setComponent(named(pair, "Mark"), components.MaterialComponent, look);
        }
    }.make },
    .{ .name = "a crate that takes none", .make = struct {
        fn make(pair: *Pair, stage: *Stage) !void {
            pair.renderer_of(stage.crate).receive_decals = false;
        }
    }.make },
    .{ .name = "none that is not lit either", .make = struct {
        fn make(pair: *Pair, _: *Stage) !void {
            decalOf(pair, "Mark").lit = false;
        }
    }.make },
    .{ .name = "the crate takes it, and goes under it", .make = struct {
        fn make(pair: *Pair, stage: *Stage) !void {
            pair.renderer_of(stage.crate).receive_decals = true;
            pair.at(stage.crate).position += math.vec3(0.7, 0, 0.3);
        }
    }.make },
    .{ .name = "a crate whose surface has depth", .make = struct {
        fn make(pair: *Pair, stage: *Stage) !void {
            var deep = components.MaterialComponent{ .base_color = .{ 0.7, 0.6, 0.5, 1 }, .depth = 0.2, .uv_scale = .{ 2, 2, 0, 0 } };
            deep.setHeightTexture("assets/tiles.png");
            try pair.wear(stage.crate, deep);
        }
    }.make },
    .{ .name = "lit again, over dirt", .make = struct {
        fn make(pair: *Pair, stage: *Stage) !void {
            decalOf(pair, "Mark").lit = true;
            try pair.world.setComponent(stage.crate, components.SurfaceWear, .{ .dirt = 0.8, .patch_size = 0.5 });
        }
    }.make },
    .{ .name = "the decal elsewhere, turned and larger", .make = struct {
        fn make(pair: *Pair, _: *Stage) !void {
            pair.at(named(pair, "Mark")).* = Transform.ident.withRotation(math.vec3_up, 0.5).translate(.{ 0.4, 0.5, 5.5, 0 });
            decalOf(pair, "Mark").size = .{ 9, 5, 7, 0 };
        }
    }.make },
    .{ .name = "another over it", .make = struct {
        fn make(pair: *Pair, _: *Stage) !void {
            try lay(pair, "Second", over_the_boxes, .{ .size = .{ 3, 3, 3, 0 }, .color = .{ 1, 0.2, 0.9, 1 }, .order = 1, .lit = true }, null);
        }
    }.make },
    .{ .name = "and under it", .make = struct {
        fn make(pair: *Pair, _: *Stage) !void {
            decalOf(pair, "Second").order = -1;
        }
    }.make },
    .{ .name = "one for the crate alone", .make = struct {
        fn make(pair: *Pair, stage: *Stage) !void {
            pair.world.destroyEntity(named(pair, "Second"));
            try lay(pair, "Own", .ident, .{ .size = .{ 5, 5, 5, 0 }, .color = .{ 1, 1, 0.1, 1 }, .normal_fade = 0, .order = 2, .only_parent = true }, stage.crate);
        }
    }.make },
    .{ .name = "and for what hangs under the crate", .make = struct {
        fn make(pair: *Pair, stage: *Stage) !void {
            const lid = try pair.mesh("sphere", "white", Transform.ident.withScale(0.6).translate(.{ 0.4, 0.9, 0.3, 0 }));
            try pair.world.setParent(lid, stage.crate);
        }
    }.make },
    .{ .name = "one for the box beside it, which was there before", .make = struct {
        fn make(pair: *Pair, stage: *Stage) !void {
            try lay(pair, "Other", .ident, .{ .size = .{ 5, 5, 5, 0 }, .color = .{ 0.1, 0.2, 1, 1 }, .normal_fade = 0, .order = 2, .only_parent = true, .lit = true }, stage.tiled);
        }
    }.make },
    .{ .name = "the eye elsewhere", .make = struct {
        fn make(pair: *Pair, _: *Stage) !void {
            pair.view = from_the_side;
        }
    }.make },
    .{ .name = "an eye that sees none", .make = struct {
        fn make(pair: *Pair, _: *Stage) !void {
            pair.view = .lookingAt(.{ 0, 5, -4, 1 }, .{ 0, 1, -14, 1 });
        }
    }.make },
    .{ .name = "and sees them again", .make = struct {
        fn make(pair: *Pair, _: *Stage) !void {
            pair.view = from_the_side;
        }
    }.make },
    .{ .name = "a pose, a shape and a model of parts under them", .make = struct {
        fn make(pair: *Pair, stage: *Stage) !void {
            for ([_]Entity{ stage.walker, stage.quad, stage.pair, stage.looks }, 0..) |entity, index| {
                pair.at(entity).position = .{ @as(f32, @floatFromInt(index)) - 1.5, 0.3, 5.5, 0 };
            }
        }
    }.make },
    .{ .name = "one that fades with how far it is", .make = struct {
        fn make(pair: *Pair, _: *Stage) !void {
            decalOf(pair, "Mark").fade_distance = 10;
        }
    }.make },
    .{ .name = "one without what it was for", .make = struct {
        fn make(pair: *Pair, stage: *Stage) !void {
            pair.world.destroyEntity(stage.crate);
        }
    }.make },
    .{ .name = "none at all", .make = struct {
        fn make(pair: *Pair, _: *Stage) !void {
            while (pair.world.entitiesWith(Decal).len > 0) pair.world.destroyEntity(pair.world.entitiesWith(Decal)[0]);
        }
    }.make },
};

test "kept decals: whatever becomes of one and of what it lies on, the picture is the one collected anew" {
    try kept_tests.expectEach(&decal_changes, .here);
}

test "kept decals: and so when the GPU lays the draws out" {
    try kept_tests.expectEach(&decal_changes, .gpu);
}

test "kept decals: and so when what others hide is left out" {
    try kept_tests.expectEach(&decal_changes, .hiding);
}

test "kept decals: a mesh fades out before a follow camera with what lies on it" {
    for (std.enums.values(Way)) |way| {
        const pair = try Pair.create(way);
        defer pair.destroy();
        const stage = try Stage.build(pair);
        const eye = try pair.world.createNamedEntity("Camera");
        try pair.world.setComponent(eye, Transform, Transform.ident);
        try pair.world.setComponent(eye, components.CameraComponent, .{ .fov = 55 });
        try pair.world.setComponent(eye, components.FollowCamera, .{ .target = stage.tiled });
        try lay(pair, "Mark", Transform.ident.translate(.{ 0, 1, 6, 0 }), .{ .size = .{ 8, 4, 6, 0 }, .color = .{ 0.4, 0.9, 1, 0.9 }, .normal_fade = 0, .lit = true }, null);
        for (0..12) |step| {
            const across = @as(f32, @floatFromInt(step)) * 0.5 - 3;
            pair.at(eye).* = .{ .position = .{ across, 1.5, 12, 0 } };
            pair.view = world_renderer.gameCamera(&pair.world);
            pair.time += 1.0 / 30.0;
            _ = try pair.frame("a fading mesh under a decal");
        }
        try expect(pair.kept().frameStats().faded > 0);
    }
}

test "kept decals: a mesh is looked for under every decal only while it takes none or lies behind itself" {
    const pair = try Pair.create(.here);
    defer pair.destroy();
    const stage = try Stage.build(pair);
    // Neither lit nor for its parent alone, it has nothing to know but that.
    try lay(pair, "Mark", over_the_boxes, .{ .size = .{ 6, 3, 3, 0 } }, null);
    try pair.settle();
    const kept = pair.kept();
    try expectEqual(null, kept.decal_plan.coverOf(kept.kept.table.choosy > 0));
    pair.renderer_of(stage.crate).receive_decals = false;
    _ = try pair.frame("one that takes none");
    try expect(kept.decal_plan.coverOf(kept.kept.table.choosy > 0) != null);
    pair.renderer_of(stage.crate).receive_decals = true;
    _ = try pair.frame("it takes them again");
    try expectEqual(null, kept.decal_plan.coverOf(kept.kept.table.choosy > 0));
    var deep = components.MaterialComponent{ .depth = 0.2 };
    deep.setHeightTexture("assets/tiles.png");
    try pair.wear(stage.crate, deep);
    _ = try pair.frame("one with depth");
    try expect(kept.decal_plan.coverOf(kept.kept.table.choosy > 0) != null);
    pair.world.destroyEntity(stage.crate);
    _ = try pair.frame("without it");
    try expectEqual(null, kept.decal_plan.coverOf(kept.kept.table.choosy > 0));
}

test "kept decals: one that comes, goes about and leaves has nothing made again" {
    const pair = try Pair.create(.here);
    defer pair.destroy();
    const stage = try Stage.build(pair);
    try pair.settle();
    const kept = &pair.kept().kept;
    const made = kept.made;
    const moved = kept.moved;
    for ([_]bool{ false, true }) |lit| {
        try lay(pair, "Mark", over_the_boxes, .{ .size = .{ 4, 3, 3, 0 }, .lit = lit }, null);
        try lay(pair, "Own", .ident, .{ .size = .{ 4, 4, 4, 0 }, .color = .{ 1, 1, 0, 1 }, .only_parent = true, .lit = lit }, stage.tiled);
        for (0..6) |_| {
            pair.at(named(pair, "Mark")).position[0] += 0.4;
            try expect(try pair.frame("a decal on its way"));
            try expect(kept.ready);
        }
        for ([_][]const u8{ "Mark", "Own" }) |name| pair.world.destroyEntity(named(pair, name));
        try expect(try pair.frame("without it"));
    }
    try expectEqual(made, kept.made);
    try expectEqual(moved, kept.moved);
}
