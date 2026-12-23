//! `sample.zig`: what a load loses is found, named and given its reason, and
//! a load that loses nothing is not blamed for how it writes things.
const std = @import("std");
const save = @import("save.zig");
const sample = @import("sample.zig");
const progress = @import("progress.zig");
const components = @import("../components/mod.zig");
const renamed_fixture = @import("../ecs/renamed_fixture.zig");
const World = @import("../ecs/world.zig").World;
const ComponentRegistry = @import("../ecs/component_registry.zig").ComponentRegistry;
const Transform = @import("../math/transform.zig").Transform;
const math = @import("../math/vec.zig");

const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

/// The game a sample is loaded into.
const Game = struct {
    arena: std.heap.ArenaAllocator,
    world: World,
    registry: ComponentRegistry,

    /// Two variables and three marked entities: Hero (1), Lever (2), Coin (3).
    fn init() !Game {
        var self: Game = .{ .arena = .init(allocator), .world = .init(allocator), .registry = .init(allocator) };
        try components.registerBuiltins(&self.registry);
        try self.registry.register(renamed_fixture.grip);
        const rules = try self.world.createNamedEntity("Rules");
        var table: components.Variables = .{};
        table.declare("coins").?.number = 0;
        table.declare("lives").?.number = 3;
        try self.world.setComponent(rules, components.Variables, table);
        const hero = try self.world.createNamedEntity("Hero");
        try self.world.setComponent(hero, Transform, .{});
        try self.world.setComponent(hero, components.Health, .{ .max = 100, .current = 100 });
        try self.world.setComponent(hero, components.Persist, keyed("hero"));
        for ([_][]const u8{ "Lever", "Coin" }) |name| {
            const entity = try self.world.createNamedEntity(name);
            try self.world.setComponent(entity, Transform, .{ .position = math.vec3(2, 0, 0) });
            try self.world.setComponent(entity, components.Persist, .{});
        }
        return self;
    }

    fn deinit(self: *Game) void {
        self.registry.deinit();
        self.world.deinit();
        self.arena.deinit();
    }

    fn named(self: *Game, name: []const u8) u32 {
        var entities = self.world.entityIterator();
        while (entities.next()) |entity| if (std.mem.eql(u8, self.world.getName(entity) orelse "", name)) return entity;
        unreachable;
    }

    /// What a player's save of it says now, with `states` as its scripts'.
    fn saved(self: *Game, states: ?[]const u8) ![]const u8 {
        const text = try save.writeWith(allocator, &self.world, &self.registry, .{ .project = "Game", .scene = "scenes/main.json" }, .{ .script_states_json = states });
        defer allocator.free(text);
        return self.arena.allocator().dupe(u8, text);
    }

    /// `text` with `from`, which it holds once, as `to`.
    fn with(self: *Game, text: []const u8, from: []const u8, to: []const u8) ![]const u8 {
        try expectEqual(@as(usize, 1), std.mem.count(u8, text, from));
        return std.mem.replaceOwned(u8, self.arena.allocator(), text, from, to);
    }

    /// `text` loaded, and what that lost. `states` is what the scripts hold
    /// after it.
    fn load(self: *Game, text: []const u8, states: ?[]const u8) !sample.Losses {
        return self.loadBy(text, states, .{});
    }

    fn loadBy(self: *Game, text: []const u8, states: ?[]const u8, way: save.Options) !sample.Losses {
        const arena = self.arena.allocator();
        var losses: sample.Losses = .{ .arena = arena };
        var extras: save.RestoredExtras = .{ .allocator = allocator };
        defer extras.deinit();
        var options = way;
        options.extras = &extras;
        options.lost = &losses;
        _ = try save.readBy(allocator, &self.world, &self.registry, text, options);
        try sample.compare(&losses, &self.registry, &extras.by_saved, try save.parse(arena, text), try save.parse(arena, try self.saved(states)));
        return losses;
    }
};

fn keyed(key: []const u8) components.Persist {
    var mark: components.Persist = .{};
    @memcpy(mark.key[0..key.len], key);
    mark.key_len = @intCast(key.len);
    return mark;
}

/// The losses as a person reads them, a line each.
fn expectLost(losses: *const sample.Losses, wanted: []const u8) !void {
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    for (losses.list.items) |loss| {
        try sample.writeLoss(&out.writer, loss);
        try out.writer.writeByte('\n');
    }
    try expectEqualStrings(wanted, out.written());
}

