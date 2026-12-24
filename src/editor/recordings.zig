//! **The recordings of this session**, for the notice over the picture and the
//! chat's card (`recording_card.zig` draws both): each one's `.replay` (the
//! person's inputs, in `replays/`), the picture that stands for it and the
//! video made from it. The video is made beside the editor, one at a time
//! (`video_maker.zig`), and both are in `.zigame/videos/`, which git ignores,
//! under the recording's own name.
//!
//! The preview owns the shelf and steps it once a frame; the chat has a pointer
//! to it, and what one pane asks of the other (Watch, Attach to chat) waits
//! here until it is taken.
const std = @import("std");
const builtin = @import("builtin");
const harness = @import("../harness/harness.zig");
const checkpoint_pictures = @import("../ops/checkpoint_pictures.zig");
const video_capture = @import("../ops/video_capture.zig");
const replay_engine = @import("../ops/replay_engine.zig");
const engine_release = @import("../package/engine_release.zig");
const video_maker = @import("video_maker.zig");
const reveal = @import("reveal.zig");
const blocking_io = @import("../util/blocking_io.zig");
const ops_mod = @import("../ops/ops.zig");
const log = @import("../util/log.zig").scoped(.preview);

const Allocator = std.mem.Allocator;
const Session = ops_mod.Session;

/// Where the videos and their pictures are, project-relative.
pub const folder = ".zigame/videos";
/// A shorter recording is a slip of the finger, and is not kept.
pub const min_frames: u64 = 60;
/// How tall a video is. Its width follows the picture it was recorded in.
pub const video_height: u32 = 720;
/// A picture of ours is far smaller; a larger file is not one.
const max_still_bytes: usize = 2 * 1024 * 1024;
/// The first picture of a recording, and then one each time it is twice as
/// long: the last one taken is always from its second half.
const first_still: u64 = 45;

pub const State = enum {
    /// There is only the `.replay`.
    none,
    /// Its turn has not come.
    waiting,
    making,
    ready,
    /// `Item.reason` says why there is no video.
    failed,
};

pub const Item = struct {
    /// The `.replay`, project-relative.
    path: []const u8,
    /// Frames of play it holds.
    frames: u64,
    /// PNG bytes, or empty. One address for as long as the shelf lives, which
    /// is how a drawn picture is told from another (`thumbnail.zig`).
    still: []u8 = &.{},
    state: State = .none,
    /// Pictures of the video made, of how many. 0 of 0 until it has started.
    done: u64 = 0,
    total: u64 = 0,
    /// The video's file, project-relative, once it is there.
    video_buffer: [160]u8 = undefined,
    video_len: usize = 0,
    bytes: u64 = 0,
    reason_buffer: [160]u8 = undefined,
    reason_len: usize = 0,
    recorder_buffer: [engine_release.max_version_bytes]u8 = undefined,
    recorder_len: usize = 0,

    pub fn video(self: *const Item) []const u8 {
        return self.video_buffer[0..self.video_len];
    }

    /// The zigame that recorded it, when that is another one than this; else
    /// "". Watch and the video play it on this one all the same.
    pub fn recorder(self: *const Item) []const u8 {
        return self.recorder_buffer[0..self.recorder_len];
    }

    pub fn reason(self: *const Item) []const u8 {
        return self.reason_buffer[0..self.reason_len];
    }

    /// Whole seconds of play.
    pub fn seconds(self: *const Item) u64 {
        return self.frames / frames_per_second;
    }

    /// How much of the video is made, 0 to 1.
    pub fn progress(self: *const Item) f32 {
        if (self.total == 0) return 0;
        return @floatCast(@min(1, @as(f64, @floatFromInt(self.done)) / @as(f64, @floatFromInt(self.total))));
    }

    fn fail(self: *Item, words: []const u8) void {
        self.state = .failed;
        self.reason_len = @min(words.len, self.reason_buffer.len);
        std.mem.copyForwards(u8, self.reason_buffer[0..self.reason_len], words[0..self.reason_len]);
    }
};

pub const frames_per_second: u64 = @intFromFloat(@round(1 / Session.fixed_dt));

