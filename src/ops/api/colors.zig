//! The `check_colorblind` op's request and answer (docs/CONTROLS.md -> "Colours").
//! Re-exported from `ops/api.zig`.
const std = @import("std");
const api = @import("../api.zig");
const color_pairs = @import("../../runtime/color_pairs.zig");
const color_vision = @import("../../runtime/color_vision.zig");

/// Whose eyes: they see less red (`protan`), green (`deutan`) or blue.
pub const ColorEyes = color_vision.Kind;
pub const ColorArea = color_pairs.Area;
/// Two colours of a picture that look alike to somebody.
pub const ColorPair = color_pairs.Pair;

/// `check_colorblind`: which colours of a picture look alike to somebody.
pub const ColorblindRequest = struct {
    /// A PNG or JPEG in the project, such as `screenshot` writes.
    picture: []const u8,
    /// Also write the picture as they see it.
    seen_by: ?ColorEyes = null,
    /// ...with their own option `colors` on.
    helped: bool = false,
    /// Where that one goes, a `.png` in the project; empty puts it into
    /// `.zigame/screenshots/`, called after the picture.
    out: []const u8 = "",
};

/// Free it with `deinit`.
pub const ColorblindReport = struct {
    arena: *std.heap.ArenaAllocator,
    /// Why there is no answer, in words; empty when there is one.
    refused: []const u8 = "",
    width: u32 = 0,
    height: u32 = 0,
    /// How many colours the picture is made of, shades of one counted once.
    colors: usize = 0,
    /// Whose eyes first, then the plainest to everybody else first.
    alike: []const ColorPair = &.{},
    /// The picture that was written: its whole path.
    written: []const u8 = "",

    pub fn deinit(self: ColorblindReport) void {
        api.freeArena(self.arena);
    }
};
