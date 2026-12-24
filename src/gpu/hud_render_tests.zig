//! The HUD, drawn: that a `Label` naming a **project font** is rendered in that
//! face and not in the engine's own (docs/ASSETS.md → "Fonts", docs/HUD.md).
//!
//! Proving a font took is one of the few things a screenshot really is the only
//! evidence for — the component holds a name, the registry holds bytes, and
//! everything in between is dvui's font database. So this renders the same
//! string three times, in the sans face, in the mono face and in a face
//! registered under a project name, and asserts the pixels differ.
//!
//! Needs a GPU and a display (the overlay owns a hidden SDL window); it skips
//! when either is missing, like every other render test.
const std = @import("std");
const headless = @import("headless.zig");
const hud_dvui = @import("hud_dvui.zig");
const world_renderer = @import("world_renderer.zig");
const ds = @import("dvui_ds");
const World = @import("../ecs/world.zig").World;
const components = @import("../components/mod.zig");
const project_fonts = @import("../project/fonts.zig");
const camera_mod = @import("../scene/camera/camera.zig");
const ui_layout = @import("../ui/layout.zig");
const Page = @import("../ui/page_test_kit.zig").Page;
const png = @import("../image/png.zig");
const held_memory = @import("held_memory.zig");
const reference_picture = @import("reference_picture.zig");

const allocator = std.testing.allocator;
const width: u32 = 256;
const height: u32 = 160;

/// The name the tests register a project font under. Anything the design
/// system does not already answer to.
const project_font_name = "GateFont";

/// A world holding one label, top-left, in `font`.
fn labelWorld(font: []const u8) !World {
    var world = World.init(allocator);
    errdefer world.deinit();
    const entity = try world.createNamedEntity("Readout");
    var label = components.Label{ .size = 96, .anchor = .top_left };
    label.setText("Score 128");
    label.setFont(font);
    try world.setComponent(entity, components.Label, label);
    return world;
}

/// Render `world`'s HUD over an empty scene and return the pixels.
fn renderHud(device: *headless.HeadlessDevice, overlay: *hud_dvui.HudOverlay, world: *const World) ![]u8 {
    var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    const camera = world_renderer.EntityCamera.lookingAt(
        @import("../math/vec.zig").vec3(0, 1, 4),
        @import("../math/vec.zig").vec3(0, 0, 0),
    );
    return headless.renderToPixels(allocator, &renderer, device.instance, world, camera.camera(), width, height, 0, overlay);
}

/// How many bytes of two renders disagree.
fn differingBytes(left: []const u8, right: []const u8) usize {
    var count: usize = 0;
    for (left, right) |a, b| {
        if (a != b) count += 1;
    }
    return count;
}

/// Pixels this render has that an empty one does not — "text was drawn".
/// Measured against a real empty render rather than against the clear colour,
/// because the clear colour is three different bytes and a per-channel guess is
/// how a test starts reporting "16384 inked" for a blank frame.
fn inkedPixels(pixels: []const u8, empty: []const u8) usize {
    var count: usize = 0;
    var index: usize = 0;
    while (index < pixels.len) : (index += 4) {
        if (pixels[index] != empty[index] or
            pixels[index + 1] != empty[index + 1] or
            pixels[index + 2] != empty[index + 2]) count += 1;
    }
    return count;
}

test "a Label naming a project font is drawn in that face, not the engine's" {
    const device = try headless.sharedDevice();
    const overlay = hud_dvui.HudOverlay.create(
        allocator,
        device.device,
        device.queue,
        world_renderer.target_format,
        true,
    ) catch |err| {
        std.debug.print("no HUD overlay ({s}); skipping\n", .{@errorName(err)});
        return error.SkipZigTest;
    };
    defer overlay.destroy();

    // A real face, registered under a name the design system does not have.
    // The mono face is used because it is embedded and visibly different from
    // the sans one — what is being proved is "the NAME reached the renderer",
    // not which typeface it landed on.
    const sources = ds.tokens.embeddedFonts();
    var mono_bytes: ?[]const u8 = null;
    for (sources) |*source| {
        if (std.mem.indexOf(u8, source.familyName(), "Mono") != null) mono_bytes = source.bytes;
    }
    const bytes = mono_bytes orelse return error.SkipZigTest;

    project_fonts.reset();
    defer project_fonts.reset();
    try project_fonts.add(project_font_name, bytes);

    // The same frame with nothing on it: the baseline "drew nothing" is.
    var empty_world = World.init(allocator);
    defer empty_world.deinit();
    const empty = try renderHud(device, overlay, &empty_world);
    defer allocator.free(empty);

    var sans_world = try labelWorld("sans");
    defer sans_world.deinit();
    const sans = try renderHud(device, overlay, &sans_world);
    defer allocator.free(sans);

    var project_world = try labelWorld(project_font_name);
    defer project_world.deinit();
    const project = try renderHud(device, overlay, &project_world);
    defer allocator.free(project);

    // Both actually drew text — otherwise "they differ" would be satisfied by
    // one of them being blank, which is the failure this test exists to catch.
    const sans_ink = inkedPixels(sans, empty);
    const project_ink = inkedPixels(project, empty);
    std.debug.print("hud fonts: sans {d} inked, {s} {d} inked, {d} bytes differ\n", .{
        sans_ink,
        project_font_name,
        project_ink,
        differingBytes(sans, project),
    });
    try std.testing.expect(sans_ink > 50);
    try std.testing.expect(project_ink > 50);
    try std.testing.expect(differingBytes(sans, project) > 100);
}

