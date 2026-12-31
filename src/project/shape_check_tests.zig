//! `zigame check` on shapes, through the real `validateProject`: good ones raise
//! nothing, each way to get one wrong is named, and a project of 1.0 is told once of
//! a model it wears a part of.
const std = @import("std");
const Bench = @import("check_test_bench.zig").Bench;
const project_mod = @import("project.zig");
const validate = @import("validate.zig");
const components = @import("../components/mod.zig");
const face_fixture = @import("../assets/face_fixture.zig");

const Project = project_mod.Project;
const allocator = std.testing.allocator;

const Said = struct { severity: validate.Severity, words: []const u8 };

/// A scene with a face, and another of the same model, that wears `rows`.
fn sceneWith(comptime mesh: []const u8, comptime rows: []const u8) []const u8 {
    return "{\"zigame_scene\": 1, \"entities\": [{\"id\": 0, \"name\": \"Camera\", \"components\": {\"Transform\": {}, \"Camera\": {}}}," ++
        "{\"id\": 1, \"name\": \"Twin\", \"components\": {\"Transform\": {}, \"MeshRenderer\": {\"mesh\": \"assets/face.glb\"}}}," ++
        "{\"id\": 2, \"name\": \"Face\", \"components\": {\"Transform\": {}, \"MeshRenderer\": {\"mesh\": \"" ++ mesh ++ "\"}," ++
        "\"BlendShapes\": {\"shapes\": [" ++ rows ++ "]}}}]}";
}

/// What is said about shapes, of a project whose manifest has `engine` and `behaviour`.
fn expectSaid(shapes: usize, engine: ?[]const u8, turned: ?[]const u8, scene: []const u8, said: []const Said) !void {
    var bench: Bench = try .init();
    defer bench.deinit();
    const glb = try face_fixture.glb(allocator, .{ .shapes = shapes, .detail = 8 });
    defer allocator.free(glb);
    try bench.project.writeFile("assets/face.glb", glb);
    try bench.project.writeFile("scenes/main.json", scene);
    if (engine) |version| try bench.project.setManifestKey(allocator, "engine", version);
    if (turned) |block| try bench.project.setManifestKey(allocator, "behaviour", block);
    const diagnostics = try bench.check();
    defer validate.freeDiagnostics(allocator, diagnostics);
    var found: usize = 0;
    for (diagnostics) |diagnostic| {
        if (std.mem.indexOf(u8, diagnostic.message, "shapes") == null and std.mem.indexOf(u8, diagnostic.message, "BlendShapes") == null) continue;
        errdefer std.debug.print("\n[{t}: {s}]\n", .{ diagnostic.severity, diagnostic.message });
        try std.testing.expect(found < said.len);
        try std.testing.expectEqual(said[found].severity, diagnostic.severity);
        try std.testing.expect(std.mem.indexOf(u8, diagnostic.message, said[found].words) != null);
        found += 1;
    }
    try std.testing.expectEqual(said.len, found);
}

test "shape check: shapes the model has raise nothing, by name or by number" {
    try expectSaid(130, null, null, sceneWith("assets/face.glb", "{\"shape\": \"Shape130\", \"weight\": 0.5}, {\"shape\": \"70\"}"), &.{});
}

test "shape check: one it has not is named, with the one that was meant, and so is a BlendShapes with nothing to wear" {
    try expectSaid(130, null, null, sceneWith("assets/face.glb", "{\"shape\": \"shape130\"}, {\"shape\": \"130\"}, {\"shape\": \"\"}"), &.{
        .{ .severity = .err, .words = "wears \"shape130\", which assets/face.glb does not have (did you mean \"Shape" },
        .{ .severity = .err, .words = "wears shape 130, and the most a part of assets/face.glb has is 130" },
        .{ .severity = .warn, .words = "row 3 names no shape" },
    });
    try expectSaid(4, null, null, sceneWith("cube", "{\"shape\": \"Shape001\"}"), &.{
        .{ .severity = .err, .words = "it goes on the entity whose MeshRenderer draws the model" },
    });
}

test "shape check: a project made with 1.0 hears once of a model it wears the first 64 shapes of, and how to turn that on" {
    const scene = comptime sceneWith("assets/face.glb", "{\"shape\": \"Shape003\"}");
    const told = [_]Said{.{ .severity = .warn, .words = "assets/face.glb has 130 shapes (morph targets) in one part, and this project keeps to zigame 1.0's first 64: its clips, its own weights and a Morph move none of the others. `zigame behaviour <dir> on wear_every_shape`" }};
    try expectSaid(130, "\"1.0.0\"", null, scene, &told);
    try expectSaid(130, "\"1.0.0\"", "{\"wear_every_shape\":true}", scene, &.{});
    try expectSaid(64, "\"1.0.0\"", null, scene, &.{});
    try expectSaid(130, null, null, scene, &.{});
}
