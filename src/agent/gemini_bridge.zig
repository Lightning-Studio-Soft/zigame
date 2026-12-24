//! **A permission request of Gemini CLI or Antigravity CLI, asked at the
//! engine's door.** Claude Code calls the engine's MCP `approve` tool itself
//! and Codex through its hook; these two ask their host over stdio instead. So
//! the host makes the same call — `tools/call approve` on the engine's own
//! endpoint — and everything behind that door holds for them as it does for the
//! others: the person's lists, an Explain turn, a Turbo policy, the chat's card
//! (docs/PRIVACY.md).
//!
//! ⚠ **Only a reply that says "allow" allows.** An endpoint that is gone, an
//! error, a reply nobody can read, a host that stopped: each is a refusal,
//! and the tool does not run.
//!
//! The call blocks for as long as the person takes, so each runs on a thread
//! of its own and leaves its answer in a mailbox the frame loop empties. The
//! mailbox is counted, not owned: the editor never waits for a thread that
//! will not end, it lets go of the mailbox and the thread frees it.
const std = @import("std");
const blocking_io = @import("../util/blocking_io.zig");
const http_fetch = @import("../util/http_fetch.zig");
const acp = @import("gemini_acp.zig");

const Allocator = std.mem.Allocator;
const Stringify = std.json.Stringify;
const log = @import("../util/log.zig").scoped(.agent);

/// One request, answered.
pub const Answer = struct {
    /// The raw JSON id the CLI waits on.
    request_id: []u8,
    allowed: bool,
    /// What the engine said about a refusal ("" when it said nothing).
    message: []u8,

    pub fn deinit(self: Answer, allocator: Allocator) void {
        allocator.free(self.request_id);
        allocator.free(self.message);
    }
};

pub const Mailbox = struct {
    allocator: Allocator,
    threaded: std.Io.Threaded,
    io: std.Io,
    mutex: std.Io.Mutex = .init,
    changed: std.Io.Condition = .init,
    /// The host and every asking thread. Counted outside the mutex: the last
    /// one frees what the mutex is in.
    holders: std.atomic.Value(usize) = .init(1),
    asking: usize = 0,
    /// Every asking thread not joined yet. Only the thread that asks, takes
    /// and settles looks here.
    threads: std.ArrayList(std.Thread) = .empty,
    answers: std.ArrayList(Answer) = .empty,

    pub fn create(allocator: Allocator) Allocator.Error!*Mailbox {
        const self = try allocator.create(Mailbox);
        self.* = .{ .allocator = allocator, .threaded = .init(allocator, .{}), .io = undefined };
        blocking_io.inheritProcessEnviron(&self.threaded);
        self.io = self.threaded.io();
        return self;
    }

    /// The host lets go. A thread that still asks keeps the mailbox until it
    /// is done.
    pub fn release(self: *Mailbox) void {
        for (self.threads.items) |thread| thread.detach();
        self.threads.deinit(self.allocator);
        self.letGo();
    }

    /// The last holder frees the mailbox.
    fn letGo(self: *Mailbox) void {
        if (self.holders.fetchSub(1, .acq_rel) != 1) return;
        for (self.answers.items) |answer| answer.deinit(self.allocator);
        self.answers.deinit(self.allocator);
        const allocator = self.allocator;
        self.threaded.deinit();
        allocator.destroy(self);
    }

    const Job = struct {
        mailbox: *Mailbox,
        mcp_url: []u8,
        request_id: []u8,
        tool_name: []u8,
        input_json: []u8,
        tool_use_id: []u8,

        fn deinit(self: Job, allocator: Allocator) void {
            for ([_][]u8{ self.mcp_url, self.request_id, self.tool_name, self.input_json, self.tool_use_id }) |owned| allocator.free(owned);
        }
    };

    /// Asks about `call` on its own thread; the answer arrives in `take`.
    pub fn ask(self: *Mailbox, mcp_url: []const u8, request_id: []const u8, call: acp.Call) error{ OutOfMemory, NoThread }!void {
        var copies: [5][]u8 = undefined;
        var made: usize = 0;
        errdefer for (copies[0..made]) |owned| self.allocator.free(owned);
        for ([_][]const u8{ mcp_url, request_id, call.name, call.input_json, call.id }) |given| {
            copies[made] = try self.allocator.dupe(u8, given);
            made += 1;
        }
        const job: Job = .{
            .mailbox = self,
            .mcp_url = copies[0],
            .request_id = copies[1],
            .tool_name = copies[2],
            .input_json = copies[3],
            .tool_use_id = copies[4],
        };
        try self.threads.ensureUnusedCapacity(self.allocator, 1);
        _ = self.holders.fetchAdd(1, .monotonic);
        self.countAsking(.up);
        const thread = std.Thread.spawn(.{}, run, .{job}) catch {
            _ = self.holders.fetchSub(1, .monotonic);
            self.countAsking(.down);
            return error.NoThread;
        };
        self.threads.appendAssumeCapacity(thread);
    }

    fn countAsking(self: *Mailbox, way: enum { up, down }) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.asking = if (way == .up) self.asking + 1 else self.asking - 1;
    }

    /// The asking threads have all answered: this waits out their last lines.
    fn joinAll(self: *Mailbox) void {
        for (self.threads.items) |thread| thread.join();
        self.threads.clearRetainingCapacity();
    }

    fn run(job: Job) void {
        const self = job.mailbox;
        var arena_state = std.heap.ArenaAllocator.init(self.allocator);
        const reply = callApprove(arena_state.allocator(), self.io, job.mcp_url, job.tool_name, job.input_json, job.tool_use_id);
        if (!reply.allowed) log.info("{s} refused ({s})", .{ job.tool_name, if (reply.message.len > 0) reply.message else "no reason" });
        self.leave(job.request_id, reply);
        arena_state.deinit();
        job.deinit(self.allocator);
        self.letGo();
    }

    /// Puts the answer in the mailbox. Out of memory here leaves the CLI
    /// waiting, which is still not a yes; a Stop ends it.
    fn leave(self: *Mailbox, request_id: []const u8, reply: Reply) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.asking -= 1;
        self.changed.broadcast(self.io);
        const id = self.allocator.dupe(u8, request_id) catch return;
        const message = self.allocator.dupe(u8, reply.message) catch {
            self.allocator.free(id);
            return;
        };
        const answer: Answer = .{ .request_id = id, .allowed = reply.allowed, .message = message };
        self.answers.append(self.allocator, answer) catch answer.deinit(self.allocator);
    }

    /// Every answer that came in (the caller frees each and the list), with
    /// the mailbox's allocator.
    pub fn take(self: *Mailbox) std.ArrayList(Answer) {
        self.mutex.lockUncancelable(self.io);
        const answers = self.answers;
        self.answers = .empty;
        const idle = self.asking == 0;
        self.mutex.unlock(self.io);
        if (idle) self.joinAll();
        return answers;
    }

    /// Waits until every asking thread is gone, at most `wait_ms`. False: some
    /// still ask, and hold the mailbox for themselves.
    pub fn settle(self: *Mailbox, wait_ms: i64) bool {
        const deadline = (std.Io.Timeout{ .duration = .{ .raw = .fromMilliseconds(wait_ms), .clock = .awake } }).toDeadline(self.io);
        {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            while (self.asking > 0) self.changed.waitTimeout(self.io, &self.mutex, deadline) catch return false;
        }
        self.joinAll();
        return true;
    }
};

