//! `zigame check` on cues, through the real `validateProject`: a good one
//! raises nothing, and whatever would play nothing in the game is named with
//! its file and line.
const std = @import("std");
const project_mod = @import("project.zig");
const validate = @import("validate.zig");
const registry_mod = @import("../ecs/component_registry.zig");
const components = @import("../components/mod.zig");

const Project = project_mod.Project;
const allocator = std.testing.allocator;

const Expected = struct { severity: validate.Severity, path: []const u8, line: ?u32 = null, message: []const u8 };

/// What `zigame check` says of a project with these cue files and a trigger
/// whose rows are `rows`, as far as it is about cues, in order.
fn expectExactly(files: []const [2][]const u8, rows: []const u8, expected: []const Expected) !void {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const base = buffer[0..try tmp.dir.realPath(std.testing.io, &buffer)];
    const root = try std.fs.path.join(allocator, &.{ base, "proj" });
    defer allocator.free(root);
    var project = try Project.createWithOptions(allocator, root, "empty", "Check", .{ .git = false });
    defer project.deinit();
    try project.writeFile("prefabs/sparks.json", "{ \"zigame_scene\": 1, \"entities\": [ { \"id\": 0, \"name\": \"Sparks\", \"components\": { \"Transform\": {}, \"ParticleEmitter\": {} } } ] }");
    try project.writeFile("assets/hit.wav", "RIFF");
    for (files) |file| try project.writeFile(file[0], file[1]);
    const scene = try std.fmt.allocPrint(allocator,
        \\{{"zigame_scene": 1, "entities": [{{"id": 0, "name": "Camera", "components": {{"Transform": {{}}, "Camera": {{}}}}}},
        \\{{"id": 1, "name": "Plate", "components": {{"Transform": {{}}, "Trigger": {{"reactions": {s}}}}}}}]}}
    , .{rows});
    defer allocator.free(scene);
    try project.writeFile("scenes/main.json", scene);
    var registry = registry_mod.ComponentRegistry.init(allocator);
    defer registry.deinit();
    try components.registerBuiltins(&registry);
    const diagnostics = try validate.validateProject(allocator, &project, &registry);
    defer validate.freeDiagnostics(allocator, diagnostics);
    var found: usize = 0;
    for (diagnostics) |one| {
        const path = one.path orelse "";
        if (!std.mem.startsWith(u8, path, "cues/") and std.mem.indexOf(u8, one.message, "cue") == null and std.mem.indexOf(u8, one.message, "assets/nope") == null) continue;
        if (found >= expected.len) {
            std.debug.print("more than expected: {s}: {s}\n", .{ path, one.message });
            return error.TestUnexpectedResult;
        }
        const want = expected[found];
        try std.testing.expectEqualStrings(want.path, path);
        if (std.mem.indexOf(u8, one.message, want.message) == null) {
            std.debug.print("expected \"{s}\" in: {s}\n", .{ want.message, one.message });
            return error.TestUnexpectedResult;
        }
        try std.testing.expectEqual(want.severity, one.severity);
        if (want.line) |line| try std.testing.expectEqual(@as(?u32, line), one.line);
        found += 1;
    }
    try std.testing.expectEqual(expected.len, found);
}

const good = "{ \"effect\": \"prefabs/sparks.json\", \"sound\": \"assets/hit.wav\", \"animation\": \"Flinch\", \"layer\": \"Upper\" }";

test "a cue that plays raises nothing, by its name, in a folder, as a sound and as a prefab" {
    try expectExactly(&.{
        .{ "cues/hit.cue.json", good },
        .{ "cues/doors/slam.cue.json", "{ \"sound\": \"assets/hit.wav\" }" },
        .{ "cues/blast.cue.json", "{ \"effect\": \"explosion\" }" },
        .{ "cues/own.cue.json", "{ \"effect\": \"boss/puff\" }" },
        .{ "effects/boss/puff.effect.json", "{\"length\": 0.5, \"emitters\": [{\"name\": \"bits\", \"burst\": 6, \"life\": 0.5}]}" },
    },
        \\[{"on": "enter", "do": "cue", "target": "hit", "value": "other"}, {"on": "exit", "do": "cue", "target": "doors/slam"},
        \\ {"on": "enter", "do": "cue", "target": "assets/hit.wav"}, {"on": "enter", "do": "cue", "target": "prefabs/sparks.json"},
        \\ {"on": "enter", "do": "cue", "target": "effects/boss/puff.effect.json"}]
    , &.{});
}

test "an effect may live in a package, and may have 64 entities and no more" {
    var text: std.Io.Writer.Allocating = .init(allocator);
    defer text.deinit();
    for ([_]usize{ 64, 65 }) |entities| {
        text.clearRetainingCapacity();
        try text.writer.writeAll("{ \"zigame_scene\": 1, \"entities\": [ { \"id\": 0, \"name\": \"Big\", \"components\": { \"Transform\": {} } }");
        for (1..entities) |index| try text.writer.print(", {{ \"id\": {d}, \"name\": \"Part\", \"parent\": {d}, \"components\": {{ \"Transform\": {{}} }} }}", .{ index, (index - 1) / 8 });
        try text.writer.writeAll(" ] }");
        try expectExactly(&.{
            .{ "packages/fx/prefabs/big.json", text.written() },
            .{ "cues/big.cue.json", "{ \"effect\": \"packages/fx/prefabs/big.json\" }" },
        }, "[]", if (entities == 64) &.{} else &.{
            .{ .severity = .err, .path = "cues/big.cue.json", .line = 1, .message = "has 65 entities, and an effect 64 at most" },
        });
    }
}

