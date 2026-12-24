//! `render_asset`'s pictures on a real device (docs/ASSETS.md → "The engine's own views"): the
//! asymmetric marked model (`asset_render_ops_tests.marked_parts`) drawn from every named view
//! and a turntable, each marker found by its colour where the view's name says that side is —
//! the test CharLab's own harness lacked when it drew `left` mirrored — plus the files and the
//! sheet on disk, and a skinned file drawn whole at its rest pose.
//!
//! Named from `engine.zig`'s test block, not `ops.zig`'s: it needs `gpu/headless.zig`, which the
//! core tier cannot compile. Without a GPU every test here skips.
const std = @import("std");
const api = @import("api.zig");
const headless = @import("../gpu/headless.zig");
const png = @import("../image/png.zig");
const anim_fixtures = @import("../assets/anim_fixtures.zig");
const core_tests = @import("asset_render_ops_tests.zig");
const asset_render_ops = @import("asset_render_ops.zig");
const climb = @import("../animation/climb_fixture.zig");
const figures = @import("../animation/figure_fixture.zig");
const gate23 = @import("gate23/fixture.zig");
const tripo = @import("../tripo/mod.zig");
const tools = @import("../mcp/tools.zig");

const Fixture = core_tests.Fixture;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

const side: u32 = 128;

/// A project with the marked model and a headless renderer on the shared device.
const Studio = struct {
    fixture: Fixture,
    renderer: headless.SessionRenderer,

    /// Fills `self` in place: the session keeps a pointer to the renderer.
    fn init(self: *Studio) !void {
        const device = headless.sharedDevice() catch return error.SkipZigTest;
        self.fixture = try Fixture.init();
        errdefer self.fixture.deinit();
        self.renderer = headless.SessionRenderer.initOn(allocator, device, self.fixture.root) catch |err| {
            std.debug.print("no headless session renderer ({s}); skipping\n", .{@errorName(err)});
            return error.SkipZigTest;
        };
        self.fixture.session.setRenderer(self.renderer.renderer());
        try self.fixture.writeMarked();
    }

    fn deinit(self: *Studio) void {
        self.renderer.deinit();
        self.fixture.deinit();
    }

    /// A PNG the op wrote, decoded.
    fn picture(self: *Studio, rel: []const u8) !png.Image {
        const path = try std.fs.path.join(allocator, &.{ self.fixture.root, rel });
        defer allocator.free(path);
        const bytes = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, path, allocator, .limited(64 << 20));
        defer allocator.free(bytes);
        return png.decode(allocator, bytes);
    }
};

test "render_asset draws a model's body over it: blue on its own left, and the plain picture as it was" {
    var studio: Studio = undefined;
    try studio.init();
    defer studio.deinit();
    const ops = studio.fixture.session.ops();
    const glb = try climb.climberGlb(allocator);
    defer allocator.free(glb);
    try studio.fixture.write("assets/climber.glb", glb);
    var none = try ops.renderAsset(allocator, .{ .file = "assets/climber.glb", .views = &.{"front"}, .width = side, .height = side, .body = true });
    defer none.deinit();
    try std.testing.expectEqualStrings("assets/climber.glb has no body to draw: make_body fits one to it", none.refused);

    var plain = try ops.renderAsset(allocator, .{ .file = "assets/climber.glb", .views = &.{"front"}, .width = 2 * side, .height = 2 * side });
    defer plain.deinit();
    try expect(plain.ok and plain.body.len == 0);
    var made = try ops.makeBody(allocator, .{ .model = "assets/climber.glb" });
    defer made.deinit();
    try expect(made.ok);
    var drawn = try ops.renderAsset(allocator, .{ .file = "assets/climber.glb", .views = &.{ "front", "back" }, .width = 2 * side, .height = 2 * side, .body = true });
    defer drawn.deinit();
    try std.testing.expectEqualStrings("", drawn.refused);
    try std.testing.expectEqualStrings("assets/climber.glb.body.json", drawn.body);
    try std.testing.expectEqualStrings(".zigame/captures/views/climber-body", drawn.out_dir);
    // From the front its own left is on the picture's right; from behind, on its left.
    for (drawn.paths, [_]bool{ true, false }) |path, blue_right| {
        var image = try studio.picture(path);
        defer image.deinit(allocator);
        var blue = [2]usize{ 0, 0 };
        var orange = [2]usize{ 0, 0 };
        for (0..image.width * image.height) |index| {
            const pixel = image.rgba[index * 4 ..][0..4];
            const half = @intFromBool(index % image.width >= image.width / 2);
            if (pixel[2] > 150 and pixel[0] < 100) blue[half] += 1;
            // Far more red than green, or it is the yellow of a joint's range.
            if (pixel[0] > 150 and pixel[2] < 90 and pixel[0] > @as(u32, pixel[1]) + 60) orange[half] += 1;
        }
        const own = @intFromBool(blue_right);
        errdefer std.debug.print("{s}: blue {any}, orange {any}\n", .{ path, blue, orange });
        try expect(blue[own] > 300 and blue[1 - own] == 0);
        try expect(orange[1 - own] > 300 and orange[own] == 0);
    }
    // Asked without the body it is the same picture, to the byte.
    var again = try ops.renderAsset(allocator, .{ .file = "assets/climber.glb", .views = &.{"front"}, .width = 2 * side, .height = 2 * side });
    defer again.deinit();
    var before = try studio.picture(plain.paths[0]);
    defer before.deinit(allocator);
    try std.testing.expectEqualStrings(plain.paths[0], again.paths[0]);
    var over = try studio.picture(drawn.paths[0]);
    defer over.deinit(allocator);
    try expect(!std.mem.eql(u8, before.rgba, over.rgba));
}

