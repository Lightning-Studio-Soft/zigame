//! The save format: what goes in, what comes back, and what a broken or a
//! future file does.
const std = @import("std");
const save = @import("save.zig");
const sample = @import("sample.zig");
const components = @import("../components/mod.zig");
const serialization = @import("../scene/serialization.zig");
const field_access = @import("../ecs/field_access.zig");
const World = @import("../ecs/world.zig").World;
const ComponentRegistry = @import("../ecs/component_registry.zig").ComponentRegistry;
const Transform = @import("../math/transform.zig").Transform;
const math = @import("../math/vec.zig");

const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

const Fixture = struct {
    world: World,
    registry: ComponentRegistry,

    fn init() !Fixture {
        var self = Fixture{
            .world = World.init(allocator),
            .registry = ComponentRegistry.init(allocator),
        };
        try components.registerBuiltins(&self.registry);
        return self;
    }

    fn deinit(self: *Fixture) void {
        self.registry.deinit();
        self.world.deinit();
    }

    /// A scene with three coins, a hero and the game's variables — the smallest
    /// thing that is recognisably a saved game.
    fn build(self: *Fixture) !void {
        const game = try self.world.createNamedEntity("Game");
        var table = components.Variables{};
        table.declare("coins").?.number = 0;
        table.declare("lives").?.number = 3;
        try self.world.setComponent(game, components.Variables, table);

        const player = try self.world.createNamedEntity("Hero");
        try self.world.setComponent(player, Transform, .{ .position = math.vec3(0, 0.5, 0) });
        try self.world.setComponent(player, components.Health, .{ .max = 100, .current = 100 });
        var mark = components.Persist{};
        @memcpy(mark.key[0.."hero".len], "hero");
        mark.key_len = 4;
        try self.world.setComponent(player, components.Persist, mark);

        for (0..3) |index| {
            const coin = try self.world.createNamedEntity("Coin");
            try self.world.setComponent(coin, Transform, .{ .position = math.vec3(@floatFromInt(index), 0.4, 0) });
            try self.world.setComponent(coin, components.Persist, .{});
        }
    }

    fn hero(self: *Fixture) ?u32 {
        var iter = self.world.entityIterator();
        while (iter.next()) |entity| {
            const name = self.world.getName(entity) orelse continue;
            if (std.mem.eql(u8, name, "Hero")) return entity;
        }
        return null;
    }

    fn coins(self: *Fixture) usize {
        var found: usize = 0;
        var iter = self.world.entityIterator();
        while (iter.next()) |entity| {
            const name = self.world.getName(entity) orelse continue;
            if (std.mem.eql(u8, name, "Coin")) found += 1;
        }
        return found;
    }

    fn variable(self: *Fixture, name: []const u8) f64 {
        const table = components.variables_mod.tableConst(&self.world) orelse return 0;
        const row = table.get(name) orelse return 0;
        return row.number;
    }
};

test "a save holds the variables and every marked entity, and nothing else" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try fixture.build();
    // An unmarked entity is not part of a saved game.
    const scenery = try fixture.world.createNamedEntity("Tree");
    try fixture.world.setComponent(scenery, Transform, .{ .position = math.vec3(9, 0, 9) });

    const text = try save.write(allocator, &fixture.world, &fixture.registry, .{ .project = "Test", .scene = "scenes/main.json", .playtime = 12.5 });
    defer allocator.free(text);

    try expect(std.mem.indexOf(u8, text, "\"zigame_save\": 1") != null);
    try expect(std.mem.indexOf(u8, text, "\"hero\"") != null);
    try expect(std.mem.indexOf(u8, text, "\"lives\"") != null);
    try expect(std.mem.indexOf(u8, text, "Tree") == null);

    const summary = try save.summarize(allocator, text);
    defer save.freeSummary(allocator, summary);
    try expectEqual(@as(u32, 1), summary.version);
    try expectEqualStrings("scenes/main.json", summary.scene);
    try expectEqual(@as(u32, 4), summary.entities);
    try expectEqual(@as(u32, 2), summary.variables);
    try expect(summary.playtime > 12 and summary.playtime < 13);
}

test "writing the same state twice writes the same bytes" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try fixture.build();
    const first = try save.write(allocator, &fixture.world, &fixture.registry, .{ .project = "Test" });
    defer allocator.free(first);
    const second = try save.write(allocator, &fixture.world, &fixture.registry, .{ .project = "Test" });
    defer allocator.free(second);
    try expectEqualStrings(first, second);
    // …and there is no clock in it, which is what makes that true.
    try expect(std.mem.indexOf(u8, first, "written_at") == null);
}