/// The design system's mono and its bold sans, as stand-ins for two cuts of a
/// project's font: real faces, visibly different.
fn twoFaces() ?[2][]const u8 {
    var mono: ?[]const u8 = null;
    var bold: ?[]const u8 = null;
    for (ds.tokens.embeddedFonts()) |*source| {
        if (std.mem.indexOf(u8, source.familyName(), "Mono") != null) {
            mono = source.bytes;
        } else if (source.weight == .bold) {
            bold = source.bytes;
        }
    }
    return .{ mono orelse return null, bold orelse return null };
}

test "a font that arrives while its label is on screen is drawn on the next frame, and so is a new cut of it" {
    // A merge brings a HUD that names a new font, and the window drew the
    // label before the font was there: the overlay kept the fallback for that
    // name as long as the label stayed on screen (2026-12-12).
    const device = try headless.sharedDevice();
    const overlay = hud_dvui.HudOverlay.create(allocator, device.device, device.queue, world_renderer.target_format, true) catch |err| {
        std.debug.print("no HUD overlay ({s}); skipping\n", .{@errorName(err)});
        return error.SkipZigTest;
    };
    defer overlay.destroy();
    const faces = twoFaces() orelse return error.SkipZigTest;
    project_fonts.reset();
    defer project_fonts.reset();

    var world = try labelWorld(project_font_name);
    defer world.deinit();
    // Two frames, so the fallback is a face in use.
    allocator.free(try renderHud(device, overlay, &world));
    const before = try renderHud(device, overlay, &world);
    defer allocator.free(before);

    const registered = overlay.win.fonts.database.items.len;
    try project_fonts.add(project_font_name, faces[0]);
    const first = try renderHud(device, overlay, &world);
    defer allocator.free(first);
    try std.testing.expect(differingBytes(before, first) > 100);

    try project_fonts.add(project_font_name, faces[1]);
    const second = try renderHud(device, overlay, &world);
    defer allocator.free(second);
    try std.testing.expect(differingBytes(first, second) > 100);

    // Registered once each, however often the registry moves.
    try project_fonts.add("GateOther", faces[0]);
    try project_fonts.add("GateOther", faces[0]);
    const third = try renderHud(device, overlay, &world);
    defer allocator.free(third);
    try reference_picture.expectSame(second, third);
    try std.testing.expectEqual(registered + 2, overlay.win.fonts.database.items.len);
}

test "an unknown font name still draws, in the fallback face" {
    const device = try headless.sharedDevice();
    const overlay = hud_dvui.HudOverlay.create(
        allocator,
        device.device,
        device.queue,
        world_renderer.target_format,
        true,
    ) catch return error.SkipZigTest;
    defer overlay.destroy();

    project_fonts.reset();
    defer project_fonts.reset();

    // A `Label` naming a font the project does not have must never be the
    // reason a HUD goes blank: dvui logs the miss and draws in its fallback.
    var empty_world = World.init(allocator);
    defer empty_world.deinit();
    const empty = try renderHud(device, overlay, &empty_world);
    defer allocator.free(empty);

    var world = try labelWorld("NoSuchFace");
    defer world.deinit();
    const pixels = try renderHud(device, overlay, &world);
    defer allocator.free(pixels);
    const inked = inkedPixels(pixels, empty);
    std.debug.print("hud fonts: an unknown name still inked {d} pixels\n", .{inked});
    try std.testing.expect(inked > 50);
}

test "a Label in a language written from the right stands as it is read" {
    const device = try headless.sharedDevice();
    const overlay = try styleOverlay(device);
    defer overlay.destroy();
    project_fonts.reset();

    // No face here has the letters of either label, and draws the same box for each:
    // where the number stands is what tells them apart.
    var pictures: [3][]u8 = undefined;
    var taken: usize = 0;
    defer for (pictures[0..taken]) |pixels| allocator.free(pixels);
    for ([_][]const u8{ "\u{5D0}\u{5D1} 17", "17 \u{4E2D}\u{4E2D}", "\u{4E2D}\u{4E2D} 17" }) |words| {
        var world = try styledWorld(styledLabel(words), false);
        defer world.deinit();
        pictures[taken] = try renderSized(device, overlay, &world);
        taken += 1;
    }
    const apart = differingBytes(pictures[1], pictures[2]);
    try std.testing.expect(apart > 500);
    try std.testing.expect(differingBytes(pictures[0], pictures[1]) * 20 < apart);
}

