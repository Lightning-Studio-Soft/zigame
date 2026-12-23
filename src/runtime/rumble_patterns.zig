//! **Rumble as named patterns** (docs/PROJECT_FORMAT.md → "Rumble"): `hit`,
//! `explosion`, `heartbeat`, a few beats one after the other. The engine has
//! some, and a project adds its own to `project.json`:
//!
//! ```json
//! "input": { "rumbles": [ { "name": "cannon", "beats": [[1, 0.6, 0.15], [0.4, 0.1, 0.3]] } ] }
//! ```
//!
//! A beat is `[low, high, seconds]`, and two more numbers where the small
//! motors in the triggers are to shake: `[low, high, seconds, left, right]`.
//! Two zeros are a pause. A project's pattern takes the place of the engine's
//! of the same name.
//!
//! Pure: `Player` answers which beats begin in a frame, and `ops/input_ops.zig`
//! hands them to the controllers. Rumble is output, so nothing here can move a
//! game, a digest or a replay.
const std = @import("std");

/// Beats one pattern has at most, and patterns a project adds.
pub const max_beats: usize = 12;
pub const max_patterns: usize = 16;
/// Bytes of a pattern's name.
pub const max_name: usize = 23;
/// The longest one beat may be, in seconds.
pub const max_beat_seconds: f32 = 2;

/// The name of a pattern, kept by value.
pub const Name = struct {
    bytes: [max_name]u8 = @splat(0),
    len: u8 = 0,

    /// Null for what can be nobody's name (`isName`).
    pub fn of(text: []const u8) ?Name {
        if (!isName(text)) return null;
        var name: Name = .{ .len = @intCast(text.len) };
        @memcpy(name.bytes[0..text.len], text);
        return name;
    }

    pub fn slice(self: *const Name) []const u8 {
        return self.bytes[0..self.len];
    }
};

/// One beat. A strength is 0 to 1.
pub const Beat = struct {
    /// The heavy motor and the light one.
    low: f32 = 0,
    high: f32 = 0,
    seconds: f32 = 0.1,
    /// The motors in the triggers, on a controller that has them.
    left: f32 = 0,
    right: f32 = 0,

    fn isWhole(self: *const Beat) bool {
        for ([_]f32{ self.low, self.high, self.left, self.right }) |strength| if (!(strength >= 0 and strength <= 1)) return false;
        return self.seconds > 0 and self.seconds <= max_beat_seconds;
    }
};

/// A pattern of the engine's.
const Ready = struct { name: []const u8, about: []const u8, beats: []const Beat };

/// **What every game has.** `about` is for a list; the numbers are how it
/// feels on a controller held in both hands.
pub const ready = [_]Ready{
    .{ .name = "tap", .about = "a light tick: a menu, a coin", .beats = &.{.{ .high = 0.35, .seconds = 0.04 }} },
    .{ .name = "bump", .about = "a soft knock: a landing, a door", .beats = &.{.{ .low = 0.45, .high = 0.15, .seconds = 0.09 }} },
    .{ .name = "hit", .about = "a blow that lands", .beats = &.{ .{ .low = 0.8, .high = 0.7, .seconds = 0.07 }, .{ .low = 0.3, .high = 0.1, .seconds = 0.12 } } },
    .{ .name = "hurt", .about = "a blow the player takes", .beats = &.{ .{ .low = 1, .high = 0.5, .seconds = 0.12 }, .{ .seconds = 0.04 }, .{ .low = 0.6, .high = 0.2, .seconds = 0.18 } } },
    .{ .name = "shot", .about = "a gun's kick, in the right trigger too", .beats = &.{ .{ .low = 0.5, .high = 0.9, .seconds = 0.05, .right = 1 }, .{ .low = 0.2, .seconds = 0.08, .right = 0.3 } } },
    .{ .name = "explosion", .about = "a blast that rolls away", .beats = &.{ .{ .low = 1, .high = 1, .seconds = 0.14 }, .{ .low = 0.8, .high = 0.4, .seconds = 0.2 }, .{ .low = 0.5, .high = 0.12, .seconds = 0.28 }, .{ .low = 0.2, .seconds = 0.4 } } },
    .{ .name = "heartbeat", .about = "two soft thumps", .beats = &.{ .{ .low = 0.55, .seconds = 0.08 }, .{ .seconds = 0.12 }, .{ .low = 0.35, .seconds = 0.1 } } },
    .{ .name = "rattle", .about = "a shake: gravel, a loose engine", .beats = &.{ .{ .low = 0.2, .high = 0.5, .seconds = 0.05 }, .{ .low = 0.05, .high = 0.15, .seconds = 0.04 }, .{ .low = 0.25, .high = 0.55, .seconds = 0.05 }, .{ .low = 0.05, .high = 0.15, .seconds = 0.04 }, .{ .low = 0.2, .high = 0.45, .seconds = 0.05 }, .{ .low = 0.05, .high = 0.1, .seconds = 0.05 } } },
    .{ .name = "quake", .about = "the ground moves", .beats = &.{ .{ .low = 0.4, .high = 0.05, .seconds = 0.25 }, .{ .low = 0.8, .high = 0.2, .seconds = 0.35 }, .{ .low = 0.6, .high = 0.1, .seconds = 0.3 }, .{ .low = 0.3, .seconds = 0.35 } } },
    .{ .name = "win", .about = "three rising ticks", .beats = &.{ .{ .high = 0.3, .seconds = 0.06 }, .{ .seconds = 0.07 }, .{ .high = 0.5, .seconds = 0.06 }, .{ .seconds = 0.07 }, .{ .low = 0.4, .high = 0.8, .seconds = 0.14 } } },
    .{ .name = "lose", .about = "a long fall", .beats = &.{ .{ .low = 0.7, .high = 0.3, .seconds = 0.18 }, .{ .low = 0.45, .high = 0.1, .seconds = 0.22 }, .{ .low = 0.2, .seconds = 0.3 } } },
};

