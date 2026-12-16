//! **Tripo's network steps in the background** (D44 → 3; docs/ASSETS.md →
//! "Tripo"): an upload of a 20 MB sheet, the task's creation, every poll and
//! the download each take as long as the network does, and a generation takes
//! minutes, so in the editor none of them may hold the frame.
//!
//! - A **leg** (`Leg`) is one go at the network: `send` (the balance, each
//!   picture's upload, the task's creation), `poll` (one look at the task) or
//!   `download` (the task, its model and Tripo's picture of it). It touches no
//!   Session and no World: what it needs is copied in, what it got is its
//!   `outcome`, and it runs on its own thread with its own `Io` (the
//!   Session's is single-caller). The spawn sits behind a comptime branch, so
//!   a single-threaded build (the browser game) never analyses it.
//! - A **job** (`Job`) is one Tripo job as the editor follows it. The
//!   Session's thread steps the jobs once a frame (`Jobs.step`, from the chat
//!   pane): a finished leg is folded in there (`tripo_ops` writes `job.json`,
//!   the model and the checkpoint, exactly as the op does in line), and the
//!   next leg starts when it is due: a poll at Tripo's pace (3 s growing to
//!   20 s, by the session's clock), a download when one was asked for.
//! - **Without a host that steps them** (`Jobs.host_steps` false: the CLI,
//!   `zigame mcp`, a test) each op runs its one leg in line and waits for it,
//!   saying each step on `tripo_host.progress`: the answers are what they were.
//!
//! The chat's Tripo card (`editor/tripo_card.zig`) draws `Jobs.list` and
//! offers Cancel; the agent's next turn is told what came to rest
//! (`Jobs.writeNews`, in the turn's context block).
const std = @import("std");
const builtin = @import("builtin");
const api = @import("api.zig");
const ops_mod = @import("ops.zig");
const update = @import("../package/update.zig");
const tripo = @import("../tripo/mod.zig");
const tripo_ops = @import("tripo_ops.zig");
const log = @import("../util/log.zig").scoped(.assets);

const client = tripo.client;
const presets = tripo.presets;
const check = tripo.check;
const job_mod = tripo.job;

const Allocator = std.mem.Allocator;
const Session = ops_mod.Session;

/// Where a job is, for the card, the answers and the agent's next turn.
pub const Phase = enum {
    /// The pictures go up and the task is created: the paid step, approved.
    sending,
    /// Tripo is making it; zigame looks at Tripo's pace.
    generating,
    /// Tripo made the model: `tripo_download` brings it in.
    ready,
    /// Tripo ended it without a model: `tripo_download` records why.
    ended,
    downloading,
    /// The model and Tripo's picture of it are in the job's folder.
    downloaded,
    /// It ended without a model, and `job.json` says why.
    recorded,
    /// A call was refused (`last.refused` says why): nothing more is asked.
    refused,
    /// Not finished after `job.timeout_seconds`: Tripo may still finish it.
    timed_out,
    /// The person cancelled it on the card: nothing more is asked.
    cancelled,

    /// A step runs, or is due.
    pub fn busy(self: Phase) bool {
        return switch (self) {
            .sending, .generating, .downloading => true,
            else => false,
        };
    }
};

/// No thread type in a single-threaded build (the browser game): nothing
/// there may reach a spawn (src/CLAUDE.md).
const LegThread = if (builtin.single_threaded) void else std.Thread;

/// How long Tripo may take before a job is "not finished in time".
pub const timeout_seconds = job_mod.timeout_seconds;

/// The first look at a task, after it was created (the in-line op's pace).
pub const first_poll_seconds: i64 = 3;

// ─── one go at the network ───────────────────────────────────────────────

