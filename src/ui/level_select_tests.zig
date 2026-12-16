//! The level select with no Session: a screen world, the levels handed in,
//! and the rows, the layout and the presses that follow (docs/UI.md -> "The
//! level select"). End to end, through a real Session and the template, is
//! `src/ops/gate_gameflow_tests.zig`.
const std = @import("std");
const level_select = @import("level_select.zig");
const layout = @import("layout.zig");
const theme_mod = @import("theme.zig");
const dump = @import("dump.zig");
const world_mod = @import("../ecs/world.zig");
const sparse_set = @import("../ecs/sparse_set.zig");
const registry_mod = @import("../ecs/component_registry.zig");
const event_bus = @import("../components/event_bus.zig");
const reactions = @import("../components/reactions.zig");
const components = @import("../components/mod.zig");

const World = world_mod.World;
const Entity = sparse_set.Entity;
const null_entity = sparse_set.null_entity;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

/// Three levels: the first completed, the second open, the third locked.
const three = [_]level_select.Level{
    .{ .name = "Meadow", .scene = "scenes/level1.json", .completed = true, .best_time = 41.7, .best_score = 12 },
    .{ .name = "Canyon", .scene = "scenes/level2.json" },
    .{ .name = "Summit", .scene = "scenes/level3.json", .locked = true },
};

const Fixture = struct {
    world: World,
    registry: registry_mod.ComponentRegistry,
    bus: event_bus.Bus,
    select: Entity,
    theme: theme_mod.Theme,
    nodes: std.ArrayList(layout.Node) = .empty,

    fn init(select: components.LevelSelect) !Fixture {
        var registry = registry_mod.ComponentRegistry.init(allocator);
        errdefer registry.deinit();
        try components.registerBuiltins(&registry);
        var world = World.init(allocator);
        errdefer world.deinit();
        const root = try world.createNamedEntity("Screen");
        var screen = components.Screen{};
        screen.setName("levels");
        try world.setComponent(root, components.Screen, screen);
        const entity = try world.createNamedEntity("Levels");
        try world.setParent(entity, root);
        try world.setComponent(entity, components.LevelSelect, select);
        return .{
            .world = world,
            .registry = registry,
            .bus = event_bus.Bus.init(allocator),
            .select = entity,
            .theme = theme_mod.default(),
        };
    }

    fn deinit(self: *Fixture) void {
        self.nodes.deinit(allocator);
        self.bus.deinit();
        self.world.deinit();
        self.registry.deinit();
    }

    fn widget(self: *Fixture) *const components.LevelSelect {
        return self.world.getComponent(self.select, components.LevelSelect).?;
    }

    fn button(self: *Fixture, row: usize) *const components.Button {
        return self.world.getComponent(self.widget().shownRows()[row].button, components.Button).?;
    }

    fn run(self: *Fixture, width: u32, height: u32) ![]const layout.Node {
        self.nodes.clearRetainingCapacity();
        try layout.layout(allocator, &self.world, .{
            .width = width,
            .height = height,
            .theme = &self.theme,
            .measure = layout.syntheticMeasure(),
        }, &self.nodes);
        return self.nodes.items;
    }
};

