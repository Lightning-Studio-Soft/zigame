//! `zigame check` on the scene-feature render components, through the real
//! `validateProject`: each finding a person could make in a scene file is
//! named, and a correct scene raises nothing.
const std = @import("std");
const project_mod = @import("project.zig");
const validate = @import("validate.zig");
const registry_mod = @import("../ecs/component_registry.zig");
const components = @import("../components/mod.zig");

const Project = project_mod.Project;
const allocator = std.testing.allocator;

const Sandbox = struct {
    tmp: std.testing.TmpDir,
    buffer: [std.Io.Dir.max_path_bytes]u8,
    len: usize,

    fn init() !Sandbox {
        var sandbox: Sandbox = .{ .tmp = std.testing.tmpDir(.{}), .buffer = undefined, .len = 0 };
        sandbox.len = try sandbox.tmp.dir.realPath(std.testing.io, &sandbox.buffer);
        return sandbox;
    }

    fn path(self: *const Sandbox) []const u8 {
        return self.buffer[0..self.len];
    }

    fn deinit(self: *Sandbox) void {
        self.tmp.cleanup();
    }
};

fn builtinRegistry() !registry_mod.ComponentRegistry {
    var registry = registry_mod.ComponentRegistry.init(allocator);
    errdefer registry.deinit();
    try components.registerBuiltins(&registry);
    return registry;
}

fn mentions(diagnostics: []const validate.Diagnostic, severity: validate.Severity, fragment: []const u8) bool {
    for (diagnostics) |diagnostic| {
        if (diagnostic.severity == severity and std.mem.indexOf(u8, diagnostic.message, fragment) != null) return true;
    }
    return false;
}

/// The diagnostics `zigame check` gives a project whose one scene holds `entities_json`.
fn checkScene(entities_json: []const u8) ![]validate.Diagnostic {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const root = try std.fs.path.join(allocator, &.{ sandbox.path(), "proj" });
    defer allocator.free(root);
    var project = try Project.createWithOptions(allocator, root, "empty", "Check", .{ .git = false });
    defer project.deinit();
    const scene = try std.fmt.allocPrint(allocator, "{{\"zigame_scene\": 1, \"entities\": [{{\"id\": 0, \"name\": \"Camera\", \"components\": {{\"Transform\": {{}}, \"Camera\": {{}}}}}}, {s}]}}", .{entities_json});
    defer allocator.free(scene);
    try project.writeFile("scenes/main.json", scene);
    var registry = try builtinRegistry();
    defer registry.deinit();
    return validate.validateProject(allocator, &project, &registry);
}

test "a Lod with nothing to switch, levels out of order, a hidden last level and no MeshRenderer are each named" {
    const diagnostics = try checkScene(
        \\{"id": 1, "name": "Idle", "components": {"Transform": {}, "MeshRenderer": {"mesh": "sphere"}, "Lod": {}}},
        \\{"id": 2, "name": "Backwards", "components": {"Transform": {}, "MeshRenderer": {"mesh": "sphere"}, "Lod": {"mesh1": "cube", "distance1": 30, "mesh2": "cone", "distance2": 10}}},
        \\{"id": 3, "name": "Early", "components": {"Transform": {}, "MeshRenderer": {"mesh": "sphere"}, "Lod": {"mesh1": "cube", "distance1": 30, "cull_distance": 20}}},
        \\{"id": 4, "name": "Alone", "components": {"Transform": {}, "Lod": {"mesh1": "cube"}}},
        \\{"id": 5, "name": "Missing", "components": {"Transform": {}, "MeshRenderer": {"mesh": "sphere"}, "Lod": {"mesh1": "assets/low.glb"}}}
    );
    defer validate.freeDiagnostics(allocator, diagnostics);
    try std.testing.expect(mentions(diagnostics, .warn, "\"Idle\" (id 1): Lod names no mesh and no cull distance"));
    try std.testing.expect(mentions(diagnostics, .warn, "\"Backwards\" (id 2): Lod.distance2 (10) is not past distance1 (30)"));
    try std.testing.expect(mentions(diagnostics, .warn, "\"Early\" (id 3): Lod.cull_distance (20) hides the entity before its last level (30 m)"));
    try std.testing.expect(mentions(diagnostics, .warn, "\"Alone\" (id 4): Lod without a MeshRenderer does nothing"));
    // A level naming a file that is not there reads as a MeshRenderer's would.
    try std.testing.expect(mentions(diagnostics, .err, "\"Missing\" (id 5): mesh \"assets/low.glb\""));
}

