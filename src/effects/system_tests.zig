//! What plays: starts and ends, following, late lookers, settings changed on
//! the way and sounds at their moment. (`rewind_tests.zig` has the frames that
//! run twice.)
const std = @import("std");
const system_mod = @import("system.zig");
const params = @import("params.zig");
const sim = @import("sim.zig");
const format = @import("format.zig");
const log = @import("../util/log.zig");
const steady_memory = @import("../util/steady_memory.zig");
const WholeRun = @import("whole_run.zig").WholeRun;
const testing = std.testing;

const System = system_mod.System;
const Place = system_mod.Place;
const tick_seconds: f32 = 1.0 / 60.0;

/// A game that is a few places and a list of the sounds it was asked for.
const World = struct {
    places: [4]?Place = @splat(.{}),
    sounds: std.ArrayList(Heard) = .empty,
    ended: u32 = 0,
    /// Nobody is near enough to hear.
    deaf: bool = false,

    const Heard = struct { clip: [32]u8, len: usize, position: [3]f32, volume: f32, loop: bool };

    fn deinit(self: *World) void {
        self.sounds.deinit(testing.allocator);
    }

    fn hooks(self: *World) system_mod.Hooks {
        return .{ .ctx = self, .place = placeOf, .sound = hear, .sound_stop = hush };
    }

    fn placeOf(ctx: *anyopaque, entity: u32, bone: []const u8, _: u64) ?Place {
        const self: *World = @ptrCast(@alignCast(ctx));
        const place = self.places[entity] orelse return null;
        if (bone.len == 0) return place;
        return place.of(.{ .position = .{ 0, 1, 0 } });
    }

    fn hear(ctx: *anyopaque, call: *const system_mod.SoundCall) ?u32 {
        const self: *World = @ptrCast(@alignCast(ctx));
        if (self.deaf) return null;
        var heard: Heard = .{ .clip = @splat(0), .len = call.clip.len, .position = call.position, .volume = call.volume, .loop = call.loop };
        @memcpy(heard.clip[0..call.clip.len], call.clip);
        self.sounds.append(testing.allocator, heard) catch return 0;
        return @intCast(self.sounds.items.len);
    }

    fn hush(ctx: *anyopaque, _: u32) void {
        const self: *World = @ptrCast(@alignCast(ctx));
        self.ended += 1;
    }
};

fn put(system: *System, name: []const u8, text: []const u8) !void {
    var why: format.Diag = .{};
    _ = system.library.put(name, text, &why) catch |err| {
        std.debug.print("{s} refused: {s}\n", .{ name, why.message() });
        return err;
    };
}

/// Sparks the processor runs (they bounce off the game's colliders).
const sparks =
    \\{"length": 0.5, "emitters": [{"name": "sparks", "rate": 100, "life": [0.4, 0.8], "speed": [2, 5], "spread": 60, "gravity": 1, "collide": "physics"}]}
;
/// Smoke the graphics card runs.
const smoke =
    \\{"length": 1, "loop": true, "settings": [{"name": "density", "number": 1, "drives": ["smoke.rate"]}, {"name": "color", "color": "#808080", "drives": ["smoke.color"]}],
    \\ "emitters": [{"name": "smoke", "rate": 60, "life": 1, "color": "#808080"}]}
;

test "effects: one plays once, ends by itself and leaves its memory to the next" {
    var system = System.init(testing.allocator, "");
    defer system.deinit();
    try put(&system, "sparks", sparks);
    var held: usize = 0;
    for (0..40) |round| {
        const handle = system.play(&.{ .name = "sparks" }).?;
        try testing.expect(system.playing(handle));
        var ticks: u32 = 0;
        while (system.playing(handle)) : (ticks += 1) {
            if (ticks > 200) return error.TestNeverEnds;
            system.enter(round * 1000 + ticks, false);
            system.tick(&.{}, tick_seconds);
        }
        // Half a second of sparks, and 0.8 s for the last of them.
        try testing.expectApproxEqAbs(@as(f32, 80), @as(f32, @floatFromInt(ticks)), 3);
        for (0..40) |_| system.tick(&.{}, tick_seconds);
        try testing.expectEqual(@as(usize, 0), system.instances.items.len);
        if (round == 0) held = system.pool.held;
        try testing.expectEqual(held, system.pool.held);
    }
    try testing.expectEqual(@as(?system_mod.Handle, null), system.play(&.{ .name = "no such effect" }));
}

