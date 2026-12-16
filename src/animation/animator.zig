//! glTF skinned-animation evaluation (docs/RENDERING.md → "Animation").
//!
//! Three independent steps:
//!  1. `evaluateLocals` — sample a clip at time `t` (LINEAR lerp/slerp, STEP,
//!     CUBICSPLINE Hermite) into one local matrix per node.
//!  2. `worldMatrices` — walk the node hierarchy (parent-then-child, matching
//!     `assets/gltf.zig`'s own `flattenNodes` convention: `math.mul(local, parent)`)
//!     into one world matrix per node.
//!  3. `jointMatrices` — `joint_matrices[i] = mul(inverse_bind[i], world[joint_i])`.
//!
//! All three take an explicit allocator (an arena in the caller's frame scratch
//! is the usual choice — see `gpu/world_renderer.zig`) and return owned slices
//! sized `model.nodes.len` / `skin.joints.len`.
//!
//! Matrix convention (see `math/vec.zig`'s file comment): row vectors,
//! `v' = v * M`, and `math.mul(A, B)` composes "apply A, then B" — so a child's
//! world matrix is `math.mul(child_local, parent_world)`, exactly as
//! `gltf.zig.flattenNodes` already computes it for un-skinned primitives.
//!
//! Joint-matrix formula, derived from the glTF 2.0 spec's column-vector
//! statement `jointMatrix = globalJointTransform * inverseBindMatrix` (applied
//! as `jointMatrix * v`, i.e. inverseBind first): translated to this
//! codebase's row-vector convention that is `mul(inverse_bind, world)` — see
//! the file comment on step 3 above.
//!
//! **Every bound is the parser's, not this file's.** `assets/gltf.zig` rejects
//! a document whose skin joints, channel targets, sampler component counts or
//! keyframe counts do not line up (`gltf_skin_tests.zig` → "hostile: …"), so
//! the indexing here — `world[skin.joints[j]]`, `values[key * components]`,
//! CUBICSPLINE's `key * components * 3` — needs no per-sample check. The
//! invariants a caller who builds a `gltf.Skin`/`gltf.Sampler` BY HAND must
//! keep are therefore: every joint is a node index of the same model, a
//! rotation sampler has 4 components (translation/scale 3), and a CUBICSPLINE
//! sampler carries exactly `3 * times.len` value rows.
//!
//! **No skeleton-root inverse is needed.** glTF requires a skinned mesh node's
//! own transform (and every ancestor's) to be ignored entirely: joint global
//! transforms are computed by walking each joint's *actual* ancestor chain to
//! the true scene root (not stopping at the skin's `skeleton` hint, and not
//! involving the mesh node at all) — see `gltf.zig`'s `Primitive.transform`
//! doc comment (identity when `skin != null`) and `Loader.appendMesh`, which
//! enforces it.
const std = @import("std");
const zm = @import("zmath");
const math = @import("../math/vec.zig");
const gltf = @import("../assets/gltf.zig");
const pose_mod = @import("pose.zig");

const Allocator = std.mem.Allocator;
const Vec = math.Vec;
const Mat = math.Mat;
const Quat = math.Quat;

/// Step 1: one local matrix per `model.nodes[i]`, with `clip` sampled at
/// `time` overriding whichever TRS components its channels drive (a channel
/// only present for translation, say, leaves rotation/scale at the node's
/// rest pose — matches glTF: baked exporters emit all three anyway, but the
/// spec does not require it).
///
/// `time` is not clamped to `clip.duration` — looping/ping-pong is the
/// caller's job (`animation/system.zig` advances `Animator.time`; the caller
/// sampling a clip wraps it against `clip.duration` when `Animator.loop` is
/// set); keyframe *sampling* itself clamps to the first/last key.
pub fn evaluateLocals(allocator: Allocator, model: *const gltf.Model, clip: *const gltf.Animation, time: f32) ![]Mat {
    var pose = try pose_mod.Pose.initRest(allocator, model);
    defer pose.deinit(allocator);
    pose.sample(clip, time);
    return pose.locals(allocator, model);
}

/// Step 2: `locals[i]` composed down each node's ancestor chain to a world
/// matrix, recursively (node index order is not guaranteed parent-before-child
/// by glTF, so this cannot just scan 0..len once).
pub fn worldMatrices(allocator: Allocator, model: *const gltf.Model, locals: []const Mat) ![]Mat {
    const world = try allocator.alloc(Mat, model.nodes.len);
    const done = try allocator.alloc(bool, model.nodes.len);
    defer allocator.free(done);
    @memset(done, false);
    for (0..model.nodes.len) |i| computeWorld(model, locals, world, done, i, 0);
    return world;
}

fn computeWorld(model: *const gltf.Model, locals: []const Mat, world: []Mat, done: []bool, index: usize, depth: u32) void {
    if (done[index]) return;
    // glTF forbids cycles; this only guards a malformed file (mirrors
    // gltf.zig's own `max_node_depth`).
    if (depth > gltf.max_node_depth) {
        world[index] = locals[index];
        done[index] = true;
        return;
    }
    const node = model.nodes[index];
    if (node.parent) |parent| {
        computeWorld(model, locals, world, done, parent, depth + 1);
        world[index] = math.mul(locals[index], world[parent]);
    } else {
        world[index] = locals[index];
    }
    done[index] = true;
}

