//! Effects in a session: every way one is played by name, what the event trace
//! and the mixer hear of it, files that change while it plays, and a game that
//! has none.
const std = @import("std");
const ops_mod = @import("ops.zig");
const effect_ops = @import("effect_ops.zig");
const components = @import("../components/mod.zig");
const effects = @import("../effects/effects.zig");
const events = @import("../harness/events.zig");
const puppet = @import("../animation/puppet_fixture.zig");
const log = @import("../util/log.zig");
const behaviour = @import("../project/behaviour.zig");
const StateSnapshot = @import("../net/state_snapshot.zig").StateSnapshot;

const Session = ops_mod.Session;
const Entity = @import("../ecs/sparse_set.zig").Entity;
const testing = std.testing;
const allocator = testing.allocator;

const spark_file =
    \\{"about": "A spark.", "length": 0.5,
    \\ "settings": [{"name": "strength", "number": 1, "drives": ["bits.burst"]}, {"name": "color", "color": "#ffaa00", "drives": ["bits.color"]}],
    \\ "emitters": [{"name": "bits", "burst": 10, "life": 0.4, "color": "#ffaa00"}],
    \\ "sounds": [{"name": "crack", "clip": "made:hit"}]}
;
const glow_file =
    \\{"length": 1, "loop": true, "emitters": [{"name": "motes", "rate": 10, "life": 1}]}
;

const Sandbox = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    session: *Session,

    fn init() !Sandbox {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(std.testing.io, &buffer);
        const root = try std.fs.path.join(allocator, &.{ buffer[0..length], "proj" });
        errdefer allocator.free(root);
        var project = try ops_mod.Project.createWithOptions(allocator, root, "empty", "effects_test", .{ .git = false });
        defer project.deinit();
        try project.writeFile("effects/spark.effect.json", spark_file);
        try project.writeFile("effects/glow.effect.json", glow_file);
        const session = try Session.open(allocator, std.testing.io, root);
        errdefer session.deinit();
        try session.loadDefaultScene();
        return .{ .tmp = tmp, .root = root, .session = session };
    }

    fn deinit(self: *Sandbox) void {
        self.session.deinit();
        allocator.free(self.root);
        self.tmp.cleanup();
    }

    fn spawn(self: *Sandbox, name: []const u8, json: []const u8) !u32 {
        return self.session.ops().spawn(.{ .name = name, .components_json = json });
    }

    /// How many effects called `name` play or fade out.
    fn playing(self: *Sandbox, name: []const u8) usize {
        var total: usize = 0;
        for (self.session.effects.instances.items) |instance| {
            total += @intFromBool(!instance.over and std.mem.eql(u8, instance.variant.name(), name));
        }
        return total;
    }

    fn noted(self: *Sandbox, kind: events.Kind, out: []events.Record) []events.Record {
        return self.session.event_log.collect(.{ .kind = kind }, out);
    }
};

