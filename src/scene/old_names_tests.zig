//! Tests for old_names.zig, and for the scene reader's half of a rename.
const std = @import("std");
const old_names = @import("old_names.zig");
const serialization = @import("serialization.zig");
const prefab = @import("prefab.zig");
const instance_merge = @import("../history/instance_merge.zig");
const component_registry = @import("../ecs/component_registry.zig");
const world_mod = @import("../ecs/world.zig");
const components = @import("../components/mod.zig");
const fixture = @import("../ecs/renamed_fixture.zig");

const testing = std.testing;
const World = world_mod.World;
const ComponentRegistry = component_registry.ComponentRegistry;

/// A scene as a version before the renames wrote it, with spacing of its own.
const old_scene =
    \\{
    \\  "zigame_scene": 1,
    \\  "entities": [
    \\    { "id": 0, "name": "Hand", "parent": null,
    \\      "components": {
    \\        "Clasp": { "range": 2.50, "shape": "cube",  "note": "Clasp range cube",
    \\          "shows": "Clasp.range, Hand/Clasp, Clasp.shape",
    \\          "digits": [ {"width": 1}, {"width":2, "shape": "cube"} ],
    \\          "reactions": [
    \\            { "target": "Hand/Clasp.shape", "value": "cube", "do": "set_field", "on": "timer" },
    \\            { "do": "disable", "target": "Clasp" },
    \\            { "do": "destroy", "target": "Clasp" }
    \\          ] }
    \\      } }
    \\  ]
    \\}
    \\
;

const new_scene =
    \\{
    \\  "zigame_scene": 1,
    \\  "entities": [
    \\    { "id": 0, "name": "Hand", "parent": null,
    \\      "components": {
    \\        "Grip": { "reach": 2.50, "shape": "box",  "note": "Clasp range cube",
    \\          "shows": "Grip.reach, Hand/Grip, Grip.shape",
    \\          "fingers": [ {"size": 1}, {"size":2, "shape": "box"} ],
    \\          "reactions": [
    \\            { "target": "Hand/Grip.shape", "value": "box", "do": "set_field", "on": "timer" },
    \\            { "do": "disable", "target": "Grip" },
    \\            { "do": "destroy", "target": "Clasp" }
    \\          ] }
    \\      } }
    \\  ]
    \\}
    \\
;

const Bench = struct {
    arena: std.heap.ArenaAllocator,
    registry: ComponentRegistry,

    fn init(self: *Bench) !void {
        self.arena = .init(testing.allocator);
        self.registry = .init(testing.allocator);
        errdefer self.deinit();
        try components.registerBuiltins(&self.registry);
        try fixture.register(&self.registry);
    }

    fn deinit(self: *Bench) void {
        self.registry.deinit();
        self.arena.deinit();
    }

    /// `text` loaded and written back by this engine.
    fn saved(self: *Bench, text: []const u8) ![]const u8 {
        var world = World.init(testing.allocator);
        defer world.deinit();
        var diag: serialization.Diag = .{};
        serialization.worldFromJsonDiag(testing.allocator, &world, &self.registry, text, &diag) catch |err| {
            std.debug.print("{s}\n", .{diag.message()});
            return err;
        };
        return serialization.worldToJson(self.arena.allocator(), &world, &self.registry);
    }
};

test "old_names: a scene that says old names loads as the scene that says the new ones, and is written in the new ones" {
    var bench: Bench = undefined;
    try bench.init();
    defer bench.deinit();
    const from_old = try bench.saved(old_scene);
    // The strings are the file's own text: a loaded scene keeps them, and
    // only the rewrite below changes them.
    try testing.expect(std.mem.indexOf(u8, from_old, "\"Grip\": {") != null);
    try testing.expect(std.mem.indexOf(u8, from_old, "\"reach\": 2.5") != null);
    try testing.expect(std.mem.indexOf(u8, from_old, "\"range\"") == null);
    try testing.expect(std.mem.indexOf(u8, from_old, "\"digits\"") == null);
    const rewritten = try old_names.current(bench.arena.allocator(), &bench.registry, .entities, old_scene);
    try testing.expectEqualStrings(try bench.saved(new_scene), try bench.saved(rewritten));
}

