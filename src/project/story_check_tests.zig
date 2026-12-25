//! `zigame check` on time lines and conversations, through the real
//! `validateProject`: a row that names one nobody has says which, and one that
//! names an entity or a file that is there raises nothing.
const std = @import("std");
const project_mod = @import("project.zig");
const validate = @import("validate.zig");
const registry_mod = @import("../ecs/component_registry.zig");
const components = @import("../components/mod.zig");
const puppet = @import("../animation/puppet_fixture.zig");

const Project = project_mod.Project;
const allocator = std.testing.allocator;

const File = struct { path: []const u8, text: []const u8 };

/// What `zigame check` says about a project with these files and a scene with
/// these entities (the rows of a scene file's `entities`).
fn checkProject(files: []const File, entities: []const u8) ![]validate.Diagnostic {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const base = buffer[0..try tmp.dir.realPath(std.testing.io, &buffer)];
    const root = try std.fs.path.join(allocator, &.{ base, "proj" });
    defer allocator.free(root);
    var project = try Project.createWithOptions(allocator, root, "empty", "Check", .{ .git = false });
    defer project.deinit();
    const model = try puppet.puppetGlb(allocator);
    defer allocator.free(model);
    try project.writeFile("assets/puppet.glb", model);
    for (files) |file| try project.writeFile(file.path, file.text);
    const scene = try std.fmt.allocPrint(allocator, "{{\"zigame_scene\": 1, \"entities\": [{s}]}}", .{entities});
    defer allocator.free(scene);
    try project.writeFile("scenes/main.json", scene);
    var registry = registry_mod.ComponentRegistry.init(allocator);
    defer registry.deinit();
    try components.registerBuiltins(&registry);
    return validate.validateProject(allocator, &project, &registry);
}

/// The findings that say one of `about`, each compared whole.
fn expectFindings(files: []const File, entities: []const u8, about: []const []const u8, expected: []const []const u8) !void {
    const diagnostics = try checkProject(files, entities);
    defer validate.freeDiagnostics(allocator, diagnostics);
    var found: usize = 0;
    for (diagnostics) |diagnostic| {
        for (about) |word| {
            if (std.mem.indexOf(u8, diagnostic.message, word) == null) continue;
            if (found >= expected.len) {
                std.debug.print("more than expected: {s}\n", .{diagnostic.message});
                return error.MoreThanExpected;
            }
            try std.testing.expectEqualStrings(expected[found], diagnostic.message);
            found += 1;
            break;
        }
    }
    try std.testing.expectEqual(expected.len, found);
}

const camera = "{\"id\": 0, \"name\": \"Camera\", \"components\": {\"Transform\": {}, \"Camera\": {}}},";

test "check: a row that plays a time line or starts a conversation nobody has says so" {
    try expectFindings(&.{}, camera ++
        \\{"id": 1, "name": "Door", "components": {"Transform": {}, "Trigger": {"reactions": [
        \\  {"on": "enter", "do": "play_timeline", "target": "intro"},
        \\  {"on": "enter", "do": "start_talk", "target": "guard"},
        \\  {"on": "exit", "do": "skip_timeline", "target": "Opening"}]}}}
    , &.{ "time line", "conversation" }, &.{
        "\"Door\" (id 1): Trigger reaction 1 names the time line \"intro\": no entity with a Timeline is called that, and there is no timelines/intro.timeline.json",
        "\"Door\" (id 1): Trigger reaction 2 names the conversation \"guard\": no entity with a Talk is called that, and there is no talks/guard.talk.json",
        "\"Door\" (id 1): Trigger reaction 3 names the time line \"Opening\": no entity with a Timeline is called that, and there is no timelines/Opening.timeline.json",
    });
}

test "check: a time line or a conversation named by its entity, its file or its path is known" {
    try expectFindings(&.{
        .{ .path = "timelines/intro.timeline.json", .text = "{ \"length\": 1 }" },
        .{ .path = "talks/guard.talk.json", .text = "{ \"lines\": [ { \"say\": \"Hello.\" } ] }" },
    }, camera ++
        \\{"id": 1, "name": "Opening", "components": {"Timeline": {"file": "timelines/intro.timeline.json"}}},
        \\{"id": 2, "name": "Guard", "components": {"Transform": {}, "Talk": {"file": "talks/guard.talk.json"}}},
        \\{"id": 3, "name": "Door", "components": {"Transform": {}, "Trigger": {"reactions": [
        \\  {"on": "enter", "do": "play_timeline", "target": "Opening"},
        \\  {"on": "enter", "do": "play_timeline", "target": "intro"},
        \\  {"on": "enter", "do": "play_timeline", "target": "timelines/intro.timeline.json"},
        \\  {"on": "enter", "do": "start_talk", "target": "Guard"},
        \\  {"on": "enter", "do": "start_talk", "target": "guard"}]}}}
    , &.{ "time line", "conversation" }, &.{});
}

