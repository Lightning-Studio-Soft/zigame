//! **A time line in pictures**: which moments are taken, what is said of each, what
//! the game heard, and that the game which is open is as it was.
const std = @import("std");
const api = @import("api.zig");
const ops_mod = @import("ops.zig");
const components = @import("../components/mod.zig");
const math = @import("../math/vec.zig");
const png = @import("../image/png.zig");
const world_label = @import("../ui/world_label.zig");
const Stage = @import("story_ops_tests.zig").Stage;

const Session = ops_mod.Session;
const World = @import("../ecs/world.zig").World;
const Timeline = components.Timeline;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

/// Paints a picture in one colour, by where its camera is, and counts them.
pub const Painter = struct {
    taken: usize = 0,

    pub fn renderer(self: *Painter) ops_mod.Renderer {
        return .{ .ctx = self, .vtable = &.{ .render = render, .renderSession = renderSession } };
    }

    fn render(_: *anyopaque, _: std.mem.Allocator, _: *const World, _: api.CameraChoice, _: u32, _: u32, _: f32) anyerror![]u8 {
        return error.NotSupported;
    }

    fn renderSession(ctx: *anyopaque, arena: std.mem.Allocator, session: *Session, _: api.CameraChoice, width: u32, height: u32) anyerror![]u8 {
        const self: *Painter = @ptrCast(@alignCast(ctx));
        self.taken += 1;
        const camera = world_label.activeCamera(&session.world);
        const pixels = try arena.alloc(u8, @as(usize, width) * height * 4);
        const shade: u8 = @intFromFloat(std.math.clamp(if (camera) |view| view.position[2] * 10 else 0, 0, 255));
        for (0..pixels.len / 4) |index| pixels[index * 4 ..][0..4].* = .{ shade, @intCast(self.taken), 0, 255 };
        return pixels;
    }
};

fn strip(session: *Session, request: api.TimelineStripRequest) !api.TimelineAnswer {
    const answer = try session.ops().timelineStrip(allocator, request);
    errdefer answer.deinit();
    try expectEqualStrings("", answer.refused);
    return answer;
}

/// Five seconds: out of the dark, the gate goes up under a camera; the crate from
/// near; the player's own again. An event at 2, a sound at 1.
pub const opening =
    \\{ "length": 5,
    \\  "shots": [ { "at": 0, "name": "yard", "position": [0, 2, 9], "look_at": "Gate", "fov": 60 },
    \\             { "at": 2, "frame": ["Crate"], "size": "full" },
    \\             { "at": 4, "camera": "game", "blend": 0.5 } ],
    \\  "keys": [ { "at": 1, "entity": "Gate", "field": "Transform.position", "value": [0, 1, 0] },
    \\            { "at": 2, "entity": "Gate", "field": "Transform.position", "value": [0, 3, 0] } ],
    \\  "sounds": [ { "at": 1, "sound": "assets/sfx/gate.wav" } ],
    \\  "events": [ { "at": 2, "event": "gate_open", "number": 7 } ],
    \\  "fades": [ { "at": 0, "for": 1, "from": 1, "to": 0 } ] }
;

/// The gate and the crate are boxes a metre high, and the crate is on the ground.
pub fn drawn(stage: *Stage) !void {
    const world = &stage.session.world;
    var box: components.MeshRenderer = .{};
    box.setMesh("cube");
    for ([_]@TypeOf(stage.gate){ stage.gate, stage.crate }) |entity| try world.setComponent(entity, components.MeshRenderer, box);
    world.getComponentMut(stage.crate, components.Transform).?.position = math.vec3(5, 0.5, 0);
}

