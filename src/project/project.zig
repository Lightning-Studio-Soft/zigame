//! A zigame project on disk (plain files plus git).
//!
//! ```
//! MyGame/
//!   project.json       name, engine version, default scene, agent settings
//!   scenes/main.json   entities + components (scene/serialization.zig)
//!   scripts/*.lua      behaviour (Phase 4)
//!   assets/            meshes, textures, sounds
//!   .zigame/           cache, exported JSON Schema, logs, screenshots (git-ignored)
//!   .claude/CLAUDE.md  + AGENTS.md + .mcp.json — written by the engine for the agent
//!   .git/
//! ```
//!
//! `Project.open` reads the manifest and refreshes `.zigame/schema/`;
//! `Project.create` lays down a template, the agent files, `.gitignore`, and
//! makes the first commit when `git` is available. Every path handed out is
//! absolute and stays under the root (`resolve` rejects `..`).
//!
//! A project can also be opened **read-only** — `openWith(.., .{ .side_files =
//! false })`, or `setSideFilesDefault(false)` for the whole process: nothing is
//! then written under the root, not the schema export and not one `writeFile`.
//! That is how a packaged game plays its own bundle without changing it
//! (docs/PACKAGING.md).
const std = @import("std");
const builtin = @import("builtin");
const manifest_mod = @import("manifest.zig");
const json_depth = @import("../util/json_depth.zig");
const templates = @import("templates.zig");
const agent_files = @import("agent_files.zig");
const agent_recipes = @import("agent_recipes.zig");
const engine_docs = @import("engine_docs.zig");
const moves_format = @import("../fighting/moves_format.zig");
const schema = @import("../schema/schema.zig");
const components = @import("../components/mod.zig");
const registry_mod = @import("../ecs/component_registry.zig");
const blocking_io = @import("../util/blocking_io.zig");
const held_file = @import("../util/held_file.zig");
const staged_file = @import("../util/staged_file.zig");
const history_git = @import("../history/git.zig");
const left_out = @import("../history/left_out.zig");
const formats = @import("formats.zig");
const newer_file = @import("newer_file.zig");

/// Set once a new project's first commit found that git has no identity on
/// this machine: later projects commit as the engine without asking again
/// (one `git` fewer each). Only "none" is remembered: an identity can come
/// from a setting that holds in some folders only, so "has one" is asked
/// every time. An identity set while the process runs reaches first commits
/// from the next start; a first commit is the engine's own either way.
var no_identity_here: std.atomic.Value(bool) = .init(false);

pub const Manifest = manifest_mod.Manifest;
pub const ComponentRegistry = registry_mod.ComponentRegistry;
pub const Template = templates.Template;

const log = @import("../util/log.zig").scoped(.project);

/// Project-relative directory the JSON Schema is exported to.
pub const schema_dir = ".zigame/schema";
/// Where `writeAgentFiles` puts the Lua reference (project-relative).
pub const scripting_reference_path = ".zigame/SCRIPTING.md";
/// Where `writeAgentFiles` puts the testing reference (project-relative).
pub const testing_reference_path = ".zigame/TESTING.md";

/// `.gitignore` written by `create`. `__pycache__/` and `*.pyc` are the bytecode
/// Python leaves beside a project's own scripts (`design/*.py`; run 6 committed
/// it); `*.replay.perf.json` is what a recording's frames took, and on which
/// computer (`history/left_out.zig`). A package copies this file, so the
/// publish sheet's folder size moves with it.
pub const gitignore_contents =
    \\# zigame engine cache, exported schema, logs, screenshots
    \\.zigame/
    \\__pycache__/
    \\*.pyc
    \\# what a recording's frames took, and on which computer
    \\*.replay.perf.json
    \\
;

pub const OpenError = error{
    /// The directory has no `project.json`.
    NotAProject,
    /// `project.json` is not a valid manifest.
    InvalidManifest,
    OutOfMemory,
} || std.Io.Dir.RealPathFileAllocError || std.Io.Dir.ReadFileAllocError;

pub const CreateError = error{
    /// No template of that name (`templates.all`).
    UnknownTemplate,
    /// The project name is empty.
    InvalidProjectName,
    /// The directory already holds a `project.json`.
    AlreadyExists,
} || OpenError || AgentFilesError || std.Io.Dir.CreateDirPathError || std.Io.Dir.AccessError;

pub const ResolveError = error{
    /// The path leaves the project root (`..` or an absolute path elsewhere).
    PathEscapesProject,
    OutOfMemory,
};

pub const WriteError = error{
    /// The project was opened with `side_files = false` and something tried to
    /// write under it. A shipped game's folder is read-only.
    ReadOnlyProject,
    /// A newer zigame wrote the file that is there: it is left as it is, and
    /// the log says which number it has and which ones this zigame reads.
    NewerFile,
} || ResolveError || std.Io.Dir.CreateDirPathError || std.Io.Dir.WriteFileError;

/// What writing the agent files can go wrong with.
pub const AgentFilesError = error{
    /// `AGENTS.md` or `.claude/CLAUDE.md` is there but could not be read (or is
    /// bigger than any guide the engine writes): it is not overwritten blind.
    AgentFileUnreadable,
} || WriteError;

/// How a project is opened.
pub const OpenOptions = struct {
    /// Write the engine's own files under the project while it is open (today
    /// `.zigame/schema/`, and every `writeFile` — the agent files, the agent's
    /// session state). **False makes the project read-only**: a packaged game
    /// must never mutate the folder it was installed into, and a folder bundle
    /// that changed after being played cannot be verified or signed
    /// (docs/PACKAGING.md → "A shipped game is read-only").
    side_files: bool = true,
};

/// The default `open` uses, so a host that cannot pass options (the launcher
/// goes through `ops.Session.open`) can still say "this process is a shipped
/// game": `cli/commands.zig` calls `setSideFilesDefault(false)` before it plays
/// one. Set it once, before any project is opened.
var side_files_default: std.atomic.Value(bool) = .init(true);

/// Set the default for `OpenOptions.side_files` (see `side_files_default`).
pub fn setSideFilesDefault(enabled: bool) void {
    side_files_default.store(enabled, .monotonic);
}

/// The current default for `OpenOptions.side_files`.
pub fn sideFilesDefault() bool {
    return side_files_default.load(.monotonic);
}