test "check: a row that starts a quest names one there is" {
    try expectFindings(&.{
        .{ .path = "quests/harbour.quest.json", .text = "{ \"title\": \"The harbour\", \"steps\": [ { \"text\": \"Go there\" } ] }" },
    }, camera ++
        \\{"id": 1, "name": "Door", "components": {"Transform": {}, "Trigger": {"reactions": [
        \\  {"on": "enter", "do": "start_quest", "target": "harbour"},
        \\  {"on": "enter", "do": "start_quest", "target": "quests/harbour.quest.json"},
        \\  {"on": "enter", "do": "start_quest", "target": "harbur"},
        \\  {"on": "enter", "do": "start_quest"}]}}}
    , &.{"quest"}, &.{
        "\"Door\" (id 1): Trigger reaction 3 names the quest \"harbur\": there is no quests/harbur.quest.json",
        "\"Door\" (id 1): Trigger reaction 4 names no quest: put one in the target (harbour is quests/harbour.quest.json)",
    });
}

// ─── The files, and what they name ───────────────────────────────────────────

/// What the check says about stories: `error path: message`, a line each. An
/// error about anything else is in it too: a scene that does not load would
/// otherwise look like one with nothing wrong.
fn expectStories(files: []const File, entities: []const u8, expected: []const u8) !void {
    const diagnostics = try checkProject(files, entities);
    defer validate.freeDiagnostics(allocator, diagnostics);
    var said: std.Io.Writer.Allocating = .init(allocator);
    defer said.deinit();
    for (diagnostics) |diagnostic| {
        const path = diagnostic.path orelse "";
        const is_story = for ([_][]const u8{ "timelines/", "talks/", "quests/" }) |folder| {
            if (std.mem.startsWith(u8, path, folder)) break true;
        } else for ([_][]const u8{ "Timeline", "Talk", "Quests" }) |word| {
            if (std.mem.indexOf(u8, diagnostic.message, word) != null) break true;
        } else false;
        if (!is_story and diagnostic.severity != .err) continue;
        try said.writer.print("{s} {s}: {s}\n", .{ if (diagnostic.severity == .err) "error" else "warning", path, diagnostic.message });
    }
    try std.testing.expectEqualStrings(expected, said.written());
}

/// The cast: a guard with a model and a layer, a gate with a light, dust, a
/// table of variables and a list of screens.
const cast = camera ++
    \\{"id": 1, "name": "Guard", "components": {"Transform": {}, "MeshRenderer": {"mesh": "assets/puppet.glb"}, "Animator": {"clip": "Breathe"},
    \\  "AnimationLayers": {"layers": [{"name": "Arms", "clip": "", "bones": "Spine"}]}}},
    \\{"id": 2, "name": "Gate", "components": {"Transform": {}, "Light": {}}},
    \\{"id": 3, "name": "Dust", "components": {"Transform": {}, "ParticleEmitter": {}}},
    \\{"id": 4, "name": "Tower", "components": {"Transform": {}, "Camera": {"active": false}}},
    \\{"id": 5, "name": "Game", "components": {"Screens": {"screens": [{"name": "map", "path": "ui/map.json"}]},
    \\  "Variables": {"vars": [{"name": "coins", "kind": "number"}, {"name": "has_key", "kind": "flag"}, {"name": "hero", "kind": "text"}]}}}
;

const harbour: File = .{ .path = "quests/harbour.quest.json", .text =
    \\{ "title": "The harbour", "text": "You have {coins} coins.", "when": "has_key", "steps": [
    \\  { "id": "key", "text": "Find the key", "when": "has_key" },
    \\  { "id": "coins", "text": "Save up", "count": "coins", "to": 3, "do": "emit rich" } ], "do": ["coins += 1", "play intro"] }
};

test "check: a scene with a time line, a conversation and a quest that name only what is there is clean" {
    try expectStories(&.{
        .{ .path = "assets/gate.wav", .text = "sound" },
        .{ .path = "prefabs/crow.json", .text = "{\"zigame_scene\": 1, \"entities\": [{\"id\": 0, \"name\": \"Crow\", \"components\": {\"Transform\": {}, \"Light\": {}}}, {\"id\": 1, \"name\": \"Beak\", \"parent\": 0, \"components\": {\"Transform\": {}}}]}" },
        .{ .path = "timelines/inner.timeline.json", .text = "{ \"keys\": [ { \"at\": 1, \"entity\": \"Bird\", \"field\": \"Light.intensity\", \"value\": 2 } ] }" },
        .{ .path = "timelines/intro.timeline.json", .text =
        \\{ "length": 9,
        \\  "actors": [ { "at": 0, "name": "Bird", "prefab": "prefabs/crow.json" } ],
        \\  "shots": [ { "at": 0, "frame": ["Guard", "Bird"], "over": "Guard" }, { "at": 1, "camera": "Tower" }, { "at": 2, "look_at": "Beak", "position": [0, 1, 0] }, { "at": 3, "camera": "game" } ],
        \\  "keys": [ { "at": 1, "entity": "Gate", "field": "Light.intensity", "value": 2 }, { "at": 2, "entity": "Guard", "field": "Transform.rotation", "value": [0, 90, 0] },
        \\            { "at": 2, "entity": "Guard", "field": "AnimationLayers.layers.Arms.weight", "value": 1 } ],
        \\  "clips": [ { "at": 1, "entity": "Guard", "clip": "Lunge" }, { "at": 1, "entity": "Guard", "layer": "Arms", "clip": "Breathe" } ],
        \\  "sounds": [ { "at": 1, "sound": "assets/gate.wav", "entity": "Gate" } ], "music": [ { "at": 1, "music": "assets/gate.wav" }, { "at": 3 } ],
        \\  "effects": [ { "at": 1, "entity": "Dust" } ], "events": [ { "at": 1, "event": "open", "entity": "Gate" } ],
        \\  "screens": [ { "at": 1, "screen": "map" } ], "lines": [ { "at": 1, "who": "Guard", "text": "You have {coins}.", "voice": "assets/gate.wav" } ],
        \\  "timelines": [ { "at": 1, "timeline": "timelines/inner.timeline.json" } ], "talks": [ { "at": 4, "talk": "guard" } ] }
        },
        .{ .path = "talks/guard.talk.json", .text =
        \\{ "speakers": [ { "id": "guard", "entity": "Guard", "speaking": "Lunge", "listening": "Breathe" }, { "id": "hero", "name": "Mira" } ],
        \\  "lines": [ { "who": "guard", "say": "You again.", "if": "quest.harbour and coins > 2 and hero == Mira", "clip": "Lunge" },
        \\             { "id": "ask", "who": "guard", "say": "Well?", "choices": [
        \\               { "say": "Give me work.", "if": "quest.harbour == off", "do": "start harbour", "go": "ask" },
        \\               { "say": "Here.", "if": "quest.harbour.key", "do": ["has_key = false", "done harbour.key"] },
        \\               { "say": "Bye.", "go": "end" } ] } ] }
        },
        harbour,
    }, cast ++
        \\, {"id": 6, "name": "Opening", "components": {"Timeline": {"file": "timelines/intro.timeline.json"}}}
        \\, {"id": 7, "name": "Quests", "components": {"Quests": {"quests": [{"name": "harbour"}]}}}
    , "");
}

