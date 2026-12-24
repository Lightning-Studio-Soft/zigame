//! Tests of the buttons drawn between the letters (`button_pictures.zig`),
//! with a GPU: every maker's buttons are a recorded picture
//! (`tests/ui/button_pictures.png`), and a line's outline and shadow go round
//! the button in it as they go round its letters.
const std = @import("std");
const headless = @import("headless.zig");
const hud_dvui = @import("hud_dvui.zig");
const world_renderer = @import("world_renderer.zig");
const reference_picture = @import("reference_picture.zig");
const components = @import("../components/mod.zig");
const button_names = @import("../runtime/button_names.zig");
const button_run = @import("../ui/button_run.zig");
const camera_mod = @import("../scene/camera/camera.zig");
const vec = @import("../math/vec.zig");
const World = @import("../ecs/world.zig").World;

const allocator = std.testing.allocator;
const expect = std.testing.expect;

fn makeOverlay(device: *headless.HeadlessDevice) !*hud_dvui.HudOverlay {
    return hud_dvui.HudOverlay.create(allocator, device.device, device.queue, world_renderer.target_format, true) catch |err| {
        std.debug.print("no HUD overlay ({s}); skipping\n", .{@errorName(err)});
        return error.SkipZigTest;
    };
}

fn render(device: *headless.HeadlessDevice, overlay: *hud_dvui.HudOverlay, world: *const World, width: u32, height: u32) ![]u8 {
    var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    const camera = world_renderer.EntityCamera.lookingAt(vec.vec3(0, 1, 4), vec.vec3(0, 0, 0));
    return headless.renderToPixels(allocator, &renderer, device.instance, world, camera.camera(), width, height, 0, overlay);
}

/// A label of `size` pixels at 1080p, its top left corner at `x`, `y`.
fn addLabel(world: *World, text: []const u8, x: f32, y: f32, size: f32) !*components.Label {
    const entity = try world.createEntity();
    var label: components.Label = .{ .size = size, .anchor = .top_left, .offset = .{ x, y, 0, 0 } };
    label.setText(text);
    try world.setComponent(entity, components.Label, label);
    return world.getComponentMut(entity, components.Label).?;
}

/// `whole` is all of a stick or of the mouse, not one way of it.
const Button = struct { name: []const u8, negative: bool = false, whole: bool = false };

fn addButtons(world: *World, buttons: []const Button, family: button_names.Family, x: f32, y: f32, size: f32) !*components.Label {
    var line: [components.label_mod.max_text_len]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&line);
    for (buttons, 0..) |button, index| {
        if (index != 0) try writer.writeByte(' ');
        const look = if (button.whole) button_names.wholeStick(button.name, .{}).? else button_names.lookOf(button.name, button.negative, family, .{});
        try button_run.write(&writer, look);
    }
    return addLabel(world, writer.buffered(), x, y, size);
}

const face = [_]Button{ .{ .name = "south" }, .{ .name = "east" }, .{ .name = "west" }, .{ .name = "north" }, .{ .name = "back" }, .{ .name = "start" }, .{ .name = "guide" } };
const upper = [_]Button{ .{ .name = "leftshoulder" }, .{ .name = "rightshoulder" }, .{ .name = "lefttrigger" }, .{ .name = "righttrigger" }, .{ .name = "leftstick" }, .{ .name = "rightstick" } };
const sticks = [_]Button{ .{ .name = "leftx", .whole = true }, .{ .name = "leftx" }, .{ .name = "leftx", .negative = true }, .{ .name = "righty", .whole = true }, .{ .name = "righty" }, .{ .name = "righty", .negative = true } };
const cross = [_]Button{ .{ .name = "dpup" }, .{ .name = "dpdown" }, .{ .name = "dpleft" }, .{ .name = "dpright" } };
const words = [_]Button{ .{ .name = "Space" }, .{ .name = "Return" }, .{ .name = "Left Shift" }, .{ .name = "Right Ctrl" }, .{ .name = "PageDown" } };
const letters = [_]Button{ .{ .name = "W" }, .{ .name = "A" }, .{ .name = "S" }, .{ .name = "D" }, .{ .name = "F11" }, .{ .name = "Up" }, .{ .name = "Down" }, .{ .name = "Left" }, .{ .name = "Right" } };
const mouse = [_]Button{ .{ .name = "Mouse1" }, .{ .name = "Mouse2" }, .{ .name = "Mouse3" }, .{ .name = "MouseWheel" }, .{ .name = "MouseWheel", .negative = true }, .{ .name = "MouseWheel", .whole = true }, .{ .name = "MouseDX", .whole = true } };

