//! **Turbo mode: an agent run with no one at the keyboard** (D54 (6)): a game
//! design already holds the answers and the agent decides the rest itself, or a
//! bot builds games on a stream, where nobody is there to answer a card.
//!
//! This file is the rules, with no editor in it (core tier, no C):
//!
//! - **The policy**: `turbo/<name>.json` in the per-user config folder, written
//!   once by the person, outside every project, so no clone carries one and no
//!   agent writes one. `safe` is built in and cannot be shadowed by a file. A
//!   policy that names something it may never grant, names a tool under the
//!   wrong list, or carries a key it does not know **does not load** (`parse`):
//!   it fails closed, and `zigame turbo check` says why.
//! - **What the bridge answers** (`decide`), after the read-only refusal and the
//!   person's Always denied, which the editor's bridge keeps first: a question
//!   is answered "decide it yourself and write down why"; a plan is approved;
//!   **never**, whatever the file says (`neverReason`, `inputNever`); the
//!   policy's `allow` and `code_as_you`; everything else is refused, with the
//!   reason the agent reads. No card is ever raised.
//! - **The run** (`Run`): it starts with the first message, and ends on a time
//!   limit, a cost limit (the CLI's own figure), a token limit, a turn limit,
//!   or "done" — a turn that ended without being cut off — whichever first. A
//!   turn cut off at its step limit is carried on for the agent.
//! - **The log**: one JSON line per answer in `turbo/<run-id>.jsonl` in the
//!   per-user state folder, a first line for the start and a last for the
//!   summary (`answerLine`, `startLine`, `endLine`). Never a secret's value
//!   (`argsSummary`).
//!
//! A test build never reads the person's folders: `policiesDir` and `logsDir`
//! answer null in one unless `ZIGAME_TURBO_POLICIES` / `ZIGAME_TURBO_LOGS` name
//! a folder (the `permissions.json` rule).
const std = @import("std");
const builtin = @import("builtin");
const ops_api = @import("../ops/api.zig");
const ask_ops = @import("../ops/ask_ops.zig");
const permissions = @import("../project/permissions.zig");
const trust = @import("../project/trust.zig");
const shared_file = @import("../util/shared_file.zig");

const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const is_windows = builtin.os.tag == .windows;

/// The folder under the per-user config and state folders.
pub const folder_name = "turbo";
/// The built-in policy: what `--turbo` alone and the strip's click use.
pub const safe_name = "safe";
/// `ZIGAME_TURBO_POLICIES`: the folder policies are read from instead of the
/// config folder's (a hand run's scratch, a test).
pub const policies_override = "ZIGAME_TURBO_POLICIES";
/// `ZIGAME_TURBO_LOGS`: the folder run logs go to instead of the state folder's.
pub const logs_override = "ZIGAME_TURBO_LOGS";
/// Largest policy file read.
pub const max_policy_bytes: usize = 64 * 1024;
/// Longest policy name (a file name, without `.json`).
pub const max_name_bytes: usize = 40;

/// Limits a policy may set, and what one that names none gets.
pub const default_minutes: u32 = 60;
pub const max_minutes_allowed: u32 = 24 * 60;
pub const default_turns: u32 = 20;
pub const max_turns_allowed: u32 = 200;
pub const max_cost_allowed: f64 = 1000;

/// **The CLIs a run can use that report no money** (`api.Capabilities.reports_cost`), where a
/// money limit does nothing. `agent_parity_tests.zig` holds the list to the CLIs.
pub const no_money_clis = "Codex and Antigravity CLI";
/// What a policy with only a money limit takes besides, to run under one of them.
const other_limits = "\"max_minutes\", \"max_turns\" or \"max_tokens\"";
/// Room for `Policy.moneyText` and `Policy.moneyElsewhere`.
pub const money_text_bytes = 320;

/// The built-in policy, as a file would say it. Nothing beyond what runs
/// without a card today, plus the sandboxed Lua console and the removal of a
/// file nothing uses, which Undo brings back: no network, no code as the
/// person, no money past $5, an hour at most.
pub const safe_json =
    \\{ "version": 1, "projects": ["*"],
    \\  "allow": ["run_lua", "remove_file"], "code_as_you": [],
    \\  "questions": "decide",
    \\  "max_minutes": 60, "max_cost_usd": 5, "max_tokens": 20000000, "max_turns": 20 }
;

// ─── What a policy may grant ─────────────────────────────────────────────────

/// **The tools that run code as the person**, outside any sandbox: they go
/// under `code_as_you`, never `allow`, so the choice is visible to whoever
/// reads the file. A project tool (`project_<name>`) counts as
/// `call_project_tool`; `run_workflow` is Antigravity CLI's, for a Python program.
pub const code_as_you_tools = [_][]const u8{ "Bash", "run_workflow", "blender_run", "build_native", "call_project_tool" };

/// The names a policy can never grant beyond `ops_api.forbidden_tool_names`,
/// each with the reason the agent and `zigame turbo check` read.
const never_tools = [_]struct { name: []const u8, reason: []const u8 }{
    .{ .name = "publish", .reason = "publishing stays the person's: a release goes out under their name" },
    .{ .name = "set_signing", .reason = "signing stays the person's: their certificate signs what ships" },
    .{ .name = "tripo_generate", .reason = "it spends money on another service, in credits the engine cannot cap" },
    .{ .name = "approve", .reason = "it is the approval bridge itself" },
};

/// What a question or the plan is: answered by the run, never granted.
const answered_tools = [_][]const u8{ ask_ops.card_tool_name, ask_ops.tool_name, "ExitPlanMode" };

/// **Why `tool` (a `permissions.toolKey`) can never be granted in a Turbo
/// run**, whatever the policy says; null when it can.
pub fn neverReason(tool: []const u8) ?[]const u8 {
    for (never_tools) |entry| {
        if (std.mem.eql(u8, entry.name, tool)) return entry.reason;
    }
    for (ops_api.forbidden_tool_names) |name| {
        if (std.mem.eql(u8, name, tool)) return "it is the person's alone: no agent has that tool";
    }
    return null;
}

/// Whether `tool` (a `toolKey`) runs code as the person.
pub fn runsCodeAsYou(tool: []const u8) bool {
    if (permissions.isProjectTool(tool)) return true;
    for (code_as_you_tools) |name| {
        if (std.mem.eql(u8, name, tool)) return true;
    }
    return false;
}

fn isAnswered(tool: []const u8) bool {
    for (answered_tools) |name| {
        if (std.mem.eql(u8, name, tool)) return true;
    }
    return false;
}

// ─── The policy ──────────────────────────────────────────────────────────────