test "check: what a time line names wrong is told with when it is, and the nearest there is" {
    try expectStories(&.{
        .{ .path = "prefabs/crow.json", .text = "{\"zigame_scene\": 1, \"entities\": [{\"id\": 0, \"name\": \"Crow\", \"components\": {\"Transform\": {}}}]}" },
        .{ .path = "timelines/intro.timeline.json", .text =
        \\{ "length": 9,
        \\  "actors": [ { "at": 0, "name": "Bird", "prefab": "crow" } ],
        \\  "shots": [ { "at": 0, "frame": ["Gaurd", "Bird"] }, { "at": 1.5, "camera": "Gate" } ],
        \\  "keys": [ { "at": 1, "entity": "Gate", "field": "Light.intensty", "value": 2 }, { "at": 2, "entity": "Gate", "field": "Light.intensty", "value": 3 },
        \\            { "at": 1, "entity": "Gate", "field": "Light.intensity", "value": "bright" }, { "at": 1, "entity": "Guard", "field": "Light.intensity", "value": 1 },
        \\            { "at": 1, "entity": "Guard", "field": "AnimationLayers.layers.Legs.weight", "value": 1 }, { "at": 1, "entity": "Guard", "field": "Lamp.on", "value": true } ],
        \\  "clips": [ { "at": 1, "entity": "Guard", "clip": "Lunje" }, { "at": 1, "entity": "Guard", "layer": "Arm", "clip": "Idle" }, { "at": 1, "entity": "Gate", "clip": "Idle" } ],
        \\  "sounds": [ { "at": 2, "sound": "assets/gate.wav" }, { "at": 3, "sound": "../gate.wav" } ],
        \\  "effects": [ { "at": 2, "entity": "Gate" } ], "screens": [ { "at": 2, "screen": "mapp" } ],
        \\  "lines": [ { "at": 2, "text": "You have {coin}." } ], "talks": [ { "at": 4, "talk": "guard" } ] }
        },
    }, cast ++
        \\, {"id": 6, "name": "Opening", "components": {"Timeline": {"file": "timelines/intro.timeline.json"}}}
    ,
        \\error timelines/intro.timeline.json: the actor at 0 s is "crow", and there is no such prefab (did you mean "prefabs/crow.json"?)
        \\warning timelines/intro.timeline.json: the shot at 0 s: nobody in scenes/main.json is called "Gaurd" (did you mean "Guard"?)
        \\error timelines/intro.timeline.json: the shot at 1.5 s is what "Gate" sees, and it has no Camera
        \\error timelines/intro.timeline.json: the key at 1 s for "Gate": Light has no field "intensty" (did you mean "intensity"?)
        \\error timelines/intro.timeline.json: the key at 1 s for "Gate": Light.intensity takes a number
        \\error timelines/intro.timeline.json: the key at 1 s: "Guard" has no Light
        \\error timelines/intro.timeline.json: the key at 1 s for "Guard": there is no row "Legs" in its AnimationLayers.layers
        \\error timelines/intro.timeline.json: the key at 1 s for "Guard": there is no component called "Lamp"
        \\error timelines/intro.timeline.json: the clip at 1 s plays "Lunje", which is no clip of assets/puppet.glb (did you mean "Lunge"?)
        \\error timelines/intro.timeline.json: the clip at 1 s plays on the layer "Arm", which "Guard" does not have (did you mean "Arms"?)
        \\error timelines/intro.timeline.json: the clip at 1 s plays "Idle", and "Gate" has no Animator, nor has a child of it
        \\error timelines/intro.timeline.json: the sound at 2 s: there is no "assets/gate.wav"
        \\error timelines/intro.timeline.json: the sound at 3 s: "../gate.wav" leaves the project (..)
        \\error timelines/intro.timeline.json: the effect at 2 s: "Gate" has no Effect or ParticleEmitter to turn on
        \\error timelines/intro.timeline.json: the screen at 2 s is "mapp", which the scene's Screens does not list (did you mean "map"?)
        \\error timelines/intro.timeline.json: the line at 2 s names "coin", which scenes/main.json declares no variable for (did you mean "coins"?)
        \\error timelines/intro.timeline.json: the conversation at 4 s is "guard": nobody with a Talk is called that, and there is no such file
        \\
    );
}

