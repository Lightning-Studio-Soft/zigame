//! A screen's rectangles kept from one frame to the next.
const std = @import("std");
const testing = std.testing;
const components = @import("../components/mod.zig");
const enlarge = @import("enlarge.zig");
const kept_mod = @import("kept.zig");
const layout = @import("layout.zig");
const Page = @import("page_test_kit.zig").Page;

fn at(page: *Page, width: u32, height: u32, leads: bool) ![]const layout.Node {
    return kept_mod.nodes(testing.allocator, &page.instance.world, .{
        .width = width,
        .height = height,
        .theme = &page.theme,
        .view = &page.instance.view,
        .data = &page.store,
        .environment = page.environment,
    }, leads);
}

test "a screen is laid out again when something it is made of changed, and not before" {
    var page = try Page.init(1920, 1080);
    defer page.deinit();
    const list = try page.list("Stock", "stock", 400, 300);
    const label = try page.line("Name", list, "{item.name}", 40);
    _ = label;
    const set = try page.fill("stock", 50);
    _ = try page.layOut();
    const passes = page.instance.view.stats.passes;
    for (0..60) |_| _ = try page.layOut();
    try testing.expectEqual(passes, page.instance.view.stats.passes);
    try testing.expectEqual(@as(u64, 60), page.instance.view.stats.unchanged);

    // Each of these is one more, and only one: the theme (or its words), the
    // world, a table a list shows, what the player does, the focus.
    page.environment += 1;
    _ = try page.layOut();
    page.instance.world.getComponentMut(list, components.List).?.gap = 6;
    _ = try page.layOut();
    _ = try set.update(0, &.{.{ .name = "name", .value = .{ .text = "Bow" } }});
    _ = try page.layOut();
    page.instance.view.setHover(.{ .entity = list }, .{});
    _ = try page.layOut();
    page.instance.focus = list;
    _ = try page.layOut();
    _ = try page.layOut();
    try testing.expectEqual(passes + 5, page.instance.view.stats.passes);

    // A table no list of it shows is nothing to it.
    _ = try page.fill("other", 5);
    _ = try page.layOut();
    try testing.expectEqual(passes + 5, page.instance.view.stats.passes);
}

test "what stands in each row a list shows is counted among the things on a screen" {
    var page = try Page.init(1920, 1080);
    defer page.deinit();
    const list = try page.list("Stock", "stock", 400, 300);
    const card = try page.add("Card", list, components.Panel{ .height_mode = .pixels, .size = .{ 100, 40, 0, 0 }, .padding = 0 });
    _ = try page.line("Name", card, "{item.name}", 20);
    _ = try page.fill("stock", 300);
    // Not laid out yet: the screen, the list, and the row it is made with.
    try testing.expectEqual(4, page.instance.things());
    _ = try page.layOut();
    var cards: usize = 0;
    for (page.nodes) |*node| cards += @intFromBool(std.mem.eql(u8, node.name, "Card"));
    try testing.expect(cards >= 6 and cards < 20);
    try testing.expectEqual(4 + 2 * cards, page.instance.things());
}

test "how much larger a screen is shown is asked when what it shows is another, and never for a quiet frame" {
    var page = try Page.init(1920, 1080);
    defer page.deinit();
    const line = try page.line("Name", page.root, "Ready", 40);
    // It has room for half of what was asked for, and is told what it said before.
    const Asked = struct {
        times: usize = 0,
        before: enlarge.Found = .{},

        fn call(ctx: *anyopaque, options: *const layout.Options, before: enlarge.Found) std.mem.Allocator.Error!enlarge.Found {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.times += 1;
            self.before = before;
            return .{ .wanted = 2, .larger = if (options.width == 1920) 1.5 else 1 };
        }

        fn frame(self: *@This(), shown: *Page, width: u32) ![]const layout.Node {
            return kept_mod.nodes(testing.allocator, &shown.instance.world, .{
                .width = width,
                .height = 1080,
                .theme = &shown.theme,
                .view = &shown.instance.view,
                .enlarge = .{ .ctx = self, .call = call },
            }, width == 1920);
        }
    };
    var asked = Asked{};
    const tall = struct {
        fn of(nodes: []const layout.Node) f32 {
            return nodes[nodes.len - 1].rect.h;
        }
    }.of;
    try testing.expectEqual(@as(f32, 60), tall(try asked.frame(&page, 1920)));
    try testing.expectEqual(@as(f32, 1.5), page.instance.view.larger());
    for (0..60) |_| _ = try asked.frame(&page, 1920);
    try testing.expectEqual(@as(usize, 1), asked.times);
    try testing.expectEqual(enlarge.Found{}, asked.before);

    page.instance.world.getComponentMut(line, components.Text).?.setText("Steady");
    _ = try asked.frame(&page, 1920);
    try testing.expectEqual(@as(usize, 2), asked.times);
    try testing.expectEqual(enlarge.Found{ .wanted = 2, .larger = 1.5 }, asked.before);

    // A picture of it in a narrower window is asked for itself, and the player's own
    // window is not asked again after it.
    try testing.expectEqual(@as(f32, 40), tall(try asked.frame(&page, 1280)));
    try testing.expectEqual(@as(f32, 60), tall(try asked.frame(&page, 1920)));
    try testing.expectEqual(@as(usize, 3), asked.times);
    try testing.expectEqual(@as(f32, 1.5), page.instance.view.larger());
}

test "a picture at another size keeps the player's own frame, and leaves the scroll alone" {
    var page = try Page.init(1920, 1080);
    defer page.deinit();
    const list = try page.list("Stock", "stock", 400, 300);
    _ = try page.line("Name", list, "{item.name}", 40);
    _ = try page.fill("stock", 500);
    _ = try at(&page, 1920, 1080, true);
    const held = page.instance.view.lists.get(list).?;
    held.scroll.jump(4400);
    page.instance.view.touch();
    const own = try at(&page, 1920, 1080, true);
    const passes = page.instance.view.stats.passes;
    const scroll = held.scroll;

    // Half the size: the same rows, and the player's scroll as it was.
    const small = try at(&page, 960, 540, false);
    try testing.expectEqual(scroll, held.scroll);
    const first = struct {
        fn row(nodes: []const layout.Node) u32 {
            for (nodes) |node| if (node.part == .row) return node.row_index;
            return 0;
        }
    }.row;
    try testing.expectEqual(first(own), first(small));
    try testing.expectEqual(passes + 1, page.instance.view.stats.passes);
    _ = try at(&page, 1920, 1080, true);
    _ = try at(&page, 960, 540, false);
    try testing.expectEqual(passes + 1, page.instance.view.stats.passes);

    // A third size takes the place of the one not used for longest.
    _ = try at(&page, 3840, 2160, false);
    _ = try at(&page, 960, 540, false);
    try testing.expectEqual(passes + 2, page.instance.view.stats.passes);
    _ = try at(&page, 1920, 1080, true);
    try testing.expectEqual(passes + 3, page.instance.view.stats.passes);
    try testing.expectEqual(scroll, held.scroll);
}
