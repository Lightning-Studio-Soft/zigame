//! `instance_merge` through `scene_merge.merge`, on scenes with prefab
//! instances written here: two sides' additions both kept with ids of their
//! own, the members' ids and the references following, fields and overrides
//! merged one by one, conflicts and choices, and what goes back to text.
const std = @import("std");
const scene_merge = @import("scene_merge.zig");
const components = @import("../components/mod.zig");
const registry_mod = @import("../ecs/component_registry.zig");

const testing = std.testing;
const expect = testing.expect;
const expectEqual = testing.expectEqual;
const expectEqualStrings = testing.expectEqualStrings;
const Value = std.json.Value;

const path = "scenes/main.json";

const Fixture = struct {
    arena_state: std.heap.ArenaAllocator,
    registry: registry_mod.ComponentRegistry,

    fn init(self: *Fixture) !void {
        self.arena_state = .init(testing.allocator);
        self.registry = .init(testing.allocator);
        try components.registerBuiltins(&self.registry);
    }
    fn deinit(self: *Fixture) void {
        self.registry.deinit();
        self.arena_state.deinit();
    }
    fn merge(self: *Fixture, base: ?[]const u8, lane: []const u8, main: []const u8, choices: scene_merge.Choices) !scene_merge.Result {
        return scene_merge.merge(self.arena_state.allocator(), &self.registry, base, lane, main, .{ .path = path, .choices = choices });
    }
    /// A scene of the two lanterns everybody starts with and `more` entries.
    fn scene(self: *Fixture, comptime first: []const u8, more: []const u8) ![]const u8 {
        return std.fmt.allocPrint(self.arena_state.allocator(), "{{\"zigame_scene\":1,\"entities\":[{s},{s}{s}]}}", .{ first, lantern_two, more });
    }
    fn read(self: *Fixture, text: []const u8) !Value {
        return std.json.parseFromSliceLeaky(Value, self.arena_state.allocator(), text, .{});
    }
};

const lantern_one = "{\"id\":1,\"name\":\"Lantern 1\",\"parent\":null,\"prefab\":{\"source\":\"prefabs/lantern.json\",\"ids\":{\"1\":2,\"4\":3}},\"components\":{\"Transform\":{\"position\":[3,0,3.5]}}}";
const lantern_two = "{\"id\":4,\"name\":\"Lantern 2\",\"parent\":null,\"prefab\":{\"source\":\"prefabs/lantern.json\",\"ids\":{\"1\":5,\"4\":6}},\"components\":{\"Transform\":{\"position\":[9,0,6]}}}";

fn entryNamed(document: Value, name: []const u8) !std.json.ObjectMap {
    for (document.object.get("entities").?.array.items) |item| {
        if (std.mem.eql(u8, item.object.get("name").?.string, name)) return item.object;
    }
    return error.NoSuchEntry;
}

/// Every id, the entries' and the members', is one entity's.
fn expectIdsUnique(document: Value) !void {
    var seen = std.AutoHashMap(i64, void).init(testing.allocator);
    defer seen.deinit();
    for (document.object.get("entities").?.array.items) |item| {
        try expect(!(try seen.getOrPut(item.object.get("id").?.integer)).found_existing);
        const prefab = item.object.get("prefab") orelse continue;
        if (prefab != .object) continue;
        for (prefab.object.get("ids").?.object.values()) |id| {
            if (id == .integer) try expect(!(try seen.getOrPut(id.integer)).found_existing);
        }
    }
}

test "instance merge: what two sides each added to a scene with prefabs is all kept, each with ids of its own" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const base = try f.scene(lantern_one, "");
    // Both took 7 and up: the lane for a moth with a light of its own under
    // it that follows the moth, the main copy for a third lantern.
    const lane = try f.scene(lantern_one,
        \\,{"id":7,"name":"Moth","parent":null,"prefab":{"source":"prefabs/moth.json","ids":{"1":8}},"components":{}},
        \\{"id":9,"name":"Moth glow","parent":7,"components":{"FollowCamera":{"target":8}}}
    );
    const main = try f.scene(lantern_one,
        \\,{"id":7,"name":"Lantern 3","parent":null,"prefab":{"source":"prefabs/lantern.json","ids":{"1":8,"4":9}},"components":{}}
    );
    const result = try f.merge(base, lane, main, .{});
    errdefer std.debug.print("{s}\n{s}\n", .{ result.fallback orelse "", result.text orelse "no text" });
    try expect(result.fallback == null);
    try expectEqual(@as(usize, 0), result.conflicts.len);
    try expectEqual(@as(u32, 2), result.added);
    const merged = try f.read(result.text.?);
    try expectIdsUnique(merged);
    try expectEqual(@as(usize, 5), merged.object.get("entities").?.array.items.len);

    // The main copy's lantern as it was, the lane's two renumbered, with what
    // names them following.
    try expectEqual(@as(i64, 7), (try entryNamed(merged, "Lantern 3")).get("id").?.integer);
    const moth = try entryNamed(merged, "Moth");
    const glow = try entryNamed(merged, "Moth glow");
    try expectEqual(@as(i64, 10), moth.get("id").?.integer);
    try expectEqual(moth.get("id").?.integer, glow.get("parent").?.integer);
    const member = moth.get("prefab").?.object.get("ids").?.object.get("1").?.integer;
    try expectEqual(member, glow.get("components").?.object.get("FollowCamera").?.object.get("target").?.integer);
    try expectEqual(@as(usize, 2), result.renumbered.len);
    try expectEqual(@as(u32, 7), result.renumbered[0].from);
}

