//! `zigame check` on the Phase 22 components, through the real
//! `validateProject`: an outline with nothing to outline, a face with no
//! map or a PBR material, a shader that is missing or breaks the contract
//! (named with its line), a ramp that is not a PNG, a LUT that is not one —
//! and a correct scene raises nothing about any of them.
const std = @import("std");
const project_mod = @import("project.zig");
const validate = @import("validate.zig");
const registry_mod = @import("../ecs/component_registry.zig");
const components = @import("../components/mod.zig");
const toon_fixtures = @import("../assets/toon_fixtures.zig");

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

fn mentions(diagnostics: []const validate.Diagnostic, severity: validate.Severity, fragment: []const u8) bool {
    for (diagnostics) |diagnostic| {
        if (diagnostic.severity == severity and std.mem.indexOf(u8, diagnostic.message, fragment) != null) return true;
    }
    return false;
}

fn mentionsAt(diagnostics: []const validate.Diagnostic, path_fragment: []const u8, line: ?u32, fragment: []const u8) bool {
    for (diagnostics) |diagnostic| {
        if (std.mem.indexOf(u8, diagnostic.path orelse "", path_fragment) == null) continue;
        if (line != null and diagnostic.line != line) continue;
        if (std.mem.indexOf(u8, diagnostic.message, fragment) != null) return true;
    }
    return false;
}

/// One file the sandbox project holds beside its scene.
const Extra = struct { path: []const u8, data: []const u8 };

/// The diagnostics `zigame check` gives a project whose one scene holds
/// `entities_json`, with `extras` written under the project first.
fn checkScene(entities_json: []const u8, extras: []const Extra) ![]validate.Diagnostic {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const root = try std.fs.path.join(allocator, &.{ sandbox.path(), "proj" });
    defer allocator.free(root);
    var project = try Project.createWithOptions(allocator, root, "empty", "Check", .{ .git = false });
    defer project.deinit();
    for (extras) |extra| try project.writeFile(extra.path, extra.data);
    const scene = try std.fmt.allocPrint(allocator, "{{\"zigame_scene\": 1, \"entities\": [{{\"id\": 0, \"name\": \"Camera\", \"components\": {{\"Transform\": {{}}, \"Camera\": {{}}}}}}, {s}]}}", .{entities_json});
    defer allocator.free(scene);
    try project.writeFile("scenes/main.json", scene);
    var registry = registry_mod.ComponentRegistry.init(allocator);
    defer registry.deinit();
    try components.registerBuiltins(&registry);
    return validate.validateProject(allocator, &project, &registry);
}

test "an Outline with no MeshRenderer, or vertex alpha on a primitive, is named" {
    const diagnostics = try checkScene(
        \\{"id": 1, "name": "Ghost", "components": {"Transform": {}, "Outline": {}}},
        \\{"id": 2, "name": "Crate", "components": {"Transform": {}, "MeshRenderer": {"mesh": "cube"}, "Outline": {"vertex_alpha_width": true}}},
        \\{"id": 3, "name": "Fine", "components": {"Transform": {}, "MeshRenderer": {"mesh": "cube"}, "Outline": {}}}
    , &.{});
    defer validate.freeDiagnostics(allocator, diagnostics);
    try std.testing.expect(mentions(diagnostics, .warn, "\"Ghost\" (id 1): an Outline without a MeshRenderer draws nothing"));
    try std.testing.expect(mentions(diagnostics, .warn, "\"Crate\" (id 2): Outline.vertex_alpha_width on the primitive \"cube\""));
    try std.testing.expect(!mentions(diagnostics, .warn, "\"Fine\" (id 3)"));
}

