//! **When a lane's worker draws its picture**.
//! A playing game is drawn at the view's
//! rate. A stopped one nobody touches gives the same pixels every time, and
//! four open lanes drawing them over and over took the GPU from the editor
//! and the copy being played. So once `still_after` pictures in a row came
//! out the same, the worker draws again only when something may have changed
//! (`moved`: a call ran, an edit, the world's revision, a new camera), and
//! otherwise every `still_every_ms`, which also shows whatever nothing
//! announced and keeps the view from calling its picture stale.
//!
//! Pure: milliseconds in, a yes or no out. `worker.zig` owns the clock and
//! the renderer.
const std = @import("std");

/// Equal pictures in a row after which a stopped game counts as still.
pub const still_after: u32 = 3;
/// A still picture is drawn this often. Under half the age at which a view
/// says its picture is old (`editor/lane_views_grid.zig` `isStale`: a second).
pub const still_every_ms: u32 = 400;

pub const Pace = struct {
    /// The view's rate, from its `picture` line.
    interval_ms: u32,
    /// When the last picture was begun, so the time it took counts.
    drawn_at_ms: ?i64 = null,
    /// The last picture's pixels, hashed.
    pixels: u64 = 0,
    /// How many pictures in a row have been those pixels, the first not counted.
    still: u32 = 0,
    /// Bytes read to tell one picture from the next.
    hashed_bytes: u64 = 0,

    /// Something may look different now.
    pub fn moved(self: *Pace) void {
        self.still = 0;
    }

    /// Milliseconds until the next picture is due; 0 is now.
    pub fn wait(self: *const Pace, now_ms: i64) u32 {
        const drawn_at = self.drawn_at_ms orelse return 0;
        const every = if (self.still >= still_after) @max(self.interval_ms, still_every_ms) else self.interval_ms;
        return @intCast(std.math.clamp(drawn_at + every - now_ms, 0, every));
    }

    /// A picture begun at `began_ms` came out as `pixels`. A playing game is
    /// never still, its next frame is wanted whatever this one shows, so its
    /// pixels are not even read.
    pub fn drew(self: *Pace, began_ms: i64, pixels: []const u8, playing: bool) void {
        const seen = self.drawn_at_ms != null;
        self.drawn_at_ms = began_ms;
        if (playing) {
            self.still = 0;
            self.pixels = 0;
            return;
        }
        // ⚠ Not std's XxHash3: 13 ms for a 1280 x 720 picture, where this is 0.1.
        const hash = std.hash.Wyhash.hash(0, pixels);
        self.hashed_bytes += pixels.len;
        self.still = if (seen and hash == self.pixels) self.still +| 1 else 0;
        self.pixels = hash;
    }
};

test {
    _ = @import("picture_pace_tests.zig");
}
