//! **`lane_new` off the frame**. A lane is
//! a `git worktree add` of the whole project, which takes as long as git
//! takes to write every file; in the editor the agent's `lane_new` reaches
//! the Session through the mailbox, whose owner is the frame, so run there in
//! line it held the editor for as long. So the Session's mailbox hands it
//! here (`Mailbox.Deferrer`, ahead of `history_background.zig`'s), in the
//! three halves `lane_ops.opLaneNew` runs in line:
//!
//! - **The plan**, at once on the Session's thread (`lane_ops.planNew`):
//!   what the git work reads, copied.
//! - **The git work** (`lane_ops.runNew`), on a thread of its own with its
//!   own `Io` and arena: the lane found or made, its trust, its unsaved
//!   files. It touches no Session.
//! - **The answer**, on the Session's thread once that is done (`step`, from
//!   `Session.pump`): once there is a copy, the `.gitignore` line (a commit
//!   the watcher is told about); the lane's worker started and its row, the
//!   same `finishNew` the in-line op calls. The agent's call waited all along
//!   and gets the answer it always got: the copy exists when it is answered.
//!
//! One lane is made at a time; a second `lane_new` waits its turn, so two
//! never pick the same free name. Only a host that pumps once a frame
//! (`Session.pump`: the editor) sets `host_steps`; `zigame mcp`, the CLI and
//! a test calling `session.ops()` run the call in line, start to end. A
//! single-threaded build (the browser game) never analyses the spawn
//! (src/CLAUDE.md). Closing fails a call still waiting and lets git finish.
const std = @import("std");
const builtin = @import("builtin");
const api = @import("api.zig");
const ops_mod = @import("ops.zig");
const mailbox_mod = @import("mailbox.zig");
const lane_ops = @import("lane_ops.zig");
const history_background = @import("history_background.zig");
const blocking_io = @import("../util/blocking_io.zig");
const log = @import("../util/log.zig").scoped(.lanes);

const Allocator = std.mem.Allocator;
const Session = ops_mod.Session;
const Mailbox = mailbox_mod.Mailbox;
const Request = Mailbox.Request;

const WorkThread = if (builtin.single_threaded) void else std.Thread;

/// **One lane's git work**, on a thread of its own: the plan was copied into
/// its arena, what it made is `made`, and it never touches the Session.
pub const Work = struct {
    arena_state: std.heap.ArenaAllocator,
    plan: lane_ops.NewPlan,
    made: lane_ops.Made = .{},
    /// Memory ran out: no lane is said to be made.
    out_of_memory: bool = false,
    /// Woken when the work is done, so a host blocked in `pumpBlocking`
    /// folds it at once.
    mailbox: *Mailbox,
    state: std.atomic.Value(State) = .init(.running),
    thread: ?WorkThread = null,

    pub const State = enum(u8) {
        running,
        done,
        /// The session let go of it while git ran (closing): the thread
        /// frees it when git is done, and nobody reads it.
        abandoned,
    };

    pub fn create(plan: lane_ops.NewPlan, mailbox: *Mailbox) Allocator.Error!*Work {
        const self = try std.heap.page_allocator.create(Work);
        self.* = .{ .arena_state = .init(std.heap.page_allocator), .plan = undefined, .mailbox = mailbox };
        errdefer self.destroy();
        self.plan = try plan.copy(self.arena_state.allocator());
        return self;
    }

    pub fn destroy(self: *Work) void {
        self.arena_state.deinit();
        std.heap.page_allocator.destroy(self);
    }

    fn run(self: *Work, io: std.Io) void {
        self.made = lane_ops.runNew(self.arena_state.allocator(), io, self.plan) catch blk: {
            self.out_of_memory = true;
            break :blk .{};
        };
    }

    fn runInline(self: *Work, io: std.Io) void {
        self.run(io);
        self.state.store(.done, .release);
    }

    /// Start it on its own thread; with no thread to be had it runs in line
    /// on `io` (the frame waits, as before).
    pub fn start(self: *Work, io: std.Io) void {
        if (comptime builtin.single_threaded) {
            self.runInline(io);
        } else {
            self.thread = std.Thread.spawn(.{}, threadMain, .{self}) catch |err| {
                log.warn("lane_new: no thread for git ({s}); it runs in line", .{@errorName(err)});
                return self.runInline(io);
            };
        }
    }

    fn threadMain(self: *Work) void {
        var threaded: std.Io.Threaded = .init(std.heap.page_allocator, .{});
        // git needs PATH and HOME: a private Io starts with an empty environment.
        blocking_io.inheritProcessEnviron(&threaded);
        defer threaded.deinit();
        self.run(threaded.io());
        // Abandoned by a closing session: nobody reads it, and the mailbox
        // may be gone.
        if (self.state.cmpxchgStrong(.running, .done, .acq_rel, .acquire) != null) return self.destroy();
        // Still owned: the owner joins this thread before it frees the work.
        self.mailbox.wake();
    }

    pub fn done(self: *Work) bool {
        return self.state.load(.acquire) == .done;
    }

    /// The session closes while git works: the thread finishes on its own
    /// and frees the work (true). False when it already finished or never
    /// had a thread: the owner joins and frees it.
    pub fn letGo(self: *Work) bool {
        if (comptime builtin.single_threaded) {
            return false;
        } else {
            const thread = self.thread orelse return false;
            if (self.state.cmpxchgStrong(.running, .abandoned, .acq_rel, .acquire) != null) return false;
            thread.detach();
            return true;
        }
    }

    pub fn join(self: *Work) void {
        if (comptime !builtin.single_threaded) {
            if (self.thread) |thread| thread.join();
            self.thread = null;
        }
    }
};

