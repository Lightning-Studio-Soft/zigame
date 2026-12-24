//! **A list as it is seen** (docs/UI.md -> "Lists"): its rows are cut at its edge
//! and never drawn past it, the chosen one has its own look, and the bar beside
//! them is as long and as far down as what is in sight.
const std = @import("std");
const headless = @import("headless.zig");
const hud_dvui = @import("hud_dvui.zig");
const world_renderer = @import("world_renderer.zig");
const components = @import("../components/mod.zig");
const World = @import("../ecs/world.zig").World;
const layout = @import("../ui/layout.zig");
const png = @import("../image/png.zig");
const theme_mod = @import("../ui/theme.zig");
const Page = @import("../ui/page_test_kit.zig").Page;

const allocator = std.testing.allocator;
const expect = std.testing.expect;
const width: u32 = 960;
const height: u32 = 540;

const Shot = struct {
    pixels: []u8,

    fn of(page: *Page) !Shot {
        return from(page, "");
    }

    /// The same with the pictures of the project at `root`.
    fn from(page: *Page, root: []const u8) !Shot {
        const device = try headless.sharedDevice();
        const overlay = hud_dvui.HudOverlay.create(allocator, device.device, device.queue, world_renderer.target_format, true) catch return error.SkipZigTest;
        defer overlay.destroy();
        overlay.asset_root = root;
        var target = try world_renderer.ColorTarget.create(device.device, width, height);
        defer target.deinit();
        var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
        defer renderer.deinit();
        var world = World.init(allocator);
        defer world.deinit();
        const camera = world_renderer.EntityCamera.lookingAt(@import("../math/vec.zig").vec3(0, 1, 4), @import("../math/vec.zig").vec3(0, 0, 0));
        try renderer.render(&world, camera.camera(), &target, 0);
        overlay.drawWorldAndScreens(&world, page.nodes, target.view, width, height);
        return .{ .pixels = try headless.readback(allocator, device.instance, device.device, device.queue, &target) };
    }

    fn deinit(self: *Shot) void {
        allocator.free(self.pixels);
    }

    fn at(self: *const Shot, x: usize, y: usize) [3]u8 {
        return self.pixels[(y * width + x) * 4 ..][0..3].*;
    }

    /// How many pixels are this colour, inside `box` and outside it.
    fn count(self: *const Shot, box: layout.Rect, comptime is: fn ([3]u8) bool) [2]usize {
        var out: [2]usize = .{ 0, 0 };
        for (0..height) |y| for (0..width) |x| {
            if (!is(self.at(x, y))) continue;
            const across: f32 = @floatFromInt(x);
            const down: f32 = @floatFromInt(y);
            const inside = across >= box.x and across < box.right() and down >= box.y and down < box.bottom();
            out[if (inside) 0 else 1] += 1;
        };
        return out;
    }
};

fn isGreen(pixel: [3]u8) bool {
    return pixel[1] > 180 and pixel[0] < 60 and pixel[2] < 60;
}
fn isRed(pixel: [3]u8) bool {
    return pixel[0] > 180 and pixel[1] < 60 and pixel[2] < 60;
}
fn isBlue(pixel: [3]u8) bool {
    return pixel[2] > 180 and pixel[0] < 60 and pixel[1] < 60;
}
fn isWhite(pixel: [3]u8) bool {
    return pixel[0] > 200 and pixel[1] > 200 and pixel[2] > 200;
}

const loud =
    \\{"text":"#ffffff","radius":0,"styles":{
    \\ "row":{"fill":"#00ff00","radius":0,"outline":2,"outline_color":"#00ffff","selected":{"fill":"#ff0000"}},
    \\ "scroll_bar":{"size":20,"color":"#0000ff","fill":"#101010","radius":0}}}
;

/// What is kept from one frame to the next has an id, as the outline of a line of words:
/// a second one with the same id is drawn with a red edge.
fn outlined(page: *Page, entity: u32) void {
    const words = page.instance.world.getComponentMut(entity, components.Text).?;
    words.outline = 2;
    components.ui_common.setString(&words.outline_color, &words.outline_color_len, "#00ffff");
}

