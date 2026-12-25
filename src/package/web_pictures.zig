//! **The engine's moving pictures a browser game takes along** (docs/EFFECTS.md
//! -> "In a browser"). The engine a page downloads has none of them
//! (`effects/sheets.zig`), so `zigame build --web` reads what the game names
//! and packs the ones its effects may need among the game's own files: none
//! for a game that plays no effect.
const std = @import("std");
const bundle = @import("bundle.zig");
const web_archive = @import("web_archive.zig");
const cue_file = @import("../cues/cue_file.zig");
const effects = @import("../effects/effects.zig");
const folder_walk = @import("../util/folder_walk.zig");
const formats = @import("../project/formats.zig");
const reactions = @import("../components/reactions.zig");

const Allocator = std.mem.Allocator;
const Dir = std.Io.Dir;
const ready = effects.ready;
const sheets = effects.sheets;

/// Some of `sheets.all`, by where they stand in it.
pub const Set = std.StaticBitSet(sheets.all.len);

/// What names an effect: a scene, a prefab, a cue, a table or an animation's
/// events (JSON), a script, a project's own Zig.
const read_kinds = [_][]const u8{ ".json", ".lua", ".zig" };
/// The largest file that is read; a game with a larger one takes every picture
/// along.
const most_bytes = 64 * 1024 * 1024;
/// The longest quoted word that can name one, `effect:` and a bone included.
const longest_word = 200;

/// The pictures the effects of the game in `project_dir` may need: those its
/// own effect files are drawn with, and those of each ready effect it names
/// anywhere. A script that puts a name together from its beginning
/// (`"hit_" .. surface`) names all that begin so.
pub fn neededBy(allocator: Allocator, io: std.Io, project_dir: []const u8) !Set {
    var search: Search = .{ .allocator = allocator, .io = io };
    var project = try Dir.cwd().openDir(io, project_dir, .{ .iterate = true });
    defer project.close(io);
    var walker = try project.walkSelectively(allocator);
    defer folder_walk.end(&walker, io);
    while (try walker.next(io)) |entry| {
        if (entry.depth() > bundle.max_depth or bundle.isSkipped(entry.basename, entry.depth() - 1)) continue;
        switch (entry.kind) {
            .directory => try walker.enter(io, entry),
            .file => for (read_kinds) |kind| if (std.mem.endsWith(u8, entry.basename, kind)) try search.read(entry.dir, entry.basename, entry.path),
            else => {},
        }
    }
    return search.finish();
}

/// They as files of the game, for `web_archive.write`.
pub fn filesOf(set: Set, buffer: *[sheets.all.len]web_archive.Added) []const web_archive.Added {
    var count: usize = 0;
    var each = set.iterator(.{});
    while (each.next()) |index| : (count += 1) buffer[count] = .{ .path = sheets.all[index].place, .bytes = sheets.all[index].file };
    return buffer[0..count];
}

/// What they add to the download, by name: `smoke 564.3 KB, fire 370.4 KB`.
pub fn describe(set: Set, out: *std.Io.Writer) std.Io.Writer.Error!void {
    var each = set.iterator(.{});
    var between: []const u8 = "";
    while (each.next()) |index| : (between = ", ") {
        var size: [32]u8 = undefined;
        try out.print("{s}{s} {s}", .{ between, sheets.all[index].name, bundle.humanSize(&size, sheets.all[index].file.len) });
    }
}

/// Whose words a file's are.
const Source = enum {
    /// A script, or the project's own Zig.
    code,
    /// A file in which the engine looks for an effect.
    engine,
    /// The game's own data, whatever it calls its things: `"effect": "fire"`
    /// on a card is not an effect of ours.
    game,

    fn of(path: []const u8) Source {
        if (isCode(path)) return .code;
        // Which are of no kind that has a number (`project/formats.zig`).
        const inside = formats.inPackage(path) orelse path;
        if (std.mem.startsWith(u8, inside, cue_file.folder ++ "/") and std.mem.endsWith(u8, inside, cue_file.extension)) return .engine;
        const which = formats.whichAt(path) orelse return .game;
        return if (canName(which)) .engine else .game;
    }
};

fn isCode(path: []const u8) bool {
    return std.mem.endsWith(u8, path, ".lua") or std.mem.endsWith(u8, path, ".zig");
}

/// Whether a file of this kind can name an effect that plays. A new kind has
/// to say so here, or a browser would draw its effects without their pictures.
fn canName(which: formats.Which) bool {
    return switch (which) {
        .scene, .snapshot, .machine, .effect => true,
        .project, .save, .progress, .replay, .baseline, .strings, .prompts, .credits, .material, .moves, .generator, .tiles, .edits, .recipe, .import_settings, .art_export, .package, .tripo_job, .tripo_budget => false,
    };
}

