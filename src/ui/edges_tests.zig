//! Windows that are not 16:9: very wide, very narrow, and with a piece of them covered.
const std = @import("std");
const components = @import("../components/mod.zig");
const layout = @import("layout.zig");
const Page = @import("page_test_kit.zig").Page;

const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const Edges = layout.Edges;
const Rect = layout.Rect;

/// A game's HUD: a score in the corner that keeps clear of the edges, a strip that does and
/// is all the way across, a shade over everything, and a card with a mark in its corner.
fn hudOf(width: u32, height: u32) !Page {
    var page = try Page.init(width, height);
    errdefer page.deinit();
    const root = layout.rootOf(&page.instance.world).?;
    _ = try page.add("Shade", root, components.Panel{ .padding = 0 });
    const corner = components.Text{ .anchor = .top_left, .pivot = .top_left, .size = .{ 200, 40, 0, 0 }, .width_mode = .pixels, .height_mode = .pixels, .safe_area = true };
    _ = try page.add("Score", root, corner);
    _ = try page.add("Strip", root, components.Panel{ .anchor = .bottom, .pivot = .bottom, .size = .{ 100, 90, 0, 0 }, .height_mode = .pixels, .safe_area = true, .padding = 0 });
    const card = try page.add("Card", root, components.Panel{ .size = .{ 600, 300, 0, 0 }, .width_mode = .pixels, .height_mode = .pixels, .padding = 0 });
    _ = try page.add("Mark", card, corner);
    return page;
}

fn rectOf(page: *Page, name: []const u8) !Rect {
    return (try page.node(name)).rect;
}

test "ui.edges: in a window wider than the theme's widest, what keeps clear of the edges stands as in one of that shape" {
    var wide = try hudOf(3440, 1440);
    defer wide.deinit();
    wide.theme.max_aspect = 16.0 / 9.0;
    _ = try wide.layOut();
    var even = try hudOf(2560, 1440);
    defer even.deinit();
    _ = try even.layOut();
    // 440 pixels are left on either side.
    for ([_][]const u8{ "Score", "Strip" }) |name| {
        const there = try rectOf(&even, name);
        try expectEqual(Rect{ .x = there.x + 440, .y = there.y, .w = there.w, .h = there.h }, try rectOf(&wide, name));
    }
    try expectEqual(@as(f32, 504), (try rectOf(&wide, "Score")).x);
    // What does not say so has all of the window, and what is in something else that has it.
    try expectEqual(Rect{ .x = 0, .y = 0, .w = 3440, .h = 1440 }, try rectOf(&wide, "Shade"));
    const card = try rectOf(&wide, "Card");
    try expectEqual(@as(f32, 64), (try rectOf(&wide, "Mark")).x - card.x);

    // A window that is not so wide is as it was, to the pixel.
    var same = try hudOf(1920, 1080);
    defer same.deinit();
    var plain = try hudOf(1920, 1080);
    defer plain.deinit();
    same.theme.max_aspect = 16.0 / 9.0;
    for (try same.layOut(), try plain.layOut()) |given, wanted| try expectEqual(wanted.rect, given.rect);
}

test "ui.edges: a window narrower than the theme's least shows all of it smaller, so that it fits across" {
    var tall = try hudOf(390, 844);
    defer tall.deinit();
    _ = try tall.layOut();
    // As in 1.0.0: by the height alone the card is wider than the phone.
    try expect((try rectOf(&tall, "Card")).w > 390);

    var fits = try hudOf(390, 844);
    defer fits.deinit();
    fits.theme.min_width = 780;
    _ = try fits.layOut();
    try expectEqual(Rect{ .x = 45, .y = 347, .w = 300, .h = 150 }, try rectOf(&fits, "Card"));
    try expectEqual(@as(f32, 24), (try rectOf(&fits, "Score")).x);
    // In a window with room for it nothing changes.
    try expectEqual(layout.scaleFor(1080), layout.scaleOf(&fits.theme, 1920, 1080));
    try expectEqual(layout.scaleFor(1080), layout.scaleOf(&fits.theme, 780, 1080));
}

