//! Many wrong guesses in a row, at random, some of them within others
//! (`kept.zig`; docs/AUDIO.md → "Where audio runs in a frame"). Two machines play
//! the same: one knows every tick in time, the other does something else besides,
//! is told a few ticks later and goes back. Then both must have the same sounds.
const std = @import("std");
const ma = @import("miniaudio");
const audio = @import("audio.zig");
const wav = @import("wav.zig");
const components = @import("../components/mod.zig");
const World = @import("../ecs/world.zig").World;
const WorldSnapshot = @import("../ecs/world_snapshot.zig").WorldSnapshot;
const Entity = @import("../ecs/sparse_set.zig").Entity;
const math = @import("../math/vec.zig");

const AudioSource = components.AudioSource;
const Music = components.Music;
const OneShot = audio.engine.OneShot;
const allocator = std.testing.allocator;
const expect = std.testing.expect;

const tick_frames = 800;
/// A guess is known to be wrong after so many ticks at most.
const window = 8;
const clips = [_][]const u8{ "a.wav", "b.wav", "c.wav" };

const Act = struct {
    kind: enum { play, stop, volume, place, bus, stop_all, pause, destroy, spawn, switched, clip, track, music },
    which: u8,
    value: f32,

    fn any(dice: std.Random) Act {
        return .{ .kind = dice.enumValue(@FieldType(Act, "kind")), .which = dice.uintLessThan(u8, 6), .value = dice.float(f32) };
    }
};

/// What happens in every tick of a game, and what is guessed besides.
const Plan = struct {
    seed: u64,

    fn dice(self: Plan, tick: u64, what: u64) std.Random.DefaultPrng {
        return .init(self.seed *% 7919 +% tick *% 104_729 +% what *% 15_485_863);
    }

    fn acts(self: Plan, tick: u64) [2]?Act {
        var random = self.dice(tick, 0);
        const roll = random.random();
        return .{
            if (roll.boolean()) .{ .kind = .play, .which = roll.uintLessThan(u8, 6), .value = roll.float(f32) } else null,
            if (roll.uintLessThan(u8, 4) == 0) .any(roll) else null,
        };
    }

    fn wrong(self: Plan, tick: u64) ?struct { act: Act, known: u64 } {
        var random = self.dice(tick, 1);
        const roll = random.random();
        if (roll.uintLessThan(u8, 9) != 0) return null;
        return .{ .act = .any(roll), .known = tick + 1 + roll.uintLessThan(u8, window) };
    }
};

/// What a game's scripts remember. It goes back with the world.
const Memory = struct {
    handles: [6]u32 = @splat(0),
    things: [3]?Entity = @splat(null),
};

