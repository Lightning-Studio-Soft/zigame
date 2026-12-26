//! **What in a project's folder may hold somebody's keys**, in one table, for
//! whoever sorts a project's files: a build takes none of it
//! (`carried_files.zig`), a history that zigame begins leaves it out
//! (`ops/history_ops.zig`), and no checkpoint takes a new `.env`
//! (`history/left_out.zig`). It is what each agent CLI keeps there, and the `.env`
//! in which many tools look for their keys. An agent that is added to `Provider`
//! stops this compiling until it has its row.
//!
//! **The rule, for a person:** a name that begins or ends with `.env`, but for the
//! examples of one, and an agent CLI's folder that begins with a dot, in any
//! folder. `_agents/` and `_agent/` are a CLI's only at the top of a project:
//! further down they are the game's. A build leaves the keys of other tools behind
//! as well (`isKey`, `hasKey`).
//!
//! A game may have such a file or folder of its own. It stays behind too:
//! `zigame check`, a build and a publish say so in one line (`notable`), with one
//! more for a folder of scripts and pictures that is called like a CLI's
//! (`leftBehind`). `publish.include` in `project.json` takes one along.
const std = @import("std");
const asset_import = @import("../assets/import.zig");
const asset_path = @import("../assets/asset_path.zig");
const blocking_io = @import("../util/blocking_io.zig");
const carried_files = @import("carried_files.zig");
const folder_walk = @import("../util/folder_walk.zig");
const packed_files = @import("packed_files.zig");
const trust = @import("trust.zig");
const Project = @import("project.zig").Project;
const Provider = @import("../agent/api.zig").Provider;

const Allocator = std.mem.Allocator;
const Rule = carried_files.Rule;
const Dir = std.Io.Dir;

/// The MCP servers of a project, for more than one CLI: a server's key may stand there.
const servers_file = ".mcp.json";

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

/// The folders again and the settings in them, wherever a project has another in
/// it (`packages/x/.codex/`), for git: as lines of a `.gitignore`, and as it is
/// asked for files. Only of those that begin with a dot (`isAgents`).
pub const nested_lines: []const u8 = nested("**/", "\n");
pub const nested_pathspecs: []const []const u8 = specs: {
    var specs: []const []const u8 = &.{};
    var lines = std.mem.tokenizeScalar(u8, nested(":(glob)**/", "\n"), '\n');
    while (lines.next()) |spec| specs = specs ++ [_][]const u8{ spec, spec ++ "/**" };
    break :specs specs;
};

fn nested(comptime before: []const u8, comptime behind: []const u8) []const u8 {
    comptime {
        var all: []const u8 = "";
        for (settings) |path| {
            if (path[0] == '.') all = all ++ before ++ path ++ behind;
        }
        return all;
    }
}

/// Whether an entry `depth` folders down is what an agent CLI keeps for itself.
pub fn isAgents(name: []const u8, depth: usize) bool {
    if (std.ascii.eqlIgnoreCase(name, servers_file)) return true;
    for (folders) |folder| {
        if (if (folder[0] == '.') std.ascii.eqlIgnoreCase(name, folder) else depth == 0 and carried_files.sameName(name, folder)) return true;
    }
    return false;
}

/// How a file is called that says which keys there are, holds none, and is made to
/// be shared: `.env.example`, `.env-example`, `.env_example`, `.envrc.example` and
/// `example.env`, and so for each of these.
const shared_env = [_][]const u8{ "example", "sample", "template", "dist", "defaults" };

/// What a person or an editor puts behind the name of a file for a copy beside it.
const copy_endings = [_][]const u8{ ".local", ".bak", ".old", ".orig", ".swp", "~" };

/// `name` without what makes it a copy that lies beside another file:
/// `prod.env.bak`, `prod.env~`, `#prod.env#`.
fn original(name: []const u8) []const u8 {
    if (isAutosave(name)) return name[1 .. name.len - 1];
    for (copy_endings) |ending| if (std.ascii.endsWithIgnoreCase(name, ending)) return name[0 .. name.len - ending.len];
    return name;
}

/// Emacs calls a file so that is not saved yet.
fn isAutosave(name: []const u8) bool {
    return name.len > 2 and name[0] == '#' and name[name.len - 1] == '#';
}