/// A loaded policy. Owns its strings; free with `deinit`.
pub const Policy = struct {
    arena: std.heap.ArenaAllocator,
    name: []const u8,
    /// `safe`: ships with zigame.
    built_in: bool = false,
    /// The project folders it may run in (canonical paths; a trailing `*`
    /// matches any folder under the rest, `*` alone any folder).
    projects: []const []const u8 = &.{},
    /// Bounded tools the run may use (engine names, or the CLI's own).
    allow: []const []const u8 = &.{},
    /// Tools that run code as the person, granted on purpose.
    code_as_you: []const []const u8 = &.{},
    max_minutes: u32 = default_minutes,
    /// The run's money limit, from the CLI's own figure; null: none set.
    max_cost_usd: ?f64 = null,
    /// The run's token limit (input and output, as the CLI reports them);
    /// null: none set. The one limit on spending under a CLI that reports no money.
    max_tokens: ?u64 = null,
    /// Turns a run may send, the first message's and each carry-on.
    max_turns: u32 = default_turns,
    /// The file names a limit besides money: its time, its tokens or its turns.
    names_other_limit: bool = false,

    pub fn deinit(self: *Policy) void {
        self.arena.deinit();
    }

    /// **Whether the policy grants `tool_name`** (any CLI's spelling), and
    /// from which list. A project tool is granted by `call_project_tool` or
    /// its own name.
    pub fn grants(self: *const Policy, tool_name: []const u8) ?Grant {
        const tool = permissions.toolKey(tool_name);
        for (self.allow) |name| {
            if (std.mem.eql(u8, name, tool)) return .allow;
        }
        for (self.code_as_you) |name| {
            if (std.mem.eql(u8, name, tool)) return .code_as_you;
            if (permissions.isProjectTool(tool) and std.mem.eql(u8, name, "call_project_tool")) return .code_as_you;
        }
        return null;
    }

    /// **Whether the policy may run in the project at `root`** (canonical).
    pub fn coversProject(self: *const Policy, root: []const u8) bool {
        for (self.projects) |pattern| {
            if (std.mem.eql(u8, pattern, "*")) return true;
            if (std.mem.endsWith(u8, pattern, "*")) {
                const stem = pattern[0 .. pattern.len - 1];
                if (root.len >= stem.len and permissions.samePath(root[0..stem.len], stem)) return true;
                continue;
            }
            if (permissions.samePath(pattern, root)) return true;
        }
        return false;
    }

    /// **Whether a run may start under a CLI that reports money, or none.** Under one that
    /// reports none a money limit never ends a run. A file whose only limit is money relies on
    /// it, so there it has to name another one as well.
    pub fn holdsUnder(self: *const Policy, reports_cost: bool) bool {
        return reports_cost or self.max_cost_usd == null or self.names_other_limit;
    }

    /// **What becomes of the money limit under `cli`, which reports no money**: what ends a run
    /// instead, or what to add to the file (`holdsUnder`). Null: there is no money limit.
    pub fn moneyText(self: *const Policy, buffer: []u8, cli: []const u8) ?[]const u8 {
        const cost = self.max_cost_usd orelse return null;
        var ends_buffer: [160]u8 = undefined;
        return (if (self.names_other_limit)
            std.fmt.bufPrint(buffer, "{s} reports no money, so the ${d:.2} limit cannot apply here: a run ends after {s}.", .{ cli, cost, self.endsText(&ends_buffer) })
        else
            std.fmt.bufPrint(buffer, "{s} reports no money, and ${d:.2} is the only limit '{s}' names. Add " ++ other_limits ++ " to it.", .{ cli, cost, self.name })) catch "This CLI reports no money, so the money limit cannot apply here.";
    }

    /// **The same for someone whose CLI does count money**, or who asks in a terminal: what
    /// becomes of the limit under the others (`no_money_clis`). Short: every policy's row in
    /// Settings has it. Null: there is no money limit.
    pub fn moneyElsewhere(self: *const Policy, buffer: []u8) ?[]const u8 {
        if (self.max_cost_usd == null) return null;
        var ends_buffer: [160]u8 = undefined;
        return (if (self.names_other_limit)
            std.fmt.bufPrint(buffer, "Only Claude Code reports money. Under " ++ no_money_clis ++ " a run ends instead after {s}.", .{self.endsText(&ends_buffer)})
        else
            std.fmt.bufPrint(buffer, "Only Claude Code reports money, and '{s}' names no other limit. Add " ++ other_limits ++ " to use it with " ++ no_money_clis ++ ".", .{self.name})) catch "Only Claude Code reports money.";
    }

    /// What ends a run where money is not counted: "30 min, 1,000,000 tokens or 4 turns".
    fn endsText(self: *const Policy, buffer: []u8) []const u8 {
        var writer: std.Io.Writer = .fixed(buffer);
        writer.print("{d} min", .{self.max_minutes}) catch {};
        var tokens_buffer: [32]u8 = undefined;
        if (self.max_tokens) |tokens| writer.print(", {s} tokens", .{grouped(&tokens_buffer, tokens)}) catch {};
        writer.print(" or {d} turn{s}", .{ self.max_turns, if (self.max_turns == 1) "" else "s" }) catch {};
        if (self.max_tokens == null) writer.writeAll(", whatever it costs") catch {};
        return writer.buffered();
    }
};

/// `20000000` as `20,000,000`.
pub fn grouped(buffer: []u8, value: u64) []const u8 {
    var digits_buffer: [24]u8 = undefined;
    const digits = std.fmt.bufPrint(&digits_buffer, "{d}", .{value}) catch return "";
    var writer: std.Io.Writer = .fixed(buffer);
    for (digits, 0..) |digit, index| {
        if (index > 0 and (digits.len - index) % 3 == 0) writer.writeByte(',') catch {};
        writer.writeByte(digit) catch {};
    }
    return writer.buffered();
}

pub const Grant = enum { allow, code_as_you };

/// What loading a policy answers: the policy, or why it does not load.
pub const Loaded = union(enum) {
    policy: Policy,
    /// Why the file does not load, for the person (`allocator`'s).
    problem: []u8,

    pub fn deinit(self: *Loaded, allocator: Allocator) void {
        switch (self.*) {
            .policy => |*policy| policy.deinit(),
            .problem => |text| allocator.free(text),
        }
    }
};

const known_keys = [_][]const u8{ "version", "projects", "allow", "code_as_you", "questions", "max_minutes", "max_cost_usd", "max_tokens", "max_turns" };

/// **Read a policy's JSON.** `name` is what it is called (its file name).
/// Anything it may not say makes it not load, with the reason.
pub fn parse(allocator: Allocator, name: []const u8, bytes: []const u8, built_in: bool) Allocator.Error!Loaded {
    var arena: std.heap.ArenaAllocator = .init(allocator);
    errdefer arena.deinit();
    const a = arena.allocator();
    var policy: Policy = .{ .arena = undefined, .name = try a.dupe(u8, name), .built_in = built_in };
    if (try check(allocator, a, bytes, &policy)) |problem| {
        arena.deinit();
        return .{ .problem = problem };
    }
    policy.arena = arena;
    return .{ .policy = policy };
}

fn problemOf(allocator: Allocator, comptime format: []const u8, args: anytype) Allocator.Error!?[]u8 {
    return try std.fmt.allocPrint(allocator, format, args);
}

