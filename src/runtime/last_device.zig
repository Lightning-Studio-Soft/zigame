//! **What a player touched last**: the keyboard and the mouse, a controller, or
//! the glass (docs/CONTROLS.md → "Button prompts"). A prompt shows that
//! device's buttons, and changes the moment they pick up another one.
//!
//! Only a press counts, a stick pushed past half, and the mouse once it has
//! really moved: a controller lying on the desk reports a little of everything,
//! and a mouse on that desk moves when somebody sits down.
//!
//! Pure, and the same in a recording: the raw input it reads is in there too,
//! a finger as well (`touch_key`).
const std = @import("std");
const input = @import("../scripting/input.zig");
const action_map = @import("action_map.zig");
const action_shape = @import("action_shape.zig");

const InputSnapshot = input.InputSnapshot;

/// How far a stick or a trigger has to be pushed.
const pushed: f32 = 0.5;
/// How far the pointer has to go, in pixels, before the mouse is in use.
const moved: f32 = 24;

const pad_axes = [_][]const u8{ "leftx", "lefty", "rightx", "righty", "lefttrigger", "righttrigger" };

/// **A finger on the glass**, among the keys a host reports: held while one is
/// on the game's picture or on a button drawn over it. What it presses comes as
/// a controller's button or as the mouse's, and this says whose it is.
pub const touch_key = "Touch";

pub const Kind = enum {
    /// Nothing was touched yet.
    none,
    /// The keyboard and the mouse.
    keyboard,
    pad,
    touch,
};

pub const LastDevice = struct {
    kind: Kind = .none,
    /// Where the pointer was when something was last pressed.
    from: ?[2]f32 = null,

    /// One stepped frame of the player's own snapshot. Answers whether the
    /// device changed.
    pub fn step(self: *LastDevice, snapshot: *const InputSnapshot) bool {
        const before = self.kind;
        self.look(snapshot);
        return self.kind != before;
    }

    fn look(self: *LastDevice, snapshot: *const InputSnapshot) void {
        if (snapshot.isDown(touch_key)) return self.is(.touch);
        for ([_][]const input.KeyState{ snapshot.keys[0..snapshot.key_count], snapshot.more.keys[0..snapshot.more_keys] }) |table| {
            for (table) |*key| {
                if (!key.down or key.was_down) continue;
                const of_pad = action_map.isKnownButton(key.slice()) or action_shape.heldStick(key.slice()) != null;
                self.is(if (of_pad) .pad else .keyboard);
            }
        }
        if (self.kind != .pad) {
            for (pad_axes) |name| if (@abs(snapshot.axis(name)) > pushed) return self.is(.pad);
        }
        if (self.kind != .pad and self.kind != .touch) return;
        const at: [2]f32 = .{ snapshot.axis("MouseX"), snapshot.axis("MouseY") };
        const from = self.from orelse {
            self.from = at;
            return;
        };
        if (@abs(at[0] - from[0]) + @abs(at[1] - from[1]) > moved) self.is(.keyboard);
    }

    fn is(self: *LastDevice, kind: Kind) void {
        self.kind = kind;
        self.from = null;
    }
};

test {
    _ = @import("last_device_tests.zig");
}