test "loading puts the numbers, the places and the missing entities back" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try fixture.build();
    const text = try save.write(allocator, &fixture.world, &fixture.registry, .{ .scene = "scenes/main.json" });
    defer allocator.free(text);

    // Play on: take two coins, walk away, lose some health.
    const hero = fixture.hero().?;
    try fixture.world.setComponent(hero, Transform, .{ .position = math.vec3(9, 0.5, 4) });
    fixture.world.getComponentMut(hero, components.Health).?.current = 20;
    _ = components.variables_mod.setNumber(&fixture.world, "coins", 2);
    var taken: usize = 0;
    var iter = fixture.world.entityIterator();
    while (iter.next()) |entity| {
        const name = fixture.world.getName(entity) orelse continue;
        if (!std.mem.eql(u8, name, "Coin")) continue;
        if (taken == 2) break;
        _ = fixture.world.destroyEntity(entity);
        taken += 1;
    }
    try expectEqual(@as(usize, 1), fixture.coins());

    const applied = try save.read(allocator, &fixture.world, &fixture.registry, text);
    try expectEqualStrings("scenes/main.json", applied.scene());
    try expectEqual(@as(u32, 4), applied.restored);
    try expectEqual(@as(u32, 2), applied.created);
    try expectEqual(@as(u32, 0), applied.removed);
    try expectEqual(@as(f64, 0), fixture.variable("coins"));
    try expectEqual(@as(f64, 3), fixture.variable("lives"));
    try expectEqual(@as(usize, 3), fixture.coins());
    try expectEqual(@as(f32, 100), fixture.world.getComponent(hero, components.Health).?.current);
    try expectEqual(@as(f32, 0), fixture.world.getComponent(hero, Transform).?.position[0]);
}

test "a row's key is the key its entity carries after the load, so saving after a load writes the same bytes" {
    // A save of the hero, nameless, whose row says "Hero" while its
    // `Persist` says "hero" — a file the engine never writes (the fuzz
    // step's `save` finding: `tests/fuzz/save/repro-row-key-not-its-persist-key.json`).
    var saved = try Fixture.init();
    defer saved.deinit();
    try saved.build();
    saved.world.removeName(saved.hero().?);
    const written = try save.write(allocator, &saved.world, &saved.registry, .{});
    defer allocator.free(written);
    const row_key = std.mem.indexOf(u8, written, "\"key\": \"hero\"").?;
    const edited = try std.mem.concat(allocator, u8, &.{ written[0..row_key], "\"key\": \"Hero\"", written[row_key + "\"key\": \"hero\"".len ..] });
    defer allocator.free(edited);

    // The scene's hero is not in that save (its key is "hero"), so the load
    // re-creates the row, and the entity carries the row's key.
    var first_world = try Fixture.init();
    defer first_world.deinit();
    try first_world.build();
    const hero = first_world.hero().?;
    const applied = try save.read(allocator, &first_world.world, &first_world.registry, edited);
    try expectEqual(@as(u32, 1), applied.created);
    try expectEqualStrings("Hero", first_world.world.getComponent(hero, components.Persist).?.getKey());
    const first = try save.write(allocator, &first_world.world, &first_world.registry, .{});
    defer allocator.free(first);

    // What that load saved, loaded onto the scene again, saves the same.
    var second_world = try Fixture.init();
    defer second_world.deinit();
    try second_world.build();
    _ = try save.read(allocator, &second_world.world, &second_world.registry, first);
    const second = try save.write(allocator, &second_world.world, &second_world.registry, .{});
    defer allocator.free(second);
    try expectEqualStrings(first, second);

    // A key longer than a `Persist` holds is refused before anything is
    // destroyed: the entity could not carry it.
    const long = try std.mem.concat(allocator, u8, &.{ written[0..row_key], "\"key\": \"kkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkk\"", written[row_key + "\"key\": \"hero\"".len ..] });
    defer allocator.free(long);
    var third_world = try Fixture.init();
    defer third_world.deinit();
    try third_world.build();
    try std.testing.expectError(error.Malformed, save.read(allocator, &third_world.world, &third_world.registry, long));
    try expectEqualStrings("Hero", third_world.world.getName(third_world.hero().?).?);
}