fn check(allocator: Allocator, a: Allocator, bytes: []const u8, policy: *Policy) Allocator.Error!?[]u8 {
    const root = std.json.parseFromSliceLeaky(Value, a, bytes, .{ .allocate = .alloc_always }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return problemOf(allocator, "it is not JSON ({s})", .{@errorName(err)}),
    };
    if (root != .object) return problemOf(allocator, "it is not a JSON object", .{});
    var keys = root.object.iterator();
    while (keys.next()) |entry| {
        const known = for (known_keys) |key| {
            if (std.mem.eql(u8, key, entry.key_ptr.*)) break true;
        } else false;
        if (!known) return problemOf(allocator, "it has a key it does not know, \"{s}\" (a policy takes version, projects, allow, code_as_you, questions, max_minutes, max_cost_usd, max_tokens and max_turns)", .{entry.key_ptr.*});
    }
    const version = root.object.get("version") orelse return problemOf(allocator, "\"version\" is missing (it is 1)", .{});
    if (version != .integer or version.integer != 1) return problemOf(allocator, "\"version\" must be 1", .{});

    policy.projects = (try stringList(a, root.object.get("projects"))) orelse
        return problemOf(allocator, "\"projects\" must be a list of the project folders it may run in, or [\"*\"] for any", .{});
    if (policy.projects.len == 0) return problemOf(allocator, "\"projects\" is empty: name the project folders it may run in, or [\"*\"] for any", .{});
    for (policy.projects) |pattern| {
        if (pattern.len == 0) return problemOf(allocator, "\"projects\" holds an empty folder name", .{});
        if (std.mem.indexOfScalar(u8, pattern, '*')) |at| {
            if (at != pattern.len - 1) return problemOf(allocator, "\"projects\": a * may only end a folder (\"{s}\")", .{pattern});
        }
    }
    const allow = (try stringList(a, root.object.get("allow") orelse Value{ .array = .init(a) })) orelse
        return problemOf(allocator, "\"allow\" must be a list of tool names", .{});
    const code_as_you = (try stringList(a, root.object.get("code_as_you") orelse Value{ .array = .init(a) })) orelse
        return problemOf(allocator, "\"code_as_you\" must be a list of tool names", .{});
    // Granted under the engine's names, whichever CLI's spelling the file used.
    for (allow) |*name| name.* = permissions.toolKey(name.*);
    for (code_as_you) |*name| name.* = permissions.toolKey(name.*);
    policy.allow = allow;
    policy.code_as_you = code_as_you;
    for (policy.allow) |name| {
        if (try grantProblem(allocator, name, "allow")) |problem| return problem;
        if (runsCodeAsYou(name)) return problemOf(allocator, "\"{s}\" runs code as you: it goes under \"code_as_you\", not \"allow\"", .{name});
    }
    for (policy.code_as_you) |name| {
        if (try grantProblem(allocator, name, "code_as_you")) |problem| return problem;
        if (!runsCodeAsYou(name)) return problemOf(allocator, "\"{s}\" does not run code as you: it goes under \"allow\"", .{name});
    }
    if (root.object.get("questions")) |questions| {
        if (questions != .string or !std.mem.eql(u8, questions.string, "decide"))
            return problemOf(allocator, "\"questions\" takes only \"decide\": with no one here, the agent decides and writes down why", .{});
    }
    if (root.object.get("max_minutes")) |value| {
        const minutes = wholeNumber(value) orelse 0;
        if (minutes < 1 or minutes > max_minutes_allowed) return problemOf(allocator, "\"max_minutes\" must be a whole number from 1 to {d}", .{max_minutes_allowed});
        policy.max_minutes = @intCast(minutes);
    }
    if (root.object.get("max_turns")) |value| {
        const turns = wholeNumber(value) orelse 0;
        if (turns < 1 or turns > max_turns_allowed) return problemOf(allocator, "\"max_turns\" must be a whole number from 1 to {d}", .{max_turns_allowed});
        policy.max_turns = @intCast(turns);
    }
    if (root.object.get("max_cost_usd")) |value| {
        const cost: f64 = switch (value) {
            .integer => |number| @floatFromInt(number),
            .float => |number| number,
            else => -1,
        };
        if (!(cost > 0) or cost > max_cost_allowed) return problemOf(allocator, "\"max_cost_usd\" must be more than 0 and at most {d}", .{max_cost_allowed});
        policy.max_cost_usd = cost;
    }
    if (root.object.get("max_tokens")) |value| {
        const tokens = wholeNumber(value) orelse 0;
        if (tokens < 1) return problemOf(allocator, "\"max_tokens\" must be a whole number above 0", .{});
        policy.max_tokens = tokens;
    }
    for ([_][]const u8{ "max_minutes", "max_turns", "max_tokens" }) |key| {
        if (root.object.contains(key)) policy.names_other_limit = true;
    }
    return null;
}

fn grantProblem(allocator: Allocator, name: []const u8, list_name: []const u8) Allocator.Error!?[]u8 {
    if (name.len == 0 or name.len > permissions.max_tool_name) return problemOf(allocator, "\"{s}\" holds a name that is not a tool's", .{list_name});
    if (neverReason(name)) |reason| return problemOf(allocator, "\"{s}\" can never be granted in a Turbo run: {s}", .{ name, reason });
    if (isAnswered(name)) return problemOf(allocator, "\"{s}\" is not a permission: questions are decided and plans approved by the run itself", .{name});
    return null;
}

fn wholeNumber(value: Value) ?u64 {
    return switch (value) {
        .integer => |number| if (number >= 0) @intCast(number) else null,
        else => null,
    };
}

fn stringList(a: Allocator, value: ?Value) Allocator.Error!?[][]const u8 {
    const items = value orelse return null;
    if (items != .array) return null;
    const out = try a.alloc([]const u8, items.array.items.len);
    for (items.array.items, out) |item, *slot| {
        if (item != .string) return null;
        slot.* = item.string;
    }
    return out;
}

/// Whether `name` can name a policy: 1 to 40 letters, digits, `-` and `_`.
pub fn validName(name: []const u8) bool {
    if (name.len == 0 or name.len > max_name_bytes) return false;
    for (name) |byte| {
        if (!std.ascii.isAlphanumeric(byte) and byte != '-' and byte != '_') return false;
    }
    return true;
}

/// **Load the policy called `name`**: `safe` is built in; any other is
/// `<dir>/<name>.json`. A name that is not one, a missing folder or file, or a
/// file that does not parse is a problem, never a policy.
pub fn load(allocator: Allocator, io: std.Io, dir: ?[]const u8, name: []const u8) Allocator.Error!Loaded {
    if (!validName(name)) return .{ .problem = try std.fmt.allocPrint(allocator, "\"{s}\" is not a policy name (letters, digits, - and _)", .{name}) };
    if (std.mem.eql(u8, name, safe_name)) return parse(allocator, safe_name, safe_json, true);
    const folder = dir orelse return .{ .problem = try std.fmt.allocPrint(allocator, "this machine names no config folder (APPDATA, XDG_CONFIG_HOME or HOME), so there is no policy \"{s}\"", .{name}) };
    const path = try policyPath(allocator, folder, name);
    defer allocator.free(path);
    const bytes = std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(max_policy_bytes)) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.FileNotFound => return .{ .problem = try std.fmt.allocPrint(allocator, "there is no policy \"{s}\" ({s})", .{ name, path }) },
        else => return .{ .problem = try std.fmt.allocPrint(allocator, "{s} could not be read ({s})", .{ path, @errorName(err) }) },
    };
    defer allocator.free(bytes);
    var loaded = try parse(allocator, name, bytes, false);
    switch (loaded) {
        .policy => return loaded,
        .problem => |text| {
            defer allocator.free(text);
            loaded = .{ .problem = try std.fmt.allocPrint(allocator, "{s} does not load: {s}", .{ path, text }) };
            return loaded;
        },
    }
}

/// `<dir>/<name>.json`. Caller frees.
pub fn policyPath(allocator: Allocator, dir: []const u8, name: []const u8) Allocator.Error![]u8 {
    const file = try std.fmt.allocPrint(allocator, "{s}.json", .{name});
    defer allocator.free(file);
    return std.fs.path.join(allocator, &.{ dir, file });
}

/// One policy `list` found: its name, and why it does not load (null: it
/// does), or the policy itself, for the Permissions page to show its rules.
pub const Listed = struct {
    name: []u8,
    built_in: bool,
    problem: ?[]u8,
    /// The policy as a run would read it (null: it does not load).
    policy: ?Policy = null,
};

