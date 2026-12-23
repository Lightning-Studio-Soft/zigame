//! `zigame check` on triggers, combos, chords and contexts, through the real
//! `validateProject`: each thing that cannot work is named in the words of the
//! file, and an input map that uses all of them well raises nothing.
const std = @import("std");
const project_mod = @import("project.zig");
const validate = @import("validate.zig");
const registry_mod = @import("../ecs/component_registry.zig");
const components = @import("../components/mod.zig");

const Project = project_mod.Project;
const allocator = std.testing.allocator;
const expect = std.testing.expect;

/// What `check` says about a project with this `"input"` section and these
/// entities in its scene.
fn check(input: []const u8, entities: []const u8) ![]validate.Diagnostic {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const base = buffer[0..try tmp.dir.realPath(std.testing.io, &buffer)];
    const root = try std.fs.path.join(allocator, &.{ base, "proj" });
    defer allocator.free(root);
    var project = try Project.createWithOptions(allocator, root, "empty", "Check", .{ .git = false });
    defer project.deinit();
    const manifest = try std.fmt.allocPrint(allocator,
        \\{{ "name": "Check", "engine": "0.1.0", "default_scene": "scenes/main.json", "input": {s} }}
    , .{input});
    defer allocator.free(manifest);
    try project.writeFile("project.json", manifest);
    const scene = try std.fmt.allocPrint(allocator,
        \\{{"zigame_scene": 1, "entities": [{{"id": 0, "name": "Camera", "components": {{"Transform": {{}}, "Camera": {{}}}}}}{s}]}}
    , .{entities});
    defer allocator.free(scene);
    try project.writeFile("scenes/main.json", scene);
    try project.reloadManifest(allocator);
    var registry = registry_mod.ComponentRegistry.init(allocator);
    defer registry.deinit();
    try components.registerBuiltins(&registry);
    return validate.validateProject(allocator, &project, &registry);
}

fn says(diagnostics: []const validate.Diagnostic, severity: validate.Severity, fragment: []const u8) bool {
    for (diagnostics) |diagnostic| {
        if (diagnostic.severity == severity and std.mem.indexOf(u8, diagnostic.message, fragment) != null) return true;
    }
    std.debug.print("nothing of severity {s} says \"{s}\"; it said:\n", .{ @tagName(severity), fragment });
    for (diagnostics) |diagnostic| std.debug.print("  {s}: {s}\n", .{ @tagName(diagnostic.severity), diagnostic.message });
    return false;
}

test "an input map that uses triggers, chords, a combo and contexts well raises nothing" {
    const diagnostics = try check(
        \\{ "contexts": [{"name": "on_foot", "on": true}, {"name": "driving", "priority": 1, "alone": true}, {"name": "menu", "menus": true, "priority": 9}],
        \\  "Horizontal": { "kind": "axis", "keys": ["D"], "negative_keys": ["A"], "axes": ["leftx"], "curve": 1.5, "round": true, "reach": 0.9 },
        \\  "jump": { "keys": ["Space"], "buttons": ["south"], "trigger": "tap", "contexts": ["on_foot"] },
        \\  "charge": { "keys": ["Space"], "buttons": ["south"], "trigger": "hold", "seconds": 0.3, "contexts": ["on_foot"] },
        \\  "horn": { "keys": ["Space"], "contexts": ["driving"] },
        \\  "close": { "keys": ["Q"], "contexts": ["menu"] },
        \\  "save": { "keys": ["Left Ctrl+S"], "buttons": ["leftshoulder+start"] },
        \\  "special": { "combo": ["-Horizontal", "Horizontal", "jump"], "seconds": 0.5 } }
    ,
        \\, {"id": 1, "name": "Car", "components": {"Transform": {}, "InputContext": {"on": "driving"}}}
    );
    defer validate.freeDiagnostics(allocator, diagnostics);
    for (diagnostics) |diagnostic| {
        if (std.mem.indexOf(u8, diagnostic.message, "input") == null and std.mem.indexOf(u8, diagnostic.message, "Input") == null) continue;
        std.debug.print("said of a good map: {s}\n", .{diagnostic.message});
        return error.TestUnexpectedResult;
    }
}

