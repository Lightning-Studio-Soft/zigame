//! `gpu/hud.zig` with no device: anchors, the 1080p scale rule and the rounding
//! that keeps the font cache from re-baking every frame.
const std = @import("std");
const hud = @import("hud.zig");
const World = @import("../ecs/world.zig").World;
const components = @import("../components/mod.zig");

const Label = components.Label;

fn labelWith(text: []const u8, anchor: components.Anchor) Label {
    var label = Label{ .anchor = anchor };
    label.setText(text);
    return label;
}

test "the nine anchors land on the nine points of the frame" {
    const cases = [_]struct { anchor: components.Anchor, x: f32, y: f32 }{
        .{ .anchor = .top_left, .x = 0, .y = 0 },
        .{ .anchor = .top, .x = 640, .y = 0 },
        .{ .anchor = .top_right, .x = 1280, .y = 0 },
        .{ .anchor = .left, .x = 0, .y = 360 },
        .{ .anchor = .center, .x = 640, .y = 360 },
        .{ .anchor = .right, .x = 1280, .y = 360 },
        .{ .anchor = .bottom_left, .x = 0, .y = 720 },
        .{ .anchor = .bottom, .x = 640, .y = 720 },
        .{ .anchor = .bottom_right, .x = 1280, .y = 720 },
    };
    for (cases) |case| {
        const label = labelWith("x", case.anchor);
        const item = hud.itemFor(&label, 1280, 720).?;
        try std.testing.expectEqual(case.x, item.x);
        try std.testing.expectEqual(case.y, item.y);
        // The text box is aligned the same way, so a label pinned to a corner
        // always grows *into* the frame.
        try std.testing.expectEqual(case.x / 1280.0, item.align_x);
        try std.testing.expectEqual(case.y / 720.0, item.align_y);
    }
}

test "size and offset are pixels at 1080p, scaled by the target height" {
    var label = labelWith("Score: 3", .top_left);
    label.size = 28;
    label.offset = .{ 24, 16, 0, 0 };

    // 1080 tall: authored pixels are real pixels.
    const full = hud.itemFor(&label, 1920, 1080).?;
    try std.testing.expectEqual(@as(u16, 28), full.size_px);
    try std.testing.expectEqual(@as(f32, 24), full.x);
    try std.testing.expectEqual(@as(f32, 16), full.y);

    // Half as tall: everything halves, including the offset.
    const half = hud.itemFor(&label, 960, 540).?;
    try std.testing.expectEqual(@as(u16, 14), half.size_px);
    try std.testing.expectEqual(@as(f32, 12), half.x);
    try std.testing.expectEqual(@as(f32, 8), half.y);

    // A 640x360 preview is a third.
    const preview = hud.itemFor(&label, 640, 360).?;
    try std.testing.expectEqual(@as(u16, 9), preview.size_px); // round(28/3) = 9
}

test "the offset pushes away from any anchor in screen directions" {
    // +x is right and +y is down whatever the anchor, so a bottom-right label
    // is nudged inwards with negative values.
    var label = labelWith("01:23", .bottom_right);
    label.offset = .{ -24, -24, 0, 0 };
    const item = hud.itemFor(&label, 1920, 1080).?;
    try std.testing.expectEqual(@as(f32, 1896), item.x);
    try std.testing.expectEqual(@as(f32, 1056), item.y);
}

test "the font size is a whole number of pixels" {
    var label = labelWith("x", .center);
    label.size = 28;
    // 28 * 700/1080 = 18.148…
    const item = hud.itemFor(&label, 1000, 700).?;
    try std.testing.expectEqual(@as(u16, 18), item.size_px);
    try std.testing.expectEqual(@as(f32, @floatFromInt(item.size_px)), @round(@as(f32, @floatFromInt(item.size_px))));
}

