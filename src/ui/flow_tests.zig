//! Panels that scroll, grids of widgets, and sizes that are as big as what is in
//! them (docs/UI.md -> "Scrolling", "Laying things out").
const std = @import("std");
const testing = std.testing;
const components = @import("../components/mod.zig");
const layout = @import("layout.zig");
const view_mod = @import("view.zig");
const Page = @import("page_test_kit.zig").Page;

const Panel = components.Panel;
const Button = components.Button;
const Text = components.Text;

fn corner(size: [4]f32) Panel {
    return .{ .anchor = .top_left, .pivot = .top_left, .size = size, .width_mode = .pixels, .height_mode = .pixels, .padding = 0 };
}

/// `count` buttons called B0, B1, … of one size.
fn buttons(page: *Page, parent: u32, count: usize, wide: f32, tall: f32) !void {
    for (0..count) |index| {
        var name: [8]u8 = undefined;
        _ = try page.add(try std.fmt.bufPrint(&name, "B{d}", .{index}), parent, Button{ .size = .{ wide, tall, 0, 0 }, .width_mode = .pixels });
    }
}

test "a panel that scrolls shows what is at its scroll, with a bar beside it" {
    var page = try Page.init(1920, 1080);
    defer page.deinit();
    var panel = corner(.{ 300, 200, 0, 0 });
    panel.layout = .column;
    panel.gap = 10;
    panel.scroll = .vertical;
    const area = try page.add("Options", page.root, panel);
    try buttons(&page, area, 10, 200, 40);
    _ = try page.layOut();
    // Too much to fit: it begins at the top, whatever a panel's middle would be.
    try testing.expectEqual(@as(f32, 0), (try page.node("B0")).rect.y);
    try testing.expectEqual(@as(usize, 1), page.pieces(.scroll_track));
    try testing.expectEqual(@as(usize, 1), page.pieces(.scroll_thumb));
    const held = page.instance.view.areas.get(area).?;
    try testing.expectApproxEqAbs(@as(f64, 490), held.y.content, 0.01);
    try testing.expectApproxEqAbs(@as(f64, 290), held.y.limit(), 0.01);

    held.y.jump(120);
    page.instance.view.touch();
    _ = try page.layOut();
    try testing.expectEqual(@as(f32, -120), (try page.node("B0")).rect.y);
    // What has left the box is neither seen nor under the pointer.
    try testing.expect(!(try page.node("B0")).isSeen());
    try testing.expect(!(try page.node("B0")).isUnder(150, -100));
    const cut = try page.node("B6");
    try testing.expectEqual(@as(f32, 180), cut.rect.y);
    try testing.expect(cut.isSeen() and cut.isUnder(150, 190));
    try testing.expect(cut.rect.holds(150, 215) and !cut.isUnder(150, 215));

    // It can not be scrolled past its end, and the thumb is then at the bottom.
    held.y.jump(9000);
    page.instance.view.touch();
    _ = try page.layOut();
    const last = try page.node("B9");
    try testing.expectEqual(@as(f32, 200), last.rect.bottom());
    for (page.nodes) |node| if (node.part == .scroll_thumb) try testing.expectEqual(@as(f32, 200), node.rect.bottom());
}

test "a panel whose things fit has no bar and keeps the place its layout gives them" {
    var page = try Page.init(1920, 1080);
    defer page.deinit();
    var panel = corner(.{ 300, 400, 0, 0 });
    panel.layout = .column;
    panel.gap = 10;
    const plain = try page.add("Plain", page.root, panel);
    try buttons(&page, plain, 3, 200, 40);
    _ = try page.layOut();
    const before = (try page.node("B1")).rect;
    page.instance.world.getComponentMut(plain, Panel).?.scroll = .both;
    _ = try page.layOut();
    try testing.expectEqual(before, (try page.node("B1")).rect);
    try testing.expectEqual(@as(usize, 0), page.pieces(.scroll_track));
}

test "a map bigger than its panel both ways has two bars, and neither covers the other" {
    var page = try Page.init(1920, 1080);
    defer page.deinit();
    var panel = corner(.{ 300, 200, 0, 0 });
    panel.scroll = .both;
    const area = try page.add("Map", page.root, panel);
    _ = try page.add("Land", area, corner(.{ 1000, 800, 0, 0 }));
    _ = try page.layOut();
    try testing.expectEqual(@as(usize, 2), page.pieces(.scroll_track));
    var tracks: [2]layout.Rect = undefined;
    var found: usize = 0;
    for (page.nodes) |node| if (node.part == .scroll_track) {
        tracks[found] = node.rect;
        found += 1;
    };
    const both = tracks[0].meet(tracks[1]);
    try testing.expect(both.w <= 0 or both.h <= 0);
    const held = page.instance.view.areas.get(area).?;
    held.x.jump(9000);
    held.y.jump(9000);
    page.instance.view.touch();
    _ = try page.layOut();
    // Its far corner is in sight at the end, beside the bars and not under them.
    const land = (try page.node("Land")).rect;
    try testing.expectEqual(tracks[0].x - land.right(), tracks[1].y - land.bottom());
    try testing.expect(land.right() <= tracks[0].x and land.right() > 300 - 20);
}

