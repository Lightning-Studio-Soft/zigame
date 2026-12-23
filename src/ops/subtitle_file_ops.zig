//! **The words of a project's sounds, looked at and changed**
//! (docs/AUDIO.md → "Subtitles"): the `subtitles` op behind the tool of that
//! name and `zigame subtitles`. What a running game does with them is
//! `subtitle_ops.zig`; the file itself is `project/subtitles.zig`.
const std = @import("std");
const api = @import("api.zig");
const ops_mod = @import("ops.zig");
const hot_reload_ops = @import("hot_reload_ops.zig");
const subtitle_ops = @import("subtitle_ops.zig");
const asset_path = @import("../assets/asset_path.zig");
const asset_usage = @import("../assets/usage.zig");
const file = @import("../project/subtitles.zig");
const theme = @import("../ui/theme.zig");
const letters = @import("../util/letters.zig");
const ui_bindings = @import("../ui/bindings.zig");

const Allocator = std.mem.Allocator;
const Session = ops_mod.Session;

/// A change that was not made; `Change.why` says it in words.
const Refused = error{ Refused, OutOfMemory };

/// `subtitles`: change what the request names, then say how the file is.
pub fn opSubtitles(ctx: *anyopaque, allocator: Allocator, request: api.SubtitlesRequest) api.Error!api.Subtitles {
    const self: *Session = @ptrCast(@alignCast(ctx));
    const arena_state = try api.newArena(allocator);
    errdefer api.freeArena(arena_state);
    const arena = arena_state.allocator();
    var change: Change = .{ .self = self, .arena = arena, .request = &request };
    change.make() catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Refused => {},
    };
    var answer = try describe(self, arena);
    answer.arena = arena_state;
    answer.refused = change.why;
    return answer;
}

