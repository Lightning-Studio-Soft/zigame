//! **`run_tests` off the frame** (docs/TESTING.md → "Files side by side"). The
//! agent's `run_tests` reaches the Session through the mailbox, whose owner in
//! the editor is the frame: run there in line it held the window, and the
//! game in it, for as long as the whole suite took (22 s for a game with
//! thirteen cases). So the Session's mailbox hands it here (`Mailbox.Deferrer`,
//! between `merge_background.zig` and `lane_background.zig`), and every test
//! file runs in a `zigame test` process of its own (`test_children.zig`)
//! while the editor draws:
//!
//! - **The start**, on the Session's thread: what the processes are told (the
//!   project, the filter, the scene open now), copied.
//! - **The processes**, waited for on a thread of their own. They read the
//!   project from disk, which is what the tests in the Session's own run load
//!   too, and the person's world is not touched.
//! - **The answer**, on the Session's thread (`step`, from `Session.pump`).
//!
//! A suite that shares something its files cannot share, or a process that
//! gave no report, is run in line as before. One suite runs at a time; a
//! second call waits. The person's `/test` goes the same way
//! (`startForPerson`). Only a host that pumps once a frame runs this
//! (`Jobs.host_steps`), and only one that can start helpers
//! (`run_tests_ops.State.allowHelpers`).
const std = @import("std");
const builtin = @import("builtin");
const api = @import("api.zig");
const ops_mod = @import("ops.zig");
const mailbox_mod = @import("mailbox.zig");
const run_tests_ops = @import("run_tests_ops.zig");
const test_children = @import("test_children.zig");
const test_runner = @import("../harness/test_runner.zig");
const lane_background = @import("lane_background.zig");
const log = @import("../util/log.zig").scoped(.ops);

const Allocator = std.mem.Allocator;
const Session = ops_mod.Session;
const Mailbox = mailbox_mod.Mailbox;
const Request = Mailbox.Request;

const WorkThread = if (builtin.single_threaded) void else std.Thread;

/// One suite's processes and the thread that waits for them. Owns copies of
/// everything it reads, so it never touches the Session.
const Work = struct {
    arena_state: std.heap.ArenaAllocator,
    /// What was asked, for the run in line when the processes cannot answer.
    request: api.TestRunRequest,
    command: test_children.Command,
    launch: test_children.Launch,
    /// Absolute folder of the test files.
    dir: []const u8,
    helpers: usize,
    /// The Session's, whose `Io` any thread may lock with.
    io: std.Io,
    mailbox: *Mailbox,
    started: std.Io.Timestamp,
    /// One report a file, in the files' order; null when they could not all
    /// be had and the suite runs in line.
    reports: ?[]const []const u8 = null,
    state: std.atomic.Value(State) = .init(.running),
    thread: ?WorkThread = null,

    const State = enum(u8) { running, done, abandoned };

    fn create(session: *Session, request: api.TestRunRequest) !*Work {
        const self = try std.heap.page_allocator.create(Work);
        errdefer std.heap.page_allocator.destroy(self);
        self.* = .{
            .arena_state = .init(std.heap.page_allocator),
            .request = undefined,
            .command = undefined,
            .launch = session.play_tests.launch,
            .dir = "",
            .helpers = session.play_tests.helpers orelse @max(test_children.helpersFor(std.Thread.getCpuCount() catch 1), 1),
            .io = session.io,
            .mailbox = &session.mailbox,
            .started = std.Io.Timestamp.now(session.io, .awake),
        };
        errdefer self.arena_state.deinit();
        const arena = self.arena_state.allocator();
        const relative = if (request.dir.len == 0) "tests" else request.dir;
        const absolute = try session.resolveInside(relative);
        defer session.allocator.free(absolute);
        self.dir = try arena.dupe(u8, absolute);
        // A request for one file: the process is told its folder and its name.
        const folder = if (std.mem.endsWith(u8, relative, ".lua")) std.fs.path.dirname(relative) orelse "." else relative;
        self.request = request;
        self.request.dir = try arena.dupe(u8, request.dir);
        self.request.filter = try arena.dupe(u8, request.filter);
        self.command = .{
            .exe_path = try arena.dupe(u8, session.play_tests.exePath().?),
            .root = try arena.dupe(u8, session.project.root),
            .dir = try arena.dupe(u8, folder),
            .filter = self.request.filter,
            .scene = if (session.scene_path) |open| try arena.dupe(u8, open) else null,
            .no_pictures = !run_tests_ops.hasPictures(session),
            .make_golden = request.make_golden,
            .environ = session.play_tests.environ,
        };
        return self;
    }

    fn destroy(self: *Work) void {
        self.arena_state.deinit();
        std.heap.page_allocator.destroy(self);
    }

    fn threadMain(self: *Work) void {
        self.reports = self.run() catch null;
        if (self.state.cmpxchgStrong(.running, .done, .acq_rel, .acquire) != null) return self.destroy();
        self.mailbox.wake();
    }

    /// Every file in a process; null when the suite has to run in line.
    fn run(self: *Work) !?[]const []const u8 {
        const arena = self.arena_state.allocator();
        var files: std.ArrayList([]u8) = .empty;
        // No folder, or an empty one, is the in-line run's to answer.
        try test_runner.listFiles(arena, self.io, self.dir, &files);
        if (files.items.len == 0) return null;
        if (!test_runner.filesStandAlone(arena, self.io, files.items)) return null;
        if (test_children.projectSaves(arena, self.io, self.command.root)) return null;
        const names = try arena.alloc([]const u8, files.items.len);
        for (files.items, names) |path, *name| name.* = std.fs.path.basename(path);
        var children: test_children.Children = .{
            .io = self.io,
            .command = self.command,
            .launch = self.launch,
            .helpers = self.helpers,
            .patience_ms = 0,
        };
        defer children.deinit();
        if (!children.start(names, names.len)) return null;
        const reports = try arena.alloc([]const u8, names.len);
        for (reports, 0..) |*report, index| report.* = try arena.dupe(u8, children.waitFor(index) orelse return null);
        return reports;
    }

    fn join(self: *Work) void {
        if (comptime !builtin.single_threaded) {
            if (self.thread) |thread| thread.join();
            self.thread = null;
        }
    }

    /// The session closes: the thread frees the work when its processes are
    /// done (true), or it already finished and the owner does (false).
    fn letGo(self: *Work) bool {
        if (comptime builtin.single_threaded) return false;
        const thread = self.thread orelse return false;
        if (self.state.cmpxchgStrong(.running, .abandoned, .acq_rel, .acquire) != null) return false;
        thread.detach();
        return true;
    }
};