pub const CreateOptions = struct {
    /// Run `git init` + first commit (skipped with a log line when git is missing).
    git: bool = true,
    /// Port written into `.mcp.json` and the guide.
    mcp_port: u16 = agent_files.default_mcp_port,
};

pub const Project = struct {
    allocator: std.mem.Allocator,
    /// Absolute, canonical project root (no trailing separator).
    root: [:0]u8,
    parsed_manifest: std.json.Parsed(Manifest),
    /// May the engine write under this project? False refuses every
    /// `writeFile` and skips the schema export (`OpenOptions.side_files`).
    side_files: bool = true,
    /// **The `project.json` text `parsed_manifest` was read from** — every
    /// adoption (open, `replaceManifest`, `reloadManifest`, `adoptManifest`)
    /// keeps a copy. What hot reload compares a file changed on disk with, key
    /// by key, so only what really changed is applied (`ops/hot_reload_ops.zig`)
    /// and the engine's own write is never mistaken for a stranger's.
    manifest_text: []u8 = &.{},
    /// Moves every time a manifest is adopted, by any door — an op, a font
    /// import, a hand edit reloaded from disk. A sheet that shows the
    /// project's settings re-reads when it moves.
    manifest_revision: u32 = 0,
    /// Told before and after the engine writes `project.json` itself
    /// (`replaceManifest`, `setFont`), so a file watcher can tell that write
    /// from a stranger's (`ops.Session` points it at `Watcher.expectWrite` /
    /// `confirmWrite`). Null: nobody is listening.
    write_hook: ?WriteHook = null,

    /// See `Project.write_hook`.
    pub const WriteHook = struct {
        ctx: *anyopaque,
        /// About to write the project-relative `rel`.
        before: *const fn (ctx: *anyopaque, rel: []const u8) void,
        /// `rel` is on disk now.
        after: *const fn (ctx: *anyopaque, rel: []const u8) void,
    };

    /// The manifest (`project.json`).
    pub fn manifest(self: *const Project) *const Manifest {
        return &self.parsed_manifest.value;
    }

    /// Open the project in `dir` (absolute or cwd-relative). Refreshes
    /// `.zigame/schema/` for the built-in components (failures are logged, not
    /// fatal) — unless the process asked for read-only projects
    /// (`setSideFilesDefault`).
    pub fn open(allocator: std.mem.Allocator, dir: []const u8) OpenError!Project {
        return openWith(allocator, dir, .{ .side_files = sideFilesDefault() });
    }

    /// `open` with the options spelled out. Additive: `open` is exactly this
    /// with the process default.
    pub fn openWith(allocator: std.mem.Allocator, dir: []const u8, options: OpenOptions) OpenError!Project {
        const io = blocking_io.io();
        const root = try canonicalRoot(allocator, io, dir);
        errdefer allocator.free(root);

        const manifest_path = try std.fs.path.join(allocator, &.{ root, manifest_mod.file_name });
        defer allocator.free(manifest_path);
        const written = std.Io.Dir.cwd().readFileAlloc(io, manifest_path, allocator, .limited(manifest_mod.max_bytes)) catch |err| switch (err) {
            error.FileNotFound => return error.NotAProject,
            else => |other| return other,
        };
        // What `readFile` answers, so the watcher compares like with like.
        const bytes = try manifest_mod.ownedToday(allocator, written);
        defer allocator.free(bytes);
        const parsed = manifest_mod.parse(allocator, bytes) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                log.warn("{s}: invalid project.json ({s})", .{ root, @errorName(err) });
                return error.InvalidManifest;
            },
        };
        errdefer parsed.deinit();
        const text = try allocator.dupe(u8, bytes);
        errdefer allocator.free(text);

        var project = Project{
            .allocator = allocator,
            .root = root,
            .parsed_manifest = parsed,
            .side_files = options.side_files,
            .manifest_text = text,
        };
        if (options.side_files) project.exportBuiltinSchema();
        return project;
    }

    /// `dir` as the absolute, canonical path `root` holds (NUL-terminated, as
    /// `realPathFileAlloc` answers). WASI has no `realpath` at all — the web
    /// build — and there a project is opened by the absolute path of a
    /// directory the page preopened (`/game`), which is already canonical, so
    /// it is taken as given; a relative one has nothing to be relative to.
    fn canonicalRoot(allocator: std.mem.Allocator, io: std.Io, dir: []const u8) OpenError![:0]u8 {
        if (comptime builtin.os.tag == .wasi) {
            if (!std.fs.path.isAbsolute(dir)) return error.FileNotFound;
            return allocator.dupeSentinel(u8, dir, 0);
        }
        return std.Io.Dir.cwd().realPathFileAlloc(io, dir, allocator);
    }

    /// Create a project from a template in `dir` (created if missing), named
    /// `project_name`: template files, `project.json`, `.gitignore`, the agent
    /// files, the schema export, then `git init` + first commit.
    pub fn create(allocator: std.mem.Allocator, dir: []const u8, template_name: []const u8, project_name: []const u8) CreateError!Project {
        return createWithOptions(allocator, dir, template_name, project_name, .{});
    }

    /// `create` with control over git and the MCP port.
    pub fn createWithOptions(allocator: std.mem.Allocator, dir: []const u8, template_name: []const u8, project_name: []const u8, options: CreateOptions) CreateError!Project {
        const template = templates.find(template_name) orelse return error.UnknownTemplate;
        if (project_name.len == 0) return error.InvalidProjectName;
        const io = blocking_io.io();

        const manifest_path = try std.fs.path.join(allocator, &.{ dir, manifest_mod.file_name });
        defer allocator.free(manifest_path);
        if (std.Io.Dir.cwd().access(io, manifest_path, .{})) |_| {
            return error.AlreadyExists;
        } else |err| switch (err) {
            error.FileNotFound => {},
            else => |other| return other,
        }

        try std.Io.Dir.cwd().createDirPath(io, dir);
        for (template.files) |file| try writeUnder(allocator, io, dir, file.path, file.contents);
        const manifest_json = try templateManifest(allocator, template, project_name);
        defer allocator.free(manifest_json);
        try writeUnder(allocator, io, dir, manifest_mod.file_name, manifest_json);
        try writeUnder(allocator, io, dir, ".gitignore", gitignore_contents);

        // A brand-new project is always writable, whatever the process
        // default is (`create` writes the agent files and the schema).
        var project = try openWith(allocator, dir, .{ .side_files = true });
        errdefer project.deinit();
        try project.layDownTemplatePackages(allocator, template);
        project.writeTemplateCredits(allocator);
        try project.writeAgentFiles(options.mcp_port);
        if (options.git) {
            project.gitInit(template.name) catch |err| {
                log.warn("{s}: git not initialised ({s}); the project works without it, and `zigame start-history` begins its history later", .{ project.root, @errorName(err) });
            };
        }
        log.info("created project \"{s}\" from template {s} at {s}", .{ project_name, template.name, project.root });
        return project;
    }

    /// **A new project's `project.json`**: the manifest `encode` writes for
    /// `project_name` (this engine's version, the default scene), plus every
    /// other top-level key the template's own `project.json` carries, in its
    /// order — an example's input map, window or theme. Until 2026-09-29 the
    /// template's file was overwritten outright, so an example that declared
    /// its own actions (Afterimage's `light`, `p2_light`, …) lost them in the
    /// copy and its attacks never pressed.
    fn templateManifest(allocator: std.mem.Allocator, template: *const templates.Template, project_name: []const u8) CreateError![]u8 {
        const base = try manifest_mod.encode(allocator, .{ .name = project_name });
        const own = for (template.files) |file| {
            if (std.mem.eql(u8, file.path, manifest_mod.file_name)) break file.contents;
        } else return base;
        errdefer allocator.free(base);
        var arena_state = std.heap.ArenaAllocator.init(allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const theirs = std.json.parseFromSliceLeaky(std.json.Value, arena, own, .{}) catch return base;
        if (theirs != .object) return base;
        var merged = std.json.parseFromSliceLeaky(std.json.Value, arena, base, .{}) catch return base;
        var extra = false;
        var keys = theirs.object.iterator();
        while (keys.next()) |entry| {
            if (merged.object.contains(entry.key_ptr.*)) continue;
            try merged.object.put(arena, entry.key_ptr.*, entry.value_ptr.*);
            extra = true;
        }
        if (!extra) return base;
        var out: std.Io.Writer.Allocating = .init(allocator);
        defer out.deinit();
        std.json.Stringify.value(merged, .{ .whitespace = .indent_2 }, &out.writer) catch return error.OutOfMemory;
        out.writer.writeByte('\n') catch return error.OutOfMemory;
        allocator.free(base);
        return out.toOwnedSlice();
    }

    pub fn deinit(self: *Project) void {
        self.parsed_manifest.deinit();
        self.allocator.free(self.manifest_text);
        self.allocator.free(self.root);
        self.* = undefined;
    }

    /// **Adopt a manifest read from disk without writing it** — what hot
    /// reload does once `text` parsed and every reader accepted it. Takes
    /// ownership of `parsed` (allocated with this project's allocator) and
    /// keeps a copy of `text`; on failure nothing changes and `parsed` is
    /// still the caller's.
    pub fn adoptManifest(self: *Project, parsed: std.json.Parsed(Manifest), text: []const u8) error{OutOfMemory}!void {
        const copy = try self.allocator.dupe(u8, text);
        self.parsed_manifest.deinit();
        self.parsed_manifest = parsed;
        self.keepManifestText(copy);
    }

    /// Replace `manifest_text` with `copy` (owned) and move the revision.
    fn keepManifestText(self: *Project, copy: []u8) void {
        self.allocator.free(self.manifest_text);
        self.manifest_text = copy;
        self.manifest_revision +%= 1;
    }

    /// **A template's `credits.json` gets its `CREDITS.md`**, written in the
    /// new project's own name (the generated file names the game), so a fresh
    /// project's `check` finds the two in step. Nothing for a template that
    /// credits nothing; a failure is a warning — the project works without it.
    fn writeTemplateCredits(self: *Project, allocator: std.mem.Allocator) void {
        const credits_mod = @import("../assets/credits.zig");
        if (!self.exists(credits_mod.file_name)) return;
        var diag = credits_mod.Diag{};
        var credits = credits_mod.read(allocator, self, &diag) catch {
            log.warn("{s}: {s}; no {s} written", .{ credits_mod.file_name, diag.message(), credits_mod.markdown_name });
            return;
        };
        defer credits.deinit();
        const markdown = credits.renderMarkdown(allocator, self.manifest().name) catch return;
        defer allocator.free(markdown);
        self.writeFile(credits_mod.markdown_name, markdown) catch |err| {
            log.warn("{s} not written ({s})", .{ credits_mod.markdown_name, @errorName(err) });
        };
    }

    /// **The template's behaviours, as packages**: every package the
    /// template names (`Template.packages`) comes out of the engine's own binary
    /// into `packages/<name>/` and is pinned in `project.json` → `packages`
    /// with its content hash — exactly what `zigame add zigame:<name>` does,
    /// without a network or a checkpoint (the first commit carries it).
    fn layDownTemplatePackages(self: *Project, allocator: std.mem.Allocator, template: *const Template) CreateError!void {
        if (template.packages.len == 0) return;
        const builtin_packages = @import("../packages/builtin.zig");
        const entries_mod = @import("../packages/entries.zig");
        const hashes = try allocator.alloc(@import("../packages/content_hash.zig").Hash, template.packages.len);
        defer allocator.free(hashes);
        const list = try allocator.alloc(entries_mod.Entry, template.packages.len);
        defer allocator.free(list);
        for (template.packages, list, hashes) |name, *entry, *hash| {
            const package = builtin_packages.find(name) orelse {
                log.err("template {s} names the package {s}, which this engine does not carry", .{ template.name, name });
                return error.UnknownTemplate;
            };
            for (package.files) |file| {
                var path_buffer: [256]u8 = undefined;
                const rel = std.fmt.bufPrint(&path_buffer, "packages/{s}/{s}", .{ package.name, file.path }) catch return error.PathEscapesProject;
                try self.writeFile(rel, file.contents);
            }
            entry.* = try builtin_packages.entryOf(allocator, package, hash);
        }
        const text = entries_mod.render(allocator, list) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.InvalidEntry => return error.UnknownTemplate,
        };
        defer allocator.free(text);
        self.setManifestKey(allocator, entries_mod.key, text) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.InvalidManifest,
        };
    }

    /// The manifest's `default_scene`, project-relative (e.g. `scenes/main.json`).
    pub fn defaultScenePath(self: *const Project) []const u8 {
        return self.manifest().default_scene;
    }

    /// Absolute path of `rel` under the root, with native separators. Accepts
    /// forward or back slashes and `.`; rejects `..` and absolute paths outside
    /// the root. An empty `rel` is the root itself. Caller frees.
    ///
    /// An absolute path is kept only when it starts with the root AND has no
    /// `..` component: `<root>/../secret.json` starts with the root, and a
    /// scene naming it read the file next to the project.
    pub fn resolve(self: *const Project, allocator: std.mem.Allocator, rel: []const u8) ResolveError![]u8 {
        if (std.fs.path.isAbsolute(rel)) {
            if (!isUnderRoot(self.root, rel)) return error.PathEscapesProject;
            var parts = std.mem.tokenizeAny(u8, rel, "/\\");
            while (parts.next()) |part| {
                if (std.mem.eql(u8, part, "..")) return error.PathEscapesProject;
            }
            return allocator.dupe(u8, rel);
        }
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(allocator);
        try out.appendSlice(allocator, self.root);
        var parts = std.mem.tokenizeAny(u8, rel, "/\\");
        while (parts.next()) |part| {
            if (std.mem.eql(u8, part, ".")) continue;
            if (std.mem.eql(u8, part, "..")) return error.PathEscapesProject;
            try out.append(allocator, std.fs.path.sep);
            try out.appendSlice(allocator, part);
        }
        return out.toOwnedSlice(allocator);
    }

    /// Whether `rel` exists (file or directory).
    pub fn exists(self: *const Project, rel: []const u8) bool {
        const path = self.resolve(self.allocator, rel) catch return false;
        defer self.allocator.free(path);
        std.Io.Dir.cwd().access(blocking_io.io(), path, .{}) catch return false;
        return true;
    }

    /// Read a project file (at most `max_bytes`). Caller frees.
    pub fn readFile(self: *const Project, allocator: std.mem.Allocator, rel: []const u8, max_bytes: usize) ![]u8 {
        const path = try self.resolve(allocator, rel);
        defer allocator.free(path);
        const bytes = try std.Io.Dir.cwd().readFileAlloc(blocking_io.io(), path, allocator, .limited(max_bytes));
        // An older manifest, or one with a key's old name, reads as today's.
        return if (std.mem.eql(u8, rel, manifest_mod.file_name)) manifest_mod.ownedToday(allocator, bytes) else bytes;
    }

    /// Write (create or overwrite) a project file, creating parent directories.
    /// Refused with `error.ReadOnlyProject` when the project was opened with
    /// `side_files = false` — that is the whole enforcement of the rule that a
    /// shipped game never writes into its own folder.
    pub fn writeFile(self: *const Project, rel: []const u8, data: []const u8) WriteError!void {
        if (!self.side_files) return error.ReadOnlyProject;
        const path = try self.resolve(self.allocator, rel);
        defer self.allocator.free(path);
        const io = blocking_io.io();
        // A cloned project may carry symbolic links (`.mcp.json -> ~/.bashrc`):
        // a write never goes through one.
        if (self.throughLink(io, path)) return error.PathEscapesProject;
        if (try self.formatAt(path)) |which| if (newer_file.leaves(self.allocator, io, "write", which, path, rel)) return error.NewerFile;
        if (std.fs.path.dirname(path)) |parent| try std.Io.Dir.cwd().createDirPath(io, parent);
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = data });
    }

    /// The format with a number the file at `absolute` has, a path `resolve`
    /// answered. Null for a file that says none (a script, a picture).
    fn formatAt(self: *const Project, absolute: []const u8) error{OutOfMemory}!?formats.Which {
        const inside = try self.allocator.dupe(u8, std.mem.trimStart(u8, absolute[self.root.len..], "/\\"));
        defer self.allocator.free(inside);
        std.mem.replaceScalar(u8, inside, '\\', '/');
        return formats.whichAt(inside);
    }

    /// **The one door for a path the engine WRITES** (2026-11-18): `resolve`, then refused (`PathEscapesProject`) when any
    /// folder or the file on the way is a symbolic link or junction — a
    /// cloned project's `shot.png -> ~/.bashrc`, a dangling `trace.json ->
    /// ~/.ssh/authorized_keys`, `.zigame -> ~/.config` — or when it reaches
    /// into `.git/` (a hook or a config there runs on the next Git call).
    /// Every writer that is handed a path (a picture, a trace, a baseline, a
    /// Blender output, a kept script) asks this, not `resolve`. Caller frees.
    pub fn resolveForWrite(self: *const Project, allocator: std.mem.Allocator, rel: []const u8) ResolveError![]u8 {
        const path = try self.resolve(allocator, rel);
        errdefer allocator.free(path);
        if (!writableUnder(blocking_io.io(), self.root, path)) return error.PathEscapesProject;
        return path;
    }

    /// Whether a folder or the file on the way from the root to `absolute`
    /// (a path `resolve` answered) is a symbolic link or a junction: a write
    /// through one lands wherever it points. A part that is not there yet ends
    /// the walk — the write creates it.
    fn throughLink(self: *const Project, io: std.Io, absolute: []const u8) bool {
        return linkOnTheWay(io, self.root, absolute);
    }

    /// Names `sans` and `mono` always mean the design system's own faces, so a
    /// project font may not take them (docs/ASSETS.md → "Fonts").
    pub const reserved_font_names = [_][]const u8{ "sans", "mono" };

    /// True when `name` is one the engine already owns.
    pub fn isReservedFontName(name: []const u8) bool {
        for (reserved_font_names) |reserved| {
            if (std.mem.eql(u8, reserved, name)) return true;
        }
        return false;
    }

    pub const FontError = error{
        /// `sans` and `mono` are the engine's own faces.
        ReservedFontName,
        /// The name is empty or longer than `max_font_name_len`.
        InvalidFontName,
    } || WriteError || OpenError;

    /// Longest project font name (dvui caps a family name at 50 bytes).
    pub const max_font_name_len: usize = 48;

    /// What editing one key of `project.json` can go wrong with.
    pub const ManifestError = error{
        /// The key is empty, or the value handed over is not JSON.
        InvalidManifestKey,
        /// The staged manifest could not be written or atomically replaced.
        ManifestWriteFailed,
    } || FontError;

    /// Register `name` -> `rel` in `project.json` `fonts` and reload the
    /// manifest, keeping every other key of the file exactly as it was
    /// (the manifest is edited as JSON, not re-encoded from the parsed struct,
    /// so a key this engine version does not know survives).
    pub fn setFont(self: *Project, allocator: std.mem.Allocator, name: []const u8, rel: []const u8) FontError!void {
        if (name.len == 0 or name.len > max_font_name_len) return error.InvalidFontName;
        if (isReservedFontName(name)) return error.ReservedFontName;

        const bytes = try self.readFile(allocator, manifest_mod.file_name, manifest_mod.max_bytes);
        defer allocator.free(bytes);
        if (json_depth.exceeds(bytes, json_depth.max_depth)) return error.InvalidManifest;

        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        const scratch = arena.allocator();
        const parsed = std.json.parseFromSlice(std.json.Value, scratch, bytes, .{}) catch return unwritable(scratch, bytes);
        if (parsed.value != .object) return error.InvalidManifest;
        var root = parsed.value.object;

        var table: std.json.ObjectMap = if (root.get("fonts")) |existing| switch (existing) {
            .object => |object| object,
            else => .empty,
        } else .empty;
        try table.put(scratch, try scratch.dupe(u8, name), .{ .string = try scratch.dupe(u8, rel) });
        try root.put(scratch, "fonts", .{ .object = table });

        var document: std.Io.Writer.Allocating = .init(allocator);
        defer document.deinit();
        std.json.Stringify.value(std.json.Value{ .object = root }, .{ .whitespace = .indent_2 }, &document.writer) catch return error.OutOfMemory;
        document.writer.writeByte('\n') catch return error.OutOfMemory;
        {
            if (self.write_hook) |hook| hook.before(hook.ctx, manifest_mod.file_name);
            defer if (self.write_hook) |hook| hook.after(hook.ctx, manifest_mod.file_name);
            try self.writeFile(manifest_mod.file_name, document.written());
        }
        try self.reloadManifest(allocator);
    }

    /// Replace one top-level key of `project.json` with `value_json` (its JSON
    /// text), or remove it when `value_json` is null — keeping every other key
    /// of the file exactly as it was, in its own order.
    ///
    /// The manifest is edited as JSON rather than re-encoded from the parsed
    /// `Manifest`, so a key this engine version knows nothing about survives.
    /// It is how `set_input_map` writes the input map, and the shape anything
    /// else that owns a project.json section should use.
    pub fn setManifestKey(self: *Project, allocator: std.mem.Allocator, key: []const u8, value_json: ?[]const u8) ManifestError!void {
        return self.editManifestKey(allocator, key, value_json, false);
    }

    /// Overlay one object's named fields, preserving unrelated and future
    /// fields. Null removes a field so its documented default takes effect.
    pub fn patchManifestObject(self: *Project, allocator: std.mem.Allocator, key: []const u8, patch_json: []const u8) ManifestError!void {
        return self.editManifestKey(allocator, key, patch_json, true);
    }

    /// Prepare a multi-key settings edit without changing the file or loaded
    /// manifest. Objects merge recursively; arrays replace; null removes a key.
    /// The caller owns the resulting JSON and validates it before publishing.
    pub fn manifestWithPatch(self: *const Project, allocator: std.mem.Allocator, patch_json: []const u8) ManifestError![]u8 {
        const bytes = try self.readFile(allocator, manifest_mod.file_name, manifest_mod.max_bytes);
        defer allocator.free(bytes);
        return @import("json_patch.zig").mergeBytes(allocator, bytes, patch_json) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => error.InvalidManifestKey,
        };
    }

    /// Validate and allocate the replacement before writing, then adopt its
    /// parsed strings only after the file write succeeds.
    pub fn replaceManifest(self: *Project, document: []const u8) ManifestError!void {
        if (!self.side_files) return error.ReadOnlyProject;
        if (document.len > manifest_mod.max_bytes) return error.InvalidManifest;
        const candidate = manifest_mod.parse(self.allocator, document) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => error.InvalidManifest,
        };
        errdefer candidate.deinit();
        const text = try self.allocator.dupe(u8, document);
        errdefer self.allocator.free(text);
        const path = try self.resolve(self.allocator, manifest_mod.file_name);
        defer self.allocator.free(path);
        const io = blocking_io.io();
        const info = std.Io.Dir.cwd().statFile(io, path, .{}) catch return error.ManifestWriteFailed;
        // Confirmed even when the write fails: the watcher then holds the
        // file's signature as it is, and a later real edit is still reported.
        if (self.write_hook) |hook| hook.before(hook.ctx, manifest_mod.file_name);
        defer if (self.write_hook) |hook| hook.after(hook.ctx, manifest_mod.file_name);
        var staged = staged_file.create(.cwd(), io, path, .{ .replace = true, .permissions = info.permissions }) catch return error.ManifestWriteFailed;
        defer staged.deinit(io);
        var buffer: [4096]u8 = undefined;
        var writer = staged.file.writer(io, &buffer);
        writer.interface.writeAll(document) catch return error.ManifestWriteFailed;
        writer.flush() catch return error.ManifestWriteFailed;
        var tries: held_file.Tries = .{};
        while (true) {
            staged.replace(io) catch |err| if (tries.again(io, err)) continue else return error.ManifestWriteFailed;
            break;
        }
        self.parsed_manifest.deinit();
        self.parsed_manifest = candidate;
        self.keepManifestText(text);
    }

    /// Why `bytes`, a `project.json` zigame reads, cannot be written anew: the
    /// log names the key that is there twice.
    fn unwritable(scratch: std.mem.Allocator, bytes: []const u8) error{InvalidManifest} {
        if (manifest_mod.repeatedKey(scratch, bytes) catch null) |twice| {
            log.err("project.json says {s}, and writing it anew could keep only one of the two: give one another name", .{twice});
        }
        return error.InvalidManifest;
    }

    fn editManifestKey(self: *Project, allocator: std.mem.Allocator, key: []const u8, value_json: ?[]const u8, merge: bool) ManifestError!void {
        if (key.len == 0) return error.InvalidManifestKey;
        // The document is re-encoded whole below; a value (or a file changed on
        // disk) nested past what the encoder survives is refused first.
        if (value_json) |text| if (json_depth.exceeds(text, json_depth.max_depth)) return error.InvalidManifestKey;
        const bytes = try self.readFile(allocator, manifest_mod.file_name, manifest_mod.max_bytes);
        defer allocator.free(bytes);
        if (json_depth.exceeds(bytes, json_depth.max_depth)) return error.InvalidManifest;

        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        const scratch = arena.allocator();
        const parsed = std.json.parseFromSlice(std.json.Value, scratch, bytes, .{}) catch return unwritable(scratch, bytes);
        if (parsed.value != .object) return error.InvalidManifest;
        var root = parsed.value.object;

        if (value_json) |text| {
            const value = std.json.parseFromSliceLeaky(std.json.Value, scratch, text, .{}) catch return error.InvalidManifestKey;
            if (merge) {
                if (value != .object) return error.InvalidManifestKey;
                var object: std.json.ObjectMap = if (root.get(key)) |existing| switch (existing) {
                    .object => existing.object,
                    .null => .empty,
                    else => return error.InvalidManifestKey,
                } else .empty;
                var fields = value.object.iterator();
                while (fields.next()) |field| {
                    if (field.value_ptr.* == .null) {
                        _ = object.orderedRemove(field.key_ptr.*);
                    } else try object.put(scratch, field.key_ptr.*, field.value_ptr.*);
                }
                try root.put(scratch, try scratch.dupe(u8, key), .{ .object = object });
            } else try root.put(scratch, try scratch.dupe(u8, key), value);
        } else {
            _ = root.orderedRemove(key);
        }

        var document: std.Io.Writer.Allocating = .init(allocator);
        defer document.deinit();
        std.json.Stringify.value(std.json.Value{ .object = root }, .{ .whitespace = .indent_2 }, &document.writer) catch return error.OutOfMemory;
        document.writer.writeByte('\n') catch return error.OutOfMemory;
        // Parse and allocate the replacement before touching the valid file.
        // A rejected edit must not leave a project that cannot be reopened.
        try self.replaceManifest(document.written());
    }

    /// Re-read `project.json` into this `Project` (after something wrote it).
    pub fn reloadManifest(self: *Project, allocator: std.mem.Allocator) OpenError!void {
        const bytes = self.readFile(allocator, manifest_mod.file_name, manifest_mod.max_bytes) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.NotAProject,
        };
        defer allocator.free(bytes);
        const parsed = manifest_mod.parse(self.allocator, bytes) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.InvalidManifest,
        };
        errdefer parsed.deinit();
        const text = try self.allocator.dupe(u8, bytes);
        self.parsed_manifest.deinit();
        self.parsed_manifest = parsed;
        self.keepManifestText(text);
    }

    /// (Re)write `.claude/CLAUDE.md`, `AGENTS.md`, `.mcp.json` and the Lua
    /// reference `.zigame/SCRIPTING.md` for an MCP server on `mcp_port`
    /// (`writeAgentFilesReport` without the report).
    pub fn writeAgentFiles(self: *const Project, mcp_port: u16) AgentFilesError!void {
        _ = try self.writeAgentFilesReport(mcp_port);
    }

    /// What regenerating the agent files did.
    pub const AgentFilesReport = struct {
        /// What `AGENTS.md` was before.
        before: agent_files.GuideState,
        /// The digest stamped into the guide.
        digest: u64,
        /// Bytes of the generated block.
        guide_bytes: usize,
        /// Bytes of the person's own text kept around the block, both files.
        kept_bytes: usize,
    };

    /// **(Re)write the agent files** — the guide block into `AGENTS.md` and
    /// `.claude/CLAUDE.md` (keeping every byte a person wrote outside its
    /// markers, `agent_files.mergeGuide`), the Lua and testing references, the
    /// recipes, component and fighting files, the engine's docs, and
    /// `.mcp.json` for a server on `mcp_port` (the only file that names it) —
    /// and say what the guide was.
    /// A guide file that exists but cannot be read (or is over
    /// `agent_files.max_guide_file_bytes`) is `AgentFileUnreadable`, and
    /// nothing is written over it.
    pub fn writeAgentFilesReport(self: *const Project, mcp_port: u16) AgentFilesError!AgentFilesReport {
        if (!self.side_files) return error.ReadOnlyProject;
        const digest = try agent_files.descriptionsDigest(self.allocator);
        const block = try agent_files.renderGuideWithDigest(self.allocator, self.manifest(), digest);
        defer self.allocator.free(block);

        // Read both before writing either, so an unreadable second file
        // leaves the first untouched too.
        var existing: [agent_files.guide_files.len]?[]u8 = @splat(null);
        defer for (existing) |maybe| if (maybe) |bytes| self.allocator.free(bytes);
        for (agent_files.guide_files, &existing) |rel, *slot| {
            slot.* = self.readFile(self.allocator, rel, agent_files.max_guide_file_bytes) catch |err| switch (err) {
                error.FileNotFound => null,
                error.OutOfMemory => return error.OutOfMemory,
                else => return error.AgentFileUnreadable,
            };
        }

        var report = AgentFilesReport{ .before = .missing, .digest = digest, .guide_bytes = block.len, .kept_bytes = 0 };
        for (agent_files.guide_files, existing, 0..) |rel, maybe, index| {
            const merged = try agent_files.mergeGuide(self.allocator, maybe, block, digest);
            defer self.allocator.free(merged.bytes);
            if (index == 0) report.before = merged.before;
            report.kept_bytes += merged.kept;
            try self.writeFile(rel, merged.bytes);
        }
        try self.writeEngineDoc(scripting_reference_path, agent_files.scripting_reference, .parent);
        try self.writeEngineDoc(testing_reference_path, agent_files.testing_reference, .parent);
        {
            // The recipes the guide indexes (agent_recipes.writeIndex): a file
            // each, read when a step needs it (2026-10-18).
            var recipe_text: std.Io.Writer.Allocating = .init(self.allocator);
            defer recipe_text.deinit();
            for (&agent_recipes.all, agent_recipes.paths) |*recipe, path| {
                recipe_text.clearRetainingCapacity();
                agent_recipes.writeRecipe(&recipe_text.writer, recipe) catch return error.OutOfMemory;
                try self.writeFile(path, recipe_text.written());
            }
            self.removeStaleRecipes();
        }
        {
            // The components the guide names, a file per drawer category
            // (`agent_files.components_dir`, 2026-12-05: F10).
            var component_text: std.Io.Writer.Allocating = .init(self.allocator);
            defer component_text.deinit();
            for (agent_files.component_categories, agent_files.component_paths) |category, path| {
                component_text.clearRetainingCapacity();
                agent_files.writeComponentsFile(&component_text.writer, category) catch return error.OutOfMemory;
                try self.writeFile(path, component_text.written());
            }
        }
        {
            // A fighter's moves file: every key its parser reads, and the
            // files that show it (`fighting/moves_format.zig`).
            var format_text: std.Io.Writer.Allocating = .init(self.allocator);
            defer format_text.deinit();
            moves_format.write(&format_text.writer) catch return error.OutOfMemory;
            try self.writeFile(moves_format.format_path, format_text.written());
            for (moves_format.examples) |example| try self.writeFile(example.path, example.text);
        }
        // The engine's docs, which every file above and the tools cite as
        // `docs/<NAME>.md`: the agent reads them here, never searching the
        // computer for one (`engine_docs`; Runs 7-9 ran `find /`). Only the
        // ones it needs; a doc left out, an older engine's copy, goes.
        for (engine_docs.all) |doc| try self.writeEngineDoc(doc.path, doc.bytes, .docs);
        if (engine_docs.all.len != 0) self.removeRetiredMarkdown(engine_docs.dir_path, isEngineDoc);
        // Only `mcpServers.zigame` is the engine's: a person's other servers and
        // keys stay.
        const existing_mcp: ?[]u8 = self.readFile(self.allocator, ".mcp.json", agent_files.max_mcp_json_bytes) catch null;
        defer if (existing_mcp) |bytes| self.allocator.free(bytes);
        const mcp = try agent_files.mergeMcpJson(self.allocator, existing_mcp, mcp_port);
        defer self.allocator.free(mcp);
        try self.writeFile(".mcp.json", mcp);
        return report;
    }

    /// Take away the recipes this engine no longer writes: the single
    /// `.zigame/RECIPES.md` of engines before 2026-10-18, and a `<key>.md` in
    /// `.zigame/recipes/` that is no recipe of this one — an agent reading the
    /// folder must not follow a retired recipe. Anything else there is the
    /// person's and stays. Best effort: a file that will not go is a log line,
    /// never a failed write, and nothing is deleted through a link.
    fn removeStaleRecipes(self: *const Project) void {
        const io = blocking_io.io();
        if (self.resolve(self.allocator, agent_recipes.legacy_file_path)) |legacy| {
            defer self.allocator.free(legacy);
            if (!self.throughLink(io, legacy)) {
                std.Io.Dir.cwd().deleteFile(io, legacy) catch |err| switch (err) {
                    error.FileNotFound => {},
                    else => log.warn("{s}: could not remove the old recipes file: {s}", .{ agent_recipes.legacy_file_path, @errorName(err) }),
                };
            }
        } else |_| {}
        self.removeRetiredMarkdown(agent_recipes.dir_path, isRecipeFile);
    }

    fn isRecipeFile(name: []const u8) bool {
        return agent_recipes.find(name[0 .. name.len - ".md".len]) != null;
    }

    fn isEngineDoc(name: []const u8) bool {
        return engine_docs.find(name) != null;
    }

    /// An engine doc as a project holds it, at `rel` (`engine_docs.writeShipped`).
    fn writeEngineDoc(self: *const Project, rel: []const u8, bytes: []const u8, folder: engine_docs.Folder) !void {
        var text: std.Io.Writer.Allocating = .init(self.allocator);
        defer text.deinit();
        engine_docs.writeShipped(&text.writer, bytes, folder) catch return error.OutOfMemory;
        try self.writeFile(rel, text.written());
    }

    /// Take away every `*.md` in the engine's folder `dir_path` that `current`
    /// does not name: a recipe or a doc this engine no longer writes. Anything
    /// else there is the person's and stays. Best effort, as above.
    fn removeRetiredMarkdown(self: *const Project, dir_path: []const u8, current: *const fn (name: []const u8) bool) void {
        const io = blocking_io.io();
        const folder = self.resolve(self.allocator, dir_path) catch return;
        defer self.allocator.free(folder);
        if (self.throughLink(io, folder)) return;
        var stale: std.ArrayList([]u8) = .empty;
        defer {
            for (stale.items) |name| self.allocator.free(name);
            stale.deinit(self.allocator);
        }
        {
            var handle = std.Io.Dir.cwd().openDir(io, folder, .{ .iterate = true }) catch return;
            defer handle.close(io);
            var iterator = handle.iterate();
            while (iterator.next(io) catch null) |entry| {
                if (entry.kind != .file or !std.mem.endsWith(u8, entry.name, ".md")) continue;
                if (current(entry.name)) continue;
                const name = self.allocator.dupe(u8, entry.name) catch return;
                stale.append(self.allocator, name) catch {
                    self.allocator.free(name);
                    return;
                };
            }
        }
        for (stale.items) |name| {
            const path = std.fs.path.join(self.allocator, &.{ folder, name }) catch return;
            defer self.allocator.free(path);
            std.Io.Dir.cwd().deleteFile(io, path) catch |err| switch (err) {
                error.FileNotFound => {},
                else => log.warn("{s}/{s}: could not remove a retired file: {s}", .{ dir_path, name, @errorName(err) }),
            };
        }
    }

    /// The MCP port the agent files should name: the one `.mcp.json` already
    /// names (the editor or `zigame mcp` wrote its live port there), else the
    /// engine default `zigame new` writes.
    pub fn agentFilesPort(self: *const Project) u16 {
        const bytes = self.readFile(self.allocator, ".mcp.json", 16 * 1024) catch return agent_files.default_mcp_port;
        defer self.allocator.free(bytes);
        return agent_files.parseMcpPort(self.allocator, bytes) orelse agent_files.default_mcp_port;
    }

    /// Export the JSON Schema of every component in `registry` to
    /// `.zigame/schema/`. Refused on a read-only project (`side_files`).
    pub fn exportSchema(self: *const Project, registry: *const ComponentRegistry) !void {
        if (!self.side_files) return error.ReadOnlyProject;
        const dir = try self.resolve(self.allocator, schema_dir);
        defer self.allocator.free(dir);
        try schema.exportAll(self.allocator, registry, dir);
    }

    fn exportBuiltinSchema(self: *const Project) void {
        var registry = ComponentRegistry.init(self.allocator);
        defer registry.deinit();
        components.registerBuiltins(&registry) catch |err| {
            log.warn("{s}: schema export skipped ({s})", .{ self.root, @errorName(err) });
            return;
        };
        self.exportSchema(&registry) catch |err| {
            log.warn("{s}: schema export failed ({s})", .{ self.root, @errorName(err) });
        };
    }

    /// `git init` and a first commit of everything in the root. The commit
    /// goes through `history/git.zig`'s `Runner`, which asks git once whether
    /// it has an identity here and commits as the engine
    /// (`zigame <zigame@localhost>`) when it has none. Trying the commit first
    /// and making it again cost a refused `git` on every machine without one
    /// (every CI runner) and printed git's "Please tell me who you are" block.
    fn gitInit(self: *const Project, template_name: []const u8) !void {
        try self.git(&.{ "init", "-q" });
        // The engine and the agents write LF; a Windows-global core.autocrlf=true
        // would rewrite every checkout to CRLF and show whole-file diffs. Pin it
        // off for engine-made repositories (a user setting never leaks in).
        try self.git(&.{ "config", "core.autocrlf", "false" });
        {
            // The folder may have been there before, with somebody's `.env` in it.
            var scratch: std.heap.ArenaAllocator = .init(self.allocator);
            defer scratch.deinit();
            left_out.ensure(scratch.allocator(), blocking_io.io(), self.root) catch |err| log.warn(left_out.not_told, .{@errorName(err)});
        }
        try self.git(&.{ "add", "-A" });
        var message_buffer: [128]u8 = undefined;
        const message = std.fmt.bufPrint(&message_buffer, "zigame: new project from template {s}", .{template_name}) catch "zigame: new project";
        var runner: history_git.Runner = .{ .io = blocking_io.io(), .root = self.root };
        if (no_identity_here.load(.monotonic)) runner.identity = .fallback;
        const said = try runner.output(self.allocator, &.{ "commit", "-q", "-m", message });
        self.allocator.free(said);
        if (runner.identity == .fallback) no_identity_here.store(true, .monotonic);
    }

    /// Run `git <args>` in the root; `error.GitFailed` on a non-zero exit.
    pub fn git(self: *const Project, args: []const []const u8) !void {
        var argv_buffer: [16][]const u8 = undefined;
        if (args.len + 1 > argv_buffer.len) return error.TooManyArguments;
        argv_buffer[0] = "git";
        @memcpy(argv_buffer[1 .. args.len + 1], args);
        const result = try @import("../util/git_process.zig").run(self.allocator, blocking_io.io(), self.root, argv_buffer[0 .. args.len + 1]);
        defer self.allocator.free(result.stdout);
        defer self.allocator.free(result.stderr);
        if (!result.term.success()) {
            log.warn("git {s} failed: {s}", .{ args[0], std.mem.trim(u8, result.stderr, " \r\n") });
            return error.GitFailed;
        }
    }
};