test "button_pictures: every maker's buttons, the keys and the mouse are the recorded picture" {
    const device = try headless.sharedDevice();
    const overlay = try makeOverlay(device);
    defer overlay.destroy();
    var world = World.init(allocator);
    defer world.deinit();
    const size: f32 = 52;
    var y: f32 = 24;
    for ([_]button_names.Family{ .xbox, .playstation, .nintendo, .deck }) |family| {
        _ = try addButtons(&world, &face, family, 32, y, size);
        _ = try addButtons(&world, &upper, family, 760, y, size);
        y += 92;
    }
    _ = try addButtons(&world, &sticks, .xbox, 32, y, size);
    _ = try addButtons(&world, &cross, .xbox, 760, y, size);
    y += 92;
    _ = try addButtons(&world, &words, .keyboard, 32, y, size);
    y += 92;
    _ = try addButtons(&world, &letters, .keyboard, 32, y, size);
    _ = try addButtons(&world, &mouse, .keyboard, 980, y, size);
    y += 100;
    // In a sentence, large and small, light and dark, with an outline.
    var line: [components.label_mod.max_text_len]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&line);
    try writer.writeAll("Press ");
    try button_run.write(&writer, button_names.lookOf("Space", false, .keyboard, .{}));
    try writer.writeAll(" or ");
    try button_run.write(&writer, button_names.lookOf("south", false, .playstation, .{}));
    try writer.writeAll(" to jump");
    _ = try addLabel(&world, writer.buffered(), 32, y, 72);
    const dark = try addLabel(&world, writer.buffered(), 1100, y, 40);
    dark.color = .{ 0.05, 0.05, 0.08, 1 };
    y += 110;
    const outlined = try addLabel(&world, writer.buffered(), 32, y, 72);
    outlined.outline = 5;
    outlined.outline_color = .{ 0, 0, 0, 1 };
    const amber = try addLabel(&world, writer.buffered(), 1100, y, 28);
    amber.color = .{ 1, 0.78, 0.3, 1 };
    const pixels = try render(device, overlay, &world, 960, 540);
    defer allocator.free(pixels);
    try reference_picture.expect(.ui, "button_pictures", .{ .pixels = pixels, .width = 960, .height = 540 });
}

/// The smallest box around the pixels `wanted` picks: left, top, right, bottom.
fn boxOf(pixels: []const u8, width: u32, wanted: *const fn ([]const u8) bool) ?[4]u32 {
    var box: ?[4]u32 = null;
    for (0..pixels.len / 4) |index| {
        if (!wanted(pixels[index * 4 ..][0..4])) continue;
        const x: u32 = @intCast(index % width);
        const y: u32 = @intCast(index / width);
        const have = box orelse [4]u32{ x, y, x, y };
        box = .{ @min(have[0], x), @min(have[1], y), @max(have[2], x), @max(have[3], y) };
    }
    return box;
}

/// White, or the half white of a key's base over black or green.
fn isButton(pixel: []const u8) bool {
    return pixel[0] > 100;
}

fn isGreen(pixel: []const u8) bool {
    return pixel[1] > 150 and pixel[0] < 90 and pixel[2] < 90;
}

test "button_pictures: an outline goes round the button in a line, and a shadow falls from it" {
    const device = try headless.sharedDevice();
    const overlay = try makeOverlay(device);
    defer overlay.destroy();
    const width = 480;
    const height = 270;
    for ([_]bool{ true, false }) |outlined| {
        var world = World.init(allocator);
        defer world.deinit();
        // The button alone, so all there is to see is its own.
        const label = try addButtons(&world, &.{.{ .name = "Space" }}, .keyboard, 200, 200, 160);
        if (outlined) {
            label.outline = 24;
            label.outline_color = .{ 0, 1, 0, 1 };
        } else {
            label.shadow = 40;
            label.shadow_color = .{ 0, 1, 0, 1 };
        }
        const pixels = try render(device, overlay, &world, width, height);
        defer allocator.free(pixels);
        const button = boxOf(pixels, width, isButton) orelse return error.TestUnexpectedResult;
        const around = boxOf(pixels, width, isGreen) orelse return error.TestUnexpectedResult;
        errdefer std.debug.print("the button at {any}, the green at {any}\n", .{ button, around });
        // 24 and 40 pixels at 1080p are 6 and 10 here.
        if (outlined) {
            for (0..4) |side| {
                const out = @max(button[side], around[side]) - @min(button[side], around[side]);
                try expect(out >= 4 and out <= 9);
            }
        } else {
            try expect(around[2] >= button[2] + 7 and around[3] >= button[3] + 7);
        }
    }
}

fn differing(left: []const u8, right: []const u8) usize {
    var count: usize = 0;
    for (left, right) |one, other| {
        if (one != other) count += 1;
    }
    return count;
}

test "button_pictures: a key's word in a language written from the right stands as it is read" {
    const device = try headless.sharedDevice();
    const overlay = try makeOverlay(device);
    defer overlay.destroy();
    // No face here has the letters of either word, and draws the same box for each: where
    // the number stands is what tells them apart.
    var pictures: [3][]u8 = undefined;
    var taken: usize = 0;
    defer for (pictures[0..taken]) |pixels| allocator.free(pixels);
    for ([_][]const u8{ "\u{5D0}\u{5D1} 17", "17 \u{4E2D}\u{4E2D}", "\u{4E2D}\u{4E2D} 17" }) |word| {
        var world = World.init(allocator);
        defer world.deinit();
        var line: [components.label_mod.max_text_len]u8 = undefined;
        var writer: std.Io.Writer = .fixed(&line);
        try button_run.write(&writer, .{ .legend = word });
        _ = try addLabel(&world, writer.buffered(), 100, 200, 160);
        pictures[taken] = try render(device, overlay, &world, 480, 270);
        taken += 1;
    }
    const apart = differing(pictures[1], pictures[2]);
    try expect(apart > 200);
    try expect(differing(pictures[0], pictures[1]) * 20 < apart);
}
