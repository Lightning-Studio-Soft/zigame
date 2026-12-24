//! A player's window as rectangles: `window_layout.zig`.
const std = @import("std");
const components = @import("../components/mod.zig");
const dump = @import("dump.zig");
const layout = @import("layout.zig");
const theme_mod = @import("theme.zig");
const window_layout = @import("window_layout.zig");
const Page = @import("page_test_kit.zig").Page;

const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;
const Node = layout.Node;
const Panel = components.Panel;
const Window = components.Window;

/// A column of `wide` by `tall` pixels with its corner at `left`, `top`.
fn column(left: f32, top: f32, wide: f32, tall: f32) Panel {
    return .{ .anchor = .top_left, .pivot = .top_left, .offset = .{ left, top, 0, 0 }, .size = .{ wide, tall, 0, 0 }, .width_mode = .pixels, .height_mode = .pixels, .layout = .column, .justify = .start, .padding = 10, .gap = 10 };
}

fn called(title: []const u8, window: Window) Window {
    var out = window;
    out.setTitle(title);
    return out;
}

fn addWindow(page: *Page, name: []const u8, panel: Panel, window: Window) !u32 {
    const entity = try page.add(name, page.root, panel);
    try page.instance.world.setComponent(entity, Window, window);
    return entity;
}

/// A window with one button in it, 60 px tall.
fn withButton(page: *Page, name: []const u8, panel: Panel, window: Window) !u32 {
    const entity = try addWindow(page, name, panel, window);
    _ = try page.add("Do", entity, components.Button{ .size = .{ 100, 60, 0, 0 }, .width_mode = .percent });
    return entity;
}

fn partOf(page: *Page, entity: u32, part: layout.Part, piece: u32) !Node {
    for (page.nodes) |node| if (node.entity == entity and node.part == part and node.piece == piece) return node;
    return error.NoSuchPiece;
}

fn put(page: *Page, entity: u32, place: @import("windows.zig").Place) !void {
    try page.instance.view.windows.put(page.instance.view.allocator, entity, place);
    page.instance.view.touch();
}

test "ui.window_layout: one that nobody touched and that has no bar is its panel, to the last bit" {
    // A window whose scale is no whole number: rounding once more would show.
    var page = try Page.init(1366, 768);
    defer page.deinit();
    const plain = try page.add("Plain", page.root, column(100.3, 40.7, 420.5, 300.25));
    _ = try page.add("Do", plain, components.Button{ .size = .{ 100, 61.5, 0, 0 }, .width_mode = .percent });
    const before = try allocator.dupe(Node, try page.layOut());
    defer allocator.free(before);
    try page.instance.world.setComponent(plain, Window, .{});
    const after = try page.layOut();
    try expectEqual(before.len, after.len);
    for (before, after) |*was, *now| {
        try expectEqual(was.rect, now.rect);
        try expectEqual(was.content, now.content);
        try expectEqual(was.clip, now.clip);
        try expectEqual(was.color, now.color);
        try expectEqual(was.focusable, now.focusable);
        try expectEqual(was.parent, now.parent);
    }
}

test "ui.window_layout: a finger hits a title's buttons in the smallest window somebody plays in, and a smaller picture has smaller ones" {
    for ([_]struct { [2]u32, f32 }{ .{ .{ 800, 600 }, 24 }, .{ .{ 576, 324 }, 24 }, .{ .{ 320, 180 }, 14 } }) |case| {
        const size, const least = case;
        var page = try Page.init(size[0], size[1]);
        defer page.deinit();
        const bag = try withButton(&page, "Bag", column(100, 100, 400, 300), called("Bag", .{ .locks = true }));
        const map = try withButton(&page, "Map", column(600, 100, 400, 300), called("Map", .{ .closes = false }));
        _ = try page.layOut();
        for ([_]u32{ window_layout.lock_piece, window_layout.close_piece }) |piece| {
            const rect = (try partOf(&page, bag, .window_button, piece)).rect;
            try expectEqual([2]f32{ least, least }, .{ rect.w, rect.h });
        }
        // Without a button it is the title itself that is pressed.
        try expect((try partOf(&page, map, .title_bar, window_layout.title_piece)).rect.h >= least);
    }
}