test "a Decal's missing picture, a picture that is not a PNG and a Decal with no Transform are named" {
    const diagnostics = try checkScene(
        \\{"id": 1, "name": "Scorch", "components": {"Transform": {}, "Decal": {"texture": "assets/scorch.png"}}},
        \\{"id": 2, "name": "Poster", "components": {"Transform": {}, "Decal": {"texture": "assets/poster.webp"}}},
        \\{"id": 3, "name": "Floating", "components": {"Decal": {}}},
        \\{"id": 4, "name": "Photo", "components": {"Transform": {}, "Decal": {"texture": "assets/photo.jpg"}}}
    );
    defer validate.freeDiagnostics(allocator, diagnostics);
    try std.testing.expect(mentions(diagnostics, .err, "\"Scorch\" (id 1): Decal.texture \"assets/scorch.png\" does not exist"));
    try std.testing.expect(mentions(diagnostics, .err, "\"Poster\" (id 2): Decal.texture \"assets/poster.webp\" is not a .png, .jpg or .jpeg"));
    try std.testing.expect(mentions(diagnostics, .warn, "\"Floating\" (id 3): a Decal without a Transform"));
    // A JPEG is a picture: all that is wrong with this one is that it is not there.
    try std.testing.expect(mentions(diagnostics, .err, "\"Photo\" (id 4): Decal.texture \"assets/photo.jpg\" does not exist"));
}

test "a Decal for its parent alone is named where nothing over it has a mesh, and only there" {
    const diagnostics = try checkScene(
        \\{"id": 1, "name": "Lone", "components": {"Transform": {}, "Decal": {"only_parent": true}}},
        \\{"id": 2, "name": "Empty", "components": {"Transform": {}}},
        \\{"id": 3, "name": "Lost", "parent": 2, "components": {"Transform": {}, "Decal": {"only_parent": true}}},
        \\{"id": 4, "name": "Car", "components": {"Transform": {}, "MeshRenderer": {"mesh": "cube"}}},
        \\{"id": 5, "name": "Holder", "parent": 4, "components": {"Transform": {}}},
        \\{"id": 6, "name": "Badge", "parent": 5, "components": {"Transform": {}, "Decal": {"only_parent": true}}},
        \\{"id": 7, "name": "House", "components": {"Transform": {}}},
        \\{"id": 8, "name": "Wall", "parent": 7, "components": {"Transform": {}, "MeshRenderer": {"mesh": "cube"}}},
        \\{"id": 9, "name": "Poster", "parent": 7, "components": {"Transform": {}, "Decal": {"only_parent": true}}},
        \\{"id": 10, "name": "Hill", "components": {"Transform": {}, "Terrain": {}, "Decal": {"only_parent": true}}},
        \\{"id": 11, "name": "Loose", "parent": 2, "components": {"Transform": {}, "Decal": {}}}
    );
    defer validate.freeDiagnostics(allocator, diagnostics);
    try std.testing.expect(mentions(diagnostics, .warn, "\"Lone\" (id 1): Decal.only_parent with no mesh over it lies on nothing"));
    try std.testing.expect(mentions(diagnostics, .warn, "\"Lost\" (id 3): Decal.only_parent with no mesh over it lies on nothing"));
    var named: usize = 0;
    for (diagnostics) |diagnostic| named += @intFromBool(std.mem.indexOf(u8, diagnostic.message, "only_parent") != null);
    try std.testing.expectEqual(@as(usize, 2), named);
}

