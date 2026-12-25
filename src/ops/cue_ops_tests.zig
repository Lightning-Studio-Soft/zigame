//! Playing a cue (`cue_ops.zig`): what is seen and heard starts where it
//! should, changes nothing a rule reads, and is gone when it is over or was
//! refused.
const std = @import("std");
const ops_mod = @import("ops.zig");
const cue_ops = @import("cue_ops.zig");
const action_ops = @import("action_ops.zig");
const audio = @import("../audio/audio.zig");
const components = @import("../components/mod.zig");
const core = @import("../core.zig");
const hierarchy = @import("../scene/hierarchy.zig");
const math = @import("../math/vec.zig");
const reactions = @import("../components/reactions.zig");
const state_snapshot = @import("../net/state_snapshot.zig");
const test_project = @import("../net/state_sync_test_project.zig");

const Entity = core.ecs.Entity;
const Session = ops_mod.Session;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

/// Sparks with everything in it that would change a game: a body, a wall, a
/// script, a rule, a camera. The light is its child.
pub const sparks =
    \\{ "zigame_scene": 1, "entities": [
    \\  { "id": 0, "name": "Sparks", "parent": null, "components": {
    \\      "Transform": { "scale": [0.5, 0.5, 0.5] },
    \\      "MeshRenderer": { "mesh": "sphere", "material": "gold" },
    \\      "ParticleEmitter": { "rate": 0, "burst": 12, "lifetime": 0.4, "spread_deg": 40, "seed": 7 },
    \\      "RigidBody": {}, "Collider": {}, "Camera": {}, "Weather": {"kind": "storm"}, "Clouds": {},
    \\      "Script": { "path": "scripts/count.lua" },
    \\      "Health": { "current": 1 },
    \\      "Replicated": {} } },
    \\  { "id": 1, "name": "Glow", "parent": 0, "components": {
    \\      "Transform": { "position": [0, 1, 0] }, "Light": { "intensity": 3 }, "Trigger": {} } } ] }
;

/// The project of `test_project` with one player and some cues, playing.
const Game = struct {
    made: test_project.Created,
    session: *Session,
    player: Entity,

    fn start() !Game {
        var made = try test_project.createWith(.{
            .players = 1,
            .crates = 1,
            .dropper = false,
            .files = &.{
                .{ "scripts/player.lua", script },
                .{ "scripts/count.lua", "function on_update() zigame.vars.add(\"ran\", 1) end" },
                .{ "prefabs/sparks.json", sparks },
                .{ "cues/hit.cue.json", "{ \"effect\": \"prefabs/sparks.json\", \"life\": 0.5, \"sound\": \"blip.wav\", \"pitch_spread\": 0.5 }" },
                .{ "cues/aura.cue.json", "{ \"effect\": \"prefabs/sparks.json\", \"life\": 5, \"follow\": true }" },
                .{ "cues/swing.cue.json", "{ \"animation\": \"Slash\", \"layer\": \"Arms\" }" },
                .{ "cues/broken.cue.json", "{ \"effekt\": \"prefabs/sparks.json\" }" },
            },
        });
        errdefer made.deinit();
        const clip = try std.fs.path.join(allocator, &.{ made.root, "blip.wav" });
        defer allocator.free(clip);
        try audio.wav.writeBlip(allocator, clip, .{ .sample_rate = 48_000, .channels = 1 }, 5, 440);
        const session = try Session.open(allocator, std.testing.io, made.root);
        errdefer session.deinit();
        try session.loadDefaultScene();
        try session.ops().setPlayState(.playing);
        try session.ops().step(1);
        return .{ .made = made, .session = session, .player = session.findEntityByName("One").? };
    }

    const script =
        \\function on_start(self)
        \\  zigame.net.on_action("refused", function(action) return false, "no" end)
        \\end
    ;

    fn deinit(self: *Game) void {
        self.session.deinit();
        self.made.deinit();
    }

    fn step(self: *Game, ticks: u32) !void {
        try self.session.ops().step(ticks);
    }

    /// One more file of the project, not read yet.
    fn write(self: *Game, path: []const u8, text: []const u8) !void {
        const absolute = try std.fs.path.join(allocator, &.{ self.made.root, path });
        defer allocator.free(absolute);
        try std.Io.Dir.cwd().createDirPath(std.testing.io, std.fs.path.dirname(absolute).?);
        try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = absolute, .data = text });
    }

    fn effects(self: *Game) []const Entity {
        return self.session.world.entitiesWith(cue_ops.Effect);
    }

    fn has(self: *Game, entity: Entity, name: []const u8) bool {
        return self.session.world.hasComponentByMeta(entity, self.session.registry.getMetaByName(name).?);
    }

    /// The root of the newest effect.
    fn newest(self: *Game) Entity {
        var root: Entity = 0;
        for (self.effects()) |entity| {
            if (self.session.world.hasComponent(entity, components.ParticleEmitter)) root = @max(root, entity);
        }
        return root;
    }

    fn play(self: *Game, request: cue_ops.Request) !void {
        switch (cue_ops.play(self.session, request)) {
            .number => {},
            .refused => |reason| {
                std.debug.print("refused: {s}\n", .{reason});
                return error.TestUnexpectedResult;
            },
        }
    }
};

