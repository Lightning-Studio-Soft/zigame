//! What a player who hears the menus is told, a frame at a time
//! (`read_aloud.zig`), of screens made by hand. The settings page and a
//! running game are in `ops/read_aloud_ops_tests.zig`.
const std = @import("std");
const components = @import("../components/mod.zig");
const layout = @import("layout.zig");
const read_aloud = @import("read_aloud.zig");
const sparse_set = @import("../ecs/sparse_set.zig");
const theme_mod = @import("theme.zig");
const world_mod = @import("../ecs/world.zig");

const Entity = read_aloud.Entity;
const Page = @import("page_test_kit.zig").Page;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

const Rig = struct {
    world: world_mod.World,
    root: Entity,
    theme: theme_mod.Theme,
    nodes: std.ArrayList(layout.Node) = .empty,
    reader: read_aloud.Reader = .{},
    id: u64 = 1,
    focus: Entity = sparse_set.null_entity,

    fn init() !Rig {
        var world = world_mod.World.init(allocator);
        errdefer world.deinit();
        const root = try world.createNamedEntity("Screen");
        try world.setComponent(root, components.Screen, .{});
        return .{ .world = world, .root = root, .theme = theme_mod.default() };
    }

    fn deinit(self: *Rig) void {
        self.nodes.deinit(allocator);
        self.world.deinit();
    }

    fn text(self: *Rig, words: []const u8, x: f32, y: f32) !Entity {
        const entity = try self.world.createNamedEntity(words);
        try self.world.setParent(entity, self.root);
        var widget = components.Text{ .anchor = .top_left, .pivot = .top_left, .offset = .{ x, y, 0, 0 }, .size = .{ 300, 40, 0, 0 }, .width_mode = .pixels, .height_mode = .pixels };
        widget.setText(words);
        try self.world.setComponent(entity, components.Text, widget);
        return entity;
    }

    fn button(self: *Rig, name: []const u8, words: []const u8, y: f32) !Entity {
        const entity = try self.world.createNamedEntity(name);
        try self.world.setParent(entity, self.root);
        var widget = components.Button{ .anchor = .top_left, .pivot = .top_left, .offset = .{ 0, y, 0, 0 } };
        widget.setLabel(words);
        try self.world.setComponent(entity, components.Button, widget);
        return entity;
    }

    fn write(self: *Rig, entity: Entity, words: []const u8) void {
        if (self.world.getComponentMut(entity, components.Text)) |widget| widget.setText(words);
        if (self.world.getComponentMut(entity, components.Button)) |widget| widget.setLabel(words);
    }

    /// One frame: what it says, or "" ("+ " before what waits its turn).
    fn frame(self: *Rig, buffer: *[600]u8) ![]const u8 {
        self.nodes.clearRetainingCapacity();
        try layout.layout(allocator, &self.world, .{ .width = 1920, .height = 1080, .theme = &self.theme, .focus = self.focus }, &self.nodes);
        const said = self.reader.look(&.{ .id = self.id, .world = &self.world, .nodes = self.nodes.items, .focus = self.focus }) orelse return "";
        return std.fmt.bufPrint(buffer, "{s}{s}", .{ if (said.when == .after) "+ " else "", said.words });
    }

    /// The first thing it says in so many frames, or "".
    fn within(self: *Rig, frames: usize, buffer: *[600]u8) ![]const u8 {
        for (0..frames) |_| {
            const said = try self.frame(buffer);
            if (said.len > 0) return said;
        }
        return "";
    }
};

