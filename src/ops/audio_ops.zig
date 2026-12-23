//! **The Session's sound** (docs/AUDIO.md): what the scripts, the reactions
//! and the physics kit play, the occlusion ray the mixer asks for, the
//! `play_sound` op, the buses and the project's audio settings. `Session`
//! wires the ops into its vtable.
const std = @import("std");
const api = @import("api.zig");
const ops_mod = @import("ops.zig");
const math = @import("../math/vec.zig");
const world_mod = @import("../ecs/world.zig");
const World = world_mod.World;
const physics = @import("../physics/physics.zig");
const audio_mod = @import("../audio/audio.zig");
const audio_buses = @import("../audio/buses.zig");
const read_aloud_ops = @import("read_aloud_ops.zig");
const subtitle_ops = @import("subtitle_ops.zig");
const Entity = api.Entity;
const Allocator = std.mem.Allocator;
const log = @import("../util/log.zig").scoped(.ops);

const Session = ops_mod.Session;

fn from(ctx: *anyopaque) *Session {
    return @ptrCast(@alignCast(ctx));
}

/// Log the detail of a failure and return its `api.Error`.
fn fail(comptime what: []const u8, detail: anytype, mapped: api.Error) api.Error {
    log.err(what ++ ": {s}", .{detail});
    return mapped;
}

/// Cut every sound. Same reason as `resetPhysics`: the world the sounds
/// were built from is about to be replaced, so they describe entities that
/// will not exist. The next `update` rebuilds from whatever the world holds
/// then — and a scene that stops has to fall silent immediately, or a
/// looping ambience outlives the Stop button.
pub fn stopAudio(self: *Session) void {
    if (self.audio) |sound| sound.stopAll();
    subtitle_ops.clear(self);
    read_aloud_ops.clear(self);
}

/// **Audio occlusion's question, answered by physics** (docs/AUDIO.md ->
/// "Occlusion"): is anything solid between the listener and this sound?
/// A hook, so the mixer never imports the simulation; with none (stopped:
/// no bodies; or no physics at all) nothing ever blocks.
pub fn audioOccluder(self: *Session) audio_mod.engine.Occluder {
    return .{ .ctx = self, .blocked = occlusionBlocked };
}

fn occlusionBlocked(ctx: *anyopaque, start: math.Vec, end: math.Vec, source: Entity, listener: Entity) bool {
    const self = from(ctx);
    const simulation = self.physics orelse return false;
    return simulation.lineBlocked(start, end, source, listener);
}

/// The physics kit's impact sounds (docs/PHYSICS.md -> "Impact audio"),
/// through the same op: spatialised at the contact point, on the
/// component's bus.
pub fn playKitSound(ctx: *anyopaque, request: physics.kit.SoundRequest) void {
    const self = from(ctx);
    subtitle_ops.heard(self, request.clip, .{ .at = .{ request.position[0], request.position[1], request.position[2] } }, null);
    startSound(self, .{
        .clip = request.clip,
        .volume = request.volume,
        .pitch = request.pitch,
        .bus = request.bus,
        .position = .{ request.position[0], request.position[1], request.position[2] },
    }) catch |err| {
        log.warn("impact: cannot play \"{s}\" ({s})", .{ request.clip, @errorName(err) });
    };
}

/// A `play_sound` reaction, through the same op a script's
/// `zigame.audio.play` and the CLI's `zigame sound` take.
pub fn playReactionSound(ctx: *anyopaque, clip: []const u8, volume: f32) void {
    const self = from(ctx);
    subtitle_ops.heard(self, clip, .nowhere, null);
    startSound(self, .{ .clip = clip, .volume = volume }) catch |err| {
        log.warn("reaction: cannot play \"{s}\" ({s})", .{ clip, @errorName(err) });
    };
}

/// `zigame.input.rumble`: the binding has already judged the numbers.
/// A `Music` track that started, as an `audio_play` row about its entity
/// marked `"music": true` — so "is there music" has the same answer as
/// "does every pickup make a sound" (docs/TESTING.md -> "Event trace").
pub fn noteMusicStarted(ctx: *anyopaque, world: *const World, entity: Entity, track: []const u8, bus: []const u8) void {
    const self = from(ctx);
    const name = world.getName(entity) orelse "";
    self.event_log.recordFmt(.audio_play, entity, name, "{{\"clip\":{f},\"bus\":{f},\"music\":true}}", .{
        std.json.fmt(track, .{}), std.json.fmt(bus, .{}),
    });
    subtitle_ops.heard(self, track, .nowhere, entity);
}

