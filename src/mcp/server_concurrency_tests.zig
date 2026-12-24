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
//! No wait here has a deadline: a call that could hang is made on its own
//! thread and the test waits for its answer, so a server that freezes hangs the
//! test, and the hang stop names the wait (`Patience` says what it waits for
//! once a minute). A busy machine answers late, never wrongly.
const std = @import("std");
const server_mod = @import("server.zig");
const stub_ops = @import("stub_ops.zig");
const tools = @import("tools.zig");
const Patience = @import("../harness/patience.zig").Patience;

const testing = std.testing;
const io = testing.io;
const Server = server_mod.Server;

const approve_body = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"approve\",\"arguments\":{\"tool_name\":\"Bash\",\"input\":{\"command\":\"ls\"},\"tool_use_id\":\"toolu_1\"}}}";
const list_body = "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tools/call\",\"params\":{\"name\":\"list_entities\",\"arguments\":{}}}";
const ping_body = "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"ping\"}";

test "an approve waiting on its card does not hold up list_entities" {
    var approver: GatedApprover = .{};
    var harness = try Harness.start(.{ .approve = approver.handler() });
    defer harness.stop();

    var asking: Call = .{ .port = harness.server.port(), .body = approve_body };
    try asking.start();
    waitForCount(&approver.entered, 1, "the approve to reach its card");

    // The card is up and nobody has clicked it. Another call must answer now.
    var listing: Call = .{ .port = harness.server.port(), .body = list_body };
    try listing.start();
    listing.waitDone("list_entities while an approve waits on its card");

    // The person clicks Allow.
    approver.release();
    asking.join();
    listing.join();

    try testing.expectEqual(std.http.Status.ok, listing.status);
    try testing.expect(std.mem.indexOf(u8, listing.reply(), "Main Camera") != null);
    try testing.expectEqual(std.http.Status.ok, asking.status);
    try testing.expect(std.mem.indexOf(u8, asking.reply(), "allow") != null);
}

test "a client that sends half a request and stalls does not hold up another call" {
    // A read deadline that never comes: the stalled client holds its
    // connection until it stops sending, however slow the machine.
    var harness = try Harness.start(.{ .read_timeout_ms = std.math.maxInt(u32) });
    defer harness.stop();

    var stalled = try StalledClient.open(harness.server.port());
    defer stalled.close();
    // The listener takes the stalled connection first.
    waitActive(harness.server, 1, "the server to take the stalled client");

    var pinging: Call = .{ .port = harness.server.port(), .body = ping_body };
    try pinging.start();
    pinging.waitDone("a ping while another client stalls mid-request");
    stalled.finishSending();
    pinging.join();
    try testing.expectEqual(std.http.Status.ok, pinging.status);
}

test "adversarial-gpu: mcp.Server started with default io serves a ping while another client stalls" {
    const stub = try stub_ops.StubOps.create(testing.allocator, io);
    defer stub.destroy();
    // No explicit `.io`: Server owns its Threaded instance and must still serve concurrently.
    const server = try Server.start(testing.allocator, .{ .port = 0, .read_timeout_ms = std.math.maxInt(u32) }, stub.ops());
    defer server.stop();

    var stalled = try StalledClient.open(server.port());
    defer stalled.close();
    waitActive(server, 1, "the server to take the stalled client");

    var pinging: Call = .{ .port = server.port(), .body = ping_body };
    try pinging.start();
    pinging.waitDone("a ping while another client stalls, on the server's own io");
    stalled.finishSending();
    pinging.join();
    try testing.expectEqual(std.http.Status.ok, pinging.status);
}