// ─── A new policy ────────────────────────────────────────────────────────────

/// **The built-in policy as a file for the person to edit**, one key to a
/// line: what a new policy starts from (`newFromSafe`). The same rules as
/// `safe_json` (`turbo_tests.zig` loads both).
pub const safe_file =
    \\{
    \\  "version": 1,
    \\  "projects": ["*"],
    \\  "allow": ["run_lua", "remove_file"],
    \\  "code_as_you": [],
    \\  "questions": "decide",
    \\  "max_minutes": 60,
    \\  "max_cost_usd": 5,
    \\  "max_tokens": 20000000,
    \\  "max_turns": 20
    \\}
    \\
;

/// What `newFromSafe` answers: the new file's path, or why there is none.
/// Both are `allocator`'s.
pub const Made = union(enum) {
    made: []u8,
    problem: []u8,

    pub fn deinit(self: *Made, allocator: Allocator) void {
        switch (self.*) {
            inline else => |text| allocator.free(text),
        }
    }
};

/// **Make the policy `name` as a copy of `safe`**: `<dir>/<name>.json`,
/// which the person then edits (Settings > Permissions' Copy, `zigame turbo
/// new`). Never over a file that is there: a taken name, `safe` itself, a
/// name that is not one or no config folder is a problem, and nothing is
/// written.
pub fn newFromSafe(allocator: Allocator, io: std.Io, dir: ?[]const u8, name: []const u8) Allocator.Error!Made {
    if (!validName(name)) return .{ .problem = try std.fmt.allocPrint(allocator, "\"{s}\" is not a policy name: 1 to {d} letters, digits, - and _", .{ name, max_name_bytes }) };
    if (std.mem.eql(u8, name, safe_name)) return .{ .problem = try std.fmt.allocPrint(allocator, "\"{s}\" is the built-in policy's name: give the copy another", .{safe_name}) };
    const folder = dir orelse return .{ .problem = try allocator.dupe(u8, "this machine names no config folder (APPDATA, XDG_CONFIG_HOME or HOME), so a policy has nowhere to go") };
    const path = try policyPath(allocator, folder, name);
    errdefer allocator.free(path);
    makeFolders(io, folder) catch |err| {
        defer allocator.free(path);
        return .{ .problem = try std.fmt.allocPrint(allocator, "{s} could not be made ({s})", .{ folder, @errorName(err) }) };
    };
    const file = std.Io.Dir.cwd().createFile(io, path, .{ .exclusive = true }) catch |err| {
        defer allocator.free(path);
        return .{ .problem = switch (err) {
            error.PathAlreadyExists => try std.fmt.allocPrint(allocator, "there already is a policy \"{s}\" ({s}): edit it, or give the copy another name", .{ name, path }),
            else => try std.fmt.allocPrint(allocator, "{s} could not be written ({s})", .{ path, @errorName(err) }),
        } };
    };
    const written = file.writePositionalAll(io, safe_file, 0);
    file.close(io);
    written catch |err| {
        defer allocator.free(path);
        // A half-written file would not load: take it away again.
        std.Io.Dir.cwd().deleteFile(io, path) catch {};
        return .{ .problem = try std.fmt.allocPrint(allocator, "{s} could not be written ({s})", .{ path, @errorName(err) }) };
    };
    return .{ .made = path };
}

/// **Every policy**: `safe`, then the folder's `*.json` by name, each checked.
/// Free with `freeList`.
pub fn list(allocator: Allocator, io: std.Io, dir: ?[]const u8) Allocator.Error![]Listed {
    var out: std.ArrayList(Listed) = .empty;
    errdefer freeList(allocator, out.items);
    {
        const name = try allocator.dupe(u8, safe_name);
        errdefer allocator.free(name);
        var safe = try parse(allocator, safe_name, safe_json, true);
        errdefer safe.deinit(allocator);
        try out.append(allocator, .{ .name = name, .built_in = true, .problem = null, .policy = safe.policy });
    }
    const folder = dir orelse return out.toOwnedSlice(allocator);
    var opened = std.Io.Dir.cwd().openDir(io, folder, .{ .iterate = true }) catch return out.toOwnedSlice(allocator);
    defer opened.close(io);
    var names: std.ArrayList([]u8) = .empty;
    defer {
        for (names.items) |name| allocator.free(name);
        names.deinit(allocator);
    }
    var iterator = opened.iterate();
    while (iterator.next(io) catch null) |entry| {
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.name, ".json")) continue;
        const copy = try allocator.dupe(u8, entry.name[0 .. entry.name.len - ".json".len]);
        names.append(allocator, copy) catch |err| {
            allocator.free(copy);
            return err;
        };
    }
    std.mem.sort([]u8, names.items, {}, struct {
        fn lessThan(_: void, left: []u8, right: []u8) bool {
            return std.mem.lessThan(u8, left, right);
        }
    }.lessThan);
    for (names.items) |name| {
        if (std.mem.eql(u8, name, safe_name)) {
            try out.append(allocator, .{ .name = try allocator.dupe(u8, name), .built_in = false, .problem = try allocator.dupe(u8, "\"safe\" is the built-in policy's name: this file is never read (give yours another name)") });
            continue;
        }
        var loaded = try load(allocator, io, folder, name);
        errdefer loaded.deinit(allocator);
        const copy = try allocator.dupe(u8, name);
        errdefer allocator.free(copy);
        try out.append(allocator, switch (loaded) {
            .policy => |policy| .{ .name = copy, .built_in = false, .problem = null, .policy = policy },
            .problem => |text| .{ .name = copy, .built_in = false, .problem = text },
        });
    }
    return out.toOwnedSlice(allocator);
}

pub fn freeList(allocator: Allocator, listed: []Listed) void {
    for (listed) |*entry| {
        allocator.free(entry.name);
        if (entry.problem) |text| allocator.free(text);
        if (entry.policy) |*policy| policy.deinit();
    }
    allocator.free(listed);
}

// ─── What the bridge answers ─────────────────────────────────────────────────

pub const Answer = enum {
    /// Run the tool.
    allow,
    /// Refuse it; the agent reads `Verdict.message`.
    refuse,
    /// A question: refused with `decide_message`, which tells the agent to
    /// decide itself and write down why.
    decide,
    /// The plan: approved (and logged).
    approve_plan,
};

/// The bridge's answer to one prompt.
pub const Verdict = struct {
    answer: Answer,
    /// Which rule gave it, as the log says it ("allow: fetch_asset",
    /// "never: publish", "default: refused", "question: decide").
    rule: []const u8,
    /// What the agent reads on a refusal; "" otherwise.
    message: []const u8 = "",
};

/// What the agent reads for a question in a Turbo run, from Claude Code's
/// `AskUserQuestion` and the engine's `ask_person` alike.
pub const decide_message = ask_ops.decide_message;

