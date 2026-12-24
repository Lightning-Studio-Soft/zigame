//! **The lanes' worker processes**:
//! the editor's (or `zigame mcp`'s) side. Starts `zigame worker <lane folder>`
//! per lane, hands it a fresh 32-byte token on its standard input (never the
//! command line, never a log), learns its port from its first line, forwards
//! the calls that name its lane (`lane_route.Router`), and stops it. A worker
//! that exits on its own is "crashed" with how it ended; the next call that
//! names it starts it again (`lane_route.route`). Its standard input is a pipe
//! from this process, so a worker whose editor is gone reads its end and exits.
//!
//! One watcher thread per worker reads its standard output to the end and
//! then reaps it; `stop` never reaps, it asks (a `stop` line, then standard
//! input closed) and, past `Options.stop_grace_ms`, kills it with what it started.
//! `stopBy` stops them all in one grace: closing the editor takes as long for
//! ten lanes as for one.
const std = @import("std");
const builtin = @import("builtin");
const api = @import("../ops/api.zig");
const lane_route = @import("../mcp/lane_route.zig");
const forward = @import("forward.zig");
const StdinWriter = @import("../agent/stdin_writer.zig").StdinWriter;
const process_tree = @import("../agent/process_tree.zig");
const child_run = @import("../util/child_run.zig");

const Allocator = std.mem.Allocator;
const log = std.log.scoped(.lanes);

pub const Options = struct {
    /// The `zigame` executable, absolute (never a bare name).
    exe_path: []const u8,
    /// How long a call waits for a starting worker to say its port (the
    /// project's load and the renderer's start).
    start_timeout_ms: u32 = 60_000,
    /// Drop the workers' log (standard error) instead of passing it on: a
    /// test's.
    quiet: bool = false,
    /// The workers' environment; null inherits this process's (a test points
    /// their home and settings into its temporary folder).
    environ: ?*const std.process.Environ.Map = null,
    /// How long `stop` waits for a worker to exit before killing it.
    stop_grace_ms: u32 = 5_000,
};

/// The first line a worker writes once it serves (`lanes/worker.zig`).
pub const Ready = struct { port: u16, pid: i64 };

/// The line handed to a worker on its standard input.
pub const Handshake = struct {
    token: []const u8,
    trusted: bool,
    lane: []const u8,
};

pub const max_handshake_bytes = 1024;
const max_text = 160;

const Worker = struct {
    name: []u8,
    folder: []u8,
    token: [64]u8,
    trusted: bool,
    child: std.process.Child,
    /// The worker with what it starts, for a kill.
    tree: process_tree.ProcessTree,
    pid: i64,
    /// Its stdin, written by a thread of its own (`agent/stdin_writer.zig`);
    /// closed when it is asked to stop, freed when it is released.
    stdin: ?*StdinWriter,
    watcher: ?std.Thread = null,
    state: api.LaneWorkerState = .starting,
    port: u16 = 0,
    /// Asked to stop: its exit is "stopped", not "crashed".
    stopping: bool = false,
    /// Its standard output ended and its watcher reaps it: its process id may
    /// be gone, so it is never killed by it.
    reaping: bool = false,
    calls: u64 = 0,
    last_tool: Text = .{},
    last_call_at: ?i64 = null,
    ended: Text = .{},
    /// Its last line before it served (a failure to start says why there).
    said: Text = .{},
    restarts: u32 = 0,
    /// What it said after it served (`person_door.zig`'s answers and its
    /// world moving), each line owned, oldest first, until the editor takes it.
    answers: std.ArrayList([]u8) = .empty,
};

/// Lines kept per worker for the editor; past it the oldest go.
const max_said_lines = 512;

