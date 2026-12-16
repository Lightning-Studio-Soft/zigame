//! `lane_new` off the frame (`lane_background.zig`) on a scratch git project
//! whose `post-checkout` hook sleeps, so `git worktree add` takes a second:
//! the editor's frames (`Session.pump`) each stay under one frame's time
//! while the agent's call waits, and the call is answered only once the copy
//! exists. The direct door (`session.ops()`) still runs start to end with no
//! frame at all, and closing fails a waiting call while git finishes alone.
const std = @import("std");
const builtin = @import("builtin");
const api = @import("api.zig");
const ops_mod = @import("ops.zig");
const Project = @import("../project/project.zig").Project;
const git_mod = @import("../history/git.zig");

const Session = ops_mod.Session;
const Dir = std.Io.Dir;
const allocator = std.testing.allocator;
const io = std.testing.io;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

/// One frame at 60 Hz, in nanoseconds.
const frame_ns: u64 = 16_700_000;
/// How long the hook holds `git worktree add`.
const hook_seconds = 1;
/// The fewest frames a second of wall time that says the frames kept
/// coming. Not a count: the loop sleeps 2 ms a frame, and Windows rounds a
/// sleep up to its timer's tick (15.6 ms unless a program raises the
/// resolution), so a count measures the timer (84 frames in 1315 ms on the
/// PC, 2026-12-11), not the editor. A frame held by git for the hook's
/// second makes about one frame a second.
const min_frames_per_second = 20;

const Machine = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    session: *Session,

    /// A git project with one lane made through the direct door (which puts
    /// the `.gitignore` line in), then the slow hook.
    fn init() !Machine {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [Dir.max_path_bytes]u8 = undefined;
        const base = buffer[0..try tmp.dir.realPath(io, &buffer)];
        const root = try std.fs.path.join(allocator, &.{ base, "proj" });
        errdefer allocator.free(root);
        var project = try Project.createWithOptions(allocator, root, "empty", "proj", .{ .git = true });
        project.deinit();
        var probe_arena: std.heap.ArenaAllocator = .init(allocator);
        defer probe_arena.deinit();
        var runner: git_mod.Runner = .{ .io = io, .root = root };
        if (!(runner.succeeds(probe_arena.allocator(), &.{ "rev-parse", "--verify", "--quiet", "HEAD" }) catch false)) return error.SkipZigTest;
        const session = try Session.open(allocator, io, root);
        errdefer session.deinit();
        session.lanes = .{ .now = 1765400000 };

        // The direct door, no frame pumped: answered with the copy made.
        var first = try session.ops().laneNew(allocator, .{ .name = "first" });
        defer first.deinit();
        try expectEqualStrings("", first.refused);
        try expect(exists(root, "first"));

        const hooks = try std.fs.path.join(allocator, &.{ root, ".git", "hooks" });
        defer allocator.free(hooks);
        try Dir.cwd().createDirPath(io, hooks);
        var directory = try Dir.cwd().openDir(io, hooks, .{});
        defer directory.close(io);
        try directory.writeFile(io, .{ .sub_path = "post-checkout", .data = std.fmt.comptimePrint("#!/bin/sh\nsleep {d}\n", .{hook_seconds}) });
        if (builtin.os.tag != .windows) try directory.setFilePermissions(io, "post-checkout", @fromBackingInt(@intCast(0o755)), .{});
        return .{ .tmp = tmp, .root = root, .session = session };
    }

    fn deinit(self: *Machine) void {
        self.session.deinit();
        allocator.free(self.root);
        self.tmp.cleanup();
    }
};

/// Whether lane `name`'s copy has its project.json.
fn exists(root: []const u8, name: []const u8) bool {
    var buffer: [Dir.max_path_bytes]u8 = undefined;
    const path = std.fmt.bufPrint(&buffer, "{s}/.claude/worktrees/{s}/project.json", .{ root, name }) catch return false;
    Dir.cwd().access(io, path, .{}) catch return false;
    return true;
}

/// **The agent**, on a thread of its own: `lane_new` through the mailbox,
/// as the MCP listener (and Claude Code's WorktreeCreate hook) make it.
const Agent = struct {
    ops: api.Ops,
    name: []const u8,
    result: api.Error!api.LaneAnswer = error.NotSupported,
    /// Whether the copy existed when the call came back.
    copy_there: bool = false,
    root: []const u8,
    finished: std.atomic.Value(bool) = .init(false),

    fn main(self: *Agent) void {
        self.result = self.ops.laneNew(allocator, .{ .name = self.name });
        self.copy_there = exists(self.root, self.name);
        self.finished.store(true, .release);
    }
};

fn nanosSince(start: std.Io.Timestamp) u64 {
    return @intCast(@max(start.durationTo(std.Io.Clock.awake.now(io)).toNanoseconds(), 0));
}

