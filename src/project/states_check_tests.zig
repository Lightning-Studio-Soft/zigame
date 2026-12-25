//! `zigame check` on animation state machines, through the real
//! `validateProject`: a good machine raises nothing; an unknown state, clip,
//! parameter, layer or event state is named with the nearest real one; a file
//! that is not there or does not read says so.
const std = @import("std");
const project_mod = @import("project.zig");
const validate = @import("validate.zig");
const registry_mod = @import("../ecs/component_registry.zig");
const components = @import("../components/mod.zig");
const puppet = @import("../animation/puppet_fixture.zig");
const hero_json = @import("../animation/states_tests.zig").hero_json;

const Project = project_mod.Project;
const allocator = std.testing.allocator;
const machine_path = "assets/animations/hero.states.json";

/// The version the project was made with, as `project.json` has it; null is
/// this one.
var made_with: ?[]const u8 = null;

/// What `zigame check` says about a project whose puppet runs `machine`
/// (null: no file) from `states` (the AnimationStates JSON).
fn checkMachine(machine: ?[]const u8, states: []const u8) ![]validate.Diagnostic {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const base = buffer[0..try tmp.dir.realPath(std.testing.io, &buffer)];
    const root = try std.fs.path.join(allocator, &.{ base, "proj" });
    defer allocator.free(root);
    var project = try Project.createWithOptions(allocator, root, "empty", "Check", .{ .git = false });
    defer project.deinit();
    const glb = try puppet.puppetGlb(allocator);
    defer allocator.free(glb);
    try project.writeFile("assets/puppet.glb", glb);
    if (made_with) |engine| try project.setManifestKey(allocator, "engine", engine);
    if (machine) |text| try project.writeFile(machine_path, text);
    const scene = try std.fmt.allocPrint(allocator,
        \\{{"zigame_scene": 1, "entities": [{{"id": 0, "name": "Camera", "components": {{"Transform": {{}}, "Camera": {{}}}}}},
        \\{{"id": 1, "name": "Hero", "components": {{"Transform": {{}}, "MeshRenderer": {{"mesh": "assets/puppet.glb"}},
        \\"Animator": {{}}, "AnimationLayers": {{"layers": [{{"name": "Arms", "clip": "", "bones": "Spine"}}]}},
        \\"AnimationStates": {s}}}}},
        \\{{"id": 2, "name": "Twin", "components": {{"Transform": {{}}, "MeshRenderer": {{"mesh": "assets/puppet.glb"}},
        \\"Animator": {{}}, "AnimationLayers": {{"layers": [{{"name": "Arms", "clip": "", "bones": "Spine"}}]}},
        \\"AnimationStates": {{"machine": "{s}"}}}}}}]}}
    , .{ states, machine_path });
    defer allocator.free(scene);
    try project.writeFile("scenes/main.json", scene);
    var registry = registry_mod.ComponentRegistry.init(allocator);
    defer registry.deinit();
    try components.registerBuiltins(&registry);
    return validate.validateProject(allocator, &project, &registry);
}

/// A finding of the state machines' check.
fn isMachines(diagnostic: validate.Diagnostic) bool {
    if (std.mem.eql(u8, diagnostic.path orelse "", machine_path)) return true;
    const words = [_][]const u8{ "AnimationStates", "the machine", "state machine", machine_path };
    for (words) |word| if (std.mem.indexOf(u8, diagnostic.message, word) != null) return true;
    return false;
}

const Expected = struct { severity: validate.Severity, path: []const u8, message: []const u8 };

