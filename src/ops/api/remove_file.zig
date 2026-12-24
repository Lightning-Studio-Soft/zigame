//! The ops contract's types for `remove_file` (docs/PROJECT_FORMAT.md →
//! "Removing a file"): one file nothing uses, out of the project.
//!
//! Part of the ops contract, split out of `api.zig`, which re-exports every public name here:
//! callers say `api.<Name>`.
const std = @import("std");
const api = @import("../api.zig");

/// Take one file out of the project.
pub const RemoveFileRequest = struct {
    /// Project-relative, or absolute inside the project.
    path: []const u8,
};

/// What `remove_file` did. Free with `deinit`.
pub const RemovedFile = struct {
    arena: *std.heap.ArenaAllocator,
    /// Why nothing was removed, a whole sentence ("" when it was).
    refused: []const u8 = "",
    /// Who uses it, a line each (`scenes/main.json (Fox)`), when that is why.
    users: []const []const u8 = &.{},
    /// The file, project-relative, as it is spelled on disk.
    path: []const u8 = "",
    bytes: u64 = 0,
    /// The files that went with it: its import settings, the recipe it was made from.
    with: []const []const u8 = &.{},
    /// It was new or changed since the last checkpoint, so it was committed as
    /// it was first: Undo brings back exactly that, unless `own_work`.
    kept_first: bool = false,
    /// What was new or changed is the agent's own work of this turn: the history
    /// has it, and Undo gives back what was there before the turn.
    own_work: bool = false,

    /// Free the answer (its arena).
    pub fn deinit(self: *RemovedFile) void {
        api.freeArena(self.arena);
    }

    /// The answer in words, the same at every door.
    pub fn say(self: *const RemovedFile, out: *std.Io.Writer) std.Io.Writer.Error!void {
        if (self.refused.len > 0) return out.print("Nothing was removed: {s}", .{self.refused});
        try out.print("Removed {s} ({d} bytes)", .{ self.path, self.bytes });
        for (self.with, 0..) |path, index| try out.print("{s}{s}", .{ if (index == 0) ", and with it " else ", ", path });
        try out.writeAll(if (self.own_work) ". Nothing used it. Git keeps this version; Undo goes back to before this turn." else ". Nothing used it. Undo brings it back.");
    }
};
