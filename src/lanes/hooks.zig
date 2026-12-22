//! **Claude Code's lane hooks**.
//! The editor passes the
//! CLI four HTTP hooks (`agent/claude.zig` → `laneArgs`) that post to its own
//! MCP server under `/hooks/<event>`, with a token only the child's
//! environment holds (`mcp/server.zig` checks it before a byte of the body is
//! read). What each answers:
//!
//! - **`PreToolUse`** on the main agent's `Agent` call for a `lane` subagent:
//!   its task (the call's `description`) is kept for the copy's name, and
//!   the call passes with no decision; when no copy can be made (no
//!   checkpoint yet) it is refused, saying why, before Claude Code asks.
//! - **`WorktreeCreate`** (a `lane` subagent with `isolation: worktree` is
//!   starting; its `name` is `agent-<agent_id>`, and nothing else names its
//!   call): `lane_new` keyed by that `agent_id` and named from the oldest
//!   `Agent` call still waiting for its copy, made from the last checkpoint
//!   with its worker started, and the folder answered as `worktreePath`. A
//!   copy not made answers 500 with why: Claude Code 2.1.337 then fails the
//!   `Agent` call and nothing runs (the probe of 2026-12-10).
//! - **`PreToolUse`** on zigame's tools: a subagent's call to a routable tool
//!   gets `updatedInput` with its own `lane` stamped over whatever the model
//!   wrote, and no permission decision — the card or Turbo mode still decides.
//!   The main agent's calls, other tools and other subagents' calls pass as
//!   they are. A `lane` subagent whose copy is gone is refused rather than
//!   let onto the main copy.
//! - **`PreToolUse`** on Claude Code's own tools that ask (`own_tools`:
//!   `Edit`, `Write`, `Bash`…): a lane subagent's call that stays inside its
//!   copy (the file, or the shell's folder) is marked as its lane's, with no
//!   decision, so an Explain or plan turn's approve bridge answers it as any
//!   turn would and its card names the lane; any other call is no lane's.
//!   While the CLI runs in its no-ask mode a plan or Explain turn refuses every
//!   other one here (`TurnGate`): that mode asks the approve bridge nothing.
//! - **`SubagentStop`**: a checkpoint of that lane's copy, which the checkpoint op names `agent: <its task>`.
//! - **`PostToolUseFailure`** on `Agent`: a copy zigame made for a call Claude
//!   Code then failed (its answer came too late, say) is taken away, unless
//!   its subagent worked in it.
//!
//! It also remembers, for the chat, which lane each agent id, each `Agent`
//! call and each stamped tool use id belong to (`laneOfAgent`,
//! `laneOfAgentCall`, `laneOfToolUse`), why a copy was not made
//! (`failureOf`), and what the main agent's next zigame answer should say
//! (`takeNote`: Claude Code shows the model only "HTTP 500"). Every method is
//! safe from any thread: the hooks arrive on the server's connection tasks,
//! the chat asks on the frame.
const std = @import("std");
const builtin = @import("builtin");
const api = @import("../ops/api.zig");
const lane = @import("lane.zig");
const project_mod = @import("../project/project.zig");
const lane_route = @import("../mcp/lane_route.zig");
const server = @import("../mcp/server.zig");

const Allocator = std.mem.Allocator;
const log = @import("../util/log.zig").scoped(.lanes);

/// The prefix of every zigame MCP tool as Claude Code names it (the server
/// is `zigame` in `--mcp-config`).
pub const tool_prefix = "mcp__zigame__";

/// The subagent type whose calls are always stamped (`--agents`).
pub const lane_agent_type = "lane";

/// How many stamped tool use ids are remembered for the chat's cards.
pub const remembered_tool_uses = 512;

/// The longest agent id taken from a hook (Claude Code's are 17 characters).
pub const max_agent_id_len = 64;

/// The longest first line of a subagent's last message put in its checkpoint.
pub const max_summary_len = 120;

pub const Options = struct {
    /// The main copy's folder, absolute: lanes are under it.
    project_root: []const u8,
    /// The editor's session, thread-safe (`Session.threadSafeOps`).
    ops: api.Ops,
    /// Who forwards a call to a lane's worker (the `SubagentStop` checkpoint).
    router: ?lane_route.Router = null,
};

const ToolUse = struct {
    id: []u8,
    lane: []u8,
};

/// How many of the main agent's lane `Agent` calls are remembered.
pub const remembered_agent_calls = 64;

/// The main agent's names for Claude Code's tool that starts a subagent
/// (`Agent`; `Task` before 2.1).
pub fn isAgentTool(tool_name: []const u8) bool {
    return std.mem.eql(u8, tool_name, "Agent") or std.mem.eql(u8, tool_name, "Task");
}

/// **Claude Code's own tools that ask**, and
/// what of a call says where it acts: a lane subagent's call that stays
/// inside its copy is its lane's (`ownCall`), which the approve bridge lets
/// through an Explain or plan turn as any turn would.
pub const OwnTool = struct {
    name: []const u8,
    reach: Reach,

    pub const Reach = union(enum) {
        /// The file the input's member names (absolute, or from the `cwd`).
        file: []const u8,
        /// A shell: its working folder, the hook's `cwd`. The command itself
        /// can reach outside it, which is why an unlisted one asks.
        shell,
        /// Touches no file of the project (the web): the lane's.
        none,
    };
};

