//! The MCP tools for playing and play-testing: pictures (screenshot, capture), the play state and
//! time controls, logs, injected input and rumble, state, events, pixel probes, play tests, bench,
//! snapshots and replays, timings and perf, the console's eval and the agent's Lua: the handlers
//! `tools.call` dispatches to (`callTool`'s switch), each one op through `ctx.ops` and its answer
//! as the tool result's text. Split out of `tools.zig`, which re-exports the public writers other
//! doors share.
const std = @import("std");
const api = @import("../ops/api.zig");
const tools = @import("tools.zig");
const tool_args = @import("tool_args.zig");
const answer_budget = @import("answer_budget.zig");
const editor_settings = @import("../project/editor_settings.zig");
const shell_word = @import("../util/shell_word.zig");
const perf_mod = @import("../harness/perf.zig");
const frame_report = @import("../harness/frame_report.zig");
const max_passes = @import("../harness/gpu_timings.zig").max_passes;
const memory_report = @import("../harness/memory_report.zig");
const gpu_times = @import("../ops/gpu_times.zig");
const budget_readings = @import("../ops/budget_readings.zig");

const Stringify = std.json.Stringify;
const Context = tools.Context;
const CallError = tools.CallError;
const Args = tool_args.Args;
const writeTextBlock = tool_args.writeTextBlock;
const writeTextResult = tool_args.writeTextResult;
const writeOpsError = tool_args.writeOpsError;
const writeRefusal = tool_args.writeRefusal;
const writeSentence = tool_args.writeSentence;
const layer_names = tool_args.layer_names;
const readProjectFile = tools.readProjectFile;

/// How much `get_perf` tells: the findings, the dearest first, the budget
/// warnings, the newest first, and the graphics card's passes, the dearest
/// first.
const Most = struct { findings: usize, warnings: usize = 0, passes: usize = max_passes };

/// Without `detail` an answer stays inside its budget (`answer_budget`): the
/// first of these that does is given. The older warnings go first, for the
/// report has said what they say, then the passes that take next to nothing,
/// and a finding last.
const live_most = [_]Most{
    .{ .findings = 3, .warnings = perf_mod.max_warnings },
    .{ .findings = 3, .warnings = 3 },
    .{ .findings = 3, .warnings = 1 },
    .{ .findings = 3, .warnings = 1, .passes = 6 },
    .{ .findings = 3, .warnings = 1, .passes = 3 },
    .{ .findings = 2, .warnings = 1, .passes = 3 },
    .{ .findings = 1, .warnings = 1, .passes = 3 },
    .{ .findings = 1, .warnings = 0, .passes = 3 },
};
/// Of a run and of one frame the report is all there is.
const run_most = [_]Most{ .{ .findings = 6 }, .{ .findings = 3 }, .{ .findings = 1 } };
const all_most = [_]Most{.{ .findings = frame_report.max_findings, .warnings = perf_mod.max_warnings }};

/// `capture`: one full-resolution still (docs/RENDERING.md → "Capture"). The
/// sequence and the video are the person's command line, so the tool has no
/// `replay` argument.
pub fn capture(ctx: Context, args: Args, out: *Stringify) CallError!void {
    const defaults: api.CaptureRequest = .{ .out = "" };
    const now_ms = std.Io.Clock.now(.real, ctx.io).toMilliseconds();
    const path = (try args.optionalString("path")) orelse try std.fmt.allocPrint(ctx.arena, ".zigame/captures/{d}.png", .{now_ms});
    const camera_text = try args.optionalString("camera");
    const choice: ?api.CameraChoice = if (camera_text) |text| std.meta.stringToEnum(api.CameraChoice, text) else defaults.camera;
    var width = try args.optionalU32("width", defaults.width);
    var height = try args.optionalU32("height", defaults.height);
    if (try args.optionalString("size")) |size| {
        const separator = std.mem.indexOfScalar(u8, size, 'x') orelse return args.fail("size must be WxH, e.g. 3840x2160", .{});
        width = std.fmt.parseInt(u32, size[0..separator], 10) catch return args.fail("size must be WxH, e.g. 3840x2160", .{});
        height = std.fmt.parseInt(u32, size[separator + 1 ..], 10) catch return args.fail("size must be WxH, e.g. 3840x2160", .{});
    }
    var lacks_light = false;
    const request: api.CaptureRequest = .{
        .out = path,
        .width = width,
        .height = height,
        .camera = choice orelse defaults.camera,
        .bookmark = if (choice == null) camera_text else null,
        .video = false,
        .lacks_light = &lacks_light,
    };
    const result = ctx.ops.capture(ctx.arena, request) catch |err| return writeOpsError(out, err);
    var document: std.Io.Writer.Allocating = .init(ctx.arena);
    var json: Stringify = .{ .writer = &document.writer };
    try json.beginObject();
    try json.objectField("path");
    try json.write(result.path);
    try json.objectField("width");
    try json.write(request.width);
    try json.objectField("height");
    try json.write(request.height);
    try json.objectField("camera");
    try json.write(request.bookmark orelse @tagName(request.camera));
    try json.objectField("frames");
    try json.write(result.frames);
    try writeLateLight(&json, lacks_light);
    try json.endObject();
    try writeTextResult(out, document.written());
}

/// What a picture's answer ends with where that lacks light the scene asks for.
fn writeLateLight(json: *Stringify, lacks: bool) CallError!void {
    if (!lacks) return;
    try json.objectField("note");
    try json.write(api.late_light);
}

/// The number the last default screenshot was named with (`defaultScreenshotPath`).
var last_screenshot_name = std.atomic.Value(i64).init(0);

/// Where a screenshot lands when the caller gives no path: the time in
/// milliseconds, and never a name this process handed out before — two calls
/// served side by side can land in the same millisecond, and the second would
/// overwrite the first's picture before the first read it back.
pub fn defaultScreenshotPath(ctx: Context) error{OutOfMemory}![]const u8 {
    const now_ms = std.Io.Clock.now(.real, ctx.io).toMilliseconds();
    var name = now_ms;
    while (true) {
        const last = last_screenshot_name.load(.acquire);
        name = if (now_ms > last) now_ms else last + 1;
        if (last_screenshot_name.cmpxchgWeak(last, name, .acq_rel, .acquire) == null) break;
    }
    return std.fmt.allocPrint(ctx.arena, ".zigame/screenshots/{d}.png", .{name});
}

/// Refuse a path-traced picture nobody should have to wait for here, and name the
/// command that makes it. A saved view is its slot in there: its name is a text out of
/// the project, which a shell could read as more than a word.
fn checkPaths(ctx: Context, args: Args, request: api.ScreenshotRequest, samples: u32) CallError!void {
    const most = api.PathTraced.mostInEditor(request.width, request.height);
    // A size no picture has is refused as for any other.
    if (samples <= most or @max(request.width, request.height) > api.max_render_side) return;
    const limit = if (most == 0) "3840x2160 is the largest here" else try std.fmt.allocPrint(args.arena, "{d} paths a pixel are the most here at this size", .{most});
    const camera = if (request.bookmark) |name| blk: {
        const slot = try slotOfView(ctx, name) orelse return args.fail("no saved camera view is called \"{s}\": list_camera_bookmarks has them", .{name});
        break :blk try std.fmt.allocPrint(args.arena, "{d}", .{slot});
    } else @tagName(request.camera);
    return args.fail(
        "a path-traced picture of {d}x{d} with {d} paths a pixel takes too long to wait for: {s}. The command line makes it, of the project as it is saved: zigame screenshot . --size {d}x{d} --path-traced={d} --camera {f}",
        .{ request.width, request.height, samples, limit, request.width, request.height, @min(samples, api.PathTraced.most_samples), shell_word.of(camera) },
    );
}

