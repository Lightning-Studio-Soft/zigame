//! Tests for `scene_diff.zig` that need no git: two scene texts in, the diff
//! out. (The git-backed `compare` is in `history_tests.zig`.)
const std = @import("std");
const scene_diff = @import("scene_diff.zig");
const registry_mod = @import("../ecs/component_registry.zig");
const components = @import("../components/mod.zig");

const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

/// Diff two scene texts with the built-in registry, into an arena the test
/// frees in one go (what `History.compare` hands it).
const Run = struct {
    arena: std.heap.ArenaAllocator,
    registry: registry_mod.ComponentRegistry,

    fn init() !Run {
        var registry = registry_mod.ComponentRegistry.init(std.testing.allocator);
        errdefer registry.deinit();
        try components.registerBuiltins(&registry);
        return .{ .arena = std.heap.ArenaAllocator.init(std.testing.allocator), .registry = registry };
    }

    fn deinit(self: *Run) void {
        self.registry.deinit();
        self.arena.deinit();
    }

    fn diff(self: *Run, a: []const u8, b: []const u8) !scene_diff.SceneDiff {
        return scene_diff.diffScenes(self.arena.allocator(), &self.registry, "scenes/main.json", a, b);
    }
};

/// The one `order` change of the one changed entity — or a failure saying
/// what was there instead.
fn onlyOrderChange(diff: scene_diff.SceneDiff) !struct { name: []const u8, old: []const u8, new: []const u8 } {
    try expectEqual(@as(usize, 0), diff.added.len);
    try expectEqual(@as(usize, 0), diff.removed.len);
    try expectEqual(@as(usize, 1), diff.changed.len);
    const change = diff.changed[0];
    try expectEqual(@as(usize, 1), change.fields.len);
    const field = change.fields[0];
    try expectEqualStrings("", field.component);
    try expectEqualStrings("order", field.field);
    return .{ .name = change.name, .old = field.old.?, .new = field.new.? };
}

/// A pile of three crates and two loose roots; `lists` goes into the text as
/// is, so a test can add a `"roots"` key and swap the pile's entry.
fn pileScene(comptime roots: []const u8, comptime pile_children: []const u8) []const u8 {
    return "{\"zigame_scene\": 1, " ++ roots ++ "\"entities\": [" ++
        "{\"id\": 0, \"name\": \"Ground\"}," ++
        "{\"id\": 1, \"name\": \"Pile\"" ++ pile_children ++ "}," ++
        "{\"id\": 2, \"name\": \"Crate_1\", \"parent\": 1}," ++
        "{\"id\": 3, \"name\": \"Crate_2\", \"parent\": 1}," ++
        "{\"id\": 4, \"name\": \"Crate_3\", \"parent\": 1}," ++
        "{\"id\": 5, \"name\": \"Sun\"}" ++
        "]}";
}

test "a pure reorder of a parent's children is a change: the child that moved, and where" {
    var run = try Run.init();
    defer run.deinit();
    // Crate_3 dragged to the top of the pile: nothing else about the scene.
    const diff = try run.diff(pileScene("", ""), pileScene("", ", \"children\": [4, 2, 3]"));
    const moved = try onlyOrderChange(diff);
    try expectEqualStrings("Crate_3", moved.name);
    // Positions among its siblings, 1 = first: third, now first.
    try expectEqualStrings("3", moved.old);
    try expectEqualStrings("1", moved.new);
}

test "a reorder of the scene roots is a change too" {
    var run = try Run.init();
    defer run.deinit();
    // Roots are Ground, Pile, Sun by id; Sun dragged to the top.
    const diff = try run.diff(pileScene("", ""), pileScene("\"roots\": [5, 0, 1], ", ""));
    const moved = try onlyOrderChange(diff);
    try expectEqualStrings("Sun", moved.name);
    try expectEqualStrings("3", moved.old);
    try expectEqualStrings("1", moved.new);
}

test "an entity added or removed shifts no one's order" {
    var run = try Run.init();
    defer run.deinit();
    // Crate_2 deleted: Crate_3 is second now, but it did not MOVE — the
    // removal already says what happened.
    const without =
        \\{"zigame_scene": 1, "entities": [
        \\  {"id": 0, "name": "Ground"}, {"id": 1, "name": "Pile"},
        \\  {"id": 2, "name": "Crate_1", "parent": 1}, {"id": 4, "name": "Crate_3", "parent": 1},
        \\  {"id": 5, "name": "Sun"}]}
    ;
    const diff = try run.diff(pileScene("", ""), without);
    try expectEqual(@as(usize, 1), diff.removed.len);
    try expectEqual(@as(usize, 0), diff.changed.len);
    // And the other way round: an addition at the top of the pile.
    const with_new =
        \\{"zigame_scene": 1, "entities": [
        \\  {"id": 0, "name": "Ground"}, {"id": 1, "name": "Pile", "children": [6, 2, 3, 4]},
        \\  {"id": 2, "name": "Crate_1", "parent": 1}, {"id": 3, "name": "Crate_2", "parent": 1},
        \\  {"id": 4, "name": "Crate_3", "parent": 1}, {"id": 5, "name": "Sun"},
        \\  {"id": 6, "name": "Crate_0", "parent": 1}]}
    ;
    const added = try run.diff(pileScene("", ""), with_new);
    try expectEqual(@as(usize, 1), added.added.len);
    try expectEqual(@as(usize, 0), added.changed.len);
}

test "a reparent is a parent change, not an order change as well" {
    var run = try Run.init();
    defer run.deinit();
    // Crate_1 out of the pile, onto Sun.
    const moved =
        \\{"zigame_scene": 1, "entities": [
        \\  {"id": 0, "name": "Ground"}, {"id": 1, "name": "Pile"},
        \\  {"id": 2, "name": "Crate_1", "parent": 5}, {"id": 3, "name": "Crate_2", "parent": 1},
        \\  {"id": 4, "name": "Crate_3", "parent": 1}, {"id": 5, "name": "Sun"}]}
    ;
    const diff = try run.diff(pileScene("", ""), moved);
    try expectEqual(@as(usize, 1), diff.changed.len);
    try expectEqualStrings("Crate_1", diff.changed[0].name);
    try expectEqual(@as(usize, 1), diff.changed[0].fields.len);
    try expectEqualStrings("parent", diff.changed[0].fields[0].field);
}

test "one row dragged past several is one change, not one per sibling it passed" {
    var run = try Run.init();
    defer run.deinit();
    // Crate_1 from the top to the bottom: Crate_2 and Crate_3 each moved up
    // one place, but only Crate_1 was moved.
    const diff = try run.diff(pileScene("", ""), pileScene("", ", \"children\": [3, 4, 2]"));
    const moved = try onlyOrderChange(diff);
    try expectEqualStrings("Crate_1", moved.name);
    try expectEqualStrings("1", moved.old);
    try expectEqualStrings("3", moved.new);
}
