//! `zigame check` on what glows too small to light a room, through the real
//! `validateProject` (`glow_check.zig`).
const std = @import("std");
const project_mod = @import("project.zig");
const validate = @import("validate.zig");
const registry_mod = @import("../ecs/component_registry.zig");
const components = @import("../components/mod.zig");
const cube_mesh = @import("../scene/mesh/cube.zig");
const glb_writer = @import("../assets/glb_writer.zig");

const Project = project_mod.Project;
const testing = std.testing;
const allocator = testing.allocator;

const Room = struct {
    tmp: testing.TmpDir,
    project: Project,

    fn init() !Room {
        var tmp = testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(testing.io, &buffer);
        return .{ .tmp = tmp, .project = try Project.createWithOptions(allocator, buffer[0..length], "empty", "Room", .{ .git = false }) };
    }

    fn deinit(self: *Room) void {
        self.project.deinit();
        self.tmp.cleanup();
    }

    /// What `check` says of `entities` in a room at that quality: how many lines about what
    /// glows, and whether one of them has `words` in it.
    fn says(self: *Room, quality: []const u8, entities: []const u8, words: []const u8) !struct { usize, bool } {
        var registry = registry_mod.ComponentRegistry.init(allocator);
        defer registry.deinit();
        try components.registerBuiltins(&registry);
        const scene = try std.fmt.allocPrint(allocator, "{{\"zigame_scene\": 1, \"entities\": [{{\"id\": 0, \"name\": \"Sky\", \"components\": {{\"Environment\": {{\"bounced_light\": \"{s}\"}}}}}}, {s}]}}", .{ quality, entities });
        defer allocator.free(scene);
        try self.project.writeFile("scenes/main.json", scene);
        const diagnostics = try validate.validateProject(allocator, &self.project, &registry);
        defer validate.freeDiagnostics(allocator, diagnostics);
        var count: usize = 0;
        var found = false;
        for (diagnostics) |diagnostic| {
            if (diagnostic.severity == .err) std.debug.print("{s}\n", .{diagnostic.message});
            try testing.expect(diagnostic.severity != .err);
            if (std.mem.indexOf(u8, diagnostic.message, "too small or too thin") == null) continue;
            count += 1;
            found = found or std.mem.indexOf(u8, diagnostic.message, words) != null;
        }
        return .{ count, found };
    }
};

/// A cube of that size with a material of that text, as a scene file has it.
fn thing(comptime id: []const u8, comptime name: []const u8, comptime at: []const u8, comptime size: []const u8, comptime material: []const u8) []const u8 {
    return "{\"id\": " ++ id ++ ", \"name\": \"" ++ name ++ "\", \"components\": {\"Transform\": {\"position\": [" ++ at ++ "], \"scale\": [" ++ size ++ "]}, \"MeshRenderer\": {\"mesh\": \"cube\"}, \"Material\": {" ++ material ++ "}}}";
}

fn lamp(comptime id: []const u8, comptime at: []const u8, comptime kind: []const u8) []const u8 {
    return "{\"id\": " ++ id ++ ", \"name\": \"Lamp\", \"components\": {\"Transform\": {\"position\": [" ++ at ++ "]}, \"Light\": {\"kind\": \"" ++ kind ++ "\"}}}";
}

const lit = "\"emissive\": [1, 0.8, 0.5, 1], \"emissive_strength\": 14";
const strip = thing("1", "Strip", "0, 2.4, -4", "4, 0.02, 0.02", lit);
const wide = thing("1", "Wide", "0, 2.4, -4", "4, 0.05, 0.05", lit);

