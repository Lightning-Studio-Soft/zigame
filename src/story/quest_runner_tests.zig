//! Tests for quests in a world (`quest_runner.zig`), stepped as the session
//! steps them: `advance`, then what happens, then `hear` for each event.
const std = @import("std");
const testing = std.testing;
const components = @import("../components/mod.zig");
const event_bus = @import("../components/event_bus.zig");
const control = @import("quest_control.zig");
const file_mod = @import("quest_file.zig");
const runner = @import("quest_runner.zig");
const harbour_json = @import("quest_file_tests.zig").harbour_json;
const World = @import("../ecs/world.zig").World;

const quests_mod = components.quests_mod;
const variables = components.variables_mod;
const State = quests_mod.State;
const expect = testing.expect;
const expectEqual = testing.expectEqual;
const expectEqualStrings = testing.expectEqualStrings;

const Game = struct {
    world: World,
    bus: event_bus.Bus,
    cache: control.Cache,
    game: u32 = 0,
    guest: bool = false,
    /// What was told, in words.
    told: std.ArrayList(u8) = .empty,

    fn init(self: *Game) !void {
        const allocator = testing.allocator;
        self.* = .{ .world = .init(allocator), .bus = .init(allocator), .cache = .init(allocator, "") };
        errdefer self.deinit();
        self.game = try self.world.createNamedEntity("Game");
        var table: components.Variables = .{};
        for ([_][]const u8{ "coins", "hearts" }) |name| table.declare(name).?.number = 3;
        for ([_][]const u8{ "has_key", "met_guard" }) |name| table.declare(name).?.kind = .flag;
        try self.world.setComponent(self.game, components.Variables, table);
        try self.write("harbour", harbour_json);
    }

    fn deinit(self: *Game) void {
        self.told.deinit(testing.allocator);
        self.cache.deinit();
        self.bus.deinit();
        self.world.deinit();
    }

    fn write(self: *Game, name: []const u8, text: []const u8) !void {
        var buffer: [control.path_capacity]u8 = undefined;
        var diag: file_mod.Diag = .{};
        self.cache.put(control.pathOf(&buffer, name).?, text, &diag) catch |err| {
            std.debug.print("{s}\n", .{diag.message()});
            return err;
        };
    }

    fn list(self: *Game, name: []const u8) !void {
        _ = (try quests_mod.tableOrMake(&self.world)).take(name);
    }

    fn frame(self: *Game) runner.Frame {
        return .{ .cache = &self.cache, .world = &self.world, .bus = &self.bus, .guest = self.guest };
    }

    /// One step, in which `events` happen after the stories had their turn.
    fn step(self: *Game, events: []const event_bus.Event) !void {
        self.bus.beginFrame();
        const now = self.frame();
        runner.advance(&now);
        for (events) |event| self.bus.emit(event);
        for (self.bus.events()) |event| {
            runner.hear(&now, &event);
            if (event.kind != .custom) continue;
            const quests = quests_mod.table(&self.world) orelse continue;
            const number: usize = @intFromFloat(event.number);
            const whose = if (std.mem.startsWith(u8, event.name(), "quest_") and number > 0) quests.quests[number - 1].getName() else "";
            try self.told.print(testing.allocator, "{s}{s}{s}; ", .{ event.name(), if (whose.len > 0) " " else "", whose });
        }
    }

    fn quest(self: *Game, name: []const u8) *const quests_mod.Quest {
        const quests = quests_mod.table(&self.world).?;
        return &quests.quests[quests.find(name).?];
    }

    fn expectQuest(self: *Game, name: []const u8, state: State, steps: []const file_mod.StepState) !void {
        const found = self.quest(name);
        try expectEqual(state, found.state);
        const plan = control.planOf(&self.cache, name).?;
        for (steps, 0..) |wanted, index| {
            if (plan.stateOf(found, index) == wanted) continue;
            std.debug.print("{s}: step {d} is {s}, not {s}\n", .{ name, index, @tagName(plan.stateOf(found, index)), @tagName(wanted) });
            return error.WrongStep;
        }
    }

    fn expectTold(self: *Game, expected: []const u8) !void {
        try expectEqualStrings(expected, self.told.items);
        self.told.clearRetainingCapacity();
    }
};

