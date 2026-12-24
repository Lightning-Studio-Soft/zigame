//! The way a pad has to a widget: `way.zig`.
const std = @import("std");
const components = @import("../components/mod.zig");
const interact = @import("interact.zig");
const layout = @import("layout.zig");
const way = @import("way.zig");
const Page = @import("page_test_kit.zig").Page;

const testing = std.testing;

const Wanted = union(enum) {
    /// The widget of that name.
    name: []const u8,
    row: struct { list: u32, position: usize },
};

/// The presses it takes to come there, a letter each (u, d, l, r), pressed as they are said.
fn walk(page: *Page, wanted: Wanted) ![]const u8 {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const Said = struct {
        var letters: [256]u8 = undefined;
    };
    _ = try page.frame(.{});
    for (0..Said.letters.len) |count| {
        _ = arena_state.reset(.retain_capacity);
        const given = interact.Input{ .is_pad = true, .tables = &page.store, .scale = 1, .room = .{ @floatFromInt(page.width), @floatFromInt(page.height) } };
        const press = switch (try way.next(arena_state.allocator(), &page.instance, page.nodes, &given, try goalOf(page, wanted))) {
            .there => return Said.letters[0..count],
            .none => return error.NoWay,
            .press => |direction| direction,
        };
        Said.letters[count] = @tagName(press)[0];
        _ = try page.frame(.{ .is_pad = true, .up = press == .up, .down = press == .down, .left = press == .left, .right = press == .right });
        // A list goes along with its focus.
        for (0..30) |_| _ = try page.frame(.{});
    }
    return error.TooFar;
}

fn goalOf(page: *Page, wanted: Wanted) !way.Goal {
    switch (wanted) {
        .name => |name| for (page.nodes, 0..) |*node, index| {
            if (node.part == .none and std.mem.eql(u8, node.name, name)) return .{ .node = index };
        } else return error.NoSuchWidget,
        .row => |row| {
            for (page.nodes, 0..) |*node, index| {
                if (node.part == .row and node.entity == row.list and node.row_index == row.position) return .{ .node = index };
            }
            return .{ .row = .{ .list = row.list, .position = row.position } };
        },
    }
}

fn button(x: f32, y: f32) components.Button {
    return .{ .anchor = .top_left, .pivot = .top_left, .offset = .{ x, y, 0, 0 }, .size = .{ 120, 56, 0, 0 } };
}

test "ui.way: down a column and up again is a press a line, and across is by the fewest" {
    var page = try Page.init(1920, 1080);
    defer page.deinit();
    const box = try page.add("Box", page.root, components.Panel{ .layout = .column, .justify = .start, .gap = 8, .size = .{ 600, 600, 0, 0 }, .width_mode = .pixels, .height_mode = .pixels });
    for ([_][2][]const u8{ .{ "Bow", "Sell bow" }, .{ "Axe", "Sell axe" }, .{ "Rope", "Sell rope" } }) |names| {
        const line = try page.add("Line", box, components.Panel{ .layout = .row, .justify = .start, .gap = 8, .padding = 0, .size = .{ 100, 60, 0, 0 }, .height_mode = .pixels });
        for (names) |name| _ = try page.add(name, line, components.Button{ .size = .{ 200, 56, 0, 0 } });
    }
    try testing.expectEqualStrings("dd", try walk(&page, .{ .name = "Rope" }));
    try testing.expectEqualStrings("uu", try walk(&page, .{ .name = "Bow" }));
    try testing.expectEqualStrings("", try walk(&page, .{ .name = "Bow" }));
    const across = try walk(&page, .{ .name = "Sell rope" });
    try testing.expectEqual(@as(usize, 3), across.len);
    try testing.expectEqualStrings("Sell rope", page.instance.world.getName(page.instance.focus).?);
}

