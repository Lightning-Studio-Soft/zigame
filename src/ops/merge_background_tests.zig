//! `merge_lane` off the frame (`merge_background.zig`) on a scratch git
//! project with a real lane, whose `post-checkout` hook holds the merge's
//! write: the editor's frames (`Session.pump`) keep coming while the agent's
//! call waits, and the call is answered only once the merge is committed and
//! the open scene shows it. The hook holds git until the test lets it go
//! (`Hold`), so no check reads a clock and no wait has a deadline.
const std = @import("std");
const builtin = @import("builtin");
const api = @import("api.zig");
const ops_mod = @import("ops.zig");
const fixture_mod = @import("merge_lane_ops_tests.zig");
const git_mod = @import("../history/git.zig");
const Patience = @import("../harness/patience.zig").Patience;

const Fixture = fixture_mod.Fixture;
const Session = ops_mod.Session;
const Dir = std.Io.Dir;
const allocator = std.testing.allocator;
const io = std.testing.io;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

/// A lane `sky` whose checkpoint adds a cloud to the open scene and a file
/// of its own (taken whole: `git checkout`, which runs the hook `Hold` puts
/// in place).
fn skyLane(fixture: *Fixture) !void {
    const folder = try fixture.newLane("sky");
    try fixture.addEntity(folder, fixture_mod.cloud);
    const note = try std.fs.path.join(fixture.arena(), &.{ folder, "docs", "sky.txt" });
    try Dir.cwd().createDirPath(io, std.fs.path.dirname(note).?);
    try Dir.cwd().writeFile(io, .{ .sub_path = note, .data = "a cloud over the field\n" });
    try fixture.laneCheckpoint(folder, "agent: a cloud");
}

/// **The agent**, on a thread of its own: `merge_lane` through the mailbox,
/// as the editor's MCP server makes it.
const Agent = struct {
    ops: api.Ops,
    request: api.MergeLaneRequest,
    result: api.Error!api.MergeLaneAnswer = error.NotSupported,
    finished: std.atomic.Value(bool) = .init(false),

    fn main(self: *Agent) void {
        self.result = self.ops.mergeLane(allocator, self.request);
        self.finished.store(true, .release);
    }
};

fn nanosSince(start: std.Io.Timestamp) u64 {
    return @intCast(@max(start.durationTo(std.Io.Clock.awake.now(io)).toNanoseconds(), 0));
}

/// The frames the editor makes while the hook holds git, each one followed by
/// a look at the agent's call, which must still be waiting.
const frames_while_held = 30;
/// A `post-checkout` hook that marks that it holds git, then waits for the
/// test's file with no time limit (the test lets it go on every path, with a
/// `defer`), or until its mark is gone with the test's folder. Its two paths
/// have `/` for separators, which every `sh` reads.
const hold_hook =
    \\#!/bin/sh
    \\: > "{s}"
    \\while [ ! -e "{s}" ] && [ -e "{s}" ]; do sleep 0.01; done
    \\
;

/// git held by `hold_hook` until the test lets it go.
const Hold = struct {
    held: []const u8,
    release: []const u8,

    /// Put `hold_hook` in place: every `git checkout` in the main copy from
    /// here on waits for `letGo`.
    fn init(fixture: *Fixture) !Hold {
        const arena = fixture.arena();
        const held = try std.fs.path.join(arena, &.{ fixture.root, ".git", "test-held" });
        const release = try std.fs.path.join(arena, &.{ fixture.root, ".git", "test-release" });
        const script = try std.fmt.allocPrint(arena, hold_hook, .{ held, release, held });
        if (builtin.os.tag == .windows) std.mem.replaceScalar(u8, script, '\\', '/');
        const hooks = try std.fs.path.join(arena, &.{ fixture.root, ".git", "hooks" });
        try Dir.cwd().createDirPath(io, hooks);
        var directory = try Dir.cwd().openDir(io, hooks, .{});
        defer directory.close(io);
        try directory.writeFile(io, .{ .sub_path = "post-checkout", .data = script });
        if (builtin.os.tag != .windows) try directory.setFilePermissions(io, "post-checkout", @fromBackingInt(@intCast(0o755)), .{});
        return .{ .held = held, .release = release };
    }

    /// Whether the hook is holding git (or has held it).
    fn holding(self: Hold) bool {
        Dir.cwd().access(io, self.held, .{}) catch return false;
        return true;
    }

    /// Let the hook go: every `git checkout` from here on runs through.
    fn letGo(self: Hold) !void {
        try Dir.cwd().writeFile(io, .{ .sub_path = self.release, .data = "" });
    }
};

