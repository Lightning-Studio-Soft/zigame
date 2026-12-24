//! `zigame check` on navigation, through the real `validateProject`: what is
//! wrong is named with the entity and what to do, and a good scene raises
//! nothing.
const std = @import("std");
const project_mod = @import("project.zig");
const validate = @import("validate.zig");
const registry_mod = @import("../ecs/component_registry.zig");
const components = @import("../components/mod.zig");

const Project = project_mod.Project;
const testing = std.testing;
const allocator = std.testing.allocator;

/// What `zigame check` says about a scene of these entities (JSON, after the
/// camera), only the lines that speak of navigation.
fn expectSays(entities: []const u8, expected: []const []const u8) !void {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const base = buffer[0..try tmp.dir.realPath(std.testing.io, &buffer)];
    const root = try std.fs.path.join(allocator, &.{ base, "proj" });
    defer allocator.free(root);
    var project = try Project.createWithOptions(allocator, root, "empty", "Check", .{ .git = false });
    defer project.deinit();
    const scene = try std.fmt.allocPrint(allocator,
        \\{{"zigame_scene": 1, "entities": [{{"id": 0, "name": "Camera", "components": {{"Transform": {{}}, "Camera": {{}}}}}},
        \\{s}]}}
    , .{entities});
    defer allocator.free(scene);
    try project.writeFile("scenes/main.json", scene);
    var registry = registry_mod.ComponentRegistry.init(allocator);
    defer registry.deinit();
    try components.registerBuiltins(&registry);
    const diagnostics = try validate.validateProject(allocator, &project, &registry);
    defer validate.freeDiagnostics(allocator, diagnostics);
    var found: usize = 0;
    for (diagnostics) |*diagnostic| {
        if (std.mem.indexOf(u8, diagnostic.message, "Nav") == null) {
            try testing.expect(diagnostic.severity != .err);
            continue;
        }
        errdefer std.debug.print("it says: {s}\n", .{diagnostic.message});
        try testing.expect(found < expected.len);
        try testing.expectEqualStrings(expected[found], diagnostic.message);
        try testing.expectEqual(.warn, diagnostic.severity);
        try testing.expectEqualStrings("scenes/main.json", diagnostic.path orelse "");
        found += 1;
    }
    try testing.expectEqual(expected.len, found);
}

test "navmesh check: a level with agents, an area, a door and a ladder raises nothing" {
    try expectSays(
        \\{"id": 1, "name": "Guard", "components": {"Transform": {}, "CharacterBody": {}, "NavAgent": {"costs": "mud=5", "points": [{"position": [8, 0, 0]}]}}},
        \\{"id": 2, "name": "Mud", "components": {"Transform": {}, "NavArea": {"name": "mud"}}},
        \\{"id": 3, "name": "Gate", "components": {"Transform": {}, "Door": {}, "Collider": {}, "NavLink": {"kind": "door"}}},
        \\{"id": 4, "name": "Ladder", "components": {"Transform": {}, "NavLink": {"kind": "ladder", "end": [0, 3, 1]}}},
        \\{"id": 5, "name": "Level", "components": {"Transform": {}, "NavMesh": {"ahead": 20}}},
        \\{"id": 6, "name": "Cart", "components": {"Transform": {}, "RigidBody": {"motion": "kinematic"}, "Mover": {"mode": "waypoints"}, "NavAgent": {}}}
    , &.{});
}

test "navmesh check: an agent something else moves is told which of them to leave out" {
    try expectSays(
        \\{"id": 1, "name": "Hero", "components": {"Transform": {}, "CharacterBody": {}, "PlayerController": {}, "NavAgent": {}}},
        \\{"id": 2, "name": "Crate", "components": {"Transform": {}, "Collider": {}, "RigidBody": {"motion": "dynamic"}, "NavAgent": {}}},
        \\{"id": 3, "name": "Rock", "components": {"Transform": {}, "Collider": {}, "RigidBody": {"motion": "static"}, "NavAgent": {}}},
        \\{"id": 4, "name": "Fan", "components": {"Transform": {}, "Mover": {"mode": "rotate"}, "NavAgent": {}}},
        \\{"id": 5, "name": "Companion", "components": {"Transform": {}, "CharacterBody": {}, "PlayerController": {}, "NavAgent": {"enabled": false}}}
    , &.{
        "\"Hero\" (id 1): a NavAgent and a PlayerController both move it: switch one of them off",
        "\"Crate\" (id 2): a NavAgent moves the Transform of a dynamic RigidBody, and physics moves it back: give it a CharacterBody in its place",
        "\"Rock\" (id 3): a NavAgent moves a static RigidBody, which physics holds still: give it a CharacterBody in its place",
        "\"Fan\" (id 4): a NavAgent and a Mover that oscillates or rotates both move it: a Mover beside an agent only gives it waypoints",
    });
}

test "navmesh check: prices, areas, links and the level's own rules that say nothing are named" {
    try expectSays(
        \\{"id": 1, "name": "Guard", "components": {"Transform": {}, "NavAgent": {"costs": "mud=5, water:0, ice=2"}}},
        \\{"id": 2, "name": "Mud", "components": {"Transform": {}, "NavArea": {"name": "mud", "size": [2, 0, 2]}}},
        \\{"id": 3, "name": "Road", "components": {"Transform": {}, "NavArea": {"name": "road", "covers": "own_ground"}}},
        \\{"id": 4, "name": "Gate", "components": {"Transform": {}, "NavLink": {"kind": "door", "door": 1}}},
        \\{"id": 5, "name": "Rope", "components": {"Transform": {}, "NavLink": {"kind": "custom", "end": [0, 0, 0]}}},
        \\{"id": 6, "name": "Level", "components": {"Transform": {}, "NavMesh": {"ignore_layers": "default, debris"}}},
        \\{"id": 7, "name": "Again", "components": {"Transform": {}, "NavMesh": {}}}
    , &.{
        "\"Guard\" (id 1): NavAgent.costs has \"water:0\", which is no price: write kind=number, as in \"mud=5, water=0\"",
        "\"Guard\" (id 1): NavAgent.costs has a price for \"ice\", and no NavArea in this scene has that name",
        "\"Mud\" (id 2): NavArea has no size, so it covers nothing (size is half the box, in metres)",
        "\"Road\" (id 3): NavArea covers own_ground and there is none: it goes beside the Collider, the Terrain or the Tilemap it is about, or covers a box",
        "\"Gate\" (id 4): NavLink of kind door has no Door to open: name the entity with one in door",
        "\"Rope\" (id 5): NavLink ends where it starts, so it leads nowhere",
        "\"Level\" (id 6): NavMesh ignores the layer \"debris\", which this project does not declare (\"collision\": {\"layers\": [...]} in project.json)",
        "\"Again\" (id 7): a scene has one NavMesh, and an earlier one counts",
    });
}

test "navmesh check: a ninth size of agent is named, and the same size again is none" {
    var entities: std.Io.Writer.Allocating = .init(allocator);
    defer entities.deinit();
    for (0..20) |number| {
        if (number > 0) try entities.writer.writeAll(",\n");
        try entities.writer.print(
            \\{{"id": {d}, "name": "Agent {d}", "components": {{"Transform": {{}}, "NavAgent": {{"radius": {d:.2}}}}}}}
        , .{ number + 1, number + 1, 0.3 + @as(f32, @floatFromInt(number % 10)) * 0.1 });
    }
    try expectSays(entities.written(), &.{
        "\"Agent 9\" (id 9) is a ninth size of NavAgent, and a level has the ground for 8: it walks on that of a bigger one. Give agents of about one size the same radius and height",
    });
}
