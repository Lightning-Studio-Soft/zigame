//! `zigame check` on a scene's `Environment`, through the real
//! `validateProject`: every finding a person could make in a scene file is
//! named, and a correct one raises nothing.
const std = @import("std");
const project_mod = @import("project.zig");
const validate = @import("validate.zig");
const registry_mod = @import("../ecs/component_registry.zig");
const components = @import("../components/mod.zig");
const hdr = @import("../image/hdr.zig");

const Project = project_mod.Project;
const allocator = std.testing.allocator;

const Sandbox = struct {
    tmp: std.testing.TmpDir,
    buffer: [std.Io.Dir.max_path_bytes]u8,
    len: usize,

    fn init() !Sandbox {
        var sandbox: Sandbox = .{ .tmp = std.testing.tmpDir(.{}), .buffer = undefined, .len = 0 };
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

fn has(diagnostics: []const validate.Diagnostic, severity: validate.Severity, fragment: []const u8) bool {
    for (diagnostics) |diagnostic| {
        if (diagnostic.severity == severity and std.mem.indexOf(u8, diagnostic.message, fragment) != null) return true;
    }
    return false;
}

fn mentions(diagnostics: []const validate.Diagnostic, fragment: []const u8) bool {
    for (diagnostics) |diagnostic| {
        if (std.mem.indexOf(u8, diagnostic.message, fragment) != null) return true;
    }
    return false;
}

/// A small valid panorama, `width × width/2`.
fn panorama(width: u32) ![]u8 {
    const height = width / 2;
    const rgb = try allocator.alloc(f32, @as(usize, width) * height * 3);
    defer allocator.free(rgb);
    for (rgb, 0..) |*value, index| value.* = @as(f32, @floatFromInt(index % 7)) * 0.2;
    return hdr.encode(allocator, width, height, rgb, .rle);
}

fn checkScene(project: *Project, scene: []const u8) ![]validate.Diagnostic {
    var registry = try builtinRegistry();
    defer registry.deinit();
    try project.writeFile("scenes/main.json", scene);
    return validate.validateProject(allocator, project, &registry);
}

test "a valid Environment with a real HDRI raises nothing" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    var project = try Project.createWithOptions(allocator, sandbox.path(), "empty", "Sky", .{ .git = false });
    defer project.deinit();
    const bytes = try panorama(32);
    defer allocator.free(bytes);
    try project.writeFile("assets/skies/dusk.hdr", bytes);

    const diagnostics = try checkScene(&project,
        \\{"zigame_scene": 1, "entities": [
        \\  {"id": 0, "components": {"Transform": {}, "Camera": {}}},
        \\  {"id": 1, "name": "Environment", "components": {"Environment": {"sky": "hdri", "hdri": "assets/skies/dusk.hdr", "fog": "linear", "fog_start": 5, "fog_end": 50}}}
        \\]}
    );
    defer validate.freeDiagnostics(allocator, diagnostics);
    for (diagnostics) |diagnostic| std.debug.print("unexpected: {s}\n", .{diagnostic.message});
    try std.testing.expectEqual(@as(usize, 0), diagnostics.len);
}

test "an HDRI sky with no file, a missing file, a PNG, and a path out of the project are errors" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    var project = try Project.createWithOptions(allocator, sandbox.path(), "empty", "Sky", .{ .git = false });
    defer project.deinit();
    try project.writeFile("assets/fake.hdr", "P6\n2 2\n255\n");
    const cut = try panorama(32);
    defer allocator.free(cut);
    try project.writeFile("assets/cut.hdr", cut[0 .. cut.len - 20]);

    const scenes = [_]struct { scene: []const u8, expect: []const u8 }{
        .{ .scene = "{\"zigame_scene\": 1, \"entities\": [{\"id\": 0, \"name\": \"E\", \"components\": {\"Environment\": {\"sky\": \"hdri\"}}}]}", .expect = "hdri names no file" },
        .{ .scene = "{\"zigame_scene\": 1, \"entities\": [{\"id\": 0, \"name\": \"E\", \"components\": {\"Environment\": {\"sky\": \"hdri\", \"hdri\": \"assets/nope.hdr\"}}}]}", .expect = "does not exist" },
        .{ .scene = "{\"zigame_scene\": 1, \"entities\": [{\"id\": 0, \"name\": \"E\", \"components\": {\"Environment\": {\"sky\": \"hdri\", \"hdri\": \"assets/sky.png\"}}}]}", .expect = "is not a .hdr file" },
        .{ .scene = "{\"zigame_scene\": 1, \"entities\": [{\"id\": 0, \"name\": \"E\", \"components\": {\"Environment\": {\"sky\": \"hdri\", \"hdri\": \"assets/../../sky.hdr\"}}}]}", .expect = "leaves the project" },
        .{ .scene = "{\"zigame_scene\": 1, \"entities\": [{\"id\": 0, \"name\": \"E\", \"components\": {\"Environment\": {\"sky\": \"hdri\", \"hdri\": \"assets/fake.hdr\"}}}]}", .expect = "does not start with #?RADIANCE" },
        .{ .scene = "{\"zigame_scene\": 1, \"entities\": [{\"id\": 0, \"name\": \"E\", \"components\": {\"Environment\": {\"sky\": \"hdri\", \"hdri\": \"assets/cut.hdr\"}}}]}", .expect = "the file ends too early" },
    };
    for (scenes) |case| {
        const diagnostics = try checkScene(&project, case.scene);
        defer validate.freeDiagnostics(allocator, diagnostics);
        if (!has(diagnostics, .err, case.expect)) {
            for (diagnostics) |diagnostic| std.debug.print("got: {s}\n", .{diagnostic.message});
            std.debug.print("expected an error containing: {s}\n", .{case.expect});
            return error.TestExpectedError;
        }
        try std.testing.expect(mentions(diagnostics, "\"E\" (id 0)"));
    }
}

