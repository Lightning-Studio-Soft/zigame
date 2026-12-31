//! `tools/list` and `tools/call` for the MCP server. The list is generated from
//! `api.tools`; a call maps JSON arguments onto an `api.*Request`, invokes the
//! op, and renders the MCP result (`content` blocks, `isError`). Nothing here
//! knows about HTTP or JSON-RPC ids — `server.zig` does the framing.
//!
//! This file is the dispatch: `call`, `callTool`'s switch and the approval and
//! checkpoint rules every call passes. The handlers live in one file per area
//! (`scene_tools.zig`, `playtest_tools.zig`, `game_tools.zig`, `system_tools.zig`,
//! `settings_tools.zig`, `asset_tools.zig`, `history_tools.zig`, `build_tools.zig`,
//! `package_tools.zig`), and the argument reader and result writers they share
//! in `tool_args.zig`.
const std = @import("std");
const api = @import("../ops/api.zig");
const picture_errors = @import("../ops/picture_errors.zig");
const resources = @import("resources.zig");
const codex_hook = @import("../agent/codex_hook.zig");
const permissions = @import("../project/permissions.zig");
const ask_ops = @import("../ops/ask_ops.zig");
const scene_tools = @import("scene_tools.zig");
const playtest_tools = @import("playtest_tools.zig");
const play_look_tool = @import("play_look_tool.zig");
const game_tools = @import("game_tools.zig");
const player_tools = @import("player_tools.zig");
const subtitle_tools = @import("subtitle_tools.zig");
const color_tools = @import("color_tools.zig");
const system_tools = @import("system_tools.zig");
const nav_tools = @import("nav_tools.zig");
const copies_tools = @import("copies_tools.zig");
const body_tools = @import("body_tools.zig");
const pose_tools = @import("pose_tools.zig");
const shape_tools = @import("shape_tools.zig");
const clip_tools = @import("clip_tools.zig");
const settings_tools = @import("settings_tools.zig");
const asset_tools = @import("asset_tools.zig");
const asset_render_tools = @import("asset_render_tools.zig");
const tripo_tools = @import("tripo_tools.zig");
const history_tools = @import("history_tools.zig");
const build_tools = @import("build_tools.zig");
const package_tools = @import("package_tools.zig");
const authoring_tools = @import("authoring_tools.zig");
const timeline_tools = @import("timeline_tools.zig");
const effect_tools = @import("effect_tools.zig");
const lane_tools = @import("lane_tools.zig");
const merge_lane_tool = @import("merge_lane_tool.zig");
pub const lane_route = @import("lane_route.zig");
/// Codex's lane sessions (`lane_session_tools.zig`): `lane_agent`, `lane_wait`,
/// and a session's calls pinned to its lane.
pub const lane_session_tools = @import("lane_session_tools.zig");
const tool_args = @import("tool_args.zig");
const old_name = @import("../ecs/old_name.zig");
/// What the agent hears of the old names it says.
pub const old_name_note = @import("old_name_note.zig");

/// The person's edit trail of one copy (`ops/edit_trail.zig`), which `Context`
/// and `server.Options` carry.
pub const EditTrail = @import("../ops/edit_trail.zig").EditTrail;

const Stringify = std.json.Stringify;

const Args = tool_args.Args;
const writeTextBlock = tool_args.writeTextBlock;
const writeTextResult = tool_args.writeTextResult;

/// Everything a call needs besides its arguments.
pub const Context = struct {
    /// Per-request arena: every allocation made while serving a call lives here.
    arena: std.mem.Allocator,
    /// Reads back files the ops wrote (screenshot PNGs).
    io: std.Io,
    ops: api.Ops,
    /// Directory that project-relative op paths resolve against.
    project_dir: []const u8 = ".",
    /// The interactive host behind the `approve` tool; null answers every
    /// prompt with `approve_no_host_reply`.
    approve: ?ApproveHandler = null,
    /// What refuses a tool right now — the hosted agent's read-only turn
    /// (Explain) refuses every one that mutates; null refuses nothing.
    gate: ?ToolGate = null,
    /// **The call is the person's own** — a `/` command typed in the chat
    /// (`editor/slash_commands.zig`). A project tool then runs without the
    /// first-use approval (the person typed it) and makes no checkpoint of
    /// its own (the command makes its `edit:` one). False for every call
    /// that comes over MCP, which is the agent's.
    person: bool = false,
    /// The one-call passes the person's approvals left for project tools
    /// (`ProjectToolGrants`). Null keeps none, so every agent call of a
    /// project tool asks through the bridge.
    grants: ?*ProjectToolGrants = null,
    /// Counts the agent's edits since its last `checkpoint` and adds a
    /// reminder to the reply of every `CheckpointReminder.every`th.
    /// Null reminds nothing; a
    /// person's own call (`person`) never counts.
    reminder: ?*CheckpointReminder = null,
    /// **The person's edit trail in this copy** (`ops/edit_trail.zig`): an
    /// agent call's answer carries what the person changed since its last
    /// one (`withNote`), and the call is a window in which a file changing
    /// on disk is the agent's own. Null tells nothing; a person's own call
    /// (`person`) neither hears nor counts.
    edit_trail: ?*EditTrail = null,
    /// **The client's approvals are the editor's cards**: the editor's own
    /// agent, whose `--mcp-config` sends `x-zigame-approvals: card` to a server
    /// with an `approve` host. Its `tools/list` then leaves out
    /// `_meta["anthropic/requiresUserInteraction"]`: Claude Code refuses such a
    /// tool outright under `--permission-prompt-tool` (2.1.322: "MCP tool
    /// requires user interaction; not supported via --permission-prompt-tool"),
    /// and there the approval card is the interaction (no such tool is on the
    /// default allowlist; Always allow is a card's click). Every other
    /// client keeps the mark.
    approvals_by_card: bool = false,
    /// **Lanes**: who forwards a call that names a
    /// `lane` to that lane's worker (`lane_route.zig`). The editor and
    /// `zigame mcp` hand one in; null serves no lanes, and `tools/list` then
    /// offers no `lane` argument.
    lanes: ?lane_route.Router = null,
    /// **Codex's lane sessions**:
    /// who starts one for `lane_agent`, answers `lane_wait`, knows a
    /// session's token, and has the news of one that ended for the main
    /// agent's next answer. Only the editor hands one in.
    lane_sessions: ?lane_session_tools.LaneSessions = null,
    /// **The call is lane session `lane_session`'s** (its token said so,
    /// `server.Options.lane_sessions`): every call is pinned to that lane
    /// (`lane_session_tools.callPinned`). Null: the main agent's.
    lane_session: ?[]const u8 = null,
    /// **What the hooks have to tell the agent** (a lane subagent whose copy
    /// could not be made, and why: Claude Code shows it only "HTTP 500"),
    /// as one more text block on its next answer of the main copy.
    answer_note: ?AnswerNote = null,
    /// **What Blender's jobs came to** since the last answer
    /// (`ops/blender_news.zig`), the same way.
    job_note: ?AnswerNote = null,
    /// The old names this server's answers have said already
    /// (`old_name_note.zig`). Null: each answer says its own.
    old_names: ?*old_name_note.Told = null,
};

/// Who has words for the agent's next answer (`lanes/hooks.zig` →
/// `takeNote`, `ops/blender_background.zig` → `takeNews`): `take` answers them
/// once, in `arena`, or null.
pub const AnswerNote = struct {
    ctx: *anyopaque,
    take: *const fn (ctx: *anyopaque, arena: std.mem.Allocator) error{OutOfMemory}!?[]const u8,
};