/// The slot of the saved view that `key`, a name or a slot, stands for.
fn slotOfView(ctx: Context, key: []const u8) CallError!?u8 {
    const json = ctx.ops.listCameraBookmarks(ctx.arena) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else null;
    const View = struct { slot: u8, name: []const u8 };
    const views = std.json.parseFromSliceLeaky([]const View, ctx.arena, json, .{ .ignore_unknown_fields = true }) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else null;
    const wanted = std.mem.trim(u8, key, " \t");
    const number = editor_settings.slotOf(wanted);
    for (views) |*view| {
        if (if (number) |slot| view.slot == slot else std.ascii.eqlIgnoreCase(view.name, wanted)) return view.slot;
    }
    return null;
}

/// The `screenshot` tool.
pub fn screenshot(ctx: Context, args: Args, out: *Stringify) CallError!void {
    const defaults: api.ScreenshotRequest = .{ .path = "" };
    const path = (try args.optionalString("path")) orelse try defaultScreenshotPath(ctx);
    // `camera` is `game`, `editor`, or a saved view's name or slot — the same
    // three spellings `zigame screenshot --camera` takes.
    const camera_text = try args.optionalString("camera");
    const choice: ?api.CameraChoice = if (camera_text) |text| std.meta.stringToEnum(api.CameraChoice, text) else defaults.camera;
    // `debug`: the same comma list `zigame screenshot --debug` takes.
    const debug_draw: ?api.DebugDraw = if (try args.optionalString("debug")) |text| blk: {
        var bad: []const u8 = "";
        break :blk api.DebugDraw.parse(text, &bad) catch
            return args.fail("unknown debug-draw layer \"{s}\": use " ++ layer_names ++ ", all or none", .{bad});
    } else null;
    // `view`: the same names `zigame screenshot --view` takes.
    const view = try @import("settings_tools.zig").viewNamed(args) orelse .none;
    var seen: api.DebugViewSeen = .{};
    var lacks_light = false;
    const request: api.ScreenshotRequest = .{
        .path = path,
        .width = try args.optionalU32("width", defaults.width),
        .height = try args.optionalU32("height", defaults.height),
        .camera = choice orelse defaults.camera,
        .bookmark = if (choice == null) camera_text else null,
        .debug_draw = debug_draw,
        .view = view,
        .seen = &seen,
        .lacks_light = &lacks_light,
        .path_traced = if (try args.optionalU32("path_traced", 0) == 0) null else .{ .samples = try args.optionalU32("path_traced", 0) },
    };
    if (request.path_traced) |wanted| try checkPaths(ctx, args, request, wanted.samples);
    ctx.ops.screenshot(request) catch |err| return writeOpsError(out, err);
    // The PNG is returned inline too, so a client that cannot read files still
    // sees the frame; if the read fails the path alone is still a valid answer.
    const png: ?[]u8 = readProjectFile(ctx, path) catch null;

    var document: std.Io.Writer.Allocating = .init(ctx.arena);
    var json: Stringify = .{ .writer = &document.writer };
    try json.beginObject();
    try json.objectField("path");
    try json.write(request.path);
    try json.objectField("width");
    try json.write(request.width);
    try json.objectField("height");
    try json.write(request.height);
    try json.objectField("camera");
    try json.write(request.bookmark orelse @tagName(request.camera));
    // Which debug-draw layers the picture carries, so the reader knows what
    // the lines over it are.
    const drawn = request.debug_draw orelse (ctx.ops.getDebugDraw() catch api.DebugDraw{});
    if (drawn.any()) {
        var layer_buffer: [@import("../debug_draw/toggles.zig").max_list_len]u8 = undefined;
        try json.objectField("debug");
        try json.write(drawn.format(&layer_buffer));
    }
    if (view != .none) try seen.writeFields(&json);
    // The moment it shows while the game is played, so one picture of a play is
    // told from the next.
    if (ctx.ops.getState(ctx.arena, .{})) |state| {
        if (state.play_state != .stopped) {
            try json.objectField("frame");
            try json.write(state.frame);
        }
    } else |_| {}
    try writeLateLight(&json, lacks_light);
    try json.endObject();

    try out.beginObject();
    try out.objectField("content");
    try out.beginArray();
    try writeTextBlock(out, document.written());
    if (png) |bytes| try tool_args.writeImageBlock(ctx.arena, out, bytes);
    try out.endArray();
    try out.endObject();
}

/// The `play`, `pause` and `stop` tools.
pub fn setPlayState(ctx: Context, state: api.PlayState, out: *Stringify) CallError!void {
    ctx.ops.setPlayState(state) catch |err| return writeOpsError(out, err);
    try writeSentence(ctx, out, "Play state: {s}.", .{@tagName(ctx.ops.getPlayState())});
}

/// The `step` tool.
pub fn step(ctx: Context, args: Args, out: *Stringify) CallError!void {
    const frames = try args.optionalU32("frames", 1);
    // The owner thread steps; the editor waits for it.
    if (frames > api.max_step_frames) return args.fail("argument \"frames\" is at most {d} (ten minutes of game time) per call; call step again to go further", .{api.max_step_frames});
    ctx.ops.step(frames) catch |err| return writeOpsError(out, err);
    try writeSentence(ctx, out, "Stepped {d} frame(s); play state: {s}.", .{ frames, @tagName(ctx.ops.getPlayState()) });
}

// Time controls (docs/TESTING.md -> "Time controls"): one op each, the answer
// a sentence the agent can quote.
/// The `set_time_controls` tool.
pub fn setTimeControls(ctx: Context, args: Args, out: *Stringify) CallError!void {
    const request: api.TimeControlsRequest = .{
        .scale = if (args.get("scale") != null) try args.optionalF32("scale", 1) else null,
        .pause_on_error = try args.optionalBool("pause_on_error"),
    };
    ctx.ops.setTimeControls(request) catch |err| return writeOpsError(out, err);
    const state = ctx.ops.getState(ctx.arena, .{}) catch |err| return writeOpsError(out, err);
    try writeSentence(ctx, out, "Time scale {d}x (the step stays 1/60 s); pause on error {s}; play state: {s}.", .{
        state.time_scale,
        if (state.pause_on_error) "on" else "off",
        @tagName(state.play_state),
    });
}

/// The `play_from_here` tool.
pub fn playFromHere(ctx: Context, args: Args, out: *Stringify) CallError!void {
    const position = try args.optionalVec3("position");
    const look_at = try args.optionalVec3("look_at");
    if ((position == null) != (look_at == null)) return args.fail("give position and look_at together", .{});
    var request: api.PlayFromHereRequest = .{ .bookmark = try args.optionalString("camera") };
    if (position) |from_point| {
        const to_point = look_at.?;
        const forward = [3]f32{ to_point[0] - from_point[0], to_point[1] - from_point[1], to_point[2] - from_point[2] };
        // Straight up or down has no yaw to keep "up" meaningful; the
        // world's -Z is then the top of the picture, as a top-down view wants.
        const vertical = @abs(forward[0]) < 1e-5 and @abs(forward[2]) < 1e-5;
        request.pose = .{ .position = from_point, .forward = forward, .up = if (vertical) .{ 0, 0, -1 } else .{ 0, 1, 0 } };
    }
    ctx.ops.playFromHere(request) catch |err| return writeOpsError(out, err);
    try writeSentence(ctx, out, "Playing from that view; Stop puts the scene's camera back. Play state: {s}.", .{@tagName(ctx.ops.getPlayState())});
}

/// The `restart_from_checkpoint` tool.
pub fn restartFromCheckpoint(ctx: Context, out: *Stringify) CallError!void {
    ctx.ops.restartFromCheckpoint() catch |err| return writeOpsError(out, err);
    try writeSentence(ctx, out, "Restarted the open scene from the last checkpoint (nothing written); play state: {s}.", .{@tagName(ctx.ops.getPlayState())});
}

/// Every line the log keeps (`log_buffer.capacity` is 200); `logs` reads them
/// all and picks.
const log_lines_read: u32 = 1_000;

/// One line of `logs`' answer: a line and how many times it came in a row.
const LogRow = struct { line: api.LogLine, repeats: u32 = 1 };

