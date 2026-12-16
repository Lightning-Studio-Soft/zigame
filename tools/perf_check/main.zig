//! `tools/zig build perf-check -Doptimize=ReleaseFast [-- --write --reason R | --only a,b | --inject S:MS | --list]`
//!
//! **The engine's perf gate on this machine** (docs/TESTING.md). For every scenario in
//! `perf_check.scenarios` it makes the project fresh under
//! `.zig-cache/perf-check/`, runs `zigame bench ... --compare --baseline
//! tests/perf/<name>.json --json` in a process of its own, and prints one row
//! per scenario. It passes only when every scenario was COMPARED on the machine
//! its baseline names and nothing grew past its floor: a baseline from another
//! machine gates its counts but not its clock, so the gate cannot say — and
//! says so instead of passing.
//!
//! Exit 0 when every scenario passed (or was recorded), 1 when one did not, 2
//! on a usage error or an environment whose clock is not evidence (`CI`,
//! `ZIGAME_NO_PERF_ASSERTS`, `ZIGAME_BUSY`).
const std = @import("std");
const perf_check = @import("perf_check.zig");

pub fn main(init: std.process.Init) !u8 {
    const arena = init.arena.allocator();
    const io = init.io;
    var out_buffer: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writerStreaming(io, &out_buffer);
    const out = &stdout.interface;
    defer out.flush() catch {};

    const raw = try init.minimal.args.toSlice(arena);
    const options = perf_check.parseArgs(raw[1..]) catch |err| {
        const why = switch (err) {
            error.MissingValue => "a flag needs a value",
            error.UnknownArgument => "unknown argument",
            error.WriteNeedsReason => "--write needs --reason \"why\" (it goes in every file's header and in the commit)",
            error.UnknownScenario => "--only names a scenario that does not exist",
            error.InjectWhileWriting => "--inject slows a system on purpose; a baseline recorded with it would gate against a lie",
            error.InvalidAttempts => "--attempts is 1 to 10",
        };
        try out.print("perf-check: {s}\n{s}", .{ why, perf_check.usage });
        return 2;
    };
    if (options.help) {
        try out.writeAll(perf_check.usage);
        return 0;
    }
    if (options.list) {
        for (&perf_check.scenarios) |*scenario| {
            try out.print("  {s:<16} {s} over {d} frames", .{ scenario.name, scenario.scene, scenario.frames });
            if (scenario.render) |size| try out.print(" at {d}x{d}", .{ size[0], size[1] });
            try out.print(", best of {d}\n", .{scenario.runs});
        }
        return 0;
    }
    if (options.zigame.len == 0) {
        try out.writeAll("perf-check: --zigame <path> is required (the build step passes it)\n");
        return 2;
    }
    // Where the clock is not evidence, the gate has nothing to say: the
    // compare would print the timings and pass on them.
    for ([_][]const u8{ "CI", "ZIGAME_NO_PERF_ASSERTS", "ZIGAME_BUSY" }) |name| {
        const value = init.environ_map.get(name) orelse continue;
        if (value.len == 0 or std.mem.eql(u8, value, "0") or std.ascii.eqlIgnoreCase(value, "false")) continue;
        try out.print("perf-check: {s} is set, so this machine's clock is not evidence (docs/TESTING.md); unset it on a quiet machine\n", .{name});
        return 2;
    }

    var cwd_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const cwd_length = try std.process.currentPath(io, &cwd_buffer);
    const cwd = cwd_buffer[0..cwd_length];
    const baselines = try std.fs.path.resolve(arena, &.{ cwd, options.baselines });
    const work = try std.fs.path.resolve(arena, &.{ cwd, options.work });

    // The children inherit this environment, plus the slowdown when asked.
    var environment: ?std.process.Environ.Map = null;
    if (options.inject.len != 0) {
        environment = try init.environ_map.clone(arena);
        try environment.?.put(perf_check.slowdown_variable, options.inject);
    }

    var selected: usize = 0;
    for (&perf_check.scenarios) |*scenario| {
        if (options.selects(scenario)) selected += 1;
    }
    try out.print("perf-check: {d} scenario(s), {s} against {s}\n  zigame: {s}\n", .{
        selected,
        if (options.write) "recording" else "comparing",
        baselines,
        options.zigame,
    });
    if (options.inject.len != 0) try out.print("  {s}={s}: the compare below MUST fail\n", .{ perf_check.slowdown_variable, options.inject });
    try out.flush();

    const cwd_dir = std.Io.Dir.cwd();
    cwd_dir.deleteTree(io, work) catch {};
    try cwd_dir.createDirPath(io, work);
    if (options.write) try cwd_dir.createDirPath(io, baselines);

    var made: std.StringHashMapUnmanaged(void) = .empty;
    var failures: usize = 0;
    for (&perf_check.scenarios) |*scenario| {
        if (!options.selects(scenario)) continue;
        const folder = scenario.source.folder();
        const project_dir = try std.fs.path.join(arena, &.{ work, folder });
        if (!made.contains(folder)) {
            if (!try makeProject(arena, io, out, &options, scenario.source, project_dir)) {
                try perf_check.writeRow(out, scenario, null, .failed);
                failures += 1;
                continue;
            }
            try made.put(arena, folder, {});
        }
        const baseline_file = try std.fmt.allocPrint(arena, "{s}{c}{s}.json", .{ baselines, std.fs.path.sep, scenario.name });
        if (!options.write) {
            cwd_dir.access(io, baseline_file, .{}) catch {
                try perf_check.writeRow(out, scenario, null, .missing);
                try out.print("      no {s}: record it with --write --only {s} --reason \"...\"\n", .{ baseline_file, scenario.name });
                failures += 1;
                continue;
            };
        }
        // Up to `attempts` processes: a recording keeps the best one, a
        // compare stops at the first that passes and re-measures only a
        // timing over its floor (`perf_check.shouldRetry`).
        var best: ?Attempt = null;
        var attempt: u32 = 1;
        while (attempt <= options.attempts) : (attempt += 1) {
            // A recording writes each attempt beside the work tree; the best
            // one is copied over the baseline afterwards.
            const target = if (options.write)
                try std.fmt.allocPrint(arena, "{s}{c}{s}-attempt{d}.json", .{ work, std.fs.path.sep, scenario.name, attempt })
            else
                baseline_file;
            const measured = try measure(arena, io, &options, scenario, project_dir, target, if (environment) |*map| map else null);
            if (options.write) {
                const report = measured.report orelse {
                    best = measured;
                    break;
                };
                if (measured.exit_code != 0) {
                    best = measured;
                    break;
                }
                if (perf_check.betterRecording(&report, if (best) |*kept| (if (kept.report) |*answer| answer else null) else null)) {
                    best = measured;
                    best.?.file = target;
                }
                continue;
            }
            best = measured;
            const outcome = perf_check.classify(&options, measured.exit_code, if (measured.report) |*answer| answer else null);
            if (!perf_check.shouldRetry(outcome, if (measured.report) |*answer| answer else null, attempt, options.attempts)) break;
            try out.print("  {s:<16} over its floor on attempt {d} of {d}; measuring again in a fresh process\n", .{ scenario.name, attempt, options.attempts });
            try out.flush();
            std.Io.sleep(io, .fromMilliseconds(perf_check.retry_pause_ms), .awake) catch {};
        }
        const final = best.?;
        const report: ?*const perf_check.Report = if (final.report) |*answer| answer else null;
        var outcome = perf_check.classify(&options, final.exit_code, report);
        if (options.write and outcome == .recorded) {
            cwd_dir.copyFile(final.file, cwd_dir, baseline_file, io, .{}) catch |err| {
                try out.print("  {s:<16} could not copy the best attempt to {s}: {s}\n", .{ scenario.name, baseline_file, @errorName(err) });
                outcome = .failed;
            };
        }
        try perf_check.writeRow(out, scenario, report, outcome);
        if (outcome == .failed) try writeTail(out, final.stdout, final.stderr);
        if (!outcome.passes()) failures += 1;
        try out.flush();
    }

    if (failures == 0) {
        try out.print("perf-check: {d} of {d} {s}\n", .{ selected, selected, if (options.write) "recorded" else "passed" });
        if (options.write) try out.print("commit them by path: perf: re-record the perf baselines ({s})\n", .{options.reason});
        return 0;
    }
    try out.print("perf-check: {d} of {d} did not pass\n", .{ failures, selected });
    if (!options.write) try out.writeAll("  a real regression is fixed, not re-recorded; a baseline that is out of date (the machine, the driver or the scenario changed) is re-recorded with --write --reason \"...\" and the reason goes in the commit\n");
    return 1;
}

