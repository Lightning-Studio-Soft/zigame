//! **What the log has been told already.** A mistake in a row or a file comes
//! round with every hit, and a bone that is not there with every frame: it is
//! said once, and the log stays readable.
const std = @import("std");

/// How many are remembered. One more, and the oldest would be told again.
pub const most = 64;

pub const Told = struct {
    hashes: [most]u64 = @splat(0),
    next: usize = 0,

    /// Whether this is told for the first time: `words` are what it is about.
    pub fn first(self: *Told, words: []const []const u8) bool {
        var hasher = std.hash.Wyhash.init(1);
        for (words) |word| {
            hasher.update(word);
            hasher.update("\x00");
        }
        // 0 is an empty place.
        const hash = @max(hasher.final(), 1);
        if (std.mem.findScalar(u64, &self.hashes, hash) != null) return false;
        self.hashes[self.next] = hash;
        self.next = (self.next + 1) % most;
        return true;
    }
};

test "effects: one thing is told once, and another is told too" {
    var told: Told = .{};
    try std.testing.expect(told.first(&.{ "bone", "assets/hero.glb", "hand.R" }));
    try std.testing.expect(!told.first(&.{ "bone", "assets/hero.glb", "hand.R" }));
    try std.testing.expect(told.first(&.{ "bone", "assets/hero.glb", "hand.L" }));
    try std.testing.expect(told.first(&.{ "bone", "assets/hero.glbhand.R", "" }));
    // The oldest makes room, and nothing else is forgotten.
    var buffer: [8]u8 = undefined;
    for (0..most - 2) |index| try std.testing.expect(told.first(&.{try std.fmt.bufPrint(&buffer, "{d}", .{index})}));
    try std.testing.expect(!told.first(&.{ "bone", "assets/hero.glb", "hand.L" }));
    try std.testing.expect(told.first(&.{ "bone", "assets/hero.glb", "hand.R" }));
}