test "a line that keeps itself inside slides in from every edge, its outline too; any other stays where it was" {
    const words = [2]f32{ 200, 40 };
    // A name tag: centred on its point, above it.
    var tag: hud.Item = .{ .text = "Red mushroom", .x = 0, .y = 0, .align_x = 0.5, .align_y = 1, .size_px = 28, .color = .{ 1, 1, 1, 1 }, .font = "sans" };
    for ([_]struct { point: [2]f32, off: [2]f32, on: [2]f32 }{
        .{ .point = .{ 640, 360 }, .off = .{ 540, 320 }, .on = .{ 540, 320 } },
        .{ .point = .{ 0, 360 }, .off = .{ -100, 320 }, .on = .{ 5, 320 } },
        .{ .point = .{ 1280, 360 }, .off = .{ 1180, 320 }, .on = .{ 1075, 320 } },
        .{ .point = .{ 640, 0 }, .off = .{ 540, -40 }, .on = .{ 540, 5 } },
        .{ .point = .{ 640, 720 }, .off = .{ 540, 680 }, .on = .{ 540, 675 } },
    }) |case| {
        tag.x, tag.y = case.point;
        tag.keep_inside = false;
        try std.testing.expectEqual(case.off, hud.corner(tag, words, 5, 1280, 720));
        tag.keep_inside = true;
        try std.testing.expectEqual(case.on, hud.corner(tag, words, 5, 1280, 720));
    }
    // Wider than the picture: its start shows.
    try std.testing.expectEqual([2]f32{ 5, 675 }, hud.corner(tag, .{ 2000, 40 }, 5, 1280, 720));

    // The component's own switch reaches the item, and is off to begin with.
    var label = labelWith("Red mushroom", .top);
    try std.testing.expect(!hud.itemFor(&label, 1280, 720).?.keep_inside);
    label.keep_inside = true;
    try std.testing.expect(hud.itemFor(&label, 1280, 720).?.keep_inside);
}

test "hidden, empty and vanishingly small labels draw nothing" {
    var hidden = labelWith("x", .center);
    hidden.visible = false;
    try std.testing.expect(hud.itemFor(&hidden, 1280, 720) == null);

    const empty = Label{};
    try std.testing.expect(hud.itemFor(&empty, 1280, 720) == null);

    var tiny = labelWith("x", .center);
    tiny.size = 1; // 1 px at 1080p is sub-pixel in a 200 px preview
    try std.testing.expect(hud.itemFor(&tiny, 320, 200) == null);
}

test "collect walks the world and skips what does not draw" {
    const allocator = std.testing.allocator;
    var world = World.init(allocator);
    defer world.deinit();

    const score = try world.createNamedEntity("Score");
    try world.setComponent(score, Label, labelWith("Score: 3", .top_left));
    const hidden = try world.createNamedEntity("Hidden");
    var off = labelWith("nope", .center);
    off.visible = false;
    try world.setComponent(hidden, Label, off);
    const timer = try world.createNamedEntity("Timer");
    var clock = labelWith("01:23", .bottom_right);
    clock.setFont("mono");
    try world.setComponent(timer, Label, clock);
    // An entity with no Label at all.
    _ = try world.createNamedEntity("Nothing");

    var items: std.ArrayList(hud.Item) = .empty;
    defer items.deinit(allocator);
    try hud.collect(allocator, &world, 1280, 720, &items);

    try std.testing.expectEqual(@as(usize, 2), items.items.len);
    try std.testing.expectEqualStrings("Score: 3", items.items[0].text);
    try std.testing.expectEqualStrings(components.builtin_sans, items.items[0].font);
    try std.testing.expectEqualStrings("01:23", items.items[1].text);
    try std.testing.expectEqualStrings(components.builtin_mono, items.items[1].font);

    // Collecting again appends: the caller owns the list.
    try hud.collect(allocator, &world, 1280, 720, &items);
    try std.testing.expectEqual(@as(usize, 4), items.items.len);
}

test "a world with no labels and a zero-sized target cost nothing" {
    const allocator = std.testing.allocator;
    var world = World.init(allocator);
    defer world.deinit();
    var items: std.ArrayList(hud.Item) = .empty;
    defer items.deinit(allocator);

    try hud.collect(allocator, &world, 1280, 720, &items);
    try std.testing.expectEqual(@as(usize, 0), items.items.len);

    const entity = try world.createNamedEntity("Score");
    try world.setComponent(entity, Label, labelWith("Score: 3", .top_left));
    try hud.collect(allocator, &world, 0, 0, &items);
    try std.testing.expectEqual(@as(usize, 0), items.items.len);
}

