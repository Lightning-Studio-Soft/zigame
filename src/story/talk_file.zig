//! **A conversation, as a file** (docs/STORY.md → "Talk"):
//! `talks/<name>.talk.json`, spoken by an entity's `Talk`.
//!
//! ```json
//! {
//!   "speakers": [
//!     { "id": "guard", "name": "@guard", "entity": "Guard", "speaking": "Talk", "listening": "Idle" },
//!     { "id": "hero", "name": "Mira", "entity": "Hero" }
//!   ],
//!   "lines": [
//!     { "if": "met_guard", "who": "guard", "say": "You again.", "go": "ask" },
//!     { "who": "guard", "say": "@guard.hello", "voice": "assets/voice/hello.wav", "do": "met_guard = true" },
//!     { "id": "ask", "who": "guard", "say": "Do you have the key?", "choices": [
//!       { "say": "Here it is.", "if": "has_key", "do": "emit gate_open", "go": "thanks" },
//!       { "say": "Not yet.", "go": "end" }
//!     ] },
//!     { "id": "thanks", "who": "guard", "say": "Go through." }
//!   ]
//! }
//! ```
//!
//! It is read from the top. A line whose `if` does not hold is passed over; one
//! with no `go` goes on to the next in the file; `"go": "end"` ends it, and so
//! does the end of the file. That is all there is to branching: no tree to keep
//! in one's head, and a file reads like a script.
const std = @import("std");
const story_json = @import("story_json.zig");
const timeline_file = @import("timeline_file.zig");
const Condition = @import("condition.zig").Condition;
const Deeds = @import("deed.zig").Deeds;
const Names = @import("timeline_plan.zig").Names;
const Nearest = @import("../util/nearest_name.zig").Nearest;
const Talk = @import("../components/talk.zig").Talk;

const Allocator = std.mem.Allocator;
const Value = std.json.Value;
pub const Diag = story_json.Diag;
pub const ParseError = story_json.Error;

/// The folder conversations live in.
pub const folder = "talks";
/// What a conversation's file name ends with.
pub const extension = ".talk.json";
/// Largest file read.
pub const max_bytes: usize = 1024 * 1024;
pub const max_lines: usize = 4000;
/// Most answers one line offers: what a screen has room for, and a mind.
pub const max_choices: usize = 8;
pub const max_speakers: usize = 64;
/// Most rows with `once` in one file.
pub const max_onces: usize = 128;
/// Most bytes said at once: what a widget holds, and about what is read in one go.
pub const max_words: usize = @import("../components/ui_common.zig").max_text_len;
/// Where a `go` goes to end the conversation.
pub const end_word = "end";

/// Somebody who speaks.
pub const Speaker = struct {
    /// What `who` calls them.
    id: []const u8 = "",
    /// The name shown with their words; `@key` for one in strings.json. The id
    /// when left out.
    name: []const u8 = "",
    /// Who they are in the scene: the camera finds them, their voice is heard
    /// from them and they play the clips.
    entity: []const u8 = "",
    /// The clip they play while they speak, over and over.
    speaking: []const u8 = "",
    /// The clip they play while somebody else does.
    listening: []const u8 = "",
    /// The colour their name is shown in.
    color: ?[3]f32 = null,

    /// What a screen calls them.
    pub fn shownName(self: *const Speaker) []const u8 {
        return if (self.name.len > 0) self.name else self.id;
    }

    pub const required = [_][]const u8{"id"};
    pub const ranges = .{ .color = .{ 0, 1 } };
    pub const longest = .{ .name = max_words };
    pub const about = .{
        .id = "what who calls them",
        .name = "the name shown; @key for one in strings.json; the id when left out",
        .entity = "who they are in the scene: camera, voice and clips",
        .speaking = "the clip they play while they speak",
        .listening = "the clip they play while somebody else does",
        .color = "the colour of their name",
    };
};

/// One answer the players can give.
pub const Choice = struct {
    say: []const u8 = "",
    /// Offered only when this holds.
    @"if": Condition = .{},
    /// Offered until it was taken once.
    once: bool = false,
    do: Deeds = .{},
    /// The line it leads to; the one after this in the file when left out.
    go: []const u8 = "",

    pub const required = [_][]const u8{"say"};
    pub const longest = .{ .say = max_words };
    pub const about = .{
        .say = "the words; @key for one in strings.json",
        .@"if" = "offered only when this holds",
        .once = "gone once it was taken",
        .do = "what taking it does",
        .go = "the line it leads to, or end; the next in the file when left out",
    };
};

