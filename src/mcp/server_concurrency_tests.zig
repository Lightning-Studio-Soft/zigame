//! **One stuck call never freezes the others**.
//! The baseline run of 2026-10-10 (docs/
//! GAME_QUALITY.md, shortfall 3): while `inject_input` waited for its approval
//! card, `step`, `eval`, `get_state` and every shell call timed out, because the
//! server served one connection at a time and the `approve` bridge held it for
//! up to ten minutes; an outside client that connected and stalled froze the
//! agent for minutes. These tests hold the server to serving connections side by
//! side, cutting a stalled one off at its deadline, and stopping with a call in
//! flight.
//!
//! Every wait here is bounded: a call that would hang is made on its own thread
//! and the test gives up on it after `patience_ms`, then unblocks the server so
//! the suite winds down instead of hanging.
const std = @import("std");
const server_mod = @import("server.zig");
const stub_ops = @import("stub_ops.zig");
const tools = @import("tools.zig");

const testing = std.testing;
const io = testing.io;
const Server = server_mod.Server;

/// How long a test waits for something that must happen at once before it
/// calls it stuck: a minute, because the whole suite may be running on a busy
/// machine. Patience, not a limit on speed: a passing test stops at its answer.
const patience_ms: u32 = 60_000;

const approve_body = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"approve\",\"arguments\":{\"tool_name\":\"Bash\",\"input\":{\"command\":\"ls\"},\"tool_use_id\":\"toolu_1\"}}}";
const list_body = "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tools/call\",\"params\":{\"name\":\"list_entities\",\"arguments\":{}}}";
const ping_body = "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"ping\"}";

test "an approve waiting on its card does not hold up list_entities" {
    var approver: GatedApprover = .{};
    var harness = try Harness.start(.{ .approve = approver.handler() });
    defer harness.stop();

    var asking: Call = .{ .port = harness.server.port(), .body = approve_body };
    try asking.start();
    const card_up = waitForCount(&approver.entered, 1);

    // The card is up and nobody has clicked it. Another call must answer now.
    var listing: Call = .{ .port = harness.server.port(), .body = list_body };
    try listing.start();
    const answered = card_up and listing.waitDone(patience_ms);

    // The person clicks Allow; both calls finish either way.
    approver.release();
    asking.join();
    listing.join();

    try testing.expect(card_up);
    if (!answered) {
        std.debug.print("list_entities did not answer within {d} ms while an approve waited on its card\n", .{patience_ms});
        return error.CallHeldUp;
    }
    try testing.expectEqual(std.http.Status.ok, listing.status);
    try testing.expect(std.mem.indexOf(u8, listing.reply(), "Main Camera") != null);
    try testing.expectEqual(std.http.Status.ok, asking.status);
    try testing.expect(std.mem.indexOf(u8, asking.reply(), "allow") != null);
}

test "a client that sends half a request and stalls does not hold up another call" {
    var harness = try Harness.start(.{});
    defer harness.stop();

    var stalled = try StalledClient.open(harness.server.port());
    defer stalled.close();
    // Let the listener take the stalled connection first.
    sleepMs(100);

    var pinging: Call = .{ .port = harness.server.port(), .body = ping_body };
    try pinging.start();
    const answered = pinging.waitDone(patience_ms);
    // The stalled client gives up its half: a server stuck on it reads the end
    // of the stream and moves on, so the ping finishes either way.
    stalled.finishSending();
    pinging.join();

    if (!answered) {
        std.debug.print("ping did not answer within {d} ms while another client stalled mid-request\n", .{patience_ms});
        return error.CallHeldUp;
    }
    try testing.expectEqual(std.http.Status.ok, pinging.status);
}

test "adversarial-gpu: mcp.Server started with default io serves a ping while another client stalls" {
    const stub = try stub_ops.StubOps.create(testing.allocator, io);
    defer stub.destroy();
    // No explicit `.io`: Server owns its Threaded instance and must still serve concurrently.
    const server = try Server.start(testing.allocator, .{ .port = 0 }, stub.ops());
    defer server.stop();

    var stalled = try StalledClient.open(server.port());
    defer stalled.close();
    sleepMs(100);

    var pinging: Call = .{ .port = server.port(), .body = ping_body };
    try pinging.start();
    const answered = pinging.waitDone(patience_ms);
    stalled.finishSending();
    pinging.join();

    if (!answered) return error.CallHeldUp;
    try testing.expectEqual(std.http.Status.ok, pinging.status);
}

