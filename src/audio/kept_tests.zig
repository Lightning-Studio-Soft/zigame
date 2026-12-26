//! A rollback match and the sounds that were there before the tick that is
//! taken back (`kept.zig`; docs/AUDIO.md → "Where audio runs in a frame"). Two machines
//! play the same: one knows every key in time, the other guesses, and goes back.
//! Then they must sound alike, to the sample.
const std = @import("std");
const ma = @import("miniaudio");
const audio = @import("audio.zig");
const kept = @import("kept.zig");
const wav = @import("wav.zig");
const components = @import("../components/mod.zig");
const component_meta = @import("../ecs/component_meta.zig");
const World = @import("../ecs/world.zig").World;
const WorldSnapshot = @import("../ecs/world_snapshot.zig").WorldSnapshot;
const Entity = @import("../ecs/sparse_set.zig").Entity;
const math = @import("../math/vec.zig");

const AudioSource = components.AudioSource;
const Music = components.Music;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

/// The tick something happens in, the one it is known in, the one the match goes
/// back to by then, and the last of the comparison.
const happens = 20;
const known = 23;
const back_to = 18;
const last = 60;
/// Frames of the mix in a tick, and samples of them.
const tick_frames = 800;
const tick_samples = tick_frames * 2;
/// A bus holds one frame of its mix back: the first after a change is still as it
/// was before, in a match or out of one.
const in_hand = 1 * 2;
/// A sound reads that much of its clip ahead (11 ms), and has it still when it is
/// told to go on from another place.
const read_ahead = 512 * 2;

/// A folder with clips of five seconds, of tones no tick is a whole number of
/// waves of, one that is over soon and one that is over in nine ticks.
const Clips = struct {
    tmp: std.testing.TmpDir,
    root: []u8,

    fn init() !Clips {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const root = try allocator.dupe(u8, buffer[0..try tmp.dir.realPath(std.testing.io, &buffer)]);
        errdefer allocator.free(root);
        for ([_][]const u8{ "long.wav", "other.wav", "short.wav", "jingle.wav" }, [_]f32{ 5, 5, 0.5, 0.15 }, [_]f32{ 437.3, 291.7, 611.9, 523.1 }) |name, seconds, tone| {
            const file = try std.fs.path.join(allocator, &.{ root, name });
            defer allocator.free(file);
            try wav.writeBlip(allocator, file, .{ .sample_rate = 48_000, .channels = 1 }, seconds, tone);
        }
        return .{ .tmp = tmp, .root = root };
    }

    fn deinit(self: *Clips) void {
        allocator.free(self.root);
        self.tmp.cleanup();
    }
};

/// What a game's scripts do in a tick. `does`: what is decided at `happens` is
/// decided this way by the one who runs the tick.
const Act = *const fn (machine: *Machine, tick: u64, does: bool) anyerror!void;

const Machine = struct {
    engine: *audio.AudioEngine,
    world: World,
    /// Of the first sound the act plays, and the thing it makes: a script's
    /// `self.state`, set before any tick that is taken back.
    handle: u32 = 0,
    thing: Entity = 0,
    /// Its ticks can't be taken back.
    no_match: bool = false,

    fn init(clips: *const Clips) !Machine {
        return .{
            .engine = try audio.AudioEngine.create(allocator, .{ .project_dir = clips.root }),
            .world = World.init(allocator),
        };
    }

    fn deinit(self: *Machine) void {
        self.engine.destroy();
        self.world.deinit();
    }

    fn run(self: *Machine, act: Act, tick: u64, does: bool, again: bool) !void {
        if (!self.no_match) self.engine.beginTick(tick);
        defer if (!self.no_match) self.engine.endTick(&self.world);
        try act(self, tick, does and tick == happens);
        for (self.world.entitiesWith(Music)) |entity| components.music_mod.step(self.world.getComponentMut(entity, Music).?, 1.0 / 60.0);
        if (!again) self.engine.update(&self.world, 1.0 / 60.0);
    }

    fn hear(self: *Machine, out: *[tick_samples]f32) !void {
        try expectEqual(@as(usize, tick_frames), self.engine.readFrames(out));
    }
};

const Kind = enum {
    /// The one who guesses does it, and it did not happen.
    wrong,
    /// It happened as guessed, and an earlier tick is taken back all the same.
    same,
    /// It happened, and was not guessed.
    late,
};

const Heard = struct {
    /// Ticks after going back in which the two did not sound alike.
    unlike: usize = 0,
    /// Those in which the one who knew heard something.
    loud: usize = 0,
    /// Those in which the one who guessed did.
    loud_too: usize = 0,
    /// Those until going back in which the guess was heard.
    guessed: usize = 0,
    /// Sounds kept in silence once nothing can be taken back.
    left: usize = 0,
};

