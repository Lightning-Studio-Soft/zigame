//! `zigame check` on clothes over each other, through the real
//! `validateProject`: skirts whose mesh is coarse enough raise nothing, nor does
//! a fine one alone; one too fine for its thickness is named with numbers that
//! would do, and those numbers raise nothing. A game that keeps to 1.0 is named
//! sooner, for its clothes hold less.
const std = @import("std");
const project_mod = @import("project.zig");
const validate = @import("validate.zig");
const registry_mod = @import("../ecs/component_registry.zig");
const components = @import("../components/mod.zig");
const fixtures = @import("../assets/fixtures.zig");

const Project = project_mod.Project;
const allocator = std.testing.allocator;

const Game = enum { new, kept_at_1_0 };

/// What `zigame check` says of the cloths of a scene with a petticoat and a
/// skirt, given as the JSON of their `Cloth`. One string, a line for each.
fn said(game: Game, petticoat: []const u8, skirt: []const u8, skirt_x: f32) ![]u8 {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const base = buffer[0..try tmp.dir.realPath(std.testing.io, &buffer)];
    const root = try std.fs.path.join(allocator, &.{ base, "proj" });
    defer allocator.free(root);
    var project = try Project.createWithOptions(allocator, root, "empty", "Check", .{ .git = false });
    defer project.deinit();
    if (game == .kept_at_1_0) try project.setManifestKey(allocator, "behaviour", "{\"cloth_settles\":false}");
    // Fourteen millimetres wide, in the middle of the waist.
    const glb = try fixtures.boxGlbAt(allocator, .{ 0.007, 0.007, 0.007 }, .{ 0, 0, 0 });
    defer allocator.free(glb);
    try project.writeFile("assets/box.glb", glb);
    const scene = try std.fmt.allocPrint(allocator,
        \\{{"zigame_scene": 1, "entities": [
        \\  {{"id": 0, "name": "Camera", "components": {{"Transform": {{}}, "Camera": {{}}}}}},
        \\  {{"id": 1, "name": "Petticoat", "components": {{"Transform": {{}}, "Cloth": {{{s}}}}}}},
        \\  {{"id": 2, "name": "Skirt", "components": {{"Transform": {{"position": [{d}, 0, 0]}}, "Cloth": {{{s}}}}}}}
        \\]}}
    , .{ petticoat, skirt_x, skirt });
    defer allocator.free(scene);
    try project.writeFile("scenes/main.json", scene);
    var registry = registry_mod.ComponentRegistry.init(allocator);
    defer registry.deinit();
    try components.registerBuiltins(&registry);
    const diagnostics = try validate.validateProject(allocator, &project, &registry);
    defer validate.freeDiagnostics(allocator, diagnostics);
    var all: std.ArrayList(u8) = .empty;
    errdefer all.deinit(allocator);
    for (diagnostics) |diagnostic| {
        if (std.mem.indexOf(u8, diagnostic.message, "come to rest") == null) continue;
        try std.testing.expectEqual(validate.Severity.warn, diagnostic.severity);
        try std.testing.expectEqualStrings("scenes/main.json", diagnostic.path.?);
        try all.print(allocator, "{s}\n", .{diagnostic.message});
    }
    return all.toOwnedSlice(allocator);
}

fn expectSaid(expected: []const u8, game: Game, petticoat: []const u8, skirt: []const u8, skirt_x: f32) !void {
    const got = try said(game, petticoat, skirt, skirt_x);
    defer allocator.free(got);
    try std.testing.expectEqualStrings(expected, got);
}

const petticoat_250 = "\"preset\": \"skirt\", \"cols\": 30, \"rows\": 8, \"top_radius\": 0.165, \"bottom_radius\": 0.36, \"height\": 0.46";
const skirt_250 = "\"layer\": 1, \"preset\": \"skirt\", \"cols\": 29, \"rows\": 9, \"top_radius\": 0.178, \"bottom_radius\": 0.40, \"height\": 0.55";
const skirt_1500 = "\"layer\": 1, \"preset\": \"skirt\", \"cols\": 70, \"rows\": 21, \"top_radius\": 0.178, \"bottom_radius\": 0.40, \"height\": 0.55";
const thick_16 = ", \"thickness\": 0.016";
const thick_12 = ", \"thickness\": 0.012";
/// With the `cols` and `rows` that a `Cloth` has from the start.
const preset = "\"preset\": \"skirt\"";

