//! `AudioEngine` — the sound system: miniaudio's high-level engine behind the
//! `AudioSource` / `AudioListener` components. `docs/AUDIO.md`
//! is the reference; this file is the only place in the engine that knows
//! miniaudio exists.
//!
//! Units match the rest of the engine: metres, seconds, **Y up, -Z forward**,
//! which is also miniaudio's spatializer convention, so no axis is flipped
//! anywhere below. Volumes are linear gain (1 = the file as recorded).
//!
//! **Nothing here may fail a frame.** A missing clip, a broken file, a device
//! that disappears: each is logged (once per clip, `util/log`) and playback
//! carries on. Sound is the one subsystem where a hard failure would be worse
//! than silence.
//!
//! **Devices are opt-in** (`Options.mode`). Tests and CI run `.no_device`: no
//! device is opened at all and the host pulls the mix itself with `readFrames`,
//! which is what makes an audio assertion deterministic — the same scene, the
//! same steps, the same samples, on a machine with no sound card.
const std = @import("std");
const builtin = @import("builtin");
const ma = @import("miniaudio");
const math = @import("../math/vec.zig");
const world_mod = @import("../ecs/world.zig");
const components = @import("../components/mod.zig");
const Transform = @import("../math/transform.zig").Transform;
const world_matrices = @import("../scene/world_matrices.zig");

const World = world_mod.World;
const Entity = @import("../ecs/sparse_set.zig").Entity;
const AudioSource = components.AudioSource;
const AudioListener = components.AudioListener;
const Music = components.Music;
const ReverbZone = components.ReverbZone;
const reverb_zone = components.reverb_zone_mod;
const AudioOcclusion = components.AudioOcclusion;
const audio_occlusion = components.audio_occlusion_mod;
const null_entity = @import("../ecs/sparse_set.zig").null_entity;
const buses_mod = @import("buses.zig");
const nodes = @import("nodes.zig");
const weather_audio = @import("weather_audio.zig");
const under_water = @import("under_water.zig");
const import_settings = @import("../assets/import_settings.zig");
const asset_path = @import("../assets/asset_path.zig");
const rerun_mod = @import("rerun.zig");
const Rerun = rerun_mod.Rerun;
const kept_mod = @import("kept.zig");
pub const Bus = buses_mod.Bus;
const log = @import("../util/log.zig").scoped(.audio);

// ─── The C side, beyond miniaudio.h ─────────────────────────────────────────
// `vendor/miniaudio/ma_impl.c` exports the C compiler's own `sizeof`/`_Alignof`
// for the structs we allocate. translate-c drops `_Alignas` silently (the
// zig-toolchain skill; it cost the physics spike a stack smash) and miniaudio
// uses `MA_ATOMIC` in 56 places, so `assertLayout` compares the two sets of
// numbers at startup and refuses to run rather than corrupt the audio thread.

extern fn zg_ma_sizeof_engine() usize;
extern fn zg_ma_alignof_engine() usize;
extern fn zg_ma_sizeof_sound() usize;
extern fn zg_ma_alignof_sound() usize;
extern fn zg_ma_sizeof_sound_group() usize;
extern fn zg_ma_alignof_sound_group() usize;
extern fn zg_ma_sizeof_engine_config() usize;
extern fn zg_ma_alignof_engine_config() usize;
extern fn zg_ma_sizeof_node_base() usize;
extern fn zg_ma_alignof_node_base() usize;
extern fn zg_ma_sizeof_node_config() usize;
extern fn zg_ma_alignof_node_config() usize;

// ─── Options ────────────────────────────────────────────────────────────────

/// Where the mix goes.
pub const Mode = enum {
    /// No device at all. The engine only mixes when the host asks for frames
    /// with `readFrames`, which never blocks and never touches hardware — the
    /// mode for tests, CI and headless runs.
    no_device,
    /// A real device on miniaudio's `null` backend: the audio thread runs and
    /// consumes the mix in real time, but no hardware is opened. Useful to
    /// exercise the threaded path on a machine with no sound card.
    null_backend,
    /// The platform's device: WASAPI on Windows, CoreAudio on macOS, ALSA or
    /// PulseAudio on Linux. Only a host that means to make noise asks for this.
    device,
};

pub const Options = struct {
    mode: Mode = .no_device,
    /// The project's mix buses and the volume each starts at
    /// (`audio/buses.zig`). The built-in four with no project.
    buses: buses_mod.Table = .init(),
    /// Mix rate. 48 kHz is the modern default and what a device usually wants.
    sample_rate: u32 = 48_000,
    /// Output channels: 2 is stereo, and panning needs at least 2.
    channels: u32 = 2,
    /// Project root. Every clip path resolves inside it and may not escape;
    /// empty means paths are taken as-is (tests that pass an absolute path).
    project_dir: []const u8 = "",
};

pub const InitError = error{ OutOfMemory, AudioInitFailed, LayoutMismatch };

/// What `playOneShot` can vary. Everything else about a fire-and-forget sound
/// (looping, streaming) belongs on an `AudioSource` instead.
pub const OneShotOptions = struct {
    volume: f32 = 1.0,
    pitch: f32 = 1.0,
    /// The mix bus, by name. Unknown names play on `sfx`.
    bus: []const u8 = buses_mod.default_name,
    /// When set, the sound is spatialised at this world position instead of
    /// being played flat into the mix.
    position: ?math.Vec = null,
    /// Optional spatial attenuation tuning when `position` is set.
    min_distance: ?f32 = null,
    max_distance: ?f32 = null,
    rolloff: ?f32 = null,
    /// How it falls off with distance when `position` is set; null is the
    /// mixer's own way (inverse, which is never quite silent).
    attenuation: ?components.AttenuationModel = null,
    /// Goes round until `stopSound`.
    looping: bool = false,
    /// **No tick's own**: what is only seen and heard, an effect, keeps it and
    /// lets it go. A rollback leaves it as it is, and it takes no number that a
    /// script could be given: who is out of hearing plays none.
    by_itself: bool = false,
};

/// The mark on the handle of a sound that goes on by itself.
const own_bit: u32 = 0x4000_0000;

// ─── Side tables ────────────────────────────────────────────────────────────

/// The part of an `AudioSource` that decides which `ma_sound` object exists. A
/// change here rebuilds the sound; a change to anything else is a setter call.
pub const ClipSignature = struct {
    clip: [128]u8,
    clip_len: u8,
    load: components.LoadMode,
    /// The resolved bus index, not the name: a source that moves from `sfx` to
    /// `music` has to be rebuilt on the other group, and one whose name is a
    /// typo lands on `sfx` and stays there without churning.
    bus: u8,
    /// Whether it plays through an occlusion low-pass (an enabled
    /// `AudioOcclusion`): the filter is a node between the sound and its bus,
    /// so gaining or losing one rebuilds the sound.
    occluded: bool = false,

    fn of(source: AudioSource, bus: u8, occluded: bool) ClipSignature {
        return .{
            .clip = source.clip,
            .clip_len = source.clip_len,
            .load = source.load,
            .bus = bus,
            .occluded = occluded,
        };
    }
};

/// What a clip's import sidecar asks of its playback (docs/AUDIO.md →
/// "Import settings"), read once per clip path and kept until
/// `invalidateAsset` says the file or the sidecar changed.
const ClipImport = struct {
    /// `loop_start` / `loop_end` in the clip's OWN frames (its sample rate,
    /// not the mixer's), or null when the sidecar sets neither.
    loop: ?LoopFrames = null,
    /// The linear gain `normalize` worked out when the clip was first
    /// decoded: 1 / its peak. 1 when the sidecar does not ask.
    gain: f32 = 1,
};

/// A loop in source frames, as `ma_sound_config` takes it.
const LoopFrames = struct {
    begin: ma.ma_uint64,
    /// `whole_clip` for "the end of the file".
    end: ma.ma_uint64,

    const whole_clip: ma.ma_uint64 = std.math.maxInt(ma.ma_uint64);
};

/// What one pass of `ma_decoder` over a clip learns: its own sample rate and
/// length (for the loop points) and, when asked, its peak (for `normalize`).
const ClipFacts = struct {
    rate: u32,
    frames: ma.ma_uint64,
    peak: ?f32 = null,
};

/// A freshly loaded `ma_sound` and the gain its sidecar puts on every volume
/// set on it.
const Loaded = struct {
    sound: *ma.ma_sound,
    gain: f32 = 1,
    /// The decoder a streamed clip WITH loop points plays from (see
    /// `loadLoopedStream`); released after the sound. Null for everything the
    /// resource manager loads.
    decoder: ?*ma.ma_decoder = null,
};

/// One live `ma_sound` for one entity.
pub const SoundRecord = struct {
    sound: *ma.ma_sound,
    /// `ClipImport.gain`: multiplied into `AudioSource.volume` whenever the
    /// volume is pushed, so a normalised clip stays normalised as a script
    /// fades it.
    gain: f32 = 1,
    /// `Loaded.decoder`, released with the sound.
    decoder: ?*ma.ma_decoder = null,
    /// The occlusion low-pass it plays through (`AudioOcclusion`), released
    /// after the sound.
    filter: ?*nodes.Lowpass = null,
    /// How blocked it is, 0 (open) … 1, after this frame's smoothing.
    occlusion: f32 = 0,
    /// Whether the last ray from the listener found something in the way.
    blocked: bool = false,
    /// The gain the occlusion puts on every volume set on it.
    occlusion_gain: f32 = 1,
    signature: ClipSignature,
    /// Where the source was last frame, so its velocity — and so its Doppler
    /// shift — can be worked out without asking physics for anything.
    last_position: math.Vec = math.vec3_zero,
    /// Whether `last_position` holds a frame yet.
    has_last: bool = false,
    /// The `AudioSource` values last pushed into miniaudio, so `update` can tell
    /// a real edit from an unchanged frame and skip the setters otherwise.
    applied: AudioSource,
    /// Marks records still present in the ECS during an `update` sweep.
    seen: bool = false,
    /// The tick of a rollback match that began it; null before the match.
    born: ?u64 = null,
    /// It goes on, and nobody hears it (`kept.zig`).
    quiet: bool = false,

    pub fn setQuiet(self: *SoundRecord, quiet: bool) void {
        if (self.quiet == quiet) return;
        self.quiet = quiet;
        nodes.setHeard(if (self.filter) |filter| filter.node() else @ptrCast(self.sound), !quiet);
    }
};

/// A fire-and-forget sound with a controllable handle: no entity owns it,
/// `update` reaps it when it ends (unless paused).
pub const OneShot = struct {
    id: u32,
    sound: *ma.ma_sound,
    gain: f32 = 1,
    /// What was asked for, which the mixer is told at once, or, while ticks run
    /// again, after the last of them (`AudioEngine.caughtUp`).
    volume: f32 = 1,
    pitch: f32 = 1,
    /// Where it is in the world; null is flat in the mix.
    place: ?[3]f32 = null,
    paused: bool = false,
    looping: bool = false,
    /// Where in its clip it was paused, in frames, and when, in the mixer's.
    paused_at: u64 = 0,
    paused_when: u64 = 0,
    /// It goes on, and nobody hears it (`kept.zig`).
    quiet: bool = false,

    pub fn setQuiet(self: *OneShot, quiet: bool) void {
        if (self.quiet == quiet) return;
        self.quiet = quiet;
        nodes.setHeard(@ptrCast(self.sound), !quiet);
    }

    /// An effect's (`OneShotOptions.by_itself`), which no rollback touches.
    pub fn goesByItself(self: *const OneShot) bool {
        return self.id & own_bit != 0;
    }

    /// The world's numbers moved by `offset`.
    pub fn shift(self: *OneShot, offset: [3]f32) void {
        const place = if (self.place) |*place| place else return;
        for (place, offset) |*axis, by| axis.* += by;
        ma.ma_sound_set_position(self.sound, place[0], place[1], place[2]);
    }

    fn tellVolume(self: *const OneShot) void {
        ma.ma_sound_set_volume(self.sound, self.volume * self.gain);
    }

    fn tellPitch(self: *const OneShot) void {
        ma.ma_sound_set_pitch(self.sound, @max(self.pitch, 0.0001));
    }

    /// Spatialization is ON by default on a fresh `ma_sound`, so the flat case
    /// has to say so explicitly or a `play()` would be attenuated by wherever
    /// the listener happens to be standing.
    fn tellPlace(self: *const OneShot) void {
        ma.ma_sound_set_spatialization_enabled(self.sound, @intFromBool(self.place != null));
        if (self.place) |place| ma.ma_sound_set_position(self.sound, place[0], place[1], place[2]);
    }
};

