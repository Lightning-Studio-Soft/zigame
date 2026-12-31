//! `capture` (docs/RENDERING.md → "Capture"): photo mode and the marketing
//! capture as one op behind `zigame capture`, the `capture` MCP tool and
//! `/capture`.
//!
//! A **still** renders one frame of the session — the game camera, the editor's
//! view or a saved camera view — at any size up to the GPU's limit, through
//! the session's renderer, into a PNG at that size: full resolution, never
//! scaled down, whatever `rendering.resolution` says. A **sequence** re-runs a
//! `.replay` in a second `Session` (the live world is untouched, exactly as
//! `replay` does) and renders every fixed step — every second one at `fps` 30 —
//! at the project's own render scale into `out/frame_00001.png` …; each
//! frame's state digest is taken before the step, the same digest the
//! recording's checkpoints hold, so a frame's picture is what the game state
//! at that frame is, and the run says at which frame (if any) it diverged.
//! When ffmpeg is on PATH the frames are joined into `capture.mp4`; when it is
//! not, the result says so and the frames are kept. With `out` ending in `.avi`
//! or `.mp4` a replay becomes that one file instead, with its sound
//! (`video_capture.zig`): what the editor's Record button makes.
//!
//! A still costs a render and a PNG encode; a 4K frame of the sequence is
//! encoded at deflate's fastest level (33 MB of pixels a frame, the point is
//! the picture and not the file size).
const std = @import("std");
const api = @import("api.zig");
const picture_errors = @import("picture_errors.zig");
const ops_mod = @import("ops.zig");
const png = @import("../image/png.zig");
const harness = @import("../harness/harness.zig");
const editor_settings = @import("../project/editor_settings.zig");
const child_run = @import("../util/child_run.zig");
const program_path = @import("../util/program_path.zig");
const asset_path = @import("../assets/asset_path.zig");
const gameflow_ops = @import("gameflow_ops.zig");
const player_ops = @import("player_ops.zig");
const window_ops = @import("window_ops.zig");
const video_capture = @import("video_capture.zig");

const Session = ops_mod.Session;
const Allocator = std.mem.Allocator;
const log = @import("../util/log.zig").scoped(.capture);
const procgen_ops = @import("procgen_ops.zig");
const ops_log = @import("../util/log.zig").scoped(.ops);

/// The video a sequence is joined into, inside `out/`.
pub const video_name = "capture.mp4";

/// The most frames one sequence renders (an hour at 60).
pub const max_frames: u64 = api.max_replay_frames;

/// Free a `capture` result.
pub fn freeResult(allocator: Allocator, result: api.CaptureResult) void {
    allocator.free(result.path);
    allocator.free(result.video_path);
    if (result.digests.len != 0) allocator.free(result.digests);
}

/// The op: a still, or a replay as a sequence (see the file comment).
pub fn capture(session: *Session, allocator: Allocator, request: api.CaptureRequest) api.Error!api.CaptureResult {
    const renderer = session.renderer orelse {
        log.err("capture: no renderer in this session", .{});
        return error.NotSupported;
    };
    if (request.width == 0 or request.height == 0) {
        log.err("capture: size must be at least 1x1", .{});
        return error.InvalidField;
    }
    if (request.width > api.max_render_side or request.height > api.max_render_side) {
        log.err("capture: at most {d} pixels on a side (the GPU's texture limit)", .{api.max_render_side});
        return error.InvalidField;
    }
    if (request.fps == 0 or request.fps > 240) {
        log.err("capture: fps must be 1..240", .{});
        return error.InvalidField;
    }
    if (request.replay) |replay_path| {
        if (video_capture.isVideoPath(request.out)) return video_capture.capture(session, allocator, renderer, request, replay_path);
        return sequence(session, allocator, renderer, request, replay_path);
    }
    return still(session, allocator, renderer, request);
}

/// Where `request.out` lands: inside the project unless the command line
/// asked for an absolute path anywhere. The still's path must be a `.png`.
pub fn resolveOut(session: *Session, allocator: Allocator, request: api.CaptureRequest, want_png: bool) api.Error![]u8 {
    if (request.out.len == 0) {
        log.err("capture: no output path", .{});
        return error.InvalidField;
    }
    if (want_png and !std.ascii.endsWithIgnoreCase(request.out, ".png")) {
        log.err("capture: the still's path must end in .png ({s})", .{request.out});
        return error.InvalidField;
    }
    if (request.allow_outside_project and std.fs.path.isAbsolute(request.out)) {
        return allocator.dupe(u8, request.out) catch error.OutOfMemory;
    }
    if (asset_path.escapesProject(request.out)) {
        log.err("capture: {s} leaves the project", .{request.out});
        return error.InvalidField;
    }
    return session.project.resolveForWrite(allocator, request.out) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => {
            log.err("capture: {s}: {s}", .{ request.out, @errorName(err) });
            return error.InvalidField;
        },
    };
}

