//! Morph targets (docs/RENDERING.md → "Animation" → "Morph targets"): the
//! weights a primitive wears this frame, and its vertices moved by them.
//!
//! **Weights** (`weightsFor`) start from the file's `mesh.weights`; each
//! layer of the entity's recipe that has a `weights` channel for the
//! primitive's node replaces them with its own sample, blended by the layer
//! weights exactly as the pose's TRS are; then the entity's `Morph` component
//! is added on top (or, with `replace`, is all there is).
//!
//! **Vertices** (`apply`) are the rest vertices plus every weighted target's
//! deltas: positions always; normals when the file gives normal deltas (and
//! renormalised). The renderer does this on the CPU into a per-entity vertex
//! buffer, and only for a primitive whose weights are not all zero — the rest
//! draw from the shared buffer as they always did.
const std = @import("std");
const math = @import("../math/vec.zig");
const gltf = @import("../assets/gltf.zig");
const components = @import("../components/mod.zig");
const sampling = @import("animator.zig");
const motion = @import("motion.zig");
const mesh = @import("../scene/mesh/mesh.zig");

pub const max_targets = gltf.max_morph_targets;
pub const Weights = [max_targets]f32;

/// The weights `primitive` wears: the file's defaults, the recipe's
/// `weights` channels for its node blended by layer weight, then `extra`
/// (the entity's `Morph`) added or put in their place. All zeros for a
/// primitive with no morph targets.
pub fn weightsFor(model: *const gltf.Model, recipe: ?*const motion.Recipe, primitive: *const gltf.Primitive, extra: ?*const components.Morph) Weights {
    var weights: Weights = @splat(0);
    const morph = primitive.morph orelse return weights;
    const count = @min(morph.targets.len, max_targets);
    weights = morph.default_weights;
    if (recipe) |plan| blendClips(model, plan, primitive.node, count, &weights);
    if (extra) |component| {
        for (weights[0..count], 0..) |*weight, index| {
            weight.* = if (component.replace) component.weight(index) else weight.* + component.weight(index);
        }
        // By name: any target this primitive names so, past the eight lanes
        // too; a name the primitive lacks is not this primitive's to move.
        var named = component.namedWeights();
        while (named.next()) |entry| {
            const index = morph.indexOf(entry.name) orelse continue;
            if (index >= count) continue;
            weights[index] = if (component.replace) entry.weight else weights[index] + entry.weight;
        }
    }
    for (weights[count..]) |*weight| weight.* = 0;
    return weights;
}

/// Replace `weights` with the recipe's `weights` channels for `node`, each
/// layer's sample (or the defaults, for a layer with no such channel)
/// weighted by the layer's weight.
fn blendClips(model: *const gltf.Model, recipe: *const motion.Recipe, node: u32, count: usize, weights: *Weights) void {
    var any_channel = false;
    var total: f32 = 0;
    var blended: Weights = @splat(0);
    for (recipe.slice()) |layer| {
        if (!(layer.weight > 0)) continue;
        const clip = &model.animations[layer.clip];
        var sample = weights.*;
        for (clip.channels) |channel| {
            if (channel.node != node or channel.path != .weights) continue;
            sampling.sampleWeights(clip.samplers[channel.sampler], layer.time, sample[0..count]);
            any_channel = true;
            break;
        }
        for (&blended, sample) |*out, value| out.* += value * layer.weight;
        total += layer.weight;
    }
    if (!any_channel or !(total > 0)) return;
    for (weights, blended) |*out, value| out.* = value / total;
}

/// Whether any weight moves anything.
pub fn anyWeight(weights: Weights) bool {
    for (weights) |weight| {
        if (weight != 0) return true;
    }
    return false;
}

/// `out[i]` = `base[i]` moved by every weighted target's deltas (normals too,
/// renormalised, when the targets carry them). `out.len == base.len`.
pub fn apply(base: []const mesh.Vertex, morph: gltf.Morph, weights: Weights, out: []mesh.Vertex) void {
    @memcpy(out, base);
    var turned = false;
    for (morph.targets[0..@min(morph.targets.len, max_targets)], 0..) |target, index| {
        const weight = weights[index];
        if (weight == 0) continue;
        for (out, target.positions[0..out.len]) |*vertex, delta| {
            vertex.px += weight * delta[0];
            vertex.py += weight * delta[1];
            vertex.pz += weight * delta[2];
        }
        if (target.normals) |normals| {
            turned = true;
            for (out, normals[0..out.len]) |*vertex, delta| {
                vertex.nx += weight * delta[0];
                vertex.ny += weight * delta[1];
                vertex.nz += weight * delta[2];
            }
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

test {
    _ = @import("morph_tests.zig");
}
