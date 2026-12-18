//! `gemini_bridge`: a Gemini permission request asked at the engine's door,
//! over loopback. Only "allow" allows.
const std = @import("std");
const builtin = @import("builtin");
const acp = @import("gemini_acp.zig");
const bridge = @import("gemini_bridge.zig");

const testing = std.testing;
const expect = testing.expect;
const expectEqualStrings = testing.expectEqualStrings;

/// A stand-in for the engine's MCP endpoint: answers every POST with `reply`
/// as the text of a `tools/call` result, and keeps the last body.
pub const Door = struct {
    listener: std.Io.net.Server,
    thread: ?std.Thread = null,
    /// `{"behavior":"allow"}`; with `raw`, the whole response body.
    reply: []const u8,
    raw: bool = false,
    status: []const u8 = "200 OK",
    /// Reads every question and closes the connection without a word. It
    /// reads first: closed with the question unread, the connection would be
    /// reset, which the pinned std on Windows prints as an unexpected status.
    hang_up: bool = false,
    /// Held until set: a person who has not answered yet.
    gate: ?*std.Io.Event = null,
    closing: std.atomic.Value(bool) = .init(false),
    mutex: std.Io.Mutex = .init,
    asked: usize = 0,
    body_buffer: [16 * 1024]u8 = undefined,
    body_len: usize = 0,
    url_buffer: [64]u8 = undefined,

    const io = testing.io;

    /// Starts serving; `self` must stay where it is.
    pub fn open(self: *Door, reply: []const u8) !void {
        try self.start(reply, false);
    }

    /// Starts a door that hangs up on every caller: a question asked there
    /// fails at once on every system. A port nobody listens on fails as fast
    /// on Linux and macOS, but Windows takes about two seconds to report each
    /// refused connection.
    pub fn openHangingUp(self: *Door) !void {
        try self.start("", true);
    }

    fn start(self: *Door, reply: []const u8, hang_up: bool) !void {
        const address = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
        self.* = .{ .listener = address.listen(io, .{}) catch return error.SkipZigTest, .reply = reply, .hang_up = hang_up };
        self.thread = try std.Thread.spawn(.{}, serve, .{self});
    }

    pub fn close(self: *Door) void {
        self.closing.store(true, .release);
        // The thread waits in accept: one more connection lets it look.
        if (self.listener.socket.address.connect(io, .{ .mode = .stream })) |stream| stream.close(io) else |_| {}
        if (self.thread) |thread| thread.join();
        self.listener.deinit(io);
    }

    pub fn url(self: *Door) []const u8 {
        return std.fmt.bufPrint(&self.url_buffer, "http://127.0.0.1:{d}/mcp", .{self.listener.socket.address.getPort()}) catch unreachable;
    }

    /// The last question asked, and how many there were.
    pub fn last(self: *Door) struct { count: usize, body: []const u8 } {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        return .{ .count = self.asked, .body = self.body_buffer[0..self.body_len] };
    }

    fn serve(self: *Door) void {
        while (!self.closing.load(.acquire)) {
            const stream = self.listener.accept(io) catch return;
            defer stream.close(io);
            if (self.closing.load(.acquire)) return;
            self.answer(stream) catch {};
        }
    }

    fn answer(self: *Door, stream: std.Io.net.Stream) !void {
        var in_buffer: [16 * 1024]u8 = undefined;
        var out_buffer: [1024]u8 = undefined;
        var reader = stream.reader(io, &in_buffer);
        var writer = stream.writer(io, &out_buffer);
        var length: usize = 0;
        const field = "content-length:";
        while (true) {
            const line = try reader.interface.takeDelimiterInclusive('\n');
            if (std.mem.eql(u8, line, "\r\n")) break;
            if (line.len >= field.len and std.ascii.eqlIgnoreCase(line[0..field.len], field)) {
                length = try std.fmt.parseInt(usize, std.mem.trim(u8, line[field.len..], " \r\n"), 10);
            }
        }
        const body = try reader.interface.take(length);
        {
            self.mutex.lockUncancelable(io);
            defer self.mutex.unlock(io);
            self.asked += 1;
            self.body_len = @min(body.len, self.body_buffer.len);
            @memcpy(self.body_buffer[0..self.body_len], body[0..self.body_len]);
        }
        if (self.hang_up) return;
        if (self.gate) |gate| try gate.wait(io);
        const text = if (self.raw)
            try testing.allocator.dupe(u8, self.reply)
        else
            try std.json.Stringify.valueAlloc(testing.allocator, .{
                .jsonrpc = "2.0",
                .id = 1,
                .result = .{ .content = .{.{ .type = "text", .text = self.reply }}, .isError = false },
            }, .{});
        defer testing.allocator.free(text);
        try writer.interface.print("HTTP/1.1 {s}\r\ncontent-type: application/json\r\ncontent-length: {d}\r\nconnection: close\r\n\r\n{s}", .{ self.status, text.len, text });
        try writer.interface.flush();
    }
};

