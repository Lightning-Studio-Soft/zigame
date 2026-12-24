//! The list a drop-down opens, as rectangles: `popup.zig`.
const std = @import("std");
const components = @import("../components/mod.zig");
const kept_mod = @import("kept.zig");
const layout = @import("layout.zig");
const Page = @import("page_test_kit.zig").Page;

const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

/// A drop-down of `count` numbers at `offset` from the top left.
fn numbers(page: *Page, count: usize, offset: [2]f32) !u32 {
    var made = components.Dropdown{ .anchor = .top_left, .pivot = .top_left, .offset = .{ offset[0], offset[1], 0, 0 }, .size = .{ 300, 56, 0, 0 } };
    for (0..count) |index| {
        var buffer: [8]u8 = undefined;
        const text = try std.fmt.bufPrint(&buffer, "{d}", .{index + 1});
        try expect(made.add(.of(text, text)));
    }
    return page.add("Number", page.root, made);
}

fn part(page: *Page, which: layout.Part) !layout.Node {
    for (page.nodes) |node| if (node.part == which) return node;
    return error.NoSuchPiece;
}

fn option(page: *Page, text: []const u8) ?layout.Node {
    for (page.nodes) |node| if (node.part == .option and std.mem.eql(u8, node.text, text)) return node;
    return null;
}

test "ui.popup: it opens under its widget, over everything, with the chosen one lit" {
    var page = try Page.init(1920, 1080);
    defer page.deinit();
    const entity = try numbers(&page, 5, .{ 100, 200 });
    components.ui_common.setString(&page.instance.world.getComponentMut(entity, components.Dropdown).?.value, &page.instance.world.getComponentMut(entity, components.Dropdown).?.value_len, "4");
    // Something that is drawn after it, right where the list opens.
    _ = try page.add("After", page.root, components.Panel{ .anchor = .top_left, .pivot = .top_left, .offset = .{ 100, 260, 0, 0 }, .size = .{ 300, 300, 0, 0 }, .width_mode = .pixels, .height_mode = .pixels });
    _ = try page.layOut();
    try expectEqual(@as(usize, 0), page.pieces(.popup));

    page.instance.view.popup = .{ .owner = .{ .entity = entity }, .lit = 3 };
    page.instance.view.touch();
    _ = try page.layOut();
    const owner = try page.node("Number");
    const frame = try part(&page, .popup);
    try expectEqual(owner.rect.bottom() + 4, frame.rect.y);
    try expectEqual(owner.rect.x, frame.rect.x);
    try expectEqual(owner.rect.w, frame.rect.w);
    try expectEqual(@as(usize, 5), page.pieces(.option));
    // Drawn last: what is under it is under it.
    try expect(frame.over);
    for (page.nodes, 0..) |node, index| if (node.over) {
        for (page.nodes[index..]) |after| try expect(after.over);
        break;
    };
    const chosen = option(&page, "4").?;
    try expect(chosen.focused and chosen.selected);
    try expectEqual(layout.Mark.tick, chosen.mark);
    try expect(!option(&page, "3").?.focused);
}

test "ui.popup: without room below it opens above, and never past the window" {
    var page = try Page.init(1920, 1080);
    defer page.deinit();
    const entity = try numbers(&page, 5, .{ 1800, 1000 });
    page.instance.view.popup = .{ .owner = .{ .entity = entity } };
    _ = try page.layOut();
    const owner = try page.node("Number");
    const frame = try part(&page, .popup);
    try expectEqual(owner.rect.y - 4, frame.rect.bottom());
    try expect(frame.rect.right() <= 1920);
}

test "ui.popup: more than it shows is scrolled, the lit one is in sight from its first frame" {
    var page = try Page.init(1920, 1080);
    defer page.deinit();
    const entity = try numbers(&page, 32, .{ 100, 100 });
    page.instance.view.popup = .{ .owner = .{ .entity = entity }, .lit = 20 };
    _ = try page.layOut();
    _ = try page.layOut();
    const frame = try part(&page, .popup);
    const lit = option(&page, "21").?;
    try expect(lit.isSeen());
    try expect(lit.rect.y >= frame.rect.y and lit.rect.bottom() <= frame.rect.bottom());
    // Eight in sight, and one or two that are cut at an edge: not the 32.
    try expect(page.pieces(.option) <= 10);
    try expect(page.pieces(.scroll_thumb) == 1);
    // What is cut is cut inside the frame.
    for (page.nodes) |node| if (node.part == .option) {
        const clip = node.clip orelse return error.NotClipped;
        try expect(clip.y >= frame.rect.y and clip.bottom() <= frame.rect.bottom());
    };
}

test "ui.popup: a picture of the screen at another size moves nothing the player has open" {
    var page = try Page.init(1920, 1080);
    defer page.deinit();
    const entity = try numbers(&page, 32, .{ 100, 100 });
    page.instance.view.popup = .{ .owner = .{ .entity = entity }, .lit = 20 };
    _ = try page.layOut();
    const held = page.instance.view.popup.?;
    _ = try kept_mod.nodes(std.testing.allocator, &page.instance.world, .{
        .width = 640,
        .height = 360,
        .theme = &page.theme,
        .focus = page.instance.focus,
        .view = &page.instance.view,
        .data = &page.store,
    }, false);
    try expectEqual(held.scroll.target, page.instance.view.popup.?.scroll.target);
    try expectEqual(held.line, page.instance.view.popup.?.line);
    try expectEqual(held.count, page.instance.view.popup.?.count);
}

test "ui.popup: with nothing to choose nothing opens" {
    var page = try Page.init(1920, 1080);
    defer page.deinit();
    const entity = try numbers(&page, 0, .{ 100, 100 });
    page.instance.view.popup = .{ .owner = .{ .entity = entity } };
    _ = try page.layOut();
    try expectEqual(@as(usize, 0), page.pieces(.popup));
    // Nor when its widget is gone.
    page.instance.view.popup = .{ .owner = .{ .entity = 4000 } };
    page.instance.view.touch();
    _ = try page.layOut();
    try expectEqual(@as(usize, 0), page.pieces(.popup));
    try expectEqualStrings("", (try page.node("Number")).text);
}
