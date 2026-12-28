//! The `zigame` subcommands for playing a project: `zigame run` (a window, headless, recording, a
//! replay, watching one), and the snapshots and replays it lists. Split out of `commands.zig`,
//! whose `execute` dispatches here; each command opens a `Session`, calls an op or two, prints the
//! result and exits.
const std = @import("std");
const args_mod = @import("args.zig");
const ops_mod = @import("../ops/ops.zig");
const frame_history_ops = @import("../ops/frame_history_ops.zig");
const commands = @import("commands.zig");
const command_session = @import("command_session.zig");
const harness = @import("../harness/harness.zig");
const language_ops = @import("../ops/language_ops.zig");
const standalone = @import("../runtime/standalone.zig");
const replay_engine = @import("../ops/replay_engine.zig");
const engine_handover = @import("engine_handover.zig");
const engine_start = @import("../package/engine_store_start.zig");
const shell_word = @import("../util/shell_word.zig");

const Session = ops_mod.Session;
const Invocation = args_mod.Invocation;
const Writer = std.Io.Writer;
const exit_ok = commands.exit_ok;
const exit_failure = commands.exit_failure;
const exit_usage = commands.exit_usage;
const openSession = command_session.openSession;
const audibleOptions = command_session.audibleOptions;
const openSceneWith = command_session.openSceneWith;
const describeOpsError = command_session.describeOpsError;
const outputPath = command_session.outputPath;
const recordingPath = command_session.recordingPath;
const version = commands.version;

