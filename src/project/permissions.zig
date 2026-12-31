//! **What the person always allows, per project** (docs/PRIVACY.md → "What you always allow"): the "Always allow" answers
//! the chat's approval card collected, remembered by the ENGINE, outside every
//! project, beside the trusted list (`editor/trusted_projects.zig`). One JSON
//! file per user: `%APPDATA%\zigame\permissions.json`,
//! `$XDG_CONFIG_HOME/zigame/permissions.json` or
//! `~/.config/zigame/permissions.json`.
//!
//! ```json
//! { "version": 1,
//!   "projects": [ { "path": "D:\\games\\MyGame",
//!                   "tools": [ { "tool": "destroy", "allowed_at": 1759000000 },
//!                              { "tool": "project_spawn_wave", "digest": "3f0c…", "allowed_at": 1759000100 } ] } ] }
//! ```
//!
//! Why here and not in the project: a cloned project cannot pre-grant
//! anything (the file is not in it), it works the same for Claude Code and
//! Codex (neither CLI's own rule store is used), and it works in a project
//! opened without trusting it, where Claude Code reads no project settings at
//! all (`--setting-sources user`).
//!
//! **A tool is named the way the engine names it**, whichever CLI asked:
//! `mcp__zigame__destroy` and `zigame__destroy` are both `destroy`
//! (`toolKey`); a CLI's own tool keeps its name (`Bash`, `Write`). **A project
//! tool (`project_<name>`) is remembered with the digest of the file that
//! registered it** (D32 ruling A): an edited tools file no longer matches, so
//! the card asks again — and a record without a digest never matches one.
//! The bridge itself, the plan card and a question are never remembered
//! (`never_remembered`), whatever the file says.
//!
//! Rules, all covered by `permissions_tests.zig`:
//!
//! - **A missing or corrupt file allows nothing**: one log line, and every
//!   tool asks. Never a crash.
//! - Paths compare the way `editor/recent.zig` compares them (case-insensitively
//!   on Windows, either separator).
//! - Writes are whole, and two zigames that write at the same moment both keep
//!   what they added (`util/whole_file.zig`).
//! - **A test build never touches the person's own file**: `filePath` answers
//!   null in one, unless `override_variable` names a file.
//!
//! Zero C dependencies; file access through the caller's `std.Io`. This layer
//! does not import the editor, so the config folder's rule and the path
//! comparison are restated here (as `package/signing.zig` does).
const std = @import("std");
const builtin = @import("builtin");

const Allocator = std.mem.Allocator;
const tool_table = @import("../ops/api/tool_table.zig");
const whole_file = @import("../util/whole_file.zig");
const log = @import("../util/log.zig").scoped(.permissions);
const is_windows = builtin.os.tag == .windows;

/// Bumped when the shape changes incompatibly.
pub const format_version: u32 = 1;
/// File name inside the per-user config directory.
pub const file_name = "permissions.json";
/// Largest file read.
pub const max_file_bytes: usize = 1 << 20;
/// Most projects kept; the oldest record falls off.
pub const max_projects: usize = 512;
/// Most tools remembered for one project; past it the oldest falls off.
pub const max_tools: usize = 256;
/// Longest tool name remembered.
pub const max_tool_name: usize = 128;
/// Directory name under the platform's config root (`editor/user_paths.zig`).
pub const app_dir_name = "zigame";

/// **`ZIGAME_PERMISSIONS=<file>`** points the engine at another file — how a
/// live drive tries "Always allow" without touching the person's own.
pub const override_variable = "ZIGAME_PERMISSIONS";

/// How the engine's own MCP server is named in a CLI's tool names: Claude Code
/// and Codex's hook say `mcp__zigame__destroy`, Codex's stream `zigame__destroy`.
pub const engine_prefixes = [_][]const u8{ "mcp__zigame__", "zigame__" };
/// A project tool's MCP name starts with this (`ops/api.project_tool_prefix`,
/// restated: of the ops contract this layer reads the table of tool names alone).
pub const project_tool_prefix = "project_";

/// **Never remembered, never answered from the file**: the approval bridge
/// itself (a model calling `approve` must not be able to harvest an "Always
/// allow"), the plan card (`ExitPlanMode`: approving
/// a plan opens the read-only gate, which only the person's click may do)
/// and a structured question (`AskUserQuestion`, and the engine's own
/// `ask_person` that every CLI asks through: an answer, not a permission).
pub const never_remembered = [_][]const u8{ "approve", "ExitPlanMode", "AskUserQuestion", "ask_person" };

/// **Asked every time**: no "Always allow", and skipping every prompt skips
/// none of them, though the person may always deny them. Replacing zigame
/// itself, or going back to the version before, closes the editor and
/// changes the program every project runs on; the update channel decides
/// which versions are offered to install; fetching another version
/// brings a program onto the machine (docs/PRIVACY.md).
pub const asked_every_time = [_][]const u8{ "apply_engine_update", "rollback_engine_update", "set_update_channel", "fetch_engine" };

fn askedEveryTime(key: []const u8) bool {
    for (asked_every_time) |name| {
        if (std.mem.eql(u8, key, name)) return true;
    }
    return false;
}

