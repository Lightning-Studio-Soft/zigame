//! **Which words are on the screen right now** (docs/AUDIO.md → "Subtitles"):
//! the few newest lines, how much longer each stays, and the lines of a sound
//! that are still to come.
//!
//! Counted in steps of the world, never by a clock, a device or how long a
//! recording turned out to be, so a play test and a replay see the same lines
//! at the same time on every machine. It is only for the eye: nothing the game
//! reads, nothing in a save, a digest or a match.
const std = @import("std");
const sparse_set = @import("../ecs/sparse_set.zig");
const file = @import("../project/subtitles.zig");
const letters = @import("../util/letters.zig");

const Entity = sparse_set.Entity;

/// The most lines at once: more is nothing anybody reads.
pub const max_rows = 3;
/// The most lines of sounds that are playing and still to come.
pub const max_waiting = 64;

/// How fast people read, in letters a second, and the least and most time a
/// line gets when the game does not say.
const letters_a_second: f32 = 17;
const least_seconds: f32 = 1.5;
const most_seconds: f32 = 10;

/// Where a line comes from.
pub const From = union(enum) {
    /// Nowhere to turn to: music, a menu, a voice in somebody's head.
    nowhere,
    at: [3]f32,
    entity: Entity,
};

/// A line somebody says.
pub const Said = struct {
    text: []const u8,
    speaker: []const u8 = "",
    /// 0 goes by how long it takes to read.
    seconds: f32 = 0,
    from: From = .nowhere,
    /// Whose sound it is: when that stops, the line goes with it.
    source: ?Entity = null,
    /// Which run of a sound it is of; the next line of the same run takes its
    /// place. 0 is a line of its own.
    run: u32 = 0,
};

/// A line that is up.
pub const Row = struct {
    words: [file.max_text]u8 = undefined,
    words_len: u8 = 0,
    name: [file.max_name]u8 = undefined,
    name_len: u8 = 0,
    from: From = .nowhere,
    source: ?Entity = null,
    run: u32 = 0,
    /// Steps it has been up, and steps it still stays.
    age: u32 = 0,
    left: u32 = 0,

    pub fn text(self: *const Row) []const u8 {
        return self.words[0..self.words_len];
    }

    pub fn speaker(self: *const Row) []const u8 {
        return self.name[0..self.name_len];
    }
};

/// A line of the file that comes later.
pub const Waiting = struct {
    /// Which sound and which of its lines, in the file's order.
    sound: u32,
    line: u32,
    from: From,
    source: ?Entity,
    run: u32,
    /// Steps until it comes.
    steps: u32,
};