test "effects: the particles are the same whether somebody looked every step or only at the end" {
    var system = System.init(testing.allocator, "");
    defer system.deinit();
    try put(&system, "sparks", sparks);
    var world: World = .{};
    defer world.deinit();
    const hooks = world.hooks();
    const watched = system.find(system.play(&.{ .name = "sparks", .entity = 1, .seed = 9 }).?).?;
    const late = system.find(system.play(&.{ .name = "sparks", .entity = 1, .seed = 9 }).?).?;
    for (0..45) |tick| {
        world.places[1] = .{ .position = .{ @as(f32, @floatFromInt(tick)) * 0.1, 0, @sin(@as(f32, @floatFromInt(tick)) * 0.2) } };
        system.tick(&hooks, tick_seconds);
        system.catchUp(watched, &.{});
    }
    system.catchUp(late, &.{});
    const seen = watched.emitters[0].particles;
    try testing.expect(sim.countAlive(seen) > 30);
    try testing.expectEqualSlices(u8, std.mem.sliceAsBytes(seen), std.mem.sliceAsBytes(late.emitters[0].particles));
}

test "effects: one that follows an entity leaves its particles behind and finishes where the entity went" {
    var system = System.init(testing.allocator, "");
    defer system.deinit();
    try put(&system, "sparks", sparks);
    var world: World = .{};
    defer world.deinit();
    const hooks = world.hooks();
    // On the bone, one metre up; the entity lies on its side.
    const quarter = @sqrt(0.5);
    world.places[2] = .{ .position = .{ 10, 0, 0 }, .turned = .{ 0, 0, quarter, quarter } };
    const handle = system.play(&.{ .name = "sparks", .entity = 2, .bone = "hand", .place = .{ .position = .{ 0, 0.5, 0 } } }).?;
    const instance = system.find(handle).?;
    system.tick(&hooks, tick_seconds);
    // Turned a quarter about z, up is -x: one metre and a half that way.
    try testing.expectApproxEqAbs(@as(f32, 8.5), instance.place.position[0], 1e-4);
    try testing.expectApproxEqAbs(@as(f32, 0), instance.place.position[1], 1e-4);
    // A thirtieth of a second in one tick is two steps, half of the way each.
    world.places[2].?.position[0] = 10.2;
    system.tick(&hooks, 2 * tick_seconds);
    try testing.expectEqual(@as(u32, 3), instance.steps);
    try testing.expectApproxEqAbs(@as(f32, 8.6), instance.trackAt(1).place[0], 1e-4);
    try testing.expectApproxEqAbs(@as(f32, 8.7), instance.trackAt(2).place[0], 1e-4);
    try testing.expectApproxEqAbs(@as(f32, 6), instance.trackAt(2).velocity[0], 1e-2);
    // A respawn is no path: nothing is drawn along it.
    world.places[2].?.position[0] = 100;
    system.tick(&hooks, tick_seconds);
    try testing.expectEqual(@as(f32, 1), instance.trackAt(3).velocity[3]);
    try testing.expectEqual(@as(f32, 0), instance.trackAt(3).velocity[0]);
    try testing.expectApproxEqAbs(@as(f32, 98.5), instance.stepOf(0, 3).before[0], 1e-4);
    // Gone.
    world.places[2] = null;
    system.tick(&hooks, tick_seconds);
    try testing.expect(!system.playing(handle));
    try testing.expectEqual(@as(u32, 1), system.count());
    try testing.expectApproxEqAbs(@as(f32, 98.5), instance.place.position[0], 1e-4);
}

