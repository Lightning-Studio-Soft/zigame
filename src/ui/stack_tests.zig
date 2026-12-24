const std = @import("std");
const stack_mod = @import("stack.zig");
const layout = @import("layout.zig");
const theme_mod = @import("theme.zig");
const world_mod = @import("../ecs/world.zig");
const registry_mod = @import("../ecs/component_registry.zig");
const event_bus = @import("../components/event_bus.zig");
const components = @import("../components/mod.zig");

const World = world_mod.World;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

/// A game world with a `coins` variable, plus the registry and a bus — what a
/// screen's reactions reach across into.
const Behind = struct {
    world: World,
    registry: registry_mod.ComponentRegistry,
    bus: event_bus.Bus,

    fn init() !Behind {
        var registry = registry_mod.ComponentRegistry.init(allocator);
        errdefer registry.deinit();
        try components.registerBuiltins(&registry);
        var world = World.init(allocator);
        errdefer world.deinit();
        const game = try world.createEntity();
        try world.setName(game, "Game");
        var vars = components.Variables{};
        _ = vars.declare("coins");
        try world.setComponent(game, components.Variables, vars);
        return .{ .world = world, .registry = registry, .bus = event_bus.Bus.init(allocator) };
    }

    fn deinit(self: *Behind) void {
        self.bus.deinit();
        self.world.deinit();
        self.registry.deinit();
    }
};

/// Build a screen with two stacked buttons in an instance of the stack.
fn buildMenu(instance: *stack_mod.Instance, name: []const u8) !void {
    const root = try instance.world.createEntity();
    try instance.world.setName(root, "Root");
    var screen = components.Screen{ .order = 0 };
    screen.setName(name);
    try instance.world.setComponent(root, components.Screen, screen);

    const play = try instance.world.createEntity();
    try instance.world.setName(play, "PlayButton");
    try instance.world.setParent(play, root);
    var play_button = components.Button{ .anchor = .center, .pivot = .center, .offset = .{ 0, -60, 0, 0 }, .size = .{ 300, 60, 0, 0 } };
    play_button.setLabel("Play");
    play_button.reactions[0] = .{ .on = .click, .do = .add_to_variable };
    setRow(&play_button.reactions[0], "coins", "5");
    play_button.reaction_count = 1;
    try instance.world.setComponent(play, components.Button, play_button);

    const quit = try instance.world.createEntity();
    try instance.world.setName(quit, "QuitButton");
    try instance.world.setParent(quit, root);
    var quit_button = components.Button{ .anchor = .center, .pivot = .center, .offset = .{ 0, 60, 0, 0 }, .size = .{ 300, 60, 0, 0 } };
    quit_button.setLabel("Quit");
    quit_button.reactions[0] = .{ .on = .click, .do = .quit_game };
    quit_button.reaction_count = 1;
    try instance.world.setComponent(quit, components.Button, quit_button);
    instance.adopt();
}

fn setRow(row: *components.Reaction, target: []const u8, value: []const u8) void {
    @memcpy(row.target[0..target.len], target);
    row.target_len = @intCast(target.len);
    @memcpy(row.value[0..value.len], value);
    row.value_len = @intCast(value.len);
}

fn layoutOf(instance: *stack_mod.Instance, nodes: *std.ArrayList(layout.Node), theme: *const theme_mod.Theme) ![]const layout.Node {
    nodes.clearRetainingCapacity();
    try layout.layout(allocator, &instance.world, .{
        .width = 1920,
        .height = 1080,
        .theme = theme,
        .focus = instance.focus,
    }, nodes);
    return nodes.items;
}

test "showing and hiding a screen is one world in and one world out" {
    var stack = stack_mod.Stack.init(allocator);
    defer stack.deinit();
    try expect(!stack.isShown("title"));
    const instance = try stack.push("title", "ui/title.json");
    try buildMenu(instance, "title");
    try expect(stack.isShown("title"));
    try expectEqualStrings("ui/title.json", instance.path());
    try expect(stack.remove("title"));
    try expect(!stack.remove("title"));
    try expect(!stack.isShown("title"));
}

