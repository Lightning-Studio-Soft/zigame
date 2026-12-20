//! `zigame check` on `AnimationLayers`, through the real `validateProject`:
//! an unknown bone, clip or reference is named with the nearest real one, a
//! layer that does nothing is an error and one that half works a warning, and
//! a good scene raises nothing.
const std = @import("std");
const project_mod = @import("project.zig");
const validate = @import("validate.zig");
const registry_mod = @import("../ecs/component_registry.zig");
const components = @import("../components/mod.zig");
const puppet = @import("../animation/puppet_fixture.zig");

const Project = project_mod.Project;
const allocator = std.testing.allocator;

/// What `zigame check` says about a scene whose puppet has these layers (the
/// JSON rows), only the lines that speak of layers.
fn checkLayers(rows: []const u8, mesh: []const u8) ![]validate.Diagnostic {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const base = buffer[0..try tmp.dir.realPath(std.testing.io, &buffer)];
    const root = try std.fs.path.join(allocator, &.{ base, "proj" });
    defer allocator.free(root);
    var project = try Project.createWithOptions(allocator, root, "empty", "Check", .{ .git = false });
    defer project.deinit();
    const glb = try puppet.puppetGlb(allocator);
    defer allocator.free(glb);
    try project.writeFile("assets/puppet.glb", glb);
    const scene = try std.fmt.allocPrint(allocator,
        \\{{"zigame_scene": 1, "entities": [{{"id": 0, "name": "Camera", "components": {{"Transform": {{}}, "Camera": {{}}}}}},
        \\{{"id": 1, "name": "Hero", "components": {{"Transform": {{}}, "MeshRenderer": {{"mesh": "{s}"}},
        \\"Animator": {{"clip": "Walk"}}, "AnimationLayers": {{"layers": [{s}]}}}}}},
        \\{{"id": 2, "name": "Aim", "parent": 1, "components": {{"Transform": {{}}, "BlendTree": {{"name": "Aiming", "motions": [{{"clip": "Point"}}]}}}}}}]}}
    , .{ mesh, rows });
    defer allocator.free(scene);
    try project.writeFile("scenes/main.json", scene);
    var registry = registry_mod.ComponentRegistry.init(allocator);
    defer registry.deinit();
    try components.registerBuiltins(&registry);
    return validate.validateProject(allocator, &project, &registry);
}

fn expectOnly(rows: []const u8, severity: validate.Severity, message: []const u8) !void {
    const diagnostics = try checkLayers(rows, "assets/puppet.glb");
    defer validate.freeDiagnostics(allocator, diagnostics);
    var found: usize = 0;
    for (diagnostics) |diagnostic| {
        if (std.mem.indexOf(u8, diagnostic.message, "layer") == null and std.mem.indexOf(u8, diagnostic.message, "Layer") == null) continue;
        try std.testing.expectEqualStrings(message, diagnostic.message);
        try std.testing.expectEqual(severity, diagnostic.severity);
        try std.testing.expectEqualStrings("scenes/main.json", diagnostic.path orelse "");
        found += 1;
    }
    try std.testing.expectEqual(@as(usize, 1), found);
}

fn expectNothing(rows: []const u8) !void {
    const diagnostics = try checkLayers(rows, "assets/puppet.glb");
    defer validate.freeDiagnostics(allocator, diagnostics);
    for (diagnostics) |diagnostic| {
        std.debug.print("{s}\n", .{diagnostic.message});
    }
    try std.testing.expectEqual(@as(usize, 0), diagnostics.len);
}

test "layer check: a clip, a child's tree, an empty clip and a list with bones left out raise nothing" {
    try expectNothing(
        \\{"name": "Arms", "clip": "Slash", "bones": "Spine, -Head"},
        \\{"name": "Aim", "clip": "Aiming", "bones": "Arm"},
        \\{"name": "Waiting", "clip": "", "bones": "Arm"},
        \\{"name": "Kick", "clip": "Recoil", "mode": "additive", "reference": "Stand"},
        \\{"clip": "Point"}, {"clip": "Point"}
    );
}

test "layer check: an unknown bone is named with the nearest real one" {
    try expectOnly(
        \\{"name": "Arms", "clip": "Slash", "bones": "spine"}
    , .err,
        \\"Hero" (id 1): layer "Arms" names the bone "spine", which assets/puppet.glb does not have (did you mean "Spine"?); the layer moves nothing
    );
    // One of two is there: it plays, on less than it says.
    try expectOnly(
        \\{"name": "Arms", "clip": "Slash", "bones": "Arm, Spnie"}
    , .warn,
        \\"Hero" (id 1): layer "Arms" names the bone "Spnie", which assets/puppet.glb does not have (did you mean "Spine"?)
    );
    // Nothing close: no guess.
    try expectOnly(
        \\{"clip": "Slash", "bones": "-Antenna"}
    , .warn,
        \\"Hero" (id 1): layer 1 names the bone "Antenna", which assets/puppet.glb does not have
    );
}

test "layer check: an unknown clip does nothing, an unknown reference falls back" {
    try expectOnly(
        \\{"name": "Arms", "clip": "Slahs"}
    , .err,
        \\"Hero" (id 1): layer "Arms" plays "Slahs", which is no clip of assets/puppet.glb and no BlendTree on this entity or a child of it (did you mean "Slash"?); the layer does nothing
    );
    try expectOnly(
        \\{"name": "Kick", "clip": "Recoil", "mode": "additive", "reference": "stand"}
    , .warn,
        \\"Hero" (id 1): layer "Kick" measures from "stand", which is no clip of assets/puppet.glb (did you mean "Stand"?); it measures from its own first frame
    );
}

test "layer check: a clip that moves none of its bones, two layers of one name, no skeleton" {
    try expectOnly(
        \\{"name": "Arms", "clip": "Point", "bones": "Leg"}
    , .warn,
        \\"Hero" (id 1): layer "Arms" plays "Point", which moves none of its bones ("Leg"); nothing of it shows
    );
    try expectOnly(
        \\{"name": "Arms", "clip": "Point"}, {"name": "Arms", "clip": "Slash"}
    , .warn,
        \\"Hero" (id 1): AnimationLayers has two layers called "Arms"; a script finds the first
    );
    const cube = try checkLayers(
        \\{"name": "Arms", "clip": "Point"}
    , "cube");
    defer validate.freeDiagnostics(allocator, cube);
    var found: usize = 0;
    for (cube) |diagnostic| {
        if (std.mem.indexOf(u8, diagnostic.message, "AnimationLayers has no skeleton to move") != null) found += 1;
    }
    try std.testing.expectEqual(@as(usize, 1), found);
}
