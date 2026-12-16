//! `zigame check` on fights, through the real `validateProject`: a bad moveset
//! is named by its place in the file, a fighter or a stage that points at
//! nothing is an error, and a correct fight raises nothing.
const std = @import("std");
const project_mod = @import("project.zig");
const validate = @import("validate.zig");
const registry_mod = @import("../ecs/component_registry.zig");
const components = @import("../components/mod.zig");

const Project = project_mod.Project;
const allocator = std.testing.allocator;

const rei_json = @embedFile("../fighting/fixtures/rei.moves.json");

fn mentions(diagnostics: []const validate.Diagnostic, severity: validate.Severity, path: ?[]const u8, fragment: []const u8) bool {
    for (diagnostics) |diagnostic| {
        if (diagnostic.severity != severity) continue;
        if (std.mem.indexOf(u8, diagnostic.message, fragment) == null) continue;
        if (path) |expected| {
            const actual = diagnostic.path orelse continue;
            if (!std.mem.eql(u8, expected, actual)) continue;
        }
        return true;
    }
    return false;
}

fn fightMentions(diagnostics: []const validate.Diagnostic) usize {
    var count: usize = 0;
    for (diagnostics) |diagnostic| {
        const about_fight = std.mem.indexOf(u8, diagnostic.message, "Fight") != null or
            std.mem.indexOf(u8, diagnostic.message, "moveset") != null or
            (diagnostic.path != null and std.mem.endsWith(u8, diagnostic.path.?, ".moves.json"));
        if (about_fight) count += 1;
    }
    return count;
}

/// The diagnostics for a project holding `files` (path, text) and a scene of `entities_json`.
fn check(files: []const [2][]const u8, entities_json: []const u8) ![]validate.Diagnostic {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const length = try tmp.dir.realPath(std.testing.io, &buffer);
    const root = try std.fs.path.join(allocator, &.{ buffer[0..length], "proj" });
    defer allocator.free(root);
    var project = try Project.createWithOptions(allocator, root, "empty", "Check", .{ .git = false });
    defer project.deinit();
    for (files) |file| try project.writeFile(file[0], file[1]);
    const scene = try std.fmt.allocPrint(allocator, "{{\"zigame_scene\": 1, \"entities\": [{{\"id\": 0, \"name\": \"Camera\", \"components\": {{\"Transform\": {{}}, \"Camera\": {{}}}}}}{s}]}}", .{entities_json});
    defer allocator.free(scene);
    try project.writeFile("scenes/main.json", scene);
    var registry = registry_mod.ComponentRegistry.init(allocator);
    defer registry.deinit();
    try components.registerBuiltins(&registry);
    return validate.validateProject(allocator, &project, &registry);
}

const good_fight =
    \\, {"id": 1, "name": "Rei", "components": {"Transform": {}, "Fighter": {"moveset": "assets/fighters/rei.moves.json"}}},
    \\{"id": 2, "name": "Kai", "components": {"Transform": {}, "Fighter": {"moveset": "assets/fighters/rei.moves.json", "player": 2}}},
    \\{"id": 3, "name": "Stage", "components": {"Transform": {}, "FightStage": {"fighter_a": 1, "fighter_b": 2}}}
;

test "a correct fight raises nothing" {
    const diagnostics = try check(&.{.{ "assets/fighters/rei.moves.json", rei_json }}, good_fight);
    defer validate.freeDiagnostics(allocator, diagnostics);
    try std.testing.expectEqual(@as(usize, 0), fightMentions(diagnostics));
}

test "a bad moveset is an error named by its place in the file" {
    const broken = "{\"moves\": [{\"name\": \"5L\", \"command\": \"L\", \"frames\": 10, \"boxes\": [{\"frames\": [4, 12], \"kind\": \"hit\", \"box\": [0, 1, 0.5, 0.2]}]}]}";
    const diagnostics = try check(&.{.{ "assets/fighters/bad.moves.json", broken }}, "");
    defer validate.freeDiagnostics(allocator, diagnostics);
    try std.testing.expect(mentions(diagnostics, .err, "assets/fighters/bad.moves.json", "moves[0].boxes[0]: frame 12 is past the move's 10 frames"));
}