// ─── Weight, outline and shadow (docs/HUD.md → "Style") ─────────────────
//
// The same painter draws a `Label` and a screen's `Text` (`hud_dvui.paintLine`),
// so these prove the HUD half of it: each style field changes the picture, in
// the colour it names, for a screen label AND for a world-space name tag.

/// Bigger than the font test's frame: at 270 tall a 160 px label is 40 px of
/// text and an 8 px outline is a 2 px band, which is measurable.
const style_width: u32 = 480;
const style_height: u32 = 270;

fn styledLabel(text: []const u8) components.Label {
    var label = components.Label{ .size = 160, .anchor = .center, .color = .{ 1, 1, 1, 1 } };
    label.setText(text);
    return label;
}

/// A world holding `label` on one entity. With `world_space`, the entity sits
/// at the origin under a camera five metres back, so the tag is projected.
fn styledWorld(label: components.Label, world_space: bool) !World {
    return styledWorldAt(label, world_space, 0);
}

/// `styledWorld`, the thing `x` metres to the side.
fn styledWorldAt(label: components.Label, world_space: bool, x: f32) !World {
    var world = World.init(allocator);
    errdefer world.deinit();
    if (world_space) {
        const camera = try world.createNamedEntity("Camera");
        try world.setComponent(camera, components.Transform, .{ .position = .{ 0, 0, 5, 1 } });
        try world.setComponent(camera, components.CameraComponent, .{});
    }
    const entity = try world.createNamedEntity("Readout");
    var placed = label;
    placed.world = world_space;
    placed.world_offset = .{ 0, 0, 0, 0 };
    if (world_space) try world.setComponent(entity, components.Transform, .{ .position = .{ x, 0, 0, 1 } });
    try world.setComponent(entity, components.Label, placed);
    return world;
}

fn renderSized(device: *headless.HeadlessDevice, overlay: *hud_dvui.HudOverlay, world: *const World) ![]u8 {
    var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    const camera = world_renderer.EntityCamera.lookingAt(
        @import("../math/vec.zig").vec3(0, 1, 4),
        @import("../math/vec.zig").vec3(0, 0, 0),
    );
    return headless.renderToPixels(allocator, &renderer, device.instance, world, camera.camera(), style_width, style_height, 0, overlay);
}

/// Pixels whose `lane` channel is strong and the other two weak: "drawn in
/// pure red" (lane 0) or "pure green" (lane 1), whatever the scene behind is.
fn dominantPixels(pixels: []const u8, lane: usize) usize {
    var count: usize = 0;
    var index: usize = 0;
    while (index + 3 < pixels.len) : (index += 4) {
        var weak = true;
        for (0..3) |other| {
            if (other != lane and pixels[index + other] > 90) weak = false;
        }
        if (pixels[index + lane] > 150 and weak) count += 1;
    }
    return count;
}

fn styleOverlay(device: *headless.HeadlessDevice) !*hud_dvui.HudOverlay {
    return hud_dvui.HudOverlay.create(allocator, device.device, device.queue, world_renderer.target_format, true) catch |err| {
        std.debug.print("no HUD overlay ({s}); skipping\n", .{@errorName(err)});
        return error.SkipZigTest;
    };
}

test "a Label's outline is drawn around the text in its own colour, on screen and over an entity" {
    const device = try headless.sharedDevice();
    const overlay = try styleOverlay(device);
    defer overlay.destroy();
    project_fonts.reset();

    for ([_]bool{ false, true }) |world_space| {
        var plain_world = try styledWorld(styledLabel("HP 99"), world_space);
        defer plain_world.deinit();
        const plain = try renderSized(device, overlay, &plain_world);
        defer allocator.free(plain);

        var outlined = styledLabel("HP 99");
        outlined.outline = 8;
        outlined.outline_color = .{ 1, 0, 0, 1 };
        var outlined_world = try styledWorld(outlined, world_space);
        defer outlined_world.deinit();
        const pixels = try renderSized(device, overlay, &outlined_world);
        defer allocator.free(pixels);

        const before = dominantPixels(plain, 0);
        const after = dominantPixels(pixels, 0);
        std.debug.print("hud style: outline ({s}) red pixels {d} -> {d}\n", .{ if (world_space) "world" else "screen", before, after });
        try std.testing.expect(after > before + 150);
    }
}

/// How much of `label` a picture shows, in pixels of its (red) words, over a
/// thing `x` metres to the side.
fn redShown(device: *headless.HeadlessDevice, overlay: *hud_dvui.HudOverlay, label: components.Label, x: f32) !usize {
    var world = try styledWorldAt(label, true, x);
    defer world.deinit();
    const pixels = try renderSized(device, overlay, &world);
    defer allocator.free(pixels);
    return dominantPixels(pixels, 0);
}

