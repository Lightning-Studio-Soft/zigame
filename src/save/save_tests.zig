//! The save format: what goes in, what comes back, and what a broken or a
//! future file does.
const std = @import("std");
const save = @import("save.zig");
const components = @import("../components/mod.zig");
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

test "a save header names the engine that wrote it unless a caller says otherwise" {
    // src/version.zig is the one place the version is written: a
    // header's default reads it rather than keeping a copy that a release
    // commit would leave behind.
    const header: save.Header = .{};
    try expectEqualStrings(@import("../version.zig").engine, header.engine);
}

test "the migration hook is where a version-1 file will be brought forward" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try fixture.build();
    // Version 1 is the first, so `migrate` has nothing to do — but it IS the
    // seam, and a document at the current version must pass through it clean.
    const text = try save.write(allocator, &fixture.world, &fixture.registry, .{});
    defer allocator.free(text);
    _ = try save.read(allocator, &fixture.world, &fixture.registry, text);

    // A field a later engine adds is ignored rather than fatal, which is what
    // makes "adding a field" not a migration at all.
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