test "stop returns with an approve in flight and a stalled client connected" {
    var approver: GatedApprover = .{};
    // The stalled client is still connected when stop comes, however slow
    // the machine.
    var harness = try Harness.start(.{ .approve = approver.handler(), .read_timeout_ms = std.math.maxInt(u32) });
    defer harness.stop();

    var asking: Call = .{ .port = harness.server.port(), .body = approve_body };
    try asking.start();
    waitForCount(&approver.entered, 1, "the approve to reach its card");
    var stalled = try StalledClient.open(harness.server.port());
    defer stalled.close();
    waitActive(harness.server, 2, "the server to take the stalled client beside the approve");

    // Stop on a thread of its own, so the wait names what it waits for.
    var stopping: Stopper = .{ .server = harness.server };
    try stopping.start();
    stopping.waitDone("stop with an approve in flight and a stalled client");
    stopping.join();
    harness.stopped = true;
    asking.join();

    // The waiting approve was told the session ended (its card goes away),
    // rather than left waiting for a click nobody can give.
    try testing.expectEqual(@as(u32, 1), approver.canceled.load(.acquire));
}

test "stop ends a stalled client and a waiting card itself, when its cancel reaches neither" {
    // On arm64 a group's cancel can pass by a task that has only just begun;
    // here it always does.
    var deaf: DeafGroup = .init();
    defer deaf.deinit();
    var approver: GatedApprover = .{};
    var harness = try Harness.start(.{ .io = deaf.deafIo(), .approve = approver.handler(), .read_timeout_ms = std.math.maxInt(u32) });
    defer harness.stop();
    DeafGroup.group = &harness.server.connections;

    var asking: Call = .{ .port = harness.server.port(), .body = approve_body };
    try asking.start();
    waitForCount(&approver.entered, 1, "the approve to reach its card");
    var stalled = try StalledClient.open(harness.server.port());
    defer stalled.close();
    waitActive(harness.server, 2, "the server to take the stalled client beside the approve");

    var stopping: Stopper = .{ .server = harness.server };
    try stopping.start();
    stopping.waitDone("stop with a cancel that reaches nobody");
    stopping.join();
    harness.stopped = true;
    asking.join();
    try testing.expectEqual(@as(u32, 1), approver.canceled.load(.acquire));
}

test "stop ends a stalled client's read through its socket, when no cancel reaches anybody at all" {
    // On Windows only a cancel may end a read (`Exchange.end`).
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    // The race a connection waits on is ended by a cancel too, and that one can
    // pass its reader by just as the group's can pass a connection by.
    var deaf: DeafGroup = .init();
    defer deaf.deinit();
    DeafGroup.every = true;
    var harness = try Harness.start(.{ .io = deaf.deafIo(), .read_timeout_ms = std.math.maxInt(u32) });
    defer harness.stop();
    var stalled = try StalledClient.open(harness.server.port());
    defer stalled.close();
    // Not only taken: a stop that comes before the read begins has nothing to end.
    DeafGroup.waitHanging(StalledClient.half_request.len, "the server to wait for the rest of the stalled request");

    var stopping: Stopper = .{ .server = harness.server };
    try stopping.start();
    stopping.waitDone("stop with no cancel that reaches anybody");
    stopping.join();
    harness.stopped = true;
}

test "a connection that comes to a server that is stopping is closed unread" {
    var harness = try Harness.start(.{ .read_timeout_ms = std.math.maxInt(u32) });
    defer harness.stop();
    const address = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    var door = try address.listen(io, .{});
    defer door.deinit(io);
    var client = try StalledClient.open(door.socket.address.getPort());
    defer client.close();
    const accepted = try door.accept(io);
    // Accepted a moment before the stop, and begun a moment after it.
    harness.server.stopping.store(true, .release);
    harness.server.admit(accepted);
    waitActive(harness.server, 0, "the connection to be closed");
}