test "a grid of widgets has as many across as it says, or as many as fit" {
    var page = try Page.init(1920, 1080);
    defer page.deinit();
    var panel = corner(.{ 430, 300, 0, 0 });
    panel.layout = .grid;
    panel.gap = 10;
    panel.across = 4;
    panel.justify = .start;
    const grid = try page.add("Slots", page.root, panel);
    try buttons(&page, grid, 6, 100, 60);
    _ = try page.layOut();
    try testing.expectEqual(layout.Rect{ .x = 330, .y = 0, .w = 100, .h = 60 }, (try page.node("B3")).rect);
    try testing.expectEqual(layout.Rect{ .x = 0, .y = 70, .w = 100, .h = 60 }, (try page.node("B4")).rect);

    // 300 wide holds two of 100 and the gaps, not three.
    const changed = page.instance.world.getComponentMut(grid, Panel).?;
    changed.across = 0;
    changed.size[0] = 300;
    _ = try page.layOut();
    try testing.expectEqual(layout.Rect{ .x = 110, .y = 70, .w = 100, .h = 60 }, (try page.node("B3")).rect);
    changed.size[0] = 320;
    _ = page.instance.world.getComponentMut(grid, Panel);
    _ = try page.layOut();
    try testing.expectEqual(layout.Rect{ .x = 0, .y = 70, .w = 100, .h = 60 }, (try page.node("B3")).rect);
}

test "a row's things go at its start, its end, or spread over it" {
    var page = try Page.init(1920, 1080);
    defer page.deinit();
    var panel = corner(.{ 500, 60, 0, 0 });
    panel.layout = .row;
    panel.gap = 10;
    const row = try page.add("Tools", page.root, panel);
    try buttons(&page, row, 3, 100, 40);
    const expected = [_]struct { components.ui_common.Justify, f32, f32 }{
        .{ .center, 90, 310 },
        .{ .start, 0, 220 },
        .{ .end, 180, 400 },
        .{ .spread, 0, 400 },
    };
    for (expected) |case| {
        page.instance.world.getComponentMut(row, Panel).?.justify = case[0];
        _ = try page.layOut();
        try testing.expectEqual(case[1], (try page.node("B0")).rect.x);
        try testing.expectEqual(case[2], (try page.node("B2")).rect.x);
    }
}

test "a panel is as big as what is in it, and a line as wide as its words" {
    var page = try Page.init(1920, 1080);
    defer page.deinit();
    var panel = corner(.{ 0, 0, 0, 0 });
    panel.width_mode = .fit;
    panel.height_mode = .fit;
    panel.padding = 12;
    panel.gap = 6;
    panel.layout = .column;
    const tip = try page.add("Tip", page.root, panel);
    var name = Text{ .width_mode = .fit, .height_mode = .fit, .text_size = 20, .wrap = false };
    name.setText("Sword");
    const first = try page.add("Name", tip, name);
    _ = try page.add("Icon", tip, Button{ .size = .{ 90, 40, 0, 0 }, .width_mode = .pixels });
    _ = try page.layOut();
    const small = (try page.node("Name")).rect;
    const box = (try page.node("Tip")).rect;
    try testing.expect(small.w > 20 and small.w < 90);
    try testing.expectEqual(@as(f32, 90 + 24), box.w);
    try testing.expectEqual(small.h + 6 + 40 + 24, box.h);

    page.instance.world.getComponentMut(first, Text).?.setText("Sword of the seventh and last of the winter kings");
    _ = try page.layOut();
    const wide = (try page.node("Name")).rect;
    try testing.expect(wide.w > 300);
    try testing.expectEqual(small.h, wide.h);
    try testing.expectEqual(wide.w + 24, (try page.node("Tip")).rect.w);
}