test "read_aloud: a screen says its words from the top, then what has the focus, and is quiet" {
    var rig = try Rig.init();
    defer rig.deinit();
    var buffer: [600]u8 = undefined;
    // In no order: the score's two halves stand side by side.
    _ = try rig.text("1200", 400, 204);
    _ = try rig.text("Score", 0, 200);
    _ = try rig.text("Game over", 0, 40);
    const again = try rig.button("Again", "Play again", 400);
    const leave = try rig.button("Leave", "Leave", 500);
    rig.focus = again;
    // The first frame may not know yet what is on it.
    try expectEqualStrings("", try rig.frame(&buffer));
    try expectEqualStrings("Game over. Score. 1200. Play again", try rig.frame(&buffer));
    try expectEqualStrings("", try rig.within(100, &buffer));

    rig.focus = leave;
    try expectEqualStrings("", try rig.frame(&buffer));
    try expectEqualStrings("Leave", try rig.frame(&buffer));
    // Back again it is said again.
    rig.focus = again;
    try expectEqualStrings("Play again", try rig.within(3, &buffer));

    // Another screen: all of it, whatever was said before.
    rig.id = 2;
    try expectEqualStrings("Game over. Score. 1200. Play again", try rig.within(3, &buffer));
}

test "read_aloud: a screen that moves its focus as it comes up is said once, where it ends" {
    var rig = try Rig.init();
    defer rig.deinit();
    var buffer: [600]u8 = undefined;
    _ = try rig.text("Paused", 0, 40);
    const first = try rig.button("First", "Resume", 400);
    const second = try rig.button("Second", "Options", 500);
    rig.focus = first;
    try expectEqualStrings("", try rig.frame(&buffer));
    rig.focus = second;
    try expectEqualStrings("", try rig.frame(&buffer));
    try expectEqualStrings("Paused. Options", try rig.frame(&buffer));
}

test "read_aloud: a value that runs under the focus is said now and then, and where it stops" {
    var rig = try Rig.init();
    defer rig.deinit();
    var buffer: [600]u8 = undefined;
    const volume = try rig.button("Volume", "10 %", 400);
    rig.focus = volume;
    try expectEqualStrings("10 %", try rig.within(3, &buffer));
    var said: usize = 0;
    var last: [600]u8 = undefined;
    var last_len: usize = 0;
    for (0..60) |step| {
        var words: [8]u8 = undefined;
        rig.write(volume, try std.fmt.bufPrint(&words, "{d} %", .{11 + step}));
        const line = try rig.frame(&buffer);
        if (line.len == 0) continue;
        said += 1;
        @memcpy(last[0..line.len], line);
        last_len = line.len;
    }
    try expect(said >= 2 and said <= 60 / read_aloud.breath + 1);
    try expect(!std.mem.eql(u8, last[0..last_len], "70 %"));
    try expectEqualStrings("70 %", try rig.within(read_aloud.breath + 2, &buffer));
    try expectEqualStrings("", try rig.within(100, &buffer));
}

test "read_aloud: a line that becomes another is said once it holds still, and a clock is not" {
    var rig = try Rig.init();
    defer rig.deinit();
    var buffer: [600]u8 = undefined;
    const clock = try rig.text("Time 00:00", 0, 40);
    const talk = try rig.text("Hello", 0, 200);
    rig.focus = try rig.button("On", "Go on", 400);
    try expectEqualStrings("Time 00:00. Hello. Go on", try rig.within(3, &buffer));
    // Typed out a letter a frame, while the clock runs.
    const words = "Go north, and mind the wolves";
    for (0..200) |step| {
        var time: [16]u8 = undefined;
        rig.write(clock, try std.fmt.bufPrint(&time, "Time 00:{d:0>2}", .{step / 60}));
        if (step < words.len) rig.write(talk, words[0 .. step + 1]);
        const line = try rig.frame(&buffer);
        if (step == words.len - 1 + read_aloud.settle) {
            try expectEqualStrings("+ " ++ words, line);
        } else try expectEqualStrings("", line);
    }

    // A message that goes and comes back with the same words is news again.
    const notice = try rig.text("Not enough coins", 0, 300);
    try expectEqualStrings("+ Not enough coins", try rig.within(40, &buffer));
    for (0..2) |_| {
        rig.world.getComponentMut(notice, components.Text).?.visible = false;
        try expectEqualStrings("", try rig.within(40, &buffer));
        rig.world.getComponentMut(notice, components.Text).?.visible = true;
        try expectEqualStrings("+ Not enough coins", try rig.within(40, &buffer));
    }
}

