//! Morph targets (docs/RENDERING.md → "Animation" → "Morph targets"): the
//! weights a primitive wears this frame, and its vertices moved by them.
//!
//! **Weights** (`weightsUnder`) start from the file's `mesh.weights`; each
//! layer of the entity's recipe that has a `weights` channel for the
//! primitive's node replaces them with its own sample, blended by the layer
//! weights exactly as the pose's TRS are; then the entity's `Morph` component
//! is added on top (or, with `replace`, is all there is); then its
//! `BlendShapes`, the same way. There is one for each shape the primitive has,
//! in the caller's memory, and none at all for a primitive that nothing moves.
//!
//! **Vertices** are the rest vertices plus every weighted target's deltas:
//! positions always; normals when the file gives normal deltas (and
//! renormalised). `apply` does this on the CPU; the renderer has the graphics
//! card do it for a primitive with much to move (`gpu/morph_pass.zig`), into a
//! per-entity vertex buffer either way, and only for a primitive that some worn
//! shape moves — the rest draw from the shared buffer.
const std = @import("std");
const math = @import("../math/vec.zig");
const gltf = @import("../assets/gltf.zig");
const morph_targets = @import("../assets/morph_targets.zig");
const components = @import("../components/mod.zig");
const sampling = @import("animator.zig");
const motion = @import("motion.zig");
const layers_mod = @import("layers.zig");
const mesh = @import("../scene/mesh/mesh.zig");

const Allocator = std.mem.Allocator;

/// How many shapes of a part zigame 1.0 kept: a game made with it wears none
/// past them by its clips, its file or its `Morph` (`behaviour.zig`,
/// `wear_every_shape`).
pub const first_shapes: usize = 64;

/// What an entity wears besides what its clips say.
pub const Worn = struct {
    morph: ?*const components.Morph = null,
    /// Its `BlendShapes`, and whatever else is worn over them, in that order.
    shapes: []const Resolved = &.{},
    /// How many of a part's shapes clips, the file and `morph` reach.
    reach: usize = std.math.maxInt(usize),
    /// A clip or a layer it plays moves shapes somewhere (`playsShapes`). With
    /// false nobody asks them.
    clips: bool = true,
};

/// The weights `primitive` wears: the file's defaults, the recipe's `weights`
/// channels for its node blended by layer weight, `layers` over those as they
/// lie over a bone (a layer whose bones take in the primitive's node, and whose
/// clip has a `weights` channel for it), then `worn`. One for each morph target,
/// in `arena`; empty when nothing it wears moves it.
pub fn weightsUnder(
    arena: Allocator,
    model: *const gltf.Model,
    recipe: ?*const motion.Recipe,
    layers: []const layers_mod.Playing,
    primitive: *const gltf.Primitive,
    worn: Worn,
) error{OutOfMemory}![]const f32 {
    const morph = if (primitive.morph) |*has| has else return &.{};
    const clips = worn.clips and (recipe != null or layers.len > 0);
    if (morph.default_weights.len == 0 and !clips and worn.morph == null and worn.shapes.len == 0) return &.{};
    const weights = try arena.alloc(f32, morph.targets.len);
    if (morph.default_weights.len == weights.len) @memcpy(weights, morph.default_weights) else @memset(weights, 0);
    if (clips) {
        if (recipe) |plan| try blendClips(arena, model, plan, primitive.node, weights);
        for (layers) |*layer| try applyLayer(arena, model, layer, primitive.node, weights);
    }
    if (worn.morph) |component| {
        for (weights, 0..) |*weight, index| {
            weight.* = if (component.replace) component.weight(index) else weight.* + component.weight(index);
        }
        // By name: any target this primitive names so, past the eight lanes
        // too; a name the primitive lacks is not this primitive's to move.
        var named = component.namedWeights();
        while (named.next()) |entry| {
            const index = morph.indexOf(entry.name) orelse continue;
            weights[index] = if (component.replace) entry.weight else weights[index] + entry.weight;
        }
    }
    if (worn.reach < weights.len) @memset(weights[worn.reach..], 0);
    for (worn.shapes) |*shapes| shapes.wear(morph, weights);
    return if (movesAny(morph, weights)) weights else &.{};
}

