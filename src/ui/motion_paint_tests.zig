const std = @import("std");
const components = @import("../components/mod.zig");
const layout = @import("layout.zig");
const Page = @import("page_test_kit.zig").Page;

const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectApprox = std.testing.expectApproxEqAbs;
const Motion = components.Motion;
const Move = components.motion_mod.Move;
const Node = layout.Node;

fn moving(page: *Page, entity: u32, moves: []const Move) !void {
    var motion = Motion{};
    for (moves) |move| try expect(motion.add(move));
    try page.instance.world.setComponent(entity, Motion, motion);
}

fn box(wide: f32, tall: f32) components.Panel {
    return .{ .size = .{ wide, tall, 0, 0 }, .width_mode = .pixels, .height_mode = .pixels, .padding = 0 };
}

/// Where the middle of a node is drawn.
fn middleOf(node: *const Node) [2]f32 {
    const rect = node.drawn.of(node.rect);
    return .{ rect.x + rect.w / 2, rect.y + rect.h / 2 };
}

test "ui.motion_paint: a widget grows about its middle, with everything in it" {
    var page = try Page.init(1920, 1080);
    defer page.deinit();
    const card = try page.add("Card", page.root, box(400, 200));
    var inner = box(50, 50);
    inner.anchor = .top_left;
    inner.pivot = .top_left;
    _ = try page.add("Corner", card, inner);
    _ = try page.add("Beside", page.root, box(100, 100));
    try moving(&page, card, &.{ .{ .kind = .grow, .amount = 0.5, .seconds = 1 }, .{ .seconds = 1 } });
    _ = try page.layOut();
    const at_rest = try page.node("Card");
    const drawn = try page.drawn("Card");
    try expectEqual([2]f32{ 960, 540 }, middleOf(&drawn));
    try expectEqual(at_rest.rect.w / 2, drawn.drawn.of(drawn.rect).w);
    // Its corner is as far from the middle as half of the whole is.
    const corner = try page.drawn("Corner");
    try expectApprox(@as(f32, 960 - 100), corner.drawn.of(corner.rect).x, 0.001);
    try expectApprox(@as(f32, 540 - 50), corner.drawn.of(corner.rect).y, 0.001);
    try expectApprox(@as(f32, 25), corner.drawn.of(corner.rect).w, 0.001);
    try expectEqual(@as(f32, 0), corner.drawn.seen);
    try expect((try page.drawn("Beside")).drawn.isRest());
    // The nodes a press goes by are as they were.
    try expect((try page.node("Card")).drawn.isRest() and (try page.node("Corner")).drawn.isRest());
}

test "ui.motion_paint: what moves in something that moves does both" {
    var page = try Page.init(1920, 1080);
    defer page.deinit();
    const card = try page.add("Card", page.root, box(400, 200));
    try moving(&page, card, &.{.{ .kind = .grow, .amount = 0.5, .seconds = 1 }});
    var inner = box(80, 40);
    inner.anchor = .top_left;
    inner.pivot = .top_left;
    const badge = try page.add("Badge", card, inner);
    try moving(&page, badge, &.{ .{ .kind = .grow, .amount = 0.5, .seconds = 1 }, .{ .kind = .slide, .by = .{ 20, 0, 0, 0 }, .seconds = 1 }, .{ .amount = 0.5, .seconds = 1 } });
    _ = try page.layOut();
    const drawn = try page.drawn("Badge");
    try expectEqual(@as(f32, 0.25), drawn.drawn.zoom);
    // Its middle at rest is 40, 20 into the card, and 20 to the right of that on its way:
    // half of all of it, from where the card's own corner is.
    const middle = middleOf(&drawn);
    try expectApprox(@as(f32, 860 + (40 + 20) / 2), middle[0], 0.001);
    try expectApprox(@as(f32, 490 + 20 / 2), middle[1], 0.001);
    try expectEqual(@as(f32, 0.5), drawn.drawn.seen);
}