test "sample: a save the game still has a place for loses nothing" {
    var game = try Game.init();
    defer game.deinit();
    const states =
        \\{"1":{"bag":["rope",{"kind":"key","for":2}],"empty":{},"gold":7,"speed":0.1}}
    ;
    const text = try game.saved(states);
    // Played on since, so the load has something to put back.
    game.world.getComponentMut(game.named("Hero"), components.Health).?.current = 12.3;
    _ = components.variables_mod.setNumber(&game.world, "coins", 9);
    _ = game.world.destroyEntity(game.named("Coin"));
    const losses = try game.load(text, states);
    try expectLost(&losses, "");
    try expectEqual(@as(usize, 0), losses.removed.items.len);
}

test "sample: the clock of a clip that plays backwards, or has for an hour, is no loss" {
    for ([_]f32{ -12.3, 3700.5 }) |time| {
        var game = try Game.init();
        defer game.deinit();
        var animator: components.Animator = .{ .speed = -1, .time = time };
        animator.setClip("Walk");
        try game.world.setComponent(game.named("Hero"), components.Animator, animator);
        const losses = try game.load(try game.saved(null), null);
        try expectLost(&losses, "");
    }
}

test "sample: a component that is gone, one that is refused, a variable gained since and an entity the save does not know are each named" {
    var game = try Game.init();
    defer game.deinit();
    var text = try game.saved(null);
    text = try game.with(text, "\"max\": 100,", "\"max\": 100, \"armor\": 5,");
    text = try game.with(text, "\"name\": \"Lever\",", "\"name\": \"Lever\", \"note\": 1,");
    text = try std.mem.replaceOwned(u8, game.arena.allocator(), text, "\"Persist\": {", "\"Weather\": {},\n        \"Persist\": {");

    // The game has moved on: another variable, another marked entity.
    const table = components.variables_mod.table(&game.world).?;
    table.declare("stamina").?.number = 50;
    const lantern = try game.world.createNamedEntity("Lantern");
    try game.world.setComponent(lantern, components.Persist, .{});

    const losses = try game.load(text, null);
    try expectEqual(@as(f64, 50), components.variables_mod.getNumber(&game.world, "stamina").?);
    try expectLost(&losses,
        \\Hero: Health: Health has no field "armor", so none of it is read
        \\Hero and 2 more: Weather: the game has no such component
        \\
    );
    try expectEqual(@as(usize, 1), losses.removed.items.len);
    try expectEqualStrings("Lantern", losses.removed.items[0]);
}

test "sample: a script's state that came back otherwise, or to nobody, is named by its place" {
    var game = try Game.init();
    defer game.deinit();
    const text = try game.saved(
        \\{"1":{"bag":["rope","lamp"],"gold":7,"name":"Ada","seen":{"cave":true}},"2":{"pulled":true},"3":{}}
    );
    const losses = try game.load(text,
        \\{"1":{"bag":["rope"],"gold":"7","name":"Ada","seen":{}}}
    );
    try expectLost(&losses,
        \\Hero: self.state.bag: it held 2 and holds 1 after the load
        \\Hero: self.state.gold: it was 7 and is "7" after the load
        \\Hero: self.state.seen.cave: the game does not have it after the load
        \\Lever: self.state: no script of it is running after the load
        \\
    );
}

test "sample: a field that points at an entity the load gave another id is named" {
    var game = try Game.init();
    defer game.deinit();
    const hero = game.named("Hero");
    try game.world.setComponent(game.named("Lever"), components.BoneAttachment, .{ .target = hero });
    const text = try game.saved(null);

    // The scene numbers its entities anew: the hero is another id there.
    _ = game.world.destroyEntity(hero);
    try game.world.createEntityWithId(40);
    try game.world.setName(40, "Hero");
    try game.world.setComponent(40, components.Persist, keyed("hero"));

    const losses = try game.load(text, null);
    try expectLost(&losses, try std.fmt.allocPrint(game.arena.allocator(), "Lever: BoneAttachment.target: it points at entity {d}, which is entity 40 after the load\n", .{hero}));
}