/// The lane being made: the agent's call that waits, its answer, the work.
pub const Job = struct {
    request: *Request,
    answer: api.LaneAnswer,
    work: *Work,
};

/// `lane_ops.Host.jobs`.
pub const Jobs = struct {
    /// A host pumps once a frame (`Session.pump`): `lane_new` then runs here.
    /// False (`zigame mcp`, the CLI, a test): in line.
    host_steps: bool = false,
    /// The lane being made, one at a time.
    running: ?Job = null,
    /// The calls waiting their turn, oldest first (`Session.allocator`).
    waiting: std.ArrayList(*Request) = .empty,

    /// Whether `lane_new` runs off the frame. Never in a single-threaded build.
    pub fn background(self: *const Jobs) bool {
        return !builtin.single_threaded and self.host_steps;
    }

    /// Owner thread: answer the call whose lane is made, then start the next.
    fn fold(self: *Jobs, session: *Session) void {
        if (self.running) |*job| {
            if (!job.work.done()) return;
            const finished = job.*;
            self.running = null;
            finished.work.join();
            answerJob(session, finished);
            finished.work.destroy();
        }
        while (self.running == null and self.waiting.items.len > 0) {
            self.begin(session, self.waiting.orderedRemove(0));
        }
    }

    /// Owner thread, from the mailbox: take `request` (true: it is answered
    /// later). False leaves it to run in line.
    fn take(self: *Jobs, session: *Session, request: *Request) bool {
        if (!self.background()) return false;
        if (request.call != .lane_new) return false;
        if (self.running != null) {
            // Not even room to wait: in line, as before.
            self.waiting.append(session.allocator, request) catch return false;
            return true;
        }
        self.begin(session, request);
        return true;
    }

    fn begin(self: *Jobs, session: *Session, request: *Request) void {
        const call = &request.call.lane_new;
        var answer: api.LaneAnswer = .{ .arena = api.newArena(call.allocator) catch {
            call.result = error.OutOfMemory;
            return session.mailbox.answer(request);
        } };
        const plan = lane_ops.planNew(session, answer.arena.allocator(), call.request) catch |err| {
            answer.deinit();
            call.result = err;
            return session.mailbox.answer(request);
        };
        const work = Work.create(plan, &session.mailbox) catch {
            answer.deinit();
            call.result = error.OutOfMemory;
            return session.mailbox.answer(request);
        };
        self.running = .{ .request = request, .answer = answer, .work = work };
        log.info("lane_new: git makes the copy off the frame", .{});
        work.start(session.io);
    }

    /// Owner thread (`Mailbox.close`, `deinit`): fail every call still
    /// waiting and let git finish on its own.
    pub fn abandon(self: *Jobs, session: *Session) void {
        if (self.running) |*job| {
            var answer = job.answer;
            answer.deinit();
            session.mailbox.fail(job.request);
            if (!job.work.letGo()) {
                job.work.join();
                job.work.destroy();
            }
            self.running = null;
        }
        for (self.waiting.items) |request| session.mailbox.fail(request);
        self.waiting.clearRetainingCapacity();
    }

    pub fn deinit(self: *Jobs, session: *Session) void {
        self.abandon(session);
        self.waiting.deinit(session.allocator);
        self.* = .{};
    }
};

/// The waiting call's answer, from what the git work made.
fn answerJob(session: *Session, job: Job) void {
    const call = &job.request.call.lane_new;
    var answer = job.answer;
    if (job.work.out_of_memory) {
        answer.deinit();
        call.result = error.OutOfMemory;
    } else if (lane_ops.finishNew(session, &answer, job.work.made)) {
        call.result = answer;
    } else |err| {
        answer.deinit();
        call.result = err;
    }
    session.mailbox.answer(job.request);
}

// ─── the Session's hooks ─────────────────────────────────────────────────

/// From `Session.pump` (`frame` true: a host that pumps once a frame, from
/// then on `lane_new` runs off it) and `Session.pumpBlocking` (false): answer
/// the lane made and start the next.
pub fn step(session: *Session, frame: bool) void {
    const jobs = &session.lanes.jobs;
    if (frame) jobs.host_steps = true;
    jobs.fold(session);
}

/// What `Session.open` installs on its mailbox: lanes first, then a history's
/// beginning and Blender's.
pub fn deferrer(session: *Session) Mailbox.Deferrer {
    return .{ .ctx = session, .take = takeCall, .close = closeCalls };
}

fn takeCall(ctx: *anyopaque, request: *Request) bool {
    const session: *Session = @ptrCast(@alignCast(ctx));
    if (session.lanes.jobs.take(session, request)) return true;
    const next = history_background.deferrer(session);
    return next.take(next.ctx, request);
}

fn closeCalls(ctx: *anyopaque) void {
    const session: *Session = @ptrCast(@alignCast(ctx));
    session.lanes.jobs.abandon(session);
    const next = history_background.deferrer(session);
    next.close(next.ctx);
}

test {
    _ = @import("lane_background_tests.zig");
}