/// Who waits for the suite: the agent's call, or the person's `/test`.
const Caller = union(enum) {
    agent: *Request,
    person,
};

/// The person's suite, answered: what was asked for and what came of it.
pub const PersonAnswer = struct {
    filter: []const u8,
    result: api.Error!api.TestRunResult,

    pub fn deinit(self: PersonAnswer, session: *Session) void {
        session.allocator.free(self.filter);
        if (self.result) |result| Session.freeTestRunResult(session.allocator, result) else |_| {}
    }
};

/// `run_tests_ops.State.jobs`.
pub const Jobs = struct {
    /// A host pumps once a frame (`Session.pump`).
    host_steps: bool = false,
    running: ?struct { caller: Caller, work: *Work } = null,
    waiting: std.ArrayList(*Request) = .empty,
    person: ?PersonAnswer = null,

    pub const Started = enum {
        /// Under way: `takePerson` has the answer on a later frame.
        started,
        /// Another suite is running.
        busy,
        /// This suite, or this host, runs it in line: the caller does.
        in_line,
    };

    /// **The person's `/test`**, as the agent's run goes.
    pub fn startForPerson(self: *Jobs, session: *Session, request: api.TestRunRequest) Started {
        if (!self.host_steps or !run_tests_ops.canRunElsewhere(session)) return .in_line;
        if (self.running != null) return .busy;
        self.dropPerson(session);
        return if (self.begin(session, .person, request)) .started else .in_line;
    }

    /// The person's answer, once (the caller frees it).
    pub fn takePerson(self: *Jobs) ?PersonAnswer {
        defer self.person = null;
        return self.person;
    }

    fn dropPerson(self: *Jobs, session: *Session) void {
        if (self.takePerson()) |answer| answer.deinit(session);
    }

    fn take(self: *Jobs, session: *Session, request: *Request) bool {
        if (comptime builtin.single_threaded) return false;
        if (!self.host_steps or request.call != .run_tests) return false;
        if (!run_tests_ops.canRunElsewhere(session) or request.call.run_tests.request.update_golden) return false;
        if (self.running != null) {
            self.waiting.append(session.allocator, request) catch return false;
            return true;
        }
        return self.begin(session, .{ .agent = request }, request.call.run_tests.request);
    }

    /// False when it has to run in line.
    fn begin(self: *Jobs, session: *Session, caller: Caller, request: api.TestRunRequest) bool {
        if (comptime builtin.single_threaded) return false;
        const work = Work.create(session, request) catch return false;
        work.thread = std.Thread.spawn(.{}, Work.threadMain, .{work}) catch {
            work.destroy();
            return false;
        };
        self.running = .{ .caller = caller, .work = work };
        log.info("run_tests: the test files run in processes of their own, off the frame", .{});
        return true;
    }

    fn fold(self: *Jobs, session: *Session) void {
        if (self.running) |job| {
            if (job.work.state.load(.acquire) != .done) return;
            self.running = null;
            job.work.join();
            defer job.work.destroy();
            switch (job.caller) {
                .agent => |request| {
                    request.call.run_tests.result = outcome(session, job.work, request.call.run_tests.allocator);
                    session.mailbox.answer(request);
                },
                .person => self.person = .{
                    .filter = session.allocator.dupe(u8, job.work.request.filter) catch "",
                    .result = outcome(session, job.work, session.allocator),
                },
            }
        }
        while (self.running == null and self.waiting.items.len > 0) {
            const request = self.waiting.orderedRemove(0);
            if (self.begin(session, .{ .agent = request }, request.call.run_tests.request)) return;
            const call = &request.call.run_tests;
            call.result = session.ops().runTests(call.allocator, call.request);
            session.mailbox.answer(request);
        }
    }

    /// Owner thread (`Mailbox.close`, `deinit`): fail every call still waiting.
    fn abandon(self: *Jobs, session: *Session) void {
        if (self.running) |job| {
            self.running = null;
            switch (job.caller) {
                .agent => |request| session.mailbox.fail(request),
                .person => {},
            }
            if (!job.work.letGo()) {
                job.work.join();
                job.work.destroy();
            }
        }
        for (self.waiting.items) |request| session.mailbox.fail(request);
        self.waiting.clearRetainingCapacity();
    }

    pub fn deinit(self: *Jobs, session: *Session) void {
        self.abandon(session);
        self.dropPerson(session);
        self.waiting.deinit(session.allocator);
        self.* = .{};
    }
};