/// `loadBy` in the way `strict` says, and what it lost and took away in words.
fn expectLoad(game: *Game, text: []const u8, strict: bool, lost: []const u8, removed: []const []const u8) !void {
    const losses = try game.loadBy(text, null, .{ .strict_keys = strict });
    try expectLost(&losses, lost);
    for (removed, losses.removed.items[0..@min(removed.len, losses.removed.items.len)]) |wanted, name| try expectEqualStrings(wanted, name);
    try expectEqual(removed.len, losses.removed.items.len);
}

test "sample: an entity whose key is another one now is lost, with both keys and what the scene has under it" {
    for ([_]bool{ false, true }) |strict| {
        var game = try Game.init();
        defer game.deinit();
        const hero = game.named("Hero");
        try game.world.setParent(try game.world.createNamedEntity("Sword"), hero);
        const text = try game.saved(null);
        game.world.getComponentMut(hero, components.Persist).?.* = keyed("champion");
        try expectLoad(&game, text, strict,
            \\Hero: a load takes the scene's own away and makes a new one, without Sword, which is under it in the scene: its key was "hero" and is "champion" now
            \\
        , &.{});
        try expectEqual(null, game.world.getParent(game.named("Sword")));
    }
}

test "sample: a renamed key is found out by the entity's id when its name is another one too, and by its name when its id is" {
    for ([_]bool{ false, true }) |strict| {
        var game = try Game.init();
        defer game.deinit();
        const text = try game.saved(null);
        const hero = game.named("Hero");
        game.world.getComponentMut(hero, components.Persist).?.* = keyed("champion");
        try game.world.setName(hero, "Champion");
        try expectLoad(&game, text, strict,
            \\Hero: a load takes the scene's Champion away and makes a new one: its key was "hero" and is "champion" now
            \\
        , &.{});

        var other = try Game.init();
        defer other.deinit();
        _ = other.world.destroyEntity(other.named("Hero"));
        try other.world.createEntityWithId(40);
        try other.world.setName(40, "Hero");
        try other.world.setComponent(40, components.Persist, keyed("champion"));
        try expectLoad(&other, text, strict,
            \\Hero: a load takes the scene's own away and makes a new one: its key was "hero" and is "champion" now
            \\
        , &.{});
    }
}

test "sample: an entity with no key that has another id now is lost when the scene has something under it" {
    for ([_]bool{ false, true }) |strict| {
        var game = try Game.init();
        defer game.deinit();
        const text = try game.saved(null);
        _ = game.world.destroyEntity(game.named("Lever"));
        try game.world.createEntityWithId(40);
        try game.world.setName(40, "Lever");
        try game.world.setComponent(40, components.Persist, .{});
        for ([_][]const u8{ "Handle", "Base", "Lamp" }) |name| try game.world.setParent(try game.world.createNamedEntity(name), 40);
        // One a save holds comes back under the new one.
        const bolt = try game.world.createNamedEntity("Bolt");
        try game.world.setParent(bolt, 40);
        try game.world.setComponent(bolt, components.Persist, keyed("bolt"));
        try expectLoad(&game, text, strict,
            \\Lever: a load takes the scene's own away and makes a new one, without Handle and 2 more, which are under it in the scene: it was entity 2 and is 40 now, and has no key
            \\
        , &.{"Bolt"});
    }
}

test "sample: a key given since is a loss where a load goes by keys alone" {
    var game = try Game.init();
    defer game.deinit();
    const text = try game.saved(null);
    game.world.getComponentMut(game.named("Coin"), components.Persist).?.* = keyed("coin");
    try expectLoad(&game, text, false, "", &.{});
    game.world.getComponentMut(game.named("Coin"), components.Persist).?.* = keyed("coin");
    try expectLoad(&game, text, true,
        \\Coin: a load takes the scene's own away and makes a new one: it had no key and has "coin" now
        \\
    , &.{});
}

