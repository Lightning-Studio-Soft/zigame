//! The budgets in `project.json`: their defaults, their ranges and their patch.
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

test "whoever writes a budget wrong is told every one there is and its limits" {
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const Limit = struct { key: []const u8, words: []const u8, unit: []const u8, least: f64, most: f64, wrong: f64 = 0 };
    const limits = [_]Limit{
        .{ .key = "budget_ms", .words = "the frame budget must be", .unit = "ms", .least = perf_settings.min_budget_ms, .most = perf_settings.max_budget_ms },
        .{ .key = "memory_budget_mb", .words = "a memory budget", .unit = "MB", .least = perf_settings.min_memory_budget_mb, .most = perf_settings.max_memory_budget_mb },
        // Nothing is no limit for the effects.
        .{ .key = "effects_ms", .words = "an effects budget", .unit = "ms", .least = 0, .most = perf_settings.max_budget_ms, .wrong = -1 },
        .{ .key = "download_budget_mb", .words = "a download budget", .unit = "MB", .least = perf_settings.min_download_budget_mb, .most = perf_settings.max_download_budget_mb },
    };
    try std.testing.expectEqual(std.meta.fieldNames(perf_settings.Settings).len, limits.len);
    // Whichever is wrong in a project's file: `zigame check` tells it so.
    for (limits) |limit| {
        const text = try std.fmt.allocPrint(arena, "{{\"name\":\"G\",\"perf\":{{\"{s}\":{d}}}}}", .{ limit.key, limit.wrong });
        const problem = (try manifest.diagnose(arena, text)) orelse return error.NoProblem;
        for (limits) |told| {
            const words = try std.fmt.allocPrint(arena, "{s} {d} to {d} {s}", .{ told.words, told.least, told.most, told.unit });
            try std.testing.expect(std.mem.indexOf(u8, problem.message, words) != null);
        }
        const shape = try std.fmt.allocPrint(arena, "\"{s}\": {d}..{d} or null", .{ limit.key, limit.least, limit.most });
        try std.testing.expect(std.mem.indexOf(u8, perf_settings.patch_text, shape) != null);
    }
}

test "what the game is held to is said in words" {
    const cases = [_]struct { perf_settings.Settings, []const u8 }{
        .{ .{}, "a frame may take 16.6 ms" },
        .{ .{ .budget_ms = 8.3, .download_budget_mb = 50 }, "a frame may take 8.3 ms, its own files may take 50 MB in a build" },
        .{ .{ .memory_budget_mb = 256, .download_budget_mb = 0.5 }, "a frame may take 16.6 ms, the game may hold 256 MB, its own files may take 0.5 MB in a build" },
        .{ .{ .effects_ms = 6 }, "a frame may take 16.6 ms, its effects may take 6 ms of the graphics card" },
        .{ .{ .effects_ms = 0 }, "a frame may take 16.6 ms, its effects have no limit" },
    };
    for (cases) |case| {
        var written: std.Io.Writer.Allocating = .init(allocator);
        defer written.deinit();
        try case[0].writeText(&written.writer);
        try std.testing.expectEqualStrings(case[1], written.written());
    }
}

test "the settings print with their defaults filled in" {
    const text = try (perf_settings.Settings{}).json(allocator);
    defer allocator.free(text);
    try std.testing.expect(std.mem.indexOf(u8, text, "\"budget_ms\": 16.6") != null);
}

test "effects have a quarter of the frame until the project says otherwise, and 0 is no limit" {
    try std.testing.expectApproxEqAbs(@as(f64, 4.15), (perf_settings.Settings{}).effectsMs(), 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, 8.325), (perf_settings.Settings{ .budget_ms = 33.3 }).effectsMs(), 1e-9);
    for ([_]f64{ -1, 1001, std.math.inf(f64), std.math.nan(f64) }) |budget| {
        try std.testing.expectError(error.InvalidPerfSettings, perf_settings.Settings.validate(.{ .effects_ms = budget }));
    }
    for ([_]f64{ 0, 0.5, 6, 1000 }) |budget| {
        const settings: perf_settings.Settings = .{ .effects_ms = budget };
        try settings.validate();
        try std.testing.expectEqual(budget, settings.effectsMs());
    }
    const parsed = try manifest.parse(allocator, "{\"name\":\"G\",\"perf\":{\"effects_ms\":6}}");
    defer parsed.deinit();
    try std.testing.expectEqual(@as(?f64, 6), parsed.value.perf.?.effects_ms);
    const patch = try perf_settings.manifestPatch(allocator, "{\"effects_ms\":0}");
    defer allocator.free(patch);
    try std.testing.expectEqualStrings("{\"perf\":{\"effects_ms\":0}}", patch);
    try std.testing.expectError(error.InvalidPerfSettings, perf_settings.manifestPatch(allocator, "{\"effects_ms\":\"few\"}"));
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

test "a download budget is optional, in megabytes, and refused where no game's files are" {
    try std.testing.expectEqual(@as(?f64, null), (perf_settings.Settings{}).download_budget_mb);
    for ([_]f64{ 0, 0.05, -20, 300_000, std.math.inf(f64), std.math.nan(f64) }) |budget| {
        try std.testing.expectError(error.InvalidPerfSettings, perf_settings.Settings.validate(.{ .download_budget_mb = budget }));
    }
    for ([_]f64{ 0.1, 8, 200, 262_144 }) |budget| try perf_settings.Settings.validate(.{ .download_budget_mb = budget });

    const parsed = try manifest.parse(allocator, "{\"name\":\"G\",\"perf\":{\"download_budget_mb\":50}}");
    defer parsed.deinit();
    try std.testing.expectEqual(@as(?f64, 50), parsed.value.perf.?.download_budget_mb);
    try std.testing.expectEqual(@as(?f64, null), parsed.value.perf.?.memory_budget_mb);
    try std.testing.expectError(error.InvalidPerfSettings, manifest.parse(allocator, "{\"name\":\"G\",\"perf\":{\"download_budget_mb\":0}}"));

    const patch = try perf_settings.manifestPatch(allocator, "{\"download_budget_mb\":50}");
    defer allocator.free(patch);
    try std.testing.expectEqualStrings("{\"perf\":{\"download_budget_mb\":50}}", patch);
    const reset = try perf_settings.manifestPatch(allocator, "{\"download_budget_mb\":null}");
    defer allocator.free(reset);
    try std.testing.expectEqualStrings("{\"perf\":{\"download_budget_mb\":null}}", reset);
    try std.testing.expectError(error.InvalidPerfSettings, perf_settings.manifestPatch(allocator, "{\"download_budget_mb\":\"small\"}"));
}