test "a fighter without its moveset and a stage that points at nothing are errors" {
    const fight =
        \\, {"id": 1, "name": "Rei", "components": {"Transform": {}, "Fighter": {"moveset": "assets/fighters/gone.moves.json"}}},
        \\{"id": 2, "name": "Kai", "components": {"Transform": {}, "Fighter": {}}},
        \\{"id": 3, "name": "Prop", "components": {"Transform": {}}},
        \\{"id": 4, "name": "Stage", "components": {"Transform": {}, "FightStage": {"fighter_a": 3, "fighter_b": 9}}},
        \\{"id": 5, "name": "Twice", "components": {"Transform": {}, "FightStage": {"fighter_a": 1, "fighter_b": 1}}}
    ;
    const diagnostics = try check(&.{}, fight);
    defer validate.freeDiagnostics(allocator, diagnostics);
    try std.testing.expect(mentions(diagnostics, .err, null, "moveset \"assets/fighters/gone.moves.json\" does not exist"));
    try std.testing.expect(mentions(diagnostics, .err, null, "\"Kai\" (id 2): Fighter has no moveset"));
    try std.testing.expect(mentions(diagnostics, .err, null, "FightStage.fighter_a names entity 3, which has no Fighter"));
    try std.testing.expect(mentions(diagnostics, .err, null, "FightStage.fighter_b names entity 9, which is not in the scene"));
    try std.testing.expect(mentions(diagnostics, .err, null, "FightStage names the same fighter twice"));
}

const fox_glb = @embedFile("../assets/fixtures/Fox.glb");

/// A moveset whose states play the Fox's clips (Survey, Walk, Run), with one
/// move that names a clip the Fox does not have.
const fox_moves =
    \\{ "name": "Fox",
    \\  "animation": { "idle": "Survey", "walk_forward": "Walk", "walk_back": "Walk", "crouch": "Survey",
    \\                 "jump": "Run", "hitstun": "Survey", "blockstun": "Survey", "knockdown": "Survey" },
    \\  "moves": [
    \\    { "name": "5L", "command": "L", "frames": 16, "clip": "Punch" },
    \\    { "name": "5H", "command": "H", "frames": 30, "clip": "Run" }
    \\  ] }
;

test "two fighters on one player's actions are a warning, until they differ" {
    const mirrored =
        \\, {"id": 1, "name": "Rei", "components": {"Transform": {}, "Fighter": {"moveset": "assets/fighters/rei.moves.json"}}},
        \\{"id": 2, "name": "Kai", "components": {"Transform": {}, "Fighter": {"moveset": "assets/fighters/rei.moves.json"}}},
        \\{"id": 3, "name": "Stage", "components": {"Transform": {}, "FightStage": {"fighter_a": 1, "fighter_b": 2}}}
    ;
    const diagnostics = try check(&.{.{ "assets/fighters/rei.moves.json", rei_json }}, mirrored);
    defer validate.freeDiagnostics(allocator, diagnostics);
    try std.testing.expect(mentions(diagnostics, .warn, "scenes/main.json", "\"Stage\" (id 3): both its fighters answer to player 1, so one person's controls move them both: give one Fighter player 2"));

    // Training, where the dummy is nobody's.
    const trained = try std.mem.replaceOwned(u8, allocator, mirrored, "\"fighter_b\": 2", "\"fighter_b\": 2, \"training\": true, \"dummy\": \"block_all\"");
    defer allocator.free(trained);
    const training = try check(&.{.{ "assets/fighters/rei.moves.json", rei_json }}, trained);
    defer validate.freeDiagnostics(allocator, training);
    try std.testing.expectEqual(@as(usize, 0), fightMentions(training));

    // One keyboard, told apart by the prefix, which the input map declares.
    const prefixed = try std.mem.replaceOwned(u8, allocator, mirrored, "\"name\": \"Kai\", \"components\": {\"Transform\": {}, \"Fighter\": {", "\"name\": \"Kai\", \"components\": {\"Transform\": {}, \"Fighter\": {\"input_prefix\": \"p2_\", ");
    defer allocator.free(prefixed);
    const shared = try check(&.{ .{ "assets/fighters/rei.moves.json", rei_json }, .{ "project.json", p2_manifest } }, prefixed);
    defer validate.freeDiagnostics(allocator, shared);
    try std.testing.expectEqual(@as(usize, 0), fightMentions(shared));
}

/// The default actions and player 2's, on keys alone.
const p2_manifest =
    \\{"name": "Check", "engine": "0.1.0", "default_scene": "scenes/main.json", "input": {
    \\  "left": {"keys": ["A"]}, "right": {"keys": ["D"]}, "light": {"keys": ["J"]},
    \\  "p2_left": {"keys": ["Left"]}, "p2_right": {"keys": ["Right"]}, "p2_light": {"keys": ["Keypad 1"]}}}
;