test "stop returns with an approve in flight and a stalled client connected" {
    var approver: GatedApprover = .{};
    var harness = try Harness.start(.{ .approve = approver.handler() });
    defer harness.stop();

    var asking: Call = .{ .port = harness.server.port(), .body = approve_body };
    try asking.start();
    const card_up = waitForCount(&approver.entered, 1);
    var stalled = try StalledClient.open(harness.server.port());
    defer stalled.close();
    sleepMs(100);

    // Stop on a thread of its own, so a hang is a failure and not a hung suite.
    var stopping: Stopper = .{ .server = harness.server };
    try stopping.start();
    const stopped = stopping.waitDone(patience_ms);
    if (!stopped) {
        // Unblock a server that is stuck, so the test can end.
        approver.release();
        stalled.finishSending();
    }
    stopping.join();
    harness.stopped = true;
    asking.join();

    try testing.expect(card_up);
    if (!stopped) {
        std.debug.print("stop did not return within {d} ms with an approve in flight and a stalled client\n", .{patience_ms});
        return error.StopHeldUp;
    }
    // The waiting approve was told the session ended (its card goes away),
    // rather than left waiting for a click nobody can give.
    try testing.expectEqual(@as(u32, 1), approver.canceled.load(.acquire));
}

test "a client that stalls mid-request is cut off at its read deadline, not before" {
    var harness = try Harness.start(.{ .read_timeout_ms = 300 });
    defer harness.stop();
    var stalled = try StalledClient.open(harness.server.port());
    defer stalled.close();
    var watching: EndWatch = .{ .stream = stalled.stream };
    try watching.start();
    const cut_off = watching.waitDone(patience_ms);
    // A server that never cuts it off reads the end of the stream instead.
    if (!cut_off) stalled.finishSending();
    watching.join();
    if (!cut_off) {
        std.debug.print("a client that stalled mid-request was still connected after {d} ms\n", .{patience_ms});
        return error.NeverCutOff;
    }
    try testing.expect(watching.elapsed_ms >= 250);
}

test "past max_connections one more is answered 503, and a freed slot serves again" {
    // The read deadline is the suite's patience, so the stalled client holds
    // its slot until it stops sending, however slow the machine.
    var harness = try Harness.start(.{ .max_connections = 1, .read_timeout_ms = patience_ms });
    defer harness.stop();
    var stalled = try StalledClient.open(harness.server.port());
    defer stalled.close();
    // The stalled client holds the only slot.
    try waitActive(harness.server, 1);
    var refused: Call = .{ .port = harness.server.port(), .body = ping_body };
    try refused.start();
    const answered = refused.waitDone(patience_ms);
    stalled.finishSending();
    refused.join();
    try testing.expect(answered);
    if (refused.failure) |err| std.debug.print("the refused call failed: {s}\n", .{@errorName(err)});
    try testing.expectEqual(std.http.Status.service_unavailable, refused.status);

    // Once the stalled client stops sending, its slot serves the next call.
    try waitActive(harness.server, 0);
    var served: Call = .{ .port = harness.server.port(), .body = ping_body };
    try served.start();
    const served_in_time = served.waitDone(patience_ms);
    served.join();
    try testing.expect(served_in_time);
    try testing.expectEqual(std.http.Status.ok, served.status);
}

test "two screenshots without a path never get the same file, however close together" {
    // Served side by side, two `screenshot` calls can name their default file
    // in the same millisecond; the second would then overwrite the first's
    // picture before the first read it back.
    const stub = try stub_ops.StubOps.create(testing.allocator, io);
    defer stub.destroy();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const ctx: tools.Context = .{ .arena = arena_state.allocator(), .io = io, .ops = stub.ops() };
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    defer seen.deinit(testing.allocator);
    for (0..2000) |_| {
        const path = try tools.defaultScreenshotPath(ctx);
        const entry = try seen.getOrPut(testing.allocator, path);
        if (entry.found_existing) {
            std.debug.print("two screenshots were both named {s}\n", .{path});
            return error.SameScreenshotPath;
        }
        try testing.expect(std.mem.startsWith(u8, path, ".zigame/screenshots/"));
        try testing.expect(std.mem.endsWith(u8, path, ".png"));
    }
}

