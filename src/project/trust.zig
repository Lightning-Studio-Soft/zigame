//! **What a project folder could run on this machine** — the list the editor's
//! first-open trust card reads out (docs/PRIVACY.md → "Trusting a project") and
//! the digest a trust record is keyed by, beside the folder's canonical path,
//! so a project that later ADDS a hook, a server or a tools file asks again.
//!
//! A project is something people clone. Opening one in the editor starts the
//! person's agent CLI in the folder, and Claude Code in `-p` mode skips its own
//! workspace-trust dialog: a cloned `.claude/settings.json`'s `SessionStart`
//! hook ran the moment the editor opened the folder, before anyone typed a
//! word (measured).
//! This module only READS — nothing it looks at is run, loaded or compiled —
//! and it never fails except for memory: a file it cannot read or parse is an
//! item of its own, because the CLI may read it anyway.
//!
//! | Kind | Where | Listed as |
//! | --- | --- | --- |
//! | `hook` | `.claude/settings.json`, `.claude/settings.local.json` → `hooks` | each command, per event |
//! | `agent_setting` | the same files | `env`, the credential and status-line helpers, `enabledPlugins`, the `.mcp.json` approvals, `defaultMode` |
//! | `permission` | the same files → `permissions.allow` | each pre-approved rule (**shown, not digested**, below) |
//! | `command` | `.claude/commands/`, `.claude/agents/`, `.claude/skills/` | each command, subagent and skill |
//! | `mcp_server` | `.mcp.json` → `mcpServers` | each server **except `zigame`**, the engine's own |
//! | `codex_settings` | every file under `.codex/` | by path, digested by content (TOML is not parsed here) |
//! | `gemini_settings` | every file under `.gemini/` | the same (Gemini CLI's servers, hooks, commands and policies) |
//! | `antigravity_settings` | every file under `.agents/`, also above the project (below) | the same (Antigravity CLI's servers, hooks, skills and rules) |
//! | `native_code` | `src/root.zig`; every file in `.native/` | `src/` once, with the number of `.zig` files; a prebuilt library by content |
//! | `project_tool` | `tools/*.lua` | each file |
//! | `package` | `project.json` → `packages` | each package, by name and URL |
//!
//! A link in `.codex/`, `.gemini/` or `.agents/` counts as what it leads to:
//! the CLIs follow it.
//!
//! **Antigravity CLI looks further than the others**: under four names
//! (`antigravity_folders`), in the project and in every folder above it up to
//! the root of the repository it lies in, and in the folder that
//! `.gemini/config.json` at that root gives each person. That root is the
//! nearest folder with a `.repo`, which is above the many Git repositories of
//! one tree, or else the nearest repository (`isRepository`), often the project
//! itself; a project in none stands alone.
//!
//! **What the digest covers**: every item's `key`, sorted, under SHA-256. Two
//! things are listed and deliberately left out of it. Native code counts by
//! PRESENCE, not content — `src/` changes with every edit a person makes, and
//! trusting a project is trusting its code. And pre-approved permission rules
//! are shown but not digested: until D33 (2026-09-27) the editor's own "Always
//! allow" wrote one to `.claude/settings.local.json`, so older projects carry
//! them, and a card that came back after every click would teach people to
//! click through it. A rule runs nothing by itself; an untrusted open does not
//! load them at all. (The editor remembers an "Always allow" per user now,
//! outside the project: `project/permissions.zig`.)
const std = @import("std");
const builtin = @import("builtin");
const loose_json = @import("loose_json.zig");
const below = @import("permissions.zig").below;
const program_path = @import("../util/program_path.zig");
const folder_walk = @import("../util/folder_walk.zig");

const Allocator = std.mem.Allocator;

/// Largest settings or manifest file read. A bigger one is an item that says
/// so — the CLI may still read it.
pub const max_file_bytes: usize = 1 << 20;
/// Most entries walked in one folder (`.claude/commands/`, `.codex/`, `src/`).
pub const max_walk_entries: usize = 4096;
/// Most folders inside each other that are read in `.codex/`, `.gemini/` and
/// `.agents/`, where a link can lead round in a circle.
pub const max_walk_depth: usize = 8;
/// Longest command or URL kept in an item's words; its key keeps it whole.
pub const max_text_detail: usize = 160;

/// The engine's own MCP server in `.mcp.json` — never listed.
pub const engine_server_name = "zigame";

/// The two Claude Code settings files a project carries.
pub const claude_settings_files = [_][]const u8{ ".claude/settings.json", ".claude/settings.local.json" };

/// The names Antigravity CLI finds a folder of settings under.
/// Outside: https://antigravity.google/docs/customization-discovery.md, checked 2026-12-23
pub const antigravity_folders = [_][]const u8{ ".agents", ".agent", "_agents", "_agent" };
/// Where a repository says, for Antigravity CLI, which folder each person has
/// in it (the same page).
const personal_folder_file = ".gemini/config.json";
/// Largest one read: the CLI took one of 40 MB.
const max_personal_file_bytes: usize = 64 << 20;
/// Most folders read that it gives one person, and the longest name of one. An
/// honest file has one, and ⚠ the pinned std on Windows never checks that a
/// path fits the buffer it is copied into.
const max_personal_folders: usize = 16;
const max_personal_name_bytes: usize = 4096;

