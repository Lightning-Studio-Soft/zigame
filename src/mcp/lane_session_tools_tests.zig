//! Codex's lane sessions at the MCP door (`lane_session_tools.zig`): a lane
//! session's calls pinned to its lane, `lane_agent` and `lane_wait` handed to
//! the editor, the main agent told when one ends, and the server's token check.
//! The router and the editor's side are stand-ins that record what they got;
//! `lanes/codex_lanes_e2e_tests.zig` runs real workers behind a scripted Codex.
const std = @import("std");
const tools = @import("tools.zig");
const lane_route = @import("lane_route.zig");
const lane_session_tools = @import("lane_session_tools.zig");
const server_mod = @import("server.zig");
const stub_ops = @import("stub_ops.zig");

const allocator = std.testing.allocator;
const io = std.testing.io;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

/// Records the last call it was sent; answers `<tool> done in <lane>`.
const FakeRouter = struct {
    mutex: std.Io.Mutex = .init,
    sent: u32 = 0,
    last: [256]u8 = undefined,
    last_len: usize = 0,

    const vtable: lane_route.Router.VTable = .{ .forward = forward };

    fn router(self: *FakeRouter) lane_route.Router {
        return .{ .ctx = self, .vtable = &vtable };
    }
    fn lastCall(self: *FakeRouter) []const u8 {
        return self.last[0..self.last_len];
    }
    fn forward(ctx: *anyopaque, arena: std.mem.Allocator, lane: []const u8, tool: []const u8, arguments_json: []const u8) error{OutOfMemory}!lane_route.Forwarded {
        const self: *FakeRouter = @ptrCast(@alignCast(ctx));
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        self.sent += 1;
        const line = std.fmt.bufPrint(&self.last, "{s} {s} {s}", .{ lane, tool, arguments_json }) catch "";
        self.last_len = line.len;
        return .{ .result = try std.fmt.allocPrint(arena, "{{\"content\":[{{\"type\":\"text\",\"text\":\"{s} done in {s}\"}}]}}", .{ tool, lane }) };
    }
};

/// The editor's side: one session, `red`, whose token is `red-token`.
const FakeSessions = struct {
    mutex: std.Io.Mutex = .init,
    started: u32 = 0,
    request: [512]u8 = undefined,
    request_len: usize = 0,
    waited: [64]u8 = undefined,
    waited_len: usize = 0,
    wait_ms: u32 = 0,
    note: ?[]const u8 = null,

    const token = "red-token";
    const vtable: lane_session_tools.LaneSessions.VTable = .{ .laneOfToken = laneOfToken, .start = start, .wait = wait, .takeNote = takeNote };

    fn sessions(self: *FakeSessions) lane_session_tools.LaneSessions {
        return .{ .ctx = self, .vtable = &vtable };
    }
    fn laneOfToken(_: *anyopaque, arena: std.mem.Allocator, given: []const u8) error{OutOfMemory}!?[]const u8 {
        if (!std.mem.eql(u8, given, token)) return null;
        return try arena.dupe(u8, "red");
    }
    fn start(ctx: *anyopaque, arena: std.mem.Allocator, request: lane_session_tools.StartRequest) error{OutOfMemory}!lane_session_tools.Reply {
        const self: *FakeSessions = @ptrCast(@alignCast(ctx));
        self.started += 1;
        const line = std.fmt.bufPrint(&self.request, "{s}|{s}|{s}|{?d}|{?d}", .{ request.description, request.prompt, request.name orelse "-", request.max_minutes, request.max_tokens }) catch "";
        self.request_len = line.len;
        return .{ .text = try std.fmt.allocPrint(arena, "Started lane {s}.", .{request.name orelse "red"}) };
    }
    fn wait(ctx: *anyopaque, arena: std.mem.Allocator, name: ?[]const u8, wait_ms: u32) error{OutOfMemory}!lane_session_tools.Reply {
        const self: *FakeSessions = @ptrCast(@alignCast(ctx));
        const line = std.fmt.bufPrint(&self.waited, "{s}", .{name orelse "(all)"}) catch "";
        self.waited_len = line.len;
        self.wait_ms = wait_ms;
        return .{ .text = try arena.dupe(u8, "lane red: done") };
    }
    fn takeNote(ctx: *anyopaque, arena: std.mem.Allocator) error{OutOfMemory}!?[]const u8 {
        const self: *FakeSessions = @ptrCast(@alignCast(ctx));
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        const note = self.note orelse return null;
        self.note = null;
        return try arena.dupe(u8, note);
    }
};

/// The approve bridge: records the lane of the last request, allows.
const Bridge = struct {
    lane: [64]u8 = undefined,
    lane_len: usize = 0,
    asked: u32 = 0,

    fn handler(self: *Bridge) tools.ApproveHandler {
        return .{ .ctx = self, .call = call };
    }
    fn call(ctx: *anyopaque, arena: std.mem.Allocator, request: tools.ApprovalRequest) error{OutOfMemory}![]u8 {
        const self: *Bridge = @ptrCast(@alignCast(ctx));
        self.asked += 1;
        @memcpy(self.lane[0..request.lane.len], request.lane);
        self.lane_len = request.lane.len;
        return arena.dupe(u8, "{\"behavior\":\"allow\"}");
    }
};