test "a FaceShading with a missing map, a PBR material, no mesh or a dead head is named" {
    const face = try toon_fixtures.faceShadowPng(allocator, 8);
    defer allocator.free(face);
    const diagnostics = try checkScene(
        \\{"id": 1, "name": "Lost", "components": {"Transform": {}, "MeshRenderer": {"mesh": "sphere"}, "Material": {"model": "toon"}, "FaceShading": {"texture": "assets/none.png"}}},
        \\{"id": 2, "name": "Flat", "components": {"Transform": {}, "MeshRenderer": {"mesh": "sphere"}, "FaceShading": {"texture": "assets/face.png"}}},
        \\{"id": 3, "name": "Bodiless", "components": {"Transform": {}, "Material": {"model": "toon"}, "FaceShading": {"texture": "assets/face.png"}}},
        \\{"id": 4, "name": "Headless", "components": {"Transform": {}, "MeshRenderer": {"mesh": "sphere"}, "Material": {"model": "toon"}, "FaceShading": {"texture": "assets/face.png", "head": 77}}},
        \\{"id": 5, "name": "Fine", "components": {"Transform": {}, "MeshRenderer": {"mesh": "sphere"}, "Material": {"model": "toon"}, "FaceShading": {"texture": "assets/face.png"}}}
    , &.{.{ .path = "assets/face.png", .data = face }});
    defer validate.freeDiagnostics(allocator, diagnostics);
    try std.testing.expect(mentions(diagnostics, .err, "\"Lost\" (id 1): FaceShading.texture \"assets/none.png\" does not exist"));
    try std.testing.expect(mentions(diagnostics, .warn, "\"Flat\" (id 2): FaceShading needs a Material with model toon"));
    try std.testing.expect(mentions(diagnostics, .warn, "\"Bodiless\" (id 3): FaceShading without a MeshRenderer"));
    try std.testing.expect(mentions(diagnostics, .warn, "\"Headless\" (id 4): FaceShading.head names entity 77"));
    try std.testing.expect(!mentions(diagnostics, .warn, "\"Fine\" (id 5)"));
    try std.testing.expect(!mentions(diagnostics, .err, "\"Fine\" (id 5)"));
}

test "a Material's shader: missing, not .wgsl, breaking the contract (with its line), or fine" {
    const diagnostics = try checkScene(
        \\{"id": 1, "name": "Missing", "components": {"Transform": {}, "MeshRenderer": {"mesh": "cube"}, "Material": {"shader": "assets/shaders/none.wgsl"}}},
        \\{"id": 2, "name": "NotWgsl", "components": {"Transform": {}, "MeshRenderer": {"mesh": "cube"}, "Material": {"shader": "assets/shaders/x.png"}}},
        \\{"id": 3, "name": "Breach", "components": {"Transform": {}, "MeshRenderer": {"mesh": "cube"}, "Material": {"shader": "assets/shaders/bound.wgsl"}}},
        \\{"id": 4, "name": "Fine", "components": {"Transform": {}, "MeshRenderer": {"mesh": "cube"}, "Material": {"shader": "assets/shaders/stripes.wgsl"}}},
        \\{"id": 5, "name": "Ramped", "components": {"Transform": {}, "MeshRenderer": {"mesh": "cube"}, "Material": {"model": "toon", "ramp_texture": "assets/ramp.txt"}}}
    , &.{
        .{ .path = "assets/shaders/stripes.wgsl", .data = toon_fixtures.stripes_wgsl },
        .{ .path = "assets/shaders/bound.wgsl", .data = "fn surface(in: Surface) -> vec4<f32> { return vec4<f32>(1.0); }\n\n@group(0) @binding(9) var mine: texture_2d<f32>;\n" },
    });
    defer validate.freeDiagnostics(allocator, diagnostics);
    try std.testing.expect(mentions(diagnostics, .err, "\"Missing\" (id 1): Material.shader \"assets/shaders/none.wgsl\" does not exist"));
    try std.testing.expect(mentions(diagnostics, .err, "\"NotWgsl\" (id 2): Material.shader \"assets/shaders/x.png\" is not a .wgsl"));
    try std.testing.expect(mentionsAt(diagnostics, "bound.wgsl", 3, "may not declare bindings"));
    try std.testing.expect(!mentions(diagnostics, .err, "\"Fine\" (id 4)"));
    try std.testing.expect(mentions(diagnostics, .err, "\"Ramped\" (id 5): Material.ramp_texture \"assets/ramp.txt\" is not a .png, .jpg or .jpeg"));
}

