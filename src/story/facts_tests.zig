//! Tests for what a story reads from a world and does to one.
const std = @import("std");
const components = @import("../components/mod.zig");
const event_bus = @import("../components/event_bus.zig");
const quest_control = @import("quest_control.zig");
const facts_mod = @import("facts.zig");
const story_json = @import("story_json.zig");
const Condition = @import("condition.zig").Condition;
const Deeds = @import("deed.zig").Deeds;
const World = @import("../ecs/world.zig").World;

const variables = components.variables_mod;
const quests_mod = components.quests_mod;
const testing = std.testing;

const Game = struct {
    arena: std.heap.ArenaAllocator,
    world: World,
    bus: event_bus.Bus,
    quests: quest_control.Cache,
    entity: u32 = 0,

    fn init(self: *Game) !void {
        self.* = .{ .arena = .init(testing.allocator), .world = .init(testing.allocator), .bus = .init(testing.allocator), .quests = .init(testing.allocator, "") };
        var diag: story_json.Diag = .{};
        try self.quests.put("quests/harbour.quest.json", @import("quest_file_tests.zig").harbour_json, &diag);
        self.entity = try self.world.createNamedEntity("Game");
        var table: components.Variables = .{};
        table.declare("coins").?.number = 4;
        table.declare("has_key").?.kind = .flag;
        const hero = table.declare("hero").?;
        hero.kind = .text;
        hero.setText("Mira");
        try self.world.setComponent(self.entity, components.Variables, table);
    }

    fn deinit(self: *Game) void {
        self.quests.deinit();
        self.bus.deinit();
        self.world.deinit();
        self.arena.deinit();
    }

    fn holds(self: *Game, text: []const u8) !bool {
        const known: facts_mod.Known = .{ .world = &self.world, .quests = &self.quests };
        const when = try self.read(Condition, text);
        return when.holds(known.facts());
    }

    fn do(self: *Game, text: []const u8) !void {
        const doer: facts_mod.Doer = .{ .world = &self.world, .bus = &self.bus, .quests = &self.quests, .entity = 77, .file = "talks/t.talk.json" };
        doer.perform((try self.read(Deeds, text)).list);
    }

    fn read(self: *Game, comptime Read: type, text: []const u8) !Read {
        var diag: story_json.Diag = .{};
        var reader: story_json.Reader = .{ .arena = self.arena.allocator(), .diag = &diag };
        const quoted = try std.json.Stringify.valueAlloc(self.arena.allocator(), text, .{});
        const value = try story_json.parseText(self.arena.allocator(), quoted, 4096, &diag);
        return Read.readJson(&reader, value);
    }
};

test "a condition reads the game's variables, each as what it is" {
    var game: Game = undefined;
    try game.init();
    defer game.deinit();
    for ([_][]const u8{ "coins >= 4", "not has_key", "hero == \"Mira\"", "coins and hero" }) |text| try testing.expect(try game.holds(text));
    for ([_][]const u8{ "coins > 4", "has_key", "hero == \"Bo\"", "coinz", "not coinz" }) |text| try testing.expect(!try game.holds(text));
}

test "a condition asks what a quest is, and whether a step of it is done" {
    var game: Game = undefined;
    try game.init();
    defer game.deinit();
    // Nobody started it: off, and nothing of it is done.
    for ([_][]const u8{ "quest.harbour == off", "not quest.harbour", "not quest.harbour.key", "quest.harbour != done" }) |text| try testing.expect(try game.holds(text));
    for ([_][]const u8{ "quest.harbour", "quest.harbour.key", "quest.harbour == on" }) |text| try testing.expect(!try game.holds(text));
    // No such quest, and no such step: false whichever way.
    for ([_][]const u8{ "quest.harbor", "not quest.harbor", "quest.harbour.kee", "not quest.harbour.kee" }) |text| try testing.expect(!try game.holds(text));

    const quests = try quests_mod.tableOrMake(&game.world);
    const quest = &quests.quests[quests.take("harbour").?];
    quest.state = .on;
    quest.setStep(0, quests_mod.step_done);
    for ([_][]const u8{ "quest.harbour", "quest.harbour == \"on\"", "quest.harbour.key and not quest.harbour.coins" }) |text| try testing.expect(try game.holds(text));
    quest.state = .failed;
    for ([_][]const u8{ "quest.harbour == failed", "quest.harbour" }) |text| try testing.expect(try game.holds(text));
    try testing.expect(!try game.holds("quest.harbour == done"));
}

test "a deed starts a quest, ends it, and ends one step of it" {
    var game: Game = undefined;
    try game.init();
    defer game.deinit();
    // Of one that is not on nothing can be done, and one nobody wrote is a warning.
    try game.do("done harbour.key");
    try game.do("start harbor");
    try testing.expect(quests_mod.table(&game.world) == null);
    try game.do("start harbour");
    const quest = &quests_mod.table(&game.world).?.quests[0];
    try testing.expectEqual(quests_mod.Wish.start, quest.wish);
    try game.do("done harbour.coins");
    try testing.expectEqual(quests_mod.asked_to_end, quest.step(1));
    try game.do("fail harbour.quiet");
    try testing.expectEqual(quests_mod.asked_to_fail, quest.step(3));
    // What was asked of a step first stays, and a step nobody wrote is a warning.
    try game.do("fail harbour.coins");
    try game.do("done harbour.kee");
    try testing.expectEqual(quests_mod.asked_to_end, quest.step(1));
    try game.do("fail quests/harbour.quest.json");
    try testing.expectEqual(quests_mod.Wish.fail, quest.wish);
    // It is over then: it is not done as well, and starting it does not bring it back.
    try game.do("done harbour");
    try game.do("start harbour");
    try testing.expectEqual(quests_mod.Wish.fail, quest.wish);
}

test "a deed changes the game and is heard about" {
    var game: Game = undefined;
    try game.init();
    defer game.deinit();
    for ([_][]const u8{ "coins += 5", "coins -= 2", "has_key = true", "hero = \"Bo\"", "emit gate_open 3", "coinz += 1" }) |text| try game.do(text);
    const table = variables.tableConst(&game.world).?;
    try testing.expectEqual(@as(f64, 7), table.get("coins").?.number);
    try testing.expect(table.get("has_key").?.flag);
    try testing.expectEqualStrings("Bo", table.get("hero").?.getText());
    // One event each, in order; the variable nobody has is a warning, not one.
    var told: std.ArrayList(u8) = .empty;
    for (game.bus.events()) |event| try told.print(game.arena.allocator(), "{s}:{s}:{d}:{d} ", .{ @tagName(event.kind), event.name(), event.number, event.source });
    try testing.expectEqualStrings("variable:coins:9:0 variable:coins:7:0 variable:has_key:1:0 variable:hero:0:0 custom:gate_open:3:77 ", told.items);
}

test "a deed starts a time line that isn't in the scene, and stops it" {
    var game: Game = undefined;
    try game.init();
    defer game.deinit();
    try game.do("stop intro");
    try testing.expectEqual(@as(usize, 0), game.world.entitiesWith(components.Timeline).len);
    try game.do("play intro");
    const film = game.world.entitiesWith(components.Timeline)[0];
    try testing.expectEqualStrings("timelines/intro.timeline.json", game.world.getComponent(film, components.Timeline).?.getFile());
    try testing.expect(game.world.getComponent(film, components.Timeline).?.state == .playing);
    try game.do("stop intro");
    try testing.expect(game.world.getComponent(film, components.Timeline).?.state == .stopped);
}
