//! **The timeline through the ops**: `bench` with `chrome_trace` (the CLI's
//! `zigame bench --chrome-trace` and the MCP tool's parameter), and a live
//! session with a ring attached — which is what `zigame run --chrome-trace`
//! does (docs/TESTING.md → "A timeline: the Chrome trace").
//!
//! Every trace here is read back by `chrome_trace.check`, which holds it to
//! the format's promises: each system of a frame inside that frame, no two
//! overlapping, frames one after another. It is also what caught the UI's
//! slice being counted into physics: the UI ran on a stopwatch of its own
//! while the one physics is lapped from was already running, so physics's
//! span started before the UI's and swallowed it.
const std = @import("std");
const api = @import("api.zig");
const ops_mod = @import("ops.zig");
const harness = @import("../harness/harness.zig");

const Session = ops_mod.Session;
const Project = ops_mod.Project;
const chrome_trace = harness.chrome_trace;
const bench = harness.bench;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;
const allocator = std.testing.allocator;

/// Every system the tick laps. `render` is not one: the renderer runs outside
/// the tick, and a headless bench renders nothing.
const tick_systems = [_]harness.bench.System{ .ui, .physics, .behaviours, .scripts, .crowd, .animation, .particles, .audio };

/// A project in a temp directory, opened with its default scene loaded.
const Fixture = struct {
    tmp: std.testing.TmpDir,
    /// The temp directory itself: somewhere OUTSIDE the project.
    outside: []u8,
    root: []u8,
    session: *Session,

    fn init(template: []const u8) !Fixture {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(std.testing.io, &buffer);
        const outside = try allocator.dupe(u8, buffer[0..length]);
        errdefer allocator.free(outside);
        const root = try std.fs.path.join(allocator, &.{ outside, "proj" });
        errdefer allocator.free(root);
        var project = try Project.createWithOptions(allocator, root, template, "proj", .{ .git = false });
        project.deinit();
        const session = try Session.open(allocator, std.testing.io, root);
        errdefer session.deinit();
        try session.loadDefaultScene();
        return .{ .tmp = tmp, .outside = outside, .root = root, .session = session };
    }

    fn deinit(self: *Fixture) void {
        self.session.deinit();
        allocator.free(self.root);
        allocator.free(self.outside);
        self.tmp.cleanup();
    }

    fn read(self: *Fixture, relative: []const u8) ![]u8 {
        const path = try std.fs.path.join(allocator, &.{ self.root, relative });
        defer allocator.free(path);
        return std.Io.Dir.cwd().readFileAlloc(std.testing.io, path, allocator, .limited(16 * 1024 * 1024));
    }

    fn bench(self: *Fixture, frames: u32, trace: []const u8) !api.BenchResult {
        return self.session.ops().bench(allocator, .{ .frames = frames, .chrome_trace = trace });
    }
};

test "bench with chrome_trace writes every frame and every system the tick ran" {
    var fixture = try Fixture.init("top_down_2d");
    defer fixture.deinit();

    const result = try fixture.bench(60, "perf/bench.json");
    defer Session.freeBenchResult(allocator, result);
    try expectEqualStrings("perf/bench.json", result.chrome_trace);

    const text = try fixture.read("perf/bench.json");
    defer allocator.free(text);
    const summary = try chrome_trace.check(allocator, text);
    try expectEqual(@as(usize, 60), summary.frames);
    try expectEqual(@as(u64, 0), summary.dropped);
    for (tick_systems) |system| {
        errdefer std.debug.print("{s} appeared {d} times\n", .{ system.name(), summary.systemCount(system) });
        try expectEqual(@as(usize, 60), summary.systemCount(system));
    }
    try expectEqual(@as(usize, 0), summary.systemCount(.render));

    // The frames are the Session's own numbers, 0 to 59, and the process is
    // named after the project, so a viewer's title says what was measured.
    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, text, .{});
    defer parsed.deinit();
    var next_frame: i64 = 0;
    for (parsed.value.object.get("traceEvents").?.array.items) |event| {
        const fields = event.object;
        if (std.mem.eql(u8, fields.get("name").?.string, "process_name")) {
            try expectEqualStrings("proj", fields.get("args").?.object.get("name").?.string);
        }
        const category = fields.get("cat") orelse continue;
        if (!std.mem.eql(u8, category.string, "frame")) continue;
        try expectEqual(next_frame, fields.get("args").?.object.get("frame").?.integer);
        next_frame += 1;
        // Sane numbers: a frame of a headless 2D game takes more than nothing
        // and less than a second.
        const duration = fields.get("dur").?;
        const microseconds: f64 = if (duration == .float) duration.float else @floatFromInt(duration.integer);
        try expect(microseconds > 0 and microseconds < 1_000_000);
    }
    // The ring was the bench's: nothing is left attached to the session.
    try expect(fixture.session.timings.spans == null);
}