test "a cue's effect is what is seen of its prefab, where it is told, and ends by itself" {
    var game = try Game.start();
    defer game.deinit();
    const world = &game.session.world;
    const before = world.entityCount();
    try game.play(.{ .name = "hit", .at = math.vec3(3, 2, -4), .normal = math.vec3(2, 0, 0), .scale = 2 });
    try expectEqual(before + 2, world.entityCount());
    const root = game.newest();
    // What would change the game is gone, what is seen stays.
    for ([_][]const u8{ "RigidBody", "Collider", "Camera", "Weather", "Clouds", "Script", "Health", "Replicated" }) |name| {
        try expect(!game.has(root, name));
    }
    try expect(game.has(root, "MeshRenderer") and game.has(root, "ParticleEmitter"));
    const glow = world.getChildren(root).?[0];
    try expect(game.has(glow, "Light") and !game.has(glow, "Trigger"));
    // At the place, twice as large as its prefab, its top along the normal:
    // the light, one up in the prefab, is one along x (half a metre, twice).
    const shape = hierarchy.worldTransform(world, root);
    try expect(math.length3(shape.position - math.vec3(3, 2, -4))[0] < 1e-5);
    try std.testing.expectApproxEqAbs(@as(f32, 1), shape.scale[0], 1e-5);
    try expect(math.length3(hierarchy.worldTransform(world, glow).position - math.vec3(4, 2, -4))[0] < 1e-5);

    try game.step(20);
    try expectEqual(before + 2, world.entityCount());
    try expectEqual(@as(?f64, null), components.variables_mod.getNumber(world, "ran"));
    try game.step(20);
    try expectEqual(before, world.entityCount());
}

test "a cue about someone is played where they are, and rides along when it says so" {
    var game = try Game.start();
    defer game.deinit();
    const world = &game.session.world;
    world.getComponentMut(game.player, components.Transform).?.position = math.vec3(7, 1, 2);
    try game.play(.{ .name = "hit", .entity = game.player });
    const hit = game.newest();
    try expect(math.length3(hierarchy.worldTransform(world, hit).position - math.vec3(7, 1, 2))[0] < 1e-5);
    try expectEqual(@as(?Entity, null), world.getParent(hit));

    // Half a metre over their head, and still there after they moved.
    try game.play(.{ .name = "aura", .entity = game.player, .at = math.vec3(7, 1.5, 2) });
    const aura = game.newest();
    try expectEqual(@as(?Entity, game.player), world.getParent(aura));
    world.getComponentMut(game.player, components.Transform).?.position = math.vec3(-3, 4, 0);
    try expect(math.length3(hierarchy.worldTransform(world, aura).position - math.vec3(-3, 4.5, 0))[0] < 1e-4);
    try expect(math.length3(hierarchy.worldTransform(world, hit).position - math.vec3(7, 1, 2))[0] < 1e-5);
}

test "an effect that rides on a thing stays where it was when that goes" {
    var game = try Game.start();
    defer game.deinit();
    const world = &game.session.world;
    const crate = try world.createNamedEntity("Crate");
    try world.setComponent(crate, components.Transform, .{ .position = math.vec3(4, 1, 2) });
    try game.play(.{ .name = "aura", .entity = crate, .at = math.vec3(4, 1.5, 2) });
    const aura = game.newest();
    world.getComponentMut(crate, components.Transform).?.position = math.vec3(8, 1, 2);
    try game.step(1);
    world.destroyEntity(crate);
    for (0..2) |_| {
        try game.step(1);
        const at = hierarchy.worldTransform(world, aura).position;
        try std.testing.expectApproxEqAbs(@as(f32, 8), at[0], 1e-4);
        try std.testing.expectApproxEqAbs(@as(f32, 1.5), at[1], 1e-4);
    }
}