test "read_aloud: a button says the words on it, and one with a picture alone the name it has" {
    var rig = try Rig.init();
    defer rig.deinit();
    var buffer: [600]u8 = undefined;
    const card = try rig.button("Card", "", 100);
    for ([_][]const u8{ "Sword", "40 coins" }) |words| {
        const line = try rig.text(words, 0, 0);
        try rig.world.setParent(line, card);
    }
    const picture = try rig.button("Shield", "", 300);
    // Its own words are said with it, and not as the screen comes up.
    rig.focus = card;
    try expectEqualStrings("Sword. 40 coins", try rig.within(3, &buffer));
    rig.focus = picture;
    try expectEqualStrings("Shield", try rig.within(3, &buffer));
}

test "read_aloud: a screen with nothing to choose says its words, and an empty one nothing" {
    var rig = try Rig.init();
    defer rig.deinit();
    var buffer: [600]u8 = undefined;
    try expectEqualStrings("", try rig.within(40, &buffer));
    rig.id = 2;
    const line = try rig.text("Please wait", 0, 40);
    try expectEqualStrings("Please wait", try rig.within(3, &buffer));
    rig.world.destroyEntity(line);
    // A focus on something that is gone.
    rig.focus = line;
    try expectEqualStrings("", try rig.within(40, &buffer));
    // More lines than it keeps count of.
    for (0..3) |_| {
        const group = try rig.world.createNamedEntity("Group");
        try rig.world.setParent(group, rig.root);
        try rig.world.setComponent(group, components.Panel, .{});
        for (0..12) |number| try rig.world.setParent(try rig.text("more", 0, @floatFromInt(number * 20)), group);
    }
    rig.id = 3;
    try expect((try rig.within(3, &buffer)).len > 0);
    try expectEqualStrings("", try rig.within(40, &buffer));
    try expectEqual(@as(u8, 24), rig.reader.text_count);
}

/// What a page of the kit says next, with nobody's hands on it.
fn heard(page: *Page, reader: *read_aloud.Reader, buffer: *[600]u8) ![]const u8 {
    const instance = &page.instance;
    for (0..4) |_| {
        _ = try page.frame(.{});
        const said = reader.look(&.{ .id = 1, .world = &instance.world, .nodes = page.nodes, .focus = instance.focus }) orelse continue;
        return std.fmt.bufPrint(buffer, "{s}", .{said.words});
    }
    return "";
}

test "read_aloud: a walk down a list says each row, and a button in one after what the row is" {
    var page = try Page.init(1920, 1080);
    defer page.deinit();
    var reader: read_aloud.Reader = .{};
    var buffer: [600]u8 = undefined;
    const set = try page.fill("stock", 3);
    const list = try page.list("Stock", "stock", 600, 300);
    page.instance.world.getComponentMut(list, components.List).?.select = .one;
    _ = try page.line("Name", list, "{item.name}: {item.price}", 40);

    page.instance.focus = list;
    page.instance.view.setFocusPlace(set.rows.items[0].identity, 0);
    // The row with the focus, and not all there are.
    try expectEqualStrings("Thing 1: 0", try heard(&page, &reader, &buffer));
    try expectEqualStrings("", try heard(&page, &reader, &buffer));
    page.instance.view.setFocusPlace(set.rows.items[1].identity, 0);
    try expectEqualStrings("Thing 2: 919", try heard(&page, &reader, &buffer));

    const shop = try page.list("Shop", "stock", 600, 300);
    const each = try page.add("Each", shop, components.Panel{ .layout = .row, .height_mode = .pixels, .size = .{ 100, 48, 0, 0 } });
    var words = components.Text{ .width_mode = .pixels, .height_mode = .pixels, .size = .{ 200, 40, 0, 0 } };
    words.setText("{item.name}");
    _ = try page.add("What", each, words);
    var press = components.Button{ .size = .{ 120, 40, 0, 0 } };
    press.setLabel("Buy");
    page.instance.focus = try page.add("Buy", each, press);
    page.instance.view.setFocusPlace(set.rows.items[2].identity, 0);
    try expectEqualStrings("Thing 3. Buy", try heard(&page, &reader, &buffer));
}