/// Whether the engine may write `absolute` (a path already resolved under
/// `root`): no folder or file on the way from `root` is a link, and no part is
/// `.git`. The free form of `Project.resolveForWrite`, for a worker that has a
/// root and no `Project` (the art watcher's export).
pub fn writableUnder(io: std.Io, root: []const u8, absolute: []const u8) bool {
    if (absolute.len > root.len) {
        var parts = std.mem.tokenizeAny(u8, absolute[root.len..], "/\\");
        while (parts.next()) |part| {
            if (std.ascii.eqlIgnoreCase(part, ".git")) return false;
        }
    }
    return !linkOnTheWay(io, root, absolute);
}

/// Whether a folder or the file on the way from `root` to `absolute` is a
/// symbolic link or a junction (a dangling link counts). A part that is not
/// there yet ends the walk.
pub fn linkOnTheWay(io: std.Io, root: []const u8, absolute: []const u8) bool {
    if (absolute.len <= root.len) return false;
    var at = root.len;
    while (at < absolute.len) {
        while (at < absolute.len and (absolute[at] == '/' or absolute[at] == '\\')) at += 1;
        if (at >= absolute.len) break;
        const end = std.mem.indexOfAnyPos(u8, absolute, at, "/\\") orelse absolute.len;
        const stat = std.Io.Dir.cwd().statFile(io, absolute[0..end], .{ .follow_symlinks = false }) catch return false;
        if (stat.kind == .sym_link) return true;
        at = end;
    }
    return false;
}