/// One request on its way into the file.
const Change = struct {
    self: *Session,
    arena: Allocator,
    request: *const api.SubtitlesRequest,
    why: []const u8 = "",

    fn refuse(self: *Change, comptime what: []const u8, detail: anytype) Refused {
        self.why = try std.fmt.allocPrint(self.arena, what, detail);
        return error.Refused;
    }

    /// Everything a request can be refused for is looked at before anything is
    /// written.
    fn make(self: *Change) Refused!void {
        const request = self.request;
        var bytes: []const u8 = self.self.project.readFile(self.arena, file.file_name, file.max_bytes) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.FileNotFound => "",
            // `describe` says so in the answer.
            else => return if (self.isChange()) self.refuse("{s} is not read ({s})", .{ file.file_name, @errorName(err) }),
        };
        if (!self.isChange()) return;
        const book = file.read(self.arena, bytes, null) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.NotJson => return self.refuse("{s} does not load, and writing it would lose what is in it: fix it first (check says where)", .{file.file_name}),
        };
        if (request.place) |place| bytes = try self.after(bytes, .{ .place = place });
        if (request.sound.len != 0) {
            bytes = try self.sound(bytes, &book);
        } else bytes = try self.speaker(bytes, &book);
        try self.write(bytes);
    }

    /// Whether anything but a look was asked for.
    fn isChange(self: *const Change) bool {
        const request = self.request;
        return request.text != null or request.speaker != null or request.seconds != null or request.at != null or
            request.remove or request.name != null or request.color != null or request.place != null;
    }

    fn after(self: *Change, bytes: []const u8, edit: file.Edit) Refused![]const u8 {
        return file.edited(self.arena, bytes, edit) catch |err| switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            // It was read a moment ago.
            error.NotJson => self.refuse("{s} does not load", .{file.file_name}),
        };
    }

    /// What a sound says, or that it says nothing.
    fn sound(self: *Change, bytes: []const u8, book: *const file.Book) Refused![]const u8 {
        const request = self.request;
        if (request.name != null or request.color != null) return self.refuse("name and color are a speaker's: say them with speaker alone, without a sound", .{});
        const buffer = try self.arena.alloc(u8, asset_path.max_path_len);
        const clip = asset_path.normalize(buffer, request.sound) orelse return self.refuse("a sound of {d} letters is no file in the project: say it as assets/voice/gate.wav, up to {d}", .{ request.sound.len, buffer.len });
        if (asset_path.escapesProject(clip) or !std.unicode.utf8ValidateSlice(clip)) return self.refuse("\"{s}\" is no file in the project", .{letters.whole(request.sound, 96)});
        if (request.at) |at| if (!(at >= 0 and at <= file.max_at)) return self.refuse("at is seconds after the sound starts, 0 to {d}", .{file.max_at});
        const held = book.find(clip);
        if (request.remove) {
            if (request.text != null) return self.refuse("remove takes the words away: leave text out", .{});
            const found = held orelse return self.refuse("{s} has no words", .{clip});
            if (request.at) |at| if (lineAt(found, at) == null) return self.refuse("{s} says nothing at {d} seconds", .{ clip, at });
            return self.after(bytes, .{ .silence = .{ .clip = clip, .at = request.at } });
        }
        const before = lineBefore(held, request.at);
        // Without text it is who says it, or how long, of a line that is there.
        const words = request.text orelse if (before) |line| line.text else return self.refuse("say what it says: text", .{});
        const text = std.mem.trim(u8, words, " \t\r\n");
        if (text.len == 0) return self.refuse("text has no words; remove takes a sound's words away", .{});
        if (text.len > file.max_text) return self.refuse("text is {d} bytes, and a line has at most {d}: give the sound several lines, each with at", .{ text.len, file.max_text });
        if (!std.unicode.utf8ValidateSlice(text)) return self.refuse("text is not UTF-8", .{});
        if (request.at != null and held != null and before == null and held.?.lines.len >= file.max_lines) return self.refuse("{s} has {d} lines, the most a sound has", .{ clip, file.max_lines });
        const seconds = request.seconds orelse if (before) |line| line.seconds else 0;
        if (!(seconds >= 0 and seconds <= file.max_seconds)) return self.refuse("seconds is 0 (as long as it takes to read) to {d}", .{file.max_seconds});
        const who = request.speaker orelse if (before) |line| line.speaker else if (held) |found| found.lines[0].speaker else "";
        return self.after(bytes, .{ .say = .{ .clip = clip, .at = request.at, .line = .{ .text = text, .speaker = try self.speakerId(who), .seconds = seconds } } });
    }

    /// Somebody's name and colour, or that they are not listed.
    fn speaker(self: *Change, bytes: []const u8, book: *const file.Book) Refused![]const u8 {
        const request = self.request;
        if (request.text != null or request.seconds != null or request.at != null) return self.refuse("say which sound says it: sound, its file in the project (assets/voice/gate.wav)", .{});
        const given = request.speaker orelse {
            if (request.name != null or request.color != null) return self.refuse("say whose they are: speaker", .{});
            if (request.remove) return self.refuse("say what to remove: a sound's words (sound) or a speaker", .{});
            return bytes;
        };
        const id = try self.speakerId(given);
        if (id.len == 0) return self.refuse("speaker is a name", .{});
        if (request.remove) {
            if (book.speaker(id) == null) return self.refuse("no speaker is called \"{s}\"", .{id});
            return self.after(bytes, .{ .remove_speaker = id });
        }
        if (request.name) |name| {
            if (name.len > file.max_name or !std.unicode.utf8ValidateSlice(name)) return self.refuse("name is what the player reads, up to {d} letters, or @a_key of strings.json", .{file.max_name});
        }
        if (request.color) |color| {
            if (theme.parseHex(color) == null) return self.refuse("color is #rrggbb, not \"{s}\"", .{letters.whole(color, 32)});
        }
        if (request.name == null and request.color == null and book.speaker(id) != null) return bytes;
        return self.after(bytes, .{ .speaker = .{ .id = id, .name = request.name, .color = request.color } });
    }

    fn speakerId(self: *Change, given: []const u8) Refused![]const u8 {
        const id = std.mem.trim(u8, given, " \t\r\n");
        if (id.len > file.max_name or !std.unicode.utf8ValidateSlice(id)) return self.refuse("speaker is a name of up to {d} letters", .{file.max_name});
        return id;
    }

    fn write(self: *Change, bytes: []const u8) Refused!void {
        const session = self.self;
        // The engine's own write: not to come back as a hand edit.
        hot_reload_ops.beforeOwnWrite(session, file.file_name);
        session.project.writeFile(file.file_name, bytes) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return self.refuse("{s} is not written ({s})", .{ file.file_name, @errorName(err) }),
        };
        hot_reload_ops.afterOwnWrite(session, file.file_name);
        subtitle_ops.load(session);
    }
};