/// The `logs` tool, a lean answer (`answer_budget`): the newest `max` lines
/// (50) — a line that came several times in a row once, with `(xN)` — as
/// many as fit in the budget, then a line saying how many it holds, the last
/// line's `seq` and how to read more. `since` answers only lines after a
/// `seq`, `level` the lines that bad or worse, `detail` every line asked for
/// whole and unfolded.
pub fn logs(ctx: Context, args: Args, out: *Stringify) CallError!void {
    const max = try args.optionalU32("max", 50);
    const since = try args.optionalU64("since");
    const level_text = (try args.optionalString("level")) orelse "debug";
    const worst = levelRank(level_text) orelse
        return args.fail("argument \"level\" must be error, warning, info or debug", .{});
    const detail = (try args.optionalBool("detail")) orelse false;
    const lines = ctx.ops.logs(ctx.arena, log_lines_read) catch |err| return writeOpsError(out, err);

    var picked: std.ArrayList(api.LogLine) = .empty;
    var errors: usize = 0;
    var warnings: usize = 0;
    for (lines) |line| {
        if (since) |after| if (line.seq <= after) continue;
        if ((levelRank(line.level) orelse 0) > worst) continue;
        try picked.append(ctx.arena, line);
        if (std.mem.eql(u8, line.level, "error")) errors += 1;
        if (std.mem.eql(u8, line.level, "warning")) warnings += 1;
    }
    const newest = picked.items[picked.items.len - @min(picked.items.len, max) ..];

    var rows: std.ArrayList(LogRow) = .empty;
    for (newest) |line| {
        if (!detail and rows.items.len > 0) {
            const last = &rows.items[rows.items.len - 1];
            if (std.mem.eql(u8, last.line.level, line.level) and std.mem.eql(u8, last.line.scope, line.scope) and std.mem.eql(u8, last.line.text, line.text)) {
                last.repeats += 1;
                last.line.seq = line.seq;
                continue;
            }
        }
        try rows.append(ctx.arena, .{ .line = line });
    }

    // The newest rows that fit, written oldest first.
    var first: usize = rows.items.len;
    var length: usize = 0;
    while (first > 0) {
        const row = rows.items[first - 1];
        const row_length = row.line.level.len + row.line.scope.len + row.line.text.len + 16;
        if (!detail and length + row_length > answer_budget.rows_chars) break;
        length += row_length;
        first -= 1;
    }
    var allocating: std.Io.Writer.Allocating = .init(ctx.arena);
    const writer = &allocating.writer;
    for (rows.items[first..]) |row| {
        writer.print("[{s}] {s}: {s}", .{ row.line.level, row.line.scope, row.line.text }) catch return error.OutOfMemory;
        if (row.repeats > 1) writer.print(" (x{d})", .{row.repeats}) catch return error.OutOfMemory;
        writer.writeByte('\n') catch return error.OutOfMemory;
    }
    writeLogsFooter(writer, .{
        .shown = newest.len - linesIn(rows.items[0..first]),
        .picked = picked.items.len,
        .errors = errors,
        .warnings = warnings,
        .last_seq = if (picked.items.len > 0) picked.items[picked.items.len - 1].seq else since,
        .since = since,
    }) catch return error.OutOfMemory;
    try writeTextResult(out, allocating.written());
}

/// How many log lines `rows` stand for.
fn linesIn(rows: []const LogRow) usize {
    var count: usize = 0;
    for (rows) |row| count += row.repeats;
    return count;
}

/// 0 for an error, up to 3 for debug: a line is answered when its rank is at
/// most the one asked for.
fn levelRank(level: []const u8) ?u8 {
    const names = [_][]const u8{ "error", "warning", "info", "debug" };
    for (names, 0..) |name, rank| {
        if (std.mem.eql(u8, level, name)) return @intCast(rank);
    }
    return null;
}

/// The last line of `logs`' answer: what it holds of what matched, the
/// errors and warnings among them, and the `seq` to pass as `since` next.
fn writeLogsFooter(writer: *std.Io.Writer, counts: struct {
    shown: usize,
    picked: usize,
    errors: usize,
    warnings: usize,
    last_seq: ?u64,
    since: ?u64,
}) std.Io.Writer.Error!void {
    if (counts.picked == 0) {
        if (counts.since) |after| return writer.print("-- no log lines after seq {d}.\n", .{after});
        return writer.writeAll("-- no log lines.\n");
    }
    try writer.print("-- {d} of {d} lines, the newest; {d} errors and {d} warnings in the {d}", .{ counts.shown, counts.picked, counts.errors, counts.warnings, counts.picked });
    if (counts.last_seq) |seq| try writer.print("; since: {d} answers only newer lines", .{seq});
    if (counts.shown < counts.picked) try writer.writeAll("; max, level (error, warning) and detail: true answer more");
    try writer.writeAll(".\n");
}

// ─── The harness (docs/TESTING.md) ───────────────────────────────────────────
//
// The agent's verification loop, one tool per step: inject_input -> step ->
// events / get_state / probe_pixels -> screenshot. Every result is JSON in a
// text block so the model can quote a number back rather than describe a
// picture.

/// `inject_input`'s arguments as the op's request (`play_look` takes the same objects).
pub fn readInjection(args: Args) CallError!api.InjectInputRequest {
    const defaults: api.InjectInputRequest = .{};
    const kind_text = (try args.optionalString("kind")) orelse "action";
    const kind = std.meta.stringToEnum(api.InputKind, kind_text) orelse
        return args.fail("argument \"kind\" must be key, action, mouse_move, mouse_button, gamepad_axis, gamepad_button, action_state, action_axis or text", .{});
    const phase_text = (try args.optionalString("phase")) orelse "press";
    const phase = std.meta.stringToEnum(api.InputPhase, phase_text) orelse
        return args.fail("argument \"phase\" must be press, hold or release", .{});
    return .{
        .kind = kind,
        .name = (try args.optionalString("name")) orelse "",
        .phase = phase,
        .frames = try args.optionalU32("frames", defaults.frames),
        .x = try args.optionalF32("x", 0),
        .y = try args.optionalF32("y", 0),
        .value = try args.optionalF32("value", 0),
        .player = blk: {
            const player = try args.optionalU32("player", defaults.player);
            if (player < 1 or player > 16) return args.fail("argument \"player\" is a player slot from 1 to 16", .{});
            break :blk @intCast(player);
        },
    };
}

/// The `inject_input` tool.
pub fn injectInput(ctx: Context, args: Args, out: *Stringify) CallError!void {
    const request = try readInjection(args);
    ctx.ops.injectInput(request) catch |err| return writeOpsError(out, err);
    try writeSentence(ctx, out, "Queued {s} \"{s}\" ({s}, {d} frame(s)) for player {d}. It is applied on the next stepped frame: call step next.", .{
        @tagName(request.kind),
        request.name,
        @tagName(request.phase),
        request.frames,
        request.player,
    });
}

/// `rumble`: shake a controller on the live host. The answer is numbers — how
/// many controllers the host has and how many took it — plus the frame the
/// `rumble` trace row carries, so the next call is `events {kind:"rumble"}`.
pub fn rumble(ctx: Context, args: Args, out: *Stringify) CallError!void {
    const defaults: api.RumbleRequest = .{};
    var request: api.RumbleRequest = .{
        .low = try args.optionalF32("low", defaults.low),
        .high = try args.optionalF32("high", defaults.high),
        .seconds = try args.optionalF32("seconds", defaults.seconds),
        .left = try args.optionalF32("left", defaults.left),
        .right = try args.optionalF32("right", defaults.right),
        .pattern = try args.optionalString("pattern") orelse "",
        .strength = try args.optionalF32("strength", defaults.strength),
    };
    const pad_given = if (args.get("pad")) |value| value != .null else false;
    if (pad_given) {
        const pad = try args.optionalU32("pad", 0);
        if (pad < 1 or pad > 8) return args.fail("argument \"pad\" counts controllers from 1 to 8; omit it for player 1", .{});
        request.pad = @intCast(pad);
    }
    const player = try args.optionalU32("player", 0);
    if (player > 16) return args.fail("argument \"player\" is a player from 1 to 16", .{});
    if (player > 0) request.player = @intCast(player);
    const result = ctx.ops.rumble(request) catch |err| return writeOpsError(out, err);
    var document: std.Io.Writer.Allocating = .init(ctx.arena);
    var json: Stringify = .{ .writer = &document.writer };
    try json.beginObject();
    try json.objectField("connected");
    try json.write(result.connected);
    try json.objectField("delivered");
    try json.write(result.delivered);
    try json.objectField("muted");
    try json.write(result.muted);
    try json.objectField("frame");
    try json.write(result.frame);
    try json.objectField("note");
    if (result.muted) {
        try json.write("project.json input.haptics is false: recorded in the trace, nothing sent");
    } else if (result.connected == 0) {
        try json.write("no controller is connected to this host: recorded in the trace, nothing moved");
    } else if (result.delivered == 0) {
        try json.write("no connected controller took it (no motors, or no such pad)");
    } else {
        try json.write("sent; ask the person whether they felt it");
    }
    try json.endObject();
    try writeTextResult(out, document.written());
}

