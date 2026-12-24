//! **A recording another version plays, off the frame** (docs/TESTING.md →
//! "Replays"). `replay_engine.zig` checks that version's program (some 200
//! MB), copies the project and waits for as long as the recording takes. The
//! agent's `replay` reaches the Session through the mailbox, whose owner in
//! the editor is the frame, and so does the person's Replay: there in line all
//! of it held the window. So both come here (`Mailbox.Deferrer`, ahead of
//! `merge_background.zig`):
//!
//! - **The start**, on the Session's thread: whether another version may play
//!   it, and what that needs of the Session, copied (`replay_engine.Place`).
//! - **The run**, on a thread of its own with its own `Io`.
//! - **The answer**, on the Session's thread (`step`, from `Session.pump`):
//!   that version's, or, when it could not play it, a run here with the
//!   reason, in line as every recording of this version's own is.
//!
//! One plays at a time; the agent's next call waits. Closing (`Mailbox.close`)
//! fails the calls and stops the run, and so does the person's Stop
//! (`Jobs.stopForPerson`): the program is ended and its copy of the project
//! deleted by the thread, which nobody waits for. Only a host that pumps once
//! a frame runs this (`Jobs.host_steps`).
const std = @import("std");
const builtin = @import("builtin");
const api = @import("api.zig");
const ops_mod = @import("ops.zig");
const mailbox_mod = @import("mailbox.zig");
const harness_ops = @import("harness_ops.zig");
const replay_engine = @import("replay_engine.zig");
const merge_background = @import("merge_background.zig");
const replay_file = @import("../harness/replay.zig");
const blocking_io = @import("../util/blocking_io.zig");
const log = @import("../util/log.zig").scoped(.ops);

const Allocator = std.mem.Allocator;
const Session = ops_mod.Session;
const Mailbox = mailbox_mod.Mailbox;
const Request = Mailbox.Request;

/// Never in a build with one thread, or one that starts no program.
const possible = !builtin.single_threaded and replay_engine.possible;
const WorkThread = if (possible) std.Thread else void;

/// One recording and the thread it is played from. Owns copies of everything
/// it reads, so it never touches the Session.
const Work = struct {
    arena_state: std.heap.ArenaAllocator,
    request: api.ReplayRequest,
    /// The recording, absolute; what is in it; and who made it.
    path: []const u8,
    text: []const u8,
    made_by: []const u8,
    place: replay_engine.Place,
    mailbox: *Mailbox,
    /// What came of it. Null only when there was no memory for more.
    played: ?replay_engine.Played = null,
    stop: std.atomic.Value(bool) = .init(false),
    state: std.atomic.Value(State) = .init(.running),
    thread: ?WorkThread = null,

    const State = enum(u8) { running, done, abandoned };

    /// Null when no other version may play it, or there is no such recording:
    /// the run in line says which.
    fn create(session: *Session, request: api.ReplayRequest) Allocator.Error!?*Work {
        const self = try std.heap.page_allocator.create(Work);
        self.* = .{
            .arena_state = .init(std.heap.page_allocator),
            .request = request,
            .path = "",
            .text = "",
            .made_by = "",
            .place = undefined,
            .mailbox = &session.mailbox,
        };
        errdefer self.destroy();
        const arena = self.arena_state.allocator();
        self.request.path = try arena.dupe(u8, request.path);
        self.place = try .of(session, arena);
        if (try self.read(session, arena)) return self;
        self.destroy();
        return null;
    }

    fn read(self: *Work, session: *Session, arena: Allocator) Allocator.Error!bool {
        if (self.request.path.len == 0) return false;
        self.path = session.project.resolve(arena, self.request.path) catch return false;
        self.text = std.Io.Dir.cwd().readFileAlloc(session.io, self.path, arena, .limited(replay_file.max_bytes)) catch return false;
        self.made_by = try replay_file.madeBy(arena, self.text);
        return replay_engine.playedHere(&self.place, self.made_by, self.request.this_engine) == null;
    }

    fn destroy(self: *Work) void {
        self.arena_state.deinit();
        std.heap.page_allocator.destroy(self);
    }

    fn threadMain(self: *Work) void {
        var threaded: std.Io.Threaded = .init(std.heap.page_allocator, .{});
        defer threaded.deinit();
        blocking_io.inheritProcessEnviron(&threaded);
        self.place.onThread(threaded.io(), &self.stop);
        self.played = self.run() catch null;
        if (self.state.cmpxchgStrong(.running, .done, .acq_rel, .acquire) == null) return self.mailbox.wake();
        // Nobody reads what it made.
        if (self.played) |played| replay_engine.forget(threaded.io(), played);
        self.destroy();
    }

    fn run(self: *Work) Allocator.Error!replay_engine.Played {
        const arena = self.arena_state.allocator();
        const choice = try replay_engine.choose(&self.place, arena, self.made_by, self.request.this_engine);
        const engine = choice.engine orelse return .{ .not = choice.away };
        return replay_engine.playThere(&self.place, arena, engine, self.path, self.request);
    }

    fn join(self: *Work) void {
        if (comptime possible) {
            if (self.thread) |thread| thread.join();
            self.thread = null;
        }
    }

    /// Stop it, and leave it to its thread to end the program, delete the copy
    /// and free itself (true); false when it is done and the owner does.
    fn letGo(self: *Work) bool {
        if (comptime !possible) return false;
        self.stop.store(true, .release);
        const thread = self.thread orelse return false;
        if (self.state.cmpxchgStrong(.running, .abandoned, .acq_rel, .acquire) != null) return false;
        thread.detach();
        return true;
    }
};