/// **What skipping every prompt lets run**, in the words every door
/// shows before it is turned on: the page's confirmation, `zigame
/// permissions <dir> bypass on`.
pub const bypass_warning = "Shell commands, file edits, downloads, the network, spending credits (Tripo) and publishing all run without asking, and Codex runs without its sandbox. Only what you always deny is still refused, and an Explain or plan turn still changes nothing.";

/// One remembered answer.
pub const Entry = struct {
    /// The engine's name for the tool (`toolKey`): `destroy`, `run_lua`,
    /// `project_spawn_wave`, `Bash`.
    tool: []const u8,
    /// A project tool's file digest (`digestText`, 16 hex digits); empty for
    /// every other tool.
    digest: []const u8 = "",
    /// Unix seconds, UTC; 0 when unknown.
    allowed_at: i64 = 0,
};

/// **One tool the person always denies**: the bridge refuses it with
/// no card and tells the agent why; it wins over any allow. By name only —
/// a project tool is denied at every digest of its file.
pub const Denial = struct {
    /// The engine's name for the tool (`toolKey`).
    tool: []const u8,
    /// Unix seconds, UTC; 0 when unknown.
    denied_at: i64 = 0,
};

/// One project's answers, newest first.
pub const ProjectRecord = struct {
    /// The canonical project root (what `Project.root` holds).
    path: []const u8,
    tools: []const Entry = &.{},
    /// What the person always denies here, newest first.
    denied: []const Denial = &.{},
    /// **Every permission prompt is skipped in this project**: the
    /// person's switch, off unless they turned it on; honoured only while
    /// the project is trusted.
    bypass: bool = false,
    /// When it was turned on: Unix seconds, UTC.
    bypass_at: i64 = 0,
};

/// **What the person answered for every project**: Always allow and
/// Always denied with "every project" ticked. Never a project tool's allow
/// (its answer is for one file), never the switch.
pub const AllProjects = struct {
    tools: []const Entry = &.{},
    denied: []const Denial = &.{},
};

/// The on-disk shape.
pub const File = struct {
    version: u32 = format_version,
    projects: []const ProjectRecord = &.{},
    all_projects: AllProjects = .{},
};

/// Which list an Add or a Remove is for.
pub const Scope = enum {
    /// This project only (D33's answer).
    project,
    /// Every project of this user's.
    all_projects,
};

/// Which of the two lists.
pub const Kind = enum { allow, deny };

/// What the store answers for one prompt. **Deny wins** over an allow
/// beside it; `ask` is the card.
pub const Answer = enum { ask, allow, deny };

/// What a card asked about, as the file remembers it.
pub const Key = struct {
    /// `toolKey` of the CLI's tool name.
    tool: []const u8,
    /// The digest of the file that registered a project tool; null for any
    /// other tool (and for a project tool the engine could not find, which
    /// then can be neither answered nor remembered).
    digest: ?u64 = null,

    /// The key for a tool name as a CLI sends it.
    pub fn of(tool_name: []const u8) Key {
        return .{ .tool = toolKey(tool_name) };
    }
};

/// **The engine's name for a tool a CLI asked about**: the engine server's
/// prefix of either CLI taken off (`mcp__zigame__destroy` → `destroy`); any
/// other name as it is (`Bash`, another server's `mcp__other__x`). A tool's old
/// name is its name of today, so an answer given before a rename still stands.
pub fn toolKey(tool_name: []const u8) []const u8 {
    for (engine_prefixes) |prefix| {
        if (std.mem.startsWith(u8, tool_name, prefix)) return tool_table.nameToday(tool_name[prefix.len..]);
    }
    return tool_table.nameToday(tool_name);
}

/// Whether `tool` (a `toolKey`) is a project tool.
pub fn isProjectTool(tool: []const u8) bool {
    return std.mem.startsWith(u8, tool, project_tool_prefix) and tool.len > project_tool_prefix.len;
}

/// Whether an "Always allow" for `key` may be remembered at all: a real
/// name, not one of `never_remembered`, and — for a project tool — with the
/// digest it is for.
pub fn isRememberable(key: Key) bool {
    if (key.tool.len == 0 or key.tool.len > max_tool_name) return false;
    for (key.tool) |byte| {
        if (byte < 0x20 or byte == 0x7f) return false;
    }
    for (never_remembered) |name| {
        if (std.mem.eql(u8, key.tool, name)) return false;
    }
    if (askedEveryTime(key.tool)) return false;
    if (isProjectTool(key.tool) and key.digest == null) return false;
    return true;
}

/// Whether `tool` (any CLI's name) may be on an Always denied list: a
/// real name, not one of `never_remembered` — the plan card and a question
/// are the person's to answer, and the bridge is never one of the lists.
/// A project tool is denied by name, so it needs no digest.
pub fn isDeniable(tool: []const u8) bool {
    const key = toolKey(tool);
    if (key.len == 0 or key.len > max_tool_name) return false;
    for (key) |byte| {
        if (byte < 0x20 or byte == 0x7f) return false;
    }
    for (never_remembered) |name| {
        if (std.mem.eql(u8, key, name)) return false;
    }
    return true;
}

/// **Whether skipping every prompt may answer a prompt for `tool`**:
/// every tool but `never_remembered` — the plan card stays the person's
/// click (an Explain or plan turn stays read-only), a question stays a
/// question, and the bridge never approves itself — and
/// `asked_every_time`.
pub fn skippable(tool: []const u8) bool {
    return isDeniable(tool) and !askedEveryTime(toolKey(tool));
}