test "effects: a script plays one by name, changes it and stops it" {
    var box = try Sandbox.init();
    defer box.deinit();
    try box.session.project.writeFile("scripts/magic.lua",
        \\function on_start(self)
        \\  self.state.hand = zigame.effects.play("glow", self)
        \\  self.state.hit = zigame.effects.play("spark", { at = {3, 1, 0}, normal = {1, 0, 0}, size = 2, strength = 3, color = "#0000ff" })
        \\  zigame.vars.set("count", zigame.effects.count())
        \\end
        \\function on_update(self, dt)
        \\  zigame.vars.set("hit", zigame.effects.playing(self.state.hit))
        \\  zigame.vars.set("hand", zigame.effects.playing(self.state.hand))
        \\  if self.state.gone then return end
        \\  self.state.frames = (self.state.frames or 0) + 1
        \\  if self.state.frames == 4 then
        \\    zigame.effects.stop(self.state.hand)
        \\    self.state.gone = true
        \\  end
        \\end
    );
    const ops = box.session.ops();
    _ = try box.spawn("Vars", "{\"Variables\":{\"vars\":[{\"name\":\"count\",\"number\":0},{\"name\":\"hit\",\"kind\":\"flag\"},{\"name\":\"hand\",\"kind\":\"flag\"}]}}");
    const mage = try box.spawn("Mage", "{\"Transform\":{\"position\":[0,2,0]},\"Script\":{\"path\":\"scripts/magic.lua\"}}");
    try ops.setPlayState(.playing);
    try ops.step(2);
    try testing.expectEqual(@as(usize, 0), box.session.scriptErrors().len);
    const vars = components.variables_mod.tableConst(&box.session.world).?;
    try testing.expectEqual(@as(f64, 2), vars.get("count").?.number);
    try testing.expect(vars.get("hit").?.flag);
    const glow = box.session.effects.instances.items[0];
    try testing.expectEqual(mage, glow.entity.?);
    try testing.expectEqual(@as(f32, 2), glow.place.position[1]);
    const spark = box.session.effects.instances.items[1];
    try testing.expectEqual(@as(f32, 3), spark.place.position[0]);
    try testing.expectEqual(@as(f32, 2), spark.size);
    // Its up is the surface's way out, its burst three times the file's.
    const up = effects.sim.rotate(spark.place.turned, .{ 0, 1, 0, 0 });
    try testing.expectApproxEqAbs(@as(f32, 1), up[0], 1e-5);
    try testing.expectEqual(@as(f32, 30), spark.definition().emitters[0].burst.low);
    try testing.expectApproxEqAbs(@as(f32, 1), spark.definition().emitters[0].color.sample(0)[2], 1e-3);

    try ops.step(4);
    try testing.expect(!vars.get("hand").?.flag);
    // The spark ends by itself, and is told so.
    try ops.step(60);
    try testing.expect(!vars.get("hit").?.flag);
    try testing.expectEqual(@as(usize, 0), box.playing("spark"));
    // Stop: nothing is left of the run.
    try ops.setPlayState(.stopped);
    try testing.expectEqual(@as(u32, 0), box.session.effects.count());
}

test "effects: a reaction row plays one, or its own entity's again" {
    var box = try Sandbox.init();
    defer box.deinit();
    const ops = box.session.ops();
    _ = try box.spawn("Clock",
        \\{"Transform":{"position":[1,0,0]},"Timer":{"duration":0.1,"reactions":[{"on":"timer","do":"play_effect","target":"spark","value":"size=2 strength=2"},{"on":"timer","do":"play_effect"}]},"Effect":{"effect":"spark","playing":false}}
    );
    try ops.setPlayState(.playing);
    try ops.step(3);
    try testing.expectEqual(@as(usize, 0), box.playing("spark"));
    try ops.step(8);
    try testing.expectEqual(@as(usize, 2), box.playing("spark"));
    var sizes: [2]f32 = undefined;
    for (box.session.effects.instances.items, &sizes) |instance, *size| size.* = instance.size;
    std.mem.sort(f32, &sizes, {}, std.sort.asc(f32));
    try testing.expectEqualSlices(f32, &.{ 1, 2 }, &sizes);
}

test "effects: what a level may play is read as it starts: turned off, named in a row, or written in a script" {
    var box = try Sandbox.init();
    defer box.deinit();
    const ops = box.session.ops();
    _ = try box.spawn("Mine",
        \\{"Transform":{},"Timer":{"duration":30,"reactions":[{"on":"timer","do":"play_effect","target":"glow"}]},"Effect":{"effect":"spark","playing":false}}
    );
    try box.session.project.writeFile("scripts/hit.lua",
        \\function on_event(self, event)
        \\  zigame.effects.play("hit_" .. event.surface, self)
        \\end
    );
    _ = try box.spawn("Wall", "{\"Transform\":{},\"Script\":{\"path\":\"scripts/hit.lua\"}}");
    try ops.setPlayState(.playing);
    try ops.step(1);
    const library = &box.session.effects.library;
    for ([_][]const u8{ "spark", "glow", "hit_metal", "hit_wood" }) |name| {
        errdefer std.debug.print("{s} is not read\n", .{name});
        try testing.expect(library.entries.contains(name));
    }
    try testing.expect(!library.entries.contains("explosion"));
    try testing.expectEqual(@as(u32, 0), box.session.effects.count());
}