// Run 8: every fighter read names some setups never press. Check says which.
test "a fighter nothing can move is a warning: names the map lacks, or no pad for its player" {
    // A prefix the map does not declare, on one player: nothing moves Kai.
    const typo =
        \\, {"id": 1, "name": "Rei", "components": {"Transform": {}, "Fighter": {"moveset": "assets/fighters/rei.moves.json"}}},
        \\{"id": 2, "name": "Kai", "components": {"Transform": {}, "Fighter": {"moveset": "assets/fighters/rei.moves.json", "input_prefix": "p3_"}}},
        \\{"id": 3, "name": "Stage", "components": {"Transform": {}, "FightStage": {"fighter_a": 1, "fighter_b": 2}}}
    ;
    const lost = try check(&.{ .{ "assets/fighters/rei.moves.json", rei_json }, .{ "project.json", p2_manifest } }, typo);
    defer validate.freeDiagnostics(allocator, lost);
    try std.testing.expect(mentions(lost, .warn, "scenes/main.json", "\"Kai\" (id 2): the input map declares none of the actions this Fighter reads (p3_left, p3_special …)"));
    try std.testing.expect(!mentions(lost, .warn, null, "\"Rei\" (id 1)"));

    // Two at the machine, and the map's actions on keys alone: neither pad moves anyone.
    const two = try std.mem.replaceOwned(u8, allocator, p2_manifest, "\"input\": {", "\"input\": {\"local_players\": 2, ");
    defer allocator.free(two);
    const prefixed = try std.mem.replaceOwned(u8, allocator, typo, "\"input_prefix\": \"p3_\"", "\"input_prefix\": \"p2_\", \"player\": 2");
    defer allocator.free(prefixed);
    const keys_only = try check(&.{ .{ "assets/fighters/rei.moves.json", rei_json }, .{ "project.json", two } }, prefixed);
    defer validate.freeDiagnostics(allocator, keys_only);
    try std.testing.expect(mentions(keys_only, .warn, "scenes/main.json", "\"Kai\" (id 2): player 2's controller drives nothing on this Fighter: none of its actions (p2_special …) is bound to a gamepad button or stick"));
    try std.testing.expect(mentions(keys_only, .warn, "scenes/main.json", "\"Rei\" (id 1): player 1's controller drives nothing"));

    // A button on each set: quiet.
    const pads = try std.mem.replaceOwned(u8, allocator, two, "\"keys\": [\"J\"]}", "\"keys\": [\"J\"], \"buttons\": [\"west\"]}");
    defer allocator.free(pads);
    const pads_too = try std.mem.replaceOwned(u8, allocator, pads, "\"keys\": [\"Keypad 1\"]}", "\"keys\": [\"Keypad 1\"], \"buttons\": [\"west\"]}");
    defer allocator.free(pads_too);
    const bound = try check(&.{ .{ "assets/fighters/rei.moves.json", rei_json }, .{ "project.json", pads_too } }, prefixed);
    defer validate.freeDiagnostics(allocator, bound);
    try std.testing.expectEqual(@as(usize, 0), fightMentions(bound));
}

// Run 9: Afterimage moves its fighters from Lua on purpose, and every check
// told it that only a script moves them — a warning the agent learned to skip.
test "a fighter a script moves is not a warning: a script calling zigame.fight.set_input answers it, a comment does not" {
    // Kai reads p3_ names the map does not declare.
    const fight =
        \\, {"id": 1, "name": "Rei", "components": {"Transform": {}, "Fighter": {"moveset": "assets/fighters/rei.moves.json"}}},
        \\{"id": 2, "name": "Kai", "components": {"Transform": {}, "Fighter": {"moveset": "assets/fighters/rei.moves.json", "input_prefix": "p3_"}}},
        \\{"id": 3, "name": "Stage", "components": {"Transform": {}, "FightStage": {"fighter_a": 1, "fighter_b": 2}}}
    ;
    const quiet_ai =
        \\-- Routes each person's presses to their fighter.
        \\local fight = zigame.fight
        \\function on_update(self, dt)
        \\  fight.set_input(zigame.world.find("Kai"), { dir = 6 })
        \\end
        \\
    ;
    const scripted = try check(&.{ .{ "assets/fighters/rei.moves.json", rei_json }, .{ "project.json", p2_manifest }, .{ "scripts/game/route.lua", quiet_ai } }, fight);
    defer validate.freeDiagnostics(allocator, scripted);
    try std.testing.expect(!mentions(scripted, .warn, null, "declares none of the actions"));

    // A script the scene runs from outside scripts/ counts too.
    const elsewhere = try std.mem.concat(allocator, u8, &.{ fight, ", {\"id\": 4, \"name\": \"Game\", \"components\": {\"Script\": {\"path\": \"logic/route.lua\"}}}" });
    defer allocator.free(elsewhere);
    const outside = try check(&.{ .{ "assets/fighters/rei.moves.json", rei_json }, .{ "project.json", p2_manifest }, .{ "logic/route.lua", quiet_ai } }, elsewhere);
    defer validate.freeDiagnostics(allocator, outside);
    try std.testing.expect(!mentions(outside, .warn, null, "declares none of the actions"));

    // Named only in a comment, or as part of another word: nothing moves Kai.
    const talk =
        \\-- TODO: zigame.fight.set_input for the CPU
        \\local my_set_input_count = 0
        \\
    ;
    const unmoved = try check(&.{ .{ "assets/fighters/rei.moves.json", rei_json }, .{ "project.json", p2_manifest }, .{ "scripts/notes.lua", talk } }, fight);
    defer validate.freeDiagnostics(allocator, unmoved);
    try std.testing.expect(mentions(unmoved, .warn, "scenes/main.json", "\"Kai\" (id 2): the input map declares none of the actions this Fighter reads (p3_left, p3_special …) and no script calls zigame.fight.set_input, so nothing moves it"));
}