/// A list of `count` rows, 100 px tall at 1080p with a gap of 20, in a box of 600 by
/// 430 at (100, 60): four rows and a cut one.
fn pageOf(count: usize) !struct { page: Page, list: u32 } {
    var page = try Page.init(width, height);
    errdefer page.deinit();
    page.theme = try theme_mod.fromJson(loud);
    _ = try page.fill("goods", count);
    const list = try page.list("Goods", "goods", 600, 430);
    const made = page.instance.world.getComponentMut(list, components.List).?;
    made.offset = .{ 100, 60, 0, 0 };
    made.row_height = 100;
    made.gap = 20;
    made.select = .one;
    const words = try page.line("What", list, "{item.name}", 100);
    page.instance.world.getComponentMut(words, components.Text).?.text_size = 60;
    return .{ .page = page, .list = list };
}

test "gpu.hud_list: rows are drawn inside the list alone, and the one at its edge is cut there" {
    var made = try pageOf(40);
    defer made.page.deinit();
    _ = try made.page.layOut();
    var shot = try Shot.of(&made.page);
    defer shot.deinit();

    const box = (try made.page.node("Goods")).rect;
    try std.testing.expectEqual(layout.Rect{ .x = 50, .y = 30, .w = 300, .h = 215 }, box);
    const green = shot.count(box, isGreen);
    // Three whole rows of 50 px and 35 of the fourth; the words are over some of it.
    try expect(green[0] > 250 * 150);
    try std.testing.expectEqual(@as(usize, 0), green[1]);
    try std.testing.expectEqual(@as(usize, 0), shot.count(box, isWhite)[1]);
    // The last line of the box is still the cut row, the next is not.
    try expect(isGreen(shot.at(60, 244)));
    try expect(!isGreen(shot.at(60, 245)));
    // Between two rows there is nothing.
    try expect(!isGreen(shot.at(60, 85)));
    // The words of the first row are over it.
    const first = (made.page.row(0) orelse return error.NoRow).rect;
    try expect(shot.count(first, isWhite)[0] > 100);
}

test "gpu.hud_list: every line of a menu has its picture, and two columns without a title are two" {
    var folder = std.testing.tmpDir(.{});
    defer folder.cleanup();
    const pixels: [64][4]u8 = @splat(.{ 0, 0, 255, 255 });
    const encoded = try png.encodeRgba(allocator, 8, 8, std.mem.asBytes(&pixels));
    defer allocator.free(encoded);
    try folder.dir.writeFile(std.testing.io, .{ .sub_path = "icon.png", .data = encoded });
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = buffer[0..try folder.dir.realPath(std.testing.io, &buffer)];

    var made = try pageOf(3);
    defer made.page.deinit();
    const page = &made.page;
    var menu = components.ContextMenu{ .text_size = 40 };
    for ([_][]const u8{ "Wear", "Sell", "Keep" }, 0..) |word, index| {
        try expect(menu.add(.of(word, "", "")));
        components.ui_common.setString(&menu.options[index].icon, &menu.options[index].icon_len, "icon.png");
    }
    try page.instance.world.setComponent(made.list, components.ContextMenu, menu);
    _ = try page.frame(.{});
    const first = (page.row(0) orelse return error.NoRow).rect;
    _ = try page.frame(.{ .pointer = .{ first.x + 20, first.y + 20 }, .menu_click = true });
    var shot = try Shot.from(page, root);
    defer shot.deinit();
    var icons: usize = 0;
    for (page.nodes) |node| if (node.part == .picture) {
        icons += 1;
        try expect(shot.count(node.rect, isBlue)[0] > 40);
    };
    try std.testing.expectEqual(@as(usize, 3), icons);

    const list = page.instance.world.getComponentMut(made.list, components.List).?;
    list.layout = .table;
    try expect(list.addColumn("", "name", 0) and list.addColumn("", "price", 100));
    var table = try Page.init(width, height);
    defer table.deinit();
    table.theme = try theme_mod.fromJson(loud);
    _ = try table.fill("goods", 2);
    const bare = try table.list("Goods", "goods", 600, 430);
    table.instance.world.getComponentMut(bare, components.List).?.* = list.*;
    _ = try table.layOut();
    try std.testing.expectEqual(@as(usize, 4), table.pieces(.cell));
    var cells = try Shot.of(&table);
    defer cells.deinit();
    // Both have an outline, and neither took the other's id (`outlined`).
    for (table.nodes) |node| if (node.part == .cell) try expect(node.outline > 0);
    try std.testing.expectEqual([2]usize{ 0, 0 }, cells.count(first, isRed));
}

