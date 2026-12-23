//! **How far a stick or the mouse counts** (docs/PROJECT_FORMAT.md -> "Sticks
//! and the mouse"): the dead zone, the reach, the curve, and a dead zone that
//! is a circle on a stick rather than a cross. Pure numbers: an action's
//! `Shape` and what the device reported, in, and `-1 … 1`, out.
const std = @import("std");
const input = @import("../scripting/input.zig");
const gyro = @import("gyro.zig");

/// The gentlest and the sharpest curve an action may ask for.
pub const min_curve: f32 = 0.2;
pub const max_curve: f32 = 5;
/// The least of a stick's travel that may count as all of it.
pub const min_reach: f32 = 0.1;
/// The most a mouse is multiplied by.
pub const max_mouse_scale: f32 = 20;

/// What an action does to an analogue source before it is its value.
pub const Shape = struct {
    /// Below this a stick reads as nothing.
    dead_zone: f32 = 0.15,
    /// The push that already counts as all the way (an old stick that never
    /// gets there); 1 is the stick's own end.
    reach: f32 = 1,
    /// 1 is straight; 2 is gentle near the middle and quick at the edge; 0.5
    /// is quick at once.
    curve: f32 = 1,
    /// The dead zone, the reach and the curve work on how far the stick is
    /// pushed, whichever way, and not on each axis alone.
    round: bool = false,
    /// The mouse's own multiplier and curve: a hand moves it, so a dead zone
    /// says nothing about it.
    mouse_scale: f32 = 1,
    mouse_curve: f32 = 1,
    /// A player's own stick speed, past everything above.
    stick_scale: f32 = 1,
    /// And how fast turning the controller is (`runtime/gyro.zig`).
    gyro_scale: f32 = 1,
};

/// Rescale `raw` so the dead zone costs no travel: 0 inside it, and `±1` still
/// reachable at the ends.
pub fn applyDeadZone(raw: f32, dead_zone: f32) f32 {
    // A dead zone of 1 (or more, or NaN) swallows the whole stick. That is a
    // silly setting and `zigame check` says so, but it must MEAN what it says:
    // clamping it to 0.99 instead let a full deflection through, which is a
    // mutation check quietly passing.
    if (!(dead_zone < 1)) return 0;
    const zone = @max(dead_zone, 0);
    const magnitude = @abs(raw);
    if (magnitude <= zone) return 0;
    const scaled = @min((magnitude - zone) / (1 - zone), 1);
    return if (raw < 0) -scaled else scaled;
}

/// `value` (`-1 … 1`) along `curve`, its sign kept. A curve of 1 is `value`
/// itself, to the bit.
pub fn bend(value: f32, curve: f32) f32 {
    if (curve == 1 or value == 0) return value;
    const power = if (curve > 0) std.math.clamp(curve, min_curve, max_curve) else 1;
    const bent = std.math.pow(f32, @min(@abs(value), 1), power);
    return if (value < 0) -bent else bent;
}

/// A push of `raw` through the dead zone, the reach and the curve.
fn push(shape: *const Shape, raw: f32) f32 {
    if (shape.reach == 1 and shape.curve == 1) return applyDeadZone(raw, shape.dead_zone);
    const reach = if (shape.reach > 0) std.math.clamp(shape.reach, min_reach, 1) else 1;
    const zone = shape.dead_zone;
    if (!(zone < reach)) return 0;
    // The reach is all the way, so the dead zone is a part of it.
    return bend(applyDeadZone(std.math.clamp(raw / reach, -1, 1), zone / reach), shape.curve);
}

/// The other axis of the stick `name` is half of, or null for a trigger, the
/// mouse or a name nobody reports.
pub fn otherHalf(name: []const u8) ?[]const u8 {
    const halves = [_][2][]const u8{ .{ "leftx", "lefty" }, .{ "rightx", "righty" } };
    for (halves) |pair| {
        if (std.ascii.eqlIgnoreCase(name, pair[0])) return pair[1];
        if (std.ascii.eqlIgnoreCase(name, pair[1])) return pair[0];
    }
    return null;
}

/// Whether `name` is the mouse's own motion: relative pixels, not a stick
/// that drifts, so no dead zone.
pub fn isMouseMotion(name: []const u8) bool {
    return std.ascii.eqlIgnoreCase(name, "mousedx") or std.ascii.eqlIgnoreCase(name, "mousedy");
}

/// Whether `name` is the controller being turned.
pub fn isMotion(name: []const u8) bool {
    return std.ascii.eqlIgnoreCase(name, gyro.x_axis) or std.ascii.eqlIgnoreCase(name, gyro.y_axis);
}

/// **A stick pressed and kept down**, for a player with one hand, whose tap of
/// it is something else (`runtime/one_hand.zig`): what a map calls it, and
/// whose press it is. The session says when it is down.
pub const held_sticks = [2]struct { name: []const u8, stick: []const u8 }{
    .{ .name = "leftstickhold", .stick = "leftstick" },
    .{ .name = "rightstickhold", .stick = "rightstick" },
};

/// The stick that is kept down for `name`, or null for every other name.
pub fn heldStick(name: []const u8) ?[]const u8 {
    for (&held_sticks) |*row| if (std.ascii.eqlIgnoreCase(row.name, name)) return row.stick;
    return null;
}

/// **What the axis `name` counts for**: `raw` is what it reads now, with the
/// binding's own sign on it.
pub fn shaped(shape: *const Shape, snapshot: *const input.InputSnapshot, name: []const u8, raw: f32) f32 {
    if (isMouseMotion(name)) {
        const moved = std.math.clamp(raw, -1, 1);
        if (shape.mouse_scale == 1 and shape.mouse_curve == 1) return moved;
        return bend(moved, shape.mouse_curve) * shape.mouse_scale;
    }
    if (isMotion(name)) return raw * shape.gyro_scale;
    const pushed = pushOf(shape, snapshot, name, raw);
    return if (shape.stick_scale == 1) pushed else pushed * shape.stick_scale;
}

fn pushOf(shape: *const Shape, snapshot: *const input.InputSnapshot, name: []const u8, raw: f32) f32 {
    if (shape.round) if (otherHalf(name)) |other| {
        const length = std.math.hypot(raw, snapshot.axis(other));
        if (!(length > 0)) return 0;
        return raw / length * push(shape, @min(length, 1));
    };
    return push(shape, raw);
}

test {
    _ = @import("action_shape_tests.zig");
}