/// `controllers`: which controller drives which player, after moving one if
/// asked to.
pub fn controllers(ctx: Context, args: Args, out: *Stringify) CallError!void {
    var request: api.ControllersRequest = .{};
    if (args.get("controller") != null or args.get("player") != null) {
        const number = try args.optionalU32("controller", 0);
        const player = try args.optionalU32("player", 255);
        if (number < 1 or number > 8 or player > 8) return args.fail("to move one, give controller (1 to 8) and player (1 to 8, or 0 for nobody)", .{});
        request = .{ .controller = @intCast(number), .player = @intCast(player) };
    }
    if (try args.optionalString("join")) |text| {
        request.join = std.meta.stringToEnum(api.JoinAsk, text) orelse
            return args.fail("argument \"join\" must be open or close", .{});
    }
    if (args.get("press") != null) {
        const device = try args.optionalU32("press", 0);
        if (device > 16) return args.fail("argument \"press\" is the device that presses: 0 the keyboard, 1 and up a controller", .{});
        request.press = @intCast(device);
        request.button = (try args.optionalString("button")) orelse "";
    }
    const result = ctx.ops.controllers(ctx.arena, request) catch |err| return writeOpsError(out, err);
    var document: std.Io.Writer.Allocating = .init(ctx.arena);
    var json: Stringify = .{ .writer = &document.writer };
    try json.write(result);
    try writeTextResult(out, document.written());
}

/// The `get_state` tool.
pub fn getState(ctx: Context, args: Args, out: *Stringify) CallError!void {
    const entity = try args.optionalEntity("entity");
    const request: api.StateRequest = .{
        .entities = (try args.optionalBool("entities")) orelse false,
        .entity = entity,
    };
    const state = ctx.ops.getState(ctx.arena, request) catch |err| return writeOpsError(out, err);
    var document: std.Io.Writer.Allocating = .init(ctx.arena);
    var json: Stringify = .{ .writer = &document.writer };
    try json.beginObject();
    try json.objectField("digest");
    try json.print("\"{x:0>16}\"", .{state.digest});
    try json.objectField("frame");
    try json.write(state.frame);
    try json.objectField("play_state");
    try json.write(@tagName(state.play_state));
    try json.objectField("entity_count");
    try json.write(state.entity_count);
    try json.objectField("time_scale");
    try json.write(state.time_scale);
    try json.objectField("pause_on_error");
    try json.write(state.pause_on_error);
    if (state.error_pause) |pause| {
        try json.objectField("paused_on_error");
        try json.beginObject();
        try json.objectField("kind");
        try json.write(@tagName(pause.kind));
        try json.objectField("frame");
        try json.write(pause.frame);
        try json.objectField("entity");
        try json.write(pause.entity);
        try json.endObject();
    }
    if (request.entities or request.entity != null) {
        try json.objectField("entities");
        try json.print("{s}", .{state.entities_json});
    }
    try json.endObject();
    try writeTextResult(out, document.written());
}

/// The `events` tool.
pub fn events(ctx: Context, args: Args, out: *Stringify) CallError!void {
    const filter: api.EventFilter = .{
        .since_frame = try args.optionalU64("since_frame"),
        .kind = (try args.optionalString("kind")) orelse "",
        .entity = try args.optionalEntity("entity"),
        .max = try args.optionalU32("max", 100),
    };
    const records = ctx.ops.events(ctx.arena, filter) catch |err| return writeOpsError(out, err);
    var document: std.Io.Writer.Allocating = .init(ctx.arena);
    var json: Stringify = .{ .writer = &document.writer };
    try writeEventArray(&json, records);
    try writeTextResult(out, document.written());
}

/// The event array shape shared by the tool and the `zigame://events` resource.
pub fn writeEventArray(json: *Stringify, records: []const api.EventRecord) Stringify.Error!void {
    try json.beginArray();
    for (records) |record| {
        try json.beginObject();
        try json.objectField("frame");
        try json.write(record.frame);
        try json.objectField("seq");
        try json.write(record.seq);
        try json.objectField("kind");
        try json.write(record.kind);
        try json.objectField("entity");
        try json.write(record.entity);
        try json.objectField("name");
        try json.write(record.entity_name);
        try json.objectField("detail");
        try json.print("{s}", .{record.detail_json});
        try json.endObject();
    }
    try json.endArray();
}

/// The `probe_pixels` tool.
pub fn probePixels(ctx: Context, args: Args, out: *Stringify) CallError!void {
    const defaults: api.ProbeRequest = .{};
    var lacks_light = false;
    const request: api.ProbeRequest = .{
        .lacks_light = &lacks_light,
        .x = try args.optionalU32("x", 0),
        .y = try args.optionalU32("y", 0),
        .width = try args.optionalU32("width", 0),
        .height = try args.optionalU32("height", 0),
        .render_width = try args.optionalU32("render_width", defaults.render_width),
        .render_height = try args.optionalU32("render_height", defaults.render_height),
        .camera = try args.optionalCamera("camera", defaults.camera),
    };
    const stats = ctx.ops.probePixels(request) catch |err| return writeOpsError(out, err);
    var document: std.Io.Writer.Allocating = .init(ctx.arena);
    var json: Stringify = .{ .writer = &document.writer };
    try json.beginObject();
    try json.objectField("rect");
    try json.beginObject();
    try json.objectField("x");
    try json.write(stats.x);
    try json.objectField("y");
    try json.write(stats.y);
    try json.objectField("width");
    try json.write(stats.width);
    try json.objectField("height");
    try json.write(stats.height);
    try json.endObject();
    try json.objectField("pixels");
    try json.write(stats.pixels);
    try json.objectField("luma_mean");
    try json.write(stats.luma_mean);
    try json.objectField("luma_min");
    try json.write(stats.luma_min);
    try json.objectField("luma_max");
    try json.write(stats.luma_max);
    try json.objectField("red_mean");
    try json.write(stats.red_mean);
    try json.objectField("green_mean");
    try json.write(stats.green_mean);
    try json.objectField("blue_mean");
    try json.write(stats.blue_mean);
    try json.objectField("alpha_mean");
    try json.write(stats.alpha_mean);
    try writeLateLight(&json, lacks_light);
    try json.endObject();
    try writeTextResult(out, document.written());
}

