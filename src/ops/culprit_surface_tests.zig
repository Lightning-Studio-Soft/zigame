//! **The right one is named** (docs/TESTING.md → "Why is it slow?"), where it
//! is a part of how a surface looks: the depth in it, what wears it, the
//! decals on it, and the textures that come in for it. Whole games on the
//! exact card and clock of `frame_report_fixture.zig`, each slowed by one of
//! them on purpose.
const std = @import("std");
const harness = @import("../harness/harness.zig");
const fixture_mod = @import("frame_report_fixture.zig");
const culprit = @import("culprit_tests.zig");
const expectKnown = @import("../harness/advice_names_tests.zig").expectKnown;

const Fixture = fixture_mod.Fixture;
const report = harness.frame_report;
const testing = std.testing;
const expectSays = culprit.expectSays;

/// A game slow for the look of one thing.
const Slowed = struct {
    name: []const u8,
    json: []const u8,
    /// Of a run, which draws the moment without it.
    kind: report.Kind,
    ms: f64,
    what: []const u8,
    next: []const u8,
    /// Of a game that goes on: nobody has taken it apart.
    live: report.Kind,
    asks_for: []const u8,
};

const slowed = [_]Slowed{
    .{
        .name = "Road",
        .json = "{\"Transform\":{},\"MeshRenderer\":{\"mesh\":\"plane\",\"cast_shadows\":false},\"Material\":{\"height_texture\":\"assets/noise.png\",\"depth\":0.1}}",
        .kind = .depth,
        .ms = 5,
        .what = "The depth in the surface of Road takes 5.0 ms of the GPU a frame: each pixel follows its ray through the heights, step by step.",
        .next = "Lower `depth` on the Material of Road: ",
        .live = .mesh,
        .asks_for = "how much of that is the `depth` in its Material.",
    },
    .{
        .name = "Road",
        .json = "{\"Transform\":{},\"MeshRenderer\":{\"mesh\":\"plane\",\"cast_shadows\":false},\"SurfaceWear\":{\"dirt\":0.5}}",
        .kind = .wear,
        .ms = 4,
        .what = "The SurfaceWear on Road takes 4.0 ms of the GPU a frame: ",
        .next = "Take the SurfaceWear off Road where it hardly shows, ",
        .live = .mesh,
        .asks_for = "how much of that is its SurfaceWear.",
    },
    // A ground stays in every picture, and can be drawn without either.
    .{
        .name = "Land",
        .json = "{\"Transform\":{},\"Terrain\":{},\"SurfaceWear\":{\"moss\":0.5}}",
        .kind = .wear,
        .ms = 4,
        .what = "The SurfaceWear on Land takes 4.0 ms of the GPU a frame: ",
        .next = "Take the SurfaceWear off Land where it hardly shows, ",
        .live = .ground,
        .asks_for = "how much of that is its SurfaceWear.",
    },
    .{
        .name = "Land",
        .json = "{\"Transform\":{},\"Terrain\":{},\"Material\":{\"height_texture\":\"assets/noise.png\",\"depth\":0.1},\"SurfaceWear\":{\"moss\":0.5}}",
        .kind = .depth,
        .ms = 5,
        .what = "The depth in the surface of Land takes 5.0 ms of the GPU a frame: ",
        .next = "Lower `depth` on the Material of Land: ",
        .live = .ground,
        .asks_for = "how much of that is the `depth` in its Material and its SurfaceWear.",
    },
};

test "a surface slow for the depth in it or for what wears it is told as that by a run, and sends to one before" {
    for (&slowed) |*one| {
        errdefer std.debug.print("{s}: {s}\n", .{ one.name, one.json });
        var fixture = try Fixture.init();
        defer fixture.deinit();
        const entity = try fixture.spawn(one.name, one.json);
        _ = try fixture.spawn("Statue", "{\"Transform\":{},\"MeshRenderer\":{\"mesh\":\"cube\",\"cast_shadows\":false}}");
        try fixture.session.ops().setPerfSettings("{\"budget_ms\":3}");
        try culprit.bothWays(&fixture, .{ one, entity }, struct {
            fn check(expected: struct { *const Slowed, u32 }, found: *const report.Report) !void {
                const game, const owner = expected;
                try testing.expect(found.over);
                const first = found.culprit().?;
                try testing.expectEqualStrings(game.name, first.name);
                try testing.expectEqual(owner, first.entity.?);
                try expectKnown(first.next);
                if (found.stretch == null) {
                    try testing.expectEqual(game.live, first.kind);
                    try testing.expectEqual(.share, first.how);
                    try expectSays(first.next, game.asks_for);
                    return;
                }
                try testing.expectEqual(game.kind, first.kind);
                try testing.expectApproxEqAbs(game.ms, first.ms, 0.001);
                try testing.expectEqual(.without, first.how);
                try expectSays(first.what, game.what);
                try expectSays(first.next, game.next);
            }
        }.check);
    }
}