test "weight, outline and shadow reach the item, scaled like size and never below a pixel" {
    var label = labelWith("HP", .top_left);
    label.size = 54;
    label.weight = .bold;
    label.outline = 4;
    label.outline_color = .{ 1, 0, 0, 1 };
    label.shadow = 6;
    label.shadow_color = .{ 0, 1, 0, 0.5 };

    // At 1080 tall the authored pixels are the drawn pixels.
    const full = hud.itemFor(&label, 1920, 1080).?;
    try std.testing.expect(full.bold);
    try std.testing.expectEqual(@as(f32, 4), full.outline);
    try std.testing.expectEqual(@as(f32, 6), full.shadow);
    try std.testing.expectEqual(@as(f32, 1), full.outline_color[0]);
    try std.testing.expectEqual(@as(f32, 0.5), full.shadow_color[3]);

    // Half the height is half the stroke, like the text itself.
    const half = hud.itemFor(&label, 960, 540).?;
    try std.testing.expectEqual(@as(f32, 2), half.outline);
    try std.testing.expectEqual(@as(f32, 3), half.shadow);

    // A small preview rounds a thin outline UP to one pixel rather than to
    // nothing: an outline someone asked for must not vanish in the editor.
    const small = hud.itemFor(&label, 480, 180).?;
    try std.testing.expectEqual(@as(f32, 1), small.outline);
    try std.testing.expectEqual(@as(f32, 1), small.shadow);

    // Unstyled is unstyled.
    const plain = labelWith("HP", .top_left);
    const bare = hud.itemFor(&plain, 1920, 1080).?;
    try std.testing.expect(!bare.bold);
    try std.testing.expectEqual(@as(f32, 0), bare.outline);
    try std.testing.expectEqual(@as(f32, 0), bare.shadow);
}

test "larger words grow from where they are pinned, and stop at the edge of the picture" {
    var score = labelWith("Score: 3", .top_left);
    score.size = 28;
    score.offset = .{ 24, 16, 0, 0 };
    const plain = hud.itemFor(&score, 1920, 1080).?;
    const large = hud.itemLarger(&score, 1920, 1080, 1.5).?;
    try std.testing.expectEqual(@as(u16, 42), large.size_px);
    // The room to the edges grows with them, so two lines under one another
    // stay apart.
    try std.testing.expectEqual(@as(f32, 36), large.x);
    try std.testing.expectEqual(@as(f32, 24), large.y);
    // Nothing asked for is nothing changed.
    try std.testing.expectEqual(plain, hud.itemLarger(&score, 1920, 1080, 1).?);
    try std.testing.expectEqual(plain, hud.itemLarger(&score, 1920, 1080, std.math.nan(f32)).?);

    // Sixty letters at 40 px are 1440 of the 1920 there are: a third larger
    // is all there is room for.
    var line = labelWith("Sixty letters: a line that is nearly as wide as the picture..", .top);
    line.size = 40;
    line.offset = .{ 0, 20, 0, 0 };
    const stretched = hud.itemLarger(&line, 1920, 1080, 2).?;
    try std.testing.expect(stretched.size_px > 48 and stretched.size_px < 54);
    // Low in the picture, from the middle: the letters grow and it stays in.
    var low = labelWith("Press Space", .center);
    low.size = 40;
    low.offset = .{ 0, 400, 0, 0 };
    const held = hud.itemLarger(&low, 1920, 1080, 2).?;
    try std.testing.expect(held.size_px > 40 and held.y + @as(f32, @floatFromInt(held.size_px)) * 0.5 <= 1080);
}

test "a world whose viewer wants larger words has every label larger, the tags over things too" {
    const allocator = std.testing.allocator;
    var world = World.init(allocator);
    defer world.deinit();
    const camera = try world.createEntity();
    try world.setComponent(camera, components.Transform, .{ .position = .{ 0, 0, 5, 1 } });
    try world.setComponent(camera, components.CameraComponent, .{});
    const pinned = try world.createEntity();
    try world.setComponent(pinned, Label, labelWith("Lives 3", .top_left));
    const over = try world.createEntity();
    try world.setComponent(over, components.Transform, .{});
    var tag = labelWith("Mira", .center);
    tag.world = true;
    try world.setComponent(over, Label, tag);
    var plain: std.ArrayList(hud.Item) = .empty;
    defer plain.deinit(allocator);
    try hud.collect(allocator, &world, 1280, 720, &plain);
    world.viewer.text = 1.5;
    var large: std.ArrayList(hud.Item) = .empty;
    defer large.deinit(allocator);
    try hud.collect(allocator, &world, 1280, 720, &large);
    try std.testing.expectEqual(@as(usize, 2), large.items.len);
    for (plain.items, large.items) |before, after| {
        const ratio = @as(f32, @floatFromInt(after.size_px)) / @as(f32, @floatFromInt(before.size_px));
        try std.testing.expect(ratio > 1.4 and ratio < 1.6);
    }
    // A tag still stands on the point it names.
    try std.testing.expectEqual(plain.items[1].x, large.items[1].x);
}
