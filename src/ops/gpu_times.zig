//! **The GPU's side of a frame, as the ops answer it**: the session's pass
//! timings (`harness/gpu_timings.zig`) copied out for `bench` and `get_perf`,
//! and the one JSON object both doors write (docs/TESTING.md → "GPU time,
//! pass by pass").
const std = @import("std");
const api = @import("api.zig");
const gpu_timings = @import("../harness/gpu_timings.zig");

/// The timings as an answer, the most expensive pass first; null when no
/// frame was timed. Free with `free`.
pub fn collect(allocator: std.mem.Allocator, timings: *const gpu_timings.Timings) error{OutOfMemory}!?api.GpuTimes {
    if (timings.frames == 0) return null;
    const rows = timings.slice();
    const passes = try allocator.alloc(api.GpuPassTime, rows.len);
    errdefer allocator.free(passes);
    var filled: usize = 0;
    errdefer for (passes[0..filled]) |pass| allocator.free(pass.name);
    for (rows) |*row| {
        passes[filled] = .{
            .name = try allocator.dupe(u8, row.name.slice()),
            .ms_per_frame = timings.meanMs(row),
            .best_ms = if (row.bestNs()) |ns| gpu_timings.toMs(@floatFromInt(ns)) else null,
            .recent_ms = row.recentMs(),
            .passes = row.count,
            .pixels = row.fragments,
            .vertices = row.vertices,
        };
        filled += 1;
    }
    std.mem.sort(api.GpuPassTime, passes, {}, struct {
        fn costlier(_: void, a: api.GpuPassTime, b: api.GpuPassTime) bool {
            // A pass without a time goes last.
            return (a.ms_per_frame orelse -1) > (b.ms_per_frame orelse -1);
        }
    }.costlier);
    return .{
        .frames = timings.frames,
        .ms_per_frame = timings.frameMs(),
        .best_ms = timings.bestMs(),
        .recent_ms = timings.recentMs(),
        .pass_count = timings.count,
        .passes = passes,
    };
}

pub fn free(allocator: std.mem.Allocator, times: api.GpuTimes) void {
    for (times.passes) |pass| allocator.free(pass.name);
    allocator.free(times.passes);
}

/// `4.100 ms (best 4.000)`, or that the GPU gave no time for it: a 0 would
/// read as a free pass. `width` lines a column of them up.
pub fn writeTime(out: *std.Io.Writer, width: usize, mean_ms: ?f64, best_ms: ?f64) std.Io.Writer.Error!void {
    const mean = mean_ms orelse return out.writeAll("not measured");
    try out.print("{[mean]d:>[width].3} ms (best {[best]d:.3})", .{ .mean = mean, .width = width, .best = best_ms orelse mean });
}

/// `"gpu": {…}`, or `"gpu": null` where the device cannot time a pass — said,
/// so nobody reads a missing number as a free frame.
pub fn writeField(json: *std.json.Stringify, times: ?api.GpuTimes) std.json.Stringify.Error!void {
    try json.objectField("gpu");
    const gpu = times orelse return json.write(null);
    try json.beginObject();
    try json.objectField("ms_per_frame");
    try json.write(gpu.ms_per_frame);
    try json.objectField("best_ms");
    try json.write(gpu.best_ms);
    try json.objectField("frames");
    try json.write(gpu.frames);
    try json.objectField("pass_count");
    try json.write(gpu.pass_count);
    try json.objectField("passes");
    try json.beginArray();
    for (gpu.passes) |pass| {
        try json.beginObject();
        try json.objectField("name");
        try json.write(pass.name);
        try json.objectField("ms_per_frame");
        try json.write(pass.ms_per_frame);
        try json.objectField("best_ms");
        try json.write(pass.best_ms);
        try json.objectField("recent_ms");
        try json.write(pass.recent_ms);
        try json.objectField("passes");
        try json.write(pass.passes);
        try json.objectField("pixels");
        try json.write(pass.pixels);
        try json.objectField("vertices");
        try json.write(pass.vertices);
        try json.endObject();
    }
    try json.endArray();
    try json.endObject();
}

test {
    _ = @import("gpu_times_tests.zig");
}