test "an effect whose thing goes stays where it was, though the origin moved since: with the player, or to where a save was made" {
    var game = try Game.start();
    defer game.deinit();
    const world = &game.session.world;
    const ops = game.session.ops();
    const rock = try world.createNamedEntity("Rock");
    try world.setComponent(rock, components.Transform, .{ .position = math.vec3(10, 0, 0) });
    const traveller = try ops.spawn(.{ .name = "Traveller", .components_json = "{\"Transform\":{},\"Persist\":{\"key\":\"traveller\"}}" });
    const origin = try world.createNamedEntity("Origin");
    try world.setComponent(origin, components.FloatingOrigin, .{ .focus = traveller });
    for ([_]bool{ false, true }) |by_load| {
        const crate = try world.createNamedEntity("Crate");
        try world.setComponent(crate, components.Transform, .{ .position = math.vec3(13, 1, 2) });
        try game.play(.{ .name = "aura", .entity = crate, .at = math.vec3(13, 1.5, 2) });
        const aura = game.newest();
        try game.step(1);
        try expectEqual(@as(i32, 0), world.getComponent(origin, components.FloatingOrigin).?.origin_x);
        if (by_load) {
            try ops.loadGame("far");
        } else {
            world.getComponentMut(traveller, components.Transform).?.position[0] += 3000;
            try game.step(1);
            try ops.saveGame(.{ .slot = "far" });
        }
        try expectEqual(@as(i32, 6), world.getComponent(origin, components.FloatingOrigin).?.origin_x);
        world.destroyEntity(crate);
        try game.step(1);
        const from_rock = hierarchy.worldTransform(world, aura).position - world.getComponent(rock, components.Transform).?.position;
        try expect(math.length3(from_rock - math.vec3(3, 1.5, 2))[0] < 1e-3);
        // Home again, for the next way.
        world.getComponentMut(traveller, components.Transform).?.position[0] -= 3000;
        try game.step(1);
    }
}

test "a cue is heard where it was played when the origin moves, and when a rollback takes that back" {
    var game = try Game.start();
    defer game.deinit();
    const session = game.session;
    const ears = try session.ops().spawn(.{ .name = "Ears", .components_json = "{\"Transform\":{\"position\":[1023,0,0]},\"AudioListener\":{}}" });
    const origin = try session.world.createNamedEntity("Origin");
    try session.world.setComponent(origin, components.FloatingOrigin, .{ .focus = ears });
    try state_snapshot.begin(session);
    try game.play(.{ .name = "hit", .at = math.vec3(1024, 0, 0) });
    try game.step(1);
    const loud = loudness(session);
    try expect(loud > 0.05);
    const before = try state_snapshot.StateSnapshot.capture(allocator, session);
    defer before.destroy(session);

    // To its other side, as near, and the origin comes along.
    session.world.getComponentMut(ears, components.Transform).?.position[0] += 2;
    try game.step(1);
    try expectEqual(@as(i32, 2), session.world.getComponent(origin, components.FloatingOrigin).?.origin_x);
    try std.testing.expectApproxEqRel(loud, loudness(session), 0.2);

    try before.restore(session);
    try game.step(1);
    try expectEqual(@as(i32, 0), session.world.getComponent(origin, components.FloatingOrigin).?.origin_x);
    try std.testing.expectApproxEqRel(loud, loudness(session), 0.2);
}

/// How loud the mix is, once it has taken up what changed.
fn loudness(session: *Session) f64 {
    const engine = session.audio.?;
    const samples = 1600;
    var block: [samples]f32 = undefined;
    _ = engine.readFrames(&block);
    var sum: f64 = 0;
    for (block[0 .. engine.readFrames(&block) * engine.channels()]) |sample| sum += @as(f64, sample) * sample;
    return @sqrt(sum / samples);
}

test "two games throw a cue's dice alike, and two cues of one tick do not look the same" {
    var one = try Game.start();
    defer one.deinit();
    var other = try Game.start();
    defer other.deinit();
    var seeds: [2]u32 = undefined;
    for (0..4) |round| {
        for ([_]*Game{ &one, &other }) |game| {
            for (&seeds) |*seed| {
                try game.play(.{ .name = "hit", .entity = game.player });
                seed.* = game.session.world.getComponent(game.newest(), components.ParticleEmitter).?.seed;
            }
            try expect(seeds[0] != seeds[1]);
            try expect(game.session.cues.last(0).?.seed != game.session.cues.last(1).?.seed);
            try game.step(1);
        }
        try expectEqual(one.session.cues.last(0).?.seed, other.session.cues.last(0).?.seed);
        if (one.session.stateDigest() != other.session.stateDigest()) {
            std.debug.print("the two games differ after round {d}\n", .{round + 1});
            return error.TestUnexpectedResult;
        }
    }
}