test "check names every field an action cannot have, and keeps the rest" {
    const diagnostics = try check(
        \\{ "contexts": [{"name": "two words"}, {"name": "driving", "on": true, "priority": 900}],
        \\  "a": { "keys": ["A"], "trigger": "mash" },
        \\  "b": { "keys": ["B"], "trigger": "hold", "seconds": 60 },
        \\  "c": { "combo": ["a"] },
        \\  "d": { "kind": "axis", "axes": ["leftx"], "curve": 40 },
        \\  "e": { "keys": ["E"], "contexts": ["flying"] },
        \\  "f": { "keys": ["F"], "label": 7 },
        \\  "g": { "kind": "axis", "axes": ["leftx"], "trigger": "tap" },
        \\  "h": { "keys": ["H"], "seconds": 1 },
        \\  "i": { "combo": ["a", "nowhere", "-b"] },
        \\  "j": { "buttons": ["trigger+south"] },
        \\  "k": { "keys": ["K"], "contexts": ["driving"], "delay": 1 } }
    , "");
    defer validate.freeDiagnostics(allocator, diagnostics);
    try expect(says(diagnostics, .err, "input.contexts is up to 16 contexts"));
    try expect(says(diagnostics, .err, "input \"a\": trigger is press, tap, hold"));
    try expect(says(diagnostics, .err, "input \"b\": seconds and delay are 0 to 10"));
    try expect(says(diagnostics, .err, "input \"c\": combo is 2 to 8 action names"));
    try expect(says(diagnostics, .err, "input \"d\": reach is 0.1 to 1"));
    try expect(says(diagnostics, .err, "input \"e\": contexts names one that input.contexts does not have (driving)"));
    try expect(says(diagnostics, .err, "input \"f\": label is text"));
    try expect(says(diagnostics, .err, "input \"g\": tap is for a button, and this is an axis"));
    try expect(says(diagnostics, .warn, "input \"h\": press has no time"));
    try expect(says(diagnostics, .err, "its combo names \"nowhere\", and no action is called that"));
    try expect(says(diagnostics, .err, "its combo names \"-b\", the other end"));
    try expect(says(diagnostics, .err, "input \"j\": \"trigger+south\" holds \"trigger\""));
    try expect(says(diagnostics, .warn, "input \"k\": delay is for repeat"));
}

test "check names a context the map has not in a scene, and one nothing turns on" {
    const diagnostics = try check(
        \\{ "contexts": ["on_foot", "swimming", "cutscene"],
        \\  "jump": { "keys": ["Space"], "contexts": ["on_foot"] },
        \\  "dive": { "keys": ["Space"], "contexts": ["swimming"] } }
    ,
        \\, {"id": 1, "name": "Body", "components": {"Transform": {}, "InputContext": {"on": "on_foot, driving"}}}
        \\, {"id": 2, "name": "Door", "components": {"Transform": {}, "Trigger": {"reactions": [
        \\  {"on": "enter", "do": "enter_context", "target": "boating"},
        \\  {"on": "exit", "do": "leave_context", "target": "on_foot", "value": "99"},
        \\  {"on": "exit", "do": "leave_context"}]}}}
    );
    defer validate.freeDiagnostics(allocator, diagnostics);
    try expect(says(diagnostics, .err, "\"Body\" (id 1): InputContext.on names \"driving\""));
    try expect(says(diagnostics, .err, "(enter_context) names \"boating\""));
    try expect(says(diagnostics, .err, "(leave_context) is for player \"99\""));
    try expect(says(diagnostics, .err, "(leave_context) names no context"));
    try expect(says(diagnostics, .warn, "input.contexts \"swimming\": nothing turns it on"));
    try expect(says(diagnostics, .warn, "input.contexts \"cutscene\": no action belongs to it"));
    for (diagnostics) |diagnostic| {
        try expect(std.mem.indexOf(u8, diagnostic.message, "\"on_foot\": nothing turns it on") == null);
    }
}

test "check names an {action:...} in a label that no action answers, and lets one through that is there" {
    const diagnostics = try check(
        \\{ "jump": { "keys": ["Space"] }, "Horizontal": { "kind": "axis", "keys": ["D"], "negative_keys": ["A"] } }
    ,
        \\, {"id": 1, "name": "Good", "components": {"Label": {"text": "{action:jump} jumps, {action:Horizontal-} is left, {action:ui_accept} is Yes"}}},
        \\ {"id": 2, "name": "Bad", "components": {"Label": {"text": "{action:jmup} jumps"}}}
    );
    defer validate.freeDiagnostics(allocator, diagnostics);
    try expect(says(diagnostics, .err, "\"Bad\" (id 2): the label shows {action:jmup}, and project.json's input has no action called \"jmup\" (did you mean \"jump\"?)"));
    for (diagnostics) |diagnostic| try expect(std.mem.indexOf(u8, diagnostic.message, "Good") == null);
}