test "a cue file that would play nothing is named, with the line" {
    try expectExactly(&.{
        .{ "cues/a_typo.cue.json", "{ \"effekt\": \"prefabs/sparks.json\" }" },
        .{ "cues/b_broken.cue.json", "{ \"effect\": " },
        .{ "cues/c_empty.cue.json", "{}" },
        .{ "cues/d_gone.cue.json", "{\n  \"life\": 2,\n  \"effect\": \"prefabs/smoke.json\",\n  \"sound\": \"assets/nope.wav\"\n}" },
        .{ "cues/e_model.cue.json", "{ \"effect\": \"assets/sparks.glb\" }" },
        .{ "cues/e_typo.cue.json", "{\n  \"effect\": \"expolsion\"\n}" },
        .{ "cues/f_layer.cue.json", "{ \"sound\": \"assets/hit.wav\", \"layer\": \"Upper\" }" },
    }, "[]", &.{
        .{ .severity = .err, .path = "cues/a_typo.cue.json", .message = "Cue has no field \"effekt\"" },
        .{ .severity = .err, .path = "cues/b_broken.cue.json", .message = "not valid JSON" },
        .{ .severity = .warn, .path = "cues/c_empty.cue.json", .message = "plays nothing" },
        .{ .severity = .err, .path = "cues/d_gone.cue.json", .line = 3, .message = "effect \"prefabs/smoke.json\" does not exist" },
        .{ .severity = .err, .path = "cues/d_gone.cue.json", .line = 4, .message = "sound \"assets/nope.wav\" does not exist" },
        .{ .severity = .err, .path = "cues/e_model.cue.json", .message = "effect is a prefab" },
        .{ .severity = .err, .path = "cues/e_typo.cue.json", .line = 2, .message = "no effects/expolsion.effect.json, and no ready effect" },
        .{ .severity = .warn, .path = "cues/f_layer.cue.json", .message = "no animation to play" },
    });
}

/// A prefab with a lamp in it: `light` is what the `Light` says besides being
/// a point, and it stands `height` metres above the effect's own middle.
fn lampPrefab(buffer: []u8, light: []const u8, height: f32) []const u8 {
    return std.fmt.bufPrint(buffer,
        \\{{ "zigame_scene": 1, "entities": [
        \\  {{ "id": 0, "name": "Flash", "components": {{ "Transform": {{}} }} }},
        \\  {{ "id": 1, "name": "Glare", "parent": 0, "components": {{ "Transform": {{ "position": [0, {d}, 0] }}, "Light": {{ "kind": "point"{s} }} }} }} ] }}
    , .{ height, light }) catch unreachable;
}

test "an effect whose lamp stands inside whoever the cue is about is a hint; one that casts no shadow or hangs above is not" {
    var buffers: [3][400]u8 = undefined;
    try expectExactly(&.{
        .{ "prefabs/inside.json", lampPrefab(&buffers[0], "", 0.1) },
        .{ "prefabs/bare.json", lampPrefab(&buffers[1], ", \"cast_shadows\": false", 0.1) },
        .{ "prefabs/above.json", lampPrefab(&buffers[2], "", 2) },
        .{ "cues/a_inside.cue.json", "{\n  \"life\": 0.5,\n  \"effect\": \"prefabs/inside.json\"\n}" },
        .{ "cues/b_bare.cue.json", "{ \"effect\": \"prefabs/bare.json\" }" },
        .{ "cues/c_above.cue.json", "{ \"effect\": \"prefabs/above.json\" }" },
    }, "[]", &.{
        .{ .severity = .info, .path = "cues/a_inside.cue.json", .line = 3, .message = "the light \"Glare\" of its effect" },
    });
}

test "a row of a prefab whose cue is no file is named as well, and what else it names is the scene's to answer" {
    try expectExactly(&.{
        .{ "cues/hit.cue.json", good },
        .{
            "prefabs/barrel.json",
            \\{"zigame_scene":1,"entities":[{"id":0,"name":"Barrel","components":{"Transform":{},"Trigger":{"reactions":[
            \\ {"on":"enter","do":"cue","target":"hti"},{"on":"enter","do":"cue","target":"hit"},{"on":"enter","do":"add_to_variable","target":"cues_heard","value":"1"}]}}}]}
        },
    }, "[]", &.{
        .{ .severity = .err, .path = "prefabs/barrel.json", .message = "\"Barrel\" (id 0): Trigger reaction 1 plays the cue \"hti\", and there is no cues/hti.cue.json" },
    });
}

test "a row whose cue is no file, or is about nobody, is named" {
    try expectExactly(&.{.{ "cues/hit.cue.json", good }},
        \\[{"on": "enter", "do": "cue", "target": "hti"}, {"on": "enter", "do": "cue"},
        \\ {"on": "enter", "do": "cue", "target": "assets/nope.wav"}, {"on": "enter", "do": "cue", "target": "hit", "value": "them"}]
    , &.{
        .{ .severity = .err, .path = "scenes/main.json", .message = "there is no cues/hti.cue.json" },
        .{ .severity = .err, .path = "scenes/main.json", .message = "plays no cue" },
        .{ .severity = .err, .path = "scenes/main.json", .message = "\"assets/nope.wav\", which does not exist" },
        .{ .severity = .warn, .path = "scenes/main.json", .message = "about \"them\"" },
    });
}