test "old_names: a rewrite changes the names and no other byte" {
    var bench: Bench = undefined;
    try bench.init();
    defer bench.deinit();
    const arena = bench.arena.allocator();
    const found = try old_names.find(arena, &bench.registry, .entities, old_scene);
    try testing.expectEqualStrings(new_scene, try old_names.rewrite(arena, old_scene, found));
    // Each says its line, for `check`.
    try testing.expectEqual(@as(usize, 6), found[0].line);
    var buffer: [120]u8 = undefined;
    try testing.expectEqualStrings("the component Clasp is called Grip since zigame 1.2.0", try std.fmt.bufPrint(&buffer, "{f}", .{found[0].use}));
    try testing.expectEqual(@as(usize, 10), found[found.len - 3].line);
    try testing.expectEqual(@as(usize, 11), found[found.len - 1].line);
}

test "old_names: a text that outgrows its field in today's names stays as it is, and says why" {
    var bench: Bench = undefined;
    try bench.init();
    defer bench.deinit();
    try bench.registry.register(fixture.fastening);
    const arena = bench.arena.allocator();
    // The field holds 31 bytes: the first text has just those in today's names.
    const text =
        \\{ "zigame_scene": 1, "entities": [
        \\  { "id": 0, "components": { "Pin": { "shows": "Pin.shows,Pin.shows" } } },
        \\  { "id": 1, "components": { "Pin": { "shows": "Pin.shows, Pin.shows" } } }
        \\] }
    ;
    _ = try bench.saved(text);
    const found = try old_names.find(arena, &bench.registry, .entities, text);
    const rewritten = try old_names.rewrite(arena, text, found);
    try testing.expectEqualStrings(
        \\{ "zigame_scene": 1, "entities": [
        \\  { "id": 0, "components": { "Fastening": { "shows": "Fastening.shows,Fastening.shows" } } },
        \\  { "id": 1, "components": { "Fastening": { "shows": "Pin.shows, Pin.shows" } } }
        \\] }
    , rewritten);
    _ = try bench.saved(rewritten);
    for (found, 0..) |one, index| {
        try testing.expectEqualStrings(if (index < found.len - 2) "" else old_names.left_outgrown, one.left);
    }
}

test "old_names: a text longer than its field holds is passed over, as no reader takes it" {
    var bench: Bench = undefined;
    try bench.init();
    defer bench.deinit();
    const arena = bench.arena.allocator();
    // The field holds 63 bytes. This is 64, and would be 59 in today's names.
    const text =
        \\{"components": {"Grip": {"shows": "Clasp.range, Clasp.range, Clasp.range, Clasp.range,  Clasp.shape"}}}
    ;
    try testing.expectEqual(@as(usize, 0), (try old_names.find(arena, &bench.registry, .entities, text)).len);
}

test "old_names: a text with nothing old in it comes back as itself, and so does one that is not JSON" {
    var bench: Bench = undefined;
    try bench.init();
    defer bench.deinit();
    const arena = bench.arena.allocator();
    try testing.expectEqual(@as([*]const u8, new_scene.ptr), (try old_names.current(arena, &bench.registry, .entities, new_scene)).ptr);
    for ([_][]const u8{ "", "{", "[1, 2", "{\"components\": {\"Clasp\": {\"range\": }}}", "Clasp", "{\"components\": {\"Clasp\"}}" }) |broken| {
        try testing.expectEqual(@as([*]const u8, broken.ptr), (try old_names.current(arena, &bench.registry, .entities, broken)).ptr);
    }
    // A stranger's file may nest as deep as it likes.
    const open: [5000]u8 = @splat('[');
    const close: [5000]u8 = @splat(']');
    const deep = open ++ close;
    try testing.expectEqual(@as([*]const u8, &deep), (try old_names.current(arena, &bench.registry, .entities, &deep)).ptr);
}