const Search = struct {
    allocator: Allocator,
    io: std.Io,
    /// Whether the game has an effect at all: without one `"fire"` is only
    /// what most call the key that shoots.
    plays: bool = false,
    /// The ready effects it names, and those a file of its own stands for.
    named: std.StaticBitSet(ready.all.len) = .empty,
    replaced: std.StaticBitSet(ready.all.len) = .empty,
    found: Set = .empty,

    fn read(self: *Search, dir: Dir, basename: []const u8, path: []const u8) !void {
        const text = dir.readFileAlloc(self.io, basename, self.allocator, .limited(most_bytes)) catch |err| switch (err) {
            // There is no telling what it names.
            error.StreamTooLong => {
                self.plays = true;
                self.found = .full;
                return;
            },
            else => |other| return other,
        };
        defer self.allocator.free(text);
        // Of any length: each folder was opened from the one it is in.
        const slashed = try self.allocator.dupe(u8, path);
        defer self.allocator.free(slashed);
        std.mem.replaceScalar(u8, slashed, '\\', '/');
        if (effects.library.nameOf(slashed)) |name| {
            self.plays = true;
            for (&ready.all, 0..) |*one, index| if (std.mem.eql(u8, one.name, name)) self.replaced.set(index);
            return self.drawnBy(text);
        }
        if (isCode(slashed) and effects.ahead.callsOurs(text)) self.plays = true;
        self.words(text, .of(slashed));
    }

    /// Every quoted word of `text`. Each quote is tried as the first of two, so
    /// one that stands alone, as in a comment, hides nothing.
    fn words(self: *Search, text: []const u8, source: Source) void {
        for (text, 0..) |letter, at| {
            if (letter != '"' and letter != '\'') continue;
            const rest = text[at + 1 ..];
            const end = std.mem.findScalar(u8, rest[0..@min(rest.len, longest_word)], letter) orelse continue;
            const after = std.mem.trimStart(u8, rest[end + 1 ..], " \t\r\n");
            if (saysEffect(rest[0..end], std.mem.startsWith(u8, after, ":"), source)) self.plays = true;
            self.word(rest[0..end], std.mem.startsWith(u8, after, "..") or std.mem.startsWith(u8, after, "++"));
        }
    }

    /// Whether the quoted `text` says that the game has an effect: the
    /// component (in a scene it is a key, and `"name": "Effect"` is an entity
    /// called so), what a file of the engine calls one it plays, or a
    /// reaction's row.
    fn saysEffect(text: []const u8, is_key: bool, source: Source) bool {
        if (source == .game) return false;
        if (std.mem.eql(u8, text, @tagName(reactions.Action.play_effect))) return true;
        if (std.mem.eql(u8, text, "Effect")) return is_key or source == .code;
        return source == .engine and is_key and (std.mem.eql(u8, text, "effect") or std.mem.eql(u8, text, "effects"));
    }

    /// `text` is a whole name, or how one begins when the rest `follows`.
    fn word(self: *Search, text: []const u8, follows: bool) void {
        var name = text;
        if (effects.event_name.read(text)) |event| {
            self.plays = true;
            name = event.effect;
        }
        if (std.mem.findScalar(u8, name, '@')) |bone| name = name[0..bone];
        // `string.format("hit_%s", surface)`
        const put_in = std.mem.findScalar(u8, name, '%');
        if (put_in) |at| name = name[0..at];
        if (name.len == 0) return;
        const begins = follows or put_in != null;
        for (&ready.all, 0..) |*one, index| {
            if (if (begins) std.mem.startsWith(u8, one.name, name) else std.mem.eql(u8, one.name, name)) self.named.set(index);
        }
    }

    /// The pictures of the effect file `text`. One that does not read is never
    /// played.
    fn drawnBy(self: *Search, text: []const u8) !void {
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        var why: effects.format.Diag = .{};
        const definition = effects.format.parse(arena.allocator(), text, &why) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return,
        };
        inline for (.{ definition.emitters, definition.beams, definition.ribbons }) |parts| for (parts) |*part| {
            if (sheets.indexOf(part.sprite.slice())) |index| self.found.set(index);
        };
        // What its particles play is played too.
        var names: effects.played.Names = .of(definition);
        while (names.next()) |name| self.word(name, false);
    }

    fn finish(self: *Search) !Set {
        if (!self.plays) return .empty;
        var asked = self.replaced;
        while (true) {
            // One may name others.
            const index = self.named.differenceWith(asked).findFirstSet() orelse return self.found;
            asked.set(index);
            try self.drawnBy(ready.all[index].text);
        }
    }
};

test {
    _ = @import("web_pictures_tests.zig");
}
