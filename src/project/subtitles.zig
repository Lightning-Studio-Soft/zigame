//! **What a sound says, in words** (`subtitles.json` at the project's root,
//! docs/AUDIO.md → "Subtitles"):
//!
//! ```json
//! {
//!   "speakers": { "Mira": "#ffd37a", "guard": { "name": "@guard", "color": "#9ad1ff" } },
//!   "sounds": {
//!     "assets/sounds/storm.wav": "[thunder]",
//!     "assets/voice/gate.wav": { "speaker": "Mira", "text": "The gate is open." },
//!     "assets/voice/intro.wav": { "speaker": "Mira", "lines": [
//!       { "at": 0, "text": "We have one night." },
//!       { "at": 2.4, "text": "@intro_2" }
//!     ] }
//!   }
//! }
//! ```
//!
//! The words come up wherever the sound is played from: an `AudioSource`, a
//! row, a script, the music. A project without the file has none, and nothing
//! looks for any.
//!
//! Lenient like the other files a person writes by hand: a part that cannot be
//! used is left out and, when asked, said in one sentence (`zigame check`).
//! Pure data, no I/O.
const std = @import("std");
const asset_path = @import("../assets/asset_path.zig");
const json_depth = @import("../util/json_depth.zig");
const letters = @import("../util/letters.zig");
const ui_common = @import("../components/ui_common.zig");
const theme = @import("../ui/theme.zig");

const Allocator = std.mem.Allocator;
const Value = std.json.Value;

/// The file, relative to the project's root, and the most of it that is read.
pub const file_name = "subtitles.json";
pub const max_bytes: usize = 1 << 20;

/// The most bytes a line of words has: what every line on a screen has.
pub const max_text = ui_common.max_text_len;
/// The same for the name of who speaks.
pub const max_name = 47;
/// The most lines one sound has.
pub const max_lines = 64;
/// The longest a line stays, and the latest one comes, in seconds.
pub const max_seconds: f32 = 60;
pub const max_at: f32 = 3600;

/// Where on the window they are.
pub const Place = enum { bottom, top };

/// Somebody who speaks.
pub const Speaker = struct {
    /// What a line calls them by.
    id: []const u8,
    /// What the player reads; `@key` looks it up in strings.json.
    name: []const u8,
    /// Null: one of `own_colors`.
    color: ?[3]f32 = null,
};

/// One line of a sound.
pub const Line = struct {
    /// Seconds after the sound starts.
    at: f32 = 0,
    /// The words as written: `@key`, `{coins}` and `{action:jump}` work.
    text: []const u8,
    /// Who says it: one of the speakers, or a name as it is read. "" is nobody.
    speaker: []const u8 = "",
    /// How long it stays; 0 goes by how long it takes to read.
    seconds: f32 = 0,
};

/// One sound with its lines, in the order they come.
pub const Sound = struct {
    clip: []const u8,
    lines: []const Line,
};

/// Something the file has wrong.
pub const Problem = struct {
    /// Whether words are lost by it.
    severe: bool,
    text: []u8,
};
pub const Problems = ?*std.ArrayList(Problem);

/// Free what `read` told.
pub fn freeProblems(allocator: Allocator, problems: *std.ArrayList(Problem)) void {
    for (problems.items) |problem| allocator.free(problem.text);
    problems.deinit(allocator);
}