/// One `zigame bench` process's answer.
const Attempt = struct {
    exit_code: u8,
    report: ?perf_check.Report,
    stdout: []const u8,
    stderr: []const u8,
    /// The baseline file this attempt wrote (recording) or read.
    file: []const u8 = "",
};

/// Run one bench of `scenario` against `baseline_file` in a process of its own.
fn measure(
    arena: std.mem.Allocator,
    io: std.Io,
    options: *const perf_check.Options,
    scenario: *const perf_check.Scenario,
    project_dir: []const u8,
    baseline_file: []const u8,
    environment: ?*const std.process.Environ.Map,
) !Attempt {
    const argv = try perf_check.benchArgv(arena, options, scenario, project_dir, baseline_file);
    const result = std.process.run(arena, io, .{
        .argv = argv,
        .environ_map = environment,
        .stdout_limit = .limited(1024 * 1024),
        .stderr_limit = .limited(16 * 1024 * 1024),
    }) catch |err| {
        return .{ .exit_code = 255, .report = null, .stdout = "", .stderr = try std.fmt.allocPrint(arena, "could not run zigame: {s}", .{@errorName(err)}), .file = baseline_file };
    };
    const exit_code: u8 = switch (result.term) {
        .exited => |code| code,
        else => 255,
    };
    const report: ?perf_check.Report = perf_check.parseReport(arena, result.stdout) catch null;
    return .{ .exit_code = exit_code, .report = report, .stdout = result.stdout, .stderr = result.stderr, .file = baseline_file };
}

