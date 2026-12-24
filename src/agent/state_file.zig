//! **A project's agent state on disk** (`.zigame/agent.json` and the
//! per-provider `.zigame/agent-<provider>.json`, git-ignored with the rest of
//! `.zigame/`), and **the person's model and effort choice** in it.
//!
//! The editor's `AgentSession` keeps the conversation's id, the model the CLI
//! reported and the cost total here. The choice — which model and which
//! reasoning effort the next spawn passes — is written by one function,
//! `writeChoice`, behind every door (the picker's click, `zigame agent-model`,
//! the `set_agent_model` tool), and read back at every spawn. A write in this
//! process bumps `generation`, which the editor follows every frame
//! (`AgentSession.followChoice`): an idle CLI is restarted on its own
//! conversation with the new choice.
//!
//! **Each of the person's accounts (`accounts.zig`) keeps its own conversation** and its own
//! choice, in `.zigame/agent-<id>.json`. While one of them is in use, `agent.json` names it
//! and holds nothing else of its: a zigame that knows no accounts goes on with the usual
//! agent's conversation, never with one that agent does not have.
const std = @import("std");
const account_mod = @import("account.zig");
const accounts = @import("accounts.zig");
const api = @import("api.zig");
const models = @import("models.zig");
const project_mod = @import("../project/project.zig");
const Project = project_mod.Project;

const Allocator = std.mem.Allocator;
const log = @import("../util/log.zig").scoped(.agent);

/// The active provider's state, git-ignored with the rest of `.zigame/`.
pub const state_file = ".zigame/agent.json";

/// Largest state file read back.
pub const max_state_bytes = 16 * 1024;

/// What `.zigame/agent.json` holds. `provider` is what stops a resume from
/// crossing providers.
pub const State = struct {
    session_id: ?[]const u8 = null,
    provider: []const u8 = "claude",
    /// The model the CLI last REPORTED (`init`).
    model: ?[]const u8 = null,
    /// The model the person PICKED (`--model` / `-m`); null is the CLI's own
    /// default. Per provider, like everything here.
    model_choice: ?[]const u8 = null,
    /// The reasoning effort the person picked (`--effort`, Codex's
    /// `model_reasoning_effort`); null is the CLI's own.
    effort_choice: ?[]const u8 = null,
    /// The conversation's running cost total (USD) the last `result` of
    /// `session_id` carried — what a resume measures the next turn's cost
    /// from (`turn_usage.Meter`). Null when never seen.
    cost_usd: ?f64 = null,
    /// **Whose conversation it is** (`accounts.zig`), by id; null is the agent as it is
    /// found, like every file from before there were accounts.
    account: ?[]const u8 = null,
};

/// **Whose conversation `project` has with `provider`**, as its own files say
/// (`accounts.Book.choiceFor`). In `arena`.
pub fn conversationIn(arena: Allocator, project: *const Project, provider: api.Provider) accounts.Conversation {
    if (stateAt(arena, project, state_file, provider)) |active| {
        if (accountOf(active, provider)) |id| return .{ .of = id };
        if (active.session_id != null) return .usual;
    }
    var buffer: [path_len]u8 = undefined;
    const own = stateAt(arena, project, statePath(&buffer, provider, null), provider) orelse return .none;
    return if (own.session_id != null) .usual else .none;
}

/// What `path` holds of `provider`'s, in `arena`.
fn stateAt(arena: Allocator, project: *const Project, path: []const u8, provider: api.Provider) ?State {
    const bytes = project.readFile(arena, path, max_state_bytes) catch return null;
    const state = std.json.parseFromSliceLeaky(State, arena, bytes, .{ .ignore_unknown_fields = true }) catch return null;
    return if (std.mem.eql(u8, state.provider, providerName(provider))) state else null;
}

/// The account `state` is of, by id; null is the usual one. An id that is none of zigame's
/// own is nobody's.
pub fn accountOf(state: State, provider: api.Provider) ?[]const u8 {
    const id = state.account orelse return null;
    return if (account_mod.isUsualId(provider, id)) null else id;
}