test "a cue nobody can play is refused with the reason, and nothing starts" {
    var game = try Game.start();
    defer game.deinit();
    const session = game.session;
    const before = session.world.entityCount();
    const wrong = [_]struct { request: cue_ops.Request, says: []const u8 }{
        .{ .request = .{ .name = "nothing" }, .says = "no cue of that name" },
        .{ .request = .{ .name = "broken" }, .says = "no cue of that name" },
        .{ .request = .{ .name = "" }, .says = "1 to 95 bytes" },
        .{ .request = .{ .name = "hit", .entity = 9999 }, .says = "gone" },
        .{ .request = .{ .name = "hit", .at = math.vec3(std.math.nan(f32), 0, 0) }, .says = "finite" },
        .{ .request = .{ .name = "hit", .scale = 0 }, .says = "above 0" },
        .{ .request = .{ .name = "hit", .to = 200 }, .says = "no such player" },
    };
    for (wrong) |one| {
        const result = cue_ops.play(session, one.request);
        try expect(result == .refused);
        try expect(std.mem.indexOf(u8, result.refused, one.says) != null);
    }
    try expectEqual(before, session.world.entityCount());
    try expectEqual(@as(usize, 0), session.audio.?.oneShotCount());
    try expectEqual(@as(u64, wrong.len), session.cues.refused);
    // A sound or a prefab by its path is a cue of that alone.
    try game.play(.{ .name = "blip.wav", .entity = game.player });
    try expectEqual(@as(usize, 1), session.audio.?.oneShotCount());
    try game.play(.{ .name = "prefabs/sparks.json", .at = math.vec3(0, 1, 0) });
    try expectEqual(before + 2, session.world.entityCount());
}

test "a fight that never stops never has more than so many effects" {
    var game = try Game.start();
    defer game.deinit();
    const before = game.session.world.entityCount();
    for (0..cue_ops.max_effects) |_| try game.play(.{ .name = "aura", .at = math.vec3(0, 1, 0) });
    try expectEqual(cue_ops.max_effects, game.effects().len);
    // The newest is there, and the first to go were the oldest.
    try expect(game.session.world.isAlive(game.newest()));
    try expectEqual(before + game.effects().len, game.session.world.entityCount());
}

test "a clip plays once on the layer and the layer goes back" {
    var game = try Game.start();
    defer game.deinit();
    const world = &game.session.world;
    // The model is a child of the player, as in most games.
    const body = try world.createNamedEntity("Body");
    try world.setParent(body, game.player);
    try world.setComponent(body, components.Transform, .{});
    var renderer = components.MeshRenderer{};
    renderer.setMesh("assets/missing.glb");
    try world.setComponent(body, components.MeshRenderer, renderer);
    var layers = components.AnimationLayers{};
    layers.add("Arms", "Carry").?.time = 0.5;
    try world.setComponent(body, components.AnimationLayers, layers);
    try game.play(.{ .name = "swing", .entity = game.player });
    const layer = &world.getComponentMut(body, components.AnimationLayers).?.layers[0];
    try expectEqualStrings("Slash", layer.getClip());
    try expect(layer.once and !layer.loops());
    // There is no such model to play it on, so it is over at once.
    try game.step(1);
    try expectEqualStrings("Carry", layer.getClip());
    try expect(layer.loops() and layer.time == 0.5);
    try expectEqual(@as(usize, 0), layer.back_to_len);
}

fn cueRow(on: @import("../components/event_bus.zig").Kind, name: []const u8, about: []const u8) reactions.Row {
    var row = reactions.Row{ .on = on, .do = .cue };
    @memcpy(row.target[0..name.len], name);
    row.target_len = @intCast(name.len);
    @memcpy(row.value[0..about.len], about);
    row.value_len = @intCast(about.len);
    return row;
}

test "a reaction row plays a cue about its own entity, or about the other one" {
    var game = try Game.start();
    defer game.deinit();
    const session = game.session;
    const world = &session.world;
    const bell = try world.createNamedEntity("Bell");
    try world.setComponent(bell, components.Transform, .{ .position = math.vec3(5, 0, 5) });
    var trigger = components.Trigger{};
    trigger.reactions[0] = cueRow(.enter, "hit", "");
    trigger.reactions[1] = cueRow(.exit, "aura", "other");
    trigger.reactions[2] = cueRow(.enter, "nothing", "");
    trigger.reaction_count = 3;
    try world.setComponent(bell, components.Trigger, trigger);
    var ctx = @import("script_ops.zig").behaviourContext(session);
    reactions.runFor(&ctx, &.{ .kind = .enter, .source = bell, .other = game.player });
    try expectEqual(@as(?Entity, bell), session.cues.last(0).?.entity);
    try expectEqualStrings("hit", session.cues.last(0).?.name.slice());
    try expect(math.length3(hierarchy.worldTransform(world, game.newest()).position - math.vec3(5, 0, 5))[0] < 1e-5);
    reactions.runFor(&ctx, &.{ .kind = .exit, .source = bell, .other = game.player });
    try expectEqual(@as(?Entity, game.player), session.cues.last(0).?.entity);
    try expectEqual(@as(u64, 2), session.cues.played);
    // The name nothing answers to is refused, and the game goes on.
    try expectEqual(@as(u64, 1), session.cues.refused);
}

