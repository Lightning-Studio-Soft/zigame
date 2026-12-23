//! **`zigame worker <lane folder>`**:
//! a lane's own headless process, started by the editor or `zigame
//! mcp` (`lanes/workers.zig`), never by a person. It reads one line on its
//! standard input first — `{"token":"<64 hex>","trusted":bool,"lane":"name"}`
//! (the token never on the command line, never logged) — opens the lane's
//! copy as its own session, with a renderer when there is a GPU, serves MCP on
//! 127.0.0.1 behind that token, and writes `{"port":P,"pid":N}` on standard
//! output once it serves.
//!
//! **Control**, one line each on standard input:
//!
//! - `stop`, or standard input closing (its editor gone): it exits.
//! - `picture <ring path> <width> <height> <interval ms>`: from now on it
//!   renders its game camera at that size every interval and publishes the
//!   frame into the shared ring at that path (`picture_ring.zig`), ticking the
//!   world at real time while it plays; a stopped game that keeps giving the
//!   same picture is drawn less often (`picture_pace.zig`). `picture off` stops.
//! - `camera <position xyz> <forward xyz> <up xyz> <orthographic 0|1> <size>`:
//!   the picture is drawn from that pose (its view's own camera, which the
//!   person orbits in the editor); `camera game` goes back to the game's own.
//! - `person <json>`: the person's edit, undo, redo, checkpoint or a copy of
//!   the world, made in this lane's view (`person_door.zig`), run in order on
//!   this thread and answered on standard output.
//!
//! A long call holds only this process; its crash loses only this lane.
const std = @import("std");
const api = @import("../ops/api.zig");
const ops_mod = @import("../ops/ops.zig");
const blender_background = @import("../ops/blender_background.zig");
const server_mod = @import("../mcp/server.zig");
const headless = @import("../gpu/headless.zig");
const command_session = @import("../cli/command_session.zig");
const picture_ring = @import("picture_ring.zig");
const picture_pace = @import("picture_pace.zig");
const workers = @import("workers.zig");
const person_door = @import("person_door.zig");

const Writer = std.Io.Writer;
const log = std.log.scoped(.lanes);

pub const exit_ok: u8 = 0;
pub const exit_failure: u8 = 1;

const Picture = struct {
    path: [std.Io.Dir.max_path_bytes]u8 = undefined,
    path_len: usize = 0,
    width: u32 = 0,
    height: u32 = 0,
    interval_ms: u32 = 0,
};

/// What the control thread hands the main loop.
const Control = struct {
    io: std.Io,
    mutex: std.Io.Mutex = .init,
    stopping: bool = false,
    /// A new picture request (or `off`, a zero width) not yet taken.
    picture: ?Picture = null,
    /// A new camera not yet taken: a pose, or `.game`.
    camera: ?CameraChoice = null,
    session: *ops_mod.Session,
    /// The person's lines, run by the loop (`person_door.Door.run`).
    door: *person_door.Door,

    fn take(self: *Control) struct { stopping: bool, picture: ?Picture, camera: ?CameraChoice } {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const picture = self.picture;
        self.picture = null;
        const camera = self.camera;
        self.camera = null;
        return .{ .stopping = self.stopping, .picture = picture, .camera = camera };
    }

    /// Standard input after the handshake, to its end.
    fn read(self: *Control, reader: *std.Io.Reader) void {
        while (true) {
            const line = reader.takeDelimiter('\n') catch |err| switch (err) {
                // A line longer than the door takes is skipped whole, never
                // the end of the worker.
                error.StreamTooLong => {
                    log.warn("worker: a control line over {d} bytes skipped", .{person_door.max_line_bytes});
                    _ = reader.discardDelimiterInclusive('\n') catch break;
                    continue;
                },
                else => break,
            } orelse break;
            const text = std.mem.trim(u8, line, " \r\t");
            if (std.mem.eql(u8, text, "stop")) break;
            if (std.mem.startsWith(u8, text, person_door.prefix)) {
                self.door.push(text[person_door.prefix.len..]);
                self.session.mailbox.wake();
            } else if (std.mem.startsWith(u8, text, "picture ")) {
                const parsed = parsePicture(text["picture ".len..]) orelse {
                    log.warn("worker: a picture line it cannot read: {s}", .{text});
                    continue;
                };
                self.mutex.lockUncancelable(self.io);
                self.picture = parsed;
                self.mutex.unlock(self.io);
                self.session.mailbox.wake();
            } else if (std.mem.startsWith(u8, text, "camera ")) {
                const parsed = parseCamera(text["camera ".len..]) orelse {
                    log.warn("worker: a camera line it cannot read: {s}", .{text});
                    continue;
                };
                self.mutex.lockUncancelable(self.io);
                self.camera = parsed;
                self.mutex.unlock(self.io);
                self.session.mailbox.wake();
            }
        }
        self.mutex.lockUncancelable(self.io);
        self.stopping = true;
        self.mutex.unlock(self.io);
        self.session.mailbox.wake();
    }
};

