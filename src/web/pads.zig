//! **A browser gamepad, in the engine's names** (docs/WEB.md -> "The
//! ABI"). The page reads `navigator.getGamepads()` once per animation frame
//! and reports each connected pad with `zigame_web_gamepad`: its buttons as a
//! bit mask in the W3C **Standard Gamepad** order, and its six analogue values.
//! This file turns one such report into what `platform/gamepad.zig` reports
//! for an SDL controller — the same button names (`south`, `dpright`,
//! `start`), the same axes (`leftx` … `righttrigger`), the same noise floor —
//! so a project's input map cannot tell a browser pad from a native one.
const std = @import("std");
const input_map = @import("../runtime/input_map.zig");
const haptics = @import("../runtime/haptics.zig");

/// Pads a page may report at once (`pad` is `0 .. max_pads - 1`); the Gamepad
/// API's own limit is four in every browser that ships it.
pub const max_pads: u32 = 4;

/// The page's touch controls report as this pad. They are the keyboard of a
/// phone: player 1's, whoever the controllers are (docs/WEB.md -> "Touch").
pub const touch_pad: u32 = max_pads;

/// Every pad as the page reported it this frame, the touch controls last.
pub const Reports = [max_pads + 1]?Report;

/// **The page's controllers as the session knows them**
/// (`runtime/local_players.zig`): which are plugged in. The Gamepad API gives
/// one that comes back its own index again, so the index is who it is. Nothing
/// rumbles: a page has no motors to reach.
pub fn device(reports: *Reports) haptics.Device {
    return .{ .ctx = reports, .vtable = &.{ .count = deviceCount, .name = deviceName, .rumble = deviceRumble, .id = deviceId } };
}

/// The handle `device` knows pad `pad` by.
pub fn handleOf(pad: usize) u64 {
    return pad + 1;
}

/// The page's pad that is the `index`th connected one.
fn padAt(ctx: *anyopaque, index: usize) ?usize {
    const reports: *const Reports = @ptrCast(@alignCast(ctx));
    var seen: usize = 0;
    for (reports[0..max_pads], 0..) |report, pad| {
        if (report == null) continue;
        if (seen == index) return pad;
        seen += 1;
    }
    return null;
}

fn deviceCount(ctx: *anyopaque) usize {
    var count: usize = 0;
    while (padAt(ctx, count) != null) count += 1;
    return count;
}

fn deviceName(ctx: *anyopaque, index: usize, buffer: []u8) []const u8 {
    const pad = padAt(ctx, index) orelse return buffer[0..0];
    return std.fmt.bufPrint(buffer, "Controller {d}", .{pad + 1}) catch buffer[0..0];
}

fn deviceRumble(_: *anyopaque, _: usize, _: haptics.Motors) bool {
    return false;
}

fn deviceId(ctx: *anyopaque, index: usize) haptics.DeviceId {
    const pad = padAt(ctx, index) orelse return .{};
    return .{ .handle = handleOf(pad), .key = handleOf(pad) };
}

/// Below this a stick reads as nothing, as on a native controller
/// (`platform/gamepad.zig` -> `noise_floor`).
pub const noise_floor: f32 = 0.02;

/// The engine's name for each Standard Gamepad button index, or null for the
/// two triggers (indices 6 and 7), which the engine reads as axes instead.
/// Index 16 is the "home" button (`guide`).
pub const standard_buttons = [17]?[]const u8{
    "south",        "east",          "west",      "north",
    "leftshoulder", "rightshoulder", null,        null,
    "back",         "start",         "leftstick", "rightstick",
    "dpup",         "dpdown",        "dpleft",    "dpright",
    "guide",
};

/// One pad's state for this frame, as the page reported it.
pub const Report = struct {
    /// Bit `i` set: Standard Gamepad button `i` is pressed.
    buttons: u32 = 0,
    left_x: f32 = 0,
    /// Down is positive, as in the Gamepad API and in SDL.
    left_y: f32 = 0,
    right_x: f32 = 0,
    right_y: f32 = 0,
    /// `0 … 1`: the Standard Gamepad's `buttons[6].value`.
    left_trigger: f32 = 0,
    /// `0 … 1`: `buttons[7].value`.
    right_trigger: f32 = 0,

    /// Add this pad's buttons to the held set and its axes to the axis set.
    /// Two pads on one axis: the larger magnitude wins (`HostInput.setAxis`),
    /// as two SDL controllers do. A NaN from a broken driver reads as 0.
    pub fn collect(self: Report, out: *input_map.HostInput) void {
        for (standard_buttons, 0..) |name, index| {
            const bit = @as(u32, 1) << @intCast(index);
            if (self.buttons & bit == 0) continue;
            if (name) |button| out.add(button);
        }
        const axes = [_]struct { []const u8, f32 }{
            .{ "leftx", self.left_x },
            .{ "lefty", self.left_y },
            .{ "rightx", self.right_x },
            .{ "righty", self.right_y },
            .{ "lefttrigger", self.left_trigger },
            .{ "righttrigger", self.right_trigger },
        };
        for (axes) |axis| {
            const value = clean(axis[1]);
            if (@abs(value) < noise_floor) continue;
            out.setAxis(axis[0], value);
        }
    }
};

/// Finite and within `-1 … 1`; anything else (NaN, a driver's 1.0000001) is
/// brought back, so no stick can put a non-finite value into the world.
fn clean(value: f32) f32 {
    if (!std.math.isFinite(value)) return 0;
    return std.math.clamp(value, -1, 1);
}

test {
    _ = @import("pads_tests.zig");
}