const Machine = struct {
    engine: *audio.AudioEngine,
    world: World,
    player: Entity,
    memory: Memory = .{},

    fn init(root: []const u8) !Machine {
        var world = World.init(allocator);
        errdefer world.deinit();
        const player = try world.createNamedEntity("Player");
        try world.setComponent(player, Music, .{ .fade_in = 0, .fade_out = 0 });
        return .{ .engine = try audio.AudioEngine.create(allocator, .{ .project_dir = root }), .world = world, .player = player };
    }

    fn deinit(self: *Machine) void {
        self.engine.destroy();
        self.world.deinit();
    }

    fn does(self: *Machine, act: Act) !void {
        const engine = self.engine;
        const handle = &self.memory.handles[act.which];
        const thing = &self.memory.things[act.which % 3];
        const music = self.world.getComponentMut(self.player, Music).?;
        const name = clips[act.which % 2];
        switch (act.kind) {
            .play => handle.* = engine.playOneShot(clips[@intFromFloat(act.value * 2.99)], .{ .volume = 0.1 + act.value * 0.5 }),
            .stop => _ = engine.stopSound(handle.*),
            .volume => _ = engine.setSoundVolume(handle.*, act.value),
            .place => _ = engine.setSoundPosition(handle.*, math.vec3(act.value * 9, 0, 1)),
            .bus => _ = engine.setBusVolume(if (act.which % 2 == 0) "sfx" else "master", 0.2 + act.value),
            .stop_all => if (act.value < 0.3) engine.stopAll(),
            .pause => _ = engine.setSoundPaused(handle.*, act.value < 0.5),
            .destroy => if (thing.*) |entity| {
                self.world.destroyEntity(entity);
                thing.* = null;
            },
            .spawn => if (thing.* == null) {
                thing.* = try self.world.createNamedEntity("Thing");
                var source = AudioSource{ .looping = true, .spatial = false };
                source.setClip(name);
                try self.world.setComponent(thing.*.?, AudioSource, source);
            },
            .switched => if (thing.*) |entity| {
                const source = self.world.getComponentMut(entity, AudioSource).?;
                source.play_on_start = !source.play_on_start;
            },
            .clip => if (thing.*) |entity| self.world.getComponentMut(entity, AudioSource).?.setClip(name),
            .track => {
                @memcpy(music.track[0..name.len], name);
                music.track_len = @intCast(name.len);
                music.fade_in = if (act.value < 0.5) 0 else 0.1;
                music.fade_out = music.fade_in;
            },
            .music => music.playing = !music.playing,
        }
    }

    fn run(self: *Machine, plan: Plan, tick: u64, guess: ?Act, again: bool) !void {
        self.engine.beginTick(tick);
        defer self.engine.endTick(&self.world);
        if (guess) |act| try self.does(act);
        for (plan.acts(tick)) |one| if (one) |act| try self.does(act);
        components.music_mod.step(self.world.getComponentMut(self.player, Music).?, 1.0 / 60.0);
        if (!again) self.engine.update(&self.world, 1.0 / 60.0);
    }

    /// The loudest of the next frames.
    fn hear(self: *Machine) f32 {
        var mix: [tick_frames * 2]f32 = undefined;
        _ = self.engine.readFrames(&mix);
        var most: f32 = 0;
        for (mix) |sample| most = @max(most, @abs(sample));
        return most;
    }
};

const Guesser = struct {
    machine: Machine,
    saves: [window + 1]?struct { world: WorldSnapshot, memory: Memory } = @splat(null),
    times_back: usize = 0,

    fn deinit(self: *Guesser) void {
        for (&self.saves) |*place| if (place.*) |*save| save.world.deinit(allocator);
        self.machine.deinit();
    }

    fn keep(self: *Guesser, tick: u64) !void {
        const place = &self.saves[tick % self.saves.len];
        if (place.*) |*old| old.world.deinit(allocator);
        place.* = null;
        place.* = .{ .world = try .capture(allocator, &self.machine.world), .memory = self.machine.memory };
    }

    /// The news that came, then `tick`.
    fn frame(self: *Guesser, plan: Plan, tick: u64) !void {
        const back = for (tick -| window..tick) |past| {
            if (plan.wrong(past)) |wrong| if (wrong.known == tick) break past;
        } else null;
        if (back) |first| {
            self.times_back += 1;
            const save = &self.saves[first % self.saves.len].?;
            try save.world.restore(&self.machine.world);
            self.machine.memory = save.memory;
            self.machine.engine.goBack(first, &self.machine.world);
            for (first..tick) |again| {
                try self.keep(again);
                const wrong = plan.wrong(again);
                try self.machine.run(plan, again, if (wrong != null and wrong.?.known > tick) wrong.?.act else null, true);
            }
            self.machine.engine.caughtUp();
        }
        try self.keep(tick);
        try self.machine.run(plan, tick, if (plan.wrong(tick)) |wrong| wrong.act else null, false);
    }

    /// Nothing it has done until `tick` is still a wrong guess.
    fn knowsAll(plan: Plan, tick: u64) bool {
        for (tick -| window..tick + 1) |past| if (plan.wrong(past)) |wrong| if (wrong.known > tick) return false;
        return true;
    }
};

fn cursorOf(sound: *ma.ma_sound) u64 {
    var frame: ma.ma_uint64 = 0;
    _ = ma.ma_sound_get_cursor_in_pcm_frames(sound, &frame);
    return frame;
}

/// In the last ticks of its clip. Two that are a few ticks apart don't end at once.
fn isNearlyOver(sound: *ma.ma_sound) bool {
    var length: ma.ma_uint64 = 0;
    _ = ma.ma_sound_get_length_in_pcm_frames(sound, &length);
    return cursorOf(sound) + (window + 2) * tick_frames >= length;
}

