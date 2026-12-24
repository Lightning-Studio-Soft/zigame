//! **Knockabout's level is built, not typed** (docs/TEMPLATES.md → "Examples",
//! docs/NETWORKING.md → "State sync"). The construction site's fixed parts are
//! a short scene draft (only the fields that differ from the defaults); the
//! four workers are `physics.ragdoll.spawnHumanoid` ragdolls, each part renamed
//! "Worker N Pelvis" (the worker script finds them by name), put on the
//! `workers` collision layer (workers pass through each other: the one choice
//! that keeps a crowd of predicted ragdolls within a few centimetres of the
//! host at 150 ms) and marked `Replicated`, with a `Grab` on each forearm and
//! an `ActiveRagdoll`, `PlayerSlot` and `worker.lua` on the root. The saved
//! form of that world is `src/templates/knockabout/scenes/main.json` — this test
//! holds the two equal, and `ZIGAME_KNOCKABOUT_WRITE=1` rewrites the file
//! (and `assets/wall.glb`, the wall's fractured pieces) after a change here.
const std = @import("std");
const components = @import("../components/mod.zig");
const component_registry = @import("../ecs/component_registry.zig");
const world_mod = @import("../ecs/world.zig");
const serialization = @import("../scene/serialization.zig");
const ragdoll = @import("../physics/ragdoll.zig");
const fixtures = @import("../assets/fixtures.zig");
const templates = @import("templates.zig");
const math = @import("../math/vec.zig");

const allocator = std.testing.allocator;
const World = world_mod.World;