test "ui.motion_paint: a slide goes by whole pixels, in the window's own" {
    var page = try Page.init(1280, 720);
    defer page.deinit();
    const card = try page.add("Card", page.root, box(400, 200));
    try moving(&page, card, &.{.{ .kind = .slide, .by = .{ -100, 50, 0, 0 }, .seconds = 1 }});
    _ = try page.layOut();
    try expectEqual([2]f32{ @round(-100 * 2.0 / 3.0), @round(50 * 2.0 / 3.0) }, (try page.drawn("Card")).drawn.by);
    for (0..59) |_| {
        try page.wait(1);
        const by = (try page.drawn("Card")).drawn.by;
        try expectEqual(@round(by[0]), by[0]);
        try expectEqual(@round(by[1]), by[1]);
    }
}

test "ui.motion_paint: no way in a file is so far, and nothing grows so much, that there is no place to draw it" {
    const wild = [_]f32{ 3e38, -3e38, 1e30, -1e30, 0 };
    for (wild) |far| for ([_]f32{ 0, 1, 100 }) |amount| {
        var page = try Page.init(7680, 2160);
        defer page.deinit();
        var inside = page.root;
        for ([_][]const u8{ "One", "Two", "Three", "Four", "Five" }) |name| {
            inside = try page.add(name, inside, box(400, 200));
            try moving(&page, inside, &.{
                .{ .kind = .slide, .by = .{ far, -far, 0, 0 }, .seconds = 1 },
                .{ .kind = .slide, .by = .{ far, far, 0, 0 }, .seconds = 1, .ease = .back },
                .{ .kind = .grow, .amount = amount, .seconds = 1 },
                .{ .kind = .grow, .amount = amount, .seconds = 1, .ease = .back },
            });
        }
        _ = try page.layOut();
        for (0..70) |_| {
            for ([_][]const u8{ "One", "Two", "Three", "Four", "Five" }) |name| {
                const node = try page.drawn(name);
                const place = node.drawn.of(node.rect);
                try expect(std.math.isFinite(place.x) and std.math.isFinite(place.y));
                try expect(std.math.isFinite(place.w) and std.math.isFinite(place.h) and place.w >= 0 and place.h >= 0);
            }
            try page.wait(1);
        }
        try expect((try page.drawn("Five")).drawn.isRest());
    };
}

test "ui.motion_paint: the rows of a list and the children of a panel come one after the other" {
    var page = try Page.init(1920, 1080);
    defer page.deinit();
    _ = try page.fill("sale", 5);
    const list = try page.list("Sale", "sale", 600, 400);
    const own = page.instance.world.getComponentMut(list, components.List).?;
    own.row_height = 40;
    own.select = .one;
    const card = try page.add("Line", list, box(500, 40));
    _ = try page.line("Name", card, "{item.name}", 40);
    const column = try page.add("Column", page.root, components.Panel{ .layout = .column });
    for ([_][]const u8{ "One", "Two", "Three" }) |name| {
        const held = try page.add(name, column, box(100, 50));
        _ = try page.add(name, held, box(10, 10));
    }
    page.instance.setFocus(list);
    page.instance.focus_seeded = true;
    for ([_]u32{ list, column }) |entity| try moving(&page, entity, &.{.{ .each = 0.1, .seconds = 0.2 }});
    try page.wait(1);
    page.instance.view.setFocusPlace(page.row(1).?.row, 0);
    try page.wait(8);

    var out: std.ArrayList(Node) = .empty;
    defer out.deinit(allocator);
    try page.paint(&out);
    var rows: [5]f32 = undefined;
    var rings: usize = 0;
    for (out.items) |node| {
        if (node.part == .row) rows[node.row_index] = node.drawn.seen;
        // What is in a row and the ring round it come with it.
        if (std.mem.eql(u8, node.name, "Name")) try expectEqual(rows[node.row_index], node.drawn.seen);
        if (node.part == .row_ring) {
            try expectEqual(@as(u32, 1), node.row_index);
            try expectEqual(rows[1], node.drawn.seen);
            rings += 1;
        }
    }
    try expectEqual(@as(usize, 1), rings);
    try expect(rows[0] > rows[1] and rows[1] > 0 and rows[2] == 0 and rows[4] == 0);
    var seen: [6]f32 = undefined;
    var count: usize = 0;
    for (out.items) |node| for ([_][]const u8{ "One", "Two", "Three" }) |name| if (std.mem.eql(u8, node.name, name)) {
        seen[count] = node.drawn.seen;
        count += 1;
    };
    try expectEqual(@as(usize, 6), count);
    try expectEqual(rows[0], seen[0]);
    try expectEqual(seen[0], seen[1]);
    try expectEqual(rows[1], seen[2]);
    try expectEqual(seen[4], seen[5]);
    // The list and the column themselves are where they are.
    try expect((try page.drawn("Sale")).drawn.isRest() and (try page.drawn("Column")).drawn.isRest());
}

