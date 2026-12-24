//! A `Setting` with no Session: the widgets it becomes, where they sit, and
//! what a frame of input asks of it (docs/UI.md -> "Options"). Through a real
//! Session, the mixer and the progress file: `src/ops/gate_gameflow_tests.zig`.
const std = @import("std");
const setting_rows = @import("setting_rows.zig");
const layout = @import("layout.zig");
const theme_mod = @import("theme.zig");
const dump = @import("dump.zig");
const stack = @import("stack.zig");
const world_mod = @import("../ecs/world.zig");
const sparse_set = @import("../ecs/sparse_set.zig");
const components = @import("../components/mod.zig");

const World = world_mod.World;
const Entity = sparse_set.Entity;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

const Fixture = struct {
    world: World,
    music: Entity,
    screen: Entity,
    theme: theme_mod.Theme,
    nodes: std.ArrayList(layout.Node) = .empty,

    fn init() !Fixture {
        var world = World.init(allocator);
        errdefer world.deinit();
        const root = try world.createNamedEntity("Screen");
        var screen = components.Screen{};
        screen.setName("options");
        try world.setComponent(root, components.Screen, screen);
        const column = try world.createNamedEntity("Column");
        try world.setParent(column, root);
        try world.setComponent(column, components.Panel, .{ .layout = .column, .gap = 16, .size = .{ 100, 100, 0, 0 }, .width_mode = .percent, .height_mode = .percent });
        var music = components.Setting{};
        music.setSetting("volume.music");
        music.setLabel("Music");
        const music_entity = try world.createNamedEntity("Music");
        try world.setParent(music_entity, column);
        try world.setComponent(music_entity, components.Setting, music);
        var full = components.Setting{};
        full.setSetting("fullscreen");
        full.setLabel("Full screen");
        const full_entity = try world.createNamedEntity("Fullscreen");
        try world.setParent(full_entity, column);
        try world.setComponent(full_entity, components.Setting, full);
        return .{ .world = world, .music = music_entity, .screen = full_entity, .theme = theme_mod.default() };
    }

    fn deinit(self: *Fixture) void {
        self.nodes.deinit(allocator);
        self.world.deinit();
    }

    fn run(self: *Fixture, width: u32, height: u32) ![]const layout.Node {
        self.nodes.clearRetainingCapacity();
        try layout.layout(allocator, &self.world, .{ .width = width, .height = height, .theme = &self.theme, .measure = layout.syntheticMeasure() }, &self.nodes);
        return self.nodes.items;
    }

    fn rect(self: *Fixture, entity: Entity) layout.Rect {
        for (self.nodes.items) |node| {
            if (node.entity == entity) return node.rect;
        }
        return .{};
    }
};

test "a volume becomes a label, a bar and a see-through button over it, each showing its binding" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try expect(setting_rows.needsBuild(&fixture.world));
    try setting_rows.build(&fixture.world);
    try expect(!setting_rows.needsBuild(&fixture.world));

    const music = fixture.world.getComponent(fixture.music, components.Setting).?;
    const value = fixture.world.getComponent(music.value, components.Button).?;
    try expectEqualStrings("{setting.volume.music}", value.getLabel());
    try expectEqualStrings("none", value.getColor());
    const children = fixture.world.getChildren(fixture.music).?;
    try expectEqual(@as(usize, 3), children.len);
    try expectEqualStrings("{setting.volume.music}", fixture.world.getComponent(children[1], components.Bar).?.getSource());
    try expectEqualStrings("Music", fixture.world.getComponent(children[0], components.Text).?.getTemplate());

    // The switch is a label and a button.
    const full = fixture.world.getComponent(fixture.screen, components.Setting).?;
    try expectEqual(@as(usize, 2), fixture.world.getChildren(fixture.screen).?.len);
    try expectEqualStrings("{setting.fullscreen}", fixture.world.getComponent(full.value, components.Button).?.getLabel());

    // The value sits on the right, the label on the left, nothing overlaps
    // what it should not, at 1280x720 and at 800x600 — and the bar is exactly
    // under its see-through button (a Bar's own default offset put it 16 px
    // off at 720p, found in the template's options screenshot).
    for ([_][2]u32{ .{ 1280, 720 }, .{ 800, 600 } }) |size| {
        _ = try fixture.run(size[0], size[1]);
        const row = fixture.rect(fixture.music);
        const button = fixture.rect(music.value);
        const bar = fixture.rect(children[1]);
        const label = fixture.rect(children[0]);
        try expect(button.right() <= row.right() + 0.5);
        try expect(label.x <= row.x + 0.5);
        try expect(label.right() <= button.x);
        try expectEqual(button, bar);
    }
}

