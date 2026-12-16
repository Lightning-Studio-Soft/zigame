//! The perf gate's driver, without running anything (`perf_check.zig`), and
//! the checked-in baselines it compares against (`tests/perf/*.json`): one
//! per scenario, recorded in ReleaseFast on a machine they name, measuring
//! exactly the scenario the table says — so a row changed without
//! re-recording, or a baseline recorded by a Debug zigame, fails here in the
//! fast `zig build test` instead of confusing the gate.
const std = @import("std");
const perf_check = @import("perf_check.zig");
const repo_paths = @import("repo_paths");

const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;
const allocator = std.testing.allocator;

fn baselinesDir(arena: std.mem.Allocator) ![]u8 {
    const root = std.fs.path.dirname(repo_paths.build_zig) orelse ".";
    return std.fs.path.join(arena, &.{ root, perf_check.default_baselines });
}

test "every scenario has a baseline recorded in ReleaseFast on a named machine, measuring the table's scenario" {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const dir = try baselinesDir(arena);
    // Every baseline names the SAME machine: a set recorded half here and
    // half elsewhere would gate half the scenarios nowhere.
    var first_machine: ?std.json.ObjectMap = null;
    for (&perf_check.scenarios) |*scenario| {
        const path = try std.fmt.allocPrint(arena, "{s}{c}{s}.json", .{ dir, std.fs.path.sep, scenario.name });
        if (scenario.awaiting_baseline) {
            // Its first recording is the reference machine's; once it is
            // there, the row drops `awaiting_baseline` in the same commit.
            if (std.Io.Dir.cwd().access(std.testing.io, path, .{})) |_| {
                std.debug.print("{s} is recorded: drop `awaiting_baseline` from the {s} row\n", .{ path, scenario.name });
                return error.BaselineRecorded;
            } else |_| {}
            continue;
        }
        const text = std.Io.Dir.cwd().readFileAlloc(std.testing.io, path, arena, .limited(1 << 20)) catch |err| {
            std.debug.print("no baseline for scenario {s}: {s} ({s}); record it with `tools/zig build perf-check -Doptimize=ReleaseFast -- --write --only {s} --reason \"...\"`\n", .{ scenario.name, path, @errorName(err), scenario.name });
            return err;
        };
        const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, text, .{});
        const object = parsed.object;
        try expectEqual(@as(i64, 1), object.get("zigame_bench_baseline").?.integer);
        try expect(object.get("reason").?.string.len > 0);
        try expect(object.get("recorded").?.string.len > 0);
        const machine = object.get("machine").?.object;
        try expectEqualStrings("ReleaseFast", machine.get("build").?.string);
        for ([_][]const u8{ "engine", "os", "cpu", "gpu", "driver" }) |field| {
            if (machine.get(field).?.string.len == 0) {
                std.debug.print("{s}: machine.{s} is empty\n", .{ path, field });
                return error.MachineNotNamed;
            }
        }
        try expect(machine.get("cores").?.integer > 0);
        if (first_machine) |first| {
            for ([_][]const u8{ "os", "cpu", "gpu" }) |field| {
                if (!std.mem.eql(u8, first.get(field).?.string, machine.get(field).?.string)) {
                    std.debug.print("{s}: machine.{s} is \"{s}\", the other baselines' is \"{s}\"; re-record them together\n", .{ path, field, machine.get(field).?.string, first.get(field).?.string });
                    return error.MixedMachines;
                }
            }
            try expectEqual(first.get("cores").?.integer, machine.get("cores").?.integer);
        } else first_machine = machine;
        const measured = object.get("scenario").?.object;
        try expectEqualStrings(scenario.scene, measured.get("scene").?.string);
        try expectEqual(@as(i64, scenario.frames), measured.get("frames").?.integer);
        try expectEqual(@as(i64, scenario.runs), measured.get("runs").?.integer);
        if (scenario.render) |size| {
            const render = measured.get("render").?.array.items;
            try expectEqual(@as(i64, size[0]), render[0].integer);
            try expectEqual(@as(i64, size[1]), render[1].integer);
        } else {
            try expect(measured.get("render").? == .null);
        }
        try expect(object.get("entities").?.integer > 0);
        try expectEqual(@as(i64, scenario.frames), object.get("frames").?.integer);
    }
}