/// **The whole file.** Owns what it holds.
pub const Book = struct {
    arena: std.heap.ArenaAllocator,
    place: Place = .bottom,
    speakers: []const Speaker = &.{},
    /// By `clip`, in its order.
    sounds: []const Sound = &.{},

    pub fn deinit(self: *Book) void {
        self.arena.deinit();
    }

    /// Whether no sound has any words, so nothing has to look for them.
    pub fn isEmpty(self: *const Book) bool {
        return self.sounds.len == 0;
    }

    /// What `clip` says, or null. `voice/gate.wav` is `assets/voice/gate.wav`,
    /// as the mixer plays it.
    pub fn find(self: *const Book, clip: []const u8) ?*const Sound {
        var buffer: [asset_path.max_path_len]u8 = undefined;
        const path = asset_path.normalize(&buffer, clip) orelse return null;
        var low: usize = 0;
        var high: usize = self.sounds.len;
        while (low < high) {
            const middle = low + (high - low) / 2;
            switch (std.mem.order(u8, self.sounds[middle].clip, path)) {
                .eq => return &self.sounds[middle],
                .lt => low = middle + 1,
                .gt => high = middle,
            }
        }
        return null;
    }

    /// Who `id` is, or null for a name that is only written on the line.
    pub fn speaker(self: *const Book, id: []const u8) ?*const Speaker {
        for (self.speakers) |*one| {
            if (std.mem.eql(u8, one.id, id)) return one;
        }
        return null;
    }

    /// The colour of whoever `id` is (`colorIn`).
    pub fn colorOf(self: *const Book, id: []const u8) [3]f32 {
        return colorIn(self, id);
    }
};

/// **The colour of whoever `id` is**: the file's, or one of `own_colors` that
/// stays theirs, in a project without the file too.
pub fn colorIn(book: ?*const Book, id: []const u8) [3]f32 {
    if (book) |held| for (held.speakers, 0..) |*one, index| {
        if (std.mem.eql(u8, one.id, id)) return one.color orelse own_colors[index % own_colors.len];
    };
    return own_colors[std.hash.Fnv1a_32.hash(id) % own_colors.len];
}

/// The colours of speakers who were given none: six that people who see
/// colours differently still tell apart, all of them light enough for words on
/// a dark box.
pub const own_colors = [_][3]f32{
    .{ 0.95, 0.77, 0.33 },
    .{ 0.45, 0.77, 0.97 },
    .{ 0.97, 0.60, 0.42 },
    .{ 0.55, 0.89, 0.73 },
    .{ 0.91, 0.70, 0.87 },
    .{ 0.95, 0.93, 0.55 },
};

pub const ReadError = error{ NotJson, OutOfMemory };

/// A project without the file.
pub fn empty(allocator: Allocator) Book {
    return .{ .arena = .init(allocator) };
}

/// **Read the file.** What cannot be used is left out, with a sentence in
/// `problems` (its texts belong to `allocator`).
pub fn read(allocator: Allocator, bytes: []const u8, problems: Problems) ReadError!Book {
    var book = empty(allocator);
    errdefer book.deinit();
    if (std.mem.trim(u8, bytes, " \t\r\n").len == 0) return book;
    if (json_depth.exceeds(bytes, json_depth.max_depth)) return error.NotJson;
    const parsed = std.json.parseFromSlice(Value, allocator, bytes, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.NotJson,
    };
    defer parsed.deinit();
    if (parsed.value != .object) return error.NotJson;
    var reader: Reader = .{ .allocator = allocator, .keep = book.arena.allocator(), .problems = problems };
    var rows = parsed.value.object.iterator();
    while (rows.next()) |row| {
        const key = row.key_ptr.*;
        if (std.mem.eql(u8, key, "place")) {
            book.place = try reader.place(row.value_ptr.*);
        } else if (std.mem.eql(u8, key, "speakers")) {
            book.speakers = try reader.speakers(row.value_ptr.*);
        } else if (std.mem.eql(u8, key, "sounds")) {
            book.sounds = try reader.sounds(row.value_ptr.*);
        } else {
            try reader.tell(false, "\"{s}\" is none of its keys: they are \"place\", \"speakers\" and \"sounds\"", .{shortened(key)});
        }
    }
    try reader.checkSpeakers(&book);
    return book;
}