test "check: a time line that films has an entity of its own: whoever plays it is its camera" {
    const film: File = .{ .path = "timelines/intro.timeline.json", .text =
        \\{ "shots": [ { "at": 0, "look_at": "Gate" }, { "at": 1, "camera": "game" } ] }
    };
    const plays = "\"Timeline\": {\"file\": \"timelines/intro.timeline.json\"}";
    const cases = [_][2][]const u8{
        .{ "{\"id\": 6, \"name\": \"Lens\", \"components\": {\"Transform\": {}, \"Camera\": {}, " ++ plays ++ "}}", "\"Lens\" plays this and its Camera would be the film's, with none left to go back to: give the time line an entity of its own" },
        .{ "{\"id\": 6, \"name\": \"Door\", \"components\": {\"Transform\": {}, \"MeshRenderer\": {}, " ++ plays ++ "}}", "\"Door\" plays this and is its camera, so its MeshRenderer goes where every shot is seen from: give the time line an entity of its own" },
        .{
            "{\"id\": 6, \"name\": \"Hall\", \"components\": {\"Transform\": {}, " ++ plays ++ "}}, {\"id\": 7, \"name\": \"Stairs\", \"parent\": 6, \"components\": {\"Transform\": {}, \"MeshRenderer\": {}}}",
            "\"Hall\" plays this and is its camera, and \"Stairs\", its child, goes where every shot is seen from: give the time line an entity of its own",
        },
    };
    for (cases) |case| {
        const entities = try std.fmt.allocPrint(allocator, "{s}, {s}", .{ cast, case[0] });
        defer allocator.free(entities);
        const said = try std.fmt.allocPrint(allocator, "warning timelines/intro.timeline.json: {s}\n", .{case[1]});
        defer allocator.free(said);
        try expectStories(&.{film}, entities, said);
        // One that only moves things may be on whatever it likes.
        try expectStories(&.{.{ .path = film.path, .text = "{ \"keys\": [ { \"at\": 0, \"entity\": \"Gate\", \"field\": \"Light.intensity\", \"value\": 1 } ] }" }}, entities, "");
    }
}

test "check: somebody a time line brings who plays that time line again is told, over any number of others" {
    const plays = "{{ \"zigame_scene\": 1, \"entities\": [ {{ \"id\": 0, \"name\": \"P\", \"parent\": null, \"components\": {{ \"Transform\": {{}}, \"Timeline\": {{ \"file\": \"timelines/{s}.timeline.json\", \"state\": \"playing\" }} }} }} ] }}";
    const brings = "{{ \"length\": 5, \"actors\": [ {{ \"name\": \"Somebody\", \"prefab\": \"prefabs/{s}.json\" }} ] }}";
    try expectFindings(&.{
        .{ .path = "prefabs/twin.json", .text = std.fmt.comptimePrint(plays, .{"twins"}) },
        .{ .path = "timelines/twins.timeline.json", .text = std.fmt.comptimePrint(brings, .{"twin"}) },
        .{ .path = "prefabs/egg.json", .text = std.fmt.comptimePrint(plays, .{"hatch"}) },
        .{ .path = "timelines/hatch.timeline.json", .text = std.fmt.comptimePrint(brings, .{"hen"}) },
        .{ .path = "prefabs/hen.json", .text = std.fmt.comptimePrint(plays, .{"lay"}) },
        .{ .path = "timelines/lay.timeline.json", .text = std.fmt.comptimePrint(brings, .{"egg"}) },
        // Two after each other are no ring.
        .{ .path = "timelines/once.timeline.json", .text = std.fmt.comptimePrint(brings, .{"twin"}) },
    }, camera ++
        \\{"id": 1, "name": "A", "components": {"Timeline": {"file": "timelines/twins.timeline.json"}}},
        \\{"id": 2, "name": "B", "components": {"Timeline": {"file": "timelines/hatch.timeline.json"}}},
        \\{"id": 3, "name": "C", "components": {"Timeline": {"file": "timelines/once.timeline.json"}}}
    , &.{"round again"}, &.{
        "the actor at 0 s is \"prefabs/twin.json\", which plays timelines/twins.timeline.json as soon as it is there, and that brings this time line round again: somebody in it does not come",
        "the actor at 0 s is \"prefabs/hen.json\", which plays timelines/lay.timeline.json as soon as it is there, and that brings this time line round again: somebody in it does not come",
        // The ring from the other side: only somebody from a prefab plays that one.
        "the actor at 0 s is \"prefabs/egg.json\", which plays timelines/hatch.timeline.json as soon as it is there, and that brings this time line round again: somebody in it does not come",
    });
}

