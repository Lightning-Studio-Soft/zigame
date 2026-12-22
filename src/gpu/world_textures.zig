//! **What each draw needs of its textures** (docs/ASSETS.md → "Streamed
//! textures"): from where its mesh stands and how closely that packs its
//! pictures, the first mip level a pixel of the frame can read. Split out of
//! `world_renderer.zig`; every function takes the `WorldRenderer` it draws with.
//!
//! - It costs nothing while every texture is whole (`Stream.asking`).
//! - A draw the camera does not see asks too, for what it would need where it
//!   stands, and covers nothing: there is room for it or there is not.
//! - What cannot say how near its pictures are needs every level of them: a
//!   custom shader, a mesh nobody measured, a particle.
const std = @import("std");
const math = @import("../math/vec.zig");
const gltf = @import("../assets/gltf.zig");
const texture_mod = @import("../assets/texture.zig");
const texture_need = @import("../assets/texture_need.zig");
const culling = @import("culling.zig");
const forward = @import("forward_pipeline.zig");
const texture_stream = @import("texture_stream.zig");
const world_materials = @import("world_materials.zig");
const world_renderer = @import("world_renderer.zig");

const WorldRenderer = world_renderer.WorldRenderer;

/// How much larger than at rest a skinned mesh's box is taken: a pose reaches
/// out of it.
const pose_reach = 1.5;

/// The map each of `MaterialMaps.slots` holds, null for one read at its
/// largest level whatever the distance (a toon ramp, a face's shadow). A
/// surface's heights are in the ramp's place and its detail is in the face
/// shadow's, both laid out as its colour is.
const slot_maps = [texture_mod.MaterialMaps.slot_count]?gltf.Map{ .base_color, .metallic_roughness, .normal, .emissive, null, null, .occlusion };
const detail_slot = 5;

/// The camera of the frame about to be collected.
pub fn beginTextures(self: *WorldRenderer, view_proj: math.Mat, eye: math.Vec, target: *const world_renderer.ColorTarget) void {
    self.texture_view = .of(view_proj, .{ eye[0], eye[1], eye[2] }, target.width, target.height, 0);
    if (self.assets.stream) |stream| stream.begin();
    self.assets.watchRoom();
}

/// Whether the frame has to be collected again, because it is one that waits
/// for its textures and something it drew with has changed: a picture that is
/// read back has the levels it shows, and a host that loads as it goes has
/// everything from the first frame on.
pub fn texturesChanged(self: *WorldRenderer) bool {
    if (self.assets.ranOut()) return true;
    const stream = self.assets.stream orelse return false;
    if (!self.readback and !(self.assets.loading == .synchronous and stream.fresh)) return false;
    if (!self.assets.settleStreamed(!self.readback)) return false;
    if (self.assets.stream) |now| now.begin();
    return true;
}

/// Ask for the levels `mesh` shows of `material`'s maps where `model` puts it.
/// `bounds` is its box, null when it can leave it.
pub fn askTextures(self: *WorldRenderer, mesh: *const forward.MeshBuffer, material: *const world_materials.ResolvedMaterial, model: math.Mat, bounds: ?culling.Box, in_view: bool) void {
    const stream = self.assets.stream orelse return;
    if (!stream.asking) return;
    const maps = &material.maps;
    var sight: ?texture_need.Sight = null;
    const surface = &material.surface;
    const surfaced = !surface.parts().eql(.empty);
    for (maps.slots(), slot_maps, 0..) |slot, map, index| {
        const record = (slot orelse continue).stream orelse continue;
        const read_as = map orelse if (surfaced) .base_color else {
            record.ask(0, texture_stream.unknown_cover);
            continue;
        };
        const seen = sight orelse blk: {
            const box = bounds orelse if (mesh.rest_box) |rest| widened(rest) else null;
            const found: texture_need.Sight = if (box) |there| texture_need.sightOf(&self.texture_view, there, model, in_view) else .{ .pixel = 0, .cover = if (in_view) texture_stream.unknown_cover else 0 };
            sight = found;
            break :blk found;
        };
        const second = maps.second_uv.contains(read_as);
        // A shader of the game's own reads them as it likes.
        const density = if (material.custom != null) 0 else if (second) mesh.uv_density[1] else surface.density(mesh.uv_density[0] * tiling(material.params.uv_scale), material.params.uv_scale, seen.wider);
        const often = if (index == detail_slot) surface.detail_scale else 1;
        const level = seen.levelOf(density * often, record.size_log, self.texture_view.bias);
        record.ask(if (second or index == detail_slot) level else surface.firstLevel(level, record.size_log, &self.texture_view), seen.cover);
    }
}

/// How many times more of a picture a tiled surface shows a metre.
fn tiling(scale: [2]f32) f32 {
    return @sqrt(@abs(scale[0] * scale[1]));
}

fn widened(box: culling.Box) culling.Box {
    const middle = box.center();
    var out = box;
    for (&out.min, &out.max, middle) |*low, *high, at| {
        low.* = at + (low.* - at) * pose_reach;
        high.* = at + (high.* - at) * pose_reach;
    }
    return out;
}

test {
    _ = @import("texture_stream_render_tests.zig");
}