fn loudness(samples: []const f32) f32 {
    var most: f32 = 0;
    for (samples) |sample| most = @max(most, @abs(sample));
    return most;
}

/// The most any sample of one is from the other's.
fn between(one: []const f32, other: []const f32) f32 {
    var most: f32 = 0;
    for (one, other) |left, right| most = @max(most, @abs(left - right));
    return most;
}

/// Both machines through `last` ticks; compared from the case's `from` on.
fn compare(clips: *const Clips, case: Case, kind: Kind) !Heard {
    const act = case.act;
    var knows = try Machine.init(clips);
    defer knows.deinit();
    var guesses = try Machine.init(clips);
    defer guesses.deinit();
    var save: ?WorldSnapshot = null;
    defer if (save) |*one| one.deinit(allocator);
    var heard = Heard{};
    for (0..last) |tick| {
        if (tick == back_to) save = try WorldSnapshot.capture(allocator, &guesses.world);
        if (tick == known) {
            try save.?.restore(&guesses.world);
            guesses.engine.goBack(back_to, &guesses.world);
            for (back_to..known) |again| try guesses.run(act, again, kind != .wrong, true);
            guesses.engine.caughtUp();
        }
        try knows.run(act, tick, kind != .wrong, false);
        try guesses.run(act, tick, if (tick < known) kind != .late else kind != .wrong, false);
        var right: [tick_samples]f32 = undefined;
        var left: [tick_samples]f32 = undefined;
        try knows.hear(&right);
        try guesses.hear(&left);
        if (tick < known) {
            heard.guessed += @intFromBool(between(&right, &left) > 0.01);
        } else if (tick >= case.from) {
            const first: usize = if (tick == known) case.before else 0;
            heard.unlike += @intFromBool(between(right[first..], left[first..]) > 0);
            heard.loud += @intFromBool(loudness(right[first..]) > 0.01);
            heard.loud_too += @intFromBool(loudness(left[first..]) > 0.01);
        }
    }
    heard.left = guesses.engine.kept.items.len;
    try expectEqual(knows.engine.oneShotCount(), guesses.engine.oneShotCount());
    try expectEqual(knows.engine.soundCount(), guesses.engine.soundCount());
    try expectEqual(knows.engine.next_handle, guesses.engine.next_handle);
    return heard;
}

const Case = struct {
    name: []const u8,
    act: Act,
    /// The first tick that sounds alike: one more where the mixer goes from one
    /// loudness to another in its own time.
    from: u64 = known,
    /// How much of the tick it is known in is still from before.
    before: usize = in_hand,
    /// What happens leaves silence behind, so it may be known late too.
    silences: bool = false,
};

fn play(machine: *Machine, tick: u64) void {
    if (tick == 2) machine.handle = machine.engine.playOneShot("long.wav", .{});
}

fn sourceOf(clip: []const u8) AudioSource {
    var source = AudioSource{ .looping = true, .spatial = false };
    source.setClip(clip);
    return source;
}

fn thing(machine: *Machine, tick: u64) !void {
    if (tick != 2) return;
    machine.thing = try machine.world.createNamedEntity("Thing");
    try machine.world.setComponent(machine.thing, AudioSource, sourceOf("long.wav"));
}

fn trackOf(name: []const u8) Music {
    var music = Music{ .fade_in = 0, .fade_out = 0 };
    @memcpy(music.track[0..name.len], name);
    music.track_len = @intCast(name.len);
    return music;
}

fn player(machine: *Machine, tick: u64) !void {
    if (tick != 2) return;
    machine.thing = try machine.world.createNamedEntity("Player");
    try machine.world.setComponent(machine.thing, Music, trackOf("long.wav"));
}

