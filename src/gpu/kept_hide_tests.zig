//! The CPU's part of the test of the picks (docs/RENDERING.md → "What hides
//! what"). What the GPU makes of it is `world_occlusion_render_tests.zig`.
const std = @import("std");
const kept_hide = @import("kept_hide.zig");

const Hider = kept_hide.Hider;

test "kept hide: every block of picks knows the run its first one is in, and the end the last" {
    const allocator = std.testing.allocator;
    var random = std.Random.DefaultPrng.init(7);
    for (0..200) |_| {
        const runs = try allocator.alloc(kept_hide.Run, random.random().intRangeAtMost(usize, 1, 40));
        defer allocator.free(runs);
        var count: u32 = 0;
        for (runs) |*run| {
            run.* = .{ .first = count, .count = random.random().intRangeAtMost(u32, 1, if (random.random().boolean()) 3 else 200), .corners = 36, .flags = .{} };
            count += run.count;
        }
        const first_runs = try allocator.alloc(u32, Hider.blocksOf(count) + 1);
        defer allocator.free(first_runs);
        Hider.firstRuns(runs, first_runs);
        for (0..count + 1) |place| {
            // What the shader's search is left with holds the run it is after.
            const low = first_runs[place / 32];
            const high = first_runs[place / 32 + 1];
            try std.testing.expect(runs[low].first <= place);
            if (high + 1 < runs.len) try std.testing.expect(runs[high + 1].first > place);
        }
    }
}
