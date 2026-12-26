//! **The download budget** (`project.json` → `perf.download_budget_mb`,
//! docs/PROJECT_FORMAT.md → "How big the download is"): what the game's own files
//! add to every build, and past the budget the largest of them and what to do
//! first. `zigame check` says it as a warning, so a build does too; a bench
//! says it beside the frame and the memory.
//!
//! The engine's own part is not in it: it is the same for every game, and
//! nothing in a project changes it.
//!
//! Without a budget nothing is looked at. Within one, each file is asked for
//! its size. Only past it are the project's files read, for the assets that
//! none of them names (`assets/usage.zig`, then `mentions.zig`): nobody is
//! told to delete a file that anything still speaks of.
const std = @import("std");
const asset_import = @import("../assets/import.zig");
const usage = @import("../assets/usage.zig");
const blocking_io = @import("../util/blocking_io.zig");
const words = @import("../harness/memory_report_words.zig");
const carried_files = @import("carried_files.zig");
const mentions = @import("mentions.zig");
const manifest = @import("manifest.zig");
const packed_files = @import("packed_files.zig");
const Project = @import("project.zig").Project;

const Allocator = std.mem.Allocator;
const File = carried_files.File;
const Text = error{OutOfMemory}![]const u8;
const print = std.fmt.allocPrint;

/// The largest files a sentence names.
const named_files = 3;

/// What the game's own files take, against its budget.
pub const Reading = struct {
    /// Every file a build carries, the largest first.
    files: []const File,
    bytes: u64,
    /// As `project.json` says it.
    budget_mb: f64,

    pub fn over(self: Reading) bool {
        return self.megabytes() > self.budget_mb;
    }

    pub fn megabytes(self: Reading) f64 {
        return @as(f64, @floatFromInt(self.bytes)) / (1024.0 * 1024.0);
    }

    /// What they take, in a sentence; past the budget, the largest of them too.
    pub fn says(self: Reading, arena: Allocator) Text {
        const taken = words.size(self.bytes);
        if (!self.over()) return print(arena, "The game's own files take {f} in a build, within the download budget of {d} MB.", .{ taken, self.budget_mb });
        return print(arena, "The game's own files take {f} in a build, and the download budget is {d} MB. The largest: {s}.", .{ taken, self.budget_mb, try largestOf(arena, self.files) });
    }

    /// What makes it smaller, the surest first; "" within the budget.
    pub fn next(self: Reading, arena: Allocator, project: *const Project) Text {
        if (!self.over()) return "";
        const index: usage.ReferenceIndex = try .build(arena, project);
        var idle: std.ArrayList(File) = .empty;
        // What each of them is exported from, for nothing else uses it.
        var sources: std.ArrayList(?usage.Place) = .empty;
        var used: ?File = null;
        for (self.files) |file| {
            const use = index.use(file.path);
            const is_made = use.how == .made and use.times == 1;
            if (isAsset(file.path) and (use.times == 0 or is_made)) {
                try idle.append(arena, file);
                try sources.append(arena, if (is_made) use.place else null);
            } else if (used == null) used = file;
        }
        // Taking out what nothing uses changes nothing of the game: the first
        // thing to do as soon as it is a real part of what is too much.
        const excess = self.bytes -| @as(u64, @intFromFloat(self.budget_mb * 1024 * 1024));
        const enough = @max(1, @min(excess, self.bytes / 10));
        if (bytesOf(idle.items) >= enough) {
            const paths = try arena.alloc([]const u8, idle.items.len);
            for (paths, idle.items) |*path, file| path.* = file.path;
            const spoken_of = try mentions.find(arena, blocking_io.io(), project.root, &.{}, paths, .spoken_of);
            var unnamed: std.ArrayList(File) = .empty;
            var kept_bytes: u64 = 0;
            var kept: ?usize = null;
            for (idle.items, spoken_of, sources.items, 0..) |file, mention, source, place| {
                if (mention == null and source == null) {
                    try unnamed.append(arena, file);
                } else {
                    kept_bytes += file.bytes;
                    if (kept == null) kept = place;
                }
            }
            if (bytesOf(unnamed.items) >= enough) return takeOut(arena, unnamed.items);
            if (kept_bytes >= enough) return askFirst(arena, idle.items[kept.?], spoken_of[kept.?], sources.items[kept.?]);
        }
        return smaller(arena, (used orelse return "").path);
    }
};

/// The largest of `files`, with their sizes: "a (3 MB), b (2 MB) and c (1 MB)".
fn largestOf(arena: Allocator, files: []const File) Text {
    const largest = files[0..@min(files.len, named_files)];
    var list: std.ArrayList(u8) = .empty;
    for (largest, 0..) |file, index| {
        const before = if (index == 0) "" else if (index + 1 == largest.len) " and " else ", ";
        try list.print(arena, "{s}{s} ({f})", .{ before, file.path, words.size(file.bytes) });
    }
    return list.items;
}

fn bytesOf(files: []const File) u64 {
    var bytes: u64 = 0;
    for (files) |file| bytes += file.bytes;
    return bytes;
}

/// Whether it is one that `zigame asset` lists and can take out.
fn isAsset(path: []const u8) bool {
    return std.mem.startsWith(u8, path, "assets/") and asset_import.classify(path) != null;
}