pub const Workers = struct {
    allocator: Allocator,
    io: std.Io,
    exe_path: []u8,
    options: Options,
    mutex: std.Io.Mutex = .init,
    changed: std.Io.Condition = .init,
    lanes: std.StringArrayHashMapUnmanaged(*Worker) = .empty,

    pub fn create(allocator: Allocator, io: std.Io, options: Options) Allocator.Error!*Workers {
        const self = try allocator.create(Workers);
        errdefer allocator.destroy(self);
        // A worker starts in its lane's folder, so a path relative to ours
        // (a build's cache path) would name nothing there: make it whole.
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const whole = if (std.fs.path.isAbsolute(options.exe_path))
            options.exe_path
        else if (std.Io.Dir.cwd().realPathFile(io, options.exe_path, &buffer)) |length|
            buffer[0..length]
        else |_|
            options.exe_path;
        self.* = .{ .allocator = allocator, .io = io, .exe_path = try allocator.dupe(u8, whole), .options = options };
        self.options.exe_path = self.exe_path;
        return self;
    }

    /// Stops every worker, all in one grace, and frees everything.
    pub fn destroy(self: *Workers) void {
        self.stopBy(.startWith(self.io, self.options.stop_grace_ms, self.options.stop_grace_ms));
        for (self.lanes.values()) |worker| self.release(worker);
        self.lanes.deinit(self.allocator);
        self.allocator.free(self.exe_path);
        self.allocator.destroy(self);
    }

    fn release(self: *Workers, worker: *Worker) void {
        if (worker.watcher) |thread| thread.join();
        if (worker.stdin) |writer| writer.finish();
        self.allocator.free(worker.folder);
        for (worker.answers.items) |text| self.allocator.free(text);
        worker.answers.deinit(self.allocator);
        self.allocator.free(worker.name);
        self.allocator.destroy(worker);
    }

    pub fn laneWorkers(self: *Workers) api.LaneWorkers {
        return .{ .ctx = self, .vtable = &lane_workers_vtable };
    }

    pub fn router(self: *Workers) lane_route.Router {
        return .{ .ctx = self, .vtable = &router_vtable };
    }

    const lane_workers_vtable: api.LaneWorkers.VTable = .{
        .start = startFn,
        .stop = stopFn,
        .status = statusFn,
        .picture = pictureFn,
        .camera = cameraFn,
        .person = personFn,
        .said = saidFn,
    };

    // ── The person's door (`person_door.zig`) ──

    fn personFn(ctx: *anyopaque, name: []const u8, line: []const u8) bool {
        return from(ctx).control(name, line);
    }

    fn saidFn(ctx: *anyopaque, allocator: Allocator, name: []const u8, out: *std.ArrayList([]u8)) error{OutOfMemory}!void {
        return from(ctx).takeSaid(allocator, name, out);
    }

    /// The watcher: a line the worker said after it served, kept for the
    /// editor (`takeSaid`); past `max_said_lines` the oldest goes.
    fn keepSaid(self: *Workers, worker: *Worker, text: []const u8) void {
        if (!std.mem.startsWith(u8, text, "{\"")) return;
        const copy = self.allocator.dupe(u8, text) catch return;
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (worker.answers.items.len >= max_said_lines) self.allocator.free(worker.answers.orderedRemove(0));
        worker.answers.append(self.allocator, copy) catch self.allocator.free(copy);
    }

    /// Every line `name`'s worker said since last asked, copied into
    /// `allocator` and appended to `out`.
    pub fn takeSaid(self: *Workers, allocator: Allocator, name: []const u8, out: *std.ArrayList([]u8)) error{OutOfMemory}!void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const worker = self.lanes.get(name) orelse return;
        for (worker.answers.items) |text| {
            try out.append(allocator, try allocator.dupe(u8, text));
            self.allocator.free(text);
        }
        worker.answers.clearRetainingCapacity();
    }

    // ── The editor's views: a worker's picture and camera (`worker.zig` → "Control") ──

    fn pictureFn(ctx: *anyopaque, name: []const u8, request: api.LanePicture) bool {
        var buffer: [std.Io.Dir.max_path_bytes + 64]u8 = undefined;
        const line = pictureLine(&buffer, request) catch return false;
        return from(ctx).control(name, line);
    }

    fn cameraFn(ctx: *anyopaque, name: []const u8, pose: ?api.CameraPose) bool {
        var buffer: [256]u8 = undefined;
        const line = cameraLine(&buffer, pose) catch return false;
        return from(ctx).control(name, line);
    }
    const router_vtable: lane_route.Router.VTable = .{ .forward = forwardFn };

    fn from(ctx: *anyopaque) *Workers {
        return @ptrCast(@alignCast(ctx));
    }

    fn startFn(ctx: *anyopaque, name: []const u8, folder: []const u8, trusted: bool) error{ OutOfMemory, SpawnFailed }!void {
        return from(ctx).start(name, folder, trusted);
    }

    fn stopFn(ctx: *anyopaque, name: []const u8) bool {
        return from(ctx).stopWorker(name);
    }

    fn statusFn(ctx: *anyopaque, allocator: Allocator, name: []const u8) error{OutOfMemory}!api.LaneWorkerStatus {
        return from(ctx).status(allocator, name);
    }

    fn forwardFn(ctx: *anyopaque, arena: Allocator, lane: []const u8, tool: []const u8, arguments_json: []const u8) error{OutOfMemory}!lane_route.Forwarded {
        return from(ctx).forwardCall(arena, lane, tool, arguments_json);
    }

    /// Start `name`'s worker on `folder` unless one is starting or serving;
    /// one that ended is replaced (and counted as a restart).
    pub fn start(self: *Workers, name: []const u8, folder: []const u8, trusted: bool) error{ OutOfMemory, SpawnFailed }!void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        var restarts: u32 = 0;
        if (self.lanes.get(name)) |old| {
            if (old.state == .starting or old.state == .running) return;
            restarts = old.restarts + 1;
            // Its watcher has reaped it and is finishing: joined outside the map.
            _ = self.lanes.swapRemove(name);
            self.mutex.unlock(self.io);
            self.release(old);
            self.mutex.lockUncancelable(self.io);
        }
        const worker = try self.allocator.create(Worker);
        errdefer self.allocator.destroy(worker);
        var token_bytes: [32]u8 = undefined;
        self.io.randomSecure(&token_bytes) catch return error.SpawnFailed;
        const token = std.fmt.bytesToHex(token_bytes, .lower);
        const owned_name = try self.allocator.dupe(u8, name);
        errdefer self.allocator.free(owned_name);
        const owned_folder = try self.allocator.dupe(u8, folder);
        errdefer self.allocator.free(owned_folder);

        var child = child_run.start(self.io, .{
            .argv = &.{ self.exe_path, "worker", owned_folder },
            .cwd = .{ .path = owned_folder },
            .environ_map = self.options.environ,
            .stdin = .pipe,
            .stdout = .pipe,
            .stderr = if (self.options.quiet) .ignore else .inherit,
            .create_no_window = true,
            // What it starts ends with it (`agent/process_tree.zig`).
            .pgid = process_tree.spawn_pgid,
            .start_suspended = process_tree.start_suspended,
        }) catch |err| {
            log.warn("lane '{s}': cannot start its worker: {s}", .{ name, @errorName(err) });
            return error.SpawnFailed;
        };
        var tree = process_tree.ProcessTree.adopt(&child, "a lane's worker");
        // Written by a thread of its own: a worker that reads late never
        // holds the editor, or this lock (`agent/stdin_writer.zig`).
        const stdin = StdinWriter.start(self.allocator, child.stdin.?, "a lane's worker") catch {
            tree.kill(&child, true);
            _ = child.wait(self.io) catch {};
            tree.release();
            return error.SpawnFailed;
        };
        const stdout = child.stdout.?;
        child.stdin = null;
        child.stdout = null;
        worker.* = .{
            .name = owned_name,
            .folder = owned_folder,
            .token = token,
            .trusted = trusted,
            .child = child,
            .tree = tree,
            .pid = processId(child),
            .stdin = stdin,
            .restarts = restarts,
        };
        var line_buffer: [max_handshake_bytes]u8 = undefined;
        const line = handshakeLine(&line_buffer, .{ .token = &worker.token, .trusted = trusted, .lane = name }) catch unreachable;
        stdin.write(line) catch |err| {
            log.warn("lane '{s}': its worker took no handshake: {s}", .{ name, @errorName(err) });
        };
        worker.watcher = std.Thread.spawn(.{}, watch, .{ self, worker, stdout }) catch {
            stdout.close(self.io);
            worker.tree.kill(&worker.child, true);
            _ = worker.child.wait(self.io) catch {};
            worker.tree.release();
            stdin.finish();
            worker.stdin = null;
            return error.SpawnFailed;
        };
        self.lanes.put(self.allocator, owned_name, worker) catch |err| {
            // Never reached in practice; the worker is asked to go. Its
            // watcher takes this lock, so it is joined outside it.
            stdin.close();
            self.mutex.unlock(self.io);
            worker.watcher.?.join();
            self.mutex.lockUncancelable(self.io);
            stdin.finish();
            worker.stdin = null;
            return err;
        };
        log.info("lane '{s}': worker {d} starting", .{ name, worker.pid });
    }

    /// The worker's standard output to its end, then its exit.
    fn watch(self: *Workers, worker: *Worker, stdout: std.Io.File) void {
        // Room for a person's answer (`person_door.zig`): a tool's text.
        var buffer: [64 * 1024]u8 = undefined;
        var reader = stdout.readerStreaming(self.io, &buffer);
        var said_ready = false;
        while (true) {
            const line = reader.interface.takeDelimiter('\n') catch |err| switch (err) {
                error.StreamTooLong => {
                    _ = reader.interface.discardDelimiterInclusive('\n') catch break;
                    continue;
                },
                else => break,
            } orelse break;
            if (said_ready) {
                self.keepSaid(worker, std.mem.trimEnd(u8, line, "\r"));
                continue;
            }
            const text = std.mem.trimEnd(u8, line, "\r");
            const ready = std.json.parseFromSlice(Ready, self.allocator, text, .{ .ignore_unknown_fields = true }) catch {
                // What it said before serving: why it could not, when it exits.
                self.mutex.lockUncancelable(self.io);
                worker.said.set(text);
                self.mutex.unlock(self.io);
                continue;
            };
            defer ready.deinit();
            said_ready = true;
            self.mutex.lockUncancelable(self.io);
            worker.port = ready.value.port;
            if (worker.state == .starting) worker.state = .running;
            self.changed.broadcast(self.io);
            self.mutex.unlock(self.io);
        }
        stdout.close(self.io);
        self.mutex.lockUncancelable(self.io);
        worker.reaping = true;
        // A worker that was asked to go takes what it started with it.
        if (worker.stopping) worker.tree.kill(&worker.child, true);
        self.mutex.unlock(self.io);
        const term = worker.child.wait(self.io) catch std.process.Child.Term{ .unknown = 0 };
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        worker.tree.release();
        worker.state = if (worker.stopping) .stopped else .crashed;
        var writer: std.Io.Writer = .fixed(&worker.ended.buffer);
        describeEnd(&writer, term) catch {};
        if (worker.port == 0 and worker.said.len > 0) writer.print(": {s}", .{worker.said.slice()}) catch {};
        worker.ended.len = writer.end;
        if (worker.state == .crashed) log.warn("lane '{s}': worker {d} ended: {s}", .{ worker.name, worker.pid, worker.ended.slice() });
        self.changed.broadcast(self.io);
    }

    /// Ask `name`'s worker to go, kill it past the grace, and wait for its
    /// watcher to see it gone. False when it was not starting or serving.
    pub fn stopWorker(self: *Workers, name: []const u8) bool {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const worker = self.lanes.get(name) orelse return false;
        if (worker.state != .starting and worker.state != .running) return false;
        askWorker(worker);
        if (!self.waitEnded(name, worker, self.options.stop_grace_ms)) {
            log.warn("lane '{s}': worker {d} did not stop within {d} ms; killing it", .{ name, worker.pid, self.options.stop_grace_ms });
            if (!worker.reaping) worker.tree.kill(&worker.child, true);
            _ = self.waitEnded(name, worker, self.options.stop_grace_ms);
        }
        return true;
    }

    /// Ask every worker to go, all at once. Never waits; `stopBy` does.
    pub fn askToStop(self: *Workers) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        for (self.lanes.values()) |worker| if (live(worker)) askWorker(worker);
    }

    /// Wait for every worker until `grace` is over, together, then kill the
    /// ones still there. A lane's worker has no use for the signal between.
    pub fn stopBy(self: *Workers, grace: process_tree.Grace) void {
        self.askToStop();
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        // By index: the list may change while a wait lets go of the lock.
        var index: usize = 0;
        while (index < self.lanes.count()) : (index += 1) {
            _ = self.waitEndedUntil(self.lanes.keys()[index], self.lanes.values()[index], grace.kill);
        }
        for (self.lanes.values()) |worker| if (live(worker)) {
            log.warn("lane '{s}': worker {d} still ran when its time to stop was over; killing it", .{ worker.name, worker.pid });
            if (!worker.reaping) worker.tree.kill(&worker.child, true);
        };
        index = 0;
        while (index < self.lanes.count()) : (index += 1) {
            _ = self.waitEnded(self.lanes.keys()[index], self.lanes.values()[index], process_tree.kill_drain_ms);
        }
    }

    /// With the mutex held: the line that ends a worker, then its input closed.
    fn askWorker(worker: *Worker) void {
        worker.stopping = true;
        // Closed, not freed: `release` ends the writer once the worker is reaped.
        const writer = worker.stdin orelse return;
        writer.write("stop\n") catch {};
        writer.close();
    }

    /// With the mutex held: wait up to `ms` for the worker's watcher to see it
    /// end. True as well when `worker` is no longer `name`'s (a later start
    /// replaced it): it is never touched again then.
    fn waitEnded(self: *Workers, name: []const u8, worker: *Worker, ms: i64) bool {
        return self.waitEndedUntil(name, worker, (std.Io.Timeout{ .duration = .{ .raw = .fromMilliseconds(ms), .clock = .awake } }).toDeadline(self.io));
    }

    fn waitEndedUntil(self: *Workers, name: []const u8, worker: *Worker, deadline: std.Io.Timeout) bool {
        while (true) {
            const current = self.lanes.get(name) orelse return true;
            if (current != worker or !live(worker)) return true;
            self.changed.waitTimeout(self.io, &self.mutex, deadline) catch {
                const again = self.lanes.get(name) orelse return true;
                return again != worker or !live(worker);
            };
        }
    }

    pub fn status(self: *Workers, allocator: Allocator, name: []const u8) error{OutOfMemory}!api.LaneWorkerStatus {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const worker = self.lanes.get(name) orelse return .{};
        const serving = live(worker);
        return .{
            .state = worker.state,
            .pid = worker.pid,
            .port = worker.port,
            .trusted = worker.trusted,
            .calls = worker.calls,
            .last_tool = try allocator.dupe(u8, worker.last_tool.slice()),
            .last_call_age = if (worker.last_call_at) |at| nowSeconds(self.io) - at else null,
            .ended = try allocator.dupe(u8, worker.ended.slice()),
            .restarts = worker.restarts,
            .rss_bytes = if (serving) residentBytes(self.io, worker.pid) else 0,
        };
    }

    /// Send a control line to `name`'s worker (`lanes/worker.zig` → "Control").
    pub fn control(self: *Workers, name: []const u8, line: []const u8) bool {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const worker = self.lanes.get(name) orelse return false;
        const writer = worker.stdin orelse return false;
        writer.write(line) catch return false;
        return true;
    }

    /// Wait up to `ms` for `name`'s worker to serve; false when it ended or is unknown.
    pub fn waitRunning(self: *Workers, name: []const u8, ms: u32) bool {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const worker = self.awaitStart(name, ms) orelse return false;
        return worker.state == .running;
    }

    /// With the mutex held: `name`'s worker once it is no longer starting, or
    /// still starting after `ms`; null when the lane has none. Looked up again
    /// after every wait, so a worker replaced meanwhile is never touched.
    fn awaitStart(self: *Workers, name: []const u8, ms: u32) ?*Worker {
        const deadline = (std.Io.Timeout{ .duration = .{ .raw = .fromMilliseconds(ms), .clock = .awake } }).toDeadline(self.io);
        while (true) {
            const worker = self.lanes.get(name) orelse return null;
            if (worker.state != .starting) return worker;
            self.changed.waitTimeout(self.io, &self.mutex, deadline) catch return self.lanes.get(name);
        }
    }

    fn forwardCall(self: *Workers, arena: Allocator, lane: []const u8, tool: []const u8, arguments_json: []const u8) error{OutOfMemory}!lane_route.Forwarded {
        self.mutex.lockUncancelable(self.io);
        const worker = self.awaitStart(lane, self.options.start_timeout_ms) orelse {
            self.mutex.unlock(self.io);
            return .{ .not_running = .{} };
        };
        if (worker.state != .running) {
            const ended: lane_route.Forwarded = if (worker.state == .starting)
                .{ .failed = "its worker did not start in time" }
            else
                .{ .not_running = .{ .crashed = worker.state == .crashed, .ended = arena.dupe(u8, worker.ended.slice()) catch "" } };
            self.mutex.unlock(self.io);
            return ended;
        }
        const endpoint: forward.Endpoint = .{ .port = worker.port, .token = arena.dupe(u8, &worker.token) catch {
            self.mutex.unlock(self.io);
            return error.OutOfMemory;
        } };
        worker.calls += 1;
        worker.last_tool.set(tool);
        worker.last_call_at = nowSeconds(self.io);
        self.mutex.unlock(self.io);

        const answered = try forward.callTool(arena, self.io, endpoint, tool, arguments_json);
        if (answered != .failed) return answered;
        // A worker that died during the call: say how, once its watcher has seen it.
        self.io.sleep(.fromMilliseconds(200), .awake) catch {};
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const current = self.lanes.get(lane) orelse return answered;
        if (current == worker and worker.state == .crashed)
            return .{ .failed = try std.fmt.allocPrint(arena, "its worker ended during the call ({s})", .{worker.ended.slice()}) };
        return answered;
    }
};