pub const Shelf = struct {
    allocator: Allocator,
    items: std.ArrayList(*Item) = .empty,
    /// Null until a video is asked for; a test sets its own.
    maker: ?video_maker.Maker = null,
    process_maker: ?*video_maker.ProcessMaker = null,
    making: ?*Item = null,
    /// The picture of the recording that is running.
    draft: []u8 = &.{},
    next_still: u64 = first_still,
    /// Watch was pressed on this one (the preview takes it).
    watch: ?*Item = null,
    /// Attach to chat was pressed on this one (the chat takes it).
    attach: ?*Item = null,
    /// Where Show in folder goes in a test.
    revealed: ?*reveal.Recorder = null,

    pub fn init(allocator: Allocator) Shelf {
        return .{ .allocator = allocator };
    }

    /// Ends a video that is being made: half of one is no use.
    pub fn deinit(self: *Shelf, session: *Session) void {
        if (self.making) |item| {
            if (self.maker) |maker| maker.stop();
            self.discardParts(session, item);
        }
        self.making = null;
        if (self.process_maker) |made| made.destroy();
        self.process_maker = null;
        self.maker = null;
        for (self.items.items) |item| {
            self.allocator.free(item.path);
            self.allocator.free(item.still);
            self.allocator.destroy(item);
        }
        self.items.deinit(self.allocator);
        self.items = .empty;
        self.allocator.free(self.draft);
        self.draft = &.{};
    }

    // ─── While recording ────────────────────────────────────────────────

    /// A recording begins: no picture of it yet.
    pub fn begin(self: *Shelf) void {
        self.allocator.free(self.draft);
        self.draft = &.{};
        self.next_still = first_still;
    }

    /// Once a frame while one runs, `frames` in: takes its picture now and then.
    pub fn follow(self: *Shelf, session: *Session, frames: u64) void {
        if (frames < self.next_still) return;
        self.next_still = @max(first_still, frames * 2);
        const still = checkpoint_pictures.snapshot(session, self.allocator) catch |err| {
            // No GPU in this session, or a frame that could not be drawn: the
            // recording has no picture, or keeps the one before.
            log.debug("a recording's picture: {s}", .{@errorName(err)});
            return;
        };
        self.allocator.free(self.draft);
        self.draft = still;
    }

    // ─── The list ───────────────────────────────────────────────────────

    /// A recording was just written to `path` (copied): keep its picture beside
    /// its video and make the video.
    pub fn add(self: *Shelf, session: *Session, path: []const u8, frames: u64) Allocator.Error!*Item {
        const item = try self.append(path, frames);
        item.still = self.draft;
        self.draft = &.{};
        if (item.still.len > 0) {
            var buffer: [160]u8 = undefined;
            if (fileFor(&buffer, path, ".png")) |still| session.project.writeFile(still, item.still) catch |err| {
                log.warn("a recording's picture was not kept: {s}", .{@errorName(err)});
            };
        }
        self.make(item);
        return item;
    }

    pub fn find(self: *const Shelf, path: []const u8) ?*Item {
        for (self.items.items) |item| if (std.mem.eql(u8, item.path, path)) return item;
        return null;
    }

    /// The recording at `path`, with what an earlier session made of it.
    pub fn open(self: *Shelf, session: *Session, path: []const u8, frames: u64) ?*Item {
        if (self.find(path)) |item| return item;
        const item = self.append(path, frames) catch return null;
        var buffer: [160]u8 = undefined;
        if (fileFor(&buffer, path, ".png")) |still| item.still = self.readStill(session, still);
        self.readRecorder(session, item);
        _ = self.findVideo(session, item);
        return item;
    }

    fn readRecorder(self: *Shelf, session: *Session, item: *Item) void {
        var arena: std.heap.ArenaAllocator = .init(self.allocator);
        defer arena.deinit();
        const absolute = session.project.resolve(arena.allocator(), item.path) catch return;
        const version = replay_engine.recorderOf(session, arena.allocator(), absolute) catch return;
        item.recorder_len = @min(version.len, item.recorder_buffer.len);
        @memcpy(item.recorder_buffer[0..item.recorder_len], version[0..item.recorder_len]);
    }

    fn append(self: *Shelf, path: []const u8, frames: u64) Allocator.Error!*Item {
        const item = try self.allocator.create(Item);
        errdefer self.allocator.destroy(item);
        item.* = .{ .path = try self.allocator.dupe(u8, path), .frames = frames };
        errdefer self.allocator.free(item.path);
        try self.items.append(self.allocator, item);
        return item;
    }

    fn readStill(self: *Shelf, session: *Session, path: []const u8) []u8 {
        const absolute = session.project.resolve(self.allocator, path) catch return &.{};
        defer self.allocator.free(absolute);
        return std.Io.Dir.cwd().readFileAlloc(session.io, absolute, self.allocator, .limited(max_still_bytes)) catch &.{};
    }

    // ─── The videos ─────────────────────────────────────────────────────

    /// Ask for `item`'s video. Nothing when it is there or on its way.
    pub fn make(self: *Shelf, item: *Item) void {
        switch (item.state) {
            .none, .failed => {},
            .waiting, .making, .ready => return,
        }
        if (self.maker == null and !builtin.is_test) {
            self.process_maker = video_maker.ProcessMaker.create(self.allocator, blocking_io.io());
            if (self.process_maker) |made| self.maker = made.maker();
        }
        if (self.maker == null) return item.fail("this zigame cannot start another of itself");
        item.done = 0;
        item.total = 0;
        item.state = .waiting;
    }

    /// Once a frame: hear from the video being made, or start the next.
    pub fn step(self: *Shelf, session: *Session) void {
        const maker = self.maker orelse return;
        if (self.making) |item| {
            switch (maker.poll()) {
                .running => |progress| {
                    item.done = progress.done;
                    item.total = progress.total;
                },
                .ended => {
                    self.making = null;
                    if (!self.findVideo(session, item)) {
                        var words: [160]u8 = undefined;
                        const reason = maker.reason(&words);
                        item.fail(if (reason.len > 0) reason else "the run that makes it ended early");
                        self.discardParts(session, item);
                    }
                    maker.stop();
                },
            }
            return;
        }
        for (self.items.items) |item| {
            if (item.state != .waiting) continue;
            return self.startMaking(session, maker, item);
        }
    }

    fn startMaking(self: *Shelf, session: *Session, maker: video_maker.Maker, item: *Item) void {
        var buffer: [160]u8 = undefined;
        const video = fileFor(&buffer, item.path, video_capture.mp4_extension) orelse return item.fail("its name is too long");
        // Refused through a symbolic link, as every write into a project is.
        const target = session.project.resolveForWrite(self.allocator, video) catch return item.fail(folder ++ " leads out of the project");
        self.allocator.free(target);
        const size = videoSize(self.viewport(session, item.path));
        if (!maker.start(.{
            .root = session.project.root,
            .replay = item.path,
            .video = video,
            .width = size[0],
            .height = size[1],
            .trusted = session.trusted,
        })) {
            var words: [160]u8 = undefined;
            const reason = maker.reason(&words);
            return item.fail(if (reason.len > 0) reason else "it could not be started");
        }
        item.state = .making;
        self.making = item;
    }

    /// The size of the picture it was recorded in, from the recording's first
    /// line; 0 x 0 when it does not say.
    fn viewport(self: *Shelf, session: *Session, path: []const u8) [2]u32 {
        const absolute = session.project.resolve(self.allocator, path) catch return .{ 0, 0 };
        defer self.allocator.free(absolute);
        const buffer = self.allocator.alloc(u8, replay_engine.first_line_bytes) catch return .{ 0, 0 };
        defer self.allocator.free(buffer);
        const text = std.Io.Dir.cwd().readFile(session.io, absolute, buffer) catch return .{ 0, 0 };
        var recording = harness.replay.parseHeader(self.allocator, text) catch return .{ 0, 0 };
        defer recording.deinit();
        return recording.header.viewport;
    }

    /// Whether `item`'s video is on disk; it is ready then.
    fn findVideo(self: *Shelf, session: *Session, item: *Item) bool {
        for ([_][]const u8{ video_capture.mp4_extension, video_capture.avi_extension }) |extension| {
            const path = fileFor(&item.video_buffer, item.path, extension) orelse return false;
            const absolute = session.project.resolve(self.allocator, path) catch continue;
            defer self.allocator.free(absolute);
            const stat = std.Io.Dir.cwd().statFile(session.io, absolute, .{}) catch continue;
            if (stat.kind != .file or stat.size == 0) continue;
            item.video_len = path.len;
            item.bytes = stat.size;
            item.state = .ready;
            return true;
        }
        return false;
    }

    /// What a stopped maker leaves half written.
    fn discardParts(self: *Shelf, session: *Session, item: *const Item) void {
        for (video_capture.part_extensions) |extension| {
            var buffer: [160]u8 = undefined;
            const path = fileFor(&buffer, item.path, extension) orelse continue;
            const absolute = session.project.resolve(self.allocator, path) catch continue;
            defer self.allocator.free(absolute);
            std.Io.Dir.cwd().deleteFile(session.io, absolute) catch {};
        }
    }

    /// Show in folder: the video, or the `.replay` where there is none.
    pub fn show(self: *Shelf, session: *Session, item: *const Item) void {
        const path = if (item.state == .ready) item.video() else item.path;
        const absolute = session.project.resolve(self.allocator, path) catch return;
        defer self.allocator.free(absolute);
        reveal.show(absolute, self.revealed);
    }

    pub fn takeWatch(self: *Shelf) ?*Item {
        defer self.watch = null;
        return self.watch;
    }

    pub fn takeAttach(self: *Shelf) ?*Item {
        defer self.attach = null;
        return self.attach;
    }
};

/// `replays/a.replay` → `.zigame/videos/a<extension>`, or null when `buffer`
/// cannot hold it.
pub fn fileFor(buffer: []u8, replay_path: []const u8, extension: []const u8) ?[]u8 {
    return std.fmt.bufPrint(buffer, folder ++ "/{s}{s}", .{ std.fs.path.stem(replay_path), extension }) catch null;
}

/// 720 tall and as wide as the picture was, on an even number of pixels (what
/// a video's colour is stored in). 1280 x 720 when it is not known.
pub fn videoSize(viewport: [2]u32) [2]u32 {
    if (viewport[0] == 0 or viewport[1] == 0) return .{ 1280, video_height };
    const wide = @as(f64, @floatFromInt(viewport[0])) * video_height / @as(f64, @floatFromInt(viewport[1]));
    const half: u32 = @intFromFloat(@round(std.math.clamp(wide, 320, 2560) / 2));
    return .{ half * 2, video_height };
}

test {
    _ = @import("recordings_tests.zig");
}