/// The engine's names, for a sentence.
pub const ready_names = names: {
    var text: []const u8 = "";
    for (&ready) |*pattern| text = text ++ (if (text.len == 0) "" else ", ") ++ pattern.name;
    break :names text;
};

/// A pattern a project added.
pub const Pattern = struct {
    name: Name = .{},
    beats: [max_beats]Beat = @splat(.{}),
    count: u8 = 0,

    pub fn slice(self: *const Pattern) []const Beat {
        return self.beats[0..self.count];
    }
};

/// A project's patterns, over the engine's.
pub const Table = struct {
    rows: [max_patterns]Pattern = @splat(.{}),
    count: u8 = 0,

    pub fn slice(self: *const Table) []const Pattern {
        return self.rows[0..self.count];
    }

    /// The beats of the pattern called `name`, whoever's it is.
    pub fn find(self: *const Table, name: []const u8) ?[]const Beat {
        for (self.slice()) |*pattern| if (std.mem.eql(u8, pattern.name.slice(), name)) return pattern.slice();
        for (&ready) |*pattern| if (std.mem.eql(u8, pattern.name, name)) return pattern.beats;
        return null;
    }

    /// Declare a pattern, or change the one of that name; false when there is
    /// no room for another.
    pub fn set(self: *Table, pattern: *const Pattern) bool {
        for (self.rows[0..self.count]) |*row| if (std.mem.eql(u8, row.name.slice(), pattern.name.slice())) {
            row.* = pattern.*;
            return true;
        };
        if (self.count == max_patterns) return false;
        self.rows[self.count] = pattern.*;
        self.count += 1;
        return true;
    }

    /// Forget the project's pattern of this name; false when it has none.
    pub fn remove(self: *Table, name: []const u8) bool {
        for (self.rows[0..self.count], 0..) |*row, index| if (std.mem.eql(u8, row.name.slice(), name)) {
            std.mem.copyForwards(Pattern, self.rows[index .. self.count - 1], self.rows[index + 1 .. self.count]);
            self.count -= 1;
            self.rows[self.count] = .{};
            return true;
        };
        return false;
    }

    /// Every name there is, a project's own first, with `", "` between them:
    /// what an unknown one is answered with.
    pub fn writeNames(self: *const Table, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        var first = true;
        for (self.slice()) |*pattern| {
            try writer.print("{s}{s}", .{ if (first) "" else ", ", pattern.name.slice() });
            first = false;
        }
        for (&ready) |*pattern| {
            if (self.has(pattern.name)) continue;
            try writer.print("{s}{s}", .{ if (first) "" else ", ", pattern.name });
            first = false;
        }
    }

    /// Whether the project has one of this name.
    fn has(self: *const Table, name: []const u8) bool {
        for (self.slice()) |*pattern| if (std.mem.eql(u8, pattern.name.slice(), name)) return true;
        return false;
    }
};

