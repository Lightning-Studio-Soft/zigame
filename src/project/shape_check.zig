//! `zigame check` for shapes (docs/RENDERING.md → "Animation" → "Morph targets"):
//! each shape a `BlendShapes` wears is one that the model its entity draws has; and
//! a project made with zigame 1.0 is told of a model whose clips and file reach no
//! further than the first 64 shapes of a part there. Neither shows on the screen as
//! anything but a face that does not move.
const std = @import("std");
const components = @import("../components/mod.zig");
const world_mod = @import("../ecs/world.zig");
const project_mod = @import("project.zig");
const behaviour = @import("behaviour.zig");
const asset_path = @import("../assets/asset_path.zig");
const gltf = @import("../assets/gltf.zig");
const layer_names = @import("../animation/layer_names.zig");
const layer_check = @import("layer_check.zig");
const shape_limit = @import("../animation/morph.zig").first_shapes;

const Allocator = std.mem.Allocator;
const Project = project_mod.Project;
const World = world_mod.World;
const Hint = layer_check.Hint;

/// What to say of a model whose part has `{d}` shapes, in a project of 1.0.
pub const held_back = "{s} has {d} shapes (morph targets) in one part, and this project keeps to zigame 1.0's first " ++ std.fmt.comptimePrint("{d}", .{shape_limit}) ++ ": its clips, its own weights and a Morph move none of the others. `zigame behaviour <dir> on wear_every_shape` has them move all";

/// How many shapes the part of `model` with the most of them has.
pub fn mostInPart(model: *const gltf.Model) usize {
    var most: usize = 0;
    for (model.primitives) |*primitive| if (primitive.morph) |*morph| {
        most = @max(most, morph.targets.len);
    };
    return most;
}

/// Say once of the model at `path` that a project of 1.0 wears a part of its shapes.
/// `collector` has `add(severity, path, line, comptime fmt, args)` and
/// `isFirstLook(path)`.
pub fn checkModel(collector: anytype, project: *const Project, path: []const u8, model: *const gltf.Model) error{OutOfMemory}!void {
    const most = mostInPart(model);
    if (most <= shape_limit or behaviour.of(project.manifest()).wear_every_shape) return;
    if (!try collector.isFirstLook(path)) return;
    try collector.add(.warn, path, null, held_back, .{ path, most });
}

/// Check the `BlendShapes` of every entity in `world`.
pub fn check(allocator: Allocator, collector: anytype, project: *const Project, world: *const World, rel: []const u8) error{OutOfMemory}!void {
    var loaded: layer_check.Loaded = .{};
    defer loaded.deinit();
    for (world.entitiesWith(components.BlendShapes)) |entity| {
        const worn = world.getComponent(entity, components.BlendShapes) orelse continue;
        if (worn.list().len == 0) continue;
        var buffer: [96]u8 = undefined;
        const label = layer_check.labelOf(world, entity, &buffer);
        const mesh: []const u8 = if (world.getComponent(entity, components.MeshRenderer)) |renderer| renderer.getMesh() else "";
        const path = asset_path.parseRef(mesh).path;
        if (asset_path.kindOf(path) != .gltf) {
            try collector.add(.err, rel, null, "{s}: BlendShapes has no shapes to wear: it goes on the entity whose MeshRenderer draws the model (a .glb)", .{label});
            continue;
        }
        const model = (try loaded.get(allocator, project, path)) orelse continue;
        const most = mostInPart(model);
        if (most == 0) {
            try collector.add(.err, rel, null, "{s}: BlendShapes wears shapes, and {s} has none", .{ label, path });
            continue;
        }
        for (worn.list(), 1..) |*row, number| {
            const name = row.getShape();
            if (name.len == 0) {
                try collector.add(.warn, rel, null, "{s}: BlendShapes row {d} names no shape", .{ label, number });
                continue;
            }
            if (model.shapes.find(name) != null) continue;
            if (row.number()) |shape| {
                if (shape < most) continue;
                try collector.add(.err, rel, null, "{s}: BlendShapes wears shape {d}, and the most a part of {s} has is {d}, counted from 0", .{ label, shape, path, most });
                continue;
            }
            var hint = Hint.of(layer_names.nearestShape(model, name));
            try collector.add(.err, rel, null, "{s}: BlendShapes wears \"{s}\", which {s} does not have{s}", .{ label, name, path, hint.text() });
        }
    }
}

test {
    _ = @import("shape_check_tests.zig");
}