test "a server that takes nobody in any more closes its door, so stop never waits at it behind the others" {
    var harness = try Harness.start(.{});
    defer harness.stop();
    const address = harness.server.listener.socket.address;
    harness.server.stopping.store(true, .release);
    // It ends with the next one that comes, whoever that is, or has not begun
    // yet and ends at once, and then a Mac resets who stands at the door.
    if (address.connect(io, .{ .mode = .stream })) |last| last.close(io) else |err| switch (err) {
        error.ConnectionRefused, error.ConnectionResetByPeer => {},
        else => return err,
    }
    harness.server.wait();
    // At a door that is only not opened, a hundred can stand, and the next one
    // waits two minutes.
    try testing.expectError(error.ConnectionRefused, address.connect(io, .{ .mode = .stream }));
}

test "stop says in the log what it still waits for" {
    var approver: GatedApprover = .{ .deaf = true };
    var harness = try Harness.start(.{ .approve = approver.handler(), .stop_patience_ms = 20 });
    defer harness.stop();
    var asking: Call = .{ .port = harness.server.port(), .body = approve_body };
    try asking.start();
    waitForCount(&approver.entered, 1, "the approve to reach its card");

    var stopping: Stopper = .{ .server = harness.server };
    try stopping.start();
    waitForFlag(&harness.server.told_open, "the log to say what is still open");
    var buffer: [128]u8 = undefined;
    try testing.expectEqualStrings("1 processing", harness.server.stillOpen(&buffer));
    try testing.expect(!stopping.done.load(.acquire));
    approver.release();
    stopping.waitDone("stop once the call has ended");
    stopping.join();
    harness.stopped = true;
    asking.join();
}

test "a client that stalls mid-request is cut off at its read deadline, not before" {
    var harness = try Harness.start(.{ .read_timeout_ms = 300 });
    defer harness.stop();
    var stalled = try StalledClient.open(harness.server.port());
    defer stalled.close();
    var watching: EndWatch = .{ .stream = stalled.stream };
    try watching.start();
    watching.waitDone("the server to cut the stalled client off");
    watching.join();
    try testing.expect(watching.elapsed_ms >= 250);
}

test "past max_connections one more is answered 503, and a freed slot serves again" {
    // A read deadline that never comes: the stalled client holds its slot
    // until it stops sending, however slow the machine.
    var harness = try Harness.start(.{ .max_connections = 1, .read_timeout_ms = std.math.maxInt(u32) });
    defer harness.stop();
    var stalled = try StalledClient.open(harness.server.port());
    defer stalled.close();
    // The stalled client holds the only slot.
    waitActive(harness.server, 1, "the stalled client to hold the only slot");
    var refused: Call = .{ .port = harness.server.port(), .body = ping_body };
    try refused.start();
    refused.waitDone("the call past max_connections to be answered");
    stalled.finishSending();
    refused.join();
    if (refused.failure) |err| std.debug.print("the refused call failed: {s}\n", .{@errorName(err)});
    try testing.expectEqual(std.http.Status.service_unavailable, refused.status);

    // Once the stalled client stops sending, its slot serves the next call.
    waitActive(harness.server, 0, "the stalled client's slot to be freed");
    var served: Call = .{ .port = harness.server.port(), .body = ping_body };
    try served.start();
    served.waitDone("a call in the freed slot");
    served.join();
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
        chosen.io = options.io orelse io;
        const server = try Server.start(testing.allocator, chosen, stub.ops());
        return .{ .stub = stub, .server = server };
    }

    fn stop(self: *Harness) void {
        if (!self.stopped) self.server.stop();
        self.stub.destroy();
    }
};

