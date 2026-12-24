//! Where a pad gets to on a screen: `reach.zig`.
const std = @import("std");
const components = @import("../components/mod.zig");
const layout = @import("layout.zig");
const reach = @import("reach.zig");
const Page = @import("page_test_kit.zig").Page;

const testing = std.testing;

fn nodesOf(ctx: *anyopaque) error{OutOfMemory}![]const layout.Node {
    const page: *Page = @ptrCast(@alignCast(ctx));
    return page.layOut();
}

/// The walk of the whole page, as the check goes on it.
fn walk(page: *Page, arena: std.mem.Allocator) !reach.Found {
    _ = try page.frame(.{});
    return reach.walk(arena, &page.instance, .{ .ctx = page, .nodes = nodesOf }, .{
        .is_arrows = true,
        .is_pad = true,
        .tables = &page.store,
        .scale = layout.scaleOf(&page.theme, page.width, page.height),
        .room = .{ @floatFromInt(page.width), @floatFromInt(page.height) },
    });
}

fn button(x: f32, y: f32) components.Button {
    return .{ .anchor = .top_left, .pivot = .top_left, .offset = .{ x, y, 0, 0 }, .size = .{ 100, 40, 0, 0 } };
}

fn nameOf(page: *Page, stop: reach.Stop) []const u8 {
    return page.instance.world.getName(stop.spot.entity) orelse "nothing";
}

test "ui.reach: from where it begins a pad comes to everything in a column, and back" {
    var page = try Page.init(1920, 1080);
    defer page.deinit();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    for ([_][]const u8{ "Play", "Options", "Quit" }, 0..) |name, index| _ = try page.add(name, page.root, button(200, 100 + 60 * @as(f32, @floatFromInt(index))));
    const found = try walk(&page, arena_state.allocator());
    try testing.expectEqualStrings("Play", nameOf(&page, found.start.?));
    try testing.expectEqual(@as(usize, 3), found.stops.len);
    try testing.expectEqual(@as(usize, 0), found.missed.len);
    try testing.expectEqual(@as(usize, 0), found.stuck.len);
    // The focus is where it was.
    try testing.expectEqual(found.start.?.spot.entity, page.instance.focus);
}

test "ui.reach: what no direction leads to is named with what stands nearest, and which way it is from there" {
    var page = try Page.init(1920, 1080);
    defer page.deinit();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    // The one between four that stand in line is passed by from each of them.
    for ([_][]const u8{ "Bow", "Axe", "Rope", "Lamp" }, [_][2]f32{ .{ 200, 200 }, .{ 340, 200 }, .{ 200, 400 }, .{ 340, 400 } }) |name, at| {
        _ = try page.add(name, page.root, button(at[0], at[1]));
    }
    _ = try page.add("Lost", page.root, button(272, 304));
    const found = try walk(&page, arena_state.allocator());
    try testing.expectEqual(@as(usize, 4), found.stops.len);
    try testing.expectEqual(@as(usize, 1), found.missed.len);
    const nodes = try page.layOut();
    try testing.expectEqualStrings("Lost", nodes[found.missed[0].index].name);
    try testing.expectEqualStrings("Lamp", nodes[found.missed[0].nearest.?].name);
    try testing.expectEqual(.up, found.missed[0].way);
    try testing.expectEqual(@as(usize, 0), found.stuck.len);
}

fn hasStop(page: *Page, found: *const reach.Found, name: []const u8) bool {
    for (found.stops) |stop| if (std.mem.eql(u8, nameOf(page, stop), name)) return true;
    return false;
}

test "ui.reach: what a pad comes to and never leaves again is named" {
    var page = try Page.init(1920, 1080);
    defer page.deinit();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    _ = try page.add("Play", page.root, button(200, 100));
    // Left and right change what it says, and nothing stands over it or under it.
    _ = try page.add("Volume", page.root, components.Slider{ .anchor = .top_left, .pivot = .top_left, .offset = .{ 500, 100, 0, 0 }, .size = .{ 300, 40, 0, 0 }, .value = 0.5 });
    const found = try walk(&page, arena_state.allocator());
    try testing.expectEqualStrings("Play", nameOf(&page, found.start.?));
    try testing.expectEqual(@as(usize, 0), found.missed.len);
    try testing.expectEqual(@as(usize, 1), found.stuck.len);
    try testing.expectEqualStrings("Volume", nameOf(&page, found.stuck[0]));
}