/// **One go at the network**, on any thread: everything it reads is its own
/// (the pictures of a `send` are its job's, and a `send` is always waited
/// for), and nothing it does touches the Session.
pub const Leg = struct {
    allocator: Allocator,
    arena_state: std.heap.ArenaAllocator,
    kind: Kind,
    /// A test's fake; null is the leg's own `update.HttpFetcher`.
    fetcher: ?update.Fetcher,
    /// The person's key, for this leg only; wiped when it is freed.
    key: []u8,
    base_url: []const u8,
    budget_ms: u32,
    max_download_bytes: u64,
    /// `send`: what goes, in Tripo's order.
    pictures: []const check.Picture,
    input: presets.Input,
    options: presets.Options,
    /// `poll`, `download`.
    task_id: []const u8,
    /// In line only: where each step is said (the CLI's terminal).
    progress: ?*std.Io.Writer,

    /// Set by the owner thread (a Cancel): a `send` stops before its next call, so
    /// once it is set no task is created.
    cancel: std.atomic.Value(bool) = .init(false),
    /// `send`: the pictures uploaded so far (the card's "1 of 4").
    uploaded: std.atomic.Value(u32) = .init(0),
    state: std.atomic.Value(State) = .init(.running),
    thread: ?LegThread = null,

    /// What it got: read by the owner thread once `done`.
    outcome: Outcome = .pending,
    /// `send`: the account's credits before the task.
    balance: ?f64 = null,
    /// Test seam: let `letGo` detach even when a fake `fetcher` is set.
    allow_abandon_in_test: bool = false,

    pub const Kind = enum { send, poll, download };

    pub const State = enum(u8) {
        running,
        done,
        /// The session let go of it while it ran (closing): the leg frees
        /// itself when its call ends, and nobody folds it.
        abandoned,
    };

    pub const Outcome = union(enum) {
        pending,
        /// Why it stopped, in the sentence the op answers.
        refused: []const u8,
        /// `send`: stopped by a Cancel before the task was created.
        cancelled,
        sent: Sent,
        /// `poll`; a `download` of a task that has not succeeded.
        task: client.Task,
        downloaded: Downloaded,
    };

    pub const Sent = struct {
        task_id: []const u8,
        /// Each picture's file token, in `pictures`' order.
        tokens: []const []const u8,
    };

    pub const Downloaded = struct {
        task: client.Task,
        model: []const u8,
        /// "glb" or "fbx".
        model_kind: []const u8,
        preview: []const u8 = "",
        /// "webp", "png" or "jpg"; "" when no picture was kept.
        preview_kind: []const u8 = "",
        warnings: []const []const u8 = &.{},
    };

    pub const Inputs = struct {
        kind: Kind,
        fetcher: ?update.Fetcher,
        key: []const u8,
        base_url: []const u8,
        budget_ms: u32,
        max_download_bytes: u64,
        task_id: []const u8 = "",
        pictures: []const check.Picture = &.{},
        input: presets.Input = .image,
        options: presets.Options = .{ .model = "" },
        progress: ?*std.Io.Writer = null,
    };

    pub fn create(allocator: Allocator, inputs: Inputs) error{OutOfMemory}!*Leg {
        _ = allocator;
        const backing = std.heap.page_allocator;
        const self = try backing.create(Leg);
        errdefer backing.destroy(self);
        self.* = .{
            .allocator = backing,
            .arena_state = .init(backing),
            .kind = inputs.kind,
            .fetcher = inputs.fetcher,
            .key = &.{},
            .base_url = "",
            .budget_ms = inputs.budget_ms,
            .max_download_bytes = inputs.max_download_bytes,
            .pictures = inputs.pictures,
            .input = inputs.input,
            .options = inputs.options,
            .task_id = "",
            .progress = inputs.progress,
        };
        errdefer self.arena_state.deinit();
        const arena = self.arena_state.allocator();
        self.key = try arena.dupe(u8, inputs.key);
        self.base_url = try arena.dupe(u8, inputs.base_url);
        self.task_id = try arena.dupe(u8, inputs.task_id);
        return self;
    }

    /// Free it, the key wiped first. Its thread is joined or let go.
    pub fn destroy(self: *Leg) void {
        std.crypto.secureZero(u8, self.key);
        const allocator = self.allocator;
        self.arena_state.deinit();
        allocator.destroy(self);
    }

    /// Run it on this thread, to the end.
    pub fn runInline(self: *Leg) void {
        self.outcome = self.work();
        self.state.store(.done, .release);
    }

    /// Run it on its own thread; a person folds it once `done`. A
    /// single-threaded build (the browser game) runs it in line.
    pub fn start(self: *Leg) void {
        if (comptime builtin.single_threaded) {
            self.runInline();
        } else {
            self.thread = std.Thread.spawn(.{}, threadMain, .{self}) catch |err| {
                log.warn("tripo: no thread for the step ({s}); it runs in line", .{@errorName(err)});
                return self.runInline();
            };
        }
    }

    fn threadMain(self: *Leg) void {
        self.outcome = self.work();
        if (self.state.cmpxchgStrong(.running, .done, .acq_rel, .acquire) != null) {
            // Abandoned by a closing session: nobody folds it.
            self.destroy();
        }
    }

    pub fn done(self: *Leg) bool {
        return self.state.load(.acquire) == .done;
    }

    /// The session closes while a poll or a download on the real network
    /// runs: it finishes on its own thread and frees itself. False (wait
    /// for it) for a send, whose task must be recorded, for a test's fake,
    /// and for a leg that already finished.
    pub fn letGo(self: *Leg) bool {
        if (comptime builtin.single_threaded) {
            return false;
        } else {
            if (self.kind == .send or (self.fetcher != null and !self.allow_abandon_in_test)) return false;
            const thread = self.thread orelse return false;
            if (self.state.cmpxchgStrong(.running, .abandoned, .acq_rel, .acquire) != null) return false;
            thread.detach();
            return true;
        }
    }

    /// Wait for its thread (a no-op for a leg run in line).
    pub fn join(self: *Leg) void {
        if (comptime !builtin.single_threaded) {
            if (self.thread) |thread| thread.join();
            self.thread = null;
        }
    }

    fn work(self: *Leg) Outcome {
        return self.workOrFail() catch .{ .refused = "zigame ran out of memory talking to Tripo: try again" };
    }

    fn workOrFail(self: *Leg) error{OutOfMemory}!Outcome {
        const arena = self.arena_state.allocator();
        var line: Line = .{};
        defer line.deinit();
        const fetcher = line.open(self.fetcher, self.budget_ms) orelse return .{ .refused = tripo_ops.no_fetcher_sentence };
        const tripo_client: client.Client = .{ .arena = arena, .fetcher = fetcher, .key = self.key, .base_url = self.base_url };
        return switch (self.kind) {
            .send => self.send(arena, tripo_client),
            .poll => switch (try tripo_client.task(self.task_id)) {
                .ok => |task| .{ .task = task },
                .failed => |failure| .{ .refused = failure.sentence },
            },
            .download => self.download(arena, tripo_client, fetcher),
        };
    }

    fn send(self: *Leg, arena: Allocator, tripo_client: client.Client) error{OutOfMemory}!Outcome {
        if (self.cancel.load(.acquire)) return .cancelled;
        const balance = switch (try tripo_client.balance()) {
            .ok => |value| value,
            .failed => |failure| return .{ .refused = failure.sentence },
        };
        self.balance = balance.balance;
        const tokens = try arena.alloc([]const u8, self.pictures.len);
        var views = try arena.alloc(client.ViewToken, self.pictures.len);
        for (self.pictures, tokens, views, 1..) |picture, *token, *view, count| {
            if (self.cancel.load(.acquire)) return .cancelled;
            self.say("  uploading {s} ({d} of {d})\n", .{ picture.path, count, self.pictures.len });
            const media = client.mediaType(picture.path) orelse "image/png";
            token.* = switch (try tripo_client.upload(std.fs.path.basename(picture.path), media, picture.bytes)) {
                .ok => |value| value,
                .failed => |failure| return .{ .refused = try std.fmt.allocPrint(arena, "{s} (uploading {s}; nothing was generated and nothing spent)", .{ failure.sentence, picture.path }) },
            };
            view.* = .{ .view = std.meta.stringToEnum(presets.View, picture.label) orelse .front, .token = token.* };
            _ = self.uploaded.fetchAdd(1, .release);
        }
        if (self.input == .image) views = views[0..1];
        // The last moment a Cancel spends nothing.
        if (self.cancel.load(.acquire)) return .cancelled;
        self.say("  creating the task\n", .{});
        const task_id = switch (try tripo_client.createTask(self.input, views, self.options)) {
            .ok => |value| value,
            .failed => |failure| return .{ .refused = failure.sentence },
        };
        if (!client.validId(task_id)) return .{ .refused = "Tripo answered a task id that is not one: nothing was recorded" };
        return .{ .sent = .{ .task_id = task_id, .tokens = tokens } };
    }

    fn download(self: *Leg, arena: Allocator, tripo_client: client.Client, fetcher: update.Fetcher) error{OutOfMemory}!Outcome {
        const task = switch (try tripo_client.task(self.task_id)) {
            .ok => |value| value,
            .failed => |failure| return .{ .refused = failure.sentence },
        };
        // Unfinished, or ended without a model: the fold says which.
        if (task.status != .success) return .{ .task = task };
        if (!std.mem.startsWith(u8, task.model_url, "https://")) return .{ .refused = "Tripo answered a model address that is not https://: nothing was downloaded" };
        self.say("  downloading the model\n", .{});
        const model = switch (try self.fetchFile(arena, fetcher, task.model_url, "the model")) {
            .ok => |bytes| bytes,
            .failed => |sentence| return .{ .refused = sentence },
        };
        const kind = tripo_ops.modelExtension(model) orelse return .{ .refused = "Tripo's model is not a GLB or FBX file zigame recognises: nothing was kept" };
        var got: Downloaded = .{ .task = task, .model = model, .model_kind = kind };
        var warnings: std.ArrayList([]const u8) = .empty;
        if (std.mem.startsWith(u8, task.preview_url, "https://")) {
            self.say("  downloading Tripo's picture of it\n", .{});
            switch (try self.fetchFile(arena, fetcher, task.preview_url, "Tripo's picture of the model")) {
                .ok => |bytes| if (tripo_ops.pictureExtension(bytes)) |extension| {
                    got.preview = bytes;
                    got.preview_kind = extension;
                } else try warnings.append(arena, "Tripo's picture of the model is not a WebP, PNG or JPEG: not kept"),
                .failed => |sentence| try warnings.append(arena, try std.fmt.allocPrint(arena, "{s}; the model itself was downloaded", .{sentence})),
            }
        }
        got.warnings = warnings.items;
        return .{ .downloaded = got };
    }

    const Fetched = union(enum) {
        ok: []const u8,
        failed: []const u8,
    };

    /// One file from Tripo's storage (no key goes with it), at most
    /// `max_download_bytes`.
    fn fetchFile(self: *Leg, arena: Allocator, fetcher: update.Fetcher, url: []const u8, what: []const u8) error{OutOfMemory}!Fetched {
        var body: std.Io.Writer.Allocating = .init(arena);
        var guard_buffer: [64 * 1024]u8 = undefined;
        const limit = self.max_download_bytes;
        var guard = update.Guarded.init(&body.writer, limit, &guard_buffer);
        fetcher.fetch(url, &guard.writer) catch |err| return .{ .failed = switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Timeout => try std.fmt.allocPrint(arena, "the download of {s} took too long: try tripo_download again", .{what}),
            error.WriteFailed => try std.fmt.allocPrint(arena, "{s} is larger than {d} MB: not kept", .{ what, limit >> 20 }),
            else => try std.fmt.allocPrint(arena, "could not download {s} from Tripo ({s}): try tripo_download again", .{ what, @errorName(err) }),
        } };
        guard.writer.flush() catch return .{ .failed = try std.fmt.allocPrint(arena, "{s} is larger than {d} MB: not kept", .{ what, limit >> 20 }) };
        return .{ .ok = body.written() };
    }

    fn say(self: *Leg, comptime format: []const u8, args: anytype) void {
        const out = self.progress orelse return;
        out.print(format, args) catch return;
        out.flush() catch {};
    }
};

