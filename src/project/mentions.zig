//! **Whether any file of the project still speaks of another**: the last look
//! before anybody is told that nothing names it (`download_check.zig`, and
//! `assets/usage.zig` for the list of the assets and their deletion). The
//! where-used index (`assets/usage.zig`) reads the files the engine reads. A
//! person's notes, a table in columns, a list for a tool of their own or a
//! file in the game's own format can name one too, and then it is not for us
//! to call it unused.
//!
//! Every file is searched, for a name wherever its folder is written
//! (`boss.glb`), and for the name without its ending as a word by itself
//! (`boss`), in large or small letters. Whoever wants the surer half asks for
//! `named`. Not searched: pictures, models, sounds
//! and fonts; the engine's folder, git's and the builds; what only lists
//! the files there are, which is no use of them: the credits, an import
//! sidecar, a made sound's recipe, a Tripo job's record, what a recording's
//! frames took, the engine's own part of the agent guide; and the file itself.
const std = @import("std");
const asset_import = @import("../assets/import.zig");
const import_settings = @import("../assets/import_settings.zig");
const credits = @import("../assets/credits.zig");
const recipe = @import("../sound_design/recipe.zig");
const frame_history = @import("../harness/frame_history.zig");
const agent_files = @import("agent_files.zig");
const carried_files = @import("carried_files.zig");
const formats = @import("formats.zig");

const Allocator = std.mem.Allocator;
const Dir = std.Io.Dir;

/// Who speaks of a file.
pub const Mention = struct {
    /// Project-relative.
    file: []const u8,
    /// What it calls it. Null: that file could not be read, and may.
    word: ?[]const u8,
    /// The line, from 1 on.
    line: u32 = 0,
};

/// A scene that is open, as it is now and not as it was last saved.
pub const Open = struct {
    /// Project-relative; "" for one that was never saved.
    path: []const u8,
    text: []const u8,
    /// Its file counts beside it: for a deletion that nothing brings back.
    saved_too: bool = false,

    /// What it is called where it is told.
    pub fn name(self: *const Open) []const u8 {
        return if (self.path.len == 0) "the open scene" else self.path;
    }
};

/// What it takes to speak of a file.
pub const How = enum {
    /// Its name, whatever is before it, or its name without the ending.
    spoken_of,
    /// Its whole name, with none before it or its own folder, or a part of it.
    named,
};

/// A name without its ending is a word to look for from this length on: a
/// shorter one is in every other text.
const shortest_word = 4;

/// Read at once.
pub const chunk_bytes = 1 << 20;

/// A file that is no text is searched up to this size.
const most_binary_bytes = 64 << 20;

/// For each of `paths` (project-relative files, each with an ending), the
/// first file found that speaks of it, or null when none does. `open` are the
/// scenes that are open. Everything in the answer is `arena`'s.
pub fn find(arena: Allocator, io: std.Io, root: []const u8, open: []const Open, paths: []const []const u8, how: How) error{OutOfMemory}![]const ?Mention {
    return findReading(chunk_bytes, arena, io, root, open, paths, how);
}

/// `find`, with about `at_once` bytes of a file in memory at a time.
pub fn findReading(at_once: usize, arena: Allocator, io: std.Io, root: []const u8, open: []const Open, paths: []const []const u8, how: How) error{OutOfMemory}![]const ?Mention {
    var search: Search = .{ .arena = arena, .io = io, .how = how, .open = open, .paths = paths, .found = try arena.alloc(?Mention, paths.len), .left = paths.len };
    @memset(search.found, null);
    const names = try arena.alloc([]const u8, paths.len);
    const folders = try arena.alloc([]const u8, paths.len);
    for (paths, names, folders, 0..) |path, *name, *folder, place| {
        const small = try std.ascii.allocLowerString(arena, path);
        name.* = std.fs.path.basenamePosix(small);
        folder.* = small[0 .. small.len - name.len];
        search.longest = @max(search.longest, small.len);
        if (name.len < shortest_word) continue;
        const beginning = name.*[0..shortest_word].*;
        search.beginnings.set(slotOf(beginning));
        const slot = try search.by_beginning.getOrPut(arena, beginning);
        if (!slot.found_existing) slot.value_ptr.* = .empty;
        try slot.value_ptr.append(arena, place);
    }
    search.names = names;
    search.folders = folders;
    if (paths.len == 0) return search.found;
    for (open) |*scene| {
        const text = try std.ascii.allocLowerString(arena, scene.text);
        search.look(text, 0, text.len, try arena.dupe(u8, scene.name()));
    }
    search.buffer = try arena.alloc(u8, at_once + 2 * (search.longest + 1));
    if (Dir.cwd().openDir(io, root, .{ .iterate = true })) |opened| {
        var dir = opened;
        defer dir.close(io);
        try search.folder(dir, "", 0);
    } else |_| search.unread = "the project's folder";
    if (search.unread) |file| for (search.found) |*found| {
        if (found.* == null) found.* = .{ .file = file, .word = null };
    };
    return search.found;
}

const Beginning = [shortest_word]u8;