/// A `Persist` carrying `key`.
fn keyed(key: []const u8) components.Persist {
    var mark = components.Persist{};
    @memcpy(mark.key[0..key.len], key);
    mark.key_len = @intCast(key.len);
    return mark;
}

/// `text` loaded onto a fresh copy of the scene and saved, then that save
/// loaded onto another fresh copy and saved: the same bytes, as the fuzz
/// step's `save` target asks.
fn expectSavedAfterLoadReadsBack(text: []const u8) !void {
    var first_world = try Fixture.init();
    defer first_world.deinit();
    try first_world.build();
    _ = try save.read(allocator, &first_world.world, &first_world.registry, text);
    const first = try save.write(allocator, &first_world.world, &first_world.registry, .{});
    defer allocator.free(first);

    var second_world = try Fixture.init();
    defer second_world.deinit();
    try second_world.build();
    _ = try save.read(allocator, &second_world.world, &second_world.registry, first);
    const second = try save.write(allocator, &second_world.world, &second_world.registry, .{});
    defer allocator.free(second);
    try expectEqualStrings(first, second);
}

test "an entity that took a destroyed entity's id loads as itself, never into the scene's entity there" {
    // A destroyed entity's id is the next one a new entity gets. The keyed
    // hero is gone and a dropped coin, with no key, took its id: the save's
    // row for that id is the coin. Matched to the scene's hero by id (an
    // empty key matched any), the load kept the hero's name and Health under
    // the coin's components, and saving after it wrote another file (the fuzz
    // step's `save` finding: `tests/fuzz/save/repro-unkeyed-row-on-a-destroyed-keyed-id.json`).
    var played = try Fixture.init();
    defer played.deinit();
    try played.build();
    const hero = played.hero().?;
    played.world.destroyEntity(hero);
    const coin = try played.world.createNamedEntity("Dropped coin");
    try expectEqual(hero, coin);
    try played.world.setComponent(coin, Transform, .{ .position = math.vec3(5, 0, 0) });
    try played.world.setComponent(coin, components.Persist, .{});
    const text = try save.write(allocator, &played.world, &played.registry, .{});
    defer allocator.free(text);

    var loaded = try Fixture.init();
    defer loaded.deinit();
    try loaded.build();
    _ = try save.read(allocator, &loaded.world, &loaded.registry, text);
    try expect(loaded.hero() == null);
    try expectEqualStrings("Dropped coin", loaded.world.getName(coin).?);
    try expect(loaded.world.getComponent(coin, components.Health) == null);
    const again = try save.write(allocator, &loaded.world, &loaded.registry, .{});
    defer allocator.free(again);
    try expectEqualStrings(text, again);

    // The other way round: a keyed entity in a taken coin's place is not
    // that coin either.
    var replaced = try Fixture.init();
    defer replaced.deinit();
    try replaced.build();
    const first_coin = hero + 1;
    replaced.world.destroyEntity(first_coin);
    const lever = try replaced.world.createNamedEntity("Lever");
    try expectEqual(first_coin, lever);
    try replaced.world.setComponent(lever, components.Persist, keyed("lever"));
    const lever_text = try save.write(allocator, &replaced.world, &replaced.registry, .{});
    defer allocator.free(lever_text);

    var lever_loaded = try Fixture.init();
    defer lever_loaded.deinit();
    try lever_loaded.build();
    _ = try save.read(allocator, &lever_loaded.world, &lever_loaded.registry, lever_text);
    try expectEqualStrings("Lever", lever_loaded.world.getName(lever).?);
    try expect(lever_loaded.world.getComponent(lever, Transform) == null);
    try expectEqual(@as(usize, 2), lever_loaded.coins());
    const lever_again = try save.write(allocator, &lever_loaded.world, &lever_loaded.registry, .{});
    defer allocator.free(lever_again);
    try expectEqualStrings(lever_text, lever_again);
}

