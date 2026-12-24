//! `zigame check` on a scene's `Weather` and `NightLight`s, through the real
//! `validateProject`.
const std = @import("std");
const project_mod = @import("project.zig");
const validate = @import("validate.zig");
const registry_mod = @import("../ecs/component_registry.zig");
const components = @import("../components/mod.zig");

const Project = project_mod.Project;
const allocator = std.testing.allocator;

/// How many of the warnings `entities` raises say `fragment`.
fn said(physics: ?[]const u8, entities: []const u8, fragment: []const u8) !usize {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = buffer[0..try tmp.dir.realPath(std.testing.io, &buffer)];
    var project = try Project.createWithOptions(allocator, root, "empty", "Weather", .{ .git = false });
    defer project.deinit();
    if (physics) |mode| try project.setManifestKey(allocator, "physics", mode);
    const scene = try std.fmt.allocPrint(allocator, "{{\"zigame_scene\": 1, \"entities\": [{s}]}}", .{entities});
    defer allocator.free(scene);
    try project.writeFile("scenes/main.json", scene);
    var registry = registry_mod.ComponentRegistry.init(allocator);
    defer registry.deinit();
    try components.registerBuiltins(&registry);
    const diagnostics = try validate.validateProject(allocator, &project, &registry);
    defer validate.freeDiagnostics(allocator, diagnostics);
    var found: usize = 0;
    for (diagnostics) |diagnostic| {
        if (std.mem.indexOf(u8, diagnostic.message, fragment) == null) continue;
        try std.testing.expectEqual(validate.Severity.warn, diagnostic.severity);
        found += 1;
    }
    return found;
}

const rain = "{\"id\": 0, \"name\": \"Sky\", \"components\": {\"Weather\": {\"kind\": \"rain\"}}}";

test "a second Weather is a warning that names both, and one raises nothing" {
    const two = rain ++ ", {\"id\": 4, \"name\": \"Hill\", \"components\": {\"Weather\": {}}}";
    try std.testing.expectEqual(@as(usize, 1), try said(null, two, "\"Hill\" (id 4): a second Weather does nothing; the scene has the one on \"Sky\" (id 0)"));
    try std.testing.expectEqual(@as(usize, 0), try said(null, rain ++ ", {\"id\": 1, \"components\": {\"Environment\": {}}}", "Weather"));
    try std.testing.expectEqual(@as(usize, 1), try said(null, rain, "Weather is not drawn without an Environment"));
}

test "a weather in a 2D project is a warning" {
    try std.testing.expectEqual(@as(usize, 1), try said("\"2d\"", rain, "Weather is for 3D projects"));
}

test "a NightLight beside no light and no mesh is a warning, and beside either it is not" {
    const bare = "{\"id\": 0, \"name\": \"Post\", \"components\": {\"NightLight\": {}}}";
    const lamp = "{\"id\": 0, \"components\": {\"NightLight\": {}, \"Transform\": {}, \"Light\": {\"kind\": \"point\"}}}";
    const window = "{\"id\": 0, \"components\": {\"NightLight\": {}, \"Transform\": {}, \"MeshRenderer\": {\"mesh\": \"cube\"}}}";
    try std.testing.expectEqual(@as(usize, 1), try said(null, bare, "NightLight dims nothing"));
    try std.testing.expectEqual(@as(usize, 0), try said(null, lamp, "NightLight"));
    try std.testing.expectEqual(@as(usize, 0), try said(null, window, "NightLight"));
}

test "clouds with no height, a second set, a 2D project and an hdri sky are warnings, and good ones raise nothing" {
    const good = "{\"id\": 0, \"components\": {\"Clouds\": {\"coverage\": 0.6}}}";
    const flat = "{\"id\": 0, \"components\": {\"Clouds\": {\"bottom\": 2000, \"top\": 900}}}";
    const painted = good ++ ", {\"id\": 1, \"components\": {\"Environment\": {\"sky\": \"hdri\"}}}";
    const stood = good ++ ", {\"id\": 1, \"components\": {\"Environment\": {}}}";
    try std.testing.expectEqual(@as(usize, 0), try said(null, stood, "Clouds"));
    try std.testing.expectEqual(@as(usize, 1), try said(null, good, "Clouds are not drawn without an Environment"));
    try std.testing.expectEqual(@as(usize, 1), try said(null, flat, "Clouds.top (900) must be over bottom (2000)"));
    try std.testing.expectEqual(@as(usize, 1), try said(null, good ++ ", {\"id\": 3, \"components\": {\"Clouds\": {}}}", "a second Clouds does nothing"));
    try std.testing.expectEqual(@as(usize, 1), try said("\"2d\"", good, "Clouds are for 3D projects"));
    try std.testing.expectEqual(@as(usize, 1), try said(null, painted, "Clouds are not drawn over an hdri sky"));
}
