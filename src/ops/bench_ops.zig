//! **The `bench` op's baseline half** (docs/TESTING.md): which file a baseline is, reading and writing it with the
//! header that says where it was measured (`harness/machine.zig`), the
//! verdict and the sentence a compare answers with (`bench.judge`), and the
//! test switch that slows one system down so a test can watch the compare
//! fail. `opBench` (moved here from ops.zig, below) measures; the rest is
//! what it does with the numbers before and after.
const std = @import("std");
const gpu_times = @import("gpu_times.zig");
const budget_readings = @import("budget_readings.zig");
const api = @import("api.zig");
const ops_mod = @import("ops.zig");
const newer_file = @import("../project/newer_file.zig");
const harness = @import("../harness/harness.zig");
const log = @import("../util/log.zig").scoped(.bench);

const Session = ops_mod.Session;
const bench = harness.bench;
const machine = harness.machine;
const Allocator = std.mem.Allocator;

/// The largest baseline file read (a real one is about 1 KB).
const max_baseline_bytes = 1024 * 1024;
const perf_ops = @import("perf_ops.zig");
const procgen_ops = @import("procgen_ops.zig");
const input_ops = @import("input_ops.zig");
const tick_ops = @import("tick_ops.zig");
const transform_ops = @import("transform_ops.zig");
const bench_mod = harness.bench;
const ops_log = @import("../util/log.zig").scoped(.ops);

fn fail(comptime what: []const u8, detail: []const u8, mapped: api.Error) api.Error {
    log.err(what ++ ": {s}", .{detail});
    return mapped;
}

// ─── The test switch ─────────────────────────────────────────────────────────

/// **A deliberate slowdown**: `system` busy-waits `ns` on the session's perf
/// clock every stepped frame, inside its own slice of the tick. It exists so
/// a test can prove the compare says no (docs/TESTING.md: the gate's fail-first). A busy wait and not a sleep: a sleep
/// ends on the OS's timer tick (15.6 ms on Windows by default), so "2 ms"
/// would be anything up to 16; and on a test's virtual clock the wait is
/// exactly the ticks it reads. Only `Session.test_slowdown` turns it on —
/// the unit tests set it, and `zigame bench` sets it from
/// `ZIGAME_TEST_SLOWDOWN=<system>:<ms>`, loudly.
pub const Slowdown = struct {
    system: bench.System,
    ns: u64,
};

/// The environment variable `zigame bench` reads the switch from.
pub const slowdown_variable = "ZIGAME_TEST_SLOWDOWN";

/// Parse `<system>:<milliseconds>` (`physics:2`, `scripts:0.5`). Only a
/// system the tick laps can be slowed: the render is billed by the host, not
/// timed in the tick.
pub fn parseSlowdown(text: []const u8) error{InvalidSlowdown}!Slowdown {
    const colon = std.mem.indexOfScalar(u8, text, ':') orelse return error.InvalidSlowdown;
    const system = bench.System.parse(std.mem.trim(u8, text[0..colon], " ")) orelse return error.InvalidSlowdown;
    if (system == .render) return error.InvalidSlowdown;
    const milliseconds = std.fmt.parseFloat(f64, std.mem.trim(u8, text[colon + 1 ..], " ")) catch return error.InvalidSlowdown;
    if (!std.math.isFinite(milliseconds) or milliseconds <= 0 or milliseconds > 1000) return error.InvalidSlowdown;
    return .{ .system = system, .ns = @intFromFloat(milliseconds * std.time.ns_per_ms) };
}

/// Busy-wait `ns` on `clock`.
pub fn spin(clock: bench.Clock, ns: u64) void {
    const until = clock.now() + ns;
    while (clock.now() < until) std.atomic.spinLoopHint();
}

// ─── The baseline file ───────────────────────────────────────────────────────

/// This host's identity for a baseline's header: `machine.detect()` plus the
/// GPU the host said it renders on (`Session.setHostGpu`).
pub fn identity(session: *const Session) machine.Identity {
    var result = machine.detect();
    result.gpu = session.host_gpu;
    result.driver = session.host_gpu_driver;
    return result;
}