/// The `run_tests` tool.
pub fn runTests(ctx: Context, args: Args, out: *Stringify) CallError!void {
    const defaults: api.TestRunRequest = .{};
    const request: api.TestRunRequest = .{
        .dir = (try args.optionalString("dir")) orelse defaults.dir,
        .filter = (try args.optionalString("filter")) orelse "",
        .update_golden = (try args.optionalBool("update_golden")) orelse false,
    };
    const result = ctx.ops.runTests(ctx.arena, request) catch |err| return writeOpsError(out, err);
    var document: std.Io.Writer.Allocating = .init(ctx.arena);
    var json: Stringify = .{ .writer = &document.writer };
    try json.beginObject();
    try json.objectField("ok");
    try json.write(result.ok());
    try json.objectField("passed");
    try json.write(result.passed);
    try json.objectField("failed");
    try json.write(result.failed);
    try json.objectField("skipped");
    try json.write(result.skipped);
    if (result.notLookedAt() > 0) {
        try json.objectField("not_looked_at");
        try json.write(result.notLookedAt());
    }
    try json.objectField("duration_ms");
    try json.write(result.duration_ms);
    if (!((try args.optionalBool("detail")) orelse false)) return writeTestFailures(ctx, out, &json, &document, result);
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
        if (case.outcome == .failed) {
            try json.objectField("message");
            try json.write(case.message);
            try json.objectField("frame");
            try json.write(case.frame);
            // The last events before the failure: what the game was doing.
            try json.objectField("events");
            try json.print("{s}", .{case.events_json});
        } else if (case.message.len > 0) {
            try json.objectField("message");
            try json.write(case.message);
        }
        try json.endObject();
    }
    try json.endArray();
    try json.endObject();
    try writeTextResult(out, document.written());
}

/// The events before the first failure that `run_tests`' lean answer keeps.
const failure_events_kept: usize = 8;
/// A failure's message is cut here in the lean answer (a message that long is
/// a dump, not a sentence).
const failure_message_chars: usize = 500;

/// The rest of `run_tests`' lean answer (`answer_budget`), after the counts:
/// the failures — name, file, message, frame — while they fit, the last
/// `failure_events_kept` events before the FIRST failure, and how to read
/// every case (`detail`). A pass is a count.
fn writeTestFailures(ctx: Context, out: *Stringify, json: *Stringify, document: *std.Io.Writer.Allocating, result: api.TestRunResult) CallError!void {
    var listed: usize = 0;
    if (result.failed > 0) {
        try json.objectField("failures");
        try json.beginArray();
        for (result.cases) |case| {
            if (case.outcome != .failed) continue;
            if (document.written().len >= answer_budget.rows_chars) break;
            try json.beginObject();
            try json.objectField("name");
            try json.write(case.name);
            try json.objectField("file");
            try json.write(case.file);
            try json.objectField("message");
            try json.write(answer_budget.cut(case.message, failure_message_chars));
            try json.objectField("frame");
            try json.write(case.frame);
            if (listed == 0) {
                try json.objectField("events");
                try writeLastEvents(ctx.arena, json, case.events_json, failure_events_kept);
            }
            try json.endObject();
            listed += 1;
        }
        try json.endArray();
        if (listed < result.failed) {
            try json.objectField("more_failures");
            try json.write(result.failed - listed);
        }
    }
    var next: std.Io.Writer.Allocating = .init(ctx.arena);
    result.writeNotLookedAt("", &next.writer) catch return error.OutOfMemory;
    if (result.notLookedAt() > 0) next.writer.writeAll("; ") catch return error.OutOfMemory;
    next.writer.writeAll(if (result.failed > 0)
        "detail: true answers every case and the last 20 events before each failure; filter runs some"
    else
        "detail: true answers every case") catch return error.OutOfMemory;
    try json.objectField("next");
    try json.write(next.written());
    try json.endObject();
    try writeTextResult(out, document.written());
}

/// The last `keep` events of a JSON array of them, as an array.
fn writeLastEvents(arena: std.mem.Allocator, json: *Stringify, events_json: []const u8, keep: usize) CallError!void {
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, events_json, .{ .parse_numbers = false }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            try json.print("{s}", .{events_json});
            return;
        },
    };
    if (parsed != .array) {
        try json.print("{s}", .{events_json});
        return;
    }
    const items = parsed.array.items;
    try json.write(items[items.len - @min(items.len, keep) ..]);
}

/// The `bench` tool.
pub fn bench(ctx: Context, args: Args, out: *Stringify) CallError!void {
    const defaults: api.BenchRequest = .{};
    const request: api.BenchRequest = .{
        .scene = (try args.optionalString("scene")) orelse "",
        .frames = try args.optionalU32("frames", defaults.frames),
        .compare = (try args.optionalBool("compare")) orelse false,
        .write_baseline = (try args.optionalBool("write_baseline")) orelse false,
        .chrome_trace = (try args.optionalString("chrome_trace")) orelse "",
        .render_width = try args.optionalU32("render_width", 0),
        .render_height = try args.optionalU32("render_height", 0),
        .baseline = (try args.optionalString("baseline")) orelse "",
        .runs = try args.optionalU32("runs", 0),
        .reason = (try args.optionalString("reason")) orelse "",
    };
    const result = ctx.ops.bench(ctx.arena, request) catch |err| return writeRefusal(ctx, out, "bench", err);
    var document: std.Io.Writer.Allocating = .init(ctx.arena);
    var json: Stringify = .{ .writer = &document.writer };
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
    try json.objectField("draw_calls");
    try json.write(result.draw_calls);
    try json.objectField("allocations_per_frame");
    try json.write(result.allocations_per_frame);
    try json.objectField("script_blocks_per_frame");
    try json.write(result.script_blocks_per_frame);
    if (result.load_ms) |load_ms| {
        try json.objectField("load_ms");
        try json.write(load_ms);
    }
    if (request.render_width > 0) {
        try json.objectField("render_ms_per_frame");
        try json.write(result.render_ms_per_frame);
        try gpu_times.writeField(&json, result.gpu);
        try result.effects.writeField(&json);
        try json.objectField("triangles");
        try json.write(result.triangles);
        try json.objectField("gpu_texture_bytes");
        try json.write(result.texture_bytes);
        try json.objectField("gpu_mesh_bytes");
        try json.write(result.mesh_bytes);
        try json.objectField("textures");
        try json.write(result.textures);
    }
    try json.objectField("systems");
    try json.beginObject();
    for (result.systems) |system| {
        try json.objectField(system.name);
        try json.write(system.ms_per_frame);
    }
    try json.endObject();
    if (result.runs > 1) {
        try json.objectField("runs");
        try json.write(result.runs);
    }
    if (result.baseline_ms_per_frame) |baseline| {
        try json.objectField("baseline_ms_per_frame");
        try json.write(baseline);
        try json.objectField("regressed");
        try json.write(result.regressed);
        try json.objectField("regression_ratio");
        try json.write(result.regression_ratio);
        try json.objectField("regressed_system");
        try json.write(result.regressed_system);
        try json.objectField("regressed_counter");
        try json.write(result.regressed_counter);
    }
    if (result.verdict) |verdict| {
        // Whether the baseline could answer here at all: another machine
        // gates the counts only, another build or scenario is refused.
        try json.objectField("verdict");
        try json.write(@tagName(verdict));
    }
    if (result.baseline_note.len != 0) {
        try json.objectField("note");
        try json.write(result.baseline_note);
    }
    if (result.chrome_trace.len != 0) {
        // Where the timeline went, so the agent can say "open it in Perfetto".
        try json.objectField("chrome_trace");
        try json.write(result.chrome_trace);
    }
    try budget_readings.writeField(&json, result.budgets);
    try json.endObject();
    try writeTextResult(out, document.written());
}

/// The `snapshot` tool.
pub fn snapshot(ctx: Context, args: Args, out: *Stringify) CallError!void {
    const name = try args.requiredString("name");
    ctx.ops.snapshot(.{ .name = name }) catch |err| return writeRefusal(ctx, out, "snapshot", err);
    try writeSentence(ctx, out, "Snapshot written to snapshots/{s}.json.", .{name});
}

/// The `load_snapshot` tool.
pub fn loadSnapshot(ctx: Context, args: Args, out: *Stringify) CallError!void {
    const name = try args.requiredString("name");
    ctx.ops.loadSnapshot(name) catch |err| return writeRefusal(ctx, out, "load_snapshot", err);
    try writeSentence(ctx, out, "Snapshot \"{s}\" is now the world and the starting state of the next Play.", .{name});
}

