//! **Lanes' ops**: `lane_new`, `lane_ls`, `lane_stop`
//! and `lane_rm` on the main copy's Session. The copy itself is
//! `lanes/lane.zig` (a git worktree at `.claude/worktrees/<name>`); its worker
//! process is the host's (`Host.workers`: the editor and `zigame mcp` hand one
//! in, `lanes/workers.zig`). A host without one makes, lists and removes lanes
//! and runs none.
//!
//! **Trust** (D54 (1)): a lane runs its copy's own code (native `src/`,
//! project tools) only when the main copy is trusted and the lane's trust
//! digest (`project/trust.zig`) is the main copy's — it was made from the
//! last checkpoint, so code edited since then and not saved makes it differ.
//! The answer goes to the worker over its pipe as it starts; the person's
//! trusted list is not written, so lanes never pile up in it.
const std = @import("std");
const api = @import("api.zig");
const lane = @import("../lanes/lane.zig");
const keep = @import("../lanes/keep.zig");
const lane_background = @import("lane_background.zig");
const trust = @import("../project/trust.zig");
const git_mod = @import("../history/git.zig");
const Session = @import("ops.zig").Session;
const whole_file = @import("../util/whole_file.zig");
const log = @import("../util/log.zig").scoped(.lanes);

const Allocator = std.mem.Allocator;

/// What a Session's lanes run on.
pub const Host = struct {
    /// Who runs lanes' workers; null runs none.
    workers: ?api.LaneWorkers = null,
    /// Unix seconds for a new lane's record; null is the clock.
    now: ?i64 = null,
    /// The person's kept-copies settings (`lanes/keep.zig`'s `lanes.json`);
    /// null is their own file beside `signing.json` (none in a test build,
    /// which then keeps the defaults and cannot change them).
    settings_file: ?[]const u8 = null,
    /// `lane_new` off the frame (`lane_background.zig`), stepped by `Session.pump`.
    jobs: lane_background.Jobs = .{},
};

/// How many characters of a commit `lane_ls` shows.
pub const short_head_len: usize = 9;

fn sessionOf(ctx: *anyopaque) *Session {
    return @ptrCast(@alignCast(ctx));
}

/// `lane_new`: the lane named (by `name` or `agent_id`) if there is one,
/// else a new one from the last checkpoint; then its worker, started (again).
/// Here in line, start to end. A host that pumps once a frame runs the same
/// three halves through `lane_background.zig`, with `runNew` on a thread of
/// its own, so the frame is not held while git checks the copy out; the
/// caller is answered when the copy is ready either way.
pub fn opLaneNew(ctx: *anyopaque, allocator: Allocator, request: api.LaneNewRequest) api.Error!api.LaneAnswer {
    const session = sessionOf(ctx);
    var answer: api.LaneAnswer = .{ .arena = try api.newArena(allocator) };
    errdefer answer.deinit();
    const arena = answer.arena.allocator();
    const plan = try planNew(session, arena, request);
    const made = try runNew(arena, session.io, plan);
    try finishNew(session, &answer, made);
    return answer;
}

/// What `runNew` reads, copied off the Session so another thread may run it.
pub const NewPlan = struct {
    root: []const u8,
    options: lane.MakeOptions,
    /// Look for an existing lane first (a name or an agent id was given).
    find: bool,
    /// The main copy is trusted: the lane's code is compared with it.
    trusted: bool,
    /// The host starts workers, so their trust is worked out.
    served: bool,

    /// The plan with its strings copied into `arena`.
    pub fn copy(self: NewPlan, arena: Allocator) Allocator.Error!NewPlan {
        var out = self;
        out.root = try arena.dupe(u8, self.root);
        out.options.name = if (self.options.name) |name| try arena.dupe(u8, name) else null;
        out.options.agent_id = try arena.dupe(u8, self.options.agent_id);
        out.options.label = try arena.dupe(u8, self.options.label);
        return out;
    }
};

