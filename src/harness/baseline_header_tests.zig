//! **The perf baseline that outlives the job** (docs/TESTING.md): a baseline's header — the machine, the build and the scenario
//! that recorded it — and the rule that decides whether a baseline is an
//! answer here at all (`bench.judge`), before the ratio rule reads a number.
const std = @import("std");
const bench = @import("bench.zig");
const machine = bench.machine;

const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;
const allocator = std.testing.allocator;

/// The workstation the engine's baselines are recorded on, spelled out so
/// every test reads the same machine wherever it runs.
fn workstation() machine.Identity {
    var identity = machine.Identity{};
    identity.engine.set("0.1.0");
    identity.build.set("ReleaseFast");
    identity.os.set("Windows 10.0.26200");
    identity.cpu.set("13th Gen Intel(R) Core(TM) i9-13900K");
    identity.cores = 32;
    identity.setGpu("NVIDIA GeForce RTX 4080", "Vulkan: NVIDIA 581.57");
    return identity;
}

fn scenario(scene: []const u8, frames: u32, width: u32, height: u32, runs: u32) bench.Scenario {
    return .{ .scene = .init(scene), .frames = frames, .render_width = width, .render_height = height, .runs = runs };
}

fn recorded(identity: machine.Identity, measured: bench.Scenario) bench.Baseline {
    var baseline = bench.Baseline{ .ms_per_frame = 1.7, .entities = 22, .frames = measured.frames, .allocations_per_frame = 373.3 };
    baseline.systems[@backingInt(bench.System.scripts)] = 1.6;
    baseline.header = .{ .machine = identity, .scenario = measured, .recorded = .init("2026-09-26T14:03:11Z"), .reason = .init("first recording") };
    return baseline;
}

test "a baseline's header round-trips: machine, scenario, when and why" {
    const measured = scenario("scenes/scale.json", 300, 1920, 1080, 3);
    const baseline = recorded(workstation(), measured);
    const text = try bench.encodeBaseline(allocator, baseline);
    defer allocator.free(text);
    // Where the numbers came from is the first thing a person reads.
    try expect(std.mem.indexOf(u8, text, "\"zigame_bench_baseline\": 1").? < std.mem.indexOf(u8, text, "\"ms_per_frame\"").?);

    const parsed = try bench.parseBaseline(allocator, text);
    const header = parsed.header orelse return error.NoHeader;
    try expect(header.machine.differences(&baseline.header.?.machine).count() == 0);
    try expectEqualStrings("13th Gen Intel(R) Core(TM) i9-13900K", header.machine.cpu.slice());
    try expectEqualStrings("NVIDIA GeForce RTX 4080", header.machine.gpu.slice());
    try expectEqual(@as(u32, 32), header.machine.cores);
    try expectEqualStrings("scenes/scale.json", header.scenario.scene.slice());
    try expectEqual(@as(u32, 300), header.scenario.frames);
    try expectEqual(@as(u32, 1920), header.scenario.render_width);
    try expectEqual(@as(u32, 1080), header.scenario.render_height);
    try expectEqual(@as(u32, 3), header.scenario.runs);
    try expectEqualStrings("2026-09-26T14:03:11Z", header.recorded.slice());
    try expectEqualStrings("first recording", header.reason.slice());
    // …and the numbers are where they always were, so an older zigame still
    // reads the file.
    try std.testing.expectApproxEqAbs(@as(f64, 373.3), parsed.allocations_per_frame, 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, 1.6), parsed.system(.scripts), 1e-9);
}

test "a headless scenario writes its render size as null and reads back unrendered" {
    const baseline = recorded(workstation(), scenario("scenes/main.json", 600, 0, 0, 3));
    const text = try bench.encodeBaseline(allocator, baseline);
    defer allocator.free(text);
    try expect(std.mem.indexOf(u8, text, "\"render\": null") != null);
    const parsed = try bench.parseBaseline(allocator, text);
    try expect(!parsed.header.?.scenario.rendered());
}

test "a baseline from a newer format is refused, not half-read" {
    const text =
        \\{"zigame_bench_baseline": 2, "ms_per_frame": 1, "entities": 1, "machine": {}}
    ;
    try std.testing.expectError(error.UnsupportedVersion, bench.parseBaseline(allocator, text));
}