/// The `replay` tool.
pub fn replay(ctx: Context, args: Args, out: *Stringify) CallError!void {
    const path = try args.requiredString("path");
    const until = try args.optionalU64("until");
    if (until) |frame| if (frame > api.max_replay_frames) {
        return args.fail("argument \"until\" is at most frame {d} (an hour of game time)", .{api.max_replay_frames});
    };
    const request: api.ReplayRequest = .{
        .path = path,
        .until = until,
        .this_engine = try args.optionalBool("this_engine") orelse false,
    };
    const result = ctx.ops.replay(ctx.arena, request) catch |err| return writeRefusal(ctx, out, "replay", err);
    var document: std.Io.Writer.Allocating = .init(ctx.arena);
    var json: Stringify = .{ .writer = &document.writer };
    try json.beginObject();
    try json.objectField("path");
    try json.write(path);
    try json.objectField("reproduced");
    try json.write(result.reproduced());
    try json.objectField("frames");
    try json.write(result.frames);
    try json.objectField("final_digest");
    try json.print("\"{x:0>16}\"", .{result.final_digest});
    if (result.diverged_frame) |frame| {
        try json.objectField("diverged_frame");
        try json.write(frame);
        try json.objectField("digest");
        try json.print("\"{x:0>16}\"", .{result.diverged_digest orelse 0});
        try json.objectField("expected_digest");
        try json.print("\"{x:0>16}\"", .{result.expected_digest orelse 0});
    }
    if (result.project_changed) {
        try json.objectField("project_changed");
        try json.write(true);
    }
    if (result.skipped_inputs != 0) {
        try json.objectField("skipped_inputs");
        try json.write(result.skipped_inputs);
    }
    if (result.recorded_on.len != 0) {
        try json.objectField("recorded_on");
        try json.write(result.recorded_on);
        try json.objectField("played_on");
        try json.write(result.played_on);
        try json.objectField("note");
        try json.write(result.note);
    }
    try json.endObject();
    try writeTextResult(out, document.written());
}

/// The `list_snapshots` tool.
pub fn listSnapshots(ctx: Context, out: *Stringify) CallError!void {
    const list = ctx.ops.listSnapshots(ctx.arena) catch |err| return writeOpsError(out, err);
    var document: std.Io.Writer.Allocating = .init(ctx.arena);
    var json: Stringify = .{ .writer = &document.writer };
    try json.beginArray();
    for (list) |summary| {
        try json.beginObject();
        try json.objectField("name");
        try json.write(summary.name);
        if (summary.reason.len != 0) {
            try json.objectField("unreadable");
            try json.write(summary.reason);
        } else {
            try json.objectField("scene");
            try json.write(summary.scene);
            try json.objectField("frame");
            try json.write(summary.frame);
            try json.objectField("digest");
            try json.print("\"{x:0>16}\"", .{summary.digest});
        }
        try json.objectField("written_at");
        try json.write(summary.written_at);
        try json.endObject();
    }
    try json.endArray();
    try writeTextResult(out, document.written());
}

/// The `list_replays` tool.
pub fn listReplays(ctx: Context, out: *Stringify) CallError!void {
    const list = ctx.ops.listReplays(ctx.arena) catch |err| return writeOpsError(out, err);
    var document: std.Io.Writer.Allocating = .init(ctx.arena);
    var json: Stringify = .{ .writer = &document.writer };
    try json.beginArray();
    for (list) |summary| {
        try json.beginObject();
        try json.objectField("name");
        try json.write(summary.name);
        if (summary.reason.len != 0) {
            try json.objectField("unreadable");
            try json.write(summary.reason);
        } else {
            try json.objectField("frames");
            try json.write(summary.frames);
            try json.objectField("scene");
            try json.write(summary.scene);
            try json.objectField("seed");
            try json.write(summary.seed);
        }
        if (summary.recorded_on.len != 0) {
            try json.objectField("recorded_on");
            try json.write(summary.recorded_on);
        }
        try json.objectField("written_at");
        try json.write(summary.written_at);
        try json.endObject();
    }
    try json.endArray();
    try writeTextResult(out, document.written());
}

/// The `get_timings` tool.
pub fn getTimings(ctx: Context, out: *Stringify) CallError!void {
    const result = ctx.ops.getTimings(ctx.arena) catch |err| return writeOpsError(out, err);
    var document: std.Io.Writer.Allocating = .init(ctx.arena);
    var json: Stringify = .{ .writer = &document.writer };
    try json.beginObject();
    try json.objectField("frames");
    try json.write(result.frames);
    try json.objectField("ms_per_frame");
    try json.write(result.ms_per_frame);
    try json.objectField("worst_frame_ms");
    try json.write(result.worst_frame_ms);
    try json.objectField("entities");
    try json.write(result.entities);
    try json.objectField("draw_calls");
    try json.write(result.draw_calls);
    try json.objectField("allocations_per_frame");
    try json.write(result.allocations_per_frame);
    try json.objectField("script_blocks_per_frame");
    try json.write(result.script_blocks_per_frame);
    try json.objectField("systems");
    try json.beginObject();
    for (result.systems) |system| {
        try json.objectField(system.name);
        try json.write(system.ms_per_frame);
    }
    try json.endObject();
    try json.endObject();
    try writeTextResult(out, document.written());
}

/// Rows of each table and findings after the first that `get_perf` answers of
/// the memory when nobody asks for the detail.
const memory_rows = 5;
const memory_findings = 2;

/// `get_perf` with `memory`: what holds the memory (docs/TESTING.md → "What
/// holds the memory?"), of the session as it is or of a run.
fn getMemory(ctx: Context, args: Args, detail: bool, out: *Stringify) CallError!void {
    const answer = ctx.ops.memoryReport(ctx.arena, .{
        .frames = try args.optionalU32("frames", 0),
        .replay = (try args.optionalString("replay")) orelse "",
        .scene = (try args.optionalString("scene")) orelse "",
        .width = try args.optionalU32("width", 0),
        .height = try args.optionalU32("height", 0),
        .from_here = (try args.optionalBool("from_here")) orelse false,
    }) catch |err| return writeRefusal(ctx, out, "perf", err);
    var document: std.Io.Writer.Allocating = .init(ctx.arena);
    var json: Stringify = .{ .writer = &document.writer };
    try json.beginObject();
    try memory_report.writeJson(&json, ctx.arena, &answer.report, if (detail) .{} else .{ .rows = memory_rows, .findings = memory_findings });
    try json.endObject();
    try writeTextResult(out, document.written());
}

/// `get_perf`: why it is slow and what to do about it (the frame report,
/// docs/TESTING.md → "Why is it slow?"), and then, as the game plays, the
/// numbers the editor's perf overlay draws and every budget warning since
/// Play (the shape `PerfResult` has). With `frames` or a `replay` it is the
/// report of that run, and with `frame` that of one frame, and nothing of what
/// the live session is at. With `memory` it is what holds the memory instead.
pub fn getPerf(ctx: Context, args: Args, out: *Stringify) CallError!void {
    const detail = (try args.optionalBool("detail")) orelse false;
    if ((try args.optionalBool("memory")) orelse false) return getMemory(ctx, args, detail, out);
    const request: api.PerfReportRequest = .{
        .frames = try args.optionalU32("frames", 0),
        .replay = (try args.optionalString("replay")) orelse "",
        .frame = try args.optionalU64("frame"),
        .scene = (try args.optionalString("scene")) orelse "",
        .width = try args.optionalU32("width", 0),
        .height = try args.optionalU32("height", 0),
    };
    // The report alone: a run's, or one frame's. Neither is about now.
    const alone = request.frames != 0 or request.replay.len != 0 or request.frame != null;
    const answer = ctx.ops.perfReport(ctx.arena, request) catch |err| return writeRefusal(ctx, out, "perf", err);
    const result: ?api.PerfResult = if (alone) null else ctx.ops.getPerf(ctx.arena) catch |err| return writeOpsError(out, err);
    var text: []const u8 = "";
    for (if (detail) @as([]const Most, &all_most) else if (alone) &run_most else &live_most) |most| {
        var document: std.Io.Writer.Allocating = .init(ctx.arena);
        var json: Stringify = .{ .writer = &document.writer };
        try json.beginObject();
        try frame_report.writeJson(&json, ctx.arena, &answer.report, .{ .findings = most.findings, .tables = detail or request.frame != null });
        if (result) |*numbers| try writePerfNumbers(&json, ctx.arena, numbers, most);
        try json.endObject();
        text = document.written();
        if (text.len < answer_budget.ceiling) break;
    }
    try writeTextResult(out, text);
}