fn callTool(arena: std.mem.Allocator, context: tools.Context, name: []const u8, arguments_json: []const u8) !std.json.ObjectMap {
    const arguments = try std.json.parseFromSliceLeaky(std.json.Value, arena, arguments_json, .{});
    var document: std.Io.Writer.Allocating = .init(arena);
    var out: std.json.Stringify = .{ .writer = &document.writer };
    var problem: []const u8 = "";
    try tools.call(context, name, arguments.object, &out, &problem);
    return (try std.json.parseFromSliceLeaky(std.json.Value, arena, document.written(), .{})).object;
}

fn text(reply: std.json.ObjectMap, index: usize) []const u8 {
    return reply.get("content").?.array.items[index].object.get("text").?.string;
}

fn isError(reply: std.json.ObjectMap) bool {
    const flag = reply.get("isError") orelse return false;
    return flag == .bool and flag.bool;
}

test "a lane session's calls are pinned to its lane: engine tools reach its worker whatever lane they name, and the lane tools are refused" {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const stub = try stub_ops.StubOps.create(allocator, io);
    defer stub.destroy();
    var router: FakeRouter = .{};
    var sessions: FakeSessions = .{};
    var bridge: Bridge = .{};
    const context: tools.Context = .{
        .arena = arena,
        .io = io,
        .ops = stub.ops(),
        .approve = bridge.handler(),
        .lanes = router.router(),
        .lane_sessions = sessions.sessions(),
        .lane_session = "red",
    };

    const spawned = try callTool(arena, context, "spawn", "{\"name\":\"Sun\"}");
    try expectEqualStrings("spawn done in red", text(spawned, 0));
    try expectEqualStrings("red spawn {\"name\":\"Sun\"}", router.lastCall());
    // Another lane's name, or the main copy's (empty), is stamped over.
    _ = try callTool(arena, context, "spawn", "{\"name\":\"Moon\",\"lane\":\"blue\"}");
    try expectEqualStrings("red spawn {\"name\":\"Moon\"}", router.lastCall());
    _ = try callTool(arena, context, "list_entities", "{\"lane\":\"\"}");
    try expectEqualStrings("red list_entities {}", router.lastCall());
    try expectEqual(@as(u32, 3), router.sent);

    // The tools about the lanes themselves are the main agent's.
    for ([_][]const u8{ "lane_new", "lane_ls", "lane_stop", "merge_lane", "lane_agent", "lane_wait" }) |name| {
        const refused = try callTool(arena, context, name, "{\"name\":\"red\",\"description\":\"d\",\"prompt\":\"p\"}");
        try expect(isError(refused));
        try std.testing.expectStringStartsWith(text(refused, 0), "lane red's session works on its own copy only");
    }
    try expectEqual(@as(u32, 3), router.sent);
    try expectEqual(@as(u32, 0), sessions.started);

    // Its approvals reach the person's card, saying the lane.
    const approved = try callTool(arena, context, "approve", "{\"tool_name\":\"mcp__zigame__spawn\",\"input\":{\"name\":\"Sun\"}}");
    try expectEqualStrings("{\"behavior\":\"allow\"}", text(approved, 0));
    try expectEqual(@as(u32, 1), bridge.asked);
    try expectEqualStrings("red", bridge.lane[0..bridge.lane_len]);
    // The main agent's own approvals say none.
    var main_context = context;
    main_context.lane_session = null;
    _ = try callTool(arena, main_context, "approve", "{\"tool_name\":\"mcp__zigame__spawn\",\"input\":{}}");
    try expectEqual(@as(usize, 0), bridge.lane_len);
}