/// Whether a file or a folder has a name under which tools look for their keys, in
/// whatever folder they run: one that begins or ends with `.env` (`.env.local`,
/// `.envrc`, `prod.env`), a copy of such a file included (`prod.env.bak`), but the
/// examples of `shared_env`.
pub fn isEnv(name: []const u8) bool {
    const begins = std.ascii.startsWithIgnoreCase(if (isAutosave(name)) name[1..] else name, ".env");
    if (!begins and !std.ascii.endsWithIgnoreCase(original(name), ".env")) return false;
    for (shared_env) |shared| {
        if (!std.ascii.endsWithIgnoreCase(name, shared)) {
            if (name.len == shared.len + ".env".len and std.ascii.startsWithIgnoreCase(name, shared)) return false;
            continue;
        }
        const before = name[0 .. name.len - shared.len];
        for ([_][]const u8{ ".env.", ".env-", ".env_", ".envrc." }) |start| if (std.ascii.eqlIgnoreCase(before, start)) return false;
    }
    return true;
}

/// `isEnv` as git's patterns: what it is, and what of that it is not.
const env_patterns: []const []const u8 = patterns: {
    var patterns: []const []const u8 = &.{ ".env*", "*.env", "#.env*#", "#*.env#" };
    for (copy_endings) |ending| patterns = patterns ++ [_][]const u8{"*.env" ++ ending};
    break :patterns patterns;
};
const shared_patterns: []const []const u8 = patterns: {
    var patterns: []const []const u8 = &.{};
    for (shared_env) |shared| patterns = patterns ++ [_][]const u8{ ".env[._-]" ++ shared, ".envrc." ++ shared, shared ++ ".env" };
    break :patterns patterns;
};

/// `isEnv` as the lines of a `.gitignore`, in this order.
pub const env_lines: []const u8 = lines: {
    var lines: []const u8 = "";
    // A line that begins with `#` says nothing to git.
    for (env_patterns) |pattern| lines = lines ++ (if (pattern[0] == '#') "\\" else "") ++ pattern ++ "\n";
    for (shared_patterns) |pattern| lines = lines ++ "!" ++ pattern ++ "\n";
    break :lines lines;
};
/// `isEnv` as git is asked for files. Those that exclude take their own away from
/// everything else it is asked for in the same command.
pub const env_pathspecs: []const []const u8 = specs: {
    var specs: []const []const u8 = &.{};
    for (env_patterns) |pattern| specs = specs ++ [_][]const u8{":(glob,icase)**/" ++ pattern};
    for (shared_patterns) |pattern| specs = specs ++ [_][]const u8{":(exclude,glob,icase)**/" ++ pattern};
    break :specs specs;
};

/// Under these names other tools keep a key or a password: npm, the programs that
/// sign in somewhere, git, ssh and AWS. Two are folders.
const key_names = [_][]const u8{ ".npmrc", ".netrc", "_netrc", ".git-credentials", ".ssh", ".aws" };
/// A certificate with its private key, Apple's key, Java's and Android's stores of
/// them, and PuTTY's.
const key_extensions = [_][]const u8{ ".pfx", ".p12", ".p8", ".jks", ".keystore", ".ppk" };
/// How ssh calls a key it makes, with more behind it for a second one
/// (`id_ed25519_sk`). `.pub` is the half that is made to be given away.
const ssh_keys = [_][]const u8{ "id_rsa", "id_dsa", "id_ecdsa", "id_ed25519" };

/// Whether a file or a folder has a name under which another tool keeps a key, a
/// copy that lies beside it included.
pub fn isKey(name: []const u8) bool {
    const plain = original(name);
    for (key_names) |known| if (std.ascii.eqlIgnoreCase(plain, known)) return true;
    const extension = std.fs.path.extension(plain);
    for (key_extensions) |known| if (std.ascii.eqlIgnoreCase(extension, known)) return true;
    // `id_rsa.png` is a picture.
    for (ssh_keys) |known| if (extension.len == 0 and std.ascii.startsWithIgnoreCase(plain, known)) return true;
    return false;
}

/// How far `hasKey` reads.
pub const key_look = 64 << 10;

/// Whether the file `name` of `dir` is a `.pem` or a `.key` with a private key in it.
/// As often it is a certificate, which everybody may have, or the game's own.
pub fn hasKey(io: std.Io, dir: Dir, name: []const u8) bool {
    const extension = std.fs.path.extension(original(name));
    if (!std.ascii.eqlIgnoreCase(extension, ".pem") and !std.ascii.eqlIgnoreCase(extension, ".key")) return false;
    const file = dir.openFile(io, name, .{}) catch return false;
    defer file.close(io);
    // `-----BEGIN RSA PRIVATE KEY-----`, and so for every kind of key.
    const mark = "PRIVATE KEY";
    var bytes: [8 << 10]u8 = undefined;
    var offset: u64 = 0;
    while (offset < key_look) : (offset += bytes.len - (mark.len - 1)) {
        const len = file.readPositionalAll(io, &bytes, offset) catch return false;
        if (std.mem.indexOf(u8, bytes[0..len], mark) != null) return true;
        if (len < bytes.len) return false;
    }
    return false;
}