/// The site's fixed parts: camera, light, ground, fences, the truck, the wall,
/// the crane, seven pieces of cargo, two beams, the job and the HUD. The menu
/// comes after the workers (`buildScene`).
const draft =
    \\{"zigame_scene": 1, "entities": [
    \\{"id": 0, "name": "Camera", "parent": null, "components": {"Transform": {"position": [0, 14.5, 12.6], "rotation": [-0.4226183, 0, 0, 0.9063078]}, "Camera": {"fov": 50, "far": 200}}},
    \\{"id": 1, "name": "Sun", "parent": null, "components": {"Transform": {"position": [0, 10, 0], "rotation": [-0.511553, -0.14767262, 0, 0.846467]}, "Light": {"kind": "directional", "intensity": 2.6, "cast_shadows": true, "shadow_distance": 45}}},
    \\{"id": 2, "name": "Environment", "parent": null, "components": {"Environment": {}}},
    \\{"id": 3, "name": "Ground", "parent": null, "components": {"Transform": {"scale": [2.6, 1, 1.8]}, "MeshRenderer": {"mesh": "plane", "material": "#8a7f6a", "cast_shadows": false}, "RigidBody": {"motion": "static", "friction": 0.8}, "Collider": {"shape": "box", "size": [5, 0.25, 5], "offset": [0, -0.25, 0], "scaled": true}}},
    \\{"id": 4, "name": "Fence North", "parent": null, "components": {"Transform": {"position": [0, 0.4, -9.1], "scale": [26, 0.8, 0.2]}, "MeshRenderer": {"mesh": "cube", "material": "#d9b34a"}, "RigidBody": {"motion": "static"}, "Collider": {"shape": "box", "size": [13, 0.4, 0.1]}}},
    \\{"id": 5, "name": "Fence South", "parent": null, "components": {"Transform": {"position": [0, 0.4, 9.1], "scale": [26, 0.8, 0.2]}, "MeshRenderer": {"mesh": "cube", "material": "#d9b34a"}, "RigidBody": {"motion": "static"}, "Collider": {"shape": "box", "size": [13, 0.4, 0.1]}}},
    \\{"id": 6, "name": "Fence West", "parent": null, "components": {"Transform": {"position": [-13.1, 0.4, 0], "scale": [0.2, 0.8, 18.4]}, "MeshRenderer": {"mesh": "cube", "material": "#d9b34a"}, "RigidBody": {"motion": "static"}, "Collider": {"shape": "box", "size": [0.1, 0.4, 9.2]}}},
    \\{"id": 7, "name": "Fence East", "parent": null, "components": {"Transform": {"position": [13.1, 0.4, 0], "scale": [0.2, 0.8, 18.4]}, "MeshRenderer": {"mesh": "cube", "material": "#d9b34a"}, "RigidBody": {"motion": "static"}, "Collider": {"shape": "box", "size": [0.1, 0.4, 9.2]}}},
    \\{"id": 8, "name": "Truck Cab", "parent": null, "components": {"Transform": {"position": [10.9, 1.1, 0], "scale": [2, 2.2, 2.4]}, "MeshRenderer": {"mesh": "cube", "material": "#c0392b"}, "RigidBody": {"motion": "static"}, "Collider": {"shape": "box", "size": [1, 1.1, 1.2]}}},
    \\{"id": 9, "name": "Truck Flatbed", "parent": null, "components": {"Transform": {"position": [8, 0.012, 0], "scale": [0.32, 1, 0.4]}, "MeshRenderer": {"mesh": "plane", "material": "#34495e", "cast_shadows": false}}},
    \\{"id": 10, "name": "Truck Rail Left", "parent": null, "components": {"Transform": {"position": [8, 0.2, -2.1], "scale": [3.2, 0.4, 0.16]}, "MeshRenderer": {"mesh": "cube", "material": "#7f8c8d"}, "RigidBody": {"motion": "static"}, "Collider": {"shape": "box", "size": [1.6, 0.2, 0.08]}}},
    \\{"id": 11, "name": "Truck Rail Right", "parent": null, "components": {"Transform": {"position": [8, 0.2, 2.1], "scale": [3.2, 0.4, 0.16]}, "MeshRenderer": {"mesh": "cube", "material": "#7f8c8d"}, "RigidBody": {"motion": "static"}, "Collider": {"shape": "box", "size": [1.6, 0.2, 0.08]}}},
    \\{"id": 12, "name": "Truck Rail Back", "parent": null, "components": {"Transform": {"position": [9.7, 0.2, 0], "scale": [0.16, 0.4, 4.36]}, "MeshRenderer": {"mesh": "cube", "material": "#7f8c8d"}, "RigidBody": {"motion": "static"}, "Collider": {"shape": "box", "size": [0.08, 0.2, 2.18]}}},
    \\{"id": 13, "name": "Wall", "parent": null, "components": {"Transform": {"position": [1.5, 0.9, 0]}, "MeshRenderer": {"mesh": "assets/wall.glb", "material": "#b5651d"}, "RigidBody": {"motion": "static"}, "Collider": {"shape": "box", "size": [0.15, 0.9, 2.6]}, "Breakable": {"pieces": "assets/wall.glb", "threshold": 6, "piece_mass": 3, "despawn_after": 4, "scatter": 0.4}, "Replicated": {"fields": "Transform.position, MeshRenderer.mesh", "velocity": false}}},
    \\{"id": 14, "name": "Crane Tower", "parent": null, "components": {"Transform": {"position": [-1, 3.6, -7.6], "scale": [0.6, 7.2, 0.6]}, "MeshRenderer": {"mesh": "cube", "material": "#f1c40f"}, "RigidBody": {"motion": "static"}, "Collider": {"shape": "box", "size": [0.3, 3.6, 0.3]}}},
    \\{"id": 15, "name": "Crane Arm", "parent": null, "components": {"Transform": {"position": [-1, 7.3, -5.6], "scale": [0.4, 0.4, 4.8]}, "MeshRenderer": {"mesh": "cube", "material": "#f1c40f"}}},
    \\{"id": 16, "name": "Crane Hook", "parent": null, "components": {"Transform": {"position": [-1, 6.9, -3.8], "scale": [0.3, 0.3, 0.3]}, "MeshRenderer": {"mesh": "cube", "material": "#2c3e50"}, "Rope": {"target": 23, "target_anchor": [0, 0.4, 0], "length": 2, "winch_speed": 0.8, "segments": 8, "radius": 0.035, "mass": 1}, "Script": {"path": "scripts/crane.lua"}, "Replicated": {"fields": "Rope.length, Rope.enabled", "velocity": false}}},
    \\{"id": 17, "name": "Cargo 1", "parent": null, "components": {"Transform": {"position": [-8, 0.4, -3], "scale": [0.8, 0.8, 0.8]}, "MeshRenderer": {"mesh": "cube", "material": "#b07a3c"}, "RigidBody": {"mass": 8, "friction": 0.7, "restitution": 0.05}, "Collider": {"shape": "box", "size": [0.4, 0.4, 0.4]}, "ImpactSound": {"material": "wood", "clip": "assets/thud.wav", "threshold": 4, "max_impulse": 60, "volume": 0.8}, "Tag": {"value": "cargo"}, "Replicated": {}}},
    \\{"id": 18, "name": "Cargo 2", "parent": null, "components": {"Transform": {"position": [-8, 0.4, -1.5], "scale": [0.8, 0.8, 0.8]}, "MeshRenderer": {"mesh": "cube", "material": "#b07a3c"}, "RigidBody": {"mass": 8, "friction": 0.7, "restitution": 0.05}, "Collider": {"shape": "box", "size": [0.4, 0.4, 0.4]}, "ImpactSound": {"material": "wood", "clip": "assets/thud.wav", "threshold": 4, "max_impulse": 60, "volume": 0.8}, "Tag": {"value": "cargo"}, "Replicated": {}}},
    \\{"id": 19, "name": "Cargo 3", "parent": null, "components": {"Transform": {"position": [-8, 0.4, 0], "scale": [0.8, 0.8, 0.8]}, "MeshRenderer": {"mesh": "cube", "material": "#b07a3c"}, "RigidBody": {"mass": 8, "friction": 0.7, "restitution": 0.05}, "Collider": {"shape": "box", "size": [0.4, 0.4, 0.4]}, "ImpactSound": {"material": "wood", "clip": "assets/thud.wav", "threshold": 4, "max_impulse": 60, "volume": 0.8}, "Tag": {"value": "cargo"}, "Replicated": {}}},
    \\{"id": 20, "name": "Cargo 4", "parent": null, "components": {"Transform": {"position": [-8, 0.4, 1.5], "scale": [0.8, 0.8, 0.8]}, "MeshRenderer": {"mesh": "cube", "material": "#b07a3c"}, "RigidBody": {"mass": 8, "friction": 0.7, "restitution": 0.05}, "Collider": {"shape": "box", "size": [0.4, 0.4, 0.4]}, "ImpactSound": {"material": "wood", "clip": "assets/thud.wav", "threshold": 4, "max_impulse": 60, "volume": 0.8}, "Tag": {"value": "cargo"}, "Replicated": {}}},
    \\{"id": 21, "name": "Cargo 5", "parent": null, "components": {"Transform": {"position": [-8, 0.4, 3], "scale": [0.8, 0.8, 0.8]}, "MeshRenderer": {"mesh": "cube", "material": "#b07a3c"}, "RigidBody": {"mass": 8, "friction": 0.7, "restitution": 0.05}, "Collider": {"shape": "box", "size": [0.4, 0.4, 0.4]}, "ImpactSound": {"material": "wood", "clip": "assets/thud.wav", "threshold": 4, "max_impulse": 60, "volume": 0.8}, "Tag": {"value": "cargo"}, "Replicated": {}}},
    \\{"id": 22, "name": "Cargo 6", "parent": null, "components": {"Transform": {"position": [-9.5, 0.4, 0], "scale": [0.8, 0.8, 0.8]}, "MeshRenderer": {"mesh": "cube", "material": "#b07a3c"}, "RigidBody": {"mass": 8, "friction": 0.7, "restitution": 0.05}, "Collider": {"shape": "box", "size": [0.4, 0.4, 0.4]}, "ImpactSound": {"material": "wood", "clip": "assets/thud.wav", "threshold": 4, "max_impulse": 60, "volume": 0.8}, "Tag": {"value": "cargo"}, "Replicated": {}}},
    \\{"id": 23, "name": "Cargo 7", "parent": null, "components": {"Transform": {"position": [-1, 4.5, -3.8], "scale": [0.8, 0.8, 0.8]}, "MeshRenderer": {"mesh": "cube", "material": "#2e86c1"}, "RigidBody": {"mass": 8, "friction": 0.7, "restitution": 0.05}, "Collider": {"shape": "box", "size": [0.4, 0.4, 0.4]}, "ImpactSound": {"material": "wood", "clip": "assets/thud.wav", "threshold": 4, "max_impulse": 60, "volume": 0.8}, "Tag": {"value": "cargo"}, "Replicated": {}}},
    \\{"id": 24, "name": "Beam 1", "parent": null, "components": {"Transform": {"position": [-5, 0.1, -6.5], "scale": [2.4, 0.2, 0.2]}, "MeshRenderer": {"mesh": "cube", "material": "#95a5a6"}, "RigidBody": {"mass": 10, "friction": 0.6, "restitution": 0.05}, "Collider": {"shape": "box", "size": [1.2, 0.1, 0.1]}, "ImpactSound": {"material": "metal", "clip": "assets/thud.wav", "threshold": 6, "max_impulse": 80, "volume": 0.7, "pitch_low": 1.2, "pitch_high": 1.6}, "Replicated": {}}},
    \\{"id": 25, "name": "Beam 2", "parent": null, "components": {"Transform": {"position": [-5, 0.1, 6.5], "scale": [2.4, 0.2, 0.2]}, "MeshRenderer": {"mesh": "cube", "material": "#95a5a6"}, "RigidBody": {"mass": 10, "friction": 0.6, "restitution": 0.05}, "Collider": {"shape": "box", "size": [1.2, 0.1, 0.1]}, "ImpactSound": {"material": "metal", "clip": "assets/thud.wav", "threshold": 6, "max_impulse": 80, "volume": 0.7, "pitch_low": 1.2, "pitch_high": 1.6}, "Replicated": {}}},
    \\{"id": 26, "name": "Site", "parent": null, "components": {"Variables": {"vars": [{"name": "delivered", "kind": "number", "number": 0, "description": "Cargo on the truck's flatbed"}, {"name": "total", "kind": "number", "number": 7, "description": "Cargo on the site"}, {"name": "message", "kind": "text", "text": "", "description": "The line in the middle when the job is done"}]}, "Script": {"path": "scripts/site.lua"}, "Replicated": {"fields": "Variables", "velocity": false}}},
    \\{"id": 27, "name": "HUD", "parent": null, "components": {"Label": {"text": "Cargo on the truck: {delivered} / {total}", "size": 30, "anchor": "top_left", "offset": [24, 24], "outline": 2}}},
    \\{"id": 28, "name": "Message", "parent": null, "components": {"Label": {"text": "{message}", "size": 38, "anchor": "top", "offset": [0, 80], "outline": 2}}},
    \\{"id": 29, "name": "Help", "parent": null, "components": {"Label": {"text": "{action:up}{action:left}{action:down}{action:right} walk, {action:grab} grab. Player two: {action:p2_up}{action:p2_left}{action:p2_down}{action:p2_right} and {action:p2_grab}. {action:pause} menu.", "size": 20, "anchor": "bottom_left", "offset": [24, -20], "outline": 2}}}
    \\]}