/// What would go to the other machines of a match.
const Told = struct {
    count: u32 = 0,

    fn sink(self: *Told) cue_ops.Sink {
        return .{ .ctx = self, .played = played, .maker = maker, .host_id = hostId, .take_back = takeBack };
    }

    fn played(ctx: *anyopaque, _: *Session, _: *const @import("../cues/cue_file.zig").Cue, _: *const cue_ops.Played) void {
        const self: *Told = @ptrCast(@alignCast(ctx));
        self.count += 1;
    }

    fn maker(_: *anyopaque, _: *Session, _: Entity) ?cue_ops.Part {
        return null;
    }

    fn hostId(_: *anyopaque, entity: Entity) Entity {
        return entity;
    }

    fn takeBack(_: *anyopaque, _: u64) void {}
};

test "a cue about nobody and at no place, a screen's button, is heard on this machine alone and seen nowhere" {
    var game = try Game.start();
    defer game.deinit();
    const session = game.session;
    var told = Told{};
    session.cues.sink = told.sink();
    defer session.cues.sink = null;
    // The rows of a screen's widget run in a world of their own.
    var ctx = @import("script_ops.zig").behaviourContext(session);
    ctx.game = &session.world;
    var button = components.Trigger{};
    button.reactions[0] = cueRow(.enter, "hit", "");
    button.reaction_count = 1;
    try session.world.setComponent(game.player, components.Trigger, button);
    reactions.runFor(&ctx, &.{ .kind = .enter, .source = game.player });
    try expectEqual(@as(u64, 1), session.cues.played);
    try expectEqual(@as(usize, 1), session.audio.?.oneShotCount());
    try expectEqual(@as(usize, 0), game.effects().len);
    try expectEqual(@as(u32, 0), told.count);
    try expect(std.mem.indexOf(u8, session.cues.trouble.slice(), "nowhere to be") != null);
    // About somebody it is told.
    try game.play(.{ .name = "hit", .entity = game.player });
    try expectEqual(@as(u32, 1), told.count);
}

test "a row's cue about the other one, who is gone, is not played in the middle of the world" {
    var game = try Game.start();
    defer game.deinit();
    const session = game.session;
    const vase = try session.world.createNamedEntity("Vase");
    session.world.destroyEntity(vase);
    var trigger = components.Trigger{};
    trigger.reactions[0] = cueRow(.enter, "hit", "other");
    trigger.reaction_count = 1;
    try session.world.setComponent(game.player, components.Trigger, trigger);
    var ctx = @import("script_ops.zig").behaviourContext(session);
    reactions.runFor(&ctx, &.{ .kind = .enter, .source = game.player, .other = vase });
    try expectEqual(@as(usize, 0), game.effects().len);
    try expectEqual(@as(usize, 0), session.audio.?.oneShotCount());
    try expectEqual(@as(u64, 0), session.cues.played);
    try expect(std.mem.indexOf(u8, session.cues.trouble.slice(), "gone") != null);
}

test "the play_cue tool says what was started and what could not be shown" {
    var game = try Game.start();
    defer game.deinit();
    const session = game.session;
    const ops = session.ops();
    const said = try ops.playCue(allocator, .{ .name = "hit", .entity = game.player, .seed = 5 });
    defer allocator.free(said);
    try expect(std.mem.startsWith(u8, said, "hit: prefabs/sparks.json (2 entities for 0.5 s), blip.wav on sfx, at "));
    try expect(std.mem.endsWith(u8, said, ", seed 5."));
    // No layer to swing on: it is told, not only logged.
    const swung = try ops.playCue(allocator, .{ .name = "swing", .entity = game.player });
    defer allocator.free(swung);
    try expect(std.mem.indexOf(u8, swung, "Not all of it: cue \"swing\": \"One\" has no animation layer \"Arms\"") != null);
    // What went wrong with one is not said of the next.
    const again = try ops.playCue(allocator, .{ .name = "hit", .at = .{ 1, 2, 3 } });
    defer allocator.free(again);
    try expect(std.mem.indexOf(u8, again, "Not all of it") == null and std.mem.indexOf(u8, again, "at 1.00 2.00 3.00") != null);

    try std.testing.expectError(error.InvalidField, ops.playCue(allocator, .{ .name = "nothing" }));
    try std.testing.expectError(error.InvalidField, ops.playCue(allocator, .{ .name = "hit", .scale = 0 }));
    try std.testing.expectError(error.NotFound, ops.playCue(allocator, .{ .name = "hit", .entity = 60_000 }));
    // Nothing plays: there is no game to look at it in.
    try ops.setPlayState(.stopped);
    try std.testing.expectError(error.NotSupported, ops.playCue(allocator, .{ .name = "hit" }));
}

