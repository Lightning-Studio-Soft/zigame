//! **PlayerController** — how a person drives a character, as sliders
//! (docs/PHYSICS.md → "CharacterBody").
//!
//! Put it on an entity that has a `CharacterBody`, pick a preset, and the game
//! has a player. It reads **actions**, never keys (`runtime/action_map.zig`), so
//! WASD, the arrow keys, a left stick and a rebinding in `project.json` all
//! reach it through the same three names; and it drives the character through
//! the simulation (`zigame.physics.move`/`jump` under the hood), so slopes,
//! steps, moving platforms and walls are the physics engine's job and not this
//! file's.
//!
//! A project whose input map has a `crouch` action can crouch: held, the
//! controller sets `CharacterBody.crouch` and walks at `crouch_speed`. One
//! without it keeps the character exactly as it was.
//!
//! | preset | what it means |
//! | --- | --- |
//! | `platformer` | side view: `Horizontal` runs, `jump` jumps, with coyote time, a jump buffer, variable height and air control. `Vertical` walks into the screen too — a 2.5D platformer wants that, and a strict side-scroller turns it off where it belongs, with `CharacterBody.lock_2d` |
//! | `top_down` | eight-way on the ground plane; `Vertical` is up the screen (−Z), optional turn-to-face, and no jump |
//! | `first_person` | move relative to where you are looking; `LookX` turns the body, `LookY` tilts `pitch`; jump allowed |
//! | `third_person` | move relative to the direction the controller is facing, which `LookX` turns; the body turns to face where it is going, and a `FollowCamera` on `third_person` sits behind it |
//!
//! **Events.** `jumped` when it leaves the ground, `moved` when it starts
//! moving after being still (once — not every frame, or the trace would be
//! nothing else), and `landed` / `fell` which the `CharacterBody` already
//! emits about its own feet. All four are reaction rows: a footstep sound is
//! one row, a dust puff is another.
//!
//! It runs early in the behaviour phase, right after `CharacterBody` has turned
//! this frame's ground state into events and before anything that measures a
//! volume: the player has to have moved before a `Trigger` asks who is inside.
const std = @import("std");
const component_meta = @import("../ecs/component_meta.zig");
const math = @import("../math/vec.zig");
const world_mod = @import("../ecs/world.zig");
const sparse_set = @import("../ecs/sparse_set.zig");
const reactions = @import("reactions.zig");
const character_body_mod = @import("character_body.zig");
const camera_mod = @import("camera.zig");
const Transform = @import("../math/transform.zig").Transform;

pub const FieldDescriptor = component_meta.FieldDescriptor;
pub const RowsDescriptor = component_meta.RowsDescriptor;
pub const World = world_mod.World;
pub const Entity = sparse_set.Entity;
pub const CharacterBody = character_body_mod.CharacterBody;

/// Longest action name a field can hold (the input map's own limit).
pub const max_action_len: usize = 23;

/// What kind of game this character is in.
pub const Preset = enum(u8) {
    /// Side view: one axis of running plus a jump with real forgiveness.
    platformer = 0,
    /// Looking down: eight-way movement on the ground plane.
    top_down = 1,
    /// Behind the eyes: move where you look, turn with `LookX`.
    first_person = 2,
    /// Behind the shoulder: move relative to the way the camera faces, and
    /// turn the body to face where it is going.
    third_person = 3,
};

/// The events it emits, by name, so `zigame.on("jumped", …)` and an
/// `on: custom` reaction row both find them.
pub const jumped_event = "jumped";
pub const moved_event = "moved";

/// Gravity the jump height is converted against when the session has no
/// physics world to ask. The same 9.81 the simulation uses.
pub const nominal_gravity: f32 = 9.81;

/// Below this the character counts as standing still (for `moved`).
const still_speed: f32 = 0.05;

/// How fast the first-person eye follows the top of the capsule down and up,
/// metres per second: the default crouch takes a seventh of a second.
const eye_speed: f32 = 5.5;