test "ui.window_layout: the bar stands over what is in it, with the lock and the cross at its right end" {
    var page = try Page.init(1920, 1080);
    defer page.deinit();
    const bag = try withButton(&page, "Bag", column(100, 100, 400, 300), called("The bag", .{ .locks = true }));
    _ = try page.layOut();
    const frame = try page.node("Bag");
    const bar = try partOf(&page, bag, .title_bar, window_layout.title_piece);
    try expectEqual(layout.Rect{ .x = 100, .y = 100, .w = 400, .h = 300 }, frame.rect);
    try expectEqual(@as(f32, 100), bar.rect.y);
    try expectEqual(@as(f32, 400), bar.rect.w);
    try expect(bar.rect.h > 30 and bar.rect.h < 60);
    try expectEqualStrings("The bag", bar.text);
    // What is in it has that much less room, and stands under it.
    const button = try page.node("Do");
    try expectEqual(bar.rect.bottom() + 10, button.rect.y);
    try expectEqual(frame.rect.bottom() - 10, frame.content.bottom());

    const lock = try partOf(&page, bag, .window_button, window_layout.lock_piece);
    const cross = try partOf(&page, bag, .window_button, window_layout.close_piece);
    try expectEqual(layout.Mark.unlock, lock.mark);
    try expectEqual(layout.Mark.cross, cross.mark);
    try expect(lock.rect.right() < cross.rect.x and cross.rect.right() < bar.rect.right());
    try expect(cross.rect.y > bar.rect.y and cross.rect.bottom() < bar.rect.bottom());
    try expect(bar.focusable and lock.focusable and cross.focusable);
    // No box of its own takes the focus or the pointer from what is in it.
    try expect(!frame.focusable);
}

test "ui.window_layout: its bar and its corner stand round what is in it, and the lint finds nothing wrong with that" {
    var page = try Page.init(1920, 1080);
    defer page.deinit();
    _ = try withButton(&page, "Bag", column(100, 100, 400, 300), called("Bag", .{ .resizes = true, .locks = true }));
    _ = try page.layOut();
    try expectEqual(@as(usize, 1), page.pieces(.title_bar));
    try expectEqual(@as(usize, 1), page.pieces(.window_grip));
    var findings = try dump.lint(allocator, page.nodes, "ui/bag.json");
    defer findings.deinit();
    for (findings.items) |finding| std.debug.print("{t} {s}: {s}\n", .{ finding.rule, finding.widget, finding.message });
    try expectEqual(@as(usize, 0), findings.items.len);
}

test "ui.window_layout: one that is as big as what is in it has room for its bar and its title" {
    var page = try Page.init(1920, 1080);
    defer page.deinit();
    var panel = column(100, 100, 0, 0);
    panel.width_mode = .fit;
    panel.height_mode = .fit;
    const bag = try addWindow(&page, "Bag", panel, called("A title that is a good deal longer than what is in it", .{}));
    _ = try page.add("Do", bag, components.Button{ .size = .{ 120, 60, 0, 0 } });
    _ = try page.layOut();
    const bar = try partOf(&page, bag, .title_bar, window_layout.title_piece);
    const cross = try partOf(&page, bag, .window_button, window_layout.close_piece);
    const frame = try page.node("Bag");
    try expectEqual(bar.rect.h + 10 + 60 + 10, frame.rect.h);
    try expect(frame.rect.w > 400);
    // The words are not cut: they end before the cross.
    try expect(std.mem.indexOf(u8, bar.text, "in it") != null);
    for (bar.runs) |run| try expect(std.mem.indexOf(u8, run.text, "…") == null);
    try expect(bar.rect.x + 14 < cross.rect.x);
}