test "what fills a column gets what the others leave, and shares it alike" {
    var page = try Page.init(1920, 1080);
    defer page.deinit();
    var panel = corner(.{ 400, 600, 0, 0 });
    panel.layout = .column;
    panel.gap = 10;
    const window = try page.add("Window", page.root, panel);
    _ = try page.add("Heading", window, Button{ .size = .{ 100, 40, 0, 0 } });
    const rest = Panel{ .size = .{ 100, 0, 0, 0 }, .height_mode = .fill };
    const middle = try page.add("Middle", window, rest);
    _ = try page.add("Foot", window, Button{ .size = .{ 100, 50, 0, 0 } });
    _ = try page.layOut();
    try testing.expectEqual(layout.Rect{ .x = 0, .y = 50, .w = 400, .h = 490 }, (try page.node("Middle")).rect);
    try testing.expectEqual(@as(f32, 600), (try page.node("Foot")).rect.bottom());

    // Two of them take half each, and one that needs more than its half has it.
    const other = try page.add("Other", window, rest);
    _ = try page.layOut();
    try testing.expectEqual(@as(f32, 240), (try page.node("Middle")).rect.h);
    try testing.expectEqual(@as(f32, 240), (try page.node("Other")).rect.h);
    page.instance.world.getComponentMut(other, Panel).?.size[1] = 300;
    _ = try page.layOut();
    try testing.expectEqual(@as(f32, 180), (try page.node("Middle")).rect.h);
    try testing.expectEqual(@as(f32, 300), (try page.node("Other")).rect.h);

    // Across the column, or in a panel that lays nothing out, it is all there is.
    page.instance.world.getComponentMut(middle, Panel).?.width_mode = .fill;
    page.instance.world.getComponentMut(middle, Panel).?.size[0] = 0;
    _ = try page.layOut();
    try testing.expectEqual(@as(f32, 400), (try page.node("Middle")).rect.w);
    page.instance.world.getComponentMut(window, Panel).?.layout = .absolute;
    _ = try page.layOut();
    try testing.expectEqual(@as(f32, 600), (try page.node("Middle")).rect.h);
}

test "words that fill a tip as wide as its widest line do not widen it" {
    var page = try Page.init(1920, 1080);
    defer page.deinit();
    var panel = corner(.{ 0, 0, 0, 0 });
    panel.width_mode = .fit;
    panel.height_mode = .fit;
    panel.layout = .column;
    const tip = try page.add("Tip", page.root, panel);
    var short = Text{ .size = .{ 0, 0, 0, 0 }, .width_mode = .fill, .height_mode = .fit, .text_size = 20, .wrap = false };
    short.setText("Old");
    _ = try page.add("Short", tip, short);
    var long = Text{ .size = .{ 0, 0, 0, 0 }, .width_mode = .fit, .height_mode = .fit, .text_size = 20, .wrap = false };
    long.setText("A sword of the winter kings");
    _ = try page.add("Long", tip, long);
    _ = try page.layOut();
    const wide = (try page.node("Long")).rect.w;
    try testing.expect(wide > 150 and wide < 400);
    try testing.expectEqual(wide, (try page.node("Tip")).rect.w);
    try testing.expectEqual(wide, (try page.node("Short")).rect.w);
}

test "words in a box of one width grow down, a line at a time" {
    var page = try Page.init(1920, 1080);
    defer page.deinit();
    var text = Text{ .anchor = .top_left, .pivot = .top_left, .size = .{ 200, 0, 0, 0 }, .width_mode = .pixels, .height_mode = .fit, .text_size = 20 };
    text.setText("one");
    const entity = try page.add("Story", page.root, text);
    _ = try page.layOut();
    const one = (try page.node("Story")).rect.h;
    page.instance.world.getComponentMut(entity, Text).?.setText("one two three four five six seven eight nine ten eleven");
    _ = try page.layOut();
    const story = try page.node("Story");
    try testing.expectEqual(@as(f32, 200), story.rect.w);
    try testing.expect(story.runs.len >= 3);
    try testing.expectApproxEqAbs(one * @as(f32, @floatFromInt(story.runs.len)), story.rect.h, 2);
    for (story.runs) |run| try testing.expect(run.w <= 200);
}

