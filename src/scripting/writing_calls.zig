//! **Which calls of the scripts' API a chunk made that change the game**: the
//! name of each, once, noted while `ScriptRuntime.writing_calls` is set. Every
//! binding that changes something passes `bindings.refuseReadOnly`, so none is
//! missed, a new one included.
//!
//! The take-back of a failed chunk reads it (`ops/lua_take_back.zig`): a chunk
//! that called none has nothing to take back, and a call whose effect is out
//! of the game's hands (a save on the disk, a sound) is named in the answer.
const std = @import("std");

/// Room for every one of them: the names are literals of `bindings.zig`.
pub const max_names: usize = 160;

pub const WritingCalls = struct {
    names: [max_names][]const u8 = undefined,
    count: usize = 0,

    /// Note one call. `name` is kept as it is: a literal, not a copy.
    pub fn note(self: *WritingCalls, name: []const u8) void {
        for (self.slice()) |known| {
            if (std.mem.eql(u8, known, name)) return;
        }
        if (self.count == max_names) return;
        self.names[self.count] = name;
        self.count += 1;
    }

    /// Every name noted, in the order of the first calls.
    pub fn slice(self: *const WritingCalls) []const []const u8 {
        return self.names[0..self.count];
    }

    /// Nothing that changes the game was called.
    pub fn isEmpty(self: *const WritingCalls) bool {
        return self.count == 0;
    }

    /// Whether a call whose name starts with `start` was made.
    pub fn anyStartsWith(self: *const WritingCalls, start: []const u8) bool {
        for (self.slice()) |name| {
            if (std.mem.startsWith(u8, name, start)) return true;
        }
        return false;
    }
};