fn isUnderRoot(root: []const u8, path: []const u8) bool {
    if (!std.mem.startsWith(u8, path, root)) return false;
    if (path.len == root.len) return true;
    return path[root.len] == '/' or path[root.len] == '\\';
}

/// Whether `rel` stays inside the folder it is joined to: the same rule
/// `Project.resolve` enforces, as a predicate so a *writer* can apply it too.
/// Rejects an absolute path, a `..` component and an empty path; accepts either
/// slash and a `.` component.
pub fn isSafeRelativePath(rel: []const u8) bool {
    if (rel.len == 0) return false;
    if (std.fs.path.isAbsolute(rel)) return false;
    // A Windows drive-relative path ("C:x") is not `isAbsolute` but is not
    // relative to `dir` either.
    if (rel.len >= 2 and rel[1] == ':') return false;
    var parts = std.mem.tokenizeAny(u8, rel, "/\\");
    var any = false;
    while (parts.next()) |part| {
        if (std.mem.eql(u8, part, "..")) return false;
        if (!std.mem.eql(u8, part, ".")) any = true;
    }
    return any;
}

/// Write `data` to `<dir>/<rel>`, creating parents. `rel` must stay under
/// `dir` — the same `..` rule `Project.resolve` enforces for every read and
/// write after creation, applied here so a template (or any future caller
/// with a path from outside this file) cannot write over the project's parent.
fn writeUnder(allocator: std.mem.Allocator, io: std.Io, dir: []const u8, rel: []const u8, data: []const u8) !void {
    if (!isSafeRelativePath(rel)) return error.PathEscapesProject;
    const path = try std.fs.path.join(allocator, &.{ dir, rel });
    defer allocator.free(path);
    if (std.fs.path.dirname(path)) |parent| try std.Io.Dir.cwd().createDirPath(io, parent);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = data });
}

test {
    _ = @import("project_tests.zig");
    _ = @import("agent_guide_tests.zig");
    _ = @import("engine_docs_tests.zig");
    _ = @import("knockabout_scene_tests.zig");
}
