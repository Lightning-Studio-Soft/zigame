//! `project.json` → `net`: the rates lockstep can run at, and a manifest
//! that names another refused with its line.
const std = @import("std");
const net_settings = @import("net_settings.zig");
const manifest = @import("manifest.zig");

const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const allocator = std.testing.allocator;

test "lockstep runs at the fixed step divided by a whole number: 60, 30, 20 or 15 Hz" {
    for (net_settings.tick_rates) |rate| {
        const settings = net_settings.Settings{ .tick_rate = rate };
        try settings.validate();
        try expectEqual(@as(u32, 60), settings.stepsPerTick() * rate);
    }
    try expectEqual(@as(u32, 1), (net_settings.Settings{}).stepsPerTick());
    try expectEqual(@as(u32, 2), (net_settings.Settings{ .tick_rate = 30 }).stepsPerTick());
    for ([_]u32{ 0, 1, 10, 25, 45, 59, 61, 120, 1000 }) |rate| {
        try std.testing.expectError(error.InvalidNetSettings, (net_settings.Settings{ .tick_rate = rate }).validate());
    }
}

test "a manifest's net.tick_rate is read, a missing one is 60, and one the step cannot divide is refused on its line" {
    {
        var parsed = try manifest.parse(allocator, "{\"name\":\"swarm\",\"net\":{\"tick_rate\":30}}");
        defer parsed.deinit();
        try expectEqual(@as(u32, 30), parsed.value.netSettings().tick_rate);
    }
    {
        var parsed = try manifest.parse(allocator, "{\"name\":\"plain\"}");
        defer parsed.deinit();
        try expectEqual(@as(u32, 60), parsed.value.netSettings().tick_rate);
        try expectEqual(@as(u32, 1), parsed.value.netSettings().stepsPerTick());
    }
    const bad = "{\n  \"name\": \"swarm\",\n  \"net\": { \"tick_rate\": 25 }\n}\n";
    try std.testing.expectError(error.InvalidNetSettings, manifest.parse(allocator, bad));
    const problem = (try manifest.diagnose(allocator, bad)) orelse return error.NoProblemFound;
    defer allocator.free(problem.message);
    try expectEqual(@as(u64, 3), problem.line);
    try expect(std.mem.indexOf(u8, problem.message, "60, 30, 20 or 15") != null);
}

test "what a state-sync host tells a client is read, nothing said is everything and 1,000 bytes a snapshot, and a number out of range is refused" {
    {
        var parsed = try manifest.parse(allocator, "{\"name\":\"arena\",\"net\":{\"relevance\":60,\"sight\":true,\"bytes_per_second\":12000}}");
        defer parsed.deinit();
        const settings = parsed.value.netSettings();
        try expectEqual(@as(f32, 60), settings.relevance);
        try expect(settings.sight);
        try expectEqual(@as(usize, 400), settings.snapshotBudget());
        try expectEqual(@as(u32, 60), settings.tick_rate);
    }
    const plain = net_settings.Settings{};
    try expectEqual(@as(f32, 0), plain.relevance);
    try expect(!plain.sight);
    try expectEqual(@as(usize, 1000), plain.snapshotBudget());
    for ([_]net_settings.Settings{
        .{ .relevance = -1 },
        .{ .relevance = std.math.nan(f32) },
        .{ .relevance = 1e9 },
        .{ .bytes_per_second = 0 },
        .{ .bytes_per_second = 2_999 },
        .{ .bytes_per_second = 35_001 },
    }) |settings| try std.testing.expectError(error.InvalidNetSettings, settings.validate());
    const bad = "{\n  \"name\": \"arena\",\n  \"net\": { \"bytes_per_second\": 100 }\n}\n";
    const problem = (try manifest.diagnose(allocator, bad)) orelse return error.NoProblemFound;
    defer allocator.free(problem.message);
    try expectEqual(@as(u64, 3), problem.line);
    try expect(std.mem.indexOf(u8, problem.message, "3000 to 35000") != null);
}

test "how a host judges a blow is read, off unless a project asks, and a time out of range is refused" {
    {
        var parsed = try manifest.parse(allocator, "{\"name\":\"arena\",\"net\":{\"fair_hits\":true,\"cover_ms\":150,\"rewind_max_ms\":400}}");
        defer parsed.deinit();
        const settings = parsed.value.netSettings();
        try expect(settings.fair_hits);
        try expectEqual(@as(u32, 9), settings.coverTicks());
        try expectEqual(@as(f32, 400), settings.lookBackMs());
    }
    const plain = net_settings.Settings{};
    try expect(!plain.fair_hits);
    try expectEqual(@as(u32, 12), plain.coverTicks());
    // Half a second as before; with fair hits as far as a ping of 450 ms needs.
    try expectEqual(@as(f32, 500), plain.lookBackMs());
    try expectEqual(@as(f32, 700), (net_settings.Settings{ .fair_hits = true }).lookBackMs());
    for ([_]net_settings.Settings{
        .{ .cover_ms = -1 },
        .{ .cover_ms = std.math.nan(f32) },
        .{ .cover_ms = 1_001 },
        .{ .rewind_max_ms = -5 },
        .{ .rewind_max_ms = std.math.inf(f32) },
    }) |settings| try std.testing.expectError(error.InvalidNetSettings, settings.validate());
    const bad = "{\n  \"name\": \"arena\",\n  \"net\": { \"rewind_max_ms\": 5000 }\n}\n";
    const problem = (try manifest.diagnose(allocator, bad)) orelse return error.NoProblemFound;
    defer allocator.free(problem.message);
    try expectEqual(@as(u64, 3), problem.line);
    try expect(std.mem.indexOf(u8, problem.message, "rewind_max_ms is milliseconds") != null);
}

test "a patch of the settings holds each one's type, and null is the default again" {
    for ([_][]const u8{
        "{\"fair_hits\":true,\"cover_ms\":150.5,\"rewind_max_ms\":400}",
        "{\"relevance\":60.5}",
        "{\"relevance\":60,\"sight\":false}",
        "{\"bytes_per_second\":9000}",
        "{\"sight\":null,\"tick_rate\":null,\"relevance\":null,\"bytes_per_second\":null}",
    }) |text| {
        const patch = try net_settings.manifestPatch(allocator, text);
        defer allocator.free(patch);
        try expect(std.mem.startsWith(u8, patch, "{\"net\":{"));
    }
    for ([_][]const u8{ "{\"sight\":1}", "{\"fair_hits\":1}", "{\"cover_ms\":true}", "{\"relevance\":\"far\"}", "{\"relevance\":true}", "{\"bytes_per_second\":9000.5}", "{\"tick_rate\":30.5}", "{\"range\":60}", "[60]", "60" }) |text| {
        try std.testing.expectError(error.InvalidNetSettings, net_settings.manifestPatch(allocator, text));
    }
}
