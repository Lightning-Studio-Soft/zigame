//! **Time lines from outside the game**: what `get_timeline`, `set_timeline` and
//! `play_timeline` answer, and what they do to the file and to the game that runs.
const std = @import("std");
const api = @import("api.zig");
const ops_mod = @import("ops.zig");
const components = @import("../components/mod.zig");
const math = @import("../math/vec.zig");
const test_project = @import("../project/test_project.zig");
const timeline_control = @import("../story/timeline_control.zig");
const Stage = @import("story_ops_tests.zig").Stage;
const takeChanges = @import("story_ops_tests.zig").takeChanges;

const Session = ops_mod.Session;
const Timeline = components.Timeline;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

const path = "timelines/intro.timeline.json";

/// Four seconds: the gate goes up under a camera, and a line is said.
const opening =
    \\{ "note": "The yard at dusk.", "length": 4, "bars": 2.39,
    \\  "keys": [ { "at": 1, "entity": "Gate", "field": "Transform.position", "value": [0, 1, 0] },
    \\            { "at": 3, "entity": "Gate", "field": "Transform.position", "value": [0, 4, 0] } ],
    \\  "shots": [ { "at": 0, "name": "yard", "position": [0, 2, 9], "look_at": "Gate" },
    \\             { "at": 3.5, "camera": "game", "blend": 0.4 } ],
    \\  "lines": [ { "at": 1.5, "for": 1, "who": "Guard", "text": "Halt!" } ] }
;

/// One answer of a door: its words, or why there is none.
fn said(answer: api.Error!api.TimelineAnswer) !api.TimelineAnswer {
    return answer;
}

fn expectSaid(session: *Session, request: api.GetTimelineRequest, words: []const u8) !void {
    const answer = try said(session.ops().getTimeline(allocator, request));
    defer answer.deinit();
    try expectEqualStrings("", answer.refused);
    try expectEqualStrings(words, answer.text);
}

fn expectRefused(answer: api.Error!api.TimelineAnswer, why: []const u8) !void {
    const got = try said(answer);
    defer got.deinit();
    try expectEqualStrings(why, got.refused);
    try expectEqualStrings("", got.text);
}

fn fileText(session: *Session) ![]u8 {
    return session.project.readFile(allocator, path, 1 << 20);
}

test "a time line is told as its file has it, in the order of time, with who plays it and what is wrong with it" {
    var stage = try Stage.init(opening);
    defer stage.deinit();
    const session = stage.session;
    try expectSaid(session, .{ .name = "intro" },
        \\timelines/intro.timeline.json: 4 s, bars 2.39: 2 shots, 2 keys, 1 line
        \\The yard at dusk.
        \\"Film" in scenes/main.json plays it
        \\shots[0] { "at": 0, "name": "yard", "position": [0, 2, 9], "look_at": "Gate" }
        \\keys[0] { "at": 1, "entity": "Gate", "field": "Transform.position", "value": [0, 1, 0] }
        \\lines[0] { "at": 1.5, "for": 1, "who": "Guard", "text": "Halt!" }
        \\keys[1] { "at": 3, "entity": "Gate", "field": "Transform.position", "value": [0, 4, 0] }
        \\shots[1] { "at": 3.5, "camera": "game", "blend": 0.4 }
    );
    // By who plays it, and one list from a row on.
    try expectSaid(session, .{ .name = "Film", .list = "keys", .from = 1 },
        \\timelines/intro.timeline.json: 4 s, bars 2.39: 2 shots, 2 keys, 1 line
        \\The yard at dusk.
        \\"Film" in scenes/main.json plays it
        \\keys[1] { "at": 3, "entity": "Gate", "field": "Transform.position", "value": [0, 4, 0] }
    );
    try expectSaid(session, .{ .name = "intro", .at = 2 },
        \\timelines/intro.timeline.json. At 2 s of 4:
        \\  shots[0] "yard" is the picture, from 0 to 3.5 s
        \\  Gate Transform.position = [0, 2.5, 0]
        \\  lines[0] { "at": 1.5, "for": 1, "who": "Guard", "text": "Halt!" }
    );

    // The gate gets another name in the open scene, unsaved.
    try session.ops().rename(stage.gate, "Gateway");
    try expectSaid(session, .{ .name = path, .list = "fades" },
        \\timelines/intro.timeline.json: 4 s, bars 2.39: 2 shots, 2 keys, 1 line
        \\The yard at dusk.
        \\"Film" in scenes/main.json plays it
        \\warning: the shot at 0 s: nobody in scenes/main.json is called "Gate" (did you mean "Gateway"?)
        \\no fades
    );
}

