//! Controllers and the window's focus, against SDL itself: a virtual joystick
//! stands in for the pad and a hidden window for a game that is in the
//! background, so what is checked is SDL's own cached state as `Gamepads`
//! reads it — not a fake of it.
const std = @import("std");
const sdl3 = @import("sdl3");
const gamepad = @import("gamepad.zig");
const input_map = @import("../runtime/input_map.zig");
const local_players = @import("../runtime/local_players.zig");
const trigger_feel = @import("../runtime/trigger_feel.zig");

const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

/// Axes 0 and 1 of the virtual pad are `leftx` and `lefty`, button 0 is
/// `south` (SDL's default virtual mapping keeps gamepad order).
const leftx_axis: usize = 0;
const lefty_axis: usize = 1;
const south_button: usize = 0;

/// Where XInput leaves a Y stick at rest: SDL reads XInput's Y as `~value`, so
/// a centred stick (0) arrives as -1, not 0 — while SDL assumes an XInput
/// pad's centre is 0.
const xinput_rest_y: i16 = -1;

test "a stick let go while the game's window is in the background reads let go when the window has the focus again" {
    sdl3.init(.{ .video = true }) catch return error.SkipZigTest;
    // Give back only the reference taken here. ⚠ Never `sdl3.shutdown()`
    // (`SDL_Quit`) in a test: it tears every subsystem down whatever its count,
    // including the video reference `headless.sharedDevice` holds for the life
    // of the test binary — and the next harness test then finds SDL's video
    // gone ("SDL's video subsystem survives a harness closing" failed in the
    // full test:all at 7f3cef9, 2026-09-24).
    defer sdl3.quit(.{ .video = true });
    var pads = gamepad.Gamepads.init();
    defer pads.deinit();
    if (!pads.started) return error.SkipZigTest;
    // Tests never touch the person's machine: a real controller plugged in
    // (a DualSense on the Linux workstation, 2026-12-06: "expected 1, found 2"
    // below) would be opened — a DualSense's lights change when it is — and
    // read beside the virtual pad. SDL's device list is read without opening
    // anything, and the test stands aside when it is not empty.
    {
        const real = sdl3.gamepad.getGamepads() catch return error.SkipZigTest;
        defer sdl3.free(real);
        if (real.len != 0) return error.SkipZigTest;
    }

    const id = try sdl3.joystick.Id.initVirtual(void, .{
        .joystick_type = .gamepad,
        .num_axes = 6,
        .num_buttons = 15,
        .name = "zigame focus test pad",
    });
    defer id.deinitVirtual() catch {};
    pads.refresh();
    try std.testing.expectEqual(@as(usize, 1), pads.openCount());
    const joystick = try pads.open[0].pad.getJoystick();

    // At rest the way SDL assumes an XInput pad is (every axis 0, the
    // triggers fully out), then the stick held all the way down — with no
    // window yet, so SDL takes everything.
    for (0..4) |axis| try joystick.setVirtualAxis(axis, 0);
    try joystick.setVirtualAxis(4, std.math.minInt(i16));
    try joystick.setVirtualAxis(5, std.math.minInt(i16));
    sdl3.joystick.update();
    try joystick.setVirtualAxis(lefty_axis, std.math.maxInt(i16));
    sdl3.joystick.update();
    var held = input_map.HostInput{};
    pads.poll(&held, true);
    try expect(held.axis("lefty") > 0.99);

    // The game goes to the background: a window exists and none of ours has
    // the keyboard focus. Meanwhile the person lets go of that stick, pushes
    // the same stick right and holds A.
    const window = try sdl3.video.Window.init("zigame focus test", 64, 64, .{ .hidden = true });
    defer window.deinit();
    try expect(sdl3.keyboard.getFocus() == null);
    try joystick.setVirtualAxis(lefty_axis, xinput_rest_y);
    try joystick.setVirtualAxis(leftx_axis, std.math.maxInt(i16));
    try joystick.setVirtualButton(south_button, true);
    sdl3.joystick.update();

    // In the background the game reads no controller at all, like no keyboard.
    held.clear();
    pads.poll(&held, false);
    try std.testing.expectEqual(@as(usize, 0), held.axis_count);
    try std.testing.expectEqual(@as(usize, 0), held.count);

    // Back in front, the pad reads where it really is: down let go, right
    // pushed, A held. (SDL's own background filter kept the stick held DOWN:
    // it passes a return to centre, and -1 below a centre of 0 did not count
    // as one; and it never saw the push or the press at all.)
    held.clear();
    pads.poll(&held, true);
    try std.testing.expectEqual(@as(f32, 0), held.axis("lefty"));
    try expect(held.axis("leftx") > 0.99);
    try expect(held.contains("south"));
}