/// **A reminder to checkpoint each pass**.
/// The standing instructions say every pass of a big change
/// ends in a `checkpoint`; an agent deep in a long turn forgets (run 2 of the
/// dogfood game went 275 tool calls without one, docs/GAME_QUALITY.md), and
/// then a crash loses everything and Undo can only take back the whole turn.
/// A tool reply is the one thing the agent reads every step, so the reply to
/// every `every`th edit since the last checkpoint carries one more text
/// block. Shared by every connection of a server (atomics); the editor resets
/// it when a turn starts, a successful `checkpoint` call when it lands.
pub const CheckpointReminder = struct {
    since: std.atomic.Value(u32) = .init(0),
    /// **A run of single entity calls**: which kind the last call was (0 none,
    /// 1 `get_entity`, 2 a single edit) and how many of it in a row. An agent
    /// that loops over `get_entity` or `set_component` hears of the batch tool
    /// in the answer itself (`noteRun`).
    run_kind: std.atomic.Value(u8) = .init(0),
    run: std.atomic.Value(u32) = .init(0),
    /// **A run of similar spawns**: the component names of the last `spawn`
    /// (hashed) and how many spawns in a row had the same ones. Many similar
    /// things are one Spawner (`noteSpawn`).
    spawn_shape: std.atomic.Value(u64) = .init(0),
    similar: std.atomic.Value(u32) = .init(0),

    /// Edits between two reminders.
    pub const every: u32 = 25;
    /// The words every reminder starts with, which a test (or a reader of a
    /// transcript) finds it by.
    pub const marker = "zigame reminder:";

    /// The tools whose effect a checkpoint saves and that do NOT make a
    /// checkpoint of their own: the scene, the project's settings and
    /// files. Play-testing (input, steps, play, tests, snapshots), the
    /// selection and the live rows are not edits; the import, package and
    /// prefab doors each make their own checkpoint. `run_lua`, `pose_bones` and
    /// `blend_shapes` are judged by call (`isEditCall`): over MCP a chunk makes none,
    /// so one that changed the scene counts, and so do bones that were turned and
    /// shapes that are worn.
    pub const edits = [_][]const u8{
        "spawn",                "set_component",     "remove_component",      "rename",             "destroy",
        "reparent",             "duplicate",         "transform",             "set_variable",       "set_theme",
        "set_string",           "set_input_map",     "create_scene",          "duplicate_scene",    "rename_scene",
        "set_start_scene",      "set_environment",   "set_window_settings",   "set_audio_settings", "set_rendering_settings",
        "set_physics_settings", "set_snap_settings", "set_metadata_settings", "set_net_settings",   "set_perf_settings",
        "set_camera_bookmark",  "set_tag_color",     "make_ragdoll",          "break_now",          "edit_planet",
        "blender_run",          "blender_export",    "save_scene",            "blender_stage",      "aim",
        "edit_entities",        "unpack_spawner",    "remove_file",           "subtitles",          "set_timeline",
    };

    /// The call of a run whose answer names the batch tool, and every
    /// `run_every`th after it.
    pub const run_first: u32 = 3;
    pub const run_every: u32 = 10;
    /// The words every such line starts with.
    pub const run_marker = "next:";
    /// The single edits `edit_entities` takes as rows.
    const single_edits = [_][]const u8{ "set_component", "remove_component", "rename", "destroy", "spawn" };

    /// Start counting again (a new turn).
    pub fn reset(self: *CheckpointReminder) void {
        self.since.store(0, .monotonic);
        self.run_kind.store(0, .monotonic);
        self.run.store(0, .monotonic);
        self.spawn_shape.store(0, .monotonic);
        self.similar.store(0, .monotonic);
    }

    /// Note one finished call for the run of single entity calls: the line
    /// naming the batch tool when this answer is the `run_first`th of a run
    /// (or every `run_every`th after), written into `buffer`, else null. Any
    /// other tool ends the run. A failed call (`reply` is an error) is not
    /// one of the run's calls and does not end it either.
    pub fn noteRun(self: *CheckpointReminder, tool_name: []const u8, reply: []const u8, buffer: []u8) ?[]const u8 {
        if (std.mem.indexOf(u8, reply, "\"isError\":true") != null) return null;
        const kind: u8 = kind: {
            if (std.mem.eql(u8, tool_name, "get_entity")) break :kind 1;
            for (single_edits) |name| {
                if (std.mem.eql(u8, name, tool_name)) break :kind 2;
            }
            break :kind 0;
        };
        const previous = self.run_kind.swap(kind, .monotonic);
        if (kind == 0) {
            self.run.store(0, .monotonic);
            return null;
        }
        const count: u32 = if (previous == kind) self.run.fetchAdd(1, .monotonic) + 1 else first: {
            self.run.store(1, .monotonic);
            break :first 1;
        };
        if (count < run_first or (count - run_first) % run_every != 0) return null;
        return runText(buffer, kind == 1, count);
    }

    /// The spawn of a run of similar ones whose answer names the Spawner,
    /// and every `run_every`th after it.
    pub const similar_first: u32 = 5;

    /// Note one finished call for the run of similar spawns (the same
    /// component names): the line naming the Spawner when this answer is the
    /// `similar_first`th of a run (or every `run_every`th after), written into
    /// `buffer`, else null. Any other tool, or other components, ends the run;
    /// a failed call (`reply` is an error) neither counts nor ends it.
    pub fn noteSpawn(self: *CheckpointReminder, tool_name: []const u8, arguments: ?std.json.ObjectMap, reply: []const u8, buffer: []u8) ?[]const u8 {
        if (std.mem.indexOf(u8, reply, "\"isError\":true") != null) return null;
        const shape = spawnShape(tool_name, arguments);
        const previous = self.spawn_shape.swap(shape, .monotonic);
        if (shape == 0) {
            self.similar.store(0, .monotonic);
            return null;
        }
        const count: u32 = if (previous == shape) self.similar.fetchAdd(1, .monotonic) + 1 else first: {
            self.similar.store(1, .monotonic);
            break :first 1;
        };
        if (count < similar_first or (count - similar_first) % run_every != 0) return null;
        return std.fmt.bufPrint(buffer, "{s} {d} spawns in a row with the same components. Many similar things are ONE Spawner: keep one as the template, then spawn one entity with \"Spawner\": {{\"prefab\": <template id>, \"burst\": N, \"layout\": \"grid\"}} and variations rows for what differs ({{\"field\": \"RigidBody.mass\", \"min\": [..], \"max\": [..]}}). Its copies are made at Play, never saved; edit_entities {{\"spawner\": id}} reaches them all while it plays.", .{ run_marker, count }) catch run_marker;
    }

    /// The component names of a `spawn` call, hashed (order does not
    /// matter); 0 for any other call.
    fn spawnShape(tool_name: []const u8, arguments: ?std.json.ObjectMap) u64 {
        if (!std.mem.eql(u8, tool_name, "spawn")) return 0;
        const map = arguments orelse return 1;
        const value = map.get("components") orelse return 1;
        if (value != .object) return 1;
        var shape: u64 = 1;
        var iter = value.object.iterator();
        while (iter.next()) |entry| shape +%= std.hash.Wyhash.hash(0x5350_4157, entry.key_ptr.*) | 1;
        return shape;
    }

    /// The line for a run of `count` reads (`get_entity`) or single edits.
    pub fn runText(buffer: []u8, reads: bool, count: u32) []const u8 {
        if (reads) return std.fmt.bufPrint(buffer, "{s} {d} get_entity calls in a row. get_entities reads them all in ONE call: entities: [ids], or filter / component as list_entities takes them; components: [\"Transform\"] keeps each row small.", .{ run_marker, count }) catch run_marker;
        return std.fmt.bufPrint(buffer, "{s} {d} single entity edits in a row. edit_entities makes them all in ONE call, all or nothing: edits: [{{\"entity\": 3, \"component\": \"Transform\", \"fields\": {{...}}}}, ...], each row one call's arguments with do naming it (set_component, the default; remove_component, rename, destroy, spawn).", .{ run_marker, count }) catch run_marker;
    }

    /// Note one finished agent call: its tool, its arguments and the reply it
    /// got. Answers the count of edits since the last checkpoint when this
    /// reply should carry the reminder, else null.
    pub fn note(self: *CheckpointReminder, tool_name: []const u8, arguments: ?std.json.ObjectMap, reply: []const u8) ?u32 {
        // A JSON string escapes its quotes, so this key appears only as the
        // result's own field.
        if (std.mem.indexOf(u8, reply, "\"isError\":true") != null) return null;
        if (std.mem.eql(u8, tool_name, "checkpoint") or std.mem.eql(u8, tool_name, "keep_play_changes")) {
            self.reset();
            return null;
        }
        if (!isEditCall(tool_name, arguments, reply)) return null;
        const count = self.since.fetchAdd(1, .monotonic) + 1;
        return if (count % every == 0) count else null;
    }

    /// Whether this call changed what a checkpoint saves: one of `edits`, or
    /// a `run_lua` chunk that was not `running_only` and touched something
    /// (its reply's `touched` list is not empty).
    fn isEditCall(tool_name: []const u8, arguments: ?std.json.ObjectMap, reply: []const u8) bool {
        for (edits) |name| {
            if (std.mem.eql(u8, name, tool_name)) return true;
        }
        if (std.mem.eql(u8, tool_name, "pose_bones")) return turnsBones(arguments);
        if (std.mem.eql(u8, tool_name, "blend_shapes")) return if (arguments) |map| map.contains("shapes") or map.contains("only") or map.contains("replace") else false;
        if (!std.mem.eql(u8, tool_name, "run_lua")) return false;
        if (arguments) |map| {
            if (map.get("running_only")) |value| {
                if (value == .bool and value.bool) return false;
            }
        }
        return std.mem.indexOf(u8, reply, "\\\"touched\\\":[{") != null or std.mem.indexOf(u8, reply, "\"touched\":[{") != null;
    }

    /// Whether a `pose_bones` call leaves something for a checkpoint: to ask
    /// how a character stands changes nothing, and to keep a pose makes one of
    /// its own, unless told not to.
    fn turnsBones(arguments: ?std.json.ObjectMap) bool {
        const map = arguments orelse return false;
        if (map.get("save_as")) |name| if (name == .string and name.string.len > 0) {
            const checkpoint = map.get("checkpoint") orelse return false;
            return checkpoint == .bool and !checkpoint.bool;
        };
        if (map.get("release_all")) |all| if (all == .bool and all.bool) return true;
        return map.contains("bones") or map.contains("limb");
    }

    /// The reminder's words for `count` edits.
    pub fn text(buffer: []u8, count: u32) []const u8 {
        return std.fmt.bufPrint(buffer, "{s} {d} edits since the last checkpoint. When the pass you are on is finished, call `checkpoint` with a one-line summary of it -- every pass ends checkpointed, so the person can undo one pass instead of the whole game, and a crash loses nothing.", .{ marker, count }) catch marker;
    }
};