/// Step 3: `joint_matrices[j] = mul(inverse_bind[j], world[skin.joints[j]])`
/// (see the file comment for the derivation and why no extra inverse is
/// needed). Caller passes `world` from `worldMatrices` over the SAME model
/// the skin belongs to.
pub fn jointMatrices(allocator: Allocator, skin: *const gltf.Skin, world: []const Mat) ![]Mat {
    const joints = try allocator.alloc(Mat, skin.joints.len);
    for (skin.joints, 0..) |node_index, j| {
        joints[j] = math.mul(skin.inverse_bind[j], world[node_index]);
    }
    return joints;
}

/// All three steps at once — the common case (one skin driven off one clip).
/// Caller frees the result (`allocator.free`); the two intermediate arrays
/// (`locals`, `world`) are scratch, freed internally, so pass an arena when
/// calling this every frame for many skinned entities.
pub fn evaluateSkin(allocator: Allocator, model: *const gltf.Model, clip: *const gltf.Animation, skin: *const gltf.Skin, time: f32) ![]Mat {
    const locals = try evaluateLocals(allocator, model, clip, time);
    defer allocator.free(locals);
    const world = try worldMatrices(allocator, model, locals);
    defer allocator.free(world);
    return jointMatrices(allocator, skin, world);
}

// ─── Keyframe sampling ──────────────────────────────────────────────────────

const Bracket = struct { i0: usize, i1: usize, t: f32 };

/// The pair of keyframes `time` falls between, and the LINEAR/CUBICSPLINE
/// interpolant `t` in `[0, 1]` between them. Clamps outside the range (glTF:
/// "values before the first key use the first key's value", and symmetrically
/// for after the last) — `i0 == i1` signals "no interpolation, use i0 as-is".
fn bracket(times: []const f32, time: f32) Bracket {
    if (times.len <= 1) return .{ .i0 = 0, .i1 = 0, .t = 0 };
    if (time <= times[0]) return .{ .i0 = 0, .i1 = 0, .t = 0 };
    const last = times.len - 1;
    if (time >= times[last]) return .{ .i0 = last, .i1 = last, .t = 0 };
    var i: usize = 0;
    while (i + 1 < times.len and times[i + 1] < time) : (i += 1) {}
    const t0 = times[i];
    const t1 = times[i + 1];
    const span = t1 - t0;
    const local_t = if (span > 1e-9) (time - t0) / span else 0;
    return .{ .i0 = i, .i1 = i + 1, .t = local_t };
}

/// `components` floats at `values[offset..]`, padded to 4 lanes with 0 (so a
/// VEC3 read leaves `w = 0`, matching `math.vec3`'s convention).
fn readVec(values: []const f32, offset: usize, components: usize) Vec {
    var lanes: [4]f32 = .{ 0, 0, 0, 0 };
    for (0..components) |c| lanes[c] = values[offset + c];
    return lanes;
}

/// glTF's CUBICSPLINE Hermite basis (spec section "Cubic Spline Interpolation"):
/// `p(t) = h00(t)*p0 + h10(t)*dt*m0 + h01(t)*p1 + h11(t)*dt*m1`.
fn hermite(p0: Vec, m0: Vec, p1: Vec, m1: Vec, t: f32, dt: f32) Vec {
    const t2 = t * t;
    const t3 = t2 * t;
    const h00 = 2 * t3 - 3 * t2 + 1;
    const h10 = t3 - 2 * t2 + t;
    const h01 = -2 * t3 + 3 * t2;
    const h11 = t3 - t2;
    return math.splat3(h00) * p0 + math.splat3(h10 * dt) * m0 + math.splat3(h01) * p1 + math.splat3(h11 * dt) * m1;
}

/// Sample a translation/scale channel: LINEAR lerp, STEP holds the earlier
/// key, CUBICSPLINE Hermite.
pub fn sampleVec3(sampler: gltf.Sampler, time: f32) Vec {
    if (sampler.times.len == 0) return math.vec3(0, 0, 0);
    const b = bracket(sampler.times, time);
    return switch (sampler.interpolation) {
        .step => readVec(sampler.values, b.i0 * sampler.components, sampler.components),
        .linear => blk: {
            const p0 = readVec(sampler.values, b.i0 * sampler.components, sampler.components);
            if (b.i0 == b.i1) break :blk p0;
            const p1 = readVec(sampler.values, b.i1 * sampler.components, sampler.components);
            break :blk math.lerp(p0, p1, b.t);
        },
        .cubicspline => blk: {
            const p0 = cubicValue(sampler, b.i0);
            if (b.i0 == b.i1) break :blk p0;
            const m0 = cubicOutTangent(sampler, b.i0);
            const p1 = cubicValue(sampler, b.i1);
            const m1 = cubicInTangent(sampler, b.i1);
            const dt = sampler.times[b.i1] - sampler.times[b.i0];
            break :blk hermite(p0, m0, p1, m1, b.t, dt);
        },
    };
}