const call: acp.Call = .{ .id = "call-9", .name = "Bash", .input_json = "{\"command\":\"ls \\\"a b\\\"\"}" };

/// Asks and waits for the one answer.
fn askOnce(url: []const u8) !bridge.Answer {
    const mailbox = try bridge.Mailbox.create(testing.allocator);
    defer mailbox.release();
    try mailbox.ask(url, "7", call);
    try expect(mailbox.settle(20_000));
    var answers = mailbox.take();
    defer answers.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 1), answers.items.len);
    return answers.items[0];
}

test "once settled, nothing of a question is left for its thread to free" {
    // It hangs up, so the answer is a quick no on every system.
    var door: Door = undefined;
    try door.openHangingUp();
    defer door.close();
    for (0..100) |_| {
        // A locked allocator of its own: the asking thread and the Io's use it
        // at once, and a plain count of their calls loses one now and then.
        var checked: std.heap.DebugAllocator(.{}) = .init;
        const mailbox = try bridge.Mailbox.create(checked.allocator());
        try mailbox.ask(door.url(), "7", call);
        try expect(mailbox.settle(20_000));
        mailbox.release();
        try testing.expectEqual(std.heap.Check.ok, checked.deinit());
    }
}

test "a door that hangs up reads the question first: the asker meets the end of the connection, never a reset" {
    // A connection closed with the question unread is reset, and on Windows
    // the pinned std reads that reset as a status it does not know
    // (`Io.Threaded.netReadWindows`: STATUS_LOCAL_DISCONNECT), printing a
    // stack trace for every question asked of this door.
    var door: Door = undefined;
    try door.openHangingUp();
    defer door.close();
    for (0..20) |_| {
        var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena_state.deinit();
        var client: std.http.Client = .{ .allocator = arena_state.allocator(), .io = testing.io };
        defer client.deinit();
        const outcome = client.fetch(.{ .location = .{ .url = door.url() }, .method = .POST, .payload = "{}", .keep_alive = false });
        try testing.expectError(error.HttpConnectionClosing, outcome);
    }
}

test "the question reaches the engine's approve tool with the call's name, input and id" {
    var door: Door = undefined;
    try door.open("{\"behavior\":\"allow\"}");
    defer door.close();
    const answer = try askOnce(door.url());
    defer answer.deinit(testing.allocator);
    try expect(answer.allowed);
    try expectEqualStrings("7", answer.request_id);

    var asked = try std.json.parseFromSlice(std.json.Value, testing.allocator, door.last().body, .{});
    defer asked.deinit();
    try expectEqualStrings("tools/call", asked.value.object.get("method").?.string);
    const params = asked.value.object.get("params").?.object;
    try expectEqualStrings("approve", params.get("name").?.string);
    const arguments = params.get("arguments").?.object;
    try expectEqualStrings("Bash", arguments.get("tool_name").?.string);
    try expectEqualStrings("call-9", arguments.get("tool_use_id").?.string);
    try expectEqualStrings("ls \"a b\"", arguments.get("input").?.object.get("command").?.string);
}

