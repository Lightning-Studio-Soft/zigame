//! When hiding is kept up (`Judge`): on the counts of the scenes it was measured
//! on (docs/RENDERING.md → "What hides what"). That the picture is the same
//! either way is `world_occlusion_render_tests.zig`'s.
const std = @import("std");
const Judge = @import("world_hiding.zig").Judge;

const expect = std.testing.expect;

const full_hd = 1920 * 1080;
const ultra_hd = 3840 * 2160;

test "a view whose walls hide millions of triangles goes on hiding, and one that hides nearly none is let be for a while" {
    var judge = Judge{};
    try expect(judge.tries());
    // Among the walls: seven million of its eight are behind something.
    judge.heard(.{ .triangles = 6_906_223 }, full_hd);
    for (0..3 * Judge.rest) |_| try expect(judge.tries());
    // The same place from above: ten million in the picture, and these hidden.
    judge.heard(.{ .triangles = 60_613 }, full_hd);
    for (0..Judge.rest) |_| try expect(!judge.tries());
    // It is tried until an answer is heard.
    for (0..3) |_| try expect(judge.tries());
}

test "a larger picture has to hide more to be worth its depth" {
    var judge = Judge{};
    judge.heard(.{ .triangles = 380_792 }, full_hd);
    try expect(judge.tries());
    judge.heard(.{ .triangles = 380_792 }, ultra_hd);
    try expect(!judge.tries());
}