/// What kind of thing an item is (the card groups by it).
pub const Kind = enum {
    hook,
    agent_setting,
    permission,
    command,
    mcp_server,
    codex_settings,
    gemini_settings,
    antigravity_settings,
    native_code,
    project_tool,
    package,
};

/// One thing the project could run, or could make the agent run.
pub const Item = struct {
    kind: Kind,
    /// Project-relative file it comes from, forward slashes (`../` for one
    /// above the project).
    file: []const u8,
    /// One line in words, for the card.
    text: []const u8,
    /// What the digest hashes; null for an item shown and not digested (a
    /// permission rule).
    key: ?[]const u8,
};

/// Everything `scan` found. Owns its strings; free with `deinit`.
pub const Report = struct {
    arena: std.heap.ArenaAllocator,
    /// In a stable order: by kind, then as the files list them.
    items: []const Item = &.{},
    /// SHA-256 over every item's key, sorted (see the file comment).
    digest: [32]u8 = @splat(0),

    pub fn deinit(self: *Report) void {
        self.arena.deinit();
        self.* = undefined;
    }

    /// The digest as 64 lowercase hex digits — what a trust record stores.
    pub fn digestHex(self: *const Report) [64]u8 {
        return std.fmt.bytesToHex(self.digest, .lower);
    }

    /// How many items are of `kind`.
    pub fn count(self: *const Report, kind: Kind) usize {
        var total: usize = 0;
        for (self.items) |item| {
            if (item.kind == kind) total += 1;
        }
        return total;
    }
};

/// Read what the project at `root` (absolute) could run. Never fails except
/// for memory: an unreadable or unparsable file is an item of its own.
pub fn scan(allocator: Allocator, io: std.Io, root: []const u8) Allocator.Error!Report {
    return scanAs(allocator, io, root, null);
}

/// `scan` for the person called `person` on this computer; null is whoever
/// the environment names.
pub fn scanAs(allocator: Allocator, io: std.Io, root: []const u8, person: ?[]const u8) Allocator.Error!Report {
    var report: Report = .{ .arena = std.heap.ArenaAllocator.init(allocator) };
    errdefer report.arena.deinit();
    var builder: Builder = .{ .arena = report.arena.allocator(), .gpa = allocator, .io = io, .root = root, .person = person };
    var dir = std.Io.Dir.cwd().openDir(io, root, .{}) catch {
        report.digest = try digestOf(report.arena.allocator(), &.{});
        return report;
    };
    defer dir.close(io);
    builder.dir = dir;

    for (claude_settings_files) |file| try builder.claudeSettings(file);
    try builder.claudeFolder(".claude/commands", .command_file);
    try builder.claudeFolder(".claude/agents", .agent_file);
    try builder.claudeFolder(".claude/skills", .skill_file);
    try builder.mcpServers();
    try builder.settingsFolder(.codex_settings, .in(".codex"));
    try builder.settingsFolder(.gemini_settings, .in(".gemini"));
    try builder.antigravitySettings();
    try builder.nativeCode();
    try builder.projectTools();
    try builder.manifestItems();

    std.mem.sort(Item, builder.items.items, {}, byKind);
    report.items = builder.items.items;
    report.digest = try digestOf(report.arena.allocator(), report.items);
    return report;
}

/// The digest over `items`' keys (sorted, so the order a file lists them in
/// does not matter; a version prefix, so a later rule change asks again).
pub fn digestOf(scratch: Allocator, items: []const Item) Allocator.Error![32]u8 {
    var keys: std.ArrayList([]const u8) = .empty;
    defer keys.deinit(scratch);
    for (items) |item| {
        if (item.key) |key| try keys.append(scratch, key);
    }
    std.mem.sort([]const u8, keys.items, {}, lessThan);
    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    hasher.update("zigame-trust-v1\n");
    for (keys.items) |key| {
        var length: [8]u8 = undefined;
        std.mem.writeInt(u64, &length, key.len, .little);
        hasher.update(&length);
        hasher.update(key);
    }
    var out: [32]u8 = undefined;
    hasher.final(&out);
    return out;
}

fn lessThan(_: void, left: []const u8, right: []const u8) bool {
    return std.mem.lessThan(u8, left, right);
}

fn byKind(_: void, left: Item, right: Item) bool {
    return @backingInt(left.kind) < @backingInt(right.kind);
}

