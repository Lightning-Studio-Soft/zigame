//! **The perf baseline that outlives the job, through the `bench` op**
//! (docs/TESTING.md): a baseline file anywhere the
//! request names, a header that says which machine, build and scenario
//! recorded it, a compare that refuses or only half-answers when those
//! differ — and the gate's fail-first: a system slowed on purpose
//! (`Session.test_slowdown`) fails the compare, and the same compare without
//! it passes.
//!
//! Every timing here is read from a virtual clock that moves a fixed step on
//! every read, so a frame costs the same number of nanoseconds on any machine
//! and the verdicts below are exact; the slowdown busy-waits on that clock.
const std = @import("std");
const api = @import("api.zig");
const ops_mod = @import("ops.zig");
const bench_ops = @import("bench_ops.zig");
const harness = @import("../harness/harness.zig");

const Session = ops_mod.Session;
const Project = ops_mod.Project;
const bench = harness.bench;
const machine = harness.machine;
const scale_scene = harness.scale_scene;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;
const allocator = std.testing.allocator;

/// A clock that moves `step_ns` every time it is read: a frame's cost is how
/// many times the tick looked at the clock, which is the same everywhere.
const TickingClock = struct {
    now_ns: i96 = 0,
    step_ns: i96 = 10 * std.time.ns_per_us,

    fn read(ctx: *anyopaque) i96 {
        const self: *TickingClock = @ptrCast(@alignCast(ctx));
        self.now_ns += self.step_ns;
        return self.now_ns;
    }
};

/// A small scale-scene project (a grid of cubes and a few scripted spheres,
/// whose Lua allocates every frame), opened with nothing loaded — the way
/// `zigame bench` opens one — on a ticking clock.
const Fixture = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    session: *Session,
    clock: *TickingClock,

    fn init() !Fixture {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(std.testing.io, &buffer);
        const root = try std.fs.path.join(allocator, &.{ buffer[0..length], "proj" });
        errdefer allocator.free(root);
        var project = try Project.createWithOptions(allocator, root, "empty", "proj", .{ .git = false });
        project.deinit();
        _ = try scale_scene.writeProject(std.testing.io, allocator, root, .{ .static = 20, .scripted = 3 });
        const session = try Session.open(allocator, std.testing.io, root);
        errdefer session.deinit();
        const clock = try allocator.create(TickingClock);
        clock.* = .{};
        session.setPerfClock(.{ .virtual = .{ .ctx = clock, .read = TickingClock.read } });
        return .{ .tmp = tmp, .root = root, .session = session, .clock = clock };
    }

    fn deinit(self: *Fixture) void {
        self.session.setPerfClock(null);
        self.session.deinit();
        allocator.destroy(self.clock);
        allocator.free(self.root);
        self.tmp.cleanup();
    }

    fn run(self: *Fixture, request: api.BenchRequest) !api.BenchResult {
        return self.session.ops().bench(allocator, request);
    }

    fn path(self: *Fixture, relative: []const u8) ![]u8 {
        return std.fs.path.join(allocator, &.{ self.root, relative });
    }

    fn readBaseline(self: *Fixture, relative: []const u8) !bench.Baseline {
        const absolute = try self.path(relative);
        defer allocator.free(absolute);
        const text = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, absolute, allocator, .limited(1 << 20));
        defer allocator.free(text);
        return bench.parseBaseline(allocator, text);
    }

    fn writeBaseline(self: *Fixture, relative: []const u8, baseline: bench.Baseline) !void {
        const absolute = try self.path(relative);
        defer allocator.free(absolute);
        const text = try bench.encodeBaseline(allocator, baseline);
        defer allocator.free(text);
        try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = absolute, .data = text });
    }
};

const file = "tests/perf/tiny.json";

fn record(fixture: *Fixture, frames: u32, runs: u32) !void {
    const result = try fixture.run(.{ .scene = scale_scene.scene_path, .frames = frames, .runs = runs, .write_baseline = true, .baseline = file, .reason = "first recording" });
    Session.freeBenchResult(allocator, result);
}