const acts = struct {
    fn stopped(machine: *Machine, tick: u64, does: bool) !void {
        play(machine, tick);
        if (does) try expect(machine.engine.stopSound(machine.handle));
    }

    fn paused(machine: *Machine, tick: u64, does: bool) !void {
        play(machine, tick);
        if (does) try expect(machine.engine.setSoundPaused(machine.handle, true));
        if (tick == 40) try expect(machine.engine.setSoundPaused(machine.handle, false));
    }

    fn turnedDown(machine: *Machine, tick: u64, does: bool) !void {
        play(machine, tick);
        if (does) try expect(machine.engine.setSoundVolume(machine.handle, 0.2));
    }

    fn moved(machine: *Machine, tick: u64, does: bool) !void {
        if (tick == 2) machine.handle = machine.engine.playOneShot("long.wav", .{ .position = math.vec3(1, 0, -1) });
        if (does) try expect(machine.engine.setSoundPosition(machine.handle, math.vec3(-9, 0, 4)));
    }

    fn busDown(machine: *Machine, tick: u64, does: bool) !void {
        play(machine, tick);
        if (does) try expect(machine.engine.setBusVolume("sfx", 0.1));
    }

    fn masterDown(machine: *Machine, tick: u64, does: bool) !void {
        play(machine, tick);
        if (does) try expect(machine.engine.setBusVolume("master", 0.1));
    }

    fn sourceGone(machine: *Machine, tick: u64, does: bool) !void {
        try thing(machine, tick);
        if (does) machine.world.removeComponent(machine.thing, AudioSource);
    }

    /// It plays through a filter of its own.
    fn occludedGone(machine: *Machine, tick: u64, does: bool) !void {
        try sourceGone(machine, tick, does);
        if (tick == 2) try machine.world.setComponent(machine.thing, components.AudioOcclusion, .{});
    }

    fn entityGone(machine: *Machine, tick: u64, does: bool) !void {
        try thing(machine, tick);
        if (does) machine.world.destroyEntity(machine.thing);
    }

    /// Its id is handed out again, to one with the same clip.
    fn idAgain(machine: *Machine, tick: u64, does: bool) !void {
        try thing(machine, tick);
        if (does) machine.world.destroyEntity(machine.thing);
        if (tick != happens + 1 or machine.world.getComponent(machine.thing, AudioSource) != null) return;
        const next = try machine.world.createNamedEntity("Next");
        try expectEqual(machine.thing, next);
        try machine.world.setComponent(next, AudioSource, sourceOf("long.wav"));
    }

    fn otherClip(machine: *Machine, tick: u64, does: bool) !void {
        try thing(machine, tick);
        if (does) machine.world.getComponentMut(machine.thing, AudioSource).?.setClip("other.wav");
    }

    fn switchedOff(machine: *Machine, tick: u64, does: bool) !void {
        try thing(machine, tick);
        if (does) machine.world.getComponentMut(machine.thing, AudioSource).?.play_on_start = false;
    }

    /// Off, and on again in the next tick: it starts from the top.
    fn restarted(machine: *Machine, tick: u64, does: bool) !void {
        try switchedOff(machine, tick, does);
        if (tick == happens + 1) machine.world.getComponentMut(machine.thing, AudioSource).?.play_on_start = true;
    }

    fn otherTrack(machine: *Machine, tick: u64, does: bool) !void {
        try player(machine, tick);
        if (does) {
            const music = machine.world.getComponentMut(machine.thing, Music).?;
            music.track = trackOf("other.wav").track;
            music.track_len = trackOf("other.wav").track_len;
        }
    }

    /// The one before is still going out when it is known.
    fn crossfade(machine: *Machine, tick: u64, does: bool) !void {
        try player(machine, tick);
        if (tick == 2) machine.world.getComponentMut(machine.thing, Music).?.fade_in = 0.25;
        try otherTrack(machine, tick, does);
    }

    fn musicOff(machine: *Machine, tick: u64, does: bool) !void {
        try player(machine, tick);
        if (does) machine.world.getComponentMut(machine.thing, Music).?.playing = false;
    }

    fn musicGone(machine: *Machine, tick: u64, does: bool) !void {
        try player(machine, tick);
        if (does) machine.world.destroyEntity(machine.thing);
    }

    fn musicBus(machine: *Machine, tick: u64, does: bool) !void {
        try player(machine, tick);
        if (does) {
            const music = machine.world.getComponentMut(machine.thing, Music).?;
            music.bus = comptime component_meta.fixedString(components.music_mod.max_bus_len + 1, "ui");
            music.bus_len = 2;
        }
    }

    /// Music that is played once, from tick `first` on; null while there is none.
    fn jingle(machine: *Machine, tick: u64, first: u64) !?*Music {
        if (tick == first) {
            machine.thing = try machine.world.createNamedEntity("Player");
            var music = trackOf("jingle.wav");
            music.looping = false;
            // Off, it dies away, and until then it is still this music.
            music.fade_out = 0.25;
            try machine.world.setComponent(machine.thing, Music, music);
        }
        return if (tick < first) null else machine.world.getComponentMut(machine.thing, Music);
    }

    /// It is over, and is turned off for good.
    fn jingleOff(machine: *Machine, tick: u64, does: bool) !void {
        const music = try jingle(machine, tick, 2) orelse return;
        if (does) music.playing = false;
    }

    /// Off, and on again in the next tick: it is played again.
    fn jingleAgain(machine: *Machine, tick: u64, does: bool) !void {
        const music = try jingle(machine, tick, 2) orelse return;
        if (does) music.playing = false;
        if (tick == happens + 1) music.playing = true;
    }

    /// It is to repeat, in that one tick.
    fn jingleRepeats(machine: *Machine, tick: u64, does: bool) !void {
        const music = try jingle(machine, tick, 2) orelse return;
        if (tick >= happens) music.looping = does;
    }

    /// Whatever is guessed, it was off for a tick before it ended, and it ends
    /// before the match goes back over both.
    fn jingleEnds(machine: *Machine, tick: u64, does: bool) !void {
        const music = try jingle(machine, tick, 13) orelse return;
        if (tick == back_to + 1) music.playing = false;
        if (tick == back_to + 2) music.playing = true;
        if (does) machine.world.destroyEntity(machine.thing);
    }

    /// Every kind at once, and the entity's own starts anew.
    fn everything(machine: *Machine, tick: u64, does: bool) !void {
        play(machine, tick);
        try player(machine, tick);
        if (does) machine.engine.stopAll();
    }

    /// A round is over, and its jingle begins.
    fn everythingThenOne(machine: *Machine, tick: u64, does: bool) !void {
        play(machine, tick);
        if (!does) return;
        machine.engine.stopAll();
        _ = machine.engine.playOneShot("other.wav", .{});
    }

    /// It ends by itself while nobody hears it, and is not begun again.
    fn overSoon(machine: *Machine, tick: u64, does: bool) !void {
        if (tick == 2) machine.handle = machine.engine.playOneShot("short.wav", .{});
        if (does) try expect(machine.engine.stopSound(machine.handle));
    }

    /// Begun only two ticks before, so its own beginning runs again too.
    fn justBegun(machine: *Machine, tick: u64, does: bool) !void {
        if (tick == back_to) machine.handle = machine.engine.playOneShot("long.wav", .{ .volume = 0.5 });
        if (does) try expect(machine.engine.stopSound(machine.handle));
    }
};