test "a row a load re-creates under a new id never takes the id of an entity the same load destroyed" {
    // Two rows keyed "hero", neither at the hero's id: the scene's hero is not
    // in this save and is destroyed. The second row's id is the first's, so it
    // took the next id the world handed out, which was the hero's freed one.
    // The next load found "hero" at the hero's id, kept the scene's hero for
    // it (its name and Health too) and saved another file.
    try expectSavedAfterLoadReadsBack(
        \\{"zigame_save":1,"entities":[
        \\{"id":2,"key":"","name":"Coin","components":{"Persist":{}}},
        \\{"id":3,"key":"","name":"Coin","components":{"Persist":{}}},
        \\{"id":4,"key":"","name":"Coin","components":{"Persist":{}}},
        \\{"id":5,"key":"hero","name":"Ghost","components":{"Persist":{"key":"hero"}}},
        \\{"id":5,"key":"hero","name":"Ghost","components":{"Persist":{"key":"hero"}}}]}
    );
}

test "every row a load applies comes back an active Persist with the row's key, so the next load counts the same keys" {
    // Three rows keyed "hero": the scene's hero is not in the save. One row
    // has no `Persist` and one turns it off, neither of which the engine
    // writes; both were left out of the next save, whose one "hero" row then
    // matched the scene's hero by its unique key.
    const text =
        \\{"zigame_save":1,"entities":[
        \\{"id":5,"key":"hero","name":"Ghost","components":{"Persist":{"key":"hero"}}},
        \\{"id":6,"key":"hero","name":"Ghost","components":{}},
        \\{"id":7,"key":"hero","name":"Ghost","components":{"Persist":{"key":"hero","active":false}}}]}
    ;
    try expectSavedAfterLoadReadsBack(text);
    var loaded = try Fixture.init();
    defer loaded.deinit();
    try loaded.build();
    _ = try save.read(allocator, &loaded.world, &loaded.registry, text);
    for ([_]u32{ 6, 7 }) |entity| {
        const mark = loaded.world.getComponent(entity, components.Persist);
        try expect(mark != null and mark.?.active);
        try expectEqualStrings("hero", mark.?.getKey());
    }
}

test "a marked entity the save does not know about is destroyed" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try fixture.build();
    const text = try save.write(allocator, &fixture.world, &fixture.registry, .{});
    defer allocator.free(text);

    // A monster that turned up after the save.
    const monster = try fixture.world.createNamedEntity("Bat");
    try fixture.world.setComponent(monster, Transform, .{ .position = math.vec3(3, 1, 3) });
    try fixture.world.setComponent(monster, components.Persist, .{});
    const applied = try save.read(allocator, &fixture.world, &fixture.registry, text);
    try expectEqual(@as(u32, 1), applied.removed);
    try expect(!fixture.world.isAlive(monster));
}

test "an entity marked inactive stays out of the save entirely" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try fixture.build();
    const hero = fixture.hero().?;
    fixture.world.getComponentMut(hero, components.Persist).?.active = false;
    const text = try save.write(allocator, &fixture.world, &fixture.registry, .{});
    defer allocator.free(text);
    try expect(std.mem.indexOf(u8, text, "\"hero\"") == null);

    // …so loading leaves it exactly where the player left it.
    try fixture.world.setComponent(hero, Transform, .{ .position = math.vec3(7, 0.5, 0) });
    _ = try save.read(allocator, &fixture.world, &fixture.registry, text);
    try expectEqual(@as(f32, 7), fixture.world.getComponent(hero, Transform).?.position[0]);
}

test "a clip that plays backwards, or has for an hour, comes back from a save playing" {
    for ([_][2]f32{ .{ -12.3, 0 }, .{ 3700.5, 3600 }, .{ 12.5, 12.5 } }) |case| {
        const time, const wanted = case;
        var fixture = try Fixture.init();
        defer fixture.deinit();
        const walker = try fixture.world.createNamedEntity("Walker");
        try fixture.world.setComponent(walker, components.Persist, .{});
        var animator = components.Animator{ .speed = -1, .time = time };
        animator.setClip("Walk");
        try fixture.world.setComponent(walker, components.Animator, animator);
        const text = try save.write(allocator, &fixture.world, &fixture.registry, .{});
        defer allocator.free(text);

        // A script made the walker, so the game that loads the save has none.
        fixture.world.destroyEntity(walker);
        _ = try save.read(allocator, &fixture.world, &fixture.registry, text);
        const back = fixture.world.entitiesWith(components.Animator);
        try expectEqual(@as(usize, 1), back.len);
        const shown = fixture.world.getComponent(back[0], components.Animator).?;
        try expectEqualStrings("Walk", shown.getClip());
        try expectEqual(@as(f32, -1), shown.speed);
        try expectEqual(wanted, shown.time);
    }
}