/// The network for one leg: the fetcher a test set, else a real one with its
/// own threaded `Io`, so the call's time budget can race it on any thread.
const Line = struct {
    threaded: ?std.Io.Threaded = null,
    http: update.HttpFetcher = undefined,

    /// Null in a test build that set no fetcher: it never reaches the network.
    fn open(self: *Line, given: ?update.Fetcher, budget_ms: u32) ?update.Fetcher {
        if (given) |fetcher| return fetcher;
        if (builtin.is_test) return null;
        self.threaded = std.Io.Threaded.init(std.heap.page_allocator, .{});
        self.http = .{ .allocator = std.heap.page_allocator, .io = self.threaded.?.io(), .budget_ms = budget_ms, .user_agent = tripo_ops.user_agent };
        return self.http.fetcher();
    }

    fn deinit(self: *Line) void {
        if (self.threaded) |*live| live.deinit();
    }
};

// ─── the jobs a host follows ─────────────────────────────────────────────

/// One Tripo job as the editor follows it. Owned by `Jobs`; read by the card
/// on the Session's thread, between steps.
pub const Job = struct {
    allocator: Allocator,
    arena_state: std.heap.ArenaAllocator,
    /// Holds `record`, read again before each leg.
    record_arena: std.heap.ArenaAllocator,
    name: []const u8,
    phase: Phase,
    preset: []const u8 = "",
    expected_credits: u32 = 0,
    /// `tripo_generate`'s plan, kept until the task is recorded.
    send: ?tripo_ops.Send = null,
    /// Tripo has a task for it (`job.json` holds its id).
    has_task: bool = false,
    /// The record a poll or download folds into.
    record: ?job_mod.Job = null,
    leg: ?*Leg = null,
    /// The latest answer, as the op in line would give it. Owned.
    last: ?api.TripoJobResult = null,
    /// `generating`: when the next look is due (the session's clock).
    next_poll_at: i64 = 0,
    /// A download was asked for while Tripo still worked.
    download_wanted: bool = false,
    /// The person pressed Cancel: no further leg starts.
    cancel_requested: bool = false,
    /// The agent was told how it rests (`Jobs.writeNews`).
    told: bool = true,

    fn create(allocator: Allocator, name: []const u8, phase: Phase) error{OutOfMemory}!*Job {
        const self = try allocator.create(Job);
        errdefer allocator.destroy(self);
        self.* = .{ .allocator = allocator, .arena_state = .init(allocator), .record_arena = .init(allocator), .name = "", .phase = phase };
        self.name = self.arena_state.allocator().dupe(u8, name) catch |err| {
            self.arena_state.deinit();
            return err;
        };
        return self;
    }

    fn destroy(self: *Job) void {
        if (self.leg) |leg| {
            leg.join();
            leg.destroy();
        }
        if (self.last) |*answer| answer.deinit();
        self.record_arena.deinit();
        self.arena_state.deinit();
        self.allocator.destroy(self);
    }

    /// Pictures uploaded so far, while it is sent.
    pub fn uploaded(self: *const Job) u32 {
        const leg = self.leg orelse return if (self.has_task) self.pictureCount() else 0;
        return if (leg.kind == .send) leg.uploaded.load(.acquire) else 0;
    }

    pub fn pictureCount(self: *const Job) u32 {
        const send = self.send orelse return 0;
        return @intCast(send.pictures.len);
    }

    fn setLast(self: *Job, answer: api.TripoJobResult) void {
        if (self.last) |*old| old.deinit();
        self.last = answer;
    }

    /// Come to rest at `phase`: the agent's next turn hears of it.
    fn rest(self: *Job, phase: Phase) void {
        self.phase = phase;
        self.told = false;
    }
};

