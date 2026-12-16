//! `PlayerController` through the whole behaviour phase, against the fixture's
//! toy simulation (`behaviour_test_support.Character`). The real thing runs on
//! Jolt in `src/ops/gate10_tests.zig`; these tests are about the CONTRACT —
//! what the controller asks the character for, and when it says so.
const std = @import("std");
const support = @import("behaviour_test_support.zig");
const components = @import("mod.zig");
const math = @import("../math/vec.zig");
const player_controller = @import("player_controller.zig");

const PlayerController = components.PlayerController;
const CharacterBody = components.CharacterBody;
const Transform = @import("../math/transform.zig").Transform;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

/// A fixture with a character standing on the floor and a controller on it.
fn walker(fixture: *support.Fixture, settings: PlayerController) !support.Entity {
    fixture.simulate = true;
    const entity = try fixture.spawnAt("Player", math.vec3(0, 0.5, 0));
    try fixture.world.setComponent(entity, CharacterBody, .{ .radius = 0.3, .height = 1 });
    try fixture.world.setComponent(entity, PlayerController, settings);
    // One frame so the toy simulation reports it grounded.
    fixture.run(1);
    return entity;
}

test "the top-down preset walks on both axes, and up the screen is -Z" {
    var fixture = try support.Fixture.init();
    defer fixture.deinit();
    const player = try walker(&fixture, .{ .preset = .top_down, .speed = 5, .acceleration = 100 });

    fixture.actions.hold("Horizontal", 1);
    fixture.runSeconds(1.0);
    const east = fixture.positionOf(player);
    try expect(east[0] > 4.0);
    try expect(@abs(east[2]) < 0.01);

    fixture.actions.release();
    fixture.actions.hold("Vertical", 1);
    fixture.runSeconds(1.0);
    const north = fixture.positionOf(player);
    // "Up the screen" is -Z, because the camera looks straight down.
    try expect(north[2] < east[2] - 4.0);
}

test "a diagonal is not faster than a straight line" {
    var fixture = try support.Fixture.init();
    defer fixture.deinit();
    const straight = try walker(&fixture, .{ .preset = .top_down, .speed = 5, .acceleration = 1000 });
    fixture.actions.hold("Horizontal", 1);
    fixture.runSeconds(1.0);
    const along = fixture.positionOf(straight)[0];

    var diagonal_fixture = try support.Fixture.init();
    defer diagonal_fixture.deinit();
    const diagonal = try walker(&diagonal_fixture, .{ .preset = .top_down, .speed = 5, .acceleration = 1000 });
    diagonal_fixture.actions.hold("Horizontal", 1);
    diagonal_fixture.actions.hold("Vertical", 1);
    diagonal_fixture.runSeconds(1.0);
    const corner = diagonal_fixture.positionOf(diagonal);
    const travelled = @sqrt(corner[0] * corner[0] + corner[2] * corner[2]);
    try expect(@abs(travelled - along) < 0.2);
}

test "a stick half over is half the speed: the map's value reaches the character" {
    var fixture = try support.Fixture.init();
    defer fixture.deinit();
    const player = try walker(&fixture, .{ .preset = .top_down, .speed = 6, .acceleration = 1000 });
    fixture.actions.hold("Horizontal", 0.5);
    fixture.runSeconds(1.0);
    const half = fixture.positionOf(player)[0];
    try expect(half > 2.5 and half < 3.5);
}

test "acceleration is a ramp, not a switch" {
    var fixture = try support.Fixture.init();
    defer fixture.deinit();
    const icy = try walker(&fixture, .{ .preset = .top_down, .speed = 6, .acceleration = 3 });
    fixture.actions.hold("Horizontal", 1);
    fixture.runSeconds(0.5);
    // At 3 m/s² it is nowhere near 6 m/s after half a second.
    try expect(fixture.positionOf(icy)[0] < 1.0);
}

test "the platformer preset jumps once, with coyote time and a buffer" {
    var fixture = try support.Fixture.init();
    defer fixture.deinit();
    const player = try walker(&fixture, .{
        .preset = .platformer,
        .jump_height = 1.5,
        .variable_jump = false,
    });
    const ground = fixture.positionOf(player)[1];

    fixture.actions.press("jump");
    fixture.run(1);
    try expect(fixture.recorder.sawTopic(player_controller.jumped_event));
    try expect(fixture.character.jumps == 1);
    fixture.runSeconds(0.3);
    try expect(fixture.positionOf(player)[1] > ground + 0.7);

    // Holding it does not jump again in mid-air.
    fixture.runSeconds(0.2);
    try expectEqual(@as(u32, 1), fixture.character.jumps);
}