test "a material FILE's shader is checked like an inline one" {
    const diagnostics = try checkScene(
        \\{"id": 1, "name": "Worn", "components": {"Transform": {}, "MeshRenderer": {"mesh": "cube", "material": "assets/materials/custom.json"}}}
    , &.{
        .{ .path = "assets/materials/custom.json", .data = "{\"shader\": \"assets/shaders/missing.wgsl\"}" },
    });
    defer validate.freeDiagnostics(allocator, diagnostics);
    try std.testing.expect(mentions(diagnostics, .err, "Material.shader \"assets/shaders/missing.wgsl\" does not exist"));
}

test "a mistake inside a file is told once, however many things use the file" {
    const diagnostics = try checkScene(
        \\{"id": 1, "name": "Crate", "components": {"Transform": {}, "MeshRenderer": {"mesh": "cube"}, "Material": {"shader": "assets/shaders/bound.wgsl"}}},
        \\{"id": 2, "name": "Barrel", "components": {"Transform": {}, "MeshRenderer": {"mesh": "cylinder"}, "Material": {"shader": "assets/shaders/bound.wgsl"}}},
        \\{"id": 3, "name": "Wall", "components": {"Transform": {}, "MeshRenderer": {"mesh": "cube", "material": "assets/materials/bound.json"}}},
        \\{"id": 4, "name": "Gate", "components": {"Transform": {}, "MeshRenderer": {"mesh": "cube", "material": "assets/materials/torn.json"}}},
        \\{"id": 5, "name": "Door", "components": {"Transform": {}, "MeshRenderer": {"mesh": "cube", "material": "assets/materials/torn.json"}}},
        \\{"id": 6, "name": "Roof", "components": {"Transform": {}, "MeshRenderer": {"mesh": "cube", "material": "assets/materials/lost.json"}}},
        \\{"id": 7, "name": "Floor", "components": {"Transform": {}, "MeshRenderer": {"mesh": "cube", "material": "assets/materials/lost.json"}}},
        \\{"id": 8, "name": "Day", "components": {"Transform": {}, "Camera": {"priority": 3}, "PostProcess": {"lut": "assets/looks/broken.cube"}}},
        \\{"id": 9, "name": "Night", "components": {"Transform": {}, "Camera": {"priority": 2}, "PostProcess": {"lut": "assets/looks/broken.cube"}}},
        \\{"id": 10, "name": "Lamp", "components": {"Transform": {}, "MeshRenderer": {"mesh": "sphere"}, "Material": {"shader": "assets/shaders/none.wgsl"}}},
        \\{"id": 11, "name": "Moon", "components": {"Transform": {}, "MeshRenderer": {"mesh": "sphere"}, "Material": {"shader": "assets/shaders/none.wgsl"}}}
    , &.{
        .{ .path = "assets/shaders/bound.wgsl", .data = "@group(0) @binding(9) var mine: texture_2d<f32>;\nfn surface(in: Surface) -> vec4<f32> { return vec4<f32>(1.0); }\n" },
        .{ .path = "assets/materials/bound.json", .data = "{\"shader\": \"assets/shaders/bound.wgsl\"}" },
        .{ .path = "assets/materials/torn.json", .data = "{\"roughness\": " },
        .{ .path = "assets/materials/lost.json", .data = "{\"shader\": \"assets/shaders/none.wgsl\"}" },
        .{ .path = "assets/looks/broken.cube", .data = "LUT_3D_SIZE 2\n0 0 0\n1 0 zero\n" },
    });
    defer validate.freeDiagnostics(allocator, diagnostics);
    const cases = [_]struct { path: []const u8, words: []const u8, times: usize }{
        .{ .path = "assets/shaders/bound.wgsl", .words = "may not declare bindings", .times = 1 },
        .{ .path = "assets/materials/torn.json", .words = "not a valid material", .times = 1 },
        .{ .path = "assets/materials/lost.json", .words = "\"assets/shaders/none.wgsl\" does not exist", .times = 1 },
        .{ .path = "assets/looks/broken.cube", .words = "not a .cube LUT", .times = 1 },
        // Each thing that names a file which is not there has a mistake of its own.
        .{ .path = "scenes/main.json", .words = "\"assets/shaders/none.wgsl\" does not exist", .times = 2 },
    };
    for (cases) |case| {
        var times: usize = 0;
        for (diagnostics) |diagnostic| {
            if (std.mem.eql(u8, diagnostic.path orelse "", case.path) and std.mem.indexOf(u8, diagnostic.message, case.words) != null) times += 1;
        }
        std.testing.expectEqual(case.times, times) catch |err| {
            std.debug.print("{s}: \"{s}\"\n", .{ case.path, case.words });
            return err;
        };
    }
}