test "effects: what a level makes or cues later is read as it starts: a gun's shot, the cue of a row, a script's prefab" {
    var box = try Sandbox.init();
    defer box.deinit();
    const ops = box.session.ops();
    const project = &box.session.project;
    try project.writeFile("prefabs/shot.json", "{\"zigame_scene\": 1, \"entities\": [{\"id\": 0, \"name\": \"Shot\", \"components\": {\"Transform\": {}, \"Effect\": {\"effect\": \"fireball\"}}}]}");
    try project.writeFile("prefabs/chest.json", "{\"zigame_scene\": 1, \"entities\": [{\"id\": 0, \"name\": \"Chest\", \"components\": {\"Transform\": {}, \"Effect\": {\"effect\": \"pickup\"}}}]}");
    try project.writeFile("cues/slam.cue.json", "{\"effect\": \"nova\"}");
    try project.writeFile("scripts/finds.lua",
        \\function on_event(self, event)
        \\  zigame.world.spawn_prefab("prefabs/chest.json", { 0, 1, 0 })
        \\end
    );
    _ = try box.spawn("Gun", "{\"Transform\":{},\"Shooter\":{\"prefab_path\":\"prefabs/shot.json\"},\"Script\":{\"path\":\"scripts/finds.lua\"}}");
    _ = try box.spawn("Hammer", "{\"Transform\":{},\"Timer\":{\"duration\":30,\"reactions\":[{\"on\":\"timer\",\"do\":\"cue\",\"target\":\"slam\"}]}}");
    try ops.setPlayState(.playing);
    try ops.step(1);
    const library = &box.session.effects.library;
    for ([_][]const u8{ "fireball", "nova", "pickup" }) |name| {
        errdefer std.debug.print("{s} is not read\n", .{name});
        try testing.expect(library.entries.contains(name));
    }
    try testing.expect(!library.entries.contains("explosion"));
}

test "effects: a gun that fires ten bullets a frame reads no file for them, until one it knew is another" {
    var box = try Sandbox.init();
    defer box.deinit();
    const session = box.session;
    const ops = session.ops();
    const project = &session.project;
    const blast = "{\"zigame_scene\": 1, \"entities\": [{\"id\": 0, \"name\": \"Blast\", \"components\": {\"Transform\": {}}}]}";
    try project.writeFile("prefabs/blast.json", blast);
    try project.writeFile("prefabs/bullet.json",
        \\{"zigame_scene": 1, "entities": [{"id": 0, "name": "Bullet", "components": {"Transform": {}, "Lifetime": {"seconds": 0.1}, "Script": {"path": "scripts/bullet.lua"}}}]}
    );
    try project.writeFile("scripts/bullet.lua",
        \\local blast = "prefabs/blast.json"
        \\function on_trigger_enter(self, other)
        \\  zigame.world.spawn_prefab(blast, self.transform.position)
        \\end
    );
    // No name anyone can read: the bullet is known when the first one is there.
    try project.writeFile("scripts/gun.lua",
        \\function on_update(self, dt)
        \\  for number = 1, 10 do zigame.world.spawn_prefab("prefabs/" .. "bullet.json", { number, 1, 0 }) end
        \\end
    );
    _ = try box.spawn("Gun", "{\"Transform\":{},\"Script\":{\"path\":\"scripts/gun.lua\"}}");
    try ops.setPlayState(.playing);
    try ops.step(3);
    try testing.expectEqual(@as(usize, 0), session.scriptErrors().len);
    const library = &session.effects.library;
    try testing.expect(library.looked.contains("scripts/bullet.lua"));
    try testing.expect(library.looked.contains("prefabs/blast.json"));
    const looked_into = library.looked_into;
    try ops.step(60);
    try testing.expectEqual(looked_into, library.looked_into);
    try testing.expectEqual(0, library.entries.count());

    // Two files from the bullet that names it: the blast has an effect now.
    try project.writeFile("prefabs/blast.json", "{\"zigame_scene\": 1, \"entities\": [{\"id\": 0, \"name\": \"Blast\", \"components\": {\"Transform\": {}, \"Effect\": {\"effect\": \"nova\"}}}]}");
    @import("hot_reload_ops.zig").applyWritten(session, &.{.{ .path = @constCast("scripts/bullet.lua"), .kind = .modified }});
    try ops.step(3);
    try testing.expect(library.entries.contains("nova"));
    const again = library.looked_into;
    try testing.expect(again > looked_into);
    try ops.step(30);
    try testing.expectEqual(again, library.looked_into);

    // Another level, and nothing is known of the last one's.
    try ops.setPlayState(.stopped);
    session.effects.clear();
    try testing.expectEqual(0, library.looked.count());
}

