//! Controllers and the window's focus, against SDL itself: a virtual joystick
//! stands in for the pad and a hidden window for a game that is in the
//! background, so what is checked is SDL's own cached state as `Gamepads`
//! reads it — not a fake of it.
const std = @import("std");
const sdl3 = @import("sdl3");
const gamepad = @import("gamepad.zig");
const input_map = @import("../runtime/input_map.zig");

const expect = std.testing.expect;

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