/// One track being played by a `Music` component.
pub const Track = struct {
    sound: *ma.ma_sound,
    /// `ClipImport.gain`, multiplied into every volume the fade sets.
    gain: f32 = 1,
    /// `Loaded.decoder`, released with the sound.
    decoder: ?*ma.ma_decoder = null,
    /// Bus index this track was attached to (a runtime bus change reloads it).
    bus: u8 = 0,
    name: [components.music_mod.max_track_len + 1]u8 = @splat(0),
    name_len: u8 = 0,
    /// The one that fades out under another.
    is_previous: bool = false,
    /// The ticks of a rollback match that began it and that put another over
    /// it; null before the match.
    born: ?u64 = null,
    moved: ?u64 = null,
    /// It goes on, and nobody hears it (`kept.zig`).
    quiet: bool = false,
    /// `Music.playing` was off since the track ended: on again, it is played again.
    let_go: bool = false,
    /// The ticks of a rollback match that turned it off then, and that first found
    /// the track at its end; null before the match.
    let_go_in: ?u64 = null,
    ended: ?u64 = null,

    pub fn is(self: *const Track, name: []const u8) bool {
        return std.mem.eql(u8, self.name[0..self.name_len], name);
    }

    pub fn setQuiet(self: *Track, quiet: bool) void {
        if (self.quiet == quiet) return;
        self.quiet = quiet;
        nodes.setHeard(@ptrCast(self.sound), !quiet);
    }

    /// `tick` finds it at its end, if it is there.
    pub fn noteEnd(self: *Track, tick: ?u64) void {
        if (self.ended == null and ma.ma_sound_at_end(self.sound) != 0) self.ended = tick;
    }
};

/// A meter reading: RMS and peak over the last window, linear (1 is full
/// scale). `docs/AUDIO.md` → "Meters".
pub const Level = nodes.Level;

/// The room a reverb zone gives the listener: how much of it is heard, how
/// long it rings and how bright it is.
pub const RoomSettings = nodes.RoomSettings;

/// How long one meter window is, seconds: 50 ms, a little faster than a
/// VU meter's integration and slow enough that a 60 Hz sheet sees each one.
pub const meter_window_seconds: f32 = 0.05;

/// The buses whose sounds are NOT in the room: a reverb zone leaves them dry
/// (docs/AUDIO.md → "Reverb zones"). Every other bus — `sfx`, `voice` and any
/// the project adds — goes through the room's reverb.
pub const dry_buses = [_][]const u8{ "music", "ui" };

/// Whether a bus named `name` goes through the room's reverb.
pub fn inRoom(name: []const u8) bool {
    for (dry_buses) |dry| {
        if (std.mem.eql(u8, name, dry)) return false;
    }
    return true;
}

/// The two sounds one `Music` component may have: the track it is playing and
/// the one it is crossfading away from. The fades themselves are arithmetic in
/// the component (`components/music.zig`), so this only ever loads, sets a
/// volume and reaps — which is what makes a crossfade testable with no audio
/// device at all.
const MusicRecord = struct {
    active: ?Track = null,
    previous: ?Track = null,
    seen: bool = false,
};

// ─── The engine ─────────────────────────────────────────────────────────────

/// **Whether this build of miniaudio can open a device at all.** The browser
/// build (docs/WEB.md) compiles it with `MA_NO_DEVICE_IO`, which takes
/// `ma_context` and the device API out of the header; what is left is the
/// `no_device` engine every headless host already runs. Asked from the
/// translated header itself, so the define list decides and nothing else can
/// disagree with it. Without it, `create` refuses the other two modes.
pub const has_device_io = @hasDecl(ma, "ma_context_init");

/// **Whether this build of miniaudio has threads.** The browser build is also
/// `MA_NO_THREADING`, which takes the mutex API (and the resource manager's
/// job thread) away. Without a job thread, the job a STREAMED sound posts to
/// decode its next page — `Music` always streams — waits until someone runs
/// it: `readFrames` does, before it mixes, as miniaudio's own Emscripten
/// device callback does. Without that a track fell silent after its first two
/// pages (2 s) in the browser. Asked of the translated header, like
/// `has_device_io`.
pub const has_threading = @hasDecl(ma, "ma_mutex_init");

/// Most resource-manager jobs one `readFrames` runs in a build with no job
/// thread: a stream posts about one page (1 s of audio) at a time, so this is
/// headroom, and it keeps one pull bounded.
pub const max_jobs_per_read: usize = 16;

/// **What answers "is something in the way"** (docs/AUDIO.md → "Occlusion"):
/// the host's physics, reached through a hook so this file never imports it.
/// `blocked` is asked for a line from the listener to a source, and must
/// ignore the two entities named (the source's own body, the listener's).
pub const Occluder = struct {
    ctx: *anyopaque,
    blocked: *const fn (ctx: *anyopaque, from: math.Vec, to: math.Vec, source: Entity, listener: Entity) bool,
};

/// Most occlusion rays one `update` casts. Past this, the occluded sources
/// take turns: each frame the next batch is tested and the rest keep their
/// last answer (a budget, not a cap on how many sources may be occluded).
pub const max_occlusion_rays: usize = 64;