fn expectExactly(machine: ?[]const u8, states: []const u8, expected: []const Expected) !void {
    const diagnostics = try checkMachine(machine, states);
    defer validate.freeDiagnostics(allocator, diagnostics);
    var found: usize = 0;
    for (diagnostics) |diagnostic| {
        if (!isMachines(diagnostic)) continue;
        if (found >= expected.len) {
            std.debug.print("more than expected: {s}\n", .{diagnostic.message});
            return error.TestUnexpectedResult;
        }
        const want = expected[found];
        std.testing.expectEqualStrings(want.message, diagnostic.message) catch |err| {
            std.debug.print("finding {d}\n", .{found});
            return err;
        };
        try std.testing.expectEqual(want.severity, diagnostic.severity);
        try std.testing.expectEqualStrings(want.path, diagnostic.path orelse "");
        found += 1;
    }
    try std.testing.expectEqual(expected.len, found);
}

const hero_states = "{\"machine\": \"" ++ machine_path ++ "\"}";

test "check: a machine whose every name is real raises nothing, for a crowd sharing it too" {
    try expectExactly(hero_json, hero_states, &.{});
}

test "check: each name a machine gets wrong is named, with the nearest real one" {
    var text = try allocator.dupe(u8, hero_json);
    defer allocator.free(text);
    const edits = [_][2][]const u8{
        .{ "\"to\": \"Run\"", "\"to\": \"Rn\"" },
        .{ "\"speed > 0.1\"", "\"sped > 0.1\"" },
        .{ "\"clip\": \"Lunge\"", "\"clip\": \"Lunje\"" },
        .{ "\"layer\": \"Arms\", \"clip\": \"Slash\"", "\"layer\": \"Arm\", \"clip\": \"Slash\"" },
        .{ "\"state\": \"Attack\"", "\"state\": \"Atack\"" },
        .{ "\"jump, grounded\"", "\"jump >\"" },
    };
    for (edits) |edit| {
        const next = try std.mem.replaceOwned(u8, allocator, text, edit[0], edit[1]);
        allocator.free(text);
        text = next;
    }
    try expectExactly(text, "{\"machine\": \"" ++ machine_path ++ "\", \"parameters\": [{\"name\": \"jmp\", \"value\": 1}], \"layers\": [{\"layer\": \"\", \"state\": \"Idel\"}]}", &.{
        .{ .severity = .err, .path = machine_path, .message = "transition 1 reads \"sped\", which is no parameter (did you mean \"speed\"?); it is never taken" },
        .{ .severity = .err, .path = machine_path, .message = "transition 3 goes to \"Rn\", which is no state (did you mean \"Run\"?)" },
        .{ .severity = .err, .path = machine_path, .message = "transition 5: \"jump >\" does not read: a comparison needs a number, true or false after it" },
        .{ .severity = .err, .path = machine_path, .message = "transition 7 goes from \"Rest\" on the layer \"Arms\" to \"Attack\" on the layer \"Arm\": a transition stays on its layer" },
        .{ .severity = .err, .path = machine_path, .message = "transition 8 goes from \"Attack\" on the layer \"Arm\" to \"Rest\" on the layer \"Arms\": a transition stays on its layer" },
        .{ .severity = .err, .path = machine_path, .message = "event 2 (\"hit\") is in \"Atack\", which is no state (did you mean \"Attack\"?)" },
        .{ .severity = .err, .path = "scenes/main.json", .message = "\"Hero\" (id 1): the machine assets/animations/hero.states.json plays states on the layer \"Arm\", which this entity's AnimationLayers lacks (did you mean \"Arms\"?)" },
        .{ .severity = .err, .path = "scenes/main.json", .message = "\"Hero\" (id 1): AnimationStates sets \"jmp\", which assets/animations/hero.states.json does not declare (did you mean \"jump\"?)" },
        .{ .severity = .warn, .path = "scenes/main.json", .message = "\"Hero\" (id 1): AnimationStates starts the Animator in \"Idel\", which assets/animations/hero.states.json does not have (did you mean \"Idle\"?); it starts in the layer's first state" },
        .{ .severity = .err, .path = "scenes/main.json", .message = "\"Hero\" (id 1): the state \"Jump\" of assets/animations/hero.states.json plays \"Lunje\", which is no clip of assets/puppet.glb and no BlendTree on this entity or a child of it (did you mean \"Lunge\"?)" },
        .{ .severity = .err, .path = "scenes/main.json", .message = "\"Twin\" (id 2): the machine assets/animations/hero.states.json plays states on the layer \"Arm\", which this entity's AnimationLayers lacks (did you mean \"Arms\"?)" },
    });
}