test "effects: told to stop, one makes nothing new and what lives finishes" {
    var system = System.init(testing.allocator, "");
    defer system.deinit();
    try put(&system, "smoke", smoke);
    const handle = system.play(&.{ .name = "smoke" }).?;
    const instance = system.find(handle).?;
    for (0..300) |_| system.tick(&.{}, tick_seconds);
    try testing.expectEqual(@as(u32, 60), instance.expected(0));
    try testing.expect(system.stop(handle, .let_go));
    const made = instance.emitters[0].birth.serial;
    for (0..30) |_| system.tick(&.{}, tick_seconds);
    try testing.expectEqual(made, instance.emitters[0].birth.serial);
    try testing.expectEqual(@as(u32, 1), system.count());
    try testing.expect(!system.playing(handle));
    try testing.expectEqual(@as(f32, 0), instance.fade());
    for (0..40) |_| system.tick(&.{}, tick_seconds);
    try testing.expectEqual(@as(u32, 0), system.count());
    try testing.expect(!system.stop(handle, .now));
    // At once.
    const other = system.play(&.{ .name = "smoke" }).?;
    for (0..10) |_| system.tick(&.{}, tick_seconds);
    try testing.expect(system.stop(other, .now));
    try testing.expectEqual(@as(u32, 0), system.count());
}

test "effects: a setting changes what plays and loses nothing that is alive" {
    var system = System.init(testing.allocator, "");
    defer system.deinit();
    try put(&system, "smoke", smoke);
    const handle = system.play(&.{ .name = "smoke", .set = &.{.{ .name = "density", .value = .{ .number = 0.5 } }} }).?;
    const instance = system.find(handle).?;
    for (0..120) |_| system.tick(&.{}, tick_seconds);
    try testing.expectEqual(@as(u32, 30), instance.expected(0));
    const places = instance.emitters[0].places;
    const layout = instance.layout;
    // A colour: the same particles, painted another way.
    try system.set(handle, "color", .{ .color = .{ 1, 0, 0, 1 } });
    try testing.expectEqual(layout, instance.layout);
    // Twice as many: more room, and a renderer starts from the record.
    try system.set(handle, "density", .{ .number = 1 });
    try testing.expect(instance.emitters[0].places > places);
    try testing.expect(instance.layout != layout);
    for (0..60) |_| system.tick(&.{}, tick_seconds);
    try testing.expectEqual(@as(u32, 60), instance.expected(0));
    // Fewer again: the room stays, and with it all that lives.
    const roomy = instance.layout;
    try system.set(handle, "density", .{ .number = 0.1 });
    try testing.expectEqual(roomy, instance.layout);
    try system.set(handle, "size", .{ .number = 3 });
    system.tick(&.{}, tick_seconds);
    try testing.expectEqual(@as(f32, 3), instance.trackAt(instance.steps - 1).place[3]);
    try testing.expectError(error.NoSuchSetting, system.set(handle, "colour", .{ .number = 1 }));
    try testing.expectError(error.WrongKind, system.set(handle, "size", .{ .color = .{ 1, 1, 1, 1 } }));
    try testing.expectError(error.NotPlaying, system.set(12345, "size", .{ .number = 1 }));
}

