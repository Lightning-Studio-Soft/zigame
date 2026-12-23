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
const EventLog = @import("events.zig").EventLog;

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

test "what a frame said is in the trace file as the frame ends, so a run that is stopped or crashes keeps it" {
    var place = try Place.init();
    defer place.deinit();
    const wanted = try std.fs.path.join(allocator, &.{ place.elsewhere, "trace.jsonl" });
    defer allocator.free(wanted);
    const trace = try output_file.TraceFile.open(allocator, io, place.project, wanted);
    defer trace.close(allocator);
    var log = try EventLog.init(allocator, 8);
    defer log.deinit(allocator);
    log.sink = trace.sink();
    log.record(.script_event, null, "Boss", "{\"event\":\"fell\"}");
    log.nextFrame();

    // Not closed: a run that is killed never comes to that.
    const text = try readAll(wanted);
    defer allocator.free(text);
    try std.testing.expect(std.mem.indexOf(u8, text, "\"fell\"") != null);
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

/// A run with a clock: its row as it started and, after two other rows, as it ended.
const clock_trace =
    \\{"frame":3,"seq":4,"kind":"script_event","entity":7,"name":"Boss","detail":{"event":"roar"}}
    \\{"frame":8,"seq":5,"kind":"variable_changed","entity":3,"name":"Game","detail":{"name":"clock","value":8}}
    \\{"frame":9,"seq":6,"kind":"variable_changed","entity":3,"name":"Game","detail":{"name":"score","value":10}}
    \\not a row
    \\{"frame":40,"seq":7,"kind":"spawn","entity":9,"name":"Bat","detail":{}}
    \\{"frame":8,"seq":5,"kind":"variable_changed","entity":3,"name":"Game","detail":{"name":"clock","value":300,"changes":293,"until":300}}
    \\
;

test "a variable that went on changing is read back as one row, as it ended, in its own place" {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const all = try output_file.traceRows(arena, clock_trace, .{});
    try std.testing.expectEqual(@as(usize, 4), all.len);
    try std.testing.expect(std.mem.indexOf(u8, all[1], "\"changes\":293") != null);
    try std.testing.expect(std.mem.indexOf(u8, all[2], "\"score\"") != null);

    // It was still changing on frame 300, long after its row began.
    const late = try output_file.traceRows(arena, clock_trace, .{ .since = 100 });
    try std.testing.expectEqual(@as(usize, 1), late.len);
    try std.testing.expect(std.mem.indexOf(u8, late[0], "\"until\":300") != null);

    try std.testing.expectEqual(@as(usize, 2), (try output_file.traceRows(arena, clock_trace, .{ .kind = "variable_changed" })).len);
    try std.testing.expectEqual(@as(usize, 1), (try output_file.traceRows(arena, clock_trace, .{ .entity = 9 })).len);
}

test "a row of a trace nested without end is no row: what prints one writes its detail out again" {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const levels = 5_000;
    const deep = try arena.alloc(u8, 2 * levels);
    @memset(deep[0..levels], '[');
    @memset(deep[levels..], ']');
    const text = try std.fmt.allocPrint(arena, "{{\"frame\":1,\"seq\":1,\"kind\":\"spawn\",\"detail\":{{\"at\":{s}}}}}\n{s}", .{ deep, clock_trace });
    try std.testing.expectEqual((try output_file.traceRows(arena, clock_trace, .{})).len, (try output_file.traceRows(arena, text, .{})).len);
}