/// **The Tripo jobs the editor follows** (`Session.tripo_jobs`).
pub const Jobs = struct {
    /// A host steps the jobs once a frame (the editor's chat pane sets it):
    /// `tripo_generate`, `tripo_poll` and `tripo_download` then start or
    /// advance a job and answer at once. False (the CLI, `zigame mcp`, a
    /// test): each runs its step in line and waits for it.
    host_steps: bool = false,
    list: std.ArrayList(*Job) = .empty,

    /// Whether the ops answer at once. Never in a single-threaded build.
    pub fn background(self: *const Jobs) bool {
        return !builtin.single_threaded and self.host_steps;
    }

    pub fn find(self: *Jobs, name: []const u8) ?*Job {
        for (self.list.items) |job| {
            if (std.mem.eql(u8, job.name, name)) return job;
        }
        return null;
    }

    /// What the jobs not yet recorded in a `job.json` are expected to cost:
    /// the budget counts them before their file is written.
    pub fn heldCredits(self: *const Jobs) f64 {
        var held: f64 = 0;
        for (self.list.items) |job| {
            if (job.phase == .sending) held += @floatFromInt(job.expected_credits);
        }
        return held;
    }

    /// Owner thread, once a frame: fold every finished leg, start what is due.
    pub fn step(self: *Jobs, session: *Session) void {
        for (self.list.items) |job| {
            stepJob(session, job) catch |err| log.warn("tripo: job {s} not stepped ({s})", .{ job.name, @errorName(err) });
        }
    }

    /// `tripo_generate`, in the background: the send starts now.
    pub fn startSend(self: *Jobs, session: *Session, send: tripo_ops.Send, key: []const u8) error{OutOfMemory}!*Job {
        // One sent before under this name that never reached Tripo (refused,
        // or cancelled in time) makes way: it has no file.
        self.drop(send.name);
        const job = try Job.create(session.allocator, send.name, .sending);
        errdefer job.destroy();
        const owned = try send.dupe(job.arena_state.allocator());
        job.send = owned;
        job.preset = owned.preset;
        job.expected_credits = owned.expected;
        job.leg = try tripo_ops.sendLeg(session, owned, key, null);
        try self.list.append(session.allocator, job);
        job.leg.?.start();
        return job;
    }

    /// `tripo_poll` or `tripo_download` of a job no step follows yet (sent
    /// from a terminal, or before the editor opened): follow it from its file.
    pub fn follow(self: *Jobs, session: *Session, record: job_mod.Job) error{OutOfMemory}!*Job {
        if (self.find(record.name)) |job| return job;
        const job = try Job.create(session.allocator, record.name, .generating);
        errdefer job.destroy();
        job.preset = try job.arena_state.allocator().dupe(u8, record.preset);
        job.expected_credits = record.expected_credits;
        job.has_task = true;
        try self.list.append(session.allocator, job);
        return job;
    }

    /// `tripo_poll` while a host steps the jobs: the job's latest answer,
    /// asking Tripo nothing itself. A job no step follows yet is followed
    /// from its file, and one at rest after a refusal or after Tripo's
    /// slowness looks once more; a cancelled one stays cancelled.
    pub fn poll(self: *Jobs, session: *Session, record: job_mod.Job, result: *api.TripoJobResult) error{OutOfMemory}!void {
        const followed = self.find(record.name) != null;
        const job = try self.follow(session, record);
        if (!followed or job.phase == .timed_out or job.phase == .refused) try self.pollNow(session, job);
        try answerFrom(job, result);
    }

    /// `tripo_download` while a host steps the jobs: it starts now, or as
    /// soon as Tripo has finished.
    pub fn download(self: *Jobs, session: *Session, record: job_mod.Job, result: *api.TripoJobResult) error{OutOfMemory}!void {
        const followed = self.find(record.name) != null;
        const job = try self.follow(session, record);
        // Not followed yet: its file may lag Tripo, so the download asks
        // (an unfinished task is then followed, and downloaded when done).
        if (!followed) try startLeg(session, job, .download) else try self.downloadNow(session, job);
        try answerFrom(job, result);
    }

    /// Look at the task now (Ask again, `tripo_poll` of a job at rest).
    pub fn pollNow(_: *Jobs, session: *Session, job: *Job) error{OutOfMemory}!void {
        if (job.leg != null or !job.has_task) return;
        job.cancel_requested = false;
        job.phase = .generating;
        try startLeg(session, job, .poll);
    }

    /// Download now, or as soon as Tripo has finished. A cancelled job
    /// stays cancelled until the person asks again on its card.
    pub fn downloadNow(_: *Jobs, session: *Session, job: *Job) error{OutOfMemory}!void {
        if (!job.has_task or job.phase == .cancelled) return;
        if (job.leg != null) {
            job.download_wanted = true;
            return;
        }
        switch (job.phase) {
            .generating => job.download_wanted = true,
            .downloading, .downloaded, .recorded => {},
            else => try startLeg(session, job, .download),
        }
    }

    /// The card's Cancel: no further call. A send under way stops before
    /// the task is created; one already created is still recorded (Tripo
    /// holds its credits, which zigame cannot give back).
    pub fn cancel(self: *Jobs, name: []const u8) void {
        const job = self.find(name) orelse return;
        if (!job.phase.busy() or job.phase == .downloading) return;
        job.cancel_requested = true;
        job.download_wanted = false;
        if (job.leg) |leg| {
            leg.cancel.store(true, .release);
            return;
        }
        job.rest(.cancelled);
    }

    /// The card's Ask again: a job at rest with a task looks once more.
    pub fn askAgain(self: *Jobs, session: *Session, name: []const u8) void {
        const job = self.find(name) orelse return;
        if (job.phase.busy()) return;
        self.pollNow(session, job) catch |err| log.warn("tripo: job {s} not asked again ({s})", .{ name, @errorName(err) });
    }

    /// The card's Close: a job at rest leaves the list.
    pub fn dismiss(self: *Jobs, name: []const u8) void {
        for (self.list.items, 0..) |job, index| {
            if (!std.mem.eql(u8, job.name, name)) continue;
            if (job.phase.busy() or job.leg != null) return;
            _ = self.list.orderedRemove(index);
            job.destroy();
            return;
        }
    }

    /// A job no step runs for leaves the list, whatever its phase.
    fn drop(self: *Jobs, name: []const u8) void {
        for (self.list.items, 0..) |job, index| {
            if (!std.mem.eql(u8, job.name, name) or job.leg != null) continue;
            _ = self.list.orderedRemove(index);
            job.destroy();
            return;
        }
    }

    /// **What the agent's next turn is told** (the chat's context block):
    /// each job that came to rest since, one line, said once. True when
    /// anything was written.
    pub fn writeNews(self: *Jobs, out: *std.Io.Writer, prefix: []const u8) std.Io.Writer.Error!bool {
        var any = false;
        for (self.list.items) |job| {
            if (job.told or job.phase.busy()) continue;
            if (!any) try out.print("{s}Tripo jobs that came to rest since your last turn (the person saw them on the Tripo card in the chat):\n", .{prefix});
            any = true;
            try out.print("- {s}: ", .{job.name});
            try writeRest(out, job);
            try out.writeAll("\n");
            job.told = true;
        }
        return any;
    }

    /// Close: a send under way is waited for and recorded (Tripo may have
    /// created the task: its credits are held); a poll or a download on the
    /// real network is let go (nothing is lost: the task stays at Tripo).
    pub fn deinit(self: *Jobs, session: *Session) void {
        for (self.list.items) |job| {
            if (job.leg) |leg| {
                if (leg.letGo()) job.leg = null;
            }
            if (job.leg) |leg| {
                leg.join();
                if (leg.kind == .send) fold(session, job, leg) catch |err| log.warn("tripo: job {s} not recorded on close ({s})", .{ job.name, @errorName(err) });
                leg.destroy();
                job.leg = null;
            }
            job.destroy();
        }
        self.list.deinit(session.allocator);
        self.list = .empty;
    }
};