test "no number in a baseline can panic the reader" {
    // A baseline sits in a project people clone. Each of these used to reach
    // `@intFromFloat` of a value outside u32 — a panic, not an error.
    const text =
        \\{"zigame_bench_baseline": 1, "ms_per_frame": -3, "entities": 1e300, "frames": -7,
        \\ "draw_calls": 99999999999999999999999, "allocations_per_frame": 1e999,
        \\ "machine": {"cores": 1e300, "cpu": 42}, "scenario": {"frames": 1e300, "runs": -1, "render": [1e300, -2]},
        \\ "systems": {"physics": "fast"}}
    ;
    const parsed = try bench.parseBaseline(allocator, text);
    try expectEqual(std.math.maxInt(u32), parsed.entities);
    try expectEqual(@as(u32, 0), parsed.frames);
    try expectEqual(std.math.maxInt(u32), parsed.draw_calls);
    try expectEqual(@as(f64, 0), parsed.ms_per_frame);
    try expectEqual(@as(f64, 0), parsed.allocations_per_frame);
    try expectEqual(@as(f64, 0), parsed.system(.physics));
    const header = parsed.header.?;
    try expectEqual(std.math.maxInt(u32), header.machine.cores);
    try expectEqualStrings("", header.machine.cpu.slice());
    try expectEqual(@as(u32, 1), header.scenario.runs);
    try expectEqual(std.math.maxInt(u32), header.scenario.render_width);
    try expectEqual(@as(u32, 0), header.scenario.render_height);
}

test "a header of the wrong shape is malformed rather than guessed at" {
    try std.testing.expectError(error.Malformed, bench.parseBaseline(allocator,
        \\{"zigame_bench_baseline": 1, "machine": "a laptop"}
    ));
    try std.testing.expectError(error.Malformed, bench.parseBaseline(allocator,
        \\{"zigame_bench_baseline": 1, "scenario": {"render": [1920]}}
    ));
}

test "the same machine and scenario is compared, and a new engine version is only noted" {
    const measured = scenario("scenes/main.json", 600, 0, 0, 3);
    const baseline = recorded(workstation(), measured);
    const here = workstation();
    const same = bench.judge(&baseline, &here, &measured);
    try expectEqual(bench.Verdict.compared, same.verdict);
    try expectEqual(@as(usize, 0), same.machine.count() + same.noted.count());

    var released = workstation();
    released.engine.set("0.2.0");
    const after_release = bench.judge(&baseline, &released, &measured);
    try expectEqual(bench.Verdict.compared, after_release.verdict);
    try expect(after_release.noted.contains(.engine));

    var note: std.Io.Writer.Allocating = .init(allocator);
    defer note.deinit();
    try bench.describeJudgement(&note.writer, after_release, &baseline, &released, &measured);
    try expect(std.mem.indexOf(u8, note.written(), "engine: \"0.1.0\" -> \"0.2.0\"") != null);
}

test "another CPU, OS or core count gates the counts only and names what changed" {
    const measured = scenario("scenes/main.json", 600, 0, 0, 3);
    const baseline = recorded(workstation(), measured);
    var laptop = workstation();
    laptop.cpu.set("AMD Ryzen 7 7840U w/ Radeon 780M Graphics");
    laptop.cores = 16;
    const judgement = bench.judge(&baseline, &laptop, &measured);
    try expectEqual(bench.Verdict.counts_only, judgement.verdict);
    try expect(judgement.machine.contains(.cpu));
    try expect(judgement.machine.contains(.cores));

    var note: std.Io.Writer.Allocating = .init(allocator);
    defer note.deinit();
    try bench.describeJudgement(&note.writer, judgement, &baseline, &laptop, &measured);
    const text = note.written();
    try expect(std.mem.indexOf(u8, text, "another machine") != null);
    try expect(std.mem.indexOf(u8, text, "AMD Ryzen 7 7840U") != null);
    try expect(std.mem.indexOf(u8, text, "cores: 32 -> 16") != null);

    var linux = workstation();
    linux.os.set("Linux 6.8.0-45-generic");
    try expectEqual(bench.Verdict.counts_only, bench.judge(&baseline, &linux, &measured).verdict);
}

test "the GPU and its driver matter only to a scenario that rendered" {
    const headless = scenario("scenes/scale.json", 300, 0, 0, 3);
    const rendered = scenario("scenes/scale.json", 300, 1920, 1080, 3);
    var updated = workstation();
    updated.driver.set("Vulkan: NVIDIA 582.10");

    // A headless bench never touched the GPU: a driver update is a note.
    const quiet = bench.judge(&recorded(workstation(), headless), &updated, &headless);
    try expectEqual(bench.Verdict.compared, quiet.verdict);
    try expect(quiet.noted.contains(.driver));

    // A rendered one measured the driver as much as the engine.
    const loud = bench.judge(&recorded(workstation(), rendered), &updated, &rendered);
    try expectEqual(bench.Verdict.counts_only, loud.verdict);
    try expect(loud.machine.contains(.driver));
}