test "check: what a conversation asks for, does and plays is asked of the scene" {
    try expectStories(&.{
        .{ .path = "talks/guard.talk.json", .text =
        \\{ "speakers": [ { "id": "guard", "name": "Guard of {twon}", "entity": "Guard", "speaking": "Lunge" }, { "id": "hero", "entity": "Hero" }, { "id": "crowd" } ],
        \\  "lines": [ { "who": "guard", "say": "Halt.", "if": "has_kye or coins == many or hero > 3", "clip": "Nodd" },
        \\             { "who": "crowd", "say": "Boo!", "clip": "Lunge", "voice": "assets/boo.wav" },
        \\             { "who": "guard", "say": "Well?", "shot": { "look_at": "Gaet" }, "choices": [
        \\               { "say": "Work.", "if": "quest.harbor", "do": ["start harbor", "coins += 1", "hero += 1", "keys = 3"] },
        \\               { "say": "Here.", "if": "quest.harbour.kye or quest.harbour == finished", "do": ["fail harbour.kye", "play outro", "emit bell"] } ] } ] }
        },
        harbour,
    }, cast ++
        \\, {"id": 6, "name": "Talker", "components": {"Talk": {"file": "talks/guard.talk.json"}}}
        \\, {"id": 7, "name": "Quests", "components": {"Quests": {"quests": [{"name": "harbour"}]}}}
        \\, {"id": 8, "name": "Opening", "components": {"Timeline": {"file": "timelines/intro.timeline.json"}}}
    ,
        \\error scenes/main.json: "Opening" (id 8): Timeline.file "timelines/intro.timeline.json" is not there
        \\error talks/guard.talk.json: speakers[0] names "twon", which scenes/main.json declares no variable for
        \\warning talks/guard.talk.json: speakers[0] has no listening: "Guard" goes on with "Lunge" while the others speak, and afterwards
        \\warning talks/guard.talk.json: speakers[1]: nobody in scenes/main.json is called "Hero"
        \\error talks/guard.talk.json: lines[0].if names "has_kye", which scenes/main.json declares no variable for (did you mean "has_key"?)
        \\warning talks/guard.talk.json: lines[0].if compares "coins" with a word, and it begins as a number: that never holds
        \\warning talks/guard.talk.json: lines[0].if compares "hero" with a number, and it begins as a word: that never holds
        \\error talks/guard.talk.json: lines[0] plays "Nodd", which is no clip of assets/puppet.glb
        \\error talks/guard.talk.json: lines[1]: there is no "assets/boo.wav"
        \\error talks/guard.talk.json: lines[1] plays the clip "Lunge", and nobody in the scene says it: give it a who, and that speaker an entity
        \\warning talks/guard.talk.json: lines[2]: nobody in scenes/main.json is called "Gaet" (did you mean "Gate"?)
        \\error talks/guard.talk.json: lines[2].choices[0].if is about the quest "harbor", and there is no quests/harbor.quest.json (did you mean "harbour"?)
        \\warning talks/guard.talk.json: lines[2].choices[0] adds to "hero", which begins as a word
        \\error talks/guard.talk.json: lines[2].choices[0] names "keys", which scenes/main.json declares no variable for
        \\error talks/guard.talk.json: lines[2].choices[1].if is about "kye", a step the quest "harbour" does not have (did you mean "key"?)
        \\error talks/guard.talk.json: lines[2].choices[1].if compares quest.harbour with something no quest is: write quest.harbour == off, on, done or failed
        \\error talks/guard.talk.json: lines[2].choices[1] names the time line "outro": nobody with a Timeline is called that, and there is no such file
        \\
    );
}

test "check: a quest asks for variables and quests there are, a scene lists quests there are, and one that waits is in a list" {
    const waiting = "{ \"title\": \"Rain\", \"on\": \"storm\", \"steps\": [ { \"text\": \"Wait\" } ] }";
    try expectStories(&.{
        .{ .path = "quests/bread.quest.json", .text =
        \\{ "title": "Bread for {hreo}", "when": "coin > 3", "fail": "quest.bread.oven", "steps": [
        \\  { "id": "flour", "text": "Buy flour", "count": "flour", "to": 2, "do": "coins -= 1" }, { "text": "Bake", "fail": "not has_key" } ], "do": "start brad" }
        },
        .{ .path = "quests/rain-dance.quest.json", .text = waiting },
        .{ .path = "quests/a_name_that_is_far_too_long_for_it.quest.json", .text = "{ \"title\": \"Long\", \"steps\": [ { \"text\": \"Go\" } ] }" },
    }, cast ++
        \\, {"id": 7, "name": "Quests", "components": {"Quests": {"tracked": "rain", "quests": [{"name": "bread"}, {"name": "braed"}]}}}
        \\, {"id": 8, "name": "More", "components": {"Quests": {}}}
    ,
        \\error quests/a_name_that_is_far_too_long_for_it.quest.json: a quest's name has at most 31 letters, and "a_name_that_is_far_too_long_for_it" has 34
        \\warning quests/rain-dance.quest.json: no condition can ask about "rain-dance" (quest.<name>): call it with letters, digits and _ alone
        \\error scenes/main.json: this scene has 2 Quests components; a game has one (the first, "Quests" (id 7), is the one everything reads)
        \\error scenes/main.json: "Quests" (id 7): Quests row 2 is "braed", and there is no quests/braed.quest.json (did you mean "bread"?)
        \\warning scenes/main.json: "Quests" (id 7): Quests.tracked is "rain", which is not in its list
        \\error quests/bread.quest.json: when names "coin", which scenes/main.json declares no variable for (did you mean "coins"?)
        \\error quests/bread.quest.json: fail is about "oven", a step the quest "bread" does not have
        \\error quests/bread.quest.json: do is about the quest "brad", and there is no quests/brad.quest.json (did you mean "bread"?)
        \\error quests/bread.quest.json: title names "hreo", which scenes/main.json declares no variable for (did you mean "hero"?)
        \\error quests/bread.quest.json: steps[0] names "flour", which scenes/main.json declares no variable for
        \\warning quests/rain-dance.quest.json: it starts by itself (on), once a scene's Quests lists it, and none does
        \\
    );
}