test "the flags come off the Screen root, and decide the pause and the capture" {
    var stack = stack_mod.Stack.init(allocator);
    defer stack.deinit();
    const instance = try stack.push("hud", "ui/hud.json");
    const root = try instance.world.createEntity();
    var screen = components.Screen{ .pauses_world = false, .captures_input = false, .order = 5 };
    screen.setName("hud");
    try instance.world.setComponent(root, components.Screen, screen);
    instance.adopt();
    try expectEqual(@as(i32, 5), instance.order);
    try expect(!stack.pausesWorld());
    try expect(!stack.capturesInput());
    try expect(stack.front() == null);

    const menu = try stack.push("pause", "ui/pause.json");
    try buildMenu(menu, "pause");
    try expect(stack.pausesWorld());
    try expect(stack.capturesInput());
    try expectEqualStrings("pause", stack.front().?.name());
}

test "screens draw in order, and the front one is the one that takes input" {
    var stack = stack_mod.Stack.init(allocator);
    defer stack.deinit();
    const over = try stack.push("over", "");
    try buildMenu(over, "over");
    over.order = 10;
    const under = try stack.push("under", "");
    try buildMenu(under, "under");
    under.order = 1;
    stack.sort();
    try expectEqualStrings("under", stack.shown()[0].name());
    try expectEqualStrings("over", stack.shown()[1].name());
    try expectEqualStrings("over", stack.front().?.name());
}

test "a dozen screens are up at once, and their layers decide what is over what" {
    var stack = stack_mod.Stack.init(allocator);
    defer stack.deinit();
    // Pushed front to back, so only the layers can put them right.
    const layers = [_]components.screen_mod.Layer{ .overlay, .dialog, .screen, .window, .hud };
    for (layers) |layer| {
        const instance = try stack.push(@tagName(layer), "");
        const root = try instance.world.createEntity();
        // An order only sorts within a layer, so a HUD's 1000 stays under a window.
        var screen = components.Screen{ .layer = layer, .order = if (layer == .hud) 1000 else 0 };
        screen.setName(@tagName(layer));
        try instance.world.setComponent(root, components.Screen, screen);
        instance.adopt();
    }
    for (0..7) |index| {
        var buffer: [16]u8 = undefined;
        const instance = try stack.push(try std.fmt.bufPrint(&buffer, "bag{d}", .{index}), "");
        instance.layer = .window;
    }
    stack.sort();
    try expectEqual(@as(usize, 12), stack.shown().len);
    try expectEqualStrings("hud", stack.shown()[0].name());
    try expectEqualStrings("window", stack.shown()[1].name());
    try expectEqualStrings("bag6", stack.shown()[8].name());
    try expectEqualStrings("screen", stack.shown()[9].name());
    try expectEqualStrings("dialog", stack.shown()[10].name());
    try expectEqualStrings("overlay", stack.shown()[11].name());

    // A window that is clicked comes over the others of its layer, never over the next one.
    stack.raise(stack.find("bag2").?);
    try expectEqualStrings("bag2", stack.shown()[8].name());
    try expectEqualStrings("screen", stack.shown()[9].name());
    try expectEqual(@as(usize, 12), stack.shown().len);
}

test "a script that opens screens for ever meets a named limit, not the end of memory" {
    var stack = stack_mod.Stack.init(allocator);
    defer stack.deinit();
    var buffer: [16]u8 = undefined;
    for (0..stack_mod.max_shown) |index| _ = try stack.push(try std.fmt.bufPrint(&buffer, "s{d}", .{index}), "");
    try std.testing.expectError(error.TooManyScreens, stack.push("one_more", ""));
    try expect(stack.remove("s0"));
    _ = try stack.push("one_more", "");
}