pub const AudioEngine = struct {
    allocator: std.mem.Allocator,
    mode: Mode,
    /// Copy of `Options.project_dir`; clip paths resolve inside it.
    project_dir: []u8,
    /// Heap-allocated because miniaudio keeps pointers into it from every sound
    /// (and, with a device, from the audio thread).
    engine: *ma.ma_engine,
    /// A `ma_context` pinned to the `null` backend, for `Mode.null_backend`.
    context: ?*ma.ma_context,
    /// One mix group per bus, in the table's order.
    groups: [buses_mod.max_buses]*ma.ma_sound_group,
    /// One meter after each group: what that bus is putting out
    /// (docs/AUDIO.md → "Meters").
    meters: [buses_mod.max_buses]*nodes.Meter,
    /// What is between the world and one who is under water (`under_water.zig`), and
    /// how far they are, 0 to 1. Everything in the room goes through it.
    water: *nodes.Lowpass,
    under_water: f32 = 0,
    /// The scene's clock (`Session.elapsed`): the waves are where it says.
    scene_time: f32 = 0,
    /// The whole mix, after the reverb and before the output — the `master`
    /// strip's meter.
    master_meter: *nodes.Meter,
    /// The room: every bus but `music` and `ui` goes through it, and it is a
    /// bit-exact copy until a `ReverbZone` asks for some wet.
    reverb: *nodes.Reverb,
    /// The buses themselves: names, volumes and the master multiplier.
    buses: buses_mod.Table,
    /// One live music player per `Music` component (docs/AUDIO.md → "Music").
    music: std.AutoHashMapUnmanaged(Entity, MusicRecord) = .empty,
    /// Where the listener stands this frame (the origin with no listener):
    /// what a reverb zone and occlusion are measured from.
    listener_position: math.Vec = math.vec3_zero,
    /// The listener's own entity (`null_entity` with none), which an
    /// occlusion ray must not stop at.
    listener_entity: Entity = null_entity,
    /// The host's "is something in the way" (a Session sets it every tick
    /// from its physics); null: nothing ever blocks.
    occluder: ?Occluder = null,
    /// Occluded sources seen last `update`, and where this one's batch of
    /// rays starts among them (`max_occlusion_rays`).
    occlusion_count: usize = 0,
    occlusion_cursor: usize = 0,
    /// This `update`'s running count of occluded sources.
    occlusion_seen: usize = 0,
    /// The room the listener was last found in (docs/AUDIO.md → "Reverb
    /// zones"): what the reverb node was told.
    room: RoomSettings = .{},
    /// What the weather sounds like (docs/AUDIO.md → "The weather").
    weather: weather_audio.State = .{},
    /// Where the listener was last frame, for its own Doppler velocity.
    last_listener: math.Vec = math.vec3_zero,
    has_last_listener: bool = false,
    /// Hear from this entity instead of the `AudioListener`'s own, whose volume
    /// still counts: the camera of a film (`ops/story_ops.zig`). Null is the
    /// listener itself.
    ears: ?Entity = null,
    /// Who was heard from last.
    heard_from: Entity = null_entity,
    /// Many steps are run at once to catch up (the rest of a skipped film):
    /// what they fire is not heard.
    hushed: bool = false,
    sounds: std.AutoHashMapUnmanaged(Entity, SoundRecord) = .empty,
    /// The world's `write_revision` when `update` last ran: a sound or a
    /// music player kept for an id born after it is the old entity's
    /// (`World.bornAfter`), dropped before the sweep reuses it.
    synced_revision: u64 = 0,
    one_shots: std.ArrayList(OneShot) = .empty,
    /// The samples of sounds that are no files (`addMade`), by name.
    made: std.StringHashMapUnmanaged([]f32) = .empty,
    /// Monotonic handle id returned by `playOneShot` (`0` means failed).
    next_handle: u32 = 1,
    /// The next of a sound that goes on by itself (`OneShotOptions.by_itself`).
    next_own: u32 = own_bit,
    /// What the ticks of a rollback match started, for the ones that run again.
    rerun: Rerun = .{},
    /// What such ticks let go of, until they can't be taken back.
    kept: std.ArrayList(kept_mod.Kept) = .empty,
    /// A tick of a rollback match is running: what happens now can be taken back.
    in_tick: bool = false,
    /// What is over stays over: a track that isn't to repeat, and a sound that is
    /// told to go on. A game of zigame 1.0 has it off (`sounds_end_once` in
    /// `project/behaviour.zig`), set as a run begins.
    ends_once: bool = true,
    /// Per-bus manual pause flags (`setBusPaused`) + global world-pause state.
    bus_paused: [buses_mod.max_buses]bool = @splat(false),
    world_paused: bool = false,
    /// Clip paths that already failed to load, so the log says it once instead
    /// of once per frame forever. Keys are owned.
    failed_clips: std.StringHashMapUnmanaged(void) = .empty,
    /// Each clip's import sidecar as read at its first load, keyed by the
    /// clip's canonical path (`asset_path.normalize`). Keys are owned.
    clip_imports: std.StringHashMapUnmanaged(ClipImport) = .empty,
    /// Whether a "no AudioListener" warning has been issued for this world.
    warned_no_listener: bool = false,

    /// How many mix groups exist, whatever the project declares.
    pub const bus_count = buses_mod.max_buses;
    /// Concurrent fire-and-forget sounds. Past this the oldest is dropped: a
    /// script in a loop must not be able to exhaust memory through `play`.
    pub const max_one_shots: usize = 64;
    /// Component-driven sounds one scene may have at once.
    pub const max_sounds: usize = 1024;

    /// Create the engine. Heap-allocated because miniaudio holds pointers into
    /// it; release with `destroy`. A failure is the caller's to log — a Session
    /// without audio still opens, edits and renders.
    pub fn create(allocator: std.mem.Allocator, options: Options) InitError!*AudioEngine {
        try assertLayout();

        const self = try allocator.create(AudioEngine);
        errdefer allocator.destroy(self);
        const dir = try allocator.dupe(u8, options.project_dir);
        errdefer allocator.free(dir);

        const engine = try allocator.create(ma.ma_engine);
        errdefer allocator.destroy(engine);

        // The `null` backend needs a context pinned to it; the real device and
        // `no_device` do not want one at all.
        var context: ?*ma.ma_context = null;
        errdefer if (context) |ctx| releaseContext(allocator, ctx);
        if (comptime !has_device_io) {
            if (options.mode != .no_device) {
                log.err("audio: this build has no audio devices (MA_NO_DEVICE_IO); only the no_device engine runs", .{});
                return error.AudioInitFailed;
            }
        } else if (options.mode == .null_backend) {
            const ctx = try allocator.create(ma.ma_context);
            errdefer allocator.destroy(ctx);
            var backends = [_]ma.ma_backend{ma.ma_backend_null};
            if (ma.ma_context_init(&backends, backends.len, null, ctx) != ma.MA_SUCCESS) {
                allocator.destroy(ctx);
                return error.AudioInitFailed;
            }
            context = ctx;
        }

        var config = ma.ma_engine_config_init();
        config.channels = options.channels;
        config.sampleRate = options.sample_rate;
        config.listenerCount = 1;
        // MA_TRUE: mix on demand in `readFrames`, open nothing.
        if (options.mode == .no_device) config.noDevice = 1;
        if (comptime has_device_io) {
            if (context) |ctx| config.pContext = ctx;
        }
        if (ma.ma_engine_init(&config, engine) != ma.MA_SUCCESS) return error.AudioInitFailed;
        errdefer ma.ma_engine_uninit(engine);

        // The chain every sound ends in (docs/AUDIO.md → "Meters"):
        //   group[i] → meter[i] → (reverb, unless music/ui) → water → master meter → output
        const graph = ma.ma_engine_get_node_graph(engine);
        const channel_count = ma.ma_engine_get_channels(engine);
        const rate = ma.ma_engine_get_sample_rate(engine);
        const window: u32 = @intFromFloat(@max(1, @round(@as(f32, @floatFromInt(rate)) * meter_window_seconds)));
        const master_meter = nodes.Meter.create(allocator, graph, channel_count, window) catch |err| return mapNodeError(err);
        errdefer master_meter.destroy(allocator);
        if (ma.ma_node_attach_output_bus(master_meter.node(), 0, ma.ma_engine_get_endpoint(engine), 0) != ma.MA_SUCCESS) return error.AudioInitFailed;
        const water = nodes.Lowpass.create(allocator, graph, channel_count, rate) catch |err| return mapNodeError(err);
        errdefer water.destroy(allocator);
        if (ma.ma_node_attach_output_bus(water.node(), 0, master_meter.node(), 0) != ma.MA_SUCCESS) return error.AudioInitFailed;
        const reverb = nodes.Reverb.create(allocator, graph, channel_count, rate) catch |err| return mapNodeError(err);
        errdefer reverb.destroy(allocator);
        if (ma.ma_node_attach_output_bus(reverb.node(), 0, water.node(), 0) != ma.MA_SUCCESS) return error.AudioInitFailed;

        var groups: [buses_mod.max_buses]*ma.ma_sound_group = undefined;
        var meters: [buses_mod.max_buses]*nodes.Meter = undefined;
        var made: usize = 0;
        errdefer for (groups[0..made], meters[0..made]) |group, meter| {
            ma.ma_sound_group_uninit(group);
            allocator.destroy(group);
            meter.destroy(allocator);
        };
        while (made < bus_count) : (made += 1) {
            const meter = nodes.Meter.create(allocator, graph, channel_count, window) catch |err| return mapNodeError(err);
            const in_room = made >= options.buses.count or inRoom(options.buses.all()[made].getName());
            const next = if (in_room) reverb.node() else master_meter.node();
            if (ma.ma_node_attach_output_bus(meter.node(), 0, next, 0) != ma.MA_SUCCESS) {
                meter.destroy(allocator);
                return error.AudioInitFailed;
            }
            const group = allocator.create(ma.ma_sound_group) catch {
                meter.destroy(allocator);
                return error.OutOfMemory;
            };
            if (ma.ma_sound_group_init(engine, 0, null, group) != ma.MA_SUCCESS or
                ma.ma_node_attach_output_bus(@ptrCast(group), 0, meter.node(), 0) != ma.MA_SUCCESS)
            {
                allocator.destroy(group);
                meter.destroy(allocator);
                return error.AudioInitFailed;
            }
            groups[made] = group;
            meters[made] = meter;
        }

        self.* = .{
            .allocator = allocator,
            .mode = options.mode,
            .project_dir = dir,
            .engine = engine,
            .context = context,
            .groups = groups,
            .meters = meters,
            .master_meter = master_meter,
            .reverb = reverb,
            .water = water,
            .buses = options.buses,
        };
        self.applyBusVolumes();
        log.info("audio: {s}, {d} Hz, {d} ch, backend {s}", .{
            @tagName(options.mode),
            ma.ma_engine_get_sample_rate(engine),
            ma.ma_engine_get_channels(engine),
            self.backendName(),
        });
        return self;
    }

    /// The miniaudio backend actually in use, for the log line a device host
    /// needs to prove sound is running ("audio: device, 48000 Hz, 2 ch,
    /// backend WASAPI"). `<none>` without a device.
    pub fn backendName(self: *const AudioEngine) []const u8 {
        if (comptime !has_device_io) return "<none>";
        if (self.mode == .no_device) return "<none>";
        const device = ma.ma_engine_get_device(@constCast(self.engine));
        if (device == null) return "<none>";
        const context = device.*.pContext;
        if (context == null) return "<none>";
        return std.mem.span(ma.ma_get_backend_name(context.*.backend));
    }

    pub fn destroy(self: *AudioEngine) void {
        const allocator = self.allocator;
        self.in_tick = false;
        self.stopAll();
        self.kept.deinit(allocator);
        self.weather.deinit(allocator);
        self.sounds.deinit(allocator);
        self.music.deinit(allocator);
        self.one_shots.deinit(allocator);
        var failed = self.failed_clips.keyIterator();
        while (failed.next()) |key| allocator.free(key.*);
        self.failed_clips.deinit(allocator);
        var imports = self.clip_imports.keyIterator();
        while (imports.next()) |key| allocator.free(key.*);
        self.clip_imports.deinit(allocator);
        for (self.groups) |group| {
            ma.ma_sound_group_uninit(group);
            allocator.destroy(group);
        }
        // Downstream last: each node is detached from the graph as it goes.
        for (self.meters) |meter| meter.destroy(allocator);
        self.reverb.destroy(allocator);
        self.water.destroy(allocator);
        self.master_meter.destroy(allocator);
        ma.ma_engine_uninit(self.engine);
        allocator.destroy(self.engine);
        // What the resource manager only borrowed.
        var made = self.made.iterator();
        while (made.next()) |entry| {
            allocator.free(entry.key_ptr.*);
            allocator.free(entry.value_ptr.*);
        }
        self.made.deinit(allocator);
        if (self.context) |ctx| releaseContext(allocator, ctx);
        allocator.free(self.project_dir);
        allocator.destroy(self);
    }

    // ─── Per-frame sync ─────────────────────────────────────────────────

    /// Bring playback in line with the world: point the listener, create a
    /// sound for every entity that gained an `AudioSource`, push the fields
    /// that changed, drop the sounds whose entity or component is gone, and
    /// reap finished one-shots.
    ///
    /// Called from `ops.Session.tickSystems` **after** scripts, so a sound a
    /// script asked for this frame is audible in this frame's mix.
    /// **Decoded sound this engine holds** — the perf overlay's `audio`
    /// memory category (docs/TESTING.md → "The perf monitor"): frames ×
    /// channels × sample size for every `decode` source, each clip ONCE, since
    /// miniaudio's resource manager shares a clip's decoded data between every
    /// sound that plays it. A `stream` holds a couple of pages at a time, which
    /// is not what a memory budget is about, so it counts nothing. No
    /// allocation: the clip keys are sorted on the stack (`max_sounds` of them).
    pub fn memoryBytes(self: *const AudioEngine) u64 {
        const Clip = struct { key: u64, bytes: u64 };
        var clips: [max_sounds]Clip = undefined;
        var count: usize = 0;
        var records = self.sounds.valueIterator();
        while (records.next()) |record| {
            if (record.signature.load != .decode or count == clips.len) continue;
            var format: ma.ma_format = ma.ma_format_unknown;
            var channel_count: ma.ma_uint32 = 0;
            var rate: ma.ma_uint32 = 0;
            if (ma.ma_sound_get_data_format(record.sound, &format, &channel_count, &rate, null, 0) != ma.MA_SUCCESS) continue;
            var frames: ma.ma_uint64 = 0;
            if (ma.ma_sound_get_length_in_pcm_frames(record.sound, &frames) != ma.MA_SUCCESS) continue;
            const clip = record.signature.clip[0..record.signature.clip_len];
            clips[count] = .{
                .key = std.hash.Wyhash.hash(0, clip),
                .bytes = @as(u64, frames) * channel_count * ma.ma_get_bytes_per_sample(format),
            };
            count += 1;
        }
        std.mem.sort(Clip, clips[0..count], {}, struct {
            fn lessThan(_: void, left: Clip, right: Clip) bool {
                return left.key < right.key;
            }
        }.lessThan);
        var total: u64 = 0;
        for (clips[0..count], 0..) |clip, index| {
            if (index > 0 and clips[index - 1].key == clip.key) continue;
            total += clip.bytes;
        }
        return total;
    }

    pub fn update(self: *AudioEngine, world: *World, dt: f32) void {
        // The mixer plays in real time, and a tick that runs again takes none.
        if (self.rerun.again) return;
        self.forgetReborn(world);
        const heard = self.syncListener(world, dt);
        self.syncRoom(world);
        under_water.sync(self, world, heard, dt);
        weather_audio.sync(self, world, dt);

        var iterator = self.sounds.valueIterator();
        while (iterator.next()) |record| record.seen = false;

        var any_spatial = false;
        self.occlusion_seen = 0;
        for (world.entitiesWith(AudioSource)) |entity| {
            const source = (world.getComponent(entity, AudioSource) orelse continue).*;
            // The source's WORLD position, so a sound bolted to a moving
            // vehicle is heard where the vehicle is rather than at its local
            // offset (`scene/world_matrices.zig`). An entity with neither a
            // `Transform` nor a parent still has no position at all, which is
            // how a 2D sound stays 2D.
            const transform: ?Transform = if (positioned(world, entity))
                world_matrices.transformOf(world, entity)
            else
                null;
            if (source.spatial) any_spatial = true;
            const occlusion: ?AudioOcclusion = if (world.getComponent(entity, AudioOcclusion)) |found|
                (if (found.enabled) found.* else null)
            else
                null;
            self.syncOne(entity, source, transform, occlusion, dt);
        }
        // The next batch of occlusion rays starts where this one ended.
        self.occlusion_count = self.occlusion_seen;
        self.occlusion_cursor = if (self.occlusion_seen > max_occlusion_rays)
            (self.occlusion_cursor + max_occlusion_rays) % self.occlusion_seen
        else
            0;

        // Only worth saying when it changes what someone hears: a scene of flat
        // 2D sounds needs no listener at all, and warning about one would be
        // noise on every project that never uses spatial audio.
        if (!heard and any_spatial and !self.warned_no_listener) {
            self.warned_no_listener = true;
            log.warn("no active AudioListener: spatial sounds are heard from the origin", .{});
        }

        self.dropUnseen();
        self.syncMusic(world);
        self.reapOneShots();
    }

    /// Anything the sweep did not touch lost its component or its entity.
    fn dropUnseen(self: *AudioEngine) void {
        var stale: std.ArrayList(Entity) = .empty;
        defer stale.deinit(self.allocator);
        var entries = self.sounds.iterator();
        while (entries.next()) |entry| {
            if (entry.value_ptr.seen) continue;
            stale.append(self.allocator, entry.key_ptr.*) catch continue;
        }
        for (stale.items) |entity| self.letGoOf(entity);
    }

    /// A tick has run again. `update` is only for the last of them, but whose
    /// sound went and which came back is known by the tick it happened in.
    /// Nothing starts here, and nothing is heard of it yet.
    fn followAgain(self: *AudioEngine, world: *World) void {
        self.forgetReborn(world);
        var records = self.sounds.valueIterator();
        while (records.next()) |record| record.seen = false;
        for (world.entitiesWith(AudioSource)) |entity| {
            const source = (world.getComponent(entity, AudioSource) orelse continue).*;
            const occluded = if (world.getComponent(entity, AudioOcclusion)) |found| found.enabled else false;
            const signature = ClipSignature.of(source, self.buses.indexOrDefault(source.getBus()), occluded);
            if (self.sounds.getPtr(entity)) |record| {
                if (self.goesOn(record, &signature, source)) {
                    record.seen = true;
                    continue;
                }
                self.letGoOf(entity);
            }
            kept_mod.claimSource(self, entity, &signature, source.play_on_start);
        }
        self.dropUnseen();
        self.syncMusic(world);
    }

    /// Stop and drop the sound and the music player of every entity born
    /// since the last `update`: its id was destroyed and handed out again, so
    /// the new entity's `AudioSource` starts its own sound, never the old
    /// one's halfway through (docs/AUDIO.md -> "Where audio runs in a
    /// frame").
    fn forgetReborn(self: *AudioEngine, world: *const World) void {
        const since = self.synced_revision;
        self.synced_revision = world.write_revision;
        var reborn: std.ArrayList(Entity) = .empty;
        defer reborn.deinit(self.allocator);
        var sounds = self.sounds.keyIterator();
        while (sounds.next()) |entity| {
            if (world.bornAfter(entity.*, since)) reborn.append(self.allocator, entity.*) catch continue;
        }
        for (reborn.items) |entity| self.letGoOf(entity);
        reborn.clearRetainingCapacity();
        var players = self.music.keyIterator();
        while (players.next()) |entity| {
            if (world.bornAfter(entity.*, since)) reborn.append(self.allocator, entity.*) catch continue;
        }
        for (reborn.items) |entity| self.letGoOfMusic(entity);
    }

    // ─── Music ──────────────────────────────────────────────────────────

    /// Bring the music players in line with the `Music` components: load the
    /// track each one is playing, set both volumes from the fades the component
    /// has already worked out, and drop what has faded to nothing.
    fn syncMusic(self: *AudioEngine, world: *World) void {
        var players = self.music.valueIterator();
        while (players.next()) |record| record.seen = false;

        for (world.entitiesWith(Music)) |entity| {
            const music = (world.getComponent(entity, Music) orelse continue).*;
            self.syncMusicOne(entity, music);
        }

        var stale: std.ArrayList(Entity) = .empty;
        defer stale.deinit(self.allocator);
        var entries = self.music.iterator();
        while (entries.next()) |entry| {
            if (entry.value_ptr.seen) continue;
            stale.append(self.allocator, entry.key_ptr.*) catch continue;
        }
        for (stale.items) |entity| self.letGoOfMusic(entity);
    }

    /// While ticks run again (`followAgain`) this only says which track is which.
    fn syncMusicOne(self: *AudioEngine, entity: Entity, music: Music) void {
        const again = self.rerun.again;
        const gop = self.music.getOrPut(self.allocator, entity) catch return;
        if (!gop.found_existing) gop.value_ptr.* = .{};
        const record = gop.value_ptr;
        record.seen = true;
        const bus = self.buses.indexOrDefault(music.getBus());

        // The component decides which track is which; this follows.
        const wanted = music.getActive();
        if (record.active) |*track| {
            if (!track.is(wanted)) {
                // Whatever was playing is on its way out: it becomes the
                // previous slot, and whatever was there is finished with.
                if (record.previous) |*old| self.dropTrack(entity, old);
                track.is_previous = true;
                track.moved = self.rerun.tick;
                record.previous = track.*;
                record.active = null;
            } else if (self.isOver(track)) {
                if (if (music.looping) music.playing or music.gain > 0 else music.playing and track.let_go) {
                    // It begins again, as a sound of its own: a tick that is taken back
                    // finds the one that is over again.
                    self.dropTrack(entity, track);
                    record.active = null;
                } else if (!music.playing and !track.let_go) {
                    track.let_go = true;
                    track.let_go_in = self.rerun.tick;
                }
            } else if (track.bus != bus) {
                // Runtime `Music.bus` change: rebuild the active track on the new group.
                self.dropTrack(entity, track);
                record.active = null;
            }
        }
        if (record.active == null and wanted.len != 0) {
            record.active = if (again) kept_mod.claimTrack(self, entity, wanted, bus) else self.loadTrack(wanted, bus, music.looping);
        }
        // A previous track the component has forgotten is done.
        if (record.previous) |*track| {
            if (music.previous_gain <= 0 or !track.is(music.getPrevious())) {
                self.dropTrack(entity, track);
                record.previous = null;
            }
        }

        if (again) return;
        if (record.active) |*track| {
            track.noteEnd(self.rerun.tick);
            ma.ma_sound_set_volume(track.sound, music.activeVolume() * track.gain);
            ma.ma_sound_set_looping(track.sound, @intFromBool(music.looping));
            if (music.gain <= 0 and !music.playing) {
                _ = ma.ma_sound_stop(track.sound);
            } else if (self.isOver(track)) {
                // The mixer would begin it from the top.
            } else if (ma.ma_sound_is_playing(track.sound) == 0) {
                if (ma.ma_sound_start(track.sound) != ma.MA_SUCCESS)
                    log.warn("could not start music \"{s}\"", .{track.name[0..track.name_len]});
            }
        }
        if (record.previous) |track| {
            ma.ma_sound_set_volume(track.sound, music.previousVolume() * track.gain);
        }
    }

    /// Music always streams: a track is minutes long, and holding one in RAM is
    /// the wrong trade (docs/AUDIO.md).
    fn loadTrack(self: *AudioEngine, name: []const u8, bus: u8, looping: bool) ?Track {
        const loaded = self.loadSound(name, .stream, bus, looping, null) catch return null;
        const sound = loaded.sound;
        var track = Track{ .sound = sound, .gain = loaded.gain, .decoder = loaded.decoder, .bus = bus, .born = self.rerun.tick };
        const copy_len = @min(name.len, components.music_mod.max_track_len);
        @memcpy(track.name[0..copy_len], name[0..copy_len]);
        track.name_len = @intCast(copy_len);
        ma.ma_sound_set_looping(sound, @intFromBool(looping));
        // Music is not a sound in the world: miniaudio spatialises every sound
        // by default, and a track left so played from the origin and faded as
        // the camera moved off (run 3's was 20 times too quiet).
        ma.ma_sound_set_spatialization_enabled(sound, 0);
        ma.ma_sound_set_volume(sound, 0);
        if (ma.ma_sound_start(sound) != ma.MA_SUCCESS) log.warn("could not start music \"{s}\"", .{name});
        return track;
    }

    fn dropTrack(self: *AudioEngine, entity: Entity, track: *const Track) void {
        kept_mod.letGo(self, .{ .track = .{ .entity = entity, .track = track.* } });
    }

    /// The player of `entity` is over.
    fn letGoOfMusic(self: *AudioEngine, entity: Entity) void {
        const record = self.music.fetchRemove(entity) orelse return;
        if (record.value.active) |*track| self.dropTrack(entity, track);
        if (record.value.previous) |*track| self.dropTrack(entity, track);
    }

    /// What the status strip shows: the track playing loudest right now, and
    /// how loud it is.
    pub const NowPlaying = struct {
        track: []const u8,
        gain: f32,
    };

    /// The track playing loudest right now, or null when nothing is.
    ///
    /// ⚠ **The capture is by POINTER.** `record.active orelse continue` copies
    /// the whole `Track` — inline name buffer and all — onto this function's
    /// stack, so the slice handed back pointed into a frame that was gone the
    /// moment it returned. Nothing said so: the caller got a slice of the right
    /// LENGTH full of whatever came next, and the editor's status strip drew
    /// nine missing-glyph boxes where `theme.wav` should have been (live drive
    /// at 175 %, 2026-09-06). The name lives in the map; point at it there.
    pub fn musicPlaying(self: *const AudioEngine) ?NowPlaying {
        var best: ?NowPlaying = null;
        var players = self.music.valueIterator();
        while (players.next()) |record| {
            const track: *const Track = if (record.active) |*live| live else continue;
            // The component's number, not the mixer's: a normalised track's
            // `ma_sound` volume also carries its sidecar gain, which is a
            // property of the file and not how loud the music is turned up.
            const gain = ma.ma_sound_get_volume(track.sound) / track.gain;
            if (best == null or gain > best.?.gain) {
                best = .{ .track = track.name[0..track.name_len], .gain = gain };
            }
        }
        return best;
    }

    /// Live music players (tests, the status strip).
    pub fn musicCount(self: *const AudioEngine) usize {
        return self.music.count();
    }

    /// **The room** (docs/AUDIO.md → "Reverb zones"): the enabled
    /// `ReverbZone` the listener stands deepest inside (the first, in entity
    /// order, on a tie) sets the reverb, its wet scaled by how far in the
    /// listener is; in none, the room is dry and the reverb a bit-exact copy.
    fn syncRoom(self: *AudioEngine, world: *World) void {
        var best: ?ReverbZone = null;
        var best_weight: f32 = 0;
        for (world.entitiesWith(ReverbZone)) |entity| {
            const zone = (world.getComponent(entity, ReverbZone) orelse continue).*;
            if (!zone.enabled) continue;
            if (!positioned(world, entity)) continue;
            const centre = world_matrices.transformOf(world, entity).position + zone.offset;
            const weight = reverb_zone.weightAt(zone, centre, self.listener_position);
            if (weight > best_weight) {
                best = zone;
                best_weight = weight;
            }
        }
        self.room = if (best) |zone| .{
            .wet = std.math.clamp(zone.wet, 0, 1) * best_weight,
            .room_size = zone.room_size,
            .damping = zone.damping,
        } else .{};
        self.reverb.setRoom(self.room);
    }

    /// The room the listener is in as the last `update` found it.
    pub fn currentRoom(self: *const AudioEngine) RoomSettings {
        return self.room;
    }

    /// Point listener 0 at the first active `AudioListener` and apply its master
    /// volume. Returns whether one was found; without one the listener stays at
    /// the origin facing -Z, so spatial sounds are still heard.
    fn syncListener(self: *AudioEngine, world: *World, dt: f32) bool {
        for (world.entitiesWith(AudioListener)) |entity| {
            const listener = (world.getComponent(entity, AudioListener) orelse continue).*;
            if (!listener.active) continue;
            const heard_from = if (self.ears) |ears| (if (world.isAlive(ears)) ears else entity) else entity;
            if (heard_from != self.heard_from) self.forgetMotion();
            self.heard_from = heard_from;
            // The listener's WORLD transform: a listener parented to the
            // player's head has to travel with it.
            const transform: Transform = world_matrices.transformOf(world, heard_from);
            const position = transform.position;
            self.listener_position = position;
            self.listener_entity = entity;
            const forward = transform.forward();
            const up = transform.up();
            ma.ma_engine_listener_set_position(self.engine, 0, position[0], position[1], position[2]);
            ma.ma_engine_listener_set_direction(self.engine, 0, forward[0], forward[1], forward[2]);
            ma.ma_engine_listener_set_world_up(self.engine, 0, up[0], up[1], up[2]);
            // **Doppler.** The listener's own velocity is the difference between
            // where it was and where it is: no physics body is needed, so it
            // works for a camera a script is flying as well as for a character.
            if (dt > 0 and self.has_last_listener) {
                const velocity = (position - self.last_listener) / math.splat(dt);
                ma.ma_engine_listener_set_velocity(self.engine, 0, velocity[0], velocity[1], velocity[2]);
            }
            self.last_listener = position;
            self.has_last_listener = true;
            _ = ma.ma_engine_set_volume(self.engine, listener.master_volume);
            self.warned_no_listener = false;
            return true;
        }
        self.listener_position = math.vec3_zero;
        self.listener_entity = null_entity;
        return false;
    }

    /// The ears are about to be somewhere else at once, or already are (a cut
    /// of a film): the way there is no speed, so nothing heard bends in pitch.
    pub fn forgetMotion(self: *AudioEngine) void {
        self.has_last_listener = false;
    }

    /// Whether the entity has a place in the world at all: its own
    /// `Transform`, or a parent that gives it one.
    fn positioned(world: *const World, entity: Entity) bool {
        return world.getComponent(entity, Transform) != null or world.getParent(entity) != null;
    }

    fn syncOne(self: *AudioEngine, entity: Entity, source: AudioSource, transform: ?Transform, occlusion: ?AudioOcclusion, dt: f32) void {
        const bus = self.buses.indexOrDefault(source.getBus());
        const signature = ClipSignature.of(source, bus, occlusion != null);
        var before: ?SoundRecord = null;
        if (self.sounds.getPtr(entity)) |record| {
            if (self.goesOn(record, &signature, source)) {
                record.seen = true;
                self.applyChanges(record, source, transform, false, dt);
                self.applyOcclusion(record, entity, source, transform, occlusion, dt);
                return;
            }
            // A different clip, bus or load mode: rebuild from scratch.
            before = record.*;
            self.letGoOf(entity);
        }
        self.createSound(entity, source, transform, bus, occlusion != null, dt) catch |err| switch (err) {
            // Already logged once per clip by `loadSound`.
            error.LoadFailed => {},
            else => log.warn("entity {d}: no sound ({s})", .{ entity, @errorName(err) }),
        };
        if (self.sounds.getPtr(entity)) |record| {
            // Only switched on or off: what is in its way still is.
            if (before) |old| if (std.meta.eql(old.signature, signature)) {
                record.occlusion = old.occlusion;
                record.blocked = old.blocked;
            };
            self.applyOcclusion(record, entity, source, transform, occlusion, dt);
        }
    }

    /// Whether the sound an entity has is still the one its source asks for. In
    /// a rollback match the play switch makes another one, so that the one
    /// before can come back.
    fn goesOn(self: *const AudioEngine, record: *const SoundRecord, signature: *const ClipSignature, source: AudioSource) bool {
        if (!std.meta.eql(record.signature, signature.*)) return false;
        return self.rerun.tick == null or record.applied.play_on_start == source.play_on_start;
    }

    /// **Occlusion** (docs/AUDIO.md → "Occlusion"): ask the host whether
    /// something solid stands between the listener and this source (within
    /// the frame's ray budget; otherwise the last answer stands), move the
    /// amount towards it over the component's `smoothing`, and turn the amount
    /// into the low-pass's cutoff and a gain on every volume set on the sound.
    fn applyOcclusion(
        self: *AudioEngine,
        record: *SoundRecord,
        entity: Entity,
        source: AudioSource,
        transform: ?Transform,
        occlusion: ?AudioOcclusion,
        dt: f32,
    ) void {
        const settings = occlusion orelse return;
        const filter = record.filter orelse return;
        const index = self.occlusion_seen;
        self.occlusion_seen += 1;
        const count = self.occlusion_count;
        const turn = if (count == 0) index else (index + count - self.occlusion_cursor % count) % count;
        if (turn < max_occlusion_rays) {
            record.blocked = if (self.occluder) |hook| (if (transform) |place|
                hook.blocked(hook.ctx, self.listener_position, place.position, entity, self.listener_entity)
            else
                false) else false;
        }
        record.occlusion = audio_occlusion.approach(record.occlusion, if (record.blocked) 1 else 0, settings.smoothing, dt);
        const now = audio_occlusion.at(settings, record.occlusion);
        // Wide open is a bit-exact copy: no filter at all, not a 20 kHz one.
        filter.setCutoff(if (record.occlusion > 0) now.cutoff else 0);
        if (now.gain != record.occlusion_gain) {
            record.occlusion_gain = now.gain;
            ma.ma_sound_set_volume(record.sound, source.volume * record.gain * now.gain);
        }
    }

    fn createSound(
        self: *AudioEngine,
        entity: Entity,
        source: AudioSource,
        transform: ?Transform,
        bus: u8,
        occluded: bool,
        dt: f32,
    ) !void {
        if (source.clip_len == 0) return; // An empty clip is not an error, just nothing.
        if (self.sounds.count() >= max_sounds) {
            log.warn("entity {d}: no sound (the scene is at the {d}-sound ceiling)", .{ entity, max_sounds });
            return;
        }
        try self.sounds.ensureUnusedCapacity(self.allocator, 1);

        // An occluded sound plays through its own low-pass on the way to
        // its bus: sound → filter → group.
        var filter: ?*nodes.Lowpass = null;
        if (occluded) {
            const made = try nodes.Lowpass.create(self.allocator, ma.ma_engine_get_node_graph(self.engine), ma.ma_engine_get_channels(self.engine), ma.ma_engine_get_sample_rate(self.engine));
            if (ma.ma_node_attach_output_bus(made.node(), 0, @ptrCast(self.groups[@min(bus, buses_mod.max_buses - 1)]), 0) != ma.MA_SUCCESS) {
                made.destroy(self.allocator);
                return error.AudioInitFailed;
            }
            filter = made;
        }
        errdefer if (filter) |made| made.destroy(self.allocator);
        const loaded = try self.loadSound(source.getClip(), source.load, bus, source.looping, if (filter) |made| made.node() else null);
        const sound = loaded.sound;
        errdefer self.releaseSound(sound, loaded.decoder, null);

        var record = SoundRecord{
            .sound = sound,
            .gain = loaded.gain,
            .decoder = loaded.decoder,
            .filter = filter,
            .signature = ClipSignature.of(source, bus, occluded),
            .applied = source,
            .seen = true,
            .born = self.rerun.tick,
        };
        // `force`: a fresh `ma_sound` carries MINIAUDIO's defaults, not ours, and
        // several differ — spatialization is ON, `doppler_factor` is 1 and
        // `max_distance` is FLT_MAX. Diffing against our component defaults would
        // skip exactly those setters and leave the sound spatialised at the
        // origin. Every field is pushed once, here.
        self.applyChanges(&record, source, transform, true, dt);
        self.sounds.putAssumeCapacity(entity, record);
    }

    /// Push whatever changed since the last frame (or everything, with `force`,
    /// which is what a newly created sound needs). Every miniaudio setter is
    /// cheap, but going through them only on a change keeps a 1000-source scene
    /// off the audio thread's lock and makes the intent legible.
    fn applyChanges(
        self: *AudioEngine,
        record: *SoundRecord,
        source: AudioSource,
        transform: ?Transform,
        force: bool,
        dt: f32,
    ) void {
        const sound = record.sound;
        const was = record.applied;

        if (force or source.volume != was.volume) ma.ma_sound_set_volume(sound, source.volume * record.gain * record.occlusion_gain);
        if (force or source.pitch != was.pitch) ma.ma_sound_set_pitch(sound, @max(source.pitch, 0.0001));
        if (force or source.pan != was.pan) ma.ma_sound_set_pan(sound, source.pan);
        if (force or source.looping != was.looping)
            ma.ma_sound_set_looping(sound, @intFromBool(source.looping));

        if (force or source.spatial != was.spatial)
            ma.ma_sound_set_spatialization_enabled(sound, @intFromBool(source.spatial));
        if (force or source.attenuation != was.attenuation)
            ma.ma_sound_set_attenuation_model(sound, attenuationModel(source.attenuation));
        if (force or source.min_distance != was.min_distance)
            ma.ma_sound_set_min_distance(sound, source.min_distance);
        if (force or source.max_distance != was.max_distance)
            ma.ma_sound_set_max_distance(sound, source.max_distance);
        if (force or source.rolloff != was.rolloff) ma.ma_sound_set_rolloff(sound, source.rolloff);
        if (force or source.doppler_factor != was.doppler_factor)
            ma.ma_sound_set_doppler_factor(sound, source.doppler_factor);
        // The position follows the Transform every frame while spatial: that is
        // what makes a sound ride a moving entity.
        if (source.spatial) {
            const position = if (transform) |value| value.position else math.vec3_zero;
            ma.ma_sound_set_position(sound, position[0], position[1], position[2]);
            // **Doppler.** The source's velocity is the difference between where
            // it was last frame and where it is now, which is true of everything
            // that moves — a physics body, a `Mover`, a script writing a
            // Transform — and needs nothing to report it.
            if (dt > 0 and record.has_last and source.doppler_factor > 0) {
                const velocity = (position - record.last_position) / math.splat(dt);
                ma.ma_sound_set_velocity(sound, velocity[0], velocity[1], velocity[2]);
            }
            record.last_position = position;
            record.has_last = true;
        }

        // `play_on_start` is also the play switch (docs/AUDIO.md): false→true
        // replays from the beginning, true→false stops. On a fresh sound there
        // is no edge to read, so `force` starts it if the source asks.
        if (source.play_on_start and (force or !was.play_on_start)) {
            _ = ma.ma_sound_seek_to_pcm_frame(sound, 0);
            if (ma.ma_sound_start(sound) != ma.MA_SUCCESS)
                log.warn("could not start \"{s}\"", .{source.getClip()});
        } else if (!force and !source.play_on_start and was.play_on_start) {
            _ = ma.ma_sound_stop(sound);
        }

        record.applied = source;
        _ = self;
    }

    /// The sound of `entity` is over.
    fn letGoOf(self: *AudioEngine, entity: Entity) void {
        const record = self.sounds.fetchRemove(entity) orelse return;
        kept_mod.letGo(self, .{ .source = .{ .entity = entity, .record = record.value } });
    }

    /// Uninitialise a sound, then the decoder it read from (a sound still
    /// pulls from its data source until it is uninitialised, so never the
    /// other way round), and free both.
    pub fn releaseSound(self: *AudioEngine, sound: *ma.ma_sound, decoder: ?*ma.ma_decoder, filter: ?*nodes.Lowpass) void {
        ma.ma_sound_uninit(sound);
        self.allocator.destroy(sound);
        if (decoder) |owned| {
            _ = ma.ma_decoder_uninit(owned);
            self.allocator.destroy(owned);
        }
        // The filter it played through, once nothing feeds it.
        if (filter) |owned| owned.destroy(self.allocator);
    }

    // ─── One-shots ──────────────────────────────────────────────────────

    /// Play a clip once and return its controllable handle (`0` on failure).
    /// This is `zigame.audio.play` / `play_at` in Lua. Failures are logged
    /// (once per clip) and swallowed.
    pub fn playOneShot(self: *AudioEngine, clip: []const u8, options: OneShotOptions) u32 {
        if (clip.len == 0 or self.hushed) return 0;
        self.reapOneShots();
        self.makeRoom();
        if (!options.by_itself) if (self.rerun.claim(clip, self.next_handle)) |playing| return self.takeUp(playing, options);
        self.one_shots.ensureUnusedCapacity(self.allocator, 1) catch return 0;

        const loaded = self.loadSound(clip, .decode, self.buses.indexOrDefault(options.bus), options.looping, null) catch return 0;
        const sound = loaded.sound;
        var shot = OneShot{
            .id = 0,
            .sound = sound,
            .gain = loaded.gain,
            .volume = options.volume,
            .pitch = options.pitch,
            .place = placeOf(options.position),
            .looping = options.looping,
        };
        shot.tellVolume();
        shot.tellPitch();
        shot.tellPlace();
        if (options.position != null) {
            ma.ma_sound_set_doppler_factor(sound, 0);
            if (options.min_distance) |min_d| ma.ma_sound_set_min_distance(sound, min_d);
            if (options.max_distance) |max_d| ma.ma_sound_set_max_distance(sound, max_d);
            if (options.rolloff) |r| ma.ma_sound_set_rolloff(sound, r);
            if (options.attenuation) |model| ma.ma_sound_set_attenuation_model(sound, attenuationModel(model));
        }
        if (ma.ma_sound_start(sound) != ma.MA_SUCCESS) {
            log.warn("could not start \"{s}\"", .{clip});
            self.releaseSound(sound, null, null);
            return 0;
        }
        shot.id = if (options.by_itself) self.takeOwnHandle() else self.takeHandle();
        self.one_shots.appendAssumeCapacity(shot);
        if (!options.by_itself) self.rerun.note(clip, shot.id);
        return shot.id;
    }

    /// Steal the oldest rather than refuse: a game that fires more than 64 at
    /// once wants the newest ones, and memory must stay bounded. A sound that
    /// waits for its tick to run again is not one of them yet, and one that goes
    /// round is missed more than one about to end.
    fn makeRoom(self: *AudioEngine) void {
        var playing: usize = 0;
        for (self.one_shots.items) |item| playing += @intFromBool(item.id & rerun_mod.waiting_bit == 0);
        while (playing >= max_one_shots) : (playing -= 1) {
            const oldest = for (self.one_shots.items, 0..) |item, index| {
                if (item.id & rerun_mod.waiting_bit == 0 and !item.looping) break index;
            } else for (self.one_shots.items, 0..) |item, index| {
                if (item.id & rerun_mod.waiting_bit == 0) break index;
            } else return;
            kept_mod.letGo(self, .{ .one_shot = self.one_shots.orderedRemove(oldest) });
        }
    }

    fn takeHandle(self: *AudioEngine) u32 {
        const handle = self.next_handle;
        self.next_handle +%= 1;
        // The top bit marks a sound a rollback has not asked for again.
        if (self.next_handle & (rerun_mod.waiting_bit | own_bit) != 0) self.next_handle = 1;
        return handle;
    }

    fn takeOwnHandle(self: *AudioEngine) u32 {
        const handle = self.next_own;
        self.next_own += 1;
        if (self.next_own & rerun_mod.waiting_bit != 0) self.next_own = own_bit;
        return handle;
    }

    // ─── The floating origin ────────────────────────────────────────────

    /// **The world's numbers moved by `offset`, and nothing in it did**
    /// (docs/PROCGEN.md → "The floating origin"): the ears and all sounds go
    /// with them at once, so what plays at a place is as near as it was.
    pub fn shiftOrigin(self: *AudioEngine, offset: math.Vec) void {
        if (self.has_last_listener) {
            self.last_listener += offset;
            self.listener_position += offset;
            const ears = self.last_listener;
            ma.ma_engine_listener_set_position(self.engine, 0, ears[0], ears[1], ears[2]);
        }
        var records = self.sounds.valueIterator();
        while (records.next()) |record| {
            if (!record.has_last) continue;
            record.last_position += offset;
            const at = record.last_position;
            ma.ma_sound_set_position(record.sound, at[0], at[1], at[2]);
        }
        const moved = placeOf(offset).?;
        for (self.one_shots.items) |*item| item.shift(moved);
        kept_mod.shiftOrigin(self, moved);
    }

    // ─── A rollback ─────────────────────────────────────────────────────

    /// **A tick begins that may run again** (a rollback match,
    /// docs/NETWORKING.md → "Rollback"): what it does to the sounds is
    /// remembered, until `endTick`.
    pub fn beginTick(self: *AudioEngine, tick: u64) void {
        self.rerun.begin(tick, self.next_handle);
        self.noteDesk(self.rerun.desk(tick));
        self.in_tick = true;
        if (!self.rerun.again) kept_mod.expire(self);
    }

    /// The tick is over, and `world` is as it left it.
    pub fn endTick(self: *AudioEngine, world: *World) void {
        if (self.rerun.again) self.followAgain(world);
        self.in_tick = false;
    }

    /// The tick that is running, when it can be taken back; null outside one,
    /// where what happens to a sound is for good.
    pub fn tickNow(self: *const AudioEngine) ?u64 {
        return if (self.in_tick) self.rerun.tick else null;
    }

    fn noteDesk(self: *const AudioEngine, desk: *rerun_mod.Desk) void {
        desk.count = 0;
        for (self.one_shots.items) |item| {
            if (item.id & rerun_mod.waiting_bit != 0 or item.goesByItself() or desk.count == desk.sounds.len) continue;
            desk.sounds[desk.count] = .{ .handle = item.id, .volume = item.volume, .pitch = item.pitch, .place = item.place, .paused = item.paused, .paused_at = item.paused_at };
            desk.count += 1;
        }
        desk.master = self.buses.master;
        for (&desk.volumes, &self.buses.entries) |*volume, *entry| volume.* = entry.volume;
        desk.paused = self.bus_paused;
    }

    /// The match went back to before `tick`, `world` is as it was then, and it
    /// runs again from there: the sounds and the buses are as that tick found
    /// them, and a sound it starts again plays on, with the handle it would
    /// have had. The mixer is told by `caughtUp`.
    pub fn goBack(self: *AudioEngine, tick: u64, world: *const World) void {
        const first = self.rerun.goBack(tick) orelse return;
        self.next_handle = first;
        kept_mod.goBack(self, tick);
        const desk = self.rerun.desk(tick);
        for (self.one_shots.items) |*item| {
            if (item.goesByItself()) continue;
            if (item.id >= first) item.id |= rerun_mod.waiting_bit;
            const setting = desk.find(item.id) orelse continue;
            item.volume = setting.volume;
            item.pitch = setting.pitch;
            item.place = setting.place;
            item.paused = setting.paused;
            if (setting.paused) item.paused_at = setting.paused_at;
        }
        self.buses.master = desk.master;
        for (self.buses.entries[0..], desk.volumes) |*entry, volume| entry.volume = volume;
        self.bus_paused = desk.paused;
        self.synced_revision = world.write_revision;
    }

    /// Every tick has run again: what did not happen this time is stopped, and
    /// the mixer hears how things stand.
    pub fn caughtUp(self: *AudioEngine) void {
        if (!self.rerun.again) return;
        self.rerun.caughtUp();
        var index: usize = 0;
        while (index < self.one_shots.items.len) {
            if (self.one_shots.items[index].id & rerun_mod.waiting_bit == 0) index += 1 else self.releaseSound(self.one_shots.orderedRemove(index).sound, null, null);
        }
        kept_mod.endWaiting(self);
        self.applyBusVolumes();
        self.applyBusPauseState();
        for (self.one_shots.items) |*item| self.tellAll(item);
        var records = self.sounds.valueIterator();
        while (records.next()) |record| record.setQuiet(false);
        var players = self.music.valueIterator();
        while (players.next()) |record| {
            if (record.active) |*track| track.setQuiet(false);
            if (record.previous) |*track| track.setQuiet(false);
        }
    }

    /// The match is over: nothing runs again.
    pub fn endMatch(self: *AudioEngine) void {
        self.caughtUp();
        self.in_tick = false;
        self.rerun.end();
        kept_mod.endMatch(self);
    }

    /// The sound a tick started before it ran again, as it wants it now.
    fn takeUp(self: *AudioEngine, playing: u32, options: OneShotOptions) u32 {
        const handle = self.takeHandle();
        // Over already: it has been heard.
        const index = self.findOneShot(playing) orelse return handle;
        const item = &self.one_shots.items[index];
        item.id = handle;
        item.volume = @max(options.volume, 0);
        item.pitch = options.pitch;
        item.place = placeOf(options.position);
        item.paused = false;
        return handle;
    }

    /// Tell the mixer all that was asked of a sound while ticks ran again.
    fn tellAll(self: *const AudioEngine, item: *OneShot) void {
        item.tellVolume();
        item.tellPitch();
        item.tellPlace();
        if (item.paused) {
            _ = ma.ma_sound_stop(item.sound);
            if (cursorOf(item.sound) != item.paused_at) _ = ma.ma_sound_seek_to_pcm_frame(item.sound, item.paused_at);
        } else if (ma.ma_sound_is_playing(item.sound) == 0 and ma.ma_sound_at_end(item.sound) == 0) {
            // It was paused on a wrong guess: it goes on where it would be now.
            const passed: f64 = @floatFromInt(self.mixedFrames() - item.paused_when);
            const frames = passed * @max(item.pitch, 0.0001) * framesPerMixed(item.sound, self.sampleRate());
            var length: ma.ma_uint64 = 0;
            if (frames >= 1 and ma.ma_sound_get_length_in_pcm_frames(item.sound, &length) == ma.MA_SUCCESS)
                _ = ma.ma_sound_seek_to_pcm_frame(item.sound, @min(item.paused_at + @as(u64, @intFromFloat(@round(frames))), length));
            _ = ma.ma_sound_start(item.sound);
        }
        item.setQuiet(false);
    }

    /// How long the mixer has mixed, in its frames.
    fn mixedFrames(self: *const AudioEngine) u64 {
        return ma.ma_engine_get_time_in_pcm_frames(self.engine);
    }

    /// **A sound that is no file**: `samples` (mono, `rate` a second) play as
    /// `clip` from now on, through every door a file's name plays through.
    /// They are copied and kept as long as the mixer. False when memory is
    /// out or miniaudio will not have them.
    pub fn addMade(self: *AudioEngine, clip: []const u8, samples: []const f32, rate: u32) bool {
        if (self.made.contains(clip)) return true;
        if (samples.len == 0) return false;
        const path = self.resolveZ(clip) catch return false;
        defer self.allocator.free(path);
        const manager = ma.ma_engine_get_resource_manager(self.engine) orelse return false;
        const kept = self.allocator.dupe(f32, samples) catch return false;
        const name = self.allocator.dupe(u8, clip) catch {
            self.allocator.free(kept);
            return false;
        };
        const placed = self.made.put(self.allocator, name, kept);
        if (placed) {
            if (ma.ma_resource_manager_register_decoded_data(manager, path.ptr, kept.ptr, kept.len, ma.ma_format_f32, 1, rate) == ma.MA_SUCCESS) return true;
            _ = self.made.remove(name);
        } else |_| {}
        self.allocator.free(name);
        self.allocator.free(kept);
        return false;
    }

    /// Whether `addMade` has given `clip` its samples.
    pub fn hasMade(self: *const AudioEngine, clip: []const u8) bool {
        return self.made.contains(clip);
    }

    fn findOneShot(self: *AudioEngine, handle: u32) ?usize {
        if (handle == 0) return null;
        for (self.one_shots.items, 0..) |item, index| {
            if (item.id == handle) return index;
        }
        return null;
    }

    /// Stop and release a one-shot sound by handle.
    pub fn stopSound(self: *AudioEngine, handle: u32) bool {
        const index = self.findOneShot(handle) orelse return false;
        kept_mod.letGo(self, .{ .one_shot = self.one_shots.orderedRemove(index) });
        return true;
    }

    /// Whether a track has been played to its end, and stays there. A tick that runs
    /// again asks whether it had been by then.
    fn isOver(self: *const AudioEngine, track: *const Track) bool {
        if (!self.ends_once or ma.ma_sound_at_end(track.sound) == 0) return false;
        return !self.rerun.again or (track.ended orelse return false) <= self.rerun.tick.?;
    }

    /// Pause or resume a live one-shot sound by handle.
    pub fn setSoundPaused(self: *AudioEngine, handle: u32, paused: bool) bool {
        const index = self.findOneShot(handle) orelse return false;
        const item = &self.one_shots.items[index];
        if (paused) {
            if (!item.paused and ma.ma_sound_is_playing(item.sound) != 0) {
                item.paused_at = cursorOf(item.sound);
                item.paused_when = self.mixedFrames();
            }
            _ = ma.ma_sound_stop(item.sound);
        } else {
            if (item.paused) item.paused_when = self.mixedFrames();
            // The mixer begins one that is over from the top. A tick that is taken
            // back could not undo that, so in a match it stays over whatever
            // `ends_once` says.
            const over = (self.ends_once or self.in_tick) and ma.ma_sound_at_end(item.sound) != 0;
            if (!self.rerun.again and !over) _ = ma.ma_sound_start(item.sound);
        }
        item.paused = paused;
        return true;
    }

    /// Change linear volume on a live one-shot sound.
    pub fn setSoundVolume(self: *AudioEngine, handle: u32, volume: f32) bool {
        const index = self.findOneShot(handle) orelse return false;
        const item = &self.one_shots.items[index];
        item.volume = @max(volume, 0);
        if (!self.rerun.again) item.tellVolume();
        return true;
    }

    /// Change pitch multiplier on a live one-shot sound.
    pub fn setSoundPitch(self: *AudioEngine, handle: u32, pitch: f32) bool {
        const index = self.findOneShot(handle) orelse return false;
        const item = &self.one_shots.items[index];
        item.pitch = pitch;
        if (!self.rerun.again) item.tellPitch();
        return true;
    }

    /// Move a live spatial one-shot sound to a new world position.
    pub fn setSoundPosition(self: *AudioEngine, handle: u32, position: math.Vec) bool {
        const index = self.findOneShot(handle) orelse return false;
        const item = &self.one_shots.items[index];
        item.place = placeOf(position);
        if (!self.rerun.again) item.tellPlace();
        return true;
    }

    /// True when `handle` is still active and playing.
    pub fn isSoundPlaying(self: *AudioEngine, handle: u32) bool {
        const index = self.findOneShot(handle) orelse return false;
        const item = self.one_shots.items[index];
        // The mixer is not told yet of one that a tick run again goes on with.
        if (self.rerun.again) return !item.paused and ma.ma_sound_at_end(item.sound) == 0;
        return !item.paused and ma.ma_sound_is_playing(item.sound) != 0;
    }

    /// Release the one-shots that have finished. Cheap: `ma_sound_at_end` is an
    /// atomic read. Paused sounds are kept until resumed or stopped.
    fn reapOneShots(self: *AudioEngine) void {
        var index: usize = 0;
        while (index < self.one_shots.items.len) {
            const item = self.one_shots.items[index];
            if (item.paused or ma.ma_sound_at_end(item.sound) == 0) {
                index += 1;
                continue;
            }
            _ = self.one_shots.orderedRemove(index);
            self.releaseSound(item.sound, null, null);
        }
    }

    /// Pause or resume a named bus (or `"master"` for every bus).
    pub fn setBusPaused(self: *AudioEngine, bus: []const u8, paused: bool) bool {
        const is_master = std.mem.eql(u8, bus, buses_mod.master_name);
        const index = if (is_master) 0 else self.buses.indexOf(bus) orelse return false;
        const turned: []bool = if (is_master) self.bus_paused[0..self.buses.count] else self.bus_paused[index..][0..1];
        @memset(turned, paused);
        // Not a tick's doing, so no tick takes it back.
        if (self.tickNow() == null) for (self.rerun.ticks()) |one| {
            @memset(self.rerun.desk(one.tick).paused[index..][0..turned.len], paused);
        };
        self.applyBusPauseState();
        return true;
    }

    /// True when the named bus is paused.
    pub fn isBusPaused(self: *const AudioEngine, bus: []const u8) bool {
        const index = self.buses.indexOf(bus) orelse return false;
        return self.bus_paused[index];
    }

    /// Pause or resume world audio buses (leaving `"ui"` and `"music"` audible
    /// when a `pauses_world` screen such as a pause menu is shown).
    pub fn setWorldPaused(self: *AudioEngine, paused: bool) void {
        if (self.world_paused == paused) return;
        self.world_paused = paused;
        self.applyBusPauseState();
    }

    fn applyBusPauseState(self: *AudioEngine) void {
        if (self.rerun.again) return;
        for (0..self.buses.count) |index| {
            const name = self.buses.entries[index].getName();
            const paused = self.bus_paused[index] or (self.world_paused and inRoom(name));
            if (paused) {
                _ = ma.ma_sound_group_stop(self.groups[index]);
            } else {
                _ = ma.ma_sound_group_start(self.groups[index]);
            }
        }
    }

    // ─── Buses and global state ─────────────────────────────────────────

    /// Set one bus's volume by name (linear gain) — the player's mixer sliders,
    /// and what `set_bus_volume` calls. `master` is a multiplier over all the
    /// others rather than a group of its own. False when nothing answers to
    /// that name. What a tick of a rollback match sets goes back with it.
    pub fn setBusVolume(self: *AudioEngine, bus: []const u8, volume: f32) bool {
        if (self.tickNow() == null) return self.chooseBusVolume(bus, volume);
        if (!self.buses.setVolume(bus, volume)) return false;
        self.applyBusVolumes();
        return true;
    }

    /// The same as the player's own choice, on a screen of the game: it is
    /// theirs, not the match's, so it stands whatever goes back.
    pub fn chooseBusVolume(self: *AudioEngine, bus: []const u8, volume: f32) bool {
        if (!self.buses.setVolume(bus, volume)) return false;
        for (self.rerun.ticks()) |one| {
            const desk = self.rerun.desk(one.tick);
            if (self.buses.indexOf(bus)) |index| desk.volumes[index] = self.buses.entries[index].volume else desk.master = self.buses.master;
        }
        self.applyBusVolumes();
        return true;
    }

    /// One bus's volume by name (`master` included), or null.
    pub fn busVolume(self: *const AudioEngine, bus: []const u8) ?f32 {
        return self.buses.volumeOf(bus);
    }

    /// Every bus with its volume, in mixer order: what a settings sheet lists.
    pub fn busList(self: *const AudioEngine) []const buses_mod.Bus {
        return self.buses.all();
    }

    /// The `master` multiplier.
    pub fn masterVolume(self: *const AudioEngine) f32 {
        return self.buses.master;
    }

    /// **One strip's meter** by bus name — `master` is the whole mix — as the
    /// last 50 ms window left it, or null for a name no bus answers to
    /// (docs/AUDIO.md → "Meters"). Any thread may ask: the numbers are
    /// published atomically by whichever thread mixes.
    pub fn busLevel(self: *const AudioEngine, bus: []const u8) ?Level {
        if (std.mem.eql(u8, bus, buses_mod.master_name)) return self.master_meter.level();
        const index = self.buses.indexOf(bus) orelse return null;
        return self.meters[index].level();
    }

    /// The whole mix's meter.
    pub fn masterLevel(self: *const AudioEngine) Level {
        return self.master_meter.level();
    }

    /// How many meter windows the mix has completed (a test waits for one).
    pub fn meterWindows(self: *const AudioEngine) u32 {
        return self.master_meter.windowCount();
    }

    /// Push every strip's volume (its own times `master`) onto its group.
    fn applyBusVolumes(self: *AudioEngine) void {
        if (self.rerun.again) return;
        for (0..self.buses.count) |index| {
            ma.ma_sound_group_set_volume(self.groups[index], self.buses.mixVolume(@intCast(index)));
        }
    }

    /// Silence everything and forget every sound: Stop, and every scene load.
    /// The next `update` rebuilds from whatever the world holds then, exactly
    /// like the physics reset. When a tick of a rollback match did it, what
    /// played is there again if that tick is taken back.
    pub fn stopAll(self: *AudioEngine) void {
        if (self.tickNow() == null) kept_mod.releaseAll(self);
        var players = self.music.keyIterator();
        var doomed: std.ArrayList(Entity) = .empty;
        defer doomed.deinit(self.allocator);
        while (players.next()) |key| doomed.append(self.allocator, key.*) catch {};
        for (doomed.items) |entity| self.letGoOfMusic(entity);
        var iterator = self.sounds.iterator();
        while (iterator.next()) |entry| {
            kept_mod.letGo(self, .{ .source = .{ .entity = entry.key_ptr.*, .record = entry.value_ptr.* } });
        }
        self.sounds.clearRetainingCapacity();
        // In a tick that runs again, one that waits to be asked for began after
        // this: it is not there yet.
        const spared: u32 = if (self.in_tick) rerun_mod.waiting_bit else 0;
        var index: usize = 0;
        while (index < self.one_shots.items.len) {
            if (self.one_shots.items[index].id & spared != 0) index += 1 else kept_mod.letGo(self, .{ .one_shot = self.one_shots.orderedRemove(index) });
        }
        self.weather.forget();
        self.warned_no_listener = false;
    }

    /// A file under `assets/` changed on disk, or its import sidecar did
    /// (docs/AUDIO.md → "Import settings"): forget what was read from it and
    /// rebuild every sound playing it on the next `update`, so a new loop
    /// point or `normalize` is heard without reopening the project.
    ///
    /// One-shots already playing are left to finish: they are short, and
    /// nothing owns them to rebuild.
    pub fn invalidateAsset(self: *AudioEngine, path: []const u8) void {
        const described = import_settings.assetOfSidecar(path) orelse path;
        var target_buffer: [asset_path.max_path_len]u8 = undefined;
        const target = asset_path.normalize(&target_buffer, described) orelse return;

        // They hold on to the file as it was.
        kept_mod.releaseAll(self);
        if (self.clip_imports.fetchRemove(target)) |removed| self.allocator.free(removed.key);
        // A clip that failed may load now; forget that it did.
        var failed_keys: std.ArrayList([]const u8) = .empty;
        defer failed_keys.deinit(self.allocator);
        var failed = self.failed_clips.keyIterator();
        while (failed.next()) |key| {
            if (sameClip(key.*, target)) failed_keys.append(self.allocator, key.*) catch return;
        }
        for (failed_keys.items) |key| {
            const removed = self.failed_clips.fetchRemove(key) orelse continue;
            self.allocator.free(removed.key);
        }

        // Every sound on that clip is dropped, and `update` builds it again
        // from the file as it is now — which starts it from the top.
        var doomed: std.ArrayList(Entity) = .empty;
        defer doomed.deinit(self.allocator);
        var sounds = self.sounds.iterator();
        while (sounds.next()) |entry| {
            const signature = &entry.value_ptr.signature;
            if (sameClip(signature.clip[0..signature.clip_len], target)) doomed.append(self.allocator, entry.key_ptr.*) catch return;
        }
        for (doomed.items) |entity| self.letGoOf(entity);

        doomed.clearRetainingCapacity();
        var players = self.music.iterator();
        while (players.next()) |entry| {
            const record = entry.value_ptr;
            const active = if (record.active) |*track| sameClip(track.name[0..track.name_len], target) else false;
            const previous = if (record.previous) |*track| sameClip(track.name[0..track.name_len], target) else false;
            if (active or previous) doomed.append(self.allocator, entry.key_ptr.*) catch return;
        }
        for (doomed.items) |entity| self.letGoOfMusic(entity);
    }

    /// Sounds currently held for entities (tests, the status strip).
    pub fn soundCount(self: *const AudioEngine) usize {
        return self.sounds.count();
    }

    /// Fire-and-forget sounds still playing.
    pub fn oneShotCount(self: *const AudioEngine) usize {
        return self.one_shots.items.len;
    }

    /// True when the entity currently has a live sound.
    pub fn hasSound(self: *const AudioEngine, entity: Entity) bool {
        return self.sounds.contains(entity);
    }

    /// How blocked the entity's sound is, 0 (open) … 1, after the last
    /// `update`; null when it has no sound (docs/AUDIO.md → "Occlusion").
    pub fn occlusionOf(self: *const AudioEngine, entity: Entity) ?f32 {
        const record = self.sounds.getPtr(entity) orelse return null;
        return record.occlusion;
    }

    /// Pull the next frames of the mix into `out` (interleaved, `channels`
    /// floats per frame) and return how many frames were written. Only a
    /// `no_device` engine mixes on demand; with a device the audio thread owns
    /// the mix and this answers 0.
    ///
    /// This is how a test hears: pull a block, measure its RMS.
    pub fn readFrames(self: *AudioEngine, out: []f32) usize {
        if (self.mode != .no_device) return 0;
        const channel_count = ma.ma_engine_get_channels(self.engine);
        if (channel_count == 0) return 0;
        const frames = out.len / channel_count;
        if (frames == 0) return 0;
        if (comptime !has_threading) self.runPendingJobs();
        var read: ma.ma_uint64 = 0;
        if (ma.ma_engine_read_pcm_frames(self.engine, out.ptr, frames, &read) != ma.MA_SUCCESS)
            return 0;
        return @intCast(read);
    }

    /// Run the resource manager's queued jobs on this thread — a stream's next
    /// page, above all — in a build with no job thread to run them
    /// (`has_threading`). Its queue is non-blocking there, so this stops as
    /// soon as it is empty (or after `max_jobs_per_read`).
    fn runPendingJobs(self: *AudioEngine) void {
        const manager = ma.ma_engine_get_resource_manager(self.engine);
        if (manager == null) return;
        var ran: usize = 0;
        while (ran < max_jobs_per_read) : (ran += 1) {
            if (ma.ma_resource_manager_process_next_job(manager) != ma.MA_SUCCESS) return;
        }
    }

    /// Output channel count (2 unless the host asked otherwise).
    pub fn channels(self: *const AudioEngine) u32 {
        return ma.ma_engine_get_channels(self.engine);
    }

    /// Output sample rate in Hz.
    pub fn sampleRate(self: *const AudioEngine) u32 {
        return ma.ma_engine_get_sample_rate(self.engine);
    }

    // ─── Loading ────────────────────────────────────────────────────────

    /// Create one `ma_sound` from a project-relative clip path. The engine's
    /// resource manager reference-counts decoded data, so ten entities on the
    /// same WAV decode it once.
    ///
    /// The clip's import sidecar is part of the load (docs/AUDIO.md → "Import
    /// settings"): its loop points go into the `ma_sound_config` with the
    /// looping flag, so a STREAM's first pages are decoded with them — set
    /// after the fact, a clip shorter than two stream pages (2 s) has already
    /// been read to its end without ever looping back — and `normalize`'s gain
    /// is handed back for the caller to multiply into every volume it sets.
    fn loadSound(
        self: *AudioEngine,
        clip: []const u8,
        load: components.LoadMode,
        bus: u8,
        looping: bool,
        /// What the sound plays into instead of its bus's group (an
        /// occlusion low-pass), or null for the group itself.
        into: ?*ma.ma_node,
    ) !Loaded {
        const path = self.resolveZ(clip) catch |err| {
            self.reportClipFailure(clip, @errorName(err));
            return error.LoadFailed;
        };
        defer self.allocator.free(path);

        const import = self.clipImport(clip, path);
        if (load == .stream and import.loop != null) return self.loadLoopedStream(clip, path, bus, looping, import, into);

        const sound = try self.allocator.create(ma.ma_sound);
        errdefer self.allocator.destroy(sound);
        const flags: u32 = switch (load) {
            // Never `MA_SOUND_FLAG_ASYNC`: a synchronous load is what makes a
            // headless pull deterministic (and keeps the resource manager's job
            // thread out of the picture).
            .decode => ma.MA_SOUND_FLAG_DECODE,
            .stream => ma.MA_SOUND_FLAG_STREAM,
        };
        var config = ma.ma_sound_config_init_2(self.engine);
        config.pFilePath = path.ptr;
        config.flags = flags | (if (looping) @as(u32, ma.MA_SOUND_FLAG_LOOPING) else 0);
        config.pInitialAttachment = into orelse @ptrCast(self.groups[@min(bus, buses_mod.max_buses - 1)]);
        if (import.loop) |loop| {
            config.loopPointBegInPCMFrames = loop.begin;
            config.loopPointEndInPCMFrames = loop.end;
        }
        const result = ma.ma_sound_init_ex(self.engine, &config, sound);
        if (result != ma.MA_SUCCESS) {
            self.reportClipFailure(clip, std.mem.span(ma.ma_result_description(result)));
            return error.LoadFailed;
        }
        return .{ .sound = sound, .gain = import.gain };
    }

    /// A STREAMED clip with loop points plays from its own `ma_decoder`
    /// rather than through the resource manager.
    ///
    /// ⚠ miniaudio 0.11.25's resource-manager stream handles a loop point
    /// twice: the page decoder loops back to `loop_start` inside the page it
    /// fills, and the outer `ma_data_source_read_pcm_frames` ALSO stops the
    /// stream at `loop_end` and SEEKS it — and a stream seek is an
    /// asynchronous job, so reads answer `MA_BUSY` and the mix is silence
    /// until the job thread refills the pages (measured: the track went quiet
    /// at the first `loop_end` and did not come back within the pull). A
    /// decoder seeks synchronously on the mixing thread, so the loop is
    /// sample-exact; the cost is that this one track is decoded on the mixing
    /// thread instead of the job thread, which is how miniaudio plays any
    /// sound made from a decoder.
    fn loadLoopedStream(
        self: *AudioEngine,
        clip: []const u8,
        path: [:0]const u8,
        bus: u8,
        looping: bool,
        import: ClipImport,
        into: ?*ma.ma_node,
    ) !Loaded {
        const loop = import.loop orelse unreachable;
        const decoder = try self.allocator.create(ma.ma_decoder);
        errdefer self.allocator.destroy(decoder);
        const decoder_config = ma.ma_decoder_config_init(ma.ma_format_f32, 0, 0);
        const opened = ma.ma_decoder_init_file(path.ptr, &decoder_config, decoder);
        if (opened != ma.MA_SUCCESS) {
            self.reportClipFailure(clip, std.mem.span(ma.ma_result_description(opened)));
            return error.LoadFailed;
        }
        errdefer _ = ma.ma_decoder_uninit(decoder);
        if (ma.ma_data_source_set_loop_point_in_pcm_frames(decoder, loop.begin, loop.end) != ma.MA_SUCCESS) {
            log.warn("audio: \"{s}\": its loop points could not be set", .{clip});
        }

        const sound = try self.allocator.create(ma.ma_sound);
        errdefer self.allocator.destroy(sound);
        var config = ma.ma_sound_config_init_2(self.engine);
        config.pDataSource = decoder;
        config.flags = if (looping) @as(u32, ma.MA_SOUND_FLAG_LOOPING) else 0;
        config.pInitialAttachment = into orelse @ptrCast(self.groups[@min(bus, buses_mod.max_buses - 1)]);
        const result = ma.ma_sound_init_ex(self.engine, &config, sound);
        if (result != ma.MA_SUCCESS) {
            self.reportClipFailure(clip, std.mem.span(ma.ma_result_description(result)));
            return error.LoadFailed;
        }
        return .{ .sound = sound, .gain = import.gain, .decoder = decoder };
    }

    // ─── Import settings (docs/AUDIO.md → "Import settings") ────────────

    /// The clip's sidecar, read at its first load and remembered — and, when
    /// it asks for `normalize`, the gain that brings its peak to full scale,
    /// worked out by decoding the file once. A sidecar that does not parse is
    /// the defaults (logged once by `import_settings`).
    fn clipImport(self: *AudioEngine, clip: []const u8, path: [:0]const u8) ClipImport {
        var key_buffer: [asset_path.max_path_len]u8 = undefined;
        const key = asset_path.normalize(&key_buffer, clip);
        if (key) |known| {
            if (self.clip_imports.get(known)) |cached| return cached;
        }
        const import = self.readClipImport(clip, path);
        const owned = self.allocator.dupe(u8, key orelse return import) catch return import;
        self.clip_imports.put(self.allocator, owned, import) catch self.allocator.free(owned);
        return import;
    }

    fn readClipImport(self: *AudioEngine, clip: []const u8, path: [:0]const u8) ClipImport {
        const settings = import_settings.readAbsolute(self.allocator, path);
        const wants_loop = settings.loop_start != 0 or settings.loop_end != 0;
        if (!wants_loop and !settings.normalize) return .{};
        // A clip that will not decode is the load's to report, once.
        const facts = self.clipFacts(path, settings.normalize) orelse return .{};
        var import = ClipImport{};
        if (wants_loop) import.loop = loopFrames(settings, facts, clip);
        if (facts.peak) |peak| import.gain = normalizeGain(peak, clip);
        return import;
    }

    /// Below one 16-bit step the clip is silence (or dither); normalising it
    /// would be turning noise up to full scale, so it is left alone.
    pub const silence_peak: f32 = 1.0 / 32768.0;

    /// One pass of `ma_decoder` over the clip at its own rate and channel
    /// count — the values the mixer reads: the rate and length always, and
    /// the largest absolute sample when `with_peak` (which decodes the whole
    /// file once; a long streamed track pays that on its first load).
    ///
    /// `ma_decoder` is allocated here like `ma_sound` is: its only
    /// `MA_ATOMIC` member (`ma_data_source_base.isLooping`) asks for its
    /// natural alignment, so the translated twin matches the C struct — the
    /// same argument `assertLayout` checks for the structs it lists.
    fn clipFacts(self: *AudioEngine, path: [:0]const u8, with_peak: bool) ?ClipFacts {
        const decoder = self.allocator.create(ma.ma_decoder) catch return null;
        defer self.allocator.destroy(decoder);
        const config = ma.ma_decoder_config_init(ma.ma_format_f32, 0, 0);
        if (ma.ma_decoder_init_file(path.ptr, &config, decoder) != ma.MA_SUCCESS) return null;
        defer _ = ma.ma_decoder_uninit(decoder);
        const channel_count: usize = decoder.outputChannels;
        if (channel_count == 0 or decoder.outputSampleRate == 0) return null;
        var facts = ClipFacts{ .rate = decoder.outputSampleRate, .frames = 0 };
        if (ma.ma_decoder_get_length_in_pcm_frames(decoder, &facts.frames) != ma.MA_SUCCESS) facts.frames = 0;
        if (!with_peak) return facts;
        var buffer: [4096]f32 = undefined;
        const frames_per_read = buffer.len / channel_count;
        var peak: f32 = 0;
        while (true) {
            var read: ma.ma_uint64 = 0;
            const result = ma.ma_decoder_read_pcm_frames(decoder, &buffer, frames_per_read, &read);
            const samples: usize = @intCast(read * channel_count);
            for (buffer[0..samples]) |sample| peak = @max(peak, @abs(sample));
            if (result != ma.MA_SUCCESS or read == 0) break;
        }
        facts.peak = peak;
        return facts;
    }

    /// One log line per clip that cannot be loaded, ever — not one per frame.
    /// A source pointing at a missing file is a content bug the developer sees
    /// once and fixes, not a stream that buries every other message.
    fn reportClipFailure(self: *AudioEngine, clip: []const u8, detail: []const u8) void {
        if (self.failed_clips.contains(clip)) return;
        const key = self.allocator.dupe(u8, clip) catch return;
        self.failed_clips.put(self.allocator, key, {}) catch {
            self.allocator.free(key);
            return;
        };
        log.err("audio: cannot play \"{s}\": {s}", .{ clip, detail });
    }

    /// `<project_dir>/<clip>` as a NUL-terminated absolute path for miniaudio.
    /// `..` is refused: a scene file may not reach outside the project, the
    /// same rule `Project.resolve` and the script loader enforce.
    fn resolveZ(self: *AudioEngine, clip: []const u8) ![:0]u8 {
        if (self.project_dir.len == 0)
            return self.allocator.dupeSentinel(u8, clip, 0);
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(self.allocator);
        try out.appendSlice(self.allocator, self.project_dir);
        var parts = std.mem.tokenizeAny(u8, clip, "/\\");
        while (parts.next()) |part| {
            if (std.mem.eql(u8, part, ".")) continue;
            if (std.mem.eql(u8, part, "..")) return error.PathEscapesProject;
            try out.append(self.allocator, std.fs.path.sep);
            try out.appendSlice(self.allocator, part);
        }
        return out.toOwnedSliceSentinel(self.allocator, 0);
    }
};