fn happens(name: []const u8, source: u32) event_bus.Event {
    var event: event_bus.Event = .{ .kind = event_bus.Kind.parse(name) orelse .custom, .source = source };
    if (event.kind == .custom) event.setName(name);
    return event;
}

test "a quest from the condition that starts it to the reward, step by step" {
    var game: Game = undefined;
    try game.init();
    defer game.deinit();
    try game.list("harbour");
    try game.step(&.{});
    try game.expectQuest("harbour", .off, &.{ .off, .off, .off, .off });

    _ = variables.setFlag(&game.world, "met_guard", true);
    try game.step(&.{});
    try game.expectQuest("harbour", .on, &.{ .on, .off, .off, .on });
    try expectEqualStrings("harbour", quests_mod.table(&game.world).?.getTracked());
    try game.expectTold("quest_start harbour; ");

    // A coin before the coins are asked for does not count.
    const coin = try game.world.createNamedEntity("Coin 4");
    try game.world.setComponent(coin, components.Tag, .init("Coin"));
    try game.step(&.{happens("collect", coin)});
    _ = variables.setFlag(&game.world, "has_key", true);
    try game.step(&.{});
    try game.expectQuest("harbour", .on, &.{ .done, .on, .off, .on });
    try expectEqual(@as(u8, 0), game.quest("harbour").step(1));

    // Three of them, whatever else is picked up.
    const gem = try game.world.createNamedEntity("Gem");
    try game.step(&.{ happens("collect", coin), happens("collect", gem), happens("collect", coin) });
    try expectEqual(@as(u8, 2), game.quest("harbour").step(1));
    try game.step(&.{happens("collect", coin)});
    try game.step(&.{});
    try game.expectQuest("harbour", .on, &.{ .done, .done, .on, .on });
    try game.expectTold("quest_step harbour; quest_step harbour; ");

    try game.step(&.{happens("gate_open", game.game)});
    try game.step(&.{});
    try game.expectQuest("harbour", .done, &.{ .done, .done, .done, .done });
    try expectEqual(@as(?f64, 0), variables.getNumber(&game.world, "coins"));
    try game.expectTold("gate_open; quest_step harbour; quest_done harbour; harbour_open; ");

    // What started it still holds; it does not start again, and pays once.
    for (0..3) |_| try game.step(&.{happens("gate_open", game.game)});
    try game.expectTold("gate_open; gate_open; gate_open; ");
    try game.expectQuest("harbour", .done, &.{});
}

test "what was not to happen fails its step, and an optional one fails nothing else" {
    var game: Game = undefined;
    try game.init();
    defer game.deinit();
    try control.start(&game.world, "harbour", false);
    try game.step(&.{});
    try game.step(&.{happens("alarm", game.game)});
    try game.step(&.{});
    try game.expectQuest("harbour", .on, &.{ .on, .off, .off, .failed });

    // One that is not optional takes the quest with it.
    try game.write("watch",
        \\{ "title": "The night watch", "steps": [
        \\  { "id": "dawn", "text": "Wait for the day", "on": "dawn" },
        \\  { "id": "lamp", "text": "Keep the lamp lit", "fail": "hearts <= 0" } ] }
    );
    try control.start(&game.world, "watch", false);
    try game.step(&.{});
    game.told.clearRetainingCapacity();
    _ = variables.setNumber(&game.world, "hearts", 0);
    try game.step(&.{});
    try game.expectQuest("watch", .failed, &.{ .failed, .failed });
    try game.expectTold("quest_step watch; quest_fail watch; ");
    // The tracker is back at the one that is still on.
    try expectEqualStrings("harbour", quests_mod.table(&game.world).?.getTracked());
}

