//! A clip's strip before anything is drawn (`clip_picture.zig`): the moments
//! it shows, the box they fit in, the ground, how its sheet is laid out, and
//! what can't be drawn in words.
const std = @import("std");
const gltf = @import("../assets/gltf.zig");
const figures = @import("../animation/figure_fixture.zig");
const clip_picture = @import("clip_picture.zig");

const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const ClipPicture = clip_picture.ClipPicture;

/// The hero, and what a test asks of it.
const Hero = struct {
    arena: std.heap.ArenaAllocator,
    model: gltf.Model,

    fn init() !Hero {
        const glb = try figures.heroGlb(allocator);
        defer allocator.free(glb);
        return .{ .arena = .init(allocator), .model = try gltf.parse(allocator, glb, null, null) };
    }

    fn deinit(self: *Hero) void {
        self.model.deinit();
        self.arena.deinit();
    }

    fn strip(self: *Hero, fragment: ?[]const u8, name: []const u8, frames: u32) !ClipPicture {
        var refused: []const u8 = "";
        errdefer std.debug.print("\n{s}\n", .{refused});
        return (try ClipPicture.of(self.arena.allocator(), allocator, &self.model, "assets/hero.glb", fragment, name, frames, &refused)) orelse error.TestUnexpectedResult;
    }

    fn refusal(self: *Hero, name: []const u8) ![]const u8 {
        var refused: []const u8 = "";
        try expect(try ClipPicture.of(self.arena.allocator(), allocator, &self.model, "assets/hero.glb", null, name, 8, &refused) == null);
        return refused;
    }
};

test "a clip's strip goes from its start to its end, in a box that holds every moment of it" {
    var hero = try Hero.init();
    defer hero.deinit();
    const walk = try hero.strip(null, "Walk", 5);
    try std.testing.expectEqualSlices(f32, &.{ 0, 0.25, 0.5, 0.75, 1 }, walk.times);
    const second = walk.playing(1);
    try std.testing.expectEqualStrings("Walk", second.getClip());
    try expect(second.time == 0.25 and !second.playing and !second.loop);

    // At rest it stands with its arms out; it crawls lower, longer and narrower.
    const rest = hero.model.bounds().?;
    const crawl = try hero.strip(null, "Crawl", 9);
    errdefer std.debug.print("\nat rest {any}\ncrawling {any}\n", .{ rest, crawl.bounds });
    try expectEqual(rest.min[1], crawl.ground);
    try expect(crawl.bounds.max[1] < 0.7 * rest.max[1]);
    try expect(crawl.bounds.extent()[2] > 2 * rest.extent()[2]);
    try expect(crawl.bounds.extent()[0] < 0.7 * rest.extent()[0]);
    // Its knees are thicker than its shins are high: they are in the ground.
    try expect(crawl.bounds.min[1] < crawl.ground and crawl.bounds.min[1] > crawl.ground - 0.08);
    // Every other moment of the nine is one of these five.
    const fewer = try hero.strip(null, "Crawl", 5);
    for (fewer.bounds.min, fewer.bounds.max, crawl.bounds.min, crawl.bounds.max) |low, high, lowest, highest| {
        try expect(lowest <= low and high <= highest);
    }
    try expectEqual(crawl.bounds.max[1], (try hero.strip("Skin", "Crawl", 9)).bounds.max[1]);
    // One picture is of its start.
    try std.testing.expectEqualSlices(f32, &.{0}, (try hero.strip(null, "Walk", 1)).times);
}

test "a pose kept beside a model is one picture, however many are asked for" {
    var hero = try Hero.init();
    defer hero.deinit();
    const own = hero.model.animations;
    const poses = try hero.arena.allocator().dupe(gltf.Animation, own);
    poses[0].source = .pose;
    hero.model.animations = poses;
    defer hero.model.animations = own;
    const strip = try hero.strip(null, own[0].name, 8);
    try std.testing.expectEqualSlices(f32, &.{0}, strip.times);
    // It has no length: it stands still for as long as it is played.
    try expectEqual(@as(f32, 0), strip.seconds);
    try expectEqual(own[1].duration, (try hero.strip(null, own[1].name, 8)).seconds);
}

test "a clip that can't be drawn is refused in words, with the one that was meant" {
    var hero = try Hero.init();
    defer hero.deinit();
    try std.testing.expectEqualStrings(
        "assets/hero.glb has no clip \"Wlak\"; did you mean \"Walk\"? (it has: Idle, Walk, Get up back, Get up front, Crawl, Clap)",
        try hero.refusal("Wlak"),
    );
    const own = hero.model.animations;
    defer hero.model.animations = own;
    hero.model.animations = &.{};
    try std.testing.expectEqualStrings("assets/hero.glb has no clips: its file has none, and none is kept or borrowed beside it", try hero.refusal("Walk"));
    const long = "A clip whose name goes on for longer than any Animator can remember it";
    var named = own[0];
    named.name = long;
    hero.model.animations = @constCast(&[_]gltf.Animation{named});
    try std.testing.expectEqualStrings("assets/hero.glb: \"" ++ long ++ "\" is longer than an Animator can name (63 bytes)", try hero.refusal(long));
}

test "a clip's sheet: four pictures in a row, every view beginning one, and more in a row when there are many" {
    const cases = [_]struct { views: u32, pictures: u32, columns: u32 }{
        .{ .views = 2, .pictures = 8, .columns = 4 },
        .{ .views = 1, .pictures = 8, .columns = 4 },
        .{ .views = 2, .pictures = 3, .columns = 3 },
        .{ .views = 6, .pictures = 3, .columns = 3 },
        .{ .views = 2, .pictures = 12, .columns = 6 },
        .{ .views = 2, .pictures = 72, .columns = 12 },
        // A pose: its views side by side.
        .{ .views = 2, .pictures = 1, .columns = 2 },
        .{ .views = 6, .pictures = 1, .columns = 4 },
    };
    for (cases) |case| {
        errdefer std.debug.print("\n{d} views with {d} pictures: {d}\n", .{ case.views, case.pictures, clip_picture.columnsFor(case.views, case.pictures) });
        try expectEqual(case.columns, clip_picture.columnsFor(case.views, case.pictures));
    }
}