test "a refused action takes its cues with it: the effect, the sound, their count" {
    var game = try Game.start();
    defer game.deinit();
    const session = game.session;
    try game.play(.{ .name = "hit", .entity = game.player });
    const before = session.world.entityCount();
    const played = session.cues.played;
    var undo = @import("action_undo.zig").Undo.init(allocator);
    defer undo.deinit(session);
    undo.open(session);
    for (0..3) |_| try game.play(.{ .name = "hit", .entity = game.player });
    undo.shut(session);
    try expectEqual(before + 6, session.world.entityCount());
    try expectEqual(@as(usize, 4), session.audio.?.oneShotCount());
    undo.takeBackNow(session);
    try expectEqual(before, session.world.entityCount());
    try expectEqual(@as(usize, 1), session.audio.?.oneShotCount());
    try expectEqual(played, session.cues.played);
}

// ─── What an effect may be ──────────────────────────────────────────────────

/// A prefab of `entities` in all, each but the root with a body and a script
/// that counts, some of them two deep.
fn writeBig(game: *Game, entities: usize) !void {
    var text: std.Io.Writer.Allocating = .init(allocator);
    defer text.deinit();
    try text.writer.writeAll("{ \"zigame_scene\": 1, \"entities\": [ { \"id\": 0, \"name\": \"Big\", \"parent\": null, \"components\": { \"Transform\": {} } }");
    for (1..entities) |index| {
        try text.writer.print(", {{ \"id\": {d}, \"name\": \"Part{d}\", \"parent\": {d}, \"components\": {{ \"Transform\": {{ \"position\": [{d}, 50, 0] }}, \"MeshRenderer\": {{ \"mesh\": \"cube\" }}, \"RigidBody\": {{}}, \"Collider\": {{}}, \"Script\": {{ \"path\": \"scripts/count.lua\" }} }} }}", .{ index, index, if (index <= 10) 0 else (index - 11) % 10 + 1, index * 3 });
    }
    try text.writer.writeAll(" ] }");
    try game.write("prefabs/big.json", text.written());
}

test "an effect of 64 entities plays and goes again whole; one of 65 is refused with the reason, and leaves nothing" {
    for ([_]usize{ 64, 65 }) |entities| {
        var game = try Game.start();
        defer game.deinit();
        try writeBig(&game, entities);
        const world = &game.session.world;
        const before = world.entityCount();
        const request = cue_ops.Request{ .name = "prefabs/big.json", .at = math.vec3(0, 1, 0) };
        if (entities <= cue_ops.max_parts) {
            try game.play(request);
            try expectEqual(before + entities, world.entityCount());
        } else {
            const answer = cue_ops.play(game.session, request);
            try expect(std.mem.indexOf(u8, answer.refused, "more than 64 entities") != null);
            // Nor does it when another machine says so.
            const name = cue_ops.Name.of(request.name);
            cue_ops.playSent(game.session, &.{ .name = name, .placed = true, .at = request.at.? });
            try expect(std.mem.indexOf(u8, game.session.cues.trouble.slice(), "has 65 entities") != null);
            try expectEqual(before, world.entityCount());
        }
        try game.step(150);
        try expectEqual(before, world.entityCount());
    }
}

test "a part of an effect that goes sooner than the cue says still does" {
    var game = try Game.start();
    defer game.deinit();
    try game.write("prefabs/flash.json",
        \\{ "zigame_scene": 1, "entities": [
        \\  { "id": 0, "name": "Smoke", "parent": null, "components": { "Transform": {}, "MeshRenderer": { "mesh": "sphere" }, "Lifetime": { "seconds": 60 } } },
        \\  { "id": 1, "name": "Flash", "parent": 0, "components": { "Transform": {}, "Light": {}, "Lifetime": { "seconds": 0.1 } } } ] }
    );
    const world = &game.session.world;
    const before = world.entityCount();
    // Two seconds, as any cue of a prefab alone.
    try game.play(.{ .name = "prefabs/flash.json", .at = math.vec3(0, 1, 0) });
    try expectEqual(before + 2, world.entityCount());
    try game.step(30);
    try expectEqual(before + 1, world.entityCount());
    try game.step(100);
    try expectEqual(before, world.entityCount());
}