const Reader = struct {
    allocator: Allocator,
    /// The book's own memory.
    keep: Allocator,
    problems: Problems,

    fn tell(self: *Reader, severe: bool, comptime format: []const u8, args: anytype) error{OutOfMemory}!void {
        const problems = self.problems orelse return;
        const text = try std.fmt.allocPrint(self.allocator, format, args);
        errdefer self.allocator.free(text);
        try problems.append(self.allocator, .{ .severe = severe, .text = text });
    }

    fn place(self: *Reader, value: Value) error{OutOfMemory}!Place {
        if (value == .string) {
            if (std.meta.stringToEnum(Place, value.string)) |found| return found;
        }
        try self.tell(false, "\"place\" is \"bottom\" or \"top\"", .{});
        return .bottom;
    }

    fn speakers(self: *Reader, value: Value) error{OutOfMemory}![]const Speaker {
        if (value != .object) {
            try self.tell(false, "\"speakers\" is an object: {{\"Mira\": \"#ffd37a\"}}", .{});
            return &.{};
        }
        var list: std.ArrayList(Speaker) = .empty;
        var rows = value.object.iterator();
        while (rows.next()) |row| {
            const id = row.key_ptr.*;
            if (id.len == 0 or id.len > max_name) {
                try self.tell(false, "the speaker \"{s}\": a name has 1 to {d} letters", .{ shortened(id), max_name });
                continue;
            }
            var one: Speaker = .{ .id = try self.keep.dupe(u8, id), .name = "" };
            var name: []const u8 = id;
            switch (row.value_ptr.*) {
                .string => |written| one.color = try self.color(id, written),
                .object => |fields| {
                    if (fields.get("name")) |said| {
                        if (said == .string and said.string.len > 0 and said.string.len <= max_name) {
                            name = said.string;
                        } else try self.tell(false, "the speaker \"{s}\": \"name\" is what the player reads, up to {d} letters (or an @key of strings.json)", .{ id, max_name });
                    }
                    if (fields.get("color")) |written| {
                        one.color = try self.color(id, if (written == .string) written.string else "");
                    }
                    try self.fieldsOf(fields, &.{ "name", "color" }, "the speaker", id);
                },
                else => try self.tell(false, "the speaker \"{s}\" is a color (\"#ffd37a\") or {{\"name\": \"@mira\", \"color\": \"#ffd37a\"}}", .{id}),
            }
            one.name = try self.keep.dupe(u8, name);
            try list.append(self.keep, one);
        }
        return list.items;
    }

    fn color(self: *Reader, id: []const u8, written: []const u8) error{OutOfMemory}!?[3]f32 {
        const found = theme.parseHex(written) orelse {
            try self.tell(false, "the speaker \"{s}\": a color is written \"#ffd37a\"", .{id});
            return null;
        };
        return .{ found[0], found[1], found[2] };
    }

    /// A key the engine does not know is a typo somebody wants to hear of.
    fn fieldsOf(self: *Reader, fields: std.json.ObjectMap, known: []const []const u8, what: []const u8, name: []const u8) error{OutOfMemory}!void {
        for (fields.keys()) |key| {
            for (known) |one| {
                if (std.mem.eql(u8, one, key)) break;
            } else try self.tell(false, "{s} \"{s}\" has no \"{s}\"", .{ what, shortened(name), shortened(key) });
        }
    }

    fn sounds(self: *Reader, value: Value) error{OutOfMemory}![]const Sound {
        if (value != .object) {
            try self.tell(true, "\"sounds\" is an object: {{\"assets/voice/gate.wav\": \"The gate is open.\"}}", .{});
            return &.{};
        }
        var list: std.ArrayList(Sound) = .empty;
        var rows = value.object.iterator();
        while (rows.next()) |row| {
            const written = row.key_ptr.*;
            var buffer: [asset_path.max_path_len]u8 = undefined;
            const clip = asset_path.normalize(&buffer, written) orelse {
                try self.tell(true, "the sound \"{s}\": its name is its file, up to {d} letters (\"assets/voice/gate.wav\")", .{ shortened(written), buffer.len });
                continue;
            };
            const lines = try self.soundLines(written, row.value_ptr.*);
            if (lines.len == 0) continue;
            try list.append(self.keep, .{ .clip = try self.keep.dupe(u8, clip), .lines = lines });
        }
        // A stable sort: of two names for one sound, the first in the file stays first.
        std.mem.sort(Sound, list.items, {}, bySound);
        var kept: usize = 0;
        for (list.items) |sound| {
            if (kept > 0 and std.mem.eql(u8, list.items[kept - 1].clip, sound.clip)) {
                try self.tell(true, "the sound \"{s}\" has words twice: the first are said", .{shortened(sound.clip)});
                continue;
            }
            list.items[kept] = sound;
            kept += 1;
        }
        return list.items[0..kept];
    }

    fn soundLines(self: *Reader, clip: []const u8, value: Value) error{OutOfMemory}![]const Line {
        switch (value) {
            .string => |words| {
                const line = try self.lineOf(clip, words, .{ .text = "" }) orelse return &.{};
                return self.keep.dupe(Line, &.{line});
            },
            .object => |fields| {
                try self.fieldsOf(fields, &.{ "speaker", "text", "seconds", "lines" }, "the sound", clip);
                const all = try self.lineFields(clip, fields, .{ .text = "" });
                if (fields.get("lines")) |lines| return self.manyLines(clip, lines, all);
                const words = fields.get("text") orelse Value{ .null = {} };
                const line = try self.lineOf(clip, if (words == .string) words.string else "", all) orelse return &.{};
                return self.keep.dupe(Line, &.{line});
            },
            else => {
                try self.tell(true, "the sound \"{s}\" is its words, or {{\"speaker\": \"Mira\", \"text\": \"The gate is open.\"}}", .{shortened(clip)});
                return &.{};
            },
        }
    }

    fn manyLines(self: *Reader, clip: []const u8, value: Value, all: Line) error{OutOfMemory}![]const Line {
        if (value != .array or value.array.items.len == 0) {
            try self.tell(true, "the sound \"{s}\": \"lines\" is a list: [{{\"at\": 0, \"text\": \"We have one night.\"}}]", .{shortened(clip)});
            return &.{};
        }
        var list: std.ArrayList(Line) = .empty;
        for (value.array.items) |item| {
            if (list.items.len == max_lines) {
                try self.tell(true, "the sound \"{s}\" has more than {d} lines: the rest is left out", .{ shortened(clip), max_lines });
                break;
            }
            var line = all;
            const words: []const u8 = switch (item) {
                .string => |text| text,
                .object => |fields| words: {
                    try self.fieldsOf(fields, &.{ "at", "speaker", "text", "seconds" }, "a line of the sound", clip);
                    line = try self.lineFields(clip, fields, all);
                    const text = fields.get("text") orelse break :words "";
                    break :words if (text == .string) text.string else "";
                },
                else => "",
            };
            if (try self.lineOf(clip, words, line)) |said| try list.append(self.keep, said);
        }
        std.mem.sort(Line, list.items, {}, byTime);
        return list.items;
    }

    /// Who says it, when and for how long, over what the sound says for all.
    fn lineFields(self: *Reader, clip: []const u8, fields: std.json.ObjectMap, all: Line) error{OutOfMemory}!Line {
        var line = all;
        if (fields.get("speaker")) |who| {
            if (who == .string and who.string.len <= max_name) {
                line.speaker = try self.keep.dupe(u8, who.string);
            } else try self.tell(false, "the sound \"{s}\": \"speaker\" is a name of up to {d} letters", .{ shortened(clip), max_name });
        }
        if (fields.get("seconds")) |value| {
            line.seconds = number(value, max_seconds) orelse blk: {
                try self.tell(false, "the sound \"{s}\": \"seconds\" is how long its words stay, 0 to {d} (0 goes by how long they take to read)", .{ shortened(clip), max_seconds });
                break :blk 0;
            };
        }
        if (fields.get("at")) |value| {
            line.at = number(value, max_at) orelse blk: {
                try self.tell(false, "the sound \"{s}\": \"at\" is seconds after it starts, 0 to {d}", .{ shortened(clip), max_at });
                break :blk 0;
            };
        }
        return line;
    }

    /// The line with its words, or null for one without any.
    fn lineOf(self: *Reader, clip: []const u8, words: []const u8, with: Line) error{OutOfMemory}!?Line {
        const text = std.mem.trim(u8, words, " \t\r\n");
        if (text.len == 0) {
            try self.tell(true, "the sound \"{s}\" has a line without words (\"text\")", .{shortened(clip)});
            return null;
        }
        const kept = letters.whole(text, max_text);
        if (kept.len < text.len) {
            // Counted as somebody who writes the line would: most scripts have
            // room for fewer than there are bytes.
            const room = std.unicode.utf8CountCodepoints(kept) catch kept.len;
            try self.tell(true, "the sound \"{s}\": \"{s}…\" is cut off after {d} letters: give it \"lines\"", .{ shortened(clip), letters.whole(text, 24), room });
        }
        var line = with;
        line.text = try self.keep.dupe(u8, kept);
        return line;
    }

    /// A line's speaker who is not among the file's, when it has some: they
    /// are shown by the name as it is written.
    fn checkSpeakers(self: *Reader, book: *const Book) error{OutOfMemory}!void {
        if (self.problems == null or book.speakers.len == 0) return;
        for (book.sounds) |*sound| {
            for (sound.lines) |*line| {
                if (line.speaker.len == 0 or book.speaker(line.speaker) != null) continue;
                try self.tell(false, "the sound \"{s}\" is said by \"{s}\", who is not in \"speakers\"", .{ shortened(sound.clip), line.speaker });
                break;
            }
        }
    }
};

