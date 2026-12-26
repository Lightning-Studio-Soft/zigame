//! The ops contract's types for what a project adds and allows: packages and project tools,
//! and what the person always allows the agent.
//!
//! Part of the ops contract, split out of `api.zig`, which re-exports every public name here:
//! callers say `api.<Name>`.
const std = @import("std");
const api = @import("../api.zig");

const Error = api.Error;
const CheckpointKind = api.CheckpointKind;

// ─── Packages (docs/PROJECT_FORMAT.md → "Packages") ────────────────────
//
// `packages/<name>/` of Lua behaviours and prefabs, pulled by git URL, pinned
// in `project.json` by commit and content hash (`src/packages/`). Four ops:
// list, add, update, remove; the three that write make one `edit:` checkpoint
// each and refuse while playing. Adding or updating fetches someone's code, so
// those tools ask the person first.

/// Where a package stands against what `project.json` pins it to.
pub const PackageState = enum {
    /// The files are exactly the ones recorded.
    ok,
    /// The files differ from the recorded hash: someone edited the package.
    modified,
    /// `project.json` names it and its folder is not there.
    missing,
    /// Its `package.json` is missing, malformed or names another package.
    invalid,
    /// A folder under `packages/` that `project.json` does not name.
    unrecorded,
};

/// One package. Strings live in the list's arena.
pub const PackageInfo = struct {
    name: []const u8,
    state: PackageState,
    /// Where it came from: a git URL, a local repository, or `zigame:<name>`
    /// for one this engine carries ("" for an unrecorded folder).
    url: []const u8,
    /// The commit it is pinned to (the engine version, for a carried one).
    rev: []const u8,
    /// The hash `project.json` records, and the one the files have now.
    hash: []const u8,
    actual_hash: []const u8,
    /// From its `package.json`.
    version: []const u8,
    description: []const u8,
    /// Its behaviours and prefabs, as the project-relative paths a `Script`
    /// or a prefab instance names (`packages/<name>/scripts/coin.lua`).
    scripts: []const []const u8,
    prefabs: []const []const u8,
    /// What is wrong, in words ("" when `state` is `ok`).
    problem: []const u8,
};

/// `list_packages`'s answer. Owns an arena; free with `deinit`.
pub const PackageList = struct {
    arena: *std.heap.ArenaAllocator,
    packages: []const PackageInfo,
    /// Entries of `project.json`'s `packages` that could not be read, in words.
    skipped: []const []const u8,

    /// Free the list (its arena).
    pub fn deinit(self: *PackageList) void {
        const child = self.arena.child_allocator;
        self.arena.deinit();
        child.destroy(self.arena);
        self.* = undefined;
    }
};

/// Why a package op refused, in words (git's own, a `package.json`'s problem,
/// the files that still use a package). Handed in by the caller — it survives
/// the mailbox hop because the caller's stack does — and filled on failure.
pub const PackageFailure = struct {
    buffer: [640]u8 = undefined,
    len: usize = 0,

    /// The words, or "" when none were kept.
    pub fn message(self: *const PackageFailure) []const u8 {
        return self.buffer[0..self.len];
    }

    /// Keep the words, cut to fit the buffer.
    pub fn set(self: *PackageFailure, comptime format: []const u8, format_args: anytype) void {
        const written = std.fmt.bufPrint(&self.buffer, format, format_args) catch blk: {
            // Too long: keep what fits, ending in an ellipsis.
            const ellipsis = "...";
            @memcpy(self.buffer[self.buffer.len - ellipsis.len ..], ellipsis);
            break :blk self.buffer[0..];
        };
        self.len = written.len;
    }
};

/// `add_package`: where it comes from.
pub const AddPackageRequest = struct {
    /// A git URL (`https://…`, `ssh://…`, `git@host:path`), a local
    /// repository (an absolute path), optionally ending `#<rev>`; or
    /// `zigame:<name>` for a package this engine carries.
    url: []const u8,
    /// A branch, a tag or a commit; wins over a `#rev` in `url`. Null: the
    /// repository's default branch.
    rev: ?[]const u8 = null,
    /// Filled with the reason when the op refuses.
    failure: ?*PackageFailure = null,
};

/// `update_package`: a newer revision of an added package.
pub const UpdatePackageRequest = struct {
    name: []const u8,
    /// A branch, a tag or a commit; null is the repository's default branch
    /// (a carried package always takes this engine's copy).
    rev: ?[]const u8 = null,
    failure: ?*PackageFailure = null,
};

/// `remove_package`.
pub const RemovePackageRequest = struct {
    name: []const u8,
    /// Remove it even though scenes, screens or prefabs still name its files.
    force: bool = false,
    failure: ?*PackageFailure = null,
};

