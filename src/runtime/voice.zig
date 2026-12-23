//! **A voice that reads menus aloud** (docs/CONTROLS.md → "Read aloud"): what a
//! host gives a session so that it can speak. The machine's own
//! (`platform/system_voice.zig`), the page's (`web/spoken.zig`), and
//! `RecordingVoice`, which only writes down what it was told.
//!
//! It is told things and never answers, so a run with a voice and one without
//! are the same run. What to say, and when, is the session's
//! (`ops/read_aloud_ops.zig`).
const std = @import("std");

/// The longest thing said at once, in bytes: about half a minute of it.
pub const max_words = 480;

/// Whether it waits its turn.
pub const When = enum {
    /// What is being said is cut short: the focus moved on.
    now,
    /// After what is being said.
    after,
};

pub const Voice = struct {
    ctx: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        /// Say `words`: UTF-8 made by `Line`, on one line and never empty.
        say: *const fn (ctx: *anyopaque, words: []const u8, when: When) void,
        /// Be quiet at once, and forget what waits.
        stop: *const fn (ctx: *anyopaque) void,
        /// Once a frame while there may be something to say: start what
        /// waits. Null for a voice that keeps its own turn.
        pump: ?*const fn (ctx: *anyopaque) void = null,
    };

    pub fn say(self: Voice, words: []const u8, when: When) void {
        if (words.len > 0) self.vtable.say(self.ctx, words, when);
    }

    pub fn stop(self: Voice) void {
        self.vtable.stop(self.ctx);
    }

    pub fn pump(self: Voice) void {
        if (self.vtable.pump) |call| call(self.ctx);
    }
};

/// **Words made to be heard.** One line of the screen after another, each a
/// sentence of its own: without the brackets round a button, the dots and
/// dashes that only mean something to the eye, and the line breaks.
pub const Line = struct {
    buffer: [max_words]u8 = undefined,
    len: usize = 0,
    /// Something did not fit, and everything after it is left out too.
    full: bool = false,

    pub fn slice(self: *const Line) []const u8 {
        return self.buffer[0..self.len];
    }

    /// Add what one widget shows. Nothing when it has no words.
    pub fn add(self: *Line, text: []const u8) void {
        if (self.full) return;
        const before = self.len;
        var start = before;
        var blanks: usize = 0;
        var any = false;
        var at: usize = 0;
        while (at < text.len) {
            const length = std.unicode.utf8ByteSequenceLength(text[at]) catch {
                at += 1;
                continue;
            };
            if (at + length > text.len) break;
            const letter = text[at .. at + length];
            const code = std.unicode.utf8Decode(letter) catch {
                at += 1;
                continue;
            };
            at += length;
            if (code == '\n') {
                // The next line of a widget is a new thought.
                if (any and !endsThought(self.slice())) self.put(",");
                blanks += 1;
                continue;
            }
            if (code == ' ') {
                // Three of them set the parts of a line apart.
                blanks += 1;
                if (blanks == 3 and any and !endsThought(self.slice())) self.put(",");
                continue;
            }
            if (code < ' ' or code == 0x7f or code == 0xa0 or isForTheEye(code)) {
                if (blanks == 0) blanks = 1;
                continue;
            }
            // Dots alone are for the eye, too.
            if (!any and isStop(code)) continue;
            if (!any) {
                if (self.len > 0) self.put(if (endsThought(self.slice())) " " else ". ");
                start = self.len;
            } else if (blanks > 0 and !isStop(code)) self.put(" ");
            blanks = 0;
            any = true;
            self.put(letter);
            if (self.full) break;
        }
        // A comma that nothing came after.
        if (any and self.len > 0 and self.buffer[self.len - 1] == ',') self.len -= 1;
        if (!self.full) return;
        // Cut at a word, or it ends in half of one.
        const kept = std.mem.lastIndexOfScalar(u8, self.buffer[start..self.len], ' ');
        self.len = if (kept) |length| start + length else before;
    }

    fn put(self: *Line, text: []const u8) void {
        if (self.full or self.len + text.len > self.buffer.len) {
            self.full = true;
            return;
        }
        @memcpy(self.buffer[self.len..][0..text.len], text);
        self.len += text.len;
    }
};

/// Whether a sentence may start right after `words`.
fn endsThought(words: []const u8) bool {
    if (words.len == 0) return true;
    if (std.mem.endsWith(u8, words, "…")) return true;
    return isStop(words[words.len - 1]);
}

fn isStop(code: u21) bool {
    return switch (code) {
        '.', ',', ';', ':', '!', '?', '…' => true,
        else => false,
    };
}

/// Marks a voice would spell out, or read as a word they are not: the brackets
/// a button is written in, the dot of a changed row, the dash of an empty one,
/// boxes, arrows and stars.
fn isForTheEye(code: u21) bool {
    return switch (code) {
        '[', ']', '{', '}', '<', '>', '|', '_', '*', '#', '~', '^', '`', '\\' => true,
        '·', '•', '–', '—', '«', '»' => true,
        0x2190...0x21ff, 0x2300...0x23ff, 0x2500...0x27bf, 0x2900...0x297f, 0x2b00...0x2bff, 0xe000...0xf8ff => true,
        0x200b...0x200f, 0x202a...0x202e, 0x2060...0x206f, 0xfe00...0xfe0f, 0xfeff => true,
        else => false,
    };
}

/// **A voice for tests**: it says nothing and keeps what it was told.
pub const RecordingVoice = struct {
    lines: [kept]Said = undefined,
    /// How many times it was told something, also those it no longer keeps.
    count: usize = 0,
    stops: usize = 0,
    pumps: usize = 0,

    const kept = 32;

    pub const Said = struct {
        words: [max_words]u8 = undefined,
        len: usize = 0,
        when: When = .now,

        pub fn slice(self: *const Said) []const u8 {
            return self.words[0..self.len];
        }
    };

    pub fn voice(self: *RecordingVoice) Voice {
        return .{ .ctx = self, .vtable = &vtable };
    }

    /// The last thing it was told, or "".
    pub fn last(self: *const RecordingVoice) []const u8 {
        return if (self.count == 0) "" else self.lines[(self.count - 1) % kept].slice();
    }

    /// What it was told since `from` of them, the oldest first, a line each.
    pub fn since(self: *const RecordingVoice, from: usize, buffer: []u8) []const u8 {
        var writer: std.Io.Writer = .fixed(buffer);
        for (@max(from, self.count -| kept)..self.count) |number| {
            const line = &self.lines[number % kept];
            writer.print("{s}{s}\n", .{ if (line.when == .after) "+ " else "", line.slice() }) catch break;
        }
        return writer.buffered();
    }

    const vtable = Voice.VTable{ .say = sayFn, .stop = stopFn, .pump = pumpFn };

    fn from_(ctx: *anyopaque) *RecordingVoice {
        return @ptrCast(@alignCast(ctx));
    }

    fn sayFn(ctx: *anyopaque, words: []const u8, when: When) void {
        const self = from_(ctx);
        const line = &self.lines[self.count % kept];
        line.len = @min(words.len, line.words.len);
        @memcpy(line.words[0..line.len], words[0..line.len]);
        line.when = when;
        self.count += 1;
    }

    fn stopFn(ctx: *anyopaque) void {
        from_(ctx).stops += 1;
    }

    fn pumpFn(ctx: *anyopaque) void {
        from_(ctx).pumps += 1;
    }
};

test {
    _ = @import("voice_tests.zig");
}