/// Whether a command can be told with `path` in it. What a shell makes
/// something else of, as it does of `$(…)`, never goes into one: somebody
/// else named the file, and whoever is told the command runs it.
fn isPlain(path: []const u8) bool {
    for (path) |byte| if (!std.ascii.isAlphanumeric(byte) and std.mem.indexOfScalar(u8, "._-/ ", byte) == null) return false;
    return path.len != 0 and path[0] != '-';
}

/// Nothing in the project names any of `files`, the largest first.
fn takeOut(arena: Allocator, files: []const File) Text {
    const path = files[0].path;
    if (!isPlain(path)) {
        if (files.len == 1) return print(arena, "Nothing in the project names {s}: take it out.", .{path});
        return print(arena, "Nothing in the project names {d} of its assets, {f} together, the largest {s}: take them out.", .{ files.len, words.size(bytesOf(files)), try largestOf(arena, files) });
    }
    const mark: []const u8 = if (std.mem.indexOfScalar(u8, path, ' ') != null) "\"" else "";
    if (files.len == 1) return print(arena, "Nothing in the project names {s}: `zigame asset <dir> rm {s}{s}{s}` takes it out.", .{ path, mark, path, mark });
    return print(arena, "Nothing in the project names {d} of its assets, {f} together, the largest {s}: `zigame asset <dir> rm {s}{s}{s}` takes out the first.", .{
        files.len, words.size(bytesOf(files)), try largestOf(arena, files), mark, path, mark,
    });
}

/// One that no file the engine reads names, and that somebody may need all
/// the same: it is not for us to say that it can go. One of `mention` and
/// `source` says why.
fn askFirst(arena: Allocator, file: File, mention: ?mentions.Mention, source: ?usage.Place) Text {
    const said = mention orelse return keptFor(arena, file, "{s} is exported to it", .{source.?.file});
    const word = said.word orelse return keptFor(arena, file, "{s} could not be read", .{said.file});
    return keptFor(arena, file, "{s} speaks of \"{s}\"", .{ said.file, word });
}

fn keptFor(arena: Allocator, file: File, comptime why: []const u8, args: anytype) Text {
    return print(arena, "{s} takes {f}. No scene, screen, script or table of the game names it, but " ++ why ++ ": see whether the game still needs it.", .{ file.path, words.size(file.bytes) } ++ args);
}

/// What the project's own files take, or null when it sets no download budget.
pub fn read(arena: Allocator, project: *const Project) error{OutOfMemory}!?Reading {
    return readWithin(arena, project, null);
}

/// The same with a limit for the looks into archives.
fn readWithin(arena: Allocator, project: *const Project, patience: ?*packed_files.Patience) error{OutOfMemory}!?Reading {
    const settings = project.manifest().perf orelse return null;
    const budget_mb = settings.download_budget_mb orelse return null;
    var rule: carried_files.Rule = .of(project);
    rule.patience = patience;
    // `private_files.checkProject` names it, and a build takes the time.
    rule.unlooked_stays = true;
    const files = try carried_files.list(arena, blocking_io.io(), project.root, rule);
    var bytes: u64 = 0;
    for (files) |file| bytes += file.bytes;
    return .{ .files = files, .bytes = bytes, .budget_mb = budget_mb };
}

/// Warn of a game past its download budget. Never an error: it plays.
pub fn checkProject(allocator: Allocator, project: *const Project, collector: anytype) error{OutOfMemory}!void {
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const reading = (try readWithin(arena, project, collector.archivePatience())) orelse return;
    if (!reading.over()) return;
    try collector.add(.warn, manifest.file_name, null, "{s} {s}", .{ try reading.says(arena), try reading.next(arena, project) });
}

/// What makes a file the game uses smaller.
fn smaller(arena: Allocator, path: []const u8) Text {
    if (std.mem.startsWith(u8, path, "packages/")) {
        const name = path["packages/".len..];
        return print(arena, "{s} belongs to the package {s}, which stays as it was published: take a smaller package, or raise `perf.download_budget_mb`.", .{ path, name[0 .. std.mem.indexOfScalar(u8, name, '/') orelse name.len] });
    }
    const kind = (if (isAsset(path)) asset_import.classify(path) else null) orelse
        return print(arena, "If the game does not read {s}, keep it outside the project's folder.", .{path});
    return switch (kind) {
        .texture, .hdri => print(arena, "Save {s} at half its width and height, about a quarter of its size: `zigame screenshot <dir> --view textures` shows where a picture is finer than anybody sees, as long as all of them fit `rendering.textures.budget_mb`.", .{path}),
        .model => print(arena, "Give {s} smaller pictures, or fewer triangles.", .{path}),
        .sound => if (std.ascii.eqlIgnoreCase(std.fs.path.extension(path), ".wav"))
            print(arena, "Save {s} as .ogg, about a tenth of its size, and name that file in its place.", .{path})
        else
            print(arena, "Save {s} at a lower bit rate.", .{path}),
        .font => print(arena, "Save {s} with only the characters the game shows.", .{path}),
    };
}

test {
    _ = mentions;
    _ = @import("download_check_tests.zig");
}