/// What `add_package`, `update_package` or `remove_package` did. Owns an
/// arena; free with `deinit`.
pub const PackageChange = struct {
    arena: *std.heap.ArenaAllocator,
    name: []const u8,
    version: []const u8,
    url: []const u8,
    rev: []const u8,
    hash: []const u8,
    /// The rev it was pinned to before (an update), "" otherwise.
    previous_rev: []const u8 = "",
    /// Its files had been changed by hand before this replaced or removed them.
    was_modified: bool = false,
    /// The set of what no checkpoint has of them (`restoreAside` takes it), or "".
    aside: []const u8 = "",
    /// "packages/walkers/notes.txt and packages/walkers/scripts/walk.lua", or "".
    kept: []const u8 = "",
    /// A checkpoint has the rest of the edits: the project has a history.
    has_history: bool = false,
    /// Files laid down (0 for a removal).
    files: u32 = 0,
    /// Its behaviours, as a `Script` names them (empty for a removal).
    scripts: []const []const u8 = &.{},
    /// Scene, screen and prefab files that name it (a forced removal).
    used_by: []const []const u8 = &.{},
    /// The `edit:` checkpoint's sha, or "" (nothing changed, or no git).
    commit: []const u8 = "",
    files_changed: u32 = 0,
    /// Why the checkpoint failed; the files are changed either way.
    checkpoint_error: ?Error = null,

    /// What became of the edits by hand, after "its files had been edited by hand; ", or "".
    pub fn editsText(self: *const PackageChange, arena: std.mem.Allocator) error{OutOfMemory}![]const u8 {
        if (!self.was_modified) return "";
        if (self.aside.len > 0) return std.fmt.allocPrint(arena, "what no checkpoint has of them is kept aside as {s}: {s}", .{ self.aside, self.kept });
        return if (self.has_history) "those edits are in the history" else "those edits are gone";
    }

    /// Free the answer (its arena).
    pub fn deinit(self: *PackageChange) void {
        const child = self.arena.child_allocator;
        self.arena.deinit();
        child.destroy(self.arena);
        self.* = undefined;
    }
};

/// What a package op can refuse, so the doors can say why (the words are in
/// the request's `failure`).
pub const PackageError = Error || error{
    /// A package of that name is already added (update it instead), or a
    /// `packages/<name>/` folder that `project.json` does not name is in the way.
    PackageExists,
    /// The URL or the revision is not one this engine hands git (empty, a
    /// leading `-`, a control character), or `zigame:<name>` names no package
    /// this engine carries.
    InvalidPackageReference,
    /// git could not fetch it: not installed, the repository is not there,
    /// or it has no such revision.
    FetchFailed,
    /// What was fetched is not a package: no `package.json`, or one that does
    /// not parse.
    NotAPackage,
    /// The update is a different package (its `package.json` names another).
    PackageRenamed,
    /// Scenes, screens or prefabs still name its files; `force` removes it anyway.
    PackageInUse,
    /// More files than a package may hold, or one too large.
    PackageTooLarge,
    /// Its folder has a `.env` that no checkpoint holds, and would go with it:
    /// the person moves it away first (docs/HISTORY.md → "Errors").
    EnvInTheWay,
};

// ─── Project tools (docs/PROJECT_FORMAT.md → "Project tools") ──────────
//
// A project gives its agent doors of its own: `tools/*.lua` calls
// `register_tool{ name, description, schema, handler }`, and the tool is on
// every door a built-in is on — MCP (`project_<name>`, and `call_project_tool`),
// `zigame tool <dir> <name> [json]`, and the editor's `/tool`. The handler runs
// in the game's own sandboxed Lua state with the scripts' API.

/// Every project tool's MCP name starts with this.
pub const project_tool_prefix = "project_";

/// One registered project tool. Strings live in the list's arena.
pub const ProjectTool = struct {
    /// As registered: `spawn_wave` (the MCP tool is `project_spawn_wave`).
    name: []const u8,
    description: []const u8,
    /// The JSON Schema of its arguments: always an object schema.
    input_schema: []const u8,
    /// The file that registered it: `tools/waves.lua`.
    file: []const u8,
    /// A hash of that file's bytes. The person's approval of a tool is for
    /// THIS digest: an edited file asks again.
    digest: u64,
};

/// A tools file that did not load, or a registration that was refused.
pub const ProjectToolProblem = struct {
    file: []const u8,
    message: []const u8,
};

/// `list_project_tools`'s answer. Owns an arena; free with `deinit`.
pub const ProjectToolList = struct {
    arena: *std.heap.ArenaAllocator,
    tools: []const ProjectTool,
    problems: []const ProjectToolProblem,
    /// The project is not trusted on this machine (docs/PRIVACY.md →
    /// "Trusting a project"): no tool is listed, and the one problem says why.
    untrusted: bool = false,

    /// The tool called `name` — its registered name or its `project_` one.
    pub fn find(self: *const ProjectToolList, name: []const u8) ?ProjectTool {
        const bare = if (std.mem.startsWith(u8, name, project_tool_prefix)) name[project_tool_prefix.len..] else name;
        for (self.tools) |tool| {
            if (std.mem.eql(u8, tool.name, bare)) return tool;
        }
        return null;
    }

    /// Free the list (its arena).
    pub fn deinit(self: *ProjectToolList) void {
        const child = self.arena.child_allocator;
        self.arena.deinit();
        child.destroy(self.arena);
        self.* = undefined;
    }
};