/// A stub-backed server on an ephemeral port.
const Harness = struct {
    stub: *stub_ops.StubOps,
    server: *Server,
    /// The test stopped the server itself (`Stopper`).
    stopped: bool = false,

    fn start(options: server_mod.Options) !Harness {
        const stub = try stub_ops.StubOps.create(testing.allocator, io);
        errdefer stub.destroy();
        var chosen = options;
        chosen.port = 0;
        chosen.io = io;
        const server = try Server.start(testing.allocator, chosen, stub.ops());
        return .{ .stub = stub, .server = server };
    }

    fn stop(self: *Harness) void {
        if (!self.stopped) self.server.stop();
        self.stub.destroy();
    }
};

/// An `approve` handler that holds its call until the test releases it, or
/// the call is canceled — the editor's card, waiting for a click.
const GatedApprover = struct {
    mutex: std.Io.Mutex = .init,
    opened: std.Io.Condition = .init,
    released: bool = false,
    entered: std.atomic.Value(u32) = .init(0),
    canceled: std.atomic.Value(u32) = .init(0),

    fn handler(self: *GatedApprover) server_mod.ApproveHandler {
        return .{ .ctx = self, .call = call };
    }

    fn call(ctx: *anyopaque, allocator: std.mem.Allocator, request: tools.ApprovalRequest) error{OutOfMemory}![]u8 {
        const self: *GatedApprover = @ptrCast(@alignCast(ctx));
        _ = self.entered.fetchAdd(1, .acq_rel);
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        while (!self.released) {
            self.opened.wait(io, &self.mutex) catch {
                _ = self.canceled.fetchAdd(1, .acq_rel);
                return allocator.dupe(u8, "{\"behavior\":\"deny\",\"message\":\"the editor session ended\"}");
            };
        }
        return std.fmt.allocPrint(allocator, "{{\"behavior\":\"allow\",\"updatedInput\":{s}}}", .{request.input_json});
    }

    fn release(self: *GatedApprover) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        self.released = true;
        self.opened.broadcast(io);
    }
};

/// One HTTP call made on its own thread, so a test can wait for it with a
/// deadline instead of hanging on it.
const Call = struct {
    port: u16,
    body: []const u8,
    status: std.http.Status = .internal_server_error,
    failure: ?anyerror = null,
    buffer: [16 * 1024]u8 = undefined,
    length: usize = 0,
    done: std.atomic.Value(bool) = .init(false),
    thread: ?std.Thread = null,

    fn start(self: *Call) !void {
        self.thread = try std.Thread.spawn(.{}, run, .{self});
    }

    fn run(self: *Call) void {
        defer self.done.store(true, .release);
        var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var client: std.http.Client = .{ .allocator = arena, .io = io };
        defer client.deinit();
        const url = std.fmt.allocPrint(arena, "http://127.0.0.1:{d}/mcp", .{self.port}) catch |err| {
            self.failure = err;
            return;
        };
        var response: std.Io.Writer.Allocating = .init(arena);
        const result = client.fetch(.{
            .location = .{ .url = url },
            .method = .POST,
            .payload = self.body,
            .keep_alive = false,
            .headers = .{ .content_type = .{ .override = "application/json" } },
            .extra_headers = &.{.{ .name = "accept", .value = "application/json, text/event-stream" }},
            .response_writer = &response.writer,
        }) catch |err| {
            self.failure = err;
            return;
        };
        self.status = result.status;
        const written = response.written();
        self.length = @min(written.len, self.buffer.len);
        @memcpy(self.buffer[0..self.length], written[0..self.length]);
    }

    fn reply(self: *const Call) []const u8 {
        return self.buffer[0..self.length];
    }

    fn waitDone(self: *Call, milliseconds: u32) bool {
        return waitForFlag(&self.done, milliseconds);
    }

    fn join(self: *Call) void {
        if (self.thread) |thread| thread.join();
        self.thread = null;
    }
};