/// What the picture is drawn from.
pub const CameraChoice = union(enum) {
    game,
    pose: api.CameraPose,
};

/// `<position xyz> <forward xyz> <up xyz> <orthographic 0|1> <size>`, or `game`
/// (`workers.cameraLine` writes it). Null for anything else, a NaN included.
pub fn parseCamera(text: []const u8) ?CameraChoice {
    if (std.mem.eql(u8, text, "game")) return .game;
    var numbers: [11]f32 = undefined;
    var words = std.mem.tokenizeScalar(u8, text, ' ');
    for (&numbers) |*number| {
        number.* = std.fmt.parseFloat(f32, words.next() orelse return null) catch return null;
        if (!std.math.isFinite(number.*)) return null;
    }
    if (words.next() != null) return null;
    return .{ .pose = .{
        .position = numbers[0..3].*,
        .forward = numbers[3..6].*,
        .up = numbers[6..9].*,
        .orthographic = numbers[9] != 0,
        .ortho_size = if (numbers[10] > 0) numbers[10] else 10,
    } };
}

/// `<path> <width> <height> <interval ms>`, or `off` (a zero width).
pub fn parsePicture(text: []const u8) ?Picture {
    if (std.mem.eql(u8, text, "off")) return .{};
    var words = std.mem.splitBackwardsScalar(u8, text, ' ');
    const interval = std.fmt.parseInt(u32, words.next() orelse return null, 10) catch return null;
    const height = std.fmt.parseInt(u32, words.next() orelse return null, 10) catch return null;
    const width = std.fmt.parseInt(u32, words.next() orelse return null, 10) catch return null;
    const path = words.rest();
    var picture: Picture = .{ .width = width, .height = height, .interval_ms = @max(interval, 1) };
    if (path.len == 0 or path.len > picture.path.len) return null;
    if (width == 0 or height == 0 or width > picture_ring.max_width or height > picture_ring.max_height) return null;
    @memcpy(picture.path[0..path.len], path);
    picture.path_len = path.len;
    return picture;
}

