//! **The game played for a report, in a session nobody sees**
//! (docs/TESTING.md → "Why is it slow?", "What holds the memory?"): from a
//! scene or from a recording, one frame at a time, with its picture drawn
//! whenever the report wants one. It can be played again from the start: a
//! run from the same start is the same run (`replay_run.zig`).
const std = @import("std");
const api = @import("api.zig");
const ops_mod = @import("ops.zig");
const replay_run = @import("replay_run.zig");
const frame_history_ops = @import("frame_history_ops.zig");
const perf_ops = @import("perf_ops.zig");
const gameflow_ops = @import("gameflow_ops.zig");
const procgen_ops = @import("procgen_ops.zig");
const harness = @import("../harness/harness.zig");

const log = @import("../util/log.zig").scoped(.ops);
const Session = ops_mod.Session;
const Replay = harness.replay.Replay;

/// Pictures drawn of one moment before a time of it is believed: that many
/// in any case, that many more where the graphics card is quick or was asleep,
/// and as long as they get quicker, but no longer than this.
const least_pictures = 3;
const few_pictures = 6;
const enough_pictures = 12;
const waking_ns = 100 * std.time.ns_per_ms;
const longest_ns = 250 * std.time.ns_per_ms;

fn fail(comptime what: []const u8, detail: []const u8, mapped: api.Error) api.Error {
    log.err(what ++ ": {s}", .{detail});
    return mapped;
}

pub const Options = struct {
    /// Play this instead of a scene.
    recording: ?*const Replay = null,
    /// Where it starts without one. Empty: the open scene, or the project's
    /// own.
    scene: []const u8 = "",
    /// The picture's size. 0: the recording's, or 1920 x 1080.
    width: u32 = 0,
    height: u32 = 0,

    /// What a report's request says of the run it wants.
    pub fn of(request: anytype, recording: ?*const Replay) Options {
        return .{ .recording = recording, .scene = request.scene, .width = request.width, .height = request.height };
    }
};

/// The game being played for a report.
pub const Run = struct {
    session: *Session,
    renderer: ?ops_mod.Renderer,
    recording: ?*const Replay,
    scene: []const u8,
    width: u32,
    height: u32,
    /// What every time of it is read from: other programs take none of it.
    work: *harness.WorkClock,
    /// Holds the name of the folder its saves go to (`replay_run.lendSaves`).
    saves: std.heap.ArenaAllocator,
    /// Frames played since it began.
    frame: u64 = 0,
    /// The last of them, with its picture once that is drawn.
    last: harness.perf.Sample = .{},

    /// What one picture took. The graphics card's side is null where nothing
    /// timed it whole: a wait for it is no time of it.
    pub const Drawing = struct { cpu_ns: u64 = 0, gpu_ns: ?u64 = null };

    /// Open the session it is played in. Close that with `deinit`.
    pub fn open(self: *Session, options: Options) api.Error!Run {
        const session = try replay_run.open("perf", self);
        errdefer session.deinit();
        const work = try self.host_allocator.create(harness.WorkClock);
        work.* = .init(self.perfClock());
        session.setPerfClock(work.clock());
        // The report says it: no budget warning, and no stop at an error.
        session.perf.enabled = false;
        session.pause_on_error = false;
        var size = [2]u32{ 1920, 1080 };
        // The screens are laid out for the window it was recorded in.
        if (options.recording) |recorded| size = recorded.header.viewport;
        if (options.width != 0 and options.height != 0) size = .{ options.width, options.height };
        const draws = if (self.renderer) |renderer| renderer.vtable.renderFrame != null else false;
        return .{
            .session = session,
            .work = work,
            .saves = .init(self.host_allocator),
            .renderer = if (draws) self.renderer else null,
            .recording = options.recording,
            .scene = if (options.scene.len != 0) options.scene else self.scene_path orelse "",
            .width = std.math.clamp(size[0], 1, api.max_render_side),
            .height = std.math.clamp(size[1], 1, api.max_render_side),
        };
    }

    pub fn deinit(self: *Run) void {
        const allocator = self.session.host_allocator;
        replay_run.dropSaves(self.session);
        self.saves.deinit();
        self.session.deinit();
        self.work.deinit();
        allocator.destroy(self.work);
    }

    /// Play from the start, which is the same start every time.
    pub fn begin(self: *Run) api.Error!void {
        const session = self.session;
        self.frame = 0;
        try session.ops().setPlayState(.stopped);
        _ = gameflow_ops.beginScratch(session);
        replay_run.dropSaves(session);
        _ = self.saves.reset(.retain_capacity);
        try replay_run.lendSaves(session, self.saves.allocator());
        if (self.recording) |recorded| return replay_run.begin("perf", session, recorded);
        session.ui_width = self.width;
        session.ui_height = self.height;
        if (self.scene.len != 0) {
            try session.ops().loadScene(self.scene);
        } else session.loadDefaultScene() catch |err| return fail("perf: the default scene did not load", @errorName(err), error.NotFound);
        try session.ops().setPlayState(.playing);
    }

    /// One frame of the game, timed.
    pub fn step(self: *Run) api.Error!u64 {
        if (self.recording) |recorded| _ = replay_run.feed("perf", self.session, recorded, self.frame);
        const clock = self.session.perfClock();
        const timings = &self.session.timings;
        const before = timings.totals;
        const before_ns = timings.frame_total_ns;
        const began = clock.now();
        try self.session.ops().step(1);
        const took = spanOf(began, clock.now());
        self.last = .{ .frame = self.frame, .tick_ns = timings.frame_total_ns -| before_ns };
        for (&self.last.systems, timings.totals, before) |*ns, total, old| ns.* = total -| old;
        // A level loaded in it has started the sums again.
        if (timings.frames == 0) self.last.tick_ns = took;
        self.frame += 1;
        return took;
    }

    /// Its picture, timed on both sides. Nothing without a renderer.
    pub fn draw(self: *Run) api.Error!Drawing {
        const renderer = self.renderer orelse return .{};
        const session = self.session;
        procgen_ops.sync(session);
        const clock = session.perfClock();
        const began = clock.now();
        var stats = renderer.renderFrame(session, self.width, self.height) catch |err| return fail("perf: render", @errorName(err), error.RenderFailed);
        const all_ns = spanOf(began, clock.now());
        var drawing = Drawing{ .cpu_ns = stats.encode_ns orelse all_ns };
        if (stats.gpu) |timed| {
            session.gpu_timings.note(timed);
            drawing.gpu_ns = timed.span_ns;
        }
        self.last.systems[@backingInt(harness.perf.System.render)] = drawing.cpu_ns;
        self.last.pictures = 1;
        self.last.screens_ns = @min(perf_ops.takeScreensDrawn(session), drawing.cpu_ns);
        const timed = stats.gpu != null;
        stats.gpu = null;
        session.render_stats = stats;
        perf_ops.notePictureWork(session, &stats.work);
        frame_history_ops.pictureDrawn(session, drawing.cpu_ns, timed);
        return drawing;
    }

    /// Draw the moment it is at until its pictures say how fast they are.
    pub fn warmUp(self: *Run) api.Error!void {
        const renderer = self.renderer orelse return;
        procgen_ops.sync(self.session);
        _ = quickestPicture(self.session, renderer, self.width, self.height) catch |err| return fail("perf: render", @errorName(err), error.RenderFailed);
    }
};