test "a strip has every shot as it begins and ends, says who is in each picture and what was heard, and leaves the open game alone" {
    var stage = try Stage.build(opening, false);
    defer stage.deinit();
    const session = stage.session;
    try drawn(&stage);
    var painter: Painter = .{};
    session.renderer = painter.renderer();
    const before = session.stateDigest();
    const answer = try strip(session, .{ .name = "intro", .width = 160, .height = 90 });
    defer answer.deinit();
    try expectEqual(before, session.stateDigest());
    try expectEqual(api.PlayState.stopped, session.play_state);
    try expectEqual(@as(usize, 5), painter.taken);
    try expectEqualStrings(".zigame/timelines/intro.png", answer.picture);
    try expectEqualStrings(
        \\timelines/intro.timeline.json: 5 s: 3 shots, 2 keys, 1 sound, 1 event, 1 fade
        \\1: 0.80 s, "yard" from 0.0, 2.0, 9.0, 20 % covered; in it Gate middle (10 % tall), Crate right (9 % tall)
        \\2: 1.90 s, "yard" from 0.0, 2.0, 9.0; in it Gate middle (10 % tall), Crate right (10 % tall)
        \\3: 2.10 s, the shot at 2.00 s from 6.5, 0.8, 2.1; in it Crate middle (51 % tall)
        \\4: 3.90 s, the shot at 2.00 s from 6.5, 0.8, 2.1; in it Crate middle (51 % tall)
        \\5: 4.80 s, the player's camera from 0.0, 2.6, 6.5; in it Gate middle (19 % tall), Crate right (15 % tall)
        \\heard:
        \\  0.02 s Film: event timeline_start
        \\  0.03 s Game: variable frames = 1
        \\  1.02 s Film: sound assets/sfx/gate.wav
        \\  2.02 s Film: event gate_open 7
        \\  2.50 s Game: sound assets/sfx/gate.wav
        \\  5.00 s Film: event timeline_end
        \\  Game: variable frames went on to 300
        \\over at 5.00 s; the picture went back to the player
    , answer.text);

    // The sheet is there, three pictures wide and two high.
    const file = try session.project.readFile(allocator, answer.picture, 1 << 22);
    defer allocator.free(file);
    var sheet = try png.decode(allocator, file);
    defer sheet.deinit(allocator);
    try expectEqual(@as(u32, 3 * 160 + 4 * 4), sheet.width);
    try expectEqual(@as(u32, 2 * 90 + 3 * 4), sheet.height);
    try expectEqual(sheet.width, answer.width);
}

test "in a world moved back near zero a strip says where the camera is as the file would" {
    var stage = try Stage.build("{ \"length\": 1, \"shots\": [ { \"at\": 0, \"position\": [3000, 2, 9], \"look_at\": \"Gate\" } ] }", false);
    defer stage.deinit();
    const session = stage.session;
    const world = &session.world;
    try drawn(&stage);
    world.getComponentMut(stage.gate, components.Transform).?.position = math.vec3(3000, 1, 0);
    const origin = try world.createNamedEntity("Origin");
    try world.setComponent(origin, components.FloatingOrigin, .{});
    var painter: Painter = .{};
    session.renderer = painter.renderer();
    const answer = try strip(session, .{ .name = "intro", .width = 160, .height = 90, .at = &.{0.5} });
    defer answer.deinit();
    errdefer std.debug.print("{s}\n", .{answer.text});
    try expect(std.mem.indexOf(u8, answer.text, " from 3000.0, 2.0, 9.0; in it Gate middle (13 % tall)") != null);
}

test "the moments are the ones asked for, in the order of time, or as many as asked for" {
    var stage = try Stage.build(opening, false);
    defer stage.deinit();
    const session = stage.session;
    var painter: Painter = .{};
    session.renderer = painter.renderer();
    const asked = try strip(session, .{ .name = "intro", .at = &.{ 2.5, 0, 5 }, .width = 32, .height = 18 });
    defer asked.deinit();
    for ([_][]const u8{ "\n1: 0.02 s, \"yard\"", "\n2: 2.50 s, the shot at 2.00 s", "\n3: 5.00 s, the player's camera" }) |line| {
        try expect(std.mem.find(u8, asked.text, line) != null);
    }
    const counted = try strip(session, .{ .name = "intro", .count = 10, .width = 32, .height = 18 });
    defer counted.deinit();
    try expectEqual(@as(usize, 13), painter.taken);
    const refusals = [_]struct { api.TimelineStripRequest, []const u8 }{
        .{ .{ .name = "intro", .at = &.{6} }, "the time line is 5.00 s long: there is no picture at 6 s" },
        .{ .{ .name = "intro", .count = 25 }, "25 pictures; 24 are the most" },
        .{ .{ .name = "intro", .width = 8 }, "a picture is 16 to 1920 pixels on a side" },
        .{ .{ .name = "intro", .out = "../strip.png" }, "../strip.png is outside the project" },
        .{ .{ .name = "intro", .out = "strip.jpg" }, "the picture's path ends in .png (strip.jpg)" },
    };
    for (refusals) |refusal| {
        const answer = try session.ops().timelineStrip(allocator, refusal[0]);
        defer answer.deinit();
        try expectEqualStrings(refusal[1], answer.refused);
    }
    try expectEqual(@as(usize, 13), painter.taken);
}

