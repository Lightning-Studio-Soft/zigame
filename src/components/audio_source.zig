//! AudioSource — a clip this entity plays.
//!
//! The component is data only: the `ma_sound` behind it lives in a side table
//! inside `audio.AudioEngine`, keyed by entity, so a scene file, an undo, a
//! snapshot restore and `self:set("AudioSource", …)` all stay plain values.
//! Distances are metres, matching `Transform` and physics. See `docs/AUDIO.md`.
const component_meta = @import("../ecs/component_meta.zig");

pub const FieldDescriptor = component_meta.FieldDescriptor;
pub const ComponentMeta = component_meta.ComponentMeta;

/// Longest bus name (`docs/AUDIO.md` -> "Buses").
pub const max_bus_len: usize = 15;

/// How the clip gets from the file to the mixer.
pub const LoadMode = enum(u8) {
    /// Decode the whole file into memory once, then play from RAM. Right for
    /// anything short and repeated; decoded data is shared between sources
    /// playing the same clip.
    decode = 0,
    /// Decode while playing, a page at a time. Right for music and long
    /// ambience, where holding the whole track in RAM is the wrong trade.
    stream = 1,
};

/// How loudness falls off with distance for a spatial source.
pub const AttenuationModel = enum(u8) {
    /// No falloff: audible at full volume anywhere (still panned).
    none = 0,
    /// Physically-flavoured 1/d falloff. The default and the usual choice.
    inverse = 1,
    /// Straight line from `min_distance` (full) to `max_distance` (silent).
    linear = 2,
    /// Steeper than inverse; fades out close and then stays quiet.
    exponential = 3,
};

pub const AudioSource = struct {
    /// Project-relative sound file, e.g. `assets/coin.wav`. WAV and OGG.
    clip: [128]u8 = @splat(0),
    clip_len: u8 = 0,
    /// Which mix group (and volume slider) this sound belongs to, **by name**:
    /// `sfx`, `music`, `ui`, `voice`, or one the project declares under
    /// `"audio": {"buses": ...}`. An unknown name plays on `sfx`, and
    /// `zigame check` says so.
    bus: [max_bus_len + 1]u8 = component_meta.fixedString(max_bus_len + 1, "sfx"),
    bus_len: u8 = 3,
    /// Decode into memory or stream from disk.
    load: LoadMode = .decode,
    /// Linear gain: 0 is silence, 1 is the file as recorded, 2 is twice as loud.
    volume: f32 = 1.0,
    /// Playback speed and pitch together: 2 is an octave up and twice as fast.
    pitch: f32 = 1.0,
    /// Stereo placement for a non-spatial sound: -1 left, 0 centre, 1 right.
    /// Ignored while `spatial` is on — the listener decides then.
    pan: f32 = 0.0,
    /// Restart at the end instead of stopping.
    looping: bool = false,
    /// Start the moment the scene plays. It doubles as the play switch: setting
    /// it back to true on a stopped source replays the clip from the start
    /// (`docs/AUDIO.md` → "Starting and stopping").
    play_on_start: bool = true,
    /// Position the sound in the world: it is attenuated and panned by where
    /// this entity's `Transform` is relative to the `AudioListener`.
    spatial: bool = false,
    /// Which falloff curve `spatial` uses.
    attenuation: AttenuationModel = .inverse,
    /// Metres: closer than this the sound is at full volume.
    min_distance: f32 = 1.0,
    /// Metres: the distance the falloff curve reaches its quietest.
    max_distance: f32 = 100.0,
    /// How sharply the curve drops between the two distances. 1 is the curve as
    /// designed; higher is steeper.
    rolloff: f32 = 1.0,
    /// Pitch shift from relative motion. 0 is off (the default: nothing in the
    /// engine reports velocity yet), 1 is the real-world amount.
    doppler_factor: f32 = 0.0,

    /// Set the clip path (truncated at 127 bytes, NUL-terminated).
    pub fn setClip(self: *AudioSource, path: []const u8) void {
        const copy_len = @min(path.len, self.clip.len - 1);
        @memcpy(self.clip[0..copy_len], path[0..copy_len]);
        self.clip[copy_len] = 0;
        self.clip_len = @intCast(copy_len);
    }

    /// The clip path, without the NUL.
    pub fn getClip(self: *const AudioSource) []const u8 {
        return self.clip[0..self.clip_len];
    }

    /// The bus this plays through.
    pub fn getBus(self: *const AudioSource) []const u8 {
        return self.bus[0..self.bus_len];
    }
};

pub const fields = [_]FieldDescriptor{
    .{ .name = "clip", .display_name = "Clip", .field_type = .string, .len_field = "clip_len", .tooltip = "Project-relative sound file, e.g. assets/coin.wav. WAV and OGG." },
    .{ .name = "bus", .display_name = "Bus", .field_type = .string, .len_field = "bus_len", .tooltip = "Mix group, by name: sfx, music, ui, voice, or one the project declares. Each has its own volume." },
    .{ .name = "load", .display_name = "Load", .field_type = .enum_field, .tooltip = "decode holds the clip in memory (short sounds); stream decodes while playing (music)." },
    .{ .name = "volume", .display_name = "Volume", .field_type = .float, .min = 0.0, .max = 4.0, .speed = 0.01, .tooltip = "Linear gain: 0 is silent, 1 is the file as recorded." },
    .{ .name = "pitch", .display_name = "Pitch", .field_type = .float, .min = 0.05, .max = 8.0, .speed = 0.01, .tooltip = "Speed and pitch together: 2 is an octave up." },
    .{ .name = "pan", .display_name = "Pan", .field_type = .float, .min = -1.0, .max = 1.0, .speed = 0.01, .tooltip = "-1 left, 0 centre, 1 right. Ignored when Spatial is on." },
    .{ .name = "looping", .display_name = "Looping", .field_type = .bool, .tooltip = "Restart at the end instead of stopping." },
    .{ .name = "play_on_start", .display_name = "Play On Start", .field_type = .bool, .tooltip = "Start when the scene plays; setting it true again replays a stopped sound." },
    .{ .name = "spatial", .display_name = "Spatial", .field_type = .bool, .tooltip = "Place the sound at this entity's Transform, heard from the AudioListener." },
    .{ .name = "attenuation", .display_name = "Attenuation", .field_type = .enum_field, .tooltip = "Falloff curve when Spatial is on: none, inverse, linear or exponential." },
    .{ .name = "min_distance", .display_name = "Min Distance", .field_type = .float, .min = 0.001, .max = 10000.0, .speed = 0.1, .tooltip = "Metres: full volume closer than this." },
    .{ .name = "max_distance", .display_name = "Max Distance", .field_type = .float, .min = 0.001, .max = 100000.0, .speed = 0.5, .tooltip = "Metres: where the falloff curve bottoms out." },
    .{ .name = "rolloff", .display_name = "Rolloff", .field_type = .float, .min = 0.0, .max = 20.0, .speed = 0.01, .tooltip = "How sharply the volume drops with distance. 1 is the standard curve." },
    .{ .name = "doppler_factor", .display_name = "Doppler", .field_type = .float, .min = 0.0, .max = 10.0, .speed = 0.01, .tooltip = "Pitch shift from motion. 0 is off." },
};

pub const meta = component_meta.describe(AudioSource, .{
    .name = "AudioSource",
    .category = "Audio",
    .description = "A sound this entity plays. Needs a Transform when Spatial is on.",
    .also = "effect sfx noise speaker",
}, &fields);