/// Every own tool zigame judges for a lane; `agent/claude.zig`'s
/// `pre_tool_use_matcher` names each. `MultiEdit` is an older CLI's.
pub const own_tools = [_]OwnTool{
    .{ .name = "Edit", .reach = .{ .file = "file_path" } },
    .{ .name = "Write", .reach = .{ .file = "file_path" } },
    .{ .name = "MultiEdit", .reach = .{ .file = "file_path" } },
    .{ .name = "NotebookEdit", .reach = .{ .file = "notebook_path" } },
    .{ .name = "Bash", .reach = .shell },
    .{ .name = "PowerShell", .reach = .shell },
    .{ .name = "WebFetch", .reach = .none },
    .{ .name = "WebSearch", .reach = .none },
};

/// The own tool called `tool_name`, or null for any other.
pub fn ownTool(tool_name: []const u8) ?OwnTool {
    for (own_tools) |tool| {
        if (std.mem.eql(u8, tool.name, tool_name)) return tool;
    }
    return null;
}

/// **One `Agent` call for a `lane` subagent**, from its `PreToolUse` to its
/// copy (or why there is none). All strings owned.
const AgentCall = struct {
    tool_use_id: []u8,
    /// Its `description`: the lane's name and label.
    task: []u8,
    /// Its order: `WorktreeCreate` takes the oldest waiting one.
    seq: u64,
    state: enum { waiting, making, made, failed } = .waiting,
    agent_id: []u8 = &.{},
    lane: []u8 = &.{},
    /// Why no copy was made.
    failure: []u8 = &.{},
    /// The main agent has not been told `failure` yet (`takeNote`).
    untold: bool = false,
    /// Claude Code failed the call (`PostToolUseFailure`).
    rejected: bool = false,
    /// Its subagent called a tool or ended: its copy may hold its work.
    worked: bool = false,

    fn deinit(self: AgentCall, allocator: Allocator) void {
        for ([_][]u8{ self.tool_use_id, self.task, self.agent_id, self.lane, self.failure }) |text| allocator.free(text);
    }
};

/// **What the running turn says to the CLI's own tools that change something**
/// (`own_tools`: files and shells). Asked for every one that is no lane's; the
/// answer is why it is refused, or null to let the CLI go on. Safe from any
/// thread.
pub const TurnGate = struct {
    ctx: *anyopaque,
    refuses: *const fn (ctx: *anyopaque) ?[]const u8,
};

/// **Claude Code's plan file**: plan mode has the agent write its plan to
/// `plans/<name>.md` (in the CLI's own folder, or where `plansDirectory`
/// says) before it asks to leave the mode, so that write is part of planning.
pub fn isPlanFile(path: []const u8) bool {
    if (!std.mem.endsWith(u8, path, ".md")) return false;
    var parts = std.mem.splitBackwardsAny(u8, path, "/\\");
    _ = parts.next();
    return std.mem.eql(u8, parts.next() orelse return false, "plans");
}