/// A tool whose call changes nothing when one of its arguments says so.
pub const DryRun = struct {
    /// The engine's name for the tool (`toolKey`).
    tool: []const u8,
    /// The boolean argument that, when true, makes the call only look.
    argument: []const u8,
};

/// **The calls that only look, of tools that otherwise ask.** A row is added
/// only with a test that the call leaves every file of the project and its
/// git as they were (`merge_lane`: `ops/merge_files_tests.zig`). What is not
/// here, and why: `make_sound` and `make_music` with `preview` never ask
/// (`agent/api.auto_approved_mutators`); `bench` without `write_baseline`
/// still plays the game's code; `blender_run` without `save` still runs a
/// script that can do anything.
pub const dry_runs = [_]DryRun{
    .{ .tool = "merge_lane", .argument = "plan" },
};

/// **Whether this one call only looks** (docs/PRIVACY.md → "What you always
/// allow"), judged from the arguments the CLI is about to run it with, never
/// from what the model says of it: the engine's own tool under the engine's
/// prefix, and its argument there once, as the JSON `true`. Anything else is
/// no dry run, so the prompt goes the usual way: `"true"`, `1`, `false` or
/// `null`, the name twice (the handler and this must read the same one; the
/// parser refuses both), arguments that are not an object, no memory left.
pub fn isDryRun(allocator: Allocator, tool_name: []const u8, input_json: []const u8) bool {
    const tool = toolKey(tool_name);
    // `toolKey` keeps a name without the engine's prefix: another server's.
    if (tool.len == tool_name.len) return false;
    const argument = for (dry_runs) |one| {
        if (std.mem.eql(u8, one.tool, tool)) break one.argument;
    } else return false;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const input = std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), input_json, .{ .duplicate_field_behavior = .@"error" }) catch return false;
    if (input != .object) return false;
    const value = input.object.get(argument) orelse return false;
    return value == .bool and value.bool;
}

/// A project tool's digest as the file writes it: 16 lowercase hex digits.
pub fn digestText(buffer: *[16]u8, digest: u64) []const u8 {
    return std.fmt.bufPrint(buffer, "{x:0>16}", .{digest}) catch unreachable;
}

/// Two project roots are the same project: Windows paths compare
/// case-insensitively and either separator counts (`editor/recent.samePath`,
/// restated).
pub fn samePath(left: []const u8, right: []const u8) bool {
    const trimmed_left = std.mem.trimEnd(u8, left, "/\\");
    const trimmed_right = std.mem.trimEnd(u8, right, "/\\");
    if (trimmed_left.len != trimmed_right.len) return false;
    for (trimmed_left, trimmed_right) |left_byte, right_byte| {
        if (normalizeByte(left_byte) != normalizeByte(right_byte)) return false;
    }
    return true;
}

/// What `path` says behind `folder` ("" for the folder itself); null for a
/// path that is not in it.
pub fn below(folder: []const u8, path: []const u8) ?[]const u8 {
    const bare = std.mem.trimEnd(u8, folder, "/\\");
    if (path.len < bare.len or !samePath(path[0..bare.len], bare)) return null;
    const rest = path[bare.len..];
    return if (rest.len == 0 or std.fs.path.isSep(rest[0])) rest else null;
}

fn normalizeByte(byte: u8) u8 {
    if (!is_windows) return byte;
    if (byte == '/') return '\\';
    return std.ascii.toLower(byte);
}