// ─── What is sent to a controller ──────────────────────────────────────────

/// SDL's own description of a virtual controller. The binding's callbacks are
/// `comptime` fields, which can only keep their null, so they are filled in
/// here.
const Description = @TypeOf((sdl3.joystick.VirtualJoystickDescription(void){}).toSdl());
extern fn SDL_AttachVirtualJoystick(description: *const Description) u32;

/// A controller that is not there, and what SDL told it.
const Virtual = struct {
    pads: gamepad.Gamepads,
    id: sdl3.joystick.Id,
    joystick: sdl3.joystick.Joystick,
    controllers: local_players.Controllers = .{},
    others: local_players.OtherPlayers = .{},
    /// The motors in the triggers, and how often they had a word.
    triggers: [2]u16 = @splat(0),
    trigger_calls: usize = 0,
    effect: [trigger_feel.packet_len]u8 = @splat(0),
    effects: usize = 0,
    light: ?[3]u8 = null,
    player: i32 = -1,
    feels_turning: bool = false,

    const left_trigger: usize = 4;
    const right_trigger: usize = 5;

    /// Skips the test when a real controller is plugged in: it would be opened
    /// and told all of this (the test above says why).
    fn plugIn(self: *Virtual, vendor: u16, product: u16) !void {
        sdl3.init(.{ .video = true }) catch return error.SkipZigTest;
        errdefer sdl3.quit(.{ .video = true });
        self.* = .{ .pads = gamepad.Gamepads.init(), .id = undefined, .joystick = undefined };
        errdefer self.pads.deinit();
        if (!self.pads.started) return error.SkipZigTest;
        {
            const real = sdl3.gamepad.getGamepads() catch return error.SkipZigTest;
            defer sdl3.free(real);
            if (real.len != 0) return error.SkipZigTest;
        }
        const gyroscope = [_]sdl3.joystick.VirtualJoystickSensorDescription{.{ .sensor_type = .gyroscope, .rate = 0 }};
        var description = (sdl3.joystick.VirtualJoystickDescription(void){
            .joystick_type = .gamepad,
            .vendor_id = vendor,
            .product_id = product,
            .num_axes = 6,
            .num_buttons = 15,
            .name = "zigame output test pad",
            .sensors = &gyroscope,
        }).toSdl();
        description.userdata = self;
        description.RumbleTriggers = onTriggers;
        description.SetLED = onLight;
        description.SendEffect = onEffect;
        description.SetSensorsEnabled = onSensors;
        description.SetPlayerIndex = onPlayer;
        const id = SDL_AttachVirtualJoystick(&description);
        if (id == 0) return error.NoVirtualController;
        self.id = .{ .value = id };
        errdefer self.id.deinitVirtual() catch {};
        self.pads.refresh();
        try expectEqual(@as(usize, 1), self.pads.openCount());
        self.joystick = try self.pads.open[0].pad.getJoystick();
        for (0..4) |axis| try self.joystick.setVirtualAxis(axis, 0);
        try self.pull(left_trigger, 0);
        try self.pull(right_trigger, 0);
        _ = self.poll(true);
    }

    fn unplug(self: *Virtual) void {
        self.id.deinitVirtual() catch {};
        self.pads.deinit();
        sdl3.quit(.{ .video = true });
    }

    /// Trigger `axis` pulled this far, 0 to 1.
    fn pull(self: *Virtual, axis: usize, far: f32) !void {
        try self.joystick.setVirtualAxis(axis, @intFromFloat(@round(far * std.math.maxInt(u16)) + std.math.minInt(i16)));
        sdl3.joystick.update();
    }

    /// A host's frame of every controller, which is player 1's here.
    fn poll(self: *Virtual, in_front: bool) input_map.HostInput {
        var held = input_map.HostInput{};
        self.others.clear();
        self.pads.pollPlayers(.{ .controllers = &self.controllers, .first = &held, .others = &self.others }, in_front);
        return held;
    }

    fn of(userdata: ?*anyopaque) *Virtual {
        return @ptrCast(@alignCast(userdata.?));
    }

    fn onTriggers(userdata: ?*anyopaque, left: u16, right: u16) callconv(.c) bool {
        of(userdata).triggers = .{ left, right };
        of(userdata).trigger_calls += 1;
        return true;
    }

    fn onLight(userdata: ?*anyopaque, red: u8, green: u8, blue: u8) callconv(.c) bool {
        of(userdata).light = .{ red, green, blue };
        return true;
    }

    fn onEffect(userdata: ?*anyopaque, data: ?*const anyopaque, size: c_int) callconv(.c) bool {
        const self = of(userdata);
        self.effects += 1;
        if (size != self.effect.len) return false;
        @memcpy(&self.effect, @as([*]const u8, @ptrCast(data.?))[0..self.effect.len]);
        return true;
    }

    fn onSensors(userdata: ?*anyopaque, enabled: bool) callconv(.c) bool {
        of(userdata).feels_turning = enabled;
        return true;
    }

    fn onPlayer(userdata: ?*anyopaque, index: c_int) callconv(.c) void {
        of(userdata).player = index;
    }
};