test "effects: the scene's weather blows what drifts, but not what is indoors or minds no wind" {
    var box = try Sandbox.init();
    defer box.deinit();
    const ops = box.session.ops();
    _ = try box.spawn("Sky", "{\"Weather\":{\"kind\":\"overcast\",\"wind\":9,\"wind_direction\":[0,0,1]}}");
    const outside = try box.spawn("Chimney", "{\"Transform\":{},\"Effect\":{\"effect\":\"smoke\"}}");
    const inside = try box.spawn("Hearth", "{\"Transform\":{},\"Effect\":{\"effect\":\"smoke\",\"weather_wind\":0}}");
    const magic = try box.spawn("Rune", "{\"Transform\":{},\"Effect\":{\"effect\":\"portal\"}}");
    try ops.setPlayState(.playing);
    try ops.step(30);
    const system = &box.session.effects;
    const wind = system.findOwned(outside).?.windOn();
    errdefer std.debug.print("the wind on the chimney: {any}\n", .{wind});
    try testing.expect(wind[2] > 3 and @abs(wind[0]) < wind[2]);
    try testing.expectEqual(wind[2], system.findOwned(outside).?.windAt(system.findOwned(outside).?.steps - 1)[2]);
    for ([_]Entity{ inside, magic }) |entity| try testing.expectEqual([3]f32{ 0, 0, 0 }, system.findOwned(entity).?.wind);
}

test "effects: an animation's event plays one on the bone it names" {
    var box = try Sandbox.init();
    defer box.deinit();
    const ops = box.session.ops();
    const hero = try box.spawn("Hero", "{\"Transform\":{}}");
    try ops.setPlayState(.playing);
    try ops.step(1);
    effect_ops.playEvent(&box.session.world, hero, "step");
    try testing.expectEqual(@as(u32, 0), box.session.effects.count());
    effect_ops.playEvent(&box.session.world, hero, "effect:spark@hand.R");
    const played = box.session.effects.instances.items[0];
    try testing.expectEqualStrings("hand.R", played.bone.slice());
    try testing.expectEqual(hero, played.entity.?);
    effect_ops.playEvent(&box.session.world, hero, "effect:glow");
    try testing.expectEqual(@as(usize, 1), box.playing("glow"));
}

test "behaviour animations_play_effects: a game of 1.0.0 keeps an event called effect:spark for its own scripts, until that is on" {
    for ([_]?[]const u8{ null, "{\"animations_play_effects\":true}" }, [_]u32{ 0, 1 }) |block, playing| {
        var box = try Sandbox.init();
        defer box.deinit();
        try box.session.project.setManifestKey(allocator, "engine", "\"1.0.0\"");
        if (block) |said| try box.session.project.setManifestKey(allocator, behaviour.key, said);
        const ops = box.session.ops();
        const hero = try box.spawn("Hero", "{\"Transform\":{}}");
        try ops.setPlayState(.playing);
        try ops.step(1);
        effect_ops.playEvent(&box.session.world, hero, "effect:spark");
        try testing.expectEqual(playing, box.session.effects.count());
    }
}

test "effects: a bone the model does not have is told once, and the effect plays at the entity's own place" {
    var box = try Sandbox.init();
    defer box.deinit();
    const glb = try puppet.puppetGlb(allocator);
    defer allocator.free(glb);
    try box.session.project.writeFile("assets/puppet.glb", glb);
    const ops = box.session.ops();
    const hero = try box.spawn("Hero", "{\"Transform\":{\"position\":[3,0,0]},\"MeshRenderer\":{\"mesh\":\"assets/puppet.glb\"}}");
    const bare = try box.spawn("Bare", "{\"Transform\":{\"position\":[5,0,0]}}");
    try ops.setPlayState(.playing);
    try ops.step(1);
    const world = &box.session.world;
    var line: [512]u8 = undefined;
    _ = log.last.take(&line);
    effect_ops.playEvent(world, hero, "effect:glow@Hnd");
    try ops.step(2);
    try testing.expectEqualStrings("an effect plays on the bone \"Hnd\", which assets/puppet.glb does not have (did you mean \"Hand\"?); it plays at the entity's own place", log.last.take(&line));
    try testing.expectEqual([3]f32{ 3, 0, 0 }, box.session.effects.instances.items[0].place.position);
    // It asks for the bone with every frame, and another hit asks again.
    effect_ops.playEvent(world, hero, "effect:spark@Hnd");
    try ops.step(5);
    try testing.expectEqualStrings("", log.last.take(&line));
    effect_ops.playEvent(world, bare, "effect:spark@Hand");
    try ops.step(2);
    try testing.expectEqualStrings("an effect plays on the bone \"Hand\" of an entity without a model; it plays at the entity's own place", log.last.take(&line));
    // One that is there plays where the bone is, and has nothing to tell.
    effect_ops.playEvent(world, hero, "effect:spark@Hand");
    try ops.step(1);
    try testing.expectEqualStrings("", log.last.take(&line));
    const items = box.session.effects.instances.items;
    try testing.expectEqualStrings("Hand", items[items.len - 1].bone.slice());
    try testing.expect(items[items.len - 1].place.position[1] > 1);
}

