//! The `zigame` subcommands for verifying a game: `check` (and the play tests it runs), `test`,
//! `events`, `bench`, `snapshot`. Split out of `commands.zig`, whose `execute` dispatches here;
//! each command opens a `Session`, calls an op or two, prints the result and exits.
const std = @import("std");
const args_mod = @import("args.zig");
const api = @import("../ops/api.zig");
const ops_mod = @import("../ops/ops.zig");
const Renderer = ops_mod.Renderer;
const commands = @import("commands.zig");
const command_session = @import("command_session.zig");
const play_commands = @import("play_commands.zig");
const harness = @import("../harness/harness.zig");
const headless = @import("../gpu/headless.zig");
const bench_ops = @import("../ops/bench_ops.zig");
const gpu_times = @import("../ops/gpu_times.zig");
const budget_readings = @import("../ops/budget_readings.zig");
const shell_word = @import("../util/shell_word.zig");
const standalone = @import("../runtime/standalone.zig");

const Session = ops_mod.Session;
const Invocation = args_mod.Invocation;
const Writer = std.Io.Writer;
const exit_ok = commands.exit_ok;
const exit_failure = commands.exit_failure;
const openSession = command_session.openSession;
const openLoaded = command_session.openLoaded;
const openLoadedWith = command_session.openLoadedWith;
const describeOpsError = command_session.describeOpsError;
const printDiagnostic = command_session.printDiagnostic;
const outputPath = command_session.outputPath;
const default_trace_path = play_commands.default_trace_path;
const output_file = harness.output_file;

/// `zigame snapshot <dir> ls` — what is in `snapshots/`, from the headers.
fn runSnapshotList(init: std.process.Init, invocation: Invocation, out: *Writer) !u8 {
    const session = (try openSession(init, invocation.dir.?, out)) orelse return exit_failure;
    defer session.deinit();
    const arena = init.arena.allocator();
    const list = session.ops().listSnapshots(arena) catch |err| return describeOpsError(err, out);
    defer Session.freeSnapshotSummaries(arena, list);
    if (list.len == 0) {
        try out.print("no snapshots in {s}/{s} yet (`zigame snapshot {f} <name>` writes one)\n", .{
            invocation.dir.?,
            Session.snapshot_dir,
            shell_word.of(invocation.dir.?),
        });
        return exit_ok;
    }
    for (list) |summary| {
        if (summary.reason.len != 0) {
            try out.print("  {s:<20} unreadable: {s}\n", .{ summary.name, summary.reason });
            continue;
        }
        try out.print("  {s:<20} frame {d:<8} digest {x:0>16}  {s}\n", .{
            summary.name,
            summary.frame,
            summary.digest,
            summary.scene,
        });
    }
    try out.print("{d} snapshot(s) in {s}/\n", .{ list.len, Session.snapshot_dir });
    return exit_ok;
}

/// `zigame check`.
pub fn runCheck(init: std.process.Init, invocation: Invocation, out: *Writer) !u8 {
    const session = (try openSession(init, invocation.dir.?, out)) orelse return exit_failure;
    defer session.deinit();
    const arena = init.arena.allocator();
    const result = try session.ops().check(arena);
    var errors: usize = 0;
    var warnings: usize = 0;
    for (result.diagnostics) |diagnostic| {
        if (diagnostic.severity == .err) errors += 1;
        if (diagnostic.severity == .warn) warnings += 1;
        try printDiagnostic(out, diagnostic);
    }

    // …and the project's own play tests, when it has any. `check` is what the
    // agent is told to run before it says "done", so it has to be the thing
    // that notices a broken GAME, not only a broken file (docs/TESTING.md).
    const tests = try runCheckTests(init, session, invocation.no_pictures, out);
    const failed_tests = if (tests) |run| run.failed else 0;
    if (tests) |run| try out.print("tests: {d} passed, {d} failed, {d} skipped\n", .{ run.passed, run.failed, run.skipped });
    const ok = result.ok and failed_tests == 0;
    try out.print("{s}: {d} errors, {d} warnings", .{ if (ok) "ok" else "failed", errors + failed_tests, warnings });
    // In the last line, which is the one that gets read.
    if (tests) |run| try run.writeNotLookedAt(", but ", out);
    try out.writeByte('\n');
    return if (ok) exit_ok else exit_failure;
}