pub fn run(init: std.process.Init, folder: []const u8, out: *Writer) !u8 {
    const io = init.io;
    const gpa = init.gpa;

    // Room for the person's longest line (`person_door.max_line_bytes`).
    const stdin_buffer = try gpa.alloc(u8, person_door.max_line_bytes);
    defer gpa.free(stdin_buffer);
    var stdin = std.Io.File.stdin().readerStreaming(io, stdin_buffer);
    const line = stdin.interface.takeDelimiter('\n') catch null orelse {
        try out.writeAll("zigame worker: the editor starts this, and hands it its token on standard input\n");
        return exit_failure;
    };
    const handshake = std.json.parseFromSlice(workers.Handshake, gpa, line, .{ .allocate = .alloc_always }) catch {
        try out.writeAll("zigame worker: standard input's first line is not a handshake\n");
        return exit_failure;
    };
    defer handshake.deinit();
    if (handshake.value.token.len != 64) {
        try out.writeAll("zigame worker: the handshake's token is not 64 hex digits\n");
        return exit_failure;
    }
    var token: [64]u8 = undefined;
    @memcpy(&token, handshake.value.token);

    const session = (try command_session.openSessionUntrusted(init, folder, out, .{ .trusted = handshake.value.trusted })) orelse return exit_failure;
    defer session.deinit();
    session.loadDefaultScene() catch |err| log.warn("worker: start scene not loaded: {s}", .{@errorName(err)});

    var renderer: ?headless.SessionRenderer = headless.SessionRenderer.init(gpa, session.project.root) catch |err| blk: {
        log.info("worker: no GPU ({s}); screenshots and the picture are unavailable", .{@errorName(err)});
        break :blk null;
    };
    defer if (renderer) |*live| live.deinit();
    if (renderer) |*live| session.setRenderer(live.renderer());
    // The History list is the main project's: a merge is pictured there.
    session.pictures.enabled = false;
    // A long suite's files run beside each other (`ops/test_children.zig`).
    session.play_tests.allowHelpers(io);

    const server = server_mod.Server.start(gpa, .{
        .port = 0,
        .io = io,
        .project_dir = session.project.root,
        .bearer_token = &token,
        // What the person changes in this lane, told on its agent's next answer;
        // its calls open and close their windows on this lane's own trail.
        .edit_trail = &session.edit_trail,
        // What Blender made meanwhile, the same.
        .job_note = .{ .ctx = &session.blender_jobs.news, .take = blender_background.takeNews },
    }, session.threadSafeOps()) catch |err| {
        try out.print("zigame worker: cannot serve: {s}\n", .{@errorName(err)});
        return exit_failure;
    };
    defer server.stop();
    defer session.mailbox.close();
    // The loop below steps Blender's jobs, with a picture to draw or none.
    session.blender_jobs.host_steps = true;

    var door: person_door.Door = .{ .allocator = gpa, .io = io };
    defer door.deinit();
    var control: Control = .{ .io = io, .session = session, .door = &door };
    const control_thread = try std.Thread.spawn(.{}, Control.read, .{ &control, &stdin.interface });
    // It ends with standard input (or a `stop` line), which is what ends the
    // loop below: joined there. A worker that fails before it serves exits.
    errdefer control_thread.detach();

    try out.print("{{\"port\":{d},\"pid\":{d}}}\n", .{ server.port(), processId() });
    try out.flush();
    log.info("worker for lane '{s}' serves on port {d}", .{ handshake.value.lane, server.port() });

    var picture: Picture = .{};
    var camera: CameraChoice = .game;
    var ring: ?picture_ring.Writer = null;
    defer if (ring) |*open| open.close(io);
    var pace: picture_pace.Pace = .{ .interval_ms = 0 };
    // What the picture last drawn showed: the world's revision, playing or not.
    var drawn_revision: u64 = 0;
    var last_tick = std.Io.Timestamp.now(io, .awake);
    while (true) {
        const taken = control.take();
        if (taken.stopping) break;
        // The person's edits in this lane's view, in order, before anything else.
        if (door.run(session, out)) pace.moved();
        if (taken.camera) |asked| {
            camera = asked;
            pace.moved();
        }
        if (taken.picture) |asked| {
            if (ring) |*open| open.close(io);
            ring = null;
            picture = asked;
            pace = .{ .interval_ms = asked.interval_ms };
            if (asked.width != 0) {
                ring = picture_ring.Writer.create(io, asked.path[0..asked.path_len], asked.width, asked.height) catch |err| blk: {
                    log.warn("worker: picture ring not made: {s}", .{@errorName(err)});
                    break :blk null;
                };
            }
        }
        if (ring) |*open| {
            if (session.pump() > 0) pace.moved();
            const now = std.Io.Timestamp.now(io, .awake);
            const elapsed: f64 = @as(f64, @floatFromInt(last_tick.durationTo(now).toNanoseconds())) / std.time.ns_per_s;
            last_tick = now;
            // Every host advances once a frame, playing or not: stopped, it is what
            // puts a bound label's value (and a crowd, a garment) in the picture.
            _ = session.advance(elapsed);
            const revision = session.world.write_revision;
            if (revision != drawn_revision) pace.moved();
            const began = now.toMilliseconds();
            if (pace.wait(began) == 0) {
                drawn_revision = revision;
                publishFrame(gpa, session, open, picture, camera, &pace, began) catch |err| log.warn("worker: frame not published: {s}", .{@errorName(err)});
            }
            door.tellRevision(session, out, true);
            // To the next picture, or to the first call that arrives. At the
            // view's rate at most: a file saved on disk is noticed by a pass.
            session.mailbox.waitFor(@min(pace.wait(std.Io.Timestamp.now(io, .awake).toMilliseconds()), picture.interval_ms));
        } else {
            door.tellRevision(session, out, false);
            _ = session.pumpBlocking();
            door.tellRevision(session, out, false);
            last_tick = std.Io.Timestamp.now(io, .awake);
        }
    }
    control_thread.join();
    log.info("worker for lane '{s}' stops", .{handshake.value.lane});
    return exit_ok;
}

/// Draw the lane's picture into its ring, and tell `pace` what came out.
fn publishFrame(gpa: std.mem.Allocator, session: *ops_mod.Session, ring: *picture_ring.Writer, picture: Picture, camera: CameraChoice, pace: *picture_pace.Pace, began_ms: i64) !void {
    const playing = session.play_state != .stopped;
    errdefer pace.drew(began_ms, "", playing);
    const renderer = session.renderer orelse return error.NoRenderer;
    const started = std.Io.Timestamp.now(session.io, .awake);
    const pixels = switch (camera) {
        .game => try renderer.renderSession(gpa, session, .game, picture.width, picture.height),
        // A renderer with no posed render draws the game's camera instead.
        .pose => |pose| renderer.renderPose(gpa, session, pose, picture.width, picture.height) catch |err| switch (err) {
            error.NotSupported => try renderer.renderSession(gpa, session, .game, picture.width, picture.height),
            else => return err,
        },
    };
    defer gpa.free(pixels);
    const elapsed = started.durationTo(std.Io.Timestamp.now(session.io, .awake)).toNanoseconds();
    const render_us: u32 = @intCast(std.math.clamp(@divFloor(elapsed, 1000), 0, std.math.maxInt(u32)));
    _ = try ring.publish(session.io, pixels, render_us);
    pace.drew(began_ms, pixels, playing);
}

fn processId() i64 {
    return switch (@import("builtin").os.tag) {
        .windows => std.os.windows.GetCurrentProcessId(),
        .linux => std.os.linux.getpid(),
        else => std.c.getpid(),
    };
}