/// The numbers the editor's perf overlay draws, and as many warnings and passes
/// as `most` has, with how many more of each there are.
fn writePerfNumbers(json: *Stringify, arena: std.mem.Allocator, result: *const api.PerfResult, most: Most) CallError!void {
    try json.objectField("playing");
    try json.write(result.playing);
    try json.objectField("frames");
    try json.write(result.frames);
    try writeRounded(json, "ms_per_frame", result.ms_per_frame);
    try writeRounded(json, "worst_frame_ms", result.worst_frame_ms);
    try writeRounded(json, "last_frame_ms", result.last_frame_ms);
    try json.objectField("window_frames");
    try json.write(result.window_frames);
    try json.objectField("over_budget_frames");
    try json.write(result.over_budget_frames);
    try json.objectField("entities");
    try json.write(result.entities);
    try json.objectField("draw_calls");
    try json.write(result.draw_calls);
    try json.objectField("triangles");
    try json.write(result.triangles);
    // A GPU-driven crowd's instances, a frame behind (docs/SCALE.md -> "Drawing").
    try json.objectField("crowd_meshes");
    try json.write(result.crowd_meshes);
    try json.objectField("crowd_lod_meshes");
    try json.write(result.crowd_lod_meshes);
    try json.objectField("crowd_cards");
    try json.write(result.crowd_cards);
    try json.objectField("crowd_culled");
    try json.write(result.crowd_culled);
    try json.objectField("crowd_occluded");
    try json.write(result.crowd_occluded);
    try writeRounded(json, "allocations_per_frame", result.allocations_per_frame);
    try json.objectField("memory_bytes");
    try json.write(result.memory_bytes);
    try json.objectField("peak_memory_bytes");
    try json.write(result.peak_memory_bytes);
    // Where the memory is (Phase 18's memory budget): bytes by category, and
    // the budget they are held against (0: none).
    try json.objectField("memory");
    try json.beginObject();
    inline for (@typeInfo(perf_mod.MemoryCategory).@"enum".field_names, 0..) |field_name, index| {
        try json.objectField(field_name);
        try json.write(result.memory[index]);
    }
    try json.endObject();
    try json.objectField("memory_budget_bytes");
    try json.write(result.memory_budget_bytes);
    try json.objectField("memory_over_budget_frames");
    try json.write(result.memory_over_frames);
    try json.objectField("textures");
    try json.write(result.textures);
    // The GPU's own clock, pass by pass (null: nothing is timing it).
    try gpu_times.writeField(json, try roundedTimes(arena, result.gpu, most.passes));
    const cheaper = if (result.gpu) |*gpu| gpu.passes.len -| most.passes else 0;
    if (cheaper != 0) {
        try json.objectField("cheaper_passes");
        try json.write(cheaper);
    }
    try result.effects.writeField(json);
    try json.objectField("systems");
    try json.beginObject();
    for (result.systems) |system| {
        try json.objectField(system.name);
        try json.beginObject();
        try writeRounded(json, "ms_per_frame", system.ms_per_frame);
        try writeRounded(json, "last_ms", system.last_ms);
        try writeRounded(json, "window_ms", system.window_ms);
        try json.endObject();
    }
    try json.endObject();
    const older = result.warnings.len -| most.warnings;
    if (older != 0) {
        try json.objectField("older_warnings");
        try json.write(older);
    }
    try json.objectField("warnings");
    try json.beginArray();
    for (result.warnings[older..]) |warning| {
        try json.beginObject();
        try json.objectField("seq");
        try json.write(warning.seq);
        try json.objectField("frame");
        try json.write(warning.frame);
        try json.objectField("system");
        try json.write(warning.system);
        try json.objectField("summary");
        try json.write(warning.summary);
        try writeRounded(json, "frame_ms", warning.frame_ms);
        try writeRounded(json, "system_ms", warning.system_ms);
        try json.objectField("budget_ms");
        try json.write(warning.budget_ms);
        try json.objectField("over_frames");
        try json.write(warning.over_frames);
        try json.objectField("window_frames");
        try json.write(warning.window_frames);
        try json.objectField("entity");
        try json.write(warning.entity);
        try json.objectField("entity_name");
        try json.write(warning.entity_name);
        try json.objectField("detail");
        try json.write(warning.detail);
        try json.endObject();
    }
    try json.endArray();
}

/// Behind the tenth of a microsecond is noise, and seventeen digits of it.
fn rounded(value: f64) f64 {
    return @round(value * 10_000) / 10_000;
}

fn writeRounded(json: *Stringify, name: []const u8, value: f64) Stringify.Error!void {
    try json.objectField(name);
    try json.write(rounded(value));
}

fn roundedTimes(arena: std.mem.Allocator, times: ?api.GpuTimes, most_passes: usize) error{OutOfMemory}!?api.GpuTimes {
    var gpu = times orelse return null;
    const passes = try arena.dupe(api.GpuPassTime, gpu.passes[0..@min(gpu.passes.len, most_passes)]);
    for (passes) |*pass| for ([_]*?f64{ &pass.ms_per_frame, &pass.best_ms, &pass.recent_ms }) |ms| {
        if (ms.*) |value| ms.* = rounded(value);
    };
    for ([_]*?f64{ &gpu.ms_per_frame, &gpu.best_ms, &gpu.recent_ms }) |ms| if (ms.*) |value| {
        ms.* = rounded(value);
    };
    gpu.passes = passes;
    return gpu;
}

/// `eval`: one Lua expression against the live world, **read-only whatever
/// the call asks**: the agent changes things through the
/// typed tools, never through a line of Lua. A Lua error is the tool's error.
pub fn eval(ctx: Context, args: Args, out: *Stringify) CallError!void {
    const expression = try args.requiredString("expression");
    const result = ctx.ops.eval(ctx.arena, .{ .source = expression }) catch |err| return writeOpsError(out, err);
    if (result.err.len > 0) {
        try out.beginObject();
        try out.objectField("content");
        try out.beginArray();
        try writeTextBlock(out, result.err);
        try out.endArray();
        try out.objectField("isError");
        try out.write(true);
        try out.endObject();
        return;
    }
    try writeTextResult(out, result.value);
}

/// `run_lua`: a chunk of Lua with the scripts' API — the agent's writing
/// door (D24 as amended 2026-09-27; docs/SCRIPTING.md → "The agent's Lua").
/// Through the mailbox it is `Session.agentOps`, so a change made while the
/// game plays reaches the scene Stop restores; a `/lua` row calls it as
/// the person. Makes no checkpoint of its own: the turn's carries the change.
/// The answer is one JSON text block (`writeRunLuaJson`); a Lua error is the
/// tool's error, its words first and then what became of what the chunk had
/// done: taken back (`ops/lua_take_back.zig`), or kept with `keep_changes`.
pub fn runLua(ctx: Context, args: Args, out: *Stringify) CallError!void {
    const code = try args.requiredString("code");
    const running_only = (try args.optionalBool("running_only")) orelse false;
    const detail = (try args.optionalBool("detail")) orelse false;
    const keep_changes = (try args.optionalBool("keep_changes")) orelse false;
    var result = ctx.ops.runLua(ctx.arena, .{ .source = code, .running_only = running_only, .keep_changes = keep_changes }) catch |err| return writeOpsError(out, err);
    defer result.deinit();
    var document: std.Io.Writer.Allocating = .init(ctx.arena);
    var json: Stringify = .{ .writer = &document.writer };
    if (detail) {
        try writeRunLuaJson(&json, &result);
    } else {
        try writeRunLuaLean(&json, &document, &result);
    }
    try out.beginObject();
    try out.objectField("content");
    try out.beginArray();
    if (result.err.len > 0) try writeTextBlock(out, try runLuaErrorText(ctx.arena, &result));
    try writeTextBlock(out, document.written());
    try out.endArray();
    if (result.err.len > 0) {
        try out.objectField("isError");
        try out.write(true);
    }
    try out.endObject();
}