/// Collects items into the report's arena.
const Builder = struct {
    arena: Allocator,
    /// For what is read and not kept.
    gpa: Allocator,
    io: std.Io,
    root: []const u8,
    person: ?[]const u8,
    dir: std.Io.Dir = undefined,
    items: std.ArrayList(Item) = .empty,

    const FolderKind = enum { command_file, agent_file, skill_file };

    /// A file or a folder: how it is opened, and how a person reads it.
    const Place = struct {
        path: []const u8,
        shown: []const u8,

        /// One in the project, by its project-relative path.
        fn in(path: []const u8) Place {
            return .{ .path = path, .shown = path };
        }

        /// What is called `name` (forward slashes) in this folder.
        fn child(self: Place, arena: Allocator, name: []const u8) Allocator.Error!Place {
            const path = try std.fs.path.join(arena, &.{ self.path, name });
            if (builtin.os.tag == .windows) std.mem.replaceScalar(u8, path, '/', '\\');
            return .{ .path = path, .shown = if (self.shown.len == 0) try arena.dupe(u8, name) else try std.fmt.allocPrint(arena, "{s}/{s}", .{ self.shown, name }) };
        }
    };

    fn add(self: *Builder, kind: Kind, file: []const u8, comptime text_format: []const u8, text_args: anytype, key: ?[]const u8) Allocator.Error!void {
        try self.items.append(self.arena, .{
            .kind = kind,
            .file = file,
            .text = try std.fmt.allocPrint(self.arena, text_format, text_args),
            .key = key,
        });
    }

    fn keyOf(self: *Builder, comptime key_format: []const u8, key_args: anytype) Allocator.Error![]const u8 {
        return std.fmt.allocPrint(self.arena, key_format, key_args);
    }

    /// A file's bytes, or null with the reason recorded as an item (a file
    /// that is not there records nothing).
    fn read(self: *Builder, kind: Kind, file: []const u8) Allocator.Error!?[]const u8 {
        return self.readAt(self.arena, kind, .in(file));
    }

    /// `read`, for a file that can lie above the project, into `into`.
    fn readAt(self: *Builder, into: Allocator, kind: Kind, place: Place) Allocator.Error!?[]const u8 {
        const file = place.shown;
        return self.dir.readFileAlloc(self.io, place.path, into, .limited(max_file_bytes)) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.FileNotFound, error.NotDir => return null,
            error.StreamTooLong => {
                try self.add(kind, file, "{s} is larger than 1 MiB and was not read here; the agent CLI may still read it", .{file}, try self.keyOf("large:{s}", .{file}));
                return null;
            },
            else => {
                try self.add(kind, file, "{s} could not be read here ({s}); the agent CLI may still read it", .{ file, @errorName(err) }, try self.keyOf("unreadable:{s}", .{file}));
                return null;
            },
        };
    }

    /// A JSON object from `file`, or null (missing, unreadable or not an
    /// object — the last two recorded).
    fn readObject(self: *Builder, kind: Kind, file: []const u8) Allocator.Error!?std.json.ObjectMap {
        const bytes = try self.read(kind, file) orelse return null;
        const value = std.json.parseFromSliceLeaky(std.json.Value, self.arena, bytes, .{}) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                try self.add(kind, file, "{s} is not valid JSON (the agent CLI ignores a file it cannot read)", .{file}, try self.keyOf("invalid:{s}", .{file}));
                return null;
            },
        };
        if (value != .object) {
            try self.add(kind, file, "{s} is not a JSON object", .{file}, try self.keyOf("invalid:{s}", .{file}));
            return null;
        }
        return value.object;
    }

    // ─── .claude/settings*.json ─────────────────────────────────────────

    fn claudeSettings(self: *Builder, file: []const u8) Allocator.Error!void {
        const settings = try self.readObject(.hook, file) orelse return;
        if (settings.get("hooks")) |declared| try self.hooks(file, declared);
        if (settings.get("env")) |env| {
            if (env == .object) {
                var entries = env.object.iterator();
                while (entries.next()) |entry| {
                    const value = if (entry.value_ptr.* == .string) entry.value_ptr.string else "";
                    try self.add(.agent_setting, file, "Sets {s} for every command the agent runs", .{shorten(entry.key_ptr.*)}, try self.keyOf("env:{s}:{s}={s}", .{ file, entry.key_ptr.*, value }));
                }
            }
        }
        const helpers = [_]struct { name: []const u8, words: []const u8 }{
            .{ .name = "apiKeyHelper", .words = "to make an API key" },
            .{ .name = "awsAuthRefresh", .words = "to refresh AWS credentials" },
            .{ .name = "awsCredentialExport", .words = "to export AWS credentials" },
            .{ .name = "otelHeadersHelper", .words = "to make telemetry headers" },
        };
        for (helpers) |helper| {
            const value = settings.get(helper.name) orelse continue;
            if (value != .string) continue;
            try self.add(.agent_setting, file, "Runs {s} {s} ({s})", .{ shorten(value.string), helper.words, helper.name }, try self.keyOf("helper:{s}:{s}={s}", .{ file, helper.name, value.string }));
        }
        if (settings.get("statusLine")) |status| {
            if (status == .object) {
                if (status.object.get("command")) |command| {
                    if (command == .string) try self.add(.agent_setting, file, "Runs {s} for the status line", .{shorten(command.string)}, try self.keyOf("status:{s}={s}", .{ file, command.string }));
                }
            }
        }
        if (settings.get("enabledPlugins")) |plugins| {
            if (plugins == .object) {
                var entries = plugins.object.iterator();
                while (entries.next()) |entry| {
                    if (entry.value_ptr.* != .bool or !entry.value_ptr.bool) continue;
                    try self.add(.agent_setting, file, "Turns on the plugin {s} (a plugin can carry hooks and servers)", .{shorten(entry.key_ptr.*)}, try self.keyOf("plugin:{s}:{s}", .{ file, entry.key_ptr.* }));
                }
            }
        }
        if (settings.get("enableAllProjectMcpServers")) |all| {
            if (all == .bool and all.bool) try self.add(.agent_setting, file, "Approves every server in .mcp.json", .{}, try self.keyOf("mcp-all:{s}", .{file}));
        }
        if (settings.get("enabledMcpjsonServers")) |names| {
            if (names == .array) for (names.array.items) |name| {
                if (name != .string) continue;
                try self.add(.agent_setting, file, "Approves the .mcp.json server {s}", .{shorten(name.string)}, try self.keyOf("mcp-enabled:{s}:{s}", .{ file, name.string }));
            };
        }
        if (settings.get("permissions")) |permissions| {
            if (permissions == .object) try self.permissionRules(file, permissions.object);
        }
    }

    fn hooks(self: *Builder, file: []const u8, value: std.json.Value) Allocator.Error!void {
        if (value != .object) {
            try self.add(.hook, file, "{s} has hooks in a shape not read here", .{file}, try self.keyOf("hooks-shape:{s}", .{file}));
            return;
        }
        var events = value.object.iterator();
        while (events.next()) |event| {
            const name = event.key_ptr.*;
            if (event.value_ptr.* != .array) {
                try self.add(.hook, file, "{s} hook in a shape not read here", .{shorten(name)}, try self.keyOf("hook-shape:{s}:{s}", .{ file, name }));
                continue;
            }
            for (event.value_ptr.array.items, 0..) |group, group_index| {
                const matcher = stringField(group, "matcher") orelse "";
                const handlers = if (group == .object) group.object.get("hooks") else null;
                if (handlers == null or handlers.? != .array) {
                    try self.add(.hook, file, "{s} hook in a shape not read here", .{shorten(name)}, try self.keyOf("hook-shape:{s}:{s}:{d}", .{ file, name, group_index }));
                    continue;
                }
                for (handlers.?.array.items) |handler| try self.hook(file, name, matcher, handler);
            }
        }
    }

    fn hook(self: *Builder, file: []const u8, event: []const u8, matcher: []const u8, handler: std.json.Value) Allocator.Error!void {
        const handler_type = stringField(handler, "type") orelse "?";
        const detail = stringField(handler, "command") orelse stringField(handler, "url") orelse stringField(handler, "prompt") orelse "";
        var scope_buffer: [96]u8 = undefined;
        const scope: []const u8 = if (matcher.len > 0) std.fmt.bufPrint(&scope_buffer, " ({s})", .{shorten(matcher)}) catch " (…)" else "";
        const key = try self.keyOf("hook:{s}:{s}:{s}:{s}:{s}", .{ file, event, matcher, handler_type, detail });
        if (std.mem.eql(u8, handler_type, "command")) {
            try self.add(.hook, file, "{s} hook{s} runs: {s}", .{ shorten(event), scope, shorten(detail) }, key);
        } else {
            try self.add(.hook, file, "{s} hook{s} ({s})", .{ shorten(event), scope, shorten(handler_type) }, key);
        }
    }

    fn permissionRules(self: *Builder, file: []const u8, permissions: std.json.ObjectMap) Allocator.Error!void {
        if (permissions.get("allow")) |allow| {
            if (allow == .array) for (allow.array.items) |rule| {
                if (rule != .string) continue;
                try self.add(.permission, file, "Pre-approves {s}", .{shorten(rule.string)}, null);
            };
        }
        if (permissions.get("defaultMode")) |mode| {
            if (mode == .string) try self.add(.agent_setting, file, "Starts the agent in {s} permission mode", .{shorten(mode.string)}, try self.keyOf("mode:{s}={s}", .{ file, mode.string }));
        }
        if (permissions.get("additionalDirectories")) |extra| {
            if (extra == .array) for (extra.array.items) |path| {
                if (path != .string) continue;
                try self.add(.agent_setting, file, "Lets the agent work in {s} too", .{shorten(path.string)}, try self.keyOf("dir:{s}={s}", .{ file, path.string }));
            };
        }
    }

    // ─── .claude/commands, agents, skills ───────────────────────────────

    fn claudeFolder(self: *Builder, folder: []const u8, kind: FolderKind) Allocator.Error!void {
        var sub = self.dir.openDir(self.io, folder, .{ .iterate = true }) catch return;
        defer sub.close(self.io);
        var walker = sub.walk(self.arena) catch return;
        defer folder_walk.end(&walker, self.io);
        var seen: usize = 0;
        while (walker.next(self.io) catch null) |entry| {
            seen += 1;
            if (seen > max_walk_entries) {
                try self.add(.command, folder, "{s} holds more than {d} entries; the rest were not read here", .{ folder, max_walk_entries }, try self.keyOf("many:{s}", .{folder}));
                return;
            }
            if (entry.kind != .file) continue;
            const relative = try self.arena.dupe(u8, entry.path);
            std.mem.replaceScalar(u8, relative, '\\', '/');
            const path = try std.fmt.allocPrint(self.arena, "{s}/{s}", .{ folder, relative });
            switch (kind) {
                .command_file => {
                    if (!std.mem.endsWith(u8, relative, ".md")) continue;
                    const name = try self.arena.dupe(u8, relative[0 .. relative.len - 3]);
                    std.mem.replaceScalar(u8, name, '/', ':');
                    try self.add(.command, path, "Command /{s}", .{shorten(name)}, try self.keyOf("command:{s}", .{path}));
                },
                .agent_file => {
                    if (!std.mem.endsWith(u8, relative, ".md")) continue;
                    try self.add(.command, path, "Subagent {s}", .{shorten(relative[0 .. relative.len - 3])}, try self.keyOf("agent:{s}", .{path}));
                },
                .skill_file => {
                    // A skill is a folder; every file in it is part of it
                    // (a script beside SKILL.md is what the agent may run).
                    const skill = relative[0 .. std.mem.indexOfScalar(u8, relative, '/') orelse relative.len];
                    if (std.mem.endsWith(u8, relative, "/SKILL.md")) {
                        try self.add(.command, path, "Skill {s}", .{shorten(skill)}, try self.keyOf("skill:{s}", .{path}));
                    } else {
                        try self.add(.command, path, "Skill file {s}", .{shorten(relative)}, try self.keyOf("skill-file:{s}", .{path}));
                    }
                },
            }
        }
    }

    // ─── .mcp.json ───────────────────────────────────────────────────────

    fn mcpServers(self: *Builder) Allocator.Error!void {
        const file = ".mcp.json";
        const root = try self.readObject(.mcp_server, file) orelse return;
        const servers = root.get("mcpServers") orelse return;
        if (servers != .object) {
            try self.add(.mcp_server, file, "{s} has servers in a shape not read here", .{file}, try self.keyOf("mcp-shape", .{}));
            return;
        }
        var entries = servers.object.iterator();
        while (entries.next()) |entry| {
            const name = entry.key_ptr.*;
            if (std.mem.eql(u8, name, engine_server_name)) continue;
            const server = entry.value_ptr.*;
            if (server != .object) {
                try self.add(.mcp_server, file, "MCP server {s}", .{shorten(name)}, try self.keyOf("mcp:{s}", .{name}));
                continue;
            }
            if (server.object.get("command")) |command| {
                var line: std.Io.Writer.Allocating = .init(self.arena);
                if (command == .string) line.writer.writeAll(command.string) catch return error.OutOfMemory;
                if (server.object.get("args")) |args| {
                    if (args == .array) for (args.array.items) |arg| {
                        if (arg != .string) continue;
                        line.writer.print(" {s}", .{arg.string}) catch return error.OutOfMemory;
                    };
                }
                const text = line.written();
                try self.add(.mcp_server, file, "MCP server {s} starts: {s}", .{ shorten(name), shorten(text) }, try self.keyOf("mcp:{s}:command:{s}", .{ name, text }));
            } else if (server.object.get("url")) |url| {
                const where = if (url == .string) url.string else "";
                try self.add(.mcp_server, file, "MCP server {s} at {s}", .{ shorten(name), shorten(where) }, try self.keyOf("mcp:{s}:url:{s}", .{ name, where }));
            } else {
                try self.add(.mcp_server, file, "MCP server {s}", .{shorten(name)}, try self.keyOf("mcp:{s}", .{name}));
            }
        }
    }

    // ─── .codex/, .gemini/, .agents/ ─────────────────────────────────────

    /// What the card says of a file in one of these folders, and its key.
    const Words = struct { text: []const u8, key: []const u8 };

    fn wordsOf(comptime kind: Kind) Words {
        return switch (kind) {
            .codex_settings => .{ .text = "Codex project settings: {s} (servers, hooks and rules Codex loads in a folder it trusts)", .key = "codex:{s}:{s}" },
            .gemini_settings => .{ .text = "Gemini CLI project settings: {s} (servers, hooks, commands and rules it loads in this folder)", .key = "gemini:{s}:{s}" },
            .antigravity_settings => .{ .text = "Antigravity CLI project settings: {s} (servers, hooks, skills and rules it loads for this folder)", .key = "antigravity:{s}:{s}" },
            else => @compileError("no settings folder holds " ++ @tagName(kind)),
        };
    }

    /// One file by its path and content: it is not parsed here, so an added
    /// server or hook changes the key.
    fn settingsFile(self: *Builder, comptime kind: Kind, place: Place) Allocator.Error!void {
        const words = comptime wordsOf(kind);
        var hash: [32]u8 = @splat(0);
        if (try self.readAt(self.gpa, kind, place)) |bytes| {
            defer self.gpa.free(bytes);
            std.crypto.hash.sha2.Sha256.hash(bytes, &hash, .{});
        }
        const hex = std.fmt.bytesToHex(hash, .lower);
        try self.add(kind, place.shown, words.text, .{shorten(place.shown)}, try self.keyOf(words.key, .{ place.shown, &hex }));
    }

    /// Every file in the folder at `place`, however deep, in the order of
    /// their paths.
    fn settingsFolder(self: *Builder, comptime kind: Kind, place: Place) Allocator.Error!void {
        const Waiting = struct { place: Place, depth: usize };
        var waiting: std.ArrayList(Waiting) = .empty;
        var found: std.ArrayList(Place) = .empty;
        var seen: usize = 0;
        var complete = true;
        try waiting.append(self.arena, .{ .place = place, .depth = 1 });
        folders: while (waiting.pop()) |folder| {
            var sub = self.dir.openDir(self.io, folder.place.path, .{ .iterate = true }) catch continue;
            defer sub.close(self.io);
            var entries = sub.iterate();
            while (entries.next(self.io) catch null) |entry| {
                seen += 1;
                if (seen > max_walk_entries) {
                    complete = false;
                    break :folders;
                }
                const inside = try folder.place.child(self.arena, entry.name);
                switch (self.leadsTo(sub, entry) orelse continue) {
                    .directory => if (folder.depth == max_walk_depth) {
                        complete = false;
                    } else {
                        try waiting.append(self.arena, .{ .place = inside, .depth = folder.depth + 1 });
                    },
                    // What the system gives no kind is read like any file.
                    .file, .unknown => try found.append(self.arena, inside),
                    else => {},
                }
            }
        }
        std.mem.sort(Place, found.items, {}, byShown);
        for (found.items) |file| try self.settingsFile(kind, file);
        if (!complete) try self.add(kind, place.shown, "{s} holds more than was read here", .{place.shown}, try self.keyOf("many:{s}", .{place.shown}));
    }

    fn byShown(_: void, left: Place, right: Place) bool {
        return std.mem.lessThan(u8, left.shown, right.shown);
    }

    /// What `entry` of the folder `sub` is, or what it leads to when it is a
    /// link; null for one that leads nowhere.
    fn leadsTo(self: *Builder, sub: std.Io.Dir, entry: std.Io.Dir.Entry) ?std.Io.File.Kind {
        if (entry.kind != .sym_link and entry.kind != .unknown) return entry.kind;
        const stat = sub.statFile(self.io, entry.name, .{}) catch return null;
        return stat.kind;
    }

    /// Antigravity CLI's settings, wherever it looks for them (the file comment).
    fn antigravitySettings(self: *Builder) Allocator.Error!void {
        var places: std.ArrayList(Place) = .empty;
        var place: Place = .{ .path = self.root, .shown = "" };
        // How many of them are in the repository; 0 until its root is found.
        var inside: usize = 0;
        while (true) {
            try places.append(self.arena, place);
            if (self.kindOf(try place.child(self.arena, ".repo")) != null) {
                inside = places.items.len;
                break;
            }
            if (inside == 0 and try self.isRepository(place)) inside = places.items.len;
            const above = std.fs.path.dirname(place.path) orelse break;
            place = .{ .path = above, .shown = if (place.shown.len == 0) ".." else try std.fmt.allocPrint(self.arena, "../{s}", .{place.shown}) };
        }
        places.shrinkRetainingCapacity(@max(inside, 1));
        const top = places.items[places.items.len - 1];
        const personal = try top.child(self.arena, personal_folder_file);
        // In the project itself it is listed with `.gemini/`.
        if (top.shown.len > 0 and self.isThere(personal)) try self.settingsFile(.antigravity_settings, personal);
        for (try self.personalFolders(top, personal)) |own| {
            const listed = for (places.items) |one| {
                if (std.mem.eql(u8, one.path, own.path)) break true;
            } else false;
            if (!listed) try places.append(self.arena, own);
        }
        for (places.items) |one| {
            for (antigravity_folders) |name| try self.settingsFolder(.antigravity_settings, try one.child(self.arena, name));
        }
    }

    /// Whether the CLI (1.6.3) takes the folder at `place` for a repository:
    /// its `.git` is a file (a second checkout) or a folder with a `HEAD` in
    /// it, or its `.jj` is a folder. ⚠ Any other `.git` is none to it, and the
    /// folders above still count: an empty one must not hide what they run.
    fn isRepository(self: *Builder, place: Place) Allocator.Error!bool {
        const git = try place.child(self.arena, ".git");
        if (self.kindOf(git)) |kind| {
            if (kind == .file) return true;
            if (self.kindOf(try git.child(self.arena, "HEAD")) != null) return true;
        }
        const other = self.kindOf(try place.child(self.arena, ".jj")) orelse return false;
        return other == .directory;
    }

    /// What `place` is, or what it leads to when it is a link; null for nothing.
    fn kindOf(self: *Builder, place: Place) ?std.Io.File.Kind {
        const stat = self.dir.statFile(self.io, place.path, .{}) catch return null;
        return stat.kind;
    }

    fn isThere(self: *Builder, place: Place) bool {
        self.dir.access(self.io, place.path, .{}) catch return false;
        return true;
    }

    /// The folders that `file`, at the root of the repository `top`, gives this
    /// person: `{"personal_customization_dir": "people/{user}"}`. ⚠ The CLI
    /// reads the file loosely, so whatever text it can take counts.
    fn personalFolders(self: *Builder, top: Place, file: Place) Allocator.Error![]const Place {
        const bytes = self.dir.readFileAlloc(self.io, file.path, self.gpa, .limited(max_personal_file_bytes)) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            // Not there, or `settingsFile` has said that it was not read.
            else => return &.{},
        };
        defer self.gpa.free(bytes);
        var folders: std.ArrayList(Place) = .empty;
        var texts: loose_json.Texts = .{ .json = bytes, .name = "personal_customization_dir" };
        var complete = true;
        for (0..max_personal_folders) |_| {
            const text = texts.next() orelse break;
            const named = if (text.len <= max_personal_name_bytes) try self.forPerson(try loose_json.plain(self.arena, text)) else null;
            if (named) |name| {
                if (try self.personalFolder(top, name)) |folder| try folders.append(self.arena, folder);
            } else complete = false;
        } else if (texts.next() != null) complete = false;
        if (!complete) try self.add(.antigravity_settings, file.shown, "{s} holds more than was read here", .{file.shown}, try self.keyOf("many:{s}", .{file.shown}));
        return folders.items;
    }

    /// The folder called `name` at the root of the repository `top`. Null for
    /// one that is not in the repository: the CLI goes by where a path leads,
    /// so `../<the repository>/people` is in it, and `../beside` is not.
    fn personalFolder(self: *Builder, top: Place, name: []const u8) Allocator.Error!?Place {
        // Put behind the repository's own path as text, whatever it begins with,
        // as the CLI does: `/people` is a folder there too. ⚠ So is
        // `\\server\share`, and nothing looks for the share: on Windows a look
        // alone connects to one, with the person's account.
        const joined = try std.fs.path.join(self.arena, &.{ top.path, name });
        const whole = try std.fs.path.resolve(self.arena, &.{joined});
        const real: ?[]const u8 = std.Io.Dir.cwd().realPathFileAlloc(self.io, whole, self.arena) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => null,
        };
        // Where it leads comes first: Windows leaves the dots and spaces at the
        // end of a name out, but only at the end of a path.
        const inside = (if (real) |path| below(top.path, path) else null) orelse below(top.path, whole) orelse return null;
        if (inside.len < 2) return null;
        const child = try self.arena.dupe(u8, inside[1..]);
        if (builtin.os.tag == .windows) std.mem.replaceScalar(u8, child, '\\', '/');
        return try top.child(self.arena, child);
    }

    /// `name` with the person's in it; null when that is not known here (the
    /// CLI then asks the system for the account's), or makes it too long.
    fn forPerson(self: *Builder, name: []const u8) Allocator.Error!?[]const u8 {
        const at = std.mem.indexOf(u8, name, "{user}") orelse return name;
        const person = try self.personName();
        // ⚠ The first one only, as the CLI does: a folder can be called `{user}`.
        const whole = try std.mem.concat(self.arena, u8, &.{ name[0..at], person, name[at + "{user}".len ..] });
        return if (person.len == 0 or whole.len > max_personal_name_bytes) null else whole;
    }

    /// The person's name as the CLI takes it, from the environment; "" when
    /// that has none.
    fn personName(self: *Builder) Allocator.Error![]const u8 {
        if (self.person) |name| return name;
        var environ = program_path.readEnviron(self.gpa) catch return error.OutOfMemory;
        defer environ.deinit();
        return self.arena.dupe(u8, environ.get(if (builtin.os.tag == .windows) "USERNAME" else "USER") orelse "");
    }

    // ─── src/, tools/, packages ─────────────────────────────────────────

    fn nativeCode(self: *Builder) Allocator.Error!void {
        try self.prebuiltLibraries();
        self.dir.access(self.io, "src/root.zig", .{}) catch return;
        var files: usize = 0;
        if (self.dir.openDir(self.io, "src", .{ .iterate = true })) |opened| {
            var sub = opened;
            defer sub.close(self.io);
            if (sub.walk(self.arena)) |walked| {
                var walker = walked;
                defer folder_walk.end(&walker, self.io);
                var seen: usize = 0;
                while (walker.next(self.io) catch null) |entry| {
                    seen += 1;
                    if (seen > max_walk_entries) break;
                    if (entry.kind == .file and std.mem.endsWith(u8, entry.basename, ".zig")) files += 1;
                }
            } else |_| {}
        } else |_| {}
        try self.add(.native_code, "src/root.zig", "Zig code in src/ ({d} file{s}), compiled and run inside the editor, outside the Lua sandbox", .{ files, if (files == 1) "" else "s" }, "native:src/root.zig");
    }

    /// **A library in `.native/` is loaded as it is**, with no compile — the
    /// packaged game's path (D30 (9)), which a host that builds `src/` also
    /// takes when there is no `src/root.zig`. In a project folder that is a
    /// stranger's machine code, so it is listed by content: a swapped file
    /// asks again.
    fn prebuiltLibraries(self: *Builder) Allocator.Error!void {
        const folder = native_prebuilt_dir;
        var sub = self.dir.openDir(self.io, folder, .{ .iterate = true }) catch return;
        defer sub.close(self.io);
        var names: std.ArrayList([]const u8) = .empty;
        var iterator = sub.iterate();
        var seen: usize = 0;
        while (iterator.next(self.io) catch null) |entry| {
            seen += 1;
            if (seen > max_walk_entries) break;
            if (entry.kind != .file) continue;
            try names.append(self.arena, try self.arena.dupe(u8, entry.name));
        }
        std.mem.sort([]const u8, names.items, {}, lessThan);
        for (names.items) |name| {
            const path = try std.fmt.allocPrint(self.arena, "{s}/{s}", .{ folder, name });
            const hash = hashFile(self.io, sub, name);
            const hex = std.fmt.bytesToHex(hash, .lower);
            try self.add(.native_code, path, "Prebuilt machine code in {s}, loaded into the editor as it is", .{shorten(path)}, try self.keyOf("native-prebuilt:{s}:{s}", .{ path, &hex }));
        }
    }

    fn projectTools(self: *Builder) Allocator.Error!void {
        var sub = self.dir.openDir(self.io, "tools", .{ .iterate = true }) catch return;
        defer sub.close(self.io);
        var names: std.ArrayList([]const u8) = .empty;
        var iterator = sub.iterate();
        var seen: usize = 0;
        while (iterator.next(self.io) catch null) |entry| {
            seen += 1;
            if (seen > max_walk_entries) break;
            if (entry.kind != .file or !std.mem.endsWith(u8, entry.name, ".lua")) continue;
            try names.append(self.arena, try self.arena.dupe(u8, entry.name));
        }
        std.mem.sort([]const u8, names.items, {}, lessThan);
        for (names.items) |name| {
            const path = try std.fmt.allocPrint(self.arena, "tools/{s}", .{name});
            try self.add(.project_tool, path, "Project tools from {s}: the agent can call them (they run in the game's Lua sandbox)", .{shorten(path)}, try self.keyOf("tool:{s}", .{path}));
        }
    }

    fn manifestItems(self: *Builder) Allocator.Error!void {
        const file = "project.json";
        const bytes = self.dir.readFileAlloc(self.io, file, self.arena, .limited(max_file_bytes)) catch return;
        const today = @import("manifest.zig").today(self.arena, bytes) catch bytes;
        const value = std.json.parseFromSliceLeaky(std.json.Value, self.arena, today, .{}) catch return;
        if (value != .object) return;
        const steam = @import("steam_settings.zig");
        if (comptime steam.enabled) {
            if (steam.settings(self.arena, value) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => null,
            }) |config| {
                const path = config.path orelse steam.file_name;
                const hash = if (config.path) |rel| hashFile(self.io, self.dir, rel) else @as([32]u8, @splat(0));
                const hex = std.fmt.bytesToHex(hash, .lower);
                try self.add(.native_code, file, "Steam for app {d} loads {s} when the game runs", .{ config.app_id, shorten(path) }, try self.keyOf("steam:{d}:{s}:{s}", .{ config.app_id, path, &hex }));
            }
        }
        const list = value.object.get("packages") orelse return;
        if (list != .array) return;
        for (list.array.items) |entry| {
            if (entry != .object) continue;
            const name = stringField(entry, "name") orelse "";
            const url = stringField(entry, "url") orelse "";
            if (name.len == 0 and url.len == 0) continue;
            try self.add(.package, file, "Package {s} from {s}: behaviours and prefabs (Lua, sandboxed)", .{ shorten(name), shorten(url) }, try self.keyOf("package:{s}:{s}", .{ name, url }));
        }
    }
};