test "old_names: a file that says both names means the new one, wherever it stands" {
    var bench: Bench = undefined;
    try bench.init();
    defer bench.deinit();
    const arena = bench.arena.allocator();
    const head = "{\"zigame_scene\": 1, \"entities\": [{\"id\": 0, \"components\": ";
    const Case = struct { before: []const u8, after: []const u8 };
    for ([_]Case{
        .{ .before = "{\"Grip\": {\"reach\": 3, \"range\": 9}}", .after = "{\"Grip\": {\"reach\": 3}}" },
        .{ .before = "{\"Grip\": {\"range\": 9, \"reach\": 3}}", .after = "{\"Grip\": {\"reach\": 3}}" },
        .{ .before = "{\"Grip\": {\"distance\": 8, \"range\": 9, \"reach\": 3}}", .after = "{\"Grip\": {\"reach\": 3}}" },
        .{ .before = "{\"Grip\": {\"reach\": 3, \"distance\": 8, \"range\": 9}}", .after = "{\"Grip\": {\"reach\": 3}}" },
        .{ .before = "{\"Grip\": {\"distance\": 8, \"reach\": 3, \"range\": 9}}", .after = "{\"Grip\": {\"reach\": 3}}" },
        // Two old names and not the new one: the newer of them.
        .{ .before = "{\"Grip\": {\"distance\": 8, \"range\": 9}}", .after = "{\"Grip\": {\"reach\": 9}}" },
        .{ .before = "{\"Grip\": {\"range\": 9, \"note\": \"a\", \"distance\": 8, \"shape\": \"cube\"}}", .after = "{\"Grip\": {\"reach\": 9, \"note\": \"a\", \"shape\": \"box\"}}" },
        .{ .before = "{\"Clasp\": {\"range\": 9, \"note\": \"a\"}, \"Hook\": {\"shape\": \"cube\"}}", .after = "{\"Grip\": {\"reach\": 9, \"note\": \"a\"}}" },
        .{ .before = "{\"Hook\": {\"range\": 9}, \"Clasp\": {\"distance\": 8}}", .after = "{\"Grip\": {\"reach\": 8}}" },
        // The whole component, with what was renamed inside it.
        .{ .before = "{\"Clasp\": {\"range\": 9, \"digits\": [{\"width\": 1}]}, \"Grip\": {\"reach\": 3}}", .after = "{\"Grip\": {\"reach\": 3}}" },
        .{ .before = "{\"Grip\": {\"reach\": 3}, \"Clasp\": {\"range\": 9}}", .after = "{\"Grip\": {\"reach\": 3}}" },
    }) |case| {
        const before = try std.mem.concat(arena, u8, &.{ head, case.before, "}]}" });
        const after = try std.mem.concat(arena, u8, &.{ head, case.after, "}]}" });
        try testing.expectEqualStrings(after, try old_names.current(arena, &bench.registry, .entities, before));
        try testing.expectEqualStrings(try bench.saved(after), try bench.saved(before));
    }
}

test "old_names: a material or a machine file holds one component's fields" {
    var bench: Bench = undefined;
    try bench.init();
    defer bench.deinit();
    const arena = bench.arena.allocator();
    const meta = bench.registry.getMetaByName("Grip").?;
    try testing.expectEqualStrings(
        "{ \"reach\": 4, \"fingers\": [ { \"size\": 1 } ], \"components\": { \"Clasp\": 1 } }",
        try old_names.current(arena, &bench.registry, .{ .component = meta }, "{ \"range\": 4, \"digits\": [ { \"width\": 1 } ], \"components\": { \"Clasp\": 1 } }"),
    );
}