test "an HDRI path set while the sky is a gradient is only a warning" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    var project = try Project.createWithOptions(allocator, sandbox.path(), "empty", "Sky", .{ .git = false });
    defer project.deinit();
    const diagnostics = try checkScene(&project,
        \\{"zigame_scene": 1, "entities": [{"id": 0, "name": "E", "components": {"Environment": {"sky": "gradient", "hdri": "assets/nope.hdr"}}}]}
    );
    defer validate.freeDiagnostics(allocator, diagnostics);
    try std.testing.expect(has(diagnostics, .warn, "does not exist"));
    try std.testing.expect(!has(diagnostics, .err, "Environment"));
}

test "a panorama that is not 2:1 is a warning" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    var project = try Project.createWithOptions(allocator, sandbox.path(), "empty", "Sky", .{ .git = false });
    defer project.deinit();
    var square: [16 * 16 * 3]f32 = @splat(0.5);
    const bytes = try hdr.encode(allocator, 16, 16, &square, .flat);
    defer allocator.free(bytes);
    try project.writeFile("assets/square.hdr", bytes);
    const diagnostics = try checkScene(&project,
        \\{"zigame_scene": 1, "entities": [{"id": 0, "name": "E", "components": {"Environment": {"sky": "hdri", "hdri": "assets/square.hdr"}}}]}
    );
    defer validate.freeDiagnostics(allocator, diagnostics);
    try std.testing.expect(has(diagnostics, .warn, "twice as wide as it is tall"));
}

test "linear fog that ends before it starts is an error; exponential fog with no density a warning" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    var project = try Project.createWithOptions(allocator, sandbox.path(), "empty", "Sky", .{ .git = false });
    defer project.deinit();
    {
        const diagnostics = try checkScene(&project,
            \\{"zigame_scene": 1, "entities": [{"id": 0, "name": "E", "components": {"Environment": {"fog": "linear", "fog_start": 40, "fog_end": 40}}}]}
        );
        defer validate.freeDiagnostics(allocator, diagnostics);
        try std.testing.expect(has(diagnostics, .err, "fog_end (40) must be past fog_start (40)"));
    }
    {
        const diagnostics = try checkScene(&project,
            \\{"zigame_scene": 1, "entities": [{"id": 0, "name": "E", "components": {"Environment": {"fog": "exponential", "fog_density": 0}}}]}
        );
        defer validate.freeDiagnostics(allocator, diagnostics);
        try std.testing.expect(has(diagnostics, .warn, "fog_density 0"));
    }
}