/// **One call of a project tool the person just allowed** (D32 as D33
/// amended it, docs/PROJECT_FORMAT.md → "Project tools"): when the CLI asked
/// through the `approve` bridge about `project_<name>` (or `call_project_tool`
/// naming it) and the answer was allow — a click, or the per-user store's
/// "Always allow" — the call that follows runs without the engine asking a
/// second time. The pass is for the digest of the file that registered the
/// tool, and it is USED UP by that call: Allow once is one call, and the next
/// one asks again (the CLI's prompt answered from the store, or a card). What
/// lasts is the person's "Always allow", which the editor's session keeps in
/// the per-user store (`project/permissions.zig`) — not this table. Lives as
/// long as the MCP server, whose connections are served side by side: every
/// method locks (the bridge's grant and the call's take may race).
pub const ProjectToolGrants = struct {
    entries: [max_grants]Grant = undefined,
    count: usize = 0,
    mutex: std.Io.Mutex = .init,

    /// Passes held at once — as many as a project may register
    /// (`project_tools.max_tools`); past it an approval is not kept, so that
    /// tool asks again rather than never.
    pub const max_grants: usize = 64;

    const Grant = struct {
        name: [48]u8,
        name_len: u8,
        digest: u64,
    };

    /// Whether a pass is waiting for `name` as registered by the file of
    /// `digest` (it is not used up).
    pub fn has(self: *ProjectToolGrants, io: std.Io, name: []const u8, digest: u64) bool {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        for (self.entries[0..self.count]) |*entry| {
            if (entry.digest == digest and std.mem.eql(u8, entry.name[0..entry.name_len], name)) return true;
        }
        return false;
    }

    /// **Use up** the pass for `name` at `digest`; whether there was one.
    pub fn take(self: *ProjectToolGrants, io: std.Io, name: []const u8, digest: u64) bool {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        for (self.entries[0..self.count], 0..) |*entry, index| {
            if (entry.digest != digest or !std.mem.eql(u8, entry.name[0..entry.name_len], name)) continue;
            self.entries[index] = self.entries[self.count - 1];
            self.count -= 1;
            return true;
        }
        return false;
    }

    /// Leave a pass for one call, replacing the one `name` had (an older digest).
    pub fn grant(self: *ProjectToolGrants, io: std.Io, name: []const u8, digest: u64) void {
        if (name.len > 48) return;
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        for (self.entries[0..self.count]) |*entry| {
            if (std.mem.eql(u8, entry.name[0..entry.name_len], name)) {
                entry.digest = digest;
                return;
            }
        }
        if (self.count == max_grants) return;
        var entry: Grant = .{ .name = undefined, .name_len = @intCast(name.len), .digest = digest };
        @memcpy(entry.name[0..name.len], name);
        self.entries[self.count] = entry;
        self.count += 1;
    }
};

/// **The engine's own door for a read-only turn**:
/// asked on the listener thread before any tool runs, so a
/// turn that may change nothing cannot, whatever the CLI's permissions let
/// through. `refuses` must be thread-safe (the editor's reads an atomic).
pub const ToolGate = struct {
    ctx: *anyopaque,
    refuses: *const fn (ctx: *anyopaque, tool_name: []const u8) bool,
    /// **A tool the person always denies**: refused in any turn, with
    /// the reason, before it is looked up — a project's own tools too. The
    /// person's own calls (`Context.person`) are theirs. Thread-safe.
    denied: ?*const fn (ctx: *anyopaque, tool_name: []const u8) bool = null,
};

/// What a call to a tool the person always denies answers (`ToolGate.denied`).
pub fn alwaysDeniedRefusal(arena: std.mem.Allocator, tool_name: []const u8) error{OutOfMemory}![]const u8 {
    return std.fmt.allocPrint(arena, "the person always denies {s} in this project, so the engine refuses it without asking. Do not try to get the same effect another way; say what you would have done. They can change it with /permissions.", .{tool_name});
}

/// What a refused call answers. A lane may still be made and changed in such
/// a turn,
/// so the answer says so.
pub const read_only_turn_refusal = "read-only turn: nothing may change in the main copy, so the engine refuses every tool that writes to it. A lane, a copy of the project, may still be made and changed (lane_new or lane_agent, then calls naming its \"lane\"): try things there, or answer from what you can read.";

/// Whether the tool of that name changes project or world state
/// (`api.Tool.mutates`); false for a name that is no tool.
pub fn mutates(name: []const u8) bool {
    const today = api.toolNameToday(name);
    for (api.tools) |tool| {
        if (std.mem.eql(u8, tool.name, today)) return tool.mutates;
    }
    // A project tool may change anything a script can: the engine
    // cannot know it does not, so a read-only turn refuses every one.
    return std.mem.startsWith(u8, name, api.project_tool_prefix);
}

/// Whether `name` is a tool this server serves: a built-in, or a project
/// tool's `project_<name>` (whether that one is registered is its handler's).
pub fn isTool(name: []const u8) bool {
    return std.meta.stringToEnum(ToolName, api.toolNameToday(name)) != null or std.mem.startsWith(u8, name, api.project_tool_prefix);
}

/// What the person's gates answer a call of `name` routed to a lane
/// (`lane_route.zig`) now: refused when the person always denies the tool,
/// else null. A read-only or plan turn does not refuse it: the call
/// changes only the lane's copy, never the main one,
/// and `callTool` still refuses the main copy's writes.
pub fn gateRefusal(ctx: Context, name: []const u8) error{OutOfMemory}!?[]const u8 {
    if (ctx.person) return null;
    const gate = ctx.gate orelse return null;
    if (gate.denied) |denied| {
        if (denied(gate.ctx, name)) return try alwaysDeniedRefusal(ctx.arena, name);
    }
    return null;
}

/// One permission prompt, as the `approve` bridge hands it to the host.
pub const ApprovalRequest = struct {
    /// The CLI's own name for the tool (`mcp__zigame__destroy`, `Bash`).
    tool_name: []const u8,
    /// The tool input re-serialised as minified JSON.
    input_json: []const u8 = "{}",
    tool_use_id: []const u8 = "",
    /// The CLI's suggested permission rules (`[]` when it sent none).
    suggestions_json: []const u8 = "[]",
    /// **What an "Always allow" on it is for** (`project/permissions.zig`):
    /// the engine's name for the tool — `call_project_tool` naming a
    /// project tool is that tool — and a project tool's file digest. Filled
    /// by the bridge (`permissionKey`); null: the key of `tool_name`.
    key: ?permissions.Key = null,
    /// The lane whose session asks (`Context.lane_session`); empty: the main
    /// agent, or a lane the host learns another way (Claude Code's hooks).
    lane: []const u8 = "",
};

/// The permission-prompt bridge behind the `approve` tool:
/// the hosted CLI calls `approve` with the tool it wants to run, and the
/// editor answers with the decision JSON — from the person's per-user store
/// when they always allow that tool here, else after they click the
/// card. `call` runs on the MCP listener thread and blocks it until the answer
/// exists (the CLI is waiting on this very request), so it must never touch the
/// world directly. Returns the text of the tool's single text block —
/// `{"behavior":"allow","updatedInput":…}` or `{"behavior":"deny","message":"…"}`
/// — allocated with `allocator`.
pub const ApproveHandler = struct {
    ctx: *anyopaque,
    call: *const fn (ctx: *anyopaque, allocator: std.mem.Allocator, request: ApprovalRequest) error{OutOfMemory}![]u8,
};

/// What `approve` answers when no interactive host is attached (the stub server,
/// `zigame mcp`): the CLI reports the denial to the model and carries on.
pub const approve_no_host_reply = "{\"behavior\":\"deny\",\"message\":\"no interactive host\"}";

pub const CallError = error{
    /// No tool of that name in `api.tools` (JSON-RPC `-32602`).
    UnknownTool,
    /// The arguments do not fit the tool's schema; `problem` says which (`-32602`).
    InvalidParams,
    OutOfMemory,
    WriteFailed,
};

/// Largest file `readProjectFile` returns (a full-size screenshot fits easily).
pub const max_file_bytes = 32 * 1024 * 1024;

