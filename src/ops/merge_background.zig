//! **`merge_lane` off the frame** (docs/HISTORY.md → "Merging", a person's
//! "Background job", 2026-12-10). A merge is git work and a scene merge per
//! scene both copies changed; in the editor the agent's call reaches the
//! Session through the mailbox, whose owner is the frame, so run there in
//! line it held the editor for as long. The mailbox hands it here
//! (`Mailbox.Deferrer`, ahead of `tests_background.zig`'s), in the halves
//! `merge_lane_ops.opMergeLane` runs in a row:
//!
//! - **The plan**, on a thread of its own (`Run.planHalf`): the lane found,
//!   the plan with its scene merges, against a registry of its own (the
//!   built-ins, every script's declared fields, the native components'
//!   metas): the live one reads scripts through the frame's Lua state.
//! - **The save**, on the Session's thread (`saveHalf`): the live world on
//!   disk, as `checkpoint` does.
//! - **The write**, on a thread again (`Run.writeHalf`): what the main copy
//!   has unsaved saved first, the merge commit.
//! - **The finish**, on the Session's thread (`finishHalf`): the open scene
//!   loaded again (an edit the person made meanwhile kept on top), the
//!   history moved, and the call answered.
//!
//! One merge at a time; another waits its turn, and so does the person's
//! (`startForPerson`, the merge sheet). While a merge writes, every other
//! call to the main copy waits in order and runs after it (git's index is
//! the main copy's), and a merge does not write while `lane_new` makes a
//! copy. Calls with a `lane` go to that lane's worker and never wait here.
//! Only a host that pumps once a frame sets `host_steps`; `zigame mcp`, the
//! CLI and a test calling `session.ops()` run the call in line. Closing fails
//! a call still waiting; a merge being written is waited for.
const std = @import("std");
const builtin = @import("builtin");
const api = @import("api.zig");
const ops_mod = @import("ops.zig");
const mailbox_mod = @import("mailbox.zig");
const merge_lane_ops = @import("merge_lane_ops.zig");
const tests_background = @import("tests_background.zig");
const blocking_io = @import("../util/blocking_io.zig");
const components = @import("../components/mod.zig");
const ComponentMeta = @import("../ecs/component_registry.zig").ComponentMeta;
const ComponentRegistry = @import("../ecs/component_registry.zig").ComponentRegistry;
const FieldsRegistry = @import("../scripting/fields_registry.zig").FieldsRegistry;
const log = @import("../util/log.zig").scoped(.lanes);

const Allocator = std.mem.Allocator;
const Session = ops_mod.Session;
const Watcher = ops_mod.Watcher;
const Mailbox = mailbox_mod.Mailbox;
const Request = Mailbox.Request;

const WorkThread = if (builtin.single_threaded) void else std.Thread;

