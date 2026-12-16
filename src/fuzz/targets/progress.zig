//! Fuzz target: a player progress document (`progress.json`,
//! `save/progress.zig`) — a file beside the saved games. What loads is
//! exercised (records, volumes, formatted times), written back, parsed again
//! and written again: the bytes must not move.
const std = @import("std");
const fuzz = @import("../fuzz.zig");
const common = @import("common.zig");
const progress_mod = @import("../../save/progress.zig");

const Allocator = std.mem.Allocator;
const Target = fuzz.Target;

/// A player's `progress.json` (`save/progress.zig`).
pub const target = Target{
    .name = "progress",
    .format = .json,
    .run = runProgress,
    .dictionary = &.{
        "zigame_progress", "levels",     "scene",    "completed",
        "best_time",       "best_score", "settings", "volume",
        "master",          "music",      "sfx",      "ui",
        "fullscreen",
    },
};

fn runProgress(allocator: Allocator, input: []const u8) anyerror!void {
    const loaded = try progress_mod.parse(allocator, input);
    _ = loaded.isEmpty();
    var time_buffer: [32]u8 = undefined;
    for (loaded.records()) |record| {
        _ = loaded.completed(record.getScene());
        if (record.best_time) |seconds| _ = progress_mod.formatTime(&time_buffer, seconds);
    }
    for (loaded.volumeList()) |entry| {
        _ = loaded.volume(entry.getBus());
    }

    const first = try progress_mod.write(allocator, &loaded);
    defer allocator.free(first);

    const again = progress_mod.parse(allocator, first) catch |err| {
        if (err == error.OutOfMemory) return err;
        return common.oracleRefused("progress: the engine refused the progress file it wrote", first, err);
    };
    const second = try progress_mod.write(allocator, &again);
    defer allocator.free(second);
    if (!std.mem.eql(u8, first, second)) {
        return common.oracle("progress: re-encoding wrote different bytes", first, second);
    }
}