/// Every tool in `api.tools`, by name. The comptime block below keeps the two in
/// step: a tool cannot be listed without a handler or handled without a row.
const ToolName = enum {
    list_entities,
    get_entity,
    get_entities,
    spawn,
    set_component,
    remove_component,
    rename,
    destroy,
    edit_entities,
    load_scene,
    save_scene,
    list_scenes,
    create_scene,
    duplicate_scene,
    rename_scene,
    set_start_scene,
    set_active_scene,
    screenshot,
    capture,
    play_sound,
    play_cue,
    set_variable,
    spawn_now,
    unpack_spawner,
    set_bus_volume,
    get_buses,
    show_screen,
    hide_screen,
    get_screens,
    screen_layout,
    screen_check,
    get_theme,
    list_fonts,
    get_window_settings,
    get_physics_settings,
    get_audio_settings,
    get_rendering_settings,
    get_metadata_settings,
    set_window_settings,
    set_physics_settings,
    set_audio_settings,
    set_rendering_settings,
    set_metadata_settings,
    get_snap_settings,
    set_snap_settings,
    get_environment,
    set_environment,
    get_art_style,
    set_art_style,
    list_camera_bookmarks,
    set_camera_bookmark,
    delete_camera_bookmark,
    list_tag_colors,
    set_tag_color,
    set_agent_model,
    set_theme,
    get_strings,
    set_string,
    subtitles,
    check_colorblind,
    get_input_map,
    set_input_map,
    save_game,
    load_game,
    list_saves,
    keep_save,
    check_saves,
    get_progress,
    reset_progress,
    player_settings,
    start_level,
    get_variables,
    import_asset,
    list_assets,
    remove_file,
    import_assets,
    fetch_asset,
    credit_asset,
    render_asset,
    tripo_check,
    tripo_generate,
    tripo_poll,
    tripo_download,
    tripo_clean,
    tripo_import,
    tripo_jobs,
    make_sound,
    make_music,
    play,
    pause,
    stop,
    step,
    set_time_controls,
    play_from_here,
    restart_from_checkpoint,
    logs,
    check,
    write_agent_files,
    build_native,
    blender_status,
    blender_run,
    blender_stage,
    blender_stages,
    blender_render,
    blender_export,
    art_check_mesh,
    art_check_rig,
    art_check_animation,
    checkpoint,
    list_play_changes,
    keep_play_changes,
    write_publish_workflow,
    how_to,
    get_schema,
    approve,
    ask_person,
    inject_input,
    play_look,
    rumble,
    controllers,
    get_state,
    events,
    probe_pixels,
    run_tests,
    bench,
    snapshot,
    load_snapshot,
    replay,
    list_snapshots,
    list_replays,
    get_timings,
    net_simulate,
    net_status,
    who_is_told,
    judged_shots,
    allow_game_network,
    get_perf,
    get_perf_settings,
    set_perf_settings,
    get_net_settings,
    set_net_settings,
    get_signing,
    set_signing,
    test_signing,
    check_engine_update,
    apply_engine_update,
    rollback_engine_update,
    set_update_channel,
    list_engines,
    fetch_engine,
    keep_engine,
    upgrade_project,
    upgrade_report,
    get_behaviour,
    set_behaviour,
    reparent,
    duplicate,
    list_prefabs,
    make_prefab,
    make_ragdoll,
    break_now,
    ragdoll_pose,
    crowd_stats,
    crowd_spawn,
    crowd_damage,
    crowd_query,
    cloth_stats,
    animation_states,
    animation_graph,
    limb_stats,
    check_creature,
    nav_report,
    nav_route,
    ragdoll_stats,
    pose_bones,
    blend_shapes,
    borrow_clips,
    make_body,
    get_body,
    instantiate,
    apply_prefab,
    revert_overrides,
    transform,
    select,
    get_selection,
    get_debug_draw,
    set_debug_draw,
    history,
    start_history,
    plan_rollback,
    save_version,
    list_versions,
    fork,
    list_forks,
    plan_switch,
    compare,
    list_aside,
    delete_aside,
    edit_trail,
    eval,
    run_lua,
    get_publish_settings,
    set_publish_settings,
    plan_publish,
    publish,
    list_packages,
    add_package,
    update_package,
    remove_package,
    list_project_tools,
    call_project_tool,
    planet_stats,
    regenerate_region,
    edit_planet,
    list_copies,
    edit_copies,
    fighter_frames,
    bake_vat,
    aim,
    place,
    make_texture,
    get_timeline,
    set_timeline,
    timeline_strip,
    play_timeline,
    effects,
    make_effect,
    effect_strip,
    bake_effect,
    lane_new,
    lane_ls,
    lane_stop,
    merge_lane,
    lane_agent,
    lane_wait,
};

comptime {
    // One `mem.eql` per tool per handler name: the quota is a comptime budget,
    // not a runtime one, and it has to grow with the table.
    @setEvalBranchQuota(600_000);
    const handled = @typeInfo(ToolName).@"enum".field_names;
    if (handled.len != api.tools.len) @compileError("mcp/tools.zig: handler count differs from api.tools");
    for (api.tools) |tool| {
        var found = false;
        for (handled) |field_name| {
            if (std.mem.eql(u8, field_name, tool.name)) found = true;
        }
        if (!found) @compileError("mcp/tools.zig: no handler for tool " ++ tool.name);
    }
}

/// Writes the `tools` array of a `tools/list` result: one entry per `api.tools`
/// row, with the MCP annotations derived from `mutates` and
/// `requires_user_interaction`.
pub fn writeToolList(out: *Stringify) Stringify.Error!void {
    try out.beginArray();
    try writeBuiltinTools(out, true, false);
    try out.endArray();
}

/// `writeToolList`, then **the project's own tools**: one
/// `project_<name>` entry per `register_tool` in `tools/*.lua`, read fresh from
/// the session, each marked as asking the person first. A host with no project
/// tools (the stub, a session without Lua) lists the built-ins alone.
pub fn writeToolListWith(ctx: Context, out: *Stringify) CallError!void {
    try out.beginArray();
    const mark_interaction = !ctx.approvals_by_card;
    try writeBuiltinTools(out, mark_interaction, ctx.lanes != null);
    if (ctx.ops.listProjectTools(ctx.arena)) |listed| {
        for (listed.tools) |tool| {
            try out.beginObject();
            try out.objectField("name");
            try out.write(try std.fmt.allocPrint(ctx.arena, "{s}{s}", .{ api.project_tool_prefix, tool.name }));
            try out.objectField("description");
            try out.write(try std.fmt.allocPrint(ctx.arena, "Project tool ({s}): {s} The person approves its first use.", .{ tool.file, tool.description }));
            try out.objectField("inputSchema");
            try writeSchema(out, tool.input_schema, ctx.lanes != null);
            try out.objectField("annotations");
            try out.beginObject();
            try out.objectField("readOnlyHint");
            try out.write(false);
            try out.objectField("destructiveHint");
            try out.write(false);
            try out.endObject();
            if (mark_interaction) {
                try out.objectField("_meta");
                try out.beginObject();
                try out.objectField("anthropic/requiresUserInteraction");
                try out.write(true);
                try out.endObject();
            }
            try out.endObject();
        }
    } else |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {},
    }
    try out.endArray();
}

/// One entry per `api.tools` row; `mark_interaction` writes the
/// `anthropic/requiresUserInteraction` mark (`Context.approvals_by_card`).
fn writeBuiltinTools(out: *Stringify, mark_interaction: bool, lanes: bool) Stringify.Error!void {
    for (api.tools) |tool| {
        try out.beginObject();
        try out.objectField("name");
        try out.write(tool.name);
        try out.objectField("description");
        try out.write(tool.description);
        try out.objectField("inputSchema");
        try writeSchema(out, tool.input_schema, lanes and lane_route.routable(tool.name));
        try out.objectField("annotations");
        try out.beginObject();
        try out.objectField("readOnlyHint");
        try out.write(!tool.mutates);
        try out.objectField("destructiveHint");
        try out.write(tool.requires_user_interaction);
        try out.endObject();
        const interaction = mark_interaction and tool.requires_user_interaction;
        // The one tool every session asks first: a client that loads tools on
        // demand (Claude Code's ToolSearch) has it without searching.
        const always = std.mem.eql(u8, tool.name, "how_to");
        if (interaction or always) {
            try out.objectField("_meta");
            try out.beginObject();
            try out.objectField(if (always) "anthropic/alwaysLoad" else "anthropic/requiresUserInteraction");
            try out.write(true);
            try out.endObject();
        }
        try out.endObject();
    }
}

/// A tool's `inputSchema`, raw, with the `lane` argument added when `lane`
/// (`lane_route.writeSchemaWithLane`).
fn writeSchema(out: *Stringify, schema: []const u8, lane: bool) Stringify.Error!void {
    if (!lane) return out.print("{s}", .{schema});
    try out.beginWriteRaw();
    try lane_route.writeSchemaWithLane(out.writer, schema);
    out.endWriteRaw();
}

/// Serves one `tools/call`. `arguments` is the request's `arguments` object, or
/// null when omitted. Writes the result object into `out`; on `InvalidParams`,
/// `problem.*` describes the offending argument.
///
/// **An old name is served** (docs/PROJECT_FORMAT.md -> "When a name changes"):
/// the tool, its arguments and their words are put in today's names before
/// anything looks at them (a gate, a lane, a handler), and the answer says the
/// new ones.
pub fn call(
    ctx: Context,
    name: []const u8,
    arguments: ?std.json.ObjectMap,
    out: *Stringify,
    problem: *[]const u8,
) CallError!void {
    // Never on a permission answer, which the CLI reads as one JSON text.
    if (std.mem.eql(u8, name, "approve")) return callInTodaysNames(ctx, name, arguments, out, problem);
    var heard: old_name.Heard = .{};
    const before = old_name.listen(&heard);
    defer _ = old_name.listen(before);
    var reply: std.Io.Writer.Allocating = .init(ctx.arena);
    var held: Stringify = .{ .writer = &reply.writer };
    callInTodaysNames(ctx, name, arguments, &held, problem) catch |err| {
        // The problem names today's argument, and the caller said another.
        if (err == error.InvalidParams) if (try old_name_note.text(ctx.arena, ctx.io, ctx.old_names, &heard)) |words| {
            problem.* = try std.fmt.allocPrint(ctx.arena, "{s} ({s})", .{ problem.*, words });
        };
        return err;
    };
    const words = try old_name_note.text(ctx.arena, ctx.io, ctx.old_names, &heard);
    try out.beginWriteRaw();
    try out.writer.writeAll(if (words) |said| try withText(ctx.arena, reply.written(), said) else reply.written());
    out.endWriteRaw();
}

fn callInTodaysNames(ctx: Context, name: []const u8, arguments: ?std.json.ObjectMap, out: *Stringify, problem: *[]const u8) CallError!void {
    const tool = api.findTool(name) orelse return callRouted(ctx, name, arguments, out, problem);
    return callRouted(ctx, tool.name, try api.toolArgumentsToday(ctx.arena, tool, arguments), out, problem);
}

