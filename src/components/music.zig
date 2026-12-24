//! **Music** — the track under the game, with fades that are numbers.
//!
//! One component, usually on the scene's `Game` entity: name a file, and it
//! fades in. Change `track` while it is playing and the two **crossfade** — the
//! old one is still audible while the new one comes up, which is the difference
//! between a game and a slideshow. Set `playing` false and it fades out instead
//! of stopping mid-bar.
//!
//! **The fade is arithmetic in the component, not state inside the mixer.**
//! `gain` (this track) and `previous_gain` (the one it is replacing) are plain
//! runtime numbers this file computes in the behaviour phase; `audio/engine.zig`
//! reads them each frame and sets two `ma_sound` volumes. That is why a fade can
//! be tested headless with no audio device at all, why it is in the state
//! digest's blast radius the same way every other behaviour is, and why the
//! editor's status strip can show "music: theme.ogg at 60 %" without asking
//! miniaudio anything.
//!
//! Both tracks go through the bus named by `bus` (`music` by default), so the
//! player's music slider is one `set_bus_volume` away (docs/AUDIO.md → "Buses").
const std = @import("std");
const component_meta = @import("../ecs/component_meta.zig");
const world_mod = @import("../ecs/world.zig");
const sparse_set = @import("../ecs/sparse_set.zig");
const reactions = @import("reactions.zig");

pub const FieldDescriptor = component_meta.FieldDescriptor;
pub const World = world_mod.World;
pub const Entity = sparse_set.Entity;

/// Longest track path.
pub const max_track_len: usize = 127;
/// Longest bus name.
pub const max_bus_len: usize = 15;

pub const Music = struct {
    /// The file to play, project-relative (`assets/music/theme.ogg`). Changing
    /// it while playing crossfades.
    track: [max_track_len + 1]u8 = @splat(0),
    track_len: u8 = 0,
    /// Linear gain once it is fully faded in.
    volume: f32 = 1,
    /// Start again at the end.
    looping: bool = true,
    /// Seconds to come up, and to cross over an old track.
    fade_in: f32 = 1,
    /// Seconds to go down when `playing` is turned off.
    fade_out: f32 = 1,
    /// Off fades the track out and leaves it silent.
    playing: bool = true,
    /// Which mix bus it goes through.
    bus: [max_bus_len + 1]u8 = component_meta.fixedString(max_bus_len + 1, "music"),
    bus_len: u8 = 5,

    /// Runtime only (never serialised): 0 … 1 across the fade of `track`.
    gain: f32 = 0,
    /// Runtime only: the track being faded out under the new one.
    previous: [max_track_len + 1]u8 = @splat(0),
    previous_len: u8 = 0,
    /// Runtime only: 0 … 1 of the outgoing track.
    previous_gain: f32 = 0,
    /// Runtime only: the track `gain` belongs to, so a change starts a fade.
    active: [max_track_len + 1]u8 = @splat(0),
    active_len: u8 = 0,
    /// Runtime only: steps this track still goes quiet for, asked again every
    /// step by the time line whose own music plays over it, and how much of it
    /// is heard meanwhile.
    quiet_steps: u8 = 0,
    heard: f32 = 1,

    /// The track asked for.
    pub fn getTrack(self: *const Music) []const u8 {
        return self.track[0..self.track_len];
    }

    /// Ask for another track; one longer than there is room for is cut.
    pub fn setTrack(self: *Music, path: []const u8) void {
        const length = @min(path.len, max_track_len);
        self.track = @splat(0);
        @memcpy(self.track[0..length], path[0..length]);
        self.track_len = @intCast(length);
    }

    /// The track currently being faded in or held.
    pub fn getActive(self: *const Music) []const u8 {
        return self.active[0..self.active_len];
    }

    /// The track being faded out under it ("" when there is none).
    pub fn getPrevious(self: *const Music) []const u8 {
        return self.previous[0..self.previous_len];
    }

    /// The bus both go through.
    pub fn getBus(self: *const Music) []const u8 {
        return self.bus[0..self.bus_len];
    }

    /// What the mixer should set the active track's volume to right now.
    pub fn activeVolume(self: *const Music) f32 {
        return self.gain * self.volume * self.heard;
    }

    /// ...and the outgoing one's.
    pub fn previousVolume(self: *const Music) f32 {
        return self.previous_gain * self.volume * self.heard;
    }
};