test "ui.way: a row that is too far off to be drawn is come to, from either end" {
    var page = try Page.init(1920, 1080);
    defer page.deinit();
    const list = try page.list("Goods", "goods", 400, 300);
    page.instance.world.getComponentMut(list, components.List).?.select = .one;
    _ = try page.line("Name", list, "{item.name}", 40);
    _ = try page.fill("goods", 40);
    _ = try page.add("Buy", page.root, button(600, 20));
    try testing.expectEqual(@as(usize, 33), (try walk(&page, .{ .row = .{ .list = list, .position = 33 } })).len);
    // From the last row in sight the button beside the list is a short cut to the first.
    try testing.expectEqual(@as(usize, 27), (try walk(&page, .{ .row = .{ .list = list, .position = 2 } })).len);
    // What is beside the list is one press from any of its rows.
    try testing.expectEqualStrings("r", try walk(&page, .{ .name = "Buy" }));
}

test "ui.way: in a list with one row in sight the next is a press away, though nobody sees it yet" {
    var page = try Page.init(1920, 1080);
    defer page.deinit();
    const list = try page.list("Goods", "goods", 400, 40);
    page.instance.world.getComponentMut(list, components.List).?.select = .one;
    _ = try page.line("Name", list, "{item.name}", 40);
    _ = try page.fill("goods", 12);
    try testing.expectEqualStrings("ddddd", try walk(&page, .{ .row = .{ .list = list, .position = 5 } }));
    try testing.expectEqualStrings("uuu", try walk(&page, .{ .row = .{ .list = list, .position = 2 } }));
}

test "ui.way: the two ways that move a slider's knob do not lead away from it" {
    var page = try Page.init(1920, 1080);
    defer page.deinit();
    const box = try page.add("Box", page.root, components.Panel{ .layout = .column, .justify = .start, .gap = 8, .size = .{ 700, 600, 0, 0 }, .width_mode = .pixels, .height_mode = .pixels });
    const line = try page.add("Line", box, components.Panel{ .layout = .row, .justify = .start, .gap = 8, .padding = 0, .size = .{ 100, 60, 0, 0 }, .height_mode = .pixels });
    const loud = try page.add("Loud", line, components.Slider{ .value = 0.5, .size = .{ 300, 56, 0, 0 } });
    _ = try page.add("Reset", line, components.Button{ .size = .{ 200, 56, 0, 0 } });
    const below = try page.add("Below", box, components.Panel{ .layout = .row, .justify = .start, .gap = 8, .padding = 0, .size = .{ 100, 60, 0, 0 }, .height_mode = .pixels });
    _ = try page.add("Done", below, components.Button{ .size = .{ 200, 56, 0, 0 } });
    try testing.expectEqualStrings("d", try walk(&page, .{ .name = "Done" }));
    try testing.expectEqualStrings("u", try walk(&page, .{ .name = "Loud" }));
    // Nothing leads from here to what stands beside it, and nothing was moved to find out.
    try testing.expectError(error.NoWay, walk(&page, .{ .name = "Reset" }));
    try testing.expectEqual(@as(f32, 0.5), page.instance.world.getComponent(loud, components.Slider).?.value);
    try testing.expectEqualStrings("Loud", page.instance.world.getName(page.instance.focus).?);
}

test "ui.way: what no press leads to is said to have none" {
    var page = try Page.init(1920, 1080);
    defer page.deinit();
    // The one between four that stand in line is passed by from each of them.
    for ([_][]const u8{ "Bow", "Axe", "Rope", "Lamp" }, [_][2]f32{ .{ 200, 200 }, .{ 340, 200 }, .{ 200, 400 }, .{ 340, 400 } }) |name, at| {
        _ = try page.add(name, page.root, button(at[0], at[1]));
    }
    _ = try page.add("Lost", page.root, button(272, 304));
    try testing.expectError(error.NoWay, walk(&page, .{ .name = "Lost" }));
    try testing.expectEqual(@as(usize, 2), (try walk(&page, .{ .name = "Lamp" })).len);
}
