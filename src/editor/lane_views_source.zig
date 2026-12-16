//! **Where the views learn about lanes**: a
//! `Source` hands `lane_views.zig` the lanes as rows, carries its picture and
//! camera requests to each lane's worker, and runs the `⋯` menu's ops.
//!
//! `LiveSource` is the editor's: a thread of its own asks git for the lanes
//! (`lanes/lane.zig`) and the host for each worker's state
//! (`api.LaneWorkers.status`), so no git process ever runs on the frame. It
//! reads with `--no-optional-locks`: a `git status` that refreshed the index
//! would take its lock under the agent's own checkpoint in that copy. The
//! workers' state every quarter second (a mutex and a `/proc` read); git
//! every two seconds, and at once for a lane whose worker answered a call
//! since. A test or `zigame ui dump --pane views` hands in a source of its own.
const std = @import("std");
const api = @import("../ops/api.zig");
const ops_mod = @import("../ops/ops.zig");
const lane_mod = @import("../lanes/lane.zig");
const git_mod = @import("../history/git.zig");
const grid = @import("lane_views_grid.zig");

const Allocator = std.mem.Allocator;
const Session = ops_mod.Session;
const log = @import("../util/log.zig").scoped(.lanes);

/// A short text held in place (a row is copied every frame; no allocation).
pub fn Text(comptime capacity: usize) type {
    return struct {
        bytes: [capacity]u8 = undefined,
        len: usize = 0,

        const Self = @This();

        pub fn slice(self: *const Self) []const u8 {
            return self.bytes[0..self.len];
        }

        /// Set to `text`, cut on a character boundary when it is too long.
        pub fn set(self: *Self, text: []const u8) void {
            var cut = @min(text.len, capacity);
            while (cut > 0 and cut < text.len and (text[cut] & 0xC0) == 0x80) cut -= 1;
            @memcpy(self.bytes[0..cut], text[0..cut]);
            self.len = cut;
        }

        pub fn of(text: []const u8) Self {
            var self: Self = .{};
            self.set(text);
            return self;
        }

        pub fn eql(self: *const Self, text: []const u8) bool {
            return std.mem.eql(u8, self.slice(), text);
        }
    };
}

pub const Name = Text(64);
pub const Path = Text(std.Io.Dir.max_path_bytes);

/// One lane, as the views show it.
pub const Row = struct {
    name: Name = .{},
    /// What it is for (its record's label).
    label: Text(120) = .{},
    /// Its colour (`lane.colourOf`: its record's, given in the order lanes
    /// were made): the label's dot, and what the chat learns (`lane_colour`).
    colour: u8 = 0,
    /// Its folder, absolute: what Play opens.
    folder: Path = .{},
    worker: grid.Worker = .none,
    /// The last tool its worker was handed ("" when none).
    last_tool: Text(64) = .{},
    /// Seconds since that call; null when none.
    last_call_age: ?i64 = null,
    calls: u64 = 0,
    /// How its worker ended, in words.
    ended: Text(120) = .{},
    /// Files changed since the lane was made, saved or not.
    changed: u32 = 0,
    /// Files not in a checkpoint yet.
    unsaved: u32 = 0,
    /// Its last checkpoint, Unix seconds (0: not known).
    checkpoint_at: i64 = 0,
    /// Its folder is gone.
    missing: bool = false,
};

/// A picture request: the ring the worker writes, its size in physical pixels
/// and how often. A zero width stops the picture.
pub const Picture = struct {
    ring_path: []const u8 = "",
    width: u32 = 0,
    height: u32 = 0,
    interval_ms: u32 = 0,
};

/// What the `⋯` menu and a dead view's button ask of a lane: each one op.
pub const Action = enum {
    /// `lane_new` with its name: its worker started (again).
    start,
    /// `lane_stop`.
    stop,
    /// `lane_rm`, keeping its work as `fork/<name>` (the person's alone).
    remove,
};