test "merge_lane through the mailbox: the editor's frames go on while git writes the merge, and the call is answered once it is committed" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const session = fixture.session;
    try skyLane(&fixture);
    const hold = try Hold.init(&fixture);
    // A test that failed early must not leave git held.
    defer hold.letGo() catch {};

    var agent: Agent = .{ .ops = session.threadSafeOps(), .request = .{ .name = "sky" } };
    const thread = try std.Thread.spawn(.{}, Agent.main, .{&agent});
    // While the hook holds git, frame after frame comes back, and the call
    // waits. A git that runs no hook answers the call: the count below says so.
    var frames: u32 = 0;
    var longest: u64 = 0;
    // What the lane's view and the status strip read while it merges.
    var seen_merging = false;
    var patience: Patience = .start(io, "the hook to hold git");
    while (frames < frames_while_held and !agent.finished.load(.acquire)) {
        if (patience.due()) std.debug.print("  frames while held: {d}\n", .{frames});
        const frame_start = std.Io.Clock.awake.now(io);
        _ = session.pump();
        longest = @max(longest, nanosSince(frame_start));
        if (session.merges.merging()) |name| seen_merging = std.mem.eql(u8, name, "sky");
        if (hold.holding()) frames += 1;
        std.Io.sleep(io, .fromMilliseconds(2), .awake) catch {};
    }
    const answered_while_held = agent.finished.load(.acquire);
    try hold.letGo();
    pumpUntil(session, "the merge to be answered", &agent, agentDone);
    thread.join();
    var answer = try agent.result;
    defer answer.deinit();

    std.debug.print("merge_lane off the frame: {d} frames while git was held, the longest {d} us\n", .{ frames, longest / std.time.ns_per_us });
    try expectEqualStrings("", answer.refused);
    try expect(answer.commit.len > 0);
    try expectEqualStrings("merge: sky: a cloud", answer.subject);
    try expectEqual(@as(u32, frames_while_held), frames);
    try expect(!answered_while_held);
    try expect(seen_merging);
    try expect(session.merges.merging() == null);
    // Answered once committed, with the open scene loaded again from it.
    try expectEqualStrings("merge: sky: a cloud", try fixture.git(fixture.root, &.{ "log", "-1", "--format=%s" }));
    try expect(answer.reloaded);
    try expect(fixture.named("Cloud") != null);
}

/// Pump frames until `done` says so, with no deadline: what it waits for is
/// git's, on a thread of its own, and a busy machine runs it late.
fn pumpUntil(session: *Session, what: []const u8, context: anytype, comptime done: fn (@TypeOf(context)) bool) void {
    var patience: Patience = .start(io, what);
    while (!done(context)) {
        _ = patience.due();
        _ = session.pump();
        std.Io.sleep(io, .fromMilliseconds(1), .awake) catch {};
    }
}

/// The merge is writing. Only a held git keeps this true until the test looks:
/// a merge let go passes through it in a moment.
fn writing(session: *Session) bool {
    const job = session.merges.running orelse return false;
    return job.work.stage == .write and !job.work.done();
}

fn agentDone(agent: *Agent) bool {
    return agent.finished.load(.acquire);
}

/// A second lane, `sea`, whose checkpoint adds a file of its own.
fn seaLane(fixture: *Fixture) !void {
    const folder = try fixture.newLane("sea");
    const note = try std.fs.path.join(fixture.arena(), &.{ folder, "docs", "sea.txt" });
    try Dir.cwd().createDirPath(io, std.fs.path.dirname(note).?);
    try Dir.cwd().writeFile(io, .{ .sub_path = note, .data = "waves\n" });
    try fixture.laneCheckpoint(folder, "agent: the sea");
}

/// **Another call** to the main copy, on a thread of its own; it notes the
/// main copy's last checkpoint when its answer came.
const Reader = struct {
    ops: api.Ops,
    root: []const u8,
    result: api.Error!usize = error.NotSupported,
    subject_buffer: [80]u8 = undefined,
    subject: []const u8 = "",
    finished: std.atomic.Value(bool) = .init(false),

    fn main(self: *Reader) void {
        if (self.ops.listEntities(allocator)) |list| {
            self.result = list.len;
            @import("entity_ops.zig").freeEntitySummaries(allocator, list);
        } else |err| self.result = err;
        var arena_state: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
        defer arena_state.deinit();
        var runner: git_mod.Runner = .{ .io = io, .root = self.root };
        const subject = runner.output(arena_state.allocator(), &.{ "log", "-1", "--format=%s" }) catch "";
        const length = @min(subject.len, self.subject_buffer.len);
        @memcpy(self.subject_buffer[0..length], subject[0..length]);
        self.subject = self.subject_buffer[0..length];
        self.finished.store(true, .release);
    }
};

