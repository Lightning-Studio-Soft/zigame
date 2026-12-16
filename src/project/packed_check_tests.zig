//! `packed_check.zig`: `zigame check` names each packed model in the project
//! and the command that converts it, which then does.
const std = @import("std");
const component_registry = @import("../ecs/component_registry.zig");
const components = @import("../components/mod.zig");
const at_import = @import("../assets/compressed/at_import.zig");
const gltf = @import("../assets/gltf.zig");
const validate = @import("validate.zig");
const Project = @import("project.zig").Project;

const testing = std.testing;
const allocator = testing.allocator;
const draco = @embedFile("../assets/compressed/fixtures/models/draco_webp_bones.glb");
const plain = @embedFile("../assets/compressed/fixtures/models/plain.glb");

fn linesAbout(project: *const Project, registry: *const component_registry.ComponentRegistry, lines: *std.ArrayList(u8)) !void {
    lines.clearRetainingCapacity();
    const diagnostics = try validate.validateProject(allocator, project, registry);
    defer validate.freeDiagnostics(allocator, diagnostics);
    for (diagnostics) |diagnostic| {
        const path = diagnostic.path orelse continue;
        if (!std.mem.startsWith(u8, path, "assets/")) continue;
        try lines.print(allocator, "{t} {s}: {s}\n", .{ diagnostic.severity, path, diagnostic.message });
    }
}

test "packed_check: check names a packed model and the command, and is quiet once it ran" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const base = buffer[0..try tmp.dir.realPath(testing.io, &buffer)];
    const root = try std.fs.path.join(allocator, &.{ base, "game" });
    defer allocator.free(root);
    var project = try Project.createWithOptions(allocator, root, "empty", "game", .{ .git = false });
    defer project.deinit();
    var registry = component_registry.ComponentRegistry.init(allocator);
    defer registry.deinit();
    try components.registerBuiltins(&registry);

    try project.writeFile("assets/props/robot.glb", draco);
    try project.writeFile("assets/props/a post.glb", draco);
    try project.writeFile("assets/props/plain.glb", plain);
    var lines: std.ArrayList(u8) = .empty;
    defer lines.deinit(allocator);
    try linesAbout(&project, &registry, &lines);
    const held = "Draco geometry, WebP textures and more than four bones to a vertex";
    try testing.expectEqualStrings("warn assets/props/a post.glb: it holds " ++ held ++ ", which a game doesn't read; `zigame asset <dir> add \"assets/props/a post.glb\"` converts it where it is\n" ++
        "warn assets/props/robot.glb: it holds " ++ held ++ ", which a game doesn't read; `zigame asset <dir> add assets/props/robot.glb` converts it where it is\n", lines.items);

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    var diag = gltf.Diag{};
    const made = (try at_import.plain(arena.allocator(), draco, null, &diag)).?;
    for ([_][]const u8{ "assets/props/a post.glb", "assets/props/robot.glb" }) |path| try at_import.replace(allocator, &project, path, made.glb);
    try linesAbout(&project, &registry, &lines);
    try testing.expectEqualStrings("", lines.items);
}