test "effects: the event trace tells of a start and its sound, not of a fire that always burns" {
    var box = try Sandbox.init();
    defer box.deinit();
    const ops = box.session.ops();
    const mine = try box.spawn("Mine", "{\"Transform\":{\"position\":[2,0,0]},\"Effect\":{\"effect\":\"spark\"}}");
    _ = try box.spawn("Torch", "{\"Transform\":{},\"Effect\":{\"effect\":\"glow\"}}");
    try ops.setPlayState(.playing);
    try ops.step(3);
    var records: [8]events.Record = undefined;
    const starts = box.noted(.effect, &records);
    try testing.expectEqual(@as(usize, 1), starts.len);
    try testing.expectEqual(mine, starts[0].entityId().?);
    try testing.expectEqualStrings("{\"effect\":\"spark\",\"at\":[2.00,0.00,0.00]}", starts[0].detail());
    const sounds = box.noted(.audio_play, &records);
    try testing.expectEqual(@as(usize, 1), sounds.len);
    try testing.expectEqualStrings("{\"clip\":\"made:hit\",\"bus\":\"sfx\"}", sounds[0].detail());
}

test "effects: the event trace tells once of a blast on an entity" {
    var box = try Sandbox.init();
    defer box.deinit();
    // Some 84 frames: as many sixtieths added up are a hair less than that.
    try box.session.project.writeFile("effects/puff.effect.json", "{\"length\": 1, \"emitters\": [{\"name\": \"bits\", \"burst\": 10, \"life\": 0.4}]}");
    const ops = box.session.ops();
    _ = try box.spawn("Barrel", "{\"Transform\":{},\"Effect\":{\"effect\":\"puff\"}}");
    try ops.setPlayState(.playing);
    try ops.step(150);
    var records: [16]events.Record = undefined;
    try testing.expectEqual(@as(usize, 1), box.noted(.effect, &records).len);
}

test "effects: the floating origin moves what plays once, however often a rollback runs that frame" {
    var box = try Sandbox.init();
    defer box.deinit();
    const session = box.session;
    const ops = session.ops();
    const origin = try box.spawn("Origin", "{\"Transform\":{},\"FloatingOrigin\":{\"threshold\":100,\"cell\":64}}");
    const walker = try box.spawn("Walker", "{\"Transform\":{}}");
    const stone = try box.spawn("Stone", "{\"Transform\":{\"position\":[90,0,0]}}");
    try ops.setPlayState(.playing);
    session.world.getComponentMut(origin, components.FloatingOrigin).?.focus = walker;
    try ops.step(2);
    // A light that burns where the stone lies.
    const light = effects.play(&session.world, &.{ .name = "glow", .place = .{ .position = .{ 90, 0, 0 } } }).?;
    try ops.step(20);
    const save = try StateSnapshot.capture(allocator, session);
    defer save.destroy(session);
    const At = struct {
        fn walk(own: *Session, who: u32) void {
            own.world.getComponentMut(who, components.Transform).?.position[0] = 101;
        }

        fn stands(own: *Session, what: u32) f32 {
            return own.world.getComponent(what, components.Transform).?.position[0];
        }

        /// Where it burns, and where it did at every step it still knows: its
        /// motes are made from those.
        fn burns(own: *Session, what: effects.Handle) !f32 {
            const instance = own.effects.find(what).?;
            const now = instance.place.position[0];
            try testing.expect(instance.steps - instance.oldestStep() >= 20);
            for (instance.oldestStep()..instance.steps) |step| {
                errdefer std.debug.print("step {d} of {d}\n", .{ step, instance.steps });
                try testing.expectEqual(now, instance.trackAt(@intCast(step)).place[0]);
            }
            return now;
        }
    };
    At.walk(session, walker);
    try ops.step(3);
    const there = At.stands(session, stone);
    try testing.expect(there < 90);
    try testing.expectEqual(there, try At.burns(session, light));
    // The last three frames again, as an input that came late asks: twice
    // the same way, and once so that nobody walked there.
    for ([_]bool{ true, true, false }) |walked| {
        try save.restore(session);
        try testing.expectEqual(@as(f32, 90), try At.burns(session, light));
        session.resimulating = true;
        if (walked) At.walk(session, walker);
        try ops.step(3);
        session.resimulating = false;
        try testing.expectEqual(if (walked) there else 90, At.stands(session, stone));
        try testing.expectEqual(At.stands(session, stone), try At.burns(session, light));
    }
    try ops.step(1);
    try testing.expectEqual(@as(f32, 90), try At.burns(session, light));
}

