//! `zigame check` on `Ragdoll`, through the real `validateProject`: one that
//! never falls is an error, one that falls or rises by something that isn't
//! there a warning with the nearest real name, and a good scene raises nothing.
const std = @import("std");
const project_mod = @import("project.zig");
const validate = @import("validate.zig");
const registry_mod = @import("../ecs/component_registry.zig");
const components = @import("../components/mod.zig");
const bones_fixture = @import("../animation/bones_fixture.zig");
const climb = @import("../animation/climb_fixture.zig");
const replication = @import("../net/replication.zig");

const Project = project_mod.Project;
const allocator = std.testing.allocator;

const Said = struct { severity: validate.Severity, message: []const u8 };

const ground = "{\"id\": 90, \"name\": \"Ground\", \"components\": {\"Transform\": {}, \"RigidBody\": {\"motion\": \"static\"}, \"Collider\": {\"shape\": \"plane\"}}},";

/// What `zigame check` says of the ragdolls in a scene with these entities
/// after its camera and its ground, in order.
fn expectSaid(two_d: bool, entities: []const u8, said: []const Said) !void {
    return expectSaidOn(ground, two_d, entities, said);
}

fn expectSaidOn(under: []const u8, two_d: bool, entities: []const u8, said: []const Said) !void {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const base = buffer[0..try tmp.dir.realPath(std.testing.io, &buffer)];
    const root = try std.fs.path.join(allocator, &.{ base, "proj" });
    defer allocator.free(root);
    var project = try Project.createWithOptions(allocator, root, "empty", "Check", .{ .git = false });
    defer project.deinit();
    if (two_d) try project.setManifestKey(allocator, "physics", "\"2d\"");
    const glb = try climb.climberGlb(allocator);
    defer allocator.free(glb);
    try project.writeFile("assets/climber.glb", glb);
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    try project.writeFile("assets/spiky.glb", try bones_fixture.glb(arena.allocator(), try bones_fixture.spiked(arena.allocator(), 40, 0.3, 1), &.{}));
    var far = bones_fixture.person;
    far[2].to = .{ 0, 1e12, 0 };
    try project.writeFile("assets/far.glb", try bones_fixture.glb(arena.allocator(), &far, &.{}));
    // An upper arm a third of its length askew, which no turn is.
    var sheared = bones_fixture.person;
    sheared[3].matrix = .{ 1, 0, 0, 0, 0.3, 1, 0, 0, 0, 0, 1, 0, 0.2, 0.3, 0, 1 };
    try project.writeFile("assets/sheared.glb", try bones_fixture.glb(arena.allocator(), &sheared, &.{}));
    var given = bones_fixture.person;
    given[3].matrix = .{ 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0.2, 0.3, 0, 1 };
    try project.writeFile("assets/given.glb", try bones_fixture.glb(arena.allocator(), &given, &.{}));
    const scene = try std.fmt.allocPrint(allocator, "{{\"zigame_scene\": 1, \"entities\": [{{\"id\": 0, \"name\": \"Camera\", \"components\": {{\"Transform\": {{}}, \"Camera\": {{}}}}}}, {s}{s}]}}", .{ under, entities });
    defer allocator.free(scene);
    try project.writeFile("scenes/main.json", scene);
    var registry = registry_mod.ComponentRegistry.init(allocator);
    defer registry.deinit();
    try components.registerBuiltins(&registry);
    const diagnostics = try validate.validateProject(allocator, &project, &registry);
    defer validate.freeDiagnostics(allocator, diagnostics);
    var next: usize = 0;
    for (diagnostics) |diagnostic| {
        if (std.mem.indexOf(u8, diagnostic.message, "Ragdoll") == null) continue;
        errdefer std.debug.print("\n{s}\n", .{diagnostic.message});
        if (next == said.len) return error.TestUnexpectedResult;
        try std.testing.expectEqualStrings(said[next].message, diagnostic.message);
        try std.testing.expectEqual(said[next].severity, diagnostic.severity);
        next += 1;
    }
    try std.testing.expectEqual(said.len, next);
}