/// What `runNew` found or made.
pub const Made = struct {
    /// Why there is no lane ("" when there is one).
    refused: []const u8 = "",
    lane: ?lane.Lane = null,
    existed: bool = false,
    /// Its worker may run the copy's own code (`laneTrusted`).
    trusted: bool = false,
    unsaved: usize = 0,
};

/// **The plan**, on the Session's thread: what `runNew` reads.
pub fn planNew(session: *Session, arena: Allocator, request: api.LaneNewRequest) Allocator.Error!NewPlan {
    _ = arena;
    return .{
        .root = session.project.root,
        .options = .{
            .name = request.name,
            .agent_id = request.agent_id,
            .label = request.label,
            .now = session.lanes.now orelse nowSeconds(session.io),
        },
        .find = request.name != null or request.agent_id.len > 0,
        .trusted = session.trusted,
        .served = session.lanes.workers != null,
    };
}

/// **The git work**, on any thread, touching no Session: the lane found or
/// made (`git worktree add`), its trust and its unsaved count, in `arena`.
pub fn runNew(arena: Allocator, io: std.Io, plan: NewPlan) Allocator.Error!Made {
    var made: Made = .{};
    var found: ?lane.Lane = null;
    if (plan.find) {
        // A subagent's lane is named from its task: its record is the key.
        const by_agent = plan.options.name == null and plan.options.agent_id.len > 0;
        const wanted = if (by_agent) "" else lane.baseName(arena, plan.options) catch |err| {
            made.refused = try refusal(arena, err);
            return made;
        };
        const looked = if (by_agent) lane.findAgent(arena, io, plan.root, plan.options.agent_id) else lane.find(arena, io, plan.root, wanted);
        found = looked catch |err| {
            made.refused = try refusal(arena, err);
            return made;
        };
        made.existed = found != null;
    }
    const the_lane = found orelse lane.make(arena, io, plan.root, plan.options) catch |err| {
        made.refused = try refusal(arena, err);
        return made;
    };
    if (the_lane.missing) {
        made.refused = try std.fmt.allocPrint(arena, "lane '{s}' is in git's list but its folder is gone; lane_rm takes what is left away", .{the_lane.name});
        return made;
    }
    made.lane = the_lane;
    if (plan.served) made.trusted = try laneTrusted(arena, io, plan.trusted, plan.root, the_lane.path);
    made.unsaved = lane.unsavedCount(arena, io, the_lane.path) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => 0,
    };
    return made;
}

/// **The answer**, on the Session's thread: the `.gitignore` line (it
/// commits and tells the watcher) once there is a copy, so a copy git could
/// not make leaves the main copy as it was; then the lane's worker started
/// and its row. `made` may live in another arena: what the answer keeps is
/// copied.
pub fn finishNew(session: *Session, answer: *api.LaneAnswer, made: Made) Allocator.Error!void {
    const arena = answer.arena.allocator();
    answer.existed = made.existed;
    if (made.refused.len > 0) {
        answer.refused = try arena.dupe(u8, made.refused);
        return;
    }
    const the_lane = try copyLane(arena, made.lane orelse return);
    keepIgnored(session, arena);
    if (session.lanes.workers) |workers| {
        workers.start(the_lane.name, the_lane.path, made.trusted) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.SpawnFailed => log.warn("lane {s}: its worker did not start", .{the_lane.name}),
        };
    }
    answer.lane = try rowFrom(arena, session, the_lane, made.unsaved);
}

fn copyLane(arena: Allocator, one: lane.Lane) Allocator.Error!lane.Lane {
    var out = one;
    out.name = try arena.dupe(u8, one.name);
    out.path = try arena.dupe(u8, one.path);
    out.branch = try arena.dupe(u8, one.branch);
    out.head = try arena.dupe(u8, one.head);
    out.record.agent_id = try arena.dupe(u8, one.record.agent_id);
    out.record.label = try arena.dupe(u8, one.record.label);
    out.record.base = try arena.dupe(u8, one.record.base);
    return out;
}