fn callRouted(
    ctx: Context,
    name: []const u8,
    arguments: ?std.json.ObjectMap,
    out: *Stringify,
    problem: *[]const u8,
) CallError!void {
    // A call that names a lane goes to that lane's worker (D54 (3)); it is
    // not one of the main copy's edits, so the reminder never counts it, and
    // the main copy's edit trail neither opens a window for it nor tells its
    // note on it: the lane's worker does both on its own session's trail.
    // A lane session's call has one lane, its own, whatever it names.
    if (ctx.lane_session) |lane| return lane_session_tools.callPinned(ctx, lane, name, arguments, out, problem, callTool);
    const lane_split = try lane_route.split(ctx.arena, name, arguments, problem);
    if (lane_split.lane) |lane| return lane_route.route(ctx, name, lane, lane_split.rest, out, problem);
    return callCounted(ctx, name, lane_split.rest, out, problem);
}

fn callCounted(
    ctx: Context,
    name: []const u8,
    arguments: ?std.json.ObjectMap,
    out: *Stringify,
    problem: *[]const u8,
) CallError!void {
    if (ctx.person or (ctx.reminder == null and ctx.edit_trail == null and ctx.answer_note == null and ctx.job_note == null)) return callTool(ctx, name, arguments, out, problem);
    // The agent is acting for as long as its call runs: a file written in
    // that time is its own, not the person's (`EditTrail.recordFile`).
    const window = if (ctx.edit_trail) |trail| trail.agentBegin(0, nowMs(ctx.io)) else 0;
    defer if (ctx.edit_trail) |trail| trail.agentEnd(window, nowMs(ctx.io));
    // The reply is held until the call has answered: whether it failed
    // decides whether it counts, and a reminder goes after its own words.
    var reply: std.Io.Writer.Allocating = .init(ctx.arena);
    var held: Stringify = .{ .writer = &reply.writer };
    try callTool(ctx, name, arguments, &held, problem);
    var answer: []const u8 = reply.written();
    if (ctx.reminder) |reminder| {
        if (reminder.note(name, arguments, answer)) |count| {
            var buffer: [512]u8 = undefined;
            answer = try withText(ctx.arena, answer, CheckpointReminder.text(&buffer, count));
        }
        // A loop of single entity calls hears of the batch tool.
        var run_buffer: [512]u8 = undefined;
        if (reminder.noteRun(name, reply.written(), &run_buffer)) |line| answer = try withText(ctx.arena, answer, line);
        // …and a loop of similar spawns, of the Spawner.
        var spawn_buffer: [512]u8 = undefined;
        if (reminder.noteSpawn(name, arguments, reply.written(), &spawn_buffer)) |line| answer = try withText(ctx.arena, answer, line);
    }
    if (ctx.edit_trail) |trail| answer = try withTrailNote(ctx.arena, trail, name, answer);
    // Never on a permission answer, which the CLI reads as one JSON text.
    if (!std.mem.eql(u8, name, "approve")) {
        for ([_]?AnswerNote{ ctx.answer_note, ctx.job_note }) |teller| if (teller) |note| {
            if (try note.take(note.ctx, ctx.arena)) |text| answer = try withText(ctx.arena, answer, text);
        };
        // A lane session that ended since: the main agent hears it here, once.
        if (ctx.lane_sessions) |sessions| {
            if (try sessions.takeNote(ctx.arena)) |text| answer = try withText(ctx.arena, answer, text);
        }
    }
    try out.beginWriteRaw();
    try out.writer.writeAll(answer);
    out.endWriteRaw();
}

/// **What the person changed since the agent's last call**, as one more text
/// block on this answer. Every
/// CLI reads a tool's answer, so this reaches them all alike, in
/// the step right after the edit. `edit_trail` itself answers the whole trail,
/// so it carries no note and counts as told.
fn withTrailNote(arena: std.mem.Allocator, trail: *EditTrail, tool_name: []const u8, answer: []const u8) error{OutOfMemory}![]const u8 {
    if (!trail.hasUntold()) return answer;
    if (std.mem.eql(u8, tool_name, "edit_trail")) {
        trail.markTold();
        return answer;
    }
    const note = try trail.takeNote(arena) orelse return answer;
    return withText(arena, answer, note);
}

/// Wall-clock milliseconds, as the trail measures them.
fn nowMs(io: std.Io) i64 {
    return @intCast(@divFloor(std.Io.Timestamp.now(io, .real).nanoseconds, std.time.ns_per_ms));
}

/// `result` (a tool result object) with one more text block — the checkpoint
/// reminder, the edit trail's note — appended to its `content`; the result
/// unchanged when it is not that shape.
fn withText(arena: std.mem.Allocator, result: []const u8, text: []const u8) error{OutOfMemory}![]const u8 {
    var value = std.json.parseFromSliceLeaky(std.json.Value, arena, result, .{}) catch return result;
    if (value != .object) return result;
    const content = value.object.getPtr("content") orelse return result;
    if (content.* != .array) return result;
    var block: std.json.ObjectMap = .empty;
    try block.put(arena, "type", .{ .string = "text" });
    try block.put(arena, "text", .{ .string = try arena.dupe(u8, text) });
    try content.array.append(.{ .object = block });
    return Stringify.valueAlloc(arena, value, .{});
}

