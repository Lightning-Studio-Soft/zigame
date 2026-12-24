//! **A history begins off the frame** (docs/HISTORY.md → "A project without a
//! history"). Git reads and packs the whole project for its first checkpoint,
//! more than a minute for some gigabytes, and the editor stood still for as
//! long. In the three halves `history_ops.opStartHistory` runs in line:
//!
//! - **The plan**, at once on the Session's thread (`history_ops.planStart`):
//!   the open scene is written.
//! - **Git's part** (`history/beginning.zig`), on a thread of its own with its
//!   own `Io` and arena. It touches no Session.
//! - **The end**, on the Session's thread once that is done (`step`):
//!   `history_ops.finishStart`, and the answer. The chat's button reads it from
//!   `news`; an agent's `start_history` waited all along and is answered.
//!
//! **While it runs there is no history to work with:** a checkpoint makes none
//! (`checkpoint_ops.commitFiles`), Undo and Redo find nothing, and an agent's
//! `checkpoint`, `remove_file` or second `start_history` waits here and then runs as
//! if it had just come. Closing stops git and leaves the project as it was.
//!
//! Only for a host that pumps once a frame (`Session.pump`: the editor), as
//! `lane_background.zig` says; the CLI and `zigame mcp` run it in line.
const std = @import("std");
const builtin = @import("builtin");
const api = @import("api.zig");
const ops_mod = @import("ops.zig");
const mailbox_mod = @import("mailbox.zig");
const history_ops = @import("history_ops.zig");
const blender_background = @import("blender_background.zig");
const KeptOut = @import("../project/private_files.zig").KeptOut;
const beginning = @import("../history/beginning.zig");
const child_run = @import("../util/child_run.zig");
const blocking_io = @import("../util/blocking_io.zig");
const log = @import("../util/log.zig").scoped(.ops);

const Allocator = std.mem.Allocator;
const Session = ops_mod.Session;
const Mailbox = mailbox_mod.Mailbox;
const Request = Mailbox.Request;

const WorkThread = if (builtin.single_threaded) void else std.Thread;

/// Git's part of one start. The owner joins its thread before it frees it, and
/// before the Session lets go of the project's path.
const Work = struct {
    arena_state: std.heap.ArenaAllocator = .init(std.heap.page_allocator),
    request: beginning.Request,
    handle: child_run.Handle = .{},
    failed: ?beginning.Error = null,
    mailbox: *Mailbox,
    finished: std.atomic.Value(bool) = .init(false),
    thread: ?WorkThread = null,

    fn run(self: *Work, io: std.Io) void {
        beginning.begin(self.arena_state.allocator(), io, self.request) catch |err| {
            self.failed = err;
        };
        self.finished.store(true, .release);
    }

    fn start(self: *Work, io: std.Io) void {
        if (comptime builtin.single_threaded) return self.run(io);
        self.thread = std.Thread.spawn(.{}, threadMain, .{self}) catch |err| {
            log.warn("start_history: no thread for git ({s}); it runs in line", .{@errorName(err)});
            return self.run(io);
        };
    }

    fn threadMain(self: *Work) void {
        var threaded: std.Io.Threaded = .init(std.heap.page_allocator, .{});
        // git needs PATH and HOME: a private Io starts with an empty environment.
        blocking_io.inheritProcessEnviron(&threaded);
        defer threaded.deinit();
        self.run(threaded.io());
        self.mailbox.wake();
    }

    fn destroy(self: *Work) void {
        if (comptime !builtin.single_threaded) if (self.thread) |thread| thread.join();
        self.arena_state.deinit();
        std.heap.page_allocator.destroy(self);
    }
};