test "effects: a setting a file does not have is told once, and again when a file has changed" {
    var system = System.init(testing.allocator, "");
    defer system.deinit();
    try put(&system, "smoke", smoke);
    var line: [256]u8 = undefined;
    _ = log.last.take(&line);
    const hit: system_mod.Start = .{ .name = "smoke", .set = &.{ .{ .name = "wetness", .value = .{ .number = 3 } }, .{ .name = "density", .value = .{ .number = 2 } } } };
    try testing.expect(system.play(&hit) != null);
    try testing.expectEqualStrings("effect smoke has no setting called wetness", log.last.take(&line));
    for (0..3) |_| try testing.expect(system.play(&hit) != null);
    try testing.expectEqualStrings("", log.last.take(&line));
    // Another mistake is another line.
    _ = system.play(&.{ .name = "smoke", .set = &.{.{ .name = "density", .value = .{ .color = .{ 1, 0, 0, 1 } } }} });
    try testing.expectEqualStrings("effect smoke: density is the other kind of setting (a number or a colour)", log.last.take(&line));
    try put(&system, "smoke", smoke);
    system.followFiles();
    _ = system.play(&hit);
    try testing.expectEqualStrings("effect smoke has no setting called wetness", log.last.take(&line));
}

test "effects: sounds play once at their moment, one that goes on ends with the effect" {
    var system = System.init(testing.allocator, "");
    defer system.deinit();
    try put(&system, "bang",
        \\{"length": 0.5, "loop": true, "sounds": [{"name": "boom", "at": 0.1, "clip": "boom.wav", "volume": 0.5}, {"name": "hum", "clip": "hum.wav", "loop": true}]}
    );
    var world: World = .{};
    defer world.deinit();
    const hooks = world.hooks();
    const handle = system.play(&.{ .name = "bang", .place = .{ .position = .{ 3, 0, 0 } } }).?;
    for (0..60) |_| system.tick(&hooks, tick_seconds);
    // The hum once, the boom in each of the two rounds.
    try testing.expectEqual(@as(usize, 3), world.sounds.items.len);
    try testing.expectEqualStrings("hum.wav", world.sounds.items[0].clip[0..world.sounds.items[0].len]);
    try testing.expectEqualStrings("boom.wav", world.sounds.items[1].clip[0..world.sounds.items[1].len]);
    try testing.expectEqual(@as(f32, 0.5), world.sounds.items[1].volume);
    try testing.expectEqual(@as(f32, 3), world.sounds.items[1].position[0]);
    try testing.expectEqual(@as(u32, 0), world.ended);
    _ = system.stop(handle, .let_go);
    system.tick(&hooks, tick_seconds);
    try testing.expectEqual(@as(u32, 1), world.ended);
    // A preview is silent, and one that starts late plays only what is left.
    _ = system.play(&.{ .name = "bang", .quiet = true });
    _ = system.play(&.{ .name = "bang", .from = 0.3 });
    for (0..12) |_| system.tick(&hooks, tick_seconds);
    try testing.expectEqual(@as(usize, 3), world.sounds.items.len);
}

test "effects: a sound that goes on and is out of hearing is asked for again" {
    var system = System.init(testing.allocator, "");
    defer system.deinit();
    try put(&system, "fire",
        \\{"length": 8, "loop": true, "sounds": [{"name": "crackle", "clip": "crackle.wav", "loop": true}, {"name": "pop", "at": 0.2, "clip": "pop.wav"}]}
    );
    var world: World = .{ .deaf = true };
    defer world.deinit();
    const hooks = world.hooks();
    _ = system.play(&.{ .name = "fire" });
    for (0..45) |_| system.tick(&hooks, tick_seconds);
    try testing.expectEqual(@as(usize, 0), world.sounds.items.len);
    // Somebody walks up: the crackle within half a second, once; the pop's
    // moment is past.
    world.deaf = false;
    for (0..60) |_| system.tick(&hooks, tick_seconds);
    try testing.expectEqual(@as(usize, 1), world.sounds.items.len);
    try testing.expect(world.sounds.items[0].loop);
}