fn climber(comptime ragdoll: []const u8) []const u8 {
    return "{\"id\": 1, \"name\": \"Hero\", \"components\": {\"Transform\": {}, \"CharacterBody\": {}}}," ++
        "{\"id\": 2, \"name\": \"Model\", \"parent\": 1, \"components\": {\"Transform\": {}, \"MeshRenderer\": {\"mesh\": \"assets/climber.glb\"}, \"Ragdoll\": {" ++ ragdoll ++ "}}}";
}

test "ragdoll check: one on its model, getting up by a clip it has, raises nothing" {
    try expectSaid(false, climber("\"from_back\": \"Idle\""), &.{});
}

test "ragdoll check: a body and a clip that aren't there are said, with the nearest clip" {
    try expectSaid(false, climber("\"body\": \"assets/thin.body.json\", \"from_front\": \"Idel\""), &.{
        .{ .severity = .warn, .message = "\"Model\" (id 2): Ragdoll falls with \"assets/thin.body.json\", which is not there; a body is fitted to assets/climber.glb instead (zigame body <dir> make assets/climber.glb saves one)" },
        .{ .severity = .warn, .message = "\"Model\" (id 2): Ragdoll gets up from its front by the clip \"Idel\", which assets/climber.glb does not have (did you mean \"Idle\"?); it rises without one" },
    });
}

test "ragdoll check: a scene with nothing to land on is said, once, and ground that is drawn is not ground" {
    const drawn = "{\"id\": 90, \"name\": \"Ground\", \"components\": {\"Transform\": {}, \"MeshRenderer\": {\"mesh\": \"plane\"}}},";
    const zone = "{\"id\": 91, \"name\": \"Zone\", \"components\": {\"Transform\": {}, \"RigidBody\": {\"is_trigger\": true}, \"Collider\": {}}},";
    const two = comptime climber("") ++ ", {\"id\": 3, \"name\": \"Other\", \"components\": {\"Transform\": {}, \"MeshRenderer\": {\"mesh\": \"assets/climber.glb\"}, \"Ragdoll\": {}}}";
    try expectSaidOn(drawn ++ zone, false, two, &.{
        .{ .severity = .warn, .message = "\"Model\" (id 2): Ragdoll falls through the ground: nothing in this scene is solid; give the ground a RigidBody with motion static and a Collider" },
    });
    try expectSaidOn("{\"id\": 90, \"name\": \"Hills\", \"components\": {\"Transform\": {}, \"Terrain\": {}}},", false, two, &.{});
}

test "ragdoll check: limbs a body has no part for are said" {
    try expectSaid(false, "{\"id\": 1, \"name\": \"Beast\", \"components\": {\"Transform\": {}, \"MeshRenderer\": {\"mesh\": \"assets/spiky.glb\"}, \"Ragdoll\": {}}}", &.{
        .{ .severity = .warn, .message = "\"Beast\" (id 1): Ragdoll falls with 40 limbs of assets/spiky.glb stiff: a body has at most 32 parts (zigame body <dir> make assets/spiky.glb saves it, to give others theirs)" },
    });
}

test "ragdoll check: a loose bone nothing answers to is said, with the nearest one" {
    try expectSaid(false, climber("\"loose\": \"LeftUpperArm, right arm 0.5, head\""), &.{});
    try expectSaid(false, climber("\"loose\": \"LeftUperArm 0.5, tail\""), &.{
        .{ .severity = .warn, .message = "\"Model\" (id 2): Ragdoll hangs \"LeftUperArm\" loose, which assets/climber.glb does not have (did you mean \"LeftUpperArm\"?); nothing hangs from it" },
        .{ .severity = .warn, .message = "\"Model\" (id 2): Ragdoll hangs \"tail\" loose, which assets/climber.glb does not have; nothing hangs from it" },
    });
}