/// The saved camera view `key` names, or `NotFound` (logged).
fn bookmarkPose(session: *Session, key: []const u8) api.Error!api.CameraPose {
    const saved = editor_settings.bookmarksOf(session.project.manifest().editor);
    const bookmark = saved.find(key) orelse {
        log.err("capture: no camera bookmark called {s}", .{key});
        return error.NotFound;
    };
    return ops_mod.poseOf(bookmark);
}

/// Render `target` (a session) through `renderer` as the request asks.
pub fn renderFrame(renderer: ops_mod.Renderer, allocator: Allocator, target: *Session, request: api.CaptureRequest, pose: ?api.CameraPose) api.Error![]u8 {
    const rendered = if (pose) |view|
        renderer.renderPose(allocator, target, view, request.width, request.height)
    else
        renderer.renderSession(allocator, target, request.camera, request.width, request.height);
    return rendered catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.NotSupported => {
            log.err("capture: this renderer cannot draw a saved camera view", .{});
            return error.NotSupported;
        },
        else => {
            log.err("capture: render failed ({s})", .{picture_errors.words(err)});
            return picture_errors.of(err);
        },
    };
}

/// Encode and write one frame; `fast` trades file size for time.
fn writePng(session: *Session, allocator: Allocator, path: []const u8, width: u32, height: u32, pixels: []const u8, fast: bool) api.Error!void {
    const options: png.EncodeOptions = if (fast) .{ .filter = .none, .compression = .fastest } else .{};
    const encoded = png.encodeRgbaOptions(allocator, width, height, pixels, options) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            log.err("capture: encode failed ({s})", .{@errorName(err)});
            return error.RenderFailed;
        },
    };
    defer allocator.free(encoded);
    const cwd = std.Io.Dir.cwd();
    if (std.fs.path.dirname(path)) |dir| {
        cwd.createDirPath(session.io, dir) catch |err| {
            log.err("capture: create directory {s} ({s})", .{ dir, @errorName(err) });
            return error.IoFailed;
        };
    }
    cwd.writeFile(session.io, .{ .sub_path = path, .data = encoded }) catch |err| {
        log.err("capture: write {s} ({s})", .{ path, @errorName(err) });
        return error.IoFailed;
    };
}

/// One frame of the live session.
fn still(session: *Session, allocator: Allocator, renderer: ops_mod.Renderer, request: api.CaptureRequest) api.Error!api.CaptureResult {
    const path = try resolveOut(session, allocator, request, true);
    errdefer allocator.free(path);
    // A `{name}` binding is substituted by the tick, which a headless
    // capture never ran (the same rule `screenshot` follows).
    session.resolveBindings();
    const pose: ?api.CameraPose = if (request.bookmark) |key| try bookmarkPose(session, key) else null;
    session.render_debug_draw = .{};
    session.picture = .photo;
    defer session.picture = .moment;
    session.window_light = .{ .takes = request.lacks_light != null };
    defer session.window_light = .{};
    const pixels = try renderFrame(renderer, session.allocator, session, request, pose);
    defer session.allocator.free(pixels);
    if (request.lacks_light) |lacks| lacks.* = session.window_light.lacks;
    try writePng(session, allocator, path, request.width, request.height, pixels, false);
    log.info("capture written: {s} ({d}x{d}, {s} camera)", .{ path, request.width, request.height, request.bookmark orelse @tagName(request.camera) });
    const video_path = allocator.dupe(u8, "") catch return error.OutOfMemory;
    return .{ .path = path, .frames = 1, .digests = &.{}, .diverged_frame = null, .expected_digest = null, .video = .not_asked, .video_path = video_path };
}