/// **The bridge's answer to a prompt for `tool_name`** (as the CLI names it)
/// with `input_json`, in the order D54 (6) gives — after the read-only
/// refusal and the person's Always denied, which the caller keeps first.
/// Formatted strings go into `buffer`.
pub fn decide(policy: *const Policy, tool_name: []const u8, input_json: []const u8, buffer: []u8) Verdict {
    const tool = permissions.toolKey(tool_name);
    if (std.mem.eql(u8, tool, ask_ops.card_tool_name) or std.mem.eql(u8, tool, ask_ops.tool_name))
        return .{ .answer = .decide, .rule = "question: decide", .message = decide_message };
    if (std.mem.eql(u8, tool, "ExitPlanMode")) return .{ .answer = .approve_plan, .rule = "plan: approved" };
    const half = buffer.len / 2;
    if (neverReason(tool) orelse inputNever(tool, input_json)) |reason| {
        return .{
            .answer = .refuse,
            .rule = std.fmt.bufPrint(buffer[0..half], "never: {s}", .{tool}) catch "never",
            .message = std.fmt.bufPrint(buffer[half..], "{s} is never allowed in a Turbo run ({s}). No one is here to say otherwise: do not ask again; find another way, and say in your summary what it would have needed.", .{ tool, reason }) catch reason,
        };
    }
    if (policy.grants(tool)) |grant| return .{
        .answer = .allow,
        .rule = std.fmt.bufPrint(buffer[0..half], "{s}: {s}", .{ @tagName(grant), tool }) catch @tagName(grant),
    };
    return .{
        .answer = .refuse,
        .rule = "default: refused",
        .message = std.fmt.bufPrint(buffer[half..], "No one is here to answer: the Turbo policy '{s}' does not allow {s}, so it is refused. Do not ask again; find another way, and say in your summary what it would have needed.", .{ policy.name, tool }) catch "the Turbo policy does not allow it",
    };
}

/// **A call that is never allowed because of what it asks for**: the game's
/// network beyond this machine (hosting binds every interface; only joining
/// loopback can be granted), and a write that names one of the person's own
/// permission stores or what an agent CLI starts by itself. Best effort for a
/// shell command: it is read as text.
pub fn inputNever(tool: []const u8, input_json: []const u8) ?[]const u8 {
    if (std.mem.eql(u8, tool, "allow_game_network")) {
        const request = jsonString(input_json, "request") orelse return "the game's network request could not be read";
        const trimmed = std.mem.trim(u8, request, " ");
        if (!std.mem.startsWith(u8, trimmed, "join ")) return "hosting a match opens a port to every network this machine is on; a Turbo run may only join a match on this machine (127.0.0.1)";
        if (!isLoopback(std.mem.trim(u8, trimmed["join ".len..], " "))) return "the game's network beyond this machine: a Turbo run may only join a match on this machine (127.0.0.1)";
        return null;
    }
    const writes_files = for ([_][]const u8{ "Write", "Edit", "MultiEdit", "NotebookEdit", "Bash", "run_workflow" }) |name| {
        if (std.mem.eql(u8, name, tool)) break true;
    } else false;
    if (!writes_files) return null;
    for (protected_paths) |fragment| {
        if (containsPath(input_json, fragment)) return "it would write the person's own permission or trust records, which only they change";
    }
    if (namesStarter(input_json)) return "an agent CLI starts hooks, servers and plugins from .agents/ by itself: a Turbo run writes only skills/ and rules/ there";
    return null;
}

/// Path pieces that name the person's own stores (either separator; JSON
/// doubles a backslash, so both spellings are looked for).
const protected_paths = [_][]const u8{
    "zigame/permissions.json",
    "zigame/trusted.json",
    "zigame/turbo/",
    ".claude/settings.json",
    ".claude/settings.local.json",
    ".codex/config.toml",
    ".gemini/settings.json",
    ".gemini/policies/",
    // Antigravity CLI's: its rules and trusted folders, the hooks, servers and
    // plugins it starts by itself, and what a repository sets its environment
    // with. A project's own hooks and servers: `namesStarter`.
    ".gemini/antigravity-cli/settings.json",
    ".gemini/config/",
    ".gemini/config.json",
};

/// What is only words for the model in Antigravity CLI's folders: it loads
/// them from a folder it does not trust, too.
/// Outside: https://antigravity.google/docs/customization-discovery.md, checked 2026-12-23
const words_only = [_][]const u8{ "skills", "rules", "AGENTS.md", "GEMINI.md" };

/// Whether `text` names anything but `words_only` in a folder that Antigravity
/// CLI starts hooks, servers and plugins from. The folder's name has to be
/// whole: `scripts/enemy_agents/` is a game's own.
fn namesStarter(text: []const u8) bool {
    for (trust.antigravity_folders) |folder| {
        var next: usize = 0;
        while (std.ascii.findIgnoreCasePos(text, next, folder)) |at| {
            next = at + folder.len;
            // ⚠ The `n` of a `\n` in the JSON is no letter of a name.
            if (at > 0 and isNameByte(text[at - 1]) and !(at > 1 and text[at - 2] == '\\')) continue;
            const behind = pastName(text[next..]);
            const inside = std.mem.trimStart(u8, behind, "/\\");
            if (inside.len == behind.len) continue;
            if (!isWordsOnly(inside)) return true;
        }
    }
    return false;
}

/// `text` behind a folder's name, without what Windows and a Mac read as a
/// part of that name (`project_file.isNamed`), as in `.agents.`.
fn pastName(text: []const u8) []const u8 {
    var at: usize = 0;
    while (at < text.len and (text[at] == '.' or text[at] == ' ' or text[at] >= 0x80)) at += 1;
    if (at < text.len and text[at] == ':') at = std.mem.indexOfAnyPos(u8, text, at, "/\\\"") orelse text.len;
    return text[at..];
}

fn isWordsOnly(inside: []const u8) bool {
    const path = inside[0 .. std.mem.indexOfScalar(u8, inside, '"') orelse inside.len];
    if (std.mem.indexOf(u8, path, "../") != null or std.mem.indexOf(u8, path, "..\\") != null) return false;
    for (words_only) |name| {
        if (std.ascii.startsWithIgnoreCase(path, name) and (path.len == name.len or !isNameByte(path[name.len]))) return true;
    }
    return false;
}

fn isNameByte(byte: u8) bool {
    return std.ascii.isAlphanumeric(byte) or byte == '_' or byte == '-' or byte == '.';
}

fn containsPath(haystack: []const u8, fragment: []const u8) bool {
    if (std.mem.indexOf(u8, haystack, fragment) != null) return true;
    var buffer: [96]u8 = undefined;
    var length: usize = 0;
    for (fragment) |byte| {
        if (byte == '/') {
            if (length + 2 > buffer.len) return false;
            buffer[length] = '\\';
            buffer[length + 1] = '\\';
            length += 2;
        } else {
            if (length + 1 > buffer.len) return false;
            buffer[length] = byte;
            length += 1;
        }
    }
    return std.ascii.findIgnoreCase(haystack, buffer[0..length]) != null;
}

/// Whether `address` (`host:port`, `[v6]:port`) is this machine.
pub fn isLoopback(address: []const u8) bool {
    var host = address;
    if (std.mem.startsWith(u8, host, "[")) {
        const end = std.mem.indexOfScalar(u8, host, ']') orelse return false;
        host = host[1..end];
    } else if (std.mem.lastIndexOfScalar(u8, host, ':')) |colon| {
        if (std.mem.indexOfScalar(u8, host, ':') == colon) host = host[0..colon];
    }
    if (std.ascii.eqlIgnoreCase(host, "localhost") or std.mem.eql(u8, host, "::1")) return true;
    if (!std.mem.startsWith(u8, host, "127.")) return false;
    var parts = std.mem.splitScalar(u8, host, '.');
    var count: usize = 0;
    while (parts.next()) |part| : (count += 1) {
        _ = std.fmt.parseInt(u8, part, 10) catch return false;
    }
    return count == 4;
}

