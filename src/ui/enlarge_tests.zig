//! Tests for how much larger a screen can be shown (`ui/enlarge.zig`).
const std = @import("std");
const World = @import("../ecs/world.zig").World;
const components = @import("../components/mod.zig");
const enlarge = @import("enlarge.zig");
const layout_mod = @import("layout.zig");
const theme_mod = @import("theme.zig");
const Shown = @import("page_test_kit.zig").Page;

const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

/// A screen of 1920 x 1080 with what a test puts on it.
const Page = struct {
    world: World,
    root: layout_mod.Entity,
    theme: theme_mod.Theme,

    fn init() !Page {
        var world = World.init(allocator);
        const root = try world.createEntity();
        try world.setComponent(root, components.Screen, .{});
        return .{ .world = world, .root = root, .theme = theme_mod.default() };
    }

    fn deinit(self: *Page) void {
        self.world.deinit();
    }

    /// `words` at a corner of the window, `offset` from it.
    fn text(self: *Page, words: []const u8, corner: components.ui_common.Anchor, offset: [2]f32, size: [2]f32) !void {
        const entity = try self.world.createEntity();
        try self.world.setParent(entity, self.root);
        var widget: components.Text = .{ .anchor = corner, .pivot = corner, .offset = .{ offset[0], offset[1], 0, 0 }, .width_mode = .pixels, .height_mode = .pixels, .size = .{ size[0], size[1], 0, 0 }, .text_size = 30 };
        widget.setText(words);
        try self.world.setComponent(entity, components.Text, widget);
    }

    fn options(self: *const Page) layout_mod.Options {
        return .{ .width = 1920, .height = 1080, .theme = &self.theme };
    }

    fn fitting(self: *const Page, wanted: f32) !f32 {
        return enlarge.fitting(allocator, &self.world, self.options(), wanted, null);
    }

    fn expectBetween(self: *const Page, least: f32, most: f32) !void {
        const found = try self.fitting(2);
        if (found > least and found < most) return;
        std.debug.print("{d:.3} times as large, not between {d} and {d}\n", .{ found, least, most });
        return error.TestUnexpectedResult;
    }
};

test "a screen with room is as large as the player asked, and nothing asked for leaves it alone" {
    var page = try Page.init();
    defer page.deinit();
    try page.text("Lives 3", .top_left, .{ 24, 24 }, .{ 200, 48 });
    try page.text("1200", .top_right, .{ -24, 24 }, .{ 200, 48 });
    try expectEqual(@as(f32, 2), try page.fitting(2));
    try expectEqual(@as(f32, 1.3), try page.fitting(1.3));
    try expectEqual(@as(f32, 1), try page.fitting(1));
    try expectEqual(@as(f32, 1), try page.fitting(std.math.nan(f32)));
}

test "words that would cover each other or leave the window keep it smaller, and still larger than it was" {
    var page = try Page.init();
    defer page.deinit();
    // Two lines on one row: 700 and 800 of the 1920 pixels it has.
    try page.text("What is on the left", .top_left, .{ 20, 20 }, .{ 700, 48 });
    try page.text("What is on the right", .top_right, .{ -20, 20 }, .{ 800, 48 });
    try page.expectBetween(1.15, 1.3);
    // A third, nearly as wide as the window.
    try page.text("A long line at the bottom", .bottom_left, .{ 10, -10 }, .{ 1800, 48 });
    try page.expectBetween(1.04, 1.07);
}

test "what is out of the window or covered already is nobody's reason to stay small" {
    var page = try Page.init();
    defer page.deinit();
    try page.text("Half of it is outside", .top_left, .{ -100, 20 }, .{ 400, 48 });
    try page.text("A shadow of it", .top_left, .{ -98, 22 }, .{ 400, 48 });
    try expectEqual(@as(f32, 2), try page.fitting(2));
}

test "words in a part of the window stop where they would be cut off" {
    var page = try Page.init();
    defer page.deinit();
    // 28 letters at 30 px, half as wide as high: 420 of the 480 pixels a quarter
    // of the window has, which does not grow.
    const entity = try page.world.createEntity();
    try page.world.setParent(entity, page.root);
    var widget: components.Text = .{ .anchor = .top_left, .pivot = .top_left, .width_mode = .percent, .size = .{ 25, 100, 0, 0 }, .text_size = 30, .wrap = false };
    widget.setText("Twenty-eight letters of text");
    try page.world.setComponent(entity, components.Text, widget);
    try page.expectBetween(1.09, 1.2);
}

test "what stands on a panel stays on it" {
    var page = try Page.init();
    defer page.deinit();
    // Four lines of 120 on 60 percent of the window's height, 480 of its 648
    // pixels, and the panel does not grow with them.
    const panel = try page.world.createEntity();
    try page.world.setParent(panel, page.root);
    try page.world.setComponent(panel, components.Panel, .{ .layout = .column, .anchor = .center, .pivot = .center, .width_mode = .percent, .height_mode = .percent, .size = .{ 90, 60, 0, 0 }, .padding = 0, .gap = 0 });
    for (0..4) |_| {
        const line = try page.world.createEntity();
        try page.world.setParent(line, panel);
        var widget: components.Text = .{ .width_mode = .percent, .height_mode = .pixels, .size = .{ 100, 120, 0, 0 }, .text_size = 30 };
        widget.setText("One of four");
        try page.world.setComponent(line, components.Text, widget);
    }
    try page.expectBetween(1.29, 1.36);
}