test "read_aloud: what holds a value says what it is for and what it holds, and never a password" {
    var page = try Page.init(1920, 1080);
    defer page.deinit();
    var reader: read_aloud.Reader = .{};
    var buffer: [600]u8 = undefined;
    const world = &page.instance.world;
    const across = try page.add("Across", page.root, components.Panel{ .anchor = .top_left, .pivot = .top_left, .layout = .row, .height_mode = .pixels, .size = .{ 100, 80, 0, 0 } });
    var words = components.Text{ .width_mode = .pixels, .height_mode = .pixels, .size = .{ 200, 40, 0, 0 } };
    words.setText("Music");
    _ = try page.add("Label", across, words);
    const slider = try page.add("Volume", across, components.Slider{ .value = 0.6 });
    var toggle = components.Toggle{ .anchor = .center };
    toggle.setLabel("Show names");
    const names = try page.add("Names", page.root, toggle);
    var field = components.TextField{ .anchor = .bottom };
    field.setPlaceholder("Your name");
    field.setText("Tovik");
    const who = try page.add("Who", page.root, field);

    // What is said with the slider is not said as the screen comes up as well.
    page.instance.focus = slider;
    try expectEqualStrings("Music. 60%", try heard(&page, &reader, &buffer));
    page.instance.focus = names;
    try expectEqualStrings("Show names. Off", try heard(&page, &reader, &buffer));
    page.instance.focus = who;
    try expectEqualStrings("Tovik", try heard(&page, &reader, &buffer));
    page.instance.focus = slider;
    _ = try heard(&page, &reader, &buffer);
    world.getComponentMut(who, components.TextField).?.password = true;
    page.instance.focus = who;
    try expectEqualStrings("Your name", try heard(&page, &reader, &buffer));
}

test "read_aloud: a tab says its name, and a list that is open the line that is lit" {
    var page = try Page.init(1920, 1080);
    defer page.deinit();
    var reader: read_aloud.Reader = .{};
    var buffer: [600]u8 = undefined;
    var pages = components.Tabs{ .anchor = .top, .width_mode = .pixels, .size = .{ 900, 56, 0, 0 } };
    for ([_][]const u8{ "Bag", "Map" }) |name| try expect(pages.add(.of(name, name)));
    const tabs = try page.add("Pages", page.root, pages);
    var made = components.Dropdown{};
    for ([_][]const u8{ "Low", "Middle", "High" }) |name| try expect(made.add(.of(name, name)));
    components.ui_common.setString(&made.value, &made.value_len, "Middle");
    const picture = try page.add("Picture", page.root, made);

    // A screen that comes up begins on the page and not on its tabs.
    page.instance.focus_seeded = true;
    page.instance.focus = tabs;
    page.instance.view.setFocusPlace(0, 1);
    try expectEqualStrings("Bag", try heard(&page, &reader, &buffer));
    page.instance.view.setFocusPlace(0, 2);
    try expectEqualStrings("Map", try heard(&page, &reader, &buffer));
    page.instance.focus = picture;
    page.instance.view.setFocusPlace(0, 0);
    try expectEqualStrings("Middle", try heard(&page, &reader, &buffer));
    page.instance.view.popup = .{ .owner = .{ .entity = picture }, .lit = 2 };
    page.instance.view.touch();
    try expectEqualStrings("High", try heard(&page, &reader, &buffer));
}
