//! **Why an open scene is not in its file**, from the save that failed until
//! one works: the chat says it once, and closing the editor asks about it
//! (docs/EDITOR.md -> "Closing the editor"). `scene_guard.Files` holds it.
const std = @import("std");
const scene_set = @import("../scene/scene_set.zig");

pub const Unsaved = struct {
    path_buffer: [scene_set.max_path_len]u8 = @splat(0),
    path_len: usize = 0,
    reason_buffer: [reason_bytes]u8 = @splat(0),
    reason_len: usize = 0,

    const reason_bytes: usize = 200;

    pub fn isSet(self: *const Unsaved) bool {
        return self.reason_len > 0;
    }

    /// The scene, project-relative.
    pub fn path(self: *const Unsaved) []const u8 {
        return self.path_buffer[0..self.path_len];
    }

    /// Why, as a sentence a person can act on.
    pub fn reason(self: *const Unsaved) []const u8 {
        return self.reason_buffer[0..self.reason_len];
    }

    /// `scene` was not saved, for `why`.
    pub fn note(self: *Unsaved, scene: []const u8, why: []const u8) void {
        self.path_len = @min(scene.len, self.path_buffer.len);
        @memcpy(self.path_buffer[0..self.path_len], scene[0..self.path_len]);
        self.reason_len = @min(why.len, reason_bytes);
        @memcpy(self.reason_buffer[0..self.reason_len], why[0..self.reason_len]);
    }

    /// `scene` was not saved because writing it failed with `err`.
    pub fn noteError(self: *Unsaved, scene: []const u8, err: anyerror) void {
        var buffer: [reason_bytes]u8 = undefined;
        self.note(scene, words(err, &buffer));
    }

    pub fn clear(self: *Unsaved) void {
        self.path_len = 0;
        self.reason_len = 0;
    }
};

/// What a failed write is called to a person, in `buffer` when it had to be
/// written.
pub fn words(err: anyerror, buffer: []u8) []const u8 {
    return switch (err) {
        error.NoSpaceLeft, error.DiskQuota => "The disk is full.",
        error.AccessDenied, error.PermissionDenied => "zigame is not allowed to write its file.",
        error.ReadOnlyFileSystem => "Its folder is on a disk that can only be read.",
        error.FileBusy, error.DeviceBusy, error.PipeBusy, error.WouldBlock => "Another program has its file open.",
        error.FileTooBig => "Its file is too big for this disk.",
        error.InputOutput => "The disk reported an error.",
        error.FileNotFound, error.NotDir, error.NoDevice => "Its folder is gone.",
        error.OutOfMemory, error.SystemResources => "The computer is out of memory.",
        else => std.fmt.bufPrint(buffer, "Its file could not be written ({s}).", .{@errorName(err)}) catch "Its file could not be written.",
    };
}

test {
    _ = @import("unsaved_tests.zig");
}
