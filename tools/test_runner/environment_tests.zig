//! A test run is remembered with what of the environment changes a test (`environment.zig`).
const std = @import("std");
const environment = @import("environment.zig");
const build_zig = @import("runner_paths").build_zig;

const testing = std.testing;

fn of(pairs: []const [2][]const u8) ![]u8 {
    var environ: std.process.Environ.Map = .init(testing.allocator);
    defer environ.deinit();
    for (pairs) |pair| try environ.put(pair[0], pair[1]);
    return environment.text(testing.allocator, &environ);
}

test "a run on another backend, card or driver is another run, and one with the same values is not" {
    const Pairs = []const [2][]const u8;
    const vulkan: Pairs = &.{ .{ "ZIGAME_BACKEND", "vulkan" }, .{ "PATH", "/bin" }, .{ "ACO_DEBUG", "none" } };
    const first = try of(vulkan);
    defer testing.allocator.free(first);
    for ([_]Pairs{
        &.{ .{ "ACO_DEBUG", "none" }, .{ "ZIGAME_BACKEND", "vulkan" } },
        &.{ .{ "ZIGAME_BACKEND", "vulkan" }, .{ "PATH", "/usr/bin" }, .{ "TERM", "dumb" }, .{ "ACO_DEBUG", "none" } },
    }) |same| {
        const again = try of(same);
        defer testing.allocator.free(again);
        try testing.expectEqualStrings(first, again);
    }
    for ([_]Pairs{
        &.{},
        &.{.{ "PATH", "/bin" }},
        &.{ .{ "ZIGAME_BACKEND", "d3d12" }, .{ "ACO_DEBUG", "none" } },
        &.{ .{ "ZIGAME_BACKEND", "vulkan" }, .{ "ACO_DEBUG", "force-waitdeps" } },
        // Where one value ends and the next name begins.
        &.{ .{ "ZIGAME_BACKEND", "vulkanACO_DEBUG" }, .{ "ACO_DEBUG", "none" } },
        &.{ .{ "ZIGAME_BACKEND", "vulkan" }, .{ "ACO_DEBUG", "none" }, .{ "ZIGAME_ADAPTER", "software" } },
        &.{ .{ "ZIGAME_BACKEND", "vulkan" }, .{ "ACO_DEBUG", "none" }, .{ "VK_ICD_FILENAMES", "/dev/null" } },
        &.{ .{ "ZIGAME_BACKEND", "vulkan" }, .{ "ACO_DEBUG", "none" }, .{ "LD_LIBRARY_PATH", "/lib" } },
        &.{ .{ "ZIGAME_BACKEND", "vulkan" }, .{ "ACO_DEBUG", "none" }, .{ "DRI_PRIME", "1" } },
        &.{ .{ "ZIGAME_BACKEND", "vulkan" }, .{ "ACO_DEBUG", "none" }, .{ "XDG_RUNTIME_DIR", "/run" } },
    }) |other| {
        const another = try of(other);
        defer testing.allocator.free(another);
        try testing.expect(!std.mem.eql(u8, first, another));
    }
}

test "the text that counts has no value in it" {
    const text = try of(&.{.{ "ZIGAME_TEST_PFX_PASSWORD", "correct horse" }});
    defer testing.allocator.free(text);
    try testing.expect(std.mem.find(u8, text, "ZIGAME_TEST_PFX_PASSWORD\n") != null);
    try testing.expect(std.mem.find(u8, text, "horse") == null);
}

test "every run of tests in build.zig goes through testRun, which counts the environment" {
    const source = try std.Io.Dir.cwd().readFileAlloc(testing.io, build_zig, testing.allocator, .limited(1 << 20));
    defer testing.allocator.free(source);
    var lines = std.mem.splitScalar(u8, source, '\n');
    var number: usize = 0;
    var runs: usize = 0;
    var inside = false;
    while (lines.next()) |line| {
        number += 1;
        if (std.mem.startsWith(u8, line, "fn testRun(")) inside = true;
        if (std.mem.startsWith(u8, line, "}")) inside = false;
        runs += @intFromBool(std.mem.find(u8, line, "testRun(b, ") != null);
        const at = std.mem.find(u8, line, "addRunArtifact(") orelse continue;
        const what = line[at .. std.mem.findScalarPos(u8, line, at, ')') orelse line.len];
        if (inside or std.mem.find(u8, what, "test") == null) continue;
        std.debug.print("build.zig:{d}: a run of tests that forgets the environment: {s}\n", .{ number, std.mem.trim(u8, line, " ") });
        return error.EnvironmentForgotten;
    }
    try testing.expect(runs >= 8);
}
