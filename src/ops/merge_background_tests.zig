//! `merge_lane` off the frame (`merge_background.zig`) on a scratch git
//! project with a real lane, whose `post-checkout` hook sleeps so the merge's
//! write takes a second: the editor's frames (`Session.pump`) each stay under
//! one frame's time while the agent's call waits, and the call is answered
//! only once the merge is committed and the open scene shows it.
const std = @import("std");
const builtin = @import("builtin");
const api = @import("api.zig");
const ops_mod = @import("ops.zig");
const fixture_mod = @import("merge_lane_ops_tests.zig");
const git_mod = @import("../history/git.zig");

const Fixture = fixture_mod.Fixture;
const Session = ops_mod.Session;
const Dir = std.Io.Dir;
const allocator = std.testing.allocator;
const io = std.testing.io;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

/// One frame at 60 Hz, in nanoseconds.
const frame_ns: u64 = 16_700_000;
/// How long the hook holds each `git checkout`.
const hook_seconds = 1;
/// The fewest frames a second of wall time that says the frames kept
/// coming. Not a count: the loop sleeps 2 ms a frame, and Windows rounds a
/// sleep up to its timer's tick (15.6 ms unless a program raises the
/// resolution), so a count measures the timer (97 frames in 1500 ms on the
/// PC, 2026-12-11), not the editor. A frame held by git for the hook's
/// second makes about one frame a second.
const min_frames_per_second = 20;

/// A lane `sky` whose checkpoint adds a cloud to the open scene and a file
/// of its own (taken whole: `git checkout`, which runs the slow hook), then
/// the hook.
fn skyLane(fixture: *Fixture) !void {
    const folder = try fixture.newLane("sky");
    try fixture.addEntity(folder, fixture_mod.cloud);
    const note = try std.fs.path.join(fixture.arena(), &.{ folder, "docs", "sky.txt" });
    try Dir.cwd().createDirPath(io, std.fs.path.dirname(note).?);
    try Dir.cwd().writeFile(io, .{ .sub_path = note, .data = "a cloud over the field\n" });
    try fixture.laneCheckpoint(folder, "agent: a cloud");
    const hooks = try std.fs.path.join(fixture.arena(), &.{ fixture.root, ".git", "hooks" });
    try Dir.cwd().createDirPath(io, hooks);
    var directory = try Dir.cwd().openDir(io, hooks, .{});
    defer directory.close(io);
    try directory.writeFile(io, .{ .sub_path = "post-checkout", .data = std.fmt.comptimePrint("#!/bin/sh\nsleep {d}\n", .{hook_seconds}) });
    if (builtin.os.tag != .windows) try directory.setFilePermissions(io, "post-checkout", @fromBackingInt(@intCast(0o755)), .{});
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

test "merge_lane through the mailbox: each editor frame stays under one frame's time while git writes the merge, and the call is answered once it is committed" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const session = fixture.session;
    try skyLane(&fixture);

    var agent: Agent = .{ .ops = session.threadSafeOps(), .request = .{ .name = "sky" } };
    const started = std.Io.Clock.awake.now(io);
    const thread = try std.Thread.spawn(.{}, Agent.main, .{&agent});
    var frames: u32 = 0;
    var longest: u64 = 0;
    // What the lane's view and the status strip read while it merges.
    var seen_merging = false;
    while (!agent.finished.load(.acquire)) {
        const frame_start = std.Io.Clock.awake.now(io);
        _ = session.pump();
        longest = @max(longest, nanosSince(frame_start));
        if (session.merges.merging()) |name| seen_merging = std.mem.eql(u8, name, "sky");
        frames += 1;
        if (nanosSince(started) > 60 * std.time.ns_per_s) break;
        std.Io.sleep(io, .fromMilliseconds(2), .awake) catch {};
    }
    thread.join();
    const took = nanosSince(started);
    var answer = try agent.result;
    defer answer.deinit();

    std.debug.print("merge_lane off the frame: {d} frames in {d} ms, the longest {d} us\n", .{ frames, took / std.time.ns_per_ms, longest / std.time.ns_per_us });
    try expectEqualStrings("", answer.refused);
    try expect(answer.commit.len > 0);
    try expectEqualStrings("merge: sky: a cloud", answer.subject);
    // The hook held git for its second, and the frames kept coming.
    try expect(took >= hook_seconds * std.time.ns_per_s);
    try expect(@as(u64, frames) * std.time.ns_per_s >= min_frames_per_second * took);
    try expect(longest < frame_ns);
    try expect(seen_merging);
    try expect(session.merges.merging() == null);
    // Answered once committed, with the open scene loaded again from it.
    try expectEqualStrings("merge: sky: a cloud", try fixture.git(fixture.root, &.{ "log", "-1", "--format=%s" }));
    try expect(answer.reloaded);
    try expect(fixture.named("Cloud") != null);
}

