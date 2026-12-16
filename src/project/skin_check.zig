//! `zigame check` for a model's skins against what one draw can pose
//! (docs/RENDERING.md → "Animation" → "The joint cap"): a skin with more
//! joints than `constants.MAX_JOINTS_PER_DRAW` draws unskinned, at its rest
//! pose. The renderer warns once when it falls back; this names the asset,
//! the skin and its joint count as an error before anyone runs the game.
//!
//! Called from `validate.zig`'s mesh check once the model parsed, with its
//! collector, so the finding reads like every other mesh error.
const std = @import("std");
const gltf = @import("../assets/gltf.zig");
const constants = @import("../gpu/constants.zig");

/// One error for each skin of `model` that has more joints than one draw
/// can pose and that skins a primitive this reference draws: all of them, or
/// only those named `fragment` for `mesh: "x.glb#Part"`. `collector` has
/// `add(severity, path, line, comptime fmt, args)`.
pub fn check(collector: anytype, rel: []const u8, label: []const u8, name: []const u8, path: []const u8, model: *const gltf.Model, fragment: ?[]const u8) error{OutOfMemory}!void {
    const cap = constants.MAX_JOINTS_PER_DRAW;
    for (model.skins, 0..) |skin, index| {
        if (skin.joints.len <= cap or !drawn(model, index, fragment)) continue;
        const fmt = "{s}: mesh \"{s}\": skin {d}{s}{s}{s} has {d} joints, more than the {d} one draw can pose; it draws unskinned, at its rest pose ({s})";
        const named = skin.name.len > 0;
        try collector.add(.err, rel, null, fmt, .{ label, name, index, if (named) " (\"" else "", skin.name, if (named) "\")" else "", skin.joints.len, cap, path });
    }
}

/// Whether a primitive the reference draws (all of them, or those named
/// `fragment`) is skinned by `skin`.
fn drawn(model: *const gltf.Model, skin: usize, fragment: ?[]const u8) bool {
    for (model.primitives) |primitive| {
        const used = primitive.skin orelse continue;
        if (used != skin) continue;
        if (fragment) |part| {
            if (!std.mem.eql(u8, primitive.name, part)) continue;
        }
        return true;
    }
    return false;
}

test {
    _ = @import("skin_check_tests.zig");
}
