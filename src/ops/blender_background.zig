//! **Blender beside the frame, and beside itself** (docs/ASSETS.md → "Side by
//! side"). A Blender job takes seconds to minutes, and the agent's calls reach
//! the Session through the mailbox (`mailbox.zig`), whose owner is the frame:
//! run there in line, each one froze the editor for as long. So the mailbox
//! hands them here (`Mailbox.Deferrer`), and each is three halves:
//!
//! - **The plan**, at once on the Session's thread (`blender_ops.plan*`): the
//!   trust, the checks, the file, Blender found; no process started. A
//!   refusal is answered there and then.
//! - **The launch** (`blender_ops.runLaunch`), on a worker (`Work`) with its
//!   own `Io` (the Session's has a single caller) and its own arena: it
//!   touches no Session and no World, and what it reads was copied in.
//! - **The end**, on the Session's thread once the worker is done
//!   (`Jobs.step`): the same `finish*` the in-line op calls, and what Blender
//!   wrote brought into the session, so the next picture has it.
//!
//! **Side by side.** As many jobs run at once as the machine takes (its
//! threads, the memory it has free now, eight at most; one where memory is
//! short), each its own process and job folder. The Blenders of a lane, and of
//! every other zigame of the same person's, count (`blender/seats.zig`). Two
//! jobs on one `.blend` run in the order they were asked for, and so does one
//! that reads what another writes. An agent CLI sends a tool's calls one after
//! another and waits for each answer, so a stage is answered as soon as it has
//! its place here (`BlenderRunRequest.wait` false), and what it came to is told
//! on the agent's next answer (`blender_news.zig`). A call that needs a file a
//! job is still writing waits for that job and no other (`blender_wait.zig`).
//!
//! **The watcher's exports** (`artChanged`): a `.blend` saved by the person is
//! one more job here, after the agent's. A stage makes its file's `.glb` itself.
//!
//! **The end of all of them**: Stop, a cancelled turn and an agent that is gone
//! end the agent's (`stop`); closing ends every one, and an export that was not
//! done is made the next time the project opens. A Blender whose engine
//! crashed ends itself (`scripts/lib.py` → `end_with_parent`).
//!
//! Only a host that steps them (`Jobs.host_steps`: the editor, `zigame mcp`, a
//! lane's worker) runs calls here; for any other (a command, a test) every
//! call runs in line. The spawn sits behind a comptime branch, so a
//! single-threaded build (the browser game) never analyses it.
//!
//! The chat's Blender card (`editor/blender_jobs_card.zig`) draws `Jobs.list`.
const std = @import("std");
const builtin = @import("builtin");
const api = @import("api.zig");
const ops_mod = @import("ops.zig");
const mailbox_mod = @import("mailbox.zig");
const blender_ops = @import("blender_ops.zig");
const blender_wait = @import("blender_wait.zig");
const stage_box = @import("../blender/stage_box.zig");
const stage_spawn = @import("stage_spawn.zig");
const blender_news = @import("blender_news.zig");
const art_ops = @import("art_ops.zig");
const hot_reload_ops = @import("hot_reload_ops.zig");
const path_trace_background = @import("path_trace_background.zig");
const watcher_mod = @import("../project/watcher.zig");
const discover = @import("../blender/discover.zig");
const bridge = @import("../blender/bridge.zig");
const seats = @import("../blender/seats.zig");
const log = @import("../util/log.zig").scoped(.blender);
const blocking_io = @import("../util/blocking_io.zig");
const child_run = @import("../util/child_run.zig");
const free_memory = @import("../util/free_memory.zig");

const Allocator = std.mem.Allocator;
const Session = ops_mod.Session;
const Mailbox = mailbox_mod.Mailbox;
const Request = Mailbox.Request;
const Stamp = bridge.Stamp;
const samePath = watcher_mod.samePath;

/// No thread type in a single-threaded build (the browser game).
const WorkThread = if (builtin.single_threaded) void else std.Thread;

/// Most jobs at once, however large the machine.
pub const most_at_once: u32 = 8;
/// Memory left alone for everything else the machine does.
const spare_bytes: u64 = 2 << 30;
/// What one Blender is taken to need: a stage's own is 0.5 to 0.8 GB.
const job_bytes: u64 = 1 << 30;
/// How long a Blender takes to have the memory it will have.
const settling_ms: i64 = 3000;
/// How often memory and seats are looked at again while a job waits for them.
const look_again_ms: i64 = 250;
/// How long closing waits for the Blenders it has just ended.
const closing_ms: i64 = 500;
/// The exports the last session did not get to, a JSON array of paths.
const unexported_file = ".zigame/blender/unexported.json";

/// What a job is called whose Python is the caller's, not a stage's.
const script_name = "script";

/// Which door a job came through.
pub const Kind = enum { run, render, export_gltf, check };

/// Who asked for it.
pub const From = enum {
    agent,
    /// A `.blend` was saved under `art/`.
    watcher,
};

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
    /// Ends the process from another thread.
    handle: child_run.Handle = .{},
    /// Woken when the work is done, so a host blocked in `pumpBlocking` steps.
    mailbox: *Mailbox,
    state: std.atomic.Value(State) = .init(.running),
    thread: ?WorkThread = null,

    pub const State = enum(u8) {
        running,
        done,
        /// The session let go of it while it ran: the worker frees itself when
        /// Blender is done, and nobody reads it.
        abandoned,
    };

    pub fn create(launch: blender_ops.Launch, mailbox: *Mailbox) error{OutOfMemory}!*Work {
        const self = try std.heap.page_allocator.create(Work);
        self.* = .{ .arena_state = .init(std.heap.page_allocator), .launch = undefined, .mailbox = mailbox };
        errdefer self.destroy();
        self.launch = try launch.copy(self.arena_state.allocator());
        self.launch.start.handle = &self.handle;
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
        // Abandoned: nobody reads it, and the mailbox may be gone.
        if (self.state.cmpxchgStrong(.running, .done, .acq_rel, .acquire) != null) return self.destroy();
        // Still owned: the owner joins this thread before it frees the work.
        self.mailbox.wake();
    }

    pub fn done(self: *Work) bool {
        return self.state.load(.acquire) == .done;
    }

    /// The session lets go of it while Blender runs: the worker finishes on
    /// its own and frees itself (true). False when it already finished or
    /// never had a thread: the owner joins and frees it.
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