/// The line of a sound that comes `at` seconds after it starts.
fn lineAt(found: *const file.Sound, at: f32) ?*const file.Line {
    for (found.lines) |*line| if (file.isAt(line, at)) return line;
    return null;
}

/// The line a change is about: the one at that time, or the only one.
fn lineBefore(held: ?*const file.Sound, at: ?f32) ?*const file.Line {
    const found = held orelse return null;
    if (at) |time| return lineAt(found, time);
    return if (found.lines.len == 1) &found.lines[0] else null;
}

/// How the file is, with what a game lacks: everything in `arena`.
fn describe(self: *Session, arena: Allocator) api.Error!api.Subtitles {
    var answer: api.Subtitles = .{ .arena = undefined };
    var problems: std.ArrayList([]const u8) = .empty;
    var found: std.ArrayList(file.Problem) = .empty;
    var book: file.Book = .{ .arena = .init(arena) };
    if (self.project.readFile(arena, file.file_name, file.max_bytes)) |bytes| {
        book = file.read(arena, bytes, &found) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.NotJson => broken: {
                try problems.append(arena, "it is not JSON, so no sound has words (check says where)");
                break :broken .{ .arena = .init(arena) };
            },
        };
    } else |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.FileNotFound => {},
        else => try problems.append(arena, try std.fmt.allocPrint(arena, "it is not read ({s})", .{@errorName(err)})),
    }
    for (found.items) |problem| try problems.append(arena, problem.text);
    answer.problems = problems.items;
    answer.place = book.place;

    const speakers = try arena.alloc(api.SubtitleSpeaker, book.speakers.len);
    for (book.speakers, speakers) |*who, *row| {
        const color = book.colorOf(who.id);
        var buffer: [10]u8 = undefined;
        // Without the last two digits: a name is never see-through.
        row.* = .{ .speaker = who.id, .name = who.name, .color = try arena.dupe(u8, theme.formatHex(.{ color[0], color[1], color[2], 1 }, &buffer)[0..7]) };
    }
    answer.speakers = speakers;

    const sounds = try arena.alloc(api.SubtitleSound, book.sounds.len);
    for (book.sounds, sounds) |*sound, *row| {
        const lines = try arena.alloc(api.SubtitleLine, sound.lines.len);
        for (sound.lines, lines) |*line, *out| out.* = .{ .at = line.at, .text = line.text, .speaker = line.speaker, .seconds = line.seconds };
        row.* = .{ .sound = sound.clip, .missing = !self.project.exists(sound.clip), .lines = lines };
    }
    answer.sounds = sounds;
    answer.without = try withoutWords(self, arena, &book);

    const now = try arena.alloc(api.SubtitleLine, self.subtitles.now.count);
    for (self.subtitles.now.slice(), now) |*row, *out| {
        var buffer: [ui_bindings.max_line + 1]u8 = undefined;
        out.* = .{ .text = try arena.dupe(u8, subtitle_ops.asRead(self, row.text(), &buffer)), .speaker = try arena.dupe(u8, row.speaker()) };
    }
    answer.now = now;
    return answer;
}

/// The project's sounds the file has no words for, by file.
fn withoutWords(self: *Session, arena: Allocator, book: *const file.Book) error{OutOfMemory}![]const []const u8 {
    var names: std.ArrayList([]u8) = .empty;
    try asset_usage.listFiles(arena, &self.project, asset_path.assets_dir, "", &names);
    var out: std.ArrayList([]const u8) = .empty;
    for (names.items) |name| {
        if (file.isSound(name) and book.find(name) == null) try out.append(arena, name);
    }
    std.mem.sort([]const u8, out.items, {}, lessThan);
    return out.items;
}

fn lessThan(_: void, left: []const u8, right: []const u8) bool {
    return std.mem.lessThan(u8, left, right);
}

test {
    _ = @import("subtitle_file_ops_tests.zig");
}