/// `lane_ls`: every lane, with its record and its worker.
pub fn opLaneLs(ctx: *anyopaque, allocator: Allocator) api.Error!api.LaneList {
    const session = sessionOf(ctx);
    var list: api.LaneList = .{ .arena = try api.newArena(allocator), .served = session.lanes.workers != null };
    errdefer list.deinit();
    const arena = list.arena.allocator();
    const lanes = lane.list(arena, session.io, session.project.root) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        // A folder that is not a repository has no lanes.
        else => return list,
    };
    const rows = try arena.alloc(api.LaneRow, lanes.len);
    for (lanes, rows) |one, *row| row.* = try rowOf(arena, session, one);
    list.lanes = rows;
    return list;
}

/// `lane_stop`: stop a lane's worker; its folder and branch stay.
pub fn opLaneStop(ctx: *anyopaque, allocator: Allocator, name: []const u8) api.Error!api.LaneAnswer {
    const session = sessionOf(ctx);
    var answer: api.LaneAnswer = .{ .arena = try api.newArena(allocator) };
    errdefer answer.deinit();
    const arena = answer.arena.allocator();
    const found = try findOrRefuse(arena, session, name, &answer) orelse return answer;
    const workers = session.lanes.workers orelse {
        answer.refused = no_workers_sentence;
        return answer;
    };
    _ = workers.stop(found.name);
    answer.lane = try rowOf(arena, session, found);
    return answer;
}

/// `lane_rm` (the person's alone): stop its worker, take its folder away and
/// keep its branch as `fork/<name>` unless `discard`. Files not in a
/// checkpoint refuse it unless `force`, and so does a git that cannot name them.
pub fn opLaneRm(ctx: *anyopaque, allocator: Allocator, request: api.LaneRmRequest) api.Error!api.LaneAnswer {
    const session = sessionOf(ctx);
    var answer: api.LaneAnswer = .{ .arena = try api.newArena(allocator) };
    errdefer answer.deinit();
    const arena = answer.arena.allocator();
    const found = try findOrRefuse(arena, session, request.name, &answer) orelse return answer;
    if (!found.missing and !request.force) {
        const refused = if (lane.unsaved(arena, session.io, found.path)) |unsaved| try unsavedSentence(arena, found.name, unsaved) else |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => try std.fmt.allocPrint(arena, "git could not say what in lane '{s}' is not in a checkpoint (the log says why); look into its folder, or remove it anyway with force", .{found.name}),
        };
        if (refused.len > 0) {
            answer.refused = refused;
            answer.lane = try rowOf(arena, session, found);
            return answer;
        }
    }
    if (session.lanes.workers) |workers| _ = workers.stop(found.name);
    const removed = lane.remove(arena, session.io, session.project.root, found.name, .{ .discard = request.discard, .force = true, .now = session.lanes.now orelse nowSeconds(session.io) }) catch |err| {
        answer.refused = try refusal(arena, err);
        return answer;
    };
    answer.kept_as = removed.kept_as orelse "";
    if (removed.kept_as) |kept| try keepWithin(session, arena, kept, &answer);
    return answer;
}

/// Why a lane with `unsaved` files is not removed, and what to do; "" for none.
/// No checkpoint takes a `.env`, so saving is no way for one: it is named, and
/// first, as the editor's status line has room for some ninety letters.
fn unsavedSentence(arena: Allocator, name: []const u8, unsaved: lane.Unsaved) Allocator.Error![]const u8 {
    if (unsaved.count == 0) return "";
    const env = unsaved.env;
    if (env.len == 0) return std.fmt.allocPrint(arena, "lane '{s}' has {d} file(s) not in a checkpoint; save them in the lane first, or remove it anyway with force", .{ name, unsaved.count });
    const others = unsaved.count - env.len;
    return std.fmt.allocPrint(arena, "lane '{s}' has {s}{s}, which no checkpoint takes: move {s} out of the lane first{s}, or remove it anyway with force", .{
        name,
        try std.mem.join(arena, ", ", env[0..@min(env.len, 3)]),
        if (env.len > 3) try std.fmt.allocPrint(arena, " and {d} more like it", .{env.len - 3}) else "",
        if (env.len == 1) "it" else "them",
        if (others > 0) try std.fmt.allocPrint(arena, ", save its {d} other file(s) not in a checkpoint", .{others}) else "",
    });
}

