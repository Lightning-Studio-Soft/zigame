//! **A recording as one video file** (docs/RENDERING.md → "Capture"): a
//! `.replay` re-run at its fixed step, drawn thirty times a second and written
//! straight into a file, with the sound the game made. It is what the editor's
//! Record button gives a person (`editor/video_maker.zig` runs `zigame capture
//! --replay … --out clip.mp4` beside the editor).
//!
//! The file is the engine's own AVI (`video/avi.zig`), which every desktop
//! plays with nothing installed. Asked for an `.mp4`, ffmpeg makes one from it
//! when it is on `PATH`, a tenth of the size and the one a browser plays, and
//! the AVI goes; without ffmpeg the `.avi` is the answer.
//!
//! It is written beside its final name and renamed when whole, so a video that
//! is there can be played, and one that was stopped halfway is not there.
const std = @import("std");
const api = @import("api.zig");
const ops_mod = @import("ops.zig");
const capture_ops = @import("capture_ops.zig");
const avi = @import("../video/avi.zig");
const jpeg_encode = @import("../image/jpeg_encode.zig");
const child_run = @import("../util/child_run.zig");
const program_path = @import("../util/program_path.zig");
const log = @import("../util/log.zig").scoped(.capture);

const Allocator = std.mem.Allocator;
const Session = ops_mod.Session;

pub const avi_extension = ".avi";
pub const mp4_extension = ".mp4";
/// What a file is called until it is whole.
pub const part_extension = ".part";
const ffmpeg_extension = ".ffmpeg.part";
/// Everything a run that was killed may leave beside the final name.
pub const part_extensions = [_][]const u8{ part_extension, ffmpeg_extension };

/// The JPEG quality of a picture that is the video, and of one ffmpeg will
/// encode again.
const final_quality = 82;
const source_quality = 93;

/// Whether `capture`'s `out` names a video rather than a folder of frames.
pub fn isVideoPath(path: []const u8) bool {
    return std.ascii.endsWithIgnoreCase(path, avi_extension) or std.ascii.endsWithIgnoreCase(path, mp4_extension);
}

/// Render `replay_path` into the one file `request.out` names (see above).
pub fn capture(session: *Session, allocator: Allocator, renderer: ops_mod.Renderer, request: api.CaptureRequest, replay_path: []const u8) api.Error!api.CaptureResult {
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const asked = try capture_ops.resolveOut(session, arena, request, false);
    const base = asked[0 .. asked.len - avi_extension.len];
    // ffmpeg is looked for before the first picture: they are stored finer for it.
    const ffmpeg: ?[]const u8 = if (request.video and std.ascii.endsWithIgnoreCase(asked, mp4_extension))
        program_path.find(arena, session.io, "ffmpeg") catch return error.OutOfMemory
    else
        null;

    var run: capture_ops.Run = try .open(session, allocator, request, replay_path);
    defer run.close();
    const part = try join(arena, base, part_extension);
    const cwd = std.Io.Dir.cwd();
    const pictures = write(session, renderer, request, &run, part, if (ffmpeg != null) source_quality else final_quality) catch |err| {
        cwd.deleteFile(session.io, part) catch {};
        return err;
    };

    var made: ?[]const u8 = null;
    if (ffmpeg) |program| {
        const mp4 = try join(arena, base, mp4_extension);
        if (try convert(session, arena, program, part, try join(arena, base, ffmpeg_extension), mp4)) {
            cwd.deleteFile(session.io, part) catch {};
            made = mp4;
        }
    }
    const path = made orelse blk: {
        const own = try join(arena, base, avi_extension);
        cwd.rename(part, cwd, own, session.io) catch |err| {
            log.err("capture: {s} could not take its name ({s})", .{ part, @errorName(err) });
            return error.IoFailed;
        };
        break :blk own;
    };
    log.info("capture: {d} pictures of {d}x{d} in {s}{s}", .{ pictures, request.width, request.height, path, if (run.diverged_frame == null) "" else " (DIVERGED)" });
    const owned = allocator.dupe(u8, path) catch return error.OutOfMemory;
    errdefer allocator.free(owned);
    return .{
        .path = owned,
        .frames = pictures,
        .digests = &.{},
        .diverged_frame = run.diverged_frame,
        .expected_digest = run.expected_digest,
        .video = .written,
        .video_path = allocator.dupe(u8, path) catch return error.OutOfMemory,
    };
}