fn stepJob(session: *Session, job: *Job) error{OutOfMemory}!void {
    if (job.leg) |leg| {
        if (!leg.done()) return;
        leg.join();
        defer {
            leg.destroy();
            job.leg = null;
        }
        try fold(session, job, leg);
    }
    if (job.leg != null or job.cancel_requested) return;
    switch (job.phase) {
        .generating => if (tripo_ops.nowOf(session) >= job.next_poll_at) try startLeg(session, job, .poll),
        .ready, .ended => if (job.download_wanted) try startLeg(session, job, .download),
        else => {},
    }
}

/// Start a poll or a download: the record and the key read now, on the
/// Session's thread. A refusal (the file gone, the key cleared) rests the job.
fn startLeg(session: *Session, job: *Job, kind: Leg.Kind) error{OutOfMemory}!void {
    job.record = null;
    _ = job.record_arena.reset(.retain_capacity);
    const arena = job.record_arena.allocator();
    var answer: api.TripoJobResult = .{ .arena = &job.record_arena };
    const record = try tripo_ops.loadJob(session, arena, job.name, &answer) orelse return refuse(job, answer.refused);
    // Downloaded or ended by another door (the terminal): nothing to ask.
    if (try tripo_ops.answeredFromFile(arena, record, &answer)) {
        var copy: api.TripoJobResult = .{ .arena = try api.newArena(job.allocator) };
        errdefer copy.deinit();
        try copyAnswer(copy.arena.allocator(), answer, &copy);
        copy.job = job.name;
        job.setLast(copy);
        job.download_wanted = false;
        job.rest(if (record.ended()) .recorded else .downloaded);
        return;
    }
    const leg = try tripo_ops.legFor(session, arena, kind, record, null, &answer) orelse return refuse(job, answer.refused);
    job.record = record;
    job.leg = leg;
    job.phase = if (kind == .download) .downloading else .generating;
    if (kind == .download) job.download_wanted = false;
    leg.start();
}