/// `Session.history_start`.
pub const Jobs = struct {
    /// A host pumps once a frame (`Session.pump`).
    host_steps: bool = false,
    running: ?*Work = null,
    /// The agent's call that began it. Null: the chat's button did.
    asked_by: ?*Request = null,
    /// The agent's calls that wait for its end, oldest first (`Session.allocator`).
    waiting: std.ArrayList(*Request) = .empty,
    /// How the button's start ended, until the chat has read it.
    news: ?News = null,

    /// What the first checkpoint came to, or why there is none.
    pub const News = api.HistoryError!Begun;
    pub const Begun = struct { files: u32, kept_out: KeptOut };

    /// Whether a start runs off the frame. Never in a single-threaded build.
    pub fn background(self: *const Jobs) bool {
        return !builtin.single_threaded and self.host_steps;
    }

    /// Whether a history is being begun now.
    pub fn busy(self: *const Jobs) bool {
        return self.running != null;
    }

    pub fn takeNews(self: *Jobs) ?News {
        defer self.news = null;
        return self.news;
    }

    /// Owner thread. False: the project has a history already.
    fn begin(self: *Jobs, session: *Session, asked_by: ?*Request) api.HistoryError!bool {
        const request = (try history_ops.planStart(session)) orelse return false;
        const work = std.heap.page_allocator.create(Work) catch return error.OutOfMemory;
        work.* = .{ .request = request, .mailbox = &session.mailbox };
        work.request.handle = &work.handle;
        self.running = work;
        self.asked_by = asked_by;
        work.start(session.io);
        return true;
    }

    fn fold(self: *Jobs, session: *Session) void {
        const work = self.running orelse return;
        if (!work.finished.load(.acquire)) return;
        const failed = work.failed;
        self.running = null;
        work.destroy();
        const asked_by = self.asked_by;
        self.asked_by = null;
        const allocator = if (asked_by) |request| request.call.start_history.allocator else session.allocator;
        const result: api.HistoryError!api.CheckpointResult = if (failed) |err| history_ops.didNotStart(session, err) else history_ops.finishStart(session, allocator);
        if (asked_by) |request| {
            request.call.start_history.result = result;
            session.mailbox.answer(request);
        } else if (result) |first| {
            self.news = .{ .files = first.files_changed, .kept_out = first.kept_out };
            Session.freeCheckpointResult(allocator, first);
        } else |err| self.news = err;
        session.mailbox.requeue(self.waiting.items);
        self.waiting.clearRetainingCapacity();
    }

    /// Owner thread, from the mailbox: take `request` (true: it is answered
    /// later). False leaves it to run in line.
    fn take(self: *Jobs, session: *Session, request: *Request) bool {
        if (!self.background()) return false;
        switch (request.call) {
            .start_history, .checkpoint, .remove_file => {},
            else => return false,
        }
        if (self.busy()) {
            // Not even room to wait: in line, where it finds no history.
            self.waiting.append(session.allocator, request) catch return false;
            return true;
        }
        if (request.call != .start_history) return false;
        const begun = self.begin(session, request) catch |err| {
            request.call.start_history.result = err;
            session.mailbox.answer(request);
            return true;
        };
        // There is one: the op says so.
        return begun;
    }

    /// Owner thread: the agent's turn was stopped, or the agent is gone. Its
    /// calls that wait fail before they ran; the history goes on beginning.
    pub fn stop(self: *Jobs, session: *Session) void {
        for (self.waiting.items) |request| session.mailbox.fail(request);
        self.waiting.clearRetainingCapacity();
    }

    /// Owner thread (`Mailbox.close`, `deinit`): stop git, wait until it has
    /// put the project back, and fail every call still waiting.
    fn abandon(self: *Jobs, session: *Session) void {
        if (self.running) |work| {
            work.handle.end();
            work.destroy();
            self.running = null;
        }
        if (self.asked_by) |request| session.mailbox.fail(request);
        self.asked_by = null;
        self.stop(session);
    }

    pub fn deinit(self: *Jobs, session: *Session) void {
        self.abandon(session);
        self.waiting.deinit(session.allocator);
        self.* = .{};
    }
};

/// The chat's "Start one". False: the project has a history already. How it
/// ends is in `Jobs.news`.
pub fn start(session: *Session) api.HistoryError!bool {
    if (session.history_start.busy()) return true;
    session.history_start.news = null;
    return session.history_start.begin(session, null);
}

// ─── the Session's hooks ─────────────────────────────────────────────────

/// From `Session.pump` (`frame` true: a host that pumps once a frame) and
/// `Session.pumpBlocking` (false).
pub fn step(session: *Session, frame: bool) void {
    const jobs = &session.history_start;
    if (frame) jobs.host_steps = true;
    jobs.fold(session);
}

/// After the lanes' (`lane_background.zig`), before Blender's.
pub fn deferrer(session: *Session) Mailbox.Deferrer {
    return .{ .ctx = session, .take = takeCall, .close = closeCalls };
}

fn takeCall(ctx: *anyopaque, request: *Request) bool {
    const session: *Session = @ptrCast(@alignCast(ctx));
    if (session.history_start.take(session, request)) return true;
    const next = blender_background.deferrer(session);
    return next.take(next.ctx, request);
}

fn closeCalls(ctx: *anyopaque) void {
    const session: *Session = @ptrCast(@alignCast(ctx));
    session.history_start.abandon(session);
    const next = blender_background.deferrer(session);
    next.close(next.ctx);
}

test {
    _ = @import("history_background_tests.zig");
}