/// The id of the account `project`'s files say is in use with `provider`, in `arena`; null
/// is the usual one. What a door without an editor's session goes by.
pub fn activeAccount(arena: Allocator, project: *const Project, provider: api.Provider) ?[]const u8 {
    const active = stateAt(arena, project, state_file, provider) orelse return null;
    const id = accountOf(active, provider) orelse return null;
    return if (account_mod.isIdSafe(id)) id else null;
}

/// The `provider` spelling used in `agent.json` and `project.json`.
pub fn providerName(provider: api.Provider) []const u8 {
    return @tagName(provider);
}

/// `agent.json` text for `state`. Caller frees.
pub fn encodeState(allocator: Allocator, state: State) Allocator.Error![]u8 {
    return std.json.Stringify.valueAlloc(allocator, state, .{ .whitespace = .indent_2 });
}

/// Parse `agent.json` (unknown fields ignored).
pub fn parseState(allocator: Allocator, bytes: []const u8) !std.json.Parsed(State) {
    return std.json.parseFromSlice(State, allocator, bytes, .{ .ignore_unknown_fields = true });
}

/// Room for `statePath`: an id is 32 letters at most (`account.isIdSafe`).
pub const path_len = 64;

/// `.zigame/agent-<provider>.json`, or `.zigame/agent-<id>.json` for an account (null: the
/// usual one).
pub fn statePath(buffer: *[path_len]u8, provider: api.Provider, account: ?[]const u8) []const u8 {
    const name = if (account) |id| (if (account_mod.isIdSafe(id)) id else providerName(provider)) else providerName(provider);
    return std.fmt.bufPrint(buffer, ".zigame/agent-{s}.json", .{name}) catch unreachable;
}

/// **The provider the project's agent runs**, as a door that has no editor
/// session reads it: `agent.json`'s `provider`, else `project.json`'s
/// `agent.provider`, else null (the editor then picks the installed CLI).
pub fn activeProvider(allocator: Allocator, project: *const Project) ?api.Provider {
    if (project.readFile(allocator, state_file, max_state_bytes)) |bytes| {
        defer allocator.free(bytes);
        if (parseState(allocator, bytes)) |parsed| {
            defer parsed.deinit();
            if (std.meta.stringToEnum(api.Provider, parsed.value.provider)) |provider| return provider;
        } else |_| {}
    } else |_| {}
    const manifest = project.readFile(allocator, "project.json", 1024 * 1024) catch return null;
    defer allocator.free(manifest);
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const root = std.json.parseFromSliceLeaky(std.json.Value, arena_state.allocator(), manifest, .{}) catch return null;
    if (root != .object) return null;
    const settings = root.object.get("agent") orelse return null;
    if (settings != .object) return null;
    const provider = settings.object.get("provider") orelse return null;
    if (provider != .string) return null;
    return std.meta.stringToEnum(api.Provider, provider.string);
}

var generation_counter: std.atomic.Value(u32) = .init(0);

/// **Bumped by every `writeChoice` in this process**: what the editor
/// compares against to notice a choice made through any door.
pub fn generation() u32 {
    return generation_counter.load(.acquire);
}

/// A choice read back, with owned strings.
pub const Choice = struct {
    allocator: Allocator,
    model: ?[]u8 = null,
    effort: ?[]u8 = null,

    pub fn deinit(self: *Choice) void {
        if (self.model) |text| self.allocator.free(text);
        if (self.effort) |text| self.allocator.free(text);
        self.* = .{ .allocator = self.allocator };
    }
};

/// **The person's choice for `provider`** in `project`, with the account its files say is in
/// use (`readChoiceOf`).
pub fn readChoice(allocator: Allocator, project: *const Project, provider: api.Provider) Choice {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    return readChoiceOf(allocator, project, provider, activeAccount(arena_state.allocator(), project, provider));
}

/// **The person's choice for `provider` with `account`** (null: the usual one): an account's
/// is in its own file; the usual one's is in the active file when it is that provider's and
/// says anything, else the provider's own. A value that could not go on a command line is
/// dropped (a hand-edited file is not trusted to put a flag in an argv).
pub fn readChoiceOf(allocator: Allocator, project: *const Project, provider: api.Provider, account: ?[]const u8) Choice {
    var buffer: [path_len]u8 = undefined;
    const own_path = statePath(&buffer, provider, account);
    if (account != null) return readChoiceAt(allocator, project, own_path, provider);
    var choice = readChoiceAt(allocator, project, state_file, provider);
    if (choice.model != null or choice.effort != null) return choice;
    choice.deinit();
    return readChoiceAt(allocator, project, own_path, provider);
}

