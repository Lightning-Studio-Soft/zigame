//! Every art style on a real device (docs/RENDERING.md → "Art styles"): the
//! swatch scene (`art_styles.swatchWorld`) dressed in each style and
//! rendered, with a pixel property that tells each one apart — the ink a
//! toon outline draws round every thing, anime's thinner line, comic's
//! halftone ink, pixel art's whole blocks on a ten-level palette, the
//! painterly filter's flattened detail, the retro CRT's scanlines and black
//! corners, the realistic and low-poly looks drawing no line — and `none`
//! exactly the undressed scene. Every two styles differ.
const std = @import("std");
const headless = @import("headless.zig");
const world_renderer = @import("world_renderer.zig");
const render_test_support = @import("render_test_support.zig");
const art_styles = @import("../project/art_styles.zig");
const rendering_settings = @import("../project/rendering_settings.zig");
const components = @import("../components/mod.zig");
const reference_picture = @import("reference_picture.zig");
const World = @import("../ecs/world.zig").World;

const allocator = std.testing.allocator;

/// 540 tall: pixel art's 6 px blocks (at 1080p) are exactly 3 px here.
const width: u32 = 960;
const height: u32 = 540;
const pixel_block: usize = 3;

fn render(device: *headless.HeadlessDevice, world: *const World) ![]u8 {
    var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    const camera = world_renderer.gameCamera(world);
    return headless.renderToPixels(allocator, &renderer, device.instance, world, camera.camera(), width, height, 0.5, null);
}

/// The swatch scene in `choice`, rendered.
fn renderStyle(device: *headless.HeadlessDevice, choice: art_styles.Choice) ![]u8 {
    var world = try art_styles.swatchWorld(allocator);
    defer world.deinit();
    var report = art_styles.Report{};
    defer report.deinit(allocator);
    try art_styles.applyToWorld(allocator, &world, choice, null, &report);
    return render(device, &world);
}

/// The pixels `style`'s outlines darken by 40+ luma: the picture with its
/// `Outline`s, against the same picture with them taken off.
fn inkRing(device: *headless.HeadlessDevice, style: art_styles.Style) !usize {
    var world = try art_styles.swatchWorld(allocator);
    defer world.deinit();
    var report = art_styles.Report{};
    defer report.deinit(allocator);
    try art_styles.applyToWorld(allocator, &world, .{ .style = style }, null, &report);
    const lined = try render(device, &world);
    defer allocator.free(lined);
    const outlined = try allocator.dupe(@import("../ecs/world.zig").Entity, world.entitiesWith(components.Outline));
    defer allocator.free(outlined);
    for (outlined) |entity| world.removeComponent(entity, components.Outline);
    const bare = try render(device, &world);
    defer allocator.free(bare);
    var ring: usize = 0;
    var index: usize = 0;
    while (index + 3 < lined.len) : (index += 4) {
        if (luma(bare[index..][0..4]) - luma(lined[index..][0..4]) >= 40) ring += 1;
    }
    return ring;
}

fn luma(pixel: []const u8) f64 {
    return 0.299 * @as(f64, @floatFromInt(pixel[0])) + 0.587 * @as(f64, @floatFromInt(pixel[1])) + 0.114 * @as(f64, @floatFromInt(pixel[2]));
}

/// The numbers each claim reads.
const Measure = struct {
    /// Share of pixels darker than luma 70: ink (an outline, a halftone dot).
    dark: f64,
    /// Mean absolute luma step between horizontal neighbours, of the steps of
    /// more than one level: which side of a half a smooth slope's value rounds to
    /// is no detail.
    sharpness: f64,
    /// Aligned `pixel_block` squares holding more than one colour.
    mixed_blocks: usize,
    /// Every channel byte one of the ten posterize levels.
    on_ten_levels: bool,
    /// Mean |luma(row y) - luma(row y + 1)| over the middle half: scanlines.
    row_step: f64,
    /// The top-left pixel's luma: black past a curved CRT's glass.
    corner: f64,

    fn of(pixels: []const u8) Measure {
        var dark: usize = 0;
        var step_total: f64 = 0;
        var on_levels = true;
        const levels = [_]u8{ 0, 28, 57, 85, 113, 142, 170, 198, 227, 255 };
        for (0..height) |y| {
            for (0..width) |x| {
                const index = (y * width + x) * 4;
                const pixel = pixels[index..][0..4];
                if (luma(pixel) < 70) dark += 1;
                if (x + 1 < width) {
                    const step = @abs(luma(pixel) - luma(pixels[index + 4 ..][0..4]));
                    if (step > 1.001) step_total += step;
                }
                for (pixel[0..3]) |byte| {
                    if (std.mem.indexOfScalar(u8, &levels, byte) == null) on_levels = false;
                }
            }
        }
        var row_total: f64 = 0;
        var rows: f64 = 0;
        var y: u32 = height / 4;
        while (y < height * 3 / 4) : (y += 1) {
            const upper = render_test_support.meanLuma(pixels, width, width / 4, width * 3 / 4, y, y + 1);
            const lower = render_test_support.meanLuma(pixels, width, width / 4, width * 3 / 4, y + 1, y + 2);
            row_total += @abs(upper - lower);
            rows += 1;
        }
        return .{
            .dark = @as(f64, @floatFromInt(dark)) / @as(f64, @floatFromInt(width * height)),
            .sharpness = step_total / @as(f64, @floatFromInt((width - 1) * height)),
            .mixed_blocks = mixedBlocks(pixels),
            .on_ten_levels = on_levels,
            .row_step = row_total / rows,
            .corner = luma(pixels[0..4]),
        };
    }
};