test "an injected slowdown fails the compare against this machine's baseline; the same compare without it passes" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try record(&fixture, 30, 1);

    // Without the slowdown: compared, and nothing regressed.
    const clean = try fixture.run(.{ .compare = true, .baseline = file });
    defer Session.freeBenchResult(allocator, clean);
    try expectEqual(@as(?api.BaselineVerdict, .compared), clean.verdict);
    try expect(!clean.regressed);
    try expectEqualStrings("", clean.baseline_note);

    // Physics waits 2 ms a frame: the frame is many times the baseline's.
    fixture.session.test_slowdown = .{ .system = .physics, .ns = 2 * std.time.ns_per_ms };
    defer fixture.session.test_slowdown = null;
    const slowed = try fixture.run(.{ .compare = true, .baseline = file });
    defer Session.freeBenchResult(allocator, slowed);
    try expectEqual(@as(?api.BaselineVerdict, .compared), slowed.verdict);
    try expect(slowed.regressed);
    try expect(slowed.regression_ratio > 1);
    for (slowed.systems) |system| {
        if (std.mem.eql(u8, system.name, "physics")) try expect(system.ms_per_frame >= 2.0);
    }
}

test "the compare names the system that slowed, and a change inside the 20 per cent is not one" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    // The physics this scene "costs": half a millisecond a frame.
    fixture.session.test_slowdown = .{ .system = .physics, .ns = 500 * std.time.ns_per_us };
    defer fixture.session.test_slowdown = null;
    try record(&fixture, 20, 1);

    fixture.session.test_slowdown = .{ .system = .physics, .ns = 800 * std.time.ns_per_us };
    const slower = try fixture.run(.{ .compare = true, .baseline = file });
    defer Session.freeBenchResult(allocator, slower);
    try expect(slower.regressed);
    try expectEqualStrings("physics", slower.regressed_system);
    try std.testing.expectApproxEqAbs(@as(f64, 0.6), slower.regression_ratio, 0.05);

    fixture.session.test_slowdown = .{ .system = .physics, .ns = 550 * std.time.ns_per_us };
    const noise = try fixture.run(.{ .compare = true, .baseline = file });
    defer Session.freeBenchResult(allocator, noise);
    try expect(!noise.regressed);
}

test "a baseline file carries the machine, the build, the scenario and the reason" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    fixture.session.setHostGpu("Test GPU 9000", "Vulkan: test driver 1.2.3");
    try record(&fixture, 12, 2);

    const baseline = try fixture.readBaseline(file);
    const header = baseline.header orelse return error.NoHeader;
    const here = machine.detect();
    try expectEqualStrings(here.cpu.slice(), header.machine.cpu.slice());
    try expectEqualStrings(here.os.slice(), header.machine.os.slice());
    try expectEqualStrings(here.build.slice(), header.machine.build.slice());
    try expectEqualStrings(here.engine.slice(), header.machine.engine.slice());
    try expectEqual(here.cores, header.machine.cores);
    try expectEqualStrings("Test GPU 9000", header.machine.gpu.slice());
    try expectEqualStrings("Vulkan: test driver 1.2.3", header.machine.driver.slice());
    try expectEqualStrings(scale_scene.scene_path, header.scenario.scene.slice());
    try expectEqual(@as(u32, 12), header.scenario.frames);
    try expectEqual(@as(u32, 2), header.scenario.runs);
    try expect(!header.scenario.rendered());
    try expectEqualStrings("first recording", header.reason.slice());
    try expectEqual(@as(usize, 20), header.recorded.slice().len); // 2026-09-26T14:03:11Z
    try expectEqual(@as(u32, 25), baseline.entities);
    try expect(baseline.allocations_per_frame > 0);
}

test "a compare measures the baseline's own scenario, and refuses a different one" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try record(&fixture, 12, 2);

    // A fresh session with nothing open: the scene, the frames and the runs
    // all come from the file.
    fixture.session.deinit();
    fixture.session = try Session.open(allocator, std.testing.io, fixture.root);
    fixture.session.setPerfClock(.{ .virtual = .{ .ctx = fixture.clock, .read = TickingClock.read } });
    const adopted = try fixture.run(.{ .compare = true, .baseline = file });
    defer Session.freeBenchResult(allocator, adopted);
    try expectEqual(@as(u32, 12), adopted.frames);
    try expectEqual(@as(u32, 2), adopted.runs);
    try expectEqual(@as(u32, 25), adopted.entities);
    try expectEqual(@as(?api.BaselineVerdict, .compared), adopted.verdict);

    // An explicit different frame count is another question.
    const other = try fixture.run(.{ .compare = true, .baseline = file, .frames = 13 });
    defer Session.freeBenchResult(allocator, other);
    try expectEqual(@as(?api.BaselineVerdict, .refused), other.verdict);
    try expect(!other.regressed);
    try expect(std.mem.indexOf(u8, other.baseline_note, "the frame count differs") != null);
}