test "merge_lane through the mailbox: the view and the status strip can say which lane merges, a second merge waits its turn, and a call to the main copy while it writes runs after it" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const session = fixture.session;
    try skyLane(&fixture);
    try seaLane(&fixture);
    const hold = try Hold.init(&fixture);
    defer hold.letGo() catch {};

    var first: Agent = .{ .ops = session.threadSafeOps(), .request = .{ .name = "sky" } };
    const first_thread = try std.Thread.spawn(.{}, Agent.main, .{&first});
    pumpUntil(session, "the first merge to write", session, writing);
    try expectEqualStrings("sky", session.merges.merging().?);

    var second: Agent = .{ .ops = session.threadSafeOps(), .request = .{ .name = "sea" } };
    var reader: Reader = .{ .ops = session.threadSafeOps(), .root = fixture.root };
    const second_thread = try std.Thread.spawn(.{}, Agent.main, .{&second});
    // The second merge is queued before the reader asks.
    pumpUntil(session, "the second merge to wait its turn", session, struct {
        fn one(s: *Session) bool {
            return s.merges.waiting.items.len == 1;
        }
    }.one);
    const reader_thread = try std.Thread.spawn(.{}, Reader.main, .{&reader});
    pumpUntil(session, "the reader's call to be held", session, struct {
        fn held(s: *Session) bool {
            return s.merges.held.items.len == 1 or s.merges.running == null;
        }
    }.held);
    try expectEqual(@as(usize, 1), session.merges.held.items.len);
    try expect(!reader.finished.load(.acquire));

    try hold.letGo();
    pumpUntil(session, "the second merge to be answered", &second, agentDone);
    pumpUntil(session, "the held reader to be answered", &reader, struct {
        fn done(r: *Reader) bool {
            return r.finished.load(.acquire);
        }
    }.done);
    first_thread.join();
    second_thread.join();
    reader_thread.join();

    var one = try first.result;
    defer one.deinit();
    var two = try second.result;
    defer two.deinit();
    try expect(one.commit.len > 0);
    try expect(two.commit.len > 0);
    _ = try reader.result;
    // In the order they came: the first merge, the call it held, the second.
    try expectEqualStrings("merge: sky: a cloud", reader.subject);
    try expectEqualStrings("merge: sea: the sea", try fixture.git(fixture.root, &.{ "log", "-1", "--format=%s" }));
    try expectEqualStrings("merge: sky: a cloud", try fixture.git(fixture.root, &.{ "log", "-1", "--format=%s", "HEAD~1" }));
    try expect(session.merges.merging() == null);
    try expect(session.merges.running == null);
}

test "merge_lane through the mailbox: an edit the person makes while git writes the merge is kept on top of it, unsaved" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const session = fixture.session;
    try skyLane(&fixture);
    const hold = try Hold.init(&fixture);
    defer hold.letGo() catch {};

    var agent: Agent = .{ .ops = session.threadSafeOps(), .request = .{ .name = "sky" } };
    const thread = try std.Thread.spawn(.{}, Agent.main, .{&agent});
    pumpUntil(session, "the merge to write", session, writing);
    // The person moves the camera in the drawer meanwhile (the frame's own door).
    try session.ops().setComponent(.{ .entity = 0, .component = "Transform", .fields_json = "{\"position\":[4,5,6]}" });
    try hold.letGo();
    pumpUntil(session, "the merge to be answered", &agent, agentDone);
    thread.join();
    var answer = try agent.result;
    defer answer.deinit();
    try expect(answer.commit.len > 0);
    try expect(answer.reloaded);
    // Both: the lane's cloud and the person's move.
    try expect(fixture.named("Cloud") != null);
    try expectEqualStrings("[4, 5, 6]", try fixture.position(0));
    // The move is not in the merge: the file has the cloud and the old place.
    const doc = try fixture.sceneDoc(fixture.root);
    const text = try std.json.Stringify.valueAlloc(fixture.arena(), doc, .{});
    try expect(std.mem.indexOf(u8, text, "Cloud") != null);
    try expect(std.mem.indexOf(u8, text, "[4,5,6]") == null);
}