test "a shot with words in it is taken while they are on the screen, and what was heard says them" {
    var stage = try Stage.build(
        \\{ "length": 6, "shots": [ { "at": 0, "name": "yard", "position": [0, 2, 9], "look_at": "Gate" }, { "at": 4, "camera": "game", "blend": 0.5 } ],
        \\  "lines": [ { "at": 1, "for": 2, "who": "@guard", "text": "@halt" }, { "at": 3.2, "for": 0.4, "text": "Nobody answers." } ] }
    , false);
    defer stage.deinit();
    const session = stage.session;
    try drawn(&stage);
    try session.ops().setString(.{ .key = "guard", .value = "The guard" });
    try session.ops().setString(.{ .key = "halt", .value = "Halt!" });
    var painter: Painter = .{};
    session.renderer = painter.renderer();
    const answer = try strip(session, .{ .name = "intro", .width = 32, .height = 18 });
    defer answer.deinit();
    try expectEqualStrings(
        \\timelines/intro.timeline.json: 6 s: 2 shots, 2 lines
        \\1: 2.00 s, "yard" from 0.0, 2.0, 9.0; in it Gate middle (13 % tall)
        \\2: 3.90 s, "yard" from 0.0, 2.0, 9.0; in it Gate middle (13 % tall)
        \\3: 5.40 s, the player's camera from 0.0, 2.6, 6.5; in it Gate middle (16 % tall)
        \\heard:
        \\  0.02 s Film: event timeline_start
        \\  0.03 s Game: variable frames = 1
        \\  1.00 s The guard: "Halt!", to 3.00 s
        \\  2.50 s Game: sound assets/sfx/gate.wav
        \\  3.20 s "Nobody answers.", to 3.60 s
        \\  6.00 s Film: event timeline_end
        \\  Game: variable frames went on to 360
        \\over at 6.00 s; the picture went back to the player
    , answer.text);
}

test "a conversation in it is read along with, and its first answer given" {
    var stage = try Stage.build(
        \\{ "length": 2, "shots": [ { "at": 0, "position": [0, 2, 9], "look_at": "Gate" } ], "talks": [ { "at": 1, "talk": "gate" } ] }
    , false);
    defer stage.deinit();
    const session = stage.session;
    try session.project.writeFile("talks/gate.talk.json",
        \\{ "speakers": [ { "id": "guard", "entity": "Gate" } ],
        \\  "lines": [ { "who": "guard", "say": "Who goes there?", "choices": [ { "say": "A friend.", "go": "ok" }, { "say": "Nobody." } ] }, { "id": "ok", "who": "guard", "say": "Pass." } ] }
    );
    const answer = try strip(session, .{ .name = "intro", .pictures = false });
    defer answer.deinit();
    try expectEqualStrings("", answer.picture);
    try expectEqualStrings(
        \\timelines/intro.timeline.json: 2 s: 1 shot, 1 talk
        \\heard:
        \\  0.02 s Film: event timeline_start
        \\  0.03 s Game: variable frames = 1
        \\  1.00 s Film: event talk_start
        \\  1.00 s guard: "Who goes there?"
        \\  1.00 s Game: sound assets/sfx/gate.wav
        \\  1.00 s answered "A friend."
        \\  1.00 s guard: "Pass."
        \\  1.02 s Film: event talk_end
        \\  2.00 s Film: event timeline_end
        \\  Game: variable frames went on to 313
        \\over at 2.00 s, 5.2 s of the game with the conversations; it cuts back to the player's camera, with no shot that gives it back ("camera": "game")
    , answer.text);

    // One that does not read is not had, and said to be so.
    try session.project.writeFile("talks/gate.talk.json", "{ \"lines\": [ { \"who\": \"guard\", \"say\": \"Halt!\" } ] }");
    const broken = try strip(session, .{ .name = "intro", .pictures = false });
    defer broken.deinit();
    try expectEqualStrings(
        \\timelines/intro.timeline.json: 2 s: 1 shot, 1 talk
        \\heard:
        \\  0.02 s Film: event timeline_start
        \\  0.03 s Game: variable frames = 1
        \\  2.00 s Film: event timeline_end
        \\  Game: variable frames went on to 120
        \\over at 2.00 s; it cuts back to the player's camera, with no shot that gives it back ("camera": "game")
        \\error: talks/gate.talk.json: does not read: lines[0].who: no speaker is called "guard"; speakers says who there is
    , broken.text);
}

