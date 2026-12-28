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
    skinned: bool,
    double_sided: bool = false,
    /// `[hdr]`.
    kinds: [2]bool,
    shader: forward.CustomModule,
    answer: *forward.ShaderAnswer,
    made: forward.CustomPipelines = undefined,

    /// Whether threads have a scope each for what goes wrong, or share one, what
    /// one of them did wrong is in some answer: `end` hears them all.
    pub fn make(self: *Making) void {
        forward.ShaderAnswer.push(self.owner.device);
        self.made = self.owner.createCustomKinds(self.shader, self.skinned, self.double_sided, self.kinds);
        self.answer.pop(self.owner.device, null);
    }

    fn drop(self: *Making) void {
        self.made.deinit();
        pipeline_share.releaseShaderModule(self.shader.module);
    }
};

/// Read `asks` and have their modules ready. `kinds` is `[hdr]`.
pub fn begin(renderer: *WorldRenderer, arena: std.mem.Allocator, asks: []const Ask, kinds: [2]bool) error{OutOfMemory}![]Making {
    var makings: std.ArrayList(Making) = .empty;
    try makings.ensureTotalCapacity(arena, asks.len);
    next: for (asks) |ask| {
        const entry = world_materials.entryFor(renderer, ask.path) orelse continue;
        if (entry.failed or entry.variant(ask.skinned, ask.double_sided).* != null) continue;
        for (makings.items) |other| if (other.entry == entry and other.skinned == ask.skinned and other.double_sided == ask.double_sided) continue :next;
        const source = renderer.assets.readText(arena, entry.path, shader_check.max_bytes) orelse continue;
        if (shader_check.check(source) != null) continue;
        const answer = forward.ShaderAnswer.create(renderer.allocator) catch continue;
        forward.ShaderAnswer.push(renderer.device);
        const shader = renderer.pipeline.createCustomModule(arena, source, ask.skinned) catch null;
        answer.pop(renderer.device, null);
        if (shader == null or shader.?.module == null or !answer.isIn() or answer.problem() != null) {
            answer.release();
            if (shader) |made| if (made.module != null) pipeline_share.releaseShaderModule(made.module);
            continue;
        }
        makings.appendAssumeCapacity(.{ .owner = &renderer.pipeline, .entry = entry, .skinned = ask.skinned, .double_sided = ask.double_sided, .kinds = kinds, .shader = shader.?, .answer = answer });
    }
    return makings.items;
}

/// All of `makings` are made: draw with them, or, when the compiler refused any,
/// with none, since only the draw that asks for one alone learns which it was.
/// True if a warmed shader can mirror the screen.
pub fn end(renderer: *WorldRenderer, makings: []Making) bool {
    const refused = for (makings) |making| {
        if (!making.answer.isIn() or making.answer.problem() != null) break true;
    } else false;
    var mirrors = false;
    for (makings) |*making| {
        making.answer.release();
        if (refused) {
            making.drop();
            continue;
        }
        if (making.made.mirror != null) mirrors = true;
        if (making.made.kinds[0] != null and making.made.kinds[1] != null) {
            pipeline_share.releaseShaderModule(making.shader.module);
        } else {
            making.made.rest = .{ .module = making.shader.module, .allocator = renderer.allocator, .instance = renderer.instance };
        }
        making.entry.variant(making.skinned, making.double_sided).* = .{
            .pipelines = making.made,
            .asked = null,
        };
    }
    return mirrors;
}
