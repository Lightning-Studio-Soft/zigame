//! Where the screen-space reflections stand in the world's frame
//! (docs/RENDERING.md → "Screen-space reflections"; methods of
//! `WorldRenderer`, which re-declares them): whether a frame has any, the run
//! over the opaque picture, and the run over the water and the glass.
const wgpu = @import("wgpu");
const math = @import("../math/vec.zig");
const post_pipeline_mod = @import("post_pipeline.zig");
const post_reflections = @import("post_reflections.zig");
const WorldRenderer = @import("world_renderer.zig").WorldRenderer;

/// Which of the frame's two runs have something glossy to work on.
pub const Plan = struct {
    solid: bool = false,
    translucent: bool = false,

    pub fn any(self: Plan) bool {
        return self.solid or self.translucent;
    }
};

/// What this frame reflects: nothing, and at no cost, unless its camera asks
/// for reflections and a mesh in view is glossy enough to have them.
/// `small_things` and `over_time` are `post_reflections.Frame`'s.
pub fn planReflections(self: *WorldRenderer, params: ?post_pipeline_mod.Params, projection: math.Mat, view: math.Mat, width: u32, height: u32, small_things: bool, over_time: ?post_reflections.OverTime) Plan {
    const asked = params orelse return .{};
    if (asked.ssr <= 0) return .{};
    const plan = Plan{
        .solid = post_reflections.anyGlossy(&self.pipeline, self.draws.items[0..self.opaque_count], self.instances.items, asked.ssr_max_roughness),
        .translucent = post_reflections.anyGlossy(&self.pipeline, self.draws.items[self.opaque_count..], self.instances.items, asked.ssr_max_roughness),
    };
    if (!plan.any()) return plan;
    if (self.reflections == null) self.reflections = .init(self.device, self.queue);
    self.reflections.?.beginFrame(.{ .width = width, .height = height, .params = asked, .projection = projection, .view = view, .small_things = small_things, .over_time = over_time });
    return plan;
}

/// The opaque picture in `picture`, its glossy surfaces reflecting, in the
/// view it answers. The decals are drawn after this, over the reflections;
/// what the rays read has them already, so a poster on a wall shows in the
/// floor under it and the paint on the floor stays paint.
pub fn reflectSolid(self: *WorldRenderer, picture: wgpu.WGPUTextureView, max_roughness: f32, inv_view_proj: math.Mat, width: u32, height: u32) wgpu.WGPUTextureView {
    const reflections = &self.reflections.?;
    const target = reflections.targetFor(picture, self.post.hdrView());
    var lit = picture;
    if (self.decal_draws.items.len > 0) {
        reflections.copy(&self.pipeline, picture, target);
        self.drawDecals(target, inv_view_proj, width, height, true);
        lit = target;
    }
    reflections.apply(&self.pipeline, self.draws.items[0..self.opaque_count], self.instances.items, max_roughness, picture, lit, target, true);
    return target;
}

/// The same for the translucent meshes, over the picture they are drawn into.
pub fn reflectTranslucent(self: *WorldRenderer, picture: wgpu.WGPUTextureView, max_roughness: f32) wgpu.WGPUTextureView {
    const reflections = &self.reflections.?;
    const target = reflections.targetFor(picture, self.post.hdrView());
    reflections.apply(&self.pipeline, self.draws.items[self.opaque_count..], self.instances.items, max_roughness, picture, picture, target, false);
    return target;
}

/// The frame's decals onto `target` (docs/RENDERING.md → "Decals"). No decal,
/// no pass.
pub fn drawDecals(self: *WorldRenderer, target: wgpu.WGPUTextureView, inv_view_proj: math.Mat, width: u32, height: u32, hdr: bool) void {
    const began = self.work.begin(self.decal_draws.items.len != 0);
    defer self.work.end(.decals, began);
    self.decal_pipeline.render(
        self.pipeline.scene_bind_group,
        target,
        self.pipeline.depth_view,
        self.pipeline.depth_generation,
        inv_view_proj,
        width,
        height,
        self.decal_instances.items,
        self.decal_draws.items,
        hdr,
    );
}