/// The whole file in memory, owning its strings; free with `deinit`.
pub const Store = struct {
    allocator: Allocator,
    arena: std.heap.ArenaAllocator,
    /// Newest first.
    projects: std.ArrayList(Project) = .empty,
    /// What the person answered for every project; its `path` is "".
    everywhere: Project = .{ .path = "" },

    const Project = struct {
        path: []const u8,
        /// Newest first.
        tools: std.ArrayList(Entry) = .empty,
        /// Newest first.
        denied: std.ArrayList(Denial) = .empty,
        /// The switch; never set on `everywhere`.
        bypass: bool = false,
        bypass_at: i64 = 0,

        fn deinit(self: *Project, allocator: Allocator) void {
            self.tools.deinit(allocator);
            self.denied.deinit(allocator);
        }

        fn empty(self: *const Project) bool {
            return self.tools.items.len == 0 and self.denied.items.len == 0 and !self.bypass;
        }
    };

    pub fn init(allocator: Allocator) Store {
        return .{ .allocator = allocator, .arena = std.heap.ArenaAllocator.init(allocator) };
    }

    pub fn deinit(self: *Store) void {
        for (self.projects.items) |*project| project.deinit(self.allocator);
        self.projects.deinit(self.allocator);
        self.everywhere.deinit(self.allocator);
        self.arena.deinit();
        self.* = undefined;
    }

    fn find(self: *Store, root: []const u8) ?*Project {
        for (self.projects.items) |*project| {
            if (samePath(project.path, root)) return project;
        }
        return null;
    }

    fn findConst(self: *const Store, root: []const u8) ?*const Project {
        for (self.projects.items) |*project| {
            if (samePath(project.path, root)) return project;
        }
        return null;
    }

    /// The record an Add for `scope` writes to, made when missing.
    fn recordFor(self: *Store, root: []const u8, scope: Scope) Allocator.Error!*Project {
        if (scope == .all_projects) return &self.everywhere;
        if (self.find(root)) |project| return project;
        try self.projects.insert(self.allocator, 0, .{ .path = try self.arena.allocator().dupe(u8, root) });
        while (self.projects.items.len > max_projects) {
            var dropped = self.projects.pop().?;
            dropped.deinit(self.allocator);
        }
        return &self.projects.items[0];
    }

    /// The record a Remove for `scope` reads, or null.
    fn existingFor(self: *Store, root: []const u8, scope: Scope) ?*Project {
        return if (scope == .all_projects) &self.everywhere else self.find(root);
    }

    /// Every answer remembered for the project at `root`, newest first
    /// ("" is the every-project list).
    pub fn toolsOf(self: *const Store, root: []const u8) []const Entry {
        if (root.len == 0) return self.everywhere.tools.items;
        const project = self.findConst(root) orelse return &.{};
        return project.tools.items;
    }

    /// Every tool the person always denies in the project at `root`, newest
    /// first ("" is the every-project list).
    pub fn deniedOf(self: *const Store, root: []const u8) []const Denial {
        if (root.len == 0) return self.everywhere.denied.items;
        const project = self.findConst(root) orelse return &.{};
        return project.denied.items;
    }

    /// **Whether the person always allows `key` in the project at `root`**:
    /// that project's list or the every-project list, and never a tool they
    /// always deny there. Never for a `never_remembered` name; a project tool
    /// only for the very digest it was allowed at, and only in its project.
    pub fn allows(self: *const Store, root: []const u8, key: Key) bool {
        return self.decide(root, key) == .allow;
    }

    /// **Whether the person always denies `tool` in the project at `root`**
    /// (that project's list or every project's), by name.
    pub fn denies(self: *const Store, root: []const u8, tool: []const u8) bool {
        if (!isDeniable(tool)) return false;
        const name = toolKey(tool);
        if (listed(self.everywhere.denied.items, name)) return true;
        const project = self.findConst(root) orelse return false;
        return listed(project.denied.items, name);
    }

    /// **What the store answers for one prompt**: `deny` when the person
    /// always denies the tool here (it wins), `allow` when they always allow
    /// it, else `ask` (the card).
    pub fn decide(self: *const Store, root: []const u8, key: Key) Answer {
        if (self.denies(root, key.tool)) return .deny;
        if (!isRememberable(key)) return .ask;
        if (allowedIn(self.everywhere.tools.items, key)) return .allow;
        const project = self.findConst(root) orelse return .ask;
        return if (allowedIn(project.tools.items, key)) .allow else .ask;
    }

    /// **Whether every prompt is skipped in the project at `root`**:
    /// the person's switch. The caller still checks the project is trusted.
    pub fn bypass(self: *const Store, root: []const u8) bool {
        const project = self.findConst(root) orelse return false;
        return project.bypass;
    }

    fn listed(denied: []const Denial, name: []const u8) bool {
        for (denied) |entry| {
            if (std.mem.eql(u8, entry.tool, name)) return true;
        }
        return false;
    }

    fn allowedIn(entries: []const Entry, key: Key) bool {
        for (entries) |entry| {
            if (!std.mem.eql(u8, entry.tool, key.tool)) continue;
            if (!isProjectTool(key.tool)) return true;
            var buffer: [16]u8 = undefined;
            if (entry.digest.len > 0 and std.mem.eql(u8, entry.digest, digestText(&buffer, key.digest.?))) return true;
        }
        return false;
    }

    /// Remember an "Always allow" for `key` in the project at `root`, as of
    /// `now`, replacing an older answer for the same tool (a project tool's
    /// older digest included). `error.NotRememberable` for a key
    /// `isRememberable` refuses.
    pub fn allow(self: *Store, root: []const u8, key: Key, now: i64) (Allocator.Error || error{NotRememberable})!void {
        return self.allowIn(root, key, now, .project);
    }

    /// `allow` for `scope`: for every project too — never a project
    /// tool, whose answer is for one project's file.
    pub fn allowIn(self: *Store, root: []const u8, key: Key, now: i64, scope: Scope) (Allocator.Error || error{NotRememberable})!void {
        if (!isRememberable(key)) return error.NotRememberable;
        if (scope == .all_projects and isProjectTool(key.tool)) return error.NotRememberable;
        const arena = self.arena.allocator();
        const project = try self.recordFor(root, scope);
        _ = removeTool(project, key.tool);
        var buffer: [16]u8 = undefined;
        const entry: Entry = .{
            .tool = try arena.dupe(u8, key.tool),
            .digest = if (key.digest) |digest| try arena.dupe(u8, digestText(&buffer, digest)) else "",
            .allowed_at = now,
        };
        try project.tools.insert(self.allocator, 0, entry);
        while (project.tools.items.len > max_tools) _ = project.tools.pop();
    }

    /// **Always deny `tool`** (any CLI's name) for `scope`, as of `now`.
    /// Whether it was new. `error.NotRememberable` for a name
    /// `isDeniable` refuses.
    pub fn deny(self: *Store, root: []const u8, tool: []const u8, now: i64, scope: Scope) (Allocator.Error || error{NotRememberable})!bool {
        if (!isDeniable(tool)) return error.NotRememberable;
        const name = toolKey(tool);
        const project = try self.recordFor(root, scope);
        const was_there = removeDenial(project, name);
        try project.denied.insert(self.allocator, 0, .{ .tool = try self.arena.allocator().dupe(u8, name), .denied_at = now });
        while (project.denied.items.len > max_tools) _ = project.denied.pop();
        return !was_there;
    }

    /// Turn the switch on or off for the project at `root`.
    pub fn setBypass(self: *Store, root: []const u8, on: bool, now: i64) Allocator.Error!void {
        if (!on) {
            const project = self.find(root) orelse return;
            project.bypass = false;
            project.bypass_at = 0;
            if (project.empty()) _ = self.dropProject(root);
            return;
        }
        const project = try self.recordFor(root, .project);
        project.bypass = true;
        project.bypass_at = now;
    }

    /// Forget `tool` (a `toolKey`) in the project at `root`; whether it was there.
    pub fn revoke(self: *Store, root: []const u8, tool: []const u8) bool {
        return self.forgetRule(root, tool, .allow, .project);
    }

    /// Take `tool` (any CLI's name) off one list; whether it was there.
    pub fn forgetRule(self: *Store, root: []const u8, tool: []const u8, kind: Kind, scope: Scope) bool {
        const project = self.existingFor(root, scope) orelse return false;
        const name = toolKey(tool);
        const removed = switch (kind) {
            .allow => removeTool(project, name),
            .deny => removeDenial(project, name),
        };
        if (scope == .project and project.empty()) _ = self.dropProject(root);
        return removed;
    }

    /// Forget everything the project at `root` always allowed ("Ask again
    /// for everything"); how many answers that was. Its denied list and the
    /// switch stay: neither is an allow.
    pub fn reset(self: *Store, root: []const u8) usize {
        const project = self.find(root) orelse return 0;
        const count = project.tools.items.len;
        project.tools.clearRetainingCapacity();
        if (project.empty()) _ = self.dropProject(root);
        return count;
    }

    fn dropProject(self: *Store, root: []const u8) bool {
        for (self.projects.items, 0..) |*project, index| {
            if (!samePath(project.path, root)) continue;
            project.deinit(self.allocator);
            _ = self.projects.orderedRemove(index);
            return true;
        }
        return false;
    }

    fn removeTool(project: *Project, tool: []const u8) bool {
        var removed = false;
        var index: usize = 0;
        while (index < project.tools.items.len) {
            if (std.mem.eql(u8, project.tools.items[index].tool, tool)) {
                _ = project.tools.orderedRemove(index);
                removed = true;
                continue;
            }
            index += 1;
        }
        return removed;
    }

    fn removeDenial(project: *Project, tool: []const u8) bool {
        var removed = false;
        var index: usize = 0;
        while (index < project.denied.items.len) {
            if (std.mem.eql(u8, project.denied.items[index].tool, tool)) {
                _ = project.denied.orderedRemove(index);
                removed = true;
                continue;
            }
            index += 1;
        }
        return removed;
    }

    /// The JSON written to disk. Caller frees.
    pub fn encode(self: *const Store, allocator: Allocator) ![]u8 {
        var records: std.ArrayList(ProjectRecord) = .empty;
        defer records.deinit(allocator);
        for (self.projects.items) |project| {
            try records.append(allocator, .{
                .path = project.path,
                .tools = project.tools.items,
                .denied = project.denied.items,
                .bypass = project.bypass,
                .bypass_at = project.bypass_at,
            });
        }
        const file: File = .{
            .projects = records.items,
            .all_projects = .{ .tools = self.everywhere.tools.items, .denied = self.everywhere.denied.items },
        };
        const json = try std.json.Stringify.valueAlloc(allocator, file, .{ .whitespace = .indent_2 });
        defer allocator.free(json);
        return std.mem.concat(allocator, u8, &.{ json, "\n" });
    }
};