/// `call_project_tool`.
pub const CallProjectToolRequest = struct {
    /// `spawn_wave` or `project_spawn_wave`.
    name: []const u8,
    /// The arguments: a JSON object checked against the tool's schema first.
    arguments_json: []const u8 = "{}",
    /// The checkpoint a call that changed the STOPPED world makes: `agent:`
    /// for the agent's call, `edit:` for a person's command; null makes none
    /// (a `/` command makes its own).
    checkpoint: ?CheckpointKind = .direct_edit,
};

/// What a project tool call did. Owns an arena; free with `deinit`.
pub const ProjectToolResult = struct {
    arena: *std.heap.ArenaAllocator,
    /// The handler's answer as JSON text (`null` when it returned nothing).
    value_json: []const u8 = "null",
    /// Why it did not answer, in words ("" when it did): the arguments against
    /// its schema (`invalid_arguments`), or the handler's own error with the
    /// file and line.
    err: []const u8 = "",
    invalid_arguments: bool = false,
    /// The call changed the world.
    changed: bool = false,
    /// While playing: how many of those changes were recorded as play-mode
    /// edits, which the Keep card offers back at Stop.
    kept: u32 = 0,
    /// The checkpoint's sha, or "" (nothing changed, playing, or none asked).
    commit: []const u8 = "",
    files_changed: u32 = 0,
    /// Why the checkpoint failed; the world has the change either way.
    checkpoint_error: ?Error = null,

    /// Free the answer (its arena).
    pub fn deinit(self: *ProjectToolResult) void {
        const child = self.arena.child_allocator;
        self.arena.deinit();
        child.destroy(self.arena);
        self.* = undefined;
    }
};

// ─── What the person always allows (docs/PRIVACY.md → "What you always allow") ─
//
// The person's own: `list_permissions`, `remove_permission`,
// `reset_permissions`, `add_permission` and `set_permission_bypass` are
// `forbidden_tool_names`. An Always allow is written by a click on the
// chat's approval card or by the person's own Add (Settings →
// Permissions, `zigame permissions add`), never by an agent.

/// One tool the person always allows in the open project.
pub const AlwaysAllowed = struct {
    /// The engine's name for it: `destroy`, `run_lua`, `project_spawn_wave`, `Bash`.
    tool: []const u8,
    /// A project tool's file digest (16 hex digits); "" for any other tool.
    digest: []const u8 = "",
    /// When it was allowed: Unix seconds, UTC (0 when unknown).
    allowed_at: i64 = 0,
    /// Allowed for every project, not only this one.
    all_projects: bool = false,
};

/// One tool the person always denies: refused with no card.
pub const AlwaysDenied = struct {
    /// The engine's name for it.
    tool: []const u8,
    /// When it was denied: Unix seconds, UTC (0 when unknown).
    denied_at: i64 = 0,
    /// Denied in every project, not only this one.
    all_projects: bool = false,
};

/// `list_permissions`' answer. Owns an arena; free with `deinit`.
pub const PermissionList = struct {
    arena: *std.heap.ArenaAllocator,
    /// The per-user file the answers live in; "" when this machine names no
    /// config folder (an Always allow then lasts one session).
    file: []const u8,
    /// This project's first, newest first; then every project's.
    tools: []const AlwaysAllowed,
    /// What the person always denies, this project's first.
    denied: []const AlwaysDenied = &.{},
    /// Every permission prompt is skipped in this project: the
    /// person's switch in the store, whatever the trust.
    bypass: bool = false,
    /// The open project is trusted (the switch is honoured only then).
    trusted: bool = true,

    /// Free the answer (its arena).
    pub fn deinit(self: *PermissionList) void {
        const child = self.arena.child_allocator;
        self.arena.deinit();
        child.destroy(self.arena);
        self.* = undefined;
    }
};

/// Which list.
pub const PermissionKind = enum { allow, deny };

/// **An Add or a Remove on one list**: `add_permission` /
/// `remove_permission`.
pub const PermissionRule = struct {
    /// Any CLI's name for the tool (`mcp__zigame__run_lua`, `run_lua`, `Bash`).
    tool: []const u8,
    kind: PermissionKind = .allow,
    /// Every project rather than the open one.
    all_projects: bool = false,
};

/// What an Add did.
pub const PermissionAdded = enum {
    /// It is on the list now.
    added,
    /// It already was.
    already,
    /// It cannot be on that list: the plan card, a question or the bridge
    /// (never remembered), a project tool for every project or by hand (its
    /// answer is for its file's digest: Always allow on its card), or not a
    /// tool name.
    refused,
};

/// What the switch answered.
pub const BypassAnswer = enum {
    /// Every prompt is skipped in this project now.
    on,
    /// Prompts ask again.
    off,
    /// Not turned on: the project is not trusted on this machine. Trust it
    /// first.
    untrusted,
};