const cases = [_]Case{
    .{ .name = "a sound is stopped", .act = acts.stopped, .silences = true },
    .{ .name = "a sound is paused, and goes on later", .act = acts.paused, .before = read_ahead },
    .{ .name = "a sound is turned down", .act = acts.turnedDown },
    .{ .name = "a sound is put elsewhere", .act = acts.moved, .from = known + 1 },
    .{ .name = "a bus is turned down", .act = acts.busDown },
    .{ .name = "the master is turned down", .act = acts.masterDown },
    .{ .name = "a source goes", .act = acts.sourceGone, .silences = true },
    .{ .name = "a source behind a wall goes", .act = acts.occludedGone, .silences = true },
    .{ .name = "an entity goes", .act = acts.entityGone, .silences = true },
    .{ .name = "an entity goes, and its id comes back", .act = acts.idAgain },
    .{ .name = "a source takes another clip", .act = acts.otherClip },
    .{ .name = "a source is switched off", .act = acts.switchedOff, .silences = true },
    .{ .name = "a source starts from the top", .act = acts.restarted },
    .{ .name = "the music changes", .act = acts.otherTrack },
    .{ .name = "one track goes over into another", .act = acts.crossfade },
    .{ .name = "the music stops", .act = acts.musicOff, .silences = true },
    .{ .name = "the music's entity goes", .act = acts.musicGone, .silences = true },
    .{ .name = "the music moves to another bus", .act = acts.musicBus },
    .{ .name = "every sound is stopped", .act = acts.everything },
    .{ .name = "every sound is stopped, and one begins", .act = acts.everythingThenOne },
    .{ .name = "a sound is stopped that ends soon", .act = acts.overSoon, .silences = true },
    .{ .name = "a sound is stopped that has just begun", .act = acts.justBegun, .silences = true },
};

fn runCases(kind: Kind) !void {
    var clips = try Clips.init();
    defer clips.deinit();
    var bad: usize = 0;
    for (cases) |case| {
        if (kind == .late and !case.silences) continue;
        const heard = try compare(&clips, case, kind);
        const right = heard.unlike == 0 and heard.left == 0 and (kind == .same or heard.guessed > 0) and (kind != .wrong or heard.loud > 0);
        if (right) continue;
        bad += 1;
        std.debug.print("\nWRONG {s} ({t}): {d} of {d} ticks unlike, {d} heard, the guess heard in {d}, {d} kept at the end\n", .{
            case.name, kind, heard.unlike, last - case.from, heard.loud, heard.guessed, heard.left,
        });
    }
    try expectEqual(@as(usize, 0), bad);
}

test "what a wrong guess did to a sound is undone, and the sound is where it would be now" {
    try runCases(.wrong);
}

test "what did happen to a sound stays when an earlier tick is taken back" {
    try runCases(.same);
}

test "a sound that ended before the news of it came is silent at once" {
    try runCases(.late);
}

