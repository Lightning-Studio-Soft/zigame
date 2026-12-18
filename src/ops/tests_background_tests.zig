//! The agent's `run_tests` in a host that pumps once a frame
//! (`tests_background.zig`): the frames go on, the person's world and a
//! running game are left alone, and the answer is the suite's. No process is
//! started: the launcher is a stand-in.
const std = @import("std");
const api = @import("api.zig");
const ops_mod = @import("ops.zig");
const test_children = @import("test_children.zig");
const Patience = @import("../harness/patience.zig").Patience;
const Project = @import("../project/project.zig").Project;

const testing = std.testing;
const expect = testing.expect;
const expectEqual = testing.expectEqual;
const allocator = testing.allocator;
const io = testing.io;
const Session = ops_mod.Session;

const Fixture = struct {
    tmp: testing.TmpDir,
    root: []u8,
    session: *Session,

    fn init() !Fixture {
        var tmp = testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(io, &buffer);
        const root = try std.fs.path.join(allocator, &.{ buffer[0..length], "game" });
        errdefer allocator.free(root);
        var project = try Project.createWithOptions(allocator, root, "empty", "proj", .{ .git = false });
        project.deinit();
        const session = try Session.open(allocator, io, root);
        errdefer session.deinit();
        try session.loadDefaultScene();
        session.play_tests.exe_buffer[0..4].* = "/exe".*;
        session.play_tests.exe_len = 4;
        session.play_tests.helpers = 2;
        session.play_tests.launch = fakeLaunch;
        return .{ .tmp = tmp, .root = root, .session = session };
    }

    fn deinit(self: *Fixture) void {
        self.session.deinit();
        allocator.free(self.root);
        self.tmp.cleanup();
    }

    /// The project's only tests: two files, a case in each.
    fn writeTests(self: *Fixture, second: []const u8) !void {
        const path = try std.fs.path.join(allocator, &.{ self.root, "suite" });
        defer allocator.free(path);
        try std.Io.Dir.cwd().createDirPath(io, path);
        var dir = try std.Io.Dir.cwd().openDir(io, path, .{});
        defer dir.close(io);
        try dir.writeFile(io, .{ .sub_path = "one.lua", .data = "test(\"in line one\", function(t) t.step(1) end)" });
        try dir.writeFile(io, .{ .sub_path = "two.lua", .data = second });
    }
};

/// Open while the stand-in processes may finish.
var gate: std.atomic.Value(bool) = .init(false);
var launched: std.atomic.Value(u32) = .init(0);

fn fakeLaunch(gpa: std.mem.Allocator, _: std.Io, command: test_children.Command, file: []const u8) anyerror![]u8 {
    _ = launched.fetchAdd(1, .acq_rel);
    while (!gate.load(.acquire)) std.Thread.yield() catch {};
    if (!std.mem.eql(u8, command.dir, "suite") or !command.no_pictures or command.scene == null) return error.WrongCommand;
    if (std.mem.eql(u8, command.filter, "dies")) return error.Crashed;
    return std.fmt.allocPrint(gpa, "{{\"passed\":1,\"failed\":0,\"skipped\":0,\"cases\":[{{\"name\":\"elsewhere\",\"file\":\"{s}\",\"outcome\":\"passed\",\"duration_ms\":1,\"message\":\"\",\"frame\":0,\"events\":[]}}]}}", .{file});
}

/// The MCP listener's thread: one blocking `run_tests`.
const Agent = struct {
    ops: api.Ops,
    request: api.TestRunRequest,
    result: api.Error!api.TestRunResult = error.NotSupported,
    answered: std.atomic.Value(bool) = .init(false),

    fn run(self: *Agent) void {
        self.result = self.ops.runTests(std.heap.page_allocator, self.request);
        self.answered.store(true, .release);
    }
};

/// Pump as the editor does, until the call is answered; opens the gate after
/// `frames` of them. Answers how many frames ran before it was. No deadline:
/// the answer is the event.
fn frameLoop(session: *Session, agent: *Agent, frames: u32) u32 {
    var ran: u32 = 0;
    var patience: Patience = .start(io, "the agent's run_tests to be answered");
    while (!agent.answered.load(.acquire)) {
        _ = patience.due();
        _ = session.pump();
        ran += 1;
        if (ran >= frames) gate.store(true, .release);
        std.Thread.yield() catch {};
    }
    return ran;
}