test "a SpriteLighting with a missing normal map, with nothing to light, or with no Light2D in the scene is named" {
    const diagnostics = try checkScene(
        \\{"id": 1, "name": "Hero", "components": {"Transform": {}, "Sprite": {}, "SpriteLighting": {"normal_map": "assets/hero_n.png"}}},
        \\{"id": 2, "name": "Nothing", "components": {"Transform": {}, "SpriteLighting": {}}}
    );
    defer validate.freeDiagnostics(allocator, diagnostics);
    try std.testing.expect(mentions(diagnostics, .err, "\"Hero\" (id 1): SpriteLighting.normal_map \"assets/hero_n.png\" does not exist"));
    try std.testing.expect(mentions(diagnostics, .warn, "\"Hero\" (id 1): its normal map shows only under a Light2D"));
    try std.testing.expect(mentions(diagnostics, .warn, "\"Nothing\" (id 2): SpriteLighting without a Sprite or a Tilemap"));
}

test "a Terrain whose material names a missing file is named, as a MeshRenderer's would be" {
    const diagnostics = try checkScene(
        \\{"id": 1, "name": "Hills", "components": {"Transform": {}, "Terrain": {"material": "assets/grass.png"}}},
        \\{"id": 2, "name": "Plain", "components": {"Transform": {}, "Terrain": {"material": "green"}}}
    );
    defer validate.freeDiagnostics(allocator, diagnostics);
    try std.testing.expect(mentions(diagnostics, .err, "\"Hills\" (id 1): material \"assets/grass.png\""));
    for (diagnostics) |diagnostic| try std.testing.expect(std.mem.indexOf(u8, diagnostic.message, "Plain") == null);
}

test "a Terrain's height map that is missing, odd-sized, outside or no height map is named; a good one is not" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const root = try std.fs.path.join(allocator, &.{ sandbox.path(), "proj" });
    defer allocator.free(root);
    var project = try Project.createWithOptions(allocator, root, "empty", "Check", .{ .git = false });
    defer project.deinit();
    try project.writeFile("assets/good.r16", &@as([3 * 3 * 2]u8, @splat(0)));
    try project.writeFile("assets/odd.r16", &@as([15]u8, @splat(0)));
    try project.writeFile("scenes/main.json",
        \\{"zigame_scene": 1, "entities": [{"id": 0, "name": "Camera", "components": {"Transform": {}, "Camera": {}}},
        \\{"id": 1, "name": "Gone", "components": {"Transform": {}, "Terrain": {"heightmap": "nowhere.r16"}}},
        \\{"id": 2, "name": "Odd", "components": {"Transform": {}, "Terrain": {"heightmap": "odd.r16"}}},
        \\{"id": 3, "name": "Out", "components": {"Transform": {}, "Terrain": {"heightmap": "../../secret.r16"}}},
        \\{"id": 4, "name": "Model", "components": {"Transform": {}, "Terrain": {"heightmap": "land.glb"}}},
        \\{"id": 5, "name": "Tiles", "components": {"Transform": {}, "Terrain": {"heightmap": "land/tile_{x}_{y}.r16"}}},
        \\{"id": 6, "name": "Good", "components": {"Transform": {}, "Terrain": {"heightmap": "good.r16"}}}]}
    );
    var registry = try builtinRegistry();
    defer registry.deinit();
    const diagnostics = try validate.validateProject(allocator, &project, &registry);
    defer validate.freeDiagnostics(allocator, diagnostics);
    try std.testing.expect(mentions(diagnostics, .err, "\"Gone\" (id 1): the height map 'assets/nowhere.r16' is not there"));
    try std.testing.expect(mentions(diagnostics, .err, "\"Odd\" (id 2): the height map 'assets/odd.r16' is 15 bytes, which is no square"));
    try std.testing.expect(mentions(diagnostics, .err, "\"Out\" (id 3): the height map '../../secret.r16' is outside the project"));
    try std.testing.expect(mentions(diagnostics, .err, "\"Model\" (id 4): the height map 'land.glb' is neither"));
    try std.testing.expect(mentions(diagnostics, .err, "\"Tiles\" (id 5): the tiled height map 'land/tile_{x}_{y}.r16' has no tile 0"));
    for (diagnostics) |diagnostic| try std.testing.expect(std.mem.indexOf(u8, diagnostic.message, "Good") == null);
}