test "another build mode is refused outright" {
    const measured = scenario("scenes/main.json", 600, 0, 0, 3);
    const baseline = recorded(workstation(), measured);
    var debug = workstation();
    debug.build.set("Debug");
    const judgement = bench.judge(&baseline, &debug, &measured);
    try expectEqual(bench.Verdict.refused, judgement.verdict);
    var note: std.Io.Writer.Allocating = .init(allocator);
    defer note.deinit();
    try bench.describeJudgement(&note.writer, judgement, &baseline, &debug, &measured);
    try expect(std.mem.indexOf(u8, note.written(), "-Doptimize=ReleaseFast") != null);
}

test "another scenario is refused, naming the part that differs" {
    const baseline = recorded(workstation(), scenario("scenes/scale.json", 300, 1920, 1080, 3));
    const here = workstation();
    const cases = [_]struct { run: bench.Scenario, field: bench.ScenarioField }{
        .{ .run = scenario("scenes/main.json", 300, 1920, 1080, 3), .field = .scene },
        .{ .run = scenario("scenes/scale.json", 600, 1920, 1080, 3), .field = .frames },
        .{ .run = scenario("scenes/scale.json", 300, 0, 0, 3), .field = .render },
        .{ .run = scenario("scenes/scale.json", 300, 1920, 1080, 1), .field = .runs },
    };
    for (cases) |case| {
        const judgement = bench.judge(&baseline, &here, &case.run);
        try expectEqual(bench.Verdict.refused, judgement.verdict);
        try expectEqual(case.field, judgement.scenario.?);
    }
    var note: std.Io.Writer.Allocating = .init(allocator);
    defer note.deinit();
    try bench.describeJudgement(&note.writer, bench.judge(&baseline, &here, &cases[1].run), &baseline, &here, &cases[1].run);
    try expect(std.mem.indexOf(u8, note.written(), "scenes/scale.json over 300 frames at 1920x1080, best of 3") != null);
    try expect(std.mem.indexOf(u8, note.written(), "over 600 frames") != null);
}

test "a baseline written before headers is compared as it always was, with a note" {
    const legacy = bench.Baseline{ .ms_per_frame = 1.7, .entities = 22 };
    const here = workstation();
    const measured = scenario("scenes/main.json", 600, 0, 0, 1);
    const judgement = bench.judge(&legacy, &here, &measured);
    try expectEqual(bench.Verdict.compared, judgement.verdict);
    try expect(judgement.legacy);
    var note: std.Io.Writer.Allocating = .init(allocator);
    defer note.deinit();
    try bench.describeJudgement(&note.writer, judgement, &legacy, &here, &measured);
    try expect(std.mem.indexOf(u8, note.written(), "--write-baseline") != null);
}

test "the best of several runs keeps each timing's minimum and the first run's counts" {
    var best = bench.Baseline{ .ms_per_frame = 2.0, .entities = 22, .allocations_per_frame = 373.3, .draw_calls = 2 };
    best.systems[@backingInt(bench.System.physics)] = 0.5;
    best.systems[@backingInt(bench.System.scripts)] = 1.2;

    var second = bench.Baseline{ .ms_per_frame = 1.8, .entities = 22, .allocations_per_frame = 371.0, .draw_calls = 2 };
    second.systems[@backingInt(bench.System.physics)] = 0.7;
    second.systems[@backingInt(bench.System.scripts)] = 1.0;
    bench.keepBest(&best, second);

    try expectEqual(@as(f64, 1.8), best.ms_per_frame);
    try expectEqual(@as(f64, 0.5), best.system(.physics));
    try expectEqual(@as(f64, 1.0), best.system(.scripts));
    // The count is the first run's: a second bench in one session allocates
    // a few blocks fewer, and a fresh process is what the baseline measured.
    try expectEqual(@as(f64, 373.3), best.allocations_per_frame);
}

test "timings from another machine are printed and never fail; its counts still do" {
    var baseline = bench.Baseline{ .ms_per_frame = 1.0, .entities = 22, .allocations_per_frame = 10 };
    baseline.systems[@backingInt(bench.System.physics)] = 0.5;
    var slower = baseline;
    slower.ms_per_frame = 4.0;
    slower.systems[@backingInt(bench.System.physics)] = 3.0;
    const timings = bench.compareWith(slower, baseline, .untrusted_machine);
    try expect(timings.ok);
    try expect(timings.timings_informational);

    var allocating = baseline;
    allocating.allocations_per_frame = 12;
    const counts = bench.compareWith(allocating, baseline, .untrusted_machine);
    try expect(!counts.ok);
    try expectEqual(bench.Counter.allocations, counts.counter.?);
    try expect(std.mem.indexOf(u8, bench.TimingTrust.untrusted_machine.reason(), "another machine") != null);
}