test "effects: a sound says its words when an effect plays it, where it can be heard" {
    var box = try Sandbox.init();
    defer box.deinit();
    try box.session.project.writeFile("subtitles.json",
        \\{"sounds": {"assets/storm.wav": "[thunder]", "made:hit": "[a hit]"}}
    );
    @import("subtitle_ops.zig").load(box.session);
    try box.session.project.writeFile("effects/bolt.effect.json",
        \\{"length": 0.5, "sounds": [{"name": "thunder", "clip": "assets/storm.wav", "reach": 50}]}
    );
    const ops = box.session.ops();
    try ops.setPlayState(.playing);
    try ops.step(1);
    var records: [8]events.Record = undefined;
    _ = effects.play(&box.session.world, &.{ .name = "bolt", .place = .{ .position = .{ 300, 0, 0 } } }).?;
    try ops.step(2);
    try testing.expectEqual(@as(usize, 0), box.noted(.subtitle, &records).len);
    // The recording is not there yet: its words are.
    _ = effects.play(&box.session.world, &.{ .name = "bolt", .place = .{ .position = .{ 3, 0, 0 } } }).?;
    try ops.step(2);
    _ = effects.play(&box.session.world, &.{ .name = "spark" }).?;
    try ops.step(2);
    const said = box.noted(.subtitle, &records);
    try testing.expectEqual(@as(usize, 2), said.len);
    try testing.expectEqualStrings("{\"text\":\"[thunder]\"}", said[0].detail());
    try testing.expectEqualStrings("{\"text\":\"[a hit]\"}", said[1].detail());
}

test "effects: a level that is built shows what burns, and Stop puts that back" {
    var box = try Sandbox.init();
    defer box.deinit();
    const ops = box.session.ops();
    const torch = try box.spawn("Torch", "{\"Transform\":{},\"Effect\":{\"effect\":\"glow\"}}");
    box.session.tick(Session.fixed_dt);
    try testing.expect(effects.of(&box.session.world) == &box.session.effects);
    try testing.expectEqual(@as(u32, 90), box.session.effects.findOwned(torch).?.steps);
    try ops.setPlayState(.playing);
    try ops.step(2);
    try testing.expectEqual(@as(u32, 2), box.session.effects.findOwned(torch).?.steps);
    try ops.setPlayState(.stopped);
    try testing.expect(effects.of(&box.session.world) == &box.session.effects);
    try testing.expectEqual(@as(u32, 90), box.session.effects.findOwned(torch).?.steps);
}

test "effects: a file that changes is seen while it plays" {
    var box = try Sandbox.init();
    defer box.deinit();
    const ops = box.session.ops();
    const torch = try box.spawn("Torch", "{\"Transform\":{},\"Effect\":{\"effect\":\"glow\"}}");
    try ops.setPlayState(.playing);
    try ops.step(10);
    try testing.expectEqual(@as(usize, 1), box.session.effects.findOwned(torch).?.definition().emitters.len);
    try box.session.project.writeFile("effects/glow.effect.json",
        \\{"length": 1, "loop": true, "emitters": [{"name": "motes", "rate": 10, "life": 1}, {"name": "dust", "rate": 5, "life": 1}]}
    );
    @import("hot_reload_ops.zig").applyWritten(box.session, &.{.{ .path = @constCast("effects/glow.effect.json"), .kind = .modified }});
    try ops.step(1);
    const now = box.session.effects.findOwned(torch).?;
    try testing.expectEqual(@as(usize, 2), now.definition().emitters.len);
    try testing.expectEqual(@as(u32, 11), now.steps);
}

