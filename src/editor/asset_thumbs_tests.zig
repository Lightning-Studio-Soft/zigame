const std = @import("std");
const asset_thumbs = @import("asset_thumbs.zig");
const math = @import("../math/vec.zig");
const ops_mod = @import("../ops/ops.zig");
const headless = @import("../gpu/headless.zig");
const png = @import("../image/png.zig");
const fixtures = @import("../assets/fixtures.zig");
const import_settings = @import("../assets/import_settings.zig");

const allocator = std.testing.allocator;

/// A `w x h` RGBA checkerboard with `cell`-pixel cells. Local rather than in
/// `assets/fixtures.zig`, which builds encoded FILES; these tests want raw
/// pixels to feed the box filter.
fn checker(w: u32, h: u32, cell: u32, first: [4]u8, second: [4]u8) ![]u8 {
    const pixels = try allocator.alloc(u8, @as(usize, w) * h * 4);
    for (0..h) |row| {
        for (0..w) |column| {
            const odd = ((row / cell) + (column / cell)) % 2 == 1;
            const color = if (odd) second else first;
            @memcpy(pixels[(row * w + column) * 4 ..][0..4], &color);
        }
    }
    return pixels;
}

test "only the kinds that have a picture get one" {
    try std.testing.expect(asset_thumbs.hasPicture(.texture));
    try std.testing.expect(asset_thumbs.hasPicture(.model));
    // A rendered grey square for a WAV would be noise where the kind's icon is
    // information.
    try std.testing.expect(!asset_thumbs.hasPicture(.sound));
    try std.testing.expect(!asset_thumbs.hasPicture(.font));
    try std.testing.expect(!asset_thumbs.hasPicture(.material));
    try std.testing.expect(!asset_thumbs.hasPicture(.other));
}

test "the thumbnail's name is a hash, so two paths never collide" {
    var first: [96]u8 = undefined;
    var second: [96]u8 = undefined;
    const one = asset_thumbs.thumbPath(&first, "assets/textures/a/b.png");
    const two = asset_thumbs.thumbPath(&second, "assets/textures/a_b.png");
    try std.testing.expect(!std.mem.eql(u8, one, two));
    try std.testing.expect(std.mem.startsWith(u8, one, ".zigame/thumbs/asset-"));
    try std.testing.expect(std.mem.endsWith(u8, one, ".png"));
    // The same path answers the same file, or a cached thumbnail is never found.
    var again: [96]u8 = undefined;
    try std.testing.expectEqualStrings(one, asset_thumbs.thumbPath(&again, "assets/textures/a/b.png"));
}

test "a picture is fitted into the slot, centred, with its aspect kept" {
    // A wide checkerboard: 64 x 16, so it letterboxes top and bottom.
    const source = try checker(64, 16, 8, .{ 255, 255, 255, 255 }, .{ 0, 0, 0, 255 });
    defer allocator.free(source);

    const fitted = try asset_thumbs.fit(allocator, source, 64, 16);
    defer allocator.free(fitted);
    try std.testing.expectEqual(@as(usize, asset_thumbs.width * asset_thumbs.height * 4), fitted.len);

    // 64x16 into 128x96 scales by 2 (width-bound): 128 x 32, centred at y = 32.
    const drawn_top: usize = (asset_thumbs.height - 32) / 2;
    // Above the picture: transparent, because a thumbnail must not invent a
    // background the file does not have.
    try std.testing.expectEqual(@as(u8, 0), fitted[((drawn_top - 4) * asset_thumbs.width + 4) * 4 + 3]);
    // Inside it: opaque.
    try std.testing.expectEqual(@as(u8, 255), fitted[((drawn_top + 8) * asset_thumbs.width + 8) * 4 + 3]);
    // …and below it, transparent again.
    const below = drawn_top + 32 + 4;
    try std.testing.expectEqual(@as(u8, 0), fitted[(below * asset_thumbs.width + 8) * 4 + 3]);
}

test "the box filter averages, so a one-pixel grid does not vanish" {
    // A 1-pixel checkerboard at 256²: point sampling answers "all white" or
    // "all black" depending on the phase; a box filter answers grey, which is
    // what the picture actually looks like from far away.
    const source = try checker(256, 256, 1, .{ 255, 255, 255, 255 }, .{ 0, 0, 0, 255 });
    defer allocator.free(source);
    const fitted = try asset_thumbs.fit(allocator, source, 256, 256);
    defer allocator.free(fitted);

    var lightest: u8 = 0;
    var darkest: u8 = 255;
    var index: usize = 0;
    while (index < fitted.len) : (index += 4) {
        if (fitted[index + 3] == 0) continue;
        lightest = @max(lightest, fitted[index]);
        darkest = @min(darkest, fitted[index]);
    }
    // Everything drawn is a mid grey, not black and white.
    try std.testing.expect(darkest > 40);
    try std.testing.expect(lightest < 215);
}