/// **A replay re-run for its pictures**: a second `Session` stepped with the
/// recording's own input, the live world untouched. `feed` before a frame is
/// drawn, `step` after it.
pub const Run = struct {
    recording: harness.replay.Replay,
    runner: *Session,
    pose: ?api.CameraPose,
    /// Fixed steps a second.
    step_rate: f64,
    /// Every `stride`th step is a picture.
    stride: u64,
    last_frame: u64,
    diverged_frame: ?u64 = null,
    expected_digest: ?u64 = null,

    pub fn open(session: *Session, allocator: Allocator, request: api.CaptureRequest, replay_path: []const u8) api.Error!Run {
        var recording = try readRecording(session, allocator, request, replay_path);
        errdefer recording.deinit();
        // The second session: the same project, this session's native library
        // and trust, never a fresh build (the rule `replay` keeps).
        const runner = Session.openWith(session.host_allocator, session.io, session.project.root, .{
            .native = .off,
            .native_library = if (session.native) |native| native.library_path else null,
            .trusted = session.trusted,
            .fonts = .add,
        }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                log.err("capture: second session ({s})", .{@errorName(err)});
                return error.IoFailed;
            },
        };
        errdefer runner.deinit();
        // No two worlds of a process have the same.
        runner.film = runner.world.write_revision;
        runner.event_log.sink = session.event_log.sink;
        runner.picture = .film;
        runner.setRenderer(session.renderer);
        // As `replay` plays it: from no progress, and none of it kept. A run
        // for its pictures never touches the player's own save.
        _ = gameflow_ops.beginScratch(runner);
        if (recording.header.scene.len != 0) {
            try runner.ops().loadScene(recording.header.scene);
        } else {
            runner.loadDefaultScene() catch |err| {
                log.err("capture: the recording names no scene and the default one did not load ({s})", .{@errorName(err)});
                return error.NotFound;
            };
        }
        try runner.ops().setPlayState(.playing);
        runner.ui_width = recording.header.viewport[0];
        runner.ui_height = recording.header.viewport[1];
        window_ops.playAgain(runner, &recording);
        for (recording.header.screens) |name| if (name.len != 0) try runner.showScreenNamed(name, false);
        player_ops.playAsRecorded(runner, &recording.header);
        const pose: ?api.CameraPose = if (request.bookmark) |key| try bookmarkPose(session, key) else null;
        const step_rate: f64 = if (recording.header.step > 0) 1.0 / recording.header.step else 60.0;
        return .{
            .recording = recording,
            .runner = runner,
            .pose = pose,
            .step_rate = step_rate,
            .stride = @max(1, @as(u64, @intFromFloat(@round(step_rate / @as(f64, @floatFromInt(request.fps)))))),
            .last_frame = @min(request.until orelse recording.lastFrame(), max_frames),
        };
    }

    pub fn close(self: *Run) void {
        self.runner.deinit();
        self.recording.deinit();
    }

    /// Pictures the whole run gives.
    pub fn pictures(self: *const Run) u64 {
        return self.last_frame / self.stride + 1;
    }

    /// Hand the runner what the recording holds for `frame`; answers the state
    /// digest the frame starts from, compared with the recording's.
    pub fn feed(self: *Run, frame: u64) u64 {
        const digest = self.runner.stateDigest();
        for (self.recording.entries.items) |row| {
            if (row.frame != frame) continue;
            if (row.viewport) |size| {
                self.runner.ui_width = size[0];
                self.runner.ui_height = size[1];
            }
            if (row.edges) |edges| self.runner.screen_state.edges = edges;
            if (row.has_input) {
                self.runner.submitInjection(row.request()) catch |err| {
                    log.warn("capture: frame {d}: \"{s}\" could not be injected ({s})", .{ frame, row.name(), @errorName(err) });
                };
            }
            if (row.digest) |expected| {
                if (digest != expected and self.diverged_frame == null) {
                    self.diverged_frame = frame;
                    self.expected_digest = expected;
                    log.warn("capture: frame {d}: digest {x:0>16}, the recording says {x:0>16}", .{ frame, digest, expected });
                }
            }
        }
        return digest;
    }

    pub fn step(self: *Run) api.Error!void {
        try self.runner.ops().step(1);
    }
};