test "the sprites scenario: a camera and twenty script instances sharing ten thousand moving sprites" {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const scenario = perf_check.find("sprites") orelse return error.NoSpritesScenario;
    try expect(scenario.source == .sprites);
    try expectEqualStrings(perf_check.sprites_scene_path, scenario.scene);
    try expectEqual(@as(?[2]u32, .{ 1280, 720 }), scenario.render);
    try expectEqualStrings("zigame.exe new w/s --template empty", try std.mem.join(arena, " ", try perf_check.newArgv(arena, "zigame.exe", .sprites, "w/s")));

    const text = try perf_check.spritesScene(arena, perf_check.sprites_script_path, perf_check.sprites_count, perf_check.sprites_groups);
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, text, .{});
    try expectEqual(@as(i64, 1), parsed.object.get("zigame_scene").?.integer);
    const entities = parsed.object.get("entities").?.array.items;
    try expectEqual(@as(usize, 1 + perf_check.sprites_groups), entities.len);
    const camera = entities[0].object.get("components").?.object.get("Camera").?.object;
    try expectEqualStrings("orthographic", camera.get("mode").?.string);
    for (entities[1..], 0..) |entity, group| {
        try expectEqual(@as(i64, @intCast(group + 1)), entity.object.get("id").?.integer);
        const script = entity.object.get("components").?.object.get("Script").?.object;
        try expectEqualStrings(perf_check.sprites_script_path, script.get("path").?.string);
        try expectEqual(@as(i64, @intCast(group)), script.get("group").?.integer);
        try expectEqual(@as(i64, perf_check.sprites_groups), script.get("groups").?.integer);
        try expectEqual(@as(i64, perf_check.sprites_count), script.get("count").?.integer);
    }
    // The script declares what the scene sets, and moves every step.
    for ([_][]const u8{ "zigame.fields", "group =", "groups =", "count =", "function on_start", "function on_update", "\"Sprite\"" }) |needle| {
        if (std.mem.indexOf(u8, perf_check.sprites_script, needle) == null) {
            std.debug.print("the sprites script has no `{s}`\n", .{needle});
            return error.ScriptIncomplete;
        }
    }
}

test "the batch sprites scenario: the same sprites in the same project, written with one set_many a step" {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const scenario = perf_check.find("sprites_batch") orelse return error.NoBatchScenario;
    const sprites = perf_check.find("sprites").?;
    try expect(scenario.source == .sprites);
    try expectEqualStrings(sprites.source.folder(), scenario.source.folder());
    try expectEqualStrings(perf_check.sprites_batch_scene_path, scenario.scene);
    try expectEqual(sprites.render, scenario.render);
    try expectEqual(sprites.frames, scenario.frames);

    const text = try perf_check.spritesScene(arena, perf_check.sprites_batch_script_path, perf_check.sprites_count, perf_check.sprites_groups);
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, text, .{});
    const entities = parsed.object.get("entities").?.array.items;
    try expectEqual(@as(usize, 1 + perf_check.sprites_groups), entities.len);
    for (entities[1..]) |entity| {
        const script = entity.object.get("components").?.object.get("Script").?.object;
        try expectEqualStrings(perf_check.sprites_batch_script_path, script.get("path").?.string);
    }
    // One crossing a step, and none per sprite.
    try expect(std.mem.indexOf(u8, perf_check.sprites_batch_script, "zigame.world.set_many(") != null);
    try expect(std.mem.indexOf(u8, perf_check.sprites_batch_script, ":set(") == null);
}

test "no baseline file is left behind without a scenario" {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const dir_path = try baselinesDir(arena);
    var dir = try std.Io.Dir.cwd().openDir(std.testing.io, dir_path, .{ .iterate = true });
    defer dir.close(std.testing.io);
    var entries = dir.iterate();
    while (try entries.next(std.testing.io)) |entry| {
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.name, ".json")) continue;
        const name = entry.name[0 .. entry.name.len - ".json".len];
        if (perf_check.find(name) == null) {
            std.debug.print("tests/perf/{s} has no scenario in tools/perf_check/perf_check.zig\n", .{entry.name});
            return error.OrphanBaseline;
        }
    }
}

test "scenario names are unique and every project source is one the driver can make" {
    for (&perf_check.scenarios, 0..) |*scenario, index| {
        for (perf_check.scenarios[index + 1 ..]) |other| try expect(!std.mem.eql(u8, scenario.name, other.name));
        try expect(scenario.frames > 0);
        try expect(scenario.runs >= 1 and scenario.runs <= 20);
        try expect(std.mem.endsWith(u8, scenario.scene, ".json"));
        try expectEqual(scenario, perf_check.find(scenario.name).?);
    }
    try expect(perf_check.find("nope") == null);
}

