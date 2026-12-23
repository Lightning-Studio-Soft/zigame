//! A recording another version plays, in a host that pumps once a frame
//! (`replay_background.zig`): the frames go on while it is played, the answer
//! is that version's, and closing or stopping ends it. No engine is started:
//! the stand-in of `replay_engine_tests.zig` plays until it is let go.
const std = @import("std");
const api = @import("api.zig");
const ops_mod = @import("ops.zig");
const engine_tests = @import("replay_engine_tests.zig");
const Patience = @import("../harness/patience.zig").Patience;

const allocator = std.testing.allocator;
const io = std.testing.io;
const Session = ops_mod.Session;
const Bench = engine_tests.Bench;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

/// The MCP listener's thread: one blocking `replay`.
const Agent = struct {
    ops: api.Ops,
    path: []const u8 = "replays/bug.replay",
    result: api.Error!api.ReplayResult = error.NotSupported,
    answered: std.atomic.Value(bool) = .init(false),
    thread: std.Thread = undefined,

    fn start(self: *Agent) !void {
        self.thread = try std.Thread.spawn(.{}, run, .{self});
    }

    fn run(self: *Agent) void {
        self.result = self.ops.replay(std.heap.page_allocator, .{ .path = self.path });
        self.answered.store(true, .release);
    }

    /// Its answer, freed by `free`.
    fn wait(self: *Agent) api.Error!api.ReplayResult {
        self.thread.join();
        return self.result;
    }

    fn free(result: api.ReplayResult) void {
        Session.freeReplayResult(std.heap.page_allocator, result);
    }
};

/// One frame of the editor.
fn frame(session: *Session) void {
    _ = session.pump();
    std.Thread.yield() catch {};
}

/// Frames until `flag` is up.
fn framesUntil(session: *Session, flag: *const std.atomic.Value(bool), what: []const u8) void {
    var patience: Patience = .start(io, what);
    while (!flag.load(.acquire)) {
        _ = patience.due();
        frame(session);
    }
}

test "the agent's replay on another version leaves the frames and a running game alone, and the answer is that version's" {
    if (@import("builtin").single_threaded) return error.SkipZigTest;
    var bench = try Bench.init(true);
    defer bench.deinit();
    try bench.record("1.0.0", true);
    const session = bench.game.session;
    var go_on: std.atomic.Value(bool) = .init(false);
    bench.old.hold = &go_on;
    bench.old.says = engine_tests.old_answer;
    frame(session);
    try session.ops().setPlayState(.playing);
    _ = session.advance(0.5);
    const at = session.frame;

    var agent: Agent = .{ .ops = session.threadSafeOps() };
    try agent.start();
    framesUntil(session, &bench.old.playing, "1.0.0 to be started");
    // It plays, and so do the frames.
    var frames: usize = 0;
    while (frames < 200 and !agent.answered.load(.acquire)) : (frames += 1) frame(session);
    try expectEqual(@as(usize, 200), frames);
    try expectEqual(api.PlayState.playing, session.play_state);
    try expectEqual(at, session.frame);

    go_on.store(true, .release);
    framesUntil(session, &agent.answered, "the replay to be answered");
    const result = try agent.wait();
    defer Agent.free(result);
    try expectEqual(@as(u64, 3), result.frames);
    try expectEqual(@as(?u64, 1), result.diverged_frame);
    try expectEqualStrings("1.0.0", result.played_on);
    try expectEqualStrings("1.0.0", result.recorded_on);
    try expect(try bench.copiesGone());
}

test "closing ends the version that plays: the call fails, the program is stopped and its copy goes" {
    if (@import("builtin").single_threaded) return error.SkipZigTest;
    var bench = try Bench.init(true);
    defer bench.deinit();
    try bench.record("1.0.0", true);
    const session = bench.game.session;
    var go_on: std.atomic.Value(bool) = .init(false);
    bench.old.hold = &go_on;
    bench.old.says = engine_tests.old_answer;
    frame(session);
    var agent: Agent = .{ .ops = session.threadSafeOps() };
    try agent.start();
    framesUntil(session, &bench.old.playing, "1.0.0 to be started");
    session.mailbox.close();
    try std.testing.expectError(error.NotSupported, agent.wait());
    var patience: Patience = .start(io, "1.0.0 to be stopped and its copy to go");
    while (!bench.old.stopped.load(.acquire) or !try bench.copiesGone()) {
        _ = patience.due();
        std.Io.sleep(io, .fromMilliseconds(1), .awake) catch {};
    }
}