test "a click runs the button's row against the GAME's variables" {
    var behind = try Behind.init();
    defer behind.deinit();
    var stack = stack_mod.Stack.init(allocator);
    defer stack.deinit();
    const instance = try stack.push("title", "");
    try buildMenu(instance, "title");

    var nodes: std.ArrayList(layout.Node) = .empty;
    defer nodes.deinit(allocator);
    const theme = theme_mod.default();

    var outcome = stack_mod.Outcome{};
    var laid = try layoutOf(instance, &nodes, &theme);
    stack_mod.beginFrame(instance);
    stack_mod.handleInput(instance, laid, .{ .accept = true }, &behind.registry, &behind.world, &behind.bus, &outcome);
    // The click reached the game's variable, not the screen's (it has none).
    try expectEqual(@as(f64, 5), components.variables_mod.getNumber(&behind.world, "coins").?);
    try expect(!outcome.quit);

    // …and the event that says so is on the GAME's bus, for its own rows.
    behind.bus.beginFrame();
    try expect(behind.bus.queue.items.len >= 1);
    try expectEqual(event_bus.Kind.variable, behind.bus.queue.items[0].kind);

    // Down, then accept: the other button, which asks to quit.
    laid = try layoutOf(instance, &nodes, &theme);
    stack_mod.beginFrame(instance);
    stack_mod.handleInput(instance, laid, .{ .down = true }, &behind.registry, &behind.world, &behind.bus, &outcome);
    laid = try layoutOf(instance, &nodes, &theme);
    stack_mod.beginFrame(instance);
    stack_mod.handleInput(instance, laid, .{ .accept = true }, &behind.registry, &behind.world, &behind.bus, &outcome);
    try expect(outcome.quit);
}

test "the focus seeds itself, follows the pointer, and survives a frame" {
    var behind = try Behind.init();
    defer behind.deinit();
    var stack = stack_mod.Stack.init(allocator);
    defer stack.deinit();
    const instance = try stack.push("title", "");
    try buildMenu(instance, "title");

    var nodes: std.ArrayList(layout.Node) = .empty;
    defer nodes.deinit(allocator);
    const theme = theme_mod.default();
    var outcome = stack_mod.Outcome{};

    var laid = try layoutOf(instance, &nodes, &theme);
    stack_mod.beginFrame(instance);
    stack_mod.handleInput(instance, laid, .{}, &behind.registry, &behind.world, &behind.bus, &outcome);
    try expectEqualStrings("PlayButton", instance.world.getName(instance.focus).?);

    // The pointer over the lower button takes the focus there.
    const quit_rect = blk: {
        for (laid) |node| {
            if (std.mem.eql(u8, node.name, "QuitButton")) break :blk node.rect;
        }
        return error.NoQuitButton;
    };
    laid = try layoutOf(instance, &nodes, &theme);
    stack_mod.beginFrame(instance);
    const over_quit: [2]f32 = .{ quit_rect.x + quit_rect.w / 2, quit_rect.y + quit_rect.h / 2 };
    stack_mod.handleInput(instance, laid, .{
        .pointer = over_quit,
        .pointer_moved = true,
    }, &behind.registry, &behind.world, &behind.bus, &outcome);
    try expectEqualStrings("QuitButton", instance.world.getName(instance.focus).?);

    // …but a pointer RESTING there does not hold it: the keyboard walks away
    // and the focus stays where the keyboard put it.
    laid = try layoutOf(instance, &nodes, &theme);
    stack_mod.beginFrame(instance);
    stack_mod.handleInput(instance, laid, .{ .pointer = over_quit, .up = true }, &behind.registry, &behind.world, &behind.bus, &outcome);
    try expectEqualStrings("PlayButton", instance.world.getName(instance.focus).?);
    laid = try layoutOf(instance, &nodes, &theme);
    stack_mod.beginFrame(instance);
    stack_mod.handleInput(instance, laid, .{ .pointer = over_quit }, &behind.registry, &behind.world, &behind.bus, &outcome);
    try expectEqualStrings("PlayButton", instance.world.getName(instance.focus).?);
}