test "instance merge: one instance's fields and overrides merge one by one; a field both changed is a conflict a choice decides" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const base = try f.scene(lantern_one, "");
    const lane = try f.scene(
        \\{"id":1,"name":"Lantern 1","parent":null,"prefab":{"source":"prefabs/lantern.json","ids":{"1":2,"4":3},"overrides":{"4":{"components":{"Light":{"range":12}}}}},"components":{"Transform":{"position":[1,0,1]}}}
    , "");
    const main = try f.scene(
        \\{"id":1,"name":"Gate lantern","parent":null,"prefab":{"source":"prefabs/lantern.json","ids":{"1":2,"4":3},"overrides":{"4":{"components":{"Light":{"intensity":5}}}}},"components":{"Transform":{"position":[2,0,2]}}}
    , "");
    const open = try f.merge(base, lane, main, .{});
    try expect(open.fallback == null);
    try expect(open.text == null);
    try expectEqual(@as(usize, 1), open.conflicts.len);
    try expectEqualStrings("scenes/main.json#1.Transform.position", open.conflicts[0].item);

    for ([_]scene_merge.Side{ .lane, .main }, [_]i64{ 1, 2 }) |side, x| {
        const result = try f.merge(base, lane, main, .{ .items = &.{.{ .item = "scenes/main.json#1.Transform.position", .take = side }} });
        const entry = try entryNamed(try f.read(result.text.?), "Gate lantern");
        try expectEqual(x, entry.get("components").?.object.get("Transform").?.object.get("position").?.array.items[0].integer);
        const light = entry.get("prefab").?.object.get("overrides").?.object.get("4").?.object.get("components").?.object.get("Light").?.object;
        try expectEqual(@as(i64, 12), light.get("range").?.integer);
        try expectEqual(@as(i64, 5), light.get("intensity").?.integer);
    }
}

test "instance merge: a member both sides gave an id to is one entity, and what the lane removed goes unless the main copy changed it" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const base = try f.scene(lantern_one, "");
    // The lantern's prefab grew a member (7) on both sides.
    const lane = try f.scene(
        \\{"id":1,"name":"Lantern 1","parent":null,"prefab":{"source":"prefabs/lantern.json","ids":{"1":2,"4":3,"7":10}},"components":{"Transform":{"position":[3,0,3.5]}}}
    , ",{\"id\":11,\"name\":\"Bloom\",\"parent\":10,\"components\":{}}");
    const main = try f.scene(
        \\{"id":1,"name":"Lantern 1","parent":null,"prefab":{"source":"prefabs/lantern.json","ids":{"1":2,"4":3,"7":8}},"components":{"Transform":{"position":[3,0,3.5]}}}
    , "");
    const grown = try f.merge(base, lane, main, .{});
    errdefer std.debug.print("{s}\n{s}\n", .{ grown.fallback orelse "", grown.text orelse "no text" });
    const merged = try f.read(grown.text.?);
    try expectIdsUnique(merged);
    try expectEqual(@as(i64, 8), (try entryNamed(merged, "Bloom")).get("parent").?.integer);

    const without = "{\"zigame_scene\":1,\"entities\":[" ++ lantern_one ++ "]}";
    const gone = try f.merge(base, without, base, .{});
    try expectEqual(@as(u32, 1), gone.removed);
    try testing.expectError(error.NoSuchEntry, entryNamed(try f.read(gone.text.?), "Lantern 2"));
    const moved = "{\"zigame_scene\":1,\"entities\":[" ++ lantern_one ++ ",{\"id\":4,\"name\":\"Lantern 2\",\"parent\":null,\"prefab\":{\"source\":\"prefabs/lantern.json\",\"ids\":{\"1\":5,\"4\":6}},\"components\":{\"Transform\":{\"position\":[0,0,0]}}}]}";
    const clash = try f.merge(base, without, moved, .{});
    try expectEqual(@as(usize, 1), clash.open());
    try expectEqualStrings("scenes/main.json#4", clash.conflicts[0].item);
}

test "instance merge: an untouched scene with prefabs comes out as the engine wrote it, numbers as they were spelled" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const written =
        \\{
        \\  "zigame_scene": 1,
        \\  "entities": [
        \\    {
        \\      "id": 1,
        \\      "name": "Lantern 1",
        \\      "parent": null,
        \\      "prefab": {
        \\        "source": "prefabs/lantern.json",
        \\        "ids": {"1": 2, "4": null}
        \\      },
        \\      "components": {
        \\        "Transform": {
        \\          "position": [3, 0, 3.50]
        \\        }
        \\      }
        \\    },
        \\    {
        \\      "id": 4,
        \\      "name": "Crate",
        \\      "parent": null,
        \\      "prefab": "prefabs/crate.json",
        \\      "components": {}
        \\    }
        \\  ]
        \\}
        \\
    ;
    const result = try f.merge(written, written, written, .{});
    try expectEqualStrings(written, result.text.?);
    try expectEqual(@as(usize, 0), result.entities.len);
}

test "instance merge: a scene nested without end does not read as one" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const levels = 5_000;
    const arena = fixture.arena_state.allocator();
    const deep = try arena.alloc(u8, 2 * levels);
    @memset(deep[0..levels], '[');
    @memset(deep[levels..], ']');
    const base = try fixture.scene(lantern_one, "");
    const lane = try fixture.scene(lantern_one, try std.fmt.allocPrint(arena, ",{{\"id\":9,\"name\":\"Deep\",\"parent\":null,\"components\":{{\"Transform\":{{\"position\":{s}}}}}}}", .{deep}));
    const result = try fixture.merge(base, lane, base, .{});
    try expectEqualStrings("the lane's file does not read as a scene", result.fallback orelse "");
}