test "cloth check: skirts of a coarse mesh over each other raise nothing, nor does a fine one that nothing lies under" {
    for ([_]Game{ .new, .kept_at_1_0 }) |game| {
        try expectSaid("", game, petticoat_250, skirt_250, 0);
        try expectSaid("", game, petticoat_250, skirt_1500, 5);
        try expectSaid("", game, petticoat_250 ++ ", \"enabled\": false", skirt_1500, 0);
    }
    // Thick ones hold in a game whose clothes settle.
    try expectSaid("", .new, petticoat_250 ++ thick_16, skirt_250 ++ thick_16, 0);
}

test "cloth check: a mesh finer down than around is told of its rows alone, and the mesh of a new Cloth of nothing" {
    const fine_down = ", \"cols\": 24, \"rows\": 64";
    try expectSaid("", .new, preset, "\"layer\": 1, " ++ preset, 0);
    try expectSaid(
        \\"Skirt" (id 2) lies against "Petticoat" (id 1), and its mesh is too fine for their thickness (8.0 mm between them, and its shorter edges are about 15 mm), so the two can tear and never come to rest: set thickness to 0.0055 on both, or set this one's rows to 54
        \\
    , .new, preset, "\"layer\": 1, " ++ preset ++ fine_down, 0);
}

test "cloth check: a mesh too fine for what lies under it is named, with numbers that do" {
    try expectSaid(
        \\"Skirt" (id 2) lies against "Petticoat" (id 1), and its mesh is too fine for their thickness (16.0 mm between them, and its shorter edges are about 24 mm), so the two can tear and never come to rest: set thickness to 0.013 on both, or set this one's cols to 59 and rows to 19
        \\
    , .new, petticoat_250 ++ thick_16, skirt_1500 ++ thick_16, 0);
    // Either of the two is enough.
    try expectSaid("", .new, petticoat_250 ++ ", \"thickness\": 0.013", skirt_1500 ++ ", \"thickness\": 0.013", 0);
    try expectSaid("", .new, petticoat_250 ++ thick_16, "\"layer\": 1, \"preset\": \"skirt\", \"cols\": 59, \"rows\": 19, \"top_radius\": 0.178, \"bottom_radius\": 0.40, \"height\": 0.55" ++ thick_16, 0);
}

test "cloth check: a game that keeps to 1.0 is told of what its own clothes hold" {
    try expectSaid(
        \\"Skirt" (id 2) lies against "Petticoat" (id 1), and its mesh is too fine for their thickness (12.0 mm between them, and its shorter edges are about 24 mm), so the two can tear and never come to rest: set thickness to 0.008 on both, or set this one's cols to 56 and rows to 18
        \\
    , .kept_at_1_0, petticoat_250 ++ thick_12, skirt_1500 ++ thick_12, 0);
    // A new game's hold that, and either of the two is enough for one of 1.0.
    try expectSaid("", .new, petticoat_250 ++ thick_12, skirt_1500 ++ thick_12, 0);
    try expectSaid("", .kept_at_1_0, petticoat_250 ++ ", \"thickness\": 0.008", skirt_1500 ++ ", \"thickness\": 0.008", 0);
    try expectSaid("", .kept_at_1_0, petticoat_250 ++ thick_12, "\"layer\": 1, \"preset\": \"skirt\", \"cols\": 56, \"rows\": 18, \"top_radius\": 0.178, \"bottom_radius\": 0.40, \"height\": 0.55" ++ thick_12, 0);
}

test "cloth check: a garment out of a model is told how long its edges should be, and of a thickness only where one would do" {
    try expectSaid(
        \\"Skirt" (id 2) lies against "Petticoat" (id 1), and its mesh is too fine for their thickness (8.0 mm between them, and its shorter edges are about 14 mm), so the two can tear and never come to rest: set thickness to 0.005 on both, or give this one a mesh whose shorter edges are about 18 mm
        \\
    , .new, petticoat_250, "\"layer\": 1, \"preset\": \"mesh\", \"mesh\": \"assets/box.glb\"", 0);
    try expectSaid(
        \\"Skirt" (id 2) lies against "Petticoat" (id 1), and its mesh is too fine for their thickness (8.0 mm between them, and its shorter edges are about 14 mm), so the two can tear and never come to rest: give this one a mesh whose shorter edges are about 24 mm
        \\
    , .kept_at_1_0, petticoat_250, "\"layer\": 1, \"preset\": \"mesh\", \"mesh\": \"assets/box.glb\"", 0);
    // One that is not there is another check's to name.
    try expectSaid("", .new, petticoat_250, "\"layer\": 1, \"preset\": \"mesh\", \"mesh\": \"assets/gone.glb\"", 0);
}