test "merge_lane through the mailbox: closing while a merge writes waits for its commit and fails the call; a merge waiting its turn fails at once" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const session = fixture.session;
    try skyLane(&fixture);
    try seaLane(&fixture);
    const hold = try Hold.init(&fixture);
    defer hold.letGo() catch {};

    var first: Agent = .{ .ops = session.threadSafeOps(), .request = .{ .name = "sky" } };
    const first_thread = try std.Thread.spawn(.{}, Agent.main, .{&first});
    pumpUntil(session, "the first merge to write", session, writing);
    var second: Agent = .{ .ops = session.threadSafeOps(), .request = .{ .name = "sea" } };
    const second_thread = try std.Thread.spawn(.{}, Agent.main, .{&second});
    pumpUntil(session, "the second merge to wait its turn", session, struct {
        fn one(s: *Session) bool {
            return s.merges.waiting.items.len == 1;
        }
    }.one);
    // Git let go and the session closed at once, with no frame between: the
    // close finds the merge writing (or, on a machine that paused this
    // thread, just written and not yet answered) and waits for its commit.
    try hold.letGo();
    session.mailbox.close();
    first_thread.join();
    second_thread.join();
    try std.testing.expectError(error.NotSupported, first.result);
    try std.testing.expectError(error.NotSupported, second.result);
    try expect(session.merges.running == null);
    // The merge being written was whole before the close returned.
    try expectEqualStrings("merge: sky: a cloud", try fixture.git(fixture.root, &.{ "log", "-1", "--format=%s" }));
}

test "merge_lane for the person (the merge sheet) runs off the frame too: its plan, then the merge, each answered to the sheet" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const session = fixture.session;
    try skyLane(&fixture);
    _ = session.pump();
    try expect(session.merges.background());

    try session.merges.startForPerson(session, .{ .name = "sky", .plan = true });
    try expect(session.merges.personBusy());
    pumpUntil(session, "the plan to be answered", session, struct {
        fn answered(s: *Session) bool {
            return s.merges.person != null;
        }
    }.answered);
    var plan = try session.merges.takePerson().?;
    defer plan.deinit();
    try expect(plan.planned);
    try expectEqual(@as(usize, 2), plan.changes.len);
    try expect(fixture.named("Cloud") == null);

    const hold = try Hold.init(&fixture);
    defer hold.letGo() catch {};
    try session.merges.startForPerson(session, .{ .name = "sky", .files = &.{"docs/sky.txt"} });
    pumpUntil(session, "the merge to write", session, writing);
    try expectEqualStrings("sky", session.merges.merging().?);
    try hold.letGo();
    pumpUntil(session, "the merge to be answered", session, struct {
        fn answered(s: *Session) bool {
            return s.merges.person != null;
        }
    }.answered);
    var merged = try session.merges.takePerson().?;
    defer merged.deinit();
    try expect(merged.commit.len > 0);
    try expectEqual(@as(usize, 1), merged.changes.len);
    try expectEqualStrings("docs/sky.txt", merged.changes[0].path);
    try expect(!session.merges.personBusy());
}

/// Pump until the watcher has told everything that had changed before now.
fn scanned(session: *Session) void {
    const watcher = session.watcher.?;
    const until = watcher.scanCount() + 4;
    var patience: Patience = .start(io, "the watcher's thread to scan");
    while (watcher.scanCount() < until) {
        _ = patience.due();
        _ = session.pump();
        std.Io.sleep(io, .fromMilliseconds(2), .awake) catch {};
    }
    _ = session.pump();
}

test "a merge is loaded on one frame, and the chat's list of checkpoints is told on the next: not both on one" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const session = fixture.session;
    const folder = try fixture.newLane("sky");
    try fixture.addEntity(folder, fixture_mod.cloud);
    try fixture.laneCheckpoint(folder, "agent: a cloud");
    // The lane's own checkpoint is told first.
    scanned(session);

    const revision = session.historyRevision();
    try session.merges.startForPerson(session, .{ .name = "sky" });
    var patience: Patience = .start(io, "the merged scene to be loaded");
    while (fixture.named("Cloud") == null) {
        _ = patience.due();
        _ = session.pump();
        std.Io.sleep(io, .fromMilliseconds(1), .awake) catch {};
    }
    // The frame that loaded the scene: its `git log` is not on it too.
    try expectEqual(revision, session.historyRevision());
    _ = session.pump();
    try expectEqual(revision +% 1, session.historyRevision());
    // Told once: the watcher knows the commit was this session's own.
    scanned(session);
    try expectEqual(revision +% 1, session.historyRevision());
    const answer = try (session.merges.takePerson() orelse return error.NoAnswer);
    defer answer.deinit();
    try expectEqualStrings("", answer.refused);
}
