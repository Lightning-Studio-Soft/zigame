//! Every queue submit in src/ goes through `submit.submitEncoder` (or
//! `submitEncoderChecked`), the one path that drops a command buffer after a
//! GPU error or a lost device: wgpu-native's `wgpuQueueSubmit` is fatal for an
//! invalid buffer and for any submit to a lost device (docs/RENDERING.md →
//! "GPU errors"). One direct submit was enough to end a whole test binary on a
//! Windows CI runner under WARP, so this fails on any other.
//!
//! `src/web/` is left out: there the `wgpu` calls are the browser's WebGPU,
//! where a submit of an invalid buffer or to a lost device is an error the
//! page reports, never an abort.
const std = @import("std");
const folder_walk = @import("../util/folder_walk.zig");

const allocator = std.testing.allocator;

/// The first line of `source` that calls `wgpuQueueSubmit` (or
/// `wgpuQueueSubmitForIndex`) outside a comment, counted from 1, or null.
fn directSubmit(source: []const u8) ?usize {
    var lines = std.mem.splitScalar(u8, source, '\n');
    var number: usize = 0;
    while (lines.next()) |line| {
        number += 1;
        const code = if (std.mem.indexOf(u8, line, "//")) |comment| line[0..comment] else line;
        if (std.mem.indexOf(u8, code, "wgpuQueueSubmit") != null) return number;
    }
    return null;
}

/// Whether `path` (relative to src/, either separator) is `want`.
fn isPath(path: []const u8, comptime want: []const u8) bool {
    if (std.mem.eql(u8, path, want)) return true;
    var windows: [want.len]u8 = want[0..want.len].*;
    std.mem.replaceScalar(u8, &windows, '/', '\\');
    return std.mem.eql(u8, path, &windows);
}

test "the submit scan tells a call from a comment" {
    try std.testing.expectEqual(@as(?usize, 2), directSubmit("const a = 1;\n    wgpu.wgpuQueueSubmit(queue, 1, &command);\n"));
    try std.testing.expectEqual(@as(?usize, 1), directSubmit("_ = wgpu.wgpuQueueSubmitForIndex(queue, 1, &command);"));
    try std.testing.expectEqual(@as(?usize, null), directSubmit("/// `wgpuQueueSubmit` of an invalid one is fatal\n// wgpuQueueSubmit\n"));
    try std.testing.expectEqual(@as(?usize, null), directSubmit("submit.submitEncoder(queue, encoder, \"frame\"); // not wgpuQueueSubmit\n"));
}

test "every queue submit in src/ goes through submit.submitEncoder" {
    // A test binary runs at the build root.
    var dir = std.Io.Dir.cwd().openDir(std.testing.io, "src", .{ .iterate = true }) catch |err| {
        std.debug.print("cannot read src/ from the working directory: {s}\n", .{@errorName(err)});
        return err;
    };
    defer dir.close(std.testing.io);
    var walker = try dir.walk(allocator);
    defer folder_walk.end(&walker, std.testing.io);
    var scanned: usize = 0;
    var offenders: usize = 0;
    while (try walker.next(std.testing.io)) |entry| {
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.basename, ".zig")) continue;
        if (std.mem.startsWith(u8, entry.path, "web/") or std.mem.startsWith(u8, entry.path, "web\\")) continue;
        if (isPath(entry.path, "gpu/submit.zig") or isPath(entry.path, "gpu/submit_scan_tests.zig")) continue;
        const source = try entry.dir.readFileAlloc(std.testing.io, entry.basename, allocator, .limited(4 * 1024 * 1024));
        defer allocator.free(source);
        scanned += 1;
        const line = directSubmit(source) orelse continue;
        offenders += 1;
        std.debug.print("src/{s}:{d}: calls wgpuQueueSubmit; use gpu/submit.zig's submitEncoder\n", .{ entry.path, line });
    }
    // A green run that read nothing is not a green run.
    try std.testing.expect(scanned > 100);
    try std.testing.expectEqual(@as(usize, 0), offenders);
}