test "one that its version cannot play is played here with the reason, and the next call waits for its turn" {
    if (@import("builtin").single_threaded) return error.SkipZigTest;
    var bench = try Bench.init(true);
    defer bench.deinit();
    try bench.record("1.0.0", true);
    const session = bench.game.session;
    var go_on: std.atomic.Value(bool) = .init(false);
    bench.old.hold = &go_on;
    bench.old.fails = "the scene is gone (exited 1)";
    frame(session);
    var first: Agent = .{ .ops = session.threadSafeOps() };
    try first.start();
    framesUntil(session, &bench.old.playing, "1.0.0 to be started");
    var second: Agent = .{ .ops = session.threadSafeOps() };
    try second.start();
    var patience: Patience = .start(io, "the second call to be taken");
    while (session.replays.waiting.items.len == 0) {
        _ = patience.due();
        frame(session);
    }
    try expectEqual(@as(usize, 1), bench.old.calls.load(.acquire));
    go_on.store(true, .release);
    for ([_]*Agent{ &first, &second }) |agent| {
        framesUntil(session, &agent.answered, "a replay to be answered");
        const result = try agent.wait();
        defer Agent.free(result);
        try expect(result.reproduced());
        try expectEqualStrings("1.1.0", result.played_on);
        try expectEqualStrings("recorded on zigame 1.0.0 and played on 1.1.0, where every digest matched", result.note);
    }
    try expectEqual(@as(usize, 2), bench.old.calls.load(.acquire));
    try expect(try bench.copiesGone());
}

test "the person's Replay goes the same way, one at a time, and Stop ends it" {
    if (@import("builtin").single_threaded) return error.SkipZigTest;
    var bench = try Bench.init(true);
    defer bench.deinit();
    try bench.record("1.0.0", true);
    const session = bench.game.session;
    const jobs = &session.replays;
    const Started = @TypeOf(jobs.*).Started;
    const request: api.ReplayRequest = .{ .path = "replays/bug.replay" };
    var go_on: std.atomic.Value(bool) = .init(false);
    bench.old.hold = &go_on;
    bench.old.says = engine_tests.old_answer;
    // A host that pumps no frame has none to come back on.
    try expectEqual(Started.in_line, jobs.startForPerson(session, request));
    frame(session);
    try expectEqual(Started.started, jobs.startForPerson(session, request));
    try expect(jobs.playsForPerson(request.path) and !jobs.playsForPerson("replays/other.replay"));
    try expectEqual(Started.busy, jobs.startForPerson(session, request));
    framesUntil(session, &bench.old.playing, "1.0.0 to be started");
    try expect(jobs.takePerson() == null);
    jobs.stopForPerson();
    const stopped = personAnswer(session);
    defer stopped.deinit(session);
    try expectEqualStrings(request.path, stopped.path);
    try expect(stopped.result == null and bench.old.stopped.load(.acquire));
    try expect(!jobs.playsForPerson(request.path) and try bench.copiesGone());

    go_on.store(true, .release);
    try expectEqual(Started.started, jobs.startForPerson(session, request));
    const played = personAnswer(session);
    defer played.deinit(session);
    try expectEqualStrings("1.0.0", (try played.result.?).played_on);
}

/// Frames until the person's Replay is answered.
fn personAnswer(session: *Session) @import("replay_background.zig").PersonAnswer {
    var patience: Patience = .start(io, "the person's Replay to be answered");
    while (true) {
        _ = patience.due();
        frame(session);
        if (session.replays.takePerson()) |answer| return answer;
    }
}

test "this version's own recording, one that is not there and one it is asked to play itself are played in line" {
    if (@import("builtin").single_threaded) return error.SkipZigTest;
    var bench = try Bench.init(true);
    defer bench.deinit();
    const session = bench.game.session;
    const jobs = &session.replays;
    const Started = @TypeOf(jobs.*).Started;
    frame(session);
    try bench.record("1.1.0", true);
    try expectEqual(Started.in_line, jobs.startForPerson(session, .{ .path = "replays/bug.replay" }));
    try expectEqual(Started.in_line, jobs.startForPerson(session, .{ .path = "replays/none.replay" }));
    try expectEqual(Started.in_line, jobs.startForPerson(session, .{ .path = "../bug.replay" }));
    try bench.record("1.0.0", true);
    try expectEqual(Started.in_line, jobs.startForPerson(session, .{ .path = "replays/bug.replay", .this_engine = true }));
    session.engine_versions_host.released = false;
    try expectEqual(Started.in_line, jobs.startForPerson(session, .{ .path = "replays/bug.replay" }));
    try expectEqual(@as(usize, 0), bench.old.calls.load(.acquire));
}
