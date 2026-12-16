//! **Made sounds as one pinned number** (docs/AUDIO.md → "Making sounds
//! and music"): every sound-effect preset at two seeds and a two-bar track of
//! every mood, each sample's bits folded into one digest. The native `zig
//! build test` and `zig build web-test` (wasm32-wasi under Node) must both
//! land on it — so a recipe made on one machine is the same file made again
//! on another, or in the browser. The synthesiser uses IEEE basic operations
//! only (`synth.zig`: no libm `sin`/`exp`), which is what makes that hold.
//!
//! ⚠ A change to the synthesiser, a preset, the composer or a mood moves the
//! number: re-pin it from the failure's printout in the same commit, move
//! `recipe.version` if an old recipe would now make a different file, and
//! run `zig build web-test`.
const std = @import("std");
const sfx = @import("sfx.zig");
const music = @import("music.zig");

const allocator = std.testing.allocator;

/// The pinned digest (native and wasm32 alike).
const pinned: u64 = 0x801e74e277921282;

fn foldSamples(hasher: *std.hash.Wyhash, samples: []const f32) void {
    for (samples) |sample| {
        const bits: u32 = @bitCast(sample);
        hasher.update(std.mem.asBytes(&std.mem.nativeToLittle(u32, bits)));
    }
}

test "every preset at two seeds and a short track of every mood is one pinned digest" {
    var hasher = std.hash.Wyhash.init(0x5d);
    for (std.enums.values(sfx.Preset)) |which| {
        for ([_]u32{ 0, 1 }) |seed| {
            var sound = try sfx.render(allocator, sfx.preset(which, seed));
            defer sound.deinit(allocator);
            foldSamples(&hasher, sound.samples);
        }
    }
    for (std.enums.values(music.Mood)) |mood| {
        var params = music.preset(mood, 1);
        params.bars = 2;
        var track = try music.render(allocator, params);
        defer track.deinit(allocator);
        foldSamples(&hasher, track.samples);
    }
    const digest = hasher.final();
    if (digest != pinned) {
        std.debug.print("made sounds digest 0x{x:0>16} (pinned 0x{x:0>16})\n", .{ digest, pinned });
        return error.TestUnexpectedResult;
    }
}
