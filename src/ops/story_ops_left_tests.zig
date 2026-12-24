//! **What a film has up, it gives back, however it goes**: its entity destroyed,
//! its `Timeline` taken off, its level swapped for the next one, its file broken
//! for a moment; and whom a save made after it puts where.
const std = @import("std");
const components = @import("../components/mod.zig");
const engine_screens = @import("engine_screens.zig");
const math = @import("../math/vec.zig");
const ops_mod = @import("ops.zig");
const skip_tests = @import("story_ops_skip_tests.zig");
const stage_mod = @import("story_ops_tests.zig");
const world_mod = @import("../ecs/world.zig");

const Session = ops_mod.Session;
const Stage = stage_mod.Stage;
const Timeline = components.Timeline;
const Transform = components.Transform;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

const path = "timelines/intro.timeline.json";

/// Everything a film can have up at once.
const all_of_it =
    \\{ "length": 10, "shots": [ { "at": 0, "position": [0, 2, 9], "look_at": "Gate" } ],
    \\  "screens": [ { "at": 0.2, "for": 9, "screen": "card" } ],
    \\  "effects": [ { "at": 0.2, "for": 9, "entity": "Crate" } ],
    \\  "music": [ { "at": 0.2, "music": "assets/sfx/gate.wav" } ],
    \\  "sounds": [ { "at": 0.5, "sound": "assets/sfx/gate.wav" } ] }
;

/// A stage with that film, a card to show, an emitter that is off and the game's
/// own music.
const Full = struct {
    stage: Stage,
    radio: world_mod.Entity,
    player: world_mod.Entity,

    fn init() !Full {
        var stage = try Stage.build(all_of_it, false);
        errdefer stage.deinit();
        const world = &stage.session.world;
        const player = components.camera_mod.activeEntity(world).?;
        _ = try skip_tests.giveScreens(stage.session, &.{"card"}, false);
        try world.setComponent(stage.crate, components.ParticleEmitter, .{ .playing = false });
        const radio = try world.createNamedEntity("Radio");
        var music: components.Music = .{};
        music.setTrack("assets/sfx/gate.wav");
        try world.setComponent(radio, components.Music, music);
        return .{ .stage = stage, .radio = radio, .player = player };
    }

    fn deinit(self: *Full) void {
        self.stage.deinit();
    }

    /// What is up now, in words.
    fn up(self: *Full, buffer: []u8) ![]const u8 {
        const session = self.stage.session;
        const world = &session.world;
        var writer: std.Io.Writer = .fixed(buffer);
        if (session.screens.isShown("card")) try writer.writeAll("card ");
        if (world.getComponent(self.stage.crate, components.ParticleEmitter).?.playing) try writer.writeAll("effect ");
        if (components.camera_mod.activeEntity(world) != self.player) try writer.writeAll("picture ");
        if (world.getComponent(self.radio, components.Music).?.activeVolume() < 0.5) try writer.writeAll("music ");
        return writer.buffered();
    }

    fn expectUp(self: *Full, wanted: []const u8) !void {
        var buffer: [128]u8 = undefined;
        try expectEqualStrings(wanted, try self.up(&buffer));
    }
};

test "a film whose entity is destroyed, or whose Timeline is taken off, gives back all it has up" {
    for ([_]bool{ true, false }) |destroyed| {
        var full = try Full.init();
        defer full.deinit();
        const world = &full.stage.session.world;
        try full.stage.play();
        try full.stage.step(150);
        try full.expectUp("card effect picture music ");
        if (destroyed) world.destroyEntity(full.stage.film) else world.removeComponent(full.stage.film, Timeline);
        try full.stage.step(120);
        try full.expectUp("");
        if (!destroyed) try expect(!world.getComponent(full.stage.film, components.Music).?.playing);
    }
}

test "a level that is swapped for the next one in the middle of its film leaves nothing of the film up" {
    var stage = try Stage.build(
        \\{ "length": 10, "shots": [ { "at": 0, "position": [0, 2, 9], "look_at": "Gate" } ],
        \\  "screens": [ { "at": 0.2, "for": 9, "screen": "card" } ],
        \\  "sounds": [ { "at": 0.5, "sound": "assets/sfx/gate.wav" } ], "events": [ { "at": 2, "event": "leave" } ] }
    , false);
    defer stage.deinit();
    const session = stage.session;
    const world = &session.world;
    // The first level is all of the stage but its camera, the second one has no film.
    try skip_tests.giveScript(session, "scripts/leave.lua",
        \\function on_start(self)
        \\  zigame.on("leave", function() zigame.scene.load("scenes/level2.json", "swap") end)
        \\end
        \\
    );
    stage.timeline().state = .playing;
    world.destroyEntity(components.camera_mod.activeEntity(world).?);
    try session.ops().saveScene("scenes/level1.json");
    world.destroyEntity(stage.film);
    world.destroyEntity(engine_screens.find(world, "Script").?);
    try session.ops().saveScene("scenes/level2.json");
    // The scene that stays under both has the camera and the screens, and loads the first.
    try session.loadDefaultScene();
    _ = try skip_tests.giveScreens(session, &.{"card"}, false);
    try skip_tests.giveScript(session, "scripts/start.lua",
        \\function on_start(self)
        \\  zigame.scene.load("scenes/level1.json", "additive")
        \\end
        \\
    );
    try session.ops().saveScene("scenes/start.json");
    try session.ops().loadScene("scenes/start.json");
    const player = components.camera_mod.activeEntity(world).?;
    try stage.play();
    try stage.step(90);
    try expect(engine_screens.find(world, "Film") != null and session.screens.isShown("card"));
    try expect(components.camera_mod.activeEntity(world).? != player);
    try stage.step(90);
    try expect(engine_screens.find(world, "Film") == null and engine_screens.find(world, "Gate") != null);
    try expect(!session.screens.isShown("card"));
    try expectEqual(player, components.camera_mod.activeEntity(world).?);
}

