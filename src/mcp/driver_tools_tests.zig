//! The driver's tools on their own server, and kept off the agent's.
const std = @import("std");
const api = @import("../ops/api.zig");
const driver_tools = @import("driver_tools.zig");
const server_mod = @import("server.zig");
const stub_ops = @import("stub_ops.zig");
const tools = @import("tools.zig");

const Stringify = std.json.Stringify;
const allocator = std.testing.allocator;
const io = std.testing.io;
const expect = std.testing.expect;

/// One POST to `port`, with `token` as the bearer when given.
const Posted = struct {
    status: std.http.Status,
    body: []const u8,
};

fn post(arena: std.mem.Allocator, port: u16, token: ?[]const u8, body: []const u8) !Posted {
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

const list_request = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/list\"}";

test "the agent's server lists no driver tool and refuses a call to one as unknown" {
    // The table the agent's server is generated from.
    for (api.tools) |tool| {
        for (driver_tools.names) |name| try expect(!std.mem.eql(u8, tool.name, name));
    }
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // The real server, as the editor starts it for the agent (no tool set).
    const stub = try stub_ops.StubOps.create(allocator, io);
    defer stub.destroy();
    const server = try server_mod.Server.start(allocator, .{ .port = 0, .io = io }, stub.ops());
    defer server.stop();
    const listed = try post(arena, server.port(), null, list_request);
    try expect(listed.status == .ok);
    for (driver_tools.names) |name| {
        if (std.mem.indexOf(u8, listed.body, name) != null) {
            std.debug.print("the agent's tools/list names {s}\n", .{name});
            return error.DriverToolListed;
        }
    }
    // An agent that tries to answer its own card, or approve its own tool,
    // through its own server reaches nothing.
    for ([_][]const u8{ "editor_answer", "editor_decide", "editor_send" }) |name| {
        const body = try std.fmt.allocPrint(arena, "{{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tools/call\",\"params\":{{\"name\":\"{s}\",\"arguments\":{{\"verdict\":\"approve\",\"answers\":[1],\"text\":\"hi\"}}}}}}", .{name});
        const called = try post(arena, server.port(), null, body);
        const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, called.body, .{});
        const failure = parsed.object.get("error") orelse return error.DriverToolAnswered;
        try expect(std.mem.startsWith(u8, failure.object.get("message").?.string, "Unknown tool"));
    }
}

/// A tool set that answers every call with its name.
const Echo = struct {
    calls: usize = 0,

    fn toolSet(self: *Echo) server_mod.ToolSet {
        return .{ .ctx = self, .name = driver_tools.server_name, .instructions = driver_tools.instructions, .list = list, .call = call };
    }

    fn list(_: *anyopaque, out: *Stringify) Stringify.Error!void {
        try driver_tools.writeToolList(out);
    }

    fn call(ctx: *anyopaque, arena: std.mem.Allocator, name: []const u8, arguments: ?std.json.ObjectMap, out: *Stringify, problem: *[]const u8) tools.CallError!void {
        const self: *Echo = @ptrCast(@alignCast(ctx));
        _ = try driver_tools.parse(arena, name, arguments, problem);
        self.calls += 1;
        try out.beginObject();
        try out.objectField("content");
        try out.beginArray();
        try out.beginObject();
        try out.objectField("type");
        try out.write("text");
        try out.objectField("text");
        try out.write(name);
        try out.endObject();
        try out.endArray();
        try out.endObject();
    }
};

test "a driver server answers nobody without its bearer token, and serves its own tools only" {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var echo: Echo = .{};
    const token = "0123456789abcdef0123456789abcdef";
    const server = try server_mod.Server.startTools(allocator, .{ .port = 0, .io = io, .tool_set = echo.toolSet(), .bearer_token = token });
    defer server.stop();
    const call_status = "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"tools/call\",\"params\":{\"name\":\"editor_status\",\"arguments\":{}}}";

    // No token, a wrong one, one a byte short, another scheme: 401, and
    // nothing is called.
    for ([_]?[]const u8{ null, "0123456789abcdef0123456789abcdee", "0123456789abcdef0123456789abcde", "" }) |given| {
        const refused = try post(arena, server.port(), given, call_status);
        try expect(refused.status == .unauthorized);
    }
    try std.testing.expectEqual(@as(usize, 0), echo.calls);

    const initialized = try post(arena, server.port(), token, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"protocolVersion\":\"2025-06-18\"}}");
    try expect(initialized.status == .ok);
    try expect(std.mem.indexOf(u8, initialized.body, "\"name\":\"" ++ driver_tools.server_name ++ "\"") != null);

    const listed = try post(arena, server.port(), token, list_request);
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, listed.body, .{});
    const listed_tools = parsed.object.get("result").?.object.get("tools").?.array.items;
    try std.testing.expectEqual(driver_tools.names.len, listed_tools.len);
    for (listed_tools, driver_tools.names) |tool, name| try std.testing.expectEqualStrings(name, tool.object.get("name").?.string);
    // None of the engine's: no ops behind it at all.
    try expect(std.mem.indexOf(u8, listed.body, "\"spawn\"") == null);

    const called = try post(arena, server.port(), token, call_status);
    try expect(called.status == .ok);
    try expect(std.mem.indexOf(u8, called.body, "editor_status") != null);
    try std.testing.expectEqual(@as(usize, 1), echo.calls);
    // An engine tool is unknown here.
    const engine = try post(arena, server.port(), token, "{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"tools/call\",\"params\":{\"name\":\"spawn\",\"arguments\":{}}}");
    try expect(std.mem.indexOf(u8, engine.body, "Unknown tool: spawn") != null);
}

