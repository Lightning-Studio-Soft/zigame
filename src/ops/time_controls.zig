//! **Time controls** — the pure half (docs/TESTING.md → "Time controls"):
//! how many fixed steps a stretch of real time is
//! worth at a given speed, the speeds the editor offers, and the transform a
//! camera needs to look along a `CameraPose`. `ops.Session` owns the state
//! (`time_scale`, `steps_owed`, `pause_on_error`) and calls these.
//!
//! The one rule everything here serves: **a speed changes how many steps a
//! real second holds, never how long a step is.** The simulation always
//! advances in `Session.fixed_dt` steps, so slow motion, real time and
//! fast-forward reach the same state digest after the same number of frames,
//! and a `.replay` recorded at 0.25x replays exactly at 1x.
const std = @import("std");
const api = @import("api.zig");
const math = @import("../math/vec.zig");
const hierarchy = @import("../scene/hierarchy.zig");
const Transform = @import("../math/transform.zig").Transform;

/// Fixed steps per simulated second (`Session.fixed_dt`'s reciprocal, exact).
pub const steps_per_second: f64 = 60;

/// The most real time one frame folds in: a longer stall (a breakpoint, a
/// window drag) is dropped rather than paid back with a burst of steps.
pub const max_advance_seconds: f64 = 0.25;

/// The speeds the editor's time menu and its `Ctrl+Shift+,` / `Ctrl+Shift+.`
/// chords step through, slowest first. Any value in
/// `api.min_time_scale … api.max_time_scale` is legal through the op; these
/// are the ones a person picks from.
pub const presets = [_]f32{ 0.25, 0.5, 1, 2, 4 };

/// Whether `scale` is a speed `set_time_controls` accepts.
pub fn validScale(scale: f32) bool {
    return std.math.isFinite(scale) and scale >= api.min_time_scale and scale <= api.max_time_scale;
}

/// Fixed steps `real_seconds` of wall time is worth at `scale`: capped at
/// `max_advance_seconds` first, so a stall is dropped at every speed alike.
/// Zero, negative and NaN durations are worth nothing.
pub fn stepsFor(real_seconds: f64, scale: f32) f64 {
    if (!(real_seconds > 0)) return 0;
    return @min(real_seconds, max_advance_seconds) * @as(f64, scale) * steps_per_second;
}

/// The next preset above `scale` (fast-forward), or the fastest.
pub fn faster(scale: f32) f32 {
    for (presets) |preset| {
        if (preset > scale + 1e-4) return preset;
    }
    return presets[presets.len - 1];
}

/// The next preset below `scale` (slow motion), or the slowest.
pub fn slower(scale: f32) f32 {
    var index: usize = presets.len;
    while (index > 0) {
        index -= 1;
        if (presets[index] < scale - 1e-4) return presets[index];
    }
    return presets[0];
}

/// `"0.25×"`, `"1×"`, `"4×"` — how a speed is written on a chip, a menu row and
/// a status note.
pub fn label(buffer: []u8, scale: f32) []const u8 {
    return std.fmt.bufPrint(buffer, "{d}×", .{scale}) catch "?×";
}

/// **The world transform that puts a camera where `pose` says**: at its
/// position, looking along its forward with its up at the top of the picture,
/// at `scale` (a view has no scale, so the caller passes the camera's own).
/// Null when the pose cannot be a view: a non-finite number, a zero forward,
/// or an up parallel to it.
///
/// Built as the rows `Transform.toMat4` would produce — right, up, back (a
/// camera looks down its local −Z) and the position — and decomposed by the
/// same `hierarchy.decompose` every world↔local round trip uses, so the
/// quaternion comes out in the engine's own convention.
pub fn poseTransform(pose: api.CameraPose, scale: math.Vec) ?Transform {
    for ([_][3]f32{ pose.position, pose.forward, pose.up }) |vector| {
        for (vector) |lane| if (!std.math.isFinite(lane)) return null;
    }
    const forward_raw = math.vec3(pose.forward[0], pose.forward[1], pose.forward[2]);
    if (math.length3(forward_raw)[0] < 1e-6) return null;
    const forward = math.normalize3(forward_raw);
    const up_hint = math.vec3(pose.up[0], pose.up[1], pose.up[2]);
    const right_raw = math.cross3(forward, up_hint);
    if (math.length3(right_raw)[0] < 1e-6) return null;
    const right = math.normalize3(right_raw);
    const up = math.normalize3(math.cross3(right, forward));
    const back = -forward;
    const rows: math.Mat = .{
        math.vec4(right[0], right[1], right[2], 0),
        math.vec4(up[0], up[1], up[2], 0),
        math.vec4(back[0], back[1], back[2], 0),
        math.vec4(pose.position[0], pose.position[1], pose.position[2], 1),
    };
    var placed = hierarchy.decompose(rows);
    placed.scale = scale;
    return placed;
}

test {
    _ = @import("time_controls_tests.zig");
}
