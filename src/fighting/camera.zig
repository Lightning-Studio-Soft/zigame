//! **The fight's camera** (docs/FIGHTING.md → "Presentation"): every
//! `FightCamera` frames its stage's two fighters, pulls back as they
//! separate, shakes by the last hit's hit-stop and cuts to a close shot of a
//! fighter starting a super. Runs after the fight has placed the fighters.
//!
//! Only `+ - * /` and `@sqrt` (correctly rounded everywhere): no `exp`, no
//! `atan2`, so the camera's `Transform` — part of the state digest — is the
//! same bits natively and in the browser.
const std = @import("std");
const math = @import("../math/vec.zig");
const Transform = @import("../math/transform.zig").Transform;
const world_mod = @import("../ecs/world.zig");
const sparse_set = @import("../ecs/sparse_set.zig");
const fighter_mod = @import("../components/fighter.zig");
const stage_mod = @import("../components/fight_stage.zig");
const camera_mod = @import("../components/fight_camera.zig");

const World = world_mod.World;
const Entity = sparse_set.Entity;
const Vec = math.Vec;

/// The shake's path, one step a frame: fixed numbers, so a replay shakes alike.
const shake_pattern = [8][2]f32{
    .{ 1.0, 0.5 },  .{ -0.8, -0.3 }, .{ 0.6, -0.7 }, .{ -0.4, 0.9 },
    .{ 0.9, -0.2 }, .{ -1.0, 0.4 },  .{ 0.3, 0.8 },  .{ -0.5, -0.9 },
};

/// Separation (metres) the camera frames without pulling back.
const framed_width: f32 = 1.5;

/// **One frame of every fight camera.**
pub fn tick(world: *World, dt: f32) void {
    for (world.entitiesWith(camera_mod.FightCamera)) |entity| tickCamera(world, entity, dt);
}

fn tickCamera(world: *World, entity: Entity, dt: f32) void {
    const camera_value = (world.getComponent(entity, camera_mod.FightCamera) orelse return).*;
    const stage_entity = camera_value.stage;
    if (stage_entity == sparse_set.null_entity or !world.isAlive(stage_entity)) return;
    const stage = (world.getComponent(stage_entity, stage_mod.FightStage) orelse return).*;
    const origin: Vec = if (world.getComponent(stage_entity, Transform)) |transform| transform.position else math.vec3_zero;
    const first = positionOf(world, stage.fighter_a) orelse return;
    const second = positionOf(world, stage.fighter_b) orelse return;

    const middle = (first[0] + second[0]) * 0.5;
    const apart = @abs(first[0] - second[0]);
    const pull = camera_value.distance + camera_value.zoom * @max(0, apart - framed_width);
    const distance = std.math.clamp(pull, camera_value.distance, @max(camera_value.distance, camera_value.max_distance));
    var goal: Vec = .{ middle, origin[1] + camera_value.height, origin[2] + distance, 0 };
    var look: Vec = .{ middle, origin[1] + camera_value.look_height, origin[2], 0 };

    const cinematic = camera_value.cinematic and stage.cinematic_frames > 0 and stage.cinematic_side != 0;
    if (cinematic) {
        const side = if (stage.cinematic_side == 1) stage.fighter_a else stage.fighter_b;
        const at = (if (stage.cinematic_side == 1) first else second);
        const facing: f32 = if (world.getComponent(side, fighter_mod.Fighter)) |fighter| (if (fighter.state.facing == .right) 1 else -1) else 1;
        const offset = camera_value.cinematic_offset;
        goal = .{ at[0] + facing * offset[0], at[1] + offset[1], at[2] + offset[2], 0 };
        look = .{ at[0] + facing * 0.2, at[1] + 1.1, at[2], 0 };
    }

    const camera = world.getComponentMut(entity, camera_mod.FightCamera) orelse return;
    // A cut is a cut: the first frame, and the start and end of a close shot, snap.
    const snap = !camera.ready or cinematic != camera.in_cinematic;
    if (snap) {
        camera.position = goal;
        camera.target = look;
    } else {
        const blend = std.math.clamp(camera.follow * dt, 0, 1);
        camera.position += (goal - camera.position) * math.splat(blend);
        camera.target += (look - camera.target) * math.splat(blend);
    }
    camera.ready = true;
    camera.in_cinematic = cinematic;

    const shaken = shakenAt(camera, &stage, 1);
    const target = camera.target;
    const transform = world.getComponentMut(entity, Transform) orelse return;
    transform.position = .{ shaken[0], shaken[1], shaken[2], transform.position[3] };
    transform.rotation = lookRotation(target - shaken);
}