/// What is coloured in a picture: the hero is, the studio and its floor are not.
const Coloured = struct {
    pixels: u32 = 0,
    /// The box round them, in pixels.
    left: u32 = std.math.maxInt(u32),
    right: u32 = 0,
    top: u32 = std.math.maxInt(u32),
    bottom: u32 = 0,

    fn of(image: png.Image) Coloured {
        var out = Coloured{};
        for (0..image.width * image.height) |index| {
            if (!isColoured(image.rgba[index * 4 ..][0..3])) continue;
            const x: u32 = @intCast(index % image.width);
            const y: u32 = @intCast(index / image.width);
            out.pixels += 1;
            out.left = @min(out.left, x);
            out.right = @max(out.right, x);
            out.top = @min(out.top, y);
            out.bottom = @max(out.bottom, y);
        }
        return out;
    }
};

fn isColoured(pixel: *const [3]u8) bool {
    return @max(pixel[0], pixel[1], pixel[2]) - @min(pixel[0], pixel[1], pixel[2]) >= 24;
}

/// The share of the pixels of two pictures that differ enough to see.
fn different(one: png.Image, other: png.Image) f32 {
    var count: f32 = 0;
    for (0..one.width * one.height) |index| {
        for (one.rgba[index * 4 ..][0..3], other.rgba[index * 4 ..][0..3]) |here, there| {
            if (@max(here, there) - @min(here, there) < 12) continue;
            count += 1;
            break;
        }
    }
    return count / @as(f32, @floatFromInt(one.width * one.height));
}

/// The share of the strokes of a body's limbs (blue on its left, orange on its
/// right) that have the model within `reach` pixels; 0 when there are too few.
fn strokesOnModel(over: png.Image, model: png.Image, reach: usize) f32 {
    var strokes: f32 = 0;
    var near: f32 = 0;
    for (0..over.height) |row| {
        for (0..over.width) |column| {
            const pixel = over.rgba[(row * over.width + column) * 4 ..][0..3];
            const blue = @as(i16, pixel[2]) - pixel[0] > 60;
            const orange = @as(i16, pixel[0]) - pixel[1] > 60;
            if (!blue and !orange) continue;
            strokes += 1;
            search: for (row -| reach..@min(row + reach + 1, model.height)) |there| {
                for (column -| reach..@min(column + reach + 1, model.width)) |across| {
                    if (!isColoured(model.rgba[(there * model.width + across) * 4 ..][0..3])) continue;
                    near += 1;
                    break :search;
                }
            }
        }
    }
    return if (strokes < 300) 0 else near / strokes;
}

