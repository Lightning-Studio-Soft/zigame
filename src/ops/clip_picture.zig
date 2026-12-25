//! **A clip of a model, moment by moment** (`render_asset` with `clip`, docs/ASSETS.md → "A clip,
//! picture by picture"): the moments its strip shows, the box they all fit in, so that no hand
//! leaves a picture, and the ground the model stands on at rest, where a foot that sinks into it
//! or floats over it shows.
//!
//! Core tier: read off the model on the CPU, by the arithmetic its `Animator` is drawn with.
const std = @import("std");
const gltf = @import("../assets/gltf.zig");
const math = @import("../math/vec.zig");
const animator = @import("../animation/animator.zig");
const layer_names = @import("../animation/layer_names.zig");
const Animator = @import("../components/animator.zig").Animator;

const Allocator = std.mem.Allocator;

/// The views a clip is drawn from when none is asked for: its steps from the
/// side, and what its arms do.
pub const default_views = [_][]const u8{ "left", "three_quarter" };

/// Most clips a refusal names.
const max_listed = 12;

/// One clip ready to be drawn. Lives in the arena it was made with.
pub const ClipPicture = struct {
    clip: *const gltf.Animation,
    /// How long it is; 0 when it stands still.
    seconds: f32,
    /// Seconds into the clip of each picture of a view, from its start to its
    /// end. Just one for a pose kept as a file, which stands still.
    times: []const f32,
    /// The box round what is drawn at every one of them, in metres.
    bounds: gltf.Bounds,
    /// How high the ground is: the lowest point of the whole model at rest.
    ground: f32,

    /// The clip `name` of the model at `path` in `frames` pictures, of the
    /// parts `fragment` names (all of them when null). Null when there is
    /// nothing to draw, with the reason in `refused`.
    pub fn of(arena: Allocator, scratch: Allocator, model: *const gltf.Model, path: []const u8, fragment: ?[]const u8, name: []const u8, frames: u32, refused: *[]const u8) !?ClipPicture {
        const clip = model.findAnimation(name) orelse {
            refused.* = try unknown(arena, model, path, name);
            return null;
        };
        if (name.len >= (Animator{}).clip.len) {
            refused.* = try std.fmt.allocPrint(arena, "{s}: \"{s}\" is longer than an Animator can name ({d} bytes)", .{ path, name, (Animator{}).clip.len - 1 });
            return null;
        }
        const still = clip.source == .pose or !(clip.duration > 0);
        const seconds: f32 = if (still) 0 else clip.duration;
        const times = try arena.alloc(f32, if (still) 1 else @max(frames, 1));
        for (times, 0..) |*time, index| time.* = if (times.len == 1) 0 else seconds * @as(f32, @floatFromInt(index)) / @as(f32, @floatFromInt(times.len - 1));
        var bounds = gltf.Bounds.empty;
        for (model.primitives) |*primitive| {
            if (isDrawn(primitive, fragment) and influences(primitive) == null) {
                for (primitive.mesh.vertices) |vertex| bounds.include(gltf.placePoint(primitive.transform, .{ vertex.px, vertex.py, vertex.pz }));
            }
        }
        for (times) |time| try include(scratch, model, fragment, clip, time, &bounds);
        for (bounds.min, bounds.max) |low, high| {
            if (std.math.isFinite(low) and std.math.isFinite(high)) continue;
            refused.* = try std.fmt.allocPrint(arena, "{s}: the clip \"{s}\" has positions that are not numbers", .{ path, name });
            return null;
        }
        return .{ .clip = clip, .seconds = seconds, .times = times, .bounds = bounds, .ground = if (model.bounds()) |rest| rest.min[1] else 0 };
    }

    /// What plays it at picture `picture` of a view.
    pub fn playing(self: *const ClipPicture, picture: usize) Animator {
        var state = Animator{ .playing = false, .loop = false, .time = self.times[picture] };
        state.setClip(self.clip.name);
        return state;
    }
};

/// How many pictures stand side by side on a sheet of `views` views with
/// `pictures` each, every view beginning a row: four, and more where the sheet
/// would be taller than it is wide.
pub fn columnsFor(views: u32, pictures: u32) u32 {
    if (pictures <= 1) return std.math.clamp(views, 1, 4);
    var columns: u32 = @min(pictures, 4);
    while (columns < pictures and views * ((pictures + columns - 1) / columns) > columns) columns += 1;
    return columns;
}

/// True when the `#Node` selector `fragment` draws this primitive.
fn isDrawn(primitive: *const gltf.Primitive, fragment: ?[]const u8) bool {
    return if (fragment) |wanted| std.mem.eql(u8, primitive.name, wanted) else true;
}

/// What bones move its vertices, when some do.
fn influences(primitive: *const gltf.Primitive) ?[]const gltf.SkinVertex {
    return if (primitive.skin == null) null else primitive.skin_vertices;
}

/// Grow `box` to hold every skinned vertex as it is drawn at `time`: the vertex
/// shader's sums, then the primitive's placement.
fn include(scratch: Allocator, model: *const gltf.Model, fragment: ?[]const u8, clip: *const gltf.Animation, time: f32, box: *gltf.Bounds) !void {
    const locals = try animator.evaluateLocals(scratch, model, clip, time);
    defer scratch.free(locals);
    const world = try animator.worldMatrices(scratch, model, locals);
    defer scratch.free(world);
    for (model.skins, 0..) |*skin, index| {
        const joints = try animator.jointMatrices(scratch, skin, world);
        defer scratch.free(joints);
        for (model.primitives) |*primitive| {
            if (primitive.skin != @as(?u32, @intCast(index)) or !isDrawn(primitive, fragment)) continue;
            const weights = influences(primitive) orelse continue;
            for (primitive.mesh.vertices, weights) |vertex, influence| {
                const posed = animator.skinPosition(influence, joints, math.vec3(vertex.px, vertex.py, vertex.pz));
                box.include(gltf.placePoint(primitive.transform, .{ posed[0], posed[1], posed[2] }));
            }
        }
    }
}

/// Why there is no such clip, with the ones there are.
fn unknown(arena: Allocator, model: *const gltf.Model, path: []const u8, name: []const u8) error{OutOfMemory}![]const u8 {
    if (model.animations.len == 0) return std.fmt.allocPrint(arena, "{s} has no clips: its file has none, and none is kept or borrowed beside it", .{path});
    var names: std.ArrayList(u8) = .empty;
    for (model.animations, 0..) |clip, index| {
        if (index == max_listed) {
            try names.appendSlice(arena, ", …");
            break;
        }
        if (index > 0) try names.appendSlice(arena, ", ");
        try names.appendSlice(arena, clip.name);
    }
    const nearest = if (layer_names.nearestClip(model, name)) |meant| try std.fmt.allocPrint(arena, "; did you mean \"{s}\"?", .{meant}) else "";
    return std.fmt.allocPrint(arena, "{s} has no clip \"{s}\"{s} (it has: {s})", .{ path, name, nearest, names.items });
}

test {
    _ = @import("clip_picture_tests.zig");
}