/// The `.replay` at `replay_path`, resolved like a scene path (or anywhere,
/// from the command line).
fn readRecording(session: *Session, allocator: Allocator, request: api.CaptureRequest, replay_path: []const u8) api.Error!harness.replay.Replay {
    const recording_path = if (request.allow_outside_project and std.fs.path.isAbsolute(replay_path))
        (allocator.dupe(u8, replay_path) catch return error.OutOfMemory)
    else blk: {
        if (asset_path.escapesProject(replay_path)) {
            log.err("capture: {s} leaves the project", .{replay_path});
            return error.InvalidField;
        }
        break :blk session.project.resolve(allocator, replay_path) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                log.err("capture: {s}: {s}", .{ replay_path, @errorName(err) });
                return error.InvalidField;
            },
        };
    };
    defer allocator.free(recording_path);
    const text = std.Io.Dir.cwd().readFileAlloc(session.io, recording_path, allocator, .limited(harness.replay.max_bytes)) catch |err| switch (err) {
        error.FileNotFound => {
            log.err("capture: no such recording: {s}", .{replay_path});
            return error.NotFound;
        },
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            log.err("capture: read {s} ({s})", .{ replay_path, @errorName(err) });
            return error.IoFailed;
        },
    };
    defer allocator.free(text);
    return harness.replay.parse(allocator, text) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            log.err("capture: {s} is not a replay this engine reads ({s})", .{ replay_path, @errorName(err) });
            return error.InvalidJson;
        },
    };
}

/// A replay rendered frame by frame into `out/` (see the file comment).
fn sequence(session: *Session, allocator: Allocator, renderer: ops_mod.Renderer, request: api.CaptureRequest, replay_path: []const u8) api.Error!api.CaptureResult {
    const folder = try resolveOut(session, allocator, request, false);
    errdefer allocator.free(folder);
    var run: Run = try .open(session, allocator, request, replay_path);
    defer run.close();
    var digests: std.ArrayList(u64) = .empty;
    errdefer digests.deinit(allocator);
    var frame: u64 = 0;
    var written: u32 = 0;
    while (frame <= run.last_frame) : (frame += 1) {
        const digest = run.feed(frame);
        if (frame % run.stride == 0) {
            written += 1;
            var name_buffer: [32]u8 = undefined;
            const name = std.fmt.bufPrint(&name_buffer, "frame_{d:0>5}.png", .{written}) catch unreachable;
            const path = std.fs.path.join(allocator, &.{ folder, name }) catch return error.OutOfMemory;
            defer allocator.free(path);
            run.runner.resolveBindings();
            const pixels = try renderFrame(renderer, session.allocator, run.runner, request, run.pose);
            defer session.allocator.free(pixels);
            try writePng(session, allocator, path, request.width, request.height, pixels, true);
            digests.append(allocator, digest) catch return error.OutOfMemory;
            if (request.progress) |progress| progress.report(written, run.pictures());
        }
        try run.step();
    }
    var result = api.CaptureResult{
        .path = folder,
        .frames = written,
        .digests = &.{},
        .diverged_frame = run.diverged_frame,
        .expected_digest = run.expected_digest,
        .video = .not_asked,
        .video_path = &.{},
    };
    result.digests = digests.toOwnedSlice(allocator) catch return error.OutOfMemory;
    result.video_path = allocator.dupe(u8, "") catch return error.OutOfMemory;
    log.info("capture: {d} frames of {d}x{d} in {s}{s}", .{ written, request.width, request.height, folder, if (result.diverged_frame == null) "" else " (DIVERGED)" });
    if (request.video and written > 0) try joinVideo(session, allocator, &result, folder, request.fps);
    return result;
}

/// Join `folder`'s frames into `video_name` with ffmpeg, when it is on PATH.
fn joinVideo(session: *Session, allocator: Allocator, result: *api.CaptureResult, folder: []const u8, fps: u32) api.Error!void {
    const ffmpeg = (program_path.find(allocator, session.io, "ffmpeg") catch return error.OutOfMemory) orelse {
        result.video = .no_ffmpeg;
        log.info("capture: no ffmpeg on PATH; the frames are kept, no video", .{});
        return;
    };
    defer allocator.free(ffmpeg);
    const pattern = std.fs.path.join(allocator, &.{ folder, "frame_%05d.png" }) catch return error.OutOfMemory;
    defer allocator.free(pattern);
    const video_path = std.fs.path.join(allocator, &.{ folder, video_name }) catch return error.OutOfMemory;
    errdefer allocator.free(video_path);
    var rate_buffer: [16]u8 = undefined;
    const rate = std.fmt.bufPrint(&rate_buffer, "{d}", .{fps}) catch unreachable;
    const argv = [_][]const u8{ ffmpeg, "-y", "-loglevel", "error", "-framerate", rate, "-i", pattern, "-c:v", "libx264", "-pix_fmt", "yuv420p", "-crf", "18", video_path };
    var environ = program_path.childEnviron(allocator) catch null;
    defer if (environ) |*map| map.deinit();
    const run = child_run.runUnheld(allocator, session.io, .{
        .argv = &argv,
        .environ_map = if (environ) |*map| map else null,
        .create_no_window = true,
        .stdout_limit = .limited(1 << 16),
        .stderr_limit = .limited(1 << 16),
    }) catch |err| {
        result.video = .failed;
        log.err("capture: ffmpeg could not run ({s}); the frames are kept", .{@errorName(err)});
        allocator.free(video_path);
        return;
    };
    defer allocator.free(run.stdout);
    defer allocator.free(run.stderr);
    const ok = switch (run.term) {
        .exited => |code| code == 0,
        else => false,
    };
    if (!ok) {
        result.video = .failed;
        log.err("capture: ffmpeg failed: {s}", .{std.mem.trim(u8, run.stderr, " \r\n")});
        allocator.free(video_path);
        return;
    }
    allocator.free(result.video_path);
    result.video_path = video_path;
    result.video = .written;
    log.info("capture: video written: {s}", .{video_path});
}