test "a fighter's model that lacks a clip its moveset names is a warning naming the clip" {
    // Rei wears the Fox with an Animator on her own entity; Kai wears it on a
    // child, with a moveset that names no clips at all (so every state's own
    // name); Prop fights with no Animator, so nothing poses it and nothing is said.
    const fight =
        \\, {"id": 1, "name": "Rei", "components": {"Transform": {}, "Fighter": {"moveset": "assets/fighters/fox.moves.json"},
        \\   "MeshRenderer": {"mesh": "assets/fox.glb"}, "Animator": {}}},
        \\{"id": 2, "name": "Kai", "components": {"Transform": {}, "Fighter": {"moveset": "assets/fighters/rei.moves.json", "player": 2}}},
        \\{"id": 4, "name": "Kai Model", "parent": 2, "components": {"Transform": {}, "MeshRenderer": {"mesh": "assets/fox.glb"}, "Animator": {}}},
        \\{"id": 5, "name": "Prop", "components": {"Transform": {}, "Fighter": {"moveset": "assets/fighters/fox.moves.json"}, "MeshRenderer": {"mesh": "assets/fox.glb"}}},
        \\{"id": 3, "name": "Stage", "components": {"Transform": {}, "FightStage": {"fighter_a": 1, "fighter_b": 2}}}
    ;
    const diagnostics = try check(&.{ .{ "assets/fighters/fox.moves.json", fox_moves }, .{ "assets/fighters/rei.moves.json", rei_json }, .{ "assets/fox.glb", fox_glb } }, fight);
    defer validate.freeDiagnostics(allocator, diagnostics);
    errdefer for (diagnostics) |diagnostic| std.debug.print("{s}: {s}\n", .{ diagnostic.path orelse "", diagnostic.message });
    // Rei: only the move's missing clip.
    try std.testing.expect(mentions(diagnostics, .warn, "scenes/main.json", "\"Rei\" (id 1): its model assets/fox.glb has no clip \"Punch\" (moves[0] 5L in assets/fighters/fox.moves.json)"));
    try std.testing.expect(!mentions(diagnostics, .warn, null, "\"Survey\""));
    // Kai: its model (on a child) has none of the clips the moveset's states and moves default to.
    try std.testing.expect(mentions(diagnostics, .warn, "scenes/main.json", "\"Kai\" (id 2): its model assets/fox.glb has no clip \"idle\" (animation.idle in assets/fighters/rei.moves.json)"));
    try std.testing.expect(mentions(diagnostics, .warn, "scenes/main.json", "rest pose"));
    try std.testing.expect(!mentions(diagnostics, .warn, null, "\"Prop\""));
    // Each missing clip once: landing falls back to the crouch's clip, and
    // the crouch is the one named.
    var crouch: usize = 0;
    for (diagnostics) |diagnostic| {
        if (std.mem.indexOf(u8, diagnostic.message, "\"Kai\"") != null and std.mem.indexOf(u8, diagnostic.message, "no clip \"crouch\"") != null) crouch += 1;
    }
    try std.testing.expectEqual(@as(usize, 1), crouch);
    try std.testing.expect(!mentions(diagnostics, .warn, null, "(animation.landing"));
}

test "an unknown key in a moveset is a warning naming it and the closest key, and not an error" {
    const typo = "{\"moves\": [{\"name\": \"5L\", \"command\": \"L\", \"frames\": 10, \"hit\": {\"damge\": 5}}]}";
    const diagnostics = try check(&.{.{ "assets/fighters/typo.moves.json", typo }}, "");
    defer validate.freeDiagnostics(allocator, diagnostics);
    try std.testing.expect(mentions(diagnostics, .warn, "assets/fighters/typo.moves.json", "moves[0].hit: unknown key \"damge\" (did you mean \"damage\"?)"));
    for (diagnostics) |diagnostic| {
        if (diagnostic.path != null and std.mem.endsWith(u8, diagnostic.path.?, ".moves.json")) try std.testing.expect(diagnostic.severity != .err);
    }
}

test "the shipped fixture fighter raises no unknown-key warning" {
    const diagnostics = try check(&.{.{ "assets/fighters/rei.moves.json", rei_json }}, good_fight);
    defer validate.freeDiagnostics(allocator, diagnostics);
    try std.testing.expect(!mentions(diagnostics, .warn, null, "unknown key"));
}