test "without a name every story file is told, who has it and why one does not read" {
    var stage = try Stage.init(opening);
    defer stage.deinit();
    const session = stage.session;
    try session.project.writeFile("timelines/broken.timeline.json", "{ \"shots\": [ { \"at\": 0, \"fob\": 40 } ] }");
    try session.project.writeFile("talks/gate.talk.json",
        \\{ "speakers": [ { "id": "guard" } ],
        \\  "lines": [ { "who": "guard", "say": "Who goes there?", "choices": [ { "say": "A friend." }, { "say": "Nobody." } ] }, { "who": "guard", "say": "Hm." } ] }
    );
    try session.project.writeFile("quests/key.quest.json", "{ \"title\": \"The key\", \"steps\": [ { \"text\": \"Find the key\", \"on\": \"key_found\" } ] }");
    try expectSaid(session, .{},
        \\timelines/broken.timeline.json: does not read: shots[0] has no "fob" (did you mean "fov"?)
        \\  started by its name, or by nothing
        \\timelines/intro.timeline.json: 4 s, bars 2.39: 2 shots, 2 keys, 1 line
        \\  "Film" in scenes/main.json plays it
        \\talks/gate.talk.json: 2 lines, 1 with choices
        \\  started by its name, or by nothing
        \\quests/key.quest.json: 1 step
        \\  in no scene's list
    );
}

test "what is not there, or is something else, is refused with the one that was meant" {
    var stage = try Stage.init(opening);
    defer stage.deinit();
    const door = stage.session.ops();
    try expectRefused(door.getTimeline(allocator, .{ .name = "intor" }), "there is no timelines/intor.timeline.json (did you mean \"intro\"?)");
    try expectRefused(door.getTimeline(allocator, .{ .name = "talks/gate.talk.json" }), "talks/gate.talk.json is a conversation, not a time line: read and change its file; docs/STORY.md has the format");
    try expectRefused(door.getTimeline(allocator, .{ .name = "scenes/main.json" }), "scenes/main.json is no time line: those are called timelines/<name>.timeline.json");
    try expectRefused(door.getTimeline(allocator, .{ .name = "intro", .list = "key" }), "a time line has no list \"key\"; it has shots, keys, clips, sounds, music, effects, events, shakes, screens, lines, fades, actors, timelines and talks");
    try expectRefused(door.setTimeline(allocator, .{ .name = "scenes/main.json", .shots = "wide" }), "scenes/main.json is no time line: those are called timelines/<name>.timeline.json");
    try expectRefused(door.setTimeline(allocator, .{ .name = "intro" }), "say what to change: shots in words, or edits (set, add and remove)");
    try expectRefused(door.setTimeline(allocator, .{ .name = "../x.timeline.json", .shots = "wide" }), "../x.timeline.json is outside the project");
    // Where nobody would find it: not one is written.
    inline for (.{ "x", "scripts/x", ".git/hooks/x", "timelines/act/x", "timelines\\act\\x" }) |stem| {
        const file = stem ++ ".timeline.json";
        const answer = try said(door.setTimeline(allocator, .{ .name = file, .shots = "wide" }));
        defer answer.deinit();
        try expect(std.mem.startsWith(u8, answer.refused, file ++ " is not in timelines/, and a time line anywhere else is one that nobody finds: name it "));
        try expect(!stage.session.project.exists(file));
    }
}

test "the name of whoever plays a time line is good for it, in a scene that is open or not" {
    var stage = try Stage.init(opening);
    defer stage.deinit();
    const session = stage.session;
    const door = session.ops();
    try session.project.writeFile("timelines/harbour.timeline.json", "{ \"length\": 3, \"shots\": [ { \"at\": 0, \"position\": [0, 2, 9] } ] }");
    const scene = "{{\"zigame_scene\": 1, \"entities\": [{{\"id\": 0, \"name\": \"{s}\", \"components\": {{\"Timeline\": {{\"file\": \"timelines/{s}.timeline.json\"}}}}}}]}}";
    try session.project.writeFile("scenes/harbour.json", std.fmt.comptimePrint(scene, .{ "Arrival", "harbour" }));
    try expectSaid(session, .{ .name = "Arrival" },
        \\timelines/harbour.timeline.json: 3 s: 1 shot
        \\"Arrival" in scenes/harbour.json plays it
        \\shots[0] { "at": 0, "position": [0, 2, 9] }
    );
    try stage.play();
    const played = try said(door.playTimeline(allocator, .{ .name = "Arrival" }));
    defer played.deinit();
    try expectEqualStrings("timelines/harbour.timeline.json on \"harbour\": playing at 0.00 s of 3.00", played.text);
    // One name for two of them says neither.
    try session.project.writeFile("scenes/isle.json", std.fmt.comptimePrint(scene, .{ "Arrival", "intro" }));
    try expectRefused(door.getTimeline(allocator, .{ .name = "Arrival" }), "\"Arrival\" plays timelines/harbour.timeline.json in scenes/harbour.json and timelines/intro.timeline.json in scenes/isle.json: say the file");
}