fn from(ctx: *anyopaque) *Session {
    return @ptrCast(@alignCast(ctx));
}

/// Log the detail of a failure (in the `ops` scope) and return its `api.Error`.
fn opsFail(comptime what: []const u8, detail: anytype, mapped: api.Error) api.Error {
    ops_log.err(what ++ ": {s}", .{detail});
    return mapped;
}

/// `.zigame/screenshots/<UTC timestamp>.png`, project-relative. Caller frees.
pub fn defaultScreenshotPath(self: *Session, allocator: Allocator) error{OutOfMemory}![]u8 {
    const now = std.Io.Timestamp.now(self.io, .real);
    const millis = now.toMilliseconds();
    const secs: u64 = @intCast(@max(0, @divFloor(millis, 1000)));
    const epoch_seconds = std.time.epoch.EpochSeconds{ .secs = secs };
    const year_day = epoch_seconds.getEpochDay().calculateYearDay();
    const month_day = year_day.calculateMonthDay();
    const day_seconds = epoch_seconds.getDaySeconds();
    return std.fmt.allocPrint(allocator, ".zigame/screenshots/{d:0>4}{d:0>2}{d:0>2}-{d:0>2}{d:0>2}{d:0>2}-{d:0>3}.png", .{
        year_day.year,
        month_day.month.numeric(),
        month_day.day_index + 1,
        day_seconds.getHoursIntoDay(),
        day_seconds.getMinutesIntoHour(),
        day_seconds.getSecondsIntoMinute(),
        @as(u64, @intCast(@mod(millis, 1000))),
    });
}

/// `capture` (docs/RENDERING.md → "Capture"): `ops/capture_ops.zig`.
pub fn opCapture(ctx: *anyopaque, allocator: Allocator, request: api.CaptureRequest) api.Error!api.CaptureResult {
    return capture(from(ctx), allocator, request);
}

/// Free a `capture` result.
pub fn freeCaptureResult(allocator: Allocator, result: api.CaptureResult) void {
    freeResult(allocator, result);
}

/// The `screenshot` op: `Session.ops()` calls it through the vtable.
pub fn opScreenshot(ctx: *anyopaque, request: api.ScreenshotRequest) api.Error!void {
    const self = from(ctx);
    const absolute = try screenshotPath(self, request);
    defer self.allocator.free(absolute);

    const pixels = try screenshotPixels(self, request);
    defer self.allocator.free(pixels);
    try writeScreenshot(self, absolute, request.width, request.height, pixels);
    if (request.bookmark) |key| {
        ops_log.info("screenshot written: {s} ({d}x{d}, camera bookmark {s})", .{ request.path, request.width, request.height, key });
    } else {
        ops_log.info("screenshot written: {s} ({d}x{d}, {s} camera)", .{ request.path, request.width, request.height, @tagName(request.camera) });
    }
    const drawn = request.debug_draw orelse self.debug_draw;
    if (drawn.any()) {
        var buffer: [@import("../debug_draw/toggles.zig").max_list_len]u8 = undefined;
        ops_log.info("  with debug draw: {s}", .{drawn.format(&buffer)});
    }
}

/// Where `request`'s picture goes, once nothing about it is refused. Inside the
/// project and a .png, unless the command line asked: the tool runs without a
/// prompt. Free it with the session's allocator.
pub fn screenshotPath(self: *Session, request: api.ScreenshotRequest) api.Error![]u8 {
    try checkScreenshot(self, request);
    if (request.allow_outside_project and std.fs.path.isAbsolute(request.path)) return self.allocator.dupe(u8, request.path);
    if (!request.allow_outside_project and !std.ascii.endsWithIgnoreCase(request.path, ".png")) {
        return opsFail("screenshot: the path must end in .png", request.path, error.InvalidField);
    }
    return self.resolveInside(request.path);
}