/// **Which file the request's baseline is**, absolute (owned by `allocator`).
/// Empty is the project's `bench/baseline.json`. For the command line
/// (`allow_outside_project`) an absolute path is taken as given and a
/// relative one is under the project, never `..` out of it
/// (`output_file.resolvePath`, docs/TESTING.md → "Where output files go").
/// For the tool it is a `.json` inside the project by the rule a screenshot's
/// path follows (`Project.resolve`: no `..` anywhere, absolute only under the
/// root), and a write never replaces a file that is not already a baseline.
/// Neither writes over one that a newer zigame wrote.
pub fn resolve(session: *const Session, allocator: Allocator, request: api.BenchRequest) api.Error![]u8 {
    const named = if (request.baseline.len == 0) bench.baseline_path else request.baseline;
    const absolute = if (request.allow_outside_project)
        harness.output_file.resolvePath(allocator, session.project.root, named) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.PathEscapesProject => return fail("bench: baseline climbs out of the project (give an absolute path)", named, error.InvalidField),
        }
    else inside: {
        if (!std.ascii.endsWithIgnoreCase(named, ".json")) return fail("bench: baseline must end in .json", named, error.InvalidField);
        break :inside session.project.resolveForWrite(allocator, named) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.PathEscapesProject => return fail("bench: baseline is outside the project", named, error.InvalidField),
        };
    };
    errdefer allocator.free(absolute);
    if (request.write_baseline) {
        // Before the frames are measured; `write` asks again.
        if (newer_file.leaves(allocator, session.io, "bench", .baseline, absolute, named)) return error.NewerFile;
        if (!request.allow_outside_project and !isBaselineOrMissing(session.io, allocator, absolute)) return fail("bench: baseline names a file that is not a bench baseline", named, error.InvalidField);
    }
    return absolute;
}

/// Whether nothing is at `path`, or a baseline is (a JSON object with an
/// `ms_per_frame`).
fn isBaselineOrMissing(io: std.Io, allocator: Allocator, path: []const u8) bool {
    const text = std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(max_baseline_bytes)) catch |err| return err == error.FileNotFound;
    defer allocator.free(text);
    var parsed = std.json.parseFromSlice(std.json.Value, allocator, text, .{}) catch return false;
    defer parsed.deinit();
    return parsed.value == .object and parsed.value.object.get("ms_per_frame") != null;
}

/// The baseline at `absolute`, or null when there is none. `shown` is the
/// path as the request named it, for the messages.
pub fn read(session: *const Session, allocator: Allocator, absolute: []const u8, shown: []const u8) api.Error!?bench.Baseline {
    const text = std.Io.Dir.cwd().readFileAlloc(session.io, absolute, allocator, .limited(max_baseline_bytes)) catch |err| switch (err) {
        error.FileNotFound => return null,
        error.OutOfMemory => return error.OutOfMemory,
        else => return fail("bench: baseline read", @errorName(err), error.IoFailed),
    };
    defer allocator.free(text);
    return bench.parseBaseline(allocator, text) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.UnsupportedVersion => newer_file.refused(allocator, "bench", .baseline, shown, text),
        else => fail("bench: baseline is not valid JSON", shown, error.InvalidJson),
    };
}

/// Write `baseline` (header included) to `absolute`, making its folder. One
/// that a newer zigame wrote is left as it is.
pub fn write(session: *const Session, allocator: Allocator, absolute: []const u8, shown: []const u8, baseline: bench.Baseline) api.Error!void {
    if (newer_file.leaves(allocator, session.io, "bench", .baseline, absolute, shown)) return error.NewerFile;
    const encoded = try bench.encodeBaseline(allocator, baseline);
    defer allocator.free(encoded);
    const cwd = std.Io.Dir.cwd();
    if (std.fs.path.dirname(absolute)) |dir| {
        cwd.createDirPath(session.io, dir) catch |err| return fail("bench: create directory", @errorName(err), error.IoFailed);
    }
    cwd.writeFile(session.io, .{ .sub_path = absolute, .data = encoded }) catch |err|
        return fail("bench: baseline write", @errorName(err), error.IoFailed);
    log.info("baseline written: {s} ({d:.3} ms/frame, best of {d})", .{ shown, baseline.ms_per_frame, if (baseline.header) |header| header.scenario.runs else 1 });
}