test "lane_agent and lane_wait hand the main agent's request to the editor, and elsewhere say only the editor starts lane sessions" {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const stub = try stub_ops.StubOps.create(allocator, io);
    defer stub.destroy();
    var sessions: FakeSessions = .{};
    var context: tools.Context = .{ .arena = arena, .io = io, .ops = stub.ops(), .lane_sessions = sessions.sessions() };

    const started = try callTool(arena, context, "lane_agent", "{\"description\":\"Red level\",\"prompt\":\"Make the level red.\",\"name\":\"red\",\"max_minutes\":5,\"max_tokens\":90000}");
    try expect(!isError(started));
    try expectEqualStrings("Started lane red.", text(started, 0));
    try expectEqualStrings("Red level|Make the level red.|red|5|90000", sessions.request[0..sessions.request_len]);
    // description and prompt are both needed.
    try std.testing.expectError(error.InvalidParams, callTool(arena, context, "lane_agent", "{\"description\":\"Red level\"}"));

    const waited = try callTool(arena, context, "lane_wait", "{\"name\":\"red\",\"wait_seconds\":30}");
    try expectEqualStrings("lane red: done", text(waited, 0));
    try expectEqualStrings("red", sessions.waited[0..sessions.waited_len]);
    try expectEqual(@as(u32, 30_000), sessions.wait_ms);
    // No name: every session; a wait is held to the most a call may take.
    _ = try callTool(arena, context, "lane_wait", "{\"wait_seconds\":100000}");
    try expectEqualStrings("(all)", sessions.waited[0..sessions.waited_len]);
    try expectEqual(lane_session_tools.max_wait_seconds * 1000, sessions.wait_ms);

    // `zigame mcp` and a lane's worker: nobody starts a session.
    context.lane_sessions = null;
    for ([_][]const u8{ "lane_agent", "lane_wait" }) |name| {
        const refused = try callTool(arena, context, name, "{\"description\":\"d\",\"prompt\":\"p\"}");
        try expect(isError(refused));
        try expectEqualStrings(lane_session_tools.no_sessions_sentence, text(refused, 0));
    }
    // Neither takes `lane`: they are about the session, not a copy.
    try expect(!lane_route.routable("lane_agent"));
    try expect(!lane_route.routable("lane_wait"));
}

fn post(arena: std.mem.Allocator, port: u16, token: ?[]const u8, body: []const u8) !struct { status: std.http.Status, body: []const u8 } {
    const url = try std.fmt.allocPrint(arena, "http://127.0.0.1:{d}/mcp", .{port});
    var client: std.http.Client = .{ .allocator = arena, .io = io };
    defer client.deinit();
    var response: std.Io.Writer.Allocating = .init(arena);
    const bearer: ?[]const u8 = if (token) |value| try std.fmt.allocPrint(arena, "Bearer {s}", .{value}) else null;
    const result = try client.fetch(.{
        .location = .{ .url = url },
        .method = .POST,
        .payload = body,
        .keep_alive = false,
        .headers = .{
            .content_type = .{ .override = "application/json" },
            .authorization = if (bearer) |value| .{ .override = value } else .default,
        },
        .extra_headers = &.{.{ .name = "accept", .value = "application/json, text/event-stream" }},
        .response_writer = &response.writer,
    });
    return .{ .status = result.status, .body = response.written() };
}

test "the editor's server pins a call carrying a lane session's token to its lane, refuses an unknown token, and tells the main agent when a session ended" {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const stub = try stub_ops.StubOps.create(allocator, io);
    defer stub.destroy();
    var router: FakeRouter = .{};
    var sessions: FakeSessions = .{};
    var bridge: Bridge = .{};
    const server = try server_mod.Server.start(allocator, .{ .port = 0, .io = io, .lanes = router.router(), .lane_sessions = sessions.sessions(), .approve = bridge.handler() }, stub.ops());
    defer server.stop();
    const spawn_call = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"spawn\",\"arguments\":{\"name\":\"Sun\"}}}";

    const pinned = try post(arena, server.port(), FakeSessions.token, spawn_call);
    try expect(pinned.status == .ok);
    try expect(std.mem.indexOf(u8, pinned.body, "spawn done in red") != null);
    try expectEqual(@as(u32, 1), router.sent);

    const stranger = try post(arena, server.port(), "not-a-token", spawn_call);
    try expect(stranger.status == .unauthorized);
    try expectEqual(@as(u32, 1), router.sent);

    // The main agent (no token): its own copy, and the news of a session
    // that ended on its next answer, once.
    sessions.note = "zigame: lane red's Codex session ended: done.";
    // Never on a permission answer: Codex's hook reads it as one JSON text.
    const asked = try post(arena, server.port(), null, "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"tools/call\",\"params\":{\"name\":\"approve\",\"arguments\":{\"tool_name\":\"zigame__spawn\",\"input\":{}}}}");
    try expectEqual(@as(u32, 1), bridge.asked);
    try expect(std.mem.indexOf(u8, asked.body, "session ended") == null);
    const main = try post(arena, server.port(), null, spawn_call);
    try expect(main.status == .ok);
    try expectEqual(@as(u32, 1), router.sent);
    try expect(std.mem.indexOf(u8, main.body, "lane red's Codex session ended") != null);
    const again = try post(arena, server.port(), null, spawn_call);
    try expect(std.mem.indexOf(u8, again.body, "lane red's Codex session ended") == null);

    // A lane session's tools/list offers no `lane` argument: its calls have one lane.
    const listed = try post(arena, server.port(), FakeSessions.token, "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tools/list\"}");
    try expect(std.mem.indexOf(u8, listed.body, lane_route.schema_property) == null);
    const main_listed = try post(arena, server.port(), null, "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tools/list\"}");
    try expect(std.mem.indexOf(u8, main_listed.body, lane_route.schema_property) != null);
}