const Case = struct { what: []const u8, quality: []const u8 = "medium", entities: []const u8, words: ?[]const u8 = null };
const cases = [_]Case{
    .{ .what = "a strip", .entities = strip, .words = "\"Strip\" (id 1): it glows, but is too small or too thin to light what is around it (its glow is smaller than about a computer screen): put a Light beside it" },
    .{ .what = "a strip and the sun", .entities = strip ++ ", " ++ lamp("2", "0, 2.4, -4", "directional"), .words = "\"Strip\"" },
    .{ .what = "a strip and a lamp across the room", .entities = strip ++ ", " ++ lamp("2", "0, 0.5, 0", "point"), .words = "\"Strip\"" },
    .{ .what = "a strip with lamps along it", .entities = strip ++ ", " ++ lamp("2", "-1, 2.3, -4", "point") ++ ", " ++ lamp("3", "1, 2.3, -4", "point") },
    .{ .what = "a strip while no light bounces", .quality = "off", .entities = strip },
    // A little wider than a strip: a part of its glow, and how much.
    .{ .what = "a strip of 5 cm", .entities = wide, .words = "\"Wide\" (id 1): it glows, but is too small or too thin to light what is around it with more than 50 % of its glow (its glow is smaller than about a computer screen): put a Light beside it" },
    .{ .what = "a strip of 5 cm with a lamp", .entities = wide ++ ", " ++ lamp("2", "0, 2.3, -4", "point") },
    .{ .what = "a strip of 5 cm and a bulb", .entities = wide ++ ", " ++ thing("2", "Bulb", "2, 0.4, 3", "0.12, 0.12, 0.12", lit), .words = "\"Wide\" (id 1) and 1 more: they glow, but each is too small or too thin to light what is around it with more than a part of its glow, the first with 50 % (" },
    .{ .what = "a tube of 10 cm in a ceiling", .entities = thing("1", "Tube", "0, 2.4, -4", "1.2, 0.05, 0.1", lit) },
    .{ .what = "a strip 6 cm high along a wall", .entities = thing("1", "Along", "0, 2, -4", "12, 0.06, 0.03", lit) },
    .{ .what = "a tube that throws nearly all", .entities = thing("1", "Tube", "0, 2.4, -4", "1.2, 0.05, 0.097", lit) },
    .{ .what = "a panel", .entities = thing("1", "Panel", "0, 2.5, 0", "0.6, 0.01, 0.6", lit) },
    .{ .what = "a screen", .entities = thing("1", "Screen", "0, 1, 0", "1.6, 0.9, 0.02", lit) },
    .{ .what = "a coin that shimmers", .entities = thing("1", "Coin", "0, 1, 0", "0.2, 0.2, 0.02", "\"emissive\": [1, 0.8, 0.2, 1], \"emissive_strength\": 1.5") },
    .{ .what = "a drawing without light", .entities = thing("1", "Arrow", "0, 1, 0", "0.3, 0.05, 0.05", lit ++ ", \"unlit\": true") },
    .{ .what = "a strip that doesn't glow", .entities = thing("1", "Rail", "0, 1, 0", "4, 0.02, 0.02", "\"emissive\": [1, 1, 1, 1], \"emissive_strength\": 0") },
    // The one whose light is missed most, once, however many there are.
    .{ .what = "a strip among smaller ones", .entities = thing("2", "Bulb", "2, 2.4, 0", "0.1, 0.1, 0.1", lit) ++ ", " ++ strip ++ ", " ++ thing("3", "Tube", "-2, 2.4, 0", "1.2, 0.01, 0.01", lit), .words = "\"Strip\" (id 1) and 2 more: they glow" },
    // One of them has its lamp.
    .{ .what = "a bulb beside a strip that is lit", .entities = thing("2", "Bulb", "2, 0.4, 3", "0.12, 0.12, 0.12", lit) ++ ", " ++ strip ++ ", " ++ lamp("4", "0, 2.3, -4", "point"), .words = "\"Bulb\" (id 2): it glows" },
};

test "glow_check: a strip without a lamp is told that it lights nothing, and one with a lamp beside it isn't" {
    var room: Room = try .init();
    defer room.deinit();
    for (cases) |case| {
        errdefer std.debug.print("of {s}\n", .{case.what});
        const count, const found = try room.says(case.quality, case.entities, case.words orelse "");
        try testing.expectEqual(@as(usize, @intFromBool(case.words != null)), count);
        try testing.expectEqual(case.words != null, found);
    }
}

test "glow_check: tiles that are a glowing floor together are told nothing, and bulbs along a path are" {
    var room: Room = try .init();
    defer room.deinit();
    for ([_]f32{ 0.2, 2 }, [_]bool{ false, true }) |step, small| {
        var entities: std.Io.Writer.Allocating = .init(allocator);
        defer entities.deinit();
        for (0..16) |index| {
            const at = [2]f32{ @as(f32, @floatFromInt(index % 4)) * step, @as(f32, @floatFromInt(index / 4)) * step };
            try entities.writer.print("{s}{{\"id\": {d}, \"components\": {{\"Transform\": {{\"position\": [{d}, 0, {d}], \"scale\": [0.19, 0.02, 0.19]}}, \"MeshRenderer\": {{\"mesh\": \"cube\"}}, \"Material\": {{" ++ lit ++ "}}}}}}", .{ if (index > 0) ", " else "", index + 1, at[0], at[1] });
        }
        const count, const found = try room.says("medium", entities.written(), "and 15 more");
        try testing.expectEqual(@as(usize, @intFromBool(small)), count);
        try testing.expectEqual(small, found);
    }
}

