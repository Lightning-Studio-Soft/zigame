//! **Hot reload under 100 ms** (docs/TESTING.md → "Targets"): a scene file
//! saved on disk is in the live world that soon, through the real watcher
//! thread and nothing else — no manual scan, the session pumped the way the
//! editor pumps it.
//!
//! The latency is measured on the real clock, so the 100 ms target is
//! ASSERTED only where the clock is a budget (`bench.clockVerdict`: not on CI,
//! not with `ZIGAME_BUSY`), and printed everywhere. What is asserted
//! everywhere is what a clock cannot fake: the reload happens by itself, once
//! per save. Its ceiling follows the clock too: two seconds where the clock is
//! a budget (the old rule's worst case was half a second, a whole interval to
//! see the save plus a whole one to see it hold), thirty where the machine is
//! busy with other work and can hold the watcher's thread back.
const std = @import("std");
const ops_mod = @import("ops.zig");
const harness = @import("../harness/harness.zig");
const Transform = @import("../math/transform.zig").Transform;

const Session = ops_mod.Session;
const Project = ops_mod.Project;
const allocator = std.testing.allocator;

/// The target, in milliseconds.
const target_ms: f64 = 100;
/// Saves measured; the verdict is on the median.
const samples = 7;

test "a scene saved on disk is in the live world within 100 ms, by the watcher alone" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const length = try tmp.dir.realPath(std.testing.io, &buffer);
    const root = try std.fs.path.join(allocator, &.{ buffer[0..length], "proj" });
    defer allocator.free(root);
    var project = try Project.createWithOptions(allocator, root, "sandbox3d", "proj", .{ .git = false });
    project.deinit();

    const session = try Session.open(allocator, std.testing.io, root);
    defer session.deinit();
    try session.loadDefaultScene();
    try std.testing.expect(session.watcher != null);

    const scene_file = try std.fs.path.join(allocator, &.{ root, "scenes", "main.json" });
    defer allocator.free(scene_file);
    const original = try session.project.readFile(allocator, "scenes/main.json", 1 << 20);
    defer allocator.free(original);
    const needle = "\"position\": [0, 0.5, 0]";
    try std.testing.expect(std.mem.indexOf(u8, original, needle) != null);

    const verdict = harness.bench.clockVerdict();
    const ceiling_s: u64 = if (verdict.trusted) 2 else 30;
    var latencies: [samples]f64 = undefined;
    const io = std.testing.io;
    for (&latencies, 0..) |*latency, index| {
        // Each save moves the cube somewhere new, so each is a real change.
        var replacement_buffer: [64]u8 = undefined;
        const height: f32 = 1.5 + @as(f32, @floatFromInt(index));
        const replacement = try std.fmt.bufPrint(&replacement_buffer, "\"position\": [0, {d}, 0]", .{height});
        const moved = try std.mem.replaceOwned(u8, allocator, original, needle, replacement);
        defer allocator.free(moved);
        const reloads_before = session.reloads;

        // Let the watcher's thread fall into its steady interval first, and
        // land each save at a different point of it (7 ms apart across the
        // 50 ms interval), as a person's saves do.
        try std.Io.sleep(io, .fromMilliseconds(70 + 7 * @as(i64, @intCast(index))), .awake);
        const started: std.Io.Timestamp = .now(io, .awake);
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = scene_file, .data = moved });
        var landed = false;
        while (!landed) {
            // The editor pumps once a frame; this pumps every half millisecond,
            // so the number is the watcher's and the reload's, not the pump's.
            _ = session.pump();
            if (session.reloads > reloads_before) {
                const cube = findEntity(session, "Cube") orelse return error.CubeMissing;
                const position = session.world.getComponent(cube, Transform).?.position;
                landed = position[1] == height;
            }
            const elapsed_ns = started.durationTo(.now(io, .awake)).toNanoseconds();
            if (elapsed_ns > ceiling_s * std.time.ns_per_s) {
                std.debug.print("hot reload: save {d} not in the world after {d} s{s}{s}\n", .{ index + 1, ceiling_s, if (verdict.trusted) "" else ", the ceiling where the clock is busy: ", verdict.reason });
                return error.ReloadTookTooLong;
            }
            if (!landed) try std.Io.sleep(io, .fromMicroseconds(500), .awake);
        }
        latency.* = @as(f64, @floatFromInt(started.durationTo(.now(io, .awake)).toNanoseconds())) / std.time.ns_per_ms;
        // One reload per save, never two (the watcher's debounce).
        try std.testing.expectEqual(reloads_before + 1, session.reloads);
    }
    try std.testing.expectEqual(@as(u32, 0), session.reload_failures);

    var sorted = latencies;
    std.mem.sort(f64, &sorted, {}, std.sort.asc(f64));
    const median = sorted[samples / 2];
    std.debug.print("hot reload: min {d:.1} / median {d:.1} / max {d:.1} ms over {d} saves (target {d:.0} ms{s}{s})\n", .{
        sorted[0],
        median,
        sorted[samples - 1],
        samples,
        target_ms,
        if (verdict.trusted) "" else ", not asserted: ",
        verdict.reason,
    });
    if (verdict.trusted) try std.testing.expect(median < target_ms);
}

fn findEntity(session: *Session, name: []const u8) ?@import("../ecs/world.zig").Entity {
    var iterator = session.world.entityIterator();
    while (iterator.next()) |entity| {
        const found = session.world.getName(entity) orelse continue;
        if (std.mem.eql(u8, found, name)) return entity;
    }
    return null;
}
