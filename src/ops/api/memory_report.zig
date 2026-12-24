//! The ops contract's types for `memoryReport` (docs/TESTING.md → "What holds
//! the memory?"): what a game keeps, by kind and by file, on the graphics card
//! and in RAM, what grew, and the next step in words.
//!
//! Part of the ops contract, split out of `api.zig`, which re-exports every public name here:
//! callers say `api.<Name>`.
const std = @import("std");
const api = @import("../api.zig");
const memory_report = @import("../../harness/memory_report.zig");

/// Frames a run plays when nobody says how many: ten seconds, long enough to
/// tell what goes on growing from what was loaded.
pub const default_memory_frames: u32 = 600;

/// `memoryReport`'s request. With no `frames` and no `replay` it is about the
/// session as it is, and runs nothing.
pub const MemoryReportRequest = struct {
    /// Play this many frames, in a session nobody sees, and look at what is
    /// kept near the start, half way and at the end.
    frames: u32 = 0,
    /// Play this recording instead, project-relative.
    replay: []const u8 = "",
    /// The scene a run starts in. Empty: the open one, or the project's own.
    scene: []const u8 = "",
    /// The picture's size. 0: the recording's, or 1920 x 1080.
    width: u32 = 0,
    height: u32 = 0,
    /// The command line's: a replay anywhere on the disk.
    allow_outside_project: bool = false,
    /// Of the session as it is: what grew is told from now on, and not from
    /// the first time somebody asked.
    from_here: bool = false,
};

/// The report. Free with `deinit`.
pub const MemoryReport = struct {
    arena: *std.heap.ArenaAllocator,
    report: memory_report.Report,

    pub fn deinit(self: MemoryReport) void {
        api.freeArena(self.arena);
    }
};

/// The vtable's default: an implementation without the op (the MCP stub)
/// answers `NotSupported`.
pub fn memoryReportUnsupported(ctx: *anyopaque, allocator: std.mem.Allocator, request: MemoryReportRequest) api.Error!MemoryReport {
    _ = ctx;
    _ = allocator;
    _ = request;
    return error.NotSupported;
}
