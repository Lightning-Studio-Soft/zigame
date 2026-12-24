//! **zigame's own miniaudio nodes** (docs/AUDIO.md → "Meters", "Reverb
//! zones", "Occlusion"): small effects written in Zig and hung in
//! miniaudio's node graph between the mix groups and the output.
//!
//! - `Meter` — a pass-through that measures what goes through it: RMS and peak
//!   over a fixed window, published for any thread to read. One per bus and one
//!   for the whole mix.
//! - `Reverb` — Freeverb (8 lowpass-feedback combs and 4 allpasses per
//!   channel, Jezar's tunings) with a wet level, room size and damping the game
//!   thread moves. At wet 0 it is a bit-exact copy of its input.
//! - `Lowpass` — two cascaded one-pole low-passes with a cutoff the game thread
//!   moves (what an occluded sound is heard through). Wide open it is a
//!   bit-exact copy too.
//! - `Weather` — the only one that has nothing going in: what the weather
//!   sounds like, made as it is heard. There only in a scene with a `Weather`.
//!
//! **Threads.** miniaudio calls `process` on the audio thread when a device is
//! open and inside `readFrames` otherwise; the game thread only ever writes a
//! target through an atomic and reads a published number through an atomic.
//! Everything the process callback keeps for itself is touched by it alone.
//!
//! **Layout.** Each node is a Zig struct holding the translated
//! `ma_node_base` as `base`, and miniaudio is handed `&node.base`, so its casts
//! to `ma_node_base*` land exactly there wherever Zig put the field; the
//! callback finds its struct again with `@fieldParentPtr`. `engine.assertLayout` compares that
//! struct's Zig size with the C compiler's (`zg_ma_sizeof_node_base`), the same
//! guard the engine and sound structs have: translate-c drops `_Alignas`.
const std = @import("std");
const ma = @import("miniaudio");
const weather_sound = @import("../sound_design/weather_sound.zig");

/// The callback shape miniaudio's `ma_node_vtable.onProcess` wants.
const ProcessFn = fn (?*ma.ma_node, [*c][*c]const f32, [*c]ma.ma_uint32, [*c][*c]f32, [*c]ma.ma_uint32) callconv(.c) void;

/// `f32` through an atomic `u32`, for the one-writer one-reader numbers.
const AtomicFloat = struct {
    bits: std.atomic.Value(u32) = .init(0),

    fn store(self: *AtomicFloat, value: f32) void {
        self.bits.store(@bitCast(value), .release);
    }

    fn load(self: *const AtomicFloat) f32 {
        return @bitCast(self.bits.load(.acquire));
    }
};

/// Initialise `base` as a node with one input and one output bus of
/// `channels`, on `graph`, driven by `vtable`.
fn initBase(graph: [*c]ma.ma_node_graph, base: *ma.ma_node_base, vtable: *const ma.ma_node_vtable, channels: *const u32) bool {
    var config = ma.ma_node_config_init();
    config.vtable = vtable;
    config.pInputChannels = channels;
    config.pOutputChannels = channels;
    return ma.ma_node_init(graph, &config, null, @ptrCast(base)) == ma.MA_SUCCESS;
}

/// Whether what a node puts out is heard from its next sample on. It goes on
/// all the same, and no volume set on it is touched.
pub fn setHeard(node: *ma.ma_node, heard: bool) void {
    _ = ma.ma_node_set_output_bus_volume(node, 0, if (heard) 1 else 0);
}

/// The Zig node a miniaudio node pointer belongs to.
fn owner(comptime Node: type, node: ?*ma.ma_node) *Node {
    const base: *ma.ma_node_base = @ptrCast(@alignCast(node.?));
    return @alignCast(@fieldParentPtr("base", base));
}

// ─── Meter ──────────────────────────────────────────────────────────────────

/// What a meter read last: root-mean-square and peak over one window, as
/// linear amplitudes (1 is full scale), over every channel.
pub const Level = struct {
    rms: f32 = 0,
    peak: f32 = 0,
};

