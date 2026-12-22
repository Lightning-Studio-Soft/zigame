//! The ops contract's types for `perfReport` (docs/TESTING.md → "Why is it
//! slow?"): what a game's frame spends, on what and on whom, with the next
//! step in words.
//!
//! Part of the ops contract, split out of `api.zig`, which re-exports every public name here:
//! callers say `api.<Name>`.
const std = @import("std");
const api = @import("../api.zig");
const frame_report = @import("../../harness/frame_report.zig");

/// Frames a run measures when nobody says how many: five seconds.
pub const default_perf_frames: u32 = 300;

/// `perfReport`'s request. With no `frames` and no `replay` it says what the
/// session measured as the game played, and runs nothing.
pub const PerfReportRequest = struct {
    /// Play this many frames, in a session nobody sees, and measure the
    /// slowest second of them.
    frames: u32 = 0,
    /// Play this recording instead, project-relative.
    replay: []const u8 = "",
    /// Open this one frame: of the last ten minutes the game was played, or
    /// of the run (docs/TESTING.md → "The last ten minutes").
    frame: ?u64 = null,
    /// The scene a run starts in. Empty: the open one, or the project's own.
    scene: []const u8 = "",
    /// The picture's size. 0: the recording's, or 1920 x 1080.
    width: u32 = 0,
    height: u32 = 0,
    /// The command line's: a replay anywhere on the disk.
    allow_outside_project: bool = false,
    /// The editor's panel, once a second: a report of the game as it plays
    /// from nothing but what was measured on the way. Without this it draws
    /// the picture a few times out of sight when nobody is timing the
    /// graphics card, and has the scripts' lines watched for two frames.
    only_look: bool = false,
};

/// The report. Free with `deinit`.
pub const PerfReport = struct {
    arena: *std.heap.ArenaAllocator,
    report: frame_report.Report,

    pub fn deinit(self: PerfReport) void {
        api.freeArena(self.arena);
    }
};

/// The vtable's default: an implementation without the op (the MCP stub)
/// answers `NotSupported`.
pub fn perfReportUnsupported(ctx: *anyopaque, allocator: std.mem.Allocator, request: PerfReportRequest) api.Error!PerfReport {
    _ = ctx;
    _ = allocator;
    _ = request;
    return error.NotSupported;
}