test "render_asset draws a clip as a strip: every view from its start to its end, no limb out of a picture, the body with it" {
    var studio: Studio = undefined;
    try studio.init();
    defer studio.deinit();
    const ops = studio.fixture.session.ops();
    const glb = try figures.heroGlb(allocator);
    defer allocator.free(glb);
    try studio.fixture.write("assets/hero.glb", glb);
    try studio.fixture.write("assets/hero.glb.poses.json", "{\"poses\": {\"Bow\": {\"Spine\": [60, 0, 0]}}}");
    var plain = try ops.renderAsset(allocator, .{ .file = "assets/hero.glb", .views = &.{"left"}, .width = side, .height = side });
    defer plain.deinit();
    var standing = try studio.picture(plain.paths[0]);
    defer standing.deinit(allocator);

    var walk = try ops.renderAsset(allocator, .{ .file = "assets/hero.glb", .clip = "Walk", .width = side, .height = side });
    defer walk.deinit();
    try std.testing.expectEqualStrings("", walk.refused);
    try expectEqual(@as(usize, 16), walk.paths.len);
    try std.testing.expectEqualStrings(".zigame/captures/views/hero-Walk/left_00.png", walk.paths[0]);
    try std.testing.expectEqualStrings(".zigame/captures/views/hero-Walk/three_quarter_07.png", walk.paths[15]);
    try std.testing.expectEqualStrings("left_01", walk.views[1]);
    var pictures: [8]png.Image = undefined;
    var decoded: usize = 0;
    defer for (pictures[0..decoded]) |*image| image.deinit(allocator);
    for (&pictures, walk.paths[0..8]) |*image, path| {
        image.* = try studio.picture(path);
        decoded += 1;
        const seen_there = Coloured.of(image.*);
        errdefer std.debug.print("\n{s}: {any}\n", .{ path, seen_there });
        try expect(seen_there.pixels > 300);
        try expect(seen_there.left > 1 and seen_there.right < side - 2 and seen_there.top > 1 and seen_there.bottom < side - 2);
    }
    // Two steps end where they began; half a step on, the legs are elsewhere.
    errdefer std.debug.print("\nend {d}, a quarter on {d}\n", .{ different(pictures[0], pictures[7]), different(pictures[0], pictures[2]) });
    try expect(different(pictures[0], pictures[7]) < 0.002);
    try expect(different(pictures[0], pictures[2]) > 0.01);
    try expectEqual(@as(u32, 4), walk.sheet_columns);
    var sheet = try studio.picture(walk.sheet);
    defer sheet.deinit(allocator);
    try expectEqual(4 * side + 5 * asset_render_ops.sheet_gutter, sheet.width);
    try expectEqual(sheet.width, sheet.height);

    // A pose is one picture a view, called what the view is.
    var bow = try ops.renderAsset(allocator, .{ .file = "assets/hero.glb", .clip = "Bow", .views = &.{"left"}, .width = side, .height = side });
    defer bow.deinit();
    try expectEqual(@as(usize, 1), bow.paths.len);
    try std.testing.expectEqualStrings(".zigame/captures/views/hero-Bow/left.png", bow.paths[0]);
    var bowed = try studio.picture(bow.paths[0]);
    defer bowed.deinit(allocator);
    // Its head is in front of it: to the left, as it looks.
    const bent = Coloured.of(bowed);
    const upright = Coloured.of(standing);
    errdefer std.debug.print("\nbent {any}, upright {any}\n", .{ bent, upright });
    try expect(bent.right - bent.left > (upright.right - upright.left) * 3 / 2);

    // The body goes where the clip has the bones: down on its hands and knees.
    var made = try ops.makeBody(allocator, .{ .model = "assets/hero.glb" });
    defer made.deinit();
    var crawl = try ops.renderAsset(allocator, .{ .file = "assets/hero.glb", .clip = "Crawl", .views = &.{"left"}, .turntable_frames = 3, .width = 2 * side, .height = 2 * side, .body = true });
    defer crawl.deinit();
    try std.testing.expectEqualStrings("", crawl.refused);
    try std.testing.expectEqualStrings(".zigame/captures/views/hero-Crawl-body/left_00.png", crawl.paths[0]);
    var without = try ops.renderAsset(allocator, .{ .file = "assets/hero.glb", .clip = "Crawl", .views = &.{"left"}, .turntable_frames = 3, .width = 2 * side, .height = 2 * side });
    defer without.deinit();
    for (crawl.paths, without.paths) |path, bare| {
        var over = try studio.picture(path);
        defer over.deinit(allocator);
        var under = try studio.picture(bare);
        defer under.deinit(allocator);
        const share = strokesOnModel(over, under, 2 * side / 12);
        errdefer std.debug.print("\n{s}: {d} of the strokes of its limbs lie on the model\n", .{ path, share });
        try expect(share > 0.97);
    }

    // Asked without a clip it is the same picture as before, to the byte.
    var again = try ops.renderAsset(allocator, .{ .file = "assets/hero.glb", .views = &.{"left"}, .width = side, .height = side });
    defer again.deinit();
    var after = try studio.picture(again.paths[0]);
    defer after.deinit(allocator);
    errdefer std.debug.print("\nwithout a clip, before and after: {d} of the pixels differ\n", .{different(standing, after)});
    try expect(std.mem.eql(u8, standing.rgba, after.rgba));
}

