//! **A made sound as a file** (docs/AUDIO.md → "Making sounds and music"):
//! float samples to a 16-bit PCM WAVE, byte for byte the same from the same
//! samples on every machine.
//!
//! Why WAV and not OGG for everything, music included: the engine decodes
//! both, but it encodes neither Vorbis nor anything lossy (stb_vorbis only
//! decodes, miniaudio's encoder writes WAV only), and a lossy encoder would
//! also pad the start of a track with priming samples — the click at the loop
//! point a made track is built not to have. A WAV is exact: the frame the
//! composer wrote at the loop point is the frame the mixer plays.
//!
//! Pure: samples in, bytes out. `audio/wav.zig` is the older writer the
//! tests use; this one takes floats, rounds once and never reads a file.
const std = @import("std");

/// How a float sample becomes a 16-bit one: clamped to [-1, 1], scaled by
/// 32767 and rounded to the nearest step (no dither: a made sound is
/// reproduced from its recipe, so a random step would only make two machines
/// write different bytes).
pub fn quantize(sample: f32) i16 {
    const clamped = std.math.clamp(sample, -1.0, 1.0);
    return @intFromFloat(@round(clamped * 32767.0));
}

/// The size of the header `encode` writes before the samples.
pub const header_bytes: usize = 44;

/// **Encode** `samples` (interleaved when `channels` is 2) at `sample_rate` as
/// a RIFF/WAVE file of 16-bit PCM. Caller frees.
pub fn encode(allocator: std.mem.Allocator, channels: u16, sample_rate: u32, samples: []const f32) error{OutOfMemory}![]u8 {
    const data_bytes: u32 = @intCast(samples.len * 2);
    const block_align: u16 = channels * 2;
    const out = try allocator.alloc(u8, header_bytes + samples.len * 2);
    var cursor: usize = 0;
    const put = struct {
        fn bytes(buffer: []u8, at: *usize, value: []const u8) void {
            @memcpy(buffer[at.*..][0..value.len], value);
            at.* += value.len;
        }
        fn word(buffer: []u8, at: *usize, value: u16) void {
            std.mem.writeInt(u16, buffer[at.*..][0..2], value, .little);
            at.* += 2;
        }
        fn long(buffer: []u8, at: *usize, value: u32) void {
            std.mem.writeInt(u32, buffer[at.*..][0..4], value, .little);
            at.* += 4;
        }
    };
    put.bytes(out, &cursor, "RIFF");
    put.long(out, &cursor, 36 + data_bytes);
    put.bytes(out, &cursor, "WAVE");
    put.bytes(out, &cursor, "fmt ");
    put.long(out, &cursor, 16);
    put.word(out, &cursor, 1); // PCM
    put.word(out, &cursor, channels);
    put.long(out, &cursor, sample_rate);
    put.long(out, &cursor, sample_rate * block_align);
    put.word(out, &cursor, block_align);
    put.word(out, &cursor, 16);
    put.bytes(out, &cursor, "data");
    put.long(out, &cursor, data_bytes);
    for (samples) |sample| put.word(out, &cursor, @bitCast(quantize(sample)));
    std.debug.assert(cursor == out.len);
    return out;
}

test {
    _ = @import("wave_file_tests.zig");
}