test "effects: a sound whose moment is a little past is heard, one that is long past is not" {
    var system = System.init(testing.allocator, "");
    defer system.deinit();
    try put(&system, "bang",
        \\{"length": 1, "sounds": [{"name": "boom", "clip": "boom.wav"}], "lights": [{"name": "flash"}]}
    );
    var world: World = .{};
    defer world.deinit();
    const hooks = world.hooks();
    // As many steps at once, what an online game owes one that began then; at
    // twice the speed half the time has passed.
    for ([_]f32{ 11, 14, 22, 28 }, [_]f32{ 1, 1, 2, 2 }, [_]usize{ 1, 1, 2, 2 }) |owed, speed, heard| {
        system.find(system.play(&.{ .name = "bang", .speed = speed }).?).?.owed = owed;
        system.tick(&hooks, tick_seconds);
        try testing.expectEqual(heard, world.sounds.items.len);
    }
}

test "effects: a jump back in one that has just ended has its particles, and none back in one that was cut" {
    var system = System.init(testing.allocator, "");
    defer system.deinit();
    try put(&system, "sparks", sparks);
    const handle = system.play(&.{ .name = "sparks" }).?;
    while (system.playing(handle)) system.tick(&.{}, tick_seconds);
    for (0..3) |_| system.tick(&.{}, tick_seconds);
    const instance = system.find(handle).?;
    try testing.expectEqual(@as(usize, 0), instance.emitters[0].particles.len);
    try testing.expect(system.seek(handle, 0.3));
    try testing.expect(system.playing(handle));
    system.catchUp(instance, &.{});
    try testing.expect(sim.countAlive(instance.emitters[0].particles) > 10);
    try testing.expect(system.stop(handle, .now));
    try testing.expect(!system.seek(handle, 0.1));
    try testing.expect(!system.playing(handle));
}

test "effects: one started between two frames is not one the last frame started" {
    var system = System.init(testing.allocator, "");
    defer system.deinit();
    try put(&system, "smoke", smoke);
    system.enter(5, false);
    const first = system.play(&.{ .name = "smoke" }).?;
    system.tick(&.{}, tick_seconds);
    // What the console and an agent do.
    const second = system.play(&.{ .name = "smoke" }).?;
    try testing.expect(first != second);
    system.enter(6, false);
    try testing.expect(system.play(&.{ .name = "smoke" }).? > second);
    try testing.expectEqual(@as(u32, 3), system.count());
}

test "effects: a beam whose target is gone does not end at whoever gets its id" {
    var system = System.init(testing.allocator, "");
    defer system.deinit();
    try put(&system, "bolt",
        \\{"length": 1, "loop": true, "beams": [{"name": "bolt"}]}
    );
    // Entity 3 dies, and its id is handed out again at revision 10.
    const Game = struct {
        reborn: bool = false,

        fn placeOf(ctx: *anyopaque, _: u32, _: []const u8, since: u64) ?Place {
            const self: *const @This() = @ptrCast(@alignCast(ctx));
            if (!self.reborn) return .{ .position = .{ 4, 0, 0 } };
            return if (since < 10) null else .{ .position = .{ 90, 0, 0 } };
        }
    };
    var game: Game = .{};
    const hooks: system_mod.Hooks = .{ .ctx = &game, .place = Game.placeOf };
    const started = system.play(&.{ .name = "bolt", .target = .{ .entity = 3 }, .since = 5 }).?;
    const aimed = system.play(&.{ .name = "bolt" }).?;
    try testing.expect(system.aimAt(aimed, .{ .entity = 3 }, 6));
    for (0..3) |_| system.tick(&hooks, tick_seconds);
    game.reborn = true;
    for (0..3) |_| system.tick(&hooks, tick_seconds);
    for ([_]system_mod.Handle{ started, aimed }) |handle| try testing.expectEqual(@as(f32, 4), system.find(handle).?.aim[0]);
    // Pointed at the new one, it does.
    try testing.expect(system.aimAt(aimed, .{ .entity = 3 }, 12));
    system.tick(&hooks, tick_seconds);
    try testing.expectEqual(@as(f32, 90), system.find(aimed).?.aim[0]);
}

