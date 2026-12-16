//! A minimal RIFF/WAVE writer: 16-bit PCM, mono or stereo.
//!
//! Decoding is miniaudio's job — this is only here so the engine can *make* a
//! sound file. Two uses: the headless tests need a real clip on disk to prove
//! the mix is non-zero (a fixture generated at test time beats a binary blob in
//! the repo), and `blip` is the ready-made "coin" a template or a manual
//! device check can drop into a project's `assets/`.
const std = @import("std");
const blocking_io = @import("../util/blocking_io.zig");

pub const Format = struct {
    sample_rate: u32 = 48_000,
    channels: u16 = 1,
};

/// Encode 16-bit PCM `samples` (interleaved) as a WAVE file. Caller frees.
pub fn encode(
    allocator: std.mem.Allocator,
    format: Format,
    samples: []const i16,
) error{OutOfMemory}![]u8 {
    const bits_per_sample: u16 = 16;
    const block_align: u16 = format.channels * bits_per_sample / 8;
    const data_bytes: u32 = @intCast(samples.len * 2);

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.ensureTotalCapacity(allocator, 44 + samples.len * 2);

    try out.appendSlice(allocator, "RIFF");
    appendU32(&out, allocator, 36 + data_bytes);
    try out.appendSlice(allocator, "WAVE");

    try out.appendSlice(allocator, "fmt ");
    appendU32(&out, allocator, 16); // PCM chunk size
    appendU16(&out, allocator, 1); // WAVE_FORMAT_PCM
    appendU16(&out, allocator, format.channels);
    appendU32(&out, allocator, format.sample_rate);
    appendU32(&out, allocator, format.sample_rate * block_align); // bytes per second
    appendU16(&out, allocator, block_align);
    appendU16(&out, allocator, bits_per_sample);

    try out.appendSlice(allocator, "data");
    appendU32(&out, allocator, data_bytes);
    for (samples) |sample| appendU16(&out, allocator, @bitCast(sample));

    return out.toOwnedSlice(allocator);
}

/// A short decaying sine — the "coin blip" shape: loud enough to measure, over
/// fast enough that a test does not have to pull a second of frames.
/// `seconds` at `frequency` Hz, mono, exponentially faded to silence.
pub fn blip(
    allocator: std.mem.Allocator,
    format: Format,
    seconds: f32,
    frequency: f32,
    amplitude: f32,
) error{OutOfMemory}![]u8 {
    const frame_count: usize = @intFromFloat(@as(f32, @floatFromInt(format.sample_rate)) * seconds);
    const samples = try allocator.alloc(i16, frame_count * format.channels);
    defer allocator.free(samples);
    const rate: f32 = @floatFromInt(format.sample_rate);
    for (0..frame_count) |frame| {
        const time = @as(f32, @floatFromInt(frame)) / rate;
        const envelope = @exp(-5.0 * time / @max(seconds, 0.0001));
        const value = @sin(time * frequency * 2.0 * std.math.pi) * envelope * amplitude;
        const scaled: i16 = @intFromFloat(std.math.clamp(value, -1.0, 1.0) * 32000.0);
        for (0..format.channels) |channel| samples[frame * format.channels + channel] = scaled;
    }
    return encode(allocator, format, samples);
}

/// Write a `blip` to `path` (which must already have a parent directory).
pub fn writeBlip(
    allocator: std.mem.Allocator,
    path: []const u8,
    format: Format,
    seconds: f32,
    frequency: f32,
) !void {
    const bytes = try blip(allocator, format, seconds, frequency, 0.8);
    defer allocator.free(bytes);
    try std.Io.Dir.cwd().writeFile(blocking_io.io(), .{ .sub_path = path, .data = bytes });
}

fn appendU16(out: *std.ArrayList(u8), allocator: std.mem.Allocator, value: u16) void {
    // Capacity is reserved up front by `encode`; a WAVE header is 44 bytes.
    out.appendSlice(allocator, &std.mem.toBytes(std.mem.nativeToLittle(u16, value))) catch {};
}

fn appendU32(out: *std.ArrayList(u8), allocator: std.mem.Allocator, value: u32) void {
    out.appendSlice(allocator, &std.mem.toBytes(std.mem.nativeToLittle(u32, value))) catch {};
}

test "a blip is a well-formed WAVE file" {
    const bytes = try blip(std.testing.allocator, .{ .sample_rate = 8000, .channels = 1 }, 0.1, 440, 0.8);
    defer std.testing.allocator.free(bytes);
    try std.testing.expectEqualStrings("RIFF", bytes[0..4]);
    try std.testing.expectEqualStrings("WAVE", bytes[8..12]);
    try std.testing.expectEqualStrings("fmt ", bytes[12..16]);
    try std.testing.expectEqualStrings("data", bytes[36..40]);
    // 0.1 s at 8 kHz, mono, 16-bit = 1600 bytes of samples.
    try std.testing.expectEqual(@as(usize, 44 + 1600), bytes.len);
    try std.testing.expectEqual(@as(u32, 36 + 1600), std.mem.readInt(u32, bytes[4..8], .little));
    try std.testing.expectEqual(@as(u32, 1600), std.mem.readInt(u32, bytes[40..44], .little));
    try std.testing.expectEqual(@as(u32, 8000), std.mem.readInt(u32, bytes[24..28], .little));
}