// With `ZIGAME_BODY_PNG_DIR` set, the strips of a walk, of one borrowed, of a
// pose and of a fox's run are drawn there to look at.
test "render_asset's strips of clips, when asked for" {
    const folder = std.mem.span(std.c.getenv("ZIGAME_BODY_PNG_DIR") orelse return);
    var studio: Studio = undefined;
    try studio.init();
    defer studio.deinit();
    const hero = try figures.heroGlb(allocator);
    defer allocator.free(hero);
    try studio.fixture.write("assets/hero.glb", hero);
    try studio.fixture.write("assets/hero.glb.poses.json", "{\"poses\": {\"Bow\": {\"Spine\": [40, 0, 0], \"Head\": [20, 0, 0], \"LeftArm\": [0, 0, -70], \"RightArm\": [0, 0, 70]}}}");
    const stocky = try figures.stockyGlb(allocator);
    defer allocator.free(stocky);
    try studio.fixture.write("assets/stocky.glb", stocky);
    try studio.fixture.write("assets/stocky.glb.clips.json", "{\"assets/hero.glb\": {}}");
    try studio.fixture.write("assets/fox.glb", @embedFile("../assets/fixtures/Fox.glb"));
    try studio.fixture.write("assets/fighter.glb", @embedFile("../templates/afterimage/assets/fighters/kai.glb"));
    try studio.fixture.write("assets/fighter.glb.clips.json", "{\"assets/hero.glb\": {}}");
    const strips = [_]struct { []const u8, []const u8, bool }{
        .{ "hero", "Walk", false },
        .{ "hero", "Bow", false },
        .{ "stocky", "Get up back", false },
        .{ "fox", "Run", true },
        .{ "fighter", "Walk", false },
        .{ "fighter", "Get up front", false },
        .{ "fighter", "Crawl", true },
    };
    for (strips) |strip| {
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const file = try std.fmt.bufPrint(buffer[0..64], "assets/{s}.glb", .{strip[0]});
        if (strip[2]) {
            var made = try studio.fixture.session.ops().makeBody(allocator, .{ .model = file, .checkpoint = false });
            made.deinit();
        }
        var drawn = try studio.fixture.session.ops().renderAsset(allocator, .{ .file = file, .clip = strip[1], .body = strip[2] });
        defer drawn.deinit();
        try std.testing.expectEqualStrings("", drawn.refused);
        const bytes = try studio.fixture.session.project.readFile(allocator, drawn.sheet, 64 << 20);
        defer allocator.free(bytes);
        const path = try std.fmt.bufPrint(buffer[64..], "{s}/strip_{s}_{s}.png", .{ folder, strip[0], strip[1] });
        std.mem.replaceScalar(u8, path[folder.len..], ' ', '_');
        try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = path, .data = bytes });
    }
}