/// Run the project's `tests/` as part of `check`, printing only the failures.
/// Null when the project has no tests directory (every project, at first).
fn runCheckTests(init: std.process.Init, session: *Session, no_pictures: bool, out: *Writer) !?api.TestRunResult {
    // As `zigame test` does: opened by the first test that asks for a picture, or the first script that takes a photo.
    var gpu: if (standalone.windowless) void else LateGpu = if (comptime standalone.windowless) {} else .{ .allocator = init.gpa, .root = session.project.root, .out = out };
    // Without the tests' pictures a script's photo is still taken, as in `runTests`.
    var camera = standalone.HeadlessCamera{ .host = session };
    defer camera.deinit();
    if (comptime standalone.windowless) {
        session.play_tests.late_renderer = .{ .ctx = out, .start = sayNoPictures };
    } else if (no_pictures) {
        camera.attach();
    } else {
        session.play_tests.late_renderer = .{ .ctx = &gpu, .start = LateGpu.start };
    }
    defer if (comptime !standalone.windowless) {
        session.setRenderer(null);
        gpu.deinit();
    };
    const arena = init.arena.allocator();
    if (session.scene_path == null) session.loadDefaultScene() catch return null;
    session.play_tests.allowHelpers(init.io);
    const result = session.ops().runTests(arena, .{ .make_golden = false }) catch |err| switch (err) {
        // No tests/ directory is not a failure: a project earns its tests.
        error.NotFound, error.NotSupported => return null,
        else => return err,
    };
    for (result.cases) |case| switch (case.outcome) {
        .passed => {},
        .failed => try printDiagnostic(out, .{
            .severity = .err,
            .message = try std.fmt.allocPrint(arena, "test \"{s}\" failed at frame {d}: {s}", .{ case.name, case.frame, case.message }),
            .path = try std.fmt.allocPrint(arena, "tests/{s}", .{case.file}),
        }),
        .skipped => try printDiagnostic(out, .{
            .severity = .info,
            .message = try std.fmt.allocPrint(arena, "test \"{s}\" is skipped: {s}", .{ case.name, case.message }),
            .path = try std.fmt.allocPrint(arena, "tests/{s}", .{case.file}),
        }),
    };
    return result;
}

/// `zigame-server check`, the first time a test or a script wants a picture: that
/// program has no graphics code, so the tests run without their pictures.
pub fn sayNoPictures(ctx: *anyopaque) ?Renderer {
    const out: *Writer = @ptrCast(@alignCast(ctx));
    out.writeAll("note: this program has no graphics, so it takes no pictures, and a test that asks about one is skipped (the full zigame looks at them: `zigame test`)\n") catch {};
    return null;
}

/// `zigame test`'s headless renderer, opened when a test first needs it.
const LateGpu = struct {
    allocator: std.mem.Allocator,
    root: []const u8,
    /// Where a machine with no GPU is told so; null says nothing (`--json`).
    out: ?*Writer,
    renderer: ?headless.SessionRenderer = null,

    fn start(ctx: *anyopaque) ?Renderer {
        const self: *LateGpu = @ptrCast(@alignCast(ctx));
        self.renderer = headless.SessionRenderer.init(self.allocator, self.root) catch {
            if (self.out) |out| out.writeAll("note: no graphics card here, so no pictures are taken, and a test that asks about one is skipped\n") catch {};
            return null;
        };
        return self.renderer.?.renderer();
    }

    fn deinit(self: *LateGpu) void {
        if (self.renderer) |*live| live.deinit();
    }
};