test "a number past its field's range costs a save nothing else of the component" {
    var pushed: usize = 0;
    var registry = ComponentRegistry.init(allocator);
    defer registry.deinit();
    try components.registerBuiltins(&registry);
    for (registry.allMetas()) |*meta| {
        const ranged = for (meta.fields) |*descriptor| {
            if (descriptor.field_type == .float and descriptor.max < 1e30) break descriptor;
        } else continue;
        var world = World.init(allocator);
        defer world.deinit();
        const thing = try world.createNamedEntity("Thing");
        try world.setComponent(thing, components.Persist, .{});
        const running = try world.ensureComponentByMeta(thing, meta);
        field_access.writeFloat(running, ranged, ranged.max);
        const wanted = try serialization.componentToJson(allocator, meta, running);
        defer allocator.free(wanted);
        field_access.writeFloat(running, ranged, @abs(ranged.max) * 2 + 1);
        const text = try save.write(allocator, &world, &registry, .{});
        defer allocator.free(text);

        world.destroyEntity(thing);
        _ = try save.read(allocator, &world, &registry, text);
        var entities = world.entityIterator();
        const back = world.getComponentByMeta(entities.next().?, meta).?;
        const got = try serialization.componentToJson(allocator, meta, back);
        defer allocator.free(got);
        try expectEqualStrings(wanted, got);
        pushed += 1;
    }
    try expect(pushed > 30);
}

test "a file that is not a save, and one from a newer engine, are named not guessed" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try std.testing.expectError(error.NotASave, save.read(allocator, &fixture.world, &fixture.registry, "{oops"));
    try std.testing.expectError(error.NotASave, save.read(allocator, &fixture.world, &fixture.registry, "{}"));
    try std.testing.expectError(error.NotASave, save.read(allocator, &fixture.world, &fixture.registry, "[]"));
    try std.testing.expectError(
        error.UnsupportedVersion,
        save.read(allocator, &fixture.world, &fixture.registry, "{\"zigame_save\":99}"),
    );
    try std.testing.expectError(error.UnsupportedVersion, save.summarize(allocator, "{\"zigame_save\":99}"));
}

test "a save from before the game had a variable leaves it with the scene's value, and takes it away the way 1.0.0 did" {
    // The table is once an entity's of its own and once a marked entity's,
    // whose row in the save has a copy of the table too.
    for ([_]bool{ false, true }) |marked| {
        for ([_]bool{ true, false }) |keep| {
            var arena: std.heap.ArenaAllocator = .init(allocator);
            defer arena.deinit();
            var fixture = try Fixture.init();
            defer fixture.deinit();
            try fixture.build();
            const rules = save.findVariables(&fixture.world).?;
            if (marked) try fixture.world.setComponent(rules, components.Persist, .{});
            const text = try save.write(allocator, &fixture.world, &fixture.registry, .{});
            defer allocator.free(text);

            const table = components.variables_mod.table(&fixture.world).?;
            const known = table.var_count;
            table.vars[0].number = 99;
            table.declare("stamina").?.number = 50;
            const scene = table.*;
            _ = components.variables_mod.setNumber(&fixture.world, "stamina", 3);
            var losses: sample.Losses = .{ .arena = arena.allocator() };
            _ = try save.readBy(allocator, &fixture.world, &fixture.registry, text, .{ .keep_new_variables = keep, .start = &scene, .lost = &losses });

            // Those the save knows are the save's either way, in its order.
            const after = components.variables_mod.tableConst(&fixture.world).?;
            try expectEqual(known + @intFromBool(keep), after.var_count);
            try expect(after.vars[0].number != 99);
            try expectEqual(if (keep) @as(?f64, 50) else null, components.variables_mod.getNumber(&fixture.world, "stamina"));
            try expectEqual(@intFromBool(!keep), losses.list.items.len);
            if (!keep) try expectEqualStrings("the variable stamina", losses.list.items[0].what);
        }
    }
}

test "a save header names the engine that wrote it unless a caller says otherwise" {
    // src/version.zig is the one place the version is written: a
    // header's default reads it rather than keeping a copy that a release
    // commit would leave behind.
    const header: save.Header = .{};
    try expectEqualStrings(@import("../version.zig").engine, header.engine);
}