/// What `lane_keep` answers to a change on a host with no settings file of
/// the person's (a test build).
pub const no_settings_file_sentence = "this host keeps no settings file for lanes, so they stay as they are";

/// `lane_keep`: the person's kept-copies settings (`lanes/keep.zig`), read
/// or changed (a null field stays as it is). A lowered limit applies when the
/// next lane is taken away: nothing is deleted here. The person's alone.
pub fn opLaneKeep(ctx: *anyopaque, allocator: Allocator, request: api.LaneKeepRequest) api.Error!api.LaneKeepAnswer {
    const session = sessionOf(ctx);
    var answer: api.LaneKeepAnswer = .{ .arena = try api.newArena(allocator) };
    errdefer answer.deinit();
    const arena = answer.arena.allocator();
    const path = settingsFile(session, arena);
    if (request.max_kept != null or request.upload != null) answer.refused = try changeKept(arena, session.io, path, request) orelse "";
    const settings = keep.load(arena, session.io, path);
    answer.max_kept = settings.max_kept;
    answer.upload = settings.upload;
    answer.file = path orelse "";
    const root = session.project.root;
    // A project with no git (Settings opens on any): no remote, nothing kept,
    // and no git failure in the log.
    var runner: git_mod.Runner = .{ .io = session.io, .root = root };
    if (try runner.probe(arena, &.{ "rev-parse", "--git-dir" }) == null) return answer;
    const remote = keep.remoteFor(arena, session.io, root) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.GitFailed => null,
    };
    answer.remote = remote orelse "";
    const kept = keep.listKept(arena, session.io, root) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.GitFailed => &.{},
    };
    const names = try arena.alloc([]const u8, kept.len);
    for (kept, names) |one, *slot| slot.* = one.branch;
    answer.kept = names;
    return answer;
}

/// Put `request`'s changes into the settings at `path`, as they are there now;
/// the refusal, or null when it was written.
fn changeKept(arena: Allocator, io: std.Io, path: ?[]const u8, request: api.LaneKeepRequest) Allocator.Error!?[]const u8 {
    const file = path orelse return no_settings_file_sentence;
    if (request.max_kept) |max| {
        if (max > keep.max_max_kept) return try std.fmt.allocPrint(arena, "the limit of kept lane copies is 0 to {d}", .{keep.max_max_kept});
    }
    var turn = whole_file.Turn.take(io, file) catch return try std.fmt.allocPrint(arena, "another zigame is writing {s} and does not finish: nothing was changed", .{file});
    defer turn.end(io);
    var next = (keep.loadToChange(arena, io, file) catch |err| {
        log.warn("{s} not read ({s})", .{ file, @errorName(err) });
        return try std.fmt.allocPrint(arena, "the settings could not be read from {s}", .{file});
    }) orelse keep.Settings{};
    if (request.max_kept) |max| next.max_kept = max;
    if (request.upload) |upload| next.upload = upload;
    keep.save(arena, io, file, next) catch |err| {
        log.warn("{s} not written ({s})", .{ file, @errorName(err) });
        return try std.fmt.allocPrint(arena, "the settings could not be written to {s}", .{file});
    };
    return null;
}

/// The person's kept-copies settings in one sentence (`zigame lanes keep`,
/// `/lane_keep`): "keeps up to 20 lane copies as forks (1 now: fork/sky);
/// does not upload them (on would send them to origin)".
pub fn keepText(arena: Allocator, answer: api.LaneKeepAnswer) Allocator.Error![]const u8 {
    var text: std.Io.Writer.Allocating = .init(arena);
    writeKeep(&text.writer, answer) catch return error.OutOfMemory;
    return text.written();
}

/// How many kept copies `keepText` names before "…".
const kept_named_max = 5;