/// `{"token":"…","trusted":…,"lane":"…"}` and a newline.
/// `picture <ring path> <width> <height> <interval ms>\n`, or `picture off\n`.
pub fn pictureLine(buffer: []u8, request: api.LanePicture) error{NoSpaceLeft}![]const u8 {
    if (request.width == 0 or request.height == 0 or request.ring_path.len == 0) return std.fmt.bufPrint(buffer, "picture off\n", .{});
    return std.fmt.bufPrint(buffer, "picture {s} {d} {d} {d}\n", .{ request.ring_path, request.width, request.height, request.interval_ms });
}

/// `camera <position xyz> <forward xyz> <up xyz> <orthographic 0|1> <ortho size>\n`,
/// or `camera game\n` for the copy's own game camera.
pub fn cameraLine(buffer: []u8, pose: ?api.CameraPose) error{NoSpaceLeft}![]const u8 {
    const p = pose orelse return std.fmt.bufPrint(buffer, "camera game\n", .{});
    return std.fmt.bufPrint(buffer, "camera {d} {d} {d} {d} {d} {d} {d} {d} {d} {d} {d}\n", .{
        p.position[0],                p.position[1], p.position[2],
        p.forward[0],                 p.forward[1],  p.forward[2],
        p.up[0],                      p.up[1],       p.up[2],
        @intFromBool(p.orthographic), p.ortho_size,
    });
}