const sony: u16 = 0x054c;
const dual_sense: u16 = 0x0ce6;
const microsoft: u16 = 0x045e;
const series_pad: u16 = 0x0b12;

test "a DualSense is told how its triggers push back when that changes, and lets go while the window is in the background" {
    var virtual: Virtual = undefined;
    try virtual.plugIn(sony, dual_sense);
    defer virtual.unplug();
    try expect(virtual.pads.open[0].resists);
    try expectEqual(@as(usize, 0), virtual.effects);
    const gun = trigger_feel.Pair{ .right = .{ .kind = .weapon } };
    virtual.pads.feel(0, &gun);
    for (0..10) |_| _ = virtual.poll(true);
    try expectEqual(@as(usize, 1), virtual.effects);
    try expectEqual(trigger_feel.packet(&gun), virtual.effect);
    _ = virtual.poll(false);
    try expectEqual(@as(usize, 2), virtual.effects);
    try expectEqual(trigger_feel.packet(&.{}), virtual.effect);
    _ = virtual.poll(true);
    try expectEqual(trigger_feel.packet(&gun), virtual.effect);
    // The end of a game says so at once: nobody polls after it.
    virtual.pads.feel(0, &.{});
    try expectEqual(@as(usize, 4), virtual.effects);
    try expectEqual(trigger_feel.packet(&.{}), virtual.effect);
    // Its triggers hold back by themselves, and are not shaken as well.
    try expectEqual(@as(usize, 0), virtual.trigger_calls);
}

test "another controller's trigger kicks where the gun's wall gives way, and is then still" {
    var virtual: Virtual = undefined;
    try virtual.plugIn(microsoft, series_pad);
    defer virtual.unplug();
    try expect(!virtual.pads.open[0].resists);
    virtual.pads.feel(0, &.{ .right = .{ .kind = .weapon, .to = 0.6, .strength = 1 } });
    try virtual.pull(Virtual.right_trigger, 0.4);
    _ = virtual.poll(true);
    try expectEqual(@as(usize, 0), virtual.trigger_calls);
    try virtual.pull(Virtual.right_trigger, 0.8);
    _ = virtual.poll(true);
    try expectEqual([2]u16{ 0, std.math.maxInt(u16) }, virtual.triggers);
    for (0..10) |_| _ = virtual.poll(true);
    try expectEqual([2]u16{ 0, 0 }, virtual.triggers);
    try expectEqual(@as(usize, 0), virtual.effects);
    const calls = virtual.trigger_calls;
    for (0..10) |_| _ = virtual.poll(true);
    try expectEqual(calls, virtual.trigger_calls);
}

test "a controller is given a colour, whose it is and its own light back, and says how it turns while it is asked" {
    var virtual: Virtual = undefined;
    try virtual.plugIn(sony, dual_sense);
    defer virtual.unplug();
    const before = virtual.light;
    virtual.pads.light(0, null);
    try expectEqual(before, virtual.light);
    virtual.pads.light(0, .{ 0xff, 0x33, 0x00 });
    try expectEqual([3]u8{ 0xff, 0x33, 0x00 }, virtual.light.?);
    virtual.pads.light(0, null);
    try expect(!std.meta.eql(virtual.light.?, .{ 0xff, 0x33, 0x00 }));
    virtual.pads.setPlayer(0, 3);
    try expectEqual(@as(i32, 2), virtual.player);

    // Turned to the right at 90 degrees a second, which is half of `gyrox`.
    const turning = [3]f32{ 0, -std.math.pi / 2.0, 0 };
    try expect(!virtual.feels_turning);
    try expectEqual(@as(f32, 0), virtual.poll(true).axis("gyrox"));
    virtual.pads.setMotion(0, true);
    try expect(virtual.feels_turning);
    try virtual.joystick.sendVirtualSensorData(.gyroscope, 0, &turning);
    sdl3.joystick.update();
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), virtual.poll(true).axis("gyrox"), 1e-3);
    try expectEqual(@as(f32, 0), virtual.poll(true).axis("gyroy"));
    // Not in the background, and not when nobody looks with it.
    try expectEqual(@as(f32, 0), virtual.poll(false).axis("gyrox"));
    virtual.pads.setMotion(0, false);
    try expect(!virtual.feels_turning);
    try expectEqual(@as(f32, 0), virtual.poll(true).axis("gyrox"));
}