fn refuse(job: *Job, sentence: []const u8) error{OutOfMemory}!void {
    var answer: api.TripoJobResult = .{ .arena = try api.newArena(job.allocator), .job = job.name };
    errdefer answer.deinit();
    answer.refused = try answer.arena.allocator().dupe(u8, sentence);
    job.setLast(answer);
    job.rest(.refused);
}

/// Fold a finished leg in, on the Session's thread: the same writes, the
/// same checkpoint and the same answer as the op in line.
fn fold(session: *Session, job: *Job, leg: *Leg) error{OutOfMemory}!void {
    var answer: api.TripoJobResult = .{ .arena = try api.newArena(job.allocator), .job = job.name };
    errdefer answer.deinit();
    const arena = answer.arena.allocator();
    switch (leg.kind) {
        .send => {
            const send = job.send.?;
            switch (try tripo_ops.foldSend(session, arena, send, leg)) {
                .refused => |sentence| {
                    answer.refused = sentence;
                    job.setLast(answer);
                    job.rest(.refused);
                },
                .cancelled => {
                    answer.status = "cancelled";
                    answer.next = "the person cancelled it before Tripo had it: nothing was created and nothing spent";
                    job.setLast(answer);
                    job.rest(.cancelled);
                },
                .recorded => |recorded| {
                    job.has_task = true;
                    answer.status = "queued";
                    answer.files = try tripo_ops.dupeList(arena, &.{recorded.job_file});
                    answer.next = try std.fmt.allocPrint(arena, "sent: Tripo task {s}, recorded in {s}", .{ recorded.task_id, recorded.job_file });
                    job.setLast(answer);
                    job.next_poll_at = tripo_ops.nowOf(session) + first_poll_seconds;
                    if (job.cancel_requested) job.rest(.cancelled) else job.phase = .generating;
                },
            }
        },
        .poll => {
            try tripo_ops.foldPoll(session, arena, job.record.?, leg.outcome, &answer);
            const refused = answer.refused.len > 0;
            const timed_out = answer.timed_out;
            const finished = answer.finished;
            const succeeded = std.mem.eql(u8, answer.status, "success");
            const wait = answer.next_poll_seconds;
            job.setLast(answer);
            if (refused) {
                job.rest(.refused);
            } else if (finished) {
                job.rest(if (succeeded) .ready else .ended);
            } else if (timed_out) {
                job.rest(.timed_out);
            } else {
                job.next_poll_at = tripo_ops.nowOf(session) + wait;
                if (job.cancel_requested) job.rest(.cancelled) else job.phase = .generating;
            }
        },
        .download => {
            var record = job.record.?;
            try tripo_ops.foldDownload(session, arena, &record, leg.outcome, &answer);
            const unfinished = leg.outcome == .task and !leg.outcome.task.status.finished();
            const refused = answer.refused.len > 0;
            const recorded = answer.failure.len > 0;
            job.setLast(answer);
            if (unfinished) {
                // Asked too soon: follow it, and download when it is done.
                job.download_wanted = true;
                job.phase = .generating;
                job.next_poll_at = tripo_ops.nowOf(session) + first_poll_seconds;
            } else if (refused) {
                job.rest(.refused);
            } else {
                job.rest(if (recorded) .recorded else .downloaded);
            }
        },
    }
}