// ─── the jobs ────────────────────────────────────────────────────────────

/// The answer a job makes, by kind; the agent's once it is handed over.
pub const Answer = union(Kind) {
    run: api.BlenderRunResult,
    render: api.BlenderRenderResult,
    export_gltf: api.BlenderExportResult,
    check: api.ArtCheckResult,

    fn deinit(self: *Answer) void {
        switch (self.*) {
            inline else => |*result| result.deinit(),
        }
    }
};

/// **One Blender job**, waiting its turn or under way: the card's line, the
/// call that waits for it (if one does), the answer being made and the worker.
pub const Job = struct {
    id: u32,
    kind: Kind,
    from: From,
    /// What runs: the stage's name, "script", "render", "export" or "check" (owned).
    what: []u8,
    /// The `.blend`, project-relative (owned).
    file: []u8,
    /// The `.glb` it writes, project-relative ("" for none; owned).
    asset: []u8,
    /// The `.glb` a stage writes itself besides that one, as `lods` does ("" for none; owned).
    to: []u8,
    /// Run in the connected Blender window when one answers.
    window: bool = false,
    /// It saves the `.blend`.
    saves: bool = false,
    /// When it began; null while it waits its turn.
    started: ?std.Io.Timestamp = null,
    /// Its place among everybody's Blenders, from its start to its end; null
    /// where they are not counted.
    seat: ?seats.Seat = null,
    /// The jobs it runs after, by id: they work on its file, or write what it reads (owned).
    follows: []u32,
    /// The call that waits for the answer; null when it was answered at the
    /// start, or when the watcher asked.
    request: ?*Request = null,
    /// Null for the watcher's until it starts: an export is planned then.
    answer: ?Answer = null,
    work: ?*Work = null,
    /// Its file as it was when the job began.
    before: ?Stamp = null,
    /// Which of its `models` are not on disk yet: the renderer draws a plain box for them.
    expected: [2]bool = .{ false, false },
    /// It was ended (`Jobs.stop`), and its call answered.
    stopped: bool = false,
    /// The edit trail's windows for the files it writes: its own and its `models` (0: none).
    windows: [3]u64 = .{ 0, 0, 0 },

    fn destroy(self: *Job, session: *Session) void {
        const allocator = session.allocator;
        if (self.seat) |seat| seat.leave(session.io);
        if (self.answer) |*answer| answer.deinit();
        allocator.free(self.what);
        allocator.free(self.file);
        allocator.free(self.asset);
        allocator.free(self.to);
        allocator.free(self.follows);
        allocator.destroy(self);
    }

    /// The models it writes: its file's own, and the one its stage writes itself ("" for none).
    fn models(self: *const Job) [2][]const u8 {
        return .{ self.asset, self.to };
    }

    /// Seconds since it began, by `io`'s clock; 0 while it waits.
    pub fn seconds(self: *const Job, io: std.Io) f64 {
        return @as(f64, @floatFromInt(self.milliseconds(io))) / 1000.0;
    }

    fn milliseconds(self: *const Job, io: std.Io) u64 {
        const began = self.started orelse return 0;
        return @intCast(@max(began.durationTo(std.Io.Clock.awake.now(io)).toMilliseconds(), 0));
    }

    /// Whether this job must run after `before`, which was asked for first:
    /// they work on the same file, or one reads what the other writes.
    fn mustFollow(self: *const Job, before: *const Job) bool {
        if (samePath(self.file, before.file) or self.reads(before.file) or before.reads(self.file)) return true;
        for (self.models()) |mine| {
            if (before.reads(mine)) return true;
            for (before.models()) |theirs| if (mine.len > 0 and samePath(mine, theirs)) return true;
        }
        for (before.models()) |theirs| if (self.reads(theirs)) return true;
        return false;
    }

    /// Whether what it runs names the file `path`: its parameters, or a
    /// script of the caller's (a stage's own names no file of the project).
    fn reads(self: *const Job, path: []const u8) bool {
        const work = self.work orelse return false;
        const name = std.fs.path.basename(path);
        if (blender_wait.hasWord(work.launch.job.params_json, name)) return true;
        return std.mem.eql(u8, self.what, script_name) and blender_wait.hasWord(work.launch.job.script, name);
    }
};