// With `ZIGAME_BODY_PNG_DIR` set, the fitted bodies of the models at hand are
// drawn there to look at.
test "render_asset's body pictures of a person, a fox, a fighter and a six-legged creature, when asked for" {
    const folder = std.mem.span(std.c.getenv("ZIGAME_BODY_PNG_DIR") orelse return);
    var studio: Studio = undefined;
    try studio.init();
    defer studio.deinit();
    const ops = studio.fixture.session.ops();
    const glb = try climb.climberGlb(allocator);
    defer allocator.free(glb);
    const models = [_]struct { []const u8, []const u8 }{
        .{ "person", glb },
        .{ "fox", @embedFile("../assets/fixtures/Fox.glb") },
        .{ "fighter", @embedFile("../templates/afterimage/assets/fighters/kai.glb") },
        .{ "creature", @embedFile("../templates/swarmfall/assets/creatures/swarmling.glb") },
    };
    for (models) |model| {
        var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const file = try std.fmt.bufPrint(path_buffer[0..64], "assets/{s}.glb", .{model[0]});
        try studio.fixture.write(file, model[1]);
        var made = try ops.makeBody(allocator, .{ .model = file, .checkpoint = false });
        defer made.deinit();
        var drawn = try ops.renderAsset(allocator, .{ .file = file, .views = &.{ "front", "left", "three_quarter", "top" }, .width = 900, .height = 900, .body = true });
        defer drawn.deinit();
        const bytes = try studio.fixture.session.project.readFile(allocator, drawn.sheet, 64 << 20);
        defer allocator.free(bytes);
        const path = try std.fmt.bufPrint(path_buffer[64..], "{s}/body_{s}.png", .{ folder, model[0] });
        try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = path, .data = bytes });
    }
}

const Marker = enum { red, blue, green };

/// Where a marker's colour sits in a picture: how many pixels, and their
/// middle in -1..1 with +x to the RIGHT of the picture and +y UP.
const Spot = struct { pixels: u32, x: f32, y: f32 };

fn isMarker(pixel: []const u8, marker: Marker) bool {
    const r = pixel[0];
    const g = pixel[1];
    const b = pixel[2];
    return switch (marker) {
        .red => r > 140 and g < 90 and b < 90,
        .blue => b > 140 and r < 90 and g < 90,
        .green => g > 140 and r < 90 and b < 90,
    };
}

fn find(image: png.Image, marker: Marker) Spot {
    var count: u32 = 0;
    var sum_x: f64 = 0;
    var sum_y: f64 = 0;
    for (0..image.height) |y| {
        for (0..image.width) |x| {
            const at = (y * image.width + x) * 4;
            if (!isMarker(image.rgba[at .. at + 4], marker)) continue;
            count += 1;
            sum_x += @floatFromInt(x);
            sum_y += @floatFromInt(y);
        }
    }
    if (count == 0) return .{ .pixels = 0, .x = 0, .y = 0 };
    const width: f64 = @floatFromInt(image.width);
    const height: f64 = @floatFromInt(image.height);
    const middle_x = sum_x / @as(f64, @floatFromInt(count));
    const middle_y = sum_y / @as(f64, @floatFromInt(count));
    return .{
        .pixels = count,
        .x = @floatCast((middle_x + 0.5) / width * 2 - 1),
        .y = @floatCast(1 - (middle_y + 0.5) / height * 2),
    };
}

/// Enough of a marker to be sure it is seen (a 128 px picture shows each one
/// at some hundreds of pixels).
const seen: u32 = 40;

fn expectSeen(spot: Spot, name: []const u8) !void {
    if (spot.pixels < seen) {
        std.debug.print("{s}: {d} pixels, wanted at least {d}\n", .{ name, spot.pixels, seen });
        return error.TestUnexpectedResult;
    }
}

fn expectHidden(spot: Spot, name: []const u8) !void {
    if (spot.pixels > 4) {
        std.debug.print("{s}: {d} pixels, wanted it hidden\n", .{ name, spot.pixels });
        return error.TestUnexpectedResult;
    }
}

fn expectAt(spot: Spot, name: []const u8, comptime check: fn (Spot) bool) !void {
    if (!check(spot)) {
        std.debug.print("{s}: {d} pixels at x {d:.2} y {d:.2} (+x right, +y up)\n", .{ name, spot.pixels, spot.x, spot.y });
        return error.TestUnexpectedResult;
    }
}

fn centred(spot: Spot) bool {
    return @abs(spot.x) < 0.25;
}
fn onTheRight(spot: Spot) bool {
    return spot.x > 0.3;
}
fn onTheLeft(spot: Spot) bool {
    return spot.x < -0.3;
}
fn atTheBottom(spot: Spot) bool {
    return spot.y < -0.3;
}