/// `zigame run <dir>`: the project standalone — its own window, the shared
/// world renderer on the scene's camera and the same key feed as the editor
/// preview, with no editor, no agent and no MCP server. `--headless` keeps the
/// windowless 60 Hz loop for CI; `--seconds N` stops after N simulated seconds.
/// The loop itself is `runtime/standalone.zig` so `zigame build` can reuse it.
pub fn runPlay(init: std.process.Init, invocation: Invocation, out: *Writer) !u8 {
    // A window is heard; `--headless` and `--replay` are not (`audible`).
    const session = (try openSceneWith(init, invocation.dir.?, out, audibleOptions(invocation))) orelse return exit_failure;
    defer session.deinit();
    const arena = init.arena.allocator();

    // Every output path is checked BEFORE the run, by the one rule
    // (docs/TESTING.md -> "Where output files go"): a recording lost to a typo
    // after ten minutes of play is the worst time to find out.
    const record_path: ?[]const u8 = if (invocation.record) |path|
        (try recordingPath(arena, init.io, session.project.root, path, out)) orelse return exit_failure
    else
        null;
    const timeline_path: ?[]const u8 = if (invocation.chrome_trace) |path|
        (try outputPath(arena, session.project.root, "--chrome-trace", path, out)) orelse return exit_failure
    else
        null;

    // The event trace goes to a file on every run, so `zigame events` has
    // something to read afterwards (docs/TESTING.md -> "Event trace").
    const trace_path = invocation.trace orelse default_trace_path;
    const trace: ?*TraceFile = TraceFile.open(init.gpa, init.io, session.project.root, trace_path) catch |err| blk: {
        try out.print("note: no event trace ({s}); {s} was not written\n", .{ @errorName(err), trace_path });
        break :blk null;
    };
    defer if (trace) |live| {
        session.event_log.finishRuns();
        session.event_log.sink = null;
        live.close(init.gpa);
    };
    if (trace) |live| session.event_log.sink = live.sink();

    // `--watch`: the recording plays in THIS session's window, in real time,
    // and ends with the final digest the headless re-run prints for the same
    // file (docs/RENDERING.md -> "Smooth motion").
    if (invocation.watch) {
        const replay_path = invocation.replay orelse {
            try out.writeAll("zigame: --watch plays a recording in the window: name it with --replay <file>\n");
            return exit_failure;
        };
        if (invocation.headless) {
            try out.writeAll("zigame: --watch plays a recording in the window; --replay without it re-runs it headless\n");
            return exit_failure;
        }
        return runWatch(init, invocation, session, replay_path, out);
    }

    // A replay is a re-run, not a play session: it is always headless and
    // always ends, because its whole job is to be compared with another run.
    if (invocation.replay) |replay_path| {
        // …in a SECOND session (the `replay` op), whose frames this one never
        // sees; `bench` is the timeline of a headless run.
        if (timeline_path != null) try out.writeAll("note: --chrome-trace is not taken on a --replay (it re-runs in a second session); `zigame bench --chrome-trace` times a headless run\n");
        return runReplay(init, invocation, session, replay_path, out);
    }

    // The timeline: a ring sized for the run, allocated before the first
    // frame so the frames stay allocation-free (docs/TESTING.md -> "A
    // timeline: the Chrome trace"). A Stop or a scene load in the middle keeps
    // it; a run longer than the ring keeps its newest frames.
    var timeline: ?harness.FrameSpans = if (timeline_path == null) null else try harness.FrameSpans.init(init.gpa, harness.chrome_trace.capacityFor(invocation.seconds));
    defer if (timeline) |*ring| ring.deinit(init.gpa);
    if (timeline) |*ring| session.timings.spans = ring;
    defer session.timings.spans = null;

    var recording: ?harness.Replay = null;
    if (invocation.record) |_| {
        recording = harness.Replay.init(init.gpa, .{
            .project = session.project.manifest().name,
            .project_hash = harness.replay.hashProject(init.io, session.project.root, session.project.defaultScenePath()),
            .scene = session.project.defaultScenePath(),
            .seed = session.seed,
            .step = ops_mod.Session.fixed_dt,
            .engine = version,
            .actions = true,
        }) catch null;
        if (recording) |*live| session.recorder = live;
    }
    defer if (recording) |*live| live.deinit();

    if (invocation.language) |text| {
        const held = language_ops.heldOf(session, "run", text) catch |err| return describeOpsError(err, out);
        _ = language_ops.hold(session, held);
    }

    const options = standalone.Options{
        .allocator = init.gpa,
        .io = init.io,
        .project_dir = session.project.root,
        .headless = invocation.headless,
        .seconds = invocation.seconds,
        .width = invocation.width,
        .height = invocation.height,
    };
    if (options.headless) {
        try out.print("playing {s} headless at 60 Hz ({d} entities); Ctrl+C to stop\n", .{ session.project.manifest().name, session.world.entityCount() });
    }
    try out.flush();
    try session.keepFrames();
    const summary = standalone.runSession(session, options) catch |err| switch (err) {
        error.WindowCreate, error.DeviceCreate => {
            try out.print("zigame: no window for {s} ({s}); run it with --headless\n", .{ invocation.dir.?, @errorName(err) });
            return exit_failure;
        },
        else => return err,
    };
    try out.print("played {d:.2} s of {s} ({d} steps, {d} frames)\n", .{
        summary.simulated_seconds,
        session.project.manifest().name,
        summary.steps,
        summary.frames,
    });
    try frame_history_ops.sayStutters(session, arena, out);
    if (record_path) |path| {
        session.recorder = null;
        if (recording) |*live| {
            live.addDigest(session.frame, session.stateDigest()) catch {};
            try writeReplayFile(init, path, live, out);
            if (frame_history_ops.besideRecording(session, arena, path) catch null) |beside| {
                try std.Io.Dir.cwd().writeFile(init.io, .{ .sub_path = beside.path, .data = beside.text });
                const written = try std.Io.Dir.cwd().realPathFileAlloc(init.io, beside.path, arena);
                if (std.mem.startsWith(u8, written, session.project.root)) try frame_history_ops.leaveOut(session, arena);
                try out.print("what its frames took is in {s}\n", .{beside.path});
            }
        }
    }
    if (timeline) |*ring| {
        session.timings.spans = null;
        try harness.chrome_trace.writeFile(init.io, timeline_path.?, ring, .{ .process_name = session.project.manifest().name });
        try out.print("timeline of {d} frames ({d} dropped) to {s} (open it in https://ui.perfetto.dev)\n", .{ ring.count, ring.dropped, timeline_path.? });
    }
    return exit_ok;
}