/// One thing somebody says.
pub const Line = struct {
    /// What a `go` calls it.
    id: []const u8 = "",
    /// A speaker's id; nobody's name is shown when left out.
    who: []const u8 = "",
    /// The words. Left out, nothing is shown: the line only does what it does.
    say: []const u8 = "",
    /// Said only when this holds; else the next line is tried.
    @"if": Condition = .{},
    /// Said the first time it is come to and never again.
    once: bool = false,
    /// The recording.
    voice: []const u8 = "",
    volume: f32 = 1,
    /// A clip the speaker plays once, before the one they speak with.
    clip: []const u8 = "",
    /// What saying it does.
    do: Deeds = .{},
    /// It goes on by itself after this many seconds.
    @"for": ?f64 = null,
    /// What comes after it.
    go: []const u8 = "",
    choices: []const Choice = &.{},
    /// The picture while it is said, as in a time line; the conversation finds
    /// its own when left out.
    shot: ?timeline_file.Shot = null,

    pub const ranges = .{ .volume = .{ 0, 4 }, .@"for" = .{ 0, 600 } };
    pub const longest = .{ .say = max_words };
    pub const about = .{
        .id = "what a go calls it",
        .who = "a speaker's id",
        .say = "the words; @key for one in strings.json; none for a line that only does something",
        .@"if" = "said only when this holds, else the next line is tried",
        .once = "said the first time only",
        .voice = "the recording",
        .clip = "a clip the speaker plays once",
        .do = "what saying it does: coins += 5, has_key = true, emit gate_open",
        .@"for" = "it goes on by itself after this many seconds",
        .go = "the line after it, or end; the next in the file when left out",
        .choices = "answers to pick from",
        .shot = "the picture while it is said, a shot as in a time line",
    };
};

/// Who has to be done with a line before the next.
pub const Waits = enum {
    /// Whoever is first.
    any,
    /// Everybody: the slowest player too. An answer is the one most picked.
    all,
    /// The host's own player decides (`components/timeline.zig` → `hostOf`).
    host,
};

pub const File = struct {
    note: []const u8 = "",
    speakers: []const Speaker = &.{},
    lines: []const Line = &.{},
    waits_for: Waits = .any,
    /// Said in passing: nobody's input is taken, no camera moves, and every line
    /// goes on by itself.
    aside: bool = false,
    /// Film it: whoever speaks, over the shoulder of whom they speak to.
    camera: bool = true,
    /// The game's own screens and labels stay on the picture while it films.
    hud: bool = false,
    /// Seconds the picture takes to go there, and back to the player.
    blend: f64 = 0.7,
    /// Seconds the words of a line take to appear.
    reveal: f64 = 0.4,
    /// Holding `ui_back` goes on to the next answer, or to the end.
    skip: bool = true,

    pub const required = [_][]const u8{"lines"};
    pub const ranges = .{ .blend = .{ 0, 10 }, .reveal = .{ 0, 10 } };
    pub const about = .{
        .note = "what it is, in words",
        .speakers = "who speaks",
        .lines = "what is said, from the top",
        .waits_for = "who has to be done with a line before the next, in a game for several",
        .aside = "said in passing: no input taken, no camera, every line goes on by itself",
        .camera = "film whoever speaks, over the shoulder of whom they speak to",
        .hud = "the game's own screens and labels stay up while it films",
        .blend = "seconds the picture takes to go there and back",
        .reveal = "seconds the words of a line take to appear",
        .skip = "holding ui_back goes on to the next answer, or to the end",
    };
};

/// Where a line or an answer leads.
pub const Goal = union(enum) {
    line: u32,
    end,
};