test "ragdoll check: one that can never fall is an error" {
    try expectSaid(false, "{\"id\": 1, \"name\": \"Hero\", \"components\": {\"Transform\": {}, \"CharacterBody\": {}, \"Ragdoll\": {}}}", &.{
        .{ .severity = .err, .message = "\"Hero\" (id 1): Ragdoll has no skeleton to fall with: it goes on the entity whose MeshRenderer draws the character's .glb" },
    });
    try expectSaid(true, climber(""), &.{
        .{ .severity = .err, .message = "\"Model\" (id 2): Ragdoll does nothing in a 2D project: characters fall in 3D ones" },
    });
    try expectSaid(false, "{\"id\": 1, \"name\": \"Hero\", \"components\": {\"Transform\": {}, \"MeshRenderer\": {\"mesh\": \"assets/far.glb\"}, \"Ragdoll\": {}}}", &.{
        .{ .severity = .err, .message = "\"Hero\" (id 1): Ragdoll never falls: assets/far.glb has bones that make no skeleton: they move no vertex, hang from each other in a circle, or stand farther apart than a world is wide" },
    });
}

test "ragdoll check: a bone whose matrix shears is said, and one whose matrix is a turn is not" {
    try expectSaid(false, "{\"id\": 1, \"name\": \"Hero\", \"components\": {\"Transform\": {}, \"MeshRenderer\": {\"mesh\": \"assets/given.glb\"}, \"Ragdoll\": {}}}", &.{});
    try expectSaid(false, "{\"id\": 1, \"name\": \"Hero\", \"components\": {\"Transform\": {}, \"MeshRenderer\": {\"mesh\": \"assets/sheared.glb\"}, \"Ragdoll\": {}}}", &.{
        .{ .severity = .err, .message = "\"Hero\" (id 1): Ragdoll never falls: assets/sheared.glb gives its bone \"LeftUpperArm\" a matrix that shears or is flat, which no body turns; write its move, turn and scale instead" },
    });
}

test "ragdoll check: one drawn as no body can be is said, with why" {
    const drawn = struct {
        fn with(comptime transform: []const u8) []const u8 {
            return "{\"id\": 1, \"name\": \"Hero\", \"components\": {\"Transform\": {}, \"CharacterBody\": {}}}," ++
                "{\"id\": 2, \"name\": \"Model\", \"parent\": 1, \"components\": {\"Transform\": {" ++ transform ++ "}, \"MeshRenderer\": {\"mesh\": \"assets/climber.glb\"}, \"Ragdoll\": {}}}";
        }
    };
    try expectSaid(false, comptime drawn.with("\"scale\": [0.01, 0.01, 0.01]"), &.{});
    try expectSaid(false, comptime drawn.with("\"scale\": [-1, 1, 1]"), &.{
        .{ .severity = .warn, .message = "\"Model\" (id 2): Ragdoll can't fall as it stands here: its negative scale mirrors it, and no body is mirrored; turn it round instead" },
    });
    try expectSaid(false, comptime drawn.with("\"scale\": [1, 0, 1]"), &.{
        .{ .severity = .warn, .message = "\"Model\" (id 2): Ragdoll can't fall as it stands here: its scale makes it too small or too big for a body" },
    });
    try expectSaid(false, comptime drawn.with("\"position\": [0, 1e30, 0]"), &.{
        .{ .severity = .warn, .message = "\"Model\" (id 2): Ragdoll can't fall as it stands here: it stands too far out for a body" },
    });
}

test "ragdoll check: two models on one capsule" {
    try expectSaid(false, comptime climber("") ++ ",{\"id\": 3, \"name\": \"Twin\", \"parent\": 1, \"components\": {\"Transform\": {}, \"MeshRenderer\": {\"mesh\": \"assets/climber.glb\"}, \"Ragdoll\": {}}}", &.{
        .{ .severity = .warn, .message = "\"Twin\" (id 3): Ragdoll is carried by \"Hero\" (id 1), which carries another one; it moves with the nearer of the two" },
    });
}

