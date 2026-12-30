//! **Water one sees into, made before a scene's first frame** on a card whose
//! driver compiles slowly (docs/RENDERING.md → "Spikes"): the engine's own, from
//! over it and from in it, together with the scene's lit pipelines (`lit_ahead.zig`).
//! Each holds the whole lit shader and more, so made as it is first seen it was a
//! halt of many seconds. A file of the project's has a thread of its own
//! (`water_shader.zig`).
const std = @import("std");
const wgpu = @import("wgpu");
const components = @import("../components/mod.zig");
const forward = @import("forward_pipeline.zig");
const pipeline_builder = @import("pipeline_builder.zig");
const pipeline_share = @import("pipeline_share.zig");
const water_pipeline = @import("water_pipeline.zig");
const WorldRenderer = @import("world_renderer.zig").WorldRenderer;

/// One of them, made on whatever thread.
pub const Making = struct {
    recipe: water_pipeline.Recipe,
    /// Where it belongs.
    slot: *pipeline_builder.Slot,
    answer: *forward.ShaderAnswer,
    pipeline: wgpu.WGPURenderPipeline = null,

    pub fn make(self: *Making) void {
        forward.ShaderAnswer.push(self.recipe.device);
        self.pipeline = self.recipe.make();
        self.answer.pop(self.recipe.device, null);
    }
};

/// Whether the engine draws `water`, and one sees into it.
pub fn isEngines(water: *const components.Water) bool {
    return water.clarity > 0 and water.shader_len == 0;
}

/// What is not there yet for the `kinds` of picture, `[hdr]`.
pub fn begin(renderer: *WorldRenderer, arena: std.mem.Allocator, kinds: [2]bool) error{OutOfMemory}![]Making {
    const sides = std.enums.values(water_pipeline.Side);
    const waters = &renderer.pipeline.water;
    var makings: std.ArrayList(Making) = .empty;
    try makings.ensureTotalCapacity(arena, sides.len * kinds.len);
    for (sides) |side| for (kinds, [_]bool{ false, true }) |asked, hdr| {
        const slot = waters.slotOf(&renderer.pipeline, side, hdr);
        if (!asked or slot.pipeline != null or slot.order != null) continue;
        const answer = forward.ShaderAnswer.create(renderer.allocator) catch continue;
        makings.appendAssumeCapacity(.{ .recipe = waters.recipeOf(&renderer.pipeline, side, hdr), .slot = slot, .answer = answer });
    };
    return makings.items;
}

/// Whether the compiler refused any. Threads may share one scope for what goes wrong,
/// so it may have been another shader that was made beside them (`custom_ahead.end`).
pub fn anyRefused(makings: []const Making) bool {
    for (makings) |making| if (!making.answer.isIn() or making.answer.problem() != null) return true;
    return false;
}

/// All of `makings` are made: draw with them, or, when any was `refused`, with none,
/// since only the draw that asks for one alone learns which it was.
pub fn end(makings: []Making, refused: bool) void {
    for (makings) |*making| {
        making.answer.release();
        if (refused) pipeline_share.releaseRenderPipeline(making.pipeline) else making.slot.pipeline = making.pipeline;
    }
}