test "check names what of a controller an action or a row says wrong, and what nobody would feel" {
    const diagnostics = try check(
        \\{ "rumbles": [{"name": "cannon", "beats": [[1, 1, 0.1]]}], "lights": ["blue"],
        \\  "fire": { "axes": ["righttrigger"], "feel": "weapon" },
        \\  "gas": { "axes": ["righttrigger"], "feel": { "kind": "resist", "from": 4 } },
        \\  "jump": { "keys": ["Space"], "feel": "buzz" },
        \\  "LookX": { "kind": "axis", "axes": ["mousedx", "gyrox"] },
        \\  "steer": { "kind": "axis", "axes": ["gyrox"] },
        \\  "roll": { "kind": "axis", "axes": ["gyroz"] } }
    ,
        \\, {"id": 1, "name": "Gun", "components": {"Transform": {}, "Trigger": {"reactions": [
        \\  {"on": "enter", "do": "rumble", "value": "cannon, 0.5"},
        \\  {"on": "enter", "do": "rumble", "value": "canon"},
        \\  {"on": "enter", "do": "pad_light", "value": "#ff3300, 0.3"},
        \\  {"on": "exit", "do": "pad_light"}]}}},
        \\  {"id": 2, "name": "Lamp", "components": {"Transform": {}, "Timer": {"reactions": [
        \\  {"on": "timer", "do": "pad_light", "value": "red"}]}}}
    );
    defer validate.freeDiagnostics(allocator, diagnostics);
    try expect(says(diagnostics, .err, "input.lights is up to 8 colours"));
    try expect(says(diagnostics, .err, "input \"gas\": feel is none, resist, weapon or buzz"));
    try expect(says(diagnostics, .warn, "input \"jump\": feel is how a trigger pushes back, and this action has none"));
    try expect(says(diagnostics, .warn, "input \"LookX\": looking by turning the controller is each player's own choice"));
    try expect(says(diagnostics, .err, "there is no axis called \"gyroz\""));
    try expect(says(diagnostics, .err, "rumbles with \"canon\": no pattern has this name"));
    try expect(says(diagnostics, .err, "lights the controller with \"red\": a light is a colour"));
    for (diagnostics) |diagnostic| for ([_][]const u8{ "\"fire\"", "\"steer\"", "\"cannon", "#ff3300, 0.3\"" }) |good| {
        try expect(std.mem.indexOf(u8, diagnostic.message, good) == null);
    };
}

test "check says that nobody can join a game for one as it runs, and what a lost controller may do" {
    const one = try check("{ \"drop_in\": true, \"lost_controller\": \"wait\" }", "");
    defer validate.freeDiagnostics(allocator, one);
    try expect(says(one, .warn, "input.drop_in lets people join as the game runs, but it is a game for one"));
    try expect(says(one, .err, "input.lost_controller is \"pause\" or \"go_on\""));
    const four = try check("{ \"drop_in\": true, \"local_players\": 4, \"lost_controller\": \"pause\" }", "");
    defer validate.freeDiagnostics(allocator, four);
    for (four) |diagnostic| {
        if (std.mem.indexOf(u8, diagnostic.message, "input.") == null) continue;
        std.debug.print("unexpected: {s}\n", .{diagnostic.message});
        return error.TestUnexpectedResult;
    }
}

test "check says when the list of the player's controls is none, or names what is no action" {
    const slip = try check("{ \"controls\": [\"Horizontal\", \"jupm\"] }", "");
    defer validate.freeDiagnostics(allocator, slip);
    try expect(says(slip, .warn, "input.controls names \"jupm\", but no action is called that"));
    const word = try check("{ \"controls\": \"jump\" }", "");
    defer validate.freeDiagnostics(allocator, word);
    try expect(says(word, .err, "input.controls is the list of the actions a player has, up to 512 names: [\"Horizontal\", \"jump\"]"));
}