test "render_asset in pixels: each view shows the marked side where its name says, the asset's own left included" {
    var studio: Studio = undefined;
    try studio.init();
    defer studio.deinit();

    var result = try studio.fixture.session.ops().renderAsset(allocator, .{
        .file = "assets/marked.glb",
        .views = &.{ "front", "back", "left", "right", "top", "three_quarter", "turntable" },
        .turntable_frames = 4,
        .width = side,
        .height = side,
    });
    defer result.deinit();
    if (!result.ok) std.debug.print("refused: {s}\n", .{result.refused});
    try expect(result.ok);
    try expectEqual(@as(usize, 10), result.paths.len);
    try std.testing.expectEqualStrings(".zigame/captures/views/marked/front.png", result.paths[0]);
    try std.testing.expectEqualStrings(".zigame/captures/views/marked/turntable_01.png", result.paths[7]);

    var pictures: [10]png.Image = undefined;
    var decoded: usize = 0;
    defer for (pictures[0..decoded]) |*image| image.deinit(allocator);
    for (result.paths, 0..) |path, index| {
        pictures[index] = try studio.picture(path);
        decoded += 1;
        try expectEqual(side, pictures[index].width);
        try expectEqual(side, pictures[index].height);
    }

    // front: the face (blue) in the middle, the asset's own left (red) on the
    // picture's right — a mirrored front would put it on the left.
    const front = pictures[0];
    try expectSeen(find(front, .blue), "front blue");
    try expectAt(find(front, .blue), "front blue", centred);
    try expectAt(find(front, .red), "front red", onTheRight);
    try expect(find(front, .green).y > find(front, .blue).y);
    // back: the left marker on the picture's left, the face hidden.
    const back = pictures[1];
    try expectAt(find(back, .red), "back red", onTheLeft);
    try expectHidden(find(back, .blue), "back blue");
    // left: the camera stands at the asset's own left (+X), so the red marker
    // faces it square on and the face points to the picture's left.
    const left = pictures[2];
    try expectSeen(find(left, .red), "left red");
    try expectAt(find(left, .red), "left red", centred);
    try expectAt(find(left, .blue), "left blue", onTheLeft);
    // right: the face points to the picture's right, the left marker hidden.
    const right = pictures[3];
    try expectAt(find(right, .blue), "right blue", onTheRight);
    try expectHidden(find(right, .red), "right red");
    // top: looking down, the top marker in the middle, the face at the bottom
    // and the asset's own left on the right.
    const top = pictures[4];
    try expectSeen(find(top, .green), "top green");
    try expectAt(find(top, .green), "top green", centred);
    try expectAt(find(top, .blue), "top blue", atTheBottom);
    try expectAt(find(top, .red), "top red", onTheRight);
    // three_quarter: from the front and the asset's own left, the left marker
    // to the right of the face.
    const three_quarter = pictures[5];
    try expectSeen(find(three_quarter, .red), "three_quarter red");
    try expectSeen(find(three_quarter, .blue), "three_quarter blue");
    try expect(find(three_quarter, .red).x > find(three_quarter, .blue).x);
    // The turntable turns toward the asset's left: frame 0 is the front,
    // frame 1 of 4 the left side.
    try expectAt(find(pictures[6], .blue), "turntable_00 blue", centred);
    try expectAt(find(pictures[7], .red), "turntable_01 red", centred);

    // The backdrop is the neutral grey in every corner of every picture.
    for (pictures) |image| {
        const corner = image.rgba[0..4];
        try expect(corner[0] == corner[1] and corner[1] == corner[2]);
        try expect(corner[0] > 40 and corner[0] < 200);
    }

    // The sheet: ten pictures, four columns, three rows.
    try expectEqual(@as(u32, 4), result.sheet_columns);
    var sheet = try studio.picture(result.sheet);
    defer sheet.deinit(allocator);
    try expectEqual(4 * side + 5 * asset_render_ops.sheet_gutter, sheet.width);
    try expectEqual(3 * side + 4 * asset_render_ops.sheet_gutter, sheet.height);
}

