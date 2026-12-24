//! What a `{name}` on a screen means.
const std = @import("std");
const testing = std.testing;
const world_mod = @import("../ecs/world.zig");
const registry_mod = @import("../ecs/component_registry.zig");
const components = @import("../components/mod.zig");
const bindings = @import("bindings.zig");
const names_mod = @import("names.zig");
const words = @import("words.zig");
const Page = @import("page_test_kit.zig").Page;

fn say(line: []const u8, names: *names_mod.Names, buffer: []u8) []const u8 {
    return words.into(buffer, line, &.{ .outside = names.outside() });
}

test "a line says what the screen's lists show, what is chosen, and what the game holds" {
    var page = try Page.init(1920, 1080);
    defer page.deinit();
    const list = try page.list("Bag", "bag", 400, 300);
    _ = try page.line("Name", list, "{item.name}", 40);
    page.instance.world.getComponentMut(list, components.List).?.setFilter("level < 5");
    const set = try page.fill("bag", 80);
    _ = try page.layOut();

    var registry = registry_mod.ComponentRegistry.init(testing.allocator);
    defer registry.deinit();
    try components.registerBuiltins(&registry);
    var game = world_mod.World.init(testing.allocator);
    defer game.deinit();
    const player = try game.createEntity();
    try game.setName(player, "Player");
    try game.setComponent(player, components.Health, .{ .current = 37.5, .max = 80 });
    var table = components.Variables{};
    table.declare("gold").?.number = 1250;
    try game.setComponent(player, components.Variables, table);

    var names = names_mod.Names{
        .sources = .{ .game = &game, .registry = &registry },
        .own = .{ .world = &page.instance.world, .view = &page.instance.view, .tables = &page.store },
    };
    var buffer: [256]u8 = undefined;
    // 80 things, of which one in 60 has each level.
    try testing.expectEqualStrings("10 of them, 0 chosen", say("{Bag.count} of them, {Bag.chosen} chosen", &names, &buffer));
    // Nothing chosen: nothing said, and no braces on the screen.
    try testing.expectEqualStrings("[]", say("[{Bag.selected.name}]", &names, &buffer));
    try page.instance.view.lists.get(list).?.selected.put(testing.allocator, set.rows.items[2].identity, {});
    try testing.expectEqualStrings("Thing 3 for 838, 1 chosen", say("{Bag.selected.name} for {Bag.selected.price}, {Bag.chosen} chosen", &names, &buffer));
    try testing.expectEqualStrings("1,250 gold, 37.5 of 80", say("{gold:,} gold, {Player/Health.current} of {Health.max}", &names, &buffer));
    try testing.expectEqualStrings("{nobody} {Bag.nothing} {Player/Health.nothing}", say("{nobody} {Bag.nothing} {Player/Health.nothing}", &names, &buffer));
    // Names of every kind in one sum.
    try testing.expectEqualStrings("412 left, 47%", say("{gold - Bag.selected.price} left, {Player/Health.current / Player/Health.max:%}", &names, &buffer));
    try testing.expectEqualStrings("{gold - nobody}", say("{gold - nobody}", &names, &buffer));
}

test "{time} is how long the game has run, unless the game has something of its own called so" {
    var game = world_mod.World.init(testing.allocator);
    defer game.deinit();
    const table_of = try game.createEntity();
    try game.setComponent(table_of, components.Variables, .{});
    var names = names_mod.Names{ .sources = .{ .game = &game, .time = 83.25 } };
    var buffer: [64]u8 = undefined;
    try testing.expectEqualStrings("83.25, 1:24, 6.8 to go", say("{time}, {time:clock}, {90 - time:.1} to go", &names, &buffer));
    // An editor that plays nothing has no clock.
    var still = names_mod.Names{ .sources = .{ .game = &game } };
    try testing.expectEqualStrings("{time}", say("{time}", &still, &buffer));
    game.getComponentMut(table_of, components.Variables).?.declare("time").?.number = 9;
    try testing.expectEqualStrings("9", say("{time}", &names, &buffer));
}

test "a host's own names come first, as words in a line and as numbers in a format" {
    const Host = struct {
        fn lookup(_: *anyopaque, name: []const u8, _: []u8) ?[]const u8 {
            return if (std.mem.eql(u8, name, "setting.volume.music")) "70%" else null;
        }
        fn number(_: *anyopaque, name: []const u8) ?f64 {
            return if (std.mem.eql(u8, name, "setting.volume.music")) 0.7 else null;
        }
    };
    var nothing: u8 = 0;
    var names = names_mod.Names{ .sources = .{ .extra = .{ .ctx = &nothing, .lookup = Host.lookup, .number = Host.number } } };
    var buffer: [64]u8 = undefined;
    try testing.expectEqualStrings("Music 70%", say("Music {setting.volume.music}", &names, &buffer));
    try testing.expectEqualStrings("Music 0.70", say("Music {setting.volume.music:.2}", &names, &buffer));
    const scope = words.Scope{ .outside = names.outside() };
    try testing.expect(@import("conditions.zig").met("{setting.volume.music} > 0.5", &scope));
    try testing.expect(!@import("conditions.zig").met("{setting.volume.music} > 0.8", &scope));
}