/// Every `.env` of the project at `root`, project-relative with `/`, by name,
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

/// The scripts, models, pictures and sounds that stay behind for the name of
/// their folder, and may be the game's all the same.
pub const LeftBehind = struct {
    /// The first of them by its name, project-relative, with `/`.
    file: []const u8,
    count: usize,
    /// The agent CLI's folder they are in.
    folder: []const u8,
    cli: []const u8,

    /// One line, to stand behind the name of `file`.
    pub fn format(self: LeftBehind, out: *std.Io.Writer) std.Io.Writer.Error!void {
        if (self.count == 1) try out.writeAll("it stays") else try out.print("it and {d} more like it stay", .{self.count - 1});
        try out.print(" out of every build and of a history that zigame begins: {s}/ is where {s} keeps its settings, and a server's key may be in them. What is the game's needs a folder with another name", .{ self.folder, self.cli });
    }
};

/// One for each folder with a CLI's name that `rule` leaves behind, all of it
/// `arena`'s. A name that begins with a dot is no folder of a game.
pub fn leftBehind(arena: Allocator, io: std.Io, root: []const u8, rule: Rule) error{OutOfMemory}![]const LeftBehind {
    var all: std.ArrayList(LeftBehind) = .empty;
    for (std.enums.values(Provider)) |provider| {
        const kept = keptBy(provider);
        for (kept.folders) |folder| {
            if (folder[0] == '.' or rule.includes("", folder)) continue;
            var found: LeftBehind = .{ .file = "", .count = 0, .folder = folder, .cli = kept.name };
            try lookInto(arena, io, root, folder, &found);
            if (found.count > 0) try all.append(arena, found);
        }
    }
    return all.items;
}

/// **What a build leaves out that somebody could look for in it**: every `.env` and
/// other key, an agent CLI's folder further down, and older builds.
pub const LeftOut = struct {
    /// Project-relative, with `/`, a folder with one at its end. What may hold a key
    /// comes before the builds, and each of the two by its name.
    paths: []const []const u8,
    /// Whether there is a `.env` among them, any of what may hold a key, a build.
    env: bool = false,
    private: bool = false,
    build: bool = false,

    /// So many are named.
    const most_named = 12;

    /// One line, to stand behind the first of `paths`.
    pub fn format(self: LeftOut, out: *std.Io.Writer) std.Io.Writer.Error!void {
        const named = self.paths[0..@min(self.paths.len, most_named)];
        const more = self.paths.len - named.len;
        try out.writeAll("it");
        for (named[1..], 2..) |path, count| try out.print("{s}{s}", .{ if (count == self.paths.len) " and " else ", ", path });
        if (more > 0) try out.print(" and {d} more", .{more});
        try out.writeAll(if (self.paths.len == 1) " stays out of every build: " else " stay out of every build: ");
        if (self.private) try out.print("somebody's keys may be in {s}", .{if (self.paths.len == 1) "it" else "them"});
        if (self.private and self.build) try out.writeAll(", and ");
        if (self.build) try out.writeAll("an older build is no part of the game");
        if (self.env) try out.writeAll(". Nor does a checkpoint take in a new .env");
        // Never one of `paths` as the example: whoever copied it would send a key along.
        try out.writeAll(". What the game itself needs goes along once project.json names it: \"publish\": {\"include\": [\"<file>\"]}");
    }
};

/// A packed file that is not known to be a build and goes along as it is.
pub const PackedAlong = struct {
    /// Project-relative, with `/`.
    path: []const u8,
    what: union(enum) {
        /// This is in it, and a build would leave it out.
        holds: []const u8,
        /// Nobody can read all that is in it.
        sealed,
        /// The check had no time left for it (`packed_files.Patience`).
        unlooked,
    },

    fn before(_: void, one: PackedAlong, other: PackedAlong) bool {
        return std.mem.lessThan(u8, one.path, other.path);
    }

    /// One line, to stand behind `path`.
    pub fn format(self: PackedAlong, out: *std.Io.Writer) std.Io.Writer.Error!void {
        switch (self.what) {
            .holds => |inside| try out.print("it goes into every build with {s} in it: tools keep their keys under such a name, and whoever has the game can read it", .{inside}),
            .sealed => try out.writeAll("it goes into every build, and zigame can't read all that is in it: when it is an older build of the game, put it somewhere else"),
            .unlooked => try out.writeAll("this check had no time left to look into it. A build takes the time, and leaves it out when it is an older build of the game"),
        }
    }
};