fn readChoiceAt(allocator: Allocator, project: *const Project, path: []const u8, provider: api.Provider) Choice {
    var out: Choice = .{ .allocator = allocator };
    const bytes = project.readFile(allocator, path, max_state_bytes) catch return out;
    defer allocator.free(bytes);
    var parsed = parseState(allocator, bytes) catch return out;
    defer parsed.deinit();
    if (!std.mem.eql(u8, parsed.value.provider, providerName(provider))) return out;
    if (parsed.value.model_choice) |name| {
        if (models.isFlagSafe(name)) {
            out.model = allocator.dupe(u8, name) catch null;
        } else log.warn("{s}: model \"{s}\" is not a model name; using the CLI's default", .{ path, name });
    }
    if (parsed.value.effort_choice) |level| {
        if (models.isEffortSafe(level)) {
            out.effort = allocator.dupe(u8, level) catch null;
        } else log.warn("{s}: effort \"{s}\" is not an effort level; using the CLI's own", .{ path, level });
    }
    return out;
}

pub const WriteError = error{ InvalidModel, InvalidEffort } || Allocator.Error || project_mod.WriteError;

/// **Choose `provider`'s model and effort in `project`** (null: the CLI's
/// own), for the account its files say is in use (`writeChoiceOf`).
pub fn writeChoice(allocator: Allocator, project: *const Project, provider: api.Provider, model: ?[]const u8, effort: ?[]const u8) WriteError!void {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    return writeChoiceOf(allocator, project, provider, activeAccount(arena_state.allocator(), project, provider), model, effort);
}

/// **The same for `account`** (null: the usual one). Written into its own file, and for the
/// usual one into `agent.json` when that is its (the active one); everything else in them is
/// kept. The model the CLI reported is forgotten when the model changes, because it
/// was the old choice's. Bumps `generation`. Refuses a value that could not
/// go on a command line.
pub fn writeChoiceOf(allocator: Allocator, project: *const Project, provider: api.Provider, account: ?[]const u8, model: ?[]const u8, effort: ?[]const u8) WriteError!void {
    if (model) |name| if (!models.isFlagSafe(name)) return error.InvalidModel;
    if (effort) |level| if (!models.isEffortSafe(level)) return error.InvalidEffort;
    var buffer: [path_len]u8 = undefined;
    try writeChoiceAt(allocator, project, statePath(&buffer, provider, account), provider, account, model, effort, true);
    if (account == null) try writeChoiceAt(allocator, project, state_file, provider, null, model, effort, false);
    _ = generation_counter.fetchAdd(1, .acq_rel);
    log.info("{s} model: {s}, effort: {s}", .{ account orelse providerName(provider), model orelse "the CLI's default", effort orelse "the CLI's own" });
}

fn writeChoiceAt(
    allocator: Allocator,
    project: *const Project,
    path: []const u8,
    provider: api.Provider,
    account: ?[]const u8,
    model: ?[]const u8,
    effort: ?[]const u8,
    create: bool,
) WriteError!void {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var state: State = .{ .provider = providerName(provider), .account = account };
    const existing: ?[]u8 = project.readFile(arena, path, max_state_bytes) catch null;
    if (existing) |bytes| {
        if (parseState(arena, bytes)) |parsed| {
            // Another provider's active file is left alone, and one that names an account.
            if (!std.mem.eql(u8, parsed.value.provider, providerName(provider))) return;
            if (account == null and accountOf(parsed.value, provider) != null) return;
            state = parsed.value;
            state.account = account;
        } else |_| {}
    } else if (!create) return;
    const same_model = sameOptional(state.model_choice, model);
    state.model_choice = model;
    state.effort_choice = effort;
    if (!same_model) state.model = null;
    const json = try encodeState(arena, state);
    try project.writeFile(path, json);
}

fn sameOptional(a: ?[]const u8, b: ?[]const u8) bool {
    if (a == null and b == null) return true;
    if (a == null or b == null) return false;
    return std.mem.eql(u8, a.?, b.?);
}

test {
    _ = @import("state_file_tests.zig");
}