fn mixedBlocks(pixels: []const u8) usize {
    var mixed: usize = 0;
    var y0: usize = 0;
    while (y0 + pixel_block <= height) : (y0 += pixel_block) {
        var x0: usize = 0;
        while (x0 + pixel_block <= width) : (x0 += pixel_block) {
            const first = pixels[(y0 * width + x0) * 4 ..][0..4];
            var uniform = true;
            for (y0..y0 + pixel_block) |y| {
                for (x0..x0 + pixel_block) |x| {
                    if (!std.mem.eql(u8, first, pixels[(y * width + x) * 4 ..][0..4])) uniform = false;
                }
            }
            if (!uniform) mixed += 1;
        }
    }
    return mixed;
}

/// Share of pixels that differ by more than 3 in any channel.
fn differingShare(one: []const u8, other: []const u8) f64 {
    var differing: usize = 0;
    var index: usize = 0;
    while (index + 3 < one.len) : (index += 4) {
        for (0..3) |channel| {
            const left: i32 = one[index + channel];
            const right: i32 = other[index + channel];
            if (@abs(left - right) > 3) {
                differing += 1;
                break;
            }
        }
    }
    return @as(f64, @floatFromInt(differing)) / @as(f64, @floatFromInt(one.len / 4));
}

const style_count = art_styles.looks.len;

/// `ZIGAME_STYLE_DUMP=<folder>`: write each style's picture there as
/// `<name>.png`, to look at (the numbers below are what the test holds).
fn dump(name: []const u8, pixels: []const u8) void {
    const folder = std.c.getenv("ZIGAME_STYLE_DUMP") orelse return;
    const encoded = @import("../image/png.zig").encodeRgba(allocator, width, height, pixels) catch return;
    defer allocator.free(encoded);
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path = std.fmt.bufPrint(&path_buffer, "{s}/{s}.png", .{ std.mem.span(folder), name }) catch return;
    std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = path, .data = encoded }) catch {};
}

/// Every style's picture, rendered once for the claims below.
const Pictures = struct {
    plain: []u8,
    styled: [style_count][]u8,
    measures: [style_count]Measure,
    none: Measure,

    fn init(device: *headless.HeadlessDevice) !Pictures {
        var pictures: Pictures = undefined;
        var world = try art_styles.swatchWorld(allocator);
        defer world.deinit();
        pictures.plain = try render(device, &world);
        errdefer allocator.free(pictures.plain);
        var made: usize = 0;
        errdefer for (pictures.styled[0..made]) |pixels| allocator.free(pixels);
        dump("none", pictures.plain);
        for (&pictures.styled, &pictures.measures, art_styles.looks) |*pixels, *measure, look| {
            pixels.* = try renderStyle(device, .{ .style = look.style.? });
            made += 1;
            dump(@tagName(look.style.?), pixels.*);
            measure.* = Measure.of(pixels.*);
            std.debug.print("\n[style] {s:<9} dark {d:.4} sharp {d:.3} mixed {d} ten-levels {} rows {d:.2} corner {d:.0}", .{ @tagName(look.style.?), measure.dark, measure.sharpness, measure.mixed_blocks, measure.on_ten_levels, measure.row_step, measure.corner });
        }
        pictures.none = Measure.of(pictures.plain);
        std.debug.print("\n[style] none      dark {d:.4} sharp {d:.3} mixed {d} ten-levels {} rows {d:.2} corner {d:.0}\n", .{ pictures.none.dark, pictures.none.sharpness, pictures.none.mixed_blocks, pictures.none.on_ten_levels, pictures.none.row_step, pictures.none.corner });
        return pictures;
    }

    fn deinit(self: *Pictures) void {
        allocator.free(self.plain);
        for (self.styled) |pixels| allocator.free(pixels);
    }

    fn of(self: *const Pictures, style: art_styles.Style) Measure {
        return self.measures[@backingInt(style)];
    }
};