fn bySound(_: void, left: Sound, right: Sound) bool {
    return std.mem.lessThan(u8, left.clip, right.clip);
}

fn byTime(_: void, left: Line, right: Line) bool {
    return left.at < right.at;
}

fn number(value: Value, most: f32) ?f32 {
    const read_number: f32 = switch (value) {
        .integer => |whole_number| @floatFromInt(whole_number),
        .float => |fraction| @floatCast(fraction),
        else => return null,
    };
    return if (read_number >= 0 and read_number <= most) read_number else null;
}

/// Whether `path` is a file somebody would hear.
pub fn isSound(path: []const u8) bool {
    for ([_][]const u8{ ".wav", ".ogg", ".mp3", ".flac" }) |ending| {
        if (std.ascii.endsWithIgnoreCase(path, ending)) return true;
    }
    return false;
}

/// A name of the file's own in a sentence about it.
fn shortened(name: []const u8) []const u8 {
    return letters.whole(name, 96);
}

// ─── Writing it ────────────────────────────────────────────────────────────

/// One change of the file.
pub const Edit = union(enum) {
    /// What a sound says: all of it, or with `at` the line that comes then.
    say: struct { clip: []const u8, line: Line, at: ?f32 = null },
    /// A sound without words again, or with `at` without the line that comes
    /// then.
    silence: struct { clip: []const u8, at: ?f32 = null },
    speaker: struct { id: []const u8, name: ?[]const u8 = null, color: ?[]const u8 = null },
    remove_speaker: []const u8,
    place: Place,
};

