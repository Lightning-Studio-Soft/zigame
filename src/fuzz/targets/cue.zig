//! Fuzz target: `cues/*.cue.json` — an effect, a sound and a clip played
//! together (`cues/cue_file.zig`). What loads is encoded and read again.
const std = @import("std");
const fuzz = @import("../fuzz.zig");
const common = @import("common.zig");
const cue_file = @import("../../cues/cue_file.zig");
const serialization = @import("../../scene/serialization.zig");

const Allocator = std.mem.Allocator;
const Target = fuzz.Target;

/// `cues/*.cue.json`.
pub const target = Target{
    .name = "cue",
    .format = .json,
    .run = runCue,
    .dictionary = &.{ "effect", "life", "follow", "sound", "volume", "pitch", "pitch_spread", "bus", "flat", "animation", "layer", "trigger", "range", "prefabs/a.json", "a.wav", "../" },
};

fn runCue(allocator: Allocator, input: []const u8) anyerror!void {
    var diag = serialization.Diag{};
    var cue: cue_file.Cue = undefined;
    try cue_file.parse(allocator, input, &cue, &diag);
    const first = try cue_file.encode(allocator, &cue);
    defer allocator.free(first);
    var again: cue_file.Cue = undefined;
    cue_file.parse(allocator, first, &again, &diag) catch |err| {
        if (err == error.OutOfMemory) return err;
        return common.oracleRefused("cue: the engine does not read the cue file it wrote", first, err);
    };
    const second = try cue_file.encode(allocator, &again);
    defer allocator.free(second);
    if (!std.mem.eql(u8, first, second)) return common.oracle("cue: re-encoding wrote different bytes", first, second);
}