pub const PlayerController = struct {
    /// Which kind of game this is.
    preset: Preset = .platformer,
    /// Top speed on the ground, metres per second.
    speed: f32 = 6,
    /// How hard it accelerates towards that speed, m/s². High is snappy,
    /// low is icy.
    acceleration: f32 = 40,
    /// The fraction of `acceleration` available while airborne. 1 is full
    /// control in mid-air, 0 is none at all.
    air_control: f32 = 0.6,
    /// How high a full jump goes, in metres, from standing. Converted to a
    /// launch speed against gravity, so raising gravity keeps the height.
    jump_height: f32 = 1.4,
    /// Seconds after walking off an edge that a jump still works.
    coyote_time: f32 = 0.12,
    /// Seconds before landing that a jump press still counts.
    jump_buffer: f32 = 0.12,
    /// Letting go early cuts the rise short, so a tap is a small hop.
    variable_jump: bool = true,
    /// How much of the rise is left when the button is let go (0.4 = a tap
    /// reaches under half the height). Ignored without `variable_jump`.
    jump_cut: f32 = 0.4,
    /// Turn the body to face where it is going (`top_down`, `third_person`).
    rotate_to_move: bool = false,
    /// Degrees per second the body turns, for `rotate_to_move`.
    turn_speed: f32 = 720,
    /// Degrees per second of turn at a full `LookX` (`first_person`,
    /// `third_person`).
    look_sensitivity: f32 = 180,
    /// Lowest and highest the view may tilt, in degrees (`first_person`).
    pitch_min: f32 = -80,
    pitch_max: f32 = 80,
    /// Off leaves the character exactly where it is — a cutscene, a menu.
    enabled: bool = true,
    /// The action that runs left and right. Rebind in `project.json`, not here:
    /// this field is for a SECOND player with actions of its own.
    horizontal_action: [max_action_len + 1]u8 = component_meta.fixedString(max_action_len + 1, "Horizontal"),
    horizontal_action_len: u8 = 10,
    /// The action that runs forward and back.
    vertical_action: [max_action_len + 1]u8 = component_meta.fixedString(max_action_len + 1, "Vertical"),
    vertical_action_len: u8 = 8,
    /// The action that jumps.
    jump_action: [max_action_len + 1]u8 = component_meta.fixedString(max_action_len + 1, "jump"),
    jump_action_len: u8 = 4,
    /// The action that turns.
    look_x_action: [max_action_len + 1]u8 = component_meta.fixedString(max_action_len + 1, "LookX"),
    look_x_action_len: u8 = 5,
    /// The action that tilts the view.
    look_y_action: [max_action_len + 1]u8 = component_meta.fixedString(max_action_len + 1, "LookY"),
    look_y_action_len: u8 = 5,
    /// The action that crouches while it is held. It does nothing until the
    /// project binds an action by this name; from then on the controller says
    /// whether the `CharacterBody` crouches. Empty leaves that to the game (a
    /// script that toggles).
    crouch_action: [max_action_len + 1]u8 = component_meta.fixedString(max_action_len + 1, "crouch"),
    crouch_action_len: u8 = 6,
    /// Top speed while crouched, metres per second, whoever crouched it.
    crouch_speed: f32 = 3,
    /// What happens on `jumped` / `moved`.
    reactions: [reactions.capacity]reactions.Row = @splat(.{}),
    reaction_count: u8 = 0,

    /// Runtime only (never serialised): the horizontal velocity it is asking
    /// the character for, so acceleration is smooth across frames.
    velocity_x: f32 = 0,
    velocity_z: f32 = 0,
    /// Runtime only: where the body is facing, in radians, for the look
    /// presets. Captured from the entity's rotation on the first frame.
    yaw: f32 = 0,
    /// Runtime only: the view's tilt, in radians. A child camera reads it.
    pitch: f32 = 0,
    /// Runtime only: whether `yaw` has been captured from the scene yet.
    captured: bool = false,
    /// Runtime only: seconds of coyote time left.
    coyote_left: f32 = 0,
    /// Runtime only: seconds of buffered jump press left.
    buffer_left: f32 = 0,
    /// Runtime only: seconds since the current jump left the ground, or -1
    /// when it is not rising. Drives the variable-height cut.
    rise_time: f32 = -1,
    /// Runtime only: the speed the current jump started at.
    rise_speed: f32 = 0,
    /// Runtime only: whether the jump action was down last frame (the edge).
    jump_was_down: bool = false,
    /// Runtime only: how far the first-person eye is lowered now, metres.
    eye_drop: f32 = 0,
    /// Runtime only: whether it was moving last frame (so `moved` fires once).
    was_moving: bool = false,

    pub fn getHorizontalAction(self: *const PlayerController) []const u8 {
        return self.horizontal_action[0..self.horizontal_action_len];
    }
    pub fn getVerticalAction(self: *const PlayerController) []const u8 {
        return self.vertical_action[0..self.vertical_action_len];
    }
    pub fn getJumpAction(self: *const PlayerController) []const u8 {
        return self.jump_action[0..self.jump_action_len];
    }
    pub fn getLookXAction(self: *const PlayerController) []const u8 {
        return self.look_x_action[0..self.look_x_action_len];
    }
    pub fn getLookYAction(self: *const PlayerController) []const u8 {
        return self.look_y_action[0..self.look_y_action_len];
    }
    pub fn getCrouchAction(self: *const PlayerController) []const u8 {
        return self.crouch_action[0..self.crouch_action_len];
    }
};