/// `weightsUnder` for an entity with no layers and no more than a `Morph`.
pub fn weightsFor(arena: Allocator, model: *const gltf.Model, recipe: ?*const motion.Recipe, primitive: *const gltf.Primitive, extra: ?*const components.Morph) error{OutOfMemory}![]const f32 {
    return weightsUnder(arena, model, recipe, &.{}, primitive, .{ .morph = extra });
}

/// Whether a clip that plays, by itself or in a layer, moves shapes.
pub fn playsShapes(model: *const gltf.Model, recipe: ?*const motion.Recipe, layers: []const layers_mod.Playing) bool {
    if (recipe) |plan| if (recipePlaysShapes(model, plan)) return true;
    for (layers) |*layer| if (recipePlaysShapes(model, &layer.recipe)) return true;
    return false;
}

fn recipePlaysShapes(model: *const gltf.Model, recipe: *const motion.Recipe) bool {
    for (recipe.slice()) |one| {
        for (model.animations[one.clip].channels) |channel| if (channel.path == .weights) return true;
    }
    return false;
}

/// A `BlendShapes` with its names looked up in one model: done once for an
/// entity, however many parts wear it.
pub const Resolved = struct {
    /// It takes the place of what was worn before it.
    replace: bool = false,
    /// For each of the model's names (`Model.shapes`) how much is worn; empty
    /// when no row names one.
    by_name: []const f32 = &.{},
    /// The rows that say a number.
    by_number: []const Numbered = &.{},

    pub const Numbered = struct { index: u32, weight: f32 };

    /// `rows` for `model`, in `arena`; null when they change nothing.
    pub fn of(arena: Allocator, model: *const gltf.Model, rows: []const components.WornShape, replace: bool) error{OutOfMemory}!?Resolved {
        var out = Resolved{ .replace = replace };
        var by_name: []f32 = &.{};
        var by_number: std.ArrayList(Numbered) = .empty;
        for (rows) |*row| {
            if (model.shapes.find(row.getShape())) |name| {
                if (by_name.len == 0) {
                    by_name = try arena.alloc(f32, model.shapes.list.len);
                    @memset(by_name, 0);
                }
                by_name[name] = row.weight;
            } else if (row.number()) |index| {
                try by_number.append(arena, .{ .index = index, .weight = row.weight });
            }
        }
        out.by_name = by_name;
        out.by_number = by_number.items;
        return if (replace or by_name.len > 0 or by_number.items.len > 0) out else null;
    }

    fn wear(self: *const Resolved, morph: *const gltf.Morph, weights: []f32) void {
        if (self.replace) @memset(weights, 0);
        if (self.by_name.len > 0) for (morph.shapes, 0..) |shape, index| {
            if (shape != morph_targets.unnamed) weights[index] += self.by_name[shape];
        };
        for (self.by_number) |row| if (row.index < weights.len) {
            weights[row.index] += row.weight;
        };
    }
};

/// Replace `weights` with the recipe's `weights` channels for `node`, each
/// layer's sample (or the defaults, for a layer with no such channel)
/// weighted by the layer's weight.
fn blendClips(arena: Allocator, model: *const gltf.Model, recipe: *const motion.Recipe, node: u32, weights: []f32) error{OutOfMemory}!void {
    if (!recipeMoves(model, recipe, node)) return;
    var total: f32 = 0;
    const blended = try arena.alloc(f32, weights.len);
    @memset(blended, 0);
    const sample = try arena.alloc(f32, weights.len);
    for (recipe.slice()) |layer| {
        if (!(layer.weight > 0)) continue;
        @memcpy(sample, weights);
        sampleNode(&model.animations[layer.clip], node, layer.time, sample);
        for (blended, sample) |*out, value| out.* += value * layer.weight;
        total += layer.weight;
    }
    if (!(total > 0)) return;
    for (weights, blended) |*out, value| out.* = value / total;
}

/// Whether a clip of `recipe` that shows has a `weights` channel for `node`.
fn recipeMoves(model: *const gltf.Model, recipe: *const motion.Recipe, node: u32) bool {
    for (recipe.slice()) |layer| {
        if (layer.weight > 0 and weightsChannel(&model.animations[layer.clip], node) != null) return true;
    }
    return false;
}