test "a ReflectionProbe with no Transform is named" {
    const diagnostics = try checkScene(
        \\{"id": 1, "name": "Probe", "components": {"ReflectionProbe": {}}}
    );
    defer validate.freeDiagnostics(allocator, diagnostics);
    try std.testing.expect(mentions(diagnostics, .warn, "\"Probe\" (id 1): a ReflectionProbe without a Transform captures from the origin"));
}

test "an Occluder on a sphere or on nothing drawn is named; one on a cube is not" {
    const diagnostics = try checkScene(
        \\{"id": 1, "name": "Ball", "components": {"Transform": {}, "MeshRenderer": {"mesh": "sphere"}, "Occluder": {}}},
        \\{"id": 2, "name": "Ghost", "components": {"Transform": {}, "Occluder": {}}},
        \\{"id": 3, "name": "Wall", "components": {"Transform": {}, "MeshRenderer": {"mesh": "cube"}, "Occluder": {}}}
    );
    defer validate.freeDiagnostics(allocator, diagnostics);
    try std.testing.expect(mentions(diagnostics, .warn, "\"Ball\" (id 1): an Occluder on \"sphere\" is ignored"));
    try std.testing.expect(mentions(diagnostics, .warn, "\"Ghost\" (id 2): an Occluder without a MeshRenderer hides nothing"));
    for (diagnostics) |diagnostic| try std.testing.expect(std.mem.indexOf(u8, diagnostic.message, "Wall") == null);
}

test "a sound Lod raises nothing" {
    const diagnostics = try checkScene(
        \\{"id": 1, "name": "Tree", "components": {"Transform": {}, "MeshRenderer": {"mesh": "sphere"}, "Lod": {"mesh1": "cone", "distance1": 15, "mesh2": "cube", "distance2": 40, "cull_distance": 120}}}
    );
    defer validate.freeDiagnostics(allocator, diagnostics);
    for (diagnostics) |diagnostic| std.debug.print("unexpected: {s}\n", .{diagnostic.message});
    try std.testing.expectEqual(@as(usize, 0), diagnostics.len);
}

test "a convex or mesh Collider with no file and no model its entity draws is named; one on a glb entity is not" {
    const diagnostics = try checkScene(
        \\{"id": 1, "name": "Bare", "components": {"Transform": {}, "RigidBody": {"motion": "static"}, "Collider": {"shape": "convex"}}},
        \\{"id": 2, "name": "Primitive", "components": {"Transform": {}, "MeshRenderer": {"mesh": "cube"}, "RigidBody": {"motion": "static"}, "Collider": {"shape": "mesh"}}},
        \\{"id": 3, "name": "Island", "components": {"Transform": {}, "MeshRenderer": {"mesh": "assets/island.glb"}, "RigidBody": {"motion": "static"}, "Collider": {"shape": "convex"}}}
    );
    defer validate.freeDiagnostics(allocator, diagnostics);
    try std.testing.expect(mentions(diagnostics, .warn, "\"Bare\" (id 1): Collider.shape is convex with no mesh"));
    try std.testing.expect(mentions(diagnostics, .warn, "\"Primitive\" (id 2): Collider.shape is mesh with no mesh"));
    // The island's collider is its own model (physics takes the MeshRenderer's).
    try std.testing.expect(!mentions(diagnostics, .warn, "\"Island\" (id 3): Collider"));
}