test "two benches of one project write the same shape, and a bench without one writes none" {
    var fixture = try Fixture.init("sandbox3d");
    defer fixture.deinit();

    const first = try fixture.bench(30, "perf/first.json");
    defer Session.freeBenchResult(allocator, first);
    const second = try fixture.bench(30, "perf/second.json");
    defer Session.freeBenchResult(allocator, second);
    const first_text = try fixture.read("perf/first.json");
    defer allocator.free(first_text);
    const second_text = try fixture.read("perf/second.json");
    defer allocator.free(second_text);
    // The clock differs run to run; the structure — every frame, every
    // system, in the same order with the same numbers — does not.
    try expect(!std.mem.eql(u8, first_text, second_text));
    try expectEqual((try chrome_trace.check(allocator, first_text)).shape, (try chrome_trace.check(allocator, second_text)).shape);

    const plain = try fixture.session.ops().bench(allocator, .{ .frames = 30 });
    defer Session.freeBenchResult(allocator, plain);
    try expectEqualStrings("", plain.chrome_trace);
    try expect(fixture.session.timings.spans == null);
}

/// One bench of `frames` in a FRESH session of `template`: allocation counts
/// agree to the last digit between fresh sessions (docs/TESTING.md → "Counts
/// gate; the clock informs"), and not between two benches of one session —
/// the platformer read 397.25, then 395.775, then 395.725 per frame, as its
/// Lua heap settled.
fn freshAllocationsPerFrame(template: []const u8, frames: u32, trace: []const u8) !f64 {
    var fixture = try Fixture.init(template);
    defer fixture.deinit();
    const result = try fixture.bench(frames, trace);
    defer Session.freeBenchResult(allocator, result);
    return result.allocations_per_frame;
}

test "taking a timeline does not move the allocation count" {
    // The counter is the number `bench --compare` gates on; a trace that
    // allocated per frame would fail every comparison it is used to
    // investigate. The ring is allocated before the first frame.
    const without = try freshAllocationsPerFrame("platformer", 40, "");
    const without_again = try freshAllocationsPerFrame("platformer", 40, "");
    const with = try freshAllocationsPerFrame("platformer", 40, "perf/alloc.json");
    // Fresh sessions in one process agree within the gate's own margin, not to
    // the last digit: a remap that moves counts and one that grows in place
    // does not, and which it is depends on what the process allocated before.
    // On the Mac two plain runs counted 429.525 and 429.575 (two blocks in 40
    // frames), and at another build the trace's run was the one two fewer.
    // The control first, then the trace held to the same margin either way:
    // a trace that allocated every frame would add a whole one a frame.
    try expect(@abs(without_again - without) <= bench.allocation_margin);
    try expect(@abs(with - without) <= bench.allocation_margin);
    try expect(with > 0);
    // And where the engine's own systems allocate nothing, they still do.
    try expectEqual(@as(f64, 0), try freshAllocationsPerFrame("empty", 40, "perf/alloc.json"));
}