test "music that is over is played again for both players or for neither, whatever was guessed" {
    var clips = try Clips.init();
    defer clips.deinit();
    var bad: usize = 0;
    for ([_]struct { act: Act, kind: Kind, guessed: bool, again: bool }{
        // Off on a wrong guess, and on when the match goes back.
        .{ .act = acts.jingleOff, .kind = .wrong, .guessed = false, .again = false },
        .{ .act = acts.jingleOff, .kind = .same, .guessed = false, .again = false },
        .{ .act = acts.jingleOff, .kind = .late, .guessed = false, .again = false },
        // The guess has played it again already.
        .{ .act = acts.jingleAgain, .kind = .wrong, .guessed = true, .again = false },
        .{ .act = acts.jingleAgain, .kind = .same, .guessed = false, .again = true },
        // It is played again in a tick that is known too late: late, but played.
        .{ .act = acts.jingleAgain, .kind = .late, .guessed = true, .again = true },
        .{ .act = acts.jingleRepeats, .kind = .wrong, .guessed = true, .again = false },
        .{ .act = acts.jingleRepeats, .kind = .same, .guessed = false, .again = true },
        .{ .act = acts.jingleRepeats, .kind = .late, .guessed = true, .again = true },
        // Turned off and on before its end, which the ticks that run again are too.
        .{ .act = acts.jingleEnds, .kind = .wrong, .guessed = true, .again = false },
    }, 0..) |case, index| {
        const heard = try compare(&clips, .{ .name = "music that is over", .act = case.act }, case.kind);
        const alike = heard.unlike == 0 or (case.kind == .late and case.again);
        const right = alike and heard.left == 0 and (heard.guessed > 0) == case.guessed and
            (heard.loud > 0) == case.again and (heard.loud_too > 0) == case.again;
        if (right) continue;
        bad += 1;
        std.debug.print("\nWRONG {d} ({t}): {d} ticks unlike, heard in {d} by the one who knew and in {d} by the other, the guess in {d}, {d} kept at the end\n", .{
            index, case.kind, heard.unlike, heard.loud, heard.loud_too, heard.guessed, heard.left,
        });
    }
    try expectEqual(@as(usize, 0), bad);
}

test "a sound ends in a rollback match as it does out of one, to the sample" {
    var clips = try Clips.init();
    defer clips.deinit();
    for (cases) |case| {
        // Out of a match a source that starts anew is the sound it was.
        if (case.act == acts.restarted) continue;
        var match = try Machine.init(&clips);
        defer match.deinit();
        var alone = try Machine.init(&clips);
        defer alone.deinit();
        alone.no_match = true;
        // A bus on which nothing plays any more keeps that frame to itself, so
        // something does; `stop_all` ends that too.
        for ([_]*Machine{ &match, &alone }) |machine| {
            for ([_][]const u8{ "sfx", "music", "ui" }) |bus| _ = machine.engine.playOneShot("other.wav", .{ .volume = 0.1, .bus = bus });
        }
        for (0..last) |tick| {
            var one: [tick_samples]f32 = undefined;
            var other: [tick_samples]f32 = undefined;
            try match.run(case.act, tick, true, false);
            try alone.run(case.act, tick, true, false);
            try match.hear(&one);
            try alone.hear(&other);
            errdefer std.debug.print("\n{s}: apart in tick {d}\n", .{ case.name, tick });
            const stops_all = case.act == acts.everything or case.act == acts.everythingThenOne;
            const first: usize = if (stops_all and tick == happens) in_hand else 0;
            try expectEqual(@as(f32, 0), between(one[first..], other[first..]));
        }
        try expectEqual(@as(usize, 0), alone.engine.kept.items.len);
    }
}

/// One machine that runs its ticks and, on request, goes back.
const Alone = struct {
    clips: Clips,
    machine: Machine,
    mix: [tick_samples]f32 = undefined,

    fn init() !Alone {
        var clips = try Clips.init();
        errdefer clips.deinit();
        return .{ .machine = try Machine.init(&clips), .clips = clips };
    }

    fn deinit(self: *Alone) void {
        self.machine.deinit();
        self.clips.deinit();
    }

    /// The tick is over, and heard.
    fn end(self: *Alone) !void {
        self.machine.engine.update(&self.machine.world, 1.0 / 60.0);
        self.machine.engine.endTick(&self.machine.world);
        try self.machine.hear(&self.mix);
    }

    fn idle(self: *Alone, first: u64, past: u64) !void {
        for (first..past) |tick| {
            self.machine.engine.beginTick(tick);
            try self.end();
        }
    }
};

