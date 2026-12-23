//! **What the page is to say aloud** (docs/CONTROLS.md → "Read aloud"): the
//! game's words wait here until the page, which has the voice, asks for them
//! once an animation frame (`zigame_web_spoken`).
const std = @import("std");
const voice_mod = @import("../runtime/voice.zig");

/// What waits for the page. A page that never asks loses the oldest.
pub const Spoken = struct {
    lines: [max_lines]Line = undefined,
    count: usize = 0,

    pub const max_lines = 4;

    /// A line as the page reads it: what to do with it, then the words.
    pub const Line = struct {
        bytes: [voice_mod.max_words + 1]u8 = undefined,
        len: usize = 0,

        pub fn slice(self: *const Line) []const u8 {
            return self.bytes[0..self.len];
        }
    };

    /// `self` must not move while a session has it.
    pub fn voice(self: *Spoken) voice_mod.Voice {
        return .{ .ctx = self, .vtable = &vtable };
    }

    /// The next line, the oldest first, or null.
    pub fn take(self: *Spoken) ?Line {
        if (self.count == 0) return null;
        const first = self.lines[0];
        self.count -= 1;
        std.mem.copyForwards(Line, self.lines[0..self.count], self.lines[1..][0..self.count]);
        return first;
    }

    const vtable = voice_mod.Voice.VTable{ .say = sayFn, .stop = stopFn };

    fn from(ctx: *anyopaque) *Spoken {
        return @ptrCast(@alignCast(ctx));
    }

    fn sayFn(ctx: *anyopaque, words: []const u8, when: voice_mod.When) void {
        // What is cut short is not worth handing over.
        if (when == .now) from(ctx).count = 0;
        from(ctx).put(if (when == .now) '!' else '+', words);
    }

    fn stopFn(ctx: *anyopaque) void {
        from(ctx).count = 0;
        from(ctx).put('!', "");
    }

    fn put(self: *Spoken, how: u8, words: []const u8) void {
        if (self.count == max_lines) _ = self.take();
        const line = &self.lines[self.count];
        const kept = words[0..@min(words.len, voice_mod.max_words)];
        line.bytes[0] = how;
        @memcpy(line.bytes[1..][0..kept.len], kept);
        line.len = kept.len + 1;
        self.count += 1;
    }
};

test {
    _ = @import("spoken_tests.zig");
}
