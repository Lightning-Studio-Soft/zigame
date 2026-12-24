//! **A HUD of twenty parts where one changes at a time**: it is laid out and painted as if all of
//! it were new, though only what changed was worked out again, and at rest nothing is.
const std = @import("std");
const headless = @import("headless.zig");
const hud_dvui = @import("hud_dvui.zig");
const world_renderer = @import("world_renderer.zig");
const components = @import("../components/mod.zig");
const kept_mod = @import("../ui/kept.zig");
const layout = @import("../ui/layout.zig");
const png = @import("../image/png.zig");
const theme_mod = @import("../ui/theme.zig");
const view_mod = @import("../ui/view.zig");
const Page = @import("../ui/page_test_kit.zig").Page;

const allocator = std.testing.allocator;
const width: u32 = 960;
const height: u32 = 540;

const Hud = struct {
    page: Page,
    titles: [4]u32 = undefined,
    counts: [4]u32 = undefined,
    bars: [4]u32 = undefined,
    buttons: [4]u32 = undefined,
    cards: [4]u32 = undefined,
    pictures: [2]u32 = undefined,

    fn build(self: *Hud) !void {
        const page = &self.page;
        page.theme = try theme_mod.overlay(theme_mod.default(),
            \\{"styles":{"neon":{"glow":14,"glow_strength":1.5},"seat":{"image":"card.png","image_slice":6},"thick":{"outline":4,"outline_color":"#000000ff"}}}
        );
        var fill = components.Panel{ .radius = 0, .padding = 0 };
        components.ui_common.setString(&fill.color, &fill.color_len, "#203040ff");
        const back = try page.add("Back", page.root, fill);
        for ([_]components.ui_common.Anchor{ .top_left, .top_right, .bottom_left, .bottom_right }, 0..) |corner, index| {
            const card = try page.add("Card", back, components.Panel{ .anchor = corner, .pivot = corner, .layout = .column, .gap = 6, .border = 3, .size = .{ 420, 330, 0, 0 }, .width_mode = .pixels, .height_mode = .pixels });
            self.cards[index] = card;
            var title = components.Text{ .text_size = 34 };
            title.setText("Title");
            components.ui_common.setString(&title.style, &title.style_len, if (index % 2 == 0) "neon" else "thick");
            self.titles[index] = try page.add("Title", card, title);
            var number = components.Text{};
            number.setText("100 gold");
            self.counts[index] = try page.add("Count", card, number);
            self.bars[index] = try page.add("Bar", card, components.Bar{ .value = 40 });
            var press = components.Button{ .size = .{ 200, 54, 0, 0 } };
            press.setLabel("Use");
            if (index % 2 == 1) components.ui_common.setString(&press.style, &press.style_len, "seat");
            self.buttons[index] = try page.add("Use", card, press);
        }
        for (&self.pictures, 0..) |*entity, index| {
            var image = components.Image{ .size = .{ 120, 120, 0, 0 }, .offset = .{ if (index == 0) -90 else 90, 0, 0, 0 }, .fit = if (index == 0) .stretch else .contain };
            components.ui_common.setString(&image.texture, &image.texture_len, "card.png");
            entity.* = try page.add("Picture", back, image);
        }
    }

    /// How many ways there are to `change` it.
    const ways = 8;

    /// One part says or shows something else, in the corner `which`; `what` is told in words.
    fn change(self: *Hud, what: usize, which: usize, random: std.Random, buffer: []u8) ![]const u8 {
        const world = &self.page.instance.world;
        switch (what) {
            0 => {
                const text = world.getComponentMut(self.counts[which], components.Text).?;
                text.setText(try std.fmt.bufPrint(buffer, "{d} gold", .{random.uintLessThan(u32, 100_000)}));
            },
            1 => world.getComponentMut(self.bars[which], components.Bar).?.value = random.float(f32) * 100,
            2 => world.getComponentMut(self.titles[which], components.Text).?.setText(if (random.boolean()) "Hunger" else "Wyrd"),
            3 => {
                const press = world.getComponentMut(self.buttons[which], components.Button).?;
                press.enabled = !press.enabled;
            },
            4 => {
                const title = world.getComponentMut(self.titles[which], components.Text).?;
                title.visible = !title.visible;
            },
            5 => {
                const card = world.getComponentMut(self.cards[which], components.Panel).?;
                components.ui_common.setString(&card.color, &card.color_len, if (random.boolean()) "#702030ff" else "#207030c0");
            },
            6 => {
                const title = world.getComponentMut(self.titles[which], components.Text).?;
                components.ui_common.setString(&title.style, &title.style_len, if (random.boolean()) "neon" else "thick");
            },
            else => {
                const image = world.getComponentMut(self.pictures[which % 2], components.Image).?;
                image.size[0] = 60 + random.float(f32) * 100;
            },
        }
        return ([_][]const u8{ "a number", "a bar", "a title", "a button switched", "a title hidden or shown", "a card's colour", "a title's style", "a picture's size" })[what];
    }
};

