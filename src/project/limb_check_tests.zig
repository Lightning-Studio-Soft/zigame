//! `zigame check` on `LimbIk`, through the real `validateProject`: an unknown
//! end bone, finger, body or look bone is named with the nearest real one, a
//! limb that does nothing is an error and one that half works a warning, and
//! a good scene raises nothing.
const std = @import("std");
const project_mod = @import("project.zig");
const validate = @import("validate.zig");
const registry_mod = @import("../ecs/component_registry.zig");
const components = @import("../components/mod.zig");
const climb = @import("../animation/climb_fixture.zig");

const Project = project_mod.Project;
const allocator = std.testing.allocator;

/// What `zigame check` says about a scene whose climber has this `LimbIk`
/// (its JSON body), only the lines that speak of limbs.
fn checkLimbs(body: []const u8, mesh: []const u8) ![]validate.Diagnostic {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const base = buffer[0..try tmp.dir.realPath(std.testing.io, &buffer)];
    const root = try std.fs.path.join(allocator, &.{ base, "proj" });
    defer allocator.free(root);
    var project = try Project.createWithOptions(allocator, root, "empty", "Check", .{ .git = false });
    defer project.deinit();
    const glb = try climb.climberGlb(allocator);
    defer allocator.free(glb);
    try project.writeFile("assets/climber.glb", glb);
    const scene = try std.fmt.allocPrint(allocator,
        \\{{"zigame_scene": 1, "entities": [{{"id": 0, "name": "Camera", "components": {{"Transform": {{}}, "Camera": {{}}}}}},
        \\{{"id": 1, "name": "Climber", "components": {{"Transform": {{}}, "MeshRenderer": {{"mesh": "{s}"}},
        \\"LimbIk": {{{s}}}}}}}]}}
    , .{ mesh, body });
    defer allocator.free(scene);
    try project.writeFile("scenes/main.json", scene);
    var registry = registry_mod.ComponentRegistry.init(allocator);
    defer registry.deinit();
    try components.registerBuiltins(&registry);
    return validate.validateProject(allocator, &project, &registry);
}

fn speaksOfLimbs(message: []const u8) bool {
    return std.mem.indexOf(u8, message, "limb") != null or std.mem.indexOf(u8, message, "LimbIk") != null;
}

fn expectOnly(body: []const u8, severity: validate.Severity, message: []const u8) !void {
    const diagnostics = try checkLimbs(body, "assets/climber.glb");
    defer validate.freeDiagnostics(allocator, diagnostics);
    var found: usize = 0;
    for (diagnostics) |diagnostic| {
        if (!speaksOfLimbs(diagnostic.message)) continue;
        try std.testing.expectEqualStrings(message, diagnostic.message);
        try std.testing.expectEqual(severity, diagnostic.severity);
        try std.testing.expectEqualStrings("scenes/main.json", diagnostic.path orelse "");
        found += 1;
    }
    try std.testing.expectEqual(@as(usize, 1), found);
}

test "limb check: four limbs with fingers, a body and a look raise nothing" {
    const diagnostics = try checkLimbs(
        \\"limbs": [{"name": "LeftHand", "bone": "LeftHand", "fingers": "LeftIndex1, LeftMiddle1, LeftRing1, LeftPinky1, LeftThumb1"},
        \\          {"name": "RightHand", "bone": "RightHand"}, {"name": "LeftFoot", "bone": "LeftFoot"},
        \\          {"name": "Head", "bone": "Head", "bends": 3, "limits": true}],
        \\"body": "Hips", "look_bones": "Neck 30, Head 50, LeftEye 25, RightEye 25", "look_weight": 1
    , "assets/climber.glb");
    defer validate.freeDiagnostics(allocator, diagnostics);
    for (diagnostics) |diagnostic| std.debug.print("{s}\n", .{diagnostic.message});
    try std.testing.expectEqual(@as(usize, 0), diagnostics.len);
}

test "limb check: an unknown end bone does nothing and is named with the nearest real one" {
    try expectOnly(
        \\"limbs": [{"name": "LeftHand", "bone": "lefthand"}]
    , .err,
        \\"Climber" (id 1): limb "LeftHand" ends at the bone "lefthand", which assets/climber.glb does not have (did you mean "LeftHand"?); the limb does nothing
    );
    try expectOnly(
        \\"limbs": [{"bone": ""}]
    , .err,
        \\"Climber" (id 1): limb 1 names no bone; it does nothing
    );
    // The neck has three bones above it: six bends ask for more.
    try expectOnly(
        \\"limbs": [{"name": "Head", "bone": "Neck", "bends": 6}]
    , .err,
        \\"Climber" (id 1): limb "Head" bends 6 bones above "Neck", which has fewer in assets/climber.glb; the limb does nothing
    );
}

test "limb check: an unknown finger, body or look bone is a warning that names the real one" {
    try expectOnly(
        \\"limbs": [{"name": "LeftHand", "bone": "LeftHand", "fingers": "LeftIndex1, LeftMidle1"}]
    , .warn,
        \\"Climber" (id 1): limb "LeftHand" closes the finger "LeftMidle1", which assets/climber.glb does not have (did you mean "LeftMiddle1"?)
    );
    try expectOnly(
        \\"limbs": [{"name": "LeftHand", "bone": "LeftHand"}], "body": "Hip"
    , .warn,
        \\"Climber" (id 1): LimbIk moves the body by "Hip", which assets/climber.glb does not have (did you mean "Hips"?); the body stays where the clip has it
    );
    try expectOnly(
        \\"look_bones": "Neck 30, Haed 50"
    , .warn,
        \\"Climber" (id 1): LimbIk looks with the bone "Haed", which assets/climber.glb does not have (did you mean "Head"?)
    );
    try expectOnly(
        \\"look_weight": 1
    , .warn,
        \\"Climber" (id 1): LimbIk looks at something with no look_bones to turn ("Neck 30, Head 50, LeftEye 25, RightEye 25")
    );
}

test "limb check: joint limits are of a chain longer than an arm" {
    try expectOnly(
        \\"limbs": [{"name": "LeftHand", "bone": "LeftHand", "limits": true}]
    , .warn,
        \\"Climber" (id 1): limb "LeftHand" bends 2 bones, which `limits` does nothing for: an elbow or a knee is a hinge by itself, and `limits` is for a chain of 3 or more
    );
}

test "limb check: two limbs of one name or one bone, and no skeleton" {
    try expectOnly(
        \\"limbs": [{"name": "Hand", "bone": "LeftHand"}, {"name": "Hand", "bone": "RightHand"}]
    , .warn,
        \\"Climber" (id 1): LimbIk has two limbs called "Hand"; a script finds the first
    );
    try expectOnly(
        \\"limbs": [{"name": "Hand", "bone": "LeftHand"}, {"name": "Grip", "bone": "LeftHand"}]
    , .warn,
        \\"Climber" (id 1): LimbIk bends "LeftHand" twice; the later limb wins
    );
    const cube = try checkLimbs(
        \\"limbs": [{"name": "Hand", "bone": "LeftHand"}]
    , "cube");
    defer validate.freeDiagnostics(allocator, cube);
    var found: usize = 0;
    for (cube) |diagnostic| {
        if (std.mem.indexOf(u8, diagnostic.message, "LimbIk has no skeleton to bend") != null) found += 1;
    }
    try std.testing.expectEqual(@as(usize, 1), found);
}