/// A script's one-shot as an `audio_play` row about its entity — the
/// detail the `play_sound` op writes, plus `"missing":true` when the clip
/// is not in the project, so a play test counting rows cannot pass on a
/// sound nobody heard (a typo is otherwise one log line and silence).
pub fn scriptSound(ctx: *anyopaque, entity: ?Entity, clip: []const u8, bus: []const u8) void {
    const self = from(ctx);
    const name = if (entity) |value| self.world.getName(value) orelse "" else "";
    const missing = missing: {
        const absolute = self.project.resolve(self.allocator, clip) catch break :missing true;
        defer self.allocator.free(absolute);
        std.Io.Dir.cwd().access(self.io, absolute, .{}) catch break :missing true;
        break :missing false;
    };
    self.event_log.recordFmt(.audio_play, entity, name, "{{\"clip\":{f},\"bus\":{f}{s}}}", .{
        std.json.fmt(clip, .{}), std.json.fmt(bus, .{}), if (missing) ",\"missing\":true" else "",
    });
}

/// The `getAudioSettings` op: `Session.ops()` calls it through the vtable.
pub fn opGetAudioSettings(ctx: *anyopaque, allocator: Allocator) api.Error![]u8 {
    const self = from(ctx);
    const bytes = self.project.readFile(allocator, "project.json", 1 << 20) catch return error.IoFailed;
    defer allocator.free(bytes);
    const parsed = @import("../project/manifest.zig").parse(allocator, bytes) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.InvalidField,
    };
    defer parsed.deinit();
    return audio_buses.settingsJson(allocator, parsed.value.audio orelse .{}) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.InvalidField,
    };
}

/// The `setAudioSettings` op: `Session.ops()` calls it through the vtable.
pub fn opSetAudioSettings(ctx: *anyopaque, json: []const u8) api.Error!void {
    const self = from(ctx);
    if (self.play_state != .stopped) return error.PlayInProgress;
    const patch = @import("../project/audio_settings.zig").manifestPatch(self.allocator, json) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => fail("set_audio_settings", "expected a buses object", error.InvalidField),
    };
    defer self.allocator.free(patch);
    const candidate = self.project.manifestWithPatch(self.allocator, patch) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.InvalidManifest, error.InvalidManifestKey => error.InvalidField,
        else => error.IoFailed,
    };
    defer self.allocator.free(candidate);
    const parsed = @import("../project/manifest.zig").parse(self.allocator, candidate) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => fail("set_audio_settings", "invalid bus names, gains or bus count", error.InvalidField),
    };
    defer parsed.deinit();
    const buses = audio_buses.fromSettings(parsed.value.audio orelse .{}) catch return error.InvalidField;
    const replacement = prepareAudio(self, buses) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => fail("set_audio_settings", "could not prepare the mixer", error.NotSupported),
    };
    errdefer replacement.destroy();
    self.project.replaceManifest(candidate) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.InvalidManifest => error.InvalidField,
        else => error.IoFailed,
    };
    installAudio(self, replacement);
}

/// **A mixer for `buses`** in the mode, sample rate and channels of the
/// one running now — the host's choice of device carries over. Not yet
/// the session's: `installAudio` swaps it in. What `set_audio_settings`
/// and a hand edit of `project.json` (`hot_reload_ops`) both make.
pub fn prepareAudio(self: *Session, buses: audio_buses.Table) !*audio_mod.AudioEngine {
    const previous = self.audio;
    return audio_mod.AudioEngine.create(self.allocator, .{
        .project_dir = self.project.root,
        .buses = buses,
        .mode = if (previous) |sound| sound.mode else self.audio_mode,
        .sample_rate = if (previous) |sound| sound.sampleRate() else 48_000,
        .channels = if (previous) |sound| sound.channels() else 2,
    });
}

/// Make `replacement` the session's mixer (the scripts' too) and destroy
/// the one it replaces. Stopped only, like every caller.
pub fn installAudio(self: *Session, replacement: *audio_mod.AudioEngine) void {
    const previous = self.audio;
    self.audio = replacement;
    if (self.scripts) |scripts| scripts.audio = replacement;
    if (previous) |sound| sound.destroy();
}