/// `zigame run <dir> --replay <file>`: re-run a recording headless, injecting
/// each row on its frame. This is the bug-report loop — the same input, the
/// same seed, the same fixed step, so the same digests unless something really
/// changed. It is **one call to the `replay` op**, which runs it in a second
/// session; the session this command opened is only the door to the project.
/// A recording another zigame made is that version's to play when it is on
/// this computer, unless `--this-engine` says otherwise (the op says who did).
fn runReplay(init: std.process.Init, invocation: Invocation, session: *Session, replay_path: []const u8, out: *Writer) !u8 {
    var camera = standalone.HeadlessCamera{ .host = session };
    camera.attach();
    defer camera.deinit();
    const arena = init.arena.allocator();
    const result = session.ops().replay(arena, .{
        .path = replay_path,
        // `--replay` is the person's own path: anywhere.
        .allow_outside_project = true,
        .until = invocation.until,
        .digests = invocation.digest,
        .this_engine = engine_handover.asksForThisEngine(invocation, init.environ_map),
    }) catch |err| switch (err) {
        error.NotFound => {
            try out.print("zigame: no replay at {s} (a relative path is resolved against the project)\n", .{replay_path});
            return exit_failure;
        },
        error.InvalidJson => {
            try out.print("zigame: {s} is not a replay this engine reads (see the log above)\n", .{replay_path});
            return exit_failure;
        },
        else => return describeOpsError(err, out),
    };
    defer Session.freeReplayResult(arena, result);

    if (result.project_changed) {
        try out.writeAll("note: this replay was recorded against different project bytes; it may not reproduce\n");
    }
    if (result.skipped_inputs != 0) {
        try out.print("note: {d} row(s) could not be injected; the log names each one\n", .{result.skipped_inputs});
    }
    if (invocation.digest) {
        for (result.digests, 0..) |digest, frame| try out.print("{d} {x:0>16}\n", .{ frame, digest });
    }
    if (result.diverged_frame) |where| {
        try out.print("frame {d}: digest {x:0>16}, the recording says {x:0>16}\n", .{
            where,
            result.diverged_digest orelse 0,
            result.expected_digest orelse 0,
        });
    }
    try out.print("replayed {d} frames of {s}; final digest {x:0>16}\n", .{ result.frames, replay_path, result.final_digest });
    if (result.note.len != 0) try out.print("note: {s}\n", .{result.note});
    if (result.diverged_frame) |where| {
        try out.print("DIVERGED at frame {d}: this run is not the recorded one\n", .{where});
        return exit_failure;
    }
    return exit_ok;
}

/// `zigame run <dir> --replay <file> --watch`: the recording played in the
/// game window, in real time, in this session (`standalone.Options.watch`) —
/// what a person sees of a bug report. It ends after the recording's last
/// frame with the same final digest `--replay` alone prints, so a watched run
/// is checked against the headless one by comparing two numbers. A recording
/// another zigame made plays in that version's window, on a copy of the
/// project, when it is on this computer (`replay_engine.zig`).
fn runWatch(init: std.process.Init, invocation: Invocation, session: *Session, replay_path: []const u8, out: *Writer) !u8 {
    const arena = init.arena.allocator();
    // `--replay` is the person's own path: absolute, or relative to the project.
    const path = harness.output_file.resolvePath(arena, session.project.root, replay_path) catch {
        try out.print("zigame: {s} climbs out of the project; name it by an absolute path\n", .{replay_path});
        return exit_failure;
    };
    const text = std.Io.Dir.cwd().readFileAlloc(init.io, path, arena, .limited(harness.replay.max_bytes)) catch |err| {
        try out.print("zigame: no replay at {s} ({s}; a relative path is resolved against the project)\n", .{ replay_path, @errorName(err) });
        return exit_failure;
    };
    const place: replay_engine.Place = try .of(session, arena);
    const choice = try replay_engine.choose(&place, arena, try harness.replay.madeBy(arena, text), engine_handover.asksForThisEngine(invocation, init.environ_map));
    if (choice.engine) |engine| switch (try replay_engine.copyOf(&place, arena)) {
        .made => |copy| {
            defer copy.delete(init.io);
            defer replay_engine.handOn(session, copy);
            return watchThere(init, invocation, engine, copy, path, out);
        },
        .not => |why| try out.print("note: recorded on zigame {s}, and shown on {s}: {s}\n", .{ choice.made_by, version, why }),
    } else if (choice.away.len != 0) {
        try out.print("note: recorded on zigame {s}, and shown on {s}, where it can come out differently: {s}\n", .{ choice.made_by, version, choice.away });
    }
    var recording = harness.replay.parse(init.gpa, text) catch |err| {
        try out.print("zigame: {s} is not a replay this engine reads ({s})\n", .{ replay_path, @errorName(err) });
        return exit_failure;
    };
    defer recording.deinit();
    const options = standalone.Options{
        .allocator = init.gpa,
        .io = init.io,
        .project_dir = session.project.root,
        .width = invocation.width,
        .height = invocation.height,
        .watch = &recording,
    };
    try out.print("watching {s} ({d} frames) in the window; close it to stop\n", .{ replay_path, recording.lastFrame() + 1 });
    try out.flush();
    try session.keepFrames();
    const summary = standalone.runSession(session, options) catch |err| switch (err) {
        error.WindowCreate, error.DeviceCreate => {
            try out.print("zigame: no window for {s} ({s}); `--replay` without --watch re-runs it headless\n", .{ invocation.dir.?, @errorName(err) });
            return exit_failure;
        },
        else => return err,
    };
    try out.print("watched {d} frames of {s} in {d} rendered frames; final digest {x:0>16}\n", .{
        summary.watched_frames,
        replay_path,
        summary.frames,
        summary.final_digest orelse 0,
    });
    try out.print("{f}\n", .{summary.pacing});
    if (summary.quit_requested) try out.writeAll("note: the window was closed before the recording ended\n");
    try frame_history_ops.sayStutters(session, arena, out);
    return exit_ok;
}

