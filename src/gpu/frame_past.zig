//! A renderer draws two lines of frames: a window's, one right after another,
//! and the pictures somebody asks for in between (a screenshot, `probe_pixels`,
//! a film), from another camera and at another size. What is measured against
//! the frame before (motion vectors, TAA, the picture rebuilt over time) would
//! take one line's frame for the other's past: a screenshot of a running game
//! would show in the window's next frames, and hold some of the window's. So
//! each line keeps its own (docs/RENDERING.md → "Motion vectors"), the meshes
//! rewritten on the CPU included: they hold the shape their line drew last. A
//! picture that is not part of a film keeps no past: it is the same whenever it
//! is asked for. A project without a `rendering.resolution` block has the one
//! line it had in 1.0, and the pictures it had.
//!
//! `WorldRenderer` holds the past of the line it draws, under the names below,
//! and the other line's in `past_aside`; `choose` swaps them. Where a crowd's
//! units stood is on the GPU beside the crowd, a place for each line
//! (`crowd_draw.State.motion`).
const std = @import("std");
const math = @import("../math/vec.zig");
const Entity = @import("../ecs/sparse_set.zig").Entity;
const world_motion = @import("world_motion.zig");
const layer_change = @import("layer_change.zig");
const post_effects = @import("post_effects.zig");
const post_reflections = @import("post_reflections.zig");
const sprite_motion = @import("sprite_motion.zig");
const temporal_upscaler = @import("temporal_upscaler.zig");
const velocity_pass = @import("velocity_pass.zig");
const world_cloth = @import("world_cloth.zig");
const world_skinning = @import("world_skinning.zig");
const world_terrain = @import("world_terrain.zig");
const WorldRenderer = @import("world_renderer.zig").WorldRenderer;

const Mat = math.Mat;

/// `previous_world` of a line whose next frame starts afresh: no world's.
pub const no_world = std.math.maxInt(u64);

/// One line of frames' past. Every field is one of `WorldRenderer`'s own, by
/// the same name; what each is for is said there.
pub const FramePast = struct {
    view_frame: u64 = 0,
    past_lacks: bool = false,
    previous_matrices: std.ArrayList(Mat) = .empty,
    previous_covered: std.ArrayList(bool) = .empty,
    previous_shown: std.ArrayList(bool) = .empty,
    previous_moves: u64 = 0,
    previous_frame: u64 = 0,
    previous_world: u64 = 0,
    previous_revision: u64 = 0,
    previous_assets: u32 = 0,
    previous_screen: [2]u32 = @splat(0),
    previous_view_proj: Mat = math.identity(),
    previous_shot: u64 = 0,
    previous_sky_proj: Mat = math.identity(),
    previous_eye: math.Vec = math.vec3_zero,
    motion: world_motion.Motion = .{},
    sprite_motion: sprite_motion.SpriteMotion = .{},
    velocity: ?velocity_pass.VelocityPass = null,
    layer_change: ?layer_change.LayerChange = null,
    effects: ?post_effects.PostEffects = null,
    shown_effects: ?post_effects.PostEffects = null,
    reflections: ?post_reflections.Reflections = null,
    temporal: ?temporal_upscaler.TemporalUpscaler = null,
    morph_buffers: std.AutoHashMapUnmanaged(world_skinning.MorphKey, world_skinning.MorphBuffer) = .empty,
    water_meshes: std.AutoHashMapUnmanaged(Entity, world_terrain.WaterMesh) = .empty,
    cloth_meshes: std.AutoHashMapUnmanaged(Entity, world_cloth.ClothMesh) = .empty,

    pub fn deinit(self: *FramePast, allocator: std.mem.Allocator) void {
        self.previous_matrices.deinit(allocator);
        self.previous_covered.deinit(allocator);
        self.previous_shown.deinit(allocator);
        self.motion.deinit(allocator);
        self.sprite_motion.deinit(allocator);
        if (self.velocity) |*pass| pass.deinit();
        if (self.layer_change) |*marks| marks.deinit();
        if (self.effects) |*effects| effects.deinit();
        if (self.shown_effects) |*effects| effects.deinit();
        if (self.reflections) |*reflections| reflections.deinit();
        if (self.temporal) |*temporal| temporal.deinit();
        self.dropShapes(allocator);
        self.morph_buffers.deinit(allocator);
        self.water_meshes.deinit(allocator);
        self.cloth_meshes.deinit(allocator);
        self.* = .{};
    }

    /// Release the meshes that are rewritten on the CPU, a morphed one's, the
    /// water's and the cloth's. The line's next frame that draws one makes it again.
    pub fn dropShapes(self: *FramePast, allocator: std.mem.Allocator) void {
        world_skinning.dropMorphBuffers(self, allocator);
        world_terrain.dropWaters(self, allocator);
        world_cloth.dropCloths(self);
    }
};

/// Put the past of the line this frame belongs to under the renderer's own
/// names: the window's, or that of the pictures somebody asked for. Those come
/// now and then and their past is as large as the window's: it is given back,
/// their shapes and their crowds' places with it, when the window goes on. True
/// when it is another line than the last frame's.
pub fn choose(renderer: *WorldRenderer, asked_for: bool) bool {
    if (asked_for == renderer.past_of_readbacks) return false;
    renderer.past_of_readbacks = asked_for;
    inline for (@typeInfo(FramePast).@"struct".field_names) |name| {
        std.mem.swap(@FieldType(FramePast, name), &@field(renderer, name), &@field(renderer.past_aside, name));
    }
    if (!asked_for) {
        startAfresh(&renderer.past_aside);
        // A worn mesh's group names the shape it had at rest.
        if (renderer.past_aside.morph_buffers.count() > 0) renderer.pipeline.surfaced.forgetGroups();
        renderer.past_aside.dropShapes(renderer.allocator);
        renderer.crowd_draw.dropPlaces(1);
    }
    return true;
}

/// A GPU error took work out of the frame just drawn: what that one kept for the next
/// may never have been drawn, so the next one of its line starts afresh.
pub fn lost(renderer: *WorldRenderer) void {
    renderer.past_lacks = true;
    if (renderer.air) |*state| state.air.lost();
    if (renderer.light_picture) |*picture| picture.lost();
}

/// Forget all of a line's past, and give back what is as large as a picture:
/// the next frame is that of a renderer just made. `line` is a `FramePast`, or
/// the renderer itself for the line it draws.
pub fn startAfresh(line: anytype) void {
    if (line.velocity) |*pass| pass.dropSurfaces();
    if (line.layer_change) |*marks| marks.dropSurfaces();
    if (line.effects) |*effects| effects.releaseSized();
    if (line.shown_effects) |*effects| effects.releaseSized();
    if (line.reflections) |*reflections| reflections.dropSurfaces();
    if (line.temporal) |*temporal| temporal.forget();
    line.previous_world = no_world;
    line.view_frame = 0;
    line.past_lacks = false;
}

test {
    _ = @import("frame_past_tests.zig");
    _ = @import("frame_past_render_tests.zig");
}