test "lane_new through the mailbox: each editor frame stays under one frame's time while git makes the copy, and the call is answered once it exists" {
    var machine = try Machine.init();
    defer machine.deinit();
    const session = machine.session;

    var agent: Agent = .{ .ops = session.threadSafeOps(), .name = "slow", .root = machine.root };
    const started = std.Io.Clock.awake.now(io);
    const thread = try std.Thread.spawn(.{}, Agent.main, .{&agent});
    var frames: u32 = 0;
    var longest: u64 = 0;
    while (!agent.finished.load(.acquire)) {
        const frame_start = std.Io.Clock.awake.now(io);
        _ = session.pump();
        longest = @max(longest, nanosSince(frame_start));
        frames += 1;
        if (nanosSince(started) > 60 * std.time.ns_per_s) break;
        std.Io.sleep(io, .fromMilliseconds(2), .awake) catch {};
    }
    thread.join();
    const took = nanosSince(started);
    var answer = try agent.result;
    defer answer.deinit();

    std.debug.print("lane_new off the frame: {d} frames in {d} ms, the longest {d} us\n", .{ frames, took / std.time.ns_per_ms, longest / std.time.ns_per_us });
    // The hook held git for its second, and the frames kept coming.
    try expect(took >= hook_seconds * std.time.ns_per_s);
    try expect(@as(u64, frames) * std.time.ns_per_s >= min_frames_per_second * took);
    try expect(longest < frame_ns);
    // The answer is the lane made, and its copy was there when it came.
    try expectEqualStrings("", answer.refused);
    try expectEqualStrings("slow", answer.lane.?.name);
    try expectEqualStrings("lane/slow", answer.lane.?.branch);
    try expect(!answer.existed);
    try expect(agent.copy_there);
    try expect(session.lanes.jobs.running == null);

    // Asked again, the same lane is found, not made: off the frame too.
    var again: Agent = .{ .ops = session.threadSafeOps(), .name = "slow", .root = machine.root };
    const second = try std.Thread.spawn(.{}, Agent.main, .{&again});
    while (!again.finished.load(.acquire)) {
        _ = session.pump();
        std.Io.sleep(io, .fromMilliseconds(1), .awake) catch {};
    }
    second.join();
    var found = try again.result;
    defer found.deinit();
    try expect(found.existed);
    try expectEqualStrings("slow", found.lane.?.name);
}

test "lane_new through the mailbox: two at once are made one after the other, each under its own name" {
    var machine = try Machine.init();
    defer machine.deinit();
    const session = machine.session;
    var agents = [_]Agent{
        .{ .ops = session.threadSafeOps(), .name = "one", .root = machine.root },
        .{ .ops = session.threadSafeOps(), .name = "two", .root = machine.root },
    };
    var threads: [2]std.Thread = undefined;
    for (&agents, &threads) |*agent, *thread| thread.* = try std.Thread.spawn(.{}, Agent.main, .{agent});
    const started = std.Io.Clock.awake.now(io);
    var most_waiting: usize = 0;
    while (!agents[0].finished.load(.acquire) or !agents[1].finished.load(.acquire)) {
        _ = session.pump();
        most_waiting = @max(most_waiting, session.lanes.jobs.waiting.items.len);
        if (nanosSince(started) > 60 * std.time.ns_per_s) break;
        std.Io.sleep(io, .fromMilliseconds(2), .awake) catch {};
    }
    for (threads) |thread| thread.join();
    // One waited its turn: both hooks' seconds, one after the other.
    try expectEqual(@as(usize, 1), most_waiting);
    try expect(nanosSince(started) >= 2 * hook_seconds * std.time.ns_per_s);
    for (&agents) |*agent| {
        var answer = try agent.result;
        defer answer.deinit();
        try expectEqualStrings(agent.name, answer.lane.?.name);
        try expect(agent.copy_there);
    }
}

test "lane_new through the mailbox: closing while git works fails the waiting call at once and leaves git to finish the copy" {
    var machine = try Machine.init();
    defer machine.deinit();
    const session = machine.session;
    var agent: Agent = .{ .ops = session.threadSafeOps(), .name = "late", .root = machine.root };
    const thread = try std.Thread.spawn(.{}, Agent.main, .{&agent});
    var spins: u32 = 0;
    while (session.lanes.jobs.running == null) : (spins += 1) {
        if (spins > 10_000) break;
        _ = session.pump();
        std.Io.sleep(io, .fromMilliseconds(1), .awake) catch {};
    }
    try expect(session.lanes.jobs.running != null);
    session.mailbox.close();
    thread.join();
    try std.testing.expectError(error.NotSupported, agent.result);
    try expect(session.lanes.jobs.running == null);
    // git goes on alone and makes the copy, its record written once the hook
    // is done (bounded wait); then a moment for the thread's last `git status`.
    spins = 0;
    while (!recorded(machine.root, "late") and spins < 5000) : (spins += 1) {
        std.Io.sleep(io, .fromMilliseconds(2), .awake) catch {};
    }
    try expect(exists(machine.root, "late"));
    try expect(recorded(machine.root, "late"));
    std.Io.sleep(io, .fromMilliseconds(300), .awake) catch {};
}

/// Whether lane `name`'s record is written (after `git worktree add`).
fn recorded(root: []const u8, name: []const u8) bool {
    var buffer: [Dir.max_path_bytes]u8 = undefined;
    const path = std.fmt.bufPrint(&buffer, "{s}/.claude/worktrees/{s}/.zigame/lane.json", .{ root, name }) catch return false;
    Dir.cwd().access(io, path, .{}) catch return false;
    return true;
}