/// One layer over `weights`, as `layers.apply` lays it over a bone.
fn applyLayer(arena: Allocator, model: *const gltf.Model, layer: *const layers_mod.Playing, node: u32, weights: []f32) error{OutOfMemory}!void {
    if (!layers_mod.movesNode(model, layer.getBones(), node)) return;
    if (layer.additive == 0) {
        const over = try arena.dupe(f32, weights);
        try blendClips(arena, model, &layer.recipe, node, over);
        for (weights, over) |*out, value| out.* = std.math.lerp(out.*, value, layer.weight);
        return;
    }
    const moved = try arena.alloc(f32, weights.len);
    const still = try arena.alloc(f32, weights.len);
    for (layer.recipe.slice()) |one| {
        @memcpy(moved, weights);
        @memcpy(still, weights);
        sampleNode(&model.animations[one.clip], node, one.time, moved);
        const reference = if (layer.reference == layers_mod.own_reference) one.clip else layer.reference;
        sampleNode(&model.animations[reference], node, 0, still);
        for (weights, moved, still) |*out, to, from| out.* += (to - from) * layer.weight * one.weight;
    }
}

/// `clip`'s `weights` channel for `node` at `time` into `out`, left as it is
/// when there is none.
fn sampleNode(clip: *const gltf.Animation, node: u32, time: f32, out: []f32) void {
    const sampler = weightsChannel(clip, node) orelse return;
    sampling.sampleWeights(clip.samplers[sampler], time, out);
}

fn weightsChannel(clip: *const gltf.Animation, node: u32) ?usize {
    for (clip.channels) |channel| {
        if (channel.node == node and channel.path == .weights) return channel.sampler;
    }
    return null;
}

/// Whether any weight moves anything.
pub fn anyWeight(weights: []const f32) bool {
    for (weights) |weight| {
        if (weight != 0) return true;
    }
    return false;
}

/// Whether a shape that moves something in this part is worn.
fn movesAny(morph: *const gltf.Morph, weights: []const f32) bool {
    for (weights, morph.targets) |weight, *target| {
        if (weight != 0 and !target.isStill()) return true;
    }
    return false;
}

/// `out[i]` = `base[i]` moved by every weighted target's deltas (normals too,
/// renormalised, when the targets carry them). `out.len == base.len`; `weights`
/// has one for each target, or fewer for no more of them.
pub fn apply(base: []const mesh.Vertex, morph: *const gltf.Morph, weights: []const f32, out: []mesh.Vertex) void {
    @memcpy(out, base);
    var turned = false;
    const count = @min(weights.len, morph.targets.len);
    for (morph.targets[0..count], weights[0..count]) |*target, weight| {
        if (weight == 0) continue;
        // A vertex is moved and turned in one visit: it is most of the cost.
        if (target.normals) |normals| {
            turned = true;
            if (target.vertices) |listed| {
                for (listed, target.positions, normals) |vertex, move, turn| {
                    moveBy(&out[vertex], weight, move);
                    turnBy(&out[vertex], weight, turn);
                }
            } else for (out, target.positions[0..out.len], normals[0..out.len]) |*vertex, move, turn| {
                moveBy(vertex, weight, move);
                turnBy(vertex, weight, turn);
            }
        } else if (target.vertices) |listed| {
            for (listed, target.positions) |vertex, move| moveBy(&out[vertex], weight, move);
        } else {
            for (out, target.positions[0..out.len]) |*vertex, move| moveBy(vertex, weight, move);
        }
    }
    if (!turned) return;
    for (out) |*vertex| {
        const length = @sqrt(vertex.nx * vertex.nx + vertex.ny * vertex.ny + vertex.nz * vertex.nz);
        if (!(length > 1e-9)) continue;
        vertex.nx /= length;
        vertex.ny /= length;
        vertex.nz /= length;
    }
}

inline fn moveBy(vertex: *mesh.Vertex, weight: f32, delta: [3]f32) void {
    vertex.px += weight * delta[0];
    vertex.py += weight * delta[1];
    vertex.pz += weight * delta[2];
}

inline fn turnBy(vertex: *mesh.Vertex, weight: f32, delta: [3]f32) void {
    vertex.nx += weight * delta[0];
    vertex.ny += weight * delta[1];
    vertex.nz += weight * delta[2];
}

test {
    _ = @import("morph_tests.zig");
}
