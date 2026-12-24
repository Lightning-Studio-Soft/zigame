//! Tests for the time lines the session keeps (`timeline_cache.zig`).
const std = @import("std");
const testing = std.testing;
const blocking_io = @import("../util/blocking_io.zig");
const timeline_cache = @import("timeline_cache.zig");
const file_mod = @import("timeline_file.zig");

test "a time line is read from the project's folder once, and again after a change" {
    const allocator = testing.allocator;
    const io = blocking_io.io();
    var folder = testing.tmpDir(.{});
    defer folder.cleanup();
    try folder.dir.createDirPath(io, "timelines");
    try folder.dir.writeFile(io, .{ .sub_path = "timelines/a.timeline.json", .data = "{ \"length\": 4, \"timelines\": [ { \"at\": 1, \"timeline\": \"timelines/b.timeline.json\" } ] }" });
    try folder.dir.writeFile(io, .{ .sub_path = "timelines/b.timeline.json", .data = "{ \"length\": 2, \"events\": [ { \"at\": 0.5, \"event\": \"tick\" } ] }" });
    const root = try folder.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(root);
    var cache: timeline_cache.Cache = .init(allocator, root);
    defer cache.deinit();

    const plan = cache.get("timelines/a.timeline.json").?;
    try testing.expectEqual(@as(f64, 1.5), plan.events[0].on);
    try testing.expectEqual(plan, cache.get("timelines/a.timeline.json").?);

    // The one inside changed: the one around it is laid out afresh.
    try folder.dir.writeFile(io, .{ .sub_path = "timelines/b.timeline.json", .data = "{ \"length\": 2, \"events\": [ { \"at\": 1, \"event\": \"tick\" } ] }" });
    cache.invalidate("assets/tree.glb");
    try testing.expectEqual(@as(f64, 1.5), cache.get("timelines/a.timeline.json").?.events[0].on);
    cache.invalidate("timelines/b.timeline.json");
    try testing.expectEqual(@as(f64, 2), cache.get("timelines/a.timeline.json").?.events[0].on);
}

test "a time line outside the project, missing or broken is null, and says why" {
    const allocator = testing.allocator;
    const io = blocking_io.io();
    var folder = testing.tmpDir(.{});
    defer folder.cleanup();
    try folder.dir.writeFile(io, .{ .sub_path = "bad.timeline.json", .data = "{ \"shot\": [] }" });
    const root = try folder.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(root);
    var cache: timeline_cache.Cache = .init(allocator, root);
    defer cache.deinit();
    const cases = [_][2][]const u8{
        .{ "../secret.timeline.json", "the path is empty or leaves the project's folder" },
        .{ "none.timeline.json", "there is no such file" },
        .{ "bad.timeline.json", "has no \"shot\" (did you mean \"shots\"?)" },
    };
    for (cases) |case| {
        var diag: file_mod.Diag = .{};
        if (cache.load(case[0], &diag)) |_| return error.TestExpectedError else |_| {}
        try testing.expectEqualStrings(case[1], diag.message());
        try testing.expectEqual(null, cache.get(case[0]));
    }
    try testing.expectEqual(@as(usize, 3), cache.failed.count());
    try testing.expectEqual(null, cache.get(""));
}

test "a time line whose file is broken for a while is what it was, with the ones inside it, however often it changes" {
    const allocator = testing.allocator;
    const io = blocking_io.io();
    var folder = testing.tmpDir(.{});
    defer folder.cleanup();
    try folder.dir.createDirPath(io, "timelines");
    const outer = "timelines/a.timeline.json";
    const inner = "timelines/b.timeline.json";
    const good = "{ \"length\": 2, \"events\": [ { \"at\": 0.5, \"event\": \"inside\" } ] }";
    try folder.dir.writeFile(io, .{ .sub_path = outer, .data = "{ \"length\": 4, \"timelines\": [ { \"at\": 1, \"timeline\": \"timelines/b.timeline.json\" } ] }" });
    try folder.dir.writeFile(io, .{ .sub_path = inner, .data = good });
    const root = try folder.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(root);
    var cache: timeline_cache.Cache = .init(allocator, root);
    defer cache.deinit();
    const first = cache.get(outer).?;
    try testing.expectEqualStrings("inside", cache.get(inner).?.events[0].row.event);
    const digest = cache.digestOf(outer);
    const generation = cache.generation;

    for ([_][]const u8{ "{ \"length\": 2, \"ev", "", "{ \"events\": 3 }" }) |broken| {
        try folder.dir.writeFile(io, .{ .sub_path = inner, .data = broken });
        cache.invalidate(inner);
        try testing.expectEqual(first, cache.get(outer).?);
        try testing.expectEqual(first, cache.peek(outer).?);
        try testing.expectEqualStrings("inside", first.events[0].row.event);
        try testing.expectEqualStrings("inside", cache.get(inner).?.events[0].row.event);
        try testing.expectEqual(digest, cache.digestOf(outer));
        var diag: file_mod.Diag = .{};
        try testing.expectError(error.InvalidField, cache.load(outer, &diag));
    }
    try testing.expectEqual(generation, cache.generation);

    // As it was, it is the same reading; with another word in it, it is not.
    try folder.dir.writeFile(io, .{ .sub_path = inner, .data = good });
    cache.invalidate(inner);
    try testing.expectEqualStrings("inside", cache.get(outer).?.events[0].row.event);
    try testing.expectEqual(digest, cache.digestOf(outer));
    try testing.expect(cache.generation != generation);
    try folder.dir.writeFile(io, .{ .sub_path = inner, .data = "{ \"length\": 2, \"events\": [ { \"at\": 0.5, \"event\": \"other\" } ] }" });
    cache.invalidate(inner);
    try testing.expectEqualStrings("other", cache.get(outer).?.events[0].row.event);
    try testing.expect(cache.digestOf(outer) != digest);

    // For the next run one that is broken is not there.
    try folder.dir.writeFile(io, .{ .sub_path = inner, .data = "{" });
    cache.invalidate(inner);
    try testing.expect(cache.get(outer) != null);
    cache.forgetOld();
    try testing.expectEqual(null, cache.get(outer));
    try testing.expectEqual(null, cache.peek(outer));
}