test "a save header says the game's own version once the game has one" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try fixture.build();
    const without = try save.write(allocator, &fixture.world, &fixture.registry, .{ .project = "Test" });
    defer allocator.free(without);
    try expect(std.mem.indexOf(u8, without, "\"version\"") == null);

    const with = try save.write(allocator, &fixture.world, &fixture.registry, .{ .project = "Test", .version = "1.2" });
    defer allocator.free(with);
    const summary = try save.summarize(allocator, with);
    defer save.freeSummary(allocator, summary);
    try expectEqualStrings("1.2", summary.game_version);
    // Every other byte is as it was.
    const again = try std.mem.replaceOwned(u8, allocator, with, "  \"version\": \"1.2\",\n", "");
    defer allocator.free(again);
    try expectEqualStrings(without, again);
}

test "a save of today's format and one with a field of a later zigame both load" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try fixture.build();
    const text = try save.write(allocator, &fixture.world, &fixture.registry, .{});
    defer allocator.free(text);
    _ = try save.read(allocator, &fixture.world, &fixture.registry, text);

    // A field a later engine adds is ignored rather than fatal, which is what
    // makes "adding a field" no step of the format at all.
    const with_extra = try std.mem.replaceOwned(u8, allocator, text, "\"zigame_save\": 1,", "\"zigame_save\": 1, \"weather\": \"rain\",");
    defer allocator.free(with_extra);
    _ = try save.read(allocator, &fixture.world, &fixture.registry, with_extra);
}

test "a component this build does not have is skipped, not fatal" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try fixture.build();
    const text = try save.write(allocator, &fixture.world, &fixture.registry, .{});
    defer allocator.free(text);
    const from_the_future = try std.mem.replaceOwned(u8, allocator, text, "\"Persist\":", "\"Weather\": {},\n        \"Persist\":");
    defer allocator.free(from_the_future);
    const applied = try save.read(allocator, &fixture.world, &fixture.registry, from_the_future);
    try expectEqual(@as(u32, 4), applied.restored);
}

test "a slot is a name, not a path" {
    try expect(save.slotIsValid("slot1"));
    try expect(save.slotIsValid("auto-save_2.b"));
    try expect(!save.slotIsValid(""));
    try expect(!save.slotIsValid("../escape"));
    try expect(!save.slotIsValid("a/b"));
    try expect(!save.slotIsValid("a\\b"));
    try expect(!save.slotIsValid(".hidden"));
    try expect(!save.slotIsValid("a b"));
    const long: [save.max_slot_len + 1]u8 = @splat('x');
    try expect(!save.slotIsValid(&long));

    var buffer: [64]u8 = undefined;
    try expectEqualStrings("saves/slot1.json", save.relativePath(&buffer, "slot1"));
    try expectEqualStrings("slot1", save.slotFromFileName("slot1.json").?);
    try expect(save.slotFromFileName("slot1.txt") == null);
    try expect(save.slotFromFileName("../x.json") == null);
}

test "a save with no Variables in the scene is still a save" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const hero = try fixture.world.createNamedEntity("Hero");
    try fixture.world.setComponent(hero, Transform, .{ .position = math.vec3(1, 2, 3) });
    try fixture.world.setComponent(hero, components.Persist, .{});
    const text = try save.write(allocator, &fixture.world, &fixture.registry, .{});
    defer allocator.free(text);
    try expect(std.mem.indexOf(u8, text, "\"variables\": null") != null);
    const applied = try save.read(allocator, &fixture.world, &fixture.registry, text);
    try expectEqual(@as(u32, 1), applied.restored);
}

