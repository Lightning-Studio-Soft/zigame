//! **How big a model is in a pose** (docs/UI.md -> "A 3D model on a screen"): the box round
//! it where a clip has it at its start. A character's file mostly holds its arms out, and
//! `gltf.Model.bounds` is the box of that.
const std = @import("std");
const animator = @import("../animation/animator.zig");
const gltf = @import("gltf.zig");
const math = @import("../math/vec.zig");

/// Of a part with more corners than this only every second one is looked at, or every third:
/// a box is not off by what lies between two that are next to each other.
const enough_corners = 4096;

/// The box of the parts of `model` that are called `name`, of all of them for null, where
/// `clip` has them at its start; as its file has them without one. Null when nothing is
/// called that. `scratch` is not given back what the pose was worked out in.
pub fn of(scratch: std.mem.Allocator, model: *const gltf.Model, name: ?[]const u8, clip: ?*const gltf.Animation) error{OutOfMemory}!?gltf.Bounds {
    const posed = clip orelse return model.boundsNamed(name);
    if (!model.isSkinned()) return model.boundsNamed(name);
    const placed = try animator.worldMatrices(scratch, model, try animator.evaluateLocals(scratch, model, posed, 0));
    var box = gltf.Bounds.empty;
    var is_any = false;
    for (model.primitives) |*primitive| {
        if (name) |wanted| if (!std.mem.eql(u8, primitive.name, wanted)) continue;
        const joints: ?[]const math.Mat = if (primitive.skin) |skin| try animator.jointMatrices(scratch, &model.skins[skin], placed) else null;
        const corners = primitive.mesh.vertices;
        const step = 1 + corners.len / enough_corners;
        var index: usize = 0;
        while (index < corners.len) : (index += step) {
            const corner = &corners[index];
            var at = [3]f32{ corner.px, corner.py, corner.pz };
            if (joints) |matrices| if (primitive.skin_vertices) |weights| {
                const moved = animator.skinPosition(weights[index], matrices, math.vec3(at[0], at[1], at[2]));
                at = .{ moved[0], moved[1], moved[2] };
            };
            box.include(gltf.placePoint(primitive.transform, at));
            is_any = true;
        }
    }
    return if (is_any) box else null;
}

test {
    _ = @import("posed_bounds_tests.zig");
}