test "a refusal brings back what the person said" {
    var door: Door = undefined;
    try door.open("{\"behavior\":\"deny\",\"message\":\"not in this folder\"}");
    defer door.close();
    const answer = try askOnce(door.url());
    defer answer.deinit(testing.allocator);
    try expect(!answer.allowed);
    try expectEqualStrings("not in this folder", answer.message);
}

test "nothing but a plain allow allows: errors, other words, no words, an editor that is gone" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const refused = [_][]const u8{
        "",
        "allow",
        "{}",
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"error\":{\"code\":-32602,\"message\":\"allow\"}}",
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{}}",
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"content\":[]}}",
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"content\":[{\"type\":\"text\",\"text\":\"allow\"}]}}",
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"content\":[{\"type\":\"text\",\"text\":\"{\\\"behavior\\\":\\\"Allow\\\"}\"}]}}",
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"content\":[{\"type\":\"text\",\"text\":\"{\\\"allow\\\":true}\"}]}}",
        // An error result that happens to hold the words.
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"isError\":true,\"content\":[{\"type\":\"text\",\"text\":\"{\\\"behavior\\\":\\\"allow\\\"}\"}]}}",
    };
    for (refused) |body| {
        expect(!bridge.readReply(arena, body).allowed) catch |err| {
            std.debug.print("read as an allow: {s}\n", .{body});
            return err;
        };
    }
    try expect(bridge.readReply(arena, "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"content\":[{\"type\":\"text\",\"text\":\"{\\\"behavior\\\":\\\"allow\\\"}\"}]}}").allowed);

    // Nobody listens on port 1.
    const gone = try askOnce("http://127.0.0.1:1/mcp");
    defer gone.deinit(testing.allocator);
    try expect(!gone.allowed);
    try expect(gone.message.len > 0);

    var door: Door = undefined;
    try door.open("{\"behavior\":\"allow\"}");
    defer door.close();
    door.status = "403 Forbidden";
    const barred = try askOnce(door.url());
    defer barred.deinit(testing.allocator);
    try expect(!barred.allowed);
}

test "a mailbox let go while a question waits is freed by the thread that asked" {
    var gate: std.Io.Event = .unset;
    var door: Door = undefined;
    try door.open("{\"behavior\":\"allow\"}");
    door.gate = &gate;
    var watched: Watched = .{};
    const mailbox = try bridge.Mailbox.create(watched.allocator());
    watched.block.store(@intFromPtr(mailbox), .release);
    try mailbox.ask(door.url(), "1", call);
    try expect(!mailbox.settle(50));
    mailbox.release();
    gate.set(testing.io);
    door.close();
    // Until the thread that asked has freed the mailbox, however late a busy
    // machine runs it: the testing allocator then reports anything it kept.
    while (!watched.freed.load(.acquire)) try testing.io.sleep(.fromMilliseconds(1), .awake);
}

/// Hands everything to the testing allocator, and says when the one block it
/// watches is freed, by whichever thread frees it: a test waits for a thread
/// it let go of on that, never on a clock.
const Watched = struct {
    block: std.atomic.Value(usize) = .init(0),
    freed: std.atomic.Value(bool) = .init(false),

    fn allocator(self: *Watched) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }

    fn alloc(_: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        return testing.allocator.rawAlloc(len, alignment, ret_addr);
    }

    fn resize(_: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
        return testing.allocator.rawResize(memory, alignment, new_len, ret_addr);
    }

    fn remap(_: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        return testing.allocator.rawRemap(memory, alignment, new_len, ret_addr);
    }

    fn free(context: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const self: *Watched = @ptrCast(@alignCast(context));
        const watched = @intFromPtr(memory.ptr) == self.block.load(.acquire);
        testing.allocator.rawFree(memory, alignment, ret_addr);
        // The last this thread touches of `self`: the test may end after it.
        if (watched) self.freed.store(true, .release);
    }
};