pub const Hooks = struct {
    allocator: Allocator,
    io: std.Io,
    options: Options,
    token_text: [64]u8,
    mutex: std.Io.Mutex = .init,
    /// agent id → its lane's name (both owned).
    agents: std.StringHashMapUnmanaged([]u8) = .empty,
    /// agent id → what the main agent called it (both owned), from the stream.
    labels: std.StringHashMapUnmanaged([]u8) = .empty,
    /// The last `remembered_tool_uses` stamped calls, oldest first overwritten.
    tool_uses: [remembered_tool_uses]?ToolUse = @splat(null),
    tool_use_next: usize = 0,
    /// The last `remembered_agent_calls` lane `Agent` calls, oldest first overwritten.
    agent_calls: [remembered_agent_calls]?AgentCall = @splat(null),
    agent_call_next: usize = 0,
    agent_call_seq: u64 = 0,
    /// What this turn refuses of the CLI's own tools (`AgentSession`), or null.
    turn_gate: ?TurnGate = null,

    pub fn create(allocator: Allocator, io: std.Io, options: Options) !*Hooks {
        const self = try allocator.create(Hooks);
        errdefer allocator.destroy(self);
        var bytes: [32]u8 = undefined;
        try io.randomSecure(&bytes);
        const root = try allocator.dupe(u8, options.project_root);
        self.* = .{
            .allocator = allocator,
            .io = io,
            .options = options,
            .token_text = std.fmt.bytesToHex(bytes, .lower),
        };
        self.options.project_root = root;
        return self;
    }

    pub fn destroy(self: *Hooks) void {
        freeMap(self.allocator, &self.agents);
        freeMap(self.allocator, &self.labels);
        for (&self.tool_uses) |*slot| if (slot.*) |one| {
            self.allocator.free(one.id);
            self.allocator.free(one.lane);
            slot.* = null;
        };
        for (&self.agent_calls) |*slot| if (slot.*) |one| {
            one.deinit(self.allocator);
            slot.* = null;
        };
        self.allocator.free(self.options.project_root);
        self.allocator.destroy(self);
    }

    /// The secret the CLI's hooks carry (`claude.hooks_token_variable` in
    /// its environment only: never on a command line, in a file or a log).
    pub fn token(self: *const Hooks) []const u8 {
        return &self.token_text;
    }

    /// What the editor's MCP server calls for `/hooks/<event>`, and asks
    /// before it answers a call of the main copy (`takeNote`).
    pub fn handler(self: *Hooks) server.HookHandler {
        return .{ .ctx = self, .token = self.token(), .answer = answerThunk, .note = .{ .ctx = self, .take = noteThunk } };
    }

    fn answerThunk(ctx: *anyopaque, arena: Allocator, event: []const u8, body: []const u8) error{OutOfMemory}!server.HookReply {
        const self: *Hooks = @ptrCast(@alignCast(ctx));
        return self.answer(arena, event, body);
    }

    fn noteThunk(ctx: *anyopaque, arena: Allocator) error{OutOfMemory}!?[]const u8 {
        const self: *Hooks = @ptrCast(@alignCast(ctx));
        return self.takeNote(arena);
    }

    /// **One hook's answer**: `event` is the path's last part
    /// (`WorktreeCreate`), `body` what the CLI posted. Strings in `arena`.
    pub fn answer(self: *Hooks, arena: Allocator, event: []const u8, body: []const u8) error{OutOfMemory}!server.HookReply {
        const root = std.json.parseFromSliceLeaky(std.json.Value, arena, body, .{}) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return .{ .status = .bad_request, .body = "{\"error\":\"the hook's body is not JSON\"}" },
        };
        if (root != .object) return .{ .status = .bad_request, .body = "{\"error\":\"the hook's body is not an object\"}" };
        const fields = root.object;
        if (std.mem.eql(u8, event, "WorktreeCreate")) return self.worktreeCreate(arena, fields);
        if (std.mem.eql(u8, event, "PreToolUse")) return self.preToolUse(arena, fields);
        if (std.mem.eql(u8, event, "SubagentStop")) return self.subagentStop(arena, fields);
        if (std.mem.eql(u8, event, "PostToolUseFailure")) return self.postToolUseFailure(arena, fields);
        return nothing;
    }

    /// The empty answer: the CLI goes on as it would without the hook.
    const nothing: server.HookReply = .{ .body = "{}" };

    fn worktreeCreate(self: *Hooks, arena: Allocator, fields: std.json.ObjectMap) error{OutOfMemory}!server.HookReply {
        const name = stringIn(fields, "name") orelse return refuse(arena, "WorktreeCreate named no worktree");
        const agent_id = if (std.mem.startsWith(u8, name, "agent-")) name["agent-".len..] else name;
        if (!validAgentId(agent_id)) return refuse(arena, "WorktreeCreate named a worktree zigame cannot make a lane for");
        // A subagent that asks again (a CLI that retried) gets its own copy,
        // never the next waiting call's.
        const again = (try self.laneOfAgent(arena, agent_id)) != null;
        const call = if (again) null else try self.takeWaiting(arena, agent_id);
        const task = if (call) |taken| taken.task else try self.labelOf(arena, agent_id);
        const call_id = if (call) |taken| taken.tool_use_id else "";
        const made = self.options.ops.laneNew(arena, .{ .agent_id = agent_id, .label = task }) catch |err| {
            return self.failCopy(arena, call_id, task, try std.fmt.allocPrint(arena, "lane_new failed: {s}", .{@errorName(err)}));
        };
        defer made.deinit();
        if (made.refused.len > 0) return self.failCopy(arena, call_id, task, try std.fmt.allocPrint(arena, "no lane: {s}", .{made.refused}));
        const row = made.lane orelse return self.failCopy(arena, call_id, task, "no lane");
        try self.remember(&self.agents, agent_id, row.name);
        if (call != null and try self.settleMade(call_id, row.name)) {
            // Claude Code failed the call while the copy was being made: no
            // subagent will work in it.
            self.takeAway(arena, agent_id, row.name);
            return refuse(arena, "the Agent call had failed before its copy was made");
        }
        // In this system's separators: Claude Code makes it the subagent's
        // working folder, and on Windows the project-relative `.claude/
        // worktrees/<name>` joined as it is gave `D:\...\proj\.claude/worktrees/...`.
        const relative = try arena.dupe(u8, row.folder);
        std.mem.replaceScalar(u8, relative, '/', std.fs.path.sep);
        const folder = try std.fs.path.join(arena, &.{ self.options.project_root, relative });
        log.info("lane {s} for subagent {s}: {s}", .{ row.name, agent_id, folder });
        return .{ .body = try stringifyAlloc(arena, .{ .hookSpecificOutput = .{ .hookEventName = "WorktreeCreate", .worktreePath = folder } }) };
    }

    /// **No copy**: why, kept for the chat (`failureOf`) and the main agent's
    /// next answer (`takeNote`), then the 500 that makes Claude Code fail the
    /// `Agent` call (never `{}` or a folder that is not there).
    fn failCopy(self: *Hooks, arena: Allocator, call_id: []const u8, task: []const u8, why: []const u8) error{OutOfMemory}!server.HookReply {
        try self.settleFailed(call_id, task, why);
        return refuse(arena, why);
    }

    /// **The main agent's `Agent` call** (no `agent_id`): a `lane` subagent's
    /// task is kept for its copy's name, and the call goes on with no
    /// decision. When zigame knows no copy can be made, it is refused here,
    /// with why: Claude Code would only say "HTTP 500" later.
    fn agentCall(self: *Hooks, arena: Allocator, fields: std.json.ObjectMap) error{OutOfMemory}!server.HookReply {
        const given = fields.get("tool_input") orelse return nothing;
        if (given != .object) return nothing;
        if (!std.mem.eql(u8, stringIn(given.object, "subagent_type") orelse "", lane_agent_type)) return nothing;
        const id = stringIn(fields, "tool_use_id") orelse "";
        const task = clip(firstLine(stringIn(given.object, "description") orelse ""), lane.max_text_len);
        const why = try lane.whyNoLane(arena, self.io, self.options.project_root);
        try self.addAgentCall(id, task, why);
        const reason = why orelse return nothing;
        log.info("lane subagent \"{s}\" refused: {s}", .{ task, reason });
        return .{ .body = try stringifyAlloc(arena, .{ .hookSpecificOutput = .{
            .hookEventName = "PreToolUse",
            .permissionDecision = "deny",
            .permissionDecisionReason = try std.fmt.allocPrint(arena, "zigame cannot start a lane subagent now: {s}. Make a checkpoint first (the checkpoint tool), then start it again, or do the work on the main copy yourself.", .{reason}),
        } }) };
    }

    /// **Claude Code failed an `Agent` call.** A copy zigame made for it that
    /// no subagent will use (its `WorktreeCreate` failed on Claude Code's
    /// side: an answer too late, say) is taken away; one whose subagent
    /// worked, or any other failure's, stays.
    fn postToolUseFailure(self: *Hooks, arena: Allocator, fields: std.json.ObjectMap) error{OutOfMemory}!server.HookReply {
        if (stringIn(fields, "agent_id") != null) return nothing;
        if (!isAgentTool(stringIn(fields, "tool_name") orelse "")) return nothing;
        const id = stringIn(fields, "tool_use_id") orelse return nothing;
        const why = clip(firstLine(stringIn(fields, "error") orelse ""), lane.max_text_len);
        const unused = try self.rejectCall(arena, id, why) orelse return nothing;
        self.takeAway(arena, unused.agent_id, unused.lane);
        return nothing;
    }

    fn preToolUse(self: *Hooks, arena: Allocator, fields: std.json.ObjectMap) error{OutOfMemory}!server.HookReply {
        const tool_name = stringIn(fields, "tool_name") orelse return nothing;
        // The main agent's own calls carry no agent id: the main copy's.
        const agent_id = stringIn(fields, "agent_id") orelse {
            if (isAgentTool(tool_name)) return self.agentCall(arena, fields);
            if (ownTool(tool_name)) |tool| return self.mainCopyCall(arena, fields, tool);
            return nothing;
        };
        if (ownTool(tool_name)) |tool| return self.ownCall(arena, fields, agent_id, tool);
        if (!std.mem.startsWith(u8, tool_name, tool_prefix)) return nothing;
        if (!lane_route.routable(tool_name[tool_prefix.len..])) return nothing;
        const is_lane_type = std.mem.eql(u8, stringIn(fields, "agent_type") orelse "", lane_agent_type);
        const lane_name = (try self.laneFor(arena, agent_id)) orelse {
            // Another kind of subagent (Explore, the person's own) works on
            // the main copy, as it does without lanes.
            if (!is_lane_type) return nothing;
            return noCopy(arena);
        };
        if (stringIn(fields, "cwd")) |cwd| if (!lane.inLaneFolder(cwd, lane_name)) {
            log.warn("subagent {s} called {s} from {s}, outside lane {s}'s folder; its lane is stamped all the same", .{ agent_id, tool_name, cwd, lane_name });
        };
        var input: std.json.ObjectMap = .empty;
        if (fields.get("tool_input")) |given| if (given == .object) {
            var iterator = given.object.iterator();
            while (iterator.next()) |entry| try input.put(arena, entry.key_ptr.*, entry.value_ptr.*);
        };
        try input.put(arena, lane_route.argument, .{ .string = lane_name });
        if (stringIn(fields, "tool_use_id")) |id| try self.rememberToolUse(id, lane_name);
        self.markWorked(agent_id);
        return .{ .body = try stringifyAlloc(arena, .{ .hookSpecificOutput = .{
            .hookEventName = "PreToolUse",
            .updatedInput = std.json.Value{ .object = input },
        } }) };
    }

    /// The refusal for a `lane` subagent zigame has no copy for.
    fn noCopy(arena: Allocator) error{OutOfMemory}!server.HookReply {
        return .{ .body = try stringifyAlloc(arena, .{ .hookSpecificOutput = .{
            .hookEventName = "PreToolUse",
            .permissionDecision = "deny",
            .permissionDecisionReason = "zigame has no copy for this lane subagent (its lane was removed?), and a lane subagent never acts on the main copy. Stop and report this.",
        } }) };
    }

    /// **The CLI's own tool on the main copy**: no decision, unless this turn
    /// refuses it (`TurnGate`). The web is not refused: it changes nothing.
    fn mainCopyCall(self: *Hooks, arena: Allocator, fields: std.json.ObjectMap, tool: OwnTool) error{OutOfMemory}!server.HookReply {
        const gate = self.turn_gate orelse return nothing;
        switch (tool.reach) {
            .none => return nothing,
            .shell => {},
            .file => |member| if (fields.get("tool_input")) |given| if (given == .object) {
                if (isPlanFile(stringIn(given.object, member) orelse "")) return nothing;
            },
        }
        const reason = gate.refuses(gate.ctx) orelse return nothing;
        log.info("{s} refused: {s}", .{ tool.name, reason });
        return .{ .body = try stringifyAlloc(arena, .{ .hookSpecificOutput = .{
            .hookEventName = "PreToolUse",
            .permissionDecision = "deny",
            .permissionDecisionReason = reason,
        } }) };
    }

    /// **A subagent's own tool** (`Edit`, `Bash`…): one that stays inside its
    /// lane's folder is marked as its lane's (`laneOfToolUse`), which the
    /// approve bridge lets through an Explain or plan turn as any turn would,
    /// and which names the lane on its card. No
    /// decision either way: the CLI's allow list, the card or Turbo mode
    /// decides, and in those turns an unmarked call is refused. A `lane`
    /// subagent with no copy is refused here.
    fn ownCall(self: *Hooks, arena: Allocator, fields: std.json.ObjectMap, agent_id: []const u8, tool: OwnTool) error{OutOfMemory}!server.HookReply {
        const lane_name = (try self.laneFor(arena, agent_id)) orelse {
            if (!std.mem.eql(u8, stringIn(fields, "agent_type") orelse "", lane_agent_type)) return self.mainCopyCall(arena, fields, tool);
            return noCopy(arena);
        };
        const cwd = stringIn(fields, "cwd") orelse "";
        const inside = switch (tool.reach) {
            .file => |member| blk: {
                const given = fields.get("tool_input") orelse break :blk false;
                if (given != .object) break :blk false;
                break :blk try self.insideLane(arena, lane_name, stringIn(given.object, member) orelse break :blk false, cwd);
            },
            .shell => cwd.len > 0 and try self.insideLane(arena, lane_name, cwd, ""),
            .none => true,
        };
        if (!inside) {
            log.info("subagent {s}'s {s} acts outside lane {s}'s folder (from {s}): not the lane's", .{ agent_id, tool.name, lane_name, cwd });
            return self.mainCopyCall(arena, fields, tool);
        }
        if (stringIn(fields, "tool_use_id")) |id| try self.rememberToolUse(id, lane_name);
        self.markWorked(agent_id);
        return nothing;
    }

    /// **Whether `path` is inside lane `name`'s folder**: absolute, or from
    /// `cwd`; `..` resolved, and neither a `.git` part (the copy's link to
    /// the repository) nor a link on the way (`Project.writableUnder`). A
    /// path with no folder to read it from is not.
    fn insideLane(self: *Hooks, arena: Allocator, name: []const u8, path: []const u8, cwd: []const u8) error{OutOfMemory}!bool {
        if (path.len == 0) return false;
        const relative = try lane.relativeFolder(arena, name);
        const folder = try std.fs.path.resolve(arena, &.{ self.options.project_root, relative });
        const target = if (std.fs.path.isAbsolute(path))
            try std.fs.path.resolve(arena, &.{path})
        else if (std.fs.path.isAbsolute(cwd))
            try std.fs.path.resolve(arena, &.{ cwd, path })
        else
            return false;
        if (target.len < folder.len) return false;
        const head = target[0..folder.len];
        const same = if (builtin.os.tag == .windows) std.ascii.eqlIgnoreCase(head, folder) else std.mem.eql(u8, head, folder);
        if (!same) return false;
        if (target.len > folder.len and target[folder.len] != std.fs.path.sep) return false;
        return project_mod.writableUnder(self.io, head, target);
    }

    fn subagentStop(self: *Hooks, arena: Allocator, fields: std.json.ObjectMap) error{OutOfMemory}!server.HookReply {
        const agent_id = stringIn(fields, "agent_id") orelse return nothing;
        const lane_name = (try self.laneFor(arena, agent_id)) orelse return nothing;
        self.markWorked(agent_id);
        const router = self.options.router orelse return nothing;
        const task = try self.labelOf(arena, agent_id);
        const what = if (task.len > 0) task else firstLine(stringIn(fields, "last_assistant_message") orelse "");
        // The checkpoint op puts `agent: ` before it (`Session.checkpoint_prefix`).
        const summary = if (what.len > 0) clip(what, max_summary_len) else "its task, done";
        const arguments = try stringifyAlloc(arena, .{ .summary = summary });
        switch (try router.forward(arena, lane_name, "checkpoint", arguments)) {
            .result => log.info("lane {s}: checkpoint \"{s}\" at its subagent's end", .{ lane_name, summary }),
            .rpc_error => |problem| log.warn("lane {s}: no checkpoint at its subagent's end: {s}", .{ lane_name, problem.message }),
            .failed => |why| log.warn("lane {s}: no checkpoint at its subagent's end: {s}", .{ lane_name, why }),
            .not_running => log.warn("lane {s}: no checkpoint at its subagent's end: its worker is not running", .{lane_name}),
        }
        return nothing;
    }

    /// **What the main agent called a subagent** (the stream's
    /// `task_started.description`): kept for its lane's record and its
    /// checkpoint. A lane already made gets it in its record now. Called on
    /// the frame, so it never asks the session (whose thread-safe ops wait
    /// for the frame).
    pub fn label(self: *Hooks, agent_id: []const u8, text: []const u8) void {
        if (!validAgentId(agent_id) or text.len == 0) return;
        const words = clip(firstLine(text), lane.max_text_len);
        self.remember(&self.labels, agent_id, words) catch return;
        var arena_state = std.heap.ArenaAllocator.init(self.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const name = (self.laneOfAgent(arena, agent_id) catch return) orelse return;
        const folder = lane.relativeFolder(arena, name) catch return;
        const path = std.fs.path.join(arena, &.{ self.options.project_root, folder }) catch return;
        var record = lane.readRecord(arena, self.io, path);
        if (record.label.len > 0) return;
        record.label = words;
        lane.writeRecord(arena, self.io, path, record) catch |err| log.warn("lane {s}: its label was not written: {s}", .{ name, @errorName(err) });
    }

    /// The lane `agent_id`'s calls go to, copied into `arena`; null when it
    /// has none.
    pub fn laneOfAgent(self: *Hooks, arena: Allocator, agent_id: []const u8) error{OutOfMemory}!?[]const u8 {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const found = self.agents.get(agent_id) orelse return null;
        return try arena.dupe(u8, found);
    }

    /// The lane a stamped call was for (its `tool_use_id`), copied into
    /// `arena`; null when no lane's call had it.
    pub fn laneOfToolUse(self: *Hooks, arena: Allocator, tool_use_id: []const u8) error{OutOfMemory}!?[]const u8 {
        if (tool_use_id.len == 0) return null;
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        for (self.tool_uses) |slot| if (slot) |one| {
            if (std.mem.eql(u8, one.id, tool_use_id)) return try arena.dupe(u8, one.lane);
        };
        return null;
    }

    /// The lane `agent_id` was given, or the one whose record names it (an
    /// editor started again under a running CLI); null when there is none.
    fn laneFor(self: *Hooks, arena: Allocator, agent_id: []const u8) error{OutOfMemory}!?[]const u8 {
        if (try self.laneOfAgent(arena, agent_id)) |name| return name;
        if (!validAgentId(agent_id)) return null;
        const list = self.options.ops.laneLs(arena) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return null,
        };
        defer list.deinit();
        for (list.lanes) |row| {
            if (row.missing or !std.mem.eql(u8, row.agent_id, agent_id)) continue;
            try self.remember(&self.agents, agent_id, row.name);
            return try arena.dupe(u8, row.name);
        }
        return null;
    }

    /// What the main agent called subagent `agent_id`: the stream's words,
    /// else its `Agent` call's.
    fn labelOf(self: *Hooks, arena: Allocator, agent_id: []const u8) error{OutOfMemory}![]const u8 {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.labels.get(agent_id)) |found| return try arena.dupe(u8, found);
        for (self.agent_calls) |slot| if (slot) |call| {
            if (std.mem.eql(u8, call.agent_id, agent_id)) return try arena.dupe(u8, call.task);
        };
        return "";
    }

    /// The lane the main agent's `Agent` call `tool_use_id` was given, copied
    /// into `arena`; null while it has none (the chat names its group by it).
    pub fn laneOfAgentCall(self: *Hooks, arena: Allocator, tool_use_id: []const u8) error{OutOfMemory}!?[]const u8 {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const call = self.agentCallAt(tool_use_id) orelse return null;
        if (call.lane.len == 0) return null;
        return try arena.dupe(u8, call.lane);
    }

    /// **Why no copy was made** for the `Agent` call `tool_use_id`, copied
    /// into `arena`; null when one was, or is still being made.
    pub fn failureOf(self: *Hooks, arena: Allocator, tool_use_id: []const u8) error{OutOfMemory}!?[]const u8 {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const call = self.agentCallAt(tool_use_id) orelse return null;
        if (call.failure.len == 0) return null;
        return try arena.dupe(u8, call.failure);
    }

    /// **What the main agent's next zigame answer says**: each lane subagent
    /// whose copy could not be made since the last answer, and why, once.
    /// Claude Code shows the model only "WorktreeCreate hook failed: … HTTP
    /// 500", never the hook's words. Null when there is nothing to tell.
    pub fn takeNote(self: *Hooks, arena: Allocator) error{OutOfMemory}!?[]const u8 {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        var text: std.Io.Writer.Allocating = .init(arena);
        for (&self.agent_calls) |*slot| if (slot.*) |*call| {
            if (!call.untold) continue;
            call.untold = false;
            if (text.written().len > 0) text.writer.writeByte('\n') catch return error.OutOfMemory;
            text.writer.print("zigame: the lane subagent \"{s}\" did not start: its copy of the project could not be made ({s}). Nothing ran on the main copy.", .{
                if (call.task.len > 0) call.task else "(no description)",
                call.failure,
            }) catch return error.OutOfMemory;
        };
        return if (text.written().len > 0) text.written() else null;
    }

    /// The remembered call `tool_use_id`; the caller holds the mutex.
    fn agentCallAt(self: *Hooks, tool_use_id: []const u8) ?*AgentCall {
        if (tool_use_id.len == 0) return null;
        for (&self.agent_calls) |*slot| if (slot.*) |*call| {
            if (std.mem.eql(u8, call.tool_use_id, tool_use_id)) return call;
        };
        return null;
    }

    /// Keep a lane `Agent` call: waiting for its copy, or already refused.
    fn addAgentCall(self: *Hooks, tool_use_id: []const u8, task: []const u8, refused: ?[]const u8) error{OutOfMemory}!void {
        var call: AgentCall = .{
            .tool_use_id = try self.allocator.dupe(u8, tool_use_id),
            .task = &.{},
            .seq = 0,
        };
        errdefer call.deinit(self.allocator);
        call.task = try self.allocator.dupe(u8, task);
        if (refused) |why| {
            call.state = .failed;
            call.failure = try self.allocator.dupe(u8, why);
        }
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.agent_call_seq += 1;
        call.seq = self.agent_call_seq;
        const slot = &self.agent_calls[self.agent_call_next];
        if (slot.*) |old| old.deinit(self.allocator);
        slot.* = call;
        self.agent_call_next = (self.agent_call_next + 1) % remembered_agent_calls;
    }

    /// The oldest `Agent` call still waiting for its copy, now subagent
    /// `agent_id`'s: its id and task, copied into `arena`.
    fn takeWaiting(self: *Hooks, arena: Allocator, agent_id: []const u8) error{OutOfMemory}!?struct { tool_use_id: []const u8, task: []const u8 } {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        var oldest: ?*AgentCall = null;
        for (&self.agent_calls) |*slot| if (slot.*) |*call| {
            if (call.state != .waiting or call.rejected) continue;
            if (oldest == null or call.seq < oldest.?.seq) oldest = call;
        };
        const call = oldest orelse return null;
        const id_copy = try self.allocator.dupe(u8, agent_id);
        self.allocator.free(call.agent_id);
        call.agent_id = id_copy;
        call.state = .making;
        return .{ .tool_use_id = try arena.dupe(u8, call.tool_use_id), .task = try arena.dupe(u8, call.task) };
    }

    /// Call `tool_use_id` has its copy, `lane_name`. True when Claude Code
    /// failed the call meanwhile.
    fn settleMade(self: *Hooks, tool_use_id: []const u8, lane_name: []const u8) error{OutOfMemory}!bool {
        const name_copy = try self.allocator.dupe(u8, lane_name);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const call = self.agentCallAt(tool_use_id) orelse {
            self.allocator.free(name_copy);
            return false;
        };
        self.allocator.free(call.lane);
        call.lane = name_copy;
        call.state = .made;
        if (!call.rejected) return false;
        call.state = .failed;
        if (call.failure.len == 0) call.failure = try self.allocator.dupe(u8, late_sentence);
        return true;
    }

    /// Why a copy made after Claude Code gave up on it is gone.
    const late_sentence = "its copy was ready only after Claude Code had failed the call, so it was taken away";

    /// No copy for call `tool_use_id` (or, with none, for a subagent whose
    /// call zigame never saw), and why: the main agent is told next.
    fn settleFailed(self: *Hooks, tool_use_id: []const u8, task: []const u8, why: []const u8) error{OutOfMemory}!void {
        const why_copy = try self.allocator.dupe(u8, why);
        {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            if (self.agentCallAt(tool_use_id)) |call| {
                self.allocator.free(call.failure);
                call.failure = why_copy;
                call.state = .failed;
                call.untold = true;
                return;
            }
        }
        defer self.allocator.free(why_copy);
        try self.addAgentCall("", task, why);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const newest = (self.agent_call_next + remembered_agent_calls - 1) % remembered_agent_calls;
        if (self.agent_calls[newest]) |*call| call.untold = true;
    }

    /// Claude Code failed call `tool_use_id` with `why`. The copy to take
    /// away now (copied into `arena`): one made for it that its subagent
    /// never worked in, when Claude Code says the copy is what failed. A copy
    /// still being made is taken away by its maker (`settleMade`).
    fn rejectCall(self: *Hooks, arena: Allocator, tool_use_id: []const u8, why: []const u8) error{OutOfMemory}!?struct { agent_id: []const u8, lane: []const u8 } {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const call = self.agentCallAt(tool_use_id) orelse return null;
        call.rejected = true;
        switch (call.state) {
            // Failed before its copy was asked for (denied, say).
            .waiting => call.state = .failed,
            .making, .failed => return null,
            .made => {
                if (call.worked or std.mem.indexOf(u8, why, "WorktreeCreate") == null) return null;
                call.state = .failed;
                if (call.failure.len == 0) call.failure = try self.allocator.dupe(u8, why);
                return .{ .agent_id = try arena.dupe(u8, call.agent_id), .lane = try arena.dupe(u8, call.lane) };
            },
        }
        if (call.failure.len == 0) call.failure = try self.allocator.dupe(u8, why);
        return null;
    }

    /// Subagent `agent_id` called a tool or ended: its copy may hold work.
    fn markWorked(self: *Hooks, agent_id: []const u8) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        for (&self.agent_calls) |*slot| if (slot.*) |*call| {
            if (std.mem.eql(u8, call.agent_id, agent_id)) call.worked = true;
        };
    }

    /// **Take away a copy nobody will use**: its worker stopped, its folder
    /// and branch deleted (it holds no work), and its subagent forgotten.
    fn takeAway(self: *Hooks, arena: Allocator, agent_id: []const u8, lane_name: []const u8) void {
        self.forget(agent_id);
        const removed = self.options.ops.laneRm(arena, .{ .name = lane_name, .discard = true }) catch |err| {
            log.warn("lane {s}: not taken away after its Agent call failed: {s}", .{ lane_name, @errorName(err) });
            return;
        };
        defer removed.deinit();
        if (removed.refused.len > 0) {
            log.warn("lane {s}: not taken away after its Agent call failed: {s}", .{ lane_name, removed.refused });
        } else {
            log.info("lane {s} taken away: Claude Code failed its Agent call before its subagent started", .{lane_name});
        }
    }

    fn forget(self: *Hooks, agent_id: []const u8) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.agents.fetchRemove(agent_id)) |entry| {
            self.allocator.free(entry.key);
            self.allocator.free(entry.value);
        }
    }

    fn remember(self: *Hooks, map: *std.StringHashMapUnmanaged([]u8), key: []const u8, value: []const u8) error{OutOfMemory}!void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const value_copy = try self.allocator.dupe(u8, value);
        errdefer self.allocator.free(value_copy);
        const entry = try map.getOrPut(self.allocator, key);
        if (entry.found_existing) {
            self.allocator.free(entry.value_ptr.*);
        } else {
            entry.key_ptr.* = self.allocator.dupe(u8, key) catch |err| {
                map.removeByPtr(entry.key_ptr);
                return err;
            };
        }
        entry.value_ptr.* = value_copy;
    }

    fn rememberToolUse(self: *Hooks, id: []const u8, lane_name: []const u8) error{OutOfMemory}!void {
        const id_copy = try self.allocator.dupe(u8, id);
        errdefer self.allocator.free(id_copy);
        const lane_copy = try self.allocator.dupe(u8, lane_name);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const slot = &self.tool_uses[self.tool_use_next];
        if (slot.*) |old| {
            self.allocator.free(old.id);
            self.allocator.free(old.lane);
        }
        slot.* = .{ .id = id_copy, .lane = lane_copy };
        self.tool_use_next = (self.tool_use_next + 1) % remembered_tool_uses;
    }
};