test "ui.reach: in a panel that scrolls everything is come to, and it is scrolled to where it began when that is over" {
    var page = try Page.init(1920, 1080);
    defer page.deinit();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const shelf = try page.add("Shelf", page.root, components.Panel{
        .anchor = .top_left,
        .pivot = .top_left,
        .offset = .{ 100, 100, 0, 0 },
        .size = .{ 300, 300, 0, 0 },
        .width_mode = .pixels,
        .height_mode = .pixels,
        .layout = .column,
        .justify = .start,
        .gap = 10,
        .scroll = .vertical,
    });
    for ([_][]const u8{ "Ash", "Birch", "Cedar", "Elm", "Fir", "Hazel", "Larch", "Maple", "Oak", "Pine", "Rowan", "Yew" }) |name| {
        _ = try page.add(name, shelf, components.Button{ .size = .{ 200, 60, 0, 0 } });
    }
    const found = try walk(&page, arena_state.allocator());
    try testing.expectEqual(@as(usize, 0), found.missed.len);
    try testing.expectEqual(@as(usize, 0), found.stuck.len);
    try testing.expect(hasStop(&page, &found, "Yew"));
    const area = page.instance.view.areas.get(shelf).?;
    try testing.expect(area.y.canScroll());
    try testing.expect(!area.y.isMoving());
    try testing.expectEqual(@as(f64, 0), area.y.offset);
}

test "ui.reach: what stands under a list of thousands is come to from its last row" {
    var page = try Page.init(1920, 1080);
    defer page.deinit();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const list = try page.list("Goods", "goods", 400, 400);
    page.instance.world.getComponentMut(list, components.List).?.select = .one;
    _ = try page.line("Name", list, "{item.name}", 40);
    _ = try page.fill("goods", 5000);
    _ = try page.add("Leave", page.root, button(150, 500));
    const found = try walk(&page, arena_state.allocator());
    try testing.expectEqual(@as(usize, 0), found.missed.len);
    try testing.expectEqual(@as(usize, 0), found.stuck.len);
    try testing.expect(hasStop(&page, &found, "Leave"));
}

test "ui.reach: what the last row alone leads to is come to: that row is gone to like the first" {
    var page = try Page.init(1920, 1080);
    defer page.deinit();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    // In a column nothing is at the side of a row.
    const box = try page.add("Box", page.root, components.Panel{ .layout = .column, .justify = .start, .gap = 10, .padding = 0, .size = .{ 400, 600, 0, 0 }, .width_mode = .pixels, .height_mode = .pixels });
    var goods = components.List{ .size = .{ 400, 400, 0, 0 }, .select = .one };
    goods.setItems("goods");
    _ = try page.line("Name", try page.add("Goods", box, goods), "{item.name}", 40);
    _ = try page.fill("goods", 5000);
    _ = try page.add("Leave", box, components.Button{ .size = .{ 200, 60, 0, 0 } });
    const found = try walk(&page, arena_state.allocator());
    try testing.expectEqual(@as(usize, 0), found.missed.len);
    try testing.expect(hasStop(&page, &found, "Leave"));
}

test "ui.reach: a list stands where it stood when that is over" {
    var page = try Page.init(1920, 1080);
    defer page.deinit();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const list = try page.list("Goods", "goods", 400, 400);
    page.instance.world.getComponentMut(list, components.List).?.select = .one;
    _ = try page.line("Name", list, "{item.name}", 40);
    _ = try page.fill("goods", 5000);
    _ = try page.frame(.{});
    const held = page.instance.view.lists.get(list).?;
    held.scroll.jump(4000);
    page.instance.view.touch();
    _ = try page.frame(.{});
    const first = held.anchor;
    _ = try walk(&page, arena_state.allocator());
    try testing.expectEqual(@as(f64, 4000), held.scroll.offset);
    _ = try page.frame(.{});
    try testing.expectEqual(@as(f64, 4000), held.scroll.offset);
    try testing.expectEqual(first, held.anchor);
}

test "ui.reach: of a list of thousands three rows are gone to, and what is beside them is found from each" {
    var page = try Page.init(1920, 1080);
    defer page.deinit();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const list = try page.list("Goods", "goods", 400, 400);
    page.instance.world.getComponentMut(list, components.List).?.select = .one;
    _ = try page.line("Name", list, "{item.name}", 40);
    _ = try page.fill("goods", 5000);
    _ = try page.add("Buy", page.root, button(1300, 540));
    // Down leads here from the last of the five thousand alone.
    _ = try page.add("Leave", page.root, button(910, 800));
    const found = try walk(&page, arena_state.allocator());
    try testing.expectEqual(@as(usize, 0), found.missed.len);
    try testing.expectEqual(@as(usize, 0), found.stuck.len);
    try testing.expect(found.stops.len >= 4 and found.stops.len <= 6);
}
