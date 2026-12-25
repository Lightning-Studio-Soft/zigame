//! **How what plays shakes the picture** (docs/EFFECTS.md -> "Shakes"): where a
//! camera that stands still is thrown to, as far as the game (`System.shake`)
//! and whoever looks (`World.viewer`) let it.
//!
//! The camera a picture is drawn from and the name tags over it both ask here,
//! so a tag stays over its character. Whoever asks where the camera is for the
//! game's sake asks the entity: that is the same on every machine.
const std = @import("std");
const math = @import("../math/vec.zig");
const effects = @import("effects.zig");
const parts = @import("parts.zig");
const World = @import("../ecs/world.zig").World;

/// The furthest all shakes together throw a camera about, in metres and in
/// radians: ten blasts at once do not throw it out of the room.
const most = 1.0;
const most_turn = 0.25;

/// Where a camera is and which way is up for it. It looks the same way.
pub const Stand = struct { position: math.Vec, up: math.Vec };

/// Where a camera at `position` that looks along `forward` is thrown to by
/// what plays near it, `lag` of a tick ago. Null when it holds still.
pub fn stand(world: *const World, position: math.Vec, forward: math.Vec, upward: math.Vec, lag: f32) ?Stand {
    const system = effects.of(world) orelse return null;
    const share = system.shake * world.viewer.shake;
    if (!(share > 0)) return null;
    var all: parts.Shaken = .{};
    for (system.instances.items) |instance| {
        if (instance.over or instance.steps == 0 or instance.definition().shakes.len == 0) continue;
        const moment: parts.Moment = .of(instance, lag);
        parts.shake(&moment, .{ position[0], position[1], position[2] }, &all);
    }
    if (all.still()) return null;
    const long = @max(std.math.hypot(all.right, all.up) / most, 1) / share;
    const turn = std.math.clamp(all.turn, -most_turn, most_turn) * share;
    const ahead = math.normalize3(forward);
    const right = math.normalize3(math.cross3(ahead, upward));
    const up = math.cross3(right, ahead);
    return .{
        .position = position + right * math.splat3(all.right / long) + up * math.splat3(all.up / long),
        .up = up * math.splat3(@cos(turn)) + right * math.splat3(@sin(turn)),
    };
}