/// Pump frames until `done` says so (at most `seconds`).
fn pumpUntil(session: *Session, seconds: u64, context: anytype, comptime done: fn (@TypeOf(context)) bool) !void {
    const started = std.Io.Clock.awake.now(io);
    while (!done(context)) {
        _ = session.pump();
        if (nanosSince(started) > seconds * std.time.ns_per_s) return error.TestTimedOut;
        std.Io.sleep(io, .fromMilliseconds(1), .awake) catch {};
    }
}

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

    var first: Agent = .{ .ops = session.threadSafeOps(), .request = .{ .name = "sky" } };
    const first_thread = try std.Thread.spawn(.{}, Agent.main, .{&first});
    try pumpUntil(session, 30, session, writing);
    try expectEqualStrings("sky", session.merges.merging().?);

    var second: Agent = .{ .ops = session.threadSafeOps(), .request = .{ .name = "sea" } };
    var reader: Reader = .{ .ops = session.threadSafeOps(), .root = fixture.root };
    const second_thread = try std.Thread.spawn(.{}, Agent.main, .{&second});
    // The second merge is queued before the reader asks.
    try pumpUntil(session, 30, session, struct {
        fn one(s: *Session) bool {
            return s.merges.waiting.items.len == 1;
        }
    }.one);
    const reader_thread = try std.Thread.spawn(.{}, Reader.main, .{&reader});
    try pumpUntil(session, 30, session, struct {
        fn held(s: *Session) bool {
            return s.merges.held.items.len == 1 or s.merges.running == null;
        }
    }.held);
    try expectEqual(@as(usize, 1), session.merges.held.items.len);
    try expect(!reader.finished.load(.acquire));

    try pumpUntil(session, 60, &second, agentDone);
    try pumpUntil(session, 10, &reader, struct {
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

    var agent: Agent = .{ .ops = session.threadSafeOps(), .request = .{ .name = "sky" } };
    const thread = try std.Thread.spawn(.{}, Agent.main, .{&agent});
    try pumpUntil(session, 30, session, writing);
    // The person moves the camera in the drawer meanwhile (the frame's own door).
    try session.ops().setComponent(.{ .entity = 0, .component = "Transform", .fields_json = "{\"position\":[4,5,6]}" });
    try pumpUntil(session, 30, &agent, agentDone);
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

    var first: Agent = .{ .ops = session.threadSafeOps(), .request = .{ .name = "sky" } };
    const first_thread = try std.Thread.spawn(.{}, Agent.main, .{&first});
    try pumpUntil(session, 30, session, writing);
    var second: Agent = .{ .ops = session.threadSafeOps(), .request = .{ .name = "sea" } };
    const second_thread = try std.Thread.spawn(.{}, Agent.main, .{&second});
    try pumpUntil(session, 30, session, struct {
        fn one(s: *Session) bool {
            return s.merges.waiting.items.len == 1;
        }
    }.one);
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
    try pumpUntil(session, 30, session, struct {
        fn answered(s: *Session) bool {
            return s.merges.person != null;
        }
    }.answered);
    var plan = try session.merges.takePerson().?;
    defer plan.deinit();
    try expect(plan.planned);
    try expectEqual(@as(usize, 2), plan.changes.len);
    try expect(fixture.named("Cloud") == null);

    try session.merges.startForPerson(session, .{ .name = "sky", .files = &.{"docs/sky.txt"} });
    try pumpUntil(session, 30, session, writing);
    try expectEqualStrings("sky", session.merges.merging().?);
    try pumpUntil(session, 30, session, struct {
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
    while (watcher.scanCount() < until) {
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
    const started = std.Io.Clock.awake.now(io);
    while (fixture.named("Cloud") == null) {
        _ = session.pump();
        if (nanosSince(started) > 60 * std.time.ns_per_s) return error.TestTimedOut;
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