test "an empty image is refused rather than divided by zero" {
    try std.testing.expectError(error.EmptyImage, asset_thumbs.fit(allocator, &.{}, 0, 0));
}

test "lookingAt aims a camera's -Z at what it is framing" {
    const transform = asset_thumbs.lookingAt(math.vec3(3, 2, 3), math.vec3(0, 0, 0));
    const facing = math.rotate(transform.rotation, math.vec3_forward);
    const wanted = math.normalize3(math.vec3(0, 0, 0) - math.vec3(3, 2, 3));
    try std.testing.expect(math.dot3(facing, wanted)[0] > 0.999);
}

/// How many pixels of a thumbnail on disk are not its corner (background)
/// colour: how much of the slot the model fills.
fn filledPixels(session: *ops_mod.Session, asset: []const u8) !usize {
    var path_buffer: [96]u8 = undefined;
    const bytes = try session.project.readFile(allocator, asset_thumbs.thumbPath(&path_buffer, asset), 1 << 20);
    defer allocator.free(bytes);
    var image = try png.decode(allocator, bytes);
    defer image.deinit(allocator);
    const background = image.rgba[0..4];
    var filled: usize = 0;
    var index: usize = 0;
    while (index < image.rgba.len) : (index += 4) {
        if (!std.mem.eql(u8, image.rgba[index..][0..4], background)) filled += 1;
    }
    return filled;
}

test "a model's thumbnail frames it as its sidecar makes it, not twice as small" {
    const device = try headless.sharedDevice();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const length = try tmp.dir.realPath(std.testing.io, &buffer);
    const root = try std.fs.path.join(allocator, &.{ buffer[0..length], "proj" });
    defer allocator.free(root);
    var project = try ops_mod.Project.createWithOptions(allocator, root, "empty", "proj", .{ .git = false });
    project.deinit();
    const session = try ops_mod.Session.open(allocator, std.testing.io, root);
    defer session.deinit();
    var renderer = try headless.SessionRenderer.initOn(allocator, device, root);
    defer renderer.deinit();
    session.setRenderer(renderer.renderer());

    // The same 140-unit model twice: one left to the unit ladder, one brought
    // to metres by its sidecar. Both are a 1.4 m object as the engine loads
    // them, so both thumbnails must be the same size.
    const fox = try fixtures.boxGlb(allocator, .{ 20, 70, 20 });
    defer allocator.free(fox);
    try session.project.writeFile("assets/models/ladder.glb", fox);
    try session.project.writeFile("assets/models/sidecar.glb", fox);
    try import_settings.write(allocator, &session.project, "assets/models/sidecar.glb", .{ .scale = 0.01 });

    try std.testing.expect(asset_thumbs.ensure(session, allocator, "assets/models/ladder.glb", .model));
    try std.testing.expect(asset_thumbs.ensure(session, allocator, "assets/models/sidecar.glb", .model));
    const by_ladder = try filledPixels(session, "assets/models/ladder.glb");
    const by_sidecar = try filledPixels(session, "assets/models/sidecar.glb");
    try std.testing.expect(by_ladder > 100);
    const difference = if (by_ladder > by_sidecar) by_ladder - by_sidecar else by_sidecar - by_ladder;
    try std.testing.expect(difference * 10 < by_ladder);
}

test "a JPEG texture gets the thumbnail the PNG of its pixels gets" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const length = try tmp.dir.realPath(std.testing.io, &buffer);
    const root = try std.fs.path.join(allocator, &.{ buffer[0..length], "proj" });
    defer allocator.free(root);
    var project = try ops_mod.Project.createWithOptions(allocator, root, "empty", "proj", .{ .git = false });
    project.deinit();
    const session = try ops_mod.Session.open(allocator, std.testing.io, root);
    defer session.deinit();

    const photo = for (@import("fuzz_corpus").seedsOf("jpeg")) |seed| {
        if (std.mem.eql(u8, seed.name, "420-35x27.jpg")) break seed.bytes;
    } else unreachable;
    try session.project.writeFile("assets/textures/photo.jpg", photo);
    try session.project.writeFile("assets/textures/photo.png", @embedFile("../image/fixtures/420.png"));
    var thumbs: [2][]u8 = undefined;
    for ([_][]const u8{ "assets/textures/photo.jpg", "assets/textures/photo.png" }, &thumbs) |asset, *thumb| {
        try std.testing.expect(asset_thumbs.ensure(session, allocator, asset, .texture));
        var path: [96]u8 = undefined;
        thumb.* = try session.project.readFile(allocator, asset_thumbs.thumbPath(&path, asset), 1 << 20);
    }
    defer for (thumbs) |thumb| allocator.free(thumb);
    try std.testing.expectEqualSlices(u8, thumbs[1], thumbs[0]);
}