test "a ground mask that is missing, growth on a material slot the terrain has not and a missing scatter model are named; good ones are not" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const root = try std.fs.path.join(allocator, &.{ sandbox.path(), "proj" });
    defer allocator.free(root);
    var project = try Project.createWithOptions(allocator, root, "empty", "Check", .{ .git = false });
    defer project.deinit();
    try project.writeFile("assets/land.r16", &@as([3 * 3 * 2]u8, @splat(0)));
    const pixel = [4]u8{ 255, 255, 255, 255 };
    const mask = try @import("../image/png.zig").encodeRgba(allocator, 1, 1, &pixel);
    defer allocator.free(mask);
    try project.writeFile("assets/good.png", mask);
    try project.writeFile("scenes/main.json",
        \\{"zigame_scene": 1, "entities": [{"id": 0, "name": "Camera", "components": {"Transform": {}, "Camera": {}}},
        \\{"id": 1, "name": "Painted", "components": {"Transform": {}, "Terrain": {"heightmap": "land.r16"},
        \\  "TerrainMaterials": {"materials": [{"material": "#2f8f2f", "mask": "assets/gone.png"}, {"material": "#888888", "mask": "assets/good.png"}]},
        \\  "TerrainScatter": {"rules": [{"mesh": "cone", "on_material": 3}, {"mesh": "tree.glb"}, {"mesh": "sphere", "on_material": 2, "mask": "assets/good.png"}]}}},
        \\{"id": 2, "name": "Alone", "components": {"Transform": {}, "TerrainScatter": {"rules": [{"mesh": "cone"}]}}}]}
    );
    var registry = try builtinRegistry();
    defer registry.deinit();
    const diagnostics = try validate.validateProject(allocator, &project, &registry);
    defer validate.freeDiagnostics(allocator, diagnostics);
    try std.testing.expect(mentions(diagnostics, .err, "\"Painted\" (id 1): TerrainMaterials row 0's mask \"assets/gone.png\" does not exist"));
    try std.testing.expect(mentions(diagnostics, .err, "\"Painted\" (id 1): TerrainScatter rule 0 grows on material 3, but the terrain has only its own (0) and 2 TerrainMaterials row(s)"));
    try std.testing.expect(mentions(diagnostics, .err, "\"Painted\" (id 1): TerrainScatter rule 1: mesh \"tree.glb\""));
    try std.testing.expect(mentions(diagnostics, .warn, "\"Alone\" (id 2): TerrainScatter without a Terrain grows nothing"));
    for (diagnostics) |diagnostic| {
        try std.testing.expect(std.mem.indexOf(u8, diagnostic.message, "row 1's mask") == null);
        try std.testing.expect(std.mem.indexOf(u8, diagnostic.message, "rule 2") == null);
    }

    // A game of 1.0 is told that its rule grows nothing, and what has it grow.
    try project.setManifestKey(allocator, "engine", "\"1.0.0\"");
    const older = try validate.validateProject(allocator, &project, &registry);
    defer validate.freeDiagnostics(allocator, older);
    try std.testing.expect(mentions(older, .err, "\"Painted\" (id 1): TerrainScatter rule 1 grows \"tree.glb\", a 3D model"));
    try std.testing.expect(mentions(older, .err, "`zigame behaviour <dir> on rules_grow_models` has it grow"));
}