test "effects: a changed file for whose look there is no memory leaves nothing torn behind" {
    var fails: usize = 0;
    var index: usize = 0;
    while (true) : (index += 1) {
        var failing = std.testing.FailingAllocator.init(steady_memory.allocator, .{});
        var system = System.init(failing.allocator(), "");
        defer system.deinit();
        try put(&system, "haze_of_mine", sparks);
        const handle = system.play(&.{ .name = "haze_of_mine" }).?;
        for (0..20) |_| system.tick(&.{}, tick_seconds);
        system.catchUp(system.find(handle).?, &.{});
        // More emitters, that remember longer: another record altogether.
        try put(&system, "haze_of_mine",
            \\{"length": 0.5, "emitters": [{"name": "sparks", "rate": 100, "life": 2.5, "collide": "physics"}, {"name": "more", "draw": "trail", "rate": 60, "life": 3, "collide": "physics"},
            \\  {"name": "most", "rate": 100, "life": 3}]}
        );
        failing.fail_index = failing.alloc_index + index;
        system.tick(&.{}, tick_seconds);
        failing.fail_index = std.math.maxInt(usize);
        for (0..40) |_| {
            system.tick(&.{}, tick_seconds);
            for (system.instances.items) |one| system.catchUp(one, &.{});
        }
        // It plays the new file, or the old, or it is gone.
        if (system.find(handle)) |one| try testing.expect(one.serials.len >= one.track.len * one.variant.compiled.emitters.len);
        if (!failing.has_induced_failure) break;
        fails += 1;
    }
    try testing.expect(fails > 4);
}

fn storm(_: *anyopaque, _: [3]f32) [3]f32 {
    return .{ 9, 0, -12 };
}

test "effects: what the weather's wind carries off is still within what the effect is said to reach" {
    for ([_]f32{ 1, 3 }) |speed| {
        var system = System.init(testing.allocator, "");
        defer system.deinit();
        try put(&system, "column",
            \\{"length": 5, "loop": true, "emitters": [
            \\  {"name": "smoke", "rate": 20, "life": [3, 4], "speed": 1, "drift": 0.4},
            \\  {"name": "tail", "parent": {"emitter": "smoke", "on": "alive", "rate": 4}, "life": 1, "drift": 2}
            \\]}
        );
        const calm = system.find(system.play(&.{ .name = "column", .weather_wind = 0 }).?).?;
        const blown = system.find(system.play(&.{ .name = "column", .speed = speed }).?).?;
        var whole = try WholeRun.init(testing.allocator, blown);
        defer whole.deinit();
        for (0..400) |_| {
            system.tick(&.{ .wind = storm }, tick_seconds);
            whole.catchUp(blown);
        }
        try testing.expectEqual([3]f32{ 0, 0, 0 }, calm.wind);
        try testing.expect(blown.reachAt(1) > 3 * calm.reachAt(1));
        var farthest: f32 = 0;
        for (blown.variant.compiled.emitters, 0..) |_, index| for (whole.particles[index]) |*particle| {
            if (!particle.isAlive()) continue;
            const at = particle.position;
            farthest = @max(farthest, @sqrt(at[0] * at[0] + at[1] * at[1] + at[2] * at[2]));
        };
        errdefer std.debug.print("at speed {d} the farthest is {d:.1} m off, said to be {d:.1}\n", .{ speed, farthest, blown.reachAt(1) });
        try testing.expect(farthest < blown.reachAt(1));
        // And not many times as far, or all of it would be drawn out of sight.
        try testing.expect(farthest > 0.3 * blown.reachAt(1));
    }
}