/// What the engine's door answered.
pub const Reply = struct { allowed: bool, message: []const u8 = "" };

/// One `tools/call approve` on the engine's endpoint, blocking until it is
/// answered. Slices live in `arena`.
pub fn callApprove(arena: Allocator, io: std.Io, mcp_url: []const u8, tool_name: []const u8, input_json: []const u8, tool_use_id: []const u8) Reply {
    const body = requestJson(arena, tool_name, input_json, tool_use_id) catch return .{ .allowed = false, .message = "out of memory" };
    var client: std.http.Client = .{ .allocator = arena, .io = io };
    defer client.deinit();
    var response: std.Io.Writer.Allocating = .init(arena);
    const result = http_fetch.fetch(&client, .{
        .location = .{ .url = mcp_url },
        .method = .POST,
        .payload = body,
        .keep_alive = false,
        .headers = .{ .content_type = .{ .override = "application/json" } },
        .extra_headers = &.{.{ .name = "accept", .value = "application/json, text/event-stream" }},
        .response_writer = &response.writer,
    }) catch |err| {
        log.warn("the approval bridge did not answer: {s}", .{@errorName(err)});
        return .{ .allowed = false, .message = "the editor's approval bridge did not answer" };
    };
    if (result.status != .ok) return .{ .allowed = false, .message = "the editor's approval bridge refused the question" };
    return readReply(arena, response.written());
}

fn requestJson(arena: Allocator, tool_name: []const u8, input_json: []const u8, tool_use_id: []const u8) Allocator.Error![]u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    var json: Stringify = .{ .writer = &out.writer };
    writeRequest(&json, tool_name, input_json, tool_use_id) catch return error.OutOfMemory;
    return out.written();
}

fn writeRequest(json: *Stringify, tool_name: []const u8, input_json: []const u8, tool_use_id: []const u8) Stringify.Error!void {
    try json.beginObject();
    try json.objectField("jsonrpc");
    try json.write("2.0");
    try json.objectField("id");
    try json.write(1);
    try json.objectField("method");
    try json.write("tools/call");
    try json.objectField("params");
    try json.beginObject();
    try json.objectField("name");
    try json.write("approve");
    try json.objectField("arguments");
    try json.beginObject();
    try json.objectField("tool_name");
    try json.write(tool_name);
    try json.objectField("input");
    try json.print("{s}", .{input_json});
    try json.objectField("tool_use_id");
    try json.write(tool_use_id);
    try json.endObject();
    try json.endObject();
    try json.endObject();
}

/// The decision in a `tools/call approve` answer: its text block holds
/// `{"behavior":"allow"…}` or `{"behavior":"deny","message":…}`. Anything
/// else — a JSON-RPC error, `isError`, no text, other words — is a refusal.
pub fn readReply(arena: Allocator, bytes: []const u8) Reply {
    const unreadable: Reply = .{ .allowed = false, .message = "the editor's answer could not be read" };
    const message = acp.parse(arena, bytes) catch return unreadable;
    const result = switch (message) {
        .result => |answered| answered.result,
        .failure => |failed| return .{ .allowed = false, .message = failed.failure.message },
        else => return unreadable,
    };
    if (acp.getFlag(result, "isError")) return unreadable;
    const content = result.get("content") orelse return unreadable;
    if (content != .array or content.array.items.len == 0) return unreadable;
    const block = content.array.items[0];
    if (block != .object) return unreadable;
    const text = acp.getString(block.object, "text") orelse return unreadable;
    const decision = std.json.parseFromSliceLeaky(std.json.Value, arena, text, .{}) catch return unreadable;
    if (decision != .object) return unreadable;
    const behavior = acp.getString(decision.object, "behavior") orelse return unreadable;
    if (std.mem.eql(u8, behavior, "allow")) return .{ .allowed = true };
    return .{ .allowed = false, .message = acp.getString(decision.object, "message") orelse "" };
}

test {
    _ = @import("gemini_bridge_tests.zig");
}