test "a quest can be lost, by what holds or by what happens" {
    var game: Game = undefined;
    try game.init();
    defer game.deinit();
    const merchant = try game.world.createNamedEntity("Merchant");
    const wolf = try game.world.createNamedEntity("Wolf");
    try game.write("escort", "{ \"title\": \"T\", \"fail\": \"hearts == 0\", \"fail_on\": \"death Merchant\", \"steps\": [ { \"on\": \"enter Town\" } ] }");
    try control.start(&game.world, "escort", false);
    try game.step(&.{happens("death", wolf)});
    try game.step(&.{});
    try game.expectQuest("escort", .on, &.{.on});
    try game.step(&.{happens("death", merchant)});
    try game.step(&.{});
    try game.expectQuest("escort", .failed, &.{.failed});

    try control.start(&game.world, "escort", true);
    try game.step(&.{});
    try game.expectQuest("escort", .on, &.{.on});
    _ = variables.setNumber(&game.world, "hearts", 0);
    try game.step(&.{});
    try game.expectQuest("escort", .failed, &.{.failed});
}

test "one step's doing may be what the next waits for, all in one step of the game" {
    var game: Game = undefined;
    try game.init();
    defer game.deinit();
    try game.write("chain",
        \\{ "title": "T", "do": ["coins += 100", "start harbour"], "steps": [
        \\  { "id": "a", "when": "has_key", "do": "coins = 10" },
        \\  { "id": "b", "count": "coins", "to": 10, "do": "met_guard = true" },
        \\  { "id": "c", "when": "met_guard and quest.chain.b" } ] }
    );
    try control.start(&game.world, "chain", false);
    try game.step(&.{});
    try game.expectQuest("chain", .on, &.{ .on, .off, .off });
    _ = variables.setFlag(&game.world, "has_key", true);
    try game.step(&.{});
    try game.expectQuest("chain", .done, &.{ .done, .done, .done });
    try expectEqual(@as(?f64, 110), variables.getNumber(&game.world, "coins"));
    // What it started is on in the same step, and its key is there already.
    try game.expectQuest("harbour", .on, &.{ .done, .on, .off, .on });
}

test "a script says when a step is done, also before the quest gets there" {
    var game: Game = undefined;
    try game.init();
    defer game.deinit();
    try game.write("tour", "{ \"title\": \"T\", \"steps\": [ { \"id\": \"inn\" }, { \"id\": \"well\", \"do\": \"coins += 1\" }, { \"id\": \"mill\" } ] }");
    try expect(!control.endStep(&game.world, "tour", 0, .done));
    try control.start(&game.world, "tour", false);
    // Asked in the very step it was started in.
    try expect(control.endStep(&game.world, "tour", 1, .done));
    try game.step(&.{});
    try game.expectQuest("tour", .on, &.{ .on, .done, .off });
    try expectEqual(@as(?f64, 4), variables.getNumber(&game.world, "coins"));
    try expect(control.endStep(&game.world, "tour", 0, .done));
    try game.step(&.{});
    try game.expectQuest("tour", .on, &.{ .done, .done, .on });
    try expect(!control.endStep(&game.world, "tour", 0, .fail));
    try expect(try control.end(&game.world, "tour", .done));
    try game.step(&.{});
    try game.expectQuest("tour", .done, &.{ .done, .done, .done });
    // From its first step again, but for the one that is done at once.
    try control.start(&game.world, "tour", true);
    try expect(control.endStep(&game.world, "tour", 0, .done));
    try game.step(&.{});
    try game.expectQuest("tour", .on, &.{ .done, .on, .off });
}