/// **The quickest of a few pictures of the moment a game is at.** The first
/// are drawn cold: shaders are made for them, textures and models are sent,
/// and the graphics card wakes up; and another program can only make one take
/// longer. So they are drawn until they stop getting quicker. The first does
/// not count: a picture rebuilt from the frames before it (`rendering.resolution`)
/// has none yet, and is quicker than any the window shows. Null where the
/// graphics card times none.
pub fn quickestPicture(session: *Session, renderer: ops_mod.Renderer, width: u32, height: u32) anyerror!?harness.gpu_timings.Frame {
    const clock = session.perfClock();
    const began = clock.now();
    var quickest: ?harness.gpu_timings.Frame = null;
    var drawn: u32 = 0;
    // Pictures since one was quicker, by enough to say so.
    var alike: u32 = 0;
    while (true) {
        const stats = try renderer.renderFrame(session, width, height);
        drawn += 1;
        alike += 1;
        if (stats.gpu) |frame| if (drawn > 1) {
            const held_ns = if (quickest) |*held| held.span_ns orelse std.math.maxInt(u64) else std.math.maxInt(u64);
            const ns = frame.span_ns orelse std.math.maxInt(u64);
            if (ns < held_ns - held_ns / 20) alike = 0;
            if (quickest == null or ns < held_ns) quickest = frame.*;
        };
        const spent = spanOf(began, clock.now());
        if (drawn < least_pictures) continue;
        if (stats.gpu == null or spent >= longest_ns) return quickest;
        if (alike >= few_pictures and (drawn >= enough_pictures or spent >= waking_ns)) return quickest;
    }
}

/// How long a run is: what was asked for, or the whole recording.
pub fn lengthOf(frames: u32, recording: ?*const Replay) u64 {
    if (frames != 0) return frames;
    const recorded = recording orelse return 0;
    return @min(recorded.lastFrame() + 1, api.max_bench_frames);
}

fn spanOf(from: i96, to: i96) u64 {
    return @intCast(@max(to - from, 0));
}