test "a sound is back with its handle and all that was set of it, and what is set again stays" {
    var stage = try Alone.init();
    defer stage.deinit();
    const engine = stage.machine.engine;
    engine.beginTick(0);
    const handle = engine.playOneShot("long.wav", .{ .volume = 0.5, .pitch = 1.5, .position = math.vec3(1, 2, 3) });
    const other = engine.playOneShot("long.wav", .{});
    try stage.end();
    engine.beginTick(1);
    try expect(engine.setSoundVolume(handle, 0.1) and engine.setSoundPitch(handle, 0.7) and engine.setSoundPosition(handle, math.vec3(9, 9, 9)));
    try expect(engine.setSoundPosition(other, math.vec3(4, 0, 0)));
    try expect(engine.stopSound(handle));
    // Gone for whoever asks.
    try expect(!engine.isSoundPlaying(handle) and !engine.setSoundVolume(handle, 1) and !engine.stopSound(handle));
    try stage.end();
    engine.goBack(1, &stage.machine.world);
    engine.beginTick(1);
    try expect(engine.isSoundPlaying(handle) and engine.setSoundPitch(handle, 2));
    engine.endTick(&stage.machine.world);
    engine.caughtUp();
    const shots = engine.one_shots.items;
    try expectEqual(@as(usize, 2), shots.len);
    try expectEqual(handle, shots[0].id);
    try expectEqual(@as(f32, 0.5), ma.ma_sound_get_volume(shots[0].sound));
    try expectEqual(@as(f32, 2), ma.ma_sound_get_pitch(shots[0].sound));
    const place = ma.ma_sound_get_position(shots[0].sound);
    try expectEqual([3]f32{ 1, 2, 3 }, .{ place.x, place.y, place.z });
    // The other was flat in the mix, and is.
    try expectEqual(@as(u32, 0), ma.ma_sound_is_spatialization_enabled(shots[1].sound));
}

test "a sound that a wrong guess let go on after a pause rests where it was paused" {
    var stage = try Alone.init();
    defer stage.deinit();
    const engine = stage.machine.engine;
    engine.beginTick(0);
    const handle = engine.playOneShot("long.wav", .{});
    try stage.end();
    try stage.idle(1, 5);
    engine.beginTick(5);
    try expect(engine.setSoundPaused(handle, true));
    try stage.end();
    const paused_at = engine.one_shots.items[0].paused_at;
    engine.beginTick(6);
    try expect(engine.setSoundPaused(handle, false));
    try stage.end();
    try expect(loudness(&stage.mix) > 0.1);
    engine.goBack(6, &stage.machine.world);
    engine.beginTick(6);
    engine.endTick(&stage.machine.world);
    engine.caughtUp();
    try stage.idle(7, 9);
    try expectEqual(@as(f32, 0), loudness(&stage.mix));
    try expect(!engine.isSoundPlaying(handle));
    var cursor: ma.ma_uint64 = 0;
    try expectEqual(ma.MA_SUCCESS, ma.ma_sound_get_cursor_in_pcm_frames(engine.one_shots.items[0].sound, &cursor));
    try expectEqual(paused_at, cursor);
}

// A device pulls the mix whenever it likes, also in the middle of all that.
test "while ticks run again nobody hears a sound that rightly ended, nor a bus that is rightly off" {
    var stage = try Alone.init();
    defer stage.deinit();
    const engine = stage.machine.engine;
    const world = &stage.machine.world;
    const speaker = try world.createNamedEntity("Speaker");
    engine.beginTick(0);
    const handle = engine.playOneShot("long.wav", .{});
    const quiet = engine.playOneShot("long.wav", .{ .bus = "ui" });
    const loud = engine.playOneShot("long.wav", .{ .bus = "voice" });
    try world.setComponent(speaker, AudioSource, sourceOf("long.wav"));
    try stage.end();
    for (0..2) |time| {
        if (time == 1) {
            // Put back by hand what a save would.
            try world.setComponent(speaker, AudioSource, sourceOf("long.wav"));
            engine.goBack(1, world);
            try stage.machine.hear(&stage.mix);
            try expectEqual(@as(f32, 0), loudness(&stage.mix));
        }
        engine.beginTick(1);
        world.removeComponent(speaker, AudioSource);
        try expect(engine.stopSound(handle) and engine.setBusPaused("ui", true) and engine.setSoundVolume(loud, 0));
        if (time == 0) try stage.end() else engine.endTick(world);
        // What the tick before had of them is through now.
        try stage.machine.hear(&stage.mix);
        try expectEqual(@as(f32, 0), loudness(&stage.mix));
        engine.caughtUp();
        try stage.machine.hear(&stage.mix);
        try expectEqual(@as(f32, 0), loudness(&stage.mix));
        try expect(engine.isSoundPlaying(quiet));
    }
}

test "a hum and a track that a wrong guess began are silent while the match waits for its next tick" {
    var stage = try Alone.init();
    defer stage.deinit();
    const engine = stage.machine.engine;
    const world = &stage.machine.world;
    try stage.idle(0, 1);
    engine.beginTick(1);
    const speaker = try world.createNamedEntity("Speaker");
    try world.setComponent(speaker, AudioSource, sourceOf("long.wav"));
    const band = try world.createNamedEntity("Band");
    try world.setComponent(band, Music, trackOf("other.wav"));
    components.music_mod.step(world.getComponentMut(band, Music).?, 1.0 / 60.0);
    try stage.end();
    try expect(loudness(&stage.mix) > 0.1 and engine.soundCount() == 1);
    for ([_]Entity{ speaker, band }) |entity| world.destroyEntity(entity);
    engine.goBack(1, world);
    engine.beginTick(1);
    engine.endTick(world);
    engine.caughtUp();
    try expectEqual(@as(usize, 0), engine.kept.items.len);
    try stage.machine.hear(&stage.mix);
    try expectEqual(@as(f32, 0), loudness(stage.mix[in_hand..]));
}