test "check: a file that does not read is told once, by itself, whoever plays it" {
    try expectStories(&.{
        .{ .path = "timelines/intro.timeline.json", .text = "{ \"length\": 9, \"shotz\": [] }" },
        .{ .path = "timelines/holder.timeline.json", .text = "{ \"timelines\": [ { \"timeline\": \"timelines/nowhere.timeline.json\" } ] }" },
        .{ .path = "timelines/round.timeline.json", .text = "{ \"timelines\": [ { \"timeline\": \"timelines/wave.timeline.json\", \"loop\": true } ] }" },
        .{ .path = "timelines/wave.timeline.json", .text = "{ \"length\": 2 }" },
        .{ .path = "talks/guard.talk.json", .text = "{ \"lines\": [ { \"say\": \"Hello.\", \"go\": \"nowhere\" } ] }" },
        .{ .path = "quests/harbour.quest.json", .text = "{ \"title\": \"The harbour\", \"steps\": [] }" },
        .{ .path = "elsewhere/other.talk.json", .text = "{ \"lines\": [] }" },
    }, cast ++
        \\, {"id": 6, "name": "Opening", "components": {"Timeline": {"file": "timelines/intro.timeline.json"}}}
        \\, {"id": 7, "name": "Quests", "components": {"Quests": {"quests": [{"name": "harbour"}]}}}
        \\, {"id": 8, "name": "Talker", "components": {"Talk": {"file": "talks/guard.talk.json"}}}
        \\, {"id": 9, "name": "Other", "components": {"Talk": {"file": "elsewhere/other.talk.json"}}}
        \\, {"id": 10, "name": "Empty", "components": {"Timeline": {}}}
        \\, {"id": 11, "name": "Lost", "components": {"Talk": {"file": "talks/gaurd.talk.json"}}}
    ,
        \\error timelines/holder.timeline.json: timelines/nowhere.timeline.json: there is no such file
        \\error timelines/intro.timeline.json: has no "shotz" (did you mean "shots"?)
        \\warning timelines/round.timeline.json: it is over as soon as it starts: nothing in it says how long it is (length, or a for on a row)
        \\error talks/guard.talk.json: lines[0].go: no line is called "nowhere"
        \\error quests/harbour.quest.json: steps is empty: there is nothing to do
        \\warning scenes/main.json: "Empty" (id 10): Timeline has no file: set it to timelines/<name>.timeline.json
        \\error scenes/main.json: "Other" (id 9): elsewhere/other.talk.json: nothing is said: lines is empty
        \\error scenes/main.json: "Lost" (id 11): Talk.file "talks/gaurd.talk.json" is not there (did you mean "talks/guard.talk.json"?)
        \\warning timelines/round.timeline.json: nothing in a scene plays this; its names were held against scenes/main.json
        \\
    );
}

test "check: what no scene plays is looked at as well, in the start scene, and what it names wrong is a warning" {
    const errand: File = .{ .path = "quests/errand.quest.json", .text =
        \\{ "title": "The errand", "steps": [ { "text": "Go", "when": "coin > 3" } ], "do": "start errand" }
    };
    try expectStories(&.{
        .{ .path = "timelines/arrival.timeline.json", .text =
        \\{ "length": 2, "keys": [ { "at": 1, "entity": "Gate", "field": "Light.intensty", "value": 2 } ], "talks": [ { "at": 1, "talk": "hail" } ] }
        },
        .{ .path = "talks/hail.talk.json", .text =
        \\{ "speakers": [ { "id": "guard", "entity": "Gurad" } ], "lines": [ { "who": "guard", "say": "Ahoy!", "do": "start waiting" } ] }
        },
        // It waits for something, and the conversation starts it.
        .{ .path = "quests/waiting.quest.json", .text = "{ \"title\": \"Rain\", \"on\": \"storm\", \"steps\": [ { \"text\": \"Wait\" } ] }" },
        errand,
    }, cast,
        \\warning timelines/arrival.timeline.json: nothing in a scene plays this; its names were held against scenes/main.json
        \\warning quests/errand.quest.json: nothing in a scene starts this; its names were held against scenes/main.json
        \\warning timelines/arrival.timeline.json: the key at 1 s for "Gate": Light has no field "intensty" (did you mean "intensity"?)
        \\warning talks/hail.talk.json: speakers[0]: nobody in scenes/main.json is called "Gurad" (did you mean "Guard"?)
        \\warning quests/errand.quest.json: steps[0].when names "coin", which scenes/main.json declares no variable for (did you mean "coins"?)
        \\
    );
    // Two that only start each other are looked at all the same.
    try expectStories(&.{
        .{ .path = "timelines/round.timeline.json", .text =
        \\{ "length": 2, "events": [ { "at": 1, "event": "open", "entity": "Nobody" } ], "talks": [ { "at": 1, "talk": "round" } ] }
        },
        .{ .path = "talks/round.talk.json", .text = "{ \"lines\": [ { \"say\": \"Again.\", \"do\": \"play round\" } ] }" },
    }, cast,
        \\warning timelines/round.timeline.json: the event at 1 s: nobody in scenes/main.json is called "Nobody"
        \\
    );
    // One that another scene plays was looked at there, also when one nobody plays leads to it.
    try expectStories(&.{
        .{ .path = "timelines/boat.timeline.json", .text = "{ \"length\": 2, \"events\": [ { \"at\": 1, \"event\": \"horn\", \"entity\": \"Boat\" } ] }" },
        .{ .path = "timelines/arrival.timeline.json", .text = "{ \"timelines\": [ { \"at\": 0, \"timeline\": \"timelines/boat.timeline.json\" } ] }" },
        .{ .path = "scenes/sea.json", .text =
        \\{"zigame_scene": 1, "entities": [{"id": 0, "name": "Camera", "components": {"Transform": {}, "Camera": {}}}, {"id": 1, "name": "Boat", "components": {"Transform": {}}},
        \\  {"id": 2, "name": "Film", "components": {"Timeline": {"file": "timelines/boat.timeline.json"}}}]}
        },
    }, cast,
        \\warning timelines/arrival.timeline.json: nothing in a scene plays this; its names were held against scenes/main.json
        \\
    );
}

