//! **A bot's hands**: a seeded random walk over a project's input map, one
//! `InputFrame` a tick. `net simulate`'s peers press with it, and so does a
//! headless bot client (`zigame net join <dir> <address> --headless --bot`),
//! so one machine can fill a dedicated server with players. The same seed
//! and map give the same frames, tick for tick.
const std = @import("std");
const action_map = @import("../runtime/action_map.zig");
const input_frame = @import("input_frame.zig");

const InputFrame = input_frame.InputFrame;

/// How often a bot changes what it holds: the chance, a tick, that it flips
/// one button or moves one axis. A few changes a second, like a person.
pub const default_rate: f32 = 0.1;

pub const Walk = struct {
    prng: std.Random.Xoshiro256,
    rate: f32,
    frame: InputFrame = .{},

    pub fn init(seed: u64, rate: f32) Walk {
        return .{ .prng = std.Random.Xoshiro256.init(seed), .rate = rate };
    }

    /// The next tick's frame: what it held last tick, with now and then one
    /// game action flipped (a button) or moved (an axis). A frame of one
    /// page; `step` walks one of any size.
    pub fn next(self: *Walk, map: *const action_map.ActionMap) InputFrame {
        self.step(map, (&self.frame)[0..1]);
        return self.frame;
    }

    /// **`next` over a frame the caller keeps**, as many pages as the map
    /// needs (`input_frame.Shape`): the same draws, so one seed walks the
    /// same frames whatever their size.
    pub fn step(self: *Walk, map: *const action_map.ActionMap, frame: []InputFrame) void {
        const random = self.prng.random();
        if (random.float(f32) < self.rate) {
            // A game action: never the menu's own, so a pause screen (if the
            // project has one) never freezes the world under the bot.
            var count: usize = 0;
            for (map.slice()) |*action| count += @intFromBool(playable(action));
            if (count > 0) {
                // The n-th playable action, counted again rather than listed:
                // a map holds as many as it likes.
                var left = random.intRangeLessThan(usize, 0, count);
                const pick = for (map.slice()) |*action| {
                    if (!playable(action)) continue;
                    if (left == 0) break action;
                    left -= 1;
                } else unreachable;
                switch (pick.kind) {
                    .digital => {
                        const index = input_frame.buttonIndexOf(map, pick.getName()) orelse return;
                        input_frame.toggleButton(frame, index);
                    },
                    .axis => {
                        const value: f32 = if (random.float(f32) < 0.3) 0 else random.float(f32) * 2 - 1;
                        input_frame.setAxisIn(frame, map, pick.getName(), value);
                    },
                }
            }
        }
    }
};

/// An action the bot may press: never the menu's own or pause.
fn playable(action: *const action_map.Action) bool {
    const name = action.getName();
    return name.len > 0 and !std.mem.startsWith(u8, name, "ui_") and !std.ascii.eqlIgnoreCase(name, "pause");
}

test {
    _ = @import("bot_tests.zig");
}