/// Fire-and-forget one shot, the third door onto `zigame.audio.play`
/// (docs/AUDIO.md → "The Lua surface"). The engine itself never fails a
/// frame over sound — a bad clip is one log line and silence — but a caller
/// that named one file deserves to be told, so everything is checked here
/// before the mixer is asked: the bus name, the numbers, and that the file
/// is really there.
pub fn opPlaySound(ctx: *anyopaque, request: api.PlaySoundRequest) api.Error!void {
    const self = from(ctx);
    try startSound(self, request);
    subtitle_ops.heard(self, request.clip, if (request.position) |at| .{ .at = at } else .nowhere, null);
}

fn startSound(self: *Session, request: api.PlaySoundRequest) api.Error!void {
    const sound = self.audio orelse return fail("play_sound", "this session has no audio engine", error.NotSupported);
    if (request.clip.len == 0) return fail("play_sound", "clip is empty", error.InvalidField);
    if (sound.busVolume(request.bus) == null) {
        return fail("play_sound: no bus called", request.bus, error.InvalidField);
    }
    if (!std.math.isFinite(request.volume) or request.volume < 0) {
        return fail("play_sound", "volume is a linear gain: 0 or more", error.InvalidField);
    }
    if (!std.math.isFinite(request.pitch) or request.pitch <= 0) {
        return fail("play_sound", "pitch is a ratio: greater than 0", error.InvalidField);
    }

    const absolute = try self.resolveInside(request.clip);
    defer self.allocator.free(absolute);
    std.Io.Dir.cwd().access(self.io, absolute, .{}) catch {
        return fail("play_sound: no such clip", request.clip, error.NotFound);
    };

    _ = sound.playOneShot(request.clip, .{
        .volume = request.volume,
        .pitch = request.pitch,
        .bus = request.bus,
        .position = if (request.position) |at| math.Vec{ at[0], at[1], at[2], 0 } else null,
    });
    self.event_log.recordFmt(.audio_play, null, "", "{{\"clip\":{f},\"bus\":{f}}}", .{ std.json.fmt(request.clip, .{}), std.json.fmt(request.bus, .{}) });
    if (request.position) |at| {
        log.info("sound started: {s} ({s} bus, volume {d:.2}, pitch {d:.2}, at {d:.2} {d:.2} {d:.2})", .{
            request.clip, request.bus, request.volume, request.pitch, at[0], at[1], at[2],
        });
    } else {
        log.info("sound started: {s} ({s} bus, volume {d:.2}, pitch {d:.2})", .{
            request.clip, request.bus, request.volume, request.pitch,
        });
    }
}

/// `set_bus_volume`: the player's mixer slider (docs/AUDIO.md -> "Buses").
/// It lasts as long as the session; `project.json` says where a bus starts.
pub fn opSetBusVolume(ctx: *anyopaque, request: api.SetBusVolumeRequest) api.Error!void {
    const self = from(ctx);
    const sound = self.audio orelse return fail("set_bus_volume", "this session has no audio engine", error.NotSupported);
    if (!std.math.isFinite(request.volume) or request.volume < 0) {
        return fail("set_bus_volume", "volume is a linear gain: 0 or more", error.InvalidField);
    }
    if (!sound.setBusVolume(request.bus, request.volume)) {
        return fail("set_bus_volume: no bus called", request.bus, error.NotFound);
    }
    log.info("bus {s} = {d}", .{ request.bus, request.volume });
}

/// `get_buses`: every strip and where its slider is.
pub fn opGetBuses(ctx: *anyopaque, allocator: Allocator) api.Error![]api.BusVolume {
    const self = from(ctx);
    const sound = self.audio orelse return allocator.alloc(api.BusVolume, 0);
    const list = sound.busList();
    var out = try allocator.alloc(api.BusVolume, list.len + 1);
    var filled: usize = 0;
    errdefer {
        for (out[0..filled]) |row| allocator.free(row.name);
        allocator.free(out);
    }
    // `master` first: it is the one that turns everything down.
    const master = sound.masterLevel();
    out[0] = .{ .name = try allocator.dupe(u8, audio_buses.master_name), .volume = sound.masterVolume(), .rms = master.rms, .peak = master.peak };
    filled = 1;
    for (list, 0..) |bus, index| {
        // The strip's meter (docs/AUDIO.md -> "Meters"), as the mix left it.
        const level = sound.busLevel(bus.getName()) orelse audio_mod.Level{};
        out[index + 1] = .{ .name = try allocator.dupe(u8, bus.getName()), .volume = bus.volume, .rms = level.rms, .peak = level.peak };
        filled = index + 2;
    }
    return out;
}

/// Free a `get_buses` result.
pub fn freeBuses(allocator: Allocator, list: []api.BusVolume) void {
    for (list) |row| allocator.free(row.name);
    allocator.free(list);
}
