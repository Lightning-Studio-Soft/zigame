//! **Who turns a recording into a video**, one at a time and beside the editor:
//! this engine again, `zigame capture <project> --replay … --out clip.mp4`, in
//! a process of its own. Re-running the recording there leaves the editor's
//! frame, its world and its sound alone, and a video that fails takes nothing
//! with it. `recordings.zig` asks and shows how far it is; a test hands it a
//! `Maker` of its own, so no test starts a process.
const std = @import("std");
const console_card = @import("../agent/console_process.zig");
const engine_store_start = @import("../package/engine_store_start.zig");
const capture_line = @import("../ops/api.zig").CaptureProgress.line_prefix;
const log = @import("../util/log.zig").scoped(.preview);

const Allocator = std.mem.Allocator;

/// Pictures a second in a recording's video.
pub const fps = 30;

pub const Request = struct {
    /// The project's folder, absolute.
    root: []const u8,
    /// The recording, project-relative.
    replay: []const u8,
    /// The video to make, project-relative and an `.mp4`; without ffmpeg it is
    /// an `.avi` of the same name (`ops/video_capture.zig`).
    video: []const u8,
    width: u32,
    height: u32,
    /// The project is trusted here, so it is in the process that re-runs it.
    trusted: bool,
};

pub const Status = union(enum) {
    /// Pictures made and pictures in all; 0 of 0 until it has started.
    running: struct { done: u64 = 0, total: u64 = 0 },
    /// The process is gone. Whether there is a video is on disk.
    ended,
};

pub const Maker = struct {
    ctx: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        start: *const fn (ctx: *anyopaque, request: Request) bool,
        poll: *const fn (ctx: *anyopaque) Status,
        /// What went wrong, in the maker's own last words, or empty.
        reason: *const fn (ctx: *anyopaque, buffer: []u8) []const u8,
        /// End the work, finished or not.
        stop: *const fn (ctx: *anyopaque) void,
    };

    /// Begin. False when it could not (`reason` says why).
    pub fn start(self: Maker, request: Request) bool {
        return self.vtable.start(self.ctx, request);
    }

    pub fn poll(self: Maker) Status {
        return self.vtable.poll(self.ctx);
    }

    pub fn reason(self: Maker, buffer: []u8) []const u8 {
        return self.vtable.reason(self.ctx, buffer);
    }

    pub fn stop(self: Maker) void {
        self.vtable.stop(self.ctx);
    }
};

/// The editor's maker: this executable, by its absolute path.
pub const ProcessMaker = struct {
    allocator: Allocator,
    exe_path: []u8,
    process: ?*console_card.ConsoleProcess = null,

    /// Null when this executable's path cannot be read.
    pub fn create(allocator: Allocator, io: std.Io) ?*ProcessMaker {
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = std.process.executablePath(io, &buffer) catch |err| {
            log.warn("a recording's video: this executable's path is unreadable ({s})", .{@errorName(err)});
            return null;
        };
        const self = allocator.create(ProcessMaker) catch return null;
        self.* = .{ .allocator = allocator, .exe_path = allocator.dupe(u8, buffer[0..length]) catch {
            allocator.destroy(self);
            return null;
        } };
        return self;
    }

    pub fn destroy(self: *ProcessMaker) void {
        stopFn(self);
        self.allocator.free(self.exe_path);
        self.allocator.destroy(self);
    }

    pub fn maker(self: *ProcessMaker) Maker {
        return .{ .ctx = self, .vtable = &.{ .start = startFn, .poll = pollFn, .reason = reasonFn, .stop = stopFn } };
    }

    fn startFn(ctx: *anyopaque, request: Request) bool {
        const self: *ProcessMaker = @ptrCast(@alignCast(ctx));
        stopFn(ctx);
        var size_buffer: [32]u8 = undefined;
        var fps_buffer: [8]u8 = undefined;
        var argv_buffer: [max_arguments][]const u8 = undefined;
        const argv = arguments(self.exe_path, request, &size_buffer, &fps_buffer, &argv_buffer) catch return false;
        // Stopped, it takes the ffmpeg it may have started with it.
        self.process = console_card.ConsoleProcess.startWith(self.allocator, argv, request.root, "zigame capture", .{ .whole_tree = true }) catch return false;
        return true;
    }

    fn pollFn(ctx: *anyopaque) Status {
        const self: *ProcessMaker = @ptrCast(@alignCast(ctx));
        const process = self.process orelse return .ended;
        if (!process.isRunning()) return .ended;
        const lines = process.lockLines();
        defer lines.unlock();
        var index = lines.len();
        while (index > 0) {
            index -= 1;
            if (parseProgress(lines.get(index))) |progress| return progress;
        }
        return .{ .running = .{} };
    }

    fn reasonFn(ctx: *anyopaque, buffer: []u8) []const u8 {
        const self: *ProcessMaker = @ptrCast(@alignCast(ctx));
        const process = self.process orelse return buffer[0..0];
        const lines = process.lockLines();
        defer lines.unlock();
        var index = lines.len();
        while (index > 0) {
            index -= 1;
            const line = std.mem.trim(u8, lines.get(index), " \t");
            if (line.len == 0 or std.mem.startsWith(u8, line, capture_line)) continue;
            return wordsOf(line, buffer);
        }
        return buffer[0..0];
    }

    fn stopFn(ctx: *anyopaque) void {
        const self: *ProcessMaker = @ptrCast(@alignCast(ctx));
        const process = self.process orelse return;
        self.process = null;
        process.destroy();
    }
};

pub const max_arguments = 16;

/// The command line for one video.
pub fn arguments(exe: []const u8, request: Request, size: *[32]u8, rate: *[8]u8, out: *[max_arguments][]const u8) error{NoSpaceLeft}![]const []const u8 {
    var count: usize = 0;
    const fixed = [_][]const u8{
        exe,                                 "capture",                                 request.root,
        "--replay",                          request.replay,                            "--out",
        request.video,                       "--size",                                  try std.fmt.bufPrint(size, "{d}x{d}", .{ request.width, request.height }),
        "--fps",                             try std.fmt.bufPrint(rate, "{d}", .{fps}), "--progress",
        engine_store_start.this_engine_flag,
    };
    for (fixed) |argument| {
        out[count] = argument;
        count += 1;
    }
    if (request.trusted) {
        out[count] = "--trust";
        count += 1;
    }
    return out[0..count];
}

/// `progress 120/300`, or null for any other line.
pub fn parseProgress(line: []const u8) ?Status {
    if (!std.mem.startsWith(u8, line, capture_line)) return null;
    const numbers = std.mem.trim(u8, line[capture_line.len..], " \r");
    const slash = std.mem.indexOfScalar(u8, numbers, '/') orelse return null;
    const done = std.fmt.parseInt(u64, numbers[0..slash], 10) catch return null;
    const total = std.fmt.parseInt(u64, numbers[slash + 1 ..], 10) catch return null;
    return .{ .running = .{ .done = @min(done, total), .total = total } };
}

/// A line of the command's, without the name in front that only a terminal
/// needs, cut to `buffer` on a whole character.
fn wordsOf(line: []const u8, buffer: []u8) []const u8 {
    const prefix = "zigame: ";
    const text = if (std.mem.startsWith(u8, line, prefix)) line[prefix.len..] else line;
    var length = @min(text.len, buffer.len);
    while (length > 0 and length < text.len and text[length] & 0xC0 == 0x80) length -= 1;
    @memcpy(buffer[0..length], text[0..length]);
    return buffer[0..length];
}

test {
    _ = @import("video_maker_tests.zig");
}