fn placeOf(position: ?math.Vec) ?[3]f32 {
    const place = position orelse return null;
    return .{ place[0], place[1], place[2] };
}

/// How far a sound has got, in frames of its clip.
fn cursorOf(sound: *ma.ma_sound) u64 {
    var frame: ma.ma_uint64 = 0;
    return if (ma.ma_sound_get_cursor_in_pcm_frames(sound, &frame) == ma.MA_SUCCESS) frame else 0;
}

/// How many frames of its clip a sound plays in one of the mixer's.
fn framesPerMixed(sound: *ma.ma_sound, mixed: u32) f64 {
    var rate: ma.ma_uint32 = 0;
    if (ma.ma_sound_get_data_format(sound, null, null, &rate, null, 0) != ma.MA_SUCCESS or rate == 0) return 1;
    return @as(f64, @floatFromInt(rate)) / @as(f64, @floatFromInt(mixed));
}

/// Whether a clip path as a component spells it names `target` (canonical).
fn sameClip(clip: []const u8, target: []const u8) bool {
    var buffer: [asset_path.max_path_len]u8 = undefined;
    const canonical = asset_path.normalize(&buffer, clip) orelse return false;
    return std.mem.eql(u8, canonical, target);
}

/// The sidecar's loop points in the clip's OWN frames (its sample rate, not
/// the mixer's). A loop point takes effect only while the sound loops: an
/// intro plays once from the start, then `loop_start`..`loop_end` repeats. A
/// `loop_end` at or past the end of the file is the end; a `loop_start` at or
/// past it is ignored with a warning, because miniaudio would seek past the
/// data and stall the loop.
fn loopFrames(settings: import_settings.Settings, facts: ClipFacts, clip: []const u8) ?LoopFrames {
    const begin = framesAt(settings.loop_start, facts.rate);
    var end = if (settings.loop_end == 0) LoopFrames.whole_clip else framesAt(settings.loop_end, facts.rate);
    if (facts.frames > 0) {
        if (begin >= facts.frames) {
            log.warn("audio: \"{s}\": loop_start is past the end of the clip; it loops from the start", .{clip});
            return null;
        }
        if (end != LoopFrames.whole_clip and end >= facts.frames) end = LoopFrames.whole_clip;
    }
    if (end != LoopFrames.whole_clip and end <= begin) return null;
    return .{ .begin = begin, .end = end };
}

