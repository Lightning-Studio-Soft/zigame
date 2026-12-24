//! **The sounds that are kept unpacked** (docs/TESTING.md → "What holds the
//! memory?"): each clip an `AudioSource` plays with `load` decode, by its
//! file, with who plays it. `AudioEngine.memoryBytes` is their sum.
const std = @import("std");
const ma = @import("miniaudio");
const engine_mod = @import("engine.zig");
const Entity = @import("../ecs/sparse_set.zig").Entity;

const Allocator = std.mem.Allocator;

pub const HeldClip = struct {
    file: []const u8,
    /// One of the entities that play it, the lowest.
    entity: Entity,
    bytes: u64,
    seconds: f64,
};

/// Each clip once, however many sounds play it. Everything is `arena`'s.
pub fn collect(arena: Allocator, engine: *const engine_mod.AudioEngine) error{OutOfMemory}![]const HeldClip {
    var clips: std.StringArrayHashMapUnmanaged(HeldClip) = .empty;
    var records = engine.sounds.iterator();
    while (records.next()) |entry| {
        const record = entry.value_ptr;
        if (record.signature.load != .decode) continue;
        const file = record.signature.clip[0..record.signature.clip_len];
        if (clips.getPtr(file)) |known| {
            known.entity = @min(known.entity, entry.key_ptr.*);
            continue;
        }
        var format: ma.ma_format = ma.ma_format_unknown;
        var channels: ma.ma_uint32 = 0;
        var rate: ma.ma_uint32 = 0;
        if (ma.ma_sound_get_data_format(record.sound, &format, &channels, &rate, null, 0) != ma.MA_SUCCESS) continue;
        var frames: ma.ma_uint64 = 0;
        if (ma.ma_sound_get_length_in_pcm_frames(record.sound, &frames) != ma.MA_SUCCESS) continue;
        const name = try arena.dupe(u8, file);
        try clips.put(arena, name, .{
            .file = name,
            .entity = entry.key_ptr.*,
            .bytes = @as(u64, frames) * channels * ma.ma_get_bytes_per_sample(format),
            .seconds = if (rate == 0) 0 else @as(f64, @floatFromInt(frames)) / @as(f64, @floatFromInt(rate)),
        });
    }
    return clips.values();
}

test {
    _ = @import("held_clips_tests.zig");
}