/// The header a baseline recorded now carries.
pub fn headerFor(session: *const Session, scenario: bench.Scenario, reason: []const u8) bench.Header {
    var result = bench.Header{ .machine = identity(session), .scenario = scenario, .reason = .init(reason) };
    var stamp: [32]u8 = undefined;
    result.recorded.set(utcStamp(session.io, &stamp));
    return result;
}

/// Now, in UTC, as ISO 8601 to the second: `2026-09-26T14:03:11Z`.
pub fn utcStamp(io: std.Io, buffer: *[32]u8) []const u8 {
    const millis = std.Io.Timestamp.now(io, .real).toMilliseconds();
    const seconds: u64 = @intCast(@max(0, @divFloor(millis, 1000)));
    const epoch_seconds = std.time.epoch.EpochSeconds{ .secs = seconds };
    const year_day = epoch_seconds.getEpochDay().calculateYearDay();
    const month_day = year_day.calculateMonthDay();
    const day_seconds = epoch_seconds.getDaySeconds();
    return std.fmt.bufPrint(buffer, "{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}Z", .{
        year_day.year,
        month_day.month.numeric(),
        month_day.day_index + 1,
        day_seconds.getHoursIntoDay(),
        day_seconds.getMinutesIntoHour(),
        day_seconds.getSecondsIntoMinute(),
    }) catch "";
}

// ─── The compare ─────────────────────────────────────────────────────────────

/// **Compare `measured` with `baseline` and fill the result's verdict**:
/// judge the baseline first (`bench.judge` — another machine gates the counts
/// only, another build or scenario is refused and compares nothing), then
/// run the ratio rule with the trust that verdict allows. `trust` is the
/// session's own (`Session.timingTrust`). The note is allocated with
/// `allocator`.
pub fn compareInto(
    allocator: Allocator,
    result: *api.BenchResult,
    measured: bench.Baseline,
    baseline: bench.Baseline,
    current: machine.Identity,
    scenario: bench.Scenario,
    trust: bench.TimingTrust,
) error{OutOfMemory}!void {
    const judgement = bench.judge(&baseline, &current, &scenario);
    var note: std.Io.Writer.Allocating = .init(allocator);
    defer note.deinit();
    bench.describeJudgement(&note.writer, judgement, &baseline, &current, &scenario) catch return error.OutOfMemory;
    result.baseline_note = try note.toOwnedSlice();
    result.baseline_ms_per_frame = baseline.ms_per_frame;
    result.baseline_allocations_per_frame = baseline.allocations_per_frame;
    result.baseline_script_blocks_per_frame = baseline.script_blocks_per_frame;
    result.baseline_draw_calls = baseline.draw_calls;
    result.verdict = switch (judgement.verdict) {
        .compared => .compared,
        .counts_only => .counts_only,
        .refused => .refused,
    };
    if (result.baseline_note.len != 0) log.warn("bench --compare: {s}", .{result.baseline_note});
    if (judgement.verdict == .refused) return;
    const comparison = bench.compareWith(measured, baseline, if (judgement.verdict == .counts_only) .untrusted_machine else trust);
    result.regressed = !comparison.ok;
    result.regression_ratio = comparison.worst_ratio;
    if (comparison.worst_system) |system| result.regressed_system = system.name();
    if (comparison.counter) |counter| result.regressed_counter = counter.name();
}

fn from(ctx: *anyopaque) *Session {
    return @ptrCast(@alignCast(ctx));
}