test "sample: an entity that nothing marks any more stands there twice after a load, which is named" {
    for ([_]bool{ false, true }) |strict| {
        // Its mark is gone; or it was made again under another id, with none or
        // with one that is off.
        for ([_]enum { gone, again, again_off }{ .gone, .again, .again_off }) |now| {
            var game = try Game.init();
            defer game.deinit();
            const text = try game.saved(null);
            var hero = game.named("Hero");
            if (now == .gone) {
                _ = game.world.removeComponent(hero, components.Persist);
            } else {
                _ = game.world.destroyEntity(hero);
                hero = 40;
                try game.world.createEntityWithId(hero);
                try game.world.setName(hero, "Hero");
                var mark = keyed("hero");
                mark.active = false;
                if (now == .again_off) try game.world.setComponent(hero, components.Persist, mark);
            }
            const losses = try game.loadBy(text, null, .{ .strict_keys = strict });
            const wanted = try std.fmt.allocPrint(game.arena.allocator(), "Hero: a load makes a second one beside the scene's own (entity {d}), which no save holds any more: its Persist is gone or off\n", .{hero});
            try expectLost(&losses, wanted);
            var heroes: usize = 0;
            var entities = game.world.entityIterator();
            while (entities.next()) |entity| heroes += @intFromBool(std.mem.eql(u8, game.world.getName(entity) orelse "", "Hero"));
            try expectEqual(2, heroes);
        }
        // One that is off is still found by its id, so it stands there once.
        var off = try Game.init();
        defer off.deinit();
        const text = try off.saved(null);
        off.world.getComponentMut(off.named("Hero"), components.Persist).?.active = false;
        try expectLost(&try off.loadBy(text, null, .{ .strict_keys = strict }), "");
        // Things the game made of a name that something in the scene has too, or
        // that the scene no longer has at all, are as they were.
        var played = try Game.init();
        defer played.deinit();
        for ([_][]const u8{ "Slime", "Slime", "Rope" }) |name| {
            const made = try played.world.createNamedEntity(name);
            try played.world.setComponent(made, components.Persist, .{});
        }
        var game = try Game.init();
        defer game.deinit();
        try game.world.createEntityWithId(50);
        try game.world.setName(50, "Slime");
        try expectLoad(&game, try played.saved(null), strict, "", &.{});
    }
}

test "sample: what the player used up is no loss when the game made another of its name, or one that took its id" {
    for ([_]bool{ false, true }) |strict| {
        var played = try Game.init();
        defer played.deinit();
        const dropped = try played.world.createNamedEntity("Coin");
        try played.world.setComponent(dropped, components.Persist, .{});
        _ = played.world.destroyEntity(3);
        var game = try Game.init();
        defer game.deinit();
        try expectLoad(&game, try played.saved(null), strict, "", &.{"Coin (the save makes one of its own)"});
    }
    var played = try Game.init();
    defer played.deinit();
    _ = played.world.destroyEntity(played.named("Coin"));
    const rope = try played.world.createNamedEntity("Rope");
    try expectEqual(@as(u32, 3), rope);
    try played.world.setComponent(rope, components.Persist, .{});
    var game = try Game.init();
    defer game.deinit();
    game.world.getComponentMut(3, components.Persist).?.* = keyed("first-coin");
    try expectLoad(&game, try played.saved(null), true, "", &.{"Coin"});
}

test "sample: an entity a load puts onto another one of the scene, which has its id now, is lost" {
    for ([_]bool{ false, true }) |strict| {
        var game = try Game.init();
        defer game.deinit();
        const text = try game.saved(null);
        try game.world.setName(2, "Coin");
        try game.world.setName(3, "Lever");
        try expectLoad(&game, text, strict,
            \\Lever: a load puts it onto the scene's Coin, which has its id now (2)
            \\Coin: a load puts it onto the scene's Lever, which has its id now (3)
            \\
        , &.{});
    }
    // Another name alone is the same thing under a new name.
    var game = try Game.init();
    defer game.deinit();
    const text = try game.saved(null);
    try game.world.setName(3, "Gold coin");
    try expectLoad(&game, text, false, "", &.{});
}

test "sample: a save that uses the names from before loses nothing" {
    var game = try Game.init();
    defer game.deinit();
    var held: renamed_fixture.Grip = .{ .reach = 4, .shape = .box, .finger_count = 1 };
    held.fingers[0].size = 0.5;
    try game.world.setComponent(game.named("Lever"), renamed_fixture.Grip, held);
    var text = try game.saved(null);
    for ([_][2][]const u8{ .{ "\"Grip\"", "\"Clasp\"" }, .{ "\"reach\"", "\"range\"" }, .{ "\"box\"", "\"cube\"" }, .{ "\"fingers\"", "\"digits\"" }, .{ "\"size\"", "\"width\"" } }) |names| {
        text = try game.with(text, names[0], names[1]);
    }
    try game.world.setComponent(game.named("Lever"), renamed_fixture.Grip, .{});
    const losses = try game.load(text, null);
    try expectLost(&losses, "");
    const now = game.world.getComponent(game.named("Lever"), renamed_fixture.Grip).?;
    try expectEqual(@as(f32, 4), now.reach);
    try expectEqual(renamed_fixture.Shape.box, now.shape);
    try expectEqual(@as(f32, 0.5), now.fingers[0].size);
}