/// A pass-through that measures the signal in windows of `window_frames`.
pub const Meter = struct {
    base: ma.ma_node_base = .{},
    channels: u32,
    window_frames: u32,
    /// Audio thread only: the window being summed.
    sum_squares: f64 = 0,
    window_peak: f32 = 0,
    window_filled: u32 = 0,
    /// Published at the end of every window.
    rms: AtomicFloat = .{},
    peak: AtomicFloat = .{},
    /// How many windows have been published (tests wait for one).
    windows: std.atomic.Value(u32) = .init(0),

    const vtable = ma.ma_node_vtable{
        .onProcess = process,
        .onGetRequiredInputFrameCount = null,
        .inputBusCount = 1,
        .outputBusCount = 1,
        // Called with silence when nothing is playing, so a meter falls to 0
        // instead of freezing on the last sound it heard.
        .flags = ma.MA_NODE_FLAG_CONTINUOUS_PROCESSING,
    };

    /// Make a meter on `graph` (heap: miniaudio keeps its address).
    pub fn create(allocator: std.mem.Allocator, graph: [*c]ma.ma_node_graph, channels: u32, window_frames: u32) !*Meter {
        const self = try allocator.create(Meter);
        errdefer allocator.destroy(self);
        self.* = .{ .channels = channels, .window_frames = @max(window_frames, 1) };
        if (!initBase(graph, &self.base, &vtable, &self.channels)) return error.AudioInitFailed;
        return self;
    }

    /// Detach and free it (whatever feeds it must be detached or gone).
    pub fn destroy(self: *Meter, allocator: std.mem.Allocator) void {
        ma.ma_node_uninit(@ptrCast(&self.base), null);
        allocator.destroy(self);
    }

    /// The node miniaudio attaches to and from.
    pub fn node(self: *Meter) *ma.ma_node {
        return @ptrCast(&self.base);
    }

    /// The last published window.
    pub fn level(self: *const Meter) Level {
        return .{ .rms = self.rms.load(), .peak = self.peak.load() };
    }

    /// Windows published so far.
    pub fn windowCount(self: *const Meter) u32 {
        return self.windows.load(.acquire);
    }

    fn process(node_ptr: ?*ma.ma_node, frames_in: [*c][*c]const f32, count_in: [*c]ma.ma_uint32, frames_out: [*c][*c]f32, count_out: [*c]ma.ma_uint32) callconv(.c) void {
        _ = count_in;
        const self = owner(Meter, node_ptr);
        const frames: usize = count_out[0];
        const channel_count: usize = self.channels;
        const output = frames_out[0][0 .. frames * channel_count];
        const input_ptr = frames_in[0];
        if (input_ptr == null) {
            @memset(output, 0);
        } else {
            @memcpy(output, input_ptr[0 .. frames * channel_count]);
        }
        var frame: usize = 0;
        while (frame < frames) : (frame += 1) {
            for (output[frame * channel_count ..][0..channel_count]) |sample| {
                self.sum_squares += @as(f64, sample) * @as(f64, sample);
                self.window_peak = @max(self.window_peak, @abs(sample));
            }
            self.window_filled += 1;
            if (self.window_filled >= self.window_frames) self.publish();
        }
    }

    fn publish(self: *Meter) void {
        const count: f64 = @floatFromInt(@as(u64, self.window_filled) * self.channels);
        self.rms.store(@floatCast(@sqrt(self.sum_squares / @max(count, 1))));
        self.peak.store(self.window_peak);
        _ = self.windows.fetchAdd(1, .acq_rel);
        self.sum_squares = 0;
        self.window_peak = 0;
        self.window_filled = 0;
    }
};

// ─── Reverb ─────────────────────────────────────────────────────────────────

/// What a reverb zone asks of the room: how much of the reverb is heard and
/// what kind of room it is. All 0 … 1.
pub const RoomSettings = struct {
    wet: f32 = 0,
    room_size: f32 = 0.5,
    damping: f32 = 0.5,
};

