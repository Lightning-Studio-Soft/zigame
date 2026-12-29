//! **Drawing a mesh's detail levels** (docs/ASSETS.md → "Detail levels"):
//! what `world_instances.zig` draws instead of a loaded primitive that has
//! levels. Split out of `world_renderer.zig`; every function takes the
//! `WorldRenderer` it draws with.
//!
//! The choice is `detail_choice.zig`'s. A picture read back (a screenshot, a
//! golden, a thumbnail) always draws the full mesh, so none depends on the
//! frames before it; a view of the detail levels chooses them afresh.
const std = @import("std");
const wgpu = @import("wgpu");
const cooker = @import("../assets/cooker.zig");
const texture_cook = @import("../assets/texture_cook.zig");
const math = @import("../math/vec.zig");
const Entity = @import("../ecs/world.zig").Entity;
const culling = @import("culling.zig");
const detail_choice = @import("detail_choice.zig");
const forward = @import("forward_pipeline.zig");
const world_renderer = @import("world_renderer.zig");

const WorldRenderer = world_renderer.WorldRenderer;

/// How far a level may stray from the full mesh on the screen, in pixels.
pub const pixels = 1;

pub const Detail = struct {
    /// A host that draws frame after frame turns it on (`setAssetUse`).
    on: bool = false,
    choices: detail_choice.Choices = .{},
    /// This frame's camera; null draws every mesh in full.
    view: ?detail_choice.View = null,
    /// How many pixels tall the picture is seen, for a choice made apart from
    /// `view` (a `Terrain` on a height map).
    height: u32 = 0,
};

/// One or two meshes to draw in a primitive's place.
pub const Parts = struct {
    meshes: [2]forward.MeshBuffer,
    /// What each draws with: the occluder fade, or its side of the cross-fade
    /// (`InstanceData.Flags.fade`).
    fades: [2]f32,
    len: usize = 1,

    /// Whether part `index` casts the shadow: one of the two does.
    pub fn casts(_: *const Parts, index: usize) bool {
        return index == 0;
    }
};

/// What a host draws its frames for.
pub const Use = enum {
    /// A picture to keep: every triangle and every texel. What a renderer
    /// starts as.
    still,
    /// Frame after frame: detail levels, and compressed textures where they
    /// are made, with the missing ones made beside the game.
    live,
    /// The same without making any: a packaged game brings its own.
    packaged,
    /// The same with everything made before the first frame, to be measured.
    measured,
    /// Detail levels as the game draws them, and every texel: a picture of
    /// what the frame costs (`frame_view_reading.zig`).
    viewed,
};

/// Draw for `use` from now on. What was loaded for another loads again.
pub fn setAssetUse(self: *WorldRenderer, use: Use) void {
    const levels = use != .still;
    const blocks = wgpu.wgpuDeviceHasFeature(self.device, wgpu.WGPUFeatureName_TextureCompressionBC) != 0;
    const textures: texture_cook.Mode = if (use == .still or use == .viewed or !blocks)
        .exact
    else if (use == .measured and cooker.worthwhile) .cook else .kept;
    self.assets.cooks = use == .live and cooker.worthwhile;
    self.assets.prepare.read_only = use == .packaged;
    if (levels == self.detail.on and textures == self.assets.prepare.textures) return;
    if (self.assets.loads > 0) self.assets.clear();
    self.detail.on = levels;
    self.assets.prepare.levels = levels;
    self.assets.setTextures(textures);
}

pub fn beginDetail(self: *WorldRenderer, view_proj: math.Mat, eye: math.Vec, height: u32) void {
    self.detail.view = null;
    self.detail.height = height;
    if (!self.detail.on or self.capturing or (self.readback and !self.views.needsLevels())) return;
    self.detail.choices.begin();
    self.detail.view = .of(.{ view_proj[0], view_proj[1], view_proj[2], view_proj[3] }, .{ eye[0], eye[1], eye[2] }, height);
}

/// What to draw for `mesh`, primitive `index` of `entity`'s model. `bounds`
/// null (a hand-made `Lod` beside it, `MeshRenderer.detail_levels` off) is the
/// full mesh; so is one the occluder fade is drawing through.
pub fn partsOf(self: *WorldRenderer, entity: Entity, index: usize, mesh: *const forward.MeshBuffer, bounds: ?culling.Box, model: math.Mat, fade: f32) !Parts {
    const full = Parts{ .meshes = .{ mesh.*, mesh.* }, .fades = .{ fade, 0 } };
    if (mesh.level_count == 0 or self.kept.recorder != null) return full;
    const view = self.detail.view orelse return full;
    const box = bounds orelse return full;
    // A mesh that is kept is chosen with the others (`Kept.chooseLevels`),
    // drawn anew this frame or not.
    if (self.kept.ready) if (self.kept.table.shownLevel(entity, @intCast(index))) |shown| return partsFor(mesh, shown, fade);
    var errors: [forward.most_levels]f32 = undefined;
    for (mesh.levels[0..mesh.level_count], errors[0..mesh.level_count]) |level, *slot| slot.* = level.err;

    const placed = culling.transformBox(box, model);
    var radius: f32 = 0;
    for (placed.min, placed.max) |low, high| radius += (high - low) * (high - low) * 0.25;
    var scale: f32 = 0;
    for (0..3) |axis| scale = @max(scale, math.length3(model[axis])[0]);
    const middle = placed.center();
    const allowed = view.allowed(.{ middle[0], middle[1], middle[2] }, @sqrt(radius), scale, pixels);
    return partsFor(mesh, try self.detail.choices.show(self.allocator, .{ .entity = @intCast(entity), .primitive = @intCast(index) }, errors[0..mesh.level_count], allowed), fade);
}

pub fn partsFor(mesh: *const forward.MeshBuffer, shown: detail_choice.Shown, fade: f32) Parts {
    const leaving = if (fade > 0) null else shown.leaving;
    var parts = Parts{ .meshes = .{ atLevel(mesh, shown.level), mesh.* }, .fades = .{ fade, 0 } };
    if (leaving) |level| {
        parts.meshes[1] = atLevel(mesh, level);
        // The one coming in draws exactly the pixels the other gave up.
        parts.fades = .{ -(1 - shown.gone), shown.gone };
        parts.len = 2;
    }
    return parts;
}

pub fn atLevel(mesh: *const forward.MeshBuffer, level: u8) forward.MeshBuffer {
    var out = mesh.*;
    out.level_count = 0;
    out.extra_count = 0;
    if (level == 0) return out;
    out.index_buffer = mesh.levels[level - 1].index_buffer;
    out.index_count = mesh.levels[level - 1].index_count;
    return out;
}
