//! `zigame check` on body files, through the real `validateProject`: a fitted
//! body raises nothing, and each way to get one wrong is named with its line.
const std = @import("std");
const project_mod = @import("project.zig");
const validate = @import("validate.zig");
const registry_mod = @import("../ecs/component_registry.zig");
const components = @import("../components/mod.zig");
const math = @import("../math/vec.zig");
const climb = @import("../animation/climb_fixture.zig");
const body_fit = @import("../physics/body_fit.zig");
const skeleton_body = @import("../physics/skeleton_body.zig");

const Project = project_mod.Project;
const allocator = std.testing.allocator;

/// A file to put in the project.
const File = struct { path: []const u8, text: []const u8 };

/// What `zigame check` says of a project with the climber, this sidecar for it
/// and these files: only the lines about files under assets/.
fn checkFiles(files: []const File) ![]validate.Diagnostic {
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
    for (files) |file| try project.writeFile(file.path, file.text);
    var registry = registry_mod.ComponentRegistry.init(allocator);
    defer registry.deinit();
    try components.registerBuiltins(&registry);
    return validate.validateProject(allocator, &project, &registry);
}

/// The one thing said about `path`.
fn expectOnly(files: []const File, path: []const u8, severity: validate.Severity, line: ?u32, message: []const u8) !void {
    const diagnostics = try checkFiles(files);
    defer validate.freeDiagnostics(allocator, diagnostics);
    var found: usize = 0;
    for (diagnostics) |diagnostic| {
        if (!std.mem.eql(u8, diagnostic.path orelse "", path)) continue;
        try std.testing.expectEqualStrings(message, diagnostic.message);
        try std.testing.expectEqual(severity, diagnostic.severity);
        try std.testing.expectEqual(line, diagnostic.line);
        found += 1;
    }
    try std.testing.expectEqual(@as(usize, 1), found);
}

/// The climber's body as `zigame body make` writes it, scaled as the settings say.
fn fitted(scale: f32) ![]u8 {
    var model = try climb.climberModel(allocator);
    defer model.deinit();
    const body = try body_fit.fit(allocator, &model, math.scaling(scale, scale, scale), .{});
    return skeleton_body.encode(allocator, &body);
}

test "body check: a body as it is fitted raises nothing, on a model brought in at another size too" {
    for ([_]f32{ 1, 2.5 }) |scale| {
        const text = try fitted(scale);
        defer allocator.free(text);
        var settings_buffer: [64]u8 = undefined;
        const settings = try std.fmt.bufPrint(&settings_buffer, "{{\"scale\": {d}}}", .{scale});
        const diagnostics = try checkFiles(&.{
            .{ .path = "assets/climber.glb.body.json", .text = text },
            .{ .path = "assets/climber.glb.import.json", .text = settings },
        });
        defer validate.freeDiagnostics(allocator, diagnostics);
        for (diagnostics) |diagnostic| std.debug.print("{s}: {s}\n", .{ diagnostic.path orelse "", diagnostic.message });
        try std.testing.expectEqual(@as(usize, 0), diagnostics.len);
    }
}

test "body check: a bone the model lacks and a weight that makes no sense are named with their lines" {
    const path = "assets/climber.glb.body.json";
    try expectOnly(&.{.{ .path = path, .text =
        \\{
        \\  "parts": [
        \\    {"bone": "Hips", "shape": "box", "from": [0, 0.93, 0], "to": [0, 1.07, 0], "width": 0.28, "depth": 0.18, "mass": 9},
        \\    {"bone": "LeftTigh", "from": [0.1, 0.9, 0], "to": [0.1, 0.55, 0], "radius": 0.06, "mass": 7}
        \\  ]
        \\}
    }}, path, .err, 4, "the model has no bone \"LeftTigh\" (did you mean \"LeftThigh\"?): its part is left out");
    try expectOnly(&.{.{ .path = path, .text =
        \\{
        \\  "parts": [
        \\    {"bone": "Hips", "shape": "box", "from": [0, 0.93, 0], "to": [0, 1.07, 0], "width": 0.28, "depth": 0.18, "mass": 9},
        \\    {"bone": "LeftThigh", "from": [0.1, 0.9, 0], "to": [0.1, 0.55, 0], "radius": 0.06, "mass": 700}
        \\  ]
        \\}
    }}, path, .warn, 4, "\"LeftThigh\" weighs 700.00 kg and \"Hips\" above it 9.00 kg: more than twenty times apart, and the joint gives");
}

test "body check: a file that does not read, one with no model, one with no skeleton, one with nothing in it" {
    const path = "assets/climber.glb.body.json";
    try expectOnly(&.{.{ .path = path, .text = "{\"parts\": [{\"bone\": \"Hips\", \"mas\": 3}]}" }}, path, .err, null, "SkeletonBody.parts[0] has no field \"mas\"");
    try expectOnly(&.{.{ .path = path, .text = "{\"parts\": []}" }}, path, .err, null, "the body has no parts: write it again with zigame body <dir> make assets/climber.glb");
    const lost = "assets/gone.glb.body.json";
    try expectOnly(&.{.{ .path = lost, .text = "{\"parts\": []}" }}, lost, .warn, null, "there is no assets/gone.glb for this to be the body of");
    const stray = "assets/hero.body.json";
    try expectOnly(&.{.{ .path = stray, .text = "{\"parts\": []}" }}, stray, .warn, null, "a body goes beside its model and is called after it, like assets/hero.glb.body.json");
    const crate = "assets/crate.gltf";
    try expectOnly(&.{
        .{ .path = crate, .text = "{\"asset\": {\"version\": \"2.0\"}, \"nodes\": [{\"name\": \"Crate\"}], \"scenes\": [{\"nodes\": [0]}]}" },
        .{ .path = crate ++ ".body.json", .text = "{\"parts\": []}" },
    }, crate ++ ".body.json", .err, null, "assets/crate.gltf has no skeleton, so there are no bones for these parts to move");
}