const Prefabs = struct {
    text: []const u8,

    fn read(ctx: *anyopaque, allocator: std.mem.Allocator, path: []const u8) anyerror![]u8 {
        const self: *const Prefabs = @ptrCast(@alignCast(ctx));
        if (!std.mem.eql(u8, path, "prefabs/hand.json")) return error.PrefabNotFound;
        return allocator.dupe(u8, self.text);
    }
};

test "old_names: a prefab in the old names takes an override in the new ones, and the other way round" {
    var bench: Bench = undefined;
    try bench.init();
    defer bench.deinit();
    const arena = bench.arena.allocator();
    const old_prefab = "{\"zigame_scene\": 1, \"entities\": [{\"id\": 0, \"name\": \"Hand\", \"parent\": null, \"components\": {\"Transform\": {}}}, {\"id\": 1, \"name\": \"Palm\", \"parent\": 0, \"components\": {\"Clasp\": {\"range\": 2, \"shape\": \"cube\"}}}]}";
    const old_instance = "{\"zigame_scene\": 1, \"entities\": [{\"id\": 5, \"parent\": null, \"prefab\": {\"source\": \"prefabs/hand.json\", \"ids\": {\"1\": 6}, \"overrides\": {\"1\": {\"components\": {\"Clasp\": {\"range\": 7}}}}}}]}";
    const new_instance = try old_names.current(arena, &bench.registry, .entities, old_instance);
    try testing.expect(std.mem.indexOf(u8, new_instance, "{\"components\": {\"Grip\": {\"reach\": 7}}}") != null);
    const new_prefab = try old_names.current(arena, &bench.registry, .entities, old_prefab);

    for ([_][2][]const u8{ .{ old_prefab, new_instance }, .{ new_prefab, old_instance }, .{ old_prefab, old_instance } }) |pair| {
        var source: Prefabs = .{ .text = pair[0] };
        var library = prefab.Library.init(testing.allocator, &bench.registry, .{ .ctx = &source, .read = Prefabs.read });
        defer library.deinit();
        var world = World.init(testing.allocator);
        defer world.deinit();
        var diag: serialization.Diag = .{};
        prefab.loadText(&library, &world, pair[1], &diag, null) catch |err| {
            std.debug.print("{s}\n", .{diag.message()});
            return err;
        };
        const palm = world.getComponent(6, fixture.Grip) orelse return error.TheOverrideIsLost;
        try testing.expectEqual(@as(f32, 7), palm.reach);
        try testing.expectEqual(fixture.Shape.box, palm.shape);
    }
}

test "old_names: a merge of a copy that says old names with one that says the new ones is no conflict" {
    var bench: Bench = undefined;
    try bench.init();
    defer bench.deinit();
    const arena = bench.arena.allocator();
    // An instance, so the merge works on the text (`instance_merge`).
    const base = "{\"zigame_scene\": 1, \"entities\": [{\"id\": 5, \"parent\": null, \"prefab\": \"prefabs/hand.json\", \"components\": {\"Clasp\": {\"range\": 7, \"shape\": \"cube\"}}}]}";
    const lane = "{\"zigame_scene\": 1, \"entities\": [{\"id\": 5, \"parent\": null, \"prefab\": \"prefabs/hand.json\", \"components\": {\"Clasp\": {\"range\": 8, \"shape\": \"cube\"}}}]}";
    const main = "{\"zigame_scene\": 1, \"entities\": [{\"id\": 5, \"parent\": null, \"prefab\": \"prefabs/hand.json\", \"components\": {\"Grip\": {\"reach\": 7, \"shape\": \"ball\"}}}]}";
    const result = try instance_merge.merge(arena, &bench.registry, base, lane, main, .{ .path = "scenes/main.json" });
    try testing.expectEqual(@as(usize, 0), result.conflicts.len);
    const text = result.text orelse return error.NothingMerged;
    try testing.expect(std.mem.indexOf(u8, text, "\"Clasp\"") == null);
    try testing.expect(std.mem.indexOf(u8, text, "\"reach\": 8") != null);
    try testing.expect(std.mem.indexOf(u8, text, "\"shape\": \"ball\"") != null);
}