test "a save holds how far each quest is, in its order, and a scene without quests says nothing of them" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try fixture.build();
    const quests_mod = components.quests_mod;
    const world = &fixture.world;
    const plain = try save.write(allocator, world, &fixture.registry, .{});
    defer allocator.free(plain);
    try expect(std.mem.indexOf(u8, plain, "quests") == null);

    var table: components.Quests = .{};
    for ([_][]const u8{ "harbour", "lamp" }) |name| _ = table.take(name).?;
    table.quests[0].state = .on;
    table.quests[0].setStep(0, quests_mod.step_done);
    table.quests[0].setStep(1, 2);
    table.quests[1].state = .done;
    table.setTracked("harbour");
    const game = components.variables_mod.owner(world).?;
    try world.setComponent(game, components.Quests, table);
    const text = try save.write(allocator, world, &fixture.registry, .{});
    defer allocator.free(text);

    // The next version of the game lists one more, first, that is on from the start,
    // and has no tracker of the engine's. It was played before the load.
    var scene: components.Quests = .{ .tracker = false };
    for ([_][]const u8{ "cellar", "lamp", "harbour" }) |name| _ = scene.take(name).?;
    scene.quests[0].state = .on;
    scene.setTracked("cellar");
    var newer = scene;
    for (newer.quests[0..3]) |*quest| quest.state = .failed;
    // One that a script started, and no scene lists.
    newer.quests[newer.take("errand").?].state = .on;
    try world.setComponent(game, components.Quests, newer);
    _ = try save.readBy(allocator, world, &fixture.registry, text, .{ .start_quests = &scene });
    const loaded = quests_mod.table(world).?;
    try expectEqual(@as(u8, 4), loaded.quest_count);
    try std.testing.expectEqualDeep(table.quests[0], loaded.quests[0]);
    try std.testing.expectEqualDeep(table.quests[1], loaded.quests[1]);
    try expectEqualStrings("cellar", loaded.quests[2].getName());
    try expectEqual(quests_mod.State.on, loaded.quests[2].state);
    try expectEqualStrings("errand", loaded.quests[3].getName());
    try expectEqual(quests_mod.State.off, loaded.quests[3].state);
    try expectEqualStrings("harbour", loaded.getTracked());
    try expect(!loaded.tracker);

    // A scene without any gets them on an entity of their own, and writes the same.
    _ = world.removeComponent(game, components.Quests);
    _ = try save.read(allocator, world, &fixture.registry, text);
    try expectEqualStrings("Quests", world.getName(quests_mod.owner(world).?).?);
    const again = try save.write(allocator, world, &fixture.registry, .{});
    defer allocator.free(again);
    try expectEqualStrings(text, again);

    // A save from before the game had quests: they are as a new game has them.
    _ = try save.readBy(allocator, world, &fixture.registry, plain, .{ .start_quests = &scene });
    const begun = quests_mod.table(world).?;
    try expectEqual(@as(u8, 3), begun.quest_count);
    for (scene.all(), begun.all()) |*wanted, *quest| try std.testing.expectEqualDeep(wanted.*, quest.*);
    try expectEqualStrings("cellar", begun.getTracked());

    for ([_][]const u8{ "3", "[]", "{\"quests\": [{\"state\": \"lost\"}]}" }) |wrong| {
        const broken = try std.fmt.allocPrint(allocator, "{{\"zigame_save\": 1, \"quests\": {s}}}", .{wrong});
        defer allocator.free(broken);
        try std.testing.expectError(error.Malformed, save.read(allocator, world, &fixture.registry, broken));
    }
}

test "a save naming an entity past the scene format's id bound is refused, not re-created" {
    // A save re-creates the entities it names, so the fuzz harness's 16 GiB
    // scene (docs/TESTING.md -> "Fuzzing") was a 16 GiB save too.
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try fixture.build();
    const text = "{\"zigame_save\":1,\"entities\":[{\"id\":2000000,\"components\":{\"Persist\":{}}}]}";
    try std.testing.expectError(error.Malformed, save.read(allocator, &fixture.world, &fixture.registry, text));
    try std.testing.expect(!fixture.world.isAlive(2_000_000));
}

test "a save version or a playtime past what the reader's integers hold is refused or read, never a crash" {
    // `@intCast` of `"zigame_save": 5000000000` into a u32 panicked (found by
    // the fuzz harness, docs/TESTING.md -> "Fuzzing"): past u32 is "newer".
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try fixture.build();
    try std.testing.expectError(error.UnsupportedVersion, save.read(allocator, &fixture.world, &fixture.registry, "{\"zigame_save\":5000000000}"));
    try std.testing.expectError(error.UnsupportedVersion, save.summarize(allocator, "{\"zigame_save\":5000000000}"));
    // std.json reads a number past i64 as a `number_string`, and writes a
    // large float as exactly such a number: the playtime must read back.
    const summary = try save.summarize(allocator, "{\"zigame_save\":1,\"playtime\":9223372036854775807}");
    defer save.freeSummary(allocator, summary);
    try std.testing.expectEqual(@as(f64, 9.223372036854775807e18), summary.playtime);
    const applied = try save.read(allocator, &fixture.world, &fixture.registry, "{\"zigame_save\":1,\"playtime\":1e999}");
    try std.testing.expectEqual(@as(f64, 0), applied.playtime);
}