test "check: what whoever comes from a prefab plays is asked of the prefab and the start scene" {
    const talker = "{{\"zigame_scene\": 1, \"entities\": [{{\"id\": 0, \"name\": \"{s}\", \"components\": {{\"Transform\": {{}}, \"Talk\": {{\"file\": \"talks/{s}.talk.json\"}}}}}}, {{\"id\": 1, \"name\": \"Oar\", \"parent\": 0, \"components\": {{\"Transform\": {{}}}}}}]}}";
    try expectStories(&.{
        .{ .path = "prefabs/ferryman.json", .text = std.fmt.comptimePrint(talker, .{ "Ferryman", "ferry" }) },
        // Another who says the same: what is wrong with it is told once.
        .{ .path = "prefabs/ferrywoman.json", .text = std.fmt.comptimePrint(talker, .{ "Ferrywoman", "ferry" }) },
        .{ .path = "prefabs/lost.json", .text = std.fmt.comptimePrint(talker, .{ "Lost", "fery" }) },
        .{ .path = "prefabs/boat.json", .text =
        \\{"zigame_scene": 1, "entities": [{"id": 0, "name": "Boat", "components": {"Transform": {}, "Trigger": {"reactions": [{"on": "enter", "do": "play_timeline", "target": "landing"}]}}}]}
        },
        .{ .path = "talks/ferry.talk.json", .text =
        \\{ "speakers": [ { "id": "oar", "entity": "Oar" }, { "id": "guard", "entity": "Gurad" } ],
        \\  "lines": [ { "who": "oar", "say": "Over?", "if": "coin > 3", "do": "start crossing" } ] }
        },
        .{ .path = "quests/crossing.quest.json", .text = "{ \"title\": \"Over\", \"on\": \"bell\", \"steps\": [ { \"text\": \"Go\" } ] }" },
        .{ .path = "timelines/landing.timeline.json", .text = "{ \"length\": 1, \"keys\": [ { \"at\": 1, \"entity\": \"Gate\", \"field\": \"Light.intensty\", \"value\": 2 } ] }" },
    }, cast,
        \\error prefabs/lost.json: "Lost" (id 0): Talk.file "talks/fery.talk.json" is not there (did you mean "talks/ferry.talk.json"?)
        \\warning timelines/landing.timeline.json: the key at 1 s for "Gate": Light has no field "intensty" (did you mean "intensity"?)
        \\warning talks/ferry.talk.json: speakers[1]: nobody in scenes/main.json is called "Gurad" (did you mean "Guard"?)
        \\warning talks/ferry.talk.json: lines[0].if names "coin", which scenes/main.json declares no variable for (did you mean "coins"?)
        \\
    );
}

