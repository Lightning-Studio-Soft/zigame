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

/// Who made a controller, as the page tells it (`zigame_web_gamepad_about`):
/// a prompt draws its buttons as they are printed on it.
pub const Maker = enum(u32) {
    unknown = 0,
    xbox = 1,
    playstation = 2,
    nintendo = 3,
    deck = 4,

    /// What it is called before its number (`button_names.familyOfName` reads
    /// the maker back out of it).
    fn called(self: Maker) []const u8 {
        return switch (self) {
            .unknown => "Controller",
            .xbox => "Xbox Controller",
            .playstation => "PlayStation Controller",
            .nintendo => "Nintendo Controller",
            .deck => "Steam Deck Controller",
        };
    }
};

/// What the page knows of a controller beside what is held on it.
pub const About = struct {
    maker: Maker = .unknown,
    /// Motors the browser can reach: those in the hands, those in the triggers.
    hands: bool = false,
    triggers: bool = false,

    /// From the page's two numbers; one it does not know yet is nothing.
    pub fn of(maker: u32, motors: u32) About {
        return .{
            .maker = std.enums.fromInt(Maker, maker) orelse .unknown,
            .hands = motors & 1 != 0,
            .triggers = motors & 2 != 0,
        };
    }
};

/// A rumble on its way to the page, which reads it as five numbers: each
/// motor's strength 0 to 1, and for how long.
pub const Rumble = extern struct {
    low: f32 = 0,
    high: f32 = 0,
    left: f32 = 0,
    right: f32 = 0,
    seconds: f32 = 0,
};

/// **The page's controllers**: what each reports, what it is, and what the
/// game has asked of its motors since the page last looked.
pub const Desk = struct {
    reports: Reports = @splat(null),
    /// The controllers that are plugged in: those reported for this frame,
    /// until the next begins.
    plugged: [max_pads]bool = @splat(false),
    about: [max_pads]About = @splat(.{}),
    rumbles: [max_pads]?Rumble = @splat(null),

    /// A frame begins with what was reported for it.
    pub fn begin(self: *Desk) void {
        for (&self.plugged, self.reports[0..max_pads]) |*plugged, now| plugged.* = now != null;
    }

    /// Its input has been used: every pad has to be reported again.
    pub fn end(self: *Desk) void {
        self.reports = @splat(null);
    }

    /// Pad `pad`'s state for this frame.
    pub fn report(self: *Desk, pad: usize, now: Report) void {
        if (pad >= self.reports.len) return;
        self.reports[pad] = now;
        if (pad < max_pads) self.reports[pad].?.maker = self.about[pad].maker;
    }

    /// The rumble asked of pad `pad` since the last look, once.
    pub fn takeRumble(self: *Desk, pad: usize) ?Rumble {
        if (pad >= max_pads) return null;
        defer self.rumbles[pad] = null;
        return self.rumbles[pad];
    }
};

/// **The page's controllers as the session knows them**
/// (`runtime/local_players.zig`): which are plugged in, and their motors. The
/// Gamepad API gives one that comes back its own index again, so the index is
/// who it is.
pub fn device(desk: *Desk) haptics.Device {
    return .{ .ctx = desk, .vtable = &.{ .count = deviceCount, .name = deviceName, .rumble = deviceRumble, .id = deviceId } };
}

fn deskOf(ctx: *anyopaque) *Desk {
    return @ptrCast(@alignCast(ctx));
}

/// The handle `device` knows pad `pad` by.
pub fn handleOf(pad: usize) u64 {
    return pad + 1;
}

/// The page's pad that is the `index`th connected one.
fn padAt(ctx: *anyopaque, index: usize) ?usize {
    var seen: usize = 0;
    for (deskOf(ctx).plugged, 0..) |plugged, pad| {
        if (!plugged) continue;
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
    return std.fmt.bufPrint(buffer, "{s} {d}", .{ deskOf(ctx).about[pad].maker.called(), pad + 1 }) catch buffer[0..0];
}

fn deviceRumble(ctx: *anyopaque, index: usize, motors: haptics.Motors) bool {
    const desk = deskOf(ctx);
    const pad = padAt(ctx, index) orelse return false;
    if (!desk.about[pad].hands and !desk.about[pad].triggers) return false;
    desk.rumbles[pad] = .{
        .low = strengthOf(motors.low),
        .high = strengthOf(motors.high),
        .left = strengthOf(motors.left),
        .right = strengthOf(motors.right),
        .seconds = @as(f32, @floatFromInt(motors.duration_ms)) / 1000,
    };
    return true;
}

fn strengthOf(motor: u16) f32 {
    return @as(f32, @floatFromInt(motor)) / std.math.maxInt(u16);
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
/// Index 16 is the "home" button (`guide`). A browser has one more after them
/// for the button only some makers have (`extraButton`); paddles reach no page.
pub const standard_buttons = [17]?[]const u8{
    "south",        "east",          "west",      "north",
    "leftshoulder", "rightshoulder", null,        null,
    "back",         "start",         "leftstick", "rightstick",
    "dpup",         "dpdown",        "dpleft",    "dpright",
    "guide",
};

/// What index 17 is: the touchpad pressed in on a PlayStation controller, the
/// share or capture button on the others'.
fn extraButton(maker: Maker) []const u8 {
    return if (maker == .playstation) "touchpad" else "misc1";
}
const extra_bit: u32 = 1 << standard_buttons.len;

/// One pad's state for this frame, as the page reported it.
pub const Report = struct {
    /// Bit `i` set: Standard Gamepad button `i` is pressed.
    buttons: u32 = 0,
    /// Who made it: what the button after the standard ones is.
    maker: Maker = .unknown,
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
        if (self.buttons & extra_bit != 0) out.add(extraButton(self.maker));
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