/// Make a scenario's project; false (after saying why) when it failed.
fn makeProject(arena: std.mem.Allocator, io: std.Io, out: *std.Io.Writer, options: *const perf_check.Options, source: perf_check.Source, project_dir: []const u8) !bool {
    const argv = try perf_check.newArgv(arena, options.zigame, source, project_dir);
    if (!try runQuiet(arena, io, out, argv)) return false;
    if (source == .scale) {
        if (options.fixtures.len == 0) {
            try out.writeAll("perf-check: the scale scenarios need --fixtures <path> (the build step passes it)\n");
            return false;
        }
        if (!try runQuiet(arena, io, out, &.{ options.fixtures, "--scale", project_dir })) return false;
    }
    if (source == .sprites) {
        const scene = try perf_check.spritesScene(arena, perf_check.sprites_script_path, perf_check.sprites_count, perf_check.sprites_groups);
        const batch_scene = try perf_check.spritesScene(arena, perf_check.sprites_batch_script_path, perf_check.sprites_count, perf_check.sprites_groups);
        const files = [_]struct { path: []const u8, data: []const u8 }{
            .{ .path = perf_check.sprites_scene_path, .data = scene },
            .{ .path = perf_check.sprites_script_path, .data = perf_check.sprites_script },
            .{ .path = perf_check.sprites_batch_scene_path, .data = batch_scene },
            .{ .path = perf_check.sprites_batch_script_path, .data = perf_check.sprites_batch_script },
        };
        var dir = std.Io.Dir.cwd().openDir(io, project_dir, .{}) catch |err| {
            try out.print("perf-check: cannot open {s}: {s}\n", .{ project_dir, @errorName(err) });
            return false;
        };
        defer dir.close(io);
        for (files) |file| {
            if (std.fs.path.dirname(file.path)) |parent| dir.createDirPath(io, parent) catch {};
            dir.writeFile(io, .{ .sub_path = file.path, .data = file.data }) catch |err| {
                try out.print("perf-check: cannot write {s} in {s}: {s}\n", .{ file.path, project_dir, @errorName(err) });
                return false;
            };
        }
    }
    return true;
}

fn runQuiet(arena: std.mem.Allocator, io: std.Io, out: *std.Io.Writer, argv: []const []const u8) !bool {
    const result = std.process.run(arena, io, .{
        .argv = argv,
        .stdout_limit = .limited(1024 * 1024),
        .stderr_limit = .limited(1024 * 1024),
    }) catch |err| {
        try out.print("perf-check: could not run {s}: {s}\n", .{ argv[0], @errorName(err) });
        return false;
    };
    if (result.term.success()) return true;
    try out.print("perf-check: `{s} {s}` failed\n", .{ argv[0], argv[1] });
    try writeTail(out, result.stdout, result.stderr);
    return false;
}

/// The last lines a failed child wrote, so the reason is on screen.
fn writeTail(out: *std.Io.Writer, stdout: []const u8, stderr: []const u8) !void {
    for ([_][]const u8{ stdout, stderr }) |text| {
        const trimmed = std.mem.trimEnd(u8, text, " \r\n");
        if (trimmed.len == 0) continue;
        var start = trimmed.len;
        var lines: usize = 0;
        while (start > 0 and lines < 12) {
            start -= 1;
            if (trimmed[start] == '\n') lines += 1;
        }
        try out.print("      | {s}\n", .{trimmed[start..]});
    }
}
