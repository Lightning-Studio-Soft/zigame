//! Blend-tree arithmetic (docs/RENDERING.md → "Animation" → "Blend trees"):
//! the weight of every motion for the tree's parameters, and the cycle a
//! synced tree runs on. Pure — no world, no GPU — so the renderer and the
//! simulation compute the same blend.
const std = @import("std");
const gltf = @import("../assets/gltf.zig");
const components = @import("../components/mod.zig");

const BlendTree = components.BlendTree;

/// Every motion's weight for `tree.x`/`tree.y`, into `out[0..motion_count]`,
/// summing to 1 (all zeros for a tree with no motions). `out` must hold
/// `components.blend_tree_mod.max_motions`.
///
/// `one_d`: the two motions either side of `x` share the weight by distance
/// (Walk at 2, Run at 5, `x` 3.5 → half each); past either end the end motion
/// has it all. Two motions at the same `x`: the first one listed.
///
/// `two_d`: gradient-band interpolation — for each motion, the smallest of
/// `1 - t` over every other motion, where `t` is how far along the line to
/// that motion the parameter point has come; clamped at 0 and normalised. A
/// motion's weight is exactly 1 on its own point and 0 on every other
/// motion's point, and the centre of a square of four is a quarter each.
pub fn weights(tree: *const BlendTree, out: []f32) void {
    const motions = tree.list();
    @memset(out, 0);
    if (motions.len == 0) return;
    if (motions.len == 1) {
        out[0] = 1;
        return;
    }
    switch (tree.mode) {
        .one_d => lineWeights(motions, tree.x, out),
        .two_d => planeWeights(motions, tree.x, tree.y, out),
    }
}

fn lineWeights(motions: []const components.BlendMotion, x: f32, out: []f32) void {
    // Order by position, stable on ties (insertion sort of at most 8).
    var order: [components.blend_tree_mod.max_motions]usize = undefined;
    for (0..motions.len) |index| {
        order[index] = index;
        var slot = index;
        while (slot > 0 and motions[order[slot - 1]].x > motions[order[slot]].x) : (slot -= 1) {
            std.mem.swap(usize, &order[slot - 1], &order[slot]);
        }
    }
    const sorted = order[0..motions.len];
    if (!(x > motions[sorted[0]].x)) {
        out[sorted[0]] = 1;
        return;
    }
    const last = sorted[sorted.len - 1];
    if (x >= motions[last].x) {
        // The first motion at the last position.
        var first_at_end = last;
        for (sorted) |index| {
            if (motions[index].x == motions[last].x) {
                first_at_end = index;
                break;
            }
        }
        out[first_at_end] = 1;
        return;
    }
    for (sorted[0 .. sorted.len - 1], sorted[1..]) |low, high| {
        const from = motions[low].x;
        const to = motions[high].x;
        if (x < from or x > to or !(to > from)) continue;
        const share = (x - from) / (to - from);
        out[low] = 1 - share;
        out[high] = share;
        return;
    }
}

fn planeWeights(motions: []const components.BlendMotion, x: f32, y: f32, out: []f32) void {
    var total: f32 = 0;
    for (motions, 0..) |motion, index| {
        var influence: f32 = 1;
        const to_point = [2]f32{ x - motion.x, y - motion.y };
        for (motions, 0..) |other, other_index| {
            if (other_index == index) continue;
            const edge = [2]f32{ other.x - motion.x, other.y - motion.y };
            const length_squared = edge[0] * edge[0] + edge[1] * edge[1];
            if (!(length_squared > 1e-12)) continue;
            const along = (to_point[0] * edge[0] + to_point[1] * edge[1]) / length_squared;
            influence = @min(influence, 1 - along);
        }
        out[index] = @max(influence, 0);
        total += out[index];
    }
    if (total > 0) {
        for (out[0..motions.len]) |*weight| weight.* /= total;
        return;
    }
    // Nowhere near the motions (outside every band): the nearest one.
    var nearest: usize = 0;
    var best = std.math.floatMax(f32);
    for (motions, 0..) |motion, index| {
        const dx = x - motion.x;
        const dy = y - motion.y;
        const distance = dx * dx + dy * dy;
        if (distance < best) {
            best = distance;
            nearest = index;
        }
    }
    out[nearest] = 1;
}

/// How long one cycle of the synced tree takes, in seconds: the blend of its
/// motions' lengths (each divided by the motion's own `speed`) by weight.
/// 0 when nothing weighted is in `model`.
pub fn cycleSeconds(model: *const gltf.Model, tree: *const BlendTree, blend_weights: []const f32) f32 {
    var seconds: f32 = 0;
    var weighted: f32 = 0;
    for (tree.list(), 0..) |motion, index| {
        const weight = blend_weights[index];
        if (!(weight > 0)) continue;
        const clip = model.findAnimation(motion.getClip()) orelse continue;
        seconds += weight * clip.duration / @max(motion.speed, 0.01);
        weighted += weight;
    }
    if (!(weighted > 0)) return 0;
    return seconds / weighted;
}

/// `phase` advanced by `dt * speed` seconds of a cycle `cycle` seconds long,
/// wrapped into `[0, 1)`. A cycle of 0 leaves it where it is.
pub fn advancePhase(phase: f32, dt: f32, speed: f32, cycle: f32) f32 {
    if (!(cycle > 0)) return phase;
    const next = phase + dt * speed / cycle;
    return next - @floor(next);
}

test {
    _ = @import("blend_tests.zig");
}
