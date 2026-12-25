//! `zigame check` on poses, through the real `validateProject`: good ones raise
//! nothing, and each way to get one wrong is named with its line.
const std = @import("std");
const project_mod = @import("project.zig");
const validate = @import("validate.zig");
const registry_mod = @import("../ecs/component_registry.zig");
const components = @import("../components/mod.zig");
const bones_fixture = @import("../animation/bones_fixture.zig");
const climb = @import("../animation/climb_fixture.zig");

const Project = project_mod.Project;
const allocator = std.testing.allocator;

const poses_path = "assets/climber.glb.poses.json";
const scene_path = "scenes/main.json";

const File = struct { path: []const u8, text: []const u8 };

/// What `zigame check` says of a project with the climber and these files.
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

const Said = struct { path: []const u8, severity: validate.Severity, line: ?u32 = null, message: []const u8 };

/// All that is said about poses and hand-turned bones is `said`.
fn expectSaid(files: []const File, said: []const Said) !void {
    const diagnostics = try checkFiles(files);
    defer validate.freeDiagnostics(allocator, diagnostics);
    var found: usize = 0;
    for (diagnostics) |diagnostic| {
        const path = diagnostic.path orelse "";
        const about = std.mem.endsWith(u8, path, ".poses.json") or std.mem.indexOf(u8, diagnostic.message, "PosedBones") != null;
        if (!about) continue;
        errdefer std.debug.print("\n[{s}:{?d}: {s}]\n", .{ path, diagnostic.line, diagnostic.message });
        try std.testing.expect(found < said.len);
        try std.testing.expectEqualStrings(said[found].message, diagnostic.message);
        try std.testing.expectEqualStrings(said[found].path, path);
        try std.testing.expectEqual(said[found].severity, diagnostic.severity);
        try std.testing.expectEqual(said[found].line, diagnostic.line);
        found += 1;
    }
    try std.testing.expectEqual(said.len, found);
}

fn sceneWith(comptime mesh: []const u8, comptime bones: []const u8) []const u8 {
    return "{\"zigame_scene\": 1, \"entities\": [{\"id\": 0, \"name\": \"Camera\", \"components\": {\"Transform\": {}, \"Camera\": {}}}," ++
        "{\"id\": 1, \"name\": \"Climber\", \"components\": {\"Transform\": {}, \"MeshRenderer\": {\"mesh\": \"" ++ mesh ++ "\"}," ++
        "\"PosedBones\": {\"bones\": [" ++ bones ++ "]}}}]}";
}

test "pose check: a file of good poses and a scene that turns real bones raise nothing" {
    try expectSaid(&.{
        .{ .path = poses_path, .text = "{\"poses\": {\"Aim\": {\"LeftUpperArm\": [0, 0, 60]}}}" },
        .{ .path = scene_path, .text = sceneWith("assets/climber.glb", "{\"bone\": \"Head\", \"turn\": [0, 20, 0]}") },
    }, &.{});
}

test "pose check: a file is asked of its model, bone by bone, each with its line" {
    try expectSaid(&.{.{ .path = poses_path, .text =
        \\{
        \\  "poses": {
        \\    "Idle": { "Head": [0, 10, 0] },
        \\    "Aim": {
        \\      "LeftUperArm": [0, 0, 60]
        \\    },
        \\    "Empty": {}
        \\  }
        \\}
    }}, &.{
        .{ .path = poses_path, .severity = .warn, .line = 3, .message = "\"Idle\" is a clip of assets/climber.glb too, and that is what plays: give the pose another name" },
        .{ .path = poses_path, .severity = .err, .line = 5, .message = "\"Aim\" turns \"LeftUperArm\", which assets/climber.glb does not have (did you mean \"LeftUpperArm\"?)" },
        .{ .path = poses_path, .severity = .warn, .line = 7, .message = "\"Empty\" turns no bone" },
    });
    try expectSaid(&.{.{ .path = poses_path, .text = "{\"poses\": {\n\"Aim\": {\"Head\": [1, 2]}}}" }}, &.{
        .{ .path = poses_path, .severity = .err, .line = 2, .message = "poses.Aim.Head: a turn is three numbers, degrees" },
    });
    try expectSaid(&.{.{ .path = poses_path, .text = "{\"poses\": {\n\"Aim\": {\"Head\" [1, 2, 3]}}}" }}, &.{
        .{ .path = poses_path, .severity = .err, .line = 2, .message = "not JSON" },
    });
    // A newer zigame may know it, or it is misspelt: the rest of the file counts.
    try expectSaid(&.{.{ .path = poses_path, .text = "{\"poses\": {\n\"Aim\": {\n\"Head\": {\"turn\": [1, 2, 3], \"lean\": 2}}}}" }}, &.{
        .{ .path = poses_path, .severity = .warn, .line = 3, .message = "poses.Aim.Head.lean is no key this zigame knows: it is left out (the file has \"poses\", a bone \"turn\" and \"move\")" },
    });
    try expectSaid(&.{.{ .path = "assets/hero.glb.poses.json", .text = "{\"poses\": {}}" }}, &.{
        .{ .path = "assets/hero.glb.poses.json", .severity = .warn, .message = "there is no assets/hero.glb for these to be the poses of" },
    });
}

test "pose check: a scene's hand-turned bones are asked of the model it draws" {
    try expectSaid(&.{.{ .path = scene_path, .text = sceneWith("assets/climber.glb", "{\"bone\": \"Heads\"}, {\"turn\": [1, 0, 0]}") }}, &.{
        .{ .path = scene_path, .severity = .err, .message = "\"Climber\" (id 1): PosedBones turns \"Heads\", which assets/climber.glb does not have (did you mean \"Head\"?)" },
        .{ .path = scene_path, .severity = .warn, .message = "\"Climber\" (id 1): PosedBones row 2 names no bone" },
    });
    try expectSaid(&.{.{ .path = scene_path, .text = sceneWith("cube", "{\"bone\": \"Head\"}") }}, &.{
        .{ .path = scene_path, .severity = .err, .message = "\"Climber\" (id 1): PosedBones has no skeleton to turn: it goes on the entity whose MeshRenderer draws the character's .glb" },
    });
}

test "pose check: a bone whose matrix shears is said to stay as its file has it" {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    var bones = bones_fixture.person;
    bones[3].matrix = .{ 1, 0, 0, 0, 0.3, 1, 0, 0, 0, 0, 1, 0, 0.2, 0.3, 0, 1 };
    const stays = "which assets/sheared.glb gives a matrix that shears or is flat: it stays as it is there; write its move, turn and scale instead";
    try expectSaid(&.{
        .{ .path = "assets/sheared.glb", .text = try bones_fixture.glb(arena.allocator(), &bones, &.{}) },
        .{ .path = "assets/sheared.glb.poses.json", .text = "{\"poses\": {\"Aim\": {\"Head\": [0, 10, 0], \"LeftUpperArm\": [0, 0, 60]}}}" },
        .{ .path = scene_path, .text = sceneWith("assets/sheared.glb", "{\"bone\": \"Head\", \"turn\": [0, 20, 0]}, {\"bone\": \"LeftUpperArm\", \"turn\": [0, 20, 0]}") },
    }, &.{
        .{ .path = "assets/sheared.glb.poses.json", .severity = .err, .line = 1, .message = "\"Aim\" turns \"LeftUpperArm\", " ++ stays },
        .{ .path = scene_path, .severity = .err, .message = "\"Climber\" (id 1): PosedBones turns \"LeftUpperArm\", " ++ stays },
    });
}