fn freeMap(allocator: Allocator, map: *std.StringHashMapUnmanaged([]u8)) void {
    var iterator = map.iterator();
    while (iterator.next()) |entry| {
        allocator.free(entry.key_ptr.*);
        allocator.free(entry.value_ptr.*);
    }
    map.deinit(allocator);
}

/// A failed hook: Claude Code does not make the subagent's worktree, so the
/// subagent never starts on the main copy. Verified with Claude Code 2.1.337
/// on 2026-12-10: a 500 fails the `Agent` call ("WorktreeCreate hook failed:
/// … HTTP 500", the body unread), with no fallback to its own worktree or the
/// main checkout, and no `SubagentStop`; so does a 200 whose path is not a
/// folder. Never answer `{}` or a folder that is not there.
fn refuse(arena: Allocator, why: []const u8) error{OutOfMemory}!server.HookReply {
    log.warn("lane hook refused: {s}", .{why});
    return .{ .status = .internal_server_error, .body = try stringifyAlloc(arena, .{ .@"error" = why }) };
}

/// An agent id zigame takes: 1 to `max_agent_id_len` letters, digits, `-`
/// and `_` (Claude Code's are hex).
pub fn validAgentId(id: []const u8) bool {
    if (id.len == 0 or id.len > max_agent_id_len) return false;
    for (id) |byte| switch (byte) {
        'a'...'z', 'A'...'Z', '0'...'9', '-', '_' => {},
        else => return false,
    };
    return true;
}

fn stringIn(fields: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    const value = fields.get(key) orelse return null;
    return if (value == .string) value.string else null;
}

fn firstLine(text: []const u8) []const u8 {
    const trimmed = std.mem.trim(u8, text, " \t\r\n");
    const end = std.mem.indexOfAny(u8, trimmed, "\r\n") orelse trimmed.len;
    return std.mem.trim(u8, trimmed[0..end], " \t");
}

/// At most `limit` bytes, cut on a UTF-8 boundary.
fn clip(text: []const u8, limit: usize) []const u8 {
    if (text.len <= limit) return text;
    var end = limit;
    while (end > 0 and (text[end] & 0xC0) == 0x80) end -= 1;
    return text[0..end];
}

fn stringifyAlloc(arena: Allocator, value: anytype) error{OutOfMemory}![]const u8 {
    return std.json.Stringify.valueAlloc(arena, value, .{}) catch return error.OutOfMemory;
}

test {
    _ = @import("hooks_tests.zig");
}
