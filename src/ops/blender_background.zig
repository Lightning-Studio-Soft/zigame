//! **Blender off the frame** (docs/ASSETS.md → "How a job runs").
//! A Blender job takes seconds to
//! minutes, and in the editor the agent's `blender_run`, `blender_render` and
//! `blender_export` reach the Session through the mailbox (`mailbox.zig`),
//! whose owner is the frame: run there in line, each one froze the editor for
//! as long (run 6: eight times, 10–45 s each). So the Session's mailbox hands
//! them here (`Mailbox.Deferrer`), and each is three halves:
//!
//! - **The plan**, at once on the Session's thread (`blender_ops.plan*`): the
//!   trust, the checks, the file, Blender found; no process started. A
//!   refusal is answered there and then.
//! - **The launch** (`blender_ops.runLaunch`), on a worker (`Work`) with its
//!   own `Io` (the Session's has a single caller) and its own arena: it
//!   touches no Session and no World, and what it reads was copied in.
//! - **The answer**, on the Session's thread once the worker is done
//!   (`Jobs.step`, once a frame from the chat pane): the same `finish*` the
//!   in-line op calls, so the agent's MCP call, which waited all along, gets
//!   the answer it always got.
//!
//! Without a host that steps them (`Jobs.host_steps` false: the CLI,
//! `zigame mcp`, a test) every call runs in line as before. The spawn sits
//! behind a comptime branch, so a single-threaded build (the browser game)
//! never analyses it (src/CLAUDE.md). Closing (`Mailbox.close`, on the
//! owner thread) fails every call still waiting, as it fails a queued one, and
//! lets each worker finish on its own.
//!
//! The chat's Blender card (`editor/blender_jobs_card.zig`) draws `Jobs.list`:
//! one line per step while it runs.
const std = @import("std");
const builtin = @import("builtin");
const api = @import("api.zig");
const ops_mod = @import("ops.zig");
const mailbox_mod = @import("mailbox.zig");
const blender_ops = @import("blender_ops.zig");
const bridge = @import("../blender/bridge.zig");
const log = @import("../util/log.zig").scoped(.blender);
const blocking_io = @import("../util/blocking_io.zig");

const Allocator = std.mem.Allocator;
const Session = ops_mod.Session;
const Mailbox = mailbox_mod.Mailbox;
const Request = Mailbox.Request;

/// No thread type in a single-threaded build (the browser game).
const WorkThread = if (builtin.single_threaded) void else std.Thread;

/// Which door a job came through.
pub const Kind = enum { run, render, export_gltf };

// ─── one Blender process ─────────────────────────────────────────────────