/// Parse a file; anything unreadable is an empty store (every tool asks),
/// with one log line. A record that could match something it was never
/// allowed for — no path, no tool, a project tool without a digest, a name
/// that could not be remembered — is left out.
pub fn decode(allocator: Allocator, bytes: []const u8) Store {
    var store = Store.init(allocator);
    const parsed = std.json.parseFromSlice(File, allocator, bytes, .{ .ignore_unknown_fields = true }) catch |err| {
        log.warn("{s}: unreadable ({s}); nothing is always allowed until it is written again", .{ file_name, @errorName(err) });
        return store;
    };
    defer parsed.deinit();
    const arena = store.arena.allocator();
    for (parsed.value.projects) |record| {
        if (record.path.len == 0) continue;
        if (store.projects.items.len >= max_projects) break;
        if (store.findConst(record.path) != null) continue;
        var project: Store.Project = .{ .path = arena.dupe(u8, record.path) catch break };
        readEntries(allocator, arena, &project, record.tools, record.denied, true) catch {
            project.deinit(allocator);
            break;
        };
        project.bypass = record.bypass;
        project.bypass_at = if (record.bypass) record.bypass_at else 0;
        if (project.empty()) {
            project.deinit(allocator);
            continue;
        }
        store.projects.append(allocator, project) catch {
            project.deinit(allocator);
            break;
        };
    }
    readEntries(allocator, arena, &store.everywhere, parsed.value.all_projects.tools, parsed.value.all_projects.denied, false) catch {};
    return store;
}