fn writeKeep(w: *std.Io.Writer, answer: api.LaneKeepAnswer) std.Io.Writer.Error!void {
    try w.print("keeps up to {d} lane cop{s} as forks ({d} now", .{ answer.max_kept, if (answer.max_kept == 1) "y" else "ies", answer.kept.len });
    for (answer.kept[0..@min(answer.kept.len, kept_named_max)], 0..) |branch, index| try w.print("{s}{s}", .{ if (index == 0) ": " else ", ", branch });
    if (answer.kept.len > kept_named_max) try w.writeAll(", …");
    try w.writeAll("); ");
    if (answer.upload) {
        if (answer.remote.len > 0) {
            try w.print("uploads each to {s}", .{answer.remote});
        } else {
            try w.print("upload is on, but {s}", .{keep.no_remote_sentence});
        }
    } else if (answer.remote.len > 0) {
        try w.print("does not upload them (on would send them to {s})", .{answer.remote});
    } else {
        try w.writeAll("does not upload them (the project has no git remote)");
    }
}

/// After a lane's fork is kept: upload it when the person asked for that,
/// then hold the lanes' kept forks to their limit, oldest first
/// (`lanes/keep.zig`). Never fails the removal: what did not happen is said.
fn keepWithin(session: *Session, arena: Allocator, kept: []const u8, answer: *api.LaneAnswer) Allocator.Error!void {
    const settings = keep.load(arena, session.io, settingsFile(session, arena));
    answer.max_kept = settings.max_kept;
    const root = session.project.root;
    if (settings.upload) {
        const sent = keep.upload(arena, session.io, root, kept) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.GitFailed => keep.Upload{ .why = "git failed" },
        };
        answer.uploaded_to = sent.remote;
        answer.upload_failed = sent.why;
    }
    const pruned = keep.prune(arena, session.io, root, settings) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.GitFailed => {
            log.warn("the kept lane copies were not held to the limit of {d}: git failed", .{settings.max_kept});
            return;
        },
    };
    answer.pruned = pruned.deleted;
    answer.held = pruned.held;
}

/// The person's kept-copies settings file (`Host.settings_file`, else their
/// own; null in a test build).
fn settingsFile(session: *Session, arena: Allocator) ?[]const u8 {
    if (session.lanes.settings_file) |path| return path;
    return keep.defaultPath(arena);
}

/// The project's `.gitignore` keeps the lanes out (`lane.ensureIgnored`): a
/// file read when it does already; else the line, committed alone as one
/// `edit:` checkpoint, the write told to the watcher as the engine's own. A
/// failure is logged and the lane is made anyway: `info/exclude` keeps it out.
fn keepIgnored(session: *Session, arena: Allocator) void {
    if (!session.project.side_files) return;
    const hook: ?lane.WriteHook = if (session.project.write_hook) |told| .{ .ctx = told.ctx, .before = told.before, .after = told.after } else null;
    const outcome = lane.ensureIgnored(arena, session.io, session.project.root, hook) catch |err| {
        log.warn("the .gitignore line for lanes was not committed ({s}); .git/info/exclude keeps them out", .{@errorName(err)});
        return;
    };
    switch (outcome) {
        .committed => session.noteHistoryChanged(),
        .waits => log.info(".gitignore has unsaved edits; the lanes' line waits for a clean one (.git/info/exclude keeps them out)", .{}),
        .already, .skipped => {},
    }
}

/// What `lane_rm` did, in one sentence for a person (`zigame lanes rm`,
/// `/lane_rm`).
pub fn removedText(arena: Allocator, answer: api.LaneAnswer) Allocator.Error![]const u8 {
    if (answer.kept_as.len == 0) return "removed";
    var text: std.Io.Writer.Allocating = .init(arena);
    writeRemoved(&text.writer, answer) catch return error.OutOfMemory;
    return text.written();
}

fn writeRemoved(w: *std.Io.Writer, answer: api.LaneAnswer) std.Io.Writer.Error!void {
    try w.print("removed; its work is kept on the branch {s}", .{answer.kept_as});
    if (answer.uploaded_to.len > 0) {
        try w.print(", uploaded to {s}", .{answer.uploaded_to});
    } else if (answer.upload_failed.len > 0) {
        try w.print(" (not uploaded: {s})", .{answer.upload_failed});
    }
    if (answer.pruned.len > 0) {
        try w.print("; past the limit of {d} kept lane copies, deleted the oldest: ", .{answer.max_kept});
        for (answer.pruned, 0..) |branch, index| try w.print("{s}{s}", .{ if (index > 0) ", " else "", branch });
    }
    for (answer.held) |line| try w.print("; {s}", .{line});
}