pub const fields = [_]FieldDescriptor{
    .{ .name = "preset", .display_name = "Preset", .field_type = .enum_field, .tooltip = "platformer runs and jumps in a side view; top_down is eight-way on the ground; first_person moves where you look; third_person moves relative to the way the character faces." },
    .{ .name = "speed", .display_name = "Speed", .field_type = .float, .min = 0.0, .max = 100.0, .speed = 0.1, .tooltip = "Top speed on the ground, metres per second." },
    .{ .name = "acceleration", .display_name = "Acceleration", .field_type = .float, .min = 0.1, .max = 500.0, .speed = 1.0, .tooltip = "How hard it gets up to speed, m/s squared. High is snappy, low is icy." },
    .{ .name = "air_control", .display_name = "Air Control", .field_type = .float, .min = 0.0, .max = 1.0, .speed = 0.01, .tooltip = "The fraction of the acceleration available while airborne." },
    .{ .name = "jump_height", .display_name = "Jump Height", .field_type = .float, .min = 0.0, .max = 50.0, .speed = 0.05, .tooltip = "How high a full jump goes from standing, in metres." },
    .{ .name = "coyote_time", .display_name = "Coyote Time", .field_type = .float, .min = 0.0, .max = 1.0, .speed = 0.01, .tooltip = "Seconds after walking off an edge that a jump still works." },
    .{ .name = "jump_buffer", .display_name = "Jump Buffer", .field_type = .float, .min = 0.0, .max = 1.0, .speed = 0.01, .tooltip = "Seconds before landing that a jump press still counts." },
    .{ .name = "variable_jump", .display_name = "Variable Jump", .field_type = .bool, .tooltip = "Letting go early cuts the rise short, so a tap is a small hop." },
    .{ .name = "jump_cut", .display_name = "Jump Cut", .field_type = .float, .min = 0.0, .max = 1.0, .speed = 0.01, .tooltip = "How much of the rise is left when the button is let go. 0.4 means a tap reaches under half the height." },
    .{ .name = "rotate_to_move", .display_name = "Rotate To Move", .field_type = .bool, .tooltip = "Turn the body to face where it is going (top_down and third_person)." },
    .{ .name = "turn_speed", .display_name = "Turn Speed", .field_type = .float, .min = 0.0, .max = 3600.0, .speed = 5.0, .tooltip = "Degrees per second the body turns to face its movement." },
    .{ .name = "look_sensitivity", .display_name = "Look Sensitivity", .field_type = .float, .min = 0.0, .max = 1440.0, .speed = 5.0, .tooltip = "Degrees per second of turn at a full LookX." },
    .{ .name = "pitch_min", .display_name = "Pitch Min", .field_type = .float, .min = -89.0, .max = 0.0, .speed = 1.0, .tooltip = "How far down the view may tilt, in degrees." },
    .{ .name = "pitch_max", .display_name = "Pitch Max", .field_type = .float, .min = 0.0, .max = 89.0, .speed = 1.0, .tooltip = "How far up the view may tilt, in degrees." },
    .{ .name = "enabled", .display_name = "Enabled", .field_type = .bool, .tooltip = "Off leaves the character where it is: a cutscene, a menu." },
    .{ .name = "horizontal_action", .display_name = "Horizontal Action", .field_type = .string, .len_field = "horizontal_action_len", .tooltip = "The input-map action that runs left and right. Rebind keys in project.json; change this only for a second player." },
    .{ .name = "vertical_action", .display_name = "Vertical Action", .field_type = .string, .len_field = "vertical_action_len", .tooltip = "The action that runs forward and back." },
    .{ .name = "jump_action", .display_name = "Jump Action", .field_type = .string, .len_field = "jump_action_len", .tooltip = "The action that jumps." },
    .{ .name = "look_x_action", .display_name = "Look X Action", .field_type = .string, .len_field = "look_x_action_len", .tooltip = "The action that turns the character." },
    .{ .name = "look_y_action", .display_name = "Look Y Action", .field_type = .string, .len_field = "look_y_action_len", .tooltip = "The action that tilts the view." },
    .{ .name = "crouch_action", .display_name = "Crouch Action", .field_type = .string, .len_field = "crouch_action_len", .omit_default = true, .tooltip = "The action that crouches while it is held, once the project's input map has it. Empty leaves CharacterBody.crouch to a script." },
    .{ .name = "crouch_speed", .display_name = "Crouch Speed", .field_type = .float, .min = 0.0, .max = 100.0, .speed = 0.1, .omit_default = true, .tooltip = "Top speed while crouched, metres per second." },
};