/// `zigame test <dir> [tests-dir]` — run the project's `tests/*.lua`.
pub fn runTests(init: std.process.Init, invocation: Invocation, out: *Writer) !u8 {
    const session = (try openLoadedWith(init, invocation.dir.?, out, .{ .trusted = !invocation.no_native })) orelse return exit_failure;
    defer session.deinit();
    const arena = init.arena.allocator();
    if (invocation.scene) |scene| session.ops().loadScene(scene) catch |err| return describeOpsError(err, out);
    session.play_tests.allowHelpers(init.io);

    // A test may take a screenshot or assert on pixels; without a GPU a test
    // that asks about a picture is skipped unless its logic fails, so a headless
    // CI runner still checks that half of it (docs/TESTING.md → "CI").
    // Started by the first test that asks for a picture: opening a GPU takes
    // longer than most suites run.
    var gpu: LateGpu = .{ .allocator = init.gpa, .root = session.project.root, .out = if (invocation.json) null else out };
    defer gpu.deinit();
    // `--no-pictures` is about what the tests look at. A script's photo is part of the
    // game: `check`, whose helpers are started so, takes it, and its answer may not
    // depend on which process plays the file.
    var camera = standalone.HeadlessCamera{ .host = session };
    defer camera.deinit();
    if (invocation.no_pictures) camera.attach() else session.play_tests.late_renderer = .{ .ctx = &gpu, .start = LateGpu.start };

    const request = api.TestRunRequest{
        .dir = if (invocation.rest().len > 0) invocation.rest()[0] else "tests",
        .filter = invocation.filter orelse "",
        .update_golden = invocation.update_golden,
        .make_golden = !invocation.no_new_golden,
    };
    const result = session.ops().runTests(arena, request) catch |err| switch (err) {
        error.NotFound => {
            try out.print("zigame: no {s}/ directory in {s}; a play test is a Lua file there (docs/TESTING.md)\n", .{ request.dir, invocation.dir.? });
            return exit_failure;
        },
        else => return describeOpsError(err, out),
    };
    if (invocation.junit) |path| try writeJUnit(init, session.project.root, path, result, out);
    if (invocation.json) {
        try writeTestJson(out, result);
        return if (result.ok()) exit_ok else exit_failure;
    }
    for (result.cases) |case| {
        switch (case.outcome) {
            .passed => try out.print("  ok   {s}  ({s}, {d:.0} ms)\n", .{ case.name, case.file, case.duration_ms }),
            .skipped => try out.print("  skip {s}  ({s})\n    {s}\n", .{ case.name, case.file, case.message }),
            .failed => {
                try out.print("  FAIL {s}  ({s})\n    {s}\n    at frame {d}\n", .{ case.name, case.file, case.message, case.frame });
                try printTailEvents(out, arena, case.events_json);
            },
        }
    }
    try out.print("{s}: {d} passed, {d} failed, {d} skipped in {d:.0} ms", .{
        if (result.ok()) "ok" else "failed",
        result.passed,
        result.failed,
        result.skipped,
        result.duration_ms,
    });
    try result.writeNotLookedAt(", but ", out);
    try out.writeByte('\n');
    return if (result.ok()) exit_ok else exit_failure;
}

/// The last events before a failure, indented under it. This is the difference
/// between "the assertion failed" and "the assertion failed and here is what
/// the game was doing".
fn printTailEvents(out: *Writer, arena: std.mem.Allocator, events_json: []const u8) !void {
    var parsed = std.json.parseFromSlice(std.json.Value, arena, events_json, .{}) catch return;
    defer parsed.deinit();
    if (parsed.value != .array) return;
    const items = parsed.value.array.items;
    if (items.len == 0) return;
    try out.print("    last {d} events:\n", .{items.len});
    for (items) |item| {
        if (item != .object) continue;
        const object = item.object;
        const frame = output_file.jsonFrame(object);
        const kind = if (object.get("kind")) |value| (if (value == .string) value.string else "?") else "?";
        const name = if (object.get("name")) |value| (if (value == .string) value.string else "") else "";
        try out.print("      {d:>6}  {s}  {s}\n", .{ frame, kind, name });
    }
}