/// **The file after `edit`**, sorted, everything else in it as it was. The
/// caller frees it. `NotJson` is a file that does not load: writing it would
/// lose what a person has in it.
pub fn edited(allocator: Allocator, bytes: []const u8, edit: Edit) ReadError![]u8 {
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var root: Value = .{ .object = .empty };
    if (std.mem.trim(u8, bytes, " \t\r\n").len > 0) {
        if (json_depth.exceeds(bytes, json_depth.max_depth)) return error.NotJson;
        root = std.json.parseFromSliceLeaky(Value, arena, bytes, .{}) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.NotJson,
        };
        if (root != .object) return error.NotJson;
    }
    switch (edit) {
        .place => |place| if (place == .bottom) {
            _ = root.object.orderedRemove("place");
        } else try root.object.put(arena, "place", .{ .string = @tagName(place) }),
        .speaker => |one| {
            const table = try tableOf(arena, &root, "speakers");
            try table.put(arena, one.id, try speakerValue(arena, table.get(one.id), one.id, one.name, one.color));
            table.sort(ByKey{ .keys = table.keys() });
        },
        .remove_speaker => |id| _ = (try tableOf(arena, &root, "speakers")).orderedRemove(id),
        .say => |said| {
            const table = try tableOf(arena, &root, "sounds");
            const name = nameIn(table, said.clip);
            const lines = try linesAfter(arena, table.get(name), said.line, said.at);
            try table.put(arena, name, try soundValue(arena, lines));
            table.sort(ByPath{ .names = table.keys() });
        },
        .silence => |said| {
            const table = try tableOf(arena, &root, "sounds");
            const name = nameIn(table, said.clip);
            const lines = if (said.at) |at| try linesWithout(arena, table.get(name), at) else &.{};
            if (lines.len == 0) {
                while (table.orderedRemove(nameIn(table, said.clip))) {}
            } else try table.put(arena, name, try soundValue(arena, lines));
        },
    }
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    std.json.Stringify.value(root, .{ .whitespace = .indent_2 }, &out.writer) catch return error.OutOfMemory;
    out.writer.writeByte('\n') catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