test "letting go early cuts the jump short" {
    var full = try support.Fixture.init();
    defer full.deinit();
    const held = try walker(&full, .{ .preset = .platformer, .jump_height = 2, .variable_jump = true, .jump_cut = 0.2 });
    full.actions.press("jump");
    full.runSeconds(0.6);
    const high = highestY(&full, held);

    var tapped = try support.Fixture.init();
    defer tapped.deinit();
    const hopper = try walker(&tapped, .{ .preset = .platformer, .jump_height = 2, .variable_jump = true, .jump_cut = 0.2 });
    tapped.actions.press("jump");
    tapped.run(2);
    tapped.actions.release();
    tapped.runSeconds(0.6);
    const low = highestY(&tapped, hopper);

    try expect(low < high - 0.3);
}

/// Run a few more frames and report the highest the entity got to.
fn highestY(fixture: *support.Fixture, entity: support.Entity) f32 {
    var highest: f32 = -1000;
    for (0..40) |_| {
        fixture.run(1);
        highest = @max(highest, fixture.positionOf(entity)[1]);
    }
    return highest;
}

test "a top-down character never jumps, whatever the button says" {
    var fixture = try support.Fixture.init();
    defer fixture.deinit();
    _ = try walker(&fixture, .{ .preset = .top_down });
    fixture.actions.press("jump");
    fixture.runSeconds(0.5);
    try expectEqual(@as(u32, 0), fixture.character.jumps);
    try expect(!fixture.recorder.sawTopic(player_controller.jumped_event));
}

test "moved fires when it starts moving, and not every frame after" {
    var fixture = try support.Fixture.init();
    defer fixture.deinit();
    _ = try walker(&fixture, .{ .preset = .top_down, .speed = 5, .acceleration = 100 });
    fixture.actions.hold("Horizontal", 1);
    fixture.runSeconds(0.5);
    var moves: usize = 0;
    for (fixture.recorder.seen.items) |event| {
        if (std.mem.eql(u8, event.topic(), player_controller.moved_event)) moves += 1;
    }
    try expectEqual(@as(usize, 1), moves);
}

test "rotate_to_move turns the body towards where it is going" {
    var fixture = try support.Fixture.init();
    defer fixture.deinit();
    const player = try walker(&fixture, .{
        .preset = .top_down,
        .speed = 5,
        .acceleration = 100,
        .rotate_to_move = true,
        .turn_speed = 720,
    });
    fixture.actions.hold("Horizontal", 1);
    fixture.runSeconds(0.5);
    const facing = fixture.world.getComponent(player, Transform).?.forward();
    try expect(facing[0] > 0.9);

    fixture.actions.release();
    fixture.actions.hold("Horizontal", -1);
    fixture.runSeconds(0.6);
    const back = fixture.world.getComponent(player, Transform).?.forward();
    try expect(back[0] < -0.9);
}

test "first person moves where it is looking" {
    var fixture = try support.Fixture.init();
    defer fixture.deinit();
    const player = try walker(&fixture, .{
        .preset = .first_person,
        .speed = 5,
        .acceleration = 1000,
        .look_sensitivity = 180,
    });
    // Half a second of a full LookX at 180 deg/s is a quarter turn to the right.
    fixture.actions.hold("LookX", 1);
    fixture.runSeconds(0.5);
    fixture.actions.release();
    fixture.actions.hold("Vertical", 1);
    fixture.runSeconds(1.0);
    // Facing +X after turning right from -Z, so "forward" is +X.
    const moved = fixture.positionOf(player);
    try expect(moved[0] > 4.0);
    try expect(@abs(moved[2]) < 0.5);
}

test "the view's tilt is clamped, and is not the body's rotation" {
    var fixture = try support.Fixture.init();
    defer fixture.deinit();
    const player = try walker(&fixture, .{
        .preset = .first_person,
        .look_sensitivity = 720,
        .pitch_min = -80,
        .pitch_max = 45,
    });
    fixture.actions.hold("LookY", 1);
    fixture.runSeconds(1.0);
    const up = fixture.world.getComponent(player, PlayerController).?.pitch;
    try expect(@abs(up - std.math.degreesToRadians(45.0)) < 0.01);

    fixture.actions.release();
    fixture.actions.hold("LookY", -1);
    fixture.runSeconds(1.0);
    const down = fixture.world.getComponent(player, PlayerController).?.pitch;
    try expect(@abs(down - std.math.degreesToRadians(-80.0)) < 0.01);
    // Pitch is the VIEW's, so the body stays upright: its forward is flat.
    try expect(@abs(fixture.world.getComponent(player, Transform).?.forward()[1]) < 0.01);
}

test "disabled does nothing at all, and neither does a controller with no body" {
    var fixture = try support.Fixture.init();
    defer fixture.deinit();
    const off = try walker(&fixture, .{ .preset = .top_down, .speed = 5, .enabled = false });
    fixture.actions.hold("Horizontal", 1);
    fixture.runSeconds(0.5);
    try expect(@abs(fixture.positionOf(off)[0]) < 0.01);

    // A controller without a `CharacterBody` is a mistake, and a quiet one:
    // nothing moves rather than something moving without collision.
    const bodiless = try fixture.spawnAt("Ghost", math.vec3(3, 0.5, 0));
    try fixture.world.setComponent(bodiless, PlayerController, .{ .preset = .top_down, .speed = 5 });
    fixture.runSeconds(0.5);
    try expect(@abs(fixture.positionOf(bodiless)[0] - 3) < 0.01);
}