/// The records of one list worth keeping: an allow `isRememberable` keeps
/// (a project tool only with its digest, and only in its own project), a
/// deny `isDeniable` keeps.
fn readEntries(allocator: Allocator, arena: Allocator, project: *Store.Project, tools: []const Entry, denied: []const Denial, project_tools: bool) Allocator.Error!void {
    for (tools) |entry| {
        if (project.tools.items.len >= max_tools) break;
        if (isProjectTool(entry.tool) and (!project_tools or !isDigestText(entry.digest))) continue;
        const tool = tool_table.nameToday(entry.tool);
        const key: Key = .{ .tool = tool, .digest = if (isProjectTool(tool)) 0 else null };
        if (!isRememberable(key)) continue;
        try project.tools.append(allocator, .{
            .tool = try arena.dupe(u8, tool),
            .digest = if (isProjectTool(entry.tool)) try arena.dupe(u8, entry.digest) else "",
            .allowed_at = entry.allowed_at,
        });
    }
    for (denied) |entry| {
        if (project.denied.items.len >= max_tools) break;
        if (!isDeniable(entry.tool)) continue;
        try project.denied.append(allocator, .{ .tool = try arena.dupe(u8, toolKey(entry.tool)), .denied_at = entry.denied_at });
    }
}

fn isDigestText(text: []const u8) bool {
    if (text.len != 16) return false;
    for (text) |byte| {
        if (!std.ascii.isDigit(byte) and !(byte >= 'a' and byte <= 'f')) return false;
    }
    return true;
}

/// Read the store at `path`. Missing reads as empty; unreadable or corrupt
/// as empty with a log line.
pub fn loadFile(allocator: Allocator, io: std.Io, path: []const u8) Store {
    return loadToChange(allocator, io, path) catch |err| {
        log.warn("{s} not read ({s}); nothing is always allowed", .{ path, @errorName(err) });
        return Store.init(allocator);
    };
}

/// `loadFile` for one that is written back: a store that is there and cannot be
/// read now is an error, so an empty one never takes its place.
fn loadToChange(allocator: Allocator, io: std.Io, path: []const u8) !Store {
    const read = whole_file.read(allocator, io, path, max_file_bytes) catch |err| switch (err) {
        error.StreamTooLong => null, // No store of ours.
        else => return err,
    };
    const bytes = read orelse return Store.init(allocator);
    defer allocator.free(bytes);
    return decode(allocator, bytes);
}

/// The store in the file at `path`, to change and write back in this program's
/// turn: what another one allowed or denied until then stays in it.
const Change = struct {
    turn: whole_file.Turn,
    store: Store,

    fn begin(allocator: Allocator, io: std.Io, path: []const u8) !Change {
        return beginIn(try .take(io, path), allocator, io, path);
    }

    fn beginIn(turn: whole_file.Turn, allocator: Allocator, io: std.Io, path: []const u8) !Change {
        var held = turn;
        errdefer held.end(io);
        return .{ .turn = held, .store = try loadToChange(allocator, io, path) };
    }

    fn end(self: *Change, io: std.Io) void {
        self.store.deinit();
        self.turn.end(io);
    }
};

/// **How many times this process has written a store**: a running
/// agent compares it with what it last saw, so a change made in the editor —
/// an Add, a deny, the switch — reaches the CLI it started without reading
/// the file every frame. Another process's change is seen at the next spawn
/// and by the bridge at the next prompt.
var saves: std.atomic.Value(u32) = .init(0);

/// The current `saves` count.
pub fn generation() u32 {
    return saves.load(.acquire);
}

/// Write the store to `path` whole, creating its folder.
pub fn saveFile(store: *const Store, allocator: Allocator, io: std.Io, path: []const u8) !void {
    const json = try store.encode(allocator);
    defer allocator.free(json);
    if (std.fs.path.dirname(path)) |parent| try std.Io.Dir.cwd().createDirPath(io, parent);
    try whole_file.replace(io, path, json, .{});
    _ = saves.fetchAdd(1, .acq_rel);
}

// ─── Over a path: what the bridge, the card, the ops and the CLI call ───────

/// Whether the file at `file` always allows `key` in the project at `root`
/// (null: no file — nothing is). Never a tool the person always denies.
pub fn allowsIn(allocator: Allocator, io: std.Io, file: ?[]const u8, root: []const u8, key: Key) bool {
    return decideIn(allocator, io, file, root, key) == .allow;
}

/// **What the file at `file` answers for `key`** in the project at `root`:
/// deny wins, then allow, else ask. One read.
pub fn decideIn(allocator: Allocator, io: std.Io, file: ?[]const u8, root: []const u8, key: Key) Answer {
    const path = file orelse return .ask;
    if (!isRememberable(key) and !isDeniable(key.tool)) return .ask;
    var store = loadFile(allocator, io, path);
    defer store.deinit();
    return store.decide(root, key);
}

/// Whether the file at `file` always denies `tool` in the project at `root`.
pub fn deniesIn(allocator: Allocator, io: std.Io, file: ?[]const u8, root: []const u8, tool: []const u8) bool {
    const path = file orelse return false;
    if (!isDeniable(tool)) return false;
    var store = loadFile(allocator, io, path);
    defer store.deinit();
    return store.denies(root, tool);
}