fn writeTestJson(out: *Writer, result: api.TestRunResult) !void {
    var json: std.json.Stringify = .{ .writer = out, .options = .{ .whitespace = .indent_2 } };
    try json.beginObject();
    try json.objectField("ok");
    try json.write(result.ok());
    try json.objectField("passed");
    try json.write(result.passed);
    try json.objectField("failed");
    try json.write(result.failed);
    try json.objectField("skipped");
    try json.write(result.skipped);
    try json.objectField("not_looked_at");
    try json.write(result.notLookedAt());
    try json.objectField("duration_ms");
    try json.write(result.duration_ms);
    try json.objectField("cases");
    try json.beginArray();
    for (result.cases) |case| {
        try json.beginObject();
        try json.objectField("name");
        try json.write(case.name);
        try json.objectField("file");
        try json.write(case.file);
        try json.objectField("outcome");
        try json.write(@tagName(case.outcome));
        try json.objectField("duration_ms");
        try json.write(case.duration_ms);
        try json.objectField("message");
        try json.write(case.message);
        try json.objectField("frame");
        try json.write(case.frame);
        try json.objectField("events");
        try json.print("{s}", .{case.events_json});
        try json.endObject();
    }
    try json.endArray();
    try json.endObject();
    try out.writeByte('\n');
}

/// A JUnit XML report, so any CI that understands tests understands ours.
fn writeJUnit(init: std.process.Init, project_root: []const u8, relative: []const u8, result: api.TestRunResult, out: *Writer) !void {
    const arena = init.arena.allocator();
    var document: std.Io.Writer.Allocating = .init(arena);
    defer document.deinit();
    const writer = &document.writer;
    try writer.print(
        "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n<testsuites tests=\"{d}\" failures=\"{d}\" skipped=\"{d}\" time=\"{d:.3}\">\n  <testsuite name=\"zigame\" tests=\"{d}\" failures=\"{d}\" skipped=\"{d}\">\n",
        .{
            result.passed + result.failed + result.skipped,
            result.failed,
            result.skipped,
            result.duration_ms / 1000,
            result.passed + result.failed + result.skipped,
            result.failed,
            result.skipped,
        },
    );
    for (result.cases) |case| {
        try writer.print("    <testcase classname=\"{f}\" name=\"{f}\" time=\"{d:.3}\">", .{
            escapeXml(case.file),
            escapeXml(case.name),
            case.duration_ms / 1000,
        });
        switch (case.outcome) {
            .passed => {},
            .skipped => try writer.print("<skipped message=\"{f}\"/>", .{escapeXml(case.message)}),
            .failed => try writer.print("<failure message=\"{f}\">frame {d}</failure>", .{ escapeXml(case.message), case.frame }),
        }
        try writer.writeAll("</testcase>\n");
    }
    try writer.writeAll("  </testsuite>\n</testsuites>\n");

    const path = if (std.fs.path.isAbsolute(relative))
        try arena.dupe(u8, relative)
    else
        try std.fs.path.join(arena, &.{ project_root, relative });
    const cwd = std.Io.Dir.cwd();
    if (std.fs.path.dirname(path)) |dir| try cwd.createDirPath(init.io, dir);
    try cwd.writeFile(init.io, .{ .sub_path = path, .data = document.written() });
    try out.print("junit: {s}\n", .{path});
}

/// The five characters XML cannot hold literally, as a `{f}` formatter.
const XmlEscape = struct {
    text: []const u8,

    pub fn format(self: XmlEscape, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        for (self.text) |byte| switch (byte) {
            '&' => try writer.writeAll("&amp;"),
            '<' => try writer.writeAll("&lt;"),
            '>' => try writer.writeAll("&gt;"),
            '"' => try writer.writeAll("&quot;"),
            '\'' => try writer.writeAll("&apos;"),
            else => try writer.writeByte(byte),
        };
    }
};

fn escapeXml(text: []const u8) XmlEscape {
    return .{ .text = text };
}

/// `zigame events <dir>` — the trace the last run left behind.
pub fn runEvents(init: std.process.Init, invocation: Invocation, out: *Writer) !u8 {
    const dir = invocation.dir.?;
    const arena = init.arena.allocator();
    const relative = invocation.trace orelse default_trace_path;
    // The file `run --trace` wrote, found by the same rule it was written by.
    const path = (try outputPath(arena, dir, "--trace", relative, out)) orelse return exit_failure;
    const text = std.Io.Dir.cwd().readFileAlloc(init.io, path, arena, .limited(64 * 1024 * 1024)) catch |err| switch (err) {
        error.FileNotFound => {
            try out.print("zigame: no event trace at {s}. Run the game first (`zigame run {f} --headless --seconds 2`), or read the live trace over MCP.\n", .{ path, shell_word.of(dir) });
            return exit_failure;
        },
        else => return err,
    };

    var shown: usize = 0;
    const wanted = invocation.max orelse 100;
    const kept = try output_file.traceRows(arena, text, .{ .since = invocation.since, .kind = invocation.kind, .entity = invocation.entity });
    // Newest wins when there are more matches than asked for.
    const start = if (kept.len > wanted) kept.len - wanted else 0;
    for (kept[start..]) |line| {
        if (invocation.json) {
            try out.print("{s}\n", .{line});
        } else {
            try printEventLine(out, arena, line);
        }
        shown += 1;
    }
    if (!invocation.json) try out.print("{d} of {d} events ({s})\n", .{ shown, kept.len, path });
    return exit_ok;
}