/// `1 / peak`, so the loudest sample plays at exactly full scale — or 1 for a
/// silent clip.
fn normalizeGain(peak: f32, clip: []const u8) f32 {
    if (!(peak > AudioEngine.silence_peak)) {
        log.warn("audio: \"{s}\" is silent; normalize leaves it alone", .{clip});
        return 1;
    }
    log.info("audio: \"{s}\" peaks at {d:.4}; normalised by {d:.4}", .{ clip, peak, 1.0 / peak });
    return 1.0 / peak;
}

/// `seconds` at `rate` as a whole frame index.
fn framesAt(seconds: f32, rate: u32) ma.ma_uint64 {
    const exact = @as(f64, seconds) * @as(f64, @floatFromInt(rate));
    return @intFromFloat(@max(0, @round(exact)));
}

/// The miniaudio enum for one of our attenuation models.
fn attenuationModel(model: components.AttenuationModel) ma.ma_attenuation_model {
    return switch (model) {
        .none => ma.ma_attenuation_model_none,
        .inverse => ma.ma_attenuation_model_inverse,
        .linear => ma.ma_attenuation_model_linear,
        .exponential => ma.ma_attenuation_model_exponential,
    };
}

/// Compare Zig's idea of the miniaudio structs we allocate with the C
/// compiler's. They can disagree without any diagnostic: translate-c drops
/// `_Alignas`, so an over-aligned member makes the Zig twin smaller than the
/// real struct and every `create()` below would hand miniaudio a buffer it
/// overruns. Cheap enough to run at every init, and the only alternative is
/// finding out from a heap corruption on the audio thread.
/// Uninitialise and free the `null`-backend context. A no-op in a build
/// without device I/O, where no context is ever made (`ma_context` is opaque
/// there, so it could not even be freed).
fn releaseContext(allocator: std.mem.Allocator, ctx: *ma.ma_context) void {
    if (comptime !has_device_io) return;
    _ = ma.ma_context_uninit(ctx);
    allocator.destroy(ctx);
}