test "Decals are told as that, and apart from what is drawn a second time under them" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const puddle = try fixture.spawn("Puddle", "{\"Transform\":{},\"Decal\":{\"lit\":true}}");
    try fixture.session.ops().setPerfSettings("{\"budget_ms\":2}");
    try culprit.bothWays(&fixture, puddle, struct {
        fn check(entity: u32, found: *const report.Report) !void {
            const first = found.culprit().?;
            try testing.expectEqual(report.Kind.decals, first.kind);
            try testing.expectEqual(entity, first.entity.?);
            try testing.expectEqualStrings("The Decal Puddle takes 2.0 ms of the GPU a frame: it covers 100% of the picture.", first.what);
            try expectSays(first.next, "Turn `lit` off on the Decal Puddle, or make its `size` smaller: ");
        }
    }.check);
    try fixture.session.ops().setPlayState(.stopped);

    // Two of another name, with no light on them: a lit one is taken to cost
    // four times as much, so of the pass's 3 ms it has two thirds.
    _ = try fixture.spawn("Stain", "{\"Transform\":{},\"Decal\":{}}");
    _ = try fixture.spawn("Poster", "{\"Transform\":{},\"Decal\":{}}");
    try culprit.bothWays(&fixture, puddle, struct {
        fn check(entity: u32, found: *const report.Report) !void {
            const first = found.culprit().?;
            try testing.expectEqual(entity, first.entity.?);
            try testing.expectApproxEqAbs(2, first.ms, 0.001);
            try testing.expectEqual(.share, first.how);
            for (found.passes) |*pass| if (std.mem.eql(u8, pass.name, "decals")) {
                try testing.expectApproxEqAbs(3, pass.ms.?, 0.001);
                try testing.expectEqual(3, pass.rows.len);
                try testing.expectApproxEqAbs(0.5, pass.rows[2].ms.?, 0.001);
                break;
            } else return error.NoSuchPass;
        }
    }.check);
    try fixture.session.ops().setPlayState(.stopped);

    // Now there is much under it that is drawn again for its light.
    for (0..12) |_| _ = try fixture.spawn("Crate", "{\"Transform\":{},\"MeshRenderer\":{\"mesh\":\"cube\",\"cast_shadows\":false}}");
    try culprit.bothWays(&fixture, {}, struct {
        fn check(_: void, found: *const report.Report) !void {
            const first = found.culprit().?;
            try testing.expectEqual(report.Kind.decals, first.kind);
            try testing.expectEqualStrings("Finding out what lies under the decals takes 9.6 ms of the GPU a frame: 144 triangles are drawn a second time for it.", first.what);
            try testing.expectEqualStrings("Turn `lit` off on the Decal Puddle where it hardly shows: whatever lies under a lit Decal is drawn a second time.", first.next);
        }
    }.check);
}

test "what lies on a floor is not told as the floor's, though it is gone without it" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const floor = try fixture.spawn("Floor", "{\"Transform\":{},\"MeshRenderer\":{\"mesh\":\"plane\",\"cast_shadows\":false}}");
    const puddle = try fixture.spawn("Puddle", "{\"Transform\":{},\"Decal\":{\"lit\":true}}");
    try fixture.session.ops().setPerfSettings("{\"budget_ms\":2}");
    try culprit.bothWays(&fixture, .{ floor, puddle }, struct {
        fn check(scene: struct { u32, u32 }, found: *const report.Report) !void {
            const under, const lying = scene;
            const first = found.culprit().?;
            try testing.expectEqual(report.Kind.decals, first.kind);
            try testing.expectEqual(lying, first.entity.?);
            // Of a game that goes on the scene is shared out, and it is all there is in it:
            // the empty picture's 1 ms and the sun's 0.05 are its too.
            const its_own: f64 = if (found.stretch == null) 1.15 else 0.1;
            const told = for (found.findings) |*one| {
                if (one.entity == under) break one.ms;
            } else return error.NotTold;
            try testing.expectApproxEqAbs(its_own, told, 0.001);
        }
    }.check);
}

test "textures that come in because there is no room for them are told as that, with the budget's setting" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const mb = 1024 * 1024;
    _ = try fixture.spawn("Statue", "{\"Transform\":{},\"MeshRenderer\":{\"mesh\":\"cube\"}}");
    fixture.card.bringing_ns = 20 * std.time.ns_per_ms;
    fixture.card.textures = .{ .streaming = true, .budget_bytes = 256 * mb, .streamed = 90, .fixed_bytes = 26 * mb, .wanted_bytes = 470 * mb, .loading = 4 };
    try culprit.bothWays(&fixture, {}, struct {
        fn check(_: void, found: *const report.Report) !void {
            try testing.expect(found.over);
            const first = found.culprit().?;
            try testing.expectEqual(report.Kind.loading, first.kind);
            try testing.expectEqualStrings("bringing in textures and models", first.name);
            try testing.expectEqualStrings("Bringing in textures and models takes 20.0 ms of the CPU a frame: the scene asks for 496 MB of textures and their budget is 256 MB, so they come and go.", first.what);
            try expectSays(first.next, "Raise `rendering.textures.budget_mb` in project.json (256 now) if the graphics card has the room, ");
            // It is a row of its own under what making the picture takes.
            const drawing = for (found.systems) |*row| {
                if (std.mem.eql(u8, row.name, "drawing")) break row;
            } else return error.NoRow;
            try testing.expectApproxEqAbs(20.5, drawing.ms.?, 0.01);
            try testing.expectEqualStrings("bringing in textures and models", drawing.rows[0].name);
        }
    }.check);
}