test "a chrome_trace path is absolute or the project's, never out of it" {
    var fixture = try Fixture.init("empty");
    defer fixture.deinit();

    const absolute = try std.fs.path.join(allocator, &.{ fixture.outside, "timelines", "empty.json" });
    defer allocator.free(absolute);
    // Anywhere on the disk is the command line's alone (`--chrome-trace`); the
    // MCP tool runs without a prompt and stays in the project.
    try std.testing.expectError(error.IoFailed, fixture.bench(5, absolute));
    const result = try fixture.session.ops().bench(allocator, .{ .frames = 5, .chrome_trace = absolute, .allow_outside_project = true });
    defer Session.freeBenchResult(allocator, result);
    const text = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, absolute, allocator, .limited(1024 * 1024));
    defer allocator.free(text);
    try expectEqual(@as(usize, 5), (try chrome_trace.check(allocator, text)).frames);

    try std.testing.expectError(error.InvalidField, fixture.bench(5, "../escape.json"));
    try expect(fixture.session.timings.spans == null);
}

test "an absolute chrome_trace that starts with the project and climbs out of it is outside it" {
    // `<root>/../escape.json` begins with the root's own bytes; a prefix test
    // alone let the tool write a trace next to the project (found 2026-09-27
    // beside the perf baseline's path rule, which is `Project.resolve`'s).
    var fixture = try Fixture.init("empty");
    defer fixture.deinit();
    const climbing = try std.fs.path.join(allocator, &.{ fixture.root, "..", "escape.json" });
    defer allocator.free(climbing);
    try std.testing.expectError(error.IoFailed, fixture.bench(5, climbing));
    const escaped = try std.fs.path.join(allocator, &.{ fixture.outside, "escape.json" });
    defer allocator.free(escaped);
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(std.testing.io, escaped, .{}));
}

test "a live session's timeline runs on across Stop, the way `zigame run` keeps one" {
    var fixture = try Fixture.init("top_down_2d");
    defer fixture.deinit();
    var ring = try harness.FrameSpans.init(allocator, 64);
    defer ring.deinit(allocator);
    fixture.session.timings.spans = &ring;
    defer fixture.session.timings.spans = null;

    const ops = fixture.session.ops();
    try ops.setPlayState(.playing);
    try ops.step(5);
    // Stop resets the harness — the frame counter and the timings — and the
    // timeline carries on: a scene load in the middle of a run is one trace.
    try ops.setPlayState(.stopped);
    try ops.setPlayState(.playing);
    try ops.step(4);

    try expectEqual(@as(usize, 9), ring.count);
    try expectEqual(@as(u64, 4), ring.get(4).number);
    try expectEqual(@as(u64, 0), ring.get(5).number);
    try expect(ring.get(5).start_ns >= ring.get(4).start_ns + ring.get(4).duration_ns);

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try chrome_trace.write(&out.writer, &ring, .{ .process_name = "proj" });
    const summary = try chrome_trace.check(allocator, out.written());
    try expectEqual(@as(usize, 9), summary.frames);
    for (tick_systems) |system| try expectEqual(@as(usize, 9), summary.systemCount(system));
}

test "a bench never writes its frames onto a timeline the host attached" {
    var fixture = try Fixture.init("sandbox3d");
    defer fixture.deinit();
    var ring = try harness.FrameSpans.init(allocator, 16);
    defer ring.deinit(allocator);
    fixture.session.timings.spans = &ring;
    defer fixture.session.timings.spans = null;

    const plain = try fixture.bench(20, "");
    defer Session.freeBenchResult(allocator, plain);
    const traced = try fixture.bench(20, "perf/own.json");
    defer Session.freeBenchResult(allocator, traced);
    // The host's ring saw none of the forty frames, and is still attached.
    try expectEqual(@as(usize, 0), ring.count);
    try expect(fixture.session.timings.spans == &ring);
    const text = try fixture.read("perf/own.json");
    defer allocator.free(text);
    try expectEqual(@as(usize, 20), (try chrome_trace.check(allocator, text)).frames);
}
