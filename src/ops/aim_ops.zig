//! **`aim`: turn an entity to look at a point or another entity** (run 6,
//! 2026-11-13: the agent aimed its cameras with look-at and quaternion maths
//! in `python3` four times, docs/GAME_QUALITY.md).
//!
//! The engine's forward is local −Z for everything that faces somewhere: a
//! camera, a directional or spot light, and a character (`PlayerController`
//! turns by `atan2(-x, -z)`), so one door aims them all. Up stays toward
//! world +Y; `flat` turns about Y only, so a sign or a character stays level.
//! The rotation written is the `Transform`'s own, in its parent's frame, so a
//! child of a turned parent still ends up looking where it was asked.
//! `aimIn` works on any `World`, so a door that builds one can aim in it too.
const std = @import("std");
const api = @import("api.zig");
const ops_mod = @import("ops.zig");
const world_mod = @import("../ecs/world.zig");
const math = @import("../math/vec.zig");
const components = @import("../components/mod.zig");
const hierarchy = @import("../scene/hierarchy.zig");
const zm = @import("zmath");

const Session = ops_mod.Session;
const World = world_mod.World;
const Entity = api.Entity;
const log = @import("../util/log.zig").scoped(.ops);

/// Closer than this, a point is where the entity stands: there is no way to look.
const too_close: f32 = 1e-5;

fn fail(comptime what: []const u8, detail: anytype, mapped: api.Error) api.Error {
    log.err(what ++ ": {s}", .{detail});
    return mapped;
}

/// The world rotation that turns local −Z toward `direction` with up toward
/// +Y (`flat`: the direction's height ignored), and its yaw and pitch in
/// degrees. Null when there is no direction to turn to.
pub fn lookRotation(direction: [3]f32, flat: bool) ?api.Aimed {
    const dy: f32 = if (flat) 0 else direction[1];
    const across = @sqrt(direction[0] * direction[0] + direction[2] * direction[2]);
    if (across < too_close and @abs(dy) < too_close) return null;
    // Straight up or down: no yaw to read, so it keeps facing −Z.
    const yaw = if (across < too_close) 0 else std.math.atan2(-direction[0], -direction[2]);
    const pitch = std.math.atan2(dy, across);
    const turn = math.quatFromAxisAngle(math.vec3_up, yaw);
    const tilt = math.quatFromAxisAngle(math.vec3_right, pitch);
    const rotation = math.qmul(tilt, turn);
    return .{
        .rotation = .{ rotation[0], rotation[1], rotation[2], rotation[3] },
        // `+ 0`: a −0 (straight down −Z) reads as 0.
        .yaw = math.toDegrees(yaw) + 0,
        .pitch = math.toDegrees(pitch) + 0,
    };
}

/// Turn `entity` in `world` to look at the world point `goal`: its local
/// rotation is set so its world rotation is `lookRotation`; position and
/// scale stay. A missing `Transform` is added. Errors name the reason in the log.
pub fn aimIn(world: *World, entity: Entity, goal: [3]f32, flat: bool) api.Error!api.Aimed {
    if (world.getComponent(entity, components.Transform) == null) {
        world.setComponent(entity, components.Transform, .{}) catch return error.OutOfMemory;
    }
    const here = hierarchy.worldTransform(world, entity);
    const direction = [3]f32{ goal[0] - here.position[0], goal[1] - here.position[1], goal[2] - here.position[2] };
    var aimed = lookRotation(direction, flat) orelse
        return fail("aim", "the point is where the entity stands (or straight above or below it with flat): there is no way to look", error.InvalidField);
    var wanted = here;
    wanted.rotation = .{ aimed.rotation[0], aimed.rotation[1], aimed.rotation[2], aimed.rotation[3] };
    const transform = world.getComponentMut(entity, components.Transform).?;
    if (world.getParent(entity)) |parent| {
        // The world rotation we want, brought into the parent's frame.
        const local = hierarchy.decompose(math.mul(wanted.toMat4(), zm.inverse(hierarchy.parentMatrix(world, parent))));
        transform.rotation = local.rotation;
    } else {
        transform.rotation = wanted.rotation;
    }
    aimed.rotation = .{ transform.rotation[0], transform.rotation[1], transform.rotation[2], transform.rotation[3] };
    return aimed;
}

/// The `aim` op: `Session.ops()` calls it through the vtable.
pub fn opAim(ctx: *anyopaque, request: api.AimRequest) api.Error!api.Aimed {
    const self: *Session = @ptrCast(@alignCast(ctx));
    if (!self.world.isAlive(request.entity)) return fail("aim", "no such entity", error.NotFound);
    const goal: [3]f32 = if (request.at) |point| point else if (request.target) |target| blk: {
        if (!self.world.isAlive(target)) return fail("aim", "the target is not in the scene", error.NotFound);
        if (target == request.entity) return fail("aim", "an entity cannot look at itself", error.InvalidField);
        const there = hierarchy.worldTransform(&self.world, target).position;
        break :blk .{ there[0], there[1], there[2] };
    } else return fail("aim", "give at (a world point) or target (an entity)", error.InvalidField);
    for (goal) |lane| {
        if (!std.math.isFinite(lane)) return fail("aim", "the point must be finite numbers", error.InvalidField);
    }
    const aimed = try aimIn(&self.world, request.entity, goal, request.flat);
    log.info("aimed {d} at ({d:.2}, {d:.2}, {d:.2}): yaw {d:.1}, pitch {d:.1}", .{ request.entity, goal[0], goal[1], goal[2], aimed.yaw, aimed.pitch });
    return aimed;
}

test {
    _ = @import("aim_ops_tests.zig");
}
