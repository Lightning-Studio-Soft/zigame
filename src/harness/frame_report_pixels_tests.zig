//! When fewer pixels of the scene are a step to take, on numbers made up for
//! each case (docs/TESTING.md → "Why is it slow?").
const std = @import("std");
const report = @import("frame_report.zig");

const testing = std.testing;

/// The things of a wide place: what is slow with them is how much of the
/// picture they cover.
const rocks = [_]report.Drawn{.{ .who = .{ .name = "Rock", .copies = 300 }, .mesh = "assets/rock.glb", .material = "stone", .triangles = 90_000, .pixels = 4_000_000, .ms = 15, .how = .share }};

const with_counts = [_]report.Pass{
    .{ .name = "main", .ms = 16, .fragments = 5_000_000 },
    .{ .name = "ssao", .ms = 2, .fragments = 1_000_000 },
    .{ .name = "sun_shadow", .ms = 3, .vertices = 300_000 },
    .{ .name = "postprocess_composite", .ms = 2, .fragments = 2_073_600 },
    .{ .name = "hud", .ms = 2, .fragments = 200_000 },
};

/// A game whose surfaces the graphics card is slow with.
fn slow() report.Facts {
    return .{ .budget_ms = 16.6, .tick_ms = 2, .gpu_ms = 25, .width = 1920, .height = 1080, .passes = &with_counts, .drawn = &rocks };
}

const Asked = struct {
    /// Where among the findings the step is. Null: it is not said.
    place: ?usize,
    finding: report.Finding,

    fn of(arena: std.mem.Allocator, facts: *const report.Facts) !Asked {
        const found = try report.judge(arena, facts);
        for (found.findings, 0..) |finding, index| if (finding.kind == .resolution) return .{ .place = index, .finding = finding };
        return .{ .place = null, .finding = undefined };
    }
};

test "fewer pixels: a game the card is slow with is told of them, under the setting's name, after what takes the longest" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var facts = slow();
    const found = try report.judge(arena, &facts);
    try testing.expectEqual(report.Kind.mesh, found.findings[0].kind);
    const step = &found.findings[1];
    try testing.expectEqual(report.Kind.resolution, step.kind);
    try testing.expectEqual(report.Side.gpu, step.side);
    try testing.expectApproxEqAbs(18, step.ms, 0.001);
    try testing.expectEqualStrings("Drawing the scene with every pixel of the picture, 1920 x 1080, takes about 18.0 ms of the GPU a frame: a `scale` of 0.67 in the project's `rendering.resolution` draws less than half of them.", step.what);
    try testing.expectEqualStrings("Set `scale` to 0.67 in the project's `rendering.resolution` (`zigame rendering <dir> set`, or `set_rendering_settings`): the scene is drawn with less than half of the pixels and the picture rebuilt at its full size, with the game's screens as sharp as they are.", step.next);

    // Where the processor is slower still, its cost leads and the card's
    // dearest follows.
    facts.tick_ms = 40;
    facts.systems = &.{.{ .system = .physics, .ms = 39, .count = 900 }};
    const both = try report.judge(arena, &facts);
    try testing.expectEqual(report.Side.cpu, both.findings[0].side);
    try testing.expectEqual(report.Kind.mesh, both.findings[1].kind);
    try testing.expectEqual(report.Kind.resolution, both.findings[2].kind);
}

test "fewer pixels: the air and the full sky go by the window, also where the card counts nothing" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const passes = [_]report.Pass{
        .{ .name = "main", .ms = 5 },
        .{ .name = "air_light", .ms = 13 },
        .{ .name = "air_sum", .ms = 5 },
        .{ .name = "sky_tables", .ms = 1 },
        .{ .name = "hud", .ms = 1 },
    };
    var facts = slow();
    facts.passes = &passes;
    facts.drawn = &.{};
    const asked: Asked = try .of(arena_state.allocator(), &facts);
    try testing.expectEqual(null, asked.place);
}