fn printEventLine(out: *Writer, arena: std.mem.Allocator, line: []const u8) !void {
    var parsed = std.json.parseFromSlice(std.json.Value, arena, line, .{}) catch return;
    defer parsed.deinit();
    if (parsed.value != .object) return;
    const object = parsed.value.object;
    const frame = output_file.jsonFrame(object);
    const kind = if (object.get("kind")) |value| (if (value == .string) value.string else "?") else "?";
    const name = if (object.get("name")) |value| (if (value == .string) value.string else "") else "";
    const entity = if (object.get("entity")) |value| (if (value == .integer) value.integer else -1) else -1;
    try out.print("{d:>6}  {s:<16}", .{ frame, kind });
    if (entity >= 0) {
        try out.print("  {d} \"{s}\"", .{ @as(u64, @intCast(entity)), name });
    } else {
        try out.writeAll("  -");
    }
    if (object.get("detail")) |detail| {
        if (detail == .object and detail.object.count() > 0) {
            const text = std.json.Stringify.valueAlloc(arena, detail, .{}) catch "";
            try out.print("  {s}", .{text});
        }
    }
    try out.writeByte('\n');
}

/// `zigame bench <dir>` — frame time by system, headless.
///
/// The session is opened WITHOUT a scene: the op loads the one it benches
/// (`--scene`, else the default — or the baseline's) and answers how long
/// that took, and the open itself is timed here — together they are "how
/// long a project takes to load" (docs/TESTING.md → "Targets"). `--render
/// WxH` hands the session a headless renderer and renders every measured
/// frame; so does comparing against a baseline that rendered.
///
/// With a baseline in play (`--compare`, `--write-baseline`) the session is
/// told which GPU this machine renders on, so the header says it and a
/// compare can tell another machine (docs/TESTING.md).
pub fn runBench(init: std.process.Init, invocation: Invocation, out: *Writer) !u8 {
    const open_started: std.Io.Timestamp = .now(init.io, .awake);
    const session = (try openSession(init, invocation.dir.?, out)) orelse return exit_failure;
    defer session.deinit();
    const open_ms: f64 = @as(f64, @floatFromInt(open_started.durationTo(.now(init.io, .awake)).toNanoseconds())) / std.time.ns_per_ms;
    const arena = init.arena.allocator();
    const uses_baseline = invocation.compare or invocation.write_baseline;
    // The op refuses a path out of the project too; saying so here names the flag.
    const baseline_file: ?[]const u8 = if (invocation.baseline) |path|
        (try outputPath(arena, session.project.root, "--baseline", path, out)) orelse return exit_failure
    else
        null;
    // A baseline that rendered is measured rendered: the op adopts its size,
    // and it needs a renderer to.
    const render_size: ?[2]u32 = if (invocation.render_width) |width|
        .{ width, invocation.render_height.? }
    else if (invocation.compare) baselineRenderSize(init, arena, session.project.root, baseline_file) else null;
    var renderer: ?headless.SessionRenderer = null;
    defer if (renderer) |*live| live.deinit();
    if (render_size != null) {
        renderer = headless.SessionRenderer.init(init.gpa, session.project.root) catch |err| {
            try out.print("zigame: no GPU for --render ({s})\n", .{@errorName(err)});
            return exit_failure;
        };
        // As the game window does: the pipelines a player's frames go through.
        renderer.?.world.warmUp();
        // A test switch: every shadow map drawn whole, every frame, for what
        // keeping them saves (docs/RENDERING.md → "Kept shadow maps").
        if (std.c.getenv("ZIGAME_TEST_SHADOWS")) |raw| if (std.mem.eql(u8, std.mem.span(raw), "whole")) {
            renderer.?.world.keep_shadow_maps = false;
        };
        session.setRenderer(renderer.?.renderer());
    }
    if (uses_baseline) {
        var name_buffer: [128]u8 = undefined;
        var driver_buffer: [128]u8 = undefined;
        if (renderer) |*live| {
            const adapter = headless.describeAdapter(live.device.adapter, &name_buffer, &driver_buffer);
            session.setHostGpu(adapter.name, adapter.driver);
        } else if (headless.HeadlessDevice.init()) |probe| {
            // Only to ask which GPU this is: a headless bench renders nothing.
            var device = probe;
            defer device.deinit();
            const adapter = headless.describeAdapter(device.adapter, &name_buffer, &driver_buffer);
            session.setHostGpu(adapter.name, adapter.driver);
        } else |_| {}
    }
    // The test switch (`bench_ops.Slowdown`): one system waits on purpose, so
    // the perf gate can be watched failing. Said out loud, every time.
    if (std.c.getenv(bench_ops.slowdown_variable)) |raw| {
        const text = std.mem.span(raw);
        const slowdown = bench_ops.parseSlowdown(text) catch {
            try out.print("zigame: {s}={s} is not <system>:<milliseconds> (physics, behaviours, scripts, animation, particles, audio or ui)\n", .{ bench_ops.slowdown_variable, text });
            return exit_failure;
        };
        session.test_slowdown = slowdown;
        // On stderr, so `--json` stays JSON and the switch is still said.
        std.log.scoped(.bench).warn("{s} is set: {s} waits {d:.3} ms every frame (a test switch)", .{ bench_ops.slowdown_variable, slowdown.system.name(), @as(f64, @floatFromInt(slowdown.ns)) / std.time.ns_per_ms });
    }
    if (invocation.chrome_trace) |path| {
        _ = (try outputPath(arena, session.project.root, "--chrome-trace", path, out)) orelse return exit_failure;
    }
    const result = session.ops().bench(arena, .{
        .scene = invocation.scene orelse "",
        .frames = invocation.frames orelse 0,
        .compare = invocation.compare,
        .write_baseline = invocation.write_baseline,
        .baseline = invocation.baseline orelse "",
        .runs = invocation.runs orelse 0,
        .reason = invocation.reason orelse "",
        .chrome_trace = invocation.chrome_trace orelse "",
        // `--chrome-trace` and `--baseline` are the person's own paths:
        // anywhere, any name.
        .allow_outside_project = true,
        .render_width = invocation.render_width orelse 0,
        .render_height = invocation.render_height orelse 0,
    }) catch |err| return describeOpsError(err, out);
    const refused = result.verdict == .refused;
    // What a player waits for per frame: the tick plus the render billed to it.
    const cost_ms = result.ms_per_frame + result.render_ms_per_frame;
    // Where the timeline went, spelled the way the person can open it.
    const timeline: ?[]const u8 = if (result.chrome_trace.len == 0) null else try harness.output_file.resolvePath(arena, session.project.root, result.chrome_trace);

    if (invocation.json) {
        var json: std.json.Stringify = .{ .writer = out, .options = .{ .whitespace = .indent_2 } };
        try json.beginObject();
        try json.objectField("frames");
        try json.write(result.frames);
        try json.objectField("ms_per_frame");
        try json.write(result.ms_per_frame);
        try json.objectField("worst_frame_ms");
        try json.write(result.worst_frame_ms);
        if (budget_readings.heldUp(&result)) {
            try json.objectField("other_programs_ms");
            try json.write(result.other_programs_ms);
        }
        try json.objectField("entities");
        try json.write(result.entities);
        try json.objectField("allocations_per_frame");
        try json.write(result.allocations_per_frame);
        try json.objectField("script_blocks_per_frame");
        try json.write(result.script_blocks_per_frame);
        try json.objectField("draw_calls");
        try json.write(result.draw_calls);
        try json.objectField("triangles");
        try json.write(result.triangles);
        try json.objectField("gpu_texture_bytes");
        try json.write(result.texture_bytes);
        try json.objectField("gpu_mesh_bytes");
        try json.write(result.mesh_bytes);
        try json.objectField("textures");
        try json.write(result.textures);
        try json.objectField("open_ms");
        try json.write(open_ms);
        try json.objectField("load_ms");
        try json.write(result.load_ms);
        try json.objectField("render_ms_per_frame");
        try json.write(result.render_ms_per_frame);
        try gpu_times.writeField(&json, result.gpu);
        try result.effects.writeField(&json);
        try json.objectField("fps");
        try json.write(if (cost_ms > 0) 1000 / cost_ms else 0);
        try json.objectField("systems");
        try json.beginObject();
        for (result.systems) |system| {
            try json.objectField(system.name);
            try json.write(system.ms_per_frame);
        }
        try json.endObject();
        try json.objectField("regressed");
        try json.write(result.regressed);
        try json.objectField("runs");
        try json.write(result.runs);
        if (result.baseline_ms_per_frame) |baseline| {
            try json.objectField("baseline_ms_per_frame");
            try json.write(baseline);
            try json.objectField("baseline_allocations_per_frame");
            try json.write(result.baseline_allocations_per_frame);
            try json.objectField("baseline_script_blocks_per_frame");
            try json.write(result.baseline_script_blocks_per_frame);
            try json.objectField("regression_ratio");
            try json.write(result.regression_ratio);
            try json.objectField("regressed_system");
            try json.write(result.regressed_system);
            try json.objectField("regressed_counter");
            try json.write(result.regressed_counter);
        }
        if (result.verdict) |verdict| {
            try json.objectField("verdict");
            try json.write(@tagName(verdict));
            try json.objectField("note");
            try json.write(result.baseline_note);
        }
        if (timeline) |path| {
            try json.objectField("chrome_trace");
            try json.write(path);
        }
        try budget_readings.writeField(&json, result.budgets);
        try json.endObject();
        try out.writeByte('\n');
    } else {
        try out.print("{d} frames, {d} entities\n  {d:.3} ms/frame ({d:.1} fps), worst {d:.3} ms\n", .{
            result.frames,
            result.entities,
            cost_ms,
            if (cost_ms > 0) 1000 / cost_ms else 0,
            result.worst_frame_ms,
        });
        if (budget_readings.heldUp(&result)) try out.print("  a busy computer: other programs had the processor for {d:.3} ms of each frame, and the times here have that in them\n", .{result.other_programs_ms});
        if (result.load_ms) |load_ms| {
            try out.print("  load         {d:.1} ms (open {d:.1} ms + scene {d:.1} ms)\n", .{ open_ms + load_ms, open_ms, load_ms });
        }
        if (invocation.render_width) |width| {
            try out.print("  rendered     {d}x{d}: {d} draw calls, {d} triangles\n", .{ width, invocation.render_height.?, result.draw_calls, result.triangles });
            try out.print("  GPU memory   {d:.1} MB textures, {d:.1} MB meshes\n", .{ @as(f64, @floatFromInt(result.texture_bytes)) / 1e6, @as(f64, @floatFromInt(result.mesh_bytes)) / 1e6 });
            if (result.textures) |textures| try textures.print(out);
        }
        for (result.systems) |system| {
            try out.print("  {s:<12} {d:.3} ms\n", .{ system.name, system.ms_per_frame });
        }
        if (result.gpu) |gpu| {
            try out.writeAll("  GPU          ");
            try gpu_times.writeTime(out, 0, gpu.ms_per_frame, gpu.best_ms);
            try out.print(", {d} passes\n", .{gpu.pass_count});
            for (gpu.passes) |pass| {
                try out.print("    {s:<22} ", .{pass.name});
                try gpu_times.writeTime(out, 7, pass.ms_per_frame, pass.best_ms);
                if (pass.passes > 1) try out.print(", {d} passes", .{pass.passes});
                if (pass.pixels > 0) try out.print(", {d:.2} M pixels", .{@as(f64, @floatFromInt(pass.pixels)) / 1e6});
                if (pass.vertices > 0) try out.print(", {d:.2} M vertices", .{@as(f64, @floatFromInt(pass.vertices)) / 1e6});
                try out.writeByte('\n');
            }
        } else if (invocation.render_width != null) {
            try out.writeAll("  GPU          this GPU cannot time its passes\n");
        }
        if (result.effects.any()) {
            try out.writeAll("  ");
            try result.effects.write(out);
            try out.print(" ({d:.1} M pixels, {d:.0} particles, {d:.0} k cells of air)\n", .{ result.effects.work.pixels / 1e6, result.effects.work.particles, result.effects.work.cells / 1e3 });
        }
        try out.print("  allocations  {d:.1} per frame\n", .{result.allocations_per_frame});
        try out.print("  script mem   {d:.1} blocks per frame\n", .{result.script_blocks_per_frame});
        if (result.runs > 1) try out.print("  runs         {d} (each timing its best)\n", .{result.runs});
        if (result.baseline_ms_per_frame) |baseline| {
            try out.print("  baseline     {d:.3} ms/frame, {d:.1} allocations per frame\n", .{ baseline, result.baseline_allocations_per_frame orelse 0 });
            if (result.baseline_note.len != 0) try out.print("  {s}\n", .{result.baseline_note});
            if (result.regressed_counter.len != 0) {
                // A count grew: exact on every machine, so it is never noise.
                if (std.mem.eql(u8, result.regressed_counter, "draw_calls")) {
                    try out.print("REGRESSION: draw calls went from {d} to {d}\n", .{ result.baseline_draw_calls orelse 0, result.draw_calls });
                } else if (std.mem.eql(u8, result.regressed_counter, "script_blocks")) {
                    try out.print("REGRESSION: script memory went from {d:.1} blocks a frame to {d:.1}\n", .{ result.baseline_script_blocks_per_frame orelse 0, result.script_blocks_per_frame });
                } else {
                    try out.print("REGRESSION: allocations per frame went from {d:.1} to {d:.1}\n", .{ result.baseline_allocations_per_frame orelse 0, result.allocations_per_frame });
                }
            }
            if (result.regressed and result.regression_ratio > 0) {
                const which = if (result.regressed_system.len != 0) result.regressed_system else "the frame";
                try out.print("REGRESSION: {s} is {d:.0}% slower than the baseline\n", .{ which, result.regression_ratio * 100 });
            }
        }
        if (timeline) |path| try out.print("  timeline     {s} (open it in https://ui.perfetto.dev)\n", .{path});
        try budget_readings.writeText(out, result.budgets);
    }
    return if (result.regressed or refused) exit_failure else exit_ok;
}