/// Whether `name` can be a pattern's: a letter first, then letters, digits, `_`
/// and `-`, so it is never taken for a number.
pub fn isName(name: []const u8) bool {
    if (name.len == 0 or name.len > max_name or !std.ascii.isAlphabetic(name[0])) return false;
    for (name) |byte| if (!std.ascii.isAlphanumeric(byte) and byte != '_' and byte != '-') return false;
    return true;
}

/// What is wrong with a row of `rumbles`, for `check`.
pub const Wrong = enum {
    not_a_row,
    name,
    twice,
    no_beats,
    too_many_beats,
    beat,
    too_many,

    pub fn describe(self: Wrong) []const u8 {
        return switch (self) {
            .not_a_row => "a row is {\"name\": \"cannon\", \"beats\": [[low, high, seconds], …]}",
            .name => "a name is a letter and then letters, digits, _ or -, up to 23",
            .twice => "there is another one of this name",
            .no_beats => "it has no beats",
            .too_many_beats => "it has more than 12 beats",
            .beat => "a beat is [low, high, seconds] or [low, high, seconds, left trigger, right trigger]: strengths 0 to 1, and more than 0 and up to 2 seconds",
            .too_many => "a project adds up to 16",
        };
    }
};

/// **`input.rumbles` into `table`.** A row that cannot be a pattern is left
/// out; the first such row and why is the answer, null when all were read.
pub fn read(table: *Table, rows: []const std.json.Value) ?struct { usize, Wrong } {
    var first: ?struct { usize, Wrong } = null;
    table.count = 0;
    for (rows, 0..) |row, index| {
        const wrong = readRow(table, row) orelse continue;
        if (first == null) first = .{ index, wrong };
    }
    return first;
}

fn readRow(table: *Table, row: std.json.Value) ?Wrong {
    const pattern = switch (parse(row)) {
        .pattern => |found| found,
        .wrong => |wrong| return wrong,
    };
    if (table.has(pattern.name.slice())) return .twice;
    if (pattern.count == 0) return .no_beats;
    return if (table.set(&pattern)) null else .too_many;
}

/// One row of `rumbles` as a pattern. No beats at all is one of none, which
/// `set_input_map` takes for "forget it".
pub fn parse(row: std.json.Value) union(enum) { pattern: Pattern, wrong: Wrong } {
    if (row != .object) return .{ .wrong = .not_a_row };
    const name = row.object.get("name") orelse std.json.Value.null;
    var pattern: Pattern = .{ .name = (if (name == .string) Name.of(name.string) else null) orelse return .{ .wrong = .name } };
    const beats = switch (row.object.get("beats") orelse std.json.Value.null) {
        .array => |array| array.items,
        .null => return .{ .pattern = pattern },
        else => return .{ .wrong = .no_beats },
    };
    if (beats.len > max_beats) return .{ .wrong = .too_many_beats };
    pattern.count = @intCast(beats.len);
    for (beats, pattern.beats[0..beats.len]) |value, *beat| beat.* = readBeat(value) orelse return .{ .wrong = .beat };
    return .{ .pattern = pattern };
}

/// A beat as the command line has it: `1,0.6,0.15`.
pub fn beatOf(text: []const u8) ?Beat {
    var numbers: [5]f32 = @splat(0);
    var count: usize = 0;
    var parts = std.mem.splitScalar(u8, text, ',');
    while (parts.next()) |part| : (count += 1) {
        if (count == numbers.len) return null;
        numbers[count] = std.fmt.parseFloat(f32, part) catch return null;
    }
    if (count != 3 and count != 5) return null;
    const beat: Beat = .{ .low = numbers[0], .high = numbers[1], .seconds = numbers[2], .left = numbers[3], .right = numbers[4] };
    return if (beat.isWhole()) beat else null;
}