/// `Server.stop` on a thread of its own.
const Stopper = struct {
    server: *Server,
    done: std.atomic.Value(bool) = .init(false),
    thread: ?std.Thread = null,

    fn start(self: *Stopper) !void {
        self.thread = try std.Thread.spawn(.{}, run, .{self});
    }

    fn run(self: *Stopper) void {
        self.server.stop();
        self.done.store(true, .release);
    }

    fn waitDone(self: *Stopper, milliseconds: u32) bool {
        return waitForFlag(&self.done, milliseconds);
    }

    fn join(self: *Stopper) void {
        if (self.thread) |thread| thread.join();
        self.thread = null;
    }
};

/// A client that sends a request head promising a body, the first few bytes
/// of that body, and then nothing — the outside probe that stalled the agent
/// in the baseline run.
const StalledClient = struct {
    stream: std.Io.net.Stream,

    const half_request = "POST /mcp HTTP/1.1\r\nhost: 127.0.0.1\r\ncontent-type: application/json\r\naccept: application/json\r\ncontent-length: 64\r\n\r\n{\"jsonrpc\":";

    fn open(port: u16) !StalledClient {
        const address = try std.Io.net.IpAddress.parse("127.0.0.1", port);
        const stream = try address.connect(io, .{ .mode = .stream });
        errdefer stream.close(io);
        var buffer: [256]u8 = undefined;
        var writer = stream.writer(io, &buffer);
        try writer.interface.writeAll(half_request);
        try writer.interface.flush();
        return .{ .stream = stream };
    }

    /// Ends the sending half: a server reading the body sees the stream end.
    fn finishSending(self: *StalledClient) void {
        self.stream.shutdown(io, .send) catch {};
    }

    fn close(self: *StalledClient) void {
        self.stream.close(io);
    }
};

/// Reads a connection until the server ends it (the end of the stream, or a
/// reset), on its own thread, and says how long that took.
const EndWatch = struct {
    stream: std.Io.net.Stream,
    elapsed_ms: i64 = 0,
    done: std.atomic.Value(bool) = .init(false),
    thread: ?std.Thread = null,

    fn start(self: *EndWatch) !void {
        self.thread = try std.Thread.spawn(.{}, run, .{self});
    }

    fn run(self: *EndWatch) void {
        defer self.done.store(true, .release);
        const started = std.Io.Clock.awake.now(io);
        var buffer: [256]u8 = undefined;
        while (true) {
            var parts = [_][]u8{&buffer};
            const count = self.stream.read(io, &parts) catch break;
            if (count == 0) break;
        }
        self.elapsed_ms = started.durationTo(std.Io.Clock.awake.now(io)).toMilliseconds();
    }

    fn waitDone(self: *EndWatch, milliseconds: u32) bool {
        return waitForFlag(&self.done, milliseconds);
    }

    fn join(self: *EndWatch) void {
        if (self.thread) |thread| thread.join();
        self.thread = null;
    }
};

/// Waits until the server holds `count` connections (`patience_ms` at most):
/// the state a test needs, not a sleep that guesses how long it takes.
fn waitActive(server: *Server, count: u32) !void {
    var waited: u32 = 0;
    while (server.active.load(.acquire) != count) : (waited += 5) {
        if (waited >= patience_ms) return error.TestTimedOut;
        sleepMs(5);
    }
}

fn sleepMs(milliseconds: i64) void {
    std.Io.sleep(io, .fromMilliseconds(milliseconds), .awake) catch {};
}

/// Polls `flag` until it is set or `milliseconds` pass.
fn waitForFlag(flag: *std.atomic.Value(bool), milliseconds: u32) bool {
    var waited: u32 = 0;
    while (!flag.load(.acquire)) {
        if (waited >= milliseconds) return false;
        sleepMs(5);
        waited += 5;
    }
    return true;
}

/// Polls `counter` until it reaches `wanted` or `patience_ms` pass.
fn waitForCount(counter: *std.atomic.Value(u32), wanted: u32) bool {
    var waited: u32 = 0;
    while (counter.load(.acquire) < wanted) {
        if (waited >= patience_ms) return false;
        sleepMs(5);
        waited += 5;
    }
    return true;
}