test "check: no machine named, a file that is not there, and one that does not read" {
    try expectExactly(hero_json, "{\"machine\": \"\"}", &.{
        .{ .severity = .err, .path = "scenes/main.json", .message = "\"Hero\" (id 1): AnimationStates names no machine: set machine to a file under assets/ (assets/animations/hero.states.json)" },
    });
    try expectExactly(null, hero_states, &.{
        .{ .severity = .err, .path = "scenes/main.json", .message = "\"Hero\" (id 1): AnimationStates names the machine \"assets/animations/hero.states.json\", which is not there" },
    });
    try expectExactly("{\"state\": []}", hero_states, &.{
        .{ .severity = .err, .path = machine_path, .message = "not an animation state machine: AnimationMachine has no field \"state\"" },
    });
    try expectExactly("{\"parameters\": [{\"name\": \"time\"}], \"states\": [{\"name\": \"Idle\", \"clip\": \"Stand\"}]}", hero_states, &.{
        .{ .severity = .err, .path = machine_path, .message = "a parameter may not be called \"time\": time, progress and finished are the machine's own words" },
    });
}

/// 110 letters, and there is room for 95.
const long_event = "effect:magic/a_name_somebody_wrote_to_say_everything_there_is_to_say_about_this_blow@mixamorig:RightHandThumb4";

test "check: an event that plays an effect or names a bone that is not there, and one with too long a name" {
    var text = try allocator.dupe(u8, hero_json);
    defer allocator.free(text);
    for ([_][2][]const u8{
        .{ "\"name\": \"step\"", "\"name\": \"effect:dsut@Foot\"" },
        .{ "\"name\": \"hit\"", "\"name\": \"effect:hit_stone@Hnd\"" },
        .{ "\"name\": \"takeoff\"", "\"name\": \"" ++ long_event ++ "\"" },
    }) |edit| {
        const next = try std.mem.replaceOwned(u8, allocator, text, edit[0], edit[1]);
        allocator.free(text);
        text = next;
    }
    // The bone is asked of the model, once for the two who share it.
    try expectExactly(text, hero_states, &.{
        .{ .severity = .err, .path = machine_path, .message = "event 3 (\"" ++ long_event[0..96] ++ "...\") is left out: its name is 110 letters long, and the most is 95" },
        .{ .severity = .warn, .path = machine_path, .message = "event 1: plays \"dsut\", and there is no such effect; did you mean \"dust\"?" },
        .{ .severity = .warn, .path = "scenes/main.json", .message = "\"Hero\" (id 1): event 2 of assets/animations/hero.states.json plays \"hit_stone\" on the bone \"Hnd\", which assets/puppet.glb does not have (did you mean \"Hand\"?); it plays at the character's own place" },
    });
}

test "check: an event a game made with 1.0 calls effect:whatever is its own, and nothing is said of it" {
    const text = try std.mem.replaceOwned(u8, allocator, hero_json, "\"name\": \"hit\"", "\"name\": \"effect:mine@Hnd\"");
    defer allocator.free(text);
    made_with = "\"1.0.0\"";
    defer made_with = null;
    try expectExactly(text, hero_states, &.{});
}

test "check: events that play effects that are there, on bones the model has, raise nothing" {
    const text = try std.mem.replaceOwned(u8, allocator, hero_json, "\"name\": \"hit\"", "\"name\": \"effect:hit_stone@Hand\"");
    defer allocator.free(text);
    try expectExactly(text, hero_states, &.{});
}