/// The render size a baseline recorded, when it rendered — so a compare
/// against it can hand the session the renderer the op will need. Null for
/// no baseline, one that rendered nothing, or one that cannot be read (the
/// op says why).
fn baselineRenderSize(init: std.process.Init, arena: std.mem.Allocator, project_root: []const u8, named: ?[]const u8) ?[2]u32 {
    const absolute = named orelse (std.fs.path.join(arena, &.{ project_root, harness.bench.baseline_path }) catch return null);
    const text = std.Io.Dir.cwd().readFileAlloc(init.io, absolute, arena, .limited(1024 * 1024)) catch return null;
    const baseline = harness.bench.parseBaseline(arena, text) catch return null;
    const header = baseline.header orelse return null;
    if (!header.scenario.rendered()) return null;
    return .{ header.scenario.render_width, header.scenario.render_height };
}

/// `zigame snapshot <dir> <name>` — save the world for a test to start from,
/// and `zigame snapshot <dir> ls` — list the ones already written. `ls` is a
/// reserved name here for the same reason `scene <dir> ls` is a verb: a list is
/// what you want far more often than a snapshot called "ls".
pub fn runSnapshot(init: std.process.Init, invocation: Invocation, out: *Writer) !u8 {
    if (std.mem.eql(u8, invocation.rest()[0], "ls")) return runSnapshotList(init, invocation, out);
    const session = (try openLoaded(init, invocation.dir.?, out)) orelse return exit_failure;
    defer session.deinit();
    const name = invocation.rest()[0];
    session.ops().snapshot(.{ .name = name }) catch |err| return describeOpsError(err, out);
    try out.print("snapshots/{s}.json\n", .{name});
    return exit_ok;
}