fn join(arena: Allocator, base: []const u8, extension: []const u8) error{OutOfMemory}![]const u8 {
    return std.mem.concat(arena, u8, &.{ base, extension });
}

/// The run, drawn and heard, into an AVI at `path`; answers the pictures in it.
fn write(session: *Session, renderer: ops_mod.Renderer, request: api.CaptureRequest, run: *capture_ops.Run, path: []const u8, quality: u8) api.Error!u32 {
    const allocator = session.allocator;
    const cwd = std.Io.Dir.cwd();
    if (std.fs.path.dirname(path)) |folder| cwd.createDirPath(session.io, folder) catch |err| return failed("create the folder of", path, err);
    const file = cwd.createFile(session.io, path, .{}) catch |err| return failed("create", path, err);
    defer file.close(session.io);

    var sound: Sound = .of(run);
    defer sound.deinit(allocator);
    const encoder = jpeg_encode.Encoder.init(request.width, request.height, quality) catch return error.InvalidField;
    // What the pictures come to a second, not what was asked: 25 of a 60 Hz
    // game is every second step, which is 30.
    const rate: u32 = @max(1, @as(u32, @intFromFloat(@round(run.step_rate / @as(f64, @floatFromInt(run.stride))))));
    var video = avi.Writer.init(allocator, session.io, file, .{
        .width = request.width,
        .height = request.height,
        .fps = rate,
        .sound = sound.track,
    }) catch |err| return failed("write", path, err);
    defer video.deinit();
    var picture: std.ArrayList(u8) = .empty;
    defer picture.deinit(allocator);

    var frame: u64 = 0;
    while (frame <= run.last_frame) : (frame += 1) {
        _ = run.feed(frame);
        if (frame % run.stride == 0) {
            // What was heard since the last picture lies between the two.
            try sound.flush(&video, path);
            if (video.isFull()) {
                log.warn("capture: {s} is as long as a video can be; the rest of the recording is left out", .{path});
                break;
            }
            run.runner.resolveBindings();
            const pixels = try capture_ops.renderFrame(renderer, allocator, run.runner, request, run.pose);
            defer allocator.free(pixels);
            picture.clearRetainingCapacity();
            encoder.encode(allocator, pixels, &picture) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return failed("encode a picture of", path, err),
            };
            video.picture(picture.items) catch |err| return failed("write", path, err);
            if (request.progress) |progress| progress.report(video.pictures, run.pictures());
        }
        try run.step();
        try sound.listen(allocator, run);
    }
    try sound.flush(&video, path);
    video.finish() catch |err| return failed("write", path, err);
    return video.pictures;
}

fn failed(comptime what: []const u8, path: []const u8, err: anyerror) api.Error {
    if (err == error.OutOfMemory) return error.OutOfMemory;
    log.err("capture: could not " ++ what ++ " {s} ({s})", .{ path, @errorName(err) });
    return error.IoFailed;
}

