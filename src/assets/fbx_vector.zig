//! **The maths on ufbx's small vectors, in Zig** (docs/ASSETS.md → "FBX and
//! OBJ"). ufbx has a function for each of these, but takes and returns its
//! vectors by value, and they are a union of `x, y, z` and `v[3]`. On arm64 C
//! passes such a thing in the floating-point registers and Zig doesn't, so each
//! side reads other numbers: on an Apple M5 a skinned model came in 0 x 0 x 0 m
//! (2026-12-13). Pointers, whole matrices and integers cross as they should.
//! `fbx_vector_tests.zig` fails when such a call comes back.
const std = @import("std");
const c = @import("fbx.zig").c;

/// `ufbx_transform_position`: a point through a matrix.
pub fn transformPosition(matrix: *const c.ufbx_matrix, point: c.ufbx_vec3) c.ufbx_vec3 {
    var out = transformDirection(matrix, point);
    const m = &matrix.unnamed_0.v;
    for (&out.unnamed_0.v, m[9..12]) |*lane, origin| lane.* += origin;
    return out;
}

/// `ufbx_transform_direction`: the same without the matrix's place.
pub fn transformDirection(matrix: *const c.ufbx_matrix, direction: c.ufbx_vec3) c.ufbx_vec3 {
    // Three axes and an origin, one after the other.
    const m = &matrix.unnamed_0.v;
    const d = direction.unnamed_0.v;
    var out = std.mem.zeroes(c.ufbx_vec3);
    for (&out.unnamed_0.v, 0..) |*lane, row| lane.* = m[row] * d[0] + m[3 + row] * d[1] + m[6 + row] * d[2];
    return out;
}

/// `ufbx_evaluate_baked_vec3`: a baked track at `time`, held before its first
/// key and after its last. A step the bake marks holds or jumps as it says.
/// Blended the way ufbx does, to the last bit: an import is known by its bytes.
pub fn evaluateBaked(keys: []const c.ufbx_baked_vec3, time: f64) c.ufbx_vec3 {
    if (keys.len == 0) return std.mem.zeroes(c.ufbx_vec3);
    const after = std.sort.upperBound(c.ufbx_baked_vec3, keys, time, struct {
        fn order(wanted: f64, key: c.ufbx_baked_vec3) std.math.Order {
            return std.math.order(wanted, key.time);
        }
    }.order);
    if (after == 0) return keys[0].value;
    if (after == keys.len) return keys[after - 1].value;

    const next = &keys[after];
    var from = after - 1;
    if (from > 0 and keys[from].flags & c.UFBX_BAKED_KEY_STEP_RIGHT != 0 and keys[from - 1].time == time) from -= 1;
    const previous = &keys[from];
    if (previous.time == time) return previous.value;
    var t = (time - previous.time) / (next.time - previous.time);
    if (previous.flags & c.UFBX_BAKED_KEY_STEP_LEFT != 0) t = 0;
    if (next.flags & c.UFBX_BAKED_KEY_STEP_RIGHT != 0) t = 1;
    var out = std.mem.zeroes(c.ufbx_vec3);
    for (&out.unnamed_0.v, previous.value.unnamed_0.v, next.value.unnamed_0.v) |*lane, a, b| lane.* = a * (1 - t) + b * t;
    return out;
}

test {
    _ = @import("fbx_vector_tests.zig");
}