test "a list's format is told in words" {
    var stage = try Stage.init(opening);
    defer stage.deinit();
    const answer = try said(stage.session.ops().getTimeline(allocator, .{ .fields = "fades" }));
    defer answer.deinit();
    try expect(std.mem.startsWith(u8, answer.text, "Each row of fades has:\n  at"));
    try expect(std.mem.find(u8, answer.text, "\n  color") != null);
}

test "a key is moved in the file, and the game that runs goes on with it" {
    var stage = try Stage.init(opening);
    defer stage.deinit();
    const session = stage.session;
    try stage.play();
    try stage.step(60);
    const answer = try said(session.ops().setTimeline(allocator, .{ .name = "intro", .edits = &.{
        .{ .path = "keys[1].value", .typed = "[0, 9, 0]" },
        .{ .path = "keys[1].at", .value = .{ .integer = 2 } },
        .{ .path = "bars", .value = .null },
    } }));
    defer answer.deinit();
    try expectEqualStrings("", answer.refused);
    try expectEqualStrings(path, answer.path);
    try expectEqualStrings(
        \\timelines/intro.timeline.json: 4 s: 2 shots, 2 keys, 1 line
        \\keys[1] { "at": 2, "entity": "Gate", "field": "Transform.position", "value": [0, 9, 0] }
    , answer.text);
    try stage.step(70);
    try expectEqual(@as(f32, 9), stage.placeOf(stage.gate)[1]);
}

test "a person's change is one checkpoint, and its Undo is there with the next frame" {
    if (!test_project.hasGit()) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(std.testing.io, &buffer);
    const root = try std.fs.path.join(allocator, &.{ buffer[0..root_len], "game" });
    defer allocator.free(root);
    try test_project.createWithGit(root, "empty", "Film");
    const session = try Session.open(allocator, std.testing.io, root);
    defer session.deinit();
    try session.loadDefaultScene();
    for ([_]i64{ 4, 9 }) |seconds| {
        const answer = try said(session.ops().setTimeline(allocator, .{ .name = "intro", .checkpoint = true, .edits = &.{
            .{ .path = "length", .value = .{ .integer = seconds } },
        } }));
        defer answer.deinit();
        try expectEqualStrings("", answer.refused);
    }
    const films = &session.stories.runner.cache;
    try expectEqual(@as(f64, 9), films.get(path).?.length);
    const undone = try session.undoLastCheckpoint(allocator);
    defer Session.freeUndoResult(allocator, undone);
    try expect(std.mem.startsWith(u8, undone.subject, "edit: Changed " ++ path));
    takeChanges(session);
    try expectEqual(@as(f64, 4), films.get(path).?.length);
}

test "a key without a value holds what its field has now" {
    var stage = try Stage.init(opening);
    defer stage.deinit();
    const session = stage.session;
    const world = &session.world;
    world.getComponentMut(stage.gate, components.Transform).?.position = math.vec3(1, 2.5, -3);
    world.getComponentMut(stage.gate, components.Transform).?.rotation = @import("../math/euler.zig").quatFromDegrees(.{ 0, 90, 0 });
    const answer = try said(session.ops().setTimeline(allocator, .{ .name = "intro", .edits = &.{
        .{ .op = .add, .path = "keys", .typed = "[{\"at\": 3.5, \"entity\": \"Gate\", \"field\": \"Transform.position\"}, {\"at\": 3.5, \"entity\": \"Gate\", \"field\": \"Transform.rotation\"}]" },
        .{ .op = .remove, .path = "keys[0]" },
    } }));
    defer answer.deinit();
    try expectEqualStrings("", answer.refused);
    try expectEqualStrings(
        \\timelines/intro.timeline.json: 4 s, bars 2.39: 2 shots, 3 keys, 1 line
        \\keys[1] { "at": 3.5, "entity": "Gate", "field": "Transform.position", "value": [1, 2.5, -3] }
        \\keys[2] { "at": 3.5, "entity": "Gate", "field": "Transform.rotation", "value": [0, 90, 0] }
    , answer.text);
}