/// The runner's mix, taken a step at a time: with no sound device its engine
/// mixes when it is asked (`audio/engine.zig` → `readFrames`), so what is
/// heard is exactly what the steps drawn made.
const Sound = struct {
    /// Null when this run has no such mix: the video is silent.
    track: ?avi.Sound,
    /// Sample frames owed that were not a whole number.
    owed: f64 = 0,
    mixed: std.ArrayList(f32) = .empty,
    waiting: std.ArrayList(i16) = .empty,

    fn of(run: *const capture_ops.Run) Sound {
        const audio = run.runner.audio orelse return .{ .track = null };
        if (audio.mode != .no_device) return .{ .track = null };
        const channels = audio.channels();
        if (channels == 0 or channels > 2) return .{ .track = null };
        return .{ .track = .{ .rate = audio.sampleRate(), .channels = @intCast(channels) } };
    }

    fn deinit(self: *Sound, allocator: Allocator) void {
        self.mixed.deinit(allocator);
        self.waiting.deinit(allocator);
    }

    /// One fixed step's worth of the mix.
    fn listen(self: *Sound, allocator: Allocator, run: *capture_ops.Run) error{OutOfMemory}!void {
        const track = self.track orelse return;
        self.owed += @as(f64, @floatFromInt(track.rate)) / run.step_rate;
        const frames: usize = @intFromFloat(@floor(self.owed));
        self.owed -= @floatFromInt(frames);
        try self.mixed.resize(allocator, frames * track.channels);
        const got = run.runner.audio.?.readFrames(self.mixed.items) * track.channels;
        // Never a gap: a mix that came short is silence, or the sound would
        // run ahead of the picture from there on.
        @memset(self.mixed.items[@min(got, self.mixed.items.len)..], 0);
        try self.waiting.ensureUnusedCapacity(allocator, self.mixed.items.len);
        for (self.mixed.items) |level| self.waiting.appendAssumeCapacity(sample(level));
    }

    fn flush(self: *Sound, video: *avi.Writer, path: []const u8) api.Error!void {
        video.samples(self.waiting.items) catch |err| return failed("write", path, err);
        self.waiting.clearRetainingCapacity();
    }
};

/// One level of the mix as a 16-bit sample; past full scale it is held there.
fn sample(level: f32) i16 {
    if (!std.math.isFinite(level)) return 0;
    return @intFromFloat(@round(std.math.clamp(level, -1, 1) * 32_767));
}

/// ffmpeg's MP4 of the AVI at `from`, made at `through` and renamed to `into`.
/// False when it could not (logged): the AVI is the video then.
fn convert(session: *Session, arena: Allocator, ffmpeg: []const u8, from: []const u8, through: []const u8, into: []const u8) api.Error!bool {
    const argv = [_][]const u8{
        ffmpeg, "-y",                                                                        "-loglevel",    "error", "-f",   "avi",     "-i",        from,
        // H.264 wants even sides, and players the television range of levels.
        "-vf",  "scale=trunc(iw/2)*2:trunc(ih/2)*2:in_range=pc:out_range=tv,format=yuv420p", "-color_range", "tv",    "-c:v", "libx264", "-preset",   "veryfast",
        "-crf", "20",                                                                        "-c:a",         "aac",   "-b:a", "160k",    "-movflags", "+faststart",
        "-f",   "mp4",                                                                       through,
    };
    var environ = program_path.childEnviron(arena) catch null;
    const cwd = std.Io.Dir.cwd();
    const ran = child_run.runUnheld(arena, session.io, .{
        .argv = &argv,
        .environ_map = if (environ) |*map| map else null,
        .create_no_window = true,
        .stdout_limit = .limited(1 << 16),
        .stderr_limit = .limited(1 << 16),
    }) catch |err| {
        log.warn("capture: ffmpeg could not run ({s}); the video is an .avi", .{@errorName(err)});
        return false;
    };
    const ok = switch (ran.term) {
        .exited => |code| code == 0,
        else => false,
    };
    if (!ok) {
        log.warn("capture: ffmpeg failed, the video is an .avi: {s}", .{std.mem.trim(u8, ran.stderr, " \r\n")});
        cwd.deleteFile(session.io, through) catch {};
        return false;
    }
    cwd.rename(through, cwd, into, session.io) catch |err| {
        log.warn("capture: {s} could not take its name ({s}); the video is an .avi", .{ through, @errorName(err) });
        cwd.deleteFile(session.io, through) catch {};
        return false;
    };
    return true;
}

test {
    _ = @import("video_capture_tests.zig");
}
