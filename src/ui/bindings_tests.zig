const std = @import("std");
const bindings = @import("bindings.zig");
const strings_mod = @import("strings.zig");
const world_mod = @import("../ecs/world.zig");
const registry_mod = @import("../ecs/component_registry.zig");
const components = @import("../components/mod.zig");

const World = world_mod.World;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

/// A game with a `Player` carrying `Health`, and a scene variable.
const Game = struct {
    world: World,
    registry: registry_mod.ComponentRegistry,
    player: u32,

    fn init() !Game {
        var registry = registry_mod.ComponentRegistry.init(allocator);
        errdefer registry.deinit();
        try components.registerBuiltins(&registry);
        var world = World.init(allocator);
        errdefer world.deinit();

        const game = try world.createEntity();
        try world.setName(game, "Game");
        var vars = components.Variables{};
        vars.vars[0] = .{ .kind = .number, .number = 7 };
        vars.vars[0].setName("coins");
        vars.var_count = 1;
        try world.setComponent(game, components.Variables, vars);

        const player = try world.createEntity();
        try world.setName(player, "Player");
        try world.setComponent(player, components.Health, .{ .max = 200, .current = 50 });
        return .{ .world = world, .registry = registry, .player = player };
    }

    fn deinit(self: *Game) void {
        self.world.deinit();
        self.registry.deinit();
    }

    fn sources(self: *Game, table: ?*const strings_mod.Table) bindings.Sources {
        return .{ .game = &self.world, .registry = &self.registry, .strings = table };
    }
};

test "a Bar source reads a variable, a component field, and nothing else" {
    var game = try Game.init();
    defer game.deinit();
    const sources = game.sources(null);
    try expectEqual(@as(f64, 7), bindings.readNumber("{coins}", sources).?);
    try expectEqual(@as(f64, 50), bindings.readNumber("Player/Health.current", sources).?);
    // No entity named: the lowest-id one carrying the component.
    try expectEqual(@as(f64, 50), bindings.readNumber("Health.current", sources).?);
    // Every way of being wrong reads as nothing, never as full.
    try expect(bindings.readNumber("", sources) == null);
    try expect(bindings.readNumber("{nope}", sources) == null);
    try expect(bindings.readNumber("Player/Healthz.current", sources) == null);
    try expect(bindings.readNumber("Player/Health.nope", sources) == null);
    try expect(bindings.readNumber("Nobody/Health.current", sources) == null);
    // A string field is not a number.
    try expect(bindings.readNumber("Tag.name", sources) == null);
}

test "a screen's widgets resolve @key, {variable} and a Bar source in one pass" {
    var game = try Game.init();
    defer game.deinit();
    var table = strings_mod.empty(allocator);
    defer table.deinit();
    try table.set("title", "Press start");

    var screen = World.init(allocator);
    defer screen.deinit();

    const heading = try screen.createEntity();
    var text = components.Text{};
    text.setText("@title");
    try screen.setComponent(heading, components.Text, text);

    const counter = try screen.createEntity();
    var counting = components.Text{};
    counting.setText("Coins: {coins}");
    try screen.setComponent(counter, components.Text, counting);

    const button = try screen.createEntity();
    var press = components.Button{};
    press.setLabel("@missing");
    try screen.setComponent(button, components.Button, press);

    const bar = try screen.createEntity();
    var health = components.Bar{ .min = 0, .max = 200 };
    health.setSource("Player/Health.current");
    try screen.setComponent(bar, components.Bar, health);

    bindings.resolve(&screen, game.sources(&table));

    try expectEqualStrings("Press start", screen.getComponent(heading, components.Text).?.getText());
    try expectEqualStrings("Coins: 7", screen.getComponent(counter, components.Text).?.getText());
    // A key the table does not answer is drawn as written.
    try expectEqualStrings("@missing", screen.getComponent(button, components.Button).?.getText());
    try expectEqual(@as(f32, 50), screen.getComponent(bar, components.Bar).?.value);
    try expectEqual(@as(f32, 0.25), screen.getComponent(bar, components.Bar).?.fraction());
}

test "what was authored survives the substitution" {
    var game = try Game.init();
    defer game.deinit();
    var screen = World.init(allocator);
    defer screen.deinit();
    const counter = try screen.createEntity();
    var text = components.Text{};
    text.setText("Coins: {coins}");
    try screen.setComponent(counter, components.Text, text);

    bindings.resolve(&screen, game.sources(null));
    const shown = screen.getComponent(counter, components.Text).?;
    try expectEqualStrings("Coins: 7", shown.getText());
    // The file, the drawer and `save_scene` still see the braces.
    try expectEqualStrings("Coins: {coins}", shown.getTemplate());

    // …and when the variable moves, so does the line.
    _ = components.variables_mod.setNumber(&game.world, "coins", 12);
    bindings.resolve(&screen, game.sources(null));
    try expectEqualStrings("Coins: 12", screen.getComponent(counter, components.Text).?.getText());
}

test "a screen with no game behind it draws what was authored" {
    var screen = World.init(allocator);
    defer screen.deinit();
    const counter = try screen.createEntity();
    var text = components.Text{};
    text.setText("Coins: {coins}");
    try screen.setComponent(counter, components.Text, text);
    bindings.resolve(&screen, .{});
    try expectEqualStrings("Coins: {coins}", screen.getComponent(counter, components.Text).?.getText());
}