/// Freeverb's tunings at 44.1 kHz (Jezar at Dreampoint, public domain).
const comb_tunings = [_]u32{ 1116, 1188, 1277, 1356, 1422, 1491, 1557, 1617 };
const allpass_tunings = [_]u32{ 556, 441, 341, 225 };
const stereo_spread: u32 = 23;
const fixed_gain: f32 = 0.015;
const allpass_feedback: f32 = 0.5;
const combs = comb_tunings.len;
const allpasses = allpass_tunings.len;

/// One feedback comb with a one-pole low-pass in its loop.
const Comb = struct {
    buffer: []f32,
    index: usize = 0,
    filter_store: f32 = 0,

    fn step(self: *Comb, input: f32, feedback: f32, damp1: f32, damp2: f32) f32 {
        const output = self.buffer[self.index];
        self.filter_store = output * damp2 + self.filter_store * damp1;
        self.buffer[self.index] = input + self.filter_store * feedback;
        self.index += 1;
        if (self.index == self.buffer.len) self.index = 0;
        return output;
    }
};

const Allpass = struct {
    buffer: []f32,
    index: usize = 0,

    fn step(self: *Allpass, input: f32) f32 {
        const buffered = self.buffer[self.index];
        const output = -input + buffered;
        self.buffer[self.index] = input + buffered * allpass_feedback;
        self.index += 1;
        if (self.index == self.buffer.len) self.index = 0;
        return output;
    }
};