/// Log the detail of a failure (in the `ops` scope) and return its `api.Error`.
fn opsFail(comptime what: []const u8, detail: anytype, mapped: api.Error) api.Error {
    ops_log.err(what ++ ": {s}", .{detail});
    return mapped;
}

/// Free a `bench` result.
pub fn freeBenchResult(allocator: Allocator, result: api.BenchResult) void {
    if (result.systems.len != 0) allocator.free(result.systems);
    if (result.gpu) |gpu| gpu_times.free(allocator, gpu);
    if (result.baseline_note.len != 0) allocator.free(result.baseline_note);
    if (result.budgets.len != 0) budget_readings.free(allocator, result.budgets);
}

// ─── Bench ───────────────────────────────────────────────────────────

/// The `bench` op: `Session.ops()` calls it through the vtable.
pub fn opBench(ctx: *anyopaque, allocator: Allocator, request: api.BenchRequest) api.Error!api.BenchResult {
    const self = from(ctx);
    // Six hundred measured frames of a game that rumbles would buzz the
    // person's pad for ten seconds; the bench measures, it does not play.
    input_ops.silenceRumble(self);
    const device = self.haptics;
    self.haptics = null;
    defer self.haptics = device;
    // The baseline is read BEFORE anything is measured: a bad path fails
    // before a frame runs, and a baseline that recorded its scenario is
    // what a compare measures when the request leaves a part of it out
    // (docs/TESTING.md).
    const baseline_file: ?[]u8 = if (request.compare or request.write_baseline) try resolve(self, self.allocator, request) else null;
    defer if (baseline_file) |path| self.allocator.free(path);
    const baseline_shown = if (request.baseline.len == 0) bench_mod.baseline_path else request.baseline;
    const recorded: ?bench_mod.Baseline = if (request.compare) try read(self, self.allocator, baseline_file.?, baseline_shown) else null;
    const recorded_scenario: ?bench_mod.Scenario = if (recorded) |baseline| (if (baseline.header) |header| header.scenario else null) else null;
    if (request.compare and recorded == null) {
        ops_log.warn("bench --compare: no {s} in this project; nothing to compare against", .{baseline_shown});
    }
    const render_size: ?[2]u32 = if (request.render_width > 0 and request.render_height > 0)
        .{ request.render_width, request.render_height }
    else if (recorded_scenario) |scenario| (if (scenario.rendered()) .{ scenario.render_width, scenario.render_height } else null) else null;
    const runs: u32 = if (request.runs != 0) request.runs else if (recorded_scenario) |scenario| scenario.runs else 1;
    const frames: u32 = if (request.frames != 0) request.frames else if (recorded_scenario) |scenario| (if (scenario.frames != 0) scenario.frames else 600) else 600;
    // Bounded whoever chose them — a request, or a baseline file in a
    // project somebody cloned: every frame runs on the owner thread, and a
    // render past the GPU's limit aborts the process.
    if (runs > api.max_bench_runs) return opsFail("bench", "at most 20 runs", error.InvalidField);
    if (frames > api.max_bench_frames) return opsFail("bench", "at most 36000 frames", error.InvalidField);
    if (render_size) |size| if (size[0] > api.max_render_side or size[1] > api.max_render_side) {
        return opsFail("bench", "the render is at most 8192 pixels on a side (the GPU's texture limit)", error.InvalidField);
    };
    if (render_size != null) {
        const renderer = self.renderer orelse return opsFail("bench: rendering needs a renderer (the editor's, or `zigame bench --render`'s headless one)", "", error.NotSupported);
        if (renderer.vtable.renderFrame == null) return opsFail("bench: this renderer cannot draw an offscreen frame", "", error.NotSupported);
    }
    // The load is measured when the bench does one — a named scene, or
    // the default when nothing is open — and never forced: reloading the
    // editor's live world from disk would throw away unsaved edits. With
    // nothing open, a baseline's own scene is the one it measured.
    const load_clock = self.perfClock();
    const load_started = load_clock.now();
    var loaded = false;
    const recorded_scene: []const u8 = if (recorded_scenario) |scenario| scenario.scene.slice() else "";
    if (request.scene.len != 0) {
        try self.ops().loadScene(request.scene);
        loaded = true;
    } else if (self.scene_path == null and recorded_scene.len != 0) {
        try self.ops().loadScene(recorded_scene);
        loaded = true;
    }
    if (self.scene_path == null) {
        self.loadDefaultScene() catch {};
        loaded = true;
    }
    const load_ns = load_clock.now() - load_started;

    // A timeline was asked for: one record per measured frame, allocated
    // HERE, before the first frame, so the frames stay allocation-free
    // and measure what they measure without one (docs/TESTING.md → "A
    // timeline: the Chrome trace"). The path is checked first, by the rule
    // every output file follows.
    if (request.chrome_trace.len != 0 and !request.allow_outside_project) {
        if (!std.ascii.endsWithIgnoreCase(request.chrome_trace, ".json")) return opsFail("bench: chrome_trace must end in .json", request.chrome_trace, error.InvalidField);
        // Absolute is fine when it is inside the project; anywhere else is
        // the command line's alone. (No allocation: the bench counts them.)
        if (std.fs.path.isAbsolute(request.chrome_trace) and !transform_ops.underRoot(self.project.root, request.chrome_trace)) {
            return opsFail("bench: chrome_trace is outside the project", request.chrome_trace, error.IoFailed);
        }
    }
    const trace_path: ?[]u8 = if (request.chrome_trace.len == 0) null else harness.output_file.resolvePath(self.allocator, self.project.root, request.chrome_trace) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.PathEscapesProject => return opsFail("bench: chrome_trace climbs out of the project (give an absolute path)", request.chrome_trace, error.InvalidField),
    };
    defer if (trace_path) |path| self.allocator.free(path);
    // Not over a file that is not already a trace (project.json, a scene):
    // the tool runs without asking.
    if (trace_path) |path| if (!request.allow_outside_project and !transform_ops.isTraceOrMissing(self.io, path)) {
        return opsFail("bench: chrome_trace names a file that is not a Chrome trace", request.chrome_trace, error.InvalidField);
    };
    var timeline: ?harness.FrameSpans = if (trace_path == null) null else try harness.FrameSpans.init(self.host_allocator, frames);
    defer if (timeline) |*ring| ring.deinit(self.host_allocator);

    // A measurement is not a person's play: its frames neither fill the
    // overlay's graph nor raise a budget warning.
    const perf_enabled = self.perf.enabled;
    self.perf.enabled = false;
    defer self.perf.enabled = perf_enabled;
    // A bench measures every frame it was asked for; pause-on-error is a
    // person's switch for a person's session.
    const pausing = self.pause_on_error;
    self.pause_on_error = false;
    defer self.pause_on_error = pausing;
    // The bench's frames go on the bench's timeline or on none — never on
    // one a host attached for its own frames, which gets it back after.
    // With several runs the timeline is the FIRST run's.
    const host_timeline = self.timings.spans;
    defer self.timings.spans = host_timeline;
    // Each run is the whole scenario from a fresh Play; the timings keep
    // their best over the runs and the counts stay the first run's
    // (`bench.keepBest`).
    var measured: bench_mod.Baseline = .{};
    var worst_frame_ms: f64 = 0;
    var gpu_best: harness.gpu_timings.Timings = .{};
    // The times above are a wall clock's, so what other programs took of the
    // processor is in them. It is counted beside them, and the frame's budget
    // is held against the rest.
    var work: harness.WorkClock = .init(self.perfClock());
    defer work.deinit();
    self.work_clock = work.clock();
    defer self.work_clock = null;
    var others_ns_best: u64 = std.math.maxInt(u64);
    // What a frame of the best run takes for the budget: without that wait,
    // the CPU's for the graphics card, and what stood out. The first pictures
    // are drawn cold, and are no measure of the game (`harness/steady.zig`).
    var steady_best: budget_readings.Measured = .{ .tick_ms = std.math.inf(f64) };
    var run: u32 = 0;
    while (run < runs) : (run += 1) {
        try self.ops().setPlayState(.stopped);
        try self.ops().setPlayState(.playing);
        if (run == 0) if (render_size) |size| try firstPicture(self, size[0], size[1]);
        self.timings.reset();
        self.gpu_timings.reset();
        self.timings.spans = if (run == 0) (if (timeline) |*ring| ring else null) else null;
        var ticks: harness.steady.Running = .{};
        var draws: harness.steady.Running = .{};
        var pictures: harness.steady.Running = .{};
        const run_waited = work.waited();
        var remaining = frames;
        while (remaining > 0) : (remaining -= 1) {
            var encode: u64 = 0;
            var gpu: ?u64 = null;
            // Rendered BEFORE the tick, so every render is billed to a
            // measured frame (`noteRender` bills the next tick to close).
            if (render_size) |size| {
                const picture = try benchRender(self, size[0], size[1]);
                encode = picture.cpu_ns;
                gpu = picture.gpu_ns;
                draws.add(picture.cpu_ns);
                if (picture.gpu_ns) |ns| pictures.add(ns);
            }
            const waited_before = work.waited();
            const ticked_before = self.timings.frame_total_ns;
            tick_ops.tickSystems(self, Session.fixed_dt);
            // A level loaded in it has started the sum again.
            const ticked = self.timings.frame_total_ns -| ticked_before;
            const tick_work = ticked -| (work.waited() - waited_before);
            if (self.timings.frames != 0) ticks.add(tick_work);
            if (render_size != null) if (self.timings.spans) |ring| {
                if (ring.count > 0) {
                    const last = (ring.head + ring.count - 1) % ring.frames.len;
                    ring.frames[last].picture = .{
                        .tick_ns = tick_work,
                        .render_ns = self.render_stats.ns,
                        .encode_ns = encode,
                        .gpu_ns = gpu,
                        .triangles = self.render_stats.triangles,
                        .mesh_bytes = self.render_stats.mesh_bytes,
                        .texture_bytes = self.render_stats.texture_bytes,
                    };
                }
            };
        }
        others_ns_best = @min(others_ns_best, work.waited() - run_waited);
        steady_best.keepBest(.{ .tick_ms = ticks.meanMs() orelse 0, .draw_ms = draws.meanMs(), .gpu_ms = pictures.meanMs() });
        const this_run = bench_mod.toBaseline(&self.timings);
        if (run == 0) {
            measured = this_run;
            worst_frame_ms = self.timings.worstFrameMs();
            gpu_best = self.gpu_timings;
        } else {
            gpu_best.keepBest(&self.gpu_timings);
            bench_mod.keepBest(&measured, this_run);
            worst_frame_ms = @min(worst_frame_ms, self.timings.worstFrameMs());
        }
    }
    self.timings.spans = host_timeline;

    const systems = try allocator.alloc(api.BenchSystem, bench_mod.SystemTimings.systemCount());
    errdefer allocator.free(systems);
    inline for (@typeInfo(bench_mod.System).@"enum".field_names, 0..) |field_name, index| {
        systems[index] = .{ .name = field_name, .ms_per_frame = measured.systems[index] };
    }

    var result = api.BenchResult{
        .frames = frames,
        .ms_per_frame = measured.ms_per_frame,
        .worst_frame_ms = worst_frame_ms,
        .systems = systems,
        .entities = measured.entities,
        .draw_calls = measured.draw_calls,
        .allocations_per_frame = measured.allocations_per_frame,
        .script_blocks_per_frame = measured.script_blocks_per_frame orelse 0,
        .baseline_ms_per_frame = null,
        .regressed = false,
        .regression_ratio = 0,
        .regressed_system = "",
        .load_ms = if (loaded) @as(f64, @floatFromInt(@max(load_ns, 0))) / std.time.ns_per_ms else null,
        .render_ms_per_frame = if (render_size != null) measured.system(.render) else 0,
        .triangles = if (render_size != null) self.render_stats.triangles else 0,
        .texture_bytes = if (render_size != null) self.render_stats.texture_bytes else 0,
        .mesh_bytes = if (render_size != null) self.render_stats.mesh_bytes else 0,
        .effects = if (render_size != null) self.effects.costs else .{},
        .textures = if (render_size != null) self.render_stats.textures else null,
        .runs = runs,
        .other_programs_ms = eachOf(others_ns_best, frames),
    };
    errdefer if (result.baseline_note.len != 0) allocator.free(result.baseline_note);
    if (render_size != null) result.gpu = try gpu_times.collect(allocator, &gpu_best);
    errdefer if (result.gpu) |gpu| gpu_times.free(allocator, gpu);
    result.budgets = try budget_readings.collect(allocator, self, steady_best);
    errdefer budget_readings.free(allocator, result.budgets);

    // What was measured, as a baseline's header says it.
    const scenario = bench_mod.Scenario{
        .scene = .init(self.scene_path orelse ""),
        .frames = frames,
        .render_width = if (render_size) |size| size[0] else 0,
        .render_height = if (render_size) |size| size[1] else 0,
        .runs = runs,
    };
    if (recorded) |baseline| {
        try compareInto(allocator, &result, measured, baseline, identity(self), scenario, self.timingTrust());
    }
    if (request.write_baseline) {
        var to_write = measured;
        to_write.header = headerFor(self, scenario, request.reason);
        try write(self, self.allocator, baseline_file.?, baseline_shown, to_write);
    }
    if (timeline) |*ring| {
        harness.chrome_trace.writeFile(self.io, trace_path.?, ring, .{ .process_name = self.project.manifest().name }) catch |err| {
            return opsFail("bench: chrome trace write", @errorName(err), error.IoFailed);
        };
        result.chrome_trace = request.chrome_trace;
        ops_log.info("chrome trace written: {s} ({d} frames)", .{ request.chrome_trace, ring.count });
    }
    self.ops().setPlayState(.stopped) catch {};
    return result;
}