/// How a job at rest stands, in one sentence for the agent.
fn writeRest(out: *std.Io.Writer, job: *const Job) std.Io.Writer.Error!void {
    const last = job.last;
    switch (job.phase) {
        .ready => {
            try out.writeAll("Tripo made the model");
            if (last) |answer| if (answer.credits_used) |used| try out.print(" ({d} credits)", .{wholeCredits(used)});
            try out.print(": tripo_download job={s} brings it in", .{job.name});
        },
        .ended => try out.print("Tripo ended it without a model: {s}; tripo_download job={s} records why", .{ if (last) |answer| answer.failure else "", job.name }),
        .downloaded, .recorded => {
            if (last) |answer| {
                try out.writeAll(if (job.phase == .downloaded) "downloaded" else "ended without a model, recorded in job.json");
                for (answer.files) |file| try out.print(" {s}", .{file});
                if (answer.next.len > 0) try out.print("; next: {s}", .{answer.next});
            }
        },
        .refused => try out.print("stopped: {s}", .{if (last) |answer| answer.refused else ""}),
        .timed_out => try out.writeAll(if (last) |answer| answer.next else "not finished in time"),
        .cancelled => try out.writeAll(if (job.has_task)
            "the person cancelled it on the card, so zigame stopped asking Tripo about it; Tripo may still finish it, and credits it took are not refunded (ask the person before tripo_poll)"
        else
            "the person cancelled it before Tripo had it: nothing was spent"),
        .sending, .generating, .downloading => {},
    }
}