pub const fields = [_]FieldDescriptor{
    .{ .name = "track", .display_name = "Track", .field_type = .string, .len_field = "track_len", .tooltip = "The file to play, project-relative. Changing it while playing crossfades." },
    .{ .name = "volume", .display_name = "Volume", .field_type = .float, .min = 0.0, .max = 4.0, .speed = 0.01, .tooltip = "Linear gain once it is fully faded in." },
    .{ .name = "looping", .display_name = "Looping", .field_type = .bool, .tooltip = "Start again at the end." },
    .{ .name = "fade_in", .display_name = "Fade In", .field_type = .float, .min = 0.0, .max = 60.0, .speed = 0.05, .tooltip = "Seconds to come up, and to cross over an old track." },
    .{ .name = "fade_out", .display_name = "Fade Out", .field_type = .float, .min = 0.0, .max = 60.0, .speed = 0.05, .tooltip = "Seconds to go down when Playing is turned off." },
    .{ .name = "playing", .display_name = "Playing", .field_type = .bool, .tooltip = "Off fades the track out and leaves it silent." },
    .{ .name = "bus", .display_name = "Bus", .field_type = .string, .len_field = "bus_len", .tooltip = "Which mix bus it goes through (music by default)." },
};

pub const meta = component_meta.describe(Music, .{
    .name = "Music",
    .category = "Audio",
    .description = "The background track, with fade in, fade out and a crossfade when the track changes.",
    .also = "song soundtrack sound",
}, &fields);

/// Move every fade on by `dt`.
pub fn tick(ctx: *reactions.Context, dt: f32) void {
    if (dt <= 0) return;
    for (ctx.world.entitiesWith(Music)) |entity| {
        const music = ctx.world.getComponentMut(entity, Music) orelse continue;
        var before: [max_track_len]u8 = undefined;
        const before_len = music.active_len;
        @memcpy(before[0..before_len], music.active[0..before_len]);
        step(music, dt);
        // A track that became the active one this step has started.
        const started = music.active_len != 0 and !std.mem.eql(u8, before[0..before_len], music.getActive());
        if (started) {
            if (ctx.music_started) |hook| hook.call(hook.ctx, ctx.world, entity, music.getActive(), music.getBus());
        }
    }
}

/// One music player. Split out so a test can drive it with no world at all.
pub fn step(music: *Music, dt: f32) void {
    const wanted = music.getTrack();
    if (music.playing and !std.mem.eql(u8, wanted, music.getActive())) {
        // A new track: whatever was playing starts on its way out under it.
        if (music.active_len != 0 and music.gain > 0) {
            @memcpy(music.previous[0..music.active_len], music.active[0..music.active_len]);
            music.previous_len = music.active_len;
            music.previous_gain = music.gain;
        }
        const copy_len = @min(wanted.len, max_track_len);
        @memcpy(music.active[0..copy_len], wanted[0..copy_len]);
        @memset(music.active[copy_len..], 0);
        music.active_len = @intCast(copy_len);
        music.gain = 0;
    }

    const rising = music.playing and music.active_len != 0;
    const window = if (rising) music.fade_in else music.fade_out;
    const target: f32 = if (rising) 1 else 0;
    music.gain = ramp(music.gain, target, window, dt);

    // The outgoing track always crosses over the incoming one's window: a
    // crossfade is one shape, not two independent ones.
    if (music.previous_gain > 0) {
        music.previous_gain = ramp(music.previous_gain, 0, music.fade_in, dt);
        if (music.previous_gain <= 0) {
            music.previous_len = 0;
            @memset(music.previous[0..], 0);
        }
    }
    music.heard = ramp(music.heard, if (music.quiet_steps > 0) 0 else 1, quiet_window, dt);
    music.quiet_steps -|= 1;
    // Silence means nothing is playing: forget the track so turning `playing`
    // back on fades in from the start again.
    if (!music.playing and music.gain <= 0) music.active_len = 0;
}

/// Seconds a track takes to go quiet under a time line's music, and to come back.
const quiet_window: f32 = 1;

/// Move `value` towards `target` over `window` seconds. A window of 0 snaps,
/// which is what "no fade" means.
fn ramp(value: f32, target: f32, window: f32, dt: f32) f32 {
    if (window <= 0) return target;
    const stride = dt / window;
    if (value < target) return @min(target, value + stride);
    if (value > target) return @max(target, value - stride);
    return target;
}

test {
    std.testing.refAllDecls(@This());
    _ = @import("music_tests.zig");
}