/// A file with every name in it looked up.
pub const Script = struct {
    file: File,
    /// Where each line leads, and each answer of each line.
    goals: []const Goal,
    choice_goals: []const [max_choices]Goal,
    /// Which bit of `Talk.said` a `once` row has, 255 for none.
    onces: []const u8,
    choice_onces: []const [max_choices]u8,
    /// Who says each line, as a row of `file.speakers`, and whom they say it to.
    who: []const ?u8,
    to: []const ?u8,
    /// Everybody it is about.
    names: Names,

    /// The line `talk` is at, or null: before the first, and where this file has
    /// none, as a guest's may whose copy is shorter than the host's. **Whoever
    /// looks a line up asks this**, not `Talk.current`.
    pub fn lineOf(self: *const Script, talk: *const Talk) ?usize {
        const line = talk.current() orelse return null;
        return if (line < self.file.lines.len) line else null;
    }

    pub fn speakerOf(self: *const Script, line: usize) ?*const Speaker {
        const index = self.who[line] orelse return null;
        return &self.file.speakers[index];
    }

    pub fn listenerOf(self: *const Script, line: usize) ?*const Speaker {
        const index = self.to[line] orelse return null;
        return &self.file.speakers[index];
    }

    /// Whether it has a camera: somebody to film, or a shot of its own.
    pub fn films(self: *const Script) bool {
        return self.file.camera and !self.file.aside;
    }

    /// The line called `id`, or null.
    pub fn find(self: *const Script, id: []const u8) ?usize {
        if (id.len == 0) return null;
        for (self.file.lines, 0..) |*line, index| if (std.mem.eql(u8, line.id, id)) return index;
        return null;
    }

    /// Seconds after which a line goes on by itself, or null when it waits.
    pub fn stays(self: *const Script, line: usize) ?f64 {
        const row = &self.file.lines[line];
        if (row.@"for") |seconds| return seconds;
        // Nothing to read: it only did something.
        if (row.say.len == 0 and row.voice.len == 0 and row.choices.len == 0) return 0;
        return if (self.file.aside) timeline_file.readingTime(row.say) else null;
    }
};

pub const no_once: u8 = 255;

/// Read a conversation. Everything in the result lives on `arena`.
pub fn parse(arena: Allocator, text: []const u8, diag: *Diag) ParseError!Script {
    const value = try story_json.parseText(arena, text, max_bytes, diag);
    if (value != .object) {
        diag.set("a conversation is an object with speakers and lines", .{});
        return error.InvalidJson;
    }
    var reader: story_json.Reader = .{ .arena = arena, .diag = diag };
    return resolve(arena, try reader.read(File, value), diag);
}

fn resolve(arena: Allocator, file: File, diag: *Diag) ParseError!Script {
    if (file.lines.len == 0) return refuse(diag, "nothing is said: lines is empty", .{});
    if (file.lines.len > max_lines) return refuse(diag, "{d} lines; at most {d}", .{ file.lines.len, max_lines });
    if (file.speakers.len > max_speakers) return refuse(diag, "{d} speakers; at most {d}", .{ file.speakers.len, max_speakers });
    for (file.speakers, 0..) |*speaker, index| {
        if (speaker.id.len == 0) return refuse(diag, "speakers[{d}].id is empty", .{index});
        for (file.speakers[0..index]) |*other| {
            if (std.mem.eql(u8, other.id, speaker.id)) return refuse(diag, "speakers[{d}]: \"{s}\" is there twice", .{ index, speaker.id });
        }
    }
    const count = file.lines.len;
    var ids: std.StringHashMapUnmanaged(u32) = .empty;
    for (file.lines, 0..) |*line, index| {
        if (line.id.len == 0) continue;
        if (std.mem.eql(u8, line.id, end_word)) return refuse(diag, "lines[{d}].id can't be \"end\": that is where a go ends the conversation", .{index});
        const slot = try ids.getOrPut(arena, line.id);
        if (slot.found_existing) return refuse(diag, "lines[{d}].id \"{s}\" is lines[{d}]'s already", .{ index, line.id, slot.value_ptr.* });
        slot.value_ptr.* = @intCast(index);
    }
    const goals = try arena.alloc(Goal, count);
    const choice_goals = try arena.alloc([max_choices]Goal, count);
    const onces = try arena.alloc(u8, count);
    const choice_onces = try arena.alloc([max_choices]u8, count);
    const who = try arena.alloc(?u8, count);
    @memset(onces, no_once);
    @memset(choice_onces, @splat(no_once));
    @memset(choice_goals, @splat(.end));
    var once_count: usize = 0;
    for (file.lines, 0..) |*line, index| {
        who[index] = try speakerIndex(&file, line.who, index, diag);
        const next: Goal = if (index + 1 < count) .{ .line = @intCast(index + 1) } else .end;
        goals[index] = try goalOf(&ids, line.go, next, "", index, 0, diag);
        if (line.once) onces[index] = try nextOnce(&once_count, diag);
        if (line.choices.len > max_choices) return refuse(diag, "lines[{d}] has {d} choices; at most {d}", .{ index, line.choices.len, max_choices });
        if (file.aside and line.choices.len > 0) return refuse(diag, "lines[{d}].choices: nobody answers what is said in passing (aside)", .{index});
        for (line.choices, 0..) |*choice, number| {
            choice_goals[index][number] = try goalOf(&ids, choice.go, next, ".choices", index, number, diag);
            if (choice.once) choice_onces[index][number] = try nextOnce(&once_count, diag);
        }
    }
    const to = try arena.alloc(?u8, count);
    for (to, 0..) |*listener, index| listener.* = listenerIndex(&file, who, index);
    var names: Names = .{};
    for (file.speakers) |*speaker| try names.add(arena, speaker.entity);
    for (file.lines) |*line| if (line.shot) |*shot| try names.addShot(arena, shot);
    return .{ .file = file, .goals = goals, .choice_goals = choice_goals, .onces = onces, .choice_onces = choice_onces, .who = who, .to = to, .names = names };
}

