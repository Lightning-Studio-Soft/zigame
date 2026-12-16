//! The free checks (`check.zig`) on pictures made here: a subject drawn as a
//! solid box on transparency, at the sizes and scales each rule is about.
const std = @import("std");
const check = @import("check.zig");
const png = @import("../image/png.zig");

const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

/// A `width`x`height` transparent picture with solid boxes in it.
fn picture(allocator: std.mem.Allocator, width: u32, height: u32, boxes: []const check.Box, background: u8) ![]u8 {
    const pixels = try allocator.alloc(u8, @as(usize, width) * height * 4);
    defer allocator.free(pixels);
    @memset(pixels, 0);
    var i: usize = 0;
    while (i < pixels.len) : (i += 4) pixels[i + 3] = background;
    for (boxes) |box| {
        var y = box.top;
        while (y < box.bottom) : (y += 1) {
            var x = box.left;
            while (x < box.right) : (x += 1) {
                const at = (@as(usize, y) * width + x) * 4;
                pixels[at] = 200;
                pixels[at + 3] = 255;
            }
        }
    }
    return png.encodeRgba(allocator, width, height, pixels);
}

fn findingsFor(arena: std.mem.Allocator, input: @import("presets.zig").Input, pictures: []const check.Picture) ![]const check.Finding {
    var findings: std.ArrayList(check.Finding) = .empty;
    try check.checkPictures(arena, input, pictures, &findings);
    return findings.items;
}

fn mentions(findings: []const check.Finding, severity: check.Severity, about: []const u8, words: []const u8) bool {
    for (findings) |finding| {
        if (finding.severity == severity and std.mem.eql(u8, finding.about, about) and std.mem.indexOf(u8, finding.sentence, words) != null) return true;
    }
    return false;
}

test "tripo check passes a good prop picture and warns about a small one or a background" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const good = try picture(arena, 1024, 1024, &.{.{ .left = 300, .top = 200, .right = 700, .bottom = 900 }}, 0);
    const clean = try findingsFor(arena, .image, &.{.{ .label = "image", .path = "art/refs/crate.png", .bytes = good }});
    try expectEqual(@as(usize, 0), clean.len);

    const small = try picture(arena, 512, 512, &.{.{ .left = 100, .top = 100, .right = 400, .bottom = 400 }}, 0);
    const opaque_picture = try picture(arena, 1024, 1024, &.{}, 255);
    const tiny = try picture(arena, 128, 128, &.{.{ .left = 10, .top = 10, .right = 100, .bottom = 100 }}, 0);
    const empty = try picture(arena, 1024, 1024, &.{}, 0);
    const edge = try picture(arena, 1024, 1024, &.{.{ .left = 0, .top = 200, .right = 700, .bottom = 900 }}, 0);
    const found = try findingsFor(arena, .image, &.{
        .{ .label = "a", .path = "a.png", .bytes = small },
        .{ .label = "b", .path = "b.png", .bytes = opaque_picture },
        .{ .label = "c", .path = "c.png", .bytes = tiny },
        .{ .label = "d", .path = "d.png", .bytes = empty },
        .{ .label = "e", .path = "e.png", .bytes = edge },
        .{ .label = "f", .path = "f.gif", .bytes = "GIF89a" },
        .{ .label = "g", .path = "g.png", .bytes = "not a png" },
        .{ .label = "h", .path = "h.jpg", .bytes = "\xff\xd8\xff" },
    });
    try expect(mentions(found, .warning, "a", "1024 px"));
    try expect(mentions(found, .warning, "b", "has a background"));
    try expect(mentions(found, .problem, "c", "too small"));
    try expect(mentions(found, .problem, "d", "transparent all over"));
    try expect(mentions(found, .warning, "e", "touches the edge"));
    try expect(mentions(found, .problem, "f", "PNG, JPEG or WebP"));
    try expect(mentions(found, .problem, "g", "cannot be read"));
    try expect(mentions(found, .warning, "h", "not a PNG"));
    try expect(check.anyProblem(found));
}

