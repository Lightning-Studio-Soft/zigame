//! **What the processor makes for a picture beside drawing its models**
//! (docs/TESTING.md → "Why is it slow?"): the waves of the water point by
//! point, every particle turned to the camera, the pose of each animated
//! model. Any of these can take longer than all the models together, and each
//! is somebody's.
//!
//! The renderer times them while it makes the picture (`WorldRenderer.work`)
//! for the host that gave it a clock. For the others, and for what the scene
//! has none of, no clock is read.
const std = @import("std");
const bench = @import("bench.zig");
const parts = @import("parts.zig");

pub const Times = std.EnumArray(parts.Kind, u64);

pub const PictureWork = struct {
    /// Null: nobody asks.
    clock: ?bench.Clock = null,
    times: Times = .initFill(0),

    /// Null: there is nothing to time.
    pub fn begin(self: *const PictureWork, there_is_any: bool) ?i96 {
        const clock = self.clock orelse return null;
        return if (there_is_any) clock.now() else null;
    }

    pub fn end(self: *PictureWork, kind: parts.Kind, began: ?i96) void {
        const from = began orelse return;
        const clock = self.clock orelse return;
        self.times.getPtr(kind).* += @intCast(@max(clock.now() - from, 0));
    }

    pub const Whole = struct { clock: ?bench.Clock, began: ?i96 };

    /// The same for what draws pictures of its own (a `ReflectionProbe`): what
    /// is made for those is a part of it, and not told by itself.
    pub fn beginWhole(self: *PictureWork, there_is_any: bool) Whole {
        const whole = Whole{ .clock = self.clock, .began = self.begin(there_is_any) };
        self.clock = null;
        return whole;
    }

    pub fn endWhole(self: *PictureWork, kind: parts.Kind, whole: Whole) void {
        self.clock = whole.clock;
        self.end(kind, whole.began);
    }
};

test {
    _ = @import("picture_work_tests.zig");
}
