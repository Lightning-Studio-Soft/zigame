//! `zigame check` over the procedural worlds: a bad graph is named by file and
//! node, a missing one by entity, a bad edit log by file, a relief taller than
//! its planet by entity; a good project is quiet (docs/PROCGEN.md).
const std = @import("std");
const project_mod = @import("project.zig");
const validate = @import("validate.zig");
const registry_mod = @import("../ecs/component_registry.zig");
const components = @import("../components/mod.zig");

const Project = project_mod.Project;
const allocator = std.testing.allocator;

const Sandbox = struct {
    tmp: std.testing.TmpDir,
    buffer: [std.Io.Dir.max_path_bytes]u8 = undefined,
    len: usize = 0,

    fn init() !Sandbox {
        var sandbox = Sandbox{ .tmp = std.testing.tmpDir(.{}) };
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

fn builtinRegistry() !registry_mod.ComponentRegistry {
    var registry = registry_mod.ComponentRegistry.init(allocator);
    errdefer registry.deinit();
    try components.registerBuiltins(&registry);
    return registry;
}

fn mentions(diagnostics: []const validate.Diagnostic, severity: validate.Severity, fragment: []const u8) bool {
    for (diagnostics) |diagnostic| {
        if (diagnostic.severity == severity and std.mem.indexOf(u8, diagnostic.message, fragment) != null) return true;
    }
    return false;
}

fn pathOf(diagnostics: []const validate.Diagnostic, fragment: []const u8) ?[]const u8 {
    for (diagnostics) |diagnostic| {
        if (std.mem.indexOf(u8, diagnostic.message, fragment) != null) return diagnostic.path;
    }
    return null;
}

const File = struct { path: []const u8, text: []const u8 };

/// The diagnostics `zigame check` gives a project whose one scene holds
/// `entities_json`, with `files` written first.
fn checkScene(entities_json: []const u8, files: []const File) ![]validate.Diagnostic {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    const root = try std.fs.path.join(allocator, &.{ sandbox.path(), "proj" });
    defer allocator.free(root);
    var project = try Project.createWithOptions(allocator, root, "empty", "Check", .{ .git = false });
    defer project.deinit();
    for (files) |file| try project.writeFile(file.path, file.text);
    const scene = try std.fmt.allocPrint(allocator, "{{\"zigame_scene\": 1, \"entities\": [{{\"id\": 0, \"name\": \"Camera\", \"components\": {{\"Transform\": {{}}, \"Camera\": {{}}}}}}, {s}]}}", .{entities_json});
    defer allocator.free(scene);
    try project.writeFile("scenes/main.json", scene);
    var registry = try builtinRegistry();
    defer registry.deinit();
    return validate.validateProject(allocator, &project, &registry);
}

fn hasErrors(diagnostics: []const validate.Diagnostic) bool {
    for (diagnostics) |diagnostic| {
        if (diagnostic.severity == .err) return true;
    }
    return false;
}

test "a planet over the default graph, and one over a good graph file, are quiet" {
    const diagnostics = try checkScene(
        \\{"id": 1, "name": "World", "components": {"Transform": {}, "Planet": {"radius": 60, "max_height": 6}}},
        \\{"id": 2, "name": "Moon", "components": {"Transform": {"position": [200, 0, 0]}, "Planet": {"radius": 20, "max_height": 2, "graph": "assets/moon.gen.json", "edits": "assets/moon.edits.json"}}},
        \\{"id": 3, "name": "Ground", "components": {"Transform": {"position": [0, -100, 0]}, "TerrainVolume": {"size": [64, 32, 64], "max_height": 4}}}
    , &.{
        .{ .path = "assets/moon.gen.json", .text = "{\"surface\": \"a\", \"nodes\": [{\"name\": \"a\", \"kind\": \"fbm\", \"frequency\": 0.05}]}" },
        .{ .path = "assets/moon.edits.json", .text = "{\"version\": 1, \"edits\": [{\"op\": \"dig\", \"shape\": \"sphere\", \"at\": [0, 21, 0], \"radius\": 1}]}" },
    });
    defer validate.freeDiagnostics(allocator, diagnostics);
    try std.testing.expect(!hasErrors(diagnostics));
    try std.testing.expect(!mentions(diagnostics, .warn, "Planet"));
    try std.testing.expect(!mentions(diagnostics, .warn, "TerrainVolume"));
}

test "a graph with an unknown kind, a cycle or a bad parameter is an error against the graph file, naming the node and the entity" {
    const diagnostics = try checkScene(
        \\{"id": 1, "name": "Typo", "components": {"Transform": {}, "Planet": {"radius": 60, "max_height": 6, "graph": "assets/typo.gen.json"}}},
        \\{"id": 2, "name": "Loop", "components": {"Transform": {}, "Planet": {"radius": 60, "max_height": 6, "graph": "assets/loop.gen.json"}}},
        \\{"id": 3, "name": "Range", "components": {"Transform": {}, "TerrainVolume": {"max_height": 4, "graph": "assets/range.gen.json"}}}
    , &.{
        .{ .path = "assets/typo.gen.json", .text = "{\"surface\": \"a\", \"nodes\": [{\"name\": \"a\", \"kind\": \"perlin\"}]}" },
        .{ .path = "assets/loop.gen.json", .text = "{\"surface\": \"a\", \"nodes\": [{\"name\": \"a\", \"kind\": \"abs\", \"input\": \"b\"}, {\"name\": \"b\", \"kind\": \"abs\", \"input\": \"a\"}]}" },
        .{ .path = "assets/range.gen.json", .text = "{\"surface\": \"a\", \"nodes\": [{\"name\": \"a\", \"kind\": \"fbm\", \"octaves\": 40}]}" },
    });
    defer validate.freeDiagnostics(allocator, diagnostics);
    try std.testing.expect(mentions(diagnostics, .err, "node \"a\": unknown node kind \"perlin\""));
    try std.testing.expect(mentions(diagnostics, .err, "(the graph of \"Typo\" (id 1))"));
    try std.testing.expectEqualStrings("assets/typo.gen.json", pathOf(diagnostics, "unknown node kind \"perlin\"").?);
    try std.testing.expect(mentions(diagnostics, .err, "a cycle"));
    try std.testing.expectEqualStrings("assets/loop.gen.json", pathOf(diagnostics, "a cycle").?);
    try std.testing.expect(mentions(diagnostics, .err, "node \"a\": \"octaves\" is 40"));
    try std.testing.expectEqualStrings("assets/range.gen.json", pathOf(diagnostics, "\"octaves\" is 40").?);
}

test "a missing graph, a path outside assets, a bad edit log and a relief as tall as the planet are named" {
    const diagnostics = try checkScene(
        \\{"id": 1, "name": "Gone", "components": {"Transform": {}, "Planet": {"radius": 60, "max_height": 6, "graph": "assets/gone.gen.json"}}},
        \\{"id": 2, "name": "Climber", "components": {"Transform": {}, "Planet": {"radius": 60, "max_height": 6, "graph": "../outside.gen.json"}}},
        \\{"id": 3, "name": "Scribble", "components": {"Transform": {}, "Planet": {"radius": 60, "max_height": 6, "edits": "assets/scribble.edits.json"}}},
        \\{"id": 4, "name": "Tall", "components": {"Transform": {}, "Planet": {"radius": 10, "max_height": 10}}},
        \\{"id": 5, "name": "Both", "components": {"Transform": {}, "Planet": {"radius": 60, "max_height": 6}, "TerrainVolume": {}}},
        \\{"id": 6, "name": "Overflow", "components": {"Transform": {}, "TerrainVolume": {"size": [64, 16, 64], "max_height": 12}}}
    , &.{
        .{ .path = "assets/scribble.edits.json", .text = "{\"version\": 1, \"edits\": [{\"op\": \"melt\"}]}" },
    });
    defer validate.freeDiagnostics(allocator, diagnostics);
    try std.testing.expect(mentions(diagnostics, .err, "\"Gone\" (id 1): graph \"assets/gone.gen.json\" cannot be read"));
    try std.testing.expect(mentions(diagnostics, .err, "\"Climber\" (id 2): graph \"../outside.gen.json\" is not a project-relative path under assets/"));
    try std.testing.expect(mentions(diagnostics, .err, "not a valid edit log (the edits of \"Scribble\" (id 3))"));
    try std.testing.expectEqualStrings("assets/scribble.edits.json", pathOf(diagnostics, "not a valid edit log").?);
    try std.testing.expect(mentions(diagnostics, .err, "\"Tall\" (id 4): Planet.max_height (10) reaches its radius (10)"));
    try std.testing.expect(mentions(diagnostics, .warn, "\"Both\" (id 5): a TerrainVolume beside a Planet does nothing"));
    try std.testing.expect(mentions(diagnostics, .warn, "\"Overflow\" (id 6): TerrainVolume.max_height (12) is half its height (16) or more"));
}

test "structures: a tile set that cannot tile, a broken one, a missing one and a lonely tile are named against their files" {
    const diagnostics = try checkScene(
        \\{"id": 1, "name": "Ruined", "components": {"Transform": {}, "Planet": {"radius": 60, "max_height": 6, "structures": "assets/stuck.wfc.json"}}},
        \\{"id": 2, "name": "Broken", "components": {"Transform": {}, "Planet": {"radius": 60, "max_height": 6, "structures": "assets/broken.wfc.json"}}},
        \\{"id": 3, "name": "Gone", "components": {"Transform": {}, "TerrainVolume": {"max_height": 4, "structures": "assets/gone.wfc.json"}}},
        \\{"id": 4, "name": "Fine", "components": {"Transform": {}, "Planet": {"radius": 60, "max_height": 6, "structures": "assets/fine.wfc.json"}}}
    , &.{
        .{ .path = "assets/stuck.wfc.json", .text = "{\"size\": [4, 4], \"tiles\": [{\"name\": \"stubborn\", \"sockets\": [\"a\", \"a\", \"b\", \"b\"]}]}" },
        .{ .path = "assets/broken.wfc.json", .text = "{\"tiles\": [{\"name\": \"pillar\", \"sockets\": [\"o\", \"o\", \"o\", \"o\"], \"pieces\": [{\"mesh\": \"teapot\"}]}]}" },
        .{ .path = "assets/fine.wfc.json", .text = "{\"size\": [3, 3], \"tiles\": [{\"name\": \"ground\", \"sockets\": [\"o\", \"o\", \"o\", \"o\"]}, {\"name\": \"door\", \"weight\": 0.5, \"sockets\": [\"o\", \"o\", \"gate\", \"o\"]}]}" },
    });
    defer validate.freeDiagnostics(allocator, diagnostics);
    try std.testing.expect(mentions(diagnostics, .err, "the tiles cannot fill a 4 x 4 grid"));
    try std.testing.expectEqualStrings("assets/stuck.wfc.json", pathOf(diagnostics, "cannot fill").?);
    try std.testing.expect(mentions(diagnostics, .err, "tile \"pillar\": pieces[0].mesh is \"teapot\""));
    try std.testing.expectEqualStrings("assets/broken.wfc.json", pathOf(diagnostics, "teapot").?);
    try std.testing.expect(mentions(diagnostics, .err, "\"Gone\" (id 3): structures \"assets/gone.wfc.json\" cannot be read"));
    // The door's "gate" side fits nothing: a warning, not an error.
    try std.testing.expect(mentions(diagnostics, .warn, "tile \"door\": no tile fits its south side"));
    try std.testing.expect(!mentions(diagnostics, .err, "fine.wfc.json"));
}

test "a volume to be set into a landscape says why it stands by itself, and is quiet where it is set in" {
    // The files the terrains name are not there; what is asked here is where they stand.
    const diagnostics = try checkScene(
        \\{"id": 1, "name": "Land", "components": {"Transform": {"position": [100, 0, 0]}, "Terrain": {"size": 200, "height": 40, "heightmap": "assets/land.r16"}}},
        \\{"id": 2, "name": "Noise", "components": {"Transform": {"position": [-400, 0, 0]}, "Terrain": {"size": 200}}},
        \\{"id": 3, "name": "Set in", "components": {"Transform": {"position": [120, 10, -30]}, "TerrainVolume": {"size": [40, 12, 40], "cuts_terrain": true}}},
        \\{"id": 4, "name": "Beside", "components": {"Transform": {"position": [-30, 10, 0]}, "TerrainVolume": {"size": [40, 32, 40], "cuts_terrain": true}}},
        \\{"id": 5, "name": "On noise", "components": {"Transform": {"position": [-400, 10, 0]}, "TerrainVolume": {"size": [40, 32, 40], "cuts_terrain": true}}},
        \\{"id": 6, "name": "Askew", "components": {"Transform": {"position": [60, 10, 40], "rotation": [0, 0.05, 0, 0.99875]}, "TerrainVolume": {"size": [40, 32, 40], "cuts_terrain": true}}},
        \\{"id": 7, "name": "Large", "components": {"Transform": {"position": [60, 10, -60], "scale": [2, 2, 2]}, "TerrainVolume": {"size": [40, 32, 40], "cuts_terrain": true}}},
        \\{"id": 8, "name": "By itself", "components": {"Transform": {"position": [-30, 10, 90]}, "TerrainVolume": {"size": [40, 32, 40]}}}
    , &.{});
    defer validate.freeDiagnostics(allocator, diagnostics);
    try std.testing.expect(mentions(diagnostics, .warn, "\"Beside\" (id 4): TerrainVolume.cuts_terrain, but no Terrain with a height map is under its middle"));
    try std.testing.expect(mentions(diagnostics, .warn, "\"On noise\" (id 5): TerrainVolume.cuts_terrain, but no Terrain with a height map is under its middle"));
    try std.testing.expect(mentions(diagnostics, .warn, "\"Askew\" (id 6): TerrainVolume.cuts_terrain, but it is turned another way than the terrain"));
    try std.testing.expect(mentions(diagnostics, .warn, "\"Large\" (id 7): TerrainVolume.cuts_terrain, but it is scaled"));
    // Nor does a flat box warn of hills it takes from the landscape.
    try std.testing.expect(!mentions(diagnostics, .warn, "\"Set in\""));
    try std.testing.expect(!mentions(diagnostics, .warn, "\"By itself\""));
}

/// Level ground of 257 x 257 samples and a map far too small for an opening.
const wide_map = File{ .path = "assets/wide.r16", .text = &@as([257 * 257 * 2]u8, @splat(0)) };
const small_map = File{ .path = "assets/small.r16", .text = &@as([9 * 9 * 2]u8, @splat(0)) };

test "of volumes set into one square of a landscape all but the first say who has it" {
    // Each takes 96 m, the length of its tunnel in whole steps of 16 samples, both ways.
    const diagnostics = try checkScene(
        \\{"id": 1, "name": "Land", "components": {"Transform": {}, "Terrain": {"size": 256, "height": 40, "heightmap": "wide.r16"}}},
        \\{"id": 4, "name": "West mine", "components": {"Transform": {"position": [0, 6, 22]}, "TerrainVolume": {"size": [80, 30, 16], "cuts_terrain": true}}},
        \\{"id": 3, "name": "East mine", "components": {"Transform": {"position": [0, 6, -22]}, "TerrainVolume": {"size": [80, 30, 16], "cuts_terrain": true}}},
        \\{"id": 5, "name": "Pit", "components": {"Transform": {"position": [104, 0, 104]}, "TerrainVolume": {"size": [20, 30, 20], "cuts_terrain": true}}}
    , &.{wide_map});
    defer validate.freeDiagnostics(allocator, diagnostics);
    try std.testing.expect(mentions(diagnostics, .warn, "\"West mine\" (id 4): TerrainVolume.cuts_terrain, but \"East mine\" (id 3) has a part of its square of the terrain, 96 m a side"));
    try std.testing.expect(!mentions(diagnostics, .warn, "\"East mine\" (id 3): "));
    try std.testing.expect(!mentions(diagnostics, .warn, "\"Pit\""));
}

test "a volume on a map smaller than an opening says so" {
    const diagnostics = try checkScene(
        \\{"id": 1, "name": "Yard", "components": {"Transform": {}, "Terrain": {"size": 200, "height": 40, "heightmap": "small.r16"}}},
        \\{"id": 2, "name": "Cellar", "components": {"Transform": {"position": [10, 0, 10]}, "TerrainVolume": {"size": [20, 16, 20], "cuts_terrain": true}}}
    , &.{small_map});
    defer validate.freeDiagnostics(allocator, diagnostics);
    try std.testing.expect(!hasErrors(diagnostics));
    try std.testing.expect(mentions(diagnostics, .warn, "\"Cellar\" (id 2): TerrainVolume.cuts_terrain, but the height map is smaller than an opening"));
}

test "a landscape takes 64 volumes, and each one past them says so" {
    var scene: std.Io.Writer.Allocating = .init(allocator);
    defer scene.deinit();
    try scene.writer.writeAll(
        \\{"id": 1, "name": "Land", "components": {"Transform": {}, "Terrain": {"size": 256, "height": 40, "heightmap": "wide.r16"}}}
    );
    // Each in the middle of 16 m by 16 m of its own.
    for (0..70) |number| {
        const column: i32 = @intCast(number % 16);
        const row: i32 = @intCast(number / 16);
        try scene.writer.print(
            \\, {{"id": {d}, "name": "Den {d}", "components": {{"Transform": {{"position": [{d}, 0, {d}]}}, "TerrainVolume": {{"size": [10, 8, 10], "cuts_terrain": true}}}}}}
        , .{ number + 2, number + 1, column * 16 - 120, row * 16 - 120 });
    }
    const diagnostics = try checkScene(scene.written(), &.{wide_map});
    defer validate.freeDiagnostics(allocator, diagnostics);
    for (0..70) |number| {
        var buffer: [128]u8 = undefined;
        const refused = try std.fmt.bufPrint(&buffer, "\"Den {d}\" (id {d}): TerrainVolume.cuts_terrain, but 64 volumes are set into this terrain already", .{ number + 1, number + 2 });
        errdefer std.debug.print("{s}\n", .{refused});
        try std.testing.expectEqual(number >= 64, mentions(diagnostics, .warn, refused));
    }
}

test "a volume that reaches over the edge of its terrain onto the next one is told that it ends there" {
    const lands =
        \\{"id": 1, "name": "West", "components": {"Transform": {"position": [-128, 0, 0]}, "Terrain": {"size": 256, "height": 40, "heightmap": "wide.r16"}}},
        \\{"id": 2, "name": "East", "components": {"Transform": {"position": [128, 0, 0]}, "Terrain": {"size": 256, "height": 40, "heightmap": "wide.r16"}}},
    ;
    // Over the border; up to it from either side; and over the edge where nothing is.
    const diagnostics = try checkScene(lands ++
        \\{"id": 3, "name": "Tunnel", "components": {"Transform": {"position": [10, 6, 0]}, "TerrainVolume": {"size": [80, 16, 12], "cuts_terrain": true}}},
        \\{"id": 4, "name": "Left of it", "components": {"Transform": {"position": [-20, 6, 80]}, "TerrainVolume": {"size": [40, 16, 12], "cuts_terrain": true}}},
        \\{"id": 5, "name": "Right of it", "components": {"Transform": {"position": [20, 6, 80]}, "TerrainVolume": {"size": [40, 16, 12], "cuts_terrain": true}}},
        \\{"id": 6, "name": "World's end", "components": {"Transform": {"position": [240, 6, 0]}, "TerrainVolume": {"size": [60, 16, 12], "cuts_terrain": true}}}
    , &.{wide_map});
    defer validate.freeDiagnostics(allocator, diagnostics);
    try std.testing.expect(mentions(diagnostics, .warn, "\"Tunnel\" (id 3): TerrainVolume reaches over the edge of \"East\" (id 2) onto \"West\" (id 1)"));
    try std.testing.expect(!mentions(diagnostics, .warn, "\"Left of it\""));
    try std.testing.expect(!mentions(diagnostics, .warn, "\"Right of it\""));
    try std.testing.expect(!mentions(diagnostics, .warn, "\"World's end\""));
}