/// What a host without workers answers to `lane_stop`.
pub const no_workers_sentence = "this host runs no lane workers (the editor and `zigame mcp` do)";

/// The lane called `name`, or null with `answer` refused naming the lanes there are.
fn findOrRefuse(arena: Allocator, session: *Session, name: []const u8, answer: *api.LaneAnswer) api.Error!?lane.Lane {
    const lanes = lane.list(arena, session.io, session.project.root) catch |err| {
        answer.refused = try refusal(arena, err);
        return null;
    };
    for (lanes) |one| {
        if (std.mem.eql(u8, one.name, name)) return one;
    }
    const names = try arena.alloc([]const u8, lanes.len);
    for (lanes, names) |one, *slot| slot.* = one.name;
    answer.names = names;
    answer.refused = try unknownLaneSentence(arena, name, names);
    return null;
}

/// "no lane 'x'; the lanes are: a, b" — the one sentence for a lane there is
/// not, here and in the MCP routing (`mcp/lane_route.zig`).
pub fn unknownLaneSentence(arena: Allocator, name: []const u8, names: []const []const u8) Allocator.Error![]const u8 {
    if (names.len == 0) return std.fmt.allocPrint(arena, "no lane '{s}': there are no lanes yet (lane_new makes one)", .{name});
    const joined = try std.mem.join(arena, ", ", names);
    return std.fmt.allocPrint(arena, "no lane '{s}'; the lanes are: {s}", .{ name, joined });
}

fn refusal(_: Allocator, err: lane.Error) Allocator.Error![]const u8 {
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.NoCheckpoint => "the project has no checkpoint yet, and a lane is made from the last one",
        error.InvalidName => "a lane's name needs a letter or a digit",
        error.NameTaken => "every name like that is taken; give the lane another",
        error.NotFound => "that lane is gone",
        error.Unsaved => "the lane has files not in a checkpoint",
        error.GitFailed => "git could not do it (the log says why)",
        error.IoFailed => "a file could not be written (the log says which)",
    };
}

/// Whether a worker on the folder at `path` may run its copy's own code.
/// Any thread: it reads only files.
fn laneTrusted(arena: Allocator, io: std.Io, main_trusted: bool, root: []const u8, path: []const u8) Allocator.Error!bool {
    if (!main_trusted) return false;
    var main_report = try trust.scan(arena, io, root);
    defer main_report.deinit();
    var lane_report = try trust.scan(arena, io, path);
    defer lane_report.deinit();
    return std.mem.eql(u8, &main_report.digest, &lane_report.digest);
}

fn rowOf(arena: Allocator, session: *Session, one: lane.Lane) Allocator.Error!api.LaneRow {
    const unsaved: usize = if (one.missing) 0 else lane.unsavedCount(arena, session.io, one.path) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => 0,
    };
    return rowFrom(arena, session, one, unsaved);
}

fn rowFrom(arena: Allocator, session: *Session, one: lane.Lane, unsaved: usize) Allocator.Error!api.LaneRow {
    var row: api.LaneRow = .{
        .name = one.name,
        .folder = try lane.relativeFolder(arena, one.name),
        .branch = one.branch,
        .head = one.head[0..@min(one.head.len, short_head_len)],
        .agent_id = one.record.agent_id,
        .label = one.record.label,
        .created_at = one.record.created_at,
        .missing = one.missing,
        .unsaved = @intCast(@min(unsaved, std.math.maxInt(u32))),
    };
    if (session.lanes.workers) |workers| row.worker = try workers.status(arena, one.name);
    return row;
}

fn nowSeconds(io: std.Io) i64 {
    return @divFloor(std.Io.Timestamp.now(io, .real).toMilliseconds(), 1000);
}