test "a PostProcess LUT that is missing, not .cube or malformed is named with its line; a good one is not" {
    const warm = try toon_fixtures.warmCube(allocator, 4);
    defer allocator.free(warm);
    const diagnostics = try checkScene(
        \\{"id": 1, "name": "Missing", "components": {"Transform": {}, "Camera": {"priority": 5}, "PostProcess": {"lut": "assets/looks/none.cube"}}},
        \\{"id": 2, "name": "Png", "components": {"Transform": {}, "Camera": {"priority": 4}, "PostProcess": {"lut": "assets/looks/x.png"}}},
        \\{"id": 3, "name": "Broken", "components": {"Transform": {}, "Camera": {"priority": 3}, "PostProcess": {"lut": "assets/looks/broken.cube"}}},
        \\{"id": 4, "name": "Fine", "components": {"Transform": {}, "Camera": {"priority": 2}, "PostProcess": {"lut": "assets/looks/warm.cube"}}}
    , &.{
        .{ .path = "assets/looks/warm.cube", .data = warm },
        .{ .path = "assets/looks/broken.cube", .data = "LUT_3D_SIZE 2\n0 0 0\n1 0 zero\n" },
    });
    defer validate.freeDiagnostics(allocator, diagnostics);
    try std.testing.expect(mentions(diagnostics, .err, "\"Missing\" (id 1): PostProcess.lut \"assets/looks/none.cube\" does not exist"));
    try std.testing.expect(mentions(diagnostics, .err, "\"Png\" (id 2): PostProcess.lut \"assets/looks/x.png\" is not a .cube"));
    try std.testing.expect(mentionsAt(diagnostics, "broken.cube", 3, "not a number"));
    try std.testing.expect(!mentions(diagnostics, .err, "\"Fine\" (id 4)"));
}

test "screen shader check names the WGSL line and missing pictures even when a material uses the file" {
    const diagnostics = try checkScene(
        \\{"id":1,"name":"Both","components":{"MeshRenderer":{"mesh":"cube"},"Material":{"shader":"assets/shaders/shared.wgsl"}}},
        \\{"id":2,"name":"Lens","components":{"Camera":{},"PostProcess":{"shader":"assets/shaders/shared.wgsl","shader_texture1":"assets/a.png","shader_texture2":"assets/b.txt"}}},
        \\{"id":3,"name":"Other","components":{"Camera":{},"PostProcess":{"shader":"assets/shaders/bad.wgsl"}}},
        \\{"id":4,"name":"Good","components":{"Camera":{},"PostProcess":{"shader":"assets/shaders/good.wgsl","shader_values":[0.25,3]}}}
    , &.{
        .{ .path = "assets/shaders/shared.wgsl", .data = toon_fixtures.stripes_wgsl },
        .{ .path = "assets/shaders/bad.wgsl", .data = "\n@group (0) @binding(9) var mine: texture_2d<f32>;\n" },
        .{ .path = "assets/shaders/good.wgsl", .data = "fn screen(in: Screen) -> vec3f { return in.color; }" },
    });
    defer validate.freeDiagnostics(allocator, diagnostics);
    try std.testing.expect(mentionsAt(diagnostics, "shared.wgsl", 1, "no screen function"));
    try std.testing.expect(mentionsAt(diagnostics, "bad.wgsl", 2, "engine binds"));
    try std.testing.expect(mentions(diagnostics, .err, "PostProcess.shader_texture1"));
    try std.testing.expect(mentions(diagnostics, .err, "PostProcess.shader_texture2"));
    try std.testing.expect(!mentions(diagnostics, .err, "good.wgsl"));
}