/// Whether the switch is on for the project at `root` in the file at
/// `file` (null: no file — never). The caller still checks trust.
pub fn bypassIn(allocator: Allocator, io: std.Io, file: ?[]const u8, root: []const u8) bool {
    const path = file orelse return false;
    var store = loadFile(allocator, io, path);
    defer store.deinit();
    return store.bypass(root);
}

/// **What an agent CLI is started with**: whether every prompt is
/// skipped, and every tool the person always denies in the project (its own
/// list and every project's), by the engine's name. Owns `denied`; free with
/// `deinit`.
pub const Policy = struct {
    bypass: bool = false,
    denied: [][]u8 = &.{},

    pub fn deinit(self: *Policy, allocator: Allocator) void {
        for (self.denied) |name| allocator.free(name);
        allocator.free(self.denied);
        self.* = .{};
    }

    /// Whether `tool` (any CLI's name) is denied.
    pub fn denies(self: *const Policy, tool: []const u8) bool {
        const name = toolKey(tool);
        for (self.denied) |entry| {
            if (std.mem.eql(u8, entry, name)) return true;
        }
        return false;
    }

    /// What tells two policies apart: a running CLI started with one is
    /// restarted when the store's says another.
    pub fn signature(self: *const Policy) u64 {
        var hash = std.hash.Wyhash.init(0);
        hash.update(if (self.bypass) "on" else "off");
        for (self.denied) |name| {
            hash.update(name);
            hash.update("\x00");
        }
        return hash.final();
    }
};

/// The `Policy` the file at `file` gives the project at `root`. Nothing
/// readable (or no memory) is the default: prompts on, nothing denied.
pub fn policyIn(allocator: Allocator, io: std.Io, file: ?[]const u8, root: []const u8) Policy {
    const path = file orelse return .{};
    var store = loadFile(allocator, io, path);
    defer store.deinit();
    return policyOf(allocator, &store, root);
}

/// `policyIn` over a store already read.
pub fn policyOf(allocator: Allocator, store: *const Store, root: []const u8) Policy {
    var names: std.ArrayList([]u8) = .empty;
    errdefer {
        for (names.items) |name| allocator.free(name);
        names.deinit(allocator);
    }
    const lists = [_][]const Denial{ store.deniedOf(root), store.deniedOf("") };
    for (lists) |list| for (list) |entry| {
        var seen = false;
        for (names.items) |name| seen = seen or std.mem.eql(u8, name, entry.tool);
        if (seen) continue;
        const copy = allocator.dupe(u8, entry.tool) catch break;
        names.append(allocator, copy) catch {
            allocator.free(copy);
            break;
        };
    };
    std.mem.sort([]u8, names.items, {}, lessThan);
    const owned = names.toOwnedSlice(allocator) catch {
        for (names.items) |name| allocator.free(name);
        names.deinit(allocator);
        return .{ .bypass = store.bypass(root) };
    };
    return .{ .bypass = store.bypass(root), .denied = owned };
}

fn lessThan(_: void, left: []u8, right: []u8) bool {
    return std.mem.lessThan(u8, left, right);
}

/// Record an "Always allow" for `key` in the project at `root` in the file at
/// `file`. Failures are logged and answered false: the card asks again next
/// time, which is the safe way round.
pub fn remember(allocator: Allocator, io: std.Io, file: ?[]const u8, root: []const u8, key: Key) bool {
    return rememberIn(allocator, io, file, root, key, .project);
}

/// `remember` for `scope`: Settings' and `zigame permissions add`'s
/// Add, which may be for every project.
pub fn rememberIn(allocator: Allocator, io: std.Io, file: ?[]const u8, root: []const u8, key: Key, scope: Scope) bool {
    const path = file orelse {
        log.info("no per-user config directory; {s} is allowed for this session only", .{key.tool});
        return false;
    };
    var changing = Change.begin(allocator, io, path) catch |err| {
        log.warn("{s} not read ({s}); {s} will ask again", .{ path, @errorName(err), key.tool });
        return false;
    };
    defer changing.end(io);
    changing.store.allowIn(root, key, nowSeconds(io), scope) catch |err| {
        log.warn("\"always allow {s}\" not recorded ({s})", .{ key.tool, @errorName(err) });
        return false;
    };
    saveFile(&changing.store, allocator, io, path) catch |err| {
        log.warn("{s} not written ({s}); {s} will ask again", .{ path, @errorName(err), key.tool });
        return false;
    };
    return true;
}

/// **Always deny `tool`** for `scope` in the file at `file`; whether it
/// was new. The person's door only (Settings, `zigame permissions deny`, `/deny_permission`).
pub fn denyIn(allocator: Allocator, io: std.Io, file: []const u8, root: []const u8, tool: []const u8, scope: Scope) !bool {
    var changing: Change = try .begin(allocator, io, file);
    defer changing.end(io);
    const added = try changing.store.deny(root, tool, nowSeconds(io), scope);
    try saveFile(&changing.store, allocator, io, file);
    return added;
}

/// Turn the switch on or off for the project at `root` in the file at
/// `file`. The person's door only; the caller has checked trust.
pub fn setBypassIn(allocator: Allocator, io: std.Io, file: []const u8, root: []const u8, on: bool) !void {
    var changing: Change = try .begin(allocator, io, file);
    return setBypassOf(&changing, allocator, io, file, root, on);
}