/// **One merge's git work**, on a thread of its own for each of its two git
/// halves. It reads only what it copied; its answer is handed to the caller
/// when it is done.
pub const Work = struct {
    /// The work's own memory: the root, the native metas, the registry.
    arena_state: std.heap.ArenaAllocator,
    run: merge_lane_ops.Run,
    root: []const u8,
    /// The game was running when the call came (a merge is refused; a plan is not).
    playing: bool,
    natives: []const ComponentMeta,
    /// Built on the first half's thread (`fields`), used by both.
    fields: FieldsRegistry = undefined,
    has_fields: bool = false,
    stage: Stage = .plan,
    /// The write half tells the watcher about the open scene (any thread).
    watcher: ?*Watcher = null,
    /// The answer went to its caller: not the work's to free.
    handed: bool = false,
    /// Memory ran out on the thread.
    out_of_memory: bool = false,
    /// Woken when a half is done, so a host blocked in `pumpBlocking` folds it.
    mailbox: *Mailbox,
    state: std.atomic.Value(State) = .init(.running),
    thread: ?WorkThread = null,

    pub const Stage = enum { plan, write };

    pub const State = enum(u8) {
        running,
        done,
        /// The session let go of it while it planned (closing): the thread
        /// frees it when git is done, and nobody reads it.
        abandoned,
    };

    pub fn create(session: *Session, request: api.MergeLaneRequest) Allocator.Error!*Work {
        const self = try std.heap.page_allocator.create(Work);
        self.* = .{
            .arena_state = .init(std.heap.page_allocator),
            // The answer outlives the work: its arena is its own, and the
            // caller's `deinit` frees it whichever allocator it called with.
            .run = undefined,
            .root = undefined,
            .playing = session.play_state != .stopped,
            .natives = &.{},
            .mailbox = &session.mailbox,
        };
        errdefer {
            self.arena_state.deinit();
            std.heap.page_allocator.destroy(self);
        }
        const arena = self.arena_state.allocator();
        self.root = try arena.dupe(u8, session.project.root);
        // The game's own components (native code) beyond the built-ins: their
        // metas point at their library, which stays loaded while the editor runs.
        const all = session.registry.allMetas();
        if (all.len > components.builtin_metas.len) self.natives = try arena.dupe(ComponentMeta, all[components.builtin_metas.len..]);
        self.run = try merge_lane_ops.Run.init(std.heap.page_allocator, request);
        return self;
    }

    pub fn destroy(self: *Work) void {
        if (!self.handed) self.run.answer.deinit();
        if (self.has_fields) self.fields.deinit();
        self.arena_state.deinit();
        std.heap.page_allocator.destroy(self);
    }

    /// The lane being merged.
    pub fn laneName(self: *const Work) []const u8 {
        return self.run.request.name;
    }

    fn registry(self: *Work) Allocator.Error!*const ComponentRegistry {
        if (!self.has_fields) {
            try self.fields.init(self.arena_state.allocator(), self.root);
            self.has_fields = true;
            for (self.natives) |meta| self.fields.registry.register(meta) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                // A name the built-ins have: the live registry refused it too.
                else => {},
            };
        }
        return &self.fields.registry;
    }

    fn work(self: *Work, io: std.Io) void {
        const known = self.registry() catch {
            self.out_of_memory = true;
            return;
        };
        const result = switch (self.stage) {
            .plan => self.run.planHalf(io, self.root, known, self.playing),
            .write => self.run.writeHalf(io, self.root, known, self.watcher),
        };
        result catch {
            self.out_of_memory = true;
        };
    }

    fn workInline(self: *Work, io: std.Io) void {
        self.work(io);
        self.state.store(.done, .release);
    }

    /// Start the current half on its own thread; with no thread to be had it
    /// runs in line on `io` (the frame waits, as before).
    pub fn start(self: *Work, io: std.Io) void {
        self.state.store(.running, .release);
        if (comptime builtin.single_threaded) {
            self.workInline(io);
        } else {
            self.thread = std.Thread.spawn(.{}, threadMain, .{self}) catch |err| {
                log.warn("merge_lane: no thread for git ({s}); it runs in line", .{@errorName(err)});
                return self.workInline(io);
            };
        }
    }

    fn threadMain(self: *Work) void {
        var threaded: std.Io.Threaded = .init(std.heap.page_allocator, .{});
        // git needs PATH and HOME: a private Io starts with an empty environment.
        blocking_io.inheritProcessEnviron(&threaded);
        defer threaded.deinit();
        self.work(threaded.io());
        // Abandoned by a closing session: nobody reads it, and the mailbox
        // may be gone.
        if (self.state.cmpxchgStrong(.running, .done, .acq_rel, .acquire) != null) return self.destroy();
        self.mailbox.wake();
    }

    pub fn done(self: *Work) bool {
        return self.state.load(.acquire) == .done;
    }

    /// The session closes while git plans: the thread finishes on its own and
    /// frees the work (true). A merge being WRITTEN is never let go: false,
    /// and the owner joins it, so the commit is whole before the process ends.
    pub fn letGo(self: *Work) bool {
        if (comptime builtin.single_threaded) {
            return false;
        } else {
            if (self.stage != .plan) return false;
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

/// Who asked: the agent (a mailbox call that waits) or the person (the
/// merge sheet, which reads `Jobs.person` when it is there).
pub const Caller = union(enum) {
    agent: *Request,
    person,
};

/// One merge: who asked, its work, and the open scene as the save wrote it.
pub const Job = struct {
    caller: Caller,
    work: *Work,
    before: merge_lane_ops.Before = .{},
};

/// `Session.merges`.
pub const Jobs = struct {
    /// A host pumps once a frame (`Session.pump`): `merge_lane` then runs
    /// here. False (`zigame mcp`, the CLI, a test): in line.
    host_steps: bool = false,
    /// A merge finished on the last frame and `Session.historyRevision` has
    /// not moved yet. The chat lists the checkpoints with a `git log` when it
    /// does (18 ms beside the film's game), and the frame that loads a merge's
    /// scene and models is long enough without it.
    untold: bool = false,
    /// The merge under way, one at a time.
    running: ?Job = null,
    /// The merges waiting their turn, oldest first (`Session.allocator`).
    waiting: std.ArrayList(Job) = .empty,
    /// Other calls to the main copy that came while a merge writes, in order.
    held: std.ArrayList(*Request) = .empty,
    /// The person's merge, answered: the sheet takes it (`takePerson`).
    person: ?api.Error!api.MergeLaneAnswer = null,

    /// Whether `merge_lane` runs off the frame. Never in a single-threaded build.
    pub fn background(self: *const Jobs) bool {
        return !builtin.single_threaded and self.host_steps;
    }

    /// **The lane being merged** (not only planned), for the status strip
    /// and its view; null when none is.
    pub fn merging(self: *const Jobs) ?[]const u8 {
        const job = self.running orelse return null;
        if (job.work.run.request.plan) return null;
        return job.work.laneName();
    }

    /// Whether git is writing the merge into the main copy: its files come
    /// into the session together, once it is committed
    /// (`hot_reload_ops.applyFileChanges` waits).
    pub fn writing(self: *const Jobs) bool {
        const job = self.running orelse return false;
        return job.work.stage == .write;
    }

    /// Whether the person's merge or plan is under way or waiting.
    pub fn personBusy(self: *const Jobs) bool {
        if (self.running) |job| {
            if (job.caller == .person) return true;
        }
        for (self.waiting.items) |job| {
            if (job.caller == .person) return true;
        }
        return false;
    }

    /// The person's answer, once (the caller frees it).
    pub fn takePerson(self: *Jobs) ?api.Error!api.MergeLaneAnswer {
        const answer = self.person orelse return null;
        self.person = null;
        return answer;
    }

    /// **The person's merge** (the merge sheet): run as the agent's is, and
    /// answered into `person`. One at a time: a second while one is under
    /// way is refused. Without a host that pumps it runs in line.
    pub fn startForPerson(self: *Jobs, session: *Session, request: api.MergeLaneRequest) Allocator.Error!void {
        if (self.personBusy()) return;
        self.dropPerson();
        if (!self.background()) {
            self.person = session.ops().mergeLane(session.allocator, request);
            return;
        }
        const work = try Work.create(session, request);
        self.queue(session, .{ .caller = .person, .work = work });
    }

    fn dropPerson(self: *Jobs) void {
        if (self.takePerson()) |answer| {
            if (answer) |one| one.deinit() else |_| {}
        }
    }

    /// Owner thread, from the mailbox: take `request` (true: it is answered
    /// later). False leaves it to run in line.
    fn take(self: *Jobs, session: *Session, request: *Request) bool {
        if (!self.background()) return false;
        if (request.call == .merge_lane) {
            const call = &request.call.merge_lane;
            const work = Work.create(session, call.request) catch return false;
            self.queue(session, .{ .caller = .{ .agent = request }, .work = work });
            return true;
        }
        // A merge writes the main copy: everything else waits until it is done.
        if (!self.writing()) return false;
        self.held.append(session.allocator, request) catch return false;
        return true;
    }

    fn queue(self: *Jobs, session: *Session, job: Job) void {
        if (self.running == null) return self.begin(session, job);
        self.waiting.append(session.allocator, job) catch {
            // Not even room to wait: refused, as a full mailbox would.
            finish(session, job, error.OutOfMemory);
        };
    }

    fn begin(self: *Jobs, session: *Session, job: Job) void {
        self.running = job;
        log.info("merge_lane: {s} is planned off the frame", .{job.work.laneName()});
        job.work.start(session.io);
    }

    /// Owner thread: move the merge under way on by one half when its git
    /// is done; answer it when it is whole; then the calls it held, and the
    /// next merge.
    fn fold(self: *Jobs, session: *Session) void {
        if (self.untold) {
            self.untold = false;
            session.history_changed +%= 1;
        }
        if (self.running) |*job| {
            if (!job.work.done()) return;
            job.work.join();
            const work = job.work;
            if (work.out_of_memory) return self.end(session, error.OutOfMemory);
            switch (work.stage) {
                .plan => {
                    if (work.run.finished) return self.end(session, {});
                    // `lane_new` makes a copy with git: the write waits for it.
                    if (session.lanes.jobs.running != null) {
                        return;
                    }
                    job.before = merge_lane_ops.saveHalf(session, &work.run) catch |err| return self.end(session, err);
                    if (work.run.finished) return self.end(session, {});
                    work.stage = .write;
                    work.watcher = session.watcher;
                    log.info("merge_lane: {s} is written off the frame", .{work.laneName()});
                    work.start(session.io);
                },
                .write => {
                    merge_lane_ops.finishHalf(session, &work.run, &job.before);
                    if (work.run.madeHistory()) {
                        self.untold = true;
                        // The watcher knows at once: the commit is our own.
                        if (session.watcher) |watcher| watcher.settleGit();
                    }
                    self.end(session, {});
                },
            }
        }
    }

    /// The merge under way is whole (`failure` null) or failed: answer it,
    /// let the held calls run, and start the next.
    fn end(self: *Jobs, session: *Session, failure: api.Error!void) void {
        const job = self.running.?;
        self.running = null;
        finish(session, job, failure);
        if (self.held.items.len > 0) {
            session.mailbox.requeue(self.held.items);
            self.held.clearRetainingCapacity();
        }
        while (self.running == null and self.waiting.items.len > 0) {
            self.begin(session, self.waiting.orderedRemove(0));
        }
    }

    /// Owner thread (`Mailbox.close`, `deinit`): fail every call still
    /// waiting; a merge being written is waited for.
    pub fn abandon(self: *Jobs, session: *Session) void {
        if (self.running) |job| {
            self.running = null;
            var before = job.before;
            before.deinit(session.allocator);
            if (job.work.letGo()) {
                failCaller(session, job.caller);
            } else {
                if (job.work.stage == .write and job.work.thread != null) log.info("merge_lane: closing waits for {s}'s merge to be written", .{job.work.laneName()});
                job.work.join();
                failCaller(session, job.caller);
                job.work.destroy();
            }
        }
        for (self.waiting.items) |job| {
            failCaller(session, job.caller);
            job.work.destroy();
        }
        self.waiting.clearRetainingCapacity();
        for (self.held.items) |request| session.mailbox.fail(request);
        self.held.clearRetainingCapacity();
    }

    pub fn deinit(self: *Jobs, session: *Session) void {
        self.abandon(session);
        self.dropPerson();
        self.waiting.deinit(session.allocator);
        self.held.deinit(session.allocator);
        self.* = .{};
    }
};

/// Hand the merge's answer (or `failure`) to whoever asked, and free the work.
fn finish(session: *Session, job: Job, failure: api.Error!void) void {
    var before = job.before;
    before.deinit(session.allocator);
    const result: api.Error!api.MergeLaneAnswer = if (failure) |_| job.work.run.answer else |err| err;
    if (failure) |_| job.work.handed = true else |_| {}
    switch (job.caller) {
        .agent => |request| {
            request.call.merge_lane.result = result;
            session.mailbox.answer(request);
        },
        .person => {
            session.merges.dropPerson();
            session.merges.person = result;
        },
    }
    job.work.destroy();
}

fn failCaller(session: *Session, caller: Caller) void {
    switch (caller) {
        .agent => |request| session.mailbox.fail(request),
        .person => {},
    }
}

// ─── the Session's hooks ─────────────────────────────────────────────────

/// From `Session.pump` (`frame` true: a host that pumps once a frame, from
/// then on `merge_lane` runs off it) and `Session.pumpBlocking` (false).
pub fn step(session: *Session, frame: bool) void {
    const jobs = &session.merges;
    if (frame) jobs.host_steps = true;
    jobs.fold(session);
}

/// What `Session.open` installs on its mailbox: merges first, then lanes'
/// (which hand on to Blender's).
pub fn deferrer(session: *Session) Mailbox.Deferrer {
    return .{ .ctx = session, .take = takeCall, .close = closeCalls };
}

fn takeCall(ctx: *anyopaque, request: *Request) bool {
    const session: *Session = @ptrCast(@alignCast(ctx));
    if (session.merges.take(session, request)) return true;
    const next = tests_background.deferrer(session);
    return next.take(next.ctx, request);
}

fn closeCalls(ctx: *anyopaque) void {
    const session: *Session = @ptrCast(@alignCast(ctx));
    session.merges.abandon(session);
    const next = tests_background.deferrer(session);
    next.close(next.ctx);
}

test {
    _ = @import("merge_background_tests.zig");
}