test "a quest that repeats starts again when it is asked, or when it happens again" {
    var game: Game = undefined;
    try game.init();
    defer game.deinit();
    const well = try game.world.createNamedEntity("Well");
    try game.write("water", "{ \"title\": \"T\", \"repeats\": true, \"on\": \"click Well\", \"when\": \"not has_key\", \"steps\": [ { \"on\": \"full\" } ], \"do\": \"coins += 1\" }");
    try game.list("water");
    try game.step(&.{happens("click", game.game)});
    try game.step(&.{});
    try game.expectQuest("water", .off, &.{.off});
    for (0..2) |round| {
        try game.step(&.{happens("click", well)});
        try game.step(&.{});
        try game.expectQuest("water", .on, &.{.on});
        try game.step(&.{happens("full", game.game)});
        try game.step(&.{});
        try game.expectQuest("water", .done, &.{.done});
        try expectEqual(@as(?f64, @floatFromInt(4 + round)), variables.getNumber(&game.world, "coins"));
    }
    // Only while its `when` holds.
    _ = variables.setFlag(&game.world, "has_key", true);
    try game.step(&.{happens("click", well)});
    try game.step(&.{});
    try game.expectQuest("water", .done, &.{.done});
    try control.start(&game.world, "water", false);
    try game.step(&.{});
    try game.expectQuest("water", .on, &.{.on});

    // One that does not repeat stays what it is, however often it is asked for.
    try expect(try control.end(&game.world, "harbour", .done));
    try game.step(&.{});
    try control.start(&game.world, "harbour", false);
    try game.step(&.{});
    try game.expectQuest("harbour", .done, &.{});
}

test "what happens in one step of the game is one thing after the other for a quest too" {
    var game: Game = undefined;
    try game.init();
    defer game.deinit();
    const text =
        \\{ "title": "T", "on": "met", "repeats": true, "steps": [
        \\  { "id": "key", "text": "Find the key", "on": "got_key" },
        \\  { "id": "bells", "text": "Ring twice", "on": "bell", "times": 2 },
        \\  { "id": "gate", "text": "Open the gate", "on": "gate_open" } ] }
    ;
    try game.write("gates", text);
    try game.list("gates");
    try game.step(&.{});
    // The event that starts it, and all that its steps wait for, at one moment.
    const all = [_]event_bus.Event{ happens("met", 0), happens("got_key", 0), happens("bell", 0), happens("bell", 0), happens("gate_open", 0) };
    try game.step(&all);
    try game.expectQuest("gates", .off, &.{});
    try game.step(&.{});
    try game.expectQuest("gates", .done, &.{ .done, .done, .done });
    // Once more, now that it is over: from its first step.
    try game.step(&.{ happens("met", 0), happens("got_key", 0) });
    try game.step(&.{});
    try game.expectQuest("gates", .on, &.{ .done, .on, .off });
    // What comes too early is not what the next step waits for.
    try game.step(&.{ happens("gate_open", 0), happens("bell", 0), happens("bell", 0) });
    try game.step(&.{});
    try game.expectQuest("gates", .on, &.{ .done, .done, .on });

    // One event is one thing: two steps that wait for it need two of them.
    try game.write("twice",
        \\{ "title": "T", "steps": [ { "id": "one", "text": "Ring", "on": "bell" }, { "id": "two", "text": "Ring again", "on": "bell" } ] }
    );
    try control.start(&game.world, "twice", false);
    try game.step(&.{happens("bell", 0)});
    try game.step(&.{happens("bell", 0)});
    try game.expectQuest("twice", .on, &.{ .done, .on });
    try game.step(&.{});
    try game.expectQuest("twice", .done, &.{ .done, .done });
}

test "a quest that is over is neither done again nor lost, and its reward is given once" {
    var game: Game = undefined;
    try game.init();
    defer game.deinit();
    try game.write("reward",
        \\{ "title": "T", "steps": [ { "id": "key", "text": "Bring the key" } ], "do": "coins += 100" }
    );
    try control.start(&game.world, "reward", false);
    try game.step(&.{});
    for ([_]bool{ true, false, false }) |taken| {
        try expectEqual(taken, try control.end(&game.world, "reward", .done));
        // Asked twice in one step it is taken once.
        try expect(!try control.end(&game.world, "reward", .done));
        try game.step(&.{});
        try expectEqual(@as(?f64, 103), variables.getNumber(&game.world, "coins"));
    }
    try expect(!try control.end(&game.world, "reward", .fail));
    try game.step(&.{});
    try game.expectQuest("reward", .done, &.{.done});
    try game.expectTold("quest_start reward; quest_done reward; ");
    // Begun anew, it is another one.
    try control.start(&game.world, "reward", true);
    try expect(try control.end(&game.world, "reward", .done));
    try game.step(&.{});
    try expectEqual(@as(?f64, 203), variables.getNumber(&game.world, "coins"));
}