test "a token matches only itself" {
    try expect(server_mod.tokenMatches("abc", "abc"));
    try expect(!server_mod.tokenMatches("abc", "abd"));
    try expect(!server_mod.tokenMatches("abc", "ab"));
    try expect(!server_mod.tokenMatches("abc", ""));
    try expect(server_mod.bearerMatches("abc", "Bearer abc"));
    try expect(server_mod.bearerMatches("abc", "bearer abc"));
    try expect(!server_mod.bearerMatches("abc", "Basic abc"));
    try expect(!server_mod.bearerMatches("abc", null));
    try expect(!server_mod.bearerMatches("abc", "Bearer"));
}

fn parseCall(arena: std.mem.Allocator, name: []const u8, arguments: []const u8, problem: *[]const u8) !driver_tools.Call {
    const value = try std.json.parseFromSliceLeaky(std.json.Value, arena, arguments, .{});
    return driver_tools.parse(arena, name, value.object, problem);
}

test "editor_answer reads a label, a number, a list, and a pick with words" {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var problem: []const u8 = "";
    // Five is more than a card holds.
    try std.testing.expectError(error.InvalidParams, parseCall(arena, "editor_answer", "{\"answers\":[\"One level\",2,[\"Low-poly\",3],{\"pick\":\"Toon\",\"words\":\"  warm colours \"},{\"words\":\"five rooms\"}]}", &problem));
    try std.testing.expectEqualStrings("\"answers\" has 5 items; a card has at most 4 questions", problem);

    const four = try parseCall(arena, "editor_answer", "{\"answers\":[\"One level\",[\"Low-poly\",3],{\"pick\":\"Toon\",\"words\":\"  warm colours \"},{\"words\":\"five rooms\"}]}", &problem);
    const answers = four.editor_answer.answers;
    try std.testing.expectEqual(@as(usize, 4), answers.len);
    try std.testing.expectEqualStrings("One level", answers[0].picks[0]);
    try std.testing.expectEqualStrings("Low-poly", answers[1].picks[0]);
    try std.testing.expectEqualStrings("3", answers[1].picks[1]);
    try std.testing.expectEqualStrings("Toon", answers[2].picks[0]);
    try std.testing.expectEqualStrings("warm colours", answers[2].words);
    try std.testing.expectEqual(@as(usize, 0), answers[3].picks.len);
    try std.testing.expectEqualStrings("five rooms", answers[3].words);
}

test "the driver's tools refuse what does not fit, in words" {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const Case = struct { name: []const u8, arguments: []const u8, problem: []const u8 };
    for ([_]Case{
        .{ .name = "editor_send", .arguments = "{}", .problem = "missing required argument \"text\"" },
        .{ .name = "editor_send", .arguments = "{\"text\":\"  \"}", .problem = "\"text\" is empty: there is nothing to send" },
        .{ .name = "editor_answer", .arguments = "{\"answers\":[]}", .problem = "\"answers\" is empty: give one per question" },
        .{ .name = "editor_answer", .arguments = "{\"answers\":[{\"colour\":\"red\"}]}", .problem = "answer 1: \"colour\" is not a field of an answer (pick, words)" },
        .{ .name = "editor_answer", .arguments = "{\"answers\":[{}]}", .problem = "answer 1 picks nothing and has no words" },
        .{ .name = "editor_decide", .arguments = "{\"verdict\":\"always\"}", .problem = "\"verdict\" is approve or deny, not \"always\"" },
        .{ .name = "editor_capture", .arguments = "{\"path\":\"shot.png\"}", .problem = "\"path\" must be absolute: the editor runs in another folder" },
        .{ .name = "editor_transcript", .arguments = "{\"since\":-1}", .problem = "\"since\" is an entry index, 0 or more" },
    }) |case| {
        var problem: []const u8 = "";
        try std.testing.expectError(error.InvalidParams, parseCall(arena, case.name, case.arguments, &problem));
        try std.testing.expectEqualStrings(case.problem, problem);
    }
    var problem: []const u8 = "";
    try std.testing.expectError(error.UnknownTool, parseCall(arena, "approve", "{}", &problem));
}

test "an option is found by its label in any case, without (Recommended), or by its number" {
    const labels = [_][]const u8{ "Three short levels (Recommended)", "One level", "Low-poly" };
    try std.testing.expectEqual(@as(?usize, 0), driver_tools.findOption(&labels, "three short levels"));
    try std.testing.expectEqual(@as(?usize, 0), driver_tools.findOption(&labels, "Three short levels (Recommended)"));
    try std.testing.expectEqual(@as(?usize, 1), driver_tools.findOption(&labels, "ONE LEVEL"));
    try std.testing.expectEqual(@as(?usize, 2), driver_tools.findOption(&labels, "3"));
    try std.testing.expectEqual(@as(?usize, null), driver_tools.findOption(&labels, "4"));
    try std.testing.expectEqual(@as(?usize, null), driver_tools.findOption(&labels, "0"));
    try std.testing.expectEqual(@as(?usize, null), driver_tools.findOption(&labels, "Pixel art"));
}