test "a reaction row on jumped runs, so a sound needs no script" {
    var fixture = try support.Fixture.init();
    defer fixture.deinit();
    const game = try fixture.world.createNamedEntity("Game");
    var table = components.Variables{};
    table.declare("jumps").?.number = 0;
    try fixture.world.setComponent(game, components.Variables, table);
    var settings = PlayerController{ .preset = .platformer, .jump_height = 1.2 };
    settings.reactions[0] = row(.custom, "jumped", .add_to_variable, "jumps", "1");
    settings.reaction_count = 1;
    _ = try walker(&fixture, settings);

    fixture.actions.press("jump");
    fixture.runSeconds(0.2);
    const after = components.variables_mod.tableConst(&fixture.world).?;
    try expectEqual(@as(f64, 1), after.get("jumps").?.number);
}

test "holding crouch crouches at the crouch speed, and letting go stands up" {
    var fixture = try support.Fixture.init();
    defer fixture.deinit();
    const player = try walker(&fixture, .{ .preset = .top_down, .speed = 5, .acceleration = 1000, .crouch_speed = 2 });
    fixture.world.getComponentMut(player, CharacterBody).?.crouch_height = 0.6;
    fixture.actions.hold("Horizontal", 1);
    fixture.runSeconds(1.0);
    const before = fixture.positionOf(player)[0];
    try expect(!fixture.world.getComponent(player, CharacterBody).?.crouch);

    fixture.actions.hold("crouch", 1);
    fixture.runSeconds(1.0);
    const down = fixture.positionOf(player)[0] - before;
    try expect(fixture.world.getComponent(player, CharacterBody).?.crouch);
    try expect(down > 1.8 and down < 2.3);

    fixture.actions.release();
    fixture.actions.hold("Horizontal", 1);
    fixture.run(2);
    try expect(!fixture.world.getComponent(player, CharacterBody).?.crouch);
    const after = fixture.positionOf(player)[0];
    fixture.runSeconds(1.0);
    try expect(fixture.positionOf(player)[0] - after > 4.5);
}

test "a project that does not bind crouch leaves the CharacterBody's own crouch alone" {
    // A script, a Timer's set_field row or the scene says who is down, and the
    // controller does not stand it up again.
    for ([_]bool{ true, false }) |empty_name| {
        var fixture = try support.Fixture.init();
        defer fixture.deinit();
        var settings = PlayerController{ .preset = .top_down, .speed = 5 };
        if (empty_name) settings.crouch_action_len = 0 else fixture.actions.unbound = "crouch";
        const player = try walker(&fixture, settings);
        fixture.world.getComponentMut(player, CharacterBody).?.crouch = true;
        fixture.runSeconds(0.2);
        try expect(fixture.world.getComponent(player, CharacterBody).?.crouch);
    }
}

test "first person, a crouch lowers the eye with the top of the capsule and standing brings it back" {
    var fixture = try support.Fixture.init();
    defer fixture.deinit();
    const player = try walker(&fixture, .{ .preset = .first_person });
    const body = fixture.world.getComponentMut(player, CharacterBody).?;
    body.height = 1.8;
    body.crouch_height = 1.0;
    const eye = try fixture.spawnAt("Eye", math.vec3(0, 0.7, 0));
    try fixture.world.setComponent(eye, components.CameraComponent, .{});
    try fixture.world.setParent(eye, player);

    fixture.actions.hold("crouch", 1);
    fixture.run(3);
    // On its way, not a cut.
    const part = fixture.positionOf(eye)[1];
    try expect(part < 0.69 and part > 0.0);
    fixture.runSeconds(0.5);
    try std.testing.expectApproxEqAbs(@as(f32, -0.1), fixture.positionOf(eye)[1], 1e-4);
    fixture.actions.release();
    fixture.runSeconds(0.5);
    try std.testing.expectApproxEqAbs(@as(f32, 0.7), fixture.positionOf(eye)[1], 1e-4);
}

fn row(
    on: support.Kind,
    event: []const u8,
    action: components.ReactionAction,
    target: []const u8,
    value: []const u8,
) components.Reaction {
    var built = components.Reaction{ .on = on, .do = action };
    @memcpy(built.event[0..event.len], event);
    built.event_len = @intCast(event.len);
    @memcpy(built.target[0..target.len], target);
    built.target_len = @intCast(target.len);
    @memcpy(built.value[0..value.len], value);
    built.value_len = @intCast(value.len);
    return built;
}

test "every field of the controller is described, and the presets are the four" {
    try expectEqual(@as(usize, 22), player_controller.fields.len);
    for (player_controller.fields) |field| try expect(field.tooltip.len > 0);
    try expectEqual(@as(usize, 4), @typeInfo(player_controller.Preset).@"enum".field_names.len);
}