test "a sound that is over is not heard again when a wrong guess lets it go on" {
    var stage = try Alone.init();
    defer stage.deinit();
    const engine = stage.machine.engine;
    engine.beginTick(0);
    const handle = engine.playOneShot("short.wav", .{});
    try stage.end();
    var tick: u64 = 1;
    while (ma.ma_sound_at_end(engine.one_shots.items[0].sound) == 0) : (tick += 1) try stage.idle(tick, tick + 1);
    // It is over, and the mixer has not been looked at since.
    engine.beginTick(tick);
    try expect(engine.setSoundPaused(handle, false));
    try stage.end();
    engine.goBack(tick, &stage.machine.world);
    engine.beginTick(tick);
    engine.endTick(&stage.machine.world);
    engine.caughtUp();
    for (tick + 1..tick + 4) |later| {
        try stage.idle(later, later + 1);
        try expectEqual(@as(f32, 0), loudness(stage.mix[in_hand..]));
        try expect(!engine.isSoundPlaying(handle));
    }
}

test "a sound that is back is where it was over the land, wherever the world's zero went meanwhile" {
    var stage = try Alone.init();
    defer stage.deinit();
    const engine = stage.machine.engine;
    const world = &stage.machine.world;
    engine.beginTick(0);
    const handle = engine.playOneShot("long.wav", .{ .position = math.vec3(1, 0, 0) });
    const moved = engine.playOneShot("long.wav", .{ .position = math.vec3(2, 0, 0) });
    try stage.end();
    // The zero moves in tick 1, and the guess is wrong from tick 2 on.
    engine.beginTick(1);
    engine.shiftOrigin(math.vec3(100, 0, 0));
    try stage.end();
    engine.beginTick(2);
    try expect(engine.stopSound(handle) and engine.setSoundPosition(moved, math.vec3(500, 0, 0)));
    engine.shiftOrigin(math.vec3(0, 0, 100));
    try stage.end();
    // The world that is put back moves the zero back first.
    engine.shiftOrigin(math.vec3(0, 0, -100));
    engine.goBack(2, world);
    engine.beginTick(2);
    engine.endTick(world);
    engine.caughtUp();
    for (engine.one_shots.items, [_]f32{ 101, 102 }) |shot, x| {
        const place = ma.ma_sound_get_position(shot.sound);
        try expectEqual([3]f32{ x, 0, 0 }, .{ place.x, place.y, place.z });
    }
}

test "a bus that a wrong guess paused is heard again, and what the player chose for theirs stands" {
    var stage = try Alone.init();
    defer stage.deinit();
    const engine = stage.machine.engine;
    engine.beginTick(0);
    _ = engine.playOneShot("long.wav", .{});
    try stage.end();
    engine.beginTick(1);
    try expect(engine.setBusPaused("sfx", true) and engine.setBusPaused("master", true));
    try expect(engine.setBusVolume("music", 0.3) and engine.setBusVolume("master", 0.4));
    // A slider on a screen of the game, moved in the same tick.
    try expect(engine.chooseBusVolume("ui", 0.25));
    try stage.end();
    try expectEqual(@as(f32, 0), loudness(&stage.mix));
    // And one in the editor, between two ticks.
    try expect(engine.setBusVolume("voice", 0.75) and engine.setBusPaused("voice", true));
    engine.goBack(1, &stage.machine.world);
    engine.beginTick(1);
    engine.endTick(&stage.machine.world);
    engine.caughtUp();
    try stage.idle(2, 3);
    try expect(loudness(&stage.mix) > 0.1);
    for ([_][]const u8{ "sfx", "music", "ui" }) |bus| try expect(!engine.isBusPaused(bus));
    try expect(engine.isBusPaused("voice"));
    for ([_][]const u8{ "sfx", "music", "ui", "voice", "master" }, [_]f32{ 1, 1, 0.25, 0.75, 1 }) |bus, volume| {
        try expectEqual(volume, engine.busVolume(bus).?);
    }
}