fn callTool(
    ctx: Context,
    name: []const u8,
    arguments: ?std.json.ObjectMap,
    out: *Stringify,
    problem: *[]const u8,
) CallError!void {
    if (ctx.gate) |gate| if (gate.denied) |denied| {
        if (!ctx.person and denied(gate.ctx, name)) {
            try out.beginObject();
            try out.objectField("content");
            try out.beginArray();
            try writeTextBlock(out, try alwaysDeniedRefusal(ctx.arena, name));
            try out.endArray();
            try out.objectField("isError");
            try out.write(true);
            try out.endObject();
            return;
        }
    };
    const tool = std.meta.stringToEnum(ToolName, name) orelse {
        // `project_<name>`: a tool the project registered, listed after
        // the built-ins and never one of them (no built-in has the prefix).
        if (std.mem.startsWith(u8, name, api.project_tool_prefix)) {
            const args: Args = .{ .arena = ctx.arena, .map = arguments, .problem = problem };
            return package_tools.callProjectTool(ctx, name[api.project_tool_prefix.len..], args, arguments, out, .{ .unknown_is_protocol_error = true });
        }
        return error.UnknownTool;
    };
    if (ctx.gate) |gate| {
        if (gate.refuses(gate.ctx, name)) {
            try out.beginObject();
            try out.objectField("content");
            try out.beginArray();
            try writeTextBlock(out, read_only_turn_refusal);
            try out.endArray();
            try out.objectField("isError");
            try out.write(true);
            try out.endObject();
            return;
        }
    }
    const args: Args = .{ .arena = ctx.arena, .map = arguments, .problem = problem };
    switch (tool) {
        .list_entities => try scene_tools.listEntities(ctx, args, out),
        .get_entity => try scene_tools.getEntity(ctx, args, out),
        .get_entities => try scene_tools.getEntities(ctx, args, out),
        .spawn => try scene_tools.spawn(ctx, args, out),
        .set_component => try scene_tools.setComponent(ctx, args, out),
        .remove_component => try scene_tools.removeComponent(ctx, args, out),
        .rename => try scene_tools.rename(ctx, args, out),
        .destroy => try scene_tools.destroy(ctx, args, out),
        .edit_entities => try scene_tools.editEntities(ctx, args, out),
        .load_scene => try scene_tools.loadScene(ctx, args, out),
        .save_scene => try scene_tools.saveScene(ctx, args, out),
        .list_scenes => try scene_tools.listScenes(ctx, out),
        .create_scene => try scene_tools.createScene(ctx, args, out),
        .duplicate_scene => try scene_tools.duplicateScene(ctx, args, out),
        .rename_scene => try scene_tools.renameScene(ctx, args, out),
        .set_start_scene => try scene_tools.setStartScene(ctx, args, out),
        .set_active_scene => try scene_tools.setActiveScene(ctx, args, out),
        .screenshot => try playtest_tools.screenshot(ctx, args, out),
        .capture => try playtest_tools.capture(ctx, args, out),
        .play_sound => try game_tools.playSound(ctx, args, out),
        .play_cue => try game_tools.playCue(ctx, args, out),
        .set_variable => try game_tools.setVariable(ctx, args, out),
        .spawn_now => try game_tools.spawnNow(ctx, args, out),
        .unpack_spawner => try game_tools.unpackSpawner(ctx, args, out),
        .set_bus_volume => try game_tools.setBusVolume(ctx, args, out),
        .get_buses => try game_tools.getBuses(ctx, out),
        .show_screen => try game_tools.showScreen(ctx, args, out),
        .hide_screen => try game_tools.hideScreen(ctx, args, out),
        .get_screens => try game_tools.getScreens(ctx, out),
        .screen_layout => try game_tools.screenLayout(ctx, args, out),
        .screen_check => try game_tools.screenCheck(ctx, args, out),
        .get_theme => try settings_tools.getTheme(ctx, out),
        .list_fonts => try settings_tools.listFonts(ctx, out),
        .get_window_settings => try settings_tools.getWindowSettings(ctx, out),
        .get_physics_settings => try settings_tools.getPhysicsSettings(ctx, out),
        .get_audio_settings => try settings_tools.getAudioSettings(ctx, out),
        .get_rendering_settings => try settings_tools.getRenderingSettings(ctx, out),
        .get_metadata_settings => try settings_tools.getMetadataSettings(ctx, out),
        .set_window_settings => try settings_tools.setWindowSettings(ctx, args, out),
        .set_physics_settings => try settings_tools.setPhysicsSettings(ctx, args, out),
        .set_audio_settings => try settings_tools.setAudioSettings(ctx, args, out),
        .set_rendering_settings => try settings_tools.setRenderingSettings(ctx, args, out),
        .set_metadata_settings => try settings_tools.setMetadataSettings(ctx, args, out),
        .get_snap_settings => try settings_tools.getSnapSettings(ctx, out),
        .set_snap_settings => try settings_tools.setSnapSettings(ctx, args, out),
        .get_environment => try settings_tools.getEnvironment(ctx, out),
        .set_environment => try settings_tools.setEnvironment(ctx, args, out),
        .get_art_style => try settings_tools.getArtStyle(ctx, args, out),
        .edit_trail => try history_tools.editTrail(ctx, args, out),
        .set_art_style => try settings_tools.setArtStyle(ctx, args, out),
        .list_camera_bookmarks => try settings_tools.listCameraBookmarks(ctx, out),
        .set_camera_bookmark => try settings_tools.setCameraBookmark(ctx, args, out),
        .delete_camera_bookmark => try settings_tools.deleteCameraBookmark(ctx, args, out),
        .list_tag_colors => try settings_tools.listTagColors(ctx, out),
        .set_tag_color => try settings_tools.setTagColor(ctx, args, out),
        .set_agent_model => try settings_tools.setAgentModel(ctx, args, out),
        .set_theme => try settings_tools.setTheme(ctx, args, out),
        .get_strings => try game_tools.getStrings(ctx, args, out),
        .set_string => try game_tools.setString(ctx, args, out),
        .subtitles => try subtitle_tools.subtitles(ctx, args, out),
        .check_colorblind => try color_tools.checkColorblind(ctx, args, out),
        .get_input_map => try game_tools.getInputMap(ctx, out),
        .set_input_map => try game_tools.setInputMap(ctx, args, out),
        .save_game => try game_tools.saveGame(ctx, args, out),
        .load_game => try game_tools.loadGame(ctx, args, out),
        .list_saves => try game_tools.listSaves(ctx, out),
        .keep_save => try game_tools.keepSave(ctx, args, out),
        .check_saves => try game_tools.checkSaves(ctx, args, out),
        .get_progress => try game_tools.getProgress(ctx, out),
        .reset_progress => try game_tools.resetProgress(ctx, out),
        .player_settings => try player_tools.playerSettings(ctx, args, out),
        .start_level => try game_tools.startLevel(ctx, args, out),
        .get_variables => try game_tools.getVariables(ctx, args, out),
        .import_asset => try asset_tools.importAsset(ctx, args, out),
        .list_assets => try asset_tools.listAssets(ctx, args, out),
        .remove_file => try asset_tools.removeFile(ctx, args, out),
        .import_assets => try asset_tools.importAssets(ctx, args, out),
        .fetch_asset => try asset_tools.fetchAsset(ctx, args, out),
        .credit_asset => try asset_tools.creditAsset(ctx, args, out),
        .render_asset => try asset_render_tools.renderAsset(ctx, args, out),
        .tripo_check => try tripo_tools.tripoCheck(ctx, args, out),
        .tripo_generate => try tripo_tools.tripoGenerate(ctx, args, out),
        .tripo_poll => try tripo_tools.tripoPoll(ctx, args, out),
        .tripo_download => try tripo_tools.tripoDownload(ctx, args, out),
        .tripo_import => try tripo_tools.tripoImport(ctx, args, out),
        .tripo_clean => try tripo_tools.tripoClean(ctx, args, out),
        .tripo_jobs => try tripo_tools.tripoJobs(ctx, args, out),
        .make_sound => try asset_tools.makeSound(ctx, args, out),
        .make_music => try asset_tools.makeMusic(ctx, args, out),
        .play => try playtest_tools.setPlayState(ctx, .playing, out),
        .pause => try playtest_tools.setPlayState(ctx, .paused, out),
        .stop => try playtest_tools.setPlayState(ctx, .stopped, out),
        .step => try playtest_tools.step(ctx, args, out),
        .set_time_controls => try playtest_tools.setTimeControls(ctx, args, out),
        .play_from_here => try playtest_tools.playFromHere(ctx, args, out),
        .restart_from_checkpoint => try playtest_tools.restartFromCheckpoint(ctx, out),
        .logs => try playtest_tools.logs(ctx, args, out),
        .check => try build_tools.check(ctx, out),
        .write_agent_files => try build_tools.writeAgentFiles(ctx, out),
        .build_native => try build_tools.buildNative(ctx, args, out),
        .blender_status => try build_tools.blenderStatus(ctx, args, out),
        .blender_run => try build_tools.blenderRun(ctx, args, out),
        .blender_stage => try build_tools.blenderStage(ctx, args, out),
        .blender_stages => try build_tools.blenderStages(ctx, args, out),
        .blender_render => try build_tools.blenderRender(ctx, args, out),
        .blender_export => try build_tools.blenderExport(ctx, args, out),
        .art_check_mesh => try build_tools.artCheck(ctx, args, out, .mesh),
        .art_check_rig => try build_tools.artCheck(ctx, args, out, .rig),
        .art_check_animation => try build_tools.artCheck(ctx, args, out, .animation),
        .checkpoint => try history_tools.checkpoint(ctx, args, out),
        .list_play_changes => try history_tools.listPlayChanges(ctx, out),
        .keep_play_changes => try history_tools.keepPlayChanges(ctx, out),
        .write_publish_workflow => try build_tools.writePublishWorkflow(ctx, args, out),
        .how_to => try scene_tools.howTo(ctx, args, out),
        .get_schema => try scene_tools.getSchema(ctx, args, out),
        .approve => try approve(ctx, args, out),
        .ask_person => try askPerson(ctx, args, out),
        .inject_input => try playtest_tools.injectInput(ctx, args, out),
        .play_look => try play_look_tool.playLook(ctx, args, out),
        .rumble => try playtest_tools.rumble(ctx, args, out),
        .controllers => try playtest_tools.controllers(ctx, args, out),
        .get_state => try playtest_tools.getState(ctx, args, out),
        .events => try playtest_tools.events(ctx, args, out),
        .probe_pixels => try playtest_tools.probePixels(ctx, args, out),
        .run_tests => try playtest_tools.runTests(ctx, args, out),
        .bench => try playtest_tools.bench(ctx, args, out),
        .snapshot => try playtest_tools.snapshot(ctx, args, out),
        .load_snapshot => try playtest_tools.loadSnapshot(ctx, args, out),
        .replay => try playtest_tools.replay(ctx, args, out),
        .list_snapshots => try playtest_tools.listSnapshots(ctx, out),
        .list_replays => try playtest_tools.listReplays(ctx, out),
        .get_timings => try playtest_tools.getTimings(ctx, out),
        .net_simulate => try system_tools.netSimulate(ctx, args, out),
        .net_status => try system_tools.netStatus(ctx, out),
        .who_is_told => try system_tools.whoIsTold(ctx, args, out),
        .judged_shots => try system_tools.judgedShots(ctx, args, out),
        .allow_game_network => try system_tools.allowGameNetwork(ctx, args, out),
        .fighter_frames => try system_tools.fighterFrames(ctx, args, out),
        .bake_vat => try system_tools.bakeVat(ctx, args, out),
        .aim => try authoring_tools.aim(ctx, args, out),
        .place => try authoring_tools.place(ctx, args, out),
        .make_texture => try authoring_tools.makeTexture(ctx, args, out),
        .get_timeline => try timeline_tools.getTimeline(ctx, args, out),
        .set_timeline => try timeline_tools.setTimeline(ctx, args, out),
        .timeline_strip => try timeline_tools.timelineStrip(ctx, args, out),
        .play_timeline => try timeline_tools.playTimeline(ctx, args, out),
        .effects => try effect_tools.effects(ctx, args, out),
        .make_effect => try effect_tools.makeEffect(ctx, args, out),
        .effect_strip => try effect_tools.effectStrip(ctx, args, out),
        .bake_effect => try effect_tools.bakeEffect(ctx, args, out),
        .lane_new => try lane_tools.laneNew(ctx, args, out),
        .lane_ls => try lane_tools.laneLs(ctx, out),
        .lane_stop => try lane_tools.laneStop(ctx, args, out),
        .merge_lane => try merge_lane_tool.mergeLane(ctx, args, out),
        .lane_agent => try lane_session_tools.laneAgent(ctx, args, out),
        .lane_wait => try lane_session_tools.laneWait(ctx, args, out),
        .get_perf => try playtest_tools.getPerf(ctx, args, out),
        .get_perf_settings => try settings_tools.getPerfSettings(ctx, out),
        .set_perf_settings => try settings_tools.setPerfSettings(ctx, args, out),
        .get_net_settings => try settings_tools.getNetSettings(ctx, out),
        .set_net_settings => try settings_tools.setNetSettings(ctx, args, out),
        .get_signing => try settings_tools.getSigning(ctx, out),
        .set_signing => try settings_tools.setSigning(ctx, args, out),
        .test_signing => try settings_tools.testSigning(ctx, out),
        .check_engine_update => try settings_tools.checkEngineUpdate(ctx, out),
        .apply_engine_update => try settings_tools.applyEngineUpdate(ctx, out),
        .rollback_engine_update => try settings_tools.rollbackEngineUpdate(ctx, out),
        .set_update_channel => try settings_tools.setUpdateChannel(ctx, args, out),
        .list_engines => try settings_tools.listEngines(ctx, out),
        .fetch_engine => try settings_tools.fetchEngine(ctx, args, out),
        .keep_engine => try settings_tools.keepEngine(ctx, out),
        .upgrade_project => try settings_tools.upgradeProject(ctx, args, out),
        .upgrade_report => try settings_tools.upgradeReport(ctx, args, out),
        .get_behaviour => try settings_tools.getBehaviour(ctx, out),
        .set_behaviour => try settings_tools.setBehaviour(ctx, args, out),
        .reparent => try scene_tools.reparent(ctx, args, out),
        .duplicate => try scene_tools.duplicate(ctx, args, out),
        .list_prefabs => try scene_tools.listPrefabs(ctx, out),
        .make_prefab => try scene_tools.makePrefab(ctx, args, out),
        .instantiate => try scene_tools.instantiate(ctx, args, out),
        .make_ragdoll => try scene_tools.makeRagdoll(ctx, args, out),
        .break_now => try scene_tools.breakNow(ctx, args, out),
        .ragdoll_pose => try scene_tools.ragdollPose(ctx, args, out),
        .crowd_stats => try system_tools.crowdStats(ctx, out),
        .crowd_spawn => try system_tools.crowdSpawn(ctx, args, out),
        .crowd_damage => try system_tools.crowdDamage(ctx, args, out),
        .crowd_query => try system_tools.crowdQuery(ctx, args, out),
        .cloth_stats => try system_tools.clothStats(ctx, out),
        .animation_states => try system_tools.animationStates(ctx, args, out),
        .animation_graph => try system_tools.animationGraph(ctx, args, out),
        .limb_stats => try system_tools.limbStats(ctx, args, out),
        .check_creature => try @import("creature_tools.zig").checkCreature(ctx, args, out),
        .nav_report => try nav_tools.navReport(ctx, args, out),
        .nav_route => try nav_tools.navRoute(ctx, args, out),
        .make_body => try body_tools.makeBody(ctx, args, out),
        .get_body => try body_tools.getBody(ctx, args, out),
        .ragdoll_stats => try body_tools.ragdollStats(ctx, args, out),
        .pose_bones => try pose_tools.poseBones(ctx, args, out),
        .blend_shapes => try shape_tools.blendShapes(ctx, args, out),
        .borrow_clips => try clip_tools.borrowClips(ctx, args, out),
        .apply_prefab => try scene_tools.applyPrefab(ctx, args, out),
        .revert_overrides => try scene_tools.revertOverrides(ctx, args, out),
        .transform => try scene_tools.transform(ctx, args, out),
        .select => try scene_tools.select(ctx, args, out),
        .get_selection => try scene_tools.getSelection(ctx, out),
        .get_debug_draw => try settings_tools.getDebugDraw(ctx, out),
        .set_debug_draw => try settings_tools.setDebugDraw(ctx, args, out),
        .history => try history_tools.history(ctx, args, out),
        .start_history => try history_tools.startHistory(ctx, out),
        .plan_rollback => try history_tools.planRollback(ctx, args, out),
        .save_version => try history_tools.saveVersion(ctx, args, out),
        .list_versions => try history_tools.listVersions(ctx, out),
        .fork => try history_tools.fork(ctx, args, out),
        .list_forks => try history_tools.listForks(ctx, out),
        .plan_switch => try history_tools.planSwitch(ctx, args, out),
        .compare => try history_tools.compare(ctx, args, out),
        .list_aside => try history_tools.listAside(ctx, out),
        .delete_aside => try history_tools.deleteAside(ctx, args, out),
        .eval => try playtest_tools.eval(ctx, args, out),
        .run_lua => try playtest_tools.runLua(ctx, args, out),
        .get_publish_settings => try build_tools.getPublishSettings(ctx, out),
        .set_publish_settings => try build_tools.setPublishSettings(ctx, args, out),
        .plan_publish => try build_tools.planPublish(ctx, args, out),
        .publish => try build_tools.publish(ctx, args, out),
        .list_packages => try package_tools.listPackages(ctx, out),
        .add_package => try package_tools.addPackage(ctx, args, out),
        .update_package => try package_tools.updatePackage(ctx, args, out),
        .remove_package => try package_tools.removePackage(ctx, args, out),
        .list_project_tools => try package_tools.listProjectTools(ctx, out),
        .call_project_tool => try package_tools.callProjectToolByName(ctx, args, out),
        .planet_stats => try system_tools.planetStats(ctx, args, out),
        .regenerate_region => try system_tools.regenerateRegion(ctx, args, out),
        .edit_planet => try system_tools.editPlanet(ctx, args, out),
        .list_copies => try copies_tools.listCopies(ctx, args, out),
        .edit_copies => try copies_tools.editCopies(ctx, args, out),
    }
}