test "a list is no reason to stay small, however many rows it has" {
    var page = try Shown.init(1920, 1080);
    defer page.deinit();
    const list = try page.list("Stock", "stock", 600, 300);
    _ = try page.line("Name", list, "{item.name}", 40);
    _ = try page.fill("stock", 5000);
    // Somebody is at it: far down, with a row chosen.
    _ = try page.layOut();
    const held = page.instance.view.lists.get(list).?;
    held.scroll.jump(90_000);
    try held.selected.put(held.allocator, 7, {});
    page.instance.view.touch();
    _ = try page.layOut();
    const passes = page.instance.view.stats;
    const options = layout_mod.Options{ .width = 1920, .height = 1080, .theme = &page.theme, .view = &page.instance.view, .data = &page.store };
    try expectEqual(@as(f32, 2), try enlarge.fitting(allocator, &page.instance.world, options, 2, null));
    // What it found it found beside what is shown: the player's place is as it was.
    try expectEqual(passes, page.instance.view.stats);
    try expectEqual(@as(f64, 90_000), held.scroll.offset);
}

test "what stands in something that scrolls has the room it wants" {
    for ([_]struct { components.ui_common.ScrollMode, [2]f32 }{
        .{ .vertical, .{ 1.99, 2.01 } },
        // Five lines of 100 in half the window's height, 540.
        .{ .none, .{ 1.04, 1.09 } },
    }) |case| {
        const scroll, const range = case;
        var page = try Shown.init(1920, 1080);
        defer page.deinit();
        const column = try page.add("Column", page.root, components.Panel{ .layout = .column, .width_mode = .percent, .height_mode = .percent, .size = .{ 50, 50, 0, 0 }, .padding = 0, .gap = 0, .justify = .start, .scroll = scroll });
        for (0..5) |_| _ = try page.line("Line", column, "One of five", 100);
        const options = layout_mod.Options{ .width = 1920, .height = 1080, .theme = &page.theme };
        const found = try enlarge.fitting(allocator, &page.instance.world, options, 2, null);
        errdefer std.debug.print("{t}: {d:.3} times as large\n", .{ scroll, found });
        try expect(found > range[0] and found < range[1]);
    }
}

test "a screen that changes with the window is asked for each size, and left as it is for the one it gets" {
    var page = try Page.init();
    defer page.deinit();
    try page.text("A line", .top_left, .{ 20, 20 }, .{ 900, 48 });
    // It says itself that it has no room past a half more.
    const Asked = struct {
        last: f32 = 0,
        times: usize = 0,

        fn call(ctx: *anyopaque, larger: f32) bool {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.last = larger;
            self.times += 1;
            return larger <= 1.5;
        }
    };
    var asked: Asked = .{};
    const share = try enlarge.fitting(allocator, &page.world, page.options(), 2, .{ .ctx = &asked, .call = Asked.call });
    try expect(share > 1.4 and share <= 1.5);
    try expectEqual(share, asked.last);
    asked = .{};
    try expectEqual(@as(f32, 1), try enlarge.fitting(allocator, &page.world, page.options(), 1, .{ .ctx = &asked, .call = Asked.call }));
    try expectEqual(@as(f32, 1), asked.last);
}

test "a box that has to stand in the window is as large as asked for a few lines, and smaller the more it says, down to half" {
    // Four lines, so many pixels tall together, and 24 left free over and under them.
    for ([_]struct { f32, f32 }{ .{ 400, 2 }, .{ 800, 1.25 }, .{ 1600, 0.65 }, .{ 4000, 0.5 } }) |case| {
        const tall, const wanted = case;
        var page = try Page.init();
        defer page.deinit();
        const panel = try page.world.createEntity();
        try page.world.setParent(panel, page.root);
        try page.world.setComponent(panel, components.Panel, .{ .layout = .column, .anchor = .center, .pivot = .center, .width_mode = .pixels, .height_mode = .fit, .size = .{ 900, 0, 0, 0 }, .padding = 0, .gap = 0 });
        for (0..4) |_| {
            const line = try page.world.createEntity();
            try page.world.setParent(line, panel);
            var widget: components.Text = .{ .width_mode = .percent, .height_mode = .pixels, .size = .{ 100, tall / 4, 0, 0 }, .text_size = 30 };
            widget.setText("Said");
            try page.world.setComponent(line, components.Text, widget);
        }
        // Wherever it begins to look, it finds the same.
        for ([_]f32{ 0.5, 1, 2, 4 }) |before| {
            const found = try enlarge.standing(allocator, &page.world, page.options(), .{ .entity = panel, .before = before }, 2, null);
            errdefer std.debug.print("{d} pixels, from {d}: {d:.3} times as large, not {d}\n", .{ tall, before, found, wanted });
            try std.testing.expectApproxEqAbs(wanted, found, 0.001);
        }
    }
}