test "gpu.hud_list: the pieces of a marked line in a row are drawn, and none is taken for another" {
    var page = try Page.init(width, height);
    defer page.deinit();
    page.theme = try theme_mod.fromJson(loud);
    _ = try page.fill("goods", 2);
    const goods = try page.list("Goods", "goods", 1200, 400);
    const words = try page.line("What", goods, "One [b]{item.name}[/b] of [b]many[/b]", 100);
    const marked = page.instance.world.getComponentMut(words, components.Text).?;
    marked.rich = true;
    marked.text_size = 60;
    outlined(&page, words);
    _ = try page.layOut();
    var shot = try Shot.of(&page);
    defer shot.deinit();
    var drawn: usize = 0;
    for (page.nodes) |node| if (node.part == .words) {
        drawn += 1;
        try expect(shot.count(node.rect, isWhite)[0] > 30);
    };
    try std.testing.expectEqual(@as(usize, 8), drawn);
    try std.testing.expectEqual([2]usize{ 0, 0 }, shot.count((try page.node("Goods")).rect, isRed));
}

test "gpu.hud_list: the same rows under every row of a list are drawn there, and none is taken for another" {
    var page = try Page.init(width, height);
    defer page.deinit();
    page.theme = try theme_mod.fromJson(loud);
    _ = try page.fill("people", 2);
    _ = try page.fill("goods", 2);
    const people = try page.list("People", "people", 600, 800);
    page.instance.world.getComponentMut(people, components.List).?.row_height = 200;
    const each = try page.add("Each", people, components.Panel{ .padding = 0 });
    var same = components.List{ .size = .{ 400, 200, 0, 0 }, .gap = 0, .padding = 0 };
    same.setItems("goods");
    const goods = try page.add("Goods", each, same);
    const words = try page.line("What", goods, "{item.name}", 100);
    page.instance.world.getComponentMut(words, components.Text).?.text_size = 60;
    outlined(&page, words);
    _ = try page.layOut();
    var shot = try Shot.of(&page);
    defer shot.deinit();
    var drawn: usize = 0;
    for (page.nodes) |node| if (std.mem.eql(u8, node.name, "What")) {
        drawn += 1;
        try expect(shot.count(node.rect, isWhite)[0] > 100);
    };
    try std.testing.expectEqual(@as(usize, 4), drawn);
    try std.testing.expectEqual([2]usize{ 0, 0 }, shot.count((try page.node("People")).rect, isRed));
}

test "gpu.hud_list: the chosen row has a look of its own, and the bar says how far down it is" {
    var made = try pageOf(40);
    defer made.page.deinit();
    const page = &made.page;
    // Press the second row, then go down to the last.
    _ = try page.frame(.{});
    const second = (page.row(1) orelse return error.NoRow).rect;
    const at = [2]f32{ second.x + 20, second.y + 20 };
    _ = try page.frame(.{ .pointer = .{ at[0], at[1] }, .pointer_moved = true, .click = true, .held = true });
    _ = try page.frame(.{ .pointer = .{ at[0], at[1] } });
    _ = try page.frame(.{ .pointer = .{ at[0], at[1] } });
    var shot = try Shot.of(page);
    defer shot.deinit();
    const box = (try page.node("Goods")).rect;
    const chosen = shot.count((page.row(1) orelse return error.NoRow).rect, isRed);
    try expect(chosen[0] > 10_000);
    try std.testing.expectEqual(@as(usize, 0), chosen[1]);

    // The bar is 10 px wide, and its thumb as tall a part of it as four rows of forty.
    const top = shot.count(box, isBlue);
    const tall = 40 * 60 - 10;
    const thumb: f32 = 215 * 215 / @as(f32, @floatFromInt(tall));
    try std.testing.expectApproxEqAbs(thumb * 10, @as(f32, @floatFromInt(top[0])), 60);
    try std.testing.expectEqual(@as(usize, 0), top[1]);
    try expect(isBlue(shot.at(@intFromFloat(box.right() - 4), 32)));

    for (0..8) |_| _ = try page.frame(.{ .pointer = .{ at[0], at[1] }, .wheel = -40 });
    try page.wait(60);
    var after = try Shot.of(page);
    defer after.deinit();
    try expect(!isBlue(after.at(@intFromFloat(box.right() - 4), 32)));
    try expect(isBlue(after.at(@intFromFloat(box.right() - 4), 243)));
    try std.testing.expectEqual(top[0], after.count(box, isBlue)[0]);
    // The chosen one is out of sight now, and still chosen.
    try std.testing.expectEqual(@as(usize, 0), after.count(box, isRed)[0]);
}