fn playing(sound: *ma.ma_sound) bool {
    return ma.ma_sound_is_playing(sound) != 0;
}

fn hasAll(whose: []const OneShot, other: []const OneShot) !void {
    for (whose) |shot| {
        const same = for (other) |item| {
            if (item.id == shot.id) break item;
        } else if (isNearlyOver(shot.sound)) continue else {
            std.debug.print("\nonly one has sound {d}, at frame {d}, paused: {}\n", .{ shot.id, cursorOf(shot.sound), shot.paused });
            return error.TestUnexpectedResult;
        };
        try expect(!same.quiet and same.paused == shot.paused and same.volume == shot.volume and std.meta.eql(same.place, shot.place));
        try expect(ma.ma_sound_get_volume(same.sound) == ma.ma_sound_get_volume(shot.sound));
        try expect(playing(same.sound) == playing(shot.sound) or isNearlyOver(shot.sound) or isNearlyOver(same.sound));
    }
}

fn haveTheSame(knows: *audio.AudioEngine, guesses: *audio.AudioEngine) !void {
    try std.testing.expectEqual(knows.next_handle, guesses.next_handle);
    try hasAll(knows.one_shots.items, guesses.one_shots.items);
    try hasAll(guesses.one_shots.items, knows.one_shots.items);
    try std.testing.expectEqual(knows.sounds.count(), guesses.sounds.count());
    var records = knows.sounds.iterator();
    while (records.next()) |entry| {
        const same = guesses.sounds.getPtr(entry.key_ptr.*) orelse return error.TestUnexpectedResult;
        try expect(!same.quiet and std.meta.eql(same.signature, entry.value_ptr.signature));
        try expect(playing(same.sound) == playing(entry.value_ptr.sound));
    }
    var players = knows.music.iterator();
    while (players.next()) |entry| {
        const same = guesses.music.getPtr(entry.key_ptr.*) orelse return error.TestUnexpectedResult;
        for ([_]?audio.engine.Track{ entry.value_ptr.active, entry.value_ptr.previous }, [_]?audio.engine.Track{ same.active, same.previous }) |one, other| {
            try expect((one == null) == (other == null));
            const track = one orelse continue;
            try expect(!other.?.quiet and track.is(other.?.name[0..other.?.name_len]));
            try expect(ma.ma_sound_get_volume(track.sound) == ma.ma_sound_get_volume(other.?.sound));
        }
    }
    try std.testing.expectEqual(knows.masterVolume(), guesses.masterVolume());
    try std.testing.expectEqual(knows.busVolume("sfx"), guesses.busVolume("sfx"));
}

test "after hundreds of wrong guesses both machines of a rollback match have the same sounds" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = buffer[0..try tmp.dir.realPath(std.testing.io, &buffer)];
    for (clips, [_]f32{ 1.5, 1, 0.4 }, [_]f32{ 437.3, 291.7, 611.9 }) |name, seconds, tone| {
        const file = try std.fs.path.join(allocator, &.{ root, name });
        defer allocator.free(file);
        try wav.writeBlip(allocator, file, .{ .sample_rate = 48_000, .channels = 1 }, seconds, tone);
    }
    var times_back: usize = 0;
    for (1..17) |seed| {
        const plan = Plan{ .seed = seed };
        var knows = try Machine.init(root);
        defer knows.deinit();
        var guesses = Guesser{ .machine = try Machine.init(root) };
        defer guesses.deinit();
        for (0..400) |tick| {
            errdefer std.debug.print("\ngame {d}, tick {d}\n", .{ seed, tick });
            try knows.run(plan, tick, null, false);
            try guesses.frame(plan, tick);
            const loud = [2]f32{ knows.hear(), guesses.machine.hear() };
            if (!Guesser.knowsAll(plan, tick)) continue;
            try haveTheSame(knows.engine, guesses.machine.engine);
            try expect((loud[0] > 0.01) == (loud[1] > 0.01));
        }
        times_back += guesses.times_back;
        guesses.machine.engine.endMatch();
        try std.testing.expectEqual(@as(usize, 0), guesses.machine.engine.kept.items.len);
    }
    try expect(times_back > 400);
}