test "effects: over the limit the least important goes, and the oldest of those" {
    var system = System.init(testing.allocator, "");
    defer system.deinit();
    system.limit = 4;
    try put(&system, "dust",
        \\{"length": 5, "importance": "low", "lights": [{"name": "light"}]}
    );
    try put(&system, "spell",
        \\{"length": 5, "importance": "high", "lights": [{"name": "light"}]}
    );
    const oldest = system.play(&.{ .name = "dust" }).?;
    const newer = system.play(&.{ .name = "dust" }).?;
    _ = system.play(&.{ .name = "spell" }).?;
    _ = system.play(&.{ .name = "spell" }).?;
    const third = system.play(&.{ .name = "spell" }).?;
    try testing.expect(!system.playing(oldest));
    try testing.expect(system.playing(newer) and system.playing(third));
    _ = system.play(&.{ .name = "spell" }).?;
    // Four that matter: dust finds no room, and the count says so.
    try testing.expectEqual(@as(?system_mod.Handle, null), system.play(&.{ .name = "dust" }));
    try testing.expectEqual(@as(u32, 1), system.refused);
    try testing.expectEqual(@as(u32, 4), system.count());
}

test "effects: a changed file is taken up where the effect is, a broken one is not" {
    var system = System.init(testing.allocator, "");
    defer system.deinit();
    try put(&system, "haze_of_mine", smoke);
    const handle = system.play(&.{ .name = "haze_of_mine", .set = &.{.{ .name = "density", .value = .{ .number = 2 } }} }).?;
    for (0..90) |_| system.tick(&.{}, tick_seconds);
    try put(&system, "haze_of_mine",
        \\{"length": 1, "loop": true, "settings": [{"name": "density", "number": 1, "drives": ["mist.rate"]}],
        \\ "emitters": [{"name": "dots", "rate": 10, "life": 1}, {"name": "mist", "rate": 30, "life": 1}]}
    );
    system.tick(&.{}, tick_seconds);
    const instance = system.find(handle).?;
    try testing.expectEqual(@as(u32, 91), instance.steps);
    try testing.expectEqual(@as(usize, 2), instance.definition().emitters.len);
    try testing.expectEqual(@as(u32, 60), instance.expected(1));
    system.library.invalidate("haze_of_mine");
    system.tick(&.{}, tick_seconds);
    try testing.expectEqual(@as(usize, 2), instance.definition().emitters.len);
    try testing.expect(system.playing(handle));
}

test "effects: a floating origin moves the particles with the world" {
    var system = System.init(testing.allocator, "");
    defer system.deinit();
    try put(&system, "sparks", sparks);
    const instance = system.find(system.play(&.{ .name = "sparks", .place = .{ .position = .{ 5000, 2, 0 } } }).?).?;
    for (0..20) |_| system.tick(&.{}, tick_seconds);
    system.catchUp(instance, &.{});
    var before: [3]f32 = undefined;
    for (instance.emitters[0].particles) |*particle| if (particle.isAlive()) {
        before = particle.position;
        break;
    };
    system.shiftOrigin(.{ -5000, 0, 0 });
    for (instance.emitters[0].particles) |*particle| if (particle.isAlive()) {
        try testing.expectApproxEqAbs(before[0] - 5000, particle.position[0], 1e-3);
        break;
    };
    system.tick(&.{}, tick_seconds);
    try testing.expectEqual(@as(f32, 0), instance.place.position[0]);
    try testing.expectEqual(@as(f32, 0), instance.trackAt(instance.steps - 1).velocity[3]);
}

