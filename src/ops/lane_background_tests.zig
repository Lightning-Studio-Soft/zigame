//! `lane_new` off the frame (`lane_background.zig`) on a scratch git project
//! whose `post-checkout` hook holds `git worktree add` until the test lets it
//! go: the editor's frames (`Session.pump`) keep coming while the agent's call
//! waits, and the call is answered only once the copy exists. The direct door
//! (`session.ops()`) still runs start to end with no frame at all, and closing
//! fails a waiting call while git finishes alone. No check reads a clock and
//! no wait has a deadline: a frame that waited for git would wait for a hook
//! only the test can end, and the hang stop names the wait.
const std = @import("std");
const test_project = @import("../project/test_project.zig");
const builtin = @import("builtin");
const api = @import("api.zig");
const ops_mod = @import("ops.zig");
const Project = @import("../project/project.zig").Project;
const git_mod = @import("../history/git.zig");
const Patience = @import("../harness/patience.zig").Patience;

const Session = ops_mod.Session;
const Dir = std.Io.Dir;
const allocator = std.testing.allocator;
const io = std.testing.io;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

/// The frames the editor makes while the hook holds git, each one followed by
/// a look at the agent's call, which must still be waiting.
const frames_while_held = 30;
/// The `post-checkout` hook: it marks that it holds git, then waits for the
/// test's file with no time limit (`Machine.deinit` lets it go on every
/// path), or until its mark is gone with the test's folder. Its two paths
/// have `/` for separators, which every `sh` reads.
const hold_hook =
    \\#!/bin/sh
    \\: > "{s}"
    \\while [ ! -e "{s}" ] && [ -e "{s}" ]; do sleep 0.01; done
    \\
;

const Machine = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    session: *Session,
    /// The file the hook writes while it holds git.
    held: []u8,
    /// The file that lets the hook go.
    release: []u8,

    /// A git project with one lane made through the direct door (which puts
    /// the `.gitignore` line in), then the hook that holds git.
    fn init() !Machine {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [Dir.max_path_bytes]u8 = undefined;
        const base = buffer[0..try tmp.dir.realPath(io, &buffer)];
        const root = try std.fs.path.join(allocator, &.{ base, "proj" });
        errdefer allocator.free(root);
        try test_project.createWithGit(root, "empty", "proj");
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

        const held = try std.fs.path.join(allocator, &.{ base, "held" });
        errdefer allocator.free(held);
        const release = try std.fs.path.join(allocator, &.{ base, "release" });
        errdefer allocator.free(release);
        const script = try std.fmt.allocPrint(allocator, hold_hook, .{ held, release, held });
        defer allocator.free(script);
        if (builtin.os.tag == .windows) std.mem.replaceScalar(u8, script, '\\', '/');
        const hooks = try std.fs.path.join(allocator, &.{ root, ".git", "hooks" });
        defer allocator.free(hooks);
        try Dir.cwd().createDirPath(io, hooks);
        var directory = try Dir.cwd().openDir(io, hooks, .{});
        defer directory.close(io);
        try directory.writeFile(io, .{ .sub_path = "post-checkout", .data = script });
        if (builtin.os.tag != .windows) try directory.setFilePermissions(io, "post-checkout", @fromBackingInt(@intCast(0o755)), .{});
        return .{ .tmp = tmp, .root = root, .session = session, .held = held, .release = release };
    }

    fn deinit(self: *Machine) void {
        // A test that failed early must not leave git held.
        self.letGo() catch {};
        self.session.deinit();
        allocator.free(self.held);
        allocator.free(self.release);
        allocator.free(self.root);
        self.tmp.cleanup();
    }

    /// Whether the hook is holding git (or has held it).
    fn holding(self: *const Machine) bool {
        Dir.cwd().access(io, self.held, .{}) catch return false;
        return true;
    }

    /// Let the hook go: every `git worktree add` from here on runs through.
    fn letGo(self: *const Machine) !void {
        try Dir.cwd().writeFile(io, .{ .sub_path = self.release, .data = "" });
    }

    /// Pump frames until `done` says so, with no deadline: what it waits for
    /// is git's, on a thread of its own, and a busy machine runs it late.
    fn pumpUntil(self: *Machine, what: []const u8, context: anytype, comptime done: fn (@TypeOf(context)) bool) void {
        var patience: Patience = .start(io, what);
        while (!done(context)) {
            _ = patience.due();
            _ = self.session.pump();
            std.Io.sleep(io, .fromMilliseconds(2), .awake) catch {};
        }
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

fn agentDone(agent: *Agent) bool {
    return agent.finished.load(.acquire);
}

test "lane_new through the mailbox: the editor's frames go on while git makes the copy, and the call is answered once it exists" {
    var machine = try Machine.init();
    defer machine.deinit();
    const session = machine.session;

    var agent: Agent = .{ .ops = session.threadSafeOps(), .name = "slow", .root = machine.root };
    const thread = try std.Thread.spawn(.{}, Agent.main, .{&agent});
    // While the hook holds git, frame after frame comes back, and the call
    // waits. A git that runs no hook answers the call: the count below says so.
    var frames: u32 = 0;
    var longest: u64 = 0;
    var patience: Patience = .start(io, "the hook to hold git");
    while (frames < frames_while_held and !agent.finished.load(.acquire)) {
        if (patience.due()) std.debug.print("  frames while held: {d}\n", .{frames});
        const frame_start = std.Io.Clock.awake.now(io);
        _ = session.pump();
        longest = @max(longest, nanosSince(frame_start));
        if (machine.holding()) frames += 1;
        std.Io.sleep(io, .fromMilliseconds(2), .awake) catch {};
    }
    const answered_while_held = agent.finished.load(.acquire);
    try machine.letGo();
    machine.pumpUntil("the lane to be answered", &agent, agentDone);
    thread.join();
    var answer = try agent.result;
    defer answer.deinit();

    std.debug.print("lane_new off the frame: {d} frames while git was held, the longest {d} us\n", .{ frames, longest / std.time.ns_per_us });
    try expectEqual(@as(u32, frames_while_held), frames);
    try expect(!answered_while_held);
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
    machine.pumpUntil("the lane to be found again", &again, agentDone);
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
    // The first is held in git, so the second waits its turn.
    machine.pumpUntil("the second lane to wait its turn", session, struct {
        fn queued(s: *Session) bool {
            return s.lanes.jobs.waiting.items.len == 1;
        }
    }.queued);
    try expect(session.lanes.jobs.running != null);
    try expect(!agents[0].finished.load(.acquire) and !agents[1].finished.load(.acquire));
    try machine.letGo();
    for (&agents) |*agent| machine.pumpUntil("each lane to be answered", agent, agentDone);
    for (threads) |thread| thread.join();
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
    machine.pumpUntil("the hook to hold the lane's git", &machine, struct {
        fn held(m: *Machine) bool {
            return m.session.lanes.jobs.running != null and m.holding();
        }
    }.held);
    session.mailbox.close();
    thread.join();
    try std.testing.expectError(error.NotSupported, agent.result);
    try expect(session.lanes.jobs.running == null);
    // git goes on alone once the hook lets it go and makes the copy, its record
    // written last; then a moment for the thread's last `git status`.
    try machine.letGo();
    var patience: Patience = .start(io, "the let-go git to write the lane's record");
    while (!recorded(machine.root, "late")) {
        _ = patience.due();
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