pub const rows = [_]RowsDescriptor{reactions.rows_descriptor};

pub const meta = component_meta.describeWithRows(PlayerController, .{
    .name = "PlayerController",
    .category = "Behaviour",
    .description = "Drives a CharacterBody from the input map: platformer, top-down, first- and third-person presets with tunable feel.",
    .also = "move movement walk run jump wasd keyboard gamepad",
}, &fields, &rows);

/// One frame of every enabled `PlayerController`.
pub fn tick(ctx: *reactions.Context, dt: f32) void {
    if (dt <= 0) return;
    for (ctx.world.entitiesWith(PlayerController)) |entity| tickOne(ctx, entity, dt);
}

fn tickOne(ctx: *reactions.Context, entity: Entity, dt: f32) void {
    const settings = (ctx.world.getComponent(entity, PlayerController) orelse return).*;
    if (!settings.enabled) return;
    const body = (ctx.world.getComponent(entity, CharacterBody) orelse return).*;
    var state = settings;

    // Where the body is looking. Captured from the scene the first time, so
    // dragging the character round in the viewport is how you author its
    // starting facing.
    if (!state.captured) {
        state.yaw = yawOf(ctx.world, entity);
        state.captured = true;
    } else if (body.ground_turn != 0) {
        // A turntable turned the body this step (physics already turned its
        // rotation): the yaw this controller keeps turns with it, or writing
        // it back below would undo the ride (docs/PHYSICS.md -> "Moving
        // platforms").
        state.yaw = wrapPi(state.yaw + body.ground_turn);
    }

    // ─── Look ──────────────────────────────────────────────────────────────
    const looks = state.preset == .first_person or state.preset == .third_person;
    if (looks) {
        const turn = ctx.actionValueFor(entity, state.getLookXAction());
        const tilt = ctx.actionValueFor(entity, state.getLookYAction());
        const radians_per_second = std.math.degreesToRadians(state.look_sensitivity);
        state.yaw -= turn * radians_per_second * dt;
        state.pitch = std.math.clamp(
            state.pitch + tilt * radians_per_second * dt,
            std.math.degreesToRadians(state.pitch_min),
            std.math.degreesToRadians(state.pitch_max),
        );
    }

    // ─── Where it wants to go ──────────────────────────────────────────────
    const horizontal = ctx.actionValueFor(entity, state.getHorizontalAction());
    const vertical = ctx.actionValueFor(entity, state.getVerticalAction());
    var wanted_x: f32 = 0;
    var wanted_z: f32 = 0;
    switch (state.preset) {
        .platformer, .top_down => {
            wanted_x = horizontal;
            // The camera looks down (or along −Z) with −Z up the screen, so
            // "forward" is −Z. A strict side-scroller does not want the second
            // axis at all, and says so where it belongs: `CharacterBody.lock_2d`
            // zeroes z motion in the solver, so the controller stays one thing.
            wanted_z = -vertical;
        },
        .first_person, .third_person => {
            // Relative to where the body faces: −Z is forward for a yaw of 0.
            const sin = @sin(state.yaw);
            const cos = @cos(state.yaw);
            wanted_x = horizontal * cos - vertical * sin;
            wanted_z = -(horizontal * sin + vertical * cos);
        },
    }
    // A diagonal must not be faster than a straight line.
    const length = @sqrt(wanted_x * wanted_x + wanted_z * wanted_z);
    if (length > 1) {
        wanted_x /= length;
        wanted_z /= length;
    }

    // ─── Crouching ─────────────────────────────────────────────────────────
    // The button is only ever asked for here: whether it is down — it may be
    // held down by a ceiling — is the simulation's answer.
    if (ctx.actionBound(state.getCrouchAction())) {
        const crouch = ctx.actionDownFor(entity, state.getCrouchAction());
        if (crouch != body.crouch) {
            if (ctx.world.getComponentMut(entity, CharacterBody)) |live| live.crouch = crouch;
        }
    }
    const top_speed = if (body.isCrouched()) state.crouch_speed else state.speed;

    const rate = state.acceleration * (if (body.grounded) @as(f32, 1) else state.air_control) * dt;
    state.velocity_x = approach(state.velocity_x, wanted_x * top_speed, rate);
    state.velocity_z = approach(state.velocity_z, wanted_z * top_speed, rate);
    _ = ctx.moveCharacter(entity, .{ state.velocity_x, 0, state.velocity_z, 0 });

    // ─── Jumping ───────────────────────────────────────────────────────────
    const jump_down = ctx.actionDownFor(entity, state.getJumpAction());
    const jump_pressed = jump_down and !state.jump_was_down;
    state.jump_was_down = jump_down;
    var jumped = false;
    if (state.preset != .top_down) {
        const base_gravity = if (ctx.physics) |phys| @max(phys.gravity, 0.01) else nominal_gravity;
        state.buffer_left = if (jump_pressed) state.jump_buffer else @max(state.buffer_left - dt, 0);
        state.coyote_left = if (body.grounded) state.coyote_time else @max(state.coyote_left - dt, 0);
        if (state.buffer_left > 0 and state.coyote_left > 0) {
            const gravity = base_gravity * @max(body.gravity_scale, 0.01);
            const launch = @sqrt(2 * gravity * @max(state.jump_height, 0));
            if (ctx.jumpCharacter(entity, launch)) {
                jumped = true;
                state.buffer_left = 0;
                state.coyote_left = 0;
                state.rise_time = 0;
                state.rise_speed = launch;
            }
        } else if (state.rise_time >= 0) {
            state.rise_time += dt;
            const gravity = base_gravity * @max(body.gravity_scale, 0.01);
            const rising = state.rise_speed - gravity * state.rise_time;
            if (rising <= 0 or body.grounded) {
                state.rise_time = -1;
            } else if (state.variable_jump and !jump_down) {
                // Let go early: cut what is left of the rise. Done once — the
                // rise is over as far as this controller is concerned.
                _ = ctx.jumpCharacter(entity, rising * std.math.clamp(state.jump_cut, 0, 1));
                state.rise_time = -1;
            }
        }
    }

    // ─── Facing ────────────────────────────────────────────────────────────
    const speed = @sqrt(state.velocity_x * state.velocity_x + state.velocity_z * state.velocity_z);
    if (state.rotate_to_move and speed > still_speed) {
        state.yaw = turnTowards(state.yaw, std.math.atan2(-state.velocity_x, -state.velocity_z), std.math.degreesToRadians(state.turn_speed) * dt);
    }
    if (looks or (state.rotate_to_move and speed > still_speed)) {
        if (ctx.world.getComponentMut(entity, Transform)) |transform| {
            transform.rotation = math.quatFromAxisAngle(math.vec3_up, state.yaw);
        }
    }
    // Apply view pitch to any direct child Camera in first-person mode so
    // looking up/down tilts the eye camera automatically, and lower it with
    // the top of the capsule: an eye left at standing height is inside the
    // ceiling a crouch goes under.
    if (state.preset == .first_person) {
        const eye_drop = approach(state.eye_drop, body.crouch_drop, eye_speed * dt);
        const lowered = eye_drop - state.eye_drop;
        state.eye_drop = eye_drop;
        // The eye's position is in the body's own units.
        const scale = if (ctx.world.getComponent(entity, Transform)) |transform| @max(@abs(transform.scale[1]), 1e-3) else 1;
        if (ctx.world.getChildren(entity)) |children| {
            const tilt = math.quatFromAxisAngle(math.vec3_right, state.pitch);
            for (children) |child| {
                if (ctx.world.getComponent(child, camera_mod.CameraComponent) == null) continue;
                if (ctx.world.getComponentMut(child, Transform)) |child_transform| {
                    child_transform.rotation = tilt;
                    if (lowered != 0) child_transform.position[1] -= lowered / scale;
                }
            }
        }
    }

    // ─── What happened ─────────────────────────────────────────────────────
    const moving = speed > still_speed;
    const started = moving and !state.was_moving;
    state.was_moving = moving;
    if (ctx.world.getComponentMut(entity, PlayerController)) |live| {
        // Only the runtime half is written back: a `set_component` from the
        // drawer or an MCP edit made during this frame must not be undone.
        live.velocity_x = state.velocity_x;
        live.velocity_z = state.velocity_z;
        live.yaw = state.yaw;
        live.pitch = state.pitch;
        live.captured = state.captured;
        live.coyote_left = state.coyote_left;
        live.buffer_left = state.buffer_left;
        live.rise_time = state.rise_time;
        live.rise_speed = state.rise_speed;
        live.jump_was_down = state.jump_was_down;
        live.eye_drop = state.eye_drop;
        live.was_moving = state.was_moving;
    }
    if (jumped) {
        var event = reactions.Event{ .kind = .custom, .source = entity, .other = sparse_set.null_entity };
        event.setName(jumped_event);
        ctx.bus.emit(event);
    }
    if (started) {
        var event = reactions.Event{ .kind = .custom, .source = entity, .other = sparse_set.null_entity };
        event.setName(moved_event);
        event.number = speed;
        ctx.bus.emit(event);
    }
}

/// Move `value` towards `target` by at most `step`.
fn approach(value: f32, target: f32, step: f32) f32 {
    if (value < target) return @min(value + step, target);
    return @max(value - step, target);
}

/// Turn `from` towards `to` by at most `step` radians, the short way round.
fn turnTowards(from: f32, to: f32, step: f32) f32 {
    const difference = wrapPi(to - from);
    if (@abs(difference) <= step) return wrapPi(to);
    return wrapPi(from + std.math.sign(difference) * step);
}

/// An angle folded into −π … π.
fn wrapPi(angle: f32) f32 {
    const two_pi = std.math.tau;
    var value = @mod(angle + std.math.pi, two_pi);
    if (value < 0) value += two_pi;
    return value - std.math.pi;
}

/// The yaw the entity's rotation is already at (its forward, flattened).
fn yawOf(world: *const World, entity: Entity) f32 {
    const transform = world.getComponent(entity, Transform) orelse return 0;
    const forward = transform.forward();
    if (@abs(forward[0]) < 1e-5 and @abs(forward[2]) < 1e-5) return 0;
    return std.math.atan2(-forward[0], -forward[2]);
}

test {
    std.testing.refAllDecls(@This());
    _ = @import("player_controller_tests.zig");
}