test "ui.window_layout: it is where the player put it and as big, and wholly on the screen" {
    var page = try Page.init(1920, 1080);
    defer page.deinit();
    const bag = try withButton(&page, "Bag", column(100, 100, 400, 300), called("Bag", .{ .resizes = true }));
    _ = try page.layOut();
    try put(&page, bag, .{ .offset = .{ 50, -30 }, .size = .{ 500, 0 } });
    _ = try page.layOut();
    try expectEqual(layout.Rect{ .x = 150, .y = 70, .w = 500, .h = 300 }, (try page.node("Bag")).rect);
    try expectEqual(@as(f32, 480), (try page.node("Do")).rect.w);

    // A place where it does not fit is as near to that as it does.
    try put(&page, bag, .{ .offset = .{ 5000, 5000 } });
    _ = try page.layOut();
    try expectEqual(layout.Rect{ .x = 1520, .y = 780, .w = 400, .h = 300 }, (try page.node("Bag")).rect);
    try put(&page, bag, .{ .offset = .{ -5000, -5000 } });
    _ = try page.layOut();
    try expectEqual(layout.Rect{ .x = 0, .y = 0, .w = 400, .h = 300 }, (try page.node("Bag")).rect);
    // And back where it was once the screen has the room again.
    try put(&page, bag, .{ .offset = .{ 1300, 50 } });
    page.width = 800;
    page.height = 600;
    _ = try page.layOut();
    const narrow = (try page.node("Bag")).rect;
    try std.testing.expectApproxEqAbs(@as(f32, 800), narrow.right(), 0.01);
    try expect(narrow.x > 500);
    page.width = 1920;
    page.height = 1080;
    _ = try page.layOut();
    try expectEqual(layout.Rect{ .x = 1400, .y = 150, .w = 400, .h = 300 }, (try page.node("Bag")).rect);
    // Nor is it smaller or bigger than it may be.
    page.instance.world.getComponentMut(bag, Window).?.max_size = .{ 600, 0, 0, 0 };
    try put(&page, bag, .{ .size = .{ 5000, 5 } });
    _ = try page.layOut();
    try expectEqual(@as(f32, 600), (try page.node("Bag")).rect.w);
    try expectEqual(@as(f32, 120), (try page.node("Bag")).rect.h);
}

test "ui.window_layout: at another size of the screen the same place is the same part of it" {
    var page = try Page.init(1920, 1080);
    defer page.deinit();
    const bag = try withButton(&page, "Bag", column(100, 100, 400, 300), called("Bag", .{ .resizes = true }));
    _ = try page.layOut();
    try put(&page, bag, .{ .offset = .{ 50, 60 }, .size = .{ 500, 200 } });
    page.width = 3840;
    page.height = 2160;
    _ = try page.layOut();
    try expectEqual(layout.Rect{ .x = 300, .y = 320, .w = 1000, .h = 400 }, (try page.node("Bag")).rect);
}

test "ui.window_layout: one that was made smaller than what is in it shows a part of that" {
    var page = try Page.init(1920, 1080);
    defer page.deinit();
    const bag = try addWindow(&page, "Bag", column(100, 100, 400, 300), called("Bag", .{ .resizes = true, .min_size = .{ 100, 100, 0, 0 } }));
    for ([_][]const u8{ "One", "Two", "Three" }) |name| _ = try page.add(name, bag, components.Button{ .size = .{ 100, 60, 0, 0 }, .width_mode = .percent });
    _ = try page.layOut();
    try put(&page, bag, .{ .size = .{ 0, 140 } });
    _ = try page.layOut();
    const frame = try page.node("Bag");
    const third = try page.node("Three");
    try expect(third.rect.bottom() > frame.rect.bottom());
    try expectEqual(frame.rect.bottom(), third.clip.?.bottom());
    // Its own bar and corner are not cut by that.
    try expectEqual(@as(?layout.Rect, null), (try partOf(&page, bag, .title_bar, window_layout.title_piece)).clip);
    try expectEqual(@as(?layout.Rect, null), (try partOf(&page, bag, .window_grip, 0)).clip);
}

test "ui.window_layout: the one pressed last lies over the others, and what is between them stays where it was" {
    var page = try Page.init(1920, 1080);
    defer page.deinit();
    const map = try addWindow(&page, "Map", column(100, 100, 400, 300), called("Map", .{}));
    _ = try page.add("Between", page.root, components.Button{});
    const bag = try addWindow(&page, "Bag", column(200, 200, 400, 300), called("Bag", .{}));
    _ = try page.layOut();
    try expectOrder(&page, &.{ "Map", "Between", "Bag" });
    try expect(try page.instance.view.windows.raise(allocator, map));
    page.instance.view.touch();
    _ = try page.layOut();
    try expectOrder(&page, &.{ "Bag", "Between", "Map" });
    try expect(!try page.instance.view.windows.raise(allocator, map));
    try expect(try page.instance.view.windows.raise(allocator, bag));
    page.instance.view.touch();
    _ = try page.layOut();
    try expectOrder(&page, &.{ "Map", "Between", "Bag" });
}

fn expectOrder(page: *Page, names: []const []const u8) !void {
    var found: usize = 0;
    for (page.nodes) |node| {
        if (node.part != .none) continue;
        if (node.kind != .panel and node.kind != .button) continue;
        if (found == names.len) return error.OneTooMany;
        try expectEqualStrings(names[found], node.name);
        found += 1;
    }
    try expectEqual(names.len, found);
}

