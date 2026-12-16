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