test "a baseline from another machine gates its counts and never its clock" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    // A millisecond a clock read: frames of tens of milliseconds, past every
    // floor the ratio rule has, so a timing that is compared is judged.
    fixture.clock.step_ns = std.time.ns_per_ms;
    try record(&fixture, 20, 1);

    // The numbers of a machine twice as fast as this one.
    var elsewhere = try fixture.readBaseline(file);
    elsewhere.ms_per_frame /= 2;
    for (&elsewhere.systems) |*value| value.* /= 2;

    // Control: said to come from THIS machine, they are a regression — the
    // compare below is not passing because the numbers are too small to judge.
    try fixture.writeBaseline(file, elsewhere);
    const here = try fixture.run(.{ .compare = true, .baseline = file });
    defer Session.freeBenchResult(allocator, here);
    try expectEqual(@as(?api.BaselineVerdict, .compared), here.verdict);
    try expect(here.regressed);

    // The same numbers from another CPU are information, never a verdict.
    // (Before the header, this compare failed the build on the other
    // machine's clock: `regressed = true`, every system "100 % slower".)
    elsewhere.header.?.machine.cpu.set("Some Other CPU @ 1.0GHz");
    try fixture.writeBaseline(file, elsewhere);
    const timed = try fixture.run(.{ .compare = true, .baseline = file });
    defer Session.freeBenchResult(allocator, timed);
    try expectEqual(@as(?api.BaselineVerdict, .counts_only), timed.verdict);
    try expect(!timed.regressed);
    try expect(std.mem.indexOf(u8, timed.baseline_note, "Some Other CPU @ 1.0GHz") != null);
    try expect(std.mem.indexOf(u8, timed.baseline_note, "another machine") != null);

    // A count is the simulation's, the same on every machine: it still gates.
    elsewhere.allocations_per_frame = 0;
    try fixture.writeBaseline(file, elsewhere);
    const counted = try fixture.run(.{ .compare = true, .baseline = file });
    defer Session.freeBenchResult(allocator, counted);
    try expect(counted.regressed);
    try expectEqualStrings("allocations", counted.regressed_counter);
    try expectEqual(@as(?f64, 0), counted.baseline_allocations_per_frame);
}

test "a baseline from another build mode is refused and compares nothing" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try record(&fixture, 10, 1);
    var other_build = try fixture.readBaseline(file);
    const here = machine.detect();
    other_build.header.?.machine.build.set(if (std.mem.eql(u8, here.build.slice(), "Debug")) "ReleaseFast" else "Debug");
    other_build.allocations_per_frame = 0; // a count that would fail, were anything compared
    try fixture.writeBaseline(file, other_build);

    const result = try fixture.run(.{ .compare = true, .baseline = file });
    defer Session.freeBenchResult(allocator, result);
    try expectEqual(@as(?api.BaselineVerdict, .refused), result.verdict);
    try expect(!result.regressed);
    try expectEqualStrings("", result.regressed_counter);
    try expect(std.mem.indexOf(u8, result.baseline_note, "-Doptimize=") != null);
}

test "a baseline written before headers compares as it always did, and says so" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try record(&fixture, 10, 1);
    var legacy = try fixture.readBaseline(file);
    legacy.header = null;
    try fixture.writeBaseline(file, legacy);

    const result = try fixture.run(.{ .compare = true, .baseline = file, .frames = 10 });
    defer Session.freeBenchResult(allocator, result);
    try expectEqual(@as(?api.BaselineVerdict, .compared), result.verdict);
    try expect(!result.regressed);
    try expect(std.mem.indexOf(u8, result.baseline_note, "records no machine") != null);
}

test "the default bench/baseline.json still works, and now carries a header" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const written = try fixture.run(.{ .scene = scale_scene.scene_path, .frames = 10, .write_baseline = true });
    Session.freeBenchResult(allocator, written);
    const baseline = try fixture.readBaseline(bench.baseline_path);
    try expect(baseline.header != null);
    const compared = try fixture.run(.{ .compare = true });
    defer Session.freeBenchResult(allocator, compared);
    try expectEqual(@as(?api.BaselineVerdict, .compared), compared.verdict);
    try expect(!compared.regressed);
}