test "a fog volume in a scene whose air is off is a warning, and none with it on" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    var project = try Project.createWithOptions(allocator, sandbox.path(), "empty", "Fog", .{ .git = false });
    defer project.deinit();
    inline for (.{ "false", "true" }) |on| {
        const diagnostics = try checkScene(&project, "{\"zigame_scene\": 1, \"entities\": [{\"id\": 0, \"name\": \"E\", \"components\": {\"Environment\": {\"air\": " ++ on ++ "}}}, {\"id\": 1, \"name\": \"Mist\", \"components\": {\"FogVolume\": {}}}]}");
        defer validate.freeDiagnostics(allocator, diagnostics);
        try std.testing.expectEqual(comptime std.mem.eql(u8, on, "false"), has(diagnostics, .warn, "FogVolume shows nothing"));
    }
}

test "a fog volume with no size, too many in one place, and a full sky that is no atmosphere are warnings" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    var project = try Project.createWithOptions(allocator, sandbox.path(), "empty", "Fog", .{ .git = false });
    defer project.deinit();
    const Case = struct { sky: []const u8 = "atmosphere", scale: []const u8 = "1", count: usize = 1, apart: usize = 1, want: ?[]const u8 = null };
    for ([_]Case{
        .{},
        .{ .count = 128 },
        // As many as you like, when no frame can see them all.
        .{ .count = 140, .apart = 50 },
        .{ .scale = "0", .want = "FogVolume shows nothing: its size" },
        .{ .count = 129, .want = "129 FogVolumes lie within" },
        .{ .sky = "gradient", .want = "atmosphere_model full changes nothing" },
    }) |case| {
        var scene: std.Io.Writer.Allocating = .init(allocator);
        defer scene.deinit();
        try scene.writer.print("{{\"zigame_scene\": 1, \"entities\": [{{\"id\": 0, \"name\": \"E\", \"components\": {{\"Environment\": {{\"air\": true, \"air_distance\": 200, \"sky\": \"{s}\", \"atmosphere_model\": \"full\"}}}}}}", .{case.sky});
        for (0..case.count) |index| {
            try scene.writer.print(", {{\"id\": {d}, \"name\": \"Mist\", \"components\": {{\"Transform\": {{\"position\": [{d}, 0, 0], \"scale\": [1, {s}, 1]}}, \"FogVolume\": {{}}}}}}", .{ index + 1, index * case.apart, case.scale });
        }
        try scene.writer.writeAll("]}");
        const diagnostics = try checkScene(&project, scene.written());
        defer validate.freeDiagnostics(allocator, diagnostics);
        for ([_][]const u8{ "FogVolume shows nothing: its size", "FogVolumes lie within", "atmosphere_model full changes nothing" }) |text| {
            const wanted = if (case.want) |want| std.mem.indexOf(u8, want, text) != null else false;
            try std.testing.expectEqual(wanted, has(diagnostics, .warn, text));
        }
    }
}

test "a second Environment is a warning that names the one that draws" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    var project = try Project.createWithOptions(allocator, sandbox.path(), "empty", "Sky", .{ .git = false });
    defer project.deinit();
    const diagnostics = try checkScene(&project,
        \\{"zigame_scene": 1, "entities": [
        \\  {"id": 3, "name": "Later", "components": {"Environment": {}}},
        \\  {"id": 1, "name": "First", "components": {"Environment": {}}}
        \\]}
    );
    defer validate.freeDiagnostics(allocator, diagnostics);
    try std.testing.expect(has(diagnostics, .warn, "2 Environment components"));
    try std.testing.expect(has(diagnostics, .warn, "\"First\" (id 1)"));
    // Every one is named, so the person knows which to remove.
    try std.testing.expect(has(diagnostics, .warn, "(\"First\" (id 1), \"Later\" (id 3))"));
    try std.testing.expect(validate.isOk(diagnostics));
}