test "one that only another scene has is played there" {
    var stage = try Stage.build(opening, false);
    defer stage.deinit();
    const session = stage.session;
    try session.project.writeFile("scenes/yard.json",
        \\{ "zigame_scene": 1, "entities": [ { "id": 1, "name": "Gate", "components": { "Transform": { "position": [0, 1, 0] } } },
        \\  { "id": 2, "name": "Crate", "components": { "Transform": { "position": [5, 0, 0] } } },
        \\  { "id": 3, "name": "Opening", "components": { "Timeline": { "file": "timelines/yard.timeline.json" } } } ] }
    );
    try session.project.writeFile("timelines/yard.timeline.json", opening);
    const answer = try strip(session, .{ .name = "yard", .pictures = false });
    defer answer.deinit();
    try expect(std.mem.find(u8, answer.text, "\nin scenes/yard.json\n") != null);
    try expect(std.mem.find(u8, answer.text, "error") == null);
}

test "a game that says the same again and again is counted, and one whose script fails says where" {
    var stage = try Stage.build(opening, false);
    defer stage.deinit();
    const session = stage.session;
    try session.project.writeFile("scripts/count.lua",
        \\function on_update(self, dt)
        \\  zigame.emit("tick")
        \\  zigame.vars.add("frames", 1)
        \\  if zigame.vars.get("frames") == 30 then local gone = nil; gone.x = 1 end
        \\end
        \\
    );
    const answer = try strip(session, .{ .name = "intro", .pictures = false });
    defer answer.deinit();
    try expectEqualStrings(
        \\timelines/intro.timeline.json: 5 s: 3 shots, 2 keys, 1 sound, 1 event, 1 fade
        \\heard:
        \\  0.02 s Film: event timeline_start
        \\  0.03 s Game: event tick
        \\  0.03 s Game: variable frames = 1
        \\  0.05 s Game: event tick
        \\  0.07 s Game: event tick
        \\  0.50 s Game: script error scripts/count.lua:4: update: scripts/count.lua:4: attempt to index a nil value (local 'gone')
        \\  1.02 s Film: sound assets/sfx/gate.wav
        \\  2.02 s Film: event gate_open 7
        \\  5.00 s Film: event timeline_end
        \\  Game: event tick: 30 times in all
        \\  Game: variable frames went on to 30
        \\over at 5.00 s; the picture went back to the player
    , answer.text);
}

test "a variable is told as it changes, a word as the word, and one that goes on changing by what it came to" {
    var stage = try Stage.build(opening, false);
    defer stage.deinit();
    const session = stage.session;
    const game = session.findEntityByName("Game").?;
    const table = session.world.getComponentMut(game, components.Variables).?;
    table.declare("door").?.kind = .text;
    table.declare("clock").?.kind = .number;
    table.declare("score").?.kind = .number;
    try session.project.writeFile("scripts/count.lua",
        \\function on_update(self, dt)
        \\  zigame.vars.add("clock", dt)
        \\  zigame.vars.add("frames", 1)
        \\  if zigame.vars.get("frames") % 60 == 0 then zigame.vars.add("score", 10) end
        \\end
        \\zigame.on("gate_open", function() zigame.vars.set("door", "open") end)
        \\
    );
    const answer = try strip(session, .{ .name = "intro", .pictures = false });
    defer answer.deinit();
    try expectEqualStrings(
        \\timelines/intro.timeline.json: 5 s: 3 shots, 2 keys, 1 sound, 1 event, 1 fade
        \\heard:
        \\  0.02 s Film: event timeline_start
        \\  0.03 s Game: variable clock = 0.017
        \\  0.03 s Game: variable frames = 1
        \\  1.02 s Film: sound assets/sfx/gate.wav
        \\  1.02 s Game: variable score = 10
        \\  2.02 s Game: variable score = 20
        \\  2.02 s Film: event gate_open 7
        \\  2.03 s Game: variable door = "open"
        \\  3.02 s Game: variable score = 30
        \\  5.00 s Film: event timeline_end
        \\  Game: variable clock went on to 5
        \\  Game: variable frames went on to 300
        \\  Game: variable score went on to 50
        \\over at 5.00 s; the picture went back to the player
    , answer.text);
}