pub const Source = struct {
    ctx: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        /// The lanes as last read, into `out` (cleared first). Never blocks on git.
        rows: *const fn (ctx: *anyopaque, allocator: Allocator, out: *std.ArrayList(Row)) Allocator.Error!void,
        /// The main copy's last checkpoint, Unix seconds (0: not known).
        main_checkpoint_at: *const fn (ctx: *anyopaque) i64,
        picture: *const fn (ctx: *anyopaque, name: []const u8, request: Picture) bool,
        /// A pose, or null for the game's own camera.
        camera: *const fn (ctx: *anyopaque, name: []const u8, pose: ?api.CameraPose) bool,
        /// Run an action's op; a sentence for the person when it was refused.
        act: *const fn (ctx: *anyopaque, name: []const u8, action: Action, buffer: []u8) ?[]const u8,
        /// `merge_lane` for the merge sheet, off the frame (docs/HISTORY.md →
        /// "Merging"): false when the person's last one has not answered.
        merge_start: *const fn (ctx: *anyopaque, request: api.MergeLaneRequest) bool,
        /// Its answer once there, once (the caller frees it); else null.
        merge_take: *const fn (ctx: *anyopaque) ?api.Error!api.MergeLaneAnswer,
        /// The lane being merged into main now, by anyone; null when none is.
        merging: *const fn (ctx: *anyopaque) ?[]const u8,
        /// Read again soon: something changed.
        refresh: *const fn (ctx: *anyopaque) void,
        destroy: *const fn (ctx: *anyopaque) void,
        /// The workers' person's door (`lanes/person_door.zig`), for editing
        /// in a lane's view; null where there is none (the views only show).
        workers: ?*const fn (ctx: *anyopaque) ?api.LaneWorkers = null,
    };

    pub fn laneWorkers(self: Source) ?api.LaneWorkers {
        const get = self.vtable.workers orelse return null;
        return get(self.ctx);
    }

    pub fn rows(self: Source, allocator: Allocator, out: *std.ArrayList(Row)) Allocator.Error!void {
        return self.vtable.rows(self.ctx, allocator, out);
    }
    pub fn mainCheckpointAt(self: Source) i64 {
        return self.vtable.main_checkpoint_at(self.ctx);
    }
    pub fn picture(self: Source, name: []const u8, request: Picture) bool {
        return self.vtable.picture(self.ctx, name, request);
    }
    pub fn camera(self: Source, name: []const u8, pose: ?api.CameraPose) bool {
        return self.vtable.camera(self.ctx, name, pose);
    }
    pub fn act(self: Source, name: []const u8, action: Action, buffer: []u8) ?[]const u8 {
        return self.vtable.act(self.ctx, name, action, buffer);
    }
    pub fn mergeStart(self: Source, request: api.MergeLaneRequest) bool {
        return self.vtable.merge_start(self.ctx, request);
    }
    pub fn mergeTake(self: Source) ?api.Error!api.MergeLaneAnswer {
        return self.vtable.merge_take(self.ctx);
    }
    pub fn merging(self: Source) ?[]const u8 {
        return self.vtable.merging(self.ctx);
    }
    pub fn refresh(self: Source) void {
        self.vtable.refresh(self.ctx);
    }
    pub fn destroy(self: Source) void {
        self.vtable.destroy(self.ctx);
    }
};

// ─── The editor's source ───────────────────────────────────────────────────

/// How often the workers' state is read, and git.
pub const status_interval_ms: u64 = 250;
pub const git_interval_ms: u64 = 2000;