test "effects: its own speed and a jump to a moment" {
    var system = System.init(testing.allocator, "");
    defer system.deinit();
    try put(&system, "sparks", sparks);
    const slow = system.play(&.{ .name = "sparks", .speed = 0.25, .seed = 4 }).?;
    for (0..40) |_| system.tick(&.{}, tick_seconds);
    const instance = system.find(slow).?;
    try testing.expectEqual(@as(u32, 10), instance.steps);
    // To 0.4 s, and back again to where it was: the same particles.
    system.catchUp(instance, &.{});
    const copy = try testing.allocator.dupe(params.Particle, instance.emitters[0].particles);
    defer testing.allocator.free(copy);
    try testing.expect(system.seek(slow, 0.4));
    system.catchUp(instance, &.{});
    try testing.expectEqual(@as(u32, 24), instance.steps);
    try testing.expect(sim.countAlive(instance.emitters[0].particles) > sim.countAlive(copy));
    try testing.expect(system.seek(slow, 10.0 / 60.0));
    system.catchUp(instance, &.{});
    try testing.expectEqualSlices(u8, std.mem.sliceAsBytes(copy), std.mem.sliceAsBytes(instance.emitters[0].particles));
    // A stopped game shows it where it is, warm from the start.
    try put(&system, "warm",
        \\{"length": 1, "loop": true, "warm": 0.5, "emitters": [{"name": "dots", "rate": 60, "life": 2}]}
    );
    const warm = system.find(system.play(&.{ .name = "warm" }).?).?;
    system.settle(&.{});
    try testing.expectEqual(@as(u32, 30), warm.steps);
    try testing.expectEqual(@as(u32, 30), warm.expected(0));
}

test "effects: a file's own size and speed play as a start that asks for them does" {
    var system = System.init(testing.allocator, "");
    defer system.deinit();
    try put(&system, "sparks", sparks);
    try put(&system, "grown", "{\"size\": 3, \"speed\": 0.5, " ++ sparks[1..]);
    const asked = system.find(system.play(&.{ .name = "sparks", .size = 6, .speed = 0.25, .seed = 4 }).?).?;
    const own = system.find(system.play(&.{ .name = "grown", .size = 2, .speed = 0.5, .seed = 4 }).?).?;
    for (0..40) |_| system.tick(&.{}, tick_seconds);
    system.catchUp(asked, &.{});
    system.catchUp(own, &.{});
    try testing.expectEqual(@as(u32, 10), own.steps);
    try testing.expect(sim.countAlive(own.emitters[0].particles) > 10);
    try testing.expectEqualSlices(u8, std.mem.sliceAsBytes(asked.emitters[0].particles), std.mem.sliceAsBytes(own.emitters[0].particles));
}

test "effects: the same start rolls the same dice on every machine" {
    var seeds: [2][3]u32 = undefined;
    for (&seeds) |*list| {
        var system = System.init(testing.allocator, "");
        defer system.deinit();
        try put(&system, "sparks", sparks);
        system.enter(500, false);
        for (list) |*seed| seed.* = system.find(system.play(&.{ .name = "sparks" }).?).?.seed;
        // What a tool or a component plays shifts nobody's dice.
        _ = system.playFor(3, &.{ .name = "sparks" });
    }
    try testing.expectEqualSlices(u32, &seeds[0], &seeds[1]);
    try testing.expect(seeds[0][0] != seeds[0][1]);
}

test "effects: as many effects as may play at once, over and over, take a few megabytes" {
    var system = System.init(testing.allocator, "");
    defer system.deinit();
    try put(&system, "hit",
        \\{"length": 0.5, "emitters": [{"name": "sparks", "burst": 200, "life": 1}, {"name": "chips", "draw": "trail", "burst": 40, "life": 1}], "shakes": [{"name": "thump"}]}
    );
    // More than the limit, many at a time: a file or a script that belongs to
    // a stranger may ask for that.
    for (0..40) |_| {
        for (0..100) |_| _ = system.play(&.{ .name = "hit" });
        system.tick(&.{}, 1.0 / 60.0);
    }
    errdefer std.debug.print("{d} bytes for {d} effects\n", .{ system.pool.held, system.instances.items.len });
    try testing.expect(system.count() <= system.limit);
    try testing.expect(system.pool.held < 32 << 20);
    for (&system.pool.idle, &system.pool.made) |*idle, made| try testing.expect(idle.capacity <= 4 * made + 16);
}