fn slotOf(beginning: Beginning) u16 {
    const word: u32 = @bitCast(beginning);
    return @truncate((word *% 0x9E3779B1) >> 16);
}

const Search = struct {
    arena: Allocator,
    io: std.Io,
    how: How,
    open: []const Open,
    paths: []const []const u8,
    /// In small letters, as the text is made before it is searched; and what
    /// each path has before its name.
    names: []const []const u8 = &.{},
    folders: []const []const u8 = &.{},
    /// The longest of the paths.
    longest: usize = 0,
    /// Lines that ended before the text that is searched.
    lines: u32 = 0,
    found: []?Mention,
    left: usize,
    /// The first file or folder that could not be read.
    unread: ?[]const u8 = null,
    /// Names by how they begin, and which beginnings there are.
    by_beginning: std.AutoHashMapUnmanaged(Beginning, std.ArrayList(usize)) = .empty,
    beginnings: std.StaticBitSet(1 << 16) = .empty,
    buffer: []u8 = &.{},

    fn folder(self: *Search, dir: Dir, path: []const u8, depth: usize) error{OutOfMemory}!void {
        var entries = dir.iterate();
        while (entries.next(self.io) catch return self.missed(path)) |entry| {
            if (self.left == 0) return;
            const inside = if (path.len == 0) try self.arena.dupe(u8, entry.name) else try std.fmt.allocPrint(self.arena, "{s}/{s}", .{ path, entry.name });
            if (isPassedOver(inside, entry.name, depth)) continue;
            const kind = switch (entry.kind) {
                .file, .directory => entry.kind,
                // A link: to a file, that one is read; to a folder, it could
                // go round in a circle.
                .sym_link, .unknown => if (dir.statFile(self.io, entry.name, .{})) |stat| stat.kind else |_| {
                    self.missed(inside);
                    continue;
                },
                else => continue,
            };
            switch (kind) {
                .file => if (!self.isReplaced(inside)) self.file(dir, entry.name, inside) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    error.Unreadable => self.missed(inside),
                },
                .directory => {
                    if (entry.kind != .directory or depth + 1 >= carried_files.max_depth) {
                        self.missed(inside);
                        continue;
                    }
                    var child = dir.openDir(self.io, entry.name, .{ .iterate = true }) catch {
                        self.missed(inside);
                        continue;
                    };
                    defer child.close(self.io);
                    try self.folder(child, inside, depth + 1);
                },
                else => {},
            }
        }
    }

    fn missed(self: *Search, path: []const u8) void {
        if (self.unread == null) self.unread = path;
    }

    /// Whether the scene at `path` counts as it is open, and its file does not.
    fn isReplaced(self: *const Search, path: []const u8) bool {
        for (self.open) |*scene| if (!scene.saved_too and std.mem.eql(u8, scene.path, path)) return true;
        return false;
    }

    fn file(self: *Search, dir: Dir, name: []const u8, path: []const u8) error{ OutOfMemory, Unreadable }!void {
        self.lines = 0;
        if (isGuide(path)) {
            const text = dir.readFileAlloc(self.io, name, self.arena, .limited(chunk_bytes)) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return error.Unreadable,
            };
            const ours = agent_files.locate(text);
            _ = std.ascii.lowerString(text, text);
            self.look(text[0..ours.start], 0, ours.start, path);
            self.lines = linesIn(text[0..ours.end]);
            self.look(text[ours.end..], 0, text.len - ours.end, path);
            return;
        }
        var opened = dir.openFile(self.io, name, .{}) catch return error.Unreadable;
        defer opened.close(self.io);
        var reading: [4096]u8 = undefined;
        var reader = opened.reader(self.io, &reading);
        // Where a name may begin that was not looked at yet, with the folders
        // before it.
        var from: usize = 0;
        var filled: usize = 0;
        var total: u64 = 0;
        while (self.left != 0) {
            const room = self.buffer[filled..];
            const got = reader.interface.readSliceShort(room) catch return error.Unreadable;
            if (total == 0 and std.mem.indexOfScalar(u8, room[0..got], 0) != null) {
                const stat = opened.stat(self.io) catch return error.Unreadable;
                if (stat.size > most_binary_bytes) return;
            }
            total += got;
            _ = std.ascii.lowerString(room[0..got], room[0..got]);
            filled += got;
            const ended = got < room.len;
            const until = if (ended) filled else filled - (self.longest + name_ends_within);
            self.look(self.buffer[0..filled], from, until, path);
            if (ended) return;
            from = @min(until, self.longest + name_ends_within);
            const kept = self.buffer[until - from .. filled];
            self.lines += linesIn(self.buffer[0 .. until - from]);
            @memmove(self.buffer[0..kept.len], kept);
            filled = kept.len;
        }
    }

    /// Find the names that begin in `text[from..until]`.
    fn look(self: *Search, text: []const u8, from: usize, until: usize, path: []const u8) void {
        var at = from;
        while (at < until and at + shortest_word <= text.len) : (at += 1) {
            const beginning = text[at..][0..shortest_word].*;
            if (!self.beginnings.isSet(slotOf(beginning))) continue;
            const places = self.by_beginning.getPtr(beginning) orelse continue;
            if (at != 0 and isWordByte(text[at - 1])) continue;
            var index = places.items.len;
            while (index != 0) {
                index -= 1;
                const place = places.items[index];
                const name = self.names[place];
                const word = wordAt(text[at..], name) orelse continue;
                // What a file says of itself is no use of it.
                if (std.mem.eql(u8, path, self.paths[place])) continue;
                if (self.how == .named and (word.len != name.len or !isIn(text[0..at], self.folders[place], name))) continue;
                self.found[place] = .{ .file = path, .word = std.fs.path.basenamePosix(self.paths[place])[0..word.len], .line = self.lines + linesIn(text[0..at]) + 1 };
                _ = places.swapRemove(index);
                self.left -= 1;
            }
        }
    }
};