/// Sample a rotation channel: LINEAR **slerp** (shortest-path — `zm.slerp`
/// flips sign on a negative dot product, so keyframes exported with
/// inconsistent quaternion hemispheres still interpolate along the short
/// arc), STEP holds the earlier key, CUBICSPLINE Hermite component-wise then
/// renormalised (per spec — cubic-spline quaternions are NOT slerped).
pub fn sampleQuat(sampler: gltf.Sampler, time: f32) Quat {
    if (sampler.times.len == 0) return math.qidentity;
    const b = bracket(sampler.times, time);
    return switch (sampler.interpolation) {
        .step => readVec(sampler.values, b.i0 * sampler.components, 4),
        .linear => blk: {
            const q0 = readVec(sampler.values, b.i0 * sampler.components, 4);
            if (b.i0 == b.i1) break :blk q0;
            const q1 = readVec(sampler.values, b.i1 * sampler.components, 4);
            break :blk zm.slerp(q0, q1, b.t);
        },
        .cubicspline => blk: {
            const q0 = cubicValue(sampler, b.i0);
            if (b.i0 == b.i1) break :blk zm.normalize4(q0);
            const m0 = cubicOutTangent(sampler, b.i0);
            const q1 = cubicValue(sampler, b.i1);
            const m1 = cubicInTangent(sampler, b.i1);
            const dt = sampler.times[b.i1] - sampler.times[b.i0];
            break :blk zm.normalize4(hermite(q0, m0, q1, m1, b.t, dt));
        },
    };
}

/// Sample a morph-weights channel into `out` (one weight per target, as
/// many as both `out` and the sampler hold): LINEAR lerp, STEP holds the
/// earlier key, CUBICSPLINE Hermite — component by component.
pub fn sampleWeights(sampler: gltf.Sampler, time: f32, out: []f32) void {
    const components = sampler.components;
    const count = @min(out.len, components);
    if (sampler.times.len == 0 or count == 0) return;
    const b = bracket(sampler.times, time);
    for (0..count) |component| {
        out[component] = switch (sampler.interpolation) {
            .step => sampler.values[b.i0 * components + component],
            .linear => blk: {
                const first = sampler.values[b.i0 * components + component];
                if (b.i0 == b.i1) break :blk first;
                const second = sampler.values[b.i1 * components + component];
                break :blk first + (second - first) * b.t;
            },
            .cubicspline => blk: {
                const row = components * 3;
                const p0 = sampler.values[b.i0 * row + components + component];
                if (b.i0 == b.i1) break :blk p0;
                const m0 = sampler.values[b.i0 * row + components * 2 + component];
                const p1 = sampler.values[b.i1 * row + components + component];
                const m1 = sampler.values[b.i1 * row + component];
                const dt = sampler.times[b.i1] - sampler.times[b.i0];
                const t = b.t;
                const t2 = t * t;
                const t3 = t2 * t;
                break :blk (2 * t3 - 3 * t2 + 1) * p0 + (t3 - 2 * t2 + t) * dt * m0 + (-2 * t3 + 3 * t2) * p1 + (t3 - t2) * dt * m1;
            },
        };
    }
}

/// CUBICSPLINE's output accessor holds `[in-tangent, value, out-tangent]`
/// triples per key, each `components` floats — see `gltf.Sampler`'s doc comment.
fn cubicValue(sampler: gltf.Sampler, key: usize) Vec {
    return readVec(sampler.values, key * sampler.components * 3 + sampler.components, sampler.components);
}
fn cubicOutTangent(sampler: gltf.Sampler, key: usize) Vec {
    return readVec(sampler.values, key * sampler.components * 3 + sampler.components * 2, sampler.components);
}
fn cubicInTangent(sampler: gltf.Sampler, key: usize) Vec {
    return readVec(sampler.values, key * sampler.components * 3, sampler.components);
}

// ─── CPU skinning (used by tests to prove the joint matrices are right;
// the GPU path in `shaders/standard_skin_vs.wgsl` does the same math) ──────

/// Skin one position (mesh-local, rest pose) by its four weighted joints.
/// `joint_matrices` is indexed by `SkinVertex.joints` (skin-local indices, NOT
/// node indices — `jointMatrices` already returns them in that order).
pub fn skinPosition(sv: gltf.SkinVertex, joint_matrices: []const Mat, rest_position: Vec) Vec {
    // w = 1: this is a POSITION, not a direction — math.vec3 sets w = 0, which
    // would silently drop every joint's translation (row 3 of Mat in this
    // codebase's row-vector convention; see gpu_types.zig's file comment).
    const p = math.vec4(rest_position[0], rest_position[1], rest_position[2], 1);
    var acc = math.vec3(0, 0, 0);
    for (0..4) |i| {
        const w = sv.weights[i];
        if (w == 0) continue;
        const skinned = math.mul(p, joint_matrices[sv.joints[i]]);
        acc += math.splat3(w) * skinned;
    }
    return acc;
}

test {
    _ = @import("animator_tests.zig");
}
