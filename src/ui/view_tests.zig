//! What a player is doing with a screen.
const std = @import("std");
const testing = std.testing;
const components = @import("../components/mod.zig");
const view_mod = @import("view.zig");
const data = @import("data.zig");
const Page = @import("page_test_kit.zig").Page;

test "a column pressed sorts by its value, pressed again the other way round" {
    var held = view_mod.ListView{ .allocator = testing.allocator };
    defer held.deinit();
    held.sortBy("price");
    try testing.expectEqualStrings("price", held.getSort());
    held.sortBy("price");
    try testing.expectEqualStrings("-price", held.getSort());
    held.sortBy("price");
    try testing.expectEqualStrings("price", held.getSort());
    held.sortBy("name");
    try testing.expectEqualStrings("name", held.getSort());
    // A name longer than there is room for is cut, never written past the end.
    const long: [200]u8 = @splat('n');
    held.sortBy(&long);
    held.sortBy(held.getSort());
    try testing.expect(held.getSort().len <= components.ui_list_mod.max_value_len + 1);
    try testing.expectEqual(@as(u8, '-'), held.getSort()[0]);
}

test "what is said twice is one change" {
    var view = view_mod.View.init(testing.allocator);
    defer view.deinit();
    const before = view.revision;
    view.setHover(.{ .entity = 4, .row = 9 }, .{ .entity = 3, .row = 9 });
    view.setHover(.{ .entity = 4, .row = 9 }, .{ .entity = 3, .row = 9 });
    view.setPressed(.{ .entity = 4 });
    view.setPressed(.{ .entity = 4 });
    view.setFocusPlace(2, 0);
    view.setFocusPlace(2, 0);
    try testing.expectEqual(before + 3, view.revision);
    // Nothing glides: a frame is no change either.
    (try view.areaOf(7)).y.measure(900, 100);
    try testing.expect(!view.step());
    try testing.expectEqual(before + 3, view.revision);
    (try view.areaOf(7)).y.to(400);
    try testing.expect(view.step());
    try testing.expectEqual(before + 4, view.revision);
}

test "the names a screen's lists and conditions ask for are found once, and only those" {
    var page = try Page.init(1920, 1080);
    defer page.deinit();
    const list = try page.list("Stock", "stock", 400, 300);
    page.instance.world.getComponentMut(list, components.List).?.setFilter("{item.name} ~ {search}");
    _ = try page.line("Name", list, "{index}. {item.name} costs {item.price:,} of {coins}", 40);
    const button = try page.add("Buy", page.root, components.Button{});
    var shown = components.ShowWhen{};
    shown.setWhen("{coins} >= {Stock.selected.price}; {open}");
    try page.instance.world.setComponent(button, components.ShowWhen, shown);

    var asked = Asked{};
    const outside: @import("words.zig").Outside = .{ .ctx = &asked, .lookup = Asked.find };
    _ = try page.instance.view.outside.hash(testing.allocator, .{ .world = &page.instance.world, .outside = outside });
    try testing.expectEqualStrings("coins search Stock.selected.price open ", asked.names[0..asked.len]);
    asked.len = 0;
    const first = try page.instance.view.outside.hash(testing.allocator, .{ .world = &page.instance.world, .outside = outside });
    try testing.expectEqualStrings("coins search Stock.selected.price open ", asked.names[0..asked.len]);
    asked.answer = 5;
    try testing.expect(first != try page.instance.view.outside.hash(testing.allocator, .{ .world = &page.instance.world, .outside = outside }));
}

const Asked = struct {
    names: [256]u8 = undefined,
    len: usize = 0,
    answer: f64 = 1,

    fn find(ctx: *anyopaque, name: []const u8, _: []u8) ?data.Value {
        const self: *Asked = @ptrCast(@alignCast(ctx));
        const room = self.names[self.len..];
        const said = std.fmt.bufPrint(room, "{s} ", .{name}) catch return null;
        self.len += said.len;
        return .{ .number = self.answer };
    }
};
