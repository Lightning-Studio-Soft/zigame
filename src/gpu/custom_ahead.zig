//! **A game's own shaders, made before a scene's first frame** on a card whose
//! driver compiles slowly (docs/RENDERING.md → "Spikes"): those that the scene
//! shows, together with its lit pipelines (`lit_ahead.zig`), each for the kind of
//! picture that is drawn. Compiled as they are first drawn, one after the other,
//! each was a halt of its own, and the one of a model came in the middle of the
//! game, when its file was read.
//!
//! What cannot be read, breaks the contract or does not compile is left to the
//! draw that names it, which says what is wrong with it
//! (`WorldRenderer.customFor`).
const std = @import("std");
const wgpu = @import("wgpu");
const custom_module = @import("custom_module.zig");
const forward = @import("forward_pipeline.zig");
const pipeline_share = @import("pipeline_share.zig");
const world_materials = @import("world_materials.zig");
const shader_check = @import("../project/shader_check.zig");
const WorldRenderer = @import("world_renderer.zig").WorldRenderer;

/// A shader file, for one kind of mesh.
pub const Ask = struct {
    path: []const u8,
    skinned: bool,
    double_sided: bool = false,
};

/// What is made of one of them, on whatever thread.
pub const Making = struct {
    owner: *const forward.ForwardPipeline,
    entry: *world_materials.CustomEntry,
    shape: forward.CustomShape,
    /// `[hdr]`.
    kinds: [2]bool,
    module: wgpu.WGPUShaderModule,
    answer: *forward.ShaderAnswer,
    soft: @FieldType(forward.CustomPipelines, "soft"),
    made: [2]wgpu.WGPURenderPipeline = @splat(null),

    /// Whether threads have a scope each for what goes wrong, or share one, what
    /// one of them did wrong is in some answer: `end` hears them all.
    pub fn make(self: *Making) void {
        forward.ShaderAnswer.push(self.owner.device);
        for (&self.made, self.kinds, [_]bool{ false, true }) |*made, wanted, hdr| {
            if (wanted) made.* = self.owner.createCustomKind(self.module, self.shape, hdr);
        }
        self.answer.pop(self.owner.device, null);
    }

    fn drop(self: *Making) void {
        for (self.made) |made| if (made != null) pipeline_share.releaseRenderPipeline(made);
        pipeline_share.releaseShaderModule(self.module);
        if (self.soft) |soft| soft.allocator.free(soft.source);
    }
};

/// One of them again, for a sun that has turned soft (`gpu/pipeline_builder.zig`).
/// The compiler has taken the file once already.
pub const Recipe = struct {
    base: forward.PipelineBase,
    /// The game's file, of `pipeline_share.allocator`.
    source: []const u8,
    shape: forward.CustomShape,
    hdr: bool,
    weather: forward.Weathering,

    pub fn make(self: *const Recipe) wgpu.WGPURenderPipeline {
        const text = custom_module.compose(pipeline_share.allocator, self.source, self.shape.skinned, .both) catch return null;
        defer pipeline_share.allocator.free(text);
        const module = forward.createShaderModule(self.base.device, "custom_material", text);
        defer pipeline_share.releaseShaderModule(module);
        const made = self.base.createCustom(module, self.shape, self.hdr, self.weather, true);
        if (!pipeline_share.isRefused(self.base.device, made)) return made;
        // A frame with it in it would be dropped whole.
        pipeline_share.releaseRenderPipeline(made);
        return null;
    }

    pub fn deinit(self: *const Recipe) void {
        pipeline_share.allocator.free(self.source);
    }
};

/// Read `asks` and have their modules ready. `kinds` is `[hdr]`.
pub fn begin(renderer: *WorldRenderer, arena: std.mem.Allocator, asks: []const Ask, kinds: [2]bool) error{OutOfMemory}![]Making {
    var makings: std.ArrayList(Making) = .empty;
    try makings.ensureTotalCapacity(arena, asks.len);
    next: for (asks) |ask| {
        const entry = world_materials.entryFor(renderer, ask.path) orelse continue;
        if (entry.failed or entry.variant(ask.skinned, ask.double_sided).* != null) continue;
        for (makings.items) |other| if (other.entry == entry and other.shape.skinned == ask.skinned and other.shape.double_sided == ask.double_sided) continue :next;
        const source = renderer.assets.readText(arena, entry.path, shader_check.max_bytes) orelse continue;
        if (shader_check.check(source) != null) continue;
        const soft = renderer.pipeline.softSunOf(renderer.allocator, source) catch continue;
        const answer = forward.ShaderAnswer.create(renderer.allocator) catch {
            if (soft) |held| renderer.allocator.free(held.source);
            continue;
        };
        forward.ShaderAnswer.push(renderer.device);
        const module = renderer.pipeline.createCustomModule(arena, source, ask.skinned) catch null;
        answer.pop(renderer.device, null);
        if (module == null or !answer.isIn() or answer.problem() != null) {
            answer.release();
            if (module != null) pipeline_share.releaseShaderModule(module);
            if (soft) |held| renderer.allocator.free(held.source);
            continue;
        }
        makings.appendAssumeCapacity(.{ .owner = &renderer.pipeline, .entry = entry, .shape = renderer.pipeline.shapeOf(source, ask.skinned, ask.double_sided), .kinds = kinds, .module = module, .answer = answer, .soft = soft });
    }
    return makings.items;
}

/// All of `makings` are made: draw with them, or, when the compiler refused any,
/// with none, since only the draw that asks for one alone learns which it was.
pub fn end(renderer: *WorldRenderer, makings: []Making) void {
    const refused = for (makings) |making| {
        if (!making.answer.isIn() or making.answer.problem() != null) break true;
    } else false;
    for (makings) |*making| {
        making.answer.release();
        if (refused) {
            making.drop();
            continue;
        }
        const is_whole = making.made[0] != null and making.made[1] != null;
        making.entry.variant(making.shape.skinned, making.shape.double_sided).* = .{
            .pipelines = .{
                .kinds = making.made,
                .shape = making.shape,
                .soft = making.soft,
                .rest = if (is_whole) null else .{ .module = making.module, .allocator = renderer.allocator, .instance = renderer.instance },
            },
            .asked = null,
        };
        if (is_whole) pipeline_share.releaseShaderModule(making.module);
    }
}
