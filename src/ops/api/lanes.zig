//! **Lanes**: the requests and answers of `lane_new`,
//! `lane_ls`, `lane_stop` and `lane_rm`, and `LaneWorkers`, the host that runs
//! a lane's worker process. Pure types: the web core compiles this file.
//!
//! Part of the ops contract, split out of `api.zig`, which re-exports every public name here:
//! callers say `api.<Name>`.
const std = @import("std");
const media = @import("media.zig");

/// What a lane's worker is doing.
pub const LaneWorkerState = enum {
    /// None was started (by this host).
    none,
    /// Spawned; its endpoint is not up yet.
    starting,
    /// Answering calls.
    running,
    /// Stopped on purpose (`lane_stop`, `lane_rm`, the editor closing).
    stopped,
    /// Ended without being asked to: its next call starts it again.
    crashed,
};

/// A lane's worker, as the host that runs it sees it. Strings live in the
/// allocator `LaneWorkers.status` was handed.
pub const LaneWorkerStatus = struct {
    state: LaneWorkerState = .none,
    /// The process id (0 when none).
    pid: i64 = 0,
    /// Its loopback MCP port (0 until it is up).
    port: u16 = 0,
    /// Whether it runs the copy's own code (D54 (1)).
    trusted: bool = false,
    /// Calls forwarded to it.
    calls: u64 = 0,
    /// The last tool forwarded ("" when none).
    last_tool: []const u8 = "",
    /// Seconds since that call; null when none.
    last_call_age: ?i64 = null,
    /// How it ended, in words ("" while it runs).
    ended: []const u8 = "",
    /// Times it was started again after a crash.
    restarts: u32 = 0,
    /// Resident memory in bytes, as it last reported (0: not known yet).
    rss_bytes: u64 = 0,
};

/// **The host that runs lanes' workers** (`lanes/workers.zig`): the editor and
/// `zigame mcp` hand one to their Session (`Session.lanes.workers`); a host
/// without one (the other CLI commands, a test) makes and lists lanes but runs
/// none. Starting returns at once: the worker comes up on its own and a call
/// forwarded before it has waits for it.
pub const LaneWorkers = struct {
    ctx: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        /// Start (or start again) the worker serving lane `name` from `folder`,
        /// running the copy's own code only when `trusted`.
        start: *const fn (ctx: *anyopaque, name: []const u8, folder: []const u8, trusted: bool) error{ OutOfMemory, SpawnFailed }!void,
        /// Stop it; whether one was running.
        stop: *const fn (ctx: *anyopaque, name: []const u8) bool,
        /// Its state now; strings in `allocator`.
        status: *const fn (ctx: *anyopaque, allocator: std.mem.Allocator, name: []const u8) error{OutOfMemory}!LaneWorkerStatus,
        /// **The editor's views**, null on a
        /// host that draws none: the picture a worker writes into its ring,
        /// and the camera it draws from. False when the worker cannot be told.
        picture: ?*const fn (ctx: *anyopaque, name: []const u8, request: LanePicture) bool = null,
        camera: ?*const fn (ctx: *anyopaque, name: []const u8, pose: ?media.CameraPose) bool = null,
        /// **The person's door** (`lanes/person_door.zig`): a `person …` line
        /// for the worker (the person's edit in the lane's view), and every
        /// line it said back since last asked (answers, its world moving),
        /// each in `allocator`. Null on a host with no views.
        person: ?*const fn (ctx: *anyopaque, name: []const u8, line: []const u8) bool = null,
        said: ?*const fn (ctx: *anyopaque, allocator: std.mem.Allocator, name: []const u8, out: *std.ArrayList([]u8)) error{OutOfMemory}!void = null,
    };

    pub fn start(self: LaneWorkers, name: []const u8, folder: []const u8, trusted: bool) error{ OutOfMemory, SpawnFailed }!void {
        return self.vtable.start(self.ctx, name, folder, trusted);
    }
    pub fn stop(self: LaneWorkers, name: []const u8) bool {
        return self.vtable.stop(self.ctx, name);
    }
    pub fn status(self: LaneWorkers, allocator: std.mem.Allocator, name: []const u8) error{OutOfMemory}!LaneWorkerStatus {
        return self.vtable.status(self.ctx, allocator, name);
    }
    pub fn picture(self: LaneWorkers, name: []const u8, request: LanePicture) bool {
        const call = self.vtable.picture orelse return false;
        return call(self.ctx, name, request);
    }
    /// A pose, or null for the copy's own game camera.
    pub fn camera(self: LaneWorkers, name: []const u8, pose: ?media.CameraPose) bool {
        const call = self.vtable.camera orelse return false;
        return call(self.ctx, name, pose);
    }
    /// A `person …` line (with its newline) for `name`'s worker; false when
    /// it cannot be told.
    pub fn person(self: LaneWorkers, name: []const u8, line: []const u8) bool {
        const call = self.vtable.person orelse return false;
        return call(self.ctx, name, line);
    }
    /// What `name`'s worker said since last asked, appended to `out`.
    pub fn said(self: LaneWorkers, allocator: std.mem.Allocator, name: []const u8, out: *std.ArrayList([]u8)) error{OutOfMemory}!void {
        const call = self.vtable.said orelse return;
        return call(self.ctx, allocator, name, out);
    }
};