/// The suite's answer: its processes' reports, or a run in line without them.
fn outcome(session: *Session, work: *Work, allocator: Allocator) api.Error!api.TestRunResult {
    const reports = work.reports orelse return session.ops().runTests(allocator, work.request);
    return gather(allocator, reports, work.started.durationTo(std.Io.Timestamp.now(session.io, .awake)));
}

/// The files' reports as one result, in their order.
fn gather(allocator: Allocator, reports: []const []const u8, took: std.Io.Duration) api.Error!api.TestRunResult {
    var result: test_runner.RunResult = .{};
    var cases: std.ArrayList(test_runner.CaseResult) = .empty;
    errdefer {
        for (cases.items) |case| test_runner.freeCase(allocator, case);
        cases.deinit(allocator);
    }
    for (reports) |text| {
        var file = (try test_children.parseReport(allocator, text)) orelse {
            log.err("run_tests: a test process answered something that is no report", .{});
            return error.NotSupported;
        };
        errdefer file.deinit(allocator);
        try cases.appendSlice(allocator, file.cases);
        if (file.cases.len != 0) allocator.free(file.cases);
        result.passed += file.passed;
        result.failed += file.failed;
        result.skipped += file.skipped;
        file.cases = &.{};
    }
    result.duration_ms = @as(f64, @floatFromInt(took.toNanoseconds())) / std.time.ns_per_ms;
    result.cases = try cases.toOwnedSlice(allocator);
    errdefer test_runner.freeResult(allocator, result);
    return run_tests_ops.toApi(allocator, result);
}

// ─── the Session's hooks ─────────────────────────────────────────────────

/// From `Session.pump` (`frame` true: a host that pumps once a frame, from
/// then on `run_tests` runs off it) and `Session.pumpBlocking` (false).
pub fn step(session: *Session, frame: bool) void {
    const jobs = &session.play_tests.jobs;
    if (frame) jobs.host_steps = true;
    jobs.fold(session);
}

/// After `merge_background.zig`'s, before the lanes'.
pub fn deferrer(session: *Session) Mailbox.Deferrer {
    return .{ .ctx = session, .take = takeCall, .close = closeCalls };
}

fn takeCall(ctx: *anyopaque, request: *Request) bool {
    const session: *Session = @ptrCast(@alignCast(ctx));
    if (session.play_tests.jobs.take(session, request)) return true;
    const next = lane_background.deferrer(session);
    return next.take(next.ctx, request);
}

fn closeCalls(ctx: *anyopaque) void {
    const session: *Session = @ptrCast(@alignCast(ctx));
    session.play_tests.jobs.abandon(session);
    const next = lane_background.deferrer(session);
    next.close(next.ctx);
}

test {
    _ = @import("tests_background_tests.zig");
}