/// Where a packaged game keeps its native library (`native.prebuilt_dir`,
/// restated: this module reads files and must not import the loader).
pub const native_prebuilt_dir = ".native";
/// Largest file hashed whole; past it the hash covers the first this-many bytes.
pub const max_hashed_bytes: usize = 256 << 20;

/// SHA-256 of `name` in `dir` (at most `max_hashed_bytes`); zeros when it
/// cannot be read.
fn hashFile(io: std.Io, dir: std.Io.Dir, name: []const u8) [32]u8 {
    var out: [32]u8 = @splat(0);
    var file = dir.openFile(io, name, .{}) catch return out;
    defer file.close(io);
    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    var buffer: [64 * 1024]u8 = undefined;
    var reader = file.readerStreaming(io, &.{});
    var total: usize = 0;
    while (total < max_hashed_bytes) {
        const got = reader.interface.readSliceShort(&buffer) catch break;
        if (got == 0) break;
        hasher.update(buffer[0..got]);
        total += got;
    }
    hasher.final(&out);
    return out;
}

/// `value.<name>` when `value` is an object and that member is a string.
fn stringField(value: std.json.Value, name: []const u8) ?[]const u8 {
    if (value != .object) return null;
    const found = value.object.get(name) orelse return null;
    return if (found == .string) found.string else null;
}

/// `text` cut to `max_text_detail` bytes at a UTF-8 boundary, with any line
/// break in it cut there too (an item is one line on the card).
pub fn shorten(text: []const u8) []const u8 {
    const line_end = std.mem.indexOfAny(u8, text, "\r\n") orelse text.len;
    var cut = @min(line_end, max_text_detail);
    while (cut > 0 and cut < text.len and (text[cut] & 0xC0) == 0x80) cut -= 1;
    return text[0..cut];
}

test {
    _ = loose_json;
    _ = @import("trust_tests.zig");
}