/// Freeverb over a stereo signal, dry always 1: the zones ADD the room.
pub const Reverb = struct {
    base: ma.ma_node_base = .{},
    channels: u32,
    /// One allocation for every delay line.
    storage: []f32,
    comb_left: [combs]Comb = undefined,
    comb_right: [combs]Comb = undefined,
    allpass_left: [allpasses]Allpass = undefined,
    allpass_right: [allpasses]Allpass = undefined,
    /// Set by the game thread.
    target_wet: AtomicFloat = .{},
    target_room: AtomicFloat = .{},
    target_damping: AtomicFloat = .{},
    /// Audio thread only.
    wet: f32 = 0,
    room: f32 = 0.5,
    damping: f32 = 0.5,
    /// The delay lines hold nothing (so bypass needs no clearing).
    silent: bool = true,

    const vtable = ma.ma_node_vtable{
        .onProcess = process,
        .onGetRequiredInputFrameCount = null,
        .inputBusCount = 1,
        .outputBusCount = 1,
        .flags = ma.MA_NODE_FLAG_CONTINUOUS_PROCESSING,
    };

    /// Make a reverb for `sample_rate` on `graph`. Stereo only; with any
    /// other channel count it is a plain pass-through.
    pub fn create(allocator: std.mem.Allocator, graph: [*c]ma.ma_node_graph, channels: u32, sample_rate: u32) !*Reverb {
        const scale = @as(f32, @floatFromInt(sample_rate)) / 44100.0;
        var total: usize = 0;
        var comb_lengths: [2][combs]usize = undefined;
        var allpass_lengths: [2][allpasses]usize = undefined;
        for (0..2) |side| {
            const spread: u32 = if (side == 1) stereo_spread else 0;
            for (comb_tunings, 0..) |tuning, index| {
                comb_lengths[side][index] = @max(1, @as(usize, @intFromFloat(@round(@as(f32, @floatFromInt(tuning + spread)) * scale))));
                total += comb_lengths[side][index];
            }
            for (allpass_tunings, 0..) |tuning, index| {
                allpass_lengths[side][index] = @max(1, @as(usize, @intFromFloat(@round(@as(f32, @floatFromInt(tuning + spread)) * scale))));
                total += allpass_lengths[side][index];
            }
        }
        const self = try allocator.create(Reverb);
        errdefer allocator.destroy(self);
        const storage = try allocator.alloc(f32, total);
        errdefer allocator.free(storage);
        @memset(storage, 0);
        self.* = .{ .channels = channels, .storage = storage };
        var cursor: usize = 0;
        for (0..combs) |index| {
            self.comb_left[index] = .{ .buffer = storage[cursor..][0..comb_lengths[0][index]] };
            cursor += comb_lengths[0][index];
            self.comb_right[index] = .{ .buffer = storage[cursor..][0..comb_lengths[1][index]] };
            cursor += comb_lengths[1][index];
        }
        for (0..allpasses) |index| {
            self.allpass_left[index] = .{ .buffer = storage[cursor..][0..allpass_lengths[0][index]] };
            cursor += allpass_lengths[0][index];
            self.allpass_right[index] = .{ .buffer = storage[cursor..][0..allpass_lengths[1][index]] };
            cursor += allpass_lengths[1][index];
        }
        self.target_room.store(0.5);
        self.target_damping.store(0.5);
        if (!initBase(graph, &self.base, &vtable, &self.channels)) return error.AudioInitFailed;
        return self;
    }

    /// Detach and free it and its delay lines.
    pub fn destroy(self: *Reverb, allocator: std.mem.Allocator) void {
        ma.ma_node_uninit(@ptrCast(&self.base), null);
        allocator.free(self.storage);
        allocator.destroy(self);
    }

    /// The node miniaudio attaches to and from.
    pub fn node(self: *Reverb) *ma.ma_node {
        return @ptrCast(&self.base);
    }

    /// What the room should sound like from now on (the game thread). The
    /// wet level glides there over one processed block; the room and the
    /// damping change at once.
    pub fn setRoom(self: *Reverb, settings: RoomSettings) void {
        self.target_wet.store(std.math.clamp(settings.wet, 0, 1));
        self.target_room.store(std.math.clamp(settings.room_size, 0, 1));
        self.target_damping.store(std.math.clamp(settings.damping, 0, 1));
    }

    /// The wet level the audio thread last reached (tests).
    pub fn currentWet(self: *const Reverb) f32 {
        return self.wet;
    }

    fn process(node_ptr: ?*ma.ma_node, frames_in: [*c][*c]const f32, count_in: [*c]ma.ma_uint32, frames_out: [*c][*c]f32, count_out: [*c]ma.ma_uint32) callconv(.c) void {
        _ = count_in;
        const self = owner(Reverb, node_ptr);
        const frames: usize = count_out[0];
        const channel_count: usize = self.channels;
        const output = frames_out[0][0 .. frames * channel_count];
        const input_ptr = frames_in[0];
        if (input_ptr == null) @memset(output, 0) else @memcpy(output, input_ptr[0 .. frames * channel_count]);

        const target = self.target_wet.load();
        // Wet 0 and staying there: the dry signal, bit for bit, and the tail
        // forgotten once so a later zone starts from a quiet room.
        if (target == 0 and self.wet == 0) {
            if (!self.silent) {
                @memset(self.storage, 0);
                for (&self.comb_left) |*comb| comb.filter_store = 0;
                for (&self.comb_right) |*comb| comb.filter_store = 0;
                self.silent = true;
            }
            return;
        }
        if (channel_count != 2 or frames == 0) {
            self.wet = target;
            return;
        }
        self.silent = false;
        self.room = self.target_room.load();
        self.damping = self.target_damping.load();
        const feedback = self.room * 0.28 + 0.7;
        const damp1 = self.damping * 0.4;
        const damp2 = 1 - damp1;
        const start_wet = self.wet;
        const glide = (target - start_wet) / @as(f32, @floatFromInt(frames));
        var frame: usize = 0;
        while (frame < frames) : (frame += 1) {
            const wet = start_wet + glide * @as(f32, @floatFromInt(frame + 1));
            const left_in = output[frame * 2];
            const right_in = output[frame * 2 + 1];
            const mono = (left_in + right_in) * fixed_gain;
            var left: f32 = 0;
            var right: f32 = 0;
            for (&self.comb_left) |*comb| left += comb.step(mono, feedback, damp1, damp2);
            for (&self.comb_right) |*comb| right += comb.step(mono, feedback, damp1, damp2);
            for (&self.allpass_left) |*allpass| left = allpass.step(left);
            for (&self.allpass_right) |*allpass| right = allpass.step(right);
            // Freeverb's width 1: each side hears its own tail. `wet` is
            // scaled by Freeverb's own wet factor (3) so 1 is a big room.
            output[frame * 2] = left_in + left * wet * 3;
            output[frame * 2 + 1] = right_in + right * wet * 3;
        }
        self.wet = target;
    }
};