test "ui.motion_paint: what cuts a widget stays where it is, and what cuts something in it goes along" {
    var page = try Page.init(1920, 1080);
    defer page.deinit();
    var area = box(400, 300);
    area.scroll = .vertical;
    area.layout = .column;
    const outer = try page.add("Area", page.root, area);
    const card = try page.add("Card", outer, box(300, 200));
    var inside = box(200, 100);
    inside.scroll = .vertical;
    inside.layout = .column;
    const inner = try page.add("Inner", card, inside);
    _ = try page.add("Deep", inner, box(150, 90));
    _ = try page.add("Foot", outer, box(300, 400));
    try moving(&page, card, &.{.{ .kind = .slide, .by = .{ 40, 30, 0, 0 }, .seconds = 1 }});
    _ = try page.layOut();
    const card_at_rest = try page.node("Card");
    const card_drawn = try page.drawn("Card");
    try expectEqual(card_at_rest.clip, card_drawn.clip);
    const deep_at_rest = try page.node("Deep");
    const deep = try page.drawn("Deep");
    try expect(!std.meta.eql(deep_at_rest.clip, card_at_rest.clip));
    try expectEqual(deep_at_rest.clip.?.x + 40, deep.clip.?.x);
    try expectEqual(deep_at_rest.clip.?.y + 30, deep.clip.?.y);
}

test "ui.motion_paint: a screen goes with all that is on it, and what it darkens covers the window all the way" {
    var page = try Page.init(1920, 1080);
    defer page.deinit();
    page.instance.world.getComponentMut(page.root, components.Screen).?.dim = 0.6;
    var corner = box(100, 100);
    corner.anchor = .top_left;
    corner.pivot = .top_left;
    _ = try page.add("Corner", page.root, corner);
    try moving(&page, page.root, &.{ .{ .kind = .grow, .amount = 0.5, .seconds = 1 }, .{ .amount = 0.25, .seconds = 1 } });
    _ = try page.layOut();
    const screen = try page.drawn("Screen");
    try expectEqual(@as(f32, 0.25), screen.drawn.seen);
    try expectEqual(screen.rect, screen.drawn.of(screen.rect));
    const drawn = try page.drawn("Corner");
    try expectEqual(@as(f32, 0.25), drawn.drawn.seen);
    try expectApprox(@as(f32, 480), drawn.drawn.of(drawn.rect).x, 0.001);
    try expectApprox(@as(f32, 270), drawn.drawn.of(drawn.rect).y, 0.001);
}

test "ui.motion_paint: what is right on a screen comes one after the other too" {
    var page = try Page.init(1920, 1080);
    defer page.deinit();
    const first = try page.add("First", page.root, box(100, 100));
    _ = try page.add("Inside", first, box(10, 10));
    _ = try page.add("Second", page.root, box(100, 100));
    try moving(&page, page.root, &.{.{ .each = 1, .seconds = 0.5, .ease = .linear }});
    _ = try page.layOut();
    try page.wait(15);
    try expectApprox(@as(f32, 0.5), (try page.drawn("First")).drawn.seen, 0.001);
    try expectApprox(@as(f32, 0.5), (try page.drawn("Inside")).drawn.seen, 0.001);
    try expectEqual(@as(f32, 0), (try page.drawn("Second")).drawn.seen);
    try page.wait(60);
    try expect((try page.drawn("First")).drawn.isRest());
    try expectApprox(@as(f32, 0.5), (try page.drawn("Second")).drawn.seen, 0.001);
}