/// Reads a file an op wrote, resolving a project-relative path against
/// `ctx.project_dir`. The bytes live in the arena.
pub fn readProjectFile(ctx: Context, path: []const u8) ![]u8 {
    const full_path = if (std.fs.path.isAbsolute(path))
        path
    else
        try std.fs.path.join(ctx.arena, &.{ ctx.project_dir, path });
    return std.Io.Dir.cwd().readFileAlloc(ctx.io, full_path, ctx.arena, .limited(max_file_bytes));
}

/// One line per `api.Error`, for tool results and resource failures.
pub fn describeOpsError(err: api.Error) []const u8 {
    return switch (err) {
        error.PlayInProgress => "PlayInProgress: stop the preview before applying project simulation or audio settings",
        error.NotFound => "NotFound: entity, component, scene or file does not exist",
        error.InvalidComponent => "InvalidComponent: component name is not registered (see get_schema)",
        error.InvalidField => "InvalidField: field name or value does not match the component's descriptors",
        error.InvalidJson => "InvalidJson: malformed JSON in the request",
        error.NewerFile => "NewerFile: a newer zigame wrote that file, so it is left as it is (see logs)",
        error.IoFailed => "IoFailed: file system failure (see logs)",
        error.NotSupported => "NotSupported: the running engine cannot do this (e.g. screenshot without a GPU device)",
        error.RenderFailed => "RenderFailed: GPU render or readback failed",
        error.CardRefused => "CardRefused: " ++ picture_errors.refused,
        error.GitFailed => "GitFailed: git is missing or the command failed",
        error.OutOfMemory => "OutOfMemory",
    };
}

/// One line per `api.HistoryError`, for the checkpoint-history tools. The model
/// refusals are spelled out because a tool result is all the model gets: the
/// point of `DeletedChoiceRequired` is that a human must choose, and saying so
/// is what stops the agent from retrying (docs/HISTORY.md).
pub fn describeHistoryError(err: api.HistoryError) []const u8 {
    return switch (err) {
        error.NotAProject => "NotAProject: the folder has no project.json, so there is no history here",
        error.NotARepository => "NotARepository: this project has no checkpoint history yet; start_history begins one, when the person wants it",
        error.DetachedHead => "DetachedHead: HEAD is not on a branch; nothing is safe to do until it is",
        error.OperationInProgress => "OperationInProgress: a merge, rebase, revert, cherry-pick or bisect is half-finished; finish or abort it first",
        error.DeletedChoiceRequired => "DeletedChoiceRequired: files would be deleted and only a human may choose (delete or keep aside)",
        error.DirtyChoiceRequired => "DirtyChoiceRequired: uncommitted changes would be lost and only a human may choose (save first or discard)",
        error.AlreadyExists => "AlreadyExists: a version or fork of that name is already there; pick another name",
        error.InvalidName => "InvalidName: the name has no letters or digits in it to make a ref from",
        error.AlreadyAtLatest => "AlreadyAtLatest: nothing was rolled back, so there is nothing to return to",
        error.NotOnFork => "NotOnFork: the fork has to be checked out first, which is the person's action",
        error.UncommittedChanges => "UncommittedChanges: the project has uncommitted work this cannot step around",
        error.EnvInTheWay => "EnvInTheWay: a .env that no checkpoint holds would be written over; the person has to move it out of the project first (see logs)",
        error.TreeNotClean => "TreeNotClean: the write finished but left the tree dirty (see logs)",
        error.PlayInProgress => "PlayInProgress: the game is playing and this rewrites files under it; stop first",
        else => |narrow| describeOpsError(@errorCast(narrow)),
    };
}

/// The permission prompt: hand the CLI's request to the interactive host and
/// return its decision as the one text block (blocks this thread until the human
/// answers, times out or the session ends — the host decides). Without a host
/// the answer is a deny. The argument names are the CLI's (`tool_name`, `input`,
/// `tool_use_id`, optionally `permission_suggestions` / `suggestions`).
///
/// **A Codex PermissionRequest hook call** (`hook_event_name`, docs/)
/// gets the same decision rewrapped in Codex's
/// hook shape (`agent/codex_hook.wrapReply`) — every one of them, the
/// no-host deny included: Codex reads any other reply as "no decision" and
/// hands the approval to its own model reviewer.
fn approve(ctx: Context, args: Args, out: *Stringify) CallError!void {
    const hook_call = codex_hook.isHookCall(args.optionalString("hook_event_name") catch null);
    if (!hook_call) return writeTextResult(out, try approveReply(ctx, args, .object_only));
    // **Every** hook call gets a decision in Codex's shape — arguments it could
    // not read included. A bare JSON-RPC error reads as "no decision", and Codex
    // then lets its own model reviewer approve what the person never saw.
    // A non-object input (a freeform tool's text) goes to
    // the person as a JSON string; anything else unreadable is a deny.
    const reply = approveReply(ctx, args, .any_json) catch |err| switch (err) {
        error.OutOfMemory, error.WriteFailed => |fatal| return fatal,
        error.InvalidParams, error.UnknownTool => approve_unreadable_hook_reply,
    };
    try writeTextResult(out, try codex_hook.wrapReply(ctx.arena, reply));
}