pub const LiveSource = struct {
    allocator: Allocator,
    io: std.Io,
    session: *Session,
    workers: api.LaneWorkers,
    /// The project's root, copied: the thread never reads the Session.
    root: []u8,
    mutex: std.Io.Mutex = .init,
    wake: std.Io.Condition = .init,
    stopping: bool = false,
    refresh_asked: bool = true,
    /// The rows as last read (under `mutex`).
    snapshot: std.ArrayList(Row) = .empty,
    main_checkpoint: i64 = 0,
    thread: ?std.Thread = null,

    /// Start reading `session`'s lanes; null when it runs no workers.
    pub fn create(allocator: Allocator, session: *Session) Allocator.Error!?*LiveSource {
        const workers = session.lanes.workers orelse return null;
        const self = try allocator.create(LiveSource);
        errdefer allocator.destroy(self);
        self.* = .{
            .allocator = allocator,
            .io = session.io,
            .session = session,
            .workers = workers,
            .root = try allocator.dupe(u8, session.project.root),
        };
        errdefer allocator.free(self.root);
        self.thread = std.Thread.spawn(.{}, run, .{self}) catch |err| blk: {
            log.warn("lane views: no reader thread ({s}); the views stay empty", .{@errorName(err)});
            break :blk null;
        };
        return self;
    }

    pub fn source(self: *LiveSource) Source {
        return .{ .ctx = self, .vtable = &vtable };
    }

    const vtable: Source.VTable = .{
        .rows = rowsFn,
        .main_checkpoint_at = mainCheckpointFn,
        .picture = pictureFn,
        .camera = cameraFn,
        .act = actFn,
        .merge_start = mergeStartFn,
        .merge_take = mergeTakeFn,
        .merging = mergingFn,
        .refresh = refreshFn,
        .destroy = destroyFn,
        .workers = workersFn,
    };

    fn from(ctx: *anyopaque) *LiveSource {
        return @ptrCast(@alignCast(ctx));
    }

    fn rowsFn(ctx: *anyopaque, allocator: Allocator, out: *std.ArrayList(Row)) Allocator.Error!void {
        const self = from(ctx);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        out.clearRetainingCapacity();
        try out.appendSlice(allocator, self.snapshot.items);
    }

    fn mainCheckpointFn(ctx: *anyopaque) i64 {
        const self = from(ctx);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.main_checkpoint;
    }

    fn pictureFn(ctx: *anyopaque, name: []const u8, request: Picture) bool {
        return from(ctx).workers.picture(name, .{
            .ring_path = request.ring_path,
            .width = request.width,
            .height = request.height,
            .interval_ms = request.interval_ms,
        });
    }

    fn cameraFn(ctx: *anyopaque, name: []const u8, pose: ?api.CameraPose) bool {
        return from(ctx).workers.camera(name, pose);
    }

    /// On the frame thread: the ops, as the MCP tools and the CLI run them.
    fn actFn(ctx: *anyopaque, name: []const u8, action: Action, buffer: []u8) ?[]const u8 {
        const self = from(ctx);
        const ops = self.session.ops();
        var answer = switch (action) {
            .start => ops.laneNew(self.allocator, .{ .name = name }),
            .stop => ops.laneStop(self.allocator, name),
            .remove => ops.laneRm(self.allocator, .{ .name = name }),
        } catch |err| return std.fmt.bufPrint(buffer, "{s}: {s}", .{ name, @errorName(err) }) catch "refused";
        defer answer.deinit();
        refreshFn(ctx);
        if (answer.refused.len == 0) return null;
        return std.fmt.bufPrint(buffer, "{s}", .{answer.refused}) catch answer.refused[0..@min(answer.refused.len, buffer.len)];
    }

    /// On the frame thread: the session's merge job takes it off the frame
    /// (`ops/merge_background.zig`).
    fn mergeStartFn(ctx: *anyopaque, request: api.MergeLaneRequest) bool {
        const self = from(ctx);
        const jobs = &self.session.merges;
        if (jobs.personBusy()) return false;
        jobs.startForPerson(self.session, request) catch return false;
        return true;
    }

    fn mergeTakeFn(ctx: *anyopaque) ?api.Error!api.MergeLaneAnswer {
        const answer = from(ctx).session.merges.takePerson() orelse return null;
        if (answer) |merged| {
            if (merged.commit.len > 0) refreshFn(ctx);
        } else |_| {}
        return answer;
    }

    fn mergingFn(ctx: *anyopaque) ?[]const u8 {
        return from(ctx).session.merges.merging();
    }

    /// The person's door, where the workers have one.
    fn workersFn(ctx: *anyopaque) ?api.LaneWorkers {
        const workers = from(ctx).workers;
        return if (workers.vtable.person != null) workers else null;
    }

    fn refreshFn(ctx: *anyopaque) void {
        const self = from(ctx);
        self.mutex.lockUncancelable(self.io);
        self.refresh_asked = true;
        self.mutex.unlock(self.io);
        self.wake.signal(self.io);
    }

    fn destroyFn(ctx: *anyopaque) void {
        const self = from(ctx);
        self.mutex.lockUncancelable(self.io);
        self.stopping = true;
        self.mutex.unlock(self.io);
        self.wake.signal(self.io);
        if (self.thread) |thread| thread.join();
        self.snapshot.deinit(self.allocator);
        self.allocator.free(self.root);
        self.allocator.destroy(self);
    }

    /// The reader thread.
    fn run(self: *LiveSource) void {
        var rows: std.ArrayList(Row) = .empty;
        defer rows.deinit(self.allocator);
        // Per lane: the call count git last ran at.
        var git_at: std.StringHashMapUnmanaged(u64) = .empty;
        defer {
            var keys = git_at.keyIterator();
            while (keys.next()) |key| self.allocator.free(key.*);
            git_at.deinit(self.allocator);
        }
        var last_git: ?std.Io.Timestamp = null;
        while (true) {
            self.mutex.lockUncancelable(self.io);
            if (self.stopping) {
                self.mutex.unlock(self.io);
                return;
            }
            const asked = self.refresh_asked;
            self.refresh_asked = false;
            self.mutex.unlock(self.io);

            const now = std.Io.Timestamp.now(self.io, .awake);
            const git_due = asked or last_git == null or last_git.?.durationTo(now).toMilliseconds() >= git_interval_ms;
            if (git_due) {
                last_git = now;
                self.readGit(&rows, &git_at) catch |err| log.warn("lane views: lanes not read ({s})", .{@errorName(err)});
            } else {
                self.readStatus(&rows, &git_at) catch {};
            }
            self.mutex.lockUncancelable(self.io);
            self.snapshot.clearRetainingCapacity();
            self.snapshot.appendSlice(self.allocator, rows.items) catch {};
            if (!self.stopping and !self.refresh_asked) {
                const deadline = (std.Io.Timeout{ .duration = .{ .raw = .fromMilliseconds(status_interval_ms), .clock = .awake } }).toDeadline(self.io);
                self.wake.waitTimeout(self.io, &self.mutex, deadline) catch {};
            }
            self.mutex.unlock(self.io);
        }
    }

    /// Every lane from git, then each one's worker.
    fn readGit(self: *LiveSource, rows: *std.ArrayList(Row), git_at: *std.StringHashMapUnmanaged(u64)) !void {
        var arena_state: std.heap.ArenaAllocator = .init(self.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const lanes = lane_mod.list(arena, self.io, self.root) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            // Not a repository (yet): no lanes.
            else => &[_]lane_mod.Lane{},
        };
        const main_at = lastCheckpoint(arena, self.io, self.root);
        rows.clearRetainingCapacity();
        for (lanes) |one| {
            var row: Row = .{
                .name = .of(one.name),
                .label = .of(one.record.label),
                .colour = lane_mod.colourOf(one),
                .folder = .of(one.path),
                .missing = one.missing,
            };
            if (!one.missing) {
                row.changed = changedCount(arena, self.io, one.path, one.record.base);
                row.unsaved = unsavedCount(arena, self.io, one.path);
                row.checkpoint_at = lastCheckpoint(arena, self.io, one.path);
            }
            try self.fillWorker(arena, &row);
            try rows.append(self.allocator, row);
            const entry = try git_at.getOrPut(self.allocator, one.name);
            if (!entry.found_existing) entry.key_ptr.* = try self.allocator.dupe(u8, one.name);
            entry.value_ptr.* = row.calls;
        }
        self.mutex.lockUncancelable(self.io);
        self.main_checkpoint = main_at;
        self.mutex.unlock(self.io);
    }

    /// Each lane's worker again; a lane whose worker took a call since git
    /// last looked asks for git now.
    fn readStatus(self: *LiveSource, rows: *std.ArrayList(Row), git_at: *std.StringHashMapUnmanaged(u64)) !void {
        var arena_state: std.heap.ArenaAllocator = .init(self.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        for (rows.items) |*row| {
            try self.fillWorker(arena, row);
            const seen = git_at.get(row.name.slice()) orelse 0;
            if (row.calls != seen) {
                self.mutex.lockUncancelable(self.io);
                self.refresh_asked = true;
                self.mutex.unlock(self.io);
            }
        }
    }

    fn fillWorker(self: *LiveSource, arena: Allocator, row: *Row) !void {
        const status = try self.workers.status(arena, row.name.slice());
        row.worker = switch (status.state) {
            inline else => |state| @field(grid.Worker, @tagName(state)),
        };
        row.last_tool.set(status.last_tool);
        row.last_call_age = status.last_call_age;
        row.calls = status.calls;
        row.ended.set(status.ended);
    }
};

/// Files changed in a lane since it was made from `base`, saved or not, plus
/// the new ones git does not track yet. Read-only: no index lock.
pub fn changedCount(arena: Allocator, io: std.Io, lane_path: []const u8, base: []const u8) u32 {
    var runner: git_mod.Runner = .{ .io = io, .root = lane_path };
    var names: std.StringHashMapUnmanaged(void) = .empty;
    if (base.len > 0) {
        if (runner.probe(arena, &.{ "--no-optional-locks", "diff", "--name-only", base, "--" }) catch null) |text| {
            var lines = std.mem.tokenizeScalar(u8, text, '\n');
            while (lines.next()) |line| names.put(arena, line, {}) catch {};
        }
    }
    if (runner.probe(arena, &.{ "--no-optional-locks", "status", "--porcelain", "--untracked-files=all" }) catch null) |text| {
        var lines = std.mem.tokenizeScalar(u8, text, '\n');
        while (lines.next()) |line| {
            if (line.len > 3) names.put(arena, line[3..], {}) catch {};
        }
    }
    return @intCast(@min(names.count(), std.math.maxInt(u32)));
}

/// Files in a lane that differ from its last checkpoint. Read-only.
pub fn unsavedCount(arena: Allocator, io: std.Io, lane_path: []const u8) u32 {
    var runner: git_mod.Runner = .{ .io = io, .root = lane_path };
    const text = (runner.probe(arena, &.{ "--no-optional-locks", "status", "--porcelain" }) catch null) orelse return 0;
    var count: u32 = 0;
    var lines = std.mem.tokenizeScalar(u8, text, '\n');
    while (lines.next()) |_| count += 1;
    return count;
}

/// A folder's last checkpoint (its last commit), Unix seconds; 0 when none.
pub fn lastCheckpoint(arena: Allocator, io: std.Io, folder: []const u8) i64 {
    var runner: git_mod.Runner = .{ .io = io, .root = folder };
    const text = (runner.probe(arena, &.{ "--no-optional-locks", "log", "-1", "--format=%ct" }) catch null) orelse return 0;
    return std.fmt.parseInt(i64, std.mem.trim(u8, text, " \r\n"), 10) catch 0;
}