test "more lamps than have a shadow at once are a warning where light bounces, with the number that helps" {
    const Case = struct { environment: []const u8, lamps: usize, apart: usize = 0, says: ?[]const u8 };
    for ([_]Case{
        // Up to sixteen have theirs by themselves.
        .{ .environment = "\"bounced_light\": \"medium\"", .lamps = 16, .says = null },
        .{ .environment = "\"bounced_light\": \"medium\"", .lamps = 17, .says = "the light of 17 lamps and spot lights that cast shadows meets around here, but only 16 have a shadow at once" },
        .{ .environment = "\"bounced_light\": \"medium\"", .lamps = 17, .says = "set Environment.shadow_lights to 17, or" },
        .{ .environment = "\"bounced_light\": \"medium\", \"shadow_lights\": 17", .lamps = 17, .says = null },
        .{ .environment = "\"bounced_light\": \"medium\", \"shadow_lights\": 4", .lamps = 6, .says = "set Environment.shadow_lights to 6, or" },
        .{ .environment = "\"bounced_light\": \"medium\", \"shadow_lights\": 64", .lamps = 70, .says = "set Environment.shadow_lights to 64 (the most there is), or" },
        // Forty along a road: the light of five meets.
        .{ .environment = "\"bounced_light\": \"medium\"", .lamps = 40, .apart = 9, .says = null },
        // Three metres apart that of thirteen, who all have a shadow.
        .{ .environment = "\"bounced_light\": \"medium\"", .lamps = 40, .apart = 3, .says = null },
        .{ .environment = "\"bounced_light\": \"medium\"", .lamps = 40, .apart = 2, .says = "the light of 19 lamps" },
        // A game from before light bounced looks as it did, and is told nothing.
        .{ .environment = "\"sky\": \"color\"", .lamps = 17, .says = null },
    }) |case| {
        var sandbox = try Sandbox.init();
        defer sandbox.deinit();
        var project = try Project.createWithOptions(allocator, sandbox.path(), "empty", "Lamps", .{ .git = false });
        defer project.deinit();
        var scene: std.Io.Writer.Allocating = .init(allocator);
        defer scene.deinit();
        try scene.writer.print("{{\"zigame_scene\": 1, \"entities\": [{{\"id\": 1, \"name\": \"Sky\", \"components\": {{\"Environment\": {{{s}}}}}}}", .{case.environment});
        // One that casts no shadow is not missed.
        try scene.writer.writeAll(", {\"id\": 2, \"name\": \"Glow\", \"components\": {\"Transform\": {}, \"Light\": {\"kind\": \"point\", \"cast_shadows\": false}}}");
        for (0..case.lamps) |index| try scene.writer.print(", {{\"id\": {d}, \"name\": \"Lamp {d}\", \"components\": {{\"Transform\": {{\"position\": [{d}, 0, 0]}}, \"Light\": {{\"kind\": \"{s}\", \"range\": 10}}}}}}", .{ index + 3, index, index * case.apart, if (index % 3 == 0) "spot" else "point" });
        try scene.writer.writeAll("]}");
        const diagnostics = try checkScene(&project, scene.written());
        defer validate.freeDiagnostics(allocator, diagnostics);
        errdefer for (diagnostics) |diagnostic| std.debug.print("\n{d} lamps, {s}: {s}\n", .{ case.lamps, case.environment, diagnostic.message });
        if (case.says) |fragment| try std.testing.expect(has(diagnostics, .warn, fragment)) else try std.testing.expect(!mentions(diagnostics, "at once"));
    }
}

test "out-of-range numbers are refused by the scene loader, naming the field" {
    var sandbox = try Sandbox.init();
    defer sandbox.deinit();
    var project = try Project.createWithOptions(allocator, sandbox.path(), "empty", "Sky", .{ .git = false });
    defer project.deinit();
    const diagnostics = try checkScene(&project,
        \\{"zigame_scene": 1, "entities": [{"id": 0, "name": "E", "components": {"Environment": {"sky_intensity": -2}}}]}
    );
    defer validate.freeDiagnostics(allocator, diagnostics);
    try std.testing.expect(has(diagnostics, .err, "sky_intensity"));
}