fn readBeat(value: std.json.Value) ?Beat {
    if (value != .array) return null;
    var numbers: [5]f32 = @splat(0);
    const items = value.array.items;
    if (items.len != 3 and items.len != 5) return null;
    for (items, numbers[0..items.len]) |item, *number| number.* = switch (item) {
        .integer => |whole| if (whole >= 0 and whole <= 2) @floatFromInt(whole) else return null,
        .float => |float| if (std.math.isFinite(float)) @floatCast(float) else return null,
        else => return null,
    };
    const beat: Beat = .{ .low = numbers[0], .high = numbers[1], .seconds = numbers[2], .left = numbers[3], .right = numbers[4] };
    return if (beat.isWhole()) beat else null;
}

/// How long the beats last together, and the strongest either motor gets.
pub fn sum(beats: []const Beat) struct { low: f32, high: f32, seconds: f32 } {
    var low: f32 = 0;
    var high: f32 = 0;
    var seconds: f32 = 0;
    for (beats) |*beat| {
        low = @max(low, beat.low);
        high = @max(high, beat.high);
        seconds += beat.seconds;
    }
    return .{ .low = low, .high = high, .seconds = seconds };
}

/// Whose controllers a pattern shakes: one by its number, or a player's.
pub const Whose = union(enum) { pad: u8, player: u8 };

/// **What is being played.** A new rumble for the same hands ends the one that
/// is running, as a new one ends an old one in the controller itself.
pub const Player = struct {
    rows: [max_playing]Row = @splat(.{}),

    pub const max_playing: usize = 8;

    const Row = struct {
        /// The beats left; none is a free row.
        beats: [max_beats]Beat = @splat(.{}),
        count: u8 = 0,
        next: u8 = 0,
        /// Seconds until the next one begins.
        wait: f32 = 0,
        whose: Whose = .{ .player = 0 },
    };

    pub fn isPlaying(self: *const Player) bool {
        for (&self.rows) |*row| if (row.next < row.count) return true;
        return false;
    }

    /// Begin `beats` at `strength` (0 to 1). The first is the caller's to
    /// send now, and this keeps the rest.
    pub fn start(self: *Player, whose: Whose, beats: []const Beat, strength: f32) void {
        self.stop(whose);
        if (beats.len < 2) return;
        const row = for (&self.rows) |*row| {
            if (row.next >= row.count) break row;
        } else &self.rows[0];
        row.* = .{ .count = @intCast(@min(beats.len, max_beats)), .next = 1, .wait = beats[0].seconds, .whose = whose };
        for (beats[0..row.count], row.beats[0..row.count]) |*beat, *kept| kept.* = scaled(beat, strength);
    }

    /// Whatever was running for these hands is over.
    pub fn stop(self: *Player, whose: Whose) void {
        for (&self.rows) |*row| if (std.meta.eql(row.whose, whose)) {
            row.* = .{};
        };
    }

    /// Six frames of a sixtieth are a hair less than a tenth of a second.
    const late: f32 = 1e-4;

    /// The beats that begin in a frame of `seconds`, one for each pattern
    /// running, into `out`. A frame longer than a beat leaves it out.
    pub fn step(self: *Player, seconds: f32, out: *[max_playing]Began) []const Began {
        var count: usize = 0;
        for (&self.rows) |*row| {
            if (row.next >= row.count) continue;
            row.wait -= seconds;
            if (row.wait > late) continue;
            var beat = row.beats[row.next];
            row.next += 1;
            // What a slow frame took is taken from the beat, not added to it.
            while (row.wait + beat.seconds <= late and row.next < row.count) {
                row.wait += beat.seconds;
                beat = row.beats[row.next];
                row.next += 1;
            }
            row.wait += beat.seconds;
            out[count] = .{ .whose = row.whose, .beat = beat, .more = row.next < row.count };
            count += 1;
        }
        return out[0..count];
    }
};

/// `more` says another beat of the pattern comes after it.
pub const Began = struct { whose: Whose = .{ .player = 0 }, beat: Beat = .{}, more: bool = false };

/// `beat` at a share (0 to 1) of its strength.
pub fn scaled(beat: *const Beat, strength: f32) Beat {
    const share = if (strength >= 0) @min(strength, 1) else 0;
    return .{ .low = beat.low * share, .high = beat.high * share, .seconds = beat.seconds, .left = beat.left * share, .right = beat.right * share };
}

test {
    _ = @import("rumble_patterns_tests.zig");
}