/// What a build does with the project that somebody should know.
pub const Notable = struct {
    /// Null when there is nothing to say.
    left_out: ?LeftOut = null,
    /// By their paths.
    along: []const PackedAlong = &.{},
};

/// `Notable` of the project at `root`, all of it `arena`'s. What the CLIs have at the
/// top of a project is not in it: zigame itself puts some there, and nobody misses
/// that in a game.
pub fn notable(arena: Allocator, io: std.Io, root: []const u8, rule: Rule) error{OutOfMemory}!Notable {
    var private: std.ArrayList([]const u8) = .empty;
    var builds: std.ArrayList([]const u8) = .empty;
    var along: std.ArrayList(PackedAlong) = .empty;
    var env = false;
    var dir = Dir.cwd().openDir(io, root, .{ .iterate = true }) catch return .{};
    defer dir.close(io);
    var walker = dir.walkSelectively(arena) catch return error.OutOfMemory;
    defer folder_walk.end(&walker, io);
    while (walker.next(io) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => null,
    }) |entry| {
        const depth = entry.depth() - 1;
        const why = rule.leaves(io, entry.dir, std.fs.path.dirname(entry.path) orelse "", entry.basename, entry.kind, depth);
        const is_env = isEnv(entry.basename);
        if (why == .workshop or (depth == 0 and isAgents(entry.basename, depth) and why != null)) continue;
        if (why == null and entry.kind == .directory) {
            if (depth + 1 >= carried_files.max_depth) continue;
            walker.enter(io, entry) catch |err| if (err == error.OutOfMemory) return error.OutOfMemory;
            continue;
        }
        var buffer: [packed_files.max_path]u8 = undefined;
        const inside: packed_files.Inside = if (why == null and entry.kind == .file) packed_files.look(io, entry.dir, entry.basename, &buffer, rule.patience) else .nothing;
        // A build that `publish.include` names has a line of its own.
        if (why == null and (inside == .nothing or inside == .build)) continue;
        const path = try std.mem.concat(arena, u8, &.{ entry.path, if (entry.kind == .directory) "/" else "" });
        std.mem.replaceScalar(u8, path, '\\', '/');
        if (why) |reason| {
            if (is_env) env = true;
            try (if (reason == .private) &private else &builds).append(arena, path);
        } else try along.append(arena, .{ .path = path, .what = switch (inside) {
            .private => |held| .{ .holds = try arena.dupe(u8, held) },
            .unlooked => .unlooked,
            else => .sealed,
        } });
    }
    std.mem.sort([]const u8, private.items, {}, byName);
    std.mem.sort([]const u8, builds.items, {}, byName);
    std.mem.sort(PackedAlong, along.items, {}, PackedAlong.before);
    var found: Notable = .{ .along = along.items };
    if (private.items.len + builds.items.len > 0) found.left_out = .{
        .paths = try std.mem.concat(arena, []const u8, &.{ private.items, builds.items }),
        .env = env,
        .private = private.items.len > 0,
        .build = builds.items.len > 0,
    };
    return found;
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

/// `zigame check`'s lines, which a build says as well. That a `.env` stays behind is
/// as it should be, and no warning.
pub fn checkProject(allocator: Allocator, project: *const Project, collector: anytype) error{OutOfMemory}!void {
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var rule: Rule = .of(project);
    rule.patience = collector.archivePatience();
    for (try leftBehind(arena, blocking_io.io(), project.root, rule)) |found| {
        try collector.add(.warn, found.file, null, "{f}", .{found});
    }
    const found = try notable(arena, blocking_io.io(), project.root, rule);
    if (found.left_out) |out| try collector.add(.info, out.paths[0], null, "{f}", .{out});
    for (found.along) |file| try collector.add(.info, file.path, null, "{f}", .{file});
    for (rule.include) |path| {
        const named = "project.json names it under \"publish\": {{\"include\": […]}}";
        if (!project.exists(path)) {
            try collector.add(.warn, path, null, "there is no such file or folder, and " ++ named, .{});
        } else if (rule.stopsAt(blocking_io.io(), project.root, path)) |part| {
            try collector.add(.warn, path, null, "it stays out of every build, although " ++ named ++ ": {s} goes into none", .{part});
        } else try collector.add(.info, path, null, "it goes into every build, for " ++ named ++ ": whoever has the game can read it", .{});
    }
}

test {
    _ = @import("private_files_tests.zig");
}