const ByKey = struct {
    keys: []const []const u8,

    pub fn lessThan(self: ByKey, left: usize, right: usize) bool {
        return std.mem.lessThan(u8, self.keys[left], self.keys[right]);
    }
};

/// Sounds by their whole path: two names of one stay as the file has them, so
/// writing it does not change which of them is said.
const ByPath = struct {
    names: []const []const u8,

    pub fn lessThan(self: ByPath, left: usize, right: usize) bool {
        var buffers: [2][asset_path.max_path_len]u8 = undefined;
        return std.mem.lessThan(
            u8,
            asset_path.normalize(&buffers[0], self.names[left]) orelse self.names[left],
            asset_path.normalize(&buffers[1], self.names[right]) orelse self.names[right],
        );
    }
};

/// What the file calls the sound `clip`: the first of its names there, or
/// `clip` itself while it has no words.
fn nameIn(table: *const std.json.ObjectMap, clip: []const u8) []const u8 {
    var buffer: [asset_path.max_path_len]u8 = undefined;
    for (table.keys()) |name| {
        const path = asset_path.normalize(&buffer, name) orelse continue;
        if (std.mem.eql(u8, path, clip)) return name;
    }
    return clip;
}

/// The object `key` holds, made when it is not there.
fn tableOf(arena: Allocator, root: *Value, key: []const u8) error{OutOfMemory}!*std.json.ObjectMap {
    const found = try root.object.getOrPut(arena, key);
    if (!found.found_existing or found.value_ptr.* != .object) found.value_ptr.* = .{ .object = .empty };
    return &found.value_ptr.object;
}

fn speakerValue(arena: Allocator, before: ?Value, id: []const u8, name: ?[]const u8, color: ?[]const u8) error{OutOfMemory}!Value {
    var shown: []const u8 = id;
    var painted: ?[]const u8 = null;
    if (before) |held| switch (held) {
        .string => |written| painted = written,
        .object => |fields| {
            if (fields.get("name")) |value| if (value == .string) {
                shown = value.string;
            };
            if (fields.get("color")) |value| if (value == .string) {
                painted = value.string;
            };
        },
        else => {},
    };
    if (name) |new| shown = if (new.len > 0) new else id;
    if (color) |new| painted = new;
    // A name of its own needs the long form.
    if (std.mem.eql(u8, shown, id)) {
        if (painted) |written| return .{ .string = written };
    }
    var fields: std.json.ObjectMap = .empty;
    if (!std.mem.eql(u8, shown, id)) try fields.put(arena, "name", .{ .string = shown });
    if (painted) |written| try fields.put(arena, "color", .{ .string = written });
    return .{ .object = fields };
}