/// Whom a line is said to: whoever of the others spoke last before it in the
/// file, else speaks next after it, else is in the list at all. Worked out from
/// the file alone, so a line is filmed the same whichever way it was come to.
fn listenerIndex(file: *const File, who: []const ?u8, line: usize) ?u8 {
    const speaker = who[line] orelse return null;
    var before = line;
    while (before > 0) {
        before -= 1;
        if (isOther(file, who[before], speaker)) return who[before];
    }
    for (who[line + 1 ..]) |next| if (isOther(file, next, speaker)) return next;
    for (0..file.speakers.len) |index| if (isOther(file, @intCast(index), speaker)) return @intCast(index);
    return null;
}

/// Somebody else, who is in the scene.
fn isOther(file: *const File, who: ?u8, speaker: u8) bool {
    const index = who orelse return false;
    return index != speaker and file.speakers[index].entity.len > 0;
}

fn speakerIndex(file: *const File, id: []const u8, line: usize, diag: *Diag) ParseError!?u8 {
    if (id.len == 0) return null;
    var nearest = Nearest.init(id);
    for (file.speakers, 0..) |*speaker, index| {
        if (std.mem.eql(u8, speaker.id, id)) return @intCast(index);
        nearest.consider(speaker.id);
    }
    if (nearest.best) |name| return refuse(diag, "lines[{d}].who: no speaker is called \"{s}\" (did you mean \"{s}\"?)", .{ line, id, name });
    return refuse(diag, "lines[{d}].who: no speaker is called \"{s}\"; speakers says who there is", .{ line, id });
}

fn goalOf(ids: *const std.StringHashMapUnmanaged(u32), go: []const u8, next: Goal, comptime list: []const u8, line: usize, number: usize, diag: *Diag) ParseError!Goal {
    if (go.len == 0) return next;
    if (std.mem.eql(u8, go, end_word)) return .end;
    if (ids.get(go)) |index| return .{ .line = index };
    var nearest = Nearest.init(go);
    var names = ids.keyIterator();
    while (names.next()) |name| nearest.consider(name.*);
    var place: [48]u8 = undefined;
    const where = if (list.len == 0)
        std.fmt.bufPrint(&place, "lines[{d}].go", .{line}) catch unreachable
    else
        std.fmt.bufPrint(&place, "lines[{d}]" ++ list ++ "[{d}].go", .{ line, number }) catch unreachable;
    if (nearest.best) |name| return refuse(diag, "{s}: no line is called \"{s}\" (did you mean \"{s}\"?)", .{ where, go, name });
    return refuse(diag, "{s}: no line is called \"{s}\"", .{ where, go });
}

fn nextOnce(count: *usize, diag: *Diag) ParseError!u8 {
    if (count.* >= max_onces) return refuse(diag, "more than {d} rows with once; keep the others with a variable", .{max_onces});
    defer count.* += 1;
    return @intCast(count.*);
}

fn refuse(diag: *Diag, comptime format: []const u8, args: anytype) ParseError {
    diag.set(format, args);
    return error.InvalidField;
}

/// The format in words, one line a key.
pub fn describe(writer: *std.Io.Writer) std.Io.Writer.Error!void {
    try writer.writeAll("A conversation (talks/<name>.talk.json) has:\n");
    try story_json.describe(writer, File, "  ");
    inline for (.{ .{ "speakers", Speaker }, .{ "lines", Line }, .{ "choices", Choice } }) |part| {
        try writer.print("\nEach row of {s} has:\n", .{part[0]});
        try story_json.describe(writer, part[1], "  ");
    }
}

test {
    _ = @import("talk_file_tests.zig");
}