fn replicated(comptime hero: []const u8, comptime model: []const u8) []const u8 {
    return "{\"id\": 1, \"name\": \"Hero\", \"components\": {\"Transform\": {}, \"CharacterBody\": {}" ++ hero ++ "}}, " ++
        "{\"id\": 2, \"name\": \"Model\", \"parent\": 1, \"components\": {\"Transform\": {}, \"MeshRenderer\": {\"mesh\": \"assets/climber.glb\"}, \"Ragdoll\": {}" ++ model ++ "}}";
}

test "ragdoll check: a character that a match sends without its falls is said, with what to write" {
    const sent = ", \"Replicated\": {}";
    try expectSaid(false, comptime replicated(sent, ", \"Replicated\": {\"fields\": \"Animator, Ragdoll\", \"velocity\": false}"), &.{});
    try expectSaid(false, comptime replicated("", ""), &.{});
    try expectSaid(false, comptime replicated(sent, ""), &.{
        .{ .severity = .warn, .message = "\"Model\" (id 2): Ragdoll isn't sent, and what it stands under is: on another machine it stands while the host's lies. Give it \"Replicated\": {\"fields\": \"Animator, Ragdoll\", \"velocity\": false}" },
    });
    try expectSaid(false, comptime replicated(sent, ", \"Replicated\": {\"fields\": \"Animator\"}"), &.{
        .{ .severity = .warn, .message = "\"Model\" (id 2): Replicated doesn't send its Ragdoll: on another machine it stands while the host's lies. Add Ragdoll to its fields: \"Animator, Ragdoll\"" },
    });
    try expectSaid(false, comptime replicated("", ", \"Replicated\": {\"fields\": \"Animator, Ragdoll.state\"}"), &.{
        .{ .severity = .warn, .message = "\"Model\" (id 2): Replicated sends single fields of Ragdoll: on another machine it stands while the host's lies. Send all of it: \"fields\": \"Animator, Ragdoll\"" },
    });
}

test "ragdoll check: a match can send what it says to write, and it says when there is no room for that" {
    var registry = registry_mod.ComponentRegistry.init(allocator);
    defer registry.deinit();
    try components.registerBuiltins(&registry);
    const lacks = "\"Model\" (id 2): Replicated doesn't send its Ragdoll: on another machine it stands while the host's lies. ";
    inline for (.{ "Animator, LimbIk", "Animator, AnimationLayers, AnimationStates, FootIk, LimbIk, PosedBones" }) |fields| {
        const longer = fields ++ ", Ragdoll";
        try expectSaid(false, comptime replicated("", ", \"Replicated\": {\"fields\": \"" ++ fields ++ "\"}"), &.{
            .{ .severity = .warn, .message = lacks ++ "Add Ragdoll to its fields: \"" ++ longer ++ "\"" },
        });
        try expectSaid(false, comptime replicated("", ", \"Replicated\": {\"fields\": \"" ++ longer ++ "\"}"), &.{});
        var sends = components.Replicated{};
        sends.setFields(longer);
        var layout = try replication.buildLayout(allocator, &registry, &sends, null);
        layout.deinit(allocator);
    }
    // A list has ninety-five letters at most.
    const full = "Transform, Animator, AnimationLayers, AnimationStates, FootIk, LimbIk, PosedBones, Variables";
    try expectSaid(false, comptime replicated("", ", \"Replicated\": {\"fields\": \"" ++ full ++ "\"}"), &.{
        .{ .severity = .warn, .message = lacks ++ "\"" ++ full ++ "\" leaves no room for it: take out what the other machines don't need, and add Ragdoll" },
    });
}

const its_camera = "{\"zigame_scene\": 1, \"entities\": [{\"id\": 0, \"name\": \"Camera\", \"components\": {\"Transform\": {}, \"Camera\": {}}}, ";
const loads_a_level = "{\"id\": 80, \"name\": \"Game\", \"components\": {\"SubScenes\": {\"scenes\": [{\"path\": \"scenes/level1.json\"}]}}}, ";
const land = "{\"id\": 90, \"name\": \"Ground\", \"components\": {\"Transform\": {}, \"RigidBody\": {\"motion\": \"static\"}, \"Collider\": {\"shape\": \"plane\"}}}";