fn same(first: anytype, second: @TypeOf(first)) bool {
    const T = @TypeOf(first);
    if (T == []const u8) return std.mem.eql(u8, first, second);
    if (T == []const layout.Run) {
        if (first.len != second.len) return false;
        for (first, second) |*one, *other| {
            if (!std.mem.eql(u8, one.text, other.text) or one.x != other.x or one.y != other.y or one.w != other.w) return false;
        }
        return true;
    }
    return std.meta.eql(first, second);
}

fn compare(kept: []const layout.Node, fresh: []const layout.Node, what: []const u8) !void {
    try std.testing.expectEqual(fresh.len, kept.len);
    for (kept, fresh) |*one, *other| {
        inline for (comptime std.meta.fieldNames(layout.Node)) |name| {
            if (!same(@field(one, name), @field(other, name))) {
                std.debug.print("\nafter {s}, {s}.{s} is not what a new layout has\n", .{ what, one.name, name });
                return error.StaleLayout;
            }
        }
    }
}

fn shoot(overlay: *hud_dvui.HudOverlay, device: *headless.HeadlessDevice, nodes: []const layout.Node, frames: usize) ![]u8 {
    var target = try world_renderer.ColorTarget.create(device.device, width, height);
    defer target.deinit();
    for (0..frames) |_| overlay.drawScreens(nodes, target.view, width, height);
    return headless.readback(allocator, device.instance, device.device, device.queue, &target);
}

fn off(first: []const u8, second: []const u8) usize {
    var many: usize = 0;
    var index: usize = 0;
    while (index < first.len) : (index += 4) {
        for (0..3) |channel| if (@abs(@as(i16, first[index + channel]) - second[index + channel]) > 6) {
            many += 1;
            break;
        };
    }
    return many;
}

test "gpu.hud_parts: when one part changes, all of it is as a new HUD would be" {
    const device = headless.sharedDevice() catch return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = root_buffer[0..try tmp.dir.realPath(std.testing.io, &root_buffer)];
    var picture: [24 * 24 * 4]u8 = undefined;
    for (0..24 * 24) |index| picture[index * 4 ..][0..4].* = if (index % 24 < 6 or index / 24 < 6) .{ 240, 200, 40, 255 } else .{ 40, 90, 200, 255 };
    const encoded = try png.encodeRgba(allocator, 24, 24, &picture);
    defer allocator.free(encoded);
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "card.png", .data = encoded });

    var hud = Hud{ .page = try .init(width, height) };
    defer hud.page.deinit();
    try hud.build();
    const live = hud_dvui.HudOverlay.create(allocator, device.device, device.queue, world_renderer.target_format, true) catch return error.SkipZigTest;
    defer live.destroy();
    live.asset_root = root;
    _ = try hud.page.layOut();
    allocator.free(try shoot(live, device, hud.page.nodes, 3));
    var random_state = std.Random.DefaultPrng.init(11);
    const random = random_state.random();
    for (0..2 * Hud.ways) |round| {
        var buffer: [64]u8 = undefined;
        const what = try hud.change(round % Hud.ways, round / Hud.ways, random, &buffer);
        errdefer std.debug.print("\nround {d}, {s}\n", .{ round, what });
        _ = try hud.page.layOut();
        var view = view_mod.View.init(allocator);
        defer view.deinit();
        const page = &hud.page;
        const fresh = try kept_mod.nodes(allocator, &page.instance.world, .{ .width = page.width, .height = page.height, .theme = &page.theme, .focus = page.instance.focus, .view = &view, .data = &page.store }, true);
        try compare(page.nodes, fresh, what);
        const first = try shoot(live, device, page.nodes, 1);
        defer allocator.free(first);
        const later = try shoot(live, device, page.nodes, 2);
        defer allocator.free(later);
        const other = hud_dvui.HudOverlay.create(allocator, device.device, device.queue, world_renderer.target_format, true) catch return error.SkipZigTest;
        defer other.destroy();
        other.asset_root = root;
        const right = try shoot(other, device, fresh, 3);
        defer allocator.free(right);
        // In its first frame, and two frames on.
        try std.testing.expectEqual(@as(usize, 0), off(first, right));
        try std.testing.expectEqual(@as(usize, 0), off(later, right));
    }
}

test "gpu.hud_parts: twenty parts at rest are not laid out, and one that changes is, once" {
    var hud = Hud{ .page = try .init(width, height) };
    defer hud.page.deinit();
    try hud.build();
    _ = try hud.page.frame(.{});
    try hud.page.wait(5);
    const before = hud.page.instance.view.stats;
    try hud.page.wait(100);
    const after = hud.page.instance.view.stats;
    try std.testing.expectEqual(before.passes, after.passes);
    // One number: one layout, however many frames follow.
    hud.page.instance.world.getComponentMut(hud.counts[0], components.Text).?.setText("7 gold");
    try hud.page.wait(50);
    try std.testing.expectEqual(after.passes + 1, hud.page.instance.view.stats.passes);
}