test "a show_screen row asks the host rather than doing it itself" {
    var behind = try Behind.init();
    defer behind.deinit();
    var stack = stack_mod.Stack.init(allocator);
    defer stack.deinit();
    const instance = try stack.push("title", "");
    try buildMenu(instance, "title");
    // Repoint Play at a screen change.
    const play = blk: {
        var iter = instance.world.entityIterator();
        while (iter.next()) |entity| {
            const name = instance.world.getName(entity) orelse continue;
            if (std.mem.eql(u8, name, "PlayButton")) break :blk entity;
        }
        return error.NoPlayButton;
    };
    const button = instance.world.getComponentMut(play, components.Button).?;
    button.reactions[0] = .{ .on = .click, .do = .show_screen };
    setRow(&button.reactions[0], "hud", "");

    var nodes: std.ArrayList(layout.Node) = .empty;
    defer nodes.deinit(allocator);
    const theme = theme_mod.default();
    var outcome = stack_mod.Outcome{};
    const laid = try layoutOf(instance, &nodes, &theme);
    stack_mod.beginFrame(instance);
    stack_mod.handleInput(instance, laid, .{ .accept = true }, &behind.registry, &behind.world, &behind.bus, &outcome);

    try expectEqual(@as(usize, 1), outcome.requestedScreens().len);
    try expectEqualStrings("hud", outcome.requestedScreens()[0].getName());
    // Nothing was shown behind the host's back.
    try expect(!stack.isShown("hud"));
}

test "a hide_screen row with no target means the screen it is on" {
    var behind = try Behind.init();
    defer behind.deinit();
    var stack = stack_mod.Stack.init(allocator);
    defer stack.deinit();
    const instance = try stack.push("pause", "");
    try buildMenu(instance, "pause");
    const play = blk: {
        var iter = instance.world.entityIterator();
        while (iter.next()) |entity| {
            const name = instance.world.getName(entity) orelse continue;
            if (std.mem.eql(u8, name, "PlayButton")) break :blk entity;
        }
        return error.NoPlayButton;
    };
    const button = instance.world.getComponentMut(play, components.Button).?;
    button.reactions[0] = .{ .on = .click, .do = .hide_screen };

    var nodes: std.ArrayList(layout.Node) = .empty;
    defer nodes.deinit(allocator);
    const theme = theme_mod.default();
    var outcome = stack_mod.Outcome{};
    const laid = try layoutOf(instance, &nodes, &theme);
    stack_mod.beginFrame(instance);
    stack_mod.handleInput(instance, laid, .{ .accept = true }, &behind.registry, &behind.world, &behind.bus, &outcome);
    try expectEqual(@as(usize, 1), outcome.requestedScreens().len);
    try expectEqualStrings("pause", outcome.requestedScreens()[0].getName());
    try expectEqual(@import("../components/reactions.zig").ScreenRequest.Verb.hide, outcome.requestedScreens()[0].kind);
}

test "a screen a trial took down is the same one when it is undone, and goes when it is kept" {
    var stack = stack_mod.Stack.init(allocator);
    defer stack.deinit();
    const bag = try stack.push("bag", "ui/bag.json");
    const map = try stack.push("map", "ui/map.json");
    stack.raise(bag);
    try stack.beginTrial();
    try expect(stack.remove("map") and stack.remove("bag"));
    try expectEqual(@as(usize, 0), stack.shown().len);
    const again = try stack.push("bag", "ui/bag.json");
    stack.comeBack(again);
    try expect(again != bag and stack.worked == null);
    stack.undoTrial();
    try std.testing.expectEqualSlices(*stack_mod.Instance, &.{ map, bag }, stack.shown());
    try expectEqual(@as(?*stack_mod.Instance, bag), stack.worked);
    // Without a trial there is nothing to undo or to keep.
    stack.undoTrial();
    stack.keepTrial();
    try expectEqual(@as(usize, 2), stack.shown().len);

    try stack.beginTrial();
    try expect(stack.remove("map"));
    stack.keepTrial();
    try std.testing.expectEqualSlices(*stack_mod.Instance, &.{bag}, stack.shown());

    // Stop in the middle of one: everything goes, and nothing goes twice.
    try stack.beginTrial();
    try expect(stack.remove("bag"));
    _ = try stack.push("chest", "ui/chest.json");
    stack.clear();
    stack.undoTrial();
    try expectEqual(@as(usize, 0), stack.shown().len);
}