/// Who waits for the answer: the agent's call, or the person's Replay.
const Caller = union(enum) {
    agent: *Request,
    person,
};

/// The person's Replay, answered.
pub const PersonAnswer = struct {
    path: []const u8,
    /// Null when the person stopped it.
    result: ?(api.Error!api.ReplayResult),

    pub fn deinit(self: PersonAnswer, session: *Session) void {
        session.allocator.free(self.path);
        if (self.result) |answered| if (answered) |result| Session.freeReplayResult(session.allocator, result) else |_| {};
    }
};

/// `Session.replays`.
pub const Jobs = struct {
    /// A host pumps once a frame (`Session.pump`).
    host_steps: bool = false,
    running: ?struct { caller: Caller, work: *Work } = null,
    waiting: std.ArrayList(*Request) = .empty,
    person: ?PersonAnswer = null,

    pub const Started = enum {
        /// Under way: `takePerson` has the answer on a later frame.
        started,
        /// Another recording is being played on another version.
        busy,
        /// This version plays it, in line: the caller does.
        in_line,
    };

    /// **The person's Replay**, as the agent's call goes.
    pub fn startForPerson(self: *Jobs, session: *Session, request: api.ReplayRequest) Started {
        const work = self.workFor(session, request) orelse return .in_line;
        if (self.running != null) {
            work.destroy();
            return .busy;
        }
        self.dropPerson(session);
        return if (self.begin(.person, work)) .started else .in_line;
    }

    /// How many frames `request`'s recording has, when `startForPerson` would
    /// give it to another version; null when it plays in line.
    pub fn framesElsewhere(self: *const Jobs, session: *Session, request: api.ReplayRequest) ?u64 {
        const work = self.workFor(session, request) orelse return null;
        defer work.destroy();
        return replay_file.scanLastFrame(work.text) + 1;
    }

    /// The person's answer, once (the caller frees it).
    pub fn takePerson(self: *Jobs) ?PersonAnswer {
        defer self.person = null;
        return self.person;
    }

    /// Whether another version plays `path` for the person now.
    pub fn playsForPerson(self: *const Jobs, path: []const u8) bool {
        const job = self.running orelse return false;
        return job.caller == .person and std.mem.eql(u8, job.work.request.path, path);
    }

    /// End what `playsForPerson` answers for; its answer says so.
    pub fn stopForPerson(self: *Jobs) void {
        const job = self.running orelse return;
        if (job.caller == .person) job.work.stop.store(true, .release);
    }

    fn dropPerson(self: *Jobs, session: *Session) void {
        if (self.takePerson()) |answered| answered.deinit(session);
    }

    /// The work for `request`, when it is one for another version and this
    /// host can wait for it.
    fn workFor(self: *const Jobs, session: *Session, request: api.ReplayRequest) ?*Work {
        if (comptime !possible) return null;
        if (!self.host_steps) return null;
        return Work.create(session, request) catch null;
    }

    fn take(self: *Jobs, session: *Session, request: *Request) bool {
        if (request.call != .replay) return false;
        const work = self.workFor(session, request.call.replay.request) orelse return false;
        if (self.running == null) return self.begin(.{ .agent = request }, work);
        // Read again when it is its turn.
        work.destroy();
        self.waiting.append(session.allocator, request) catch return false;
        return true;
    }

    /// False when it has to run in line; `work` is then gone.
    fn begin(self: *Jobs, caller: Caller, work: *Work) bool {
        if (comptime !possible) return false;
        work.thread = std.Thread.spawn(.{}, Work.threadMain, .{work}) catch {
            work.destroy();
            return false;
        };
        log.info("replay: {s} was recorded on zigame {s}, which is to play it, off the frame", .{ work.request.path, work.made_by });
        self.running = .{ .caller = caller, .work = work };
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
                    request.call.replay.result = answer(session, job.work, request.call.replay.allocator);
                    session.mailbox.answer(request);
                },
                .person => {
                    const path = session.allocator.dupe(u8, job.work.request.path) catch "";
                    if (job.work.stop.load(.acquire)) {
                        if (job.work.played) |played| replay_engine.forget(session.io, played);
                        self.person = .{ .path = path, .result = null };
                    } else self.person = .{ .path = path, .result = answer(session, job.work, session.allocator) };
                },
            }
        }
        while (self.running == null and self.waiting.items.len > 0) {
            const request = self.waiting.orderedRemove(0);
            if (self.take(session, request)) return;
            const call = &request.call.replay;
            call.result = session.ops().replay(call.allocator, call.request);
            session.mailbox.answer(request);
        }
    }

    /// Owner thread (`Mailbox.close`, `deinit`): fail every call still
    /// waiting, and stop what plays.
    fn abandon(self: *Jobs, session: *Session) void {
        if (self.running) |job| {
            self.running = null;
            switch (job.caller) {
                .agent => |request| session.mailbox.fail(request),
                .person => {},
            }
            if (!job.work.letGo()) {
                job.work.join();
                if (job.work.played) |played| replay_engine.forget(session.io, played);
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

/// The other version's answer, or a run here that says why it is not that.
fn answer(session: *Session, work: *Work, allocator: Allocator) api.Error!api.ReplayResult {
    return switch (work.played orelse return error.OutOfMemory) {
        .there => |there| replay_engine.answer(session, allocator, work.request.path, there),
        .not => |why| harness_ops.replayHere(session, allocator, work.request, work.text, .{ .made_by = work.made_by, .away = why }),
    };
}

// ─── the Session's hooks ─────────────────────────────────────────────────

/// From `Session.pump` (`frame` true: a host that pumps once a frame, from
/// then on another version plays off it) and `Session.pumpBlocking` (false).
pub fn step(session: *Session, frame: bool) void {
    const jobs = &session.replays;
    if (frame) jobs.host_steps = true;
    jobs.fold(session);
}

/// `blender_background.zig` hands on to it; the next is `merge_background.zig`'s.
pub fn deferrer(session: *Session) Mailbox.Deferrer {
    return .{ .ctx = session, .take = takeCall, .close = closeCalls };
}

fn takeCall(ctx: *anyopaque, request: *Request) bool {
    const session: *Session = @ptrCast(@alignCast(ctx));
    if (session.replays.take(session, request)) return true;
    const next = merge_background.deferrer(session);
    return next.take(next.ctx, request);
}

fn closeCalls(ctx: *anyopaque) void {
    const session: *Session = @ptrCast(@alignCast(ctx));
    session.replays.abandon(session);
    const next = merge_background.deferrer(session);
    next.close(next.ctx);
}

test {
    _ = @import("replay_background_tests.zig");
}