test "a name over a thing outside the picture is cut in half at the edge, and whole with keep_inside" {
    const device = try headless.sharedDevice();
    const overlay = try styleOverlay(device);
    defer overlay.destroy();
    project_fonts.reset();

    var name = styledLabel("Mushroom");
    name.color = .{ 1, 0, 0, 1 };
    const whole = try redShown(device, overlay, name, 0);
    const cut = try redShown(device, overlay, name, -40);
    name.keep_inside = true;
    const middle = try redShown(device, overlay, name, 0);
    const left = try redShown(device, overlay, name, -40);
    const right = try redShown(device, overlay, name, 40);
    std.debug.print("hud keep_inside: {d} red pixels whole, {d} cut at the edge; kept inside {d} left, {d} right\n", .{ whole, cut, left, right });
    try std.testing.expect(whole > 400);
    try std.testing.expect(cut * 10 < whole * 7);
    try std.testing.expectEqual(whole, middle);
    // Letters on another pixel are smoothed a little differently.
    for ([_]usize{ left, right }) |shown| try std.testing.expect(shown * 100 > whole * 96);
}

test "a Label's shadow falls down and to the right in its own colour" {
    const device = try headless.sharedDevice();
    const overlay = try styleOverlay(device);
    defer overlay.destroy();
    project_fonts.reset();

    for ([_]bool{ false, true }) |world_space| {
        var plain_world = try styledWorld(styledLabel("HP 99"), world_space);
        defer plain_world.deinit();
        const plain = try renderSized(device, overlay, &plain_world);
        defer allocator.free(plain);

        var shadowed = styledLabel("HP 99");
        shadowed.shadow = 12;
        shadowed.shadow_color = .{ 0, 1, 0, 1 };
        var shadowed_world = try styledWorld(shadowed, world_space);
        defer shadowed_world.deinit();
        const pixels = try renderSized(device, overlay, &shadowed_world);
        defer allocator.free(pixels);

        const before = dominantPixels(plain, 1);
        const after = dominantPixels(pixels, 1);
        std.debug.print("hud style: shadow ({s}) green pixels {d} -> {d}\n", .{ if (world_space) "world" else "screen", before, after });
        try std.testing.expect(after > before + 150);

        // Down and to the right: the green centroid sits below and right of
        // the white text's.
        const text_centre = centroid(pixels, isWhite);
        const shadow_centre = centroid(pixels, isGreen);
        try std.testing.expect(shadow_centre[0] > text_centre[0]);
        try std.testing.expect(shadow_centre[1] > text_centre[1]);
    }
}

test "an Image whose texture leaves the project draws its tint, never the file" {
    // A screen's `Image.texture` is a string a `ui/*.json` wrote; the HUD
    // joined it to the asset root and read it, so `../secret.png` put a file
    // from NEXT TO the project on screen (docs/ASSETS.md -> "External files").
    // No GPU needed: this is the path the draw reads, or none.
    const inside = (try hud_dvui.imagePath(allocator, "root", "assets/ui/logo.png")).?;
    defer allocator.free(inside);
    try std.testing.expect(std.mem.endsWith(u8, inside, "logo.png"));
    for ([_][]const u8{ "../secret.png", "assets/../../secret.png", "..\\secret.png", "/etc/passwd", "C:\\secret.png" }) |texture| {
        if (try hud_dvui.imagePath(allocator, "root", texture)) |path| {
            defer allocator.free(path);
            std.debug.print("\nthe Image \"{s}\" reads \"{s}\"\n", .{ texture, path });
            return error.TestExpectedEqual;
        }
    }
    try std.testing.expect((try hud_dvui.imagePath(allocator, "", "assets/x.png")) == null);
    try std.testing.expect((try hud_dvui.imagePath(allocator, "root", "")) == null);
}