test "a row says what the player earned, and a locked level is greyed out and unpressable" {
    var fixture = try Fixture.init(.{});
    defer fixture.deinit();
    try expect(level_select.needsRefresh(&fixture.world, 1));
    _ = try level_select.refresh(&fixture.world, .{ .levels = &three, .revision = 1 }, null_entity);
    try expect(!level_select.needsRefresh(&fixture.world, 1));
    try expect(level_select.needsRefresh(&fixture.world, 2));
    try expectEqual(@as(usize, 3), fixture.widget().shownRows().len);
    try expectEqualStrings("1. Meadow - best 0:41", fixture.button(0).getLabel());
    try expectEqualStrings("2. Canyon", fixture.button(1).getLabel());
    try expectEqualStrings("3. Locked", fixture.button(2).getLabel());
    try expect(fixture.button(1).enabled);
    try expect(!fixture.button(2).enabled);

    // Laid out top down inside the widget, a row each, and the locked one is
    // out of the focus walk.
    const nodes = try fixture.run(1280, 720);
    var buttons: usize = 0;
    var focusable: usize = 0;
    var last_y: f32 = -1;
    for (nodes) |node| {
        if (node.kind != .button) continue;
        buttons += 1;
        if (node.focusable) focusable += 1;
        try expect(node.rect.y > last_y);
        last_y = node.rect.y;
    }
    try expectEqual(@as(usize, 3), buttons);
    try expectEqual(@as(usize, 2), focusable);
    // Nothing overlaps, nothing is clipped at 800x600 either.
    _ = try fixture.run(800, 600);
    var findings = try dump.lint(allocator, fixture.nodes.items, "ui/levels.json");
    defer findings.deinit();
    for (findings.items) |finding| std.debug.print("{s}: {s}\n", .{ @tagName(finding.rule), finding.message });
    try expectEqual(@as(usize, 0), findings.items.len);
}

test "a template fills the level's words and leaves the game's variables alone" {
    var buffer: [128]u8 = undefined;
    try expectEqualStrings("Meadow: 0:41, 12 gems, {total}", level_select.format("{name}: {best_time}, {best_score} gems, {total}", three[0], 1, &buffer));
    try expectEqualStrings("2 Canyon - -", level_select.format("{number} {name} {best_time} {best_score}", three[1], 2, &buffer));
}

test "a press on an open level asks for its start by number and runs the widget's own rows" {
    var select = components.LevelSelect{};
    select.reactions[0] = .{ .on = .click, .do = .play_sound };
    select.reactions[0].target_len = @intCast("assets/pick.wav".len);
    @memcpy(select.reactions[0].target[0.."assets/pick.wav".len], "assets/pick.wav");
    select.reaction_count = 1;
    var fixture = try Fixture.init(select);
    defer fixture.deinit();
    _ = try level_select.refresh(&fixture.world, .{ .levels = &three, .revision = 1 }, null_entity);

    const Played = struct {
        var count: usize = 0;
        fn call(_: *anyopaque, _: []const u8, _: f32) void {
            count += 1;
        }
    };
    Played.count = 0;
    var ctx = reactions.Context{ .world = &fixture.world, .registry = &fixture.registry, .bus = &fixture.bus, .sound = .{ .ctx = undefined, .call = Played.call } };
    const second = fixture.widget().shownRows()[1].button;
    level_select.react(&ctx, &.{.{ .kind = .click, .source = second }});
    try expectEqual(@as(usize, 1), ctx.requestedLevels().len);
    try expectEqual(reactions.LevelRequest.Verb.start, ctx.requestedLevels()[0].verb);
    try expectEqualStrings("2", ctx.requestedLevels()[0].getTarget());
    try expectEqual(@as(usize, 1), Played.count);

    // The locked one asks for nothing.
    var locked_ctx = reactions.Context{ .world = &fixture.world, .registry = &fixture.registry, .bus = &fixture.bus };
    level_select.react(&locked_ctx, &.{.{ .kind = .click, .source = fixture.widget().shownRows()[2].button }});
    try expectEqual(@as(usize, 0), locked_ctx.requestedLevels().len);
}

test "a rebuild keeps the focus on the same level's row" {
    var fixture = try Fixture.init(.{});
    defer fixture.deinit();
    _ = try level_select.refresh(&fixture.world, .{ .levels = &three, .revision = 1 }, null_entity);
    const focus = fixture.widget().shownRows()[1].button;
    var unlocked = three;
    unlocked[2].locked = false;
    const after = try level_select.refresh(&fixture.world, .{ .levels = &unlocked, .revision = 2 }, focus);
    try expectEqual(fixture.widget().shownRows()[1].button, after);
    try expect(fixture.button(2).enabled);
    // Ids still go up in list order after the rebuild.
    try expect(fixture.widget().shownRows()[0].button < fixture.widget().shownRows()[2].button);
}