test "ui.window_layout: its bar, its buttons and its corner are the theme's, a window's own first" {
    var page = try Page.init(1920, 1080);
    defer page.deinit();
    page.theme = try theme_mod.fromJson(
        \\{"styles":{
        \\ "window_title":{"fill":"#102030","color":"#ffeecc","size":30,"padding":4,"selected":{"fill":"#405060"}},
        \\ "window_button":{"fill":"#203040","hover":{"fill":"#506070"}},
        \\ "window_grip":{"color":"#00ff00"},
        \\ "chest_title":{"fill":"#aa0000"}}}
    );
    const bag = try withButton(&page, "Bag", column(100, 100, 400, 300), called("Bag", .{ .resizes = true }));
    var golden = called("Chest", .{});
    golden.setStyle("chest");
    const chest = try withButton(&page, "Chest", column(600, 100, 400, 300), golden);
    _ = try page.layOut();
    const bar = try partOf(&page, bag, .title_bar, window_layout.title_piece);
    try expectEqual(theme_mod.parseHex("#102030").?, bar.color);
    try expectEqual(theme_mod.parseHex("#ffeecc").?, bar.text_color);
    try expectEqual(@as(f32, 30), bar.text_size);
    try expectEqual(theme_mod.parseHex("#203040").?, (try partOf(&page, bag, .window_button, window_layout.close_piece)).color);
    try expectEqual(theme_mod.parseHex("#00ff00").?, (try partOf(&page, bag, .window_grip, 0)).text_color);
    try expectEqual(theme_mod.parseHex("#aa0000").?, (try partOf(&page, chest, .title_bar, window_layout.title_piece)).color);
    // What the chest's own style leaves out is the theme's of every window.
    try expectEqual(theme_mod.parseHex("#203040").?, (try partOf(&page, chest, .window_button, window_layout.close_piece)).color);
}

test "ui.window_layout: a locked one has no corner to take, and its title is no stop, but its lock is" {
    var page = try Page.init(1920, 1080);
    defer page.deinit();
    const bag = try withButton(&page, "Bag", column(100, 100, 400, 300), called("Bag", .{ .resizes = true, .locks = true }));
    _ = try page.layOut();
    try expectEqual(@as(usize, 1), page.pieces(.window_grip));
    try put(&page, bag, .{ .is_locked = true });
    _ = try page.layOut();
    try expectEqual(@as(usize, 0), page.pieces(.window_grip));
    try expect(!(try partOf(&page, bag, .title_bar, window_layout.title_piece)).focusable);
    const lock = try partOf(&page, bag, .window_button, window_layout.lock_piece);
    try expect(lock.focusable);
    try expectEqual(layout.Mark.lock, lock.mark);
}

test "ui.window_layout: the edges that would be dragged light up" {
    var page = try Page.init(1920, 1080);
    defer page.deinit();
    const bag = try withButton(&page, "Bag", column(100, 100, 400, 300), called("Bag", .{ .resizes = true }));
    page.instance.view.windows.edge = .{ .entity = bag, .grip = .{ .x = 1 } };
    _ = try page.layOut();
    try expectEqual(@as(usize, 2), page.pieces(.window_grip));
    for (page.nodes) |node| if (node.part == .window_grip and node.mark == .none) {
        try expectEqual(@as(f32, 500), node.rect.right());
        try expectEqual(page.theme.accent, node.color);
        try expect(node.is_ghost and node.rect.w <= 3);
    };
    page.instance.view.windows.edge.grip = .{ .x = -1, .y = -1 };
    page.instance.view.touch();
    _ = try page.layOut();
    try expectEqual(@as(usize, 3), page.pieces(.window_grip));
}

test "ui.window_layout: a picture of the screen at another size leaves the player's window alone" {
    var page = try Page.init(1920, 1080);
    defer page.deinit();
    const bag = try withButton(&page, "Bag", column(100, 100, 400, 300), called("Bag", .{}));
    _ = try page.layOut();
    const own = page.instance.view.windows.own.get(bag).?;
    try expectEqual([2]f32{ 100, 100 }, own.at);
    // The editor's design view shows the file, not what somebody did to it.
    try put(&page, bag, .{ .offset = .{ 300, 0 } });
    var out: std.ArrayList(Node) = .empty;
    defer out.deinit(allocator);
    try layout.layout(allocator, &page.instance.world, .{ .width = 1920, .height = 1080, .theme = &page.theme, .view = &page.instance.view, .is_design = true }, &out);
    try expectEqual(@as(f32, 100), out.items[1].rect.x);
}