/// **One Blender process**, on a thread of its own: what it runs was copied
/// into its arena, what it got is `outcome` (or `failure`), and it never
/// touches the Session.
pub const Work = struct {
    arena_state: std.heap.ArenaAllocator,
    launch: blender_ops.Launch,
    outcome: bridge.Outcome = .{},
    /// What stopped the launch itself (Blender not started, the job folder
    /// not written); null when Blender ran, whatever it answered.
    failure: ?anyerror = null,
    state: std.atomic.Value(State) = .init(.running),
    thread: ?WorkThread = null,

    pub const State = enum(u8) {
        running,
        done,
        /// The session let go of it while it ran (closing): the worker
        /// frees itself when Blender is done, and nobody reads it.
        abandoned,
    };

    pub fn create(launch: blender_ops.Launch) error{OutOfMemory}!*Work {
        const self = try std.heap.page_allocator.create(Work);
        self.* = .{ .arena_state = .init(std.heap.page_allocator), .launch = undefined };
        errdefer self.destroy();
        self.launch = try launch.copy(self.arena_state.allocator());
        return self;
    }

    pub fn destroy(self: *Work) void {
        self.arena_state.deinit();
        std.heap.page_allocator.destroy(self);
    }

    fn run(self: *Work, io: std.Io) void {
        if (blender_ops.runLaunch(self.arena_state.allocator(), io, self.launch)) |outcome| {
            self.outcome = outcome;
        } else |err| {
            self.failure = err;
        }
    }

    /// On this thread, to the end, with `io`.
    fn runInline(self: *Work, io: std.Io) void {
        self.run(io);
        self.state.store(.done, .release);
    }

    /// Start it on its own thread. A single-threaded build, or one with no
    /// thread to be had, runs it in line on `io` (the frame waits, as before).
    pub fn start(self: *Work, io: std.Io) void {
        if (comptime builtin.single_threaded) {
            self.runInline(io);
        } else {
            self.thread = std.Thread.spawn(.{}, threadMain, .{self}) catch |err| {
                log.warn("blender: no thread for the job ({s}); it runs in line", .{@errorName(err)});
                return self.runInline(io);
            };
        }
    }

    fn threadMain(self: *Work) void {
        var threaded: std.Io.Threaded = .init(std.heap.page_allocator, .{});
        // Blender (and a stand-in script) needs PATH and HOME: a private Io
        // starts with an empty environment.
        blocking_io.inheritProcessEnviron(&threaded);
        defer threaded.deinit();
        self.run(threaded.io());
        // Abandoned by a closing session: nobody reads it.
        if (self.state.cmpxchgStrong(.running, .done, .acq_rel, .acquire) != null) self.destroy();
    }

    pub fn done(self: *Work) bool {
        return self.state.load(.acquire) == .done;
    }

    /// The session closes while Blender runs: the worker finishes on its own
    /// and frees itself (true). False when it already finished or never had
    /// a thread: the owner joins and frees it.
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

// ─── the jobs the chat follows ───────────────────────────────────────────

/// The answer a job makes, by kind; the agent's once it is handed over.
pub const Answer = union(Kind) {
    run: api.BlenderRunResult,
    render: api.BlenderRenderResult,
    export_gltf: api.BlenderExportResult,

    fn deinit(self: *Answer) void {
        switch (self.*) {
            inline else => |*result| result.deinit(),
        }
    }
};

/// **One Blender step under way**: the card's line, the agent's call that
/// waits for it, the answer being made and the worker.
pub const Job = struct {
    id: u32,
    kind: Kind,
    /// What runs: the stage's name, "script", "render" or "export" (owned).
    what: []u8,
    /// The `.blend`, project-relative (owned).
    file: []u8,
    /// Run in the connected Blender window when one answers.
    window: bool,
    started: std.Io.Timestamp,
    request: *Request,
    answer: Answer,
    work: *Work,

    fn destroy(self: *Job, allocator: Allocator) void {
        allocator.free(self.what);
        allocator.free(self.file);
        allocator.destroy(self);
    }

    /// Seconds since it started, by `io`'s clock.
    pub fn seconds(self: *const Job, io: std.Io) f64 {
        const elapsed = self.started.durationTo(std.Io.Clock.awake.now(io));
        return @as(f64, @floatFromInt(@max(elapsed.toMilliseconds(), 0))) / 1000.0;
    }
};

pub const Jobs = struct {
    /// A host steps the jobs once a frame (the editor's chat pane sets it):
    /// the mailbox then hands every Blender call here. False (the CLI,
    /// `zigame mcp`, a test): each runs in line.
    host_steps: bool = false,
    /// The steps under way, in the order they started.
    list: std.ArrayList(*Job) = .empty,
    next_id: u32 = 1,

    /// Whether Blender calls run off the frame. Never in a single-threaded build.
    pub fn background(self: *const Jobs) bool {
        return !builtin.single_threaded and self.host_steps;
    }

    /// Owner thread, once a frame: answer every call whose Blender is done.
    pub fn step(self: *Jobs, session: *Session) void {
        var index: usize = 0;
        while (index < self.list.items.len) {
            const job = self.list.items[index];
            if (!job.work.done()) {
                index += 1;
                continue;
            }
            _ = self.list.orderedRemove(index);
            job.work.join();
            fold(session, job);
            job.work.destroy();
            job.destroy(session.allocator);
        }
    }

    /// Owner thread (`Mailbox.close`, `deinit`): fail every call still
    /// waiting and let each worker finish on its own.
    pub fn abandon(self: *Jobs, session: *Session) void {
        for (self.list.items) |job| {
            job.answer.deinit();
            session.mailbox.fail(job.request);
            if (!job.work.letGo()) {
                job.work.join();
                job.work.destroy();
            }
            job.destroy(session.allocator);
        }
        self.list.clearRetainingCapacity();
    }

    pub fn deinit(self: *Jobs, session: *Session) void {
        self.abandon(session);
        self.list.deinit(session.allocator);
        self.* = .{};
    }

    /// Owner thread, from the mailbox: plan `request` now and run its
    /// Blender on a worker (true: it is answered later, or was answered at
    /// once with a refusal). False leaves it to run in line.
    fn take(self: *Jobs, session: *Session, request: *Request) bool {
        if (!self.background()) return false;
        switch (request.call) {
            .blender_run => |*call| self.begin(session, request, .run, call),
            .blender_render => |*call| self.begin(session, request, .render, call),
            .blender_export => |*call| self.begin(session, request, .export_gltf, call),
            else => return false,
        }
        return true;
    }

    fn begin(self: *Jobs, session: *Session, request: *Request, comptime kind: Kind, call: anytype) void {
        var answer = @unionInit(Answer, @tagName(kind), .{ .arena = api.newArena(call.allocator) catch {
            call.result = error.OutOfMemory;
            return session.mailbox.answer(request);
        } });
        const result = &@field(answer, @tagName(kind));
        const scratch = result.arena.allocator();
        const planned = switch (kind) {
            .run => blk: {
                result.stage = call.request.stage;
                break :blk blender_ops.planRun(session, scratch, call.request, result);
            },
            .render => blender_ops.planRender(session, scratch, call.request, result),
            .export_gltf => blender_ops.planExport(session, scratch, call.request, result),
        } catch |err| {
            answer.deinit();
            call.result = err;
            return session.mailbox.answer(request);
        };
        // Refused before Blender: answered now.
        const launch = planned orelse {
            call.result = result.*;
            return session.mailbox.answer(request);
        };
        self.start(session, request, answer, launch, call.request.file) catch {
            answer.deinit();
            call.result = error.OutOfMemory;
            return session.mailbox.answer(request);
        };
    }

    fn start(self: *Jobs, session: *Session, request: *Request, answer: Answer, launch: blender_ops.Launch, file: []const u8) error{OutOfMemory}!void {
        const allocator = session.allocator;
        const work = try Work.create(launch);
        errdefer work.destroy();
        const job = try allocator.create(Job);
        errdefer allocator.destroy(job);
        const what: []const u8 = switch (answer) {
            .run => |result| if (result.stage.len > 0) result.stage else "script",
            .render => "render",
            .export_gltf => "export",
        };
        job.* = .{
            .id = self.next_id,
            .kind = std.meta.activeTag(answer),
            .what = try allocator.dupe(u8, what),
            .file = undefined,
            .window = launch.window != null,
            .started = std.Io.Clock.awake.now(session.io),
            .request = request,
            .answer = answer,
            .work = work,
        };
        errdefer allocator.free(job.what);
        job.file = try allocator.dupe(u8, file);
        errdefer allocator.free(job.file);
        try self.list.append(allocator, job);
        self.next_id +%= 1;
        log.info("blender {s} on {s}: started off the frame", .{ job.what, job.file });
        work.start(session.io);
    }
};

/// The answer from what the worker got, handed to the waiting call.
fn fold(session: *Session, job: *Job) void {
    const work = job.work;
    switch (job.answer) {
        inline else => |*result, kind| {
            const call = switch (kind) {
                .run => &job.request.call.blender_run,
                .render => &job.request.call.blender_render,
                .export_gltf => &job.request.call.blender_export,
            };
            if (work.failure) |err| {
                log.err("blender {s}: {s}", .{ job.what, @errorName(err) });
                result.deinit();
                call.result = if (err == error.OutOfMemory) error.OutOfMemory else error.IoFailed;
            } else if (finish(kind, session, result, call.request, work.outcome)) {
                call.result = result.*;
            } else |err| {
                result.deinit();
                call.result = err;
            }
        },
    }
    session.mailbox.answer(job.request);
}

fn finish(comptime kind: Kind, session: *Session, result: anytype, request: anytype, outcome: bridge.Outcome) error{OutOfMemory}!void {
    switch (kind) {
        .run => try blender_ops.finishRun(result, request, outcome),
        .render => try blender_ops.finishRender(session, result, request, outcome),
        .export_gltf => try blender_ops.finishExport(session, result, request, outcome),
    }
}

// ─── the mailbox's hook ──────────────────────────────────────────────────

/// What `Session.open` installs on its mailbox.
pub fn deferrer(session: *Session) Mailbox.Deferrer {
    return .{ .ctx = session, .take = takeCall, .close = closeCalls };
}

fn takeCall(ctx: *anyopaque, request: *Request) bool {
    const session: *Session = @ptrCast(@alignCast(ctx));
    return session.blender_jobs.take(session, request);
}

fn closeCalls(ctx: *anyopaque) void {
    const session: *Session = @ptrCast(@alignCast(ctx));
    session.blender_jobs.abandon(session);
}

test {
    _ = @import("blender_background_tests.zig");
}