test "check: somebody named where only a part of a time line is played is looked for all the same" {
    const film =
        \\, {"id": 6, "name": "Opening", "components": {"Timeline": {"file": "timelines/outer.timeline.json", "state": "playing"}}}
    ;
    const crow: File = .{ .path = "prefabs/crow.json", .text =
        \\{"zigame_scene": 1, "entities": [{"id": 0, "name": "Crow", "components": {"Transform": {}, "Light": {}}}]}
    };
    try expectStories(&.{
        crow,
        .{ .path = "timelines/inner.timeline.json", .text =
        \\{ "length": 4, "shots": [ { "at": 0, "frame": ["Dust"] }, { "at": 2, "frame": ["Gate"] }, { "at": 3.5, "frame": ["Bird"] } ],
        \\  "actors": [ { "at": 3, "name": "Bird", "prefab": "prefabs/crow.json" } ] }
        },
        .{ .path = "timelines/outer.timeline.json", .text =
        \\{ "length": 4, "timelines": [ { "at": 0, "timeline": "timelines/inner.timeline.json", "from": 2, "for": 0.5 } ] }
        },
    }, cast ++ film, "");
    // A name that is nobody's anywhere is one, whichever part is played.
    try expectStories(&.{
        .{ .path = "timelines/inner.timeline.json", .text = "{ \"length\": 4, \"shots\": [ { \"at\": 0, \"frame\": [\"Dusk\"] }, { \"at\": 2, \"frame\": [\"Gate\"] } ] }" },
        .{ .path = "timelines/outer.timeline.json", .text = "{ \"timelines\": [ { \"at\": 0, \"timeline\": \"timelines/inner.timeline.json\", \"from\": 2 } ] }" },
    }, cast ++ film,
        \\warning timelines/inner.timeline.json: the shot at 0 s: nobody in scenes/main.json is called "Dusk" (did you mean "Dust"?)
        \\
    );
}

test "check: a time line that goes round and is no time long plays once" {
    try expectStories(&.{
        .{ .path = "timelines/tick.timeline.json", .text = "{ \"length\": 0, \"events\": [ { \"at\": 0, \"event\": \"tick\" } ] }" },
    }, camera ++
        \\{"id": 1, "name": "Clock", "components": {"Timeline": {"file": "timelines/tick.timeline.json", "loop": true}}}
    ,
        \\warning scenes/main.json: "Clock" (id 1): Timeline.loop is on, and timelines/tick.timeline.json is 0 s long: it plays once (its length says how long a round is)
        \\
    );
}

test "check: a line nothing leads to, and a conversation with no way out" {
    try expectStories(&.{
        .{ .path = "talks/lost.talk.json", .text =
        \\{ "lines": [ { "say": "One.", "go": "three" }, { "id": "two", "say": "Two." }, { "say": "Two and a half." }, { "id": "three", "say": "Three." } ] }
        },
        .{ .path = "talks/passed.talk.json", .text =
        \\{ "lines": [ { "say": "Once.", "once": true, "go": "three" }, { "say": "Two.", "if": "x", "go": "three" }, { "say": "Two and a half." }, { "id": "three", "say": "Three." } ] }
        },
        .{ .path = "talks/round.talk.json", .text =
        \\{ "lines": [ { "say": "Hello." }, { "id": "ask", "say": "Well?", "choices": [ { "say": "What?", "go": "ask" }, { "say": "Bye.", "go": "bye" } ] },
        \\             { "id": "bye", "say": "No, stay.", "go": "ask" } ] }
        },
        .{ .path = "talks/chatter.talk.json", .text = "{ \"aside\": true, \"lines\": [ { \"id\": \"a\", \"say\": \"La la.\", \"go\": \"a\" } ] }" },
        .{ .path = "talks/maybe.talk.json", .text = "{ \"lines\": [ { \"id\": \"a\", \"say\": \"Well?\", \"choices\": [ { \"say\": \"What?\", \"go\": \"a\", \"if\": \"x\" } ] } ] }" },
    }, camera ++
        \\{"id": 1, "name": "Game", "components": {"Variables": {"vars": [{"name": "x", "kind": "flag"}]}}},
        \\{"id": 2, "name": "Lost", "components": {"Talk": {"file": "talks/lost.talk.json"}}},
        \\{"id": 3, "name": "Passed", "components": {"Talk": {"file": "talks/passed.talk.json"}}},
        \\{"id": 4, "name": "Round", "components": {"Talk": {"file": "talks/round.talk.json"}}},
        \\{"id": 5, "name": "Chatter", "components": {"Talk": {"file": "talks/chatter.talk.json"}}},
        \\{"id": 6, "name": "Maybe", "components": {"Talk": {"file": "talks/maybe.talk.json"}}}
    ,
        \\warning talks/lost.talk.json: lines[1] is never said ("two"): the one before it goes elsewhere, and no go leads to it
        \\warning talks/round.talk.json: from lines[0] on it goes round for ever: no way leads to the end
        \\
    );
}

test "check: somebody a film has fall stands before that by a key, or lies from the start" {
    const faller = ", {\"id\": 6, \"name\": \"Opening\", \"components\": {\"Timeline\": {\"file\": \"timelines/intro.timeline.json\"}}}, {\"id\": 7, \"name\": \"Faller\", \"components\": {\"Transform\": {}, \"MeshRenderer\": {\"mesh\": \"assets/puppet.glb\"}, \"Ragdoll\": {}}}";
    const falls = "{ \"at\": 3, \"entity\": \"Faller\", \"field\": \"Ragdoll.state\", \"value\": \"limp\" }";
    const stands = "{ \"at\": 0, \"entity\": \"Faller\", \"field\": \"Ragdoll.state\", \"value\": \"animated\" }, ";
    inline for (.{ falls, stands ++ falls }, .{
        "warning timelines/intro.timeline.json: the key at 3 s has \"Faller\" fall, and with no key before it they lie from the start: a track holds its first value until then, so give them \"animated\" at 0\n",
        "",
    }) |keys, expected| {
        try expectStories(&.{.{ .path = "timelines/intro.timeline.json", .text = "{ \"length\": 9, \"keys\": [ " ++ keys ++ " ] }" }}, cast ++ faller, expected);
    }
}