test "a film whose file is broken for a moment while it plays goes on, and has the new one when it reads again" {
    var full = try Full.init();
    defer full.deinit();
    try full.stage.play();
    try full.stage.step(150);
    try full.stage.save(path, "{ \"length\": 10, \"shots\": [ { \"at\": 0, ");
    try full.stage.step(30);
    try expectEqual(components.timeline_mod.State.playing, full.stage.timeline().state);
    try full.expectUp("card effect picture music ");
    try full.stage.save(path,
        \\{ "length": 10, "keys": [ { "at": 0, "entity": "Gate", "field": "Transform.position", "value": [2, 1, 0] } ] }
    );
    try full.stage.step(120);
    try expectEqual(components.timeline_mod.State.playing, full.stage.timeline().state);
    try expectEqual(@as(f32, 2), full.stage.placeOf(full.stage.gate)[0]);
    try full.expectUp("");
    // Broken when it is to begin again, there is no film.
    try full.stage.save(path, "{ \"length\": ");
    try full.stage.session.ops().setPlayState(.stopped);
    try full.stage.play();
    try full.stage.step(5);
    try expect(full.stage.session.stories.runner.cache.get(path) == null);
}

test "a game saved after a film has whoever the save holds where they were saved, and the rest where the film left it" {
    var stage = try Stage.build(
        \\{ "length": 2, "keys": [
        \\  { "at": 0, "entity": "Gate", "field": "Transform.position", "value": [0, 1, 0] },
        \\  { "at": 1, "entity": "Gate", "field": "Transform.position", "value": [0, 4, 0] },
        \\  { "at": 0, "entity": "Crate", "field": "Transform.position", "value": [5, 1, 0] },
        \\  { "at": 1, "entity": "Crate", "field": "Transform.position", "value": [5, 3, 0] } ] }
    , false);
    defer stage.deinit();
    const session = stage.session;
    try session.world.setComponent(stage.film, components.Persist, .{});
    try session.world.setComponent(stage.gate, components.Persist, .{});
    try session.ops().saveScene("scenes/main.json");
    try stage.play();
    try stage.step(150);
    try expectEqual(components.timeline_mod.State.done, stage.timeline().state);
    // The player shuts the gate again, long after the film.
    session.world.getComponentMut(stage.gate, Transform).?.position = math.vec3(7, 1, 0);
    try stage.step(30);
    try session.ops().saveGame(.{ .slot = "after" });
    // The game is quit, opened again and the save loaded.
    const again = try Session.open(allocator, std.testing.io, stage.root);
    defer again.deinit();
    try again.loadDefaultScene();
    try again.ops().setPlayState(.playing);
    try again.ops().step(1);
    try again.ops().loadGame("after");
    for (0..3) |_| {
        try again.ops().step(2);
        try expectEqual(@as(f32, 7), placeIn(again, "Gate")[0]);
        try expectEqual(@as(f32, 3), placeIn(again, "Crate")[1]);
    }
}

test "somebody a film brought who stays is there once after a load, where the save has them, and not at all when they were gone by then" {
    var stage = try Stage.build(
        \\{ "length": 2, "actors": [ { "at": 0.5, "name": "Boss", "prefab": "prefabs/boss.json", "position": [2, 0, 0], "keep": true } ] }
    , false);
    defer stage.deinit();
    const session = stage.session;
    try session.project.writeFile("prefabs/boss.json",
        \\{ "zigame_scene": 1, "entities": [ { "id": 0, "name": "Boss", "parent": null, "components": { "Transform": {}, "Persist": {} } } ] }
    );
    try session.world.setComponent(stage.film, components.Persist, .{});
    try session.ops().saveScene("scenes/main.json");
    try stage.play();
    try stage.step(60);
    // While it plays, too: the one the save puts back is the film's, and no second one comes.
    try session.ops().saveGame(.{ .slot = "during" });
    try stage.step(90);
    try expectEqual(components.timeline_mod.State.done, stage.timeline().state);
    const boss = engine_screens.find(&session.world, "Boss").?;
    session.world.getComponentMut(boss, Transform).?.position = math.vec3(9, 0, 0);
    try session.ops().saveGame(.{ .slot = "after" });
    session.world.destroyEntity(boss);
    try stage.step(2);
    try session.ops().saveGame(.{ .slot = "gone" });
    for ([_][]const u8{ "during", "after", "gone" }, [_]?f32{ 2, 9, null }) |slot, place| {
        const again = try Session.open(allocator, std.testing.io, stage.root);
        defer again.deinit();
        try again.loadDefaultScene();
        try again.ops().setPlayState(.playing);
        try again.ops().step(1);
        try again.ops().loadGame(slot);
        try again.ops().step(120);
        var bosses: usize = 0;
        for (again.world.entitiesWith(components.Persist)) |entity| {
            if (std.mem.eql(u8, again.world.getName(entity) orelse "", "Boss")) bosses += 1;
        }
        try expectEqual(@as(usize, if (place == null) 0 else 1), bosses);
        if (place) |x| try expectEqual(x, placeIn(again, "Boss")[0]);
    }
}

fn placeIn(session: *Session, name: []const u8) [3]f32 {
    const at = session.world.getComponent(engine_screens.find(&session.world, name).?, Transform).?.position;
    return .{ at[0], at[1], at[2] };
}