/// What a screenshot refuses before it draws: no renderer, a size the GPU has
/// no texture for. The detail is logged.
fn checkScreenshot(self: *Session, request: api.ScreenshotRequest) api.Error!void {
    if (self.renderer == null) return opsFail("screenshot", "no renderer in this session", error.NotSupported);
    if (request.width == 0 or request.height == 0) return opsFail("screenshot", "size must be at least 1x1", error.InvalidField);
    if (request.width > api.max_render_side or request.height > api.max_render_side) {
        return opsFail("screenshot", "at most 8192 pixels on a side (the GPU's texture limit)", error.InvalidField);
    }
}

/// **A screenshot's pixels**, RGBA8 rows top to bottom, no file written: what
/// `screenshot` encodes and `play_look`'s contact sheet composes. `request.path`
/// is not read. Free them with the session's allocator.
pub fn screenshotPixels(self: *Session, request: api.ScreenshotRequest) api.Error![]u8 {
    try checkScreenshot(self, request);
    const renderer = self.renderer.?;
    // **One resolution pass before the render.** A screenshot may be the
    // first thing that ever happens to a freshly loaded session, and a
    // `{name}` binding is substituted by the tick — which a headless
    // `zigame screenshot` never runs. Without this the CLI pictures
    // "Pickups: {coins} / {total}" while the editor pictures "0 / 3".
    self.resolveBindings();
    // A saved camera view (`--camera Tower`, the tool's `camera: "2"`):
    // resolved here, so every door names a bookmark the same way.
    const pose: ?api.CameraPose = if (request.bookmark) |key| blk: {
        const saved = editor_settings.bookmarksOf(self.project.manifest().editor);
        const bookmark = saved.find(key) orelse return opsFail("screenshot: no camera bookmark called", key, error.NotFound);
        break :blk ops_mod.poseOf(bookmark);
    } else null;
    // The debug-draw layers this ONE render draws: the request's, or what
    // the person has on. Cleared after, so nothing else draws them.
    self.render_debug_draw = request.debug_draw orelse self.debug_draw;
    defer self.render_debug_draw = .{};
    self.render_view = request.view;
    self.render_view_seen = request.seen;
    defer {
        self.render_view = .none;
        self.render_view_seen = null;
    }
    self.window_light = .{ .takes = request.lacks_light != null };
    defer {
        if (request.lacks_light) |lacks| lacks.* = self.window_light.lacks;
        self.window_light = .{};
    }
    // A screen that has not had a frame yet is pictured as it comes to stand.
    self.screen_state.motion.is_picture = true;
    defer self.screen_state.motion.is_picture = false;
    // The procedural worlds exist before the renderer streams them for
    // this picture (a `zigame screenshot` process has never pumped).
    procgen_ops.sync(self);
    const rendered = if (pose) |view|
        renderer.renderPose(self.allocator, self, view, request.width, request.height)
    else
        renderer.renderSession(self.allocator, self, request.camera, request.width, request.height);
    return rendered catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.NotSupported => opsFail("screenshot", "this renderer cannot draw a saved camera view", error.NotSupported),
        else => opsFail("screenshot: render", picture_errors.words(err), picture_errors.of(err)),
    };
}

/// Encode `pixels` as the PNG at `absolute`, its folders made.
pub fn writeScreenshot(self: *Session, absolute: []const u8, width: u32, height: u32, pixels: []const u8) api.Error!void {
    const encoded = png.encodeRgba(self.allocator, width, height, pixels) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return opsFail("screenshot: encode", @errorName(err), error.RenderFailed),
    };
    defer self.allocator.free(encoded);

    const cwd = std.Io.Dir.cwd();
    if (std.fs.path.dirname(absolute)) |dir| {
        cwd.createDirPath(self.io, dir) catch |err| return opsFail("screenshot: create directory", @errorName(err), error.IoFailed);
    }
    cwd.writeFile(self.io, .{ .sub_path = absolute, .data = encoded }) catch |err| return opsFail("screenshot: write", @errorName(err), error.IoFailed);
}

test {
    _ = @import("capture_ops_tests.zig");
    _ = @import("video_capture.zig");
}
