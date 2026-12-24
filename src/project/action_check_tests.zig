//! `zigame check` on the actions a scene waits for, through the real
//! `validateProject`: a switch or a film's skip that no action of the project's own
//! input map works is named, and one that has its action raises nothing.
const std = @import("std");
const components = @import("../components/mod.zig");
const project_mod = @import("project.zig");
const registry_mod = @import("../ecs/component_registry.zig");
const validate = @import("validate.zig");

const allocator = std.testing.allocator;

const scene =
    \\{"zigame_scene": 1, "entities": [
    \\  {"id": 0, "name": "Camera", "components": {"Transform": {}, "Camera": {}}},
    \\  {"id": 1, "name": "Lever", "components": {"Transform": {}, "Switch": {"trigger": "interact"}}},
    \\  {"id": 2, "name": "Plate", "components": {"Transform": {}, "Switch": {"trigger": "enter"}}},
    \\  {"id": 3, "name": "Film", "components": {"Timeline": {"file": "timelines/gate.timeline.json", "skip_action": "leave"}}},
    \\  {"id": 4, "name": "Credits", "components": {"Timeline": {"file": "timelines/gate.timeline.json", "skip": "no", "skip_action": "leave"}}},
    \\  {"id": 5, "name": "Intro", "components": {"Timeline": {"file": "timelines/gate.timeline.json"}}}]}
;

/// What `zigame check` says of the actions of `scene` in a project whose
/// `project.json` has this `input`, or none.
fn expectSaid(input: ?[]const u8, expected: []const []const u8) !void {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const base = buffer[0..try tmp.dir.realPath(std.testing.io, &buffer)];
    const root = try std.fs.path.join(allocator, &.{ base, "proj" });
    defer allocator.free(root);
    var project = try project_mod.Project.createWithOptions(allocator, root, "empty", "Check", .{ .git = false });
    defer project.deinit();
    try project.writeFile("scenes/main.json", scene);
    try project.writeFile("timelines/gate.timeline.json", "{ \"length\": 2 }");
    if (input) |own| try project.setManifestKey(allocator, "input", own);
    var registry = registry_mod.ComponentRegistry.init(allocator);
    defer registry.deinit();
    try components.registerBuiltins(&registry);
    const diagnostics = try validate.validateProject(allocator, &project, &registry);
    defer validate.freeDiagnostics(allocator, diagnostics);
    var said: usize = 0;
    for (diagnostics) |diagnostic| {
        if (std.mem.indexOf(u8, diagnostic.message, "no action of the project's input map") == null) continue;
        if (said >= expected.len) {
            std.debug.print("more than expected: {s}\n", .{diagnostic.message});
            return error.MoreThanExpected;
        }
        try std.testing.expectEqualStrings(expected[said], diagnostic.message);
        try std.testing.expectEqual(validate.Severity.warn, diagnostic.severity);
        try std.testing.expectEqualStrings("scenes/main.json", diagnostic.path orelse "");
        said += 1;
    }
    try std.testing.expectEqual(expected.len, said);
}

test "check: a switch and a film's skip wait for an action the project's input map has" {
    const leave = "\"Film\" (id 3): Timeline.skip_action is \"leave\", which is no action of the project's input map, so nobody can skip it";
    // The built-in map has `interact` for the lever. `ui_back`, which `Intro` waits
    // for, every project has.
    try expectSaid(null, &.{leave ++ "; it has Horizontal, Vertical, LookX, LookY, left, right, up, down, …"});
    // One of its own has what it lists.
    try expectSaid(
        \\{"left": {"keys": ["A"]}, "light": {"keys": ["J"]}, "leaves": {"keys": ["L"]}}
    , &.{
        "\"Lever\" (id 1): Switch.action is \"interact\", which is no action of the project's input map, so nobody can use it; it has left, light, leaves",
        leave ++ " (did you mean \"leaves\"?)",
    });
    // For a hand of the keyboard counts too.
    try expectSaid(
        \\{"keyboard_hands": ["p1_", "p2_"], "local_players": 2, "p1_interact": {"keys": ["E"]}, "p2_interact": {"keys": ["O"]}, "leave": {"keys": ["L"]}}
    , &.{});
}