test "fewer pixels: a scene with more of them than the picture is told to come down" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var facts = slow();
    facts.scene = .{ .across = 1.5, .down = 1.5 };
    const asked: Asked = try .of(arena_state.allocator(), &facts);
    try testing.expectEqual(1, asked.place);
    try testing.expectEqualStrings("Drawing the scene with more pixels than the picture has, 2880 x 1620 for 1920 x 1080, takes about 18.0 ms of the GPU a frame: `scale` in the project's `rendering.resolution` is above 1.", asked.finding.what);
    try testing.expectEqualStrings("Lower `scale` in the project's `rendering.resolution` (`zigame rendering <dir> set`, or `set_rendering_settings`): at 1 the scene has the picture's own pixels, at 0.67 less than half of them.", asked.finding.next);
}

test "fewer pixels: nobody is told of them who has fewer, chose them for the look, or is slow with something else" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const Change = struct { what: []const u8, facts: report.Facts };
    var changes: [9]Change = @splat(.{ .what = "", .facts = slow() });
    changes[0].what = "it has fewer already";
    changes[0].facts.scene = .{ .across = 0.67, .down = 0.67 };
    changes[1].what = "a flat game";
    changes[1].facts.scene = .{ .flat = true };
    changes[2].what = "its windows choose how many";
    changes[2].facts.scene = .{ .holds_rate = true };
    changes[3].what = "fast enough";
    changes[3].facts.gpu_ms = 12;
    changes[4].what = "the processor is what is slow";
    changes[4].facts.tick_ms = 40;
    changes[4].facts.gpu_ms = 12;
    changes[5].what = "nobody knows how large the picture is";
    changes[5].facts.width = 0;
    changes[6].what = "slow with shadows";
    changes[6].facts.passes = &.{ .{ .name = "main", .ms = 5, .fragments = 2_000_000 }, .{ .name = "sun_shadow", .ms = 20, .vertices = 9_000_000 } };
    changes[7].what = "slow with what has the window's size";
    changes[7].facts.passes = &.{ .{ .name = "main", .ms = 5, .fragments = 2_000_000 }, .{ .name = "bloom_down", .ms = 8, .fragments = 9_000_000 }, .{ .name = "hud", .ms = 12, .fragments = 9_000_000 } };
    changes[8].what = "slow with triangles";
    changes[8].facts.passes = &.{.{ .name = "main", .ms = 25, .fragments = 2_000_000, .vertices = 9_000_000 }};
    for (&changes) |*change| {
        errdefer std.debug.print("\n{s}\n", .{change.what});
        const asked: Asked = try .of(arena_state.allocator(), &change.facts);
        try testing.expectEqual(null, asked.place);
    }
}

test "fewer pixels: a card that does not count what it shades is judged by what is in the picture" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const uncounted = [_]report.Pass{ .{ .name = "main", .ms = 15 }, .{ .name = "ssao", .ms = 3 }, .{ .name = "particles", .ms = 1 }, .{ .name = "decals", .ms = 1 }, .{ .name = "velocity", .ms = 2 }, .{ .name = "sun_shadow", .ms = 2 }, .{ .name = "probe_rays", .ms = 1 } };
    var facts = slow();
    facts.passes = &uncounted;
    const wide = [_]report.Drawn{.{ .who = .{ .name = "Floor" }, .mesh = "plane", .triangles = 0, .pixels = 4_000_000, .ms = 15, .how = .share }};
    facts.drawn = &wide;
    const asked: Asked = try .of(arena_state.allocator(), &facts);
    try testing.expectEqual(1, asked.place);
    // The scene, an effect over all of it, the particles and the decals: rays are
    // as many in a small picture.
    try testing.expectApproxEqAbs(20, asked.finding.ms, 0.001);

    const dense = [_]report.Drawn{.{ .who = .{ .name = "Statue" }, .mesh = "assets/statue.glb", .triangles = 8_000_000, .pixels = 400_000, .ms = 15, .how = .share }};
    facts.drawn = &dense;
    try testing.expectEqual(null, (try Asked.of(arena_state.allocator(), &facts)).place);
}