/// The version that made the recording shows it, in a window of its own over
/// `copy`; its exit code is this command's.
fn watchThere(init: std.process.Init, invocation: Invocation, engine: @import("../package/engine_store.zig").Engine, copy: replay_engine.Copy, recording: []const u8, out: *Writer) !u8 {
    const arena = init.arena.allocator();
    var words: std.ArrayList([]const u8) = .empty;
    try words.appendSlice(arena, &.{ engine.path, "run", copy.path, "--replay", recording, "--watch" });
    if (copy.trace) |trace| try words.appendSlice(arena, &.{ "--trace", trace });
    if (invocation.width != null and invocation.height != null) {
        try words.appendSlice(arena, &.{ "--size", try std.fmt.allocPrint(arena, "{d}x{d}", .{ invocation.width.?, invocation.height.? }) });
    }
    try out.print("recorded on zigame {s}, which shows it, in a copy of the project (--this-engine shows it on {s})\n", .{ engine.version, version });
    try out.flush();
    return engine_start.startEngine(.{
        .allocator = init.gpa,
        .io = init.io,
        .program = engine.path,
        .argv = words.items,
        .environ = init.environ_map,
        .how = .wait,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.NotStarted => {
            try out.print("zigame: zigame {s} could not be started\n", .{engine.version});
            return exit_failure;
        },
    };
}

/// `zigame replay <dir> ls` — what is in `replays/`, from the headers. The one
/// action this command has: **running** a replay is `zigame run <dir> --replay
/// <file>`, which is the same op with the same rules.
pub fn runReplayList(init: std.process.Init, invocation: Invocation, out: *Writer) !u8 {
    const action = invocation.rest()[0];
    if (!std.mem.eql(u8, action, "ls")) {
        try out.print("zigame: the only replay action is `ls` (run one with `zigame run {f} --replay <file>`)\n", .{shell_word.of(invocation.dir.?)});
        return exit_usage;
    }
    const session = (try openSession(init, invocation.dir.?, out)) orelse return exit_failure;
    defer session.deinit();
    const arena = init.arena.allocator();
    const list = session.ops().listReplays(arena) catch |err| return describeOpsError(err, out);
    defer Session.freeReplaySummaries(arena, list);
    if (list.len == 0) {
        try out.print("no recordings in {s}/" ++ Session.replay_dir ++ " yet (`zigame run {f} --record " ++ Session.replay_dir ++ "/bug.replay` makes one)\n", .{
            invocation.dir.?,
            shell_word.of(invocation.dir.?),
        });
        return exit_ok;
    }
    for (list) |summary| {
        if (summary.reason.len != 0) {
            try out.print("  {s:<20} unreadable: {s}\n", .{ summary.name, summary.reason });
            continue;
        }
        try out.print("  {s:<20} {d:>6} frames  seed {d:<6} {s}", .{
            summary.name,
            summary.frames,
            summary.seed,
            summary.scene,
        });
        if (summary.recorded_on.len != 0) try out.print("  (recorded on zigame {s})", .{summary.recorded_on});
        try out.writeByte('\n');
    }
    try out.print("{d} recording(s) in " ++ Session.replay_dir ++ "/ (`zigame run {f} --replay " ++ Session.replay_dir ++ "/<name>.replay --digest`)\n", .{
        list.len,
        shell_word.of(invocation.dir.?),
    });
    return exit_ok;
}

/// Write a finished recording to `<project>/<relative>`.
/// `path` is already resolved (`recordingPath`).
fn writeReplayFile(init: std.process.Init, path: []const u8, recording: *const harness.Replay, out: *Writer) !void {
    const arena = init.arena.allocator();
    const text = try recording.toOwnedText(arena);
    const cwd = std.Io.Dir.cwd();
    if (std.fs.path.dirname(path)) |dir| try cwd.createDirPath(init.io, dir);
    try cwd.writeFile(init.io, .{ .sub_path = path, .data = text });
    try out.print("recorded {d} rows to {s}\n", .{ recording.entries.items.len, path });
}

// ─── The harness: test, events, bench, snapshot, redo (docs/TESTING.md) ──────

/// Where a run leaves its event trace when `--trace` names nothing. `zigame
/// events` reads this file, which is what makes the trace useful in a terminal
/// AFTER the run rather than only live over MCP.
pub const default_trace_path = ".zigame/events.jsonl";

/// The `--trace` file: `harness/output_file.zig`, where the path rule lives.
const TraceFile = harness.output_file.TraceFile;