test "what an effect keeps goes on moving and starts nothing: no row of its parts runs" {
    var game = try Game.start();
    defer game.deinit();
    try game.write("prefabs/rows.json",
        \\{ "zigame_scene": 1, "entities": [
        \\  { "id": 0, "name": "Rows", "parent": null, "components": { "Transform": {}, "MeshRenderer": { "mesh": "sphere" },
        \\    "Mover": { "mode": "waypoints", "speed": 30, "points": [ { "position": [0, 1, 0] }, { "position": [0, 2, 0] } ],
        \\      "reactions": [ { "on": "arrived", "do": "add_to_variable", "target": "coins", "value": "1" }, { "on": "arrived", "do": "cue", "target": "prefabs/rows.json" } ] } } } ] }
    );
    const world = &game.session.world;
    const table = try world.createNamedEntity("Game");
    var numbers = components.Variables{};
    numbers.vars[0].setName("coins");
    numbers.var_count = 1;
    try world.setComponent(table, components.Variables, numbers);
    const played = game.session.cues.played;
    try game.play(.{ .name = "prefabs/rows.json", .at = math.vec3(0, 1, 0) });
    const effect = game.effects()[0];
    var highest: f32 = 0;
    for (0..60) |_| {
        try game.step(1);
        highest = @max(highest, world.getComponent(effect, components.Transform).?.position[1]);
    }
    try expect(highest > 1.5);
    try expectEqual(@as(?f64, 0), components.variables_mod.getNumber(world, "coins"));
    try expectEqual(played + 1, game.session.cues.played);
}

test "at most 256 entities of effects are alive, whatever each is made of" {
    var game = try Game.start();
    defer game.deinit();
    try writeBig(&game, 41);
    try game.write("cues/big.cue.json", "{ \"effect\": \"prefabs/big.json\", \"life\": 5 }");
    try game.write("cues/small.cue.json", "{ \"effect\": \"prefabs/small.json\", \"life\": 5 }");
    try game.write("prefabs/small.json", "{ \"zigame_scene\": 1, \"entities\": [ { \"id\": 0, \"name\": \"Small\", \"parent\": null, \"components\": { \"Transform\": {} } } ] }");
    for ([_][]const u8{ "small", "big", "small", "aura" }) |name| {
        for (0..300) |index| {
            try game.play(.{ .name = name, .at = math.vec3(0, 1, 0) });
            try expect(game.effects().len <= cue_ops.max_effects);
            if (index == 299) try expect(game.effects().len > cue_ops.max_effects - 41);
        }
    }
}

test "a script that answers a cue with a cue plays one a tick" {
    var game = try Game.start();
    defer game.deinit();
    try game.write("scripts/echo.lua", "function on_start(self) zigame.on(\"cue\", function(cue) zigame.cue(\"hit\", { at = cue.at }) end) end");
    const world = &game.session.world;
    const echo = try world.createNamedEntity("Echo");
    try world.setComponent(echo, components.Transform, .{});
    var script = components.ScriptComponent{};
    script.setPath("scripts/echo.lua");
    try world.setComponent(echo, components.ScriptComponent, script);
    try game.step(2);
    const played = game.session.cues.played;
    try game.play(.{ .name = "hit", .at = math.vec3(0, 1, 0) });
    try game.step(20);
    try expect(game.session.cues.played > played + 10);
    try expect(game.session.cues.played <= played + 21);
}

test "a cue that a script listens for is one row of the log still, with its name" {
    var game = try Game.start();
    defer game.deinit();
    try game.write("scripts/ears.lua", "function on_start(self) zigame.on(\"cue\", function() end) end");
    const world = &game.session.world;
    const ears = try world.createNamedEntity("Ears");
    var script = components.ScriptComponent{};
    script.setPath("scripts/ears.lua");
    try world.setComponent(ears, components.ScriptComponent, script);
    try game.step(2);
    try expect(game.session.scripts.?.hasListener("cue"));
    try game.play(.{ .name = "hit", .at = math.vec3(0, 1, 0) });
    try game.step(2);
    const rows = try game.session.ops().events(allocator, .{ .kind = "script_event" });
    defer Session.freeEventRecords(allocator, rows);
    var cues: usize = 0;
    for (rows) |row| {
        if (std.mem.indexOf(u8, row.detail_json, "\"event\":\"cue\"") == null) continue;
        cues += 1;
        try expectEqualStrings("{\"event\":\"cue\",\"cue\":\"hit\"}", row.detail_json);
    }
    try expectEqual(@as(usize, 1), cues);
}

test "an effect that lives in a package plays" {
    var game = try Game.start();
    defer game.deinit();
    try game.write("packages/fx/prefabs/burst.json", "{ \"zigame_scene\": 1, \"entities\": [ { \"id\": 0, \"name\": \"Burst\", \"components\": { \"Transform\": {}, \"MeshRenderer\": { \"mesh\": \"sphere\" } } } ] }");
    try game.write("cues/packed.cue.json", "{ \"effect\": \"packages/fx/prefabs/burst.json\", \"life\": 1 }");
    const before = game.session.world.entityCount();
    try game.play(.{ .name = "packed", .at = math.vec3(0, 1, 0) });
    try expectEqual(before + 1, game.session.world.entityCount());
}

// ─── An effect by its name ──────────────────────────────────────────────────

