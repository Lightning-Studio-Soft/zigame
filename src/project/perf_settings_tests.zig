//! The frame budget in `project.json`: its default, its range and its patch.
const std = @import("std");
const perf_settings = @import("perf_settings.zig");
const manifest = @import("manifest.zig");
const harness_perf = @import("../harness/perf.zig");

const allocator = std.testing.allocator;

test "the default budget is the monitor's and a 60 Hz frame" {
    try std.testing.expectEqual(harness_perf.default_budget_ms, perf_settings.default_budget_ms);
    try perf_settings.Settings.validate(.{});
}

test "a budget no game could mean is refused" {
    for ([_]f64{ 0, 0.5, -16.6, 1001, std.math.inf(f64), std.math.nan(f64) }) |budget| {
        try std.testing.expectError(error.InvalidPerfSettings, perf_settings.Settings.validate(.{ .budget_ms = budget }));
    }
    for ([_]f64{ 1, 8.3, 33.3, 1000 }) |budget| try perf_settings.Settings.validate(.{ .budget_ms = budget });
}

test "the manifest reads the budget and refuses a bad one with its line" {
    const good = try manifest.parse(allocator, "{\"name\":\"G\",\"perf\":{\"budget_ms\":33.3}}");
    defer good.deinit();
    try std.testing.expectApproxEqAbs(@as(f64, 33.3), good.value.perf.?.budget_ms, 1e-9);

    const text =
        \\{
        \\  "name": "G",
        \\  "perf": { "budget_ms": 0 }
        \\}
    ;
    try std.testing.expectError(error.InvalidPerfSettings, manifest.parse(allocator, text));
    const problem = (try manifest.diagnose(allocator, text)) orelse return error.NoProblem;
    defer allocator.free(problem.message);
    try std.testing.expectEqual(@as(u64, 3), problem.line);
    try std.testing.expect(std.mem.indexOf(u8, problem.message, "perf") != null);
}

test "a patch names only budget_ms, and null resets it" {
    const patch = try perf_settings.manifestPatch(allocator, "{\"budget_ms\":8.3}");
    defer allocator.free(patch);
    try std.testing.expectEqualStrings("{\"perf\":{\"budget_ms\":8.3}}", patch);
    const reset = try perf_settings.manifestPatch(allocator, "{\"budget_ms\":null}");
    defer allocator.free(reset);
    try std.testing.expectEqualStrings("{\"perf\":{\"budget_ms\":null}}", reset);
    try std.testing.expectError(error.InvalidPerfSettings, perf_settings.manifestPatch(allocator, "{\"budget\":8}"));
    try std.testing.expectError(error.InvalidPerfSettings, perf_settings.manifestPatch(allocator, "{\"budget_ms\":\"fast\"}"));
    try std.testing.expectError(error.InvalidPerfSettings, perf_settings.manifestPatch(allocator, "[16]"));
}

test "the settings print with their defaults filled in" {
    const text = try (perf_settings.Settings{}).json(allocator);
    defer allocator.free(text);
    try std.testing.expect(std.mem.indexOf(u8, text, "\"budget_ms\": 16.6") != null);
}

test "a memory budget is optional, in megabytes, and refused outside what a machine has" {
    // None by default: memory is held to nothing until the project says so.
    try std.testing.expectEqual(@as(?f64, null), (perf_settings.Settings{}).memory_budget_mb);
    for ([_]f64{ 0, 8, -512, 300_000, std.math.inf(f64), std.math.nan(f64) }) |budget| {
        try std.testing.expectError(error.InvalidPerfSettings, perf_settings.Settings.validate(.{ .memory_budget_mb = budget }));
    }
    for ([_]f64{ 16, 512, 4096, 262_144 }) |budget| try perf_settings.Settings.validate(.{ .memory_budget_mb = budget });

    const parsed = try manifest.parse(allocator, "{\"name\":\"G\",\"perf\":{\"memory_budget_mb\":1024}}");
    defer parsed.deinit();
    try std.testing.expectEqual(@as(?f64, 1024), parsed.value.perf.?.memory_budget_mb);
    try std.testing.expectApproxEqAbs(perf_settings.default_budget_ms, parsed.value.perf.?.budget_ms, 1e-9);

    // The patch takes it, and null removes it.
    const patch = try perf_settings.manifestPatch(allocator, "{\"memory_budget_mb\":512}");
    defer allocator.free(patch);
    try std.testing.expectEqualStrings("{\"perf\":{\"memory_budget_mb\":512}}", patch);
    const reset = try perf_settings.manifestPatch(allocator, "{\"memory_budget_mb\":null}");
    defer allocator.free(reset);
    try std.testing.expectEqualStrings("{\"perf\":{\"memory_budget_mb\":null}}", reset);
    try std.testing.expectError(error.InvalidPerfSettings, perf_settings.manifestPatch(allocator, "{\"memory_budget_mb\":\"big\"}"));
}