test "an Image and a Panel draw a picture longer than a texture may be, its frame counted in its own pixels" {
    const device = try headless.sharedDevice();
    const overlay = hud_dvui.HudOverlay.create(allocator, device.device, device.queue, world_renderer.target_format, true) catch return error.SkipZigTest;
    defer overlay.destroy();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(std.testing.io, &root_buffer);
    overlay.asset_root = root_buffer[0..root_len];
    // Blue, with 64 red pixels at either end: 32 once it is halved.
    const long = 16_384;
    const high = 256;
    const picture = try allocator.alloc([4]u8, long * high);
    defer allocator.free(picture);
    for (picture, 0..) |*pixel, index| pixel.* = if (index % long < 64 or index % long >= long - 64) .{ 255, 0, 0, 255 } else .{ 0, 0, 255, 255 };
    const encoded = try png.encodeRgba(allocator, long, high, std.mem.sliceAsBytes(picture));
    defer allocator.free(encoded);
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "long.png", .data = encoded });

    const half = @as(f32, @floatFromInt(width)) / 2;
    const high_box: f32 = @floatFromInt(height);
    const nodes = [_]ui_layout.Node{
        .{ .kind = .image, .rect = .{ .x = 0, .y = 0, .w = half, .h = high_box }, .color = .{ 1, 1, 1, 1 }, .texture = "long.png", .fit = .stretch },
        .{ .kind = .panel, .rect = .{ .x = half, .y = 0, .w = half, .h = high_box }, .color = .{ 0, 0, 0, 0 }, .texture = "long.png", .image_slice = 64, .image_inset = 40 },
    };
    var target = try world_renderer.ColorTarget.create(device.device, width, height);
    defer target.deinit();
    for (0..3) |_| overlay.drawScreens(&nodes, target.view, width, height);
    try std.testing.expectEqual(@as(u64, 1), overlay.image_reads);
    // What it holds is told by its file, not as letters (`zigame perf`).
    var arena: std.heap.ArenaAllocator = .init(allocator);
    defer arena.deinit();
    var list: held_memory.List = .init(arena.allocator());
    try held_memory.screens(&list, overlay);
    try std.testing.expectEqualStrings("long.png", list.held.items[0].name);
    try std.testing.expectEqual(@as(u32, long / 2), list.held.items[0].about.texture.width);
    try std.testing.expectEqual(@as(u64, long / 2 * high / 2 * 4), list.held.items[0].room.beside);
    const pixels = try headless.readback(allocator, device.instance, device.device, device.queue, &target);
    defer allocator.free(pixels);
    const at = struct {
        fn pixel(all: []const u8, x: u32, y: u32) [4]u8 {
            return all[(y * width + x) * 4 ..][0..4].*;
        }
    }.pixel;
    const middle = at(pixels, width / 4, height / 2);
    try std.testing.expect(middle[2] > 200 and middle[0] < 60);
    // The panel's border, 40 wide, is the picture's own 64 red pixels and no more.
    const inside = at(pixels, width / 2 + 36, height / 2);
    const past = at(pixels, width / 2 + 60, height / 2);
    try std.testing.expect(inside[0] > 200 and inside[2] < 60);
    try std.testing.expect(past[2] > 200 and past[0] < 60);
}

test "two Images show their own pictures, and a still screen reads each file once" {
    // dvui caches an imageFile texture by the bytes' ADDRESS, and the HUD read
    // each file every frame and freed it after the draw: a 16 MB read sixty
    // times a second, and a second image whose bytes landed where the first's
    // had been drawn with the first one's texture.
    const device = try headless.sharedDevice();
    const overlay = hud_dvui.HudOverlay.create(allocator, device.device, device.queue, world_renderer.target_format, true) catch return error.SkipZigTest;
    defer overlay.destroy();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(std.testing.io, &root_buffer);
    overlay.asset_root = root_buffer[0..root_len];
    const side = 8;
    for ([_]struct { name: []const u8, rgba: [4]u8 }{
        .{ .name = "red.png", .rgba = .{ 255, 0, 0, 255 } },
        .{ .name = "blue.png", .rgba = .{ 0, 0, 255, 255 } },
    }) |picture| {
        var pixels: [side * side * 4]u8 = undefined;
        var index: usize = 0;
        while (index < pixels.len) : (index += 4) pixels[index..][0..4].* = picture.rgba;
        const encoded = try png.encodeRgba(allocator, side, side, &pixels);
        defer allocator.free(encoded);
        try tmp.dir.writeFile(std.testing.io, .{ .sub_path = picture.name, .data = encoded });
    }
    const half = @as(f32, @floatFromInt(width)) / 2;
    const nodes = [_]ui_layout.Node{
        .{ .kind = .image, .rect = .{ .x = 0, .y = 0, .w = half, .h = @floatFromInt(height) }, .color = .{ 1, 1, 1, 1 }, .texture = "red.png", .fit = .stretch },
        .{ .kind = .image, .rect = .{ .x = half, .y = 0, .w = half, .h = @floatFromInt(height) }, .color = .{ 1, 1, 1, 1 }, .texture = "blue.png", .fit = .stretch },
    };
    var target = try world_renderer.ColorTarget.create(device.device, width, height);
    defer target.deinit();
    for (0..5) |_| overlay.drawScreens(&nodes, target.view, width, height);
    try std.testing.expectEqual(@as(u64, 2), overlay.image_reads);

    const pixels = try headless.readback(allocator, device.instance, device.device, device.queue, &target);
    defer allocator.free(pixels);
    const row: u32 = height / 2;
    const left = pixels[(row * width + width / 4) * 4 ..][0..4];
    const right = pixels[(row * width + width / 4 * 3) * 4 ..][0..4];
    try std.testing.expect(left[0] > 200 and left[2] < 60);
    try std.testing.expect(right[2] > 200 and right[0] < 60);
}

/// What of a frame that was empty has something on it: left, top, width, height.
fn drawnBox(pixels: []const u8) [4]u32 {
    var from = [2]u32{ width, height };
    var to = [2]u32{ 0, 0 };
    for (0..height) |y| for (0..width) |x| {
        // Where a picture is cut, the first pixel is half one stripe and half the next.
        if (@max(pixels[(y * width + x) * 4], pixels[(y * width + x) * 4 + 1], pixels[(y * width + x) * 4 + 2]) < 60) continue;
        from = .{ @min(from[0], @as(u32, @intCast(x))), @min(from[1], @as(u32, @intCast(y))) };
        to = .{ @max(to[0], @as(u32, @intCast(x + 1))), @max(to[1], @as(u32, @intCast(y + 1))) };
    };
    return .{ from[0], from[1], to[0] -| from[0], to[1] -| from[1] };
}

