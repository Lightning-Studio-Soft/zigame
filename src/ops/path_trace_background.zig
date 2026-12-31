//! **A path-traced `screenshot` between the frames** (docs/RENDERING.md → "Path
//! tracing"). The agent's `screenshot` reaches the Session through the mailbox, whose
//! owner in the editor is the frame: with its paths followed there in line, one picture
//! held the window and every other call for a minute. So the Session's mailbox hands it
//! here (`Mailbox.Deferrer`, ahead of `replay_background.zig`'s), in three parts:
//!
//! - **The start**: a render gets the picture ready (`path_trace_ops.start`), once
//!   nothing about it is refused.
//! - **The paths**, for a share of every frame (`step`, from `Session.pump`, and
//!   `Renderer.followPaths`).
//! - **The end**: one more render shows the picture as of its start, and it is written
//!   and answered as any other.
//!
//! One picture is made at a time; a second one waits its turn. Only a host that pumps
//! once a frame sets `host_steps`: elsewhere, and with a renderer that can't stop in the
//! middle, the call runs in line. Closing fails a call still waiting.
const std = @import("std");
const ops_mod = @import("ops.zig");
const api = @import("api.zig");
const picture_errors = @import("picture_errors.zig");
const mailbox_mod = @import("mailbox.zig");
const path_trace_ops = @import("path_trace_ops.zig");
const replay_background = @import("replay_background.zig");

const log = @import("../util/log.zig").scoped(.ops);

const Session = ops_mod.Session;
const Mailbox = mailbox_mod.Mailbox;
const Request = Mailbox.Request;

/// The least and the most of a frame that goes into a picture.
const least_share = 8 * std.time.ns_per_ms;
const most_share = 250 * std.time.ns_per_ms;

/// How long a picture's paths are followed after `rest` nanoseconds in which the host
/// did its own work: half as long, so that two thirds of the time stay the window's. A
/// hidden window, whose frames are far apart, gives more than one that is looked at.
pub fn shareOf(rest: u64) u64 {
    return std.math.clamp(rest / 2, least_share, most_share);
}

/// `Session.path_pictures`.
pub const Jobs = struct {
    /// A host pumps once a frame (`Session.pump`). False (`zigame mcp`, the CLI, a
    /// test): in line.
    host_steps: bool = false,
    /// The call whose picture is being made, one at a time.
    running: ?*Request = null,
    /// When it last had its share of a frame.
    worked: std.Io.Timestamp = .zero,
    /// The calls waiting their turn, oldest first (`Session.allocator`).
    waiting: std.ArrayList(*Request) = .empty,

    /// Owner thread, from the mailbox: take `request` (true: it is answered later).
    /// False leaves it to run in line.
    fn take(self: *Jobs, session: *Session, request: *Request) bool {
        if (!self.host_steps or request.call != .screenshot) return false;
        if (request.call.screenshot.request.path_traced == null) return false;
        const renderer = session.renderer orelse return false;
        if (renderer.vtable.followPaths == null) return false;
        path_trace_ops.check(session, request.call.screenshot.request) catch |err| {
            answer(session, request, err);
            return true;
        };
        if (self.running != null) {
            // Not even room to wait: in line, as before.
            self.waiting.append(session.allocator, request) catch return false;
            return true;
        }
        self.begin(session, request);
        return true;
    }

    fn begin(self: *Jobs, session: *Session, request: *Request) void {
        path_trace_ops.start(session, request.call.screenshot.request) catch |err| return answer(session, request, err);
        self.running = request;
        self.worked = .now(session.io, .awake);
        log.info("screenshot: light's paths are followed between the frames", .{});
    }

    /// Owner thread: go on with the picture, for a share of this frame or to its end,
    /// and start the next one once it is written.
    fn go(self: *Jobs, session: *Session, frame: bool) void {
        if (self.running) |request| {
            const rest: u64 = @intCast(@max(self.worked.untilNow(session.io, .awake).toNanoseconds(), 0));
            const followed = follow(session, if (frame) shareOf(rest) else std.math.maxInt(u64));
            self.worked = .now(session.io, .awake);
            if (followed catch true) {
                self.running = null;
                const shot = request.call.screenshot.request;
                answer(session, request, if (followed) |_| path_trace_ops.finish(session, shot) else |err| err);
            }
        }
        while (self.running == null and self.waiting.items.len > 0) {
            self.begin(session, self.waiting.orderedRemove(0));
        }
    }

    /// Owner thread (`Mailbox.close`, `deinit`): fail every call still waiting. What is
    /// made of the picture goes with the renderer.
    pub fn abandon(self: *Jobs, session: *Session) void {
        if (self.running) |request| session.mailbox.fail(request);
        self.running = null;
        for (self.waiting.items) |request| session.mailbox.fail(request);
        self.waiting.clearRetainingCapacity();
    }

    pub fn deinit(self: *Jobs, session: *Session) void {
        self.abandon(session);
        self.waiting.deinit(session.allocator);
        self.* = .{};
    }
};

/// True once every path of the picture is followed.
fn follow(session: *Session, nanoseconds: u64) api.Error!bool {
    const renderer = session.renderer orelse return error.NotSupported;
    return renderer.followPaths(nanoseconds) catch |err| {
        log.err("screenshot: light's paths: {s}", .{picture_errors.words(err)});
        return picture_errors.of(err);
    };
}

fn answer(session: *Session, request: *Request, result: api.Error!void) void {
    request.call.screenshot.result = result;
    session.mailbox.answer(request);
}

// ─── the Session's hooks ─────────────────────────────────────────────────

/// From `Session.pump` (`frame` true: a host that pumps once a frame, from then on a
/// path-traced `screenshot` is made between them) and `Session.pumpBlocking` (false).
pub fn step(session: *Session, frame: bool) void {
    const jobs = &session.path_pictures;
    if (frame) jobs.host_steps = true;
    jobs.go(session, frame);
}

/// What `Session.open` installs on its mailbox: pictures first, then the recordings'
/// (which hand on to the merges', the tests', the lanes' and Blender's).
pub fn deferrer(session: *Session) Mailbox.Deferrer {
    return .{ .ctx = session, .take = takeCall, .close = closeCalls };
}

fn takeCall(ctx: *anyopaque, request: *Request) bool {
    const session: *Session = @ptrCast(@alignCast(ctx));
    if (session.path_pictures.take(session, request)) return true;
    const next = replay_background.deferrer(session);
    return next.take(next.ctx, request);
}

fn closeCalls(ctx: *anyopaque) void {
    const session: *Session = @ptrCast(@alignCast(ctx));
    session.path_pictures.abandon(session);
    const next = replay_background.deferrer(session);
    next.close(next.ctx);
}

test {
    _ = @import("path_trace_background_tests.zig");
}