// ─── Low-pass ───────────────────────────────────────────────────────────────

/// Two cascaded one-pole low-passes (12 dB per octave) with a movable cutoff.
pub const Lowpass = struct {
    base: ma.ma_node_base = .{},
    channels: u32,
    sample_rate: u32,
    /// Set by the game thread: the cutoff in hertz; 0 or at/above
    /// `open_cutoff` is wide open (a copy).
    target_cutoff: AtomicFloat = .{},
    /// Audio thread only: each channel's two filter states.
    first: [max_channels]f32 = @splat(0),
    second: [max_channels]f32 = @splat(0),

    pub const max_channels: usize = 8;
    /// At or above this the filter is out of the way entirely.
    pub const open_cutoff: f32 = 20000;

    const vtable = ma.ma_node_vtable{
        .onProcess = process,
        .onGetRequiredInputFrameCount = null,
        .inputBusCount = 1,
        .outputBusCount = 1,
        .flags = 0,
    };

    /// Make a low-pass on `graph`, wide open.
    pub fn create(allocator: std.mem.Allocator, graph: [*c]ma.ma_node_graph, channels: u32, sample_rate: u32) !*Lowpass {
        const self = try allocator.create(Lowpass);
        errdefer allocator.destroy(self);
        self.* = .{ .channels = @min(channels, max_channels), .sample_rate = @max(sample_rate, 1) };
        self.target_cutoff.store(0);
        if (!initBase(graph, &self.base, &vtable, &self.channels)) return error.AudioInitFailed;
        return self;
    }

    /// Detach and free it.
    pub fn destroy(self: *Lowpass, allocator: std.mem.Allocator) void {
        ma.ma_node_uninit(@ptrCast(&self.base), null);
        allocator.destroy(self);
    }

    /// The node miniaudio attaches to and from.
    pub fn node(self: *Lowpass) *ma.ma_node {
        return @ptrCast(&self.base);
    }

    /// The cutoff from now on, in hertz (0 or ≥ `open_cutoff`: open).
    pub fn setCutoff(self: *Lowpass, hertz: f32) void {
        self.target_cutoff.store(if (std.math.isFinite(hertz)) @max(hertz, 0) else 0);
    }

    fn process(node_ptr: ?*ma.ma_node, frames_in: [*c][*c]const f32, count_in: [*c]ma.ma_uint32, frames_out: [*c][*c]f32, count_out: [*c]ma.ma_uint32) callconv(.c) void {
        _ = count_in;
        const self = owner(Lowpass, node_ptr);
        const frames: usize = count_out[0];
        const channel_count: usize = self.channels;
        const output = frames_out[0][0 .. frames * channel_count];
        const input_ptr = frames_in[0];
        if (input_ptr == null) @memset(output, 0) else @memcpy(output, input_ptr[0 .. frames * channel_count]);
        const cutoff = self.target_cutoff.load();
        if (cutoff <= 0 or cutoff >= open_cutoff) {
            // Open: a copy, and the filters follow the signal so closing
            // them later does not click.
            if (frames > 0) {
                for (0..channel_count) |channel| {
                    const last = output[(frames - 1) * channel_count + channel];
                    self.first[channel] = last;
                    self.second[channel] = last;
                }
            }
            return;
        }
        const rate: f32 = @floatFromInt(self.sample_rate);
        const alpha = 1 - @exp(-2 * std.math.pi * cutoff / rate);
        var frame: usize = 0;
        while (frame < frames) : (frame += 1) {
            for (0..channel_count) |channel| {
                const at = frame * channel_count + channel;
                self.first[channel] += alpha * (output[at] - self.first[channel]);
                self.second[channel] += alpha * (self.first[channel] - self.second[channel]);
                output[at] = self.second[channel];
            }
        }
    }
};

// ─── Weather ────────────────────────────────────────────────────────────────