test "a change that is not one leaves the file as it was" {
    var stage = try Stage.init(opening);
    defer stage.deinit();
    const session = stage.session;
    try expectRefused(session.ops().setTimeline(allocator, .{ .name = "intro", .edits = &.{
        .{ .path = "length", .value = .{ .integer = 9 } },
        .{ .path = "keys[7].at", .value = .{ .integer = 2 } },
    } }), "keys[7].at: the last of the keys is keys[1]");
    const text = try fileText(session);
    defer allocator.free(text);
    try expectEqualStrings(opening, text);
}

test "shots in words make a time line that plays, with who is in the scene" {
    var stage = try Stage.init(opening);
    defer stage.deinit();
    const session = stage.session;
    const made = try said(session.ops().setTimeline(allocator, .{ .name = "arrival", .shots = "wide on the gate, 2 s\nclose on the crate swoosh, 1.5 s\nback to the player" }));
    defer made.deinit();
    try expectEqualStrings("", made.refused);
    try expectEqualStrings(
        \\timelines/arrival.timeline.json: 5 s: 3 shots
        \\shots[0] { "at": 0, "note": "wide on the gate, 2 s", "frame": ["Gate"], "size": "wide" }
        \\shots[1] { "at": 2, "note": "close on the crate swoosh, 1.5 s", "frame": ["Crate"], "size": "close" }
        \\shots[2] { "at": 3.5, "note": "back to the player", "blend": 1.5, "camera": "game" }
        \\shots[1]: nobody and nothing here is called "swoosh", and no shot is
        \\nobody plays it yet: give an entity of its own a Timeline {"file": "timelines/arrival.timeline.json", "state": "playing"} to begin with the scene, or start it with a play_timeline row or zigame.timeline.play("arrival")
    , made.text);

    try expectRefused(session.ops().playTimeline(allocator, .{ .name = "arrival" }), "the game is not running: play it first, or look at pictures of the time line (timeline_strip)");
    session.world.getComponentMut(stage.film, Timeline).?.state = .stopped;
    try stage.play();
    const started = try said(session.ops().playTimeline(allocator, .{ .name = "arrival", .at = 1 }));
    defer started.deinit();
    try expectEqualStrings("timelines/arrival.timeline.json on \"arrival\": playing at 1.00 s of 5.00", started.text);
    try stage.step(1);
    const film = timeline_control.find(&session.world, "arrival").?;
    try expectEqual(film, components.camera_mod.activeEntity(&session.world).?);
}

test "one in the running game is held, moved, sped up, skipped and taken off by its name" {
    var stage = try Stage.init(opening);
    defer stage.deinit();
    const session = stage.session;
    const door = session.ops();
    session.world.getComponentMut(stage.film, Timeline).?.skip = .jump;
    try stage.play();
    try stage.step(30);
    const steps = [_]struct { api.PlayTimelineRequest, []const u8 }{
        .{ .{ .name = "intro", .action = .pause }, "timelines/intro.timeline.json on \"Film\": paused at 0.50 s of 4.00" },
        .{ .{ .name = "Film", .action = .@"resume", .speed = 2 }, "timelines/intro.timeline.json on \"Film\": playing at 0.50 s of 4.00, speed 2" },
        .{ .{ .name = "intro", .action = .seek, .at = 3 }, "timelines/intro.timeline.json on \"Film\": playing at 3.00 s of 4.00, speed 2" },
        .{ .{ .name = "intro", .action = .skip, .speed = 1 }, "timelines/intro.timeline.json on \"Film\": skipping at 3.00 s of 4.00" },
    };
    for (steps) |step| {
        const answer = try said(door.playTimeline(allocator, step[0]));
        defer answer.deinit();
        try expectEqualStrings("", answer.refused);
        try expectEqualStrings(step[1], answer.text);
    }
    // Taken off before the step that skips it, it skips no more.
    const stopped = try said(door.playTimeline(allocator, .{ .name = "intro", .action = .stop }));
    defer stopped.deinit();
    try expectEqualStrings("timelines/intro.timeline.json on \"Film\": stopped at 3.00 s of 4.00", stopped.text);
    stage.timeline().state = .playing;
    try stage.step(1);
    try expectEqual(components.timeline_mod.State.done, stage.timeline().state);
    try expectRefused(door.playTimeline(allocator, .{ .name = "intro", .action = .seek, .speed = 4 }), "say where to: at, in seconds");
    try expectEqual(@as(f32, 1), stage.timeline().speed);
    try expectRefused(door.playTimeline(allocator, .{ .name = "intro", .speed = 99 }), "speed goes from -20 to 20");
    session.net_guest = true;
    defer session.net_guest = false;
    try expectRefused(door.playTimeline(allocator, .{ .name = "intro" }), "the host of the match plays its time lines");
}