test "a sound kept in silence takes nobody's place, and one that a wrong guess pushed out is back" {
    var stage = try Alone.init();
    defer stage.deinit();
    const engine = stage.machine.engine;
    const most = audio.AudioEngine.max_one_shots;
    engine.beginTick(0);
    var handles: [most]u32 = undefined;
    for (&handles) |*handle| handle.* = engine.playOneShot("long.wav", .{ .volume = 0.01 });
    try stage.end();
    // Ten make room for ten others: nobody has to go for them.
    engine.beginTick(1);
    for (handles[0..10]) |*handle| {
        try expect(engine.stopSound(handle.*));
        handle.* = engine.playOneShot("other.wav", .{ .volume = 0.01 });
    }
    for (handles) |handle| try expect(engine.isSoundPlaying(handle));
    try stage.end();
    try expectEqual(@as(usize, 10), engine.kept.items.len);
    // Three too many push the three oldest out, on a wrong guess.
    engine.beginTick(2);
    for (0..3) |_| _ = engine.playOneShot("short.wav", .{ .volume = 0.01 });
    for (handles[10..13]) |handle| try expect(!engine.isSoundPlaying(handle));
    try expectEqual(most, engine.oneShotCount());
    try stage.end();
    engine.goBack(2, &stage.machine.world);
    engine.beginTick(2);
    // One of them is right, and pushes the oldest out as it did.
    const right = engine.playOneShot("short.wav", .{ .volume = 0.01 });
    engine.endTick(&stage.machine.world);
    engine.caughtUp();
    try expectEqual(most, engine.oneShotCount());
    try expect(!engine.isSoundPlaying(handles[10]) and engine.isSoundPlaying(right));
    for (handles[0..10]) |handle| try expect(engine.isSoundPlaying(handle));
    for (handles[11..]) |handle| try expect(engine.isSoundPlaying(handle));
}

test "a game that plays very many sounds in every tick keeps to the most there may be, however often it goes back" {
    var stage = try Alone.init();
    defer stage.deinit();
    const engine = stage.machine.engine;
    // More in the ticks that run again than starts are remembered.
    const each = 20;
    for (0..40) |tick| {
        if (tick >= 8 and tick % 9 == 0) {
            engine.goBack(tick - 8, &stage.machine.world);
            for (tick - 8..tick) |again| {
                engine.beginTick(again);
                for (0..each) |_| _ = engine.playOneShot("long.wav", .{ .volume = 0.01 });
                engine.endTick(&stage.machine.world);
            }
            engine.caughtUp();
        }
        engine.beginTick(tick);
        for (0..each) |_| _ = engine.playOneShot("long.wav", .{ .volume = 0.01 });
        try stage.end();
        try expect(engine.oneShotCount() <= audio.AudioEngine.max_one_shots);
    }
}

test "outside a tick of a rollback match a sound that ends is gone at once" {
    var stage = try Alone.init();
    defer stage.deinit();
    const engine = stage.machine.engine;
    const world = &stage.machine.world;
    const speaker = try world.createNamedEntity("Speaker");
    // Before a match, between two of its ticks, and after it.
    for (0..3) |when| {
        if (when == 1) {
            engine.beginTick(0);
            try stage.end();
        }
        try world.setComponent(speaker, AudioSource, sourceOf("long.wav"));
        const handle = engine.playOneShot("long.wav", .{});
        engine.update(world, 1.0 / 60.0);
        try expect(engine.stopSound(handle));
        world.removeComponent(speaker, AudioSource);
        engine.update(world, 1.0 / 60.0);
        try expectEqual(@as(usize, 0), engine.kept.items.len);
        try expectEqual(@as(usize, 0), engine.soundCount() + engine.oneShotCount());
        if (when == 1) {
            // What its last tick let go of goes with the match.
            engine.beginTick(1);
            const last_one = engine.playOneShot("long.wav", .{});
            try expect(engine.stopSound(last_one));
            try expectEqual(@as(usize, 1), engine.kept.items.len);
            engine.endMatch();
            try expectEqual(@as(usize, 0), engine.kept.items.len);
        }
    }
}

test "no more sounds are kept than there is room for: the oldest go first" {
    var stage = try Alone.init();
    defer stage.deinit();
    const engine = stage.machine.engine;
    const world = &stage.machine.world;
    engine.beginTick(0);
    const extra = 40;
    var first: Entity = 0;
    for (0..kept.most + extra) |index| {
        const entity = try world.createNamedEntity("Speaker");
        if (index == 0) first = entity;
        try world.setComponent(entity, AudioSource, sourceOf("long.wav"));
    }
    try stage.end();
    for (0..kept.most + extra) |index| {
        // A hundred and more in two ticks.
        if (index % 100 == 0) engine.beginTick(1 + index / 100);
        world.destroyEntity(@intCast(first + index));
        if (index % 100 == 99 or index + 1 == kept.most + extra) try stage.end();
    }
    try expectEqual(kept.most, engine.kept.items.len);
    try expectEqual(@as(usize, 0), engine.soundCount());
    try expectEqual(@as(f32, 0), loudness(stage.mix[in_hand..]));
    engine.goBack(1, world);
    try expectEqual(kept.most, engine.soundCount());
    engine.beginTick(1);
    engine.endTick(&stage.machine.world);
    engine.caughtUp();
}