fn linesIn(text: []const u8) u32 {
    return @intCast(std.mem.countScalar(u8, text, '\n'));
}

/// Whether the file that is named after `before` can be `name` in `folder`
/// (`assets/kit/`). `kit/`, `./assets/kit/` and what is put in as the game
/// runs, `%s/`, can be that folder; `other/` is not, nor is a package's
/// `packages/coins/assets/kit/`.
fn isIn(before: []const u8, folder: []const u8, name: []const u8) bool {
    var left = before.len;
    var rest = folder.len;
    while (left != 0 and rest != 0) {
        const byte = if (before[left - 1] == '\\') '/' else before[left - 1];
        if (byte != folder[rest - 1]) break;
        left -= 1;
        rest -= 1;
    }
    // Without an ending it is a word like another, `license`.
    if (rest == folder.len) return std.fs.path.extension(name).len != 0;
    if (rest == 0 and isPackage(before[0..left])) return false;
    if (left == 0 or !isWordByte(before[left - 1])) return true;
    // `%02d/`
    return std.mem.indexOfScalar(u8, before[left -| 5..left], '%') != null;
}

/// Whether `before` ends as a package's folder does, `packages/coins/`.
fn isPackage(before: []const u8) bool {
    if (!std.mem.endsWith(u8, before, "/")) return false;
    const folder = before[0 .. before.len - 1];
    const slash = std.mem.lastIndexOfScalar(u8, folder, '/') orelse return false;
    return std.mem.endsWith(u8, folder[0..slash], "packages");
}

/// The bytes after a name that say whether it ends there.
const name_ends_within = 2;

/// Whether a name ends before `rest`: `crate.png.old` is another file than
/// `crate.png`, which can end a sentence.
fn endsBefore(rest: []const u8) bool {
    if (rest.len == 0) return true;
    if (isWordByte(rest[0])) return false;
    return rest[0] != '.' or rest.len == 1 or !isWordByte(rest[1]);
}

/// The part of `name` that `text` begins with: all of it, or without its
/// ending, as a word by itself.
fn wordAt(text: []const u8, name: []const u8) ?[]const u8 {
    if (std.mem.startsWith(u8, text, name) and endsBefore(text[name.len..])) return name;
    const stem = std.fs.path.stem(name);
    if (stem.len < shortest_word or std.mem.indexOfAny(u8, stem, "abcdefghijklmnopqrstuvwxyz") == null) return null;
    if (!std.mem.startsWith(u8, text, stem)) return null;
    const rest = text[stem.len..];
    if (rest.len == 0) return stem;
    if (isWordByte(rest[0])) return null;
    // `boss.png` is another file than `boss.glb`.
    if (rest[0] == '.') {
        const end = std.mem.indexOfNonePos(u8, rest, 1, "abcdefghijklmnopqrstuvwxyz0123456789") orelse rest.len;
        if (asset_import.classify(text[0 .. stem.len + end]) != null) return null;
    }
    return stem;
}

/// Bytes past ASCII are letters of some alphabet.
fn isWordByte(byte: u8) bool {
    return std.ascii.isAlphanumeric(byte) or byte == '_' or byte == '-' or byte >= 0x80;
}

fn isGuide(path: []const u8) bool {
    return std.mem.eql(u8, path, "AGENTS.md") or std.mem.eql(u8, path, ".claude/CLAUDE.md");
}

fn isPassedOver(path: []const u8, name: []const u8, depth: usize) bool {
    if (isWorkshop(name, depth)) return true;
    if (depth == 0) for ([_][]const u8{ credits.file_name, credits.markdown_name }) |skipped| {
        if (std.mem.eql(u8, name, skipped)) return true;
    };
    return asset_import.classify(name) != null or import_settings.isSidecar(name) or recipe.isRecipe(name) or
        formats.whichAt(path) == .tripo_job or
        std.ascii.endsWithIgnoreCase(path, frame_history.beside_extension) or carried_files.isBlend(name);
}

/// Whether an entry of the project's folder, or of one `depth` below it, is
/// no part of the game: the engine's own folder, git's and the builds.
pub fn isWorkshop(name: []const u8, depth: usize) bool {
    for (carried_files.skipped_anywhere) |skipped| if (std.mem.eql(u8, name, skipped)) return true;
    return depth == 0 and std.mem.eql(u8, name, carried_files.build_folder);
}

test {
    _ = @import("mentions_tests.zig");
}
