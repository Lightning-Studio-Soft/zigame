//! **The status strip's frame rate, steady enough to read.**
//! (A trial change for CI timing; this pull request is closed unmerged.)
//!
//! The strip used to print the host's frame time every frame, and a number
//! that changes sixty times a second cannot be read. This keeps the frames of
//! the last second or so, in two half-second halves, and publishes their
//! average each time a half closes: fps is frames over elapsed time, ms the
//! mean frame time. So the text changes at most twice a second, and what it
//! says is the mean of the window, not one frame's accident. The perf
//! overlay (F3) keeps the per-frame detail.
//!
//! Fed with each frame's real interval (`Context.dt`), once per frame (the
//! settle pass), and with no clock of its own, so a test can feed it any
//! sequence.

const std = @import("std");

/// How much frame time one half of the window holds, in seconds: the text
/// changes at most once per half.
pub const half_window: f64 = 0.5;

pub const Readout = struct {
    /// The half being filled.
    frames: u32 = 0,
    seconds: f64 = 0,
    /// The half before it.
    last_frames: u32 = 0,
    last_seconds: f64 = 0,
    /// What the strip shows. Null until the first frame.
    fps: ?f32 = null,
    ms: f32 = 0,

    /// One frame of `dt` seconds. `first_fps` / `first_ms` are what to show
    /// until the first half closes (the host's own smoothed figures), so the
    /// strip never starts blank and is not rewritten in between.
    pub fn add(self: *Readout, dt: f32, first_fps: f32, first_ms: f32) void {
        if (self.fps == null) {
            self.fps = if (std.math.isFinite(first_fps)) first_fps else 0;
            self.ms = if (std.math.isFinite(first_ms)) first_ms else 0;
        }
        if (!std.math.isFinite(dt) or !(dt > 0)) return;
        self.frames += 1;
        self.seconds += dt;
        if (self.seconds < half_window) return;
        const frames: f64 = @floatFromInt(self.frames + self.last_frames);
        const seconds = self.seconds + self.last_seconds;
        self.fps = @floatCast(frames / seconds);
        self.ms = @floatCast(seconds * 1000 / frames);
        self.last_frames = self.frames;
        self.last_seconds = self.seconds;
        self.frames = 0;
        self.seconds = 0;
    }

    /// The text, in a fixed number of places: three of fps and four of ms.
    /// The strip draws it `unpadded`, in room for the `widest`.
    pub fn text(self: *const Readout, buffer: []u8) []const u8 {
        const fps = self.fps orelse return "";
        const whole: u32 = @intFromFloat(@round(std.math.clamp(fps, 0, 999)));
        // A frame of 100 ms or more loses its decimal, not its size.
        if (self.ms >= 99.95) {
            const ms: u32 = @intFromFloat(@round(std.math.clamp(self.ms, 0, 9999)));
            return std.fmt.bufPrint(buffer, "{d:>3} fps · {d:>4} ms", .{ whole, ms }) catch "";
        }
        return std.fmt.bufPrint(buffer, "{d:>3} fps · {d:>4.1} ms", .{ whole, @max(0, self.ms) }) catch "";
    }

    /// The fps alone, in the same places (the strip drops its ms while
    /// the perf line, which has its own, is up).
    pub fn fpsText(self: *const Readout, buffer: []u8) []const u8 {
        const fps = self.fps orelse return "";
        const whole: u32 = @intFromFloat(@round(std.math.clamp(fps, 0, 999)));
        return std.fmt.bufPrint(buffer, "{d:>3} fps", .{whole}) catch "";
    }
};

/// The widest text the readout shows, which the strip keeps room for so the
/// words after the readout never move.
pub fn widest(with_ms: bool) []const u8 {
    return if (with_ms) "000 fps · 00.0 ms" else "000 fps";
}

/// The readout without its padding, as a proportional face draws it: no
/// leading space, one space between words.
pub fn unpadded(padded: []const u8, buffer: []u8) []const u8 {
    var length: usize = 0;
    var space = true;
    for (padded) |byte| {
        if (byte == ' ') {
            if (space) continue;
            space = true;
        } else space = false;
        if (length == buffer.len) break;
        buffer[length] = byte;
        length += 1;
    }
    return std.mem.trimEnd(u8, buffer[0..length], " ");
}

test "the unpadded readout has single spaces and none in front" {
    var buffer: [32]u8 = undefined;
    try std.testing.expectEqualStrings("8 fps · 8.0 ms", unpadded("  8 fps ·  8.0 ms", &buffer));
    try std.testing.expectEqualStrings("120 fps", unpadded("120 fps", &buffer));
}

test "a jittery frame time reads as its mean, and the text changes at most twice a second" {
    var readout: Readout = .{};
    var buffer: [32]u8 = undefined;
    var last: [32]u8 = undefined;
    var last_len: usize = 0;
    var changes: usize = 0;
    var elapsed: f64 = 0;
    // 8 ms and 32 ms frames, alternating: 125 and 31 fps by the frame, 50 on
    // average, for three seconds.
    var index: usize = 0;
    while (elapsed < 3) : (index += 1) {
        const dt: f32 = if (index % 2 == 0) 0.008 else 0.032;
        readout.add(dt, 1 / dt, dt * 1000);
        elapsed += dt;
        const shown = readout.text(&buffer);
        if (!std.mem.eql(u8, shown, last[0..last_len])) {
            changes += 1;
            @memcpy(last[0..shown.len], shown);
            last_len = shown.len;
        }
    }
    // The first frame's text, then one change per closed half at most.
    try std.testing.expect(changes <= 1 + 6);
    try std.testing.expectEqualStrings(" 50 fps · 20.0 ms", last[0..last_len]);
}

test "the text keeps one width whatever the numbers" {
    var buffer: [32]u8 = undefined;
    const slow: Readout = .{ .fps = 7, .ms = 142.9 };
    const fast: Readout = .{ .fps = 144, .ms = 6.9 };
    try std.testing.expectEqual(slow.text(&buffer).len, (Readout{ .fps = 60, .ms = 16.7 }).text(&buffer).len);
    try std.testing.expectEqual(fast.text(&buffer).len, (Readout{ .fps = 60, .ms = 16.7 }).text(&buffer).len);
}