;

/// The four workers: where each stands and the colour of its overalls.
const Worker = struct { at: [3]f32, material: []const u8 };
const workers = [_]Worker{
    .{ .at = .{ -5.5, 0, -1.5 }, .material = "#2e86de" },
    .{ .at = .{ -5.5, 0, 1.5 }, .material = "#e74c3c" },
    .{ .at = .{ -3.5, 0, -3.2 }, .material = "#27ae60" },
    .{ .at = .{ -3.5, 0, 3.2 }, .material = "#f39c12" },
};

const part_names = [_][]const u8{ "Pelvis", "Chest", "Head", "UpperArmLeft", "UpperArmRight", "ForearmLeft", "ForearmRight", "ThighLeft", "ThighRight", "ShinLeft", "ShinRight" };

fn buildScene(registry: *const component_registry.ComponentRegistry) ![]u8 {
    var world = World.init(allocator);
    defer world.deinit();
    var diag = serialization.Diag{};
    serialization.worldFromJsonDiag(allocator, &world, registry, draft, &diag) catch |err| {
        std.debug.print("knockabout draft: {s}\n", .{diag.message()});
        return err;
    };
    for (workers, 1..) |worker, slot| {
        var name_buffer: [32]u8 = undefined;
        const name = try std.fmt.bufPrint(&name_buffer, "Worker {d}", .{slot});
        const doll = try ragdoll.spawnHumanoid(&world, .{ .at = math.vec3(worker.at[0], worker.at[1], worker.at[2]), .height = 1.6, .mass = 60, .name = name });
        try world.setComponent(doll.root, components.PlayerSlot, .{ .slot = @intCast(slot) });
        var script = components.ScriptComponent{};
        script.setPath("scripts/worker.lua");
        try world.setComponent(doll.root, components.ScriptComponent, script);
        try world.setComponent(doll.root, components.ActiveRagdoll, .{});
        for (doll.parts, part_names) |part, part_name| {
            var part_buffer: [48]u8 = undefined;
            try world.setName(part, try std.fmt.bufPrint(&part_buffer, "{s} {s}", .{ name, part_name }));
            const collider = world.getComponentMut(part, components.Collider).?;
            const layer = "workers";
            @memcpy(collider.layer[0..layer.len], layer);
            collider.layer_len = layer.len;
            world.getComponentMut(part, components.MeshRenderer).?.setMaterial(if (std.mem.eql(u8, part_name, "Head")) "#f5cba7" else worker.material);
            try world.setComponent(part, components.Replicated, .{});
            if (std.mem.startsWith(u8, part_name, "Forearm")) try world.setComponent(part, components.Grab, .{ .break_force = 1500 });
        }
    }
    // The menu, last: put in anywhere above, it would move every worker's id.
    var screens = components.Screens{ .pause_screen_len = 5, .pause_action_len = 5, .screen_count = 1 };
    screens.pause_screen[0..5].* = "pause".*;
    screens.pause_action[0..5].* = "pause".*;
    screens.screens[0].setName("pause");
    screens.screens[0].setPath("ui/pause.json");
    try world.setComponent(try world.createNamedEntity("Game"), components.Screens, screens);
    return serialization.worldToJson(allocator, &world, registry);
}

