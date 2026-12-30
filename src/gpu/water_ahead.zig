//! **Water one sees into is made beside the frames of a window**, whatever the card
//! (docs/RENDERING.md → "Spikes"): the engine's own, from over it and from in it. Each
//! holds the whole lit shader and more, which takes a slow driver a quarter of a minute
//! at every start, and any driver seconds when it has never seen them. So flat water is
//! drawn meanwhile (`isReady`, `water_coming.zig`), from a scene's first frame on. That
//! one waits a second at most (`waitFor`), in which a driver has what it kept, and where
//! the driver compiles slowly not at all. A file of the project's has a thread of its own
//! (`water_shader.zig`).
//!
//! A run that is measured has both sides made with the scene's lit pipelines (`begin`,
//! `lit_ahead.zig`), before its first picture.
const std = @import("std");
const wgpu = @import("wgpu");
const blocking_io = @import("../util/blocking_io.zig");
const components = @import("../components/mod.zig");
const forward = @import("forward_pipeline.zig");
const meanwhile = @import("meanwhile.zig");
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

/// Whether a picture can have `side` of the engine's water: some form of it is there, or
/// the picture is one that waits for what it asks for. If not it is being made, and the
/// window goes on without: where the driver compiles slowly after all that the frame
/// needs, elsewhere at once.
pub fn isReady(owner: *forward.ForwardPipeline, side: water_pipeline.Side, hdr: bool) bool {
    if (owner.water.has(owner, side, hdr)) return true;
    // The frame that light which bounces comes into makes all it asks for itself, but no water.
    if (!owner.builder.beside) return owner.builder.alone or !owner.watched;
    // One for another sun, light or quality will do for the moment, and is on its way already.
    switch (owner.water.anyOrdered(owner, side, hdr)) {
        .made => return true,
        .making => return false,
        .none => {},
    }
    return owner.builder.without(owner.water.slotOf(owner, side, hdr), .{ .water = owner.water.recipeOf(owner, side, hdr) }, !owner.sparing);
}

/// Whether the engine's water is being made as a picture of this moment asks for it, which
/// has to be whole. What nobody has asked for yet is begun.
pub fn isMaking(renderer: *WorldRenderer, hdr: bool) bool {
    const owner = &renderer.pipeline;
    if (owner.builder.alone) return false;
    owner.builder.begin(renderer.allocator, true);
    var is_making = false;
    for (std.enums.values(water_pipeline.Side)) |side| {
        if (!owner.builder.without(owner.water.slotOf(owner, side, hdr), .{ .water = owner.water.recipeOf(owner, side, hdr) }, true)) is_making = true;
    }
    return is_making;
}

/// A window looks into water from over it: have what one sees in it made before somebody
/// dives.
pub fn expectDive(owner: *forward.ForwardPipeline, hdr: bool) void {
    _ = isReady(owner, .under, hdr);
}

/// A scene with such water is about to be shown in a window for the first time: have it made
/// for the `kinds` of picture, `[hdr]`, beside all else that scene needs.
pub fn order(owner: *forward.ForwardPipeline, kinds: [2]bool) void {
    for (std.enums.values(water_pipeline.Side)) |side| for (kinds, [_]bool{ false, true }) |asked, hdr| {
        if (asked) _ = isReady(owner, side, hdr);
    };
}

/// Give what `order` asked for until `ends` (`now`), and go on.
pub fn waitFor(owner: *forward.ForwardPipeline, allocator: std.mem.Allocator, kinds: [2]bool, ends: i96) void {
    const waited: pipeline_share.Wait = .begin();
    defer waited.end();
    while (true) {
        owner.builder.begin(allocator, true);
        var is_whole = true;
        for (std.enums.values(water_pipeline.Side)) |side| for (kinds, [_]bool{ false, true }) |asked, hdr| {
            if (asked and !isReady(owner, side, hdr)) is_whole = false;
        };
        if (is_whole or now() >= ends) return;
        if (meanwhile.hook) |answer| answer();
        std.Io.sleep(blocking_io.io(), .fromMilliseconds(1), .awake) catch {};
    }
}

pub fn now() i96 {
    return std.Io.Timestamp.now(blocking_io.io(), .awake).nanoseconds;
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