test "sample: the same loss of many is one row, and what is past the most is counted" {
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var losses: sample.Losses = .{ .arena = arena };
    for (0..500) |id| try losses.tell(@intCast(id), "Enemy", "Health", "it is gone");
    try expectEqual(@as(usize, 1), losses.list.items.len);
    try expectEqual(@as(u32, 500), losses.list.items[0].count);
    for (0..sample.Losses.most + 20) |id| try losses.add("Enemy", try std.fmt.allocPrint(arena, "row {d}", .{id}), "it is gone");
    try expectEqual(@as(usize, sample.Losses.most), losses.list.items.len);
    try expectEqual(@as(usize, 21), losses.more);
}

test "sample: a player's progress loses the record of a scene the game no longer has" {
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const text =
        \\{ "zigame_progress": 1,
        \\  "levels": [ { "scene": "scenes/cave.json", "completed": true, "best_time": 41.25 },
        \\              { "scene": "scenes/gone.json", "completed": true } ],
        \\  "settings": { "volume": { "master": 0.8, "music": 3 }, "fullscreen": true } }
    ;
    const kept = try progress.parse(allocator, text);
    const written = try progress.write(allocator, &kept);
    defer allocator.free(written);
    var losses: sample.Losses = .{ .arena = arena };
    const Scenes = struct {
        pub fn has(_: @This(), path: []const u8) bool {
            return std.mem.eql(u8, path, "scenes/cave.json");
        }
    };
    const said = try std.json.parseFromSliceLeaky(std.json.Value, arena, text, .{});
    const has = try std.json.parseFromSliceLeaky(std.json.Value, arena, written, .{});
    try sample.compareProgress(&losses, said, has, Scenes{});
    try expectLost(&losses,
        \\the record of scenes/gone.json: the game has no such scene
        \\settings.volume.music: it was 3 and is 1 after the load
        \\
    );
}

test "sample: a check in words" {
    const lost = [_]sample.Loss{
        .{ .of = "Hero", .what = "Health", .why = "Health has no field \"armor\", so none of it is read" },
        .{ .of = "Enemy", .count = 3, .what = "Weather", .why = "the game has no such component" },
        .{ .of = "Lever", .why = "the game does not save it after the load" },
    };
    const checks = [_]struct { check: sample.Check, words: []const u8 }{
        .{
            .check = .{ .file = "tests/saves/cave.json", .engine = "1.0.0", .version = "1.2", .scene = "scenes/cave.json", .holds = 1 },
            .words = "tests/saves/cave.json: a saved game of scenes/cave.json, 1 entity, by zigame 1.0.0 (the game's 1.2): loads whole\n",
        },
        .{
            .check = .{ .file = "tests/saves/progress.json", .kind = .progress, .holds = 3 },
            .words = "tests/saves/progress.json: a player's progress in 3 levels: loads whole\n",
        },
        .{
            .check = .{ .file = "tests/saves/new.json", .refused = "a newer zigame wrote it" },
            .words = "tests/saves/new.json: a saved game of no scene, 0 entities\n  does not load: a newer zigame wrote it\n",
        },
        .{
            .check = .{ .file = "tests/saves/a.json", .scene = "scenes/a.json", .holds = 9, .lost = &lost, .more_lost = 4, .removed = &.{ "Coin (the save makes one of its own)", "Lantern", "Rope" }, .errors = &.{"scripts/hero.lua:4: no gold"} },
            .words =
            \\tests/saves/a.json: a saved game of scenes/a.json, 9 entities
            \\  lost: Hero: Health: Health has no field "armor", so none of it is read
            \\  lost: Enemy and 2 more: Weather: the game has no such component
            \\  … and 5 more lost
            \\  a script fails: scripts/hero.lua:4: no gold
            \\  taken away, as the player used it up or the game has gained it since: Coin (the save makes one of its own), Lantern and 1 more
            \\
            ,
        },
    };
    for (checks) |one| {
        var out: std.Io.Writer.Allocating = .init(allocator);
        defer out.deinit();
        try sample.writeWords(&out.writer, one.check, 2);
        try expectEqualStrings(one.words, out.written());
    }
}
