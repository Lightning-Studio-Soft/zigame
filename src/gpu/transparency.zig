//! **Transparency sorting across queues** (docs/RENDERING.md →
//! "Transparency"): where each particle emitter goes among the sorted
//! translucent meshes, so a fire behind a glass pane is seen THROUGH the
//! glass rather than pasted over it.
//!
//! The translucent part of a frame has three queues, each drawn by its own
//! pipeline: translucent meshes (sorted back to front, `world_renderer`'s
//! `PendingDraw`), sprites (sorted by `layer` then `y` — a 2D game's order,
//! not a distance) and particle emitters (each sorting its own particles).
//! They used to be drawn queue after queue — every translucent mesh, then
//! every sprite, then every emitter — so an emitter always landed on top of
//! every pane, however far behind it stood.
//!
//! `plan` interleaves the emitters with the meshes by depth and leaves the
//! sprite queue exactly where it was:
//!
//! - an emitter's **slot** is how many translucent meshes are at least as far
//!   from the camera as it is (its particles' centre); it is drawn after
//!   those and before the rest;
//! - emitters that share a slot keep the order the world gives them — so do
//!   ALL emitters when no mesh stands between them (sorting emitters among
//!   themselves is the particle system's own "cross-emitter sorting", not this);
//! - an emitter nearer than every translucent mesh (slot = the mesh count) is
//!   drawn after the sprites, exactly as before; so is every emitter of a
//!   scene with no translucent mesh, and one whose depth is not a number.
//!
//! So a scene without a translucent mesh behind an emitter draws in exactly
//! the order it always did.
//!
//! What plays as an effect (docs/EFFECTS.md) is drawn after all of that, but
//! for those a pane or water lies before: `effects_behind.zig` finds them and
//! says which mesh each layer of them goes ahead of. Core tier: indices and
//! depths, no GPU.
const std = @import("std");

/// One step of the translucent part of a frame, in drawing order.
pub const Step = union(enum) {
    /// Sorted translucent mesh items `[start, end)`.
    meshes: Range,
    /// Emitters `Plan.emitter_order[start..end]`.
    particles: Range,
    /// The effects of this layer.
    effects: u32,
};

/// A half-open range of indices.
pub const Range = struct {
    start: u32,
    end: u32,
};

/// Where every translucent draw goes this frame.
pub const Plan = struct {
    /// Emitter indices (into the depths `plan` was given) in drawing order.
    emitter_order: []u32,
    /// Steps drawn after the opaque pass and before the sprite pass.
    before_sprites: []Step,
    /// Emitters drawn after the sprite pass (`emitter_order[range]`) — every
    /// emitter nearer than every translucent mesh.
    after_sprites: Range,
    /// Mesh items that must START a draw of their own: an emitter or a layer
    /// of effects is drawn just before each, so an instanced run of equal
    /// meshes may not span it.
    breaks: []u32,

    pub fn deinit(self: *Plan, allocator: std.mem.Allocator) void {
        allocator.free(self.emitter_order);
        allocator.free(self.before_sprites);
        allocator.free(self.breaks);
        self.* = undefined;
    }
};

/// How many of `mesh_depths` (sorted farthest first) are at least as far as
/// `depth`: the slot an emitter at `depth` is drawn in. Not a number: after
/// every mesh (the old order).
pub fn slotOf(mesh_depths: []const f32, depth: f32) u32 {
    if (std.math.isNan(depth)) return @intCast(mesh_depths.len);
    var slot: u32 = 0;
    for (mesh_depths) |mesh_depth| {
        if (!(mesh_depth >= depth)) break;
        slot += 1;
    }
    return slot;
}

/// Plan the translucent part of a frame from the sorted translucent meshes'
/// depths (`mesh_depths`, farthest first) and each emitter's depth (in the
/// world's order). Caller frees with `Plan.deinit`.
pub fn plan(allocator: std.mem.Allocator, mesh_depths: []const f32, emitter_depths: []const f32) error{OutOfMemory}!Plan {
    return planWith(allocator, mesh_depths, emitter_depths, &.{});
}

/// `plan` with effects in it: layer `n` of them is drawn just before mesh
/// `effect_slots[n]`, which are in drawing order and each there once. The
/// layer after those is not in the plan: it is drawn when all of this is.
pub fn planWith(allocator: std.mem.Allocator, mesh_depths: []const f32, emitter_depths: []const f32, effect_slots: []const u32) error{OutOfMemory}!Plan {
    const mesh_count: u32 = @intCast(mesh_depths.len);
    const slots = try allocator.alloc(u32, emitter_depths.len);
    defer allocator.free(slots);
    for (emitter_depths, slots) |depth, *slot| slot.* = slotOf(mesh_depths, depth);

    const order = try allocator.alloc(u32, emitter_depths.len);
    errdefer allocator.free(order);
    for (order, 0..) |*index, position| index.* = @intCast(position);
    // Stable: emitters in one slot keep the world's order.
    std.mem.sort(u32, order, slots, struct {
        fn less(context: []const u32, left: u32, right: u32) bool {
            return context[left] < context[right];
        }
    }.less);

    var steps: std.ArrayList(Step) = .empty;
    errdefer steps.deinit(allocator);
    var breaks: std.ArrayList(u32) = .empty;
    errdefer breaks.deinit(allocator);

    var item: u32 = 0;
    var next_emitter: u32 = 0;
    var layer: u32 = 0;
    const emitter_count: u32 = @intCast(order.len);
    while (item < mesh_count) {
        // The emitters that go before this mesh item, then the effects.
        const steps_before = steps.items.len;
        const group_start = next_emitter;
        while (next_emitter < emitter_count and slots[order[next_emitter]] == item) next_emitter += 1;
        if (next_emitter > group_start) try steps.append(allocator, .{ .particles = .{ .start = group_start, .end = next_emitter } });
        if (layer < effect_slots.len and effect_slots[layer] == item) {
            try steps.append(allocator, .{ .effects = layer });
            layer += 1;
        }
        if (item > 0 and steps.items.len > steps_before) try breaks.append(allocator, item);
        // Then the meshes up to where the next of those goes.
        var until = if (next_emitter < emitter_count) @min(slots[order[next_emitter]], mesh_count) else mesh_count;
        if (layer < effect_slots.len) until = @min(until, effect_slots[layer]);
        try steps.append(allocator, .{ .meshes = .{ .start = item, .end = until } });
        item = until;
    }

    const before = try steps.toOwnedSlice(allocator);
    errdefer allocator.free(before);
    return .{
        .emitter_order = order,
        .before_sprites = before,
        .after_sprites = .{ .start = next_emitter, .end = emitter_count },
        .breaks = try breaks.toOwnedSlice(allocator),
    };
}

test {
    _ = @import("transparency_tests.zig");
}
