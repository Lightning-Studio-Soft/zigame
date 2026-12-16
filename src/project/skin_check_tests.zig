//! `zigame check` on a model's skins against the joint cap, through the real
//! `validateProject`: a skin past `constants.MAX_JOINTS_PER_DRAW` is an error
//! naming the asset, the skin and its joint count; a skin at the cap is not.
const std = @import("std");
const project_mod = @import("project.zig");
const validate = @import("validate.zig");
const registry_mod = @import("../ecs/component_registry.zig");
const components = @import("../components/mod.zig");
const anim_fixtures = @import("../assets/anim_fixtures.zig");
const gltf = @import("../assets/gltf.zig");
const skin_check = @import("skin_check.zig");

const Project = project_mod.Project;
const allocator = std.testing.allocator;

fn builtinRegistry() !registry_mod.ComponentRegistry {
    var registry = registry_mod.ComponentRegistry.init(allocator);
    errdefer registry.deinit();
    try components.registerBuiltins(&registry);
    return registry;
}

fn mentioning(diagnostics: []const validate.Diagnostic, fragment: []const u8) usize {
    var found: usize = 0;
    for (diagnostics) |diagnostic| {
        if (std.mem.indexOf(u8, diagnostic.message, fragment) != null) found += 1;
    }
    return found;
}

/// The diagnostics `zigame check` gives a project whose scene draws the
/// walker (4 joints) with `extra` more joints as `mesh`.
fn checkWalker(extra: usize, mesh: []const u8) ![]validate.Diagnostic {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const base = buffer[0..try tmp.dir.realPath(std.testing.io, &buffer)];
    const root = try std.fs.path.join(allocator, &.{ base, "proj" });
    defer allocator.free(root);
    var project = try Project.createWithOptions(allocator, root, "empty", "Check", .{ .git = false });
    defer project.deinit();
    const glb = try anim_fixtures.walkerGlbWith(allocator, extra);
    defer allocator.free(glb);
    try project.writeFile("assets/walker.glb", glb);
    const scene = try std.fmt.allocPrint(allocator,
        \\{{"zigame_scene": 1, "entities": [{{"id": 0, "name": "Camera", "components": {{"Transform": {{}}, "Camera": {{}}}}}},
        \\{{"id": 1, "name": "Dealer", "components": {{"Transform": {{}}, "MeshRenderer": {{"mesh": "{s}"}}}}}}]}}
    , .{mesh});
    defer allocator.free(scene);
    try project.writeFile("scenes/main.json", scene);
    var registry = try builtinRegistry();
    defer registry.deinit();
    return validate.validateProject(allocator, &project, &registry);
}

test "skin check: a skin past the joint cap is an error naming the asset, the skin and its joints" {
    // CharLab's Tripo dealer carries 315 joints.
    const diagnostics = try checkWalker(311, "assets/walker.glb");
    defer validate.freeDiagnostics(allocator, diagnostics);
    var errors: usize = 0;
    for (diagnostics) |diagnostic| {
        if (diagnostic.severity == .err and std.mem.indexOf(u8, diagnostic.message, "315 joints") != null) {
            errors += 1;
            try std.testing.expectEqualStrings(
                "\"Dealer\" (id 1): mesh \"assets/walker.glb\": skin 0 has 315 joints, more than the 256 one draw can pose; it draws unskinned, at its rest pose (assets/walker.glb)",
                diagnostic.message,
            );
        }
    }
    try std.testing.expectEqual(@as(usize, 1), errors);
}

test "skin check: a skin of exactly the cap, or a #part that draws none of the skin's primitives, raises nothing" {
    const at_cap = try checkWalker(252, "assets/walker.glb");
    defer validate.freeDiagnostics(allocator, at_cap);
    try std.testing.expectEqual(@as(usize, 0), mentioning(at_cap, "joints, more than"));
    // `#Nope` draws nothing (its own error says so); no skin of the file is posed by it.
    const other_part = try checkWalker(311, "assets/walker.glb#Nope");
    defer validate.freeDiagnostics(allocator, other_part);
    try std.testing.expectEqual(@as(usize, 1), mentioning(other_part, "has no node named \"Nope\""));
    try std.testing.expectEqual(@as(usize, 0), mentioning(other_part, "joints, more than"));
    // `#Body` is the skinned part: named.
    const body = try checkWalker(311, "assets/walker.glb#Body");
    defer validate.freeDiagnostics(allocator, body);
    try std.testing.expectEqual(@as(usize, 1), mentioning(body, "skin 0 has 315 joints"));
}

/// Collects what `skin_check.check` adds.
const Recorder = struct {
    messages: std.ArrayList([]u8) = .empty,

    pub fn add(self: *Recorder, severity: validate.Severity, path: ?[]const u8, line: ?u32, comptime fmt: []const u8, args: anytype) error{OutOfMemory}!void {
        _ = path;
        _ = line;
        std.debug.assert(severity == .err);
        try self.messages.append(allocator, try std.fmt.allocPrint(allocator, fmt, args));
    }

    fn deinit(self: *Recorder) void {
        for (self.messages.items) |message| allocator.free(message);
        self.messages.deinit(allocator);
    }
};

test "skin check: a named skin is named" {
    const glb = try anim_fixtures.walkerGlbWith(allocator, 311);
    defer allocator.free(glb);
    var model = try gltf.parse(allocator, glb, null, null);
    defer model.deinit();
    model.skins[0].name = "Armature";
    var recorder: Recorder = .{};
    defer recorder.deinit();
    try skin_check.check(&recorder, "scenes/main.json", "\"Dealer\" (id 1)", "dealer.glb", "assets/dealer.glb", &model, null);
    try std.testing.expectEqual(@as(usize, 1), recorder.messages.items.len);
    try std.testing.expectEqualStrings(
        "\"Dealer\" (id 1): mesh \"dealer.glb\": skin 0 (\"Armature\") has 315 joints, more than the 256 one draw can pose; it draws unskinned, at its rest pose (assets/dealer.glb)",
        recorder.messages.items[0],
    );
}