test "the agent's run_tests leaves the frames, the world and a running game alone" {
    if (@import("builtin").single_threaded) return error.SkipZigTest;
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const session = fixture.session;
    try fixture.writeTests("test(\"in line two\", function(t) t.step(1) end)");
    gate.store(false, .release);
    launched.store(0, .release);
    _ = session.pump();
    try session.ops().setPlayState(.playing);
    _ = session.advance(0.5);
    const at = session.frame;

    var agent: Agent = .{ .ops = session.threadSafeOps(), .request = .{ .dir = "suite" } };
    const thread = try std.Thread.spawn(.{}, Agent.run, .{&agent});
    const frames = frameLoop(session, &agent, 200);
    thread.join();
    const result = try agent.result;
    defer Session.freeTestRunResult(std.heap.page_allocator, result);

    // The game played on where it was: an in-line run stops it.
    try expectEqual(api.PlayState.playing, session.play_state);
    try expectEqual(at, session.frame);
    try expect(frames >= 200);
    try expectEqual(@as(u32, 2), launched.load(.acquire));
    try expectEqual(@as(u32, 2), result.passed);
    try testing.expectEqualStrings("one.lua", result.cases[0].file);
    try testing.expectEqualStrings("two.lua", result.cases[1].file);
}

test "a suite that cannot be shared out, and a process that dies, run in line" {
    if (@import("builtin").single_threaded) return error.SkipZigTest;
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const session = fixture.session;
    gate.store(true, .release);
    launched.store(0, .release);
    _ = session.pump();
    // A frame budget wants the machine to itself.
    try fixture.writeTests("test(\"in line two\", function(t) t.step(1) t.expect_frame_ms(60000) end)");
    {
        var agent: Agent = .{ .ops = session.threadSafeOps(), .request = .{ .dir = "suite" } };
        const thread = try std.Thread.spawn(.{}, Agent.run, .{&agent});
        _ = frameLoop(session, &agent, 1);
        thread.join();
        const result = try agent.result;
        defer Session.freeTestRunResult(std.heap.page_allocator, result);
        try expectEqual(@as(u32, 0), launched.load(.acquire));
        try expectEqual(@as(u32, 2), result.passed);
        try testing.expectEqualStrings("in line one", result.cases[0].name);
    }
    // The processes die (the stand-in for a filter called so): the cases are
    // filtered out, and say so, in this session.
    try fixture.writeTests("test(\"in line two\", function(t) t.step(1) end)");
    var agent: Agent = .{ .ops = session.threadSafeOps(), .request = .{ .dir = "suite", .filter = "dies" } };
    const thread = try std.Thread.spawn(.{}, Agent.run, .{&agent});
    _ = frameLoop(session, &agent, 1);
    thread.join();
    const result = try agent.result;
    defer Session.freeTestRunResult(std.heap.page_allocator, result);
    try expect(launched.load(.acquire) > 0);
    try expectEqual(@as(u32, 2), result.skipped);
    try expectEqual(@as(u32, 0), result.passed);
}

test "a closing session fails the waiting call and lets its processes finish" {
    if (@import("builtin").single_threaded) return error.SkipZigTest;
    var fixture = try Fixture.init();
    var open = true;
    defer if (open) fixture.deinit();
    const session = fixture.session;
    try fixture.writeTests("test(\"in line two\", function(t) t.step(1) end)");
    gate.store(false, .release);
    // The stand-ins are let go on every path; on the passing one, only after
    // the session has closed.
    defer gate.store(true, .release);
    launched.store(0, .release);
    _ = session.pump();
    var agent: Agent = .{ .ops = session.threadSafeOps(), .request = .{ .dir = "suite" } };
    const thread = try std.Thread.spawn(.{}, Agent.run, .{&agent});
    var launching: Patience = .start(io, "a stand-in process to be launched");
    while (launched.load(.acquire) == 0) {
        _ = launching.due();
        _ = session.pump();
        std.Thread.yield() catch {};
    }
    session.mailbox.close();
    thread.join();
    try testing.expectError(error.NotSupported, agent.result);
    open = false;
    fixture.deinit();
}

test "the person's suite runs off the frame as the agent's does, one at a time" {
    if (@import("builtin").single_threaded) return error.SkipZigTest;
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const session = fixture.session;
    const jobs = &session.play_tests.jobs;
    const Started = @TypeOf(jobs.*).Started;
    try fixture.writeTests("test(\"in line two\", function(t) t.step(1) end)");
    gate.store(false, .release);
    launched.store(0, .release);
    // Before a host has pumped a frame there is nothing to come back on.
    try expectEqual(Started.in_line, jobs.startForPerson(session, .{ .dir = "suite" }));
    _ = session.pump();
    try expectEqual(Started.started, jobs.startForPerson(session, .{ .dir = "suite", .filter = "elsewhere" }));
    try expectEqual(Started.busy, jobs.startForPerson(session, .{ .dir = "suite" }));
    _ = session.pump();
    try expect(jobs.takePerson() == null);
    gate.store(true, .release);
    var patience: Patience = .start(io, "the person's suite to be answered");
    const answer = while (true) {
        _ = patience.due();
        _ = session.pump();
        if (jobs.takePerson()) |answer| break answer;
        std.Thread.yield() catch {};
    };
    defer answer.deinit(session);
    try testing.expectEqualStrings("elsewhere", answer.filter);
    try expectEqual(@as(u32, 2), (try answer.result).passed);
    try expect(jobs.takePerson() == null);
}
