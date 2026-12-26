//! **What in a project's folder may hold somebody's keys**, in one table, for
//! whoever sorts a project's files: a build takes none of it
//! (`carried_files.zig`), a history that zigame begins leaves it out
//! (`ops/history_ops.zig`), and no checkpoint takes a new `.env`
//! (`history/left_out.zig`). It is what each agent CLI keeps there, and the `.env`
//! in which many tools look for their keys. An agent that is added to `Provider`
//! stops this compiling until it has its row.
//!
//! A game may have a folder of its own that is called like a CLI's (`_agents/`).
//! It stays behind too, and so does a `.env` that the game would read:
//! `zigame check`, a build and a publish say so in one line for each
//! (`leftBehind`, `envLeftBehind`).
const std = @import("std");
const asset_import = @import("../assets/import.zig");
const asset_path = @import("../assets/asset_path.zig");
const blocking_io = @import("../util/blocking_io.zig");
const carried_files = @import("carried_files.zig");
const folder_walk = @import("../util/folder_walk.zig");
const trust = @import("trust.zig");
const Project = @import("project.zig").Project;
const Provider = @import("../agent/api.zig").Provider;

const Allocator = std.mem.Allocator;
const Dir = std.Io.Dir;

/// What one CLI has at the top of a project.
pub const Kept = struct {
    /// What a person calls the CLI.
    name: []const u8,
    /// Its folders.
    folders: []const []const u8,
    /// Its settings that a history leaves out: a server's key may stand there.
    settings: []const []const u8,
};

/// What `provider`'s CLI keeps.
pub fn keptBy(provider: Provider) Kept {
    return switch (provider) {
        // The commands, skills and guides in there are the project's, and so is
        // its `settings.json`, which is made to be shared.
        .claude => .{ .name = "Claude Code", .folders = &.{".claude"}, .settings = &.{".claude/settings.local.json"} },
        .codex => .{ .name = "Codex", .folders = &.{".codex"}, .settings = &.{".codex"} },
        .gemini => .{ .name = "Gemini CLI", .folders = &.{".gemini"}, .settings = &.{".gemini"} },
        .antigravity => .{ .name = "Antigravity CLI", .folders = &antigravity, .settings = &antigravity },
    };
}

const antigravity = trust.antigravity_folders ++ [_][]const u8{".antigravity"};

/// Every CLI's folders.
pub const folders: []const []const u8 = ofAll("folders");
/// Every CLI's settings that a history leaves out.
pub const settings: []const []const u8 = ofAll("settings");

fn ofAll(comptime part: []const u8) []const []const u8 {
    comptime {
        var all: []const []const u8 = &.{};
        for (std.enums.values(Provider)) |provider| all = all ++ @field(keptBy(provider), part);
        return all;
    }
}

/// What stands behind `.env.` in the name of a file that says which keys there
/// are, holds none, and is made to be shared.
const shared_env = [_][]const u8{ "example", "sample", "template", "dist", "defaults" };

/// Whether a file or a folder has the name under which many tools look for their
/// keys, in whatever folder they run: `.env`, and `.env.local` and its like, but
/// `.env.example` and the others of `shared_env`.
pub fn isEnv(name: []const u8) bool {
    if (!std.ascii.startsWithIgnoreCase(name, ".env")) return false;
    const rest = name[".env".len..];
    if (rest.len == 0) return true;
    if (rest[0] != '.') return false;
    for (shared_env) |shared| if (std.ascii.eqlIgnoreCase(rest[1..], shared)) return false;
    return true;
}

/// `isEnv` as the lines of a `.gitignore`, in this order.
pub const env_lines: []const u8 = lines: {
    var lines: []const u8 = ".env\n.env.*\n";
    for (shared_env) |shared| lines = lines ++ "!.env." ++ shared ++ "\n";
    break :lines lines;
};
/// `isEnv` as git is asked for files. Those that exclude take their own away from
/// everything else it is asked for in the same command.
pub const env_pathspecs: []const []const u8 = specs: {
    var specs: []const []const u8 = &.{ ":(glob,icase)**/.env", ":(glob,icase)**/.env.*" };
    for (shared_env) |shared| specs = specs ++ [_][]const u8{":(exclude,glob,icase)**/.env." ++ shared};
    break :specs specs;
};

/// Every such file of the project at `root`, project-relative with `/`, by name,
/// all of it `arena`'s. None from a folder that a build leaves behind: a CLI's may
/// have whole copies of the project.
pub fn envFiles(arena: Allocator, io: std.Io, root: []const u8) error{OutOfMemory}![]const []const u8 {
    var found: std.ArrayList([]const u8) = .empty;
    var dir = Dir.cwd().openDir(io, root, .{ .iterate = true }) catch return &.{};
    defer dir.close(io);
    var walker = dir.walkSelectively(arena) catch return error.OutOfMemory;
    defer folder_walk.end(&walker, io);
    while (walker.next(io) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => null,
    }) |entry| {
        const depth = entry.depth() - 1;
        if (entry.kind == .directory) {
            if (carried_files.isSkipped(entry.basename, depth) or depth + 1 >= carried_files.max_depth) continue;
            walker.enter(io, entry) catch |err| if (err == error.OutOfMemory) return error.OutOfMemory;
        } else if (isEnv(entry.basename)) {
            const file = try arena.dupe(u8, entry.path);
            std.mem.replaceScalar(u8, file, '\\', '/');
            try found.append(arena, file);
        }
    }
    std.mem.sort([]const u8, found.items, {}, byName);
    return found.items;
}

