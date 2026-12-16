//! Where `zigame run --trace/--record/--chrome-trace` and `zigame bench
//! --chrome-trace` write (docs/TESTING.md → "Where output files go").
//!
//! Found on a live drive (2026-09-24): `zigame run <project> --trace
//! C:\...\trace.jsonl` ended with `note: no event trace (BadPathName)` and
//! wrote nothing anywhere — the trace file JOINED the project root in front of
//! an absolute path. `zigame screenshot --out` has always taken an absolute
//! path as it is; every output file of a run now follows that one rule.
const std = @import("std");
const output_file = @import("output_file.zig");

const allocator = std.testing.allocator;
const io = std.testing.io;

/// A project root and a directory OUTSIDE it, both real, in one temp dir.
const Place = struct {
    tmp: std.testing.TmpDir,
    project: []u8,
    elsewhere: []u8,

    fn init() !Place {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(io, &buffer);
        const project = try std.fs.path.join(allocator, &.{ buffer[0..length], "proj" });
        errdefer allocator.free(project);
        const elsewhere = try std.fs.path.join(allocator, &.{ buffer[0..length], "scratch", "live" });
        errdefer allocator.free(elsewhere);
        try std.Io.Dir.cwd().createDirPath(io, project);
        return .{ .tmp = tmp, .project = project, .elsewhere = elsewhere };
    }

    fn deinit(self: *Place) void {
        allocator.free(self.project);
        allocator.free(self.elsewhere);
        self.tmp.cleanup();
    }
};

fn readAll(path: []const u8) ![]u8 {
    return std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(1024 * 1024));
}

test "an absolute --trace path outside the project is written exactly there" {
    var place = try Place.init();
    defer place.deinit();
    const wanted = try std.fs.path.join(allocator, &.{ place.elsewhere, "trace.jsonl" });
    defer allocator.free(wanted);
    try std.testing.expect(std.fs.path.isAbsolute(wanted));

    // Before the fix: `error.BadPathName` on Windows (the root joined in front
    // of `C:\...`), a file under the project on POSIX — nowhere the person asked.
    const trace = try output_file.TraceFile.open(allocator, io, place.project, wanted);
    const sink = trace.sink();
    sink.write(sink.ctx, "{\"frame\":0,\"kind\":\"play_state\"}\n");
    trace.close(allocator);

    const text = try readAll(wanted);
    defer allocator.free(text);
    try std.testing.expectEqualStrings("{\"frame\":0,\"kind\":\"play_state\"}\n", text);
}

test "a relative output path is the project's, wherever the command ran from" {
    var place = try Place.init();
    defer place.deinit();
    const trace = try output_file.TraceFile.open(allocator, io, place.project, "out/trace.jsonl");
    const sink = trace.sink();
    sink.write(sink.ctx, "{}\n");
    trace.close(allocator);

    const expected = try std.fs.path.join(allocator, &.{ place.project, "out", "trace.jsonl" });
    defer allocator.free(expected);
    const text = try readAll(expected);
    defer allocator.free(text);
    try std.testing.expectEqualStrings("{}\n", text);
}

test "the output path rule is the screenshot's: absolute as given, relative under the project, no climbing out" {
    var place = try Place.init();
    defer place.deinit();

    const absolute = try std.fs.path.join(allocator, &.{ place.elsewhere, "timeline.json" });
    defer allocator.free(absolute);
    const kept = try output_file.resolvePath(allocator, place.project, absolute);
    defer allocator.free(kept);
    try std.testing.expectEqualStrings(absolute, kept);

    const relative = try output_file.resolvePath(allocator, place.project, "replays/bug.replay");
    defer allocator.free(relative);
    const expected = try std.fs.path.join(allocator, &.{ place.project, "replays", "bug.replay" });
    defer allocator.free(expected);
    try std.testing.expectEqualStrings(expected, relative);

    // `.` segments are nothing; `..` would put a relative path outside the
    // project, which is what an absolute path is for.
    const dotted = try output_file.resolvePath(allocator, place.project, "./replays/./bug.replay");
    defer allocator.free(dotted);
    try std.testing.expectEqualStrings(expected, dotted);
    try std.testing.expectError(error.PathEscapesProject, output_file.resolvePath(allocator, place.project, "../outside.jsonl"));
    try std.testing.expectError(error.PathEscapesProject, output_file.resolvePath(allocator, place.project, "logs/../../outside.jsonl"));
}