/// `setBypassIn` for who comes again on a later frame: it waits for nobody who is writing.
pub fn setBypassNow(allocator: Allocator, io: std.Io, file: []const u8, root: []const u8, on: bool) !void {
    var changing: Change = try .beginIn(try .takeNow(io, file), allocator, io, file);
    return setBypassOf(&changing, allocator, io, file, root, on);
}

fn setBypassOf(changing: *Change, allocator: Allocator, io: std.Io, file: []const u8, root: []const u8, on: bool) !void {
    defer changing.end(io);
    try changing.store.setBypass(root, on, nowSeconds(io));
    try saveFile(&changing.store, allocator, io, file);
}

/// Forget `tool` in the project at `root` in the file at `file`; whether it
/// was there. The person's door only (Settings, `zigame permissions rm`).
pub fn forget(allocator: Allocator, io: std.Io, file: []const u8, root: []const u8, tool: []const u8) !bool {
    return forgetRule(allocator, io, file, root, tool, .allow, .project);
}

/// Take `tool` off one list in the file at `file`; whether it was there.
pub fn forgetRule(allocator: Allocator, io: std.Io, file: []const u8, root: []const u8, tool: []const u8, kind: Kind, scope: Scope) !bool {
    var changing: Change = try .begin(allocator, io, file);
    defer changing.end(io);
    if (!changing.store.forgetRule(root, tool, kind, scope)) return false;
    try saveFile(&changing.store, allocator, io, file);
    return true;
}

/// Forget everything the project at `root` always allows; how many answers
/// that was. The person's door only ("Ask again for everything", `zigame
/// permissions reset`).
pub fn forgetAll(allocator: Allocator, io: std.Io, file: []const u8, root: []const u8) !usize {
    var changing: Change = try .begin(allocator, io, file);
    defer changing.end(io);
    const count = changing.store.reset(root);
    if (count == 0) return 0;
    try saveFile(&changing.store, allocator, io, file);
    return count;
}

/// Unix seconds, UTC.
pub fn nowSeconds(io: std.Io) i64 {
    return @divFloor(std.Io.Timestamp.now(io, .real).toMilliseconds(), 1000);
}

// ─── Where the file lives ────────────────────────────────────────────────────

/// The environment the location is read from; `null` fields are unset.
pub const LocationEnv = struct {
    /// `APPDATA` (Windows).
    app_data: ?[]const u8 = null,
    /// `USERPROFILE` (Windows) or `HOME` (POSIX).
    home: ?[]const u8 = null,
    /// `XDG_CONFIG_HOME` (POSIX).
    xdg_config_home: ?[]const u8 = null,
};

/// `<config dir>/zigame/permissions.json`, or null when the environment names
/// no home at all. Caller frees.
pub fn defaultPathWith(allocator: Allocator, env: LocationEnv) ?[]u8 {
    if (is_windows) {
        if (nonEmpty(env.app_data)) |app_data| return join(allocator, &.{ app_data, app_dir_name, file_name });
        if (nonEmpty(env.home)) |home| return join(allocator, &.{ home, "AppData", "Roaming", app_dir_name, file_name });
        return null;
    }
    if (nonEmpty(env.xdg_config_home)) |xdg| return join(allocator, &.{ xdg, app_dir_name, file_name });
    if (nonEmpty(env.home)) |home| return join(allocator, &.{ home, ".config", app_dir_name, file_name });
    return null;
}

/// This user's file: `override_variable` when set, else the per-user config
/// directory. **Null in a test build without the override**, so no test ever
/// reads or writes the person's own answers; null too when the machine names
/// no config directory (then an "Always allow" lasts the session). Caller frees.
pub fn filePath(allocator: Allocator) ?[]u8 {
    var environ = readEnviron(allocator) orelse return null;
    defer environ.deinit();
    if (environ.get(override_variable)) |requested| {
        if (requested.len > 0) return allocator.dupe(u8, requested) catch null;
    }
    if (builtin.is_test) return null;
    return defaultPathWith(allocator, .{
        .app_data = environ.get("APPDATA"),
        .home = environ.get(if (is_windows) "USERPROFILE" else "HOME"),
        .xdg_config_home = environ.get("XDG_CONFIG_HOME"),
    });
}

/// The process environment as a map (free it with `deinit`), or null when it
/// cannot be read.
pub fn readEnviron(allocator: Allocator) ?std.process.Environ.Map {
    return processEnviron().createMap(allocator) catch null;
}

/// The process environment as library code can reach it: the PEB on Windows,
/// libc's `environ` when linked, otherwise empty.
fn processEnviron() std.process.Environ {
    if (is_windows) return .{ .block = .global };
    if (builtin.link_libc) {
        var count: usize = 0;
        while (std.c.environ[count] != null) : (count += 1) {}
        const slice: [:null]const ?[*:0]const u8 = @ptrCast(std.c.environ[0..count :null]);
        return .{ .block = .{ .slice = slice } };
    }
    return .empty;
}

fn nonEmpty(value: ?[]const u8) ?[]const u8 {
    const text = value orelse return null;
    return if (text.len == 0) null else text;
}

fn join(allocator: Allocator, parts: []const []const u8) ?[]u8 {
    return std.fs.path.join(allocator, parts) catch null;
}

test {
    _ = @import("permissions_tests.zig");
}