test "a compare spells the scenario out and compares; a write records with the reason" {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const compare_options = perf_check.Options{ .zigame = "zigame.exe" };
    const argv = try perf_check.benchArgv(arena, &compare_options, perf_check.find("scale_1080p").?, "work/scale", "D:/r/tests/perf/scale_1080p.json");
    const joined = try std.mem.join(arena, " ", argv);
    try expectEqualStrings("zigame.exe bench work/scale --scene scenes/scale.json --frames 300 --render 1920x1080 --runs 3 --json --baseline D:/r/tests/perf/scale_1080p.json --compare", joined);

    const write_options = perf_check.Options{ .zigame = "zigame.exe", .write = true, .reason = "driver 582.10" };
    const recorded = try perf_check.benchArgv(arena, &write_options, perf_check.find("platformer").?, "work/platformer", "p.json");
    try expectEqualStrings(
        "zigame.exe bench work/platformer --scene scenes/main.json --frames 600 --runs 3 --json --baseline p.json --write-baseline --reason driver 582.10",
        try std.mem.join(arena, " ", recorded),
    );

    try expectEqualStrings("zigame.exe new w/x --example sky_climb", try std.mem.join(arena, " ", try perf_check.newArgv(arena, "zigame.exe", .{ .example = "sky_climb" }, "w/x")));
    try expectEqualStrings("zigame.exe new w/s --template empty", try std.mem.join(arena, " ", try perf_check.newArgv(arena, "zigame.exe", .scale, "w/s")));
}

test "the command line: a write needs a reason, never an injected slowdown, and --only names real scenarios" {
    const plain = try perf_check.parseArgs(&.{ "--zigame", "z.exe", "--fixtures", "f.exe" });
    try expectEqualStrings("z.exe", plain.zigame);
    try expect(!plain.write);
    try expect(plain.selects(perf_check.find("scale").?));

    const some = try perf_check.parseArgs(&.{ "--only", "platformer, scale", "--inject", "physics:2" });
    try expect(some.selects(perf_check.find("platformer").?));
    try expect(some.selects(perf_check.find("scale").?));
    try expect(!some.selects(perf_check.find("empty").?));
    try expectEqualStrings("physics:2", some.inject);

    try std.testing.expectError(error.WriteNeedsReason, perf_check.parseArgs(&.{"--write"}));
    try std.testing.expectError(error.WriteNeedsReason, perf_check.parseArgs(&.{ "--write", "--reason", "  " }));
    try std.testing.expectError(error.InjectWhileWriting, perf_check.parseArgs(&.{ "--write", "--reason", "x", "--inject", "physics:2" }));
    try std.testing.expectError(error.UnknownScenario, perf_check.parseArgs(&.{ "--only", "platformer,nope" }));
    try std.testing.expectError(error.MissingValue, perf_check.parseArgs(&.{"--only"}));
    try std.testing.expectError(error.UnknownArgument, perf_check.parseArgs(&.{"--fast"}));
    const write = try perf_check.parseArgs(&.{ "--write", "--reason", "first recording" });
    try expect(write.write);
}

const compared_json =
    \\{
    \\  "frames": 600,
    \\  "ms_per_frame": 1.72,
    \\  "entities": 22,
    \\  "allocations_per_frame": 373.3233333333333,
    \\  "render_ms_per_frame": 0,
    \\  "regressed": false,
    \\  "runs": 3,
    \\  "baseline_ms_per_frame": 1.70,
    \\  "baseline_allocations_per_frame": 373.3233333333333,
    \\  "regression_ratio": 0,
    \\  "regressed_system": "",
    \\  "regressed_counter": "",
    \\  "verdict": "compared",
    \\  "note": ""
    \\}
;

test "a bench's answer is read and classified: ok, regressed, another machine, refused, missing, failed" {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const compare = perf_check.Options{};

    var report = try perf_check.parseReport(arena, compared_json);
    try std.testing.expectApproxEqAbs(@as(f64, 1.72), report.ms_per_frame, 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, 1.70), report.baseline_ms_per_frame.?, 1e-9);
    try expectEqual(@as(u32, 22), report.entities);
    try expectEqual(perf_check.Outcome.ok, perf_check.classify(&compare, 0, &report));

    var slow = report;
    slow.regressed = true;
    slow.regressed_system = "physics";
    slow.regression_ratio = 1.4;
    try expectEqual(perf_check.Outcome.regressed, perf_check.classify(&compare, 1, &slow));

    var elsewhere = report;
    elsewhere.verdict = "counts_only";
    try expectEqual(perf_check.Outcome.other_machine, perf_check.classify(&compare, 0, &elsewhere));
    try expect(!perf_check.Outcome.other_machine.passes());

    var refused = report;
    refused.verdict = "refused";
    try expectEqual(perf_check.Outcome.refused, perf_check.classify(&compare, 1, &refused));

    var nothing = report;
    nothing.baseline_ms_per_frame = null;
    try expectEqual(perf_check.Outcome.missing, perf_check.classify(&compare, 0, &nothing));
    try expectEqual(perf_check.Outcome.failed, perf_check.classify(&compare, 1, null));

    const write = perf_check.Options{ .write = true, .reason = "x" };
    try expectEqual(perf_check.Outcome.recorded, perf_check.classify(&write, 0, &nothing));

    // A log line before the JSON does not hide it.
    const noisy = try perf_check.parseReport(arena, "info: adapter\n" ++ compared_json);
    try std.testing.expectApproxEqAbs(@as(f64, 1.72), noisy.ms_per_frame, 1e-9);
}