/// A node that could not be made is the engine failing to start.
fn mapNodeError(err: anyerror) InitError {
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.AudioInitFailed,
    };
}

fn assertLayout() error{LayoutMismatch}!void {
    const checks = [_]struct {
        name: []const u8,
        zig_size: usize,
        zig_align: usize,
        c_size: usize,
        c_align: usize,
    }{
        .{ .name = "ma_engine", .zig_size = @sizeOf(ma.ma_engine), .zig_align = @alignOf(ma.ma_engine), .c_size = zg_ma_sizeof_engine(), .c_align = zg_ma_alignof_engine() },
        .{ .name = "ma_sound", .zig_size = @sizeOf(ma.ma_sound), .zig_align = @alignOf(ma.ma_sound), .c_size = zg_ma_sizeof_sound(), .c_align = zg_ma_alignof_sound() },
        .{ .name = "ma_sound_group", .zig_size = @sizeOf(ma.ma_sound_group), .zig_align = @alignOf(ma.ma_sound_group), .c_size = zg_ma_sizeof_sound_group(), .c_align = zg_ma_alignof_sound_group() },
        .{ .name = "ma_engine_config", .zig_size = @sizeOf(ma.ma_engine_config), .zig_align = @alignOf(ma.ma_engine_config), .c_size = zg_ma_sizeof_engine_config(), .c_align = zg_ma_alignof_engine_config() },
        .{ .name = "ma_node_base", .zig_size = @sizeOf(ma.ma_node_base), .zig_align = @alignOf(ma.ma_node_base), .c_size = zg_ma_sizeof_node_base(), .c_align = zg_ma_alignof_node_base() },
        .{ .name = "ma_node_config", .zig_size = @sizeOf(ma.ma_node_config), .zig_align = @alignOf(ma.ma_node_config), .c_size = zg_ma_sizeof_node_config(), .c_align = zg_ma_alignof_node_config() },
    };
    for (checks) |check| {
        if (check.zig_size == check.c_size and check.zig_align == check.c_align) continue;
        log.err(
            "audio: {s} is {d}/{d} (size/align) in Zig but {d}/{d} in C — the translated header no longer matches vendor/miniaudio (see its README)",
            .{ check.name, check.zig_size, check.zig_align, check.c_size, check.c_align },
        );
        return error.LayoutMismatch;
    }
}

test {
    std.testing.refAllDecls(@This());
}