test "words beside something in a row have room for every line, wherever their pixels fall" {
    var page = try Page.init(1280, 720);
    defer page.deinit();
    var panel = corner(.{ 420, 0, 0, 0 });
    panel.layout = .column;
    panel.height_mode = .fit;
    panel.padding = 14;
    const box = try page.add("Box", page.root, panel);
    const row = try page.add("Row", box, Panel{ .layout = .row, .gap = 12, .padding = 0, .size = .{ 100, 0, 0, 0 }, .height_mode = .fit });
    _ = try page.add("Mark", row, corner(.{ 14, 30, 0, 0 }));
    var text = Text{ .size = .{ 0, 0, 0, 0 }, .width_mode = .fill, .height_mode = .fit, .text_size = 22 };
    text.setText("Walk all day to the other side of the island, over the bridge and through the wood, and be back before the lamps go out.");
    _ = try page.add("Words", row, text);
    var short: usize = 0;
    var spare: usize = 0;
    // A width of a part of a pixel is drawn in whole ones, and the box stands between two.
    for (0..600) |index| {
        const panel_now = page.instance.world.getComponentMut(box, Panel).?;
        panel_now.size[0] = 260 + @as(f32, @floatFromInt(index)) * 0.23;
        panel_now.offset[0] = @as(f32, @floatFromInt(index % 7)) * 0.4;
        page.instance.view.touch();
        _ = try page.layOut();
        const words = try page.node("Words");
        try testing.expect(words.runs.len >= 3);
        const tall = words.runs[1].y - words.runs[0].y;
        if (words.runs[words.runs.len - 1].y + tall > words.rect.h + 1) short += 1;
        // Nor is there a line of nothing, in the words' own box or in the one round them.
        const round = try page.node("Box");
        if (words.runs[0].y > tall / 2 or words.rect.h > tall * (@as(f32, @floatFromInt(words.runs.len)) + 0.5) or round.content.h > words.rect.h + tall / 2) spare += 1;
    }
    try testing.expectEqual(@as(usize, 0), short);
    try testing.expectEqual(@as(usize, 0), spare);
}

test "a line that does not fit its box ends in dots when it says so" {
    var page = try Page.init(1920, 1080);
    defer page.deinit();
    var text = Text{ .anchor = .top_left, .pivot = .top_left, .size = .{ 120, 30, 0, 0 }, .width_mode = .pixels, .height_mode = .pixels, .wrap = false, .text_size = 20, .overflow = .dots };
    text.setText("A very long name for such a small knife");
    _ = try page.add("Name", page.root, text);
    _ = try page.layOut();
    const cut = try page.node("Name");
    try testing.expectEqual(@as(usize, 1), cut.runs.len);
    try testing.expect(std.mem.endsWith(u8, cut.runs[0].text, "\u{2026}"));
    try testing.expect(cut.runs[0].w <= 120 and cut.runs[0].w > 90);
    // What it says is the whole of it still: a check and a play test read that.
    try testing.expectEqualStrings("A very long name for such a small knife", cut.text);
}

test "a widget waits for what it is shown by, and what it says stands in the way of nothing" {
    var page = try Page.init(1920, 1080);
    defer page.deinit();
    var panel = corner(.{ 300, 200, 0, 0 });
    panel.layout = .column;
    panel.justify = .start;
    const column = try page.add("Column", page.root, panel);
    const first = try page.add("First", column, Button{ .size = .{ 100, 40, 0, 0 }, .width_mode = .pixels });
    _ = try page.add("Second", column, Button{ .size = .{ 100, 40, 0, 0 }, .width_mode = .pixels });
    var shown = components.ShowWhen{};
    shown.setWhen("{lives} > 2");
    try page.instance.world.setComponent(first, components.ShowWhen, shown);
    var lives: Lives = .{};
    page.outside = lives.outside();
    _ = try page.layOut();
    // The column closes up around it.
    try testing.expectEqual(@as(f32, 0), (try page.node("Second")).rect.y);
    lives.many = 3;
    _ = try page.layOut();
    try testing.expectEqual(@as(f32, 0), (try page.node("First")).rect.y);
    try testing.expect((try page.node("Second")).rect.y >= 40);
    const passes = page.instance.view.stats.passes;
    _ = try page.layOut();
    try testing.expectEqual(passes, page.instance.view.stats.passes);

    // Enabled only while it holds, or looking chosen: there in every case.
    page.instance.world.getComponentMut(first, components.ShowWhen).?.effect = .enable;
    lives.many = 1;
    _ = try page.layOut();
    try testing.expect(!(try page.node("First")).enabled and !(try page.node("First")).focusable);
    lives.many = 5;
    _ = try page.layOut();
    try testing.expect((try page.node("First")).enabled);
}

/// A game that says one number, `{lives}`.
const Lives = struct {
    many: f64 = 0,

    fn outside(self: *Lives) @import("words.zig").Outside {
        return .{ .ctx = self, .lookup = find };
    }

    fn find(ctx: *anyopaque, name: []const u8, _: []u8) ?@import("data.zig").Value {
        const self: *Lives = @ptrCast(@alignCast(ctx));
        return if (std.mem.eql(u8, name, "lives")) .{ .number = self.many } else null;
    }
};