fn jsonString(input_json: []const u8, key: []const u8) ?[]const u8 {
    var buffer: [4096]u8 = undefined;
    var fixed: std.heap.FixedBufferAllocator = .init(&buffer);
    const root = std.json.parseFromSliceLeaky(Value, fixed.allocator(), input_json, .{}) catch return null;
    if (root != .object) return null;
    const value = root.object.get(key) orelse return null;
    if (value != .string) return null;
    // The value lives in the fixed buffer; copy it back over the input's own
    // bytes when it is a plain slice of them (it is, for an unescaped string).
    const at = std.mem.indexOf(u8, input_json, value.string) orelse return null;
    return input_json[at .. at + value.string.len];
}

// ─── The run ─────────────────────────────────────────────────────────────────

/// Why a run ended.
pub const End = enum {
    /// A turn ended without being cut off: the agent is done.
    done,
    time,
    cost,
    tokens,
    turns,
    /// What the project could run changed during the run: a trust card is
    /// the person's, so the run stops.
    trust,
    /// A turn failed (an API error, a crash result).
    failed,
    /// The turn was interrupted (Stop).
    stopped,
    /// The CLI exited.
    exited,
    /// The person turned Turbo mode off.
    turned_off,

    pub fn text(self: End) []const u8 {
        return switch (self) {
            .done => "done",
            .time => "time limit",
            .cost => "cost limit",
            .tokens => "token limit",
            .turns => "turn limit",
            .trust => "what the project could run changed (a trust card is the person's)",
            .failed => "the turn failed",
            .stopped => "stopped",
            .exited => "the agent CLI exited",
            .turned_off => "Turbo mode turned off",
        };
    }
};

/// How one turn of the run ended, as the result said it.
pub const TurnEnd = struct {
    ok: bool,
    /// Cut off at its step limit (`api.Event.result.turn_limit`).
    turn_limit: bool = false,
    /// Stopped by the CLI's own spending cap (Claude Code's
    /// `error_max_budget_usd`).
    budget_limit: bool = false,
    /// Ended by an interrupt.
    interrupted: bool = false,
    /// What this turn cost, in USD (0 when the CLI reports no money).
    cost_usd: f64 = 0,
    /// Tokens this turn used.
    tokens: u64 = 0,
    /// Subagents still working when it ended (`api.Event.result.subagents`):
    /// each finished one starts a turn of its own, which this run counts.
    subagents: u32 = 0,
};

/// What follows a turn.
pub const Next = union(enum) {
    /// Send the carry-on message (`carryOnText`).
    go_on,
    /// Nothing to send: subagents still work, and each one's own turn
    /// comes back here.
    wait,
    end: End,
};

/// **One Turbo run**: its clock, what it spent, what the bridge answered.
pub const Run = struct {
    started_ms: i64,
    turns: u32 = 0,
    cost_usd: f64 = 0,
    tokens: u64 = 0,
    allowed: u32 = 0,
    refused: u32 = 0,
    decided: u32 = 0,
    /// The run went on under a CLI that counts the other way (`Mode.setCli`), so neither its
    /// money nor its tokens alone is all it spent.
    counted_both_ways: bool = false,

    /// A limit the run is past now (time, money, tokens), else null.
    pub fn overLimit(self: *const Run, policy: *const Policy, now_ms: i64) ?End {
        const limit_ms: i64 = @as(i64, policy.max_minutes) * 60 * 1000;
        if (now_ms - self.started_ms >= limit_ms) return .time;
        if (policy.max_cost_usd) |limit| {
            if (self.cost_usd >= limit) return .cost;
        }
        if (policy.max_tokens) |limit| {
            if (self.tokens >= limit) return .tokens;
        }
        return null;
    }

    /// **Count a turn that ended** and say what comes next.
    pub fn afterTurn(self: *Run, policy: *const Policy, turn: TurnEnd, now_ms: i64) Next {
        self.turns += 1;
        if (std.math.isFinite(turn.cost_usd) and turn.cost_usd > 0) self.cost_usd += turn.cost_usd;
        self.tokens +|= turn.tokens;
        if (turn.budget_limit) return .{ .end = .cost };
        if (self.overLimit(policy, now_ms)) |end| return .{ .end = end };
        if (turn.interrupted) return .{ .end = .stopped };
        if (turn.turn_limit) {
            if (self.turns >= policy.max_turns) return .{ .end = .turns };
            return .go_on;
        }
        if (!turn.ok) return .{ .end = .failed };
        if (turn.subagents > 0) return .wait;
        return .{ .end = .done };
    }

    /// Milliseconds left on the clock (0 when past).
    pub fn msLeft(self: *const Run, policy: *const Policy, now_ms: i64) i64 {
        const limit_ms: i64 = @as(i64, policy.max_minutes) * 60 * 1000;
        return @max(0, self.started_ms + limit_ms - now_ms);
    }
};

/// **What the agent is sent when a turn was cut off at its step limit**.
pub fn carryOnText(buffer: []u8, turn: u32, max_turns: u32) []const u8 {
    return std.fmt.bufPrint(buffer, "Go on (Turbo run, turn {d} of {d}): pick up where you stopped, without asking anything. When the game is built and checked, end your turn with a short summary of what you made and what you decided.", .{ turn, max_turns }) catch "Go on where you stopped, without asking anything.";
}