/// The tests' `Io`, but a cancel of `group` tells nobody: it waits for the
/// tasks to end by themselves.
const DeafGroup = struct {
    vtable: *std.Io.VTable,

    var group: ?*std.Io.Group = null;
    /// No cancel tells anybody, whatever group it is for.
    var every = false;
    /// The server's reads from a socket that have not returned yet.
    var reading: std.atomic.Value(u32) = .init(0);
    /// The bytes those that returned have brought.
    var brought: std.atomic.Value(usize) = .init(0);

    fn init() DeafGroup {
        const vtable = testing.allocator.create(std.Io.VTable) catch @panic("out of memory");
        vtable.* = io.vtable.*;
        vtable.groupCancel = cancelNobody;
        vtable.operate = countReads;
        reading.store(0, .release);
        brought.store(0, .release);
        return .{ .vtable = vtable };
    }

    fn deinit(self: *DeafGroup) void {
        group = null;
        every = false;
        testing.allocator.destroy(self.vtable);
    }

    fn deafIo(self: *const DeafGroup) std.Io {
        return .{ .userdata = io.userdata, .vtable = self.vtable };
    }

    fn cancelNobody(userdata: ?*anyopaque, asked: *std.Io.Group, token: *anyopaque) void {
        if (asked != group and !every) return io.vtable.groupCancel(userdata, asked, token);
        io.vtable.groupAwait(userdata, asked, token) catch {};
    }

    fn countReads(userdata: ?*anyopaque, operation: std.Io.Operation) std.Io.Cancelable!std.Io.Operation.Result {
        if (operation != .net_read) return io.vtable.operate(userdata, operation);
        _ = reading.fetchAdd(1, .acq_rel);
        const result = io.vtable.operate(userdata, operation);
        // In this order, so that who sees the last bytes and then a read sees one that began after them.
        _ = reading.fetchSub(1, .acq_rel);
        if (result) |ended| {
            if (ended.net_read) |bytes| _ = brought.fetchAdd(bytes, .acq_rel) else |_| {}
        } else |_| {}
        return result;
    }

    /// Waits until the server has read `bytes` and hangs in the read after them.
    fn waitHanging(bytes: usize, what: []const u8) void {
        var patience: Patience = .start(io, what);
        while (brought.load(.acquire) < bytes or reading.load(.acquire) == 0) {
            _ = patience.due();
            sleepMs(5);
        }
    }
};

/// An `approve` handler that holds its call until the test releases it, or
/// the call is canceled — the editor's card, waiting for a click.
const GatedApprover = struct {
    mutex: std.Io.Mutex = .init,
    opened: std.Io.Condition = .init,
    released: bool = false,
    /// Waits for `release` alone.
    deaf: bool = false,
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
            if (self.deaf) {
                self.opened.waitUncancelable(io, &self.mutex);
                continue;
            }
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

/// One HTTP call made on its own thread, so a test can wait for it and say
/// what it waits for.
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

    fn waitDone(self: *Call, what: []const u8) void {
        waitForFlag(&self.done, what);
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

    fn waitDone(self: *Stopper, what: []const u8) void {
        waitForFlag(&self.done, what);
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

    fn waitDone(self: *EndWatch, what: []const u8) void {
        waitForFlag(&self.done, what);
    }

    fn join(self: *EndWatch) void {
        if (self.thread) |thread| thread.join();
        self.thread = null;
    }
};

/// Waits, with no deadline, until the server holds `count` connections: the
/// state a test needs, not a sleep that guesses how long it takes.
fn waitActive(server: *Server, count: u32, what: []const u8) void {
    var patience: Patience = .start(io, what);
    while (server.active.load(.acquire) != count) {
        _ = patience.due();
        sleepMs(5);
    }
}

fn sleepMs(milliseconds: i64) void {
    std.Io.sleep(io, .fromMilliseconds(milliseconds), .awake) catch {};
}

/// Polls `flag`, with no deadline, until it is set: what sets it is a thread
/// of the server's or the test's, and a busy machine runs it late.
fn waitForFlag(flag: *std.atomic.Value(bool), what: []const u8) void {
    var patience: Patience = .start(io, what);
    while (!flag.load(.acquire)) {
        _ = patience.due();
        sleepMs(5);
    }
}

/// Polls `counter`, with no deadline, until it reaches `wanted`.
fn waitForCount(counter: *std.atomic.Value(u32), wanted: u32, what: []const u8) void {
    var patience: Patience = .start(io, what);
    while (counter.load(.acquire) < wanted) {
        _ = patience.due();
        sleepMs(5);
    }
}