/// Which of the stripes' colours a pixel has: r, g, b or w.
fn letterAt(pixels: []const u8, x: usize, y: usize) u8 {
    const pixel = pixels[(y * width + x) * 4 ..][0..4];
    if (pixel[0] > 150 and pixel[1] > 150 and pixel[2] > 150) return 'w';
    return if (pixel[0] > 150) 'r' else if (pixel[1] > 150) 'g' else if (pixel[2] > 150) 'b' else '.';
}

test "a picture fills its box as its fit says, and an Image that is contain keeps its own size in a bigger one" {
    const device = try headless.sharedDevice();
    const overlay = hud_dvui.HudOverlay.create(allocator, device.device, device.queue, world_renderer.target_format, true) catch return error.SkipZigTest;
    defer overlay.destroy();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    overlay.asset_root = root_buffer[0..try tmp.dir.realPath(std.testing.io, &root_buffer)];
    // Four stripes, twice as wide as it is tall.
    const stripes = [4][4]u8{ .{ 255, 0, 0, 255 }, .{ 0, 255, 0, 255 }, .{ 0, 0, 255, 255 }, .{ 255, 255, 255, 255 } };
    var picture: [16 * 8 * 4]u8 = undefined;
    for (0..8) |y| for (0..16) |x| {
        picture[(y * 16 + x) * 4 ..][0..4].* = stripes[x / 4];
    };
    const encoded = try png.encodeRgba(allocator, 16, 8, &picture);
    defer allocator.free(encoded);
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "stripes.png", .data = encoded });

    const big = ui_layout.Rect{ .x = 20, .y = 30, .w = 96, .h = 96 };
    const small = ui_layout.Rect{ .x = 20, .y = 30, .w = 8, .h = 8 };
    for ([_]struct { rect: ui_layout.Rect, fit: components.ui_common.Fit, most: f32 = 0, seen: [4]u32, colours: []const u8 }{
        .{ .rect = big, .fit = .stretch, .seen = .{ 20, 30, 96, 96 }, .colours = "rgbw" },
        .{ .rect = small, .fit = .stretch, .seen = .{ 20, 30, 8, 8 }, .colours = "rgbw" },
        // Its middle, and nothing of it past the box.
        .{ .rect = big, .fit = .cover, .seen = .{ 20, 30, 96, 96 }, .colours = "gb" },
        .{ .rect = small, .fit = .cover, .seen = .{ 20, 30, 8, 8 }, .colours = "gb" },
        // An icon goes as far as its box does. An Image keeps its own size in a window of
        // 1080p, and has twice that in one of 4K.
        .{ .rect = big, .fit = .contain, .seen = .{ 20, 54, 96, 48 }, .colours = "rgbw" },
        .{ .rect = big, .fit = .contain, .most = 1, .seen = .{ 20, 30, 16, 8 }, .colours = "rgbw" },
        .{ .rect = big, .fit = .contain, .most = 2, .seen = .{ 20, 30, 32, 16 }, .colours = "rgbw" },
        .{ .rect = small, .fit = .contain, .most = 2, .seen = .{ 20, 30, 8, 4 }, .colours = "rgbw" },
    }, 0..) |case, number| {
        errdefer std.debug.print("\ncase {d}: {t}\n", .{ number, case.fit });
        var target = try world_renderer.ColorTarget.create(device.device, width, height);
        defer target.deinit();
        const nodes = [_]ui_layout.Node{.{ .kind = .image, .rect = case.rect, .color = .{ 1, 1, 1, 1 }, .texture = "stripes.png", .fit = case.fit, .most = case.most }};
        overlay.drawScreens(&nodes, target.view, width, height);
        const pixels = try headless.readback(allocator, device.instance, device.device, device.queue, &target);
        defer allocator.free(pixels);
        try std.testing.expectEqual(case.seen, drawnBox(pixels));
        for (case.colours, 0..) |colour, stripe| {
            const x = case.seen[0] + case.seen[2] * (2 * stripe + 1) / (2 * case.colours.len);
            try std.testing.expectEqual(colour, letterAt(pixels, x, case.seen[1] + case.seen[3] / 2));
        }
    }
}