/// What a hook call whose arguments could not be read is answered with.
pub const approve_unreadable_hook_reply = "{\"behavior\":\"deny\",\"message\":\"the permission request could not be read\"}";

/// **`ask_person`** (`ops/ask_ops.zig`):
/// the questions checked, handed to the interactive host as the
/// question card's own input (`ask_ops.card_tool_name`) through the same
/// bridge as a permission prompt — which blocks this connection's task, and
/// only it, until the person answers — and the answer read back into words.
/// With no host, the sentence that nobody is there to ask.
fn askPerson(ctx: Context, args: Args, out: *Stringify) CallError!void {
    const questions = ask_ops.parse(ctx.arena, args.get("questions"), args.problem) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidQuestions => return error.InvalidParams,
    };
    const handler = ctx.approve orelse return writeTextResult(out, try ask_ops.answerText(ctx.arena, questions, .no_person));
    const reply = try handler.call(handler.ctx, ctx.arena, .{
        .tool_name = ask_ops.card_tool_name,
        .input_json = try ask_ops.cardInputJson(ctx.arena, questions),
        .lane = ctx.lane_session orelse "",
    });
    const outcome = try ask_ops.readReply(ctx.arena, questions, reply);
    try writeTextResult(out, try ask_ops.answerText(ctx.arena, questions, outcome));
}

fn approveReply(ctx: Context, args: Args, input_rule: enum { object_only, any_json }) CallError![]const u8 {
    const handler = ctx.approve orelse return approve_no_host_reply;
    const tool_name = (try args.optionalString("tool_name")) orelse "";
    const input_json = switch (input_rule) {
        .object_only => (try args.optionalObjectJson("input")) orelse "{}",
        .any_json => (try args.optionalJson("input")) orelse "{}",
    };
    const tool_use_id = (try args.optionalString("tool_use_id")) orelse "";
    const suggestions_json = (try args.optionalJson("permission_suggestions")) orelse
        (try args.optionalJson("suggestions")) orelse "[]";
    const found = permissionKey(ctx, tool_name, input_json);
    const answer = try handler.call(handler.ctx, ctx.arena, .{
        .tool_name = tool_name,
        .input_json = input_json,
        .tool_use_id = tool_use_id,
        .suggestions_json = suggestions_json,
        .key = found.key,
        .lane = ctx.lane_session orelse "",
    });
    // The call of a project tool the person just allowed does not ask a
    // second time — that ONE call (D32 as D33 amended it).
    if (found.project_tool) |bare| {
        if (ctx.grants) |grants| {
            if (parseDecision(ctx.arena, answer).allowed) grants.grant(ctx.io, bare, found.key.digest.?);
        }
    }
    return answer;
}

/// What the bridge asks the person's store about, and — for a project tool
/// it found — the registered name its one-call pass is for.
const FoundKey = struct {
    key: permissions.Key,
    project_tool: ?[]const u8 = null,
};

/// **The key of a permission prompt** (`permissions.Key`): the engine's name
/// for the tool (`mcp__zigame__destroy` and `zigame__destroy` are `destroy`),
/// and for a project tool — `project_<name>`, or `call_project_tool` naming
/// one — `project_<name>` with the digest of the file that registered it
/// right now. A project tool that is not registered keeps no digest, so it can
/// be neither answered from the store nor remembered.
fn permissionKey(ctx: Context, tool_name: []const u8, input_json: []const u8) FoundKey {
    const short = permissions.toolKey(tool_name);
    const bare: []const u8 = if (std.mem.startsWith(u8, short, api.project_tool_prefix))
        short[api.project_tool_prefix.len..]
    else if (std.mem.eql(u8, short, "call_project_tool")) blk: {
        const input = std.json.parseFromSliceLeaky(std.json.Value, ctx.arena, input_json, .{}) catch return .{ .key = .{ .tool = short } };
        if (input != .object) return .{ .key = .{ .tool = short } };
        const named = input.object.get("name") orelse return .{ .key = .{ .tool = short } };
        if (named != .string) return .{ .key = .{ .tool = short } };
        break :blk if (std.mem.startsWith(u8, named.string, api.project_tool_prefix)) named.string[api.project_tool_prefix.len..] else named.string;
    } else return .{ .key = .{ .tool = short } };
    const tool = std.fmt.allocPrint(ctx.arena, "{s}{s}", .{ api.project_tool_prefix, bare }) catch return .{ .key = .{ .tool = short } };
    const listed = ctx.ops.listProjectTools(ctx.arena) catch return .{ .key = .{ .tool = tool } };
    const registered = listed.find(bare) orelse return .{ .key = .{ .tool = tool } };
    return .{ .key = .{ .tool = tool, .digest = registered.digest }, .project_tool = registered.name };
}

/// What an `approve` reply decided: allowed or not, and the person's words.
pub const Decision = struct { allowed: bool, message: []const u8 = "" };

/// Read an `approve` reply: `{"behavior":"allow",…}` or `{"behavior":"deny","message":…}`.
pub fn parseDecision(arena: std.mem.Allocator, reply: []const u8) Decision {
    const value = std.json.parseFromSliceLeaky(std.json.Value, arena, reply, .{}) catch return .{ .allowed = false };
    if (value != .object) return .{ .allowed = false };
    const behavior = value.object.get("behavior") orelse return .{ .allowed = false };
    if (behavior != .string) return .{ .allowed = false };
    const message: []const u8 = if (value.object.get("message")) |text| (if (text == .string) text.string else "") else "";
    return .{ .allowed = std.mem.eql(u8, behavior.string, "allow"), .message = message };
}

// ─── The writers other doors share, from the area files ───

pub const writeSelection = scene_tools.writeSelection;
pub const defaultScreenshotPath = playtest_tools.defaultScreenshotPath;
pub const writeEventArray = playtest_tools.writeEventArray;
pub const writeRunLuaJson = playtest_tools.writeRunLuaJson;
pub const writeCrowdStats = system_tools.writeCrowdStats;
pub const writeClothStats = system_tools.writeClothStats;
pub const writeAnimationStates = system_tools.writeAnimationStates;
pub const writeAnimationGraph = system_tools.writeAnimationGraph;
pub const writeLimbStats = system_tools.writeLimbStats;
pub const LimbStatsView = system_tools.LimbStatsView;
pub const writeNavReport = nav_tools.writeNavReport;
pub const writeCopies = copies_tools.writeCopies;
pub const writeNavRoute = nav_tools.writeNavRoute;
pub const describePackageError = package_tools.describePackageError;
pub const writePackageListJson = package_tools.writePackageListJson;
pub const writeProjectToolsJson = package_tools.writeProjectToolsJson;

test {
    // `bench` with `chrome_trace` through the tool, on a real session.
    _ = @import("bench_tool_tests.zig");
    // `replay` of a recording another zigame made.
    _ = @import("replay_tool_tests.zig");
    // "Publish from GitHub" through the tool, on a real session.
    _ = @import("publish_workflow_tool_tests.zig");
    // The scene tools on a real session.
    _ = @import("scene_tools_tests.zig");
    // `eval`: the agent's read-only watch, on a real session.
    _ = @import("eval_tool_tests.zig");
    _ = @import("how_to_tool_tests.zig");
    // `blender_stage`: which stage is answered when, on a real session.
    _ = @import("blender_stage_tool_tests.zig");
    // `run_lua`: the agent's writing door, on a real session (D24 as amended).
    _ = @import("run_lua_tool_tests.zig");
    // Lean answers: the seven largest answers held to a budget (round 16).
    _ = @import("lean_answers_tests.zig");
    _ = @import("settings_file_tools_tests.zig");
    // A tool called by an old name, and what the answer says of it.
    _ = @import("old_name_note.zig");
    _ = @import("audio_tools_tests.zig");
    // list_fonts and set_theme's fonts (docs/ASSETS.md -> "Bundled fonts").
    _ = @import("font_tools_tests.zig");
    _ = @import("input_tools_tests.zig");
    _ = @import("player_tools.zig");
    _ = @import("subtitle_tools.zig");
    _ = @import("color_tools.zig");
    // make_sound and make_music on a real session (docs/AUDIO.md).
    _ = @import("sound_design_tools_tests.zig");
    // aim, place and make_texture through the agent's door (run 6).
    _ = @import("authoring_tools_tests.zig");
    _ = @import("timeline_tools.zig");
    _ = @import("body_tools_tests.zig");
    _ = @import("pose_tools_tests.zig");
    _ = @import("clip_tools_tests.zig");
    // lane_new, lane_ls, lane_stop and `zigame lanes`.
    _ = @import("lane_tools_tests.zig");
    // Codex's lane sessions: lane_agent, lane_wait, a session pinned to its lane.
    _ = @import("lane_session_tools.zig");
    _ = @import("merge_lane_tool_tests.zig");
    _ = @import("physics_tools_tests.zig");
    _ = @import("net_tools_tests.zig");
    // The read-only turn's gate at the engine's door (Explain).
    _ = @import("tool_gate_tests.zig");
    _ = @import("checkpoint_reminder_tests.zig");
    _ = @import("entity_batch_tools_tests.zig");
    _ = @import("spawner_tools_tests.zig");
    // `get_signing` on a real session; no tool sets it.
    _ = @import("signing_tool_tests.zig");
    // Project tools and packages through the door: tools/list over HTTP,
    // the first-use approval, the read-only turn, the package sentences.
    _ = @import("project_tools_tool_tests.zig");
    // `ask_person`: the agent's questions on the question card (the op's own
    // pure tests ride along).
    _ = @import("../ops/ask_ops.zig");
    _ = @import("ask_person_tool_tests.zig");
}