test "ragdoll check: a character stands on the ground of the levels loaded beside it, and a scene alone needs its own" {
    const hero = comptime climber("");
    const level = "{\"zigame_scene\": 1, \"entities\": [";
    for ([_]struct { main: []const u8, level: []const u8, script: []const u8 = "", says: ?[]const u8 }{
        .{ .main = its_camera ++ loads_a_level ++ hero ++ "]}", .level = level ++ land ++ "]}", .says = null },
        .{ .main = its_camera ++ loads_a_level ++ land ++ "]}", .level = level ++ hero ++ "]}", .says = null },
        // Nobody loads the other one: it is alone, and so is the start scene.
        .{ .main = its_camera ++ land ++ "]}", .level = level ++ hero ++ "]}", .says = "scenes/level1.json" },
        .{ .main = its_camera ++ hero ++ "]}", .level = level ++ land ++ "]}", .says = "scenes/main.json" },
        // A script loads it beside the start scene, under its own name or one it puts together.
        .{ .main = its_camera ++ land ++ "]}", .level = level ++ hero ++ "]}", .script = "zigame.scene.load(\"scenes/level1.json\", \"additive\")\n", .says = null },
        .{ .main = its_camera ++ hero ++ "]}", .level = level ++ land ++ "]}", .script = "zigame.scene.load('scenes/level1.json', 'additive')\n", .says = null },
        .{ .main = its_camera ++ land ++ "]}", .level = level ++ hero ++ "]}", .script = "zigame.scene.load(\"scenes/level\" .. number .. \".json\", mode)\n", .says = null },
        .{ .main = its_camera ++ land ++ "]}", .level = level ++ hero ++ "]}", .script = "local load = zigame.scene.load\nload(self.door)\n", .says = null },
        .{ .main = its_camera ++ land ++ "]}", .level = level ++ hero ++ "]}", .script = "local levels = { \"scenes/level1.json\" }\n", .says = null },
        // None of these brings anything beside anything.
        .{ .main = its_camera ++ land ++ "]}", .level = level ++ hero ++ "]}", .script = "-- zigame.scene.load(path, \"additive\")\nlocal there = zigame.scene.loaded()\nzigame.scene.load(\"scenes/title.json\")\nzigame.scene.load \"scenes/end.json\"\nzigame.scene.load(\"scenes/end.json\", \"replace\")\n", .says = "scenes/level1.json" },
    }, 0..) |case, which| {
        errdefer std.debug.print("\n[case {d}]\n", .{which});
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const base = buffer[0..try tmp.dir.realPath(std.testing.io, &buffer)];
        const root = try std.fs.path.join(allocator, &.{ base, "proj" });
        defer allocator.free(root);
        var project = try Project.createWithOptions(allocator, root, "empty", "Check", .{ .git = false });
        defer project.deinit();
        const glb = try climb.climberGlb(allocator);
        defer allocator.free(glb);
        try project.writeFile("assets/climber.glb", glb);
        try project.writeFile("scenes/main.json", case.main);
        try project.writeFile("scenes/level1.json", case.level);
        try project.writeFile("doors/door.lua", case.script);
        var registry = registry_mod.ComponentRegistry.init(allocator);
        defer registry.deinit();
        try components.registerBuiltins(&registry);
        const diagnostics = try validate.validateProject(allocator, &project, &registry);
        defer validate.freeDiagnostics(allocator, diagnostics);
        var said: ?[]const u8 = null;
        for (diagnostics) |diagnostic| {
            if (std.mem.indexOf(u8, diagnostic.message, "falls through the ground") == null) continue;
            try std.testing.expectEqual(null, said);
            said = diagnostic.path;
        }
        if (case.says) |path| try std.testing.expectEqualStrings(path, said orelse return error.SaysNothing) else try std.testing.expectEqual(null, said);
    }
}