test "a picture is cut at the round corners of its box, an Image's and a Panel's, and as smoothly as a box" {
    const device = try headless.sharedDevice();
    const overlay = hud_dvui.HudOverlay.create(allocator, device.device, device.queue, world_renderer.target_format, true) catch return error.SkipZigTest;
    defer overlay.destroy();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    overlay.asset_root = root_buffer[0..try tmp.dir.realPath(std.testing.io, &root_buffer)];
    var red: [8 * 8 * 4]u8 = undefined;
    for (0..8 * 8) |index| red[index * 4 ..][0..4].* = .{ 255, 0, 0, 255 };
    const encoded = try png.encodeRgba(allocator, 8, 8, &red);
    defer allocator.free(encoded);
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "red.png", .data = encoded });

    for ([_]struct { kind: ui_layout.Kind, fit: components.ui_common.Fit = .stretch }{
        .{ .kind = .image, .fit = .stretch },
        .{ .kind = .image, .fit = .cover },
        .{ .kind = .image, .fit = .contain },
        .{ .kind = .panel },
    }) |case| {
        errdefer std.debug.print("\n{t}, {t}\n", .{ case.kind, case.fit });
        var target = try world_renderer.ColorTarget.create(device.device, width, height);
        defer target.deinit();
        const nodes = [_]ui_layout.Node{.{ .kind = case.kind, .rect = .{ .x = 20, .y = 30, .w = 64, .h = 64 }, .color = .{ 1, 1, 1, 0 }, .texture = "red.png", .fit = case.fit, .radius = 32 }};
        overlay.drawScreens(&nodes, target.view, width, height);
        const pixels = try headless.readback(allocator, device.instance, device.device, device.queue, &target);
        defer allocator.free(pixels);
        for ([_][2]usize{ .{ 52, 62 }, .{ 52, 31 }, .{ 52, 92 }, .{ 21, 62 }, .{ 82, 62 } }) |at| {
            try std.testing.expect(pixels[(at[1] * width + at[0]) * 4] > 240);
        }
        for ([_][2]usize{ .{ 22, 32 }, .{ 81, 32 }, .{ 22, 91 }, .{ 81, 91 } }) |at| {
            try std.testing.expectEqual(0, pixels[(at[1] * width + at[0]) * 4]);
        }
        // Round without stairs: many a pixel of the edge is part of it and part of what is behind.
        var soft: usize = 0;
        for (0..width * height) |index| if (pixels[index * 4] > 20 and pixels[index * 4] < 235) {
            soft += 1;
        };
        try std.testing.expect(soft > 40);
    }
}

test "a text with half a letter in it is drawn, on a label and on a screen" {
    // What a script writes when it cuts a line by bytes (`line:sub(2)`): the
    // rest of a letter whose beginning is gone.
    const device = try headless.sharedDevice();
    const overlay = try styleOverlay(device);
    defer overlay.destroy();
    project_fonts.reset();

    var empty_world = World.init(allocator);
    defer empty_world.deinit();
    const empty = try renderHud(device, overlay, &empty_world);
    defer allocator.free(empty);
    for ([_][]const u8{ "\x9Fривет", "При\xD0 128", "Score \xF0\x9F\x8E 128", "\xFF\xFE", "128 \xE0\xB8" }) |broken| {
        var world = World.init(allocator);
        defer world.deinit();
        var label = components.Label{ .size = 96, .anchor = .top_left };
        label.setText(broken);
        try world.setComponent(try world.createNamedEntity("Readout"), components.Label, label);
        const pixels = try renderHud(device, overlay, &world);
        defer allocator.free(pixels);
        try std.testing.expect(inkedPixels(pixels, empty) > 50);

        const nodes = [_]ui_layout.Node{.{
            .kind = .text,
            .rect = .{ .x = 8, .y = 8, .w = width - 16, .h = 48 },
            .text = broken,
            .text_size = 32,
            .text_color = .{ 1, 1, 1, 1 },
        }};
        var target = try world_renderer.ColorTarget.create(device.device, width, height);
        defer target.deinit();
        for (0..2) |_| overlay.drawScreens(&nodes, target.view, width, height);

        // The same in the lines the layout breaks it into, and in the pieces of a marked one.
        var page = try Page.init(width, height);
        defer page.deinit();
        for ([_]bool{ false, true }) |is_rich| {
            var words = components.Text{ .size = .{ 90, 45, 0, 0 }, .text_size = 90, .wrap = true, .rich = is_rich };
            words.setText(broken);
            _ = try page.add(if (is_rich) "Marked" else "Plain", page.root, words);
        }
        overlay.drawScreens(try page.layOut(), target.view, width, height);
    }
}

test "a bold Label inks more of the frame than a regular one" {
    const device = try headless.sharedDevice();
    const overlay = try styleOverlay(device);
    defer overlay.destroy();
    project_fonts.reset();

    var empty_world = World.init(allocator);
    defer empty_world.deinit();
    const empty = try renderSized(device, overlay, &empty_world);
    defer allocator.free(empty);

    var regular_world = try styledWorld(styledLabel("Heavy Metal"), false);
    defer regular_world.deinit();
    const regular = try renderSized(device, overlay, &regular_world);
    defer allocator.free(regular);

    var bold = styledLabel("Heavy Metal");
    bold.weight = .bold;
    var bold_world = try styledWorld(bold, false);
    defer bold_world.deinit();
    const heavy = try renderSized(device, overlay, &bold_world);
    defer allocator.free(heavy);

    const regular_ink = inkedPixels(regular, empty);
    const bold_ink = inkedPixels(heavy, empty);
    std.debug.print("hud style: regular inked {d}, bold inked {d}\n", .{ regular_ink, bold_ink });
    try std.testing.expect(regular_ink > 200);
    // Geist Bold's strokes are visibly wider; a tenth more ink is a floor far
    // below what it measures, and far above what a rounding difference makes.
    try std.testing.expect(bold_ink * 10 > regular_ink * 11);
}