test "the tool's baseline stays a .json under the project and never replaces another file" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const outside = try fixture.path("../elsewhere.json");
    defer allocator.free(outside);
    const refused = [_]api.BenchRequest{
        .{ .frames = 2, .write_baseline = true, .baseline = "../escape.json" },
        .{ .frames = 2, .write_baseline = true, .baseline = "notes.txt" },
        .{ .frames = 2, .write_baseline = true, .baseline = outside },
        // project.json is JSON and not a baseline: never overwritten.
        .{ .frames = 2, .write_baseline = true, .baseline = "project.json" },
    };
    const manifest_path = try fixture.path("project.json");
    defer allocator.free(manifest_path);
    const manifest_before = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, manifest_path, allocator, .limited(1 << 20));
    defer allocator.free(manifest_before);
    for (refused) |request| {
        try std.testing.expectError(error.InvalidField, fixture.run(request));
    }
    const manifest_after = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, manifest_path, allocator, .limited(1 << 20));
    defer allocator.free(manifest_after);
    try expectEqualStrings(manifest_before, manifest_after);

    // The command line may put it anywhere.
    const anywhere = try fixture.run(.{ .scene = scale_scene.scene_path, .frames = 2, .write_baseline = true, .baseline = outside, .allow_outside_project = true });
    Session.freeBenchResult(allocator, anywhere);
    const text = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, outside, allocator, .limited(1 << 20));
    defer allocator.free(text);
    try expect(std.mem.indexOf(u8, text, "zigame_bench_baseline") != null);
    try std.Io.Dir.cwd().deleteFile(std.testing.io, outside);
}

test "a baseline file cannot make a bench run for ever or render past the GPU's limit" {
    // A baseline sits in a project people clone, and a compare adopts its
    // scenario: an hour of frames on the editor's owner thread, or a render
    // target wgpu-native aborts the process over, are refused before a frame.
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try record(&fixture, 10, 1);
    var hostile = try fixture.readBaseline(file);
    hostile.header.?.scenario.frames = std.math.maxInt(u32);
    try fixture.writeBaseline(file, hostile);
    try std.testing.expectError(error.InvalidField, fixture.run(.{ .compare = true, .baseline = file }));

    hostile.header.?.scenario.frames = 10;
    hostile.header.?.scenario.render_width = 99_999;
    hostile.header.?.scenario.render_height = 1080;
    try fixture.writeBaseline(file, hostile);
    try std.testing.expectError(error.InvalidField, fixture.run(.{ .compare = true, .baseline = file }));

    hostile.header.?.scenario.render_width = 0;
    hostile.header.?.scenario.render_height = 0;
    hostile.header.?.scenario.runs = 1000;
    try fixture.writeBaseline(file, hostile);
    try std.testing.expectError(error.InvalidField, fixture.run(.{ .compare = true, .baseline = file }));
    // A request is held to the same bound.
    try std.testing.expectError(error.InvalidField, fixture.run(.{ .frames = api.max_bench_frames + 1 }));
}

test "runs are bounded and each one is a whole scenario" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try std.testing.expectError(error.InvalidField, fixture.run(.{ .frames = 2, .runs = api.max_bench_runs + 1 }));
    const three = try fixture.run(.{ .scene = scale_scene.scene_path, .frames = 4, .runs = 3 });
    defer Session.freeBenchResult(allocator, three);
    try expectEqual(@as(u32, 3), three.runs);
    try expectEqual(@as(u32, 4), three.frames);
    // The session is stopped afterwards, as after a single run.
    try expectEqual(api.PlayState.stopped, fixture.session.play_state);
}

test "the slowdown switch reads <system>:<milliseconds> and nothing else" {
    const physics = try bench_ops.parseSlowdown("physics:2");
    try expectEqual(bench.System.physics, physics.system);
    try expectEqual(@as(u64, 2 * std.time.ns_per_ms), physics.ns);
    try expectEqual(@as(u64, 500 * std.time.ns_per_us), (try bench_ops.parseSlowdown(" scripts : 0.5 ")).ns);
    for ([_][]const u8{ "physics", "physics:", "warp:1", "render:1", "physics:-1", "physics:0", "physics:nan", "physics:inf", "physics:5000" }) |text| {
        try std.testing.expectError(error.InvalidSlowdown, bench_ops.parseSlowdown(text));
    }
}
