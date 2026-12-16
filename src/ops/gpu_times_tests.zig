const std = @import("std");
const gpu_times = @import("gpu_times.zig");
const gpu_timings = @import("../harness/gpu_timings.zig");

const allocator = std.testing.allocator;

test "gpu times: a pass the GPU gave no time for says so, after the ones it timed" {
    var timings = gpu_timings.Timings{};
    var frame = gpu_timings.Frame{};
    frame.add(.of("main"), null, 1000);
    frame.addVertices(.of("main"), 300);
    frame.add(.of("sun_shadow"), 500_000, 0);
    timings.note(&frame);

    const times = (try gpu_times.collect(allocator, &timings)).?;
    defer gpu_times.free(allocator, times);
    try std.testing.expectEqualStrings("sun_shadow", times.passes[0].name);
    try std.testing.expectEqualStrings("main", times.passes[1].name);
    try std.testing.expectEqual(@as(?f64, null), times.passes[1].ms_per_frame);

    // The tools' answer.
    var json_text: std.Io.Writer.Allocating = .init(allocator);
    defer json_text.deinit();
    var json = std.json.Stringify{ .writer = &json_text.writer };
    try json.beginObject();
    try gpu_times.writeField(&json, times);
    try json.endObject();
    try std.testing.expectEqualStrings(
        \\{"gpu":{"ms_per_frame":null,"best_ms":null,"frames":1,"pass_count":2,"passes":[
    ++
        \\{"name":"sun_shadow","ms_per_frame":0.5,"best_ms":0.5,"recent_ms":0.5,"passes":1,"pixels":0,"vertices":0},
    ++
        \\{"name":"main","ms_per_frame":null,"best_ms":null,"recent_ms":null,"passes":1,"pixels":1000,"vertices":300}]}}
    , json_text.written());

    // And the command line's.
    var line: std.Io.Writer.Allocating = .init(allocator);
    defer line.deinit();
    try gpu_times.writeTime(&line.writer, 7, times.passes[0].ms_per_frame, times.passes[0].best_ms);
    try line.writer.writeAll(" | ");
    try gpu_times.writeTime(&line.writer, 7, times.passes[1].ms_per_frame, times.passes[1].best_ms);
    try std.testing.expectEqualStrings("  0.500 ms (best 0.500) | not measured", line.written());
}