test "only a timing over its floor is measured again, and only while attempts are left" {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var slow = try perf_check.parseReport(arena, compared_json);
    slow.regressed = true;
    slow.regressed_system = "scripts";
    slow.regression_ratio = 0.4;
    try expect(perf_check.shouldRetry(.regressed, &slow, 1, 3));
    try expect(perf_check.shouldRetry(.regressed, &slow, 2, 3));
    try expect(!perf_check.shouldRetry(.regressed, &slow, 3, 3));
    // A count is exact: a second process allocates exactly as much.
    var allocating = slow;
    allocating.regressed_counter = "allocations";
    try expect(!perf_check.shouldRetry(.regressed, &allocating, 1, 3));
    // Nothing else changes by asking again.
    for ([_]perf_check.Outcome{ .ok, .refused, .other_machine, .missing, .failed }) |outcome| {
        try expect(!perf_check.shouldRetry(outcome, &slow, 1, 3));
    }
    try expect(!perf_check.shouldRetry(.regressed, null, 1, 3));

    const attempts = try perf_check.parseArgs(&.{ "--attempts", "5" });
    try expectEqual(@as(u32, 5), attempts.attempts);
    try expectEqual(perf_check.default_attempts, (try perf_check.parseArgs(&.{})).attempts);
    try std.testing.expectError(error.InvalidAttempts, perf_check.parseArgs(&.{ "--attempts", "0" }));
    try std.testing.expectError(error.InvalidAttempts, perf_check.parseArgs(&.{ "--attempts", "11" }));
    try std.testing.expectError(error.InvalidAttempts, perf_check.parseArgs(&.{ "--attempts", "lots" }));
}

test "a recording keeps its fastest attempt: noise only adds time" {
    const first = perf_check.Report{ .ms_per_frame = 1.20, .render_ms_per_frame = 3.3 };
    const faster = perf_check.Report{ .ms_per_frame = 1.10, .render_ms_per_frame = 3.3 };
    const slower_render = perf_check.Report{ .ms_per_frame = 1.00, .render_ms_per_frame = 3.6 };
    try expect(perf_check.betterRecording(&first, null));
    try expect(perf_check.betterRecording(&faster, &first));
    try expect(!perf_check.betterRecording(&first, &faster));
    // The frame a player waits for is the tick plus the render.
    try expect(!perf_check.betterRecording(&slower_render, &faster));
}

test "a row says the measurement, the baseline and the verdict in one line" {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var report = try perf_check.parseReport(arena, compared_json);
    var line: std.Io.Writer.Allocating = .init(arena);
    try perf_check.writeRow(&line.writer, perf_check.find("platformer").?, &report, .ok);
    try expect(std.mem.indexOf(u8, line.written(), "platformer") != null);
    try expect(std.mem.indexOf(u8, line.written(), "tick 1.720 vs 1.700") != null);
    try expect(std.mem.endsWith(u8, line.written(), "ok\n"));

    report.regressed = true;
    report.regressed_system = "physics";
    report.regression_ratio = 1.4;
    report.note = "";
    var regressed: std.Io.Writer.Allocating = .init(arena);
    try perf_check.writeRow(&regressed.writer, perf_check.find("platformer").?, &report, .regressed);
    try expect(std.mem.indexOf(u8, regressed.written(), "REGRESSION: physics 140% slower") != null);

    report.regressed = false;
    report.verdict = "counts_only";
    report.note = "recorded on another machine (cpu: \"A\" -> \"B\")";
    var elsewhere: std.Io.Writer.Allocating = .init(arena);
    try perf_check.writeRow(&elsewhere.writer, perf_check.find("platformer").?, &report, .other_machine);
    try expect(std.mem.indexOf(u8, elsewhere.written(), "NOT GATED") != null);
    try expect(std.mem.indexOf(u8, elsewhere.written(), "cpu: \"A\" -> \"B\"") != null);
}