test "with any order every step is there at once, and one event may count for two quests" {
    var game: Game = undefined;
    try game.init();
    defer game.deinit();
    try game.write("sights", "{ \"title\": \"T\", \"any_order\": true, \"steps\": [ { \"on\": \"enter Mill\" }, { \"on\": \"enter Well\" }, { \"on\": \"enter Inn\", \"optional\": true } ] }");
    try game.write("walk", "{ \"title\": \"T\", \"steps\": [ { \"on\": \"enter\", \"times\": 2 } ] }");
    const well = try game.world.createNamedEntity("Well");
    const mill = try game.world.createNamedEntity("Mill");
    for ([_][]const u8{ "sights", "walk" }) |name| try control.start(&game.world, name, false);
    try game.step(&.{});
    try game.expectQuest("sights", .on, &.{ .on, .on, .on });
    try game.step(&.{happens("enter", well)});
    try game.step(&.{});
    try game.expectQuest("sights", .on, &.{ .on, .done, .on });
    try game.expectQuest("walk", .on, &.{.on});
    try game.step(&.{happens("enter", mill)});
    try game.step(&.{});
    try game.expectQuest("sights", .done, &.{ .done, .done, .failed });
    try game.expectQuest("walk", .done, &.{.done});
}

test "a variable that changes is no event of its name, whoever wrote it" {
    var game: Game = undefined;
    try game.init();
    defer game.deinit();
    // A script may well count its waves in a variable called `wave` and tell each of them too.
    try game.write("siege", "{ \"title\": \"T\", \"on\": \"wave\", \"fail_on\": \"lives\", \"steps\": [ { \"on\": \"wave\", \"times\": 2, \"fail_on\": \"gate\" } ] }");
    try game.list("siege");
    var changes: [6]event_bus.Event = undefined;
    for (&changes, 0..) |*change, index| {
        change.* = .{ .kind = .variable, .source = game.game, .number = 1, .written = index % 2 == 0 };
        change.setName(([_][]const u8{ "wave", "gate", "lives" })[index / 2]);
    }
    try game.step(&changes);
    try game.step(&.{});
    try game.expectQuest("siege", .off, &.{.off});
    try game.step(&.{happens("wave", game.game)});
    try game.step(&changes);
    try game.step(&.{});
    try game.expectQuest("siege", .on, &.{.on});
    try expectEqual(@as(u8, 0), game.quest("siege").step(0));
    try game.step(&.{ changes[0], happens("wave", game.game) });
    try expectEqual(@as(u8, 1), game.quest("siege").step(0));
}

test "a guest of a match runs no quest, and a quest whose file is gone waits" {
    var game: Game = undefined;
    try game.init();
    defer game.deinit();
    try control.start(&game.world, "harbour", false);
    try game.world.setComponent(quests_mod.owner(&game.world).?, components.Replicated, .{});
    game.guest = true;
    try game.step(&.{happens("alarm", game.game)});
    try expectEqual(quests_mod.Wish.start, game.quest("harbour").wish);
    game.guest = false;
    try game.step(&.{});
    try expectEqual(State.on, game.quest("harbour").state);

    try game.list("lost");
    try control.start(&game.world, "lost", false);
    try game.step(&.{happens("alarm", game.game)});
    try expectEqual(State.off, game.quest("lost").state);
    try expectEqual(quests_mod.Wish.none, game.quest("lost").wish);
}
