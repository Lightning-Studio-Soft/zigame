//! **"Press a key"**: what a controls page waits for once a player picks an
//! input to change (docs/CONTROLS.md → "The controls page"): the next key,
//! mouse button, controller button, trigger or stick, and nothing that was
//! down already.
//!
//! - A key held with Ctrl, Shift or Alt is both (`Left Ctrl+S`). One of those
//!   alone is itself, when it is let go.
//! - A stick or a trigger counts once it has rested since the wait began: the
//!   stick that walked to the button is not the answer.
//! - Esc, the controller's Start and a tap on the glass give up, and so does
//!   waiting `patience` frames, so nobody is ever caught in it.
//!
//! Pure: one player's snapshot in, one answer out, a call a stepped frame.
const std = @import("std");
const input = @import("../scripting/input.zig");
const action_map = @import("action_map.zig");
const action_shape = @import("action_shape.zig");
const last_device = @import("last_device.zig");
const player_settings = @import("player_settings.zig");

const Binding = action_map.Binding;
const Device = player_settings.Device;
const InputSnapshot = input.InputSnapshot;
const KeyState = input.KeyState;

/// How many frames it waits before it gives up: ten seconds at 60 a second.
pub const patience: u16 = 600;
/// A stick or trigger counts from here, and rests below `at_rest`.
const pushed: f32 = 0.6;
const at_rest: f32 = 0.35;

/// The raw axes a player can choose, the wheel on the keyboard's side.
const pad_axes = [_][]const u8{ "leftx", "lefty", "rightx", "righty", "lefttrigger", "righttrigger" };
const wheel = "MouseWheel";

/// Keys that wait for another one with them.
const modifiers = [_][]const u8{ "Left Ctrl", "Right Ctrl", "Left Shift", "Right Shift", "Left Alt", "Right Alt" };

pub const Answer = union(enum) {
    waiting,
    heard: Binding,
    /// The player gave up, or nothing came.
    cancelled,
};

/// One wait.
pub const Listen = struct {
    device: Device,
    /// Stepped frames so far.
    waited: u16 = 0,
    /// The axes that have rested since it began, a bit each of `pad_axes`.
    rested: u8 = 0,
    /// The modifier that is down with nothing beside it yet.
    modifier: ?Binding = null,

    /// Seconds it goes on waiting, for the page to say.
    pub fn secondsLeft(self: *const Listen) u8 {
        return @intCast((patience - @min(self.waited, patience) + 59) / 60);
    }

    /// One stepped frame of `snapshot`, the player's own.
    pub fn step(self: *Listen, snapshot: *const InputSnapshot) Answer {
        self.waited +|= 1;
        if (self.waited > patience) return .cancelled;
        // A finger presses no key: what it sends is the button drawn under it.
        // The tap that began the wait is let go of first, the next one ends it.
        if (snapshot.isDown(last_device.touch_key)) return if (snapshot.pressed(last_device.touch_key)) .cancelled else .waiting;
        for ([_][]const KeyState{ snapshot.keys[0..snapshot.key_count], snapshot.more.keys[0..snapshot.more_keys] }) |table| {
            for (table) |*key| {
                if (!key.down or key.was_down) continue;
                switch (self.press(snapshot, key.slice())) {
                    .waiting => {},
                    else => |answer| return answer,
                }
            }
        }
        if (self.modifier) |alone| if (!snapshot.isDown(alone.getName())) {
            self.modifier = null;
            return .{ .heard = alone };
        };
        return self.axes(snapshot);
    }

    fn press(self: *Listen, snapshot: *const InputSnapshot, name: []const u8) Answer {
        if (std.ascii.eqlIgnoreCase(name, "Escape") or std.ascii.eqlIgnoreCase(name, "start")) return .cancelled;

        // The stick itself was heard as it went down.
        if (isAlias(snapshot, name) or action_shape.heldStick(name) != null) return .waiting;
        const button = action_map.isKnownButton(name);
        if (button != (self.device == .pad)) return .waiting;
        if (button) return heardAs(.button, name, 1);
        if (isModifier(name)) {
            // The second modifier of two is the key: Ctrl held, then Shift.
            if (self.modifier == null) self.modifier = Binding.init(.key, name, 1);
            return .waiting;
        }
        const source: action_map.Source = if (action_map.isKnownMouse(name)) .mouse else .key;
        const with = self.modifier orelse return heardAs(source, name, 1);
        var buffer: [action_map.max_binding_len]u8 = undefined;
        const both = std.fmt.bufPrint(&buffer, "{s}+{s}", .{ with.getName(), name }) catch return heardAs(source, name, 1);
        return heardAs(source, both, 1);
    }

    fn axes(self: *Listen, snapshot: *const InputSnapshot) Answer {
        if (self.device == .keyboard) {
            const turned = snapshot.axis(wheel);
            return if (@abs(turned) < pushed) .waiting else heardAs(.axis, wheel, if (turned < 0) -1 else 1);
        }
        var furthest: ?usize = null;
        for (pad_axes, 0..) |name, index| {
            const bit = @as(u8, 1) << @intCast(index);
            const value = @abs(snapshot.axis(name));
            if (value < at_rest) self.rested |= bit;
            if (value < pushed or self.rested & bit == 0) continue;
            // A stick pushed almost up also reads a little sideways.
            if (furthest == null or value > @abs(snapshot.axis(pad_axes[furthest.?]))) furthest = index;
        }
        const index = furthest orelse return .waiting;
        return heardAs(.axis, pad_axes[index], if (snapshot.axis(pad_axes[index]) < 0) -1 else 1);
    }
};

fn heardAs(source: action_map.Source, name: []const u8, sign: i8) Answer {
    return .{ .heard = Binding.init(source, name, sign) orelse return .waiting };
}

fn isModifier(name: []const u8) bool {
    for (modifiers) |modifier| if (std.ascii.eqlIgnoreCase(modifier, name)) return true;
    return false;
}

/// Whether `name` is only the other spelling of a key whose name has a space
/// (`LeftShift` beside `Left Shift`, `input_map.KeyFeed`).
fn isAlias(snapshot: *const InputSnapshot, name: []const u8) bool {
    if (std.mem.indexOfScalar(u8, name, ' ') != null) return false;
    for ([_][]const KeyState{ snapshot.keys[0..snapshot.key_count], snapshot.more.keys[0..snapshot.more_keys] }) |table| {
        for (table) |*key| if (sameWithoutSpaces(key.slice(), name)) return true;
    }
    return false;
}

fn sameWithoutSpaces(spaced: []const u8, bare: []const u8) bool {
    if (spaced.len <= bare.len) return false;
    var index: usize = 0;
    for (spaced) |byte| {
        if (byte == ' ') continue;
        if (index == bare.len or bare[index] != byte) return false;
        index += 1;
    }
    return index == bare.len;
}

test {
    _ = @import("control_listen_tests.zig");
}