test "effects: a stone thrown by an effect plays another one on the wall of the game it lands on, and is heard there" {
    var box = try Sandbox.init();
    defer box.deinit();
    try box.session.project.writeFile("effects/stone.effect.json",
        \\{"length": 0.2, "emitters": [{"name": "stone", "burst": 1, "life": 3, "direction": [1, 0, 0], "speed": 12,
        \\  "collide": "physics", "on_hit": "die", "plays": {"effect": "spark", "size": 0.5}}]}
    );
    const ops = box.session.ops();
    _ = try box.spawn("Wall",
        \\{"Transform":{"position":[4,1,0]},"RigidBody":{"motion":"static"},"Collider":{"shape":"box","size":[0.5,2,2]}}
    );
    try ops.setPlayState(.playing);
    try ops.step(1);
    const thrown = effects.play(&box.session.world, &.{ .name = "stone", .place = .{ .position = .{ 0, 1, 0 } } }).?;
    try ops.step(15);
    try testing.expectEqual(@as(usize, 0), box.playing("spark"));
    // Three and a half metres at twelve a second: 17.5 steps.
    try ops.step(5);
    try testing.expectEqual(@as(usize, 1), box.playing("spark"));
    const spark = for (box.session.effects.instances.items) |instance| {
        if (std.mem.eql(u8, instance.variant.name(), "spark")) break instance;
    } else unreachable;
    try testing.expectApproxEqAbs(@as(f32, 3.5), spark.place.position[0], 0.02);
    try testing.expectApproxEqAbs(@as(f32, 0.5), spark.scale(), 1e-6);
    const up = effects.sim.rotate(spark.place.turned, .{ 0, 1, 0, 0 });
    try testing.expectApproxEqAbs(@as(f32, -1), up[0], 1e-3);
    // Its sound is in the trace once; it is no start of the game's own.
    var records: [8]events.Record = undefined;
    try testing.expectEqual(@as(usize, 1), box.noted(.audio_play, &records).len);
    const starts = box.noted(.effect, &records);
    try testing.expectEqual(@as(usize, 1), starts.len);
    try testing.expect(std.mem.find(u8, starts[0].detail(), "stone") != null);
    try testing.expectEqual(@as(u32, 1), box.session.effects.count());
    // Stop cuts all of it, and the end of the run leaves nothing.
    try testing.expect(effects.of(&box.session.world).?.stop(thrown, .now));
    try testing.expectEqual(@as(usize, 0), box.playing("spark"));
    try ops.setPlayState(.stopped);
    try testing.expectEqual(@as(usize, 0), box.session.effects.instances.items.len);
}

test "effects: a game without one pays nothing for them, and none changes its state" {
    var box = try Sandbox.init();
    defer box.deinit();
    const session = box.session;
    const ops = session.ops();
    _ = try box.spawn("Rock", "{\"Transform\":{}}");
    try ops.setPlayState(.playing);
    try ops.step(2);
    const before = session.counting.count;
    for (0..32) |_| {
        effect_ops.enter(session);
        effect_ops.tick(session, Session.fixed_dt);
    }
    try testing.expectEqual(before, session.counting.count);
    try testing.expectEqual(@as(usize, 0), session.effects.pool.held);
    // What plays is no part of the state two machines compare.
    const digest = session.stateDigest();
    _ = effects.play(&session.world, &.{ .name = "spark" }).?;
    try testing.expectEqual(digest, session.stateDigest());
}