test "terrain_shader: check names TerrainMaterials overridden by a file or an adjacent Material" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const root = try std.fs.path.join(allocator, &.{ sandbox.path(), "proj" });
    defer allocator.free(root);
    var project = try Project.createWithOptions(allocator, root, "empty", "Check", .{ .git = false });
    defer project.deinit();
    try project.writeFile("assets/land.r16", &@as([3 * 3 * 2]u8, @splat(0)));
    try project.writeFile("assets/shaders/soil.wgsl", "fn surface(s: Surface) -> vec4<f32> { return vec4<f32>(s.base_color,1.0); }\n");
    try project.writeFile("assets/soil.json",
        \\{"shader":"assets/shaders/soil.wgsl"}
    );
    try project.writeFile("scenes/main.json",
        \\{"zigame_scene":1,"entities":[
        \\{"id":0,"components":{"Camera":{},"Transform":{}}},
        \\{"id":1,"name":"File","components":{"Terrain":{"heightmap":"land.r16","material":"assets/soil.json"},"TerrainMaterials":{"materials":[{}]}}},
        \\{"id":2,"name":"Beside","components":{"Terrain":{"heightmap":"land.r16"},"Material":{"shader":"assets/shaders/soil.wgsl"},"TerrainMaterials":{"materials":[{}]}}}]}
    );
    var registry = try builtinRegistry();
    defer registry.deinit();
    const diagnostics = try validate.validateProject(allocator, &project, &registry);
    defer validate.freeDiagnostics(allocator, diagnostics);
    try std.testing.expect(mentions(diagnostics, .warn, "\"File\" (id 1): the terrain shader overrides TerrainMaterials"));
    try std.testing.expect(mentions(diagnostics, .warn, "\"Beside\" (id 2): the terrain shader overrides TerrainMaterials"));
}

test "ModelScatter check identifies a missing file and a truncated file without refusing the scene" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const root = try std.fs.path.join(allocator, &.{ sandbox.path(), "proj" });
    defer allocator.free(root);
    var project = try Project.createWithOptions(allocator, root, "empty", "Check", .{ .git = false });
    defer project.deinit();
    try project.writeFile("assets/cut.places", "ZPLC");
    try project.writeFile("scenes/main.json",
        \\{"zigame_scene":1,"entities":[
        \\{"id":0,"components":{"Camera":{},"Transform":{}}},
        \\{"id":1,"components":{"ModelScatter":{"mesh":"assets/tree.glb","places":"assets/cut.places"}}},
        \\{"id":2,"components":{"ModelScatter":{"mesh":"assets/tree.glb","places":"assets/missing.places"}}}]}
    );
    var registry = try builtinRegistry();
    defer registry.deinit();
    const diagnostics = try validate.validateProject(allocator, &project, &registry);
    defer validate.freeDiagnostics(allocator, diagnostics);
    try std.testing.expect(mentions(diagnostics, .err, "cannot read ModelScatter.places \"assets/missing.places\""));
    try std.testing.expect(mentions(diagnostics, .err, "invalid ModelScatter.places \"assets/cut.places\" (ShortHeader)"));
}

test "Fur reports missing, unsafe and differently sized maps by field" {
    const diagnostics = try checkScene(
        \\{"id":1,"name":"Coat","components":{"MeshRenderer":{"mesh":"sphere"},"Fur":{"shape_map":"assets/missing.png","color_map":"assets/../bad.png","region_map":"assets/absent.png"}}}
    );
    defer validate.freeDiagnostics(allocator, diagnostics);
    try std.testing.expect(mentions(diagnostics, .err, "cannot read Fur.shape_map assets/missing.png"));
    try std.testing.expect(mentions(diagnostics, .err, "Fur.color_map needs a PNG under assets/"));
    try std.testing.expect(mentions(diagnostics, .err, "cannot read Fur.region_map assets/absent.png"));
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const root = try std.fs.path.join(allocator, &.{ sandbox.path(), "proj" });
    defer allocator.free(root);
    var project = try Project.createWithOptions(allocator, root, "empty", "Check", .{ .git = false });
    defer project.deinit();
    const png = @import("../image/png.zig");
    const small = try png.encodeRgba(allocator, 1, 1, &.{ 1, 2, 3, 4 });
    defer allocator.free(small);
    const large = try png.encodeRgba(allocator, 2, 1, &.{ 1, 2, 3, 4, 5, 6, 7, 8 });
    defer allocator.free(large);
    try project.writeFile("assets/shape.png", small);
    try project.writeFile("assets/dye.png", large);
    const labels = try png.encodeRgba(allocator, 2, 1, &.{ 1, 1, 1, 255, 255, 255, 255, 255 });
    defer allocator.free(labels);
    try project.writeFile("assets/labels.png", labels);
    const model = try @import("../assets/fixtures.zig").twoNodeGltf(allocator);
    defer allocator.free(model);
    try project.writeFile("assets/animal.gltf", model);
    try project.writeFile("scenes/main.json",
        \\{"zigame_scene":1,"entities":[{"id":1,"name":"Coat","components":{"MeshRenderer":{"mesh":"assets/animal.gltf"},"Fur":{"part":"MissingEar","shape_map":"assets/shape.png","color_map":"assets/dye.png","region_map":"assets/labels.png","tip_tint":[1.3,1.28,1.26,1]}}}]}
    );
    var registry = try builtinRegistry();
    defer registry.deinit();
    const mismatch = try validate.validateProject(allocator, &project, &registry);
    defer validate.freeDiagnostics(allocator, mismatch);
    try std.testing.expect(mentions(mismatch, .err, "Fur.region_map (2x1) must match"));
    try std.testing.expect(mentions(mismatch, .err, "Fur.part"));
    try std.testing.expect(mentions(mismatch, .err, "has no node named \"MissingEar\""));
    try std.testing.expect(mentions(mismatch, .err, "Fur.color_map (2x1) must match Fur.shape_map (1x1)"));
}