/// The newest entity that plays an effect.
fn playingOne(game: *Game) !Entity {
    var newest: ?Entity = null;
    for (game.effects()) |entity| {
        if (game.session.world.hasComponent(entity, components.Effect)) newest = @max(newest orelse 0, entity);
    }
    return newest orelse error.NothingPlays;
}

test "a cue may name an effect: it plays where the cue is, as large as it says, with the cue's dice, and to its end" {
    var game = try Game.start();
    defer game.deinit();
    const session = game.session;
    const world = &session.world;
    try game.write("effects/puff.effect.json", "{\"length\": 0.25, \"emitters\": [{\"name\": \"bits\", \"burst\": 6, \"life\": 0.25}]}");
    // Shorter than the effect: what is told to go only then would stop halfway.
    try game.write("cues/blast.cue.json", "{ \"effect\": \"puff\", \"life\": 0.1 }");
    try game.write("cues/burn.cue.json", "{ \"effect\": \"fire\", \"life\": 0.5, \"follow\": true }");
    const before = world.entityCount();

    try game.play(.{ .name = "blast", .at = math.vec3(3, 1, -2), .scale = 2, .seed = 7 });
    try expectEqual(before + 1, world.entityCount());
    const blast = try playingOne(&game);
    try expectEqualStrings("cue blast", world.getName(blast).?);
    const first_seed = world.getComponent(blast, components.Effect).?.seed;
    try expect(first_seed > 0);
    try game.step(2);
    const instance = session.effects.findOwned(blast) orelse return error.NothingPlays;
    try expectEqualStrings("puff", instance.variant.name());
    try expectEqual(@as(f32, 2), instance.size);
    try expectEqual([3]f32{ 3, 1, -2 }, instance.place.position);
    // A quarter of a second in, half of what it lasts: it is there, whole.
    try game.step(13);
    try expect(session.effects.findOwned(blast) != null);
    try game.step(20);
    try expectEqual(@as(u32, 0), session.effects.count());
    try game.step(40);
    try expectEqual(before, world.entityCount());

    // The same dice look the same, and others do not.
    try game.play(.{ .name = "blast", .at = math.vec3(0, 1, 0), .seed = 7 });
    try expectEqual(first_seed, world.getComponent(try playingOne(&game), components.Effect).?.seed);
    try game.play(.{ .name = "blast", .at = math.vec3(0, 1, 0), .seed = 8 });
    try expect(world.getComponent(try playingOne(&game), components.Effect).?.seed != first_seed);
    try game.step(80);

    // One that has no end burns as long as the cue says, and rides along.
    try game.play(.{ .name = "burn", .entity = game.player });
    const burn = try playingOne(&game);
    try expectEqual(@as(?Entity, game.player), world.getParent(burn));
    try game.step(20);
    try expect(session.effects.findOwned(burn) != null);
    try game.step(20);
    try expect(session.effects.findOwned(burn) == null);
    try expectEqual(before, world.entityCount());

    // An effect file by its path is a cue of that alone.
    try game.play(.{ .name = "effects/puff.effect.json", .at = math.vec3(0, 1, 0) });
    try expectEqual(before + 1, world.entityCount());
}

test "a cue whose effect is not there makes nothing, and plays the rest" {
    var game = try Game.start();
    defer game.deinit();
    try game.write("cues/typo.cue.json", "{ \"effect\": \"expolsion\", \"sound\": \"blip.wav\" }");
    const before = game.session.world.entityCount();
    try game.play(.{ .name = "typo", .at = math.vec3(0, 1, 0) });
    try expectEqual(before, game.session.world.entityCount());
    try expectEqual(@as(usize, 1), game.session.audio.?.oneShotCount());
}

test "two games see the same effect in a cue's prefab, as large as the cue says" {
    var seeds: [2]i32 = undefined;
    for (&seeds, 0..) |*seed, number| {
        var game = try Game.start();
        defer game.deinit();
        const world = &game.session.world;
        // The one has made more things than the other: no id is the same.
        for (0..number * 3) |_| _ = try world.createEntity();
        try game.write("prefabs/burst.json", "{ \"zigame_scene\": 1, \"entities\": [ { \"id\": 0, \"name\": \"Burst\", \"components\": { \"Transform\": {}, \"Effect\": { \"effect\": \"explosion\", \"offset\": [0, 1, 0] } } } ] }");
        try game.write("cues/burst.cue.json", "{ \"effect\": \"prefabs/burst.json\" }");
        try game.play(.{ .name = "burst", .at = math.vec3(0, 1, 0), .scale = 3, .seed = 21 });
        const effect = world.getComponent(try playingOne(&game), components.Effect).?;
        try expectEqual(@as(f32, 3), effect.size);
        try expectEqual(@as(f32, 3), effect.offset[1]);
        seed.* = effect.seed;
    }
    try expect(seeds[0] > 0);
    try expectEqual(seeds[0], seeds[1]);
}