/// The lines a sound has in the file, as far as they can be used.
fn linesIn(arena: Allocator, before: ?Value) error{OutOfMemory}![]const Line {
    const held = before orelse return &.{};
    var reader: Reader = .{ .allocator = arena, .keep = arena, .problems = null };
    return reader.soundLines("", held);
}

/// Two times that are the same line: a hundredth of a second.
pub fn isAt(line: *const Line, at: f32) bool {
    return @abs(line.at - at) < 0.01;
}

fn linesAfter(arena: Allocator, before: ?Value, line: Line, at: ?f32) error{OutOfMemory}![]const Line {
    const time = at orelse return arena.dupe(Line, &.{line});
    var list: std.ArrayList(Line) = .empty;
    for (try linesIn(arena, before)) |held| {
        if (!isAt(&held, time) and list.items.len + 1 < max_lines) try list.append(arena, held);
    }
    var placed = line;
    placed.at = time;
    try list.append(arena, placed);
    std.mem.sort(Line, list.items, {}, byTime);
    return list.items;
}

fn linesWithout(arena: Allocator, before: ?Value, at: f32) error{OutOfMemory}![]const Line {
    var list: std.ArrayList(Line) = .empty;
    for (try linesIn(arena, before)) |held| {
        if (!isAt(&held, at)) try list.append(arena, held);
    }
    return list.items;
}

/// A sound's lines as the file has them: only its words when that is all there
/// is to it, and what every line has in common said once.
fn soundValue(arena: Allocator, lines: []const Line) error{OutOfMemory}!Value {
    const first = lines[0];
    if (lines.len == 1 and first.at == 0) {
        if (first.speaker.len == 0 and first.seconds == 0) return .{ .string = first.text };
        var fields: std.json.ObjectMap = .empty;
        if (first.speaker.len > 0) try fields.put(arena, "speaker", .{ .string = first.speaker });
        try fields.put(arena, "text", .{ .string = first.text });
        if (first.seconds > 0) try fields.put(arena, "seconds", numberValue(first.seconds));
        return .{ .object = fields };
    }
    const one_speaker = for (lines) |*line| {
        if (!std.mem.eql(u8, line.speaker, first.speaker)) break false;
    } else first.speaker.len > 0;
    var fields: std.json.ObjectMap = .empty;
    if (one_speaker) try fields.put(arena, "speaker", .{ .string = first.speaker });
    var list = std.json.Array.init(arena);
    for (lines) |*line| {
        var row: std.json.ObjectMap = .empty;
        try row.put(arena, "at", numberValue(line.at));
        if (!one_speaker and line.speaker.len > 0) try row.put(arena, "speaker", .{ .string = line.speaker });
        try row.put(arena, "text", .{ .string = line.text });
        if (line.seconds > 0) try row.put(arena, "seconds", numberValue(line.seconds));
        try list.append(.{ .object = row });
    }
    try fields.put(arena, "lines", .{ .array = list });
    return .{ .object = fields };
}

/// `2.4`, not the thirty digits a small float is.
fn numberValue(value: f32) Value {
    const hundredths: f64 = @round(@as(f64, value) * 100);
    if (@mod(hundredths, 100) == 0) return .{ .integer = @intFromFloat(hundredths / 100) };
    return .{ .float = hundredths / 100 };
}

test {
    _ = @import("subtitles_tests.zig");
}