fn byName(_: void, one: []const u8, other: []const u8) bool {
    return std.mem.lessThan(u8, one, other);
}

/// What a history that begins leaves out of this, for the one line in which the
/// person learns it: what a team shares in a CLI's folder stays out as well.
pub const KeptOut = struct {
    /// Which of `settings`.
    which: [settings.len]bool = @splat(false),
    /// How many of `envFiles`.
    env_files: usize = 0,

    pub fn any(self: KeptOut) bool {
        return self.env_files > 0 or std.mem.indexOfScalar(bool, &self.which, true) != null;
    }

    /// `Kept out: 2 .env files, .codex (they can hold keys)`; nothing for none.
    pub fn format(self: KeptOut, out: *std.Io.Writer) std.Io.Writer.Error!void {
        if (!self.any()) return;
        try out.writeAll("Kept out: ");
        var count = self.env_files;
        if (count == 1) try out.writeAll("a .env file") else if (count > 1) try out.print("{d} .env files", .{count});
        for (self.which, settings) |stays_out, path| {
            if (!stays_out) continue;
            if (count > 0) try out.writeAll(", ");
            try out.writeAll(path);
            count += 1;
        }
        try out.writeAll(if (count == 1) " (it can hold keys)" else " (they can hold keys)");
    }
};

/// Files that stay behind for their name, or their folder's, and may be the
/// game's all the same.
pub const LeftBehind = struct {
    /// The first of them by its name, project-relative, with `/`.
    file: []const u8,
    count: usize,
    /// The agent CLI's folder they are in; null for a `.env`.
    folder: ?struct { name: []const u8, cli: []const u8 } = null,

    /// One line, to stand behind the name of `file`.
    pub fn format(self: LeftBehind, out: *std.Io.Writer) std.Io.Writer.Error!void {
        if (self.count == 1) try out.writeAll("it stays") else try out.print("it and {d} more like it stay", .{self.count - 1});
        const folder = self.folder orelse return out.writeAll(" out of every build and, when new, out of every checkpoint: many tools keep their keys in a file of this name. What the game itself reads needs another name");
        try out.print(" out of every build and of a history that zigame begins: {s}/ is where {s} keeps its settings, and a server's key may be in them. What is the game's needs a folder with another name", .{ folder.name, folder.cli });
    }
};

/// The project's `.env` files as one, or null without any.
pub fn envLeftBehind(arena: Allocator, io: std.Io, root: []const u8) error{OutOfMemory}!?LeftBehind {
    const files = try envFiles(arena, io, root);
    return if (files.len == 0) null else .{ .file = files[0], .count = files.len };
}

/// The scripts, models, pictures and sounds that the project at `root` has in a
/// folder with a CLI's name, one for each folder, all of it `arena`'s. A name that
/// begins with a dot is no folder of a game.
pub fn leftBehind(arena: Allocator, io: std.Io, root: []const u8) error{OutOfMemory}![]const LeftBehind {
    var all: std.ArrayList(LeftBehind) = .empty;
    for (std.enums.values(Provider)) |provider| {
        const kept = keptBy(provider);
        for (kept.folders) |folder| {
            if (folder[0] == '.') continue;
            var found: LeftBehind = .{ .file = "", .count = 0, .folder = .{ .name = folder, .cli = kept.name } };
            try lookInto(arena, io, root, folder, &found);
            if (found.count > 0) try all.append(arena, found);
        }
    }
    return all.items;
}

fn lookInto(arena: Allocator, io: std.Io, root: []const u8, folder: []const u8, found: *LeftBehind) error{OutOfMemory}!void {
    var dir = Dir.cwd().openDir(io, try std.fs.path.join(arena, &.{ root, folder }), .{ .iterate = true }) catch return;
    defer dir.close(io);
    var walker = dir.walk(arena) catch return error.OutOfMemory;
    defer folder_walk.end(&walker, io);
    while (walker.next(io) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => null,
    }) |entry| {
        if (entry.kind != .file or !isGames(entry.basename)) continue;
        const file = try std.fmt.allocPrint(arena, "{s}/{s}", .{ folder, entry.path });
        std.mem.replaceScalar(u8, file, '\\', '/');
        if (found.count == 0 or std.mem.lessThan(u8, file, found.file)) found.file = file;
        found.count += 1;
    }
}

/// Whether a game is made of files like this one. A `.json` is not said to be:
/// the CLIs keep their settings in those.
fn isGames(name: []const u8) bool {
    if (std.ascii.endsWithIgnoreCase(name, ".lua") or asset_import.classify(name) != null) return true;
    return switch (asset_path.kindOf(name)) {
        .material, .unknown => false,
        else => true,
    };
}

/// `zigame check`'s line for each, which a build says as well. That a `.env` stays
/// behind is as it should be, and no warning.
pub fn checkProject(allocator: Allocator, project: *const Project, collector: anytype) error{OutOfMemory}!void {
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    for (try leftBehind(arena_state.allocator(), blocking_io.io(), project.root)) |found| {
        try collector.add(.warn, found.file, null, "{f}", .{found});
    }
    if (try envLeftBehind(arena_state.allocator(), blocking_io.io(), project.root)) |found| try collector.add(.info, found.file, null, "{f}", .{found});
}

test {
    _ = @import("private_files_tests.zig");
}