test "render_asset in pixels: a skinned file stands whole at its rest pose, framed" {
    var studio: Studio = undefined;
    try studio.init();
    defer studio.deinit();
    const walker = try anim_fixtures.walkerGlb(allocator);
    defer allocator.free(walker);
    try studio.fixture.write("assets/walker.glb", walker);

    var result = try studio.fixture.session.ops().renderAsset(allocator, .{
        .file = "assets/walker.glb",
        // Two triangles facing +Z: seen square on and from three-quarter
        // (edge on from the side, they would draw nothing).
        .views = &.{ "front", "three_quarter" },
        .width = side,
        .height = side,
        .out_dir = ".zigame/walker-views",
    });
    defer result.deinit();
    if (!result.ok) std.debug.print("refused: {s}\n", .{result.refused});
    try expect(result.ok);
    try expectEqual(@as(usize, 1), result.skins.len);
    try std.testing.expectEqualStrings(".zigame/walker-views/front.png", result.paths[0]);

    for (result.paths) |path| try expectFramed(&studio, path);
}

/// The picture at `path` (project-relative) shows the model, framed: what is
/// not the backdrop reaches across at least half the picture one way, and
/// touches no edge.
fn expectFramed(studio: *Studio, path: []const u8) !void {
    var image = try studio.picture(path);
    defer image.deinit(allocator);
    try expectFramedImage(image, path);
}

/// `expectFramed` on a decoded picture (`tripo_clean`'s views use it too).
pub fn expectFramedImage(image: png.Image, name: []const u8) !void {
    const backdrop = image.rgba[0..3].*;
    var low_x: usize = image.width;
    var high_x: usize = 0;
    var low_y: usize = image.height;
    var high_y: usize = 0;
    for (0..image.height) |y| {
        for (0..image.width) |x| {
            const at = (y * image.width + x) * 4;
            var differs = false;
            for (0..3) |channel| {
                if (@abs(@as(i16, image.rgba[at + channel]) - @as(i16, backdrop[channel])) > 12) differs = true;
            }
            if (!differs) continue;
            low_x = @min(low_x, x);
            high_x = @max(high_x, x);
            low_y = @min(low_y, y);
            high_y = @max(high_y, y);
        }
    }
    if (high_x < low_x) {
        std.debug.print("{s}: nothing drawn\n", .{name});
        return error.TestUnexpectedResult;
    }
    const reach = @max(high_x - low_x, high_y - low_y);
    if (reach * 2 < image.width or low_x == 0 or low_y == 0 or high_x == image.width - 1 or high_y == image.height - 1) {
        std.debug.print("{s}: drawn over x {d}..{d}, y {d}..{d} of {d}\n", .{ name, low_x, high_x, low_y, high_y, image.width });
        return error.TestUnexpectedResult;
    }
}

test "render_asset in pixels: a Tripo job's own model is drawn where it is, before it is imported" {
    var studio: Studio = undefined;
    try studio.init();
    defer studio.deinit();
    const bytes = try core_tests.markedGlb(&core_tests.marked_parts);
    defer allocator.free(bytes);
    try studio.fixture.write("art/tripo/hero/clean/hero.glb", bytes);

    var result = try studio.fixture.session.ops().renderAsset(allocator, .{
        .file = "art/tripo/hero/clean/hero.glb",
        .views = &.{ "front", "left" },
        .width = side,
        .height = side,
        .out_dir = ".zigame/tripo-views",
    });
    defer result.deinit();
    if (!result.ok) std.debug.print("refused: {s}\n", .{result.refused});
    try expect(result.ok);
    for (result.paths) |path| try expectFramed(&studio, path);
    // The marked sides where the views say they are: the file the renderer
    // read is this one, not a namesake under assets/.
    var front = try studio.picture(result.paths[0]);
    defer front.deinit(allocator);
    try expectSeen(find(front, .blue), "front: Front marker");
    var left = try studio.picture(result.paths[1]);
    defer left.deinit(allocator);
    try expectSeen(find(left, .red), "left: Left marker");
    // Nothing was written under assets/.
    try expect(!studio.fixture.session.project.exists("assets/art"));
}

// ─── The tool's answer ──────────────────────────────────────────────────────