/// Milliseconds a frame, of what `frames` of them took together.
fn eachOf(ns: u64, frames: u32) f64 {
    return @as(f64, @floatFromInt(ns)) / @as(f64, @floatFromInt(frames)) / std.time.ns_per_ms;
}

/// The picture before the first that counts: a host warms up before it has the
/// scene, whose own shaders and textures are made for this one. In no number.
fn firstPicture(self: *Session, width: u32, height: u32) api.Error!void {
    const renderer = self.renderer orelse return error.NotSupported;
    procgen_ops.sync(self);
    _ = renderer.renderFrame(self, width, height) catch |err| {
        return opsFail("bench: render", @errorName(err), error.RenderFailed);
    };
    _ = perf_ops.takeScreensDrawn(self);
}

/// One offscreen frame for `bench --render`: timed on the session's clock
/// and billed like any host's render (`noteRender`). What it took of the CPU
/// before the wait for the graphics card, and of the card where it is timed.
fn benchRender(self: *Session, width: u32, height: u32) api.Error!struct { cpu_ns: u64, gpu_ns: ?u64 } {
    const renderer = self.renderer orelse return error.NotSupported;
    const clock = self.perfClock();
    const started = clock.now();
    procgen_ops.sync(self);
    var stats = renderer.renderFrame(self, width, height) catch |err| {
        return opsFail("bench: render", @errorName(err), error.RenderFailed);
    };
    const elapsed = clock.now() - started;
    stats.ns = @as(u64, @intCast(@max(elapsed, 0))) -| stats.aside_ns;
    self.noteRender(stats);
    return .{ .cpu_ns = stats.encode_ns orelse stats.ns, .gpu_ns = if (stats.gpu) |timed| timed.span_ns else null };
}

test {
    _ = @import("perf_baseline_tests.zig");
}