test "each art style renders a picture its own property tells apart, and none is the undressed scene" {
    const device = try headless.sharedDevice();
    var pictures = try Pictures.init(device);
    defer pictures.deinit();
    const realistic = pictures.of(.realistic);
    const low_poly = pictures.of(.low_poly);
    const toon = pictures.of(.toon);
    const anime = pictures.of(.anime);
    const comic = pictures.of(.comic);
    const pixel = pictures.of(.pixel);
    const painterly = pictures.of(.painterly);
    const retro = pictures.of(.retro);

    // No line: realistic and low poly draw no more ink than the plain scene.
    try std.testing.expect(realistic.dark < pictures.none.dark + 0.01);
    try std.testing.expect(low_poly.dark < pictures.none.dark + 0.01);
    // The outline's dark ring: what the style's `Outline`s alone darken.
    const toon_ring = try inkRing(device, .toon);
    const anime_ring = try inkRing(device, .anime);
    const comic_ring = try inkRing(device, .comic);
    std.debug.print("[style] ink ring: toon {d}, anime {d}, comic {d}\n", .{ toon_ring, anime_ring, comic_ring });
    // Toon inks every thing.
    try std.testing.expect(toon_ring > 2000);
    // Anime's line is thinner than toon's, and still a line.
    try std.testing.expect(anime_ring > 500);
    try std.testing.expect(anime_ring < toon_ring);
    // Comic's is the thickest, and its halftone prints ink everywhere else.
    try std.testing.expect(comic_ring > toon_ring);
    try std.testing.expect(comic.dark > toon.dark * 2);
    try std.testing.expect(anime.dark <= toon.dark);
    // Pixel art: whole blocks of a ten-level palette.
    try std.testing.expect(pixel.on_ten_levels);
    try std.testing.expectEqual(@as(usize, 0), pixel.mixed_blocks);
    try std.testing.expect(!realistic.on_ten_levels);
    try std.testing.expect(realistic.mixed_blocks > 1000);
    // Painterly brushes the detail flat: softer than its unbrushed cousin.
    try std.testing.expect(painterly.sharpness < low_poly.sharpness * 0.85);
    // Retro CRT: scanlines step row to row, the curved glass blacks the corner.
    try std.testing.expect(retro.row_step > 8);
    try std.testing.expect(realistic.row_step < 3);
    try std.testing.expect(retro.corner < 1);

    // `none` changes nothing: the undressed scene.
    const none = try renderStyle(device, .none);
    defer allocator.free(none);
    try reference_picture.expectSame(pictures.plain, none);

    // Every two styles are different pictures.
    for (pictures.styled, 0..) |left, left_index| {
        try std.testing.expect(differingShare(left, pictures.plain) > 0.02);
        for (pictures.styled[left_index + 1 ..], left_index + 1..) |right, right_index| {
            const share = differingShare(left, right);
            if (share < 0.05) {
                std.debug.print("{s} and {s} differ in only {d:.3} of the pixels\n", .{ @tagName(art_styles.looks[left_index].style.?), @tagName(art_styles.looks[right_index].style.?), share });
                return error.TestUnexpectedResult;
            }
        }
    }
}

test "a level whose camera has no PostProcess draws the style's stages from the project fallback" {
    // set_art_style writes the style's post fields into project.json's
    // rendering fallback; here the same values through `renderToPixelsWithSettings`
    // draw pixel art's palette with no component on the camera.
    const device = try headless.sharedDevice();
    var world = try art_styles.swatchWorld(allocator);
    defer world.deinit();
    var report = art_styles.Report{};
    defer report.deinit(allocator);
    try art_styles.applyToWorld(allocator, &world, .{ .style = .pixel }, null, &report);
    const camera_entity = world.entitiesWith(components.CameraComponent)[0];
    world.removeComponent(camera_entity, components.PostProcess);
    const post = art_styles.look(.{ .style = .pixel }).post;
    var fallback = rendering_settings.PostProcess{};
    inline for (art_styles.post_fields) |name| {
        const value = @field(post, name);
        switch (@typeInfo(@TypeOf(value))) {
            .vector => @field(fallback, name) = .{ value[0], value[1], value[2] },
            .@"enum" => @field(fallback, name) = std.meta.stringToEnum(rendering_settings.Tonemap, @tagName(value)).?,
            else => @field(fallback, name) = value,
        }
    }
    var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    const camera = world_renderer.gameCamera(&world);
    const pixels = try headless.renderToPixelsWithSettings(allocator, &renderer, device.instance, &world, camera.camera(), width, height, 0.5, null, .{ .post_process = fallback });
    defer allocator.free(pixels);
    const measure = Measure.of(pixels);
    try std.testing.expect(measure.on_ten_levels);
    try std.testing.expectEqual(@as(usize, 0), measure.mixed_blocks);
}