test "the parts of a setting are called after it, wherever the world's names move meanwhile" {
    // How many names there are decides which of the three makes their store grow.
    for (0..64) |others| {
        var world = World.init(allocator);
        defer world.deinit();
        for (0..others) |_| _ = try world.createNamedEntity("Other");
        const entity = try world.createNamedEntity("Music");
        var music = components.Setting{};
        music.setSetting("volume.music");
        try world.setComponent(entity, components.Setting, music);
        try setting_rows.build(&world);
        const parts = world.getChildren(entity).?;
        for (parts, [_][]const u8{ "Music.label", "Music.bar", "Music.value" }) |part, name| {
            try expectEqualStrings(name, world.getName(part).?);
        }
    }
}

test "left and right step a focused volume instead of moving the focus; a click sets it where the pointer is" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try setting_rows.build(&fixture.world);
    const nodes = try fixture.run(1280, 720);
    const music = fixture.world.getComponent(fixture.music, components.Setting).?;
    var focus = music.value;

    var frame = stack.Input{ .right = true };
    const right = setting_rows.input(&fixture.world, nodes, &focus, &frame).?;
    try expectEqual(fixture.music, right.widget);
    try expectEqual(@as(i8, 1), right.change.step);
    try expect(!frame.right);

    // Accept does nothing to a volume (it is left and right, or the pointer).
    var accept = stack.Input{ .accept = true };
    try expect(setting_rows.input(&fixture.world, nodes, &focus, &accept) == null);
    try expect(accept.accept);

    // A click three quarters along the bar.
    const button = fixture.rect(music.value);
    var click = stack.Input{ .click = true, .pointer = .{ button.x + button.w * 0.74, button.y + button.h / 2 } };
    var elsewhere: Entity = sparse_set.null_entity;
    const set = setting_rows.input(&fixture.world, nodes, &elsewhere, &click).?;
    try std.testing.expectApproxEqAbs(@as(f32, 0.7), setting_rows.changed(set.change, 0, music.step, 0, 1), 1e-6);
    try expectEqual(music.value, elsewhere);
    try expect(!click.click);

    // Steps snap and stay in 0 … 1.
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), setting_rows.changed(.{ .step = 1 }, 0.4, 0.1, 0, 1), 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 1), setting_rows.changed(.{ .step = 1 }, 1, 0.1, 0, 1), 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 0), setting_rows.changed(.{ .step = -1 }, 0.04, 0.1, 0, 1), 1e-6);
    // An amount with other ends: a third of the way along 0.5 … 2 is 1.
    try std.testing.expectApproxEqAbs(@as(f32, 1), setting_rows.changed(.{ .set = 0.33 }, 0.5, 0.1, 0.5, 2), 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 0.33), setting_rows.changed(.{ .step = -1 }, 0.4, 0.1, 0.33, 1), 1e-6);
}

test "a frame rate goes to its neighbour and stops at the ends; accept goes round" {
    const right = setting_rows.Change{ .step = 1 };
    const left = setting_rows.Change{ .step = -1 };
    for ([_][2]f32{ .{ 0, 30 }, .{ 30, 60 }, .{ 50, 60 }, .{ 120, 144 }, .{ 144, 144 }, .{ 240, 144 } }) |pair|
        try expectEqual(pair[1], setting_rows.frameRateAfter(right, pair[0]));
    for ([_][2]f32{ .{ 0, 0 }, .{ 30, 0 }, .{ 50, 30 }, .{ 144, 120 }, .{ 240, 144 } }) |pair|
        try expectEqual(pair[1], setting_rows.frameRateAfter(left, pair[0]));
    for ([_][2]f32{ .{ 0, 30 }, .{ 50, 60 }, .{ 144, 0 } }) |pair|
        try expectEqual(pair[1], setting_rows.frameRateAfter(.flip, pair[0]));
}

test "accept and a click flip the switch; a press on anything else is not a setting's" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try setting_rows.build(&fixture.world);
    const nodes = try fixture.run(1280, 720);
    const full = fixture.world.getComponent(fixture.screen, components.Setting).?;
    var focus = full.value;
    var accept = stack.Input{ .accept = true };
    try expectEqual(setting_rows.Change.flip, setting_rows.input(&fixture.world, nodes, &focus, &accept).?.change);
    try expect(!accept.accept);

    var nothing: Entity = sparse_set.null_entity;
    var down = stack.Input{ .down = true };
    try expect(setting_rows.input(&fixture.world, nodes, &nothing, &down) == null);
    try expect(down.down);
}

test "what an option is made of is called after it, however many widgets the screen has" {
    // Names are kept in one table that moves when it grows, which any of these may do.
    for (0..40) |others| {
        var world = World.init(allocator);
        defer world.deinit();
        for (0..others) |_| _ = try world.createNamedEntity("Another");
        const option = try world.createNamedEntity("Loudness");
        try world.setComponent(option, components.Setting, .{});
        try setting_rows.build(&world);
        const children = world.getChildren(option).?;
        for ([_][]const u8{ "Loudness.label", "Loudness.bar", "Loudness.value" }, children) |name, child| {
            try expectEqualStrings(name, world.getName(child).?);
        }
    }
}