pub const Subtitles = struct {
    rows: [max_rows]Row = @splat(.{}),
    count: u8 = 0,
    waiting: [max_waiting]Waiting = undefined,
    waiting_count: u8 = 0,
    runs: u32 = 0,

    /// The lines that are up, the oldest first.
    pub fn slice(self: *const Subtitles) []const Row {
        return self.rows[0..self.count];
    }

    /// Nothing is said, and nothing is to come.
    pub fn clear(self: *Subtitles) void {
        self.count = 0;
        self.waiting_count = 0;
    }

    /// **Put a line up.** The same words again stay up longer instead of
    /// standing there twice, and somebody's next line takes the place of the
    /// one before: a person says one thing at a time. So does a fourth line
    /// with the oldest.
    pub fn say(self: *Subtitles, line: Said, steps_a_second: f32) void {
        const words = letters.whole(line.text, file.max_text);
        const name = letters.whole(line.speaker, file.max_name);
        const seconds = if (line.seconds > 0) @min(line.seconds, file.max_seconds) else readingSeconds(words);
        if (words.len == 0) return;
        for (self.slice(), 0..) |*row, index| {
            const theirs = std.mem.eql(u8, row.speaker(), name);
            const again = theirs and std.mem.eql(u8, row.text(), words);
            const next = theirs and name.len > 0 and row.age > 0 and std.meta.eql(row.from, line.from) and std.meta.eql(row.source, line.source);
            if (!again and !next and !(line.run != 0 and row.run == line.run)) continue;
            self.take(index);
            break;
        }
        if (self.count == max_rows) self.take(0);
        const row = &self.rows[self.count];
        row.* = .{ .words_len = @intCast(words.len), .name_len = @intCast(name.len), .from = line.from, .source = line.source, .run = line.run, .left = stepsOf(seconds, steps_a_second) };
        @memcpy(row.words[0..words.len], words);
        @memcpy(row.name[0..name.len], name);
        self.count += 1;
    }

    /// A number for a run of a sound, so its lines take each other's place.
    pub fn newRun(self: *Subtitles) u32 {
        self.runs = if (self.runs == std.math.maxInt(u32)) 1 else self.runs + 1;
        return self.runs;
    }

    /// Keep a line for later. One more than there is room for is not said.
    pub fn later(self: *Subtitles, line: Waiting) void {
        if (self.waiting_count == max_waiting) return;
        self.waiting[self.waiting_count] = line;
        self.waiting_count += 1;
    }

    /// One step of the world: lines whose time is over go.
    pub fn step(self: *Subtitles) void {
        var index: usize = 0;
        while (index < self.count) {
            const row = &self.rows[index];
            row.age +|= 1;
            row.left -|= 1;
            if (row.left == 0) self.take(index) else index += 1;
        }
        for (self.waiting[0..self.waiting_count]) |*line| line.steps -|= 1;
    }

    /// The next line whose time has come, in the order they were asked for;
    /// null when there is none. For after a `step`, until it is null.
    pub fn due(self: *Subtitles) ?Waiting {
        for (self.waiting[0..self.waiting_count], 0..) |line, index| {
            if (line.steps > 0) continue;
            self.takeWaiting(index);
            return line;
        }
        return null;
    }

    /// The sound of `source` stopped: what it was saying, and what it was going
    /// to say, goes with it.
    pub fn silence(self: *Subtitles, source: Entity) void {
        var index: usize = 0;
        while (index < self.count) {
            if (isOf(self.rows[index].source, source)) self.take(index) else index += 1;
        }
        index = 0;
        while (index < self.waiting_count) {
            if (isOf(self.waiting[index].source, source)) self.takeWaiting(index) else index += 1;
        }
    }

    /// The runs after `before`, up to `last`, did not happen after all (a
    /// rollback, an action the host refused): what they said and were going to
    /// say goes with them.
    pub fn takeBack(self: *Subtitles, before: u32, last: u32) void {
        var index: usize = 0;
        while (index < self.count) {
            const run = self.rows[index].run;
            if (run > before and run <= last) self.take(index) else index += 1;
        }
        index = 0;
        while (index < self.waiting_count) {
            const run = self.waiting[index].run;
            if (run > before and run <= last) self.takeWaiting(index) else index += 1;
        }
    }

    fn take(self: *Subtitles, index: usize) void {
        for (index..self.count - 1) |at| self.rows[at] = self.rows[at + 1];
        self.count -= 1;
    }

    fn takeWaiting(self: *Subtitles, index: usize) void {
        for (index..self.waiting_count - 1) |at| self.waiting[at] = self.waiting[at + 1];
        self.waiting_count -= 1;
    }
};

fn isOf(source: ?Entity, wanted: Entity) bool {
    return if (source) |entity| entity == wanted else false;
}

/// `seconds` as whole steps, at least one.
pub fn stepsOf(seconds: f32, steps_a_second: f32) u32 {
    const steps = @ceil(seconds * steps_a_second - 0.001);
    return @intFromFloat(std.math.clamp(steps, 1, 1_000_000));
}

/// **How long somebody needs to read `text`**: by its letters, where one of a
/// script that writes a word with one or two counts for more.
pub fn readingSeconds(text: []const u8) f32 {
    var count: f32 = 0;
    var rest = text;
    while (rest.len > 0) {
        const length = @min(std.unicode.utf8ByteSequenceLength(rest[0]) catch 1, rest.len);
        count += if (isWide(rest[0..length])) 2.5 else 1;
        rest = rest[length..];
    }
    return std.math.clamp(count / letters_a_second + 0.3, least_seconds, most_seconds);
}

/// Whether a letter is one of those as wide as they are tall (Chinese,
/// Japanese, Korean, most pictures).
pub fn isWide(letter: []const u8) bool {
    const char = switch (letter.len) {
        3 => std.unicode.utf8Decode3(letter[0..3].*) catch return false,
        4 => return true,
        else => return false,
    };
    return switch (char) {
        0x1100...0x115F, 0x2E80...0xA4CF, 0xAC00...0xD7A3, 0xF900...0xFAFF, 0xFE30...0xFE4F, 0xFF00...0xFF60 => true,
        else => false,
    };
}

test {
    _ = @import("subtitles_tests.zig");
}