test "a Water's own shader is held to its contract, and a pool that follows no water is named" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const root = try std.fs.path.join(allocator, &.{ sandbox.path(), "proj" });
    defer allocator.free(root);
    var project = try Project.createWithOptions(allocator, root, "empty", "Check", .{ .git = false });
    defer project.deinit();
    try project.writeFile("assets/shaders/sea.wgsl", "fn water_height(at: vec2<f32>) -> f32 { return sin(at.x); }\n");
    try project.writeFile("assets/shaders/wrong.wgsl", "// a sea\nfn water(in: Water) -> vec3<f32> { return in.color; }\n");
    try project.writeFile("scenes/main.json",
        \\{"zigame_scene":1,"entities":[
        \\{"id":0,"components":{"Camera":{},"Transform":{}}},
        \\{"id":1,"name":"Good","components":{"Transform":{},"Water":{"clarity":2,"shader":"assets/shaders/sea.wgsl"},"Buoyancy":{"follow_water":true}}},
        \\{"id":2,"name":"Wrong","components":{"Transform":{},"Water":{"clarity":2,"shader":"assets/shaders/wrong.wgsl","shader_texture1":"assets/none.png"}}},
        \\{"id":3,"name":"Flat","components":{"Transform":{},"Water":{"shader":"assets/shaders/sea.wgsl"}}},
        \\{"id":4,"name":"Lost","components":{"Transform":{},"Water":{"clarity":2,"shader":"assets/shaders/none.wgsl"}}},
        \\{"id":5,"name":"Pool","components":{"Transform":{},"Buoyancy":{"follow_water":true}}}]}
    );
    var registry = try builtinRegistry();
    defer registry.deinit();
    const diagnostics = try validate.validateProject(allocator, &project, &registry);
    defer validate.freeDiagnostics(allocator, diagnostics);
    var wrong: usize = 0;
    for (diagnostics) |one| {
        if (std.mem.eql(u8, one.path orelse "", "assets/shaders/wrong.wgsl")) {
            wrong += 1;
            try std.testing.expectEqual(@as(?u32, 2), one.line);
        }
        try std.testing.expect(std.mem.indexOf(u8, one.message, "\"Good\"") == null);
    }
    try std.testing.expectEqual(@as(usize, 1), wrong);
    try std.testing.expect(mentions(diagnostics, .err, "Water.shader_texture1"));
    try std.testing.expect(mentions(diagnostics, .err, "\"Lost\" (id 4): Water.shader \"assets/shaders/none.wgsl\" does not exist"));
    try std.testing.expect(mentions(diagnostics, .warn, "\"Flat\" (id 3): Water.shader draws nothing while Water.clarity is 0"));
    try std.testing.expect(mentions(diagnostics, .warn, "\"Pool\" (id 5): Buoyancy.follow_water needs a Water"));
}