/// What a lane's view asks its worker for: its frames, `width`×`height`
/// physical pixels every `interval_ms`, into the shared ring at `ring_path`
/// (`lanes/picture_ring.zig`). A zero width stops them.
pub const LanePicture = struct {
    ring_path: []const u8 = "",
    width: u32 = 0,
    height: u32 = 0,
    interval_ms: u32 = 0,
};

/// `lane_new`'s arguments. A `name` or an `agent_id` names a lane: asked
/// again, the lane there is is kept and its worker started again.
pub const LaneNewRequest = struct {
    /// The lane's name (slugged); null derives one from the agent id or the label.
    name: ?[]const u8 = null,
    /// The subagent it belongs to (Claude Code's `agent_id`).
    agent_id: []const u8 = "",
    /// What it is for, in words.
    label: []const u8 = "",
};

/// `lane_rm`'s arguments.
pub const LaneRmRequest = struct {
    name: []const u8,
    /// Delete its branch too; otherwise the work is kept as `fork/<name>`.
    discard: bool = false,
    /// Remove it even with files not in a checkpoint.
    force: bool = false,
};

/// One lane.
pub const LaneRow = struct {
    name: []const u8,
    /// Project-relative: `.claude/worktrees/<name>`.
    folder: []const u8,
    /// `lane/<name>`.
    branch: []const u8,
    /// The commit its folder has checked out (short).
    head: []const u8 = "",
    agent_id: []const u8 = "",
    label: []const u8 = "",
    /// Unix seconds when it was made (0: not recorded).
    created_at: i64 = 0,
    /// Its folder is gone.
    missing: bool = false,
    /// Files in its folder that differ from its last checkpoint.
    unsaved: u32 = 0,
    worker: LaneWorkerStatus = .{},
};

/// `lane_new`'s, `lane_stop`'s and `lane_rm`'s answer. Owns an arena.
pub const LaneAnswer = struct {
    arena: *std.heap.ArenaAllocator,
    /// Why nothing was done ("" when it was).
    refused: []const u8 = "",
    lane: ?LaneRow = null,
    /// `lane_new`: the lane was there already; its worker was started again.
    existed: bool = false,
    /// `lane_rm`: the branch the work is kept on ("" when discarded).
    kept_as: []const u8 = "",
    /// `lane_rm` with upload on: the remote the kept branch went to ("" when
    /// it did not).
    uploaded_to: []const u8 = "",
    /// `lane_rm` with upload on: why it did not go ("" when it did).
    upload_failed: []const u8 = "",
    /// `lane_rm`: how many lanes' forks the project keeps (the person's
    /// limit).
    max_kept: u32 = 0,
    /// `lane_rm`: lanes' kept forks deleted past that limit, oldest first.
    pruned: []const []const u8 = &.{},
    /// `lane_rm`: forks past the limit kept because their upload failed,
    /// each with why ("fork/x kept: git push to origin failed: …").
    held: []const []const u8 = &.{},
    /// The lanes there are, by name (in a refusal that names a lane there is not).
    names: []const []const u8 = &.{},

    pub fn deinit(self: LaneAnswer) void {
        const child = self.arena.child_allocator;
        self.arena.deinit();
        child.destroy(self.arena);
    }
};

/// `lane_keep`'s arguments: the person's kept-copies settings to change; a
/// null field stays as it is, and none reads them (`lanes/keep.zig`).
pub const LaneKeepRequest = struct {
    /// How many lanes' kept forks the project keeps (0 to 1000).
    max_kept: ?u32 = null,
    /// Push each kept fork to the project's git remote.
    upload: ?bool = null,
};

/// `lane_keep`'s answer: the settings as they are now. Owns an arena.
pub const LaneKeepAnswer = struct {
    arena: *std.heap.ArenaAllocator,
    /// Why nothing was changed ("" when it was, or nothing was asked).
    refused: []const u8 = "",
    max_kept: u32 = 20,
    upload: bool = false,
    /// The remote a kept fork goes to ("" when the project has none).
    remote: []const u8 = "",
    /// The lanes' kept forks now, oldest first (`fork/<name>`).
    kept: []const []const u8 = &.{},
    /// The file the settings live in ("" when this host has none: a test
    /// build keeps the defaults).
    file: []const u8 = "",

    pub fn deinit(self: LaneKeepAnswer) void {
        const child = self.arena.child_allocator;
        self.arena.deinit();
        child.destroy(self.arena);
    }
};

/// `lane_ls`'s answer. Owns an arena.
pub const LaneList = struct {
    arena: *std.heap.ArenaAllocator,
    lanes: []const LaneRow = &.{},
    /// This host runs workers (the editor, `zigame mcp`).
    served: bool = false,

    pub fn deinit(self: LaneList) void {
        const child = self.arena.child_allocator;
        self.arena.deinit();
        child.destroy(self.arena);
    }
};