pub fn handshakeLine(buffer: []u8, handshake: Handshake) error{WriteFailed}![]const u8 {
    var writer: std.Io.Writer = .fixed(buffer);
    try std.json.Stringify.value(handshake, .{}, &writer);
    try writer.writeByte('\n');
    return writer.buffered();
}

fn describeEnd(writer: *std.Io.Writer, term: std.process.Child.Term) std.Io.Writer.Error!void {
    switch (term) {
        .exited => |code| try writer.print("exited with code {d}", .{code}),
        .signal => |signal| try writer.print("killed by signal {d}", .{@backingInt(signal)}),
        .stopped => |signal| try writer.print("stopped by signal {d}", .{@backingInt(signal)}),
        .unknown => try writer.writeAll("ended for an unknown reason"),
    }
}

fn processId(child: std.process.Child) i64 {
    return switch (builtin.os.tag) {
        .windows => @intCast(kernel32.GetProcessId(child.id.?)),
        else => @intCast(child.id.?),
    };
}

fn nowSeconds(io: std.Io) i64 {
    return @divFloor(std.Io.Timestamp.now(io, .real).toMilliseconds(), 1000);
}

/// The worker's resident memory (Linux; 0 elsewhere or when unreadable).
pub fn residentBytes(io: std.Io, pid: i64) u64 {
    if (builtin.os.tag != .linux) return 0;
    var path_buffer: [64]u8 = undefined;
    const path = std.fmt.bufPrint(&path_buffer, "/proc/{d}/statm", .{pid}) catch return 0;
    var buffer: [128]u8 = undefined;
    const text = std.Io.Dir.cwd().readFile(io, path, &buffer) catch return 0;
    var words = std.mem.tokenizeScalar(u8, text, ' ');
    _ = words.next() orelse return 0;
    const pages = std.fmt.parseInt(u64, words.next() orelse return 0, 10) catch return 0;
    return pages * std.heap.pageSize();
}

/// A short text kept in place (a tool's name, how a worker ended).
const Text = struct {
    buffer: [max_text]u8 = undefined,
    len: usize = 0,

    fn slice(self: *const Text) []const u8 {
        return self.buffer[0..self.len];
    }

    fn set(self: *Text, text: []const u8) void {
        self.len = @min(text.len, max_text);
        @memcpy(self.buffer[0..self.len], text[0..self.len]);
    }
};

const kernel32 = struct {
    extern "kernel32" fn GetProcessId(process: std.os.windows.HANDLE) callconv(.winapi) u32;
};

test {
    _ = @import("workers_stop_tests.zig");
}

/// Starting or serving: not yet seen to end.
fn live(worker: *const Worker) bool {
    return worker.state == .starting or worker.state == .running;
}