test "ui.edges: nothing that keeps clear stands under a notch, nor does what comes up over the screen" {
    var page = try hudOf(844, 390);
    defer page.deinit();
    page.edges = .of(.{ 47, 0, 0, 21 }, .{ 844, 390 });
    const root = layout.rootOf(&page.instance.world).?;
    var sort = components.Dropdown{ .anchor = .bottom_left, .pivot = .bottom_left, .size = .{ 200, 60, 0, 0 } };
    for ([_][]const u8{ "one", "two", "three", "four" }) |word| try expect(sort.add(.of(word, word)));
    _ = try page.add("Sort", root, sort);
    _ = try page.layOut();
    const scale = layout.scaleFor(390);
    try expectEqual(@round(47 + 48 * scale), (try rectOf(&page, "Score")).x);
    const strip = try rectOf(&page, "Strip");
    try expectEqual(@as(f32, 844 - 47), strip.w);
    try expect(strip.bottom() <= 390 - 21);
    // One in the corner under it, which never said that it keeps clear, is there all the same.
    const under = try rectOf(&page, "Sort");
    try expectEqual(@as(f32, 0), under.x);

    // Its list is where it can be seen and pressed.
    const at = [2]f32{ under.x + 20, under.y + 10 };
    _ = try page.frame(.{ .pointer = at, .pointer_moved = true, .click = true, .held = true });
    _ = try page.frame(.{ .pointer = at });
    var options: usize = 0;
    for (page.nodes) |node| {
        if (node.part != .popup and node.part != .option) continue;
        options += 1;
        try expect(node.rect.x >= 47 and node.rect.bottom() <= 390 - 21);
    }
    try expect(options >= 5);
}

test "ui.edges: a tooltip can be read, however near the notch its widget is" {
    var page = try Page.init(844, 390);
    defer page.deinit();
    page.edges = .of(.{ 47, 0, 0, 21 }, .{ 844, 390 });
    const gem = try page.add("Gem", page.root, components.Button{ .anchor = .bottom_left, .pivot = .bottom_left, .size = .{ 60, 60, 0, 0 } });
    var says = components.Tooltip{ .delay = 0, .side = .above };
    says.setText("Cut from the heart of the mountain");
    try page.instance.world.setComponent(gem, components.Tooltip, says);
    _ = try page.layOut();
    const under = try rectOf(&page, "Gem");
    try expectEqual(@as(f32, 0), under.x);
    _ = try page.frame(.{ .pointer = .{ under.x + 8, under.y + 8 }, .pointer_moved = true });
    const tip = for (page.nodes) |node| {
        if (node.part == .tip) break node.rect;
    } else return error.NoTooltip;
    try expect(tip.x >= 47 and tip.bottom() <= 390 - 21);
}

test "ui.edges: what a machine says is held to the window, and a recording reads what it wrote" {
    try expectEqual(Edges{}, Edges.of(.{ -3, std.math.nan(f32), 0, -std.math.inf(f32) }, .{ 800, 600 }));
    try expectEqual(Edges{ .left = 320, .bottom = 240 }, Edges.of(.{ std.math.inf(f32), 0, 0, 9000 }, .{ 800, 600 }));
    try expect(Edges.of(.{ 0, 0, 0, 0 }, .{ 0, 0 }).areNone());

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    var json: std.json.Stringify = .{ .writer = &out.writer };
    const given = Edges{ .left = 47, .bottom = 20.5 };
    try given.write(&json);
    try std.testing.expectEqualStrings("[47,0,0,20.5]", out.written());
    for ([_]struct { []const u8, ?Edges }{
        .{ out.written(), given },
        .{ "[1,2,3]", null },
        .{ "[1,2,3,\"4\"]", null },
        .{ "[1,2,3,-4]", null },
        .{ "[1,2,3,1e300]", null },
        .{ "7", null },
    }) |row| {
        const parsed = try std.json.parseFromSlice(std.json.Value, allocator, row[0], .{});
        defer parsed.deinit();
        try expectEqual(row[1], Edges.read(parsed.value));
    }
}