/// Where the camera stands with `share` of the last hit's shake.
fn shakenAt(camera: *const camera_mod.FightCamera, stage: *const stage_mod.FightStage, share: f32) Vec {
    const step = shake_pattern[stage.frame % shake_pattern.len];
    const amount = camera.shake * @as(f32, @floatFromInt(stage.shake)) * share;
    return .{ camera.position[0] + step[0] * amount, camera.position[1] + step[1] * amount, camera.position[2], 0 };
}

/// **Where a picture is drawn from for somebody who wants `share` of the
/// shake** (`ecs/viewer.zig`), or null when no hit shakes `entity`'s camera
/// now. The camera's own `Transform` keeps the whole of it: that is the game's,
/// the same on every machine and in a replay.
pub fn shownAt(world: *const World, entity: Entity, share: f32) ?Transform {
    const camera = world.getComponent(entity, camera_mod.FightCamera) orelse return null;
    if (!camera.ready or camera.stage == sparse_set.null_entity or !world.isAlive(camera.stage)) return null;
    const stage = world.getComponent(camera.stage, stage_mod.FightStage) orelse return null;
    if (stage.shake == 0 or world.getParent(entity) != null) return null;
    var transform = (world.getComponent(entity, Transform) orelse return null).*;
    const shaken = shakenAt(camera, stage, share);
    transform.position = .{ shaken[0], shaken[1], shaken[2], transform.position[3] };
    transform.rotation = lookRotation(camera.target - shaken);
    return transform;
}

fn positionOf(world: *const World, entity: Entity) ?Vec {
    if (entity == sparse_set.null_entity or !world.isAlive(entity)) return null;
    const transform = world.getComponent(entity, Transform) orelse return null;
    return transform.position;
}

/// The rotation that turns a camera's forward (local −Z) to `direction`,
/// keeping its up toward world +Y. Square roots only.
pub fn lookRotation(direction: Vec) math.Quat {
    const length = @sqrt(direction[0] * direction[0] + direction[1] * direction[1] + direction[2] * direction[2]);
    if (!(length > 1e-6)) return math.qidentity;
    const back: [3]f32 = .{ -direction[0] / length, -direction[1] / length, -direction[2] / length };
    // right = up × back, with up = +Y.
    var right: [3]f32 = .{ back[2], 0, -back[0] };
    const right_length = @sqrt(right[0] * right[0] + right[2] * right[2]);
    if (right_length > 1e-6) {
        right = .{ right[0] / right_length, 0, right[2] / right_length };
    } else {
        right = .{ 1, 0, 0 };
    }
    // up = back × right.
    const up: [3]f32 = .{
        back[1] * right[2] - back[2] * right[1],
        back[2] * right[0] - back[0] * right[2],
        back[0] * right[1] - back[1] * right[0],
    };
    // The rotation's columns are right, up, back.
    const m00 = right[0];
    const m01 = up[0];
    const m02 = back[0];
    const m10 = right[1];
    const m11 = up[1];
    const m12 = back[1];
    const m20 = right[2];
    const m21 = up[2];
    const m22 = back[2];
    const trace = m00 + m11 + m22;
    if (trace > 0) {
        const scale = @sqrt(trace + 1) * 2;
        return .{ (m21 - m12) / scale, (m02 - m20) / scale, (m10 - m01) / scale, 0.25 * scale };
    }
    if (m00 > m11 and m00 > m22) {
        const scale = @sqrt(1 + m00 - m11 - m22) * 2;
        return .{ 0.25 * scale, (m01 + m10) / scale, (m02 + m20) / scale, (m21 - m12) / scale };
    }
    if (m11 > m22) {
        const scale = @sqrt(1 + m11 - m00 - m22) * 2;
        return .{ (m01 + m10) / scale, 0.25 * scale, (m12 + m21) / scale, (m02 - m20) / scale };
    }
    const scale = @sqrt(1 + m22 - m00 - m11) * 2;
    return .{ (m02 + m20) / scale, (m12 + m21) / scale, 0.25 * scale, (m10 - m01) / scale };
}

test {
    _ = @import("camera_tests.zig");
}