/// Where the weather's sound comes into the mix: `sound_design/weather_sound.zig`
/// makes it, this hands over what the game thread says of it.
pub const Weather = struct {
    base: ma.ma_node_base = .{},
    channels: u32,
    /// Audio thread only.
    sound: weather_sound.WeatherSound,
    heard: u32 = 0,
    forgotten: u32 = 0,
    /// Set by the game thread.
    level: AtomicFloat = .{},
    roof: AtomicFloat = .{},
    rain: AtomicFloat = .{},
    sand: AtomicFloat = .{},
    wind: AtomicFloat = .{},
    forget_count: std.atomic.Value(u32) = .init(0),
    /// Claps told so far; `waiting` holds the last of them. One is written
    /// before it is counted.
    told: std.atomic.Value(u32) = .init(0),
    taken: std.atomic.Value(u32) = .init(0),
    waiting: [8]weather_sound.Clap = undefined,

    const vtable = ma.ma_node_vtable{
        .onProcess = process,
        .onGetRequiredInputFrameCount = null,
        .inputBusCount = 0,
        .outputBusCount = 1,
        .flags = 0,
    };

    pub fn create(allocator: std.mem.Allocator, graph: [*c]ma.ma_node_graph, channels: u32, sample_rate: u32) !*Weather {
        const self = try allocator.create(Weather);
        errdefer allocator.destroy(self);
        self.* = .{ .channels = channels, .sound = .init(sample_rate) };
        self.level.store(1);
        self.roof.store(0);
        if (!initBase(graph, &self.base, &vtable, &self.channels)) return error.AudioInitFailed;
        return self;
    }

    /// Detach and free it.
    pub fn destroy(self: *Weather, allocator: std.mem.Allocator) void {
        ma.ma_node_uninit(@ptrCast(&self.base), null);
        allocator.destroy(self);
    }

    /// The node miniaudio attaches from.
    pub fn node(self: *Weather) *ma.ma_node {
        return @ptrCast(&self.base);
    }

    /// Thunder that arrives now. One too many before the mixer looks is lost.
    pub fn thunder(self: *Weather, clap: weather_sound.Clap) void {
        const told = self.told.load(.monotonic);
        if (told -% self.taken.load(.acquire) >= self.waiting.len) return;
        self.waiting[told % self.waiting.len] = clap;
        self.told.store(told +% 1, .release);
    }

    /// How loud all of it is, how much of the sky is roofed over, 0 to 1, and
    /// what is in the air.
    pub fn set(self: *Weather, level: f32, roof: f32, air: weather_sound.Air) void {
        self.level.store(level);
        self.roof.store(roof);
        self.rain.store(air.rain);
        self.sand.store(air.sand);
        self.wind.store(air.wind);
    }

    /// Nothing that was told is heard any more.
    pub fn forget(self: *Weather) void {
        _ = self.forget_count.fetchAdd(1, .acq_rel);
    }

    fn process(node_ptr: ?*ma.ma_node, frames_in: [*c][*c]const f32, count_in: [*c]ma.ma_uint32, frames_out: [*c][*c]f32, count_out: [*c]ma.ma_uint32) callconv(.c) void {
        _ = frames_in;
        _ = count_in;
        const self = owner(Weather, node_ptr);
        const channel_count: usize = self.channels;
        const forgotten = self.forget_count.load(.acquire);
        const told = self.told.load(.acquire);
        if (forgotten != self.forgotten) {
            self.forgotten = forgotten;
            self.sound.claps = @splat(null);
            self.heard = told;
        }
        while (self.heard != told) : (self.heard +%= 1) self.sound.thunder(self.waiting[self.heard % self.waiting.len]);
        self.taken.store(self.heard, .release);
        self.sound.level_to = self.level.load();
        self.sound.roof_to = self.roof.load();
        self.sound.air_to = .{ .rain = self.rain.load(), .sand = self.sand.load(), .wind = self.wind.load() };
        self.sound.fill(frames_out[0][0 .. count_out[0] * channel_count], channel_count);
    }
};