test "tripo check refuses views at different scales and warns when the feet do not line up" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const front = try picture(arena, 1024, 1024, &.{.{ .left = 400, .top = 100, .right = 620, .bottom = 900 }}, 0);
    const side = try picture(arena, 1024, 1024, &.{.{ .left = 450, .top = 100, .right = 570, .bottom = 900 }}, 0);
    const agreeing = try findingsFor(arena, .views, &.{
        .{ .label = "front", .path = "front.png", .bytes = front },
        .{ .label = "left", .path = "left.png", .bytes = side },
        .{ .label = "back", .path = "back.png", .bytes = front },
        .{ .label = "right", .path = "right.png", .bytes = side },
    });
    try expectEqual(@as(usize, 0), agreeing.len);

    // 20 % shorter: another scale. Feet 60 px higher: another line.
    const shrunk = try picture(arena, 1024, 1024, &.{.{ .left = 450, .top = 260, .right = 570, .bottom = 900 }}, 0);
    const lifted = try picture(arena, 1024, 1024, &.{.{ .left = 450, .top = 70, .right = 570, .bottom = 860 }}, 0);
    const found = try findingsFor(arena, .views, &.{
        .{ .label = "front", .path = "front.png", .bytes = front },
        .{ .label = "left", .path = "left.png", .bytes = shrunk },
        .{ .label = "back", .path = "back.png", .bytes = lifted },
    });
    try expect(mentions(found, .problem, "left", "not at one scale"));
    try expect(mentions(found, .warning, "back", "one line"));
    try expect(mentions(found, .warning, "", "3 views"));
    try expect(check.anyProblem(found));

    const lone = try findingsFor(arena, .views, &.{.{ .label = "left", .path = "left.png", .bytes = side }});
    try expect(mentions(lone, .problem, "", "front view"));
    try expect(mentions(lone, .problem, "", "at least two views"));
}

test "tripo check splits a transparent four-view sheet into its views at the sheet's scale" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // Four figures in a row, the second with a gap between arm and body (a
    // narrow transparent column) that must not split it, and a speck.
    const bytes = try picture(arena, 2048, 600, &.{
        .{ .left = 100, .top = 50, .right = 300, .bottom = 550 },
        .{ .left = 600, .top = 50, .right = 700, .bottom = 550 },
        .{ .left = 703, .top = 200, .right = 720, .bottom = 300 },
        .{ .left = 1100, .top = 50, .right = 1300, .bottom = 550 },
        .{ .left = 1600, .top = 50, .right = 1720, .bottom = 550 },
        .{ .left = 2000, .top = 10, .right = 2002, .bottom = 12 },
    }, 0);
    var image = try png.decode(arena, bytes);
    const boxes = check.splitSheet(image).?;
    try expectEqual(@as(u32, 0), boxes[0].left);
    try expect(boxes[1].left < 600 and boxes[1].right > 720);
    try expect(boxes[2].left < 1100 and boxes[2].right > 1300);
    try expect(boxes[3].left < 1600 and boxes[3].right >= 1720);
    for (boxes) |box| try expectEqual(@as(u32, 600), box.height());
    // Each cut is its own picture with its subject whole.
    const cut = try check.cropPng(arena, image, boxes[1]);
    var view = try png.decode(arena, cut);
    const measured = check.measureImage(view);
    try expectEqual(@as(u32, 500), measured.subject.?.height());
    view.deinit(arena);
    image.deinit(arena);

    const three = try picture(arena, 1024, 400, &.{
        .{ .left = 100, .top = 50, .right = 200, .bottom = 350 },
        .{ .left = 400, .top = 50, .right = 500, .bottom = 350 },
        .{ .left = 700, .top = 50, .right = 800, .bottom = 350 },
    }, 0);
    var short = try png.decode(arena, three);
    defer short.deinit(arena);
    try expect(check.splitSheet(short) == null);
}