test "the render_asset tool answers its contact sheet as an image, shrunk when it is large, so looking takes no second call" {
    var studio: Studio = undefined;
    try studio.init();
    defer studio.deinit();
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const ctx: tools.Context = .{ .arena = arena, .io = std.testing.io, .ops = studio.fixture.session.ops(), .project_dir = studio.fixture.root };
    const file = "assets/marked.glb";
    const cases = [_]struct { args: []const u8, blocks: usize }{
        .{ .args = "\"views\":[\"front\",\"left\"],\"width\":128,\"height\":128", .blocks = 2 },
        // Eight pictures of 512 are a sheet over 1,500 pixels wide.
        .{ .args = "\"views\":[\"turntable\"]", .blocks = 2 },
        .{ .args = "\"views\":[\"none\"]", .blocks = 1 },
    };
    for (cases) |case| {
        const arguments = try std.json.parseFromSliceLeaky(std.json.Value, arena, try std.fmt.allocPrint(arena, "{{\"file\":\"{s}\",{s}}}", .{ file, case.args }), .{});
        var document: std.Io.Writer.Allocating = .init(arena);
        var out: std.json.Stringify = .{ .writer = &document.writer };
        var problem: []const u8 = "";
        try tools.call(ctx, "render_asset", arguments.object, &out, &problem);
        const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, document.written(), .{});
        const content = parsed.object.get("content").?.array.items;
        try expectEqual(case.blocks, content.len);
        if (content.len < 2) continue;
        const data = content[1].object.get("data").?.string;
        const decoder = std.base64.standard.Decoder;
        const bytes = try arena.alloc(u8, try decoder.calcSizeForSlice(data));
        try decoder.decode(bytes, data);
        const shown = try png.decode(arena, bytes);
        try expect(shown.width > 256 and @max(shown.width, shown.height) <= 1280);
    }
}

// ─── tripo_clean's views ────────────────────────────────────────────────────

test "tripo_clean in pixels: the cleaned model's three_quarter and front pictures show it, before it is imported" {
    var studio: Studio = undefined;
    try studio.init();
    defer studio.deinit();
    const session = studio.fixture.session;
    // The fake Blender (it copies its textured cube to `--out`), alone on the
    // PATH it is looked for on, with a home of its own.
    const base = std.fs.path.dirname(studio.fixture.root).?;
    const bin = try std.fs.path.join(allocator, &.{ base, "bin" });
    defer allocator.free(bin);
    const home = try std.fs.path.join(allocator, &.{ base, "home" });
    defer allocator.free(home);
    try std.Io.Dir.cwd().createDirPath(std.testing.io, home);
    allocator.free(try gate23.writeFakeBlender(allocator, bin, .{}));
    session.blender_host = .{
        .env = .{ .path = bin, .home = home, .app_data = home, .local_app_data = home, .xdg_config_home = home, .xdg_data_home = home, .tools_dir = home },
        .synchronous_exports = true,
    };
    // A job `tripo_download` left: its model and job.json.
    try studio.fixture.write("art/tripo/hero/hero.fbx", "Kaydara FBX Binary  \x00\x1a\x00 a stand-in");
    const record: tripo.job.Job = .{
        .name = "hero",
        .preset = "character",
        .endpoint = tripo.presets.views_endpoint,
        .options = tripo.presets.find("character").?.options,
        .task_id = "task_1",
        .status = "downloaded",
        .model = "art/tripo/hero/hero.fbx",
    };
    const text = try tripo.job.render(allocator, record);
    defer allocator.free(text);
    try studio.fixture.write("art/tripo/hero/job.json", text);

    var cleaned = try session.ops().tripoClean(allocator, .{ .job = "hero" });
    defer cleaned.deinit();
    try std.testing.expectEqualStrings("", cleaned.refused);
    const views = cleaned.views orelse return error.TestExpectedViews;
    if (views.refused.len > 0) std.debug.print("no views: {s}\n", .{views.refused});
    try std.testing.expectEqualStrings("", views.refused);
    for ([_][]const u8{ "three_quarter", "front" }) |wanted| {
        const at = for (views.views, 0..) |name, index| {
            if (std.mem.eql(u8, name, wanted)) break index;
        } else {
            std.debug.print("no {s} view among {d}\n", .{ wanted, views.views.len });
            return error.TestExpectedView;
        };
        var image = try studio.picture(views.paths[at]);
        defer image.deinit(allocator);
        try expectFramedImage(image, views.paths[at]);
    }
    // The sheet the answer names is there and is what it carries, and the
    // model was drawn from art/, nothing written under assets/.
    try expect(session.project.exists(views.sheet));
    try expect(std.mem.startsWith(u8, cleaned.views_png, "\x89PNG"));
    try expect(!session.project.exists("assets/art"));
}