// Each would give as much as a Light of 0.05.
const weak = "\"emissive\": [1, 0.8, 0.5, 1], \"emissive_strength\": 5";
const weak_together = thing("1", "One", "0, 1, 0", "0.1, 0.1, 0.02", weak) ++ ", " ++ thing("2", "Two", "0.2, 1, 0", "0.1, 0.1, 0.02", weak) ++ ", " ++ thing("3", "Three", "0, 1.2, 0", "0.1, 0.1, 0.02", weak);
const weak_apart = thing("1", "One", "0, 1, 0", "0.1, 0.1, 0.02", weak) ++ ", " ++ thing("2", "Two", "3, 1, 0", "0.1, 0.1, 0.02", weak) ++ ", " ++ thing("3", "Three", "0, 1, 3", "0.1, 0.1, 0.02", weak);

test "glow_check: weak pieces close together are missed as one stronger thing is, and each by itself is no lamp" {
    var room: Room = try .init();
    defer room.deinit();
    for ([_][]const u8{ weak_together, weak_apart }, [_]bool{ true, false }) |entities, told| {
        const count, const found = try room.says("medium", entities, "\"One\" (id 1) and 2 more");
        try testing.expectEqual(@as(usize, @intFromBool(told)), count);
        try testing.expectEqual(told, found);
    }
}

test "glow_check: a model that glows by its own file and a material file count as a Material does" {
    var room: Room = try .init();
    defer room.deinit();
    var cube = try cube_mesh.cube(allocator);
    defer cube.deinit();
    const positions = try allocator.alloc([3]f32, cube.vertices.len);
    defer allocator.free(positions);
    const normals = try allocator.alloc([3]f32, cube.vertices.len);
    defer allocator.free(normals);
    for (cube.vertices, positions, normals) |vertex, *position, *normal| {
        position.* = .{ vertex.px * 0.1, vertex.py * 0.1, vertex.pz * 0.1 };
        normal.* = .{ vertex.nx, vertex.ny, vertex.nz };
    }
    const model = try glb_writer.encode(allocator, &.{
        .nodes = &.{.{ .name = "Lantern", .mesh = 0 }},
        .roots = &.{0},
        .materials = &.{.{ .name = "flame", .emissive = .{ 30, 20, 8 } }},
        .meshes = &.{.{ .name = "Lantern", .primitives = &.{.{ .positions = positions, .normals = normals, .indices = cube.indices, .material = 0 }} }},
    });
    defer allocator.free(model);
    try room.project.writeFile("assets/lantern.glb", model);
    try room.project.writeFile("assets/materials/neon.json", "{\"emissive\": [0.2, 1, 0.6, 1], \"emissive_strength\": 20}");
    const lantern = "{\"id\": 1, \"name\": \"Lantern\", \"components\": {\"Transform\": {\"position\": [0, 1, 0]}, \"MeshRenderer\": {\"mesh\": \"assets/lantern.glb\"}}}";
    const neon = "{\"id\": 2, \"name\": \"Neon\", \"components\": {\"Transform\": {\"position\": [0, 2, 0], \"scale\": [1.5, 0.02, 0.02]}, \"MeshRenderer\": {\"mesh\": \"cube\", \"material\": \"assets/materials/neon.json\"}}}";
    // As large as a lantern on a tower it lights what is around it.
    const large = "{\"id\": 1, \"name\": \"Lantern\", \"components\": {\"Transform\": {\"position\": [0, 1, 0], \"scale\": [6, 6, 6]}, \"MeshRenderer\": {\"mesh\": \"assets/lantern.glb\"}}}";
    for ([_][]const u8{ lantern, neon, large }, [_]?[]const u8{ "\"Lantern\"", "\"Neon\"", null }) |entities, words| {
        const count, const found = try room.says("high", entities, words orelse "");
        try testing.expectEqual(@as(usize, @intFromBool(words != null)), count);
        try testing.expectEqual(words != null, found);
    }
}