/// A failed chunk's words: the Lua error, then what became of what it did.
fn runLuaErrorText(arena: std.mem.Allocator, result: *const api.RunLuaResult) error{OutOfMemory}![]const u8 {
    const count = result.taken_back orelse return result.err;
    var text: std.Io.Writer.Allocating = .init(arena);
    const out = &text.writer;
    out.print("{s}\nThe game is as it was before the chunk", .{result.err}) catch return error.OutOfMemory;
    if (count > 0) out.print(" ({d} change{s} taken back)", .{ count, if (count == 1) "" else "s" }) catch return error.OutOfMemory;
    out.writeAll(": correct it and send all of it again.") catch return error.OutOfMemory;
    for (result.not_taken_back, 0..) |name, index| {
        out.print("{s}{s}", .{ if (index == 0) " Not taken back: " else ", ", name }) catch return error.OutOfMemory;
    }
    if (result.not_taken_back.len > 0) out.writeByte('.') catch return error.OutOfMemory;
    return text.written();
}

/// **A `run_lua` answer as JSON** — the MCP tool's text and `zigame lua
/// --json`, so the two doors say one thing:
///
/// ```json
/// {"value": 3, "touched": [{"entity": 4, "name": "Coin 1", "set": ["MeshRenderer"]},
///   {"entity": 9, "name": "Enemy", "spawned": true}],
///  "playing": {"kept_in": "scene", "kept": 1, "running_only": 1}, "checkpoint": "1a2b3c4"}
/// ```
///
/// `touched` has one entry per entity, in id order: the components it `set`
/// (or added) and `removed`, or `spawned` / `destroyed`. `error` is there
/// when the chunk failed, with `taken_back` (how many changes) and
/// `not_taken_back` (the calls whose effect stays, and in words what could not
/// be put back) when all it did was taken back; `playing` only when it changed
/// a playing world; `checkpoint` only when the op made one.
pub fn writeRunLuaJson(json: *Stringify, result: *const api.RunLuaResult) Stringify.Error!void {
    try json.beginObject();
    try json.objectField("value");
    try json.print("{s}", .{result.value_json});
    if (result.err.len > 0) {
        try json.objectField("error");
        try json.write(result.err);
    }
    try json.objectField("touched");
    try json.beginArray();
    var groups = TouchedGroups{ .changes = result.changes };
    while (groups.next()) |group| try writeTouched(json, group);
    try json.endArray();
    try writeRunLuaTail(json, result);
}

/// A value longer than this is answered as its first `lua_value_preview`
/// characters in the lean `run_lua` answer.
const lua_value_chars: usize = 1_500;
const lua_value_preview: usize = 1_000;

/// **The `run_lua` tool's lean answer** (`answer_budget`): `writeRunLuaJson`'s
/// shape, but a value longer than `lua_value_chars` is `value_preview` (its
/// first characters) with `value_chars`, and the touched entities stop at the
/// budget with `touched_more` and `touched_counts` — the entities and the
/// component sets, removals, spawns and destructions in all. `detail: true`
/// (and `zigame lua --json`) answers the whole of both.
pub fn writeRunLuaLean(json: *Stringify, document: *std.Io.Writer.Allocating, result: *const api.RunLuaResult) Stringify.Error!void {
    try json.beginObject();
    const value_cut = result.value_json.len > lua_value_chars;
    if (value_cut) {
        try json.objectField("value_preview");
        try json.write(answer_budget.cut(result.value_json, lua_value_preview));
        try json.objectField("value_chars");
        try json.write(result.value_json.len);
    } else {
        try json.objectField("value");
        try json.print("{s}", .{result.value_json});
    }
    if (result.err.len > 0) {
        try json.objectField("error");
        try json.write(answer_budget.cut(result.err, lua_value_preview));
    }
    try json.objectField("touched");
    try json.beginArray();
    var groups = TouchedGroups{ .changes = result.changes };
    var shown: usize = 0;
    var entities: usize = 0;
    while (groups.next()) |group| {
        entities += 1;
        if (document.written().len >= answer_budget.rows_chars) continue;
        try writeTouched(json, group);
        shown += 1;
    }
    try json.endArray();
    if (shown < entities) {
        try json.objectField("touched_more");
        try json.write(entities - shown);
        try json.objectField("touched_counts");
        try json.beginObject();
        try json.objectField("entities");
        try json.write(entities);
        for (std.enums.values(api.LuaChangeKind)) |kind| {
            var count: usize = 0;
            for (result.changes) |change| count += @intFromBool(change.kind == kind);
            try json.objectField(switch (kind) {
                .set => "set",
                .remove => "removed",
                .spawned => "spawned",
                .destroyed => "destroyed",
            });
            try json.write(count);
        }
        try json.endObject();
    }
    if (value_cut or shown < entities) {
        try json.objectField("next");
        try json.write("detail: true answers the whole value and every entity touched; or return less (a count, a few fields)");
    }
    try writeRunLuaTail(json, result);
}

/// A chunk's changes one entity at a time — and one name: a chunk that
/// destroyed one entity and spawned another into its recycled id touched two.
const TouchedGroups = struct {
    changes: []const api.LuaChange,
    index: usize = 0,

    fn next(self: *TouchedGroups) ?[]const api.LuaChange {
        if (self.index >= self.changes.len) return null;
        const group = self.changes[self.index];
        var end = self.index;
        while (end < self.changes.len and self.changes[end].entity == group.entity and std.mem.eql(u8, self.changes[end].name, group.name)) end += 1;
        defer self.index = end;
        return self.changes[self.index..end];
    }
};

/// `taken_back`, `playing` and `checkpoint`, then the end of the answer's object.
fn writeRunLuaTail(json: *Stringify, result: *const api.RunLuaResult) Stringify.Error!void {
    if (result.taken_back) |count| {
        try json.objectField("taken_back");
        try json.write(count);
    }
    if (result.not_taken_back.len > 0) {
        try json.objectField("not_taken_back");
        try json.write(result.not_taken_back);
    }
    if (result.kept_as != .none) {
        try json.objectField("playing");
        try json.beginObject();
        try json.objectField("kept_in");
        try json.write(@tagName(result.kept_as));
        try json.objectField("kept");
        try json.write(result.kept);
        try json.objectField("running_only");
        try json.write(result.running_only);
        try json.endObject();
    }
    if (result.commit.len > 0) {
        try json.objectField("checkpoint");
        try json.write(result.commit[0..@min(result.commit.len, 7)]);
    }
    try json.endObject();
}

/// One entity's changes (all of `changes` share its id).
fn writeTouched(json: *Stringify, changes: []const api.LuaChange) Stringify.Error!void {
    const first = changes[0];
    try json.beginObject();
    try json.objectField("entity");
    try json.write(first.entity);
    try json.objectField("name");
    try json.write(first.name);
    for (changes) |change| switch (change.kind) {
        .spawned => {
            try json.objectField("spawned");
            try json.write(true);
        },
        .destroyed => {
            try json.objectField("destroyed");
            try json.write(true);
        },
        .set, .remove => {},
    };
    inline for (.{ .{ api.LuaChangeKind.set, "set" }, .{ api.LuaChangeKind.remove, "removed" } }) |pair| {
        var any = false;
        for (changes) |change| {
            if (change.kind != pair[0]) continue;
            if (!any) {
                try json.objectField(pair[1]);
                try json.beginArray();
                any = true;
            }
            try json.write(change.component);
        }
        if (any) try json.endArray();
    }
    try json.endObject();
}