test "effects: a film's shot has its fire, and the blasts its event calls for; skipped, the fire is heard when the film is over" {
    for ([_]bool{ false, true }) |skipped| {
        var box = try Sandbox.init();
        defer box.deinit();
        const session = box.session;
        try session.project.writeFile("effects/hum.effect.json",
            \\{"loop": true, "emitters": [{"name": "one", "rate": 5, "life": 1}], "sounds": [{"name": "hum", "clip": "made:crackle", "loop": true, "reach": 200}]}
        );
        try session.project.writeFile("cues/boom.cue.json", "{\"effect\": \"glow\"}");
        try session.project.writeFile("timelines/intro.timeline.json",
            \\{"length": 1.5, "effects": [{"at": 0.5, "entity": "Hearth"}, {"at": 0.5, "for": 0, "burst": 1, "entity": "Torch"}],
            \\ "events": [{"at": 1.2, "event": "boom", "entity": "Gate"}]}
        );
        const hearth = try box.spawn("Hearth", "{\"Transform\":{\"position\":[1,0,0]},\"Effect\":{\"effect\":\"hum\",\"playing\":false}}");
        const torch = try box.spawn("Torch", "{\"Transform\":{\"position\":[2,0,0]},\"Effect\":{\"effect\":\"hum\",\"playing\":false}}");
        _ = try box.spawn("Gate",
            \\{"Transform":{},"Timer":{"duration":99,"reactions":[{"on":"custom","event":"boom","do":"play_effect","target":"spark"},{"on":"custom","event":"boom","do":"cue","target":"boom"}]}}
        );
        const film = try box.spawn("Film", "{\"Timeline\":{\"file\":\"timelines/intro.timeline.json\",\"state\":\"playing\"}}");
        const ops = session.ops();
        try ops.setPlayState(.playing);
        try ops.step(20);
        try testing.expectEqual(@as(usize, 0), session.scriptErrors().len);
        try testing.expectEqual(@as(u32, 0), session.effects.count());
        const world = &session.world;
        if (skipped) {
            world.getComponentMut(film, components.Timeline).?.skipping = true;
            @import("story_ops.zig").hurryToEnd(session);
            try testing.expectEqual(@as(usize, 0), session.audio.?.oneShotCount());
        } else {
            try ops.step(55);
            // Both fires hum, and the blasts are there with them.
            try testing.expectEqual(@as(usize, 2), box.playing("hum"));
            try testing.expectEqual(@as(usize, 1), box.playing("spark"));
            try testing.expectEqual(@as(usize, 1), box.playing("glow"));
            try testing.expectEqual(@as(usize, 2), loops(session));
            try ops.step(20);
        }
        try testing.expectEqual(components.timeline_mod.State.done, world.getComponent(film, components.Timeline).?.state);
        // What the film held is off with it; what it only started goes on.
        try testing.expect(!world.getComponent(hearth, components.Effect).?.playing);
        try testing.expect(world.getComponent(torch, components.Effect).?.playing);
        try ops.step(40);
        try testing.expectEqual(@as(usize, 1), loops(session));
    }
}

test "effects: a saved game has its blast half over, the fire that burned and none that was lit since" {
    var box = try Sandbox.init();
    defer box.deinit();
    const session = box.session;
    try session.project.writeFile("effects/puff.effect.json",
        \\{"length": 1, "emitters": [{"name": "bits", "burst": 10, "life": 1.5}], "sounds": [{"name": "crack", "clip": "made:hit"}]}
    );
    const barrel = try box.spawn("Barrel", "{\"Transform\":{},\"Persist\":{},\"Effect\":{\"effect\":\"puff\"}}");
    const torch = try box.spawn("Torch", "{\"Transform\":{},\"Persist\":{},\"Effect\":{\"effect\":\"glow\"}}");
    const lamp = try box.spawn("Lamp", "{\"Transform\":{},\"Persist\":{},\"Effect\":{\"effect\":\"glow\",\"playing\":false}}");
    const ops = session.ops();
    try ops.setPlayState(.playing);
    try ops.step(30);
    const world = &session.world;
    const age = world.getComponent(barrel, components.Effect).?.age;
    try ops.saveGame(.{ .slot = "one" });
    world.getComponentMut(torch, components.Effect).?.playing = false;
    world.getComponentMut(lamp, components.Effect).?.playing = true;
    try ops.step(150);
    try testing.expect(!world.getComponent(barrel, components.Effect).?.playing);
    try testing.expectEqual(@as(usize, 0), box.playing("puff"));
    var records: [32]events.Record = undefined;
    const heard = box.noted(.audio_play, &records).len;

    try ops.loadGame("one");
    try testing.expectEqual(age, world.getComponent(barrel, components.Effect).?.age);
    try ops.step(1);
    try testing.expectEqual(@as(usize, 1), box.playing("puff"));
    for (session.effects.instances.items) |instance| {
        if (instance.owner != barrel or instance.over) continue;
        try testing.expectApproxEqAbs(age + Session.fixed_dt, instance.time(), 1e-4);
    }
    try testing.expect(world.getComponent(torch, components.Effect).?.playing);
    try testing.expect(!world.getComponent(lamp, components.Effect).?.playing);
    // The blast was heard when it went off, half a second before the save.
    try testing.expectEqual(heard, box.noted(.audio_play, &records).len);
    // It ends when it would have, and the lamp's last motes are gone by then.
    try ops.step(140);
    try testing.expectEqual(@as(usize, 0), box.playing("puff"));
    try testing.expectEqual(@as(usize, 1), box.playing("glow"));
}

/// How many sounds go on until somebody stops them.
fn loops(session: *Session) usize {
    var total: usize = 0;
    for (session.audio.?.one_shots.items) |*shot| total += @intFromBool(shot.looping);
    return total;
}