/// **The run's standing instructions**, appended to the agent's own
/// (`.zigame/agent-system.md`) while Turbo mode is on.
pub fn instructions(allocator: Allocator, policy: *const Policy, reports_cost: bool) Allocator.Error![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    const w = &out.writer;
    write(w, "\n## Turbo mode: no one is at the keyboard\n\n") catch return error.OutOfMemory;
    w.print("This run is in Turbo mode under the policy '{s}'. No person answers any card, so never ask: do not call AskUserQuestion or ask_person. The game's design (DESIGN.md, and the person's first message) holds the answers; decide everything else yourself, as you would recommend it, and write each decision and why under \"Decisions\" in DESIGN.md as you make it.\n\n", .{policy.name}) catch return error.OutOfMemory;
    write(w, "Project edits run as always. Beyond them, you may use: ") catch return error.OutOfMemory;
    if (policy.allow.len == 0 and policy.code_as_you.len == 0) {
        write(w, "nothing more") catch return error.OutOfMemory;
    } else {
        for (policy.allow, 0..) |name, index| w.print("{s}{s}", .{ if (index == 0) "" else ", ", name }) catch return error.OutOfMemory;
        for (policy.code_as_you, 0..) |name, index| w.print("{s}{s}", .{ if (index == 0 and policy.allow.len == 0) "" else ", ", name }) catch return error.OutOfMemory;
    }
    write(w, ". Everything else that would ask is refused with the reason: do not retry a refused tool; find another way, and say in your summary what it would have needed.\n\n") catch return error.OutOfMemory;
    w.print("The run ends after {d} minutes", .{policy.max_minutes}) catch return error.OutOfMemory;
    if (reports_cost) if (policy.max_cost_usd) |cost| w.print(", at ${d:.2}", .{cost}) catch return error.OutOfMemory;
    if (policy.max_tokens) |tokens| w.print(", at {d} tokens", .{tokens}) catch return error.OutOfMemory;
    w.print(", or after {d} turns, whichever comes first, and when a turn of yours ends with the work done. A turn cut off at its step limit is carried on for you. When the game is built and checked, end your turn with a short summary of what you made and what you decided.\n", .{policy.max_turns}) catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

fn write(w: *std.Io.Writer, text: []const u8) std.Io.Writer.Error!void {
    return w.writeAll(text);
}

// ─── The log ─────────────────────────────────────────────────────────────────

/// Longest one-line summary of a call's arguments in the log.
pub const max_args_bytes: usize = 240;

/// **A call's arguments in one line**, cut to `max_args_bytes`: `key=value`
/// pairs, a string cut at 80 bytes, a nested object or list named, never the
/// value of a key that looks like a secret.
pub fn argsSummary(allocator: Allocator, input_json: []const u8) Allocator.Error![]u8 {
    var arena: std.heap.ArenaAllocator = .init(allocator);
    defer arena.deinit();
    const root = std.json.parseFromSliceLeaky(Value, arena.allocator(), input_json, .{}) catch
        return allocator.dupe(u8, "(arguments not JSON)");
    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    const w = &out.writer;
    if (root != .object) {
        write(w, "(not an object)") catch return error.OutOfMemory;
        return out.toOwnedSlice();
    }
    var entries = root.object.iterator();
    var first = true;
    while (entries.next()) |entry| {
        if (out.written().len >= max_args_bytes) break;
        const key = entry.key_ptr.*;
        w.print("{s}{s}=", .{ if (first) "" else " ", key }) catch return error.OutOfMemory;
        first = false;
        if (looksSecret(key)) {
            write(w, "(hidden)") catch return error.OutOfMemory;
            continue;
        }
        switch (entry.value_ptr.*) {
            .string => |text| {
                const cut = text[0..utf8Floor(text, 80)];
                for (cut) |byte| w.writeByte(if (byte < 0x20) ' ' else byte) catch return error.OutOfMemory;
                if (text.len > cut.len) write(w, "…") catch return error.OutOfMemory;
            },
            .integer => |number| w.print("{d}", .{number}) catch return error.OutOfMemory,
            .float => |number| w.print("{d}", .{number}) catch return error.OutOfMemory,
            .bool => |flag| write(w, if (flag) "true" else "false") catch return error.OutOfMemory,
            .null => write(w, "null") catch return error.OutOfMemory,
            .object => write(w, "{…}") catch return error.OutOfMemory,
            .array => |items| w.print("[{d} items]", .{items.items.len}) catch return error.OutOfMemory,
            .number_string => |text| write(w, text) catch return error.OutOfMemory,
        }
    }
    var text = try out.toOwnedSlice();
    if (text.len > max_args_bytes) text = try allocator.realloc(text, utf8Floor(text, max_args_bytes));
    return text;
}

/// The longest prefix of `text` at most `limit` bytes that does not end
/// inside a UTF-8 letter.
fn utf8Floor(text: []const u8, limit: usize) usize {
    if (text.len <= limit) return text.len;
    var end = limit;
    while (end > 0 and (text[end] & 0xC0) == 0x80) end -= 1;
    return end;
}

fn looksSecret(key: []const u8) bool {
    for ([_][]const u8{ "key", "token", "secret", "password", "auth", "credential" }) |word| {
        if (std.ascii.findIgnoreCase(key, word) != null) return true;
    }
    return false;
}

/// `2026-12-10T14:15:02Z` for `millis` since the epoch (UTC).
pub fn utcText(buffer: *[20]u8, millis: i64) []const u8 {
    const seconds: u64 = @intCast(@max(0, @divFloor(millis, 1000)));
    const epoch_seconds = std.time.epoch.EpochSeconds{ .secs = seconds };
    const year_day = epoch_seconds.getEpochDay().calculateYearDay();
    const month_day = year_day.calculateMonthDay();
    const day = epoch_seconds.getDaySeconds();
    return std.fmt.bufPrint(buffer, "{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}Z", .{
        year_day.year,         month_day.month.numeric(), month_day.day_index + 1,
        day.getHoursIntoDay(), day.getMinutesIntoHour(),  day.getSecondsIntoMinute(),
    }) catch unreachable;
}

/// **The run's id**, and its log's file name without `.jsonl`:
/// `20261210-141502-<project folder>` (letters, digits, - and _ only).
pub fn runId(buffer: []u8, millis: i64, project_root: []const u8) []const u8 {
    var stamp: [20]u8 = undefined;
    const utc = utcText(&stamp, millis);
    const base = std.fs.path.basename(std.mem.trimEnd(u8, project_root, "/\\"));
    var length: usize = 0;
    const head = std.fmt.bufPrint(buffer, "{s}{s}{s}-{s}{s}{s}-", .{ utc[0..4], utc[5..7], utc[8..10], utc[11..13], utc[14..16], utc[17..19] }) catch return "";
    length = head.len;
    for (base) |byte| {
        if (length >= buffer.len or length >= head.len + 24) break;
        buffer[length] = if (std.ascii.isAlphanumeric(byte) or byte == '-' or byte == '_') byte else '_';
        length += 1;
    }
    if (length == head.len and length < buffer.len) {
        buffer[length] = 'x';
        length += 1;
    }
    return buffer[0..length];
}

/// One answer's log line (no newline).
pub fn answerLine(allocator: Allocator, millis: i64, tool: []const u8, args: []const u8, verdict: Verdict, cost_usd: f64) Allocator.Error![]u8 {
    var stamp: [20]u8 = undefined;
    const answer: []const u8 = switch (verdict.answer) {
        .allow => "allowed",
        .refuse => "refused",
        .decide => "decided",
        .approve_plan => "approved",
    };
    return std.json.Stringify.valueAlloc(allocator, .{
        .time = utcText(&stamp, millis),
        .tool = tool,
        .args = args,
        .answer = answer,
        .rule = verdict.rule,
        .cost_usd = roundCents(cost_usd),
    }, .{});
}

/// The run's first line.
pub fn startLine(allocator: Allocator, millis: i64, policy: *const Policy, project_root: []const u8, cli: []const u8, notes: []const u8) Allocator.Error![]u8 {
    var stamp: [20]u8 = undefined;
    return std.json.Stringify.valueAlloc(allocator, .{
        .start = utcText(&stamp, millis),
        .policy = policy.name,
        .project = project_root,
        .cli = cli,
        .max_minutes = policy.max_minutes,
        .max_cost_usd = policy.max_cost_usd,
        .max_tokens = policy.max_tokens,
        .max_turns = policy.max_turns,
        .allow = policy.allow,
        .code_as_you = policy.code_as_you,
        .notes = notes,
    }, .{});
}

/// The run's last line: the summary.
pub fn endLine(allocator: Allocator, millis: i64, run: *const Run, end: End) Allocator.Error![]u8 {
    var stamp: [20]u8 = undefined;
    const minutes = @as(f64, @floatFromInt(@max(0, millis - run.started_ms))) / 60_000.0;
    return std.json.Stringify.valueAlloc(allocator, .{
        .end = utcText(&stamp, millis),
        .reason = @tagName(end),
        .minutes = @round(minutes * 10) / 10,
        .turns = run.turns,
        .cost_usd = roundCents(run.cost_usd),
        .tokens = run.tokens,
        .allowed = run.allowed,
        .refused = run.refused,
        .questions_decided = run.decided,
    }, .{});
}

/// **What a run spent, for the person**: money under a CLI that reports it, else tokens; both
/// once a run has had one of each (`Run.counted_both_ways`).
pub fn spentText(buffer: []u8, cost_usd: f64, tokens: u64, reports_cost: bool, both_ways: bool) []const u8 {
    var tokens_buffer: [32]u8 = undefined;
    const counted = grouped(&tokens_buffer, tokens);
    if (both_ways) return std.fmt.bufPrint(buffer, "${d:.2} and {s} tokens", .{ cost_usd, counted }) catch "";
    if (reports_cost) return std.fmt.bufPrint(buffer, "${d:.2}", .{cost_usd}) catch "";
    return std.fmt.bufPrint(buffer, "{s} tokens", .{counted}) catch "";
}

/// **The summary the chat and `zigame turbo log` show**, one line.
pub fn summaryText(buffer: []u8, run: *const Run, end: End, now_ms: i64, reports_cost: bool) []const u8 {
    const minutes = @as(f64, @floatFromInt(@max(0, now_ms - run.started_ms))) / 60_000.0;
    var spent_buffer: [64]u8 = undefined;
    const spent = spentText(&spent_buffer, run.cost_usd, run.tokens, reports_cost, run.counted_both_ways);
    return std.fmt.bufPrint(buffer, "Turbo run ended ({s}): {d:.1} min, {s}, {d} turn{s}, {d} allowed, {d} refused, {d} question{s} decided", .{
        end.text(),  minutes,                         spent,
        run.turns,   if (run.turns == 1) "" else "s", run.allowed,
        run.refused, run.decided,                     if (run.decided == 1) "" else "s",
    }) catch "Turbo run ended";
}

fn roundCents(value: f64) f64 {
    if (!std.math.isFinite(value)) return 0;
    return @round(value * 10_000) / 10_000;
}

/// Every folder of `path`, made from the top down, each tried once. Not
/// `createDirPath`: on this Zig it goes round forever where a folder's
/// parent exists but the folder cannot be made in it and the system says
/// "no such file" (`mkdir` under /proc does), and a log is written on the
/// editor's frame thread.
fn makeFolders(io: std.Io, path: []const u8) !void {
    var it = std.fs.path.componentIterator(path);
    while (it.next()) |component| {
        std.Io.Dir.cwd().createDir(io, component.path, .default_dir) catch |err| switch (err) {
            error.PathAlreadyExists => {},
            // A folder that is there may still refuse one (no rights in
            // its parent): only a folder that is not there stops the walk.
            else => {
                const stat = std.Io.Dir.cwd().statFile(io, component.path, .{}) catch return err;
                if (stat.kind != .directory) return err;
            },
        };
    }
}

/// **Append `line` and a newline to the log at `path`**, creating its folder.
pub fn appendLine(io: std.Io, path: []const u8, line: []const u8) !void {
    if (std.fs.path.dirname(path)) |parent| try makeFolders(io, parent);
    const file = try shared_file.create(.cwd(), io, path, .{});
    defer file.close(io);
    const at = try file.length(io);
    try file.writePositionalAll(io, line, at);
    try file.writePositionalAll(io, "\n", at + line.len);
}

/// `<dir>/<run-id>.jsonl`. Caller frees.
pub fn logPath(allocator: Allocator, dir: []const u8, run_id: []const u8) Allocator.Error![]u8 {
    const file = try std.fmt.allocPrint(allocator, "{s}.jsonl", .{run_id});
    defer allocator.free(file);
    return std.fs.path.join(allocator, &.{ dir, file });
}

// ─── Where the files live ────────────────────────────────────────────────────

/// The environment the folders are read from; null fields are unset.
pub const Env = struct {
    /// `APPDATA` (Windows): the config folder.
    app_data: ?[]const u8 = null,
    /// `LOCALAPPDATA` (Windows): the state folder.
    local_app_data: ?[]const u8 = null,
    /// `USERPROFILE` (Windows) or `HOME` (elsewhere).
    home: ?[]const u8 = null,
    xdg_config_home: ?[]const u8 = null,
    xdg_state_home: ?[]const u8 = null,
};

/// `<config>/zigame/turbo`: beside `permissions.json`. Caller frees.
pub fn policiesDirWith(allocator: Allocator, env: Env) ?[]u8 {
    if (is_windows) {
        if (nonEmpty(env.app_data)) |root| return joinPath(allocator, &.{ root, permissions.app_dir_name, folder_name });
        if (nonEmpty(env.home)) |home| return joinPath(allocator, &.{ home, "AppData", "Roaming", permissions.app_dir_name, folder_name });
        return null;
    }
    if (nonEmpty(env.xdg_config_home)) |root| return joinPath(allocator, &.{ root, permissions.app_dir_name, folder_name });
    if (nonEmpty(env.home)) |home| return joinPath(allocator, &.{ home, ".config", permissions.app_dir_name, folder_name });
    return null;
}

/// `<state>/zigame/turbo`: `%LOCALAPPDATA%`, `$XDG_STATE_HOME`, else
/// `~/.local/state`. Caller frees.
pub fn logsDirWith(allocator: Allocator, env: Env) ?[]u8 {
    return stateDirWith(allocator, env, folder_name);
}

/// `<state>/zigame/<name>`. Caller frees.
pub fn stateDirWith(allocator: Allocator, env: Env, name: []const u8) ?[]u8 {
    if (is_windows) {
        if (nonEmpty(env.local_app_data)) |root| return joinPath(allocator, &.{ root, permissions.app_dir_name, name });
        if (nonEmpty(env.home)) |home| return joinPath(allocator, &.{ home, "AppData", "Local", permissions.app_dir_name, name });
        return null;
    }
    if (nonEmpty(env.xdg_state_home)) |root| return joinPath(allocator, &.{ root, permissions.app_dir_name, name });
    if (nonEmpty(env.home)) |home| return joinPath(allocator, &.{ home, ".local", "state", permissions.app_dir_name, name });
    return null;
}

/// This user's policies folder: `ZIGAME_TURBO_POLICIES`, else the config
/// folder's. **Null in a test build without the override.** Caller frees.
pub fn policiesDir(allocator: Allocator) ?[]u8 {
    return dirFromEnvironment(allocator, policies_override, policiesDirWith);
}

/// This user's run logs folder: `ZIGAME_TURBO_LOGS`, else the state folder's.
/// **Null in a test build without the override.** Caller frees.
pub fn logsDir(allocator: Allocator) ?[]u8 {
    return dirFromEnvironment(allocator, logs_override, logsDirWith);
}

/// The folder `override` names, else what `resolve` makes of this process's environment.
/// **Null in a test build without the override.** Caller frees.
pub fn dirFromEnvironment(allocator: Allocator, override: []const u8, comptime resolve: fn (Allocator, Env) ?[]u8) ?[]u8 {
    var environ = permissions.readEnviron(allocator) orelse return null;
    defer environ.deinit();
    if (environ.get(override)) |requested| {
        if (requested.len > 0) return allocator.dupe(u8, requested) catch null;
    }
    if (builtin.is_test) return null;
    return resolve(allocator, .{
        .app_data = environ.get("APPDATA"),
        .local_app_data = environ.get("LOCALAPPDATA"),
        .home = environ.get(if (is_windows) "USERPROFILE" else "HOME"),
        .xdg_config_home = environ.get("XDG_CONFIG_HOME"),
        .xdg_state_home = environ.get("XDG_STATE_HOME"),
    });
}

fn nonEmpty(value: ?[]const u8) ?[]const u8 {
    const text = value orelse return null;
    return if (text.len == 0) null else text;
}

fn joinPath(allocator: Allocator, parts: []const []const u8) ?[]u8 {
    return std.fs.path.join(allocator, parts) catch null;
}

test {
    _ = @import("turbo_tests.zig");
}