test "a bold mono Label or Text resolves to an embedded Geist Mono face without a fallback warning, and inks wider than regular" {
    const device = try headless.sharedDevice();
    const overlay = try styleOverlay(device);
    defer overlay.destroy();
    project_fonts.reset();

    const mono_bold = hud_dvui.styledFont("mono", 24, true);
    var embedded = false;
    for (@import("dvui_ds").tokens.embeddedFonts()) |source| {
        if (std.mem.eql(u8, source.familyName(), mono_bold.familyName()) and source.weight == mono_bold.weight) {
            embedded = true;
        }
    }
    try std.testing.expect(embedded);

    var empty_world = World.init(allocator);
    defer empty_world.deinit();
    const empty = try renderSized(device, overlay, &empty_world);
    defer allocator.free(empty);

    var regular_label = styledLabel("01:23.45");
    regular_label.setFont("mono");
    var regular_world = try styledWorld(regular_label, false);
    defer regular_world.deinit();
    const regular = try renderSized(device, overlay, &regular_world);
    defer allocator.free(regular);

    var bold_label = styledLabel("01:23.45");
    bold_label.setFont("mono");
    bold_label.weight = .bold;
    var bold_world = try styledWorld(bold_label, false);
    defer bold_world.deinit();
    const heavy = try renderSized(device, overlay, &bold_world);
    defer allocator.free(heavy);

    const regular_ink = inkedPixels(regular, empty);
    const bold_ink = inkedPixels(heavy, empty);
    try std.testing.expect(bold_ink > regular_ink);
}

fn isWhite(pixel: []const u8) bool {
    return pixel[0] > 200 and pixel[1] > 200 and pixel[2] > 200;
}

fn isGreen(pixel: []const u8) bool {
    return pixel[1] > 150 and pixel[0] < 90 and pixel[2] < 90;
}

/// The mean position of the pixels `wanted` picks, in the frame's pixels.
fn centroid(pixels: []const u8, comptime wanted: fn ([]const u8) bool) [2]f32 {
    var sum: [2]f64 = .{ 0, 0 };
    var count: f64 = 0;
    var index: usize = 0;
    while (index + 3 < pixels.len) : (index += 4) {
        if (!wanted(pixels[index .. index + 4])) continue;
        const pixel = index / 4;
        sum[0] += @floatFromInt(pixel % style_width);
        sum[1] += @floatFromInt(pixel / style_width);
        count += 1;
    }
    if (count == 0) return .{ 0, 0 };
    return .{ @floatCast(sum[0] / count), @floatCast(sum[1] / count) };
}

comptime {
    _ = camera_mod;
}

test "every font zigame bundles draws, each in a face of its own" {
    const bundled = @import("../project/bundled_fonts.zig");
    if (!bundled.carried) return error.SkipZigTest;
    const device = try headless.sharedDevice();
    const overlay = hud_dvui.HudOverlay.create(
        allocator,
        device.device,
        device.queue,
        world_renderer.target_format,
        true,
    ) catch |err| {
        std.debug.print("no HUD overlay ({s}); skipping\n", .{@errorName(err)});
        return error.SkipZigTest;
    };
    defer overlay.destroy();

    // Registered as a project that copied them in has them: by name, the
    // embedded bytes (never freed, as the registry needs).
    project_fonts.reset();
    defer project_fonts.reset();
    for (bundled.all) |*font| try project_fonts.add(font.name, font.ttf);

    var empty_world = World.init(allocator);
    defer empty_world.deinit();
    const empty = try renderHud(device, overlay, &empty_world);
    defer allocator.free(empty);
    var sans_world = try labelWorld("sans");
    defer sans_world.deinit();
    const sans = try renderHud(device, overlay, &sans_world);
    defer allocator.free(sans);

    var renders: [bundled.all.len][]u8 = undefined;
    var made: usize = 0;
    defer for (renders[0..made]) |pixels| allocator.free(pixels);
    for (bundled.all, 0..) |*font, index| {
        var world = try labelWorld(font.name);
        defer world.deinit();
        renders[index] = try renderHud(device, overlay, &world);
        made += 1;
        const ink = inkedPixels(renders[index], empty);
        const from_sans = differingBytes(renders[index], sans);
        std.debug.print("bundled font {s}: {d} inked, {d} bytes differ from sans\n", .{ font.name, ink, from_sans });
        try std.testing.expect(ink > 50);
        try std.testing.expect(from_sans > 100);
    }
    // No two of them land on the same face.
    for (renders, 0..) |left, i| {
        for (renders[i + 1 ..], i + 1..) |right, j| {
            if (differingBytes(left, right) <= 100) {
                std.debug.print("{s} and {s} draw alike\n", .{ bundled.all[i].name, bundled.all[j].name });
                return error.TestUnexpectedResult;
            }
        }
    }
}