pub const Jobs = struct {
    /// A host steps the jobs (`step`): the mailbox then hands every Blender
    /// call here. False (a command, a test calling `session.ops()`): each runs
    /// in line.
    host_steps: bool = false,
    /// Every job that waits or works, in the order they were asked for.
    list: std.ArrayList(*Job) = .empty,
    /// The calls that wait for one of them, in the order they came.
    held: std.ArrayList(*Request) = .empty,
    /// What the ended ones came to, for `blender_status` and for the agent's
    /// next answer.
    reports: blender_news.Reports = .{},
    news: blender_news.News = .{},
    next_id: u32 = 1,
    /// Which state of each `.blend` its `.glb` was made from in this session
    /// (keys owned): the watcher's report of a save the job exported itself.
    exported: std.StringHashMapUnmanaged(Stamp) = .empty,
    /// When there was last found to be no room, by the awake clock.
    short_ms: ?i64 = null,
    /// Where everybody's Blenders are counted (owned); null until it is asked for.
    seats_folder: ?[]const u8 = null,
    /// The last session's unfinished exports were taken up (`resumeExports`).
    resumed: bool = false,
    /// A job left the list since the held calls were looked at (`release`).
    left: bool = false,
    /// The watcher's jobs changed since `unexported_file` was written.
    untold: bool = false,

    /// Whether Blender calls run beside the frame. Never in a single-threaded build.
    pub fn background(self: *const Jobs) bool {
        return !builtin.single_threaded and self.host_steps;
    }

    // ─── each step ───────────────────────────────────────────────────────

    /// Owner thread, once a frame or whenever the mailbox woke it: end what is
    /// done, start what the machine has room for, let the calls go whose files
    /// are there.
    pub fn step(self: *Jobs, session: *Session) void {
        if (!self.resumed) self.resumeExports(session);
        var index: usize = 0;
        while (index < self.list.items.len) {
            const job = self.list.items[index];
            const done = if (job.work) |work| work.done() else false;
            if (!done) {
                index += 1;
                continue;
            }
            _ = self.list.orderedRemove(index);
            job.work.?.join();
            self.end(session, job);
        }
        self.startNext(session);
        if (self.left) self.release(session);
        if (self.untold) self.keepUnexported(session);
    }

    /// Start every job whose turn it is, the agent's first, while the machine
    /// has room.
    fn startNext(self: *Jobs, session: *Session) void {
        for ([_]From{ .agent, .watcher }) |from| {
            var index: usize = 0;
            while (index < self.list.items.len) {
                const job = self.list.items[index];
                if (job.started != null or job.from != from or self.mustWait(job)) {
                    index += 1;
                    continue;
                }
                const place = self.room(session) orelse return;
                job.seat = place.seat;
                if (self.begin(session, job)) {
                    index += 1;
                } else {
                    // Nothing to do after all.
                    _ = self.list.orderedRemove(index);
                    comesOrNot(session, job);
                    self.left = true;
                    if (job.from == .watcher) self.untold = true;
                    job.destroy(session);
                }
            }
        }
    }

    fn mustWait(self: *const Jobs, job: *const Job) bool {
        for (self.list.items) |other| {
            if (std.mem.indexOfScalar(u32, job.follows, other.id) != null) return true;
        }
        return false;
    }

    const Place = struct { seat: ?seats.Seat = null };

    /// Room for one more Blender now, with the seat it takes; null when the
    /// machine takes no more. It always takes one, whoever that belongs to.
    fn room(self: *Jobs, session: *Session) ?Place {
        const now = std.Io.Clock.awake.now(session.io);
        var working: u32 = 0;
        var settling: u32 = 0;
        for (self.list.items) |job| {
            const began = job.started orelse continue;
            working += 1;
            if (began.durationTo(now).toMilliseconds() < settling_ms) settling += 1;
        }
        const machine = session.blender_host.machine;
        const most = session.blender_host.at_once orelse atOnce(if (machine) |told| told.threads else threads());
        if (working >= most) return null;
        if (session.blender_host.at_once != null) return .{};
        const now_ms = now.toMilliseconds();
        if (self.short_ms) |looked| if (now_ms - looked < look_again_ms) return null;
        self.short_ms = null;
        // Everybody's Blenders, this session's too, where they can be counted.
        const found = seats.look(session.io, self.seatsFolder(session), most, settling_ms);
        if (found) |counted| {
            working = counted.taken;
            settling = counted.settling;
        }
        const place: Place = .{ .seat = if (found) |counted| counted.seat else null };
        const taken = found != null and place.seat == null;
        // A system that does not say what is free: two, which any machine Blender runs on takes.
        const free = if (machine) |told| told.free_bytes else free_memory.available(session.io);
        if (!taken and (working == 0 or if (free) |bytes| fits(bytes, settling) else working < 2)) return place;
        if (place.seat) |seat| seat.leave(session.io);
        self.short_ms = now_ms;
        return null;
    }

    fn seatsFolder(self: *Jobs, session: *Session) []const u8 {
        if (self.seats_folder == null) self.seats_folder = blender_ops.seatsFolder(session, session.allocator) catch return "";
        return self.seats_folder.?;
    }

    /// `job` starts. False when it turned out to have nothing to do.
    fn begin(self: *Jobs, session: *Session, job: *Job) bool {
        if (job.work == null and !self.planExport(session, job)) return false;
        const work = job.work.?;
        if (job.seat) |seat| seat.begin(session.io);
        const absolute = work.launch.job.file orelse "";
        // As it is now: a job before this one may have made it.
        if (absolute.len > 0) work.launch.job.file_exists = discover.isFile(session.io, absolute);
        job.before = Stamp.of(session.io, absolute);
        job.started = std.Io.Clock.awake.now(session.io);
        expect(session, job);
        if (job.from == .agent) {
            // What it writes is the agent's, though its call may be answered.
            const at = nowMs(session.io);
            if (job.saves) job.windows[0] = session.edit_trail.agentBeginFile(0, at, job.file);
            for (job.models(), job.windows[1..]) |model, *window| {
                if (model.len > 0) window.* = session.edit_trail.agentBeginFile(0, at, model);
            }
        }
        log.info("blender {s} on {s}: started off the frame", .{ job.what, job.file });
        work.start(session.io);
        return true;
    }

    /// The watcher's export, planned when its turn comes: its sidecar as it is
    /// now. False when there is nothing to export after all.
    fn planExport(self: *const Jobs, session: *Session, job: *Job) bool {
        // Exported by a job before it, and not saved since.
        if (self.isExported(session, job.file)) return false;
        var result: api.BlenderExportResult = .{ .arena = api.newArena(session.allocator) catch return false };
        const planned = blender_ops.planExport(session, result.arena.allocator(), .{ .file = job.file }, &result) catch |err| blk: {
            log.warn("art {s}: export failed ({s})", .{ job.file, @errorName(err) });
            break :blk null;
        };
        const launch = planned orelse {
            if (result.refused.len > 0) log.warn("art {s}: not exported: {s}", .{ job.file, result.refused });
            result.deinit();
            return false;
        };
        job.work = Work.create(launch, &session.mailbox) catch {
            result.deinit();
            return false;
        };
        job.answer = .{ .export_gltf = result };
        return true;
    }

    // ─── the end of one ──────────────────────────────────────────────────

    /// Its worker is done (joined): bring in what it wrote, answer its call or
    /// report it, and free it.
    fn end(self: *Jobs, session: *Session, job: *Job) void {
        const work = job.work.?;
        defer {
            work.destroy();
            job.destroy(session);
        }
        self.left = true;
        // Its memory is free again: look now, not in a while.
        self.short_ms = null;
        closeWindows(session, job);
        comesOrNot(session, job);
        if (job.from == .watcher) self.untold = true;
        if (job.stopped) return;
        var answer = job.answer.?;
        job.answer = null;
        self.bringIn(session, job);
        const failure: ?api.Error = if (finish(session, job, &answer)) |_| null else |err| err;
        if (job.request) |request| {
            if (failure != null) {
                answer.deinit();
            } else switch (answer) {
                .run => |*result| {
                    const left = stage_spawn.leftWithout(session, result.arena.allocator(), &self.lost(job)) catch "";
                    if (left.len > 0) result.spawn_note = left;
                },
                else => {},
            }
            handOver(session, request, answer, failure);
            return;
        }
        defer answer.deinit();
        switch (job.from) {
            .agent => self.tell(session, job, if (failure == null) &answer.run else null),
            .watcher => {
                const exported = &answer.export_gltf;
                if (failure == null and exported.ok) {
                    log.info("art {s} -> {s} ({d} bytes)", .{ job.file, exported.asset_path, exported.bytes });
                } else {
                    log.warn("art {s}: not exported: {s}", .{ job.file, if (exported.refused.len > 0) exported.refused else blender_news.lastWords(exported.stderr, "") });
                }
            },
        }
    }

    /// What `job` wrote comes into the session now, so the next picture shows
    /// it, and the watcher takes it as known. A save that came meanwhile is
    /// exported after it.
    fn bringIn(self: *Jobs, session: *Session, job: *Job) void {
        const outcome = &job.work.?.outcome;
        const absolute = job.work.?.launch.job.file orelse return;
        switch (job.kind) {
            .render, .check => {},
            .export_gltf => if (outcome.ok()) {
                self.settle(session, &.{job.asset});
                if (job.from == .watcher) if (job.before) |stamp| self.noteExported(session, job.file, stamp);
                hot_reload_ops.onAssetChanged(session, job.asset, .modified);
            },
            .run => {
                if (job.to.len > 0 and outcome.ok()) {
                    self.settle(session, &.{job.to});
                    hot_reload_ops.onAssetChanged(session, job.to, .modified);
                }
                if (!job.saves) return;
                if (outcome.twin) |twin| {
                    self.settle(session, &.{ job.file, job.asset });
                    self.noteExported(session, job.file, twin.from);
                    hot_reload_ops.onAssetChanged(session, job.asset, .modified);
                }
                // Saved again since, or this job could not export it (the connected
                // window does not): as on any save.
                if (!blender_ops.exportsOnSave(session)) return;
                const now = Stamp.of(session.io, absolute) orelse return;
                if (job.before == null or !std.meta.eql(job.before.?, now)) art_ops.onArtChanged(session, job.file, .modified);
            },
        }
    }

    /// The watcher takes `paths` as they are now: they are brought in here.
    fn settle(_: *Jobs, session: *Session, paths: []const []const u8) void {
        const watcher = session.watcher orelse return;
        watcher.settleFiles(paths) catch |err| log.warn("blender: the watcher may report {s} again ({s})", .{ paths[0], @errorName(err) });
    }

    /// A job nobody waited for ended: its line for the agent's next answer, and
    /// the whole of it for `blender_status`.
    fn tell(self: *Jobs, session: *Session, job: *const Job, result: ?*const api.BlenderRunResult) void {
        var arena_state: std.heap.ArenaAllocator = .init(session.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var report: api.BlenderJob = .{ .id = job.id, .what = job.what, .file = job.file, .state = .failed, .milliseconds = job.milliseconds(session.io), .problem = "Blender could not be started" };
        if (result) |answer| {
            report.milliseconds = answer.milliseconds;
            report.result_json = answer.result_json;
            report.asset_path = answer.asset_path;
            report.to = answer.to;
            report.state = if (answer.ok) .done else .failed;
            report.problem = if (answer.ok) answer.asset_problem else if (answer.refused.len > 0) answer.refused else blender_news.whyNot(arena, answer.*);
        }
        self.reports.add(session.allocator, report);
        self.announce(session, job, report);
    }

    /// The models `job` writes that no other job is still to write: not on disk
    /// now, they will not come.
    fn lost(self: *const Jobs, job: *const Job) [2][]const u8 {
        var models = job.models();
        for (self.list.items) |other| {
            if (other == job or other.stopped) continue;
            for (&models) |*model| for (other.models()) |theirs| {
                if (theirs.len > 0 and samePath(model.*, theirs)) model.* = "";
            };
        }
        return models;
    }

    /// `report`'s line for the agent's next answer, with who stands in the scene
    /// without the model `job` was to make.
    fn announce(self: *Jobs, session: *const Session, job: *const Job, report: api.BlenderJob) void {
        var arena_state: std.heap.ArenaAllocator = .init(session.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const line = blender_news.line(arena, report) catch return;
        const left = stage_spawn.leftWithout(session, arena, &self.lost(job)) catch "";
        const whole = if (left.len > 0) std.mem.concat(arena, u8, &.{ line, " ", left }) catch line else line;
        log.info("{s}", .{whole});
        self.news.add(whole);
    }

    /// The jobs for `blender_status`: the ended ones that were told, then those
    /// that wait or work; or the one called `only` (0: all). `scratch`'s strings.
    pub fn describe(self: *const Jobs, scratch: Allocator, io: std.Io, only: u32) error{OutOfMemory}![]const api.BlenderJob {
        var all: std.ArrayList(api.BlenderJob) = .empty;
        try all.ensureTotalCapacity(scratch, self.reports.list.items.len + self.list.items.len);
        for (self.reports.list.items) |*report| {
            if (only == 0 or report.job.id == only) all.appendAssumeCapacity(try blender_news.copy(scratch, report.job));
        }
        for (self.list.items) |job| {
            if (job.stopped or (only != 0 and job.id != only)) continue;
            all.appendAssumeCapacity(try blender_news.copy(scratch, .{
                .id = job.id,
                .what = job.what,
                .file = job.file,
                .asset_path = job.asset,
                .to = job.to,
                .state = if (job.started == null) .waiting else .working,
                .milliseconds = job.milliseconds(io),
            }));
        }
        return all.items;
    }

    // ─── the calls ───────────────────────────────────────────────────────

    /// Owner thread, from the mailbox, before anyone else has the call: one that
    /// needs a file a job is still writing waits here for it (true).
    fn hold(self: *Jobs, session: *Session, request: *Request) bool {
        if (!self.background() or !self.holds(session, request)) return false;
        // Not even room to wait: it runs now, on what is there.
        self.held.append(session.allocator, request) catch return false;
        return true;
    }

    /// Owner thread, from the mailbox: a Blender call becomes a job (true: it is
    /// answered later, or was answered at once). False leaves it to run in line.
    fn take(self: *Jobs, session: *Session, request: *Request) bool {
        if (!self.background()) return false;
        switch (request.call) {
            .blender_run => |*call| self.askRun(session, request, call),
            .blender_render => |*call| self.ask(session, request, .render, call),
            .blender_export => |*call| self.ask(session, request, .export_gltf, call),
            .art_check => |*call| self.ask(session, request, .check, call),
            else => return false,
        }
        self.startNext(session);
        return true;
    }

    /// Whether `request` needs what a job is still writing.
    fn holds(self: *const Jobs, session: *const Session, request: *const Request) bool {
        if (self.list.items.len == 0) return false;
        // A job that goes on without its call takes its place in the list.
        if (request.call == .blender_run and !request.call.blender_run.request.wait) return false;
        if (request.call == .blender_status) {
            const asked = request.call.blender_status.request;
            if (asked.wait and asked.job != 0) return self.works(asked.job);
        }
        const reach = blender_wait.reach(&request.call);
        if (reach == .nothing) return false;
        for (self.list.items) |job| {
            if (job.stopped) continue;
            if (reach == .project and job.from == .agent) return true;
            if (job.kind == .render or job.kind == .check) continue;
            const wears = blender_wait.onlyWears(&request.call);
            if (!wears and blender_wait.names(&request.call, job.file)) return true;
            for (job.models()) |model| {
                if (!wears and blender_wait.names(&request.call, model)) return true;
                if (reach == .world and blender_wait.worldUses(session, model)) return true;
            }
        }
        return false;
    }

    /// Whether the job `id` waits or works.
    fn works(self: *const Jobs, id: u32) bool {
        for (self.list.items) |job| if (job.id == id and !job.stopped) return true;
        return false;
    }

    /// Put the held calls whose files are there back in the queue, in order.
    fn release(self: *Jobs, session: *Session) void {
        self.left = false;
        var kept: usize = 0;
        var free: std.ArrayList(*Request) = .empty;
        defer free.deinit(session.allocator);
        for (self.held.items) |request| {
            if (self.holds(session, request) or !roomFor(&free, session.allocator)) {
                self.held.items[kept] = request;
                kept += 1;
            } else free.appendAssumeCapacity(request);
        }
        self.held.shrinkRetainingCapacity(kept);
        session.mailbox.requeue(free.items);
    }

    /// A stage or a script. With `wait` its call waits for the end; without, it
    /// is answered now, and what the job answers with is kept here.
    fn askRun(self: *Jobs, session: *Session, request: *Request, call: anytype) void {
        var result: api.BlenderRunResult = .{ .arena = api.newArena(call.allocator) catch return refuse(session, request, call, error.OutOfMemory), .stage = call.request.stage };
        const planned = blender_ops.planRun(session, result.arena.allocator(), call.request, &result) catch |err| {
            result.deinit();
            return refuse(session, request, call, err);
        };
        const launch = planned orelse {
            call.result = result;
            return session.mailbox.answer(request);
        };
        if (call.request.spawn_json.len > 0) {
            // In the scene now, before Blender has started: a row it cannot take
            // is answered here, and nothing is started.
            const stood = stage_spawn.stand(session, result.arena.allocator(), call.request, result.asset_path) catch |err| {
                result.deinit();
                return refuse(session, request, call, err);
            };
            if (stood.refused.len > 0) {
                result.refused = stood.refused;
                call.result = result;
                return session.mailbox.answer(request);
            }
            result.spawned = stood.entities;
            result.spawn_note = stood.note;
        }
        const what = if (result.stage.len > 0) result.stage else script_name;
        if (call.request.wait) {
            _ = self.add(session, .{ .kind = .run, .what = what, .file = result.file, .asset = result.asset_path, .to = result.to, .saves = call.request.save, .request = request, .answer = .{ .run = result }, .launch = launch }) catch {
                result.deinit();
                return refuse(session, request, call, error.OutOfMemory);
            };
            return;
        }
        var kept = keptAnswer(session.allocator, &result) catch {
            result.deinit();
            return refuse(session, request, call, error.OutOfMemory);
        };
        const job = self.add(session, .{ .kind = .run, .what = what, .file = result.file, .asset = result.asset_path, .to = result.to, .saves = call.request.save, .answer = .{ .run = kept }, .launch = launch }) catch {
            kept.deinit();
            result.deinit();
            return refuse(session, request, call, error.OutOfMemory);
        };
        result.ok = true;
        result.started = true;
        result.job = job.id;
        call.result = result;
        session.mailbox.answer(request);
    }

    /// A render, an export or a check: its call waits for the end.
    fn ask(self: *Jobs, session: *Session, request: *Request, comptime kind: Kind, call: anytype) void {
        const arena = api.newArena(call.allocator) catch return refuse(session, request, call, error.OutOfMemory);
        var answer: Answer = switch (kind) {
            .run => comptime unreachable,
            .render => .{ .render = .{ .arena = arena } },
            .export_gltf => .{ .export_gltf = .{ .arena = arena } },
            .check => .{ .check = .{ .arena = arena, .kind = call.kind } },
        };
        const result = &@field(answer, @tagName(kind));
        const scratch = arena.allocator();
        const planned = switch (kind) {
            .run => comptime unreachable,
            .render => blender_ops.planRender(session, scratch, call.request, result),
            .export_gltf => blender_ops.planExport(session, scratch, call.request, result),
            .check => art_ops.planCheck(session, scratch, call.request, result),
        } catch |err| {
            answer.deinit();
            return refuse(session, request, call, err);
        };
        // Refused before Blender: answered now.
        const launch = planned orelse {
            call.result = result.*;
            return session.mailbox.answer(request);
        };
        const what = switch (kind) {
            .run => comptime unreachable,
            .render => "render",
            .export_gltf => "export",
            .check => "check",
        };
        _ = self.add(session, .{ .kind = kind, .what = what, .file = call.request.file, .asset = if (kind == .export_gltf) result.asset_path else "", .request = request, .answer = answer, .launch = launch }) catch {
            answer.deinit();
            return refuse(session, request, call, error.OutOfMemory);
        };
    }

    const New = struct {
        kind: Kind,
        from: From = .agent,
        what: []const u8,
        file: []const u8,
        asset: []const u8 = "",
        to: []const u8 = "",
        saves: bool = false,
        request: ?*Request = null,
        answer: ?Answer = null,
        /// Null: planned when its turn comes (the watcher's export).
        launch: ?blender_ops.Launch = null,
    };

    /// `new` at the end of the list; its answer is the job's from then on.
    fn add(self: *Jobs, session: *Session, new: New) error{OutOfMemory}!*Job {
        const allocator = session.allocator;
        try self.list.ensureUnusedCapacity(allocator, 1);
        const work = if (new.launch) |launch| try Work.create(launch, &session.mailbox) else null;
        errdefer if (work) |made| made.destroy();
        const what = try allocator.dupe(u8, new.what);
        errdefer allocator.free(what);
        const file = try allocator.dupe(u8, new.file);
        errdefer allocator.free(file);
        std.mem.replaceScalar(u8, file, '\\', '/');
        const asset = try allocator.dupe(u8, new.asset);
        errdefer allocator.free(asset);
        const to = try allocator.dupe(u8, if (samePath(new.to, new.asset)) "" else new.to);
        errdefer allocator.free(to);
        const job = try allocator.create(Job);
        errdefer allocator.destroy(job);
        job.* = .{
            .id = self.next_id,
            .kind = new.kind,
            .from = new.from,
            .what = what,
            .file = file,
            .asset = asset,
            .to = to,
            .window = if (new.launch) |launch| launch.window != null else false,
            .saves = new.saves,
            .follows = &.{},
            .request = new.request,
            .answer = new.answer,
            .work = work,
        };
        var follows: std.ArrayList(u32) = .empty;
        defer follows.deinit(allocator);
        for (self.list.items) |before| if (job.mustFollow(before)) try follows.append(allocator, before.id);
        job.follows = try follows.toOwnedSlice(allocator);
        self.next_id +%= 1;
        self.list.appendAssumeCapacity(job);
        expect(session, job);
        return job;
    }

    /// A model `job` writes is not on disk yet: the renderer draws a plain box
    /// of about its size for it, and calls it no missing file.
    fn expect(session: *Session, job: *Job) void {
        const renderer = session.renderer orelse return;
        var arena_state: std.heap.ArenaAllocator = .init(session.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const params = if (job.work) |work| work.launch.job.params_json else "{}";
        for (job.models(), &job.expected) |model, *expected| {
            if (model.len == 0) continue;
            const absolute = session.project.resolve(arena, model) catch continue;
            if (discover.isFile(session.io, absolute)) continue;
            renderer.expectAsset(model, stage_box.of(arena, job.what, params));
            expected.* = true;
        }
    }

    /// `job` leaves the list: its models are there and are brought in, or will
    /// not come. Either way they are read as any other file from now on.
    fn comesOrNot(session: *Session, job: *const Job) void {
        const renderer = session.renderer orelse return;
        for (job.models(), job.expected) |model, expected| if (expected) renderer.invalidateAsset(model);
    }

    // ─── the watcher's exports ───────────────────────────────────────────

    /// A `.blend` that exports was saved (`art_ops.onArtChanged`): it waits its
    /// turn, once however often it is saved before that.
    pub fn artChanged(self: *Jobs, session: *Session, path: []const u8) void {
        for (self.list.items) |job| {
            if (!samePath(job.file, path)) continue;
            // It saves the file itself, and looks at it again when it is done.
            if (job.kind == .run and job.saves and job.started != null) return;
            if (job.from == .watcher and job.started == null) return;
        }
        if (self.isExported(session, path)) return;
        var arena_state: std.heap.ArenaAllocator = .init(session.allocator);
        defer arena_state.deinit();
        const target = blender_ops.exportTarget(session, arena_state.allocator(), path);
        _ = self.add(session, .{ .kind = .export_gltf, .from = .watcher, .what = "export", .file = path, .asset = target }) catch
            return log.warn("art {s}: not exported (out of memory)", .{path});
        self.untold = true;
        if (self.background()) self.startNext(session);
    }

    /// Whether `path` is on disk as it was when its `.glb` was last made from it.
    fn isExported(self: *const Jobs, session: *Session, path: []const u8) bool {
        const known = self.exported.get(path) orelse return false;
        const absolute = session.project.resolve(session.allocator, path) catch return false;
        defer session.allocator.free(absolute);
        const now = Stamp.of(session.io, absolute) orelse return false;
        return std.meta.eql(known, now);
    }

    fn noteExported(self: *Jobs, session: *Session, path: []const u8, from: Stamp) void {
        if (self.exported.getPtr(path)) |known| {
            known.* = from;
            return;
        }
        const name = session.allocator.dupe(u8, path) catch return;
        self.exported.put(session.allocator, name, from) catch session.allocator.free(name);
    }

    /// The exports that wait or run, on disk: closed or crashed before they are
    /// done, they are made the next time the project opens.
    fn keepUnexported(self: *Jobs, session: *Session) void {
        self.untold = false;
        var arena_state: std.heap.ArenaAllocator = .init(session.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const absolute = session.project.resolveForWrite(arena, unexported_file) catch return;
        var paths: std.ArrayList([]const u8) = .empty;
        for (self.list.items) |job| if (job.from == .watcher) paths.append(arena, job.file) catch return;
        if (paths.items.len == 0) {
            std.Io.Dir.cwd().deleteFile(session.io, absolute) catch {};
            return;
        }
        const text = std.json.Stringify.valueAlloc(arena, paths.items, .{}) catch return;
        std.Io.Dir.cwd().createDirPath(session.io, std.fs.path.dirname(absolute).?) catch {};
        std.Io.Dir.cwd().writeFile(session.io, .{ .sub_path = absolute, .data = text }) catch |err|
            log.warn("blender: the exports under way are not remembered ({s})", .{@errorName(err)});
    }

    /// The exports the last session did not get to.
    fn resumeExports(self: *Jobs, session: *Session) void {
        if (!blender_ops.exportsOnSave(session)) return;
        self.resumed = true;
        var arena_state: std.heap.ArenaAllocator = .init(session.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const text = session.project.readFile(arena, unexported_file, 1 << 20) catch return;
        const paths = std.json.parseFromSliceLeaky([]const []const u8, arena, text, .{}) catch return;
        for (paths) |path| {
            if (!session.project.exists(path)) continue;
            log.info("art {s}: exported now, the last session closed before it was", .{path});
            art_ops.onArtChanged(session, path, .modified);
        }
        self.untold = true;
    }

    // ─── waiting for them, and ending them ───────────────────────────────

    /// Owner thread, for a call run in line: wait until no job works on `file`.
    pub fn finishFor(self: *Jobs, session: *Session, file: []const u8) void {
        while (self.busyWith(file)) self.stepAndRest(session);
    }

    fn busyWith(self: *const Jobs, file: []const u8) bool {
        for (self.list.items) |job| if (samePath(job.file, file)) return true;
        return false;
    }

    /// Owner thread: wait until every job is done.
    pub fn finishAll(self: *Jobs, session: *Session) void {
        while (self.list.items.len > 0) self.stepAndRest(session);
    }

    fn stepAndRest(self: *Jobs, session: *Session) void {
        self.step(session);
        if (self.list.items.len > 0) std.Io.sleep(session.io, .fromMilliseconds(2), .awake) catch {};
    }

    /// How many of the agent's jobs wait or work.
    pub fn agentCount(self: *const Jobs) usize {
        var count: usize = 0;
        for (self.list.items) |job| {
            if (job.from == .agent and !job.stopped) count += 1;
        }
        return count;
    }

    /// Owner thread: **end the agent's jobs** (its turn was stopped, or the
    /// agent is gone): those that wait never start, the Blenders under way are
    /// killed, and every call that waits is failed, a held one before it ran.
    /// The person's exports go on. The agent's next answer says so, a line a
    /// job. Answers how many it ended.
    pub fn stop(self: *Jobs, session: *Session) usize {
        for (self.held.items) |request| session.mailbox.fail(request);
        self.held.clearRetainingCapacity();
        var ended: usize = 0;
        var index: usize = 0;
        while (index < self.list.items.len) {
            const job = self.list.items[index];
            if (job.from != .agent or job.stopped) {
                index += 1;
                continue;
            }
            ended += 1;
            const report: api.BlenderJob = .{ .id = job.id, .what = job.what, .file = job.file, .state = .stopped, .milliseconds = job.milliseconds(session.io) };
            if (job.request == null) self.reports.add(session.allocator, report);
            self.announce(session, job, report);
            job.stopped = true;
            failCall(session, job);
            const work = job.work.?;
            if (job.started == null) {
                work.destroy();
                _ = self.list.orderedRemove(index);
                comesOrNot(session, job);
                job.destroy(session);
                continue;
            }
            // Killed, it is out of the list in a moment. In the person's own
            // Blender window it is not ours to end: it stays here until it is
            // done, so nothing else writes its file meanwhile, and nobody reads
            // what it came to.
            work.handle.end();
            index += 1;
        }
        return ended;
    }

    /// Fail the call that waits for `job`, if one does. What was made for it is
    /// in the caller's memory, so that goes first.
    fn failCall(session: *Session, job: *Job) void {
        const request = job.request orelse return;
        if (job.answer) |*answer| answer.deinit();
        job.answer = null;
        job.request = null;
        session.mailbox.fail(request);
    }

    /// The agent's hand is off the files `job` wrote.
    fn closeWindows(session: *Session, job: *const Job) void {
        const at = nowMs(session.io);
        for (job.windows) |window| if (window != 0) session.edit_trail.agentEnd(window, at);
    }

    /// Owner thread (`Mailbox.close`, `deinit`): the session closes. Every
    /// Blender is ended, every call that waits is failed.
    pub fn abandon(self: *Jobs, session: *Session) void {
        _ = self.stop(session);
        self.keepUnexported(session);
        for (self.list.items) |job| {
            job.stopped = true;
            if (job.work) |work| work.handle.end();
        }
        const deadline = std.Io.Clock.awake.now(session.io).toMilliseconds() + closing_ms;
        for (self.list.items) |job| {
            defer job.destroy(session);
            closeWindows(session, job);
            const work = job.work orelse continue;
            if (job.started != null) {
                while (!work.done() and std.Io.Clock.awake.now(session.io).toMilliseconds() < deadline) std.Io.sleep(session.io, .fromMilliseconds(1), .awake) catch break;
                // Still at it: its thread frees it when it is done.
                if (work.letGo()) continue;
                work.join();
            }
            work.destroy();
        }
        self.list.clearRetainingCapacity();
    }

    pub fn deinit(self: *Jobs, session: *Session) void {
        self.abandon(session);
        self.list.deinit(session.allocator);
        self.held.deinit(session.allocator);
        self.reports.deinit(session.allocator);
        var names = self.exported.keyIterator();
        while (names.next()) |name| session.allocator.free(name.*);
        self.exported.deinit(session.allocator);
        if (self.seats_folder) |folder| session.allocator.free(folder);
        self.* = .{};
    }
};

/// Jobs at once on a machine with this many threads: one is the frame's.
pub fn atOnce(thread_count: usize) u32 {
    return @intCast(std.math.clamp(thread_count -| 1, 1, most_at_once));
}

/// Whether one more Blender fits in `free` bytes while `settling` others have
/// not yet taken what they will.
pub fn fits(free: u64, settling: u32) bool {
    return free >= spare_bytes + (@as(u64, settling) + 1) * job_bytes;
}

fn threads() usize {
    if (comptime builtin.single_threaded) return 1;
    return std.Thread.getCpuCount() catch 2;
}

fn roomFor(list: *std.ArrayList(*Request), allocator: Allocator) bool {
    list.ensureUnusedCapacity(allocator, 1) catch return false;
    return true;
}

/// Wall-clock milliseconds, as the edit trail measures them.
fn nowMs(io: std.Io) i64 {
    return std.Io.Timestamp.now(io, .real).toMilliseconds();
}

/// What a job answered at its start will answer with, in the session's memory:
/// its call's own is gone by then.
fn keptAnswer(allocator: Allocator, first: *const api.BlenderRunResult) error{OutOfMemory}!api.BlenderRunResult {
    var kept: api.BlenderRunResult = .{ .arena = try api.newArena(allocator) };
    errdefer kept.deinit();
    const own = kept.arena.allocator();
    kept.stage = try own.dupe(u8, first.stage);
    kept.file = try own.dupe(u8, first.file);
    kept.asset_path = try own.dupe(u8, first.asset_path);
    kept.to = try own.dupe(u8, first.to);
    kept.script_path = try own.dupe(u8, first.script_path);
    return kept;
}

/// Answer `request` with an error before any job.
fn refuse(session: *Session, request: *Request, call: anytype, err: api.Error) void {
    call.result = err;
    session.mailbox.answer(request);
}

/// The answer from what Blender did (`blender_ops.finish*`), or why it did not run.
fn finish(session: *Session, job: *const Job, answer: *Answer) api.Error!void {
    const work = job.work.?;
    if (work.failure) |err| {
        log.err("blender {s}: {s}", .{ job.what, @errorName(err) });
        return if (err == error.OutOfMemory) error.OutOfMemory else error.IoFailed;
    }
    const outcome = work.outcome;
    switch (answer.*) {
        .run => |*result| try blender_ops.finishRun(session, result, outcome),
        .render => |*result| try blender_ops.finishRender(session, result, job.request.?.call.blender_render.request, outcome),
        .export_gltf => |*result| try blender_ops.finishExport(session, result, job.file, outcome),
        .check => |*result| try art_ops.finishCheck(result, job.request.?.call.art_check.request, outcome),
    }
}

/// `answer` (or `failure`) to the call that waited.
fn handOver(session: *Session, request: *Request, answer: Answer, failure: ?api.Error) void {
    switch (answer) {
        .run => |result| request.call.blender_run.result = failure orelse result,
        .render => |result| request.call.blender_render.result = failure orelse result,
        .export_gltf => |result| request.call.blender_export.result = failure orelse result,
        .check => |result| request.call.art_check.result = failure orelse result,
    }
    session.mailbox.answer(request);
}

// ─── the Session's hooks ─────────────────────────────────────────────────

/// From `Session.pump` (`frame` true: a host that pumps once a frame, from then
/// on Blender runs beside it) and `Session.pumpBlocking` (false: a host that
/// says so itself, `Jobs.host_steps`).
pub fn step(session: *Session, frame: bool) void {
    const jobs = &session.blender_jobs;
    if (frame) jobs.host_steps = true;
    jobs.step(session);
}

/// `News.take` for the MCP server's `job_note` (`mcp/tools.zig` →
/// `AnswerNote`), whose `ctx` is `&session.blender_jobs.news`. Any thread.
pub fn takeNews(ctx: *anyopaque, arena: Allocator) error{OutOfMemory}!?[]const u8 {
    const news: *blender_news.News = @ptrCast(@alignCast(ctx));
    return news.take(arena);
}

/// What `Session.open` installs on its mailbox: a call that needs what Blender
/// is still writing waits here before anyone takes it, a merge or a test run
/// too. The rest goes on to `path_trace_background.zig`, which hands on in turn, down
/// to `deferrer`.
pub fn waitingDeferrer(session: *Session) Mailbox.Deferrer {
    return .{ .ctx = session, .take = takeWaiting, .close = closeWaiting };
}

fn takeWaiting(ctx: *anyopaque, request: *Request) bool {
    const session: *Session = @ptrCast(@alignCast(ctx));
    if (session.blender_jobs.hold(session, request)) return true;
    const next = path_trace_background.deferrer(session);
    return next.take(next.ctx, request);
}

fn closeWaiting(ctx: *anyopaque) void {
    const session: *Session = @ptrCast(@alignCast(ctx));
    const next = path_trace_background.deferrer(session);
    next.close(next.ctx);
}

/// The end of that chain (`lane_background.zig` hands on to it): Blender's own calls.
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
    _ = @import("blender_wait.zig");
    _ = @import("blender_news.zig");
}