fn wholeCredits(credits: f64) i64 {
    if (!(credits > 0)) return 0;
    return @intFromFloat(@floor(credits));
}

// ─── the answers while a job runs ────────────────────────────────────────

/// `tripo_poll` or `tripo_download` of a job the host follows: the latest
/// answer, and what happens next in words. Copied into `result`'s arena.
pub fn answerFrom(job: *const Job, result: *api.TripoJobResult) error{OutOfMemory}!void {
    const arena = result.arena.allocator();
    // Under way: only what Tripo last said of it; at rest: the whole answer.
    if (job.last) |last| {
        if (job.phase.busy()) {
            result.status = try arena.dupe(u8, last.status);
            result.progress = last.progress;
            result.credits_used = last.credits_used;
        } else try copyAnswer(arena, last, result);
    }
    result.job = try arena.dupe(u8, job.name);
    result.running = job.phase.busy();
    if (result.running) result.next_poll_seconds = 0;
    switch (job.phase) {
        .sending => {
            result.status = "sending";
            result.next = "the pictures go up to Tripo and the task is created in the background (the Tripo card in the chat shows it); your next turn is told when Tripo has it and when it finishes, so there is no need to poll";
        },
        .generating => {
            if (result.status.len == 0) result.status = if (job.record) |record| try arena.dupe(u8, record.status) else "queued";
            result.next = try std.fmt.allocPrint(arena, "not finished ({s}, {d} %): zigame asks Tripo again on its own at Tripo's pace, and the Tripo card in the chat shows it; your next turn is told when it finishes, so there is no need to poll{s}", .{ result.status, result.progress, if (job.download_wanted) " (the model downloads as soon as it is ready)" else "" });
        },
        .downloading => {
            result.status = "downloading";
            result.next = "the model and Tripo's picture of it download in the background (the Tripo card in the chat shows it); your next turn is told when they are in";
        },
        .cancelled => {
            result.status = "cancelled";
            result.next = if (job.has_task)
                "the person cancelled this job on its card, so zigame stopped asking Tripo; Tripo may still finish it, and credits it took are not refunded: ask the person before polling it again"
            else
                "the person cancelled this job before Tripo had it: nothing was created and nothing spent";
        },
        .ready, .ended, .downloaded, .recorded, .refused, .timed_out => {},
    }
}

/// `from` deep-copied into `arena`, over `into` (whose arena is kept).
fn copyAnswer(arena: Allocator, from: api.TripoJobResult, into: *api.TripoJobResult) error{OutOfMemory}!void {
    into.refused = try arena.dupe(u8, from.refused);
    into.status = try arena.dupe(u8, from.status);
    into.progress = from.progress;
    into.finished = from.finished;
    into.failure = try arena.dupe(u8, from.failure);
    into.timed_out = from.timed_out;
    into.next_poll_seconds = from.next_poll_seconds;
    into.credits_used = from.credits_used;
    into.files = try tripo_ops.dupeList(arena, from.files);
    into.next = try arena.dupe(u8, from.next);
    into.warnings = try tripo_ops.dupeList(arena, from.warnings);
}

test {
    _ = @import("tripo_background_tests.zig");
}