fn wantsWrite() bool {
    const text = std.testing.environ.getAlloc(allocator, "ZIGAME_KNOCKABOUT_WRITE") catch return false;
    defer allocator.free(text);
    return std.mem.eql(u8, std.mem.trim(u8, text, " \r\n"), "1");
}

/// The wall's fractured pieces: the wall's own box, eight Voronoi pieces.
fn wallGlb() ![]u8 {
    return fixtures.fracturedBoxGlb(allocator, .{ 0.15, 0.9, 2.6 }, 8, 26);
}

fn embedded(path: []const u8) []const u8 {
    const example = templates.findExample("knockabout").?;
    for (example.files) |file| {
        if (std.mem.eql(u8, file.path, path)) return file.contents;
    }
    return "";
}

test "Knockabout's scene is the level this builds, and its wall is these pieces" {
    var registry = component_registry.ComponentRegistry.init(allocator);
    defer registry.deinit();
    try components.registerBuiltins(&registry);
    const scene = try buildScene(&registry);
    defer allocator.free(scene);
    const wall = try wallGlb();
    defer allocator.free(wall);
    if (wantsWrite()) {
        const cwd = std.Io.Dir.cwd();
        try cwd.writeFile(std.testing.io, .{ .sub_path = "src/templates/knockabout/scenes/main.json", .data = scene });
        try cwd.writeFile(std.testing.io, .{ .sub_path = "src/templates/knockabout/assets/wall.glb", .data = wall });
        std.debug.print("wrote src/templates/knockabout/scenes/main.json ({d} bytes) and assets/wall.glb ({d} bytes)\n", .{ scene.len, wall.len });
        return;
    }
    if (!std.mem.eql(u8, scene, embedded("scenes/main.json"))) {
        std.debug.print("src/templates/knockabout/scenes/main.json is not the level knockabout_scene_tests.zig builds: run the test with ZIGAME_KNOCKABOUT_WRITE=1\n", .{});
        return error.TestUnexpectedResult;
    }
    try std.testing.expectEqualSlices(u8, wall, embedded("assets/wall.glb"));
}
