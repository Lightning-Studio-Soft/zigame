//! **One call to a lane's worker**: a JSON-RPC `tools/call`
//! POSTed to its loopback MCP endpoint with its bearer token, the reply read
//! back as `lane_route.Forwarded`. Runs on the main server's connection task,
//! so a lane's long call holds only that connection.
const std = @import("std");
const lane_route = @import("../mcp/lane_route.zig");
const http_fetch = @import("../util/http_fetch.zig");

const Stringify = std.json.Stringify;
const Writer = std.Io.Writer;

/// Where a worker answers.
pub const Endpoint = struct {
    port: u16,
    /// The 64 hex digits the worker was handed on its standard input.
    token: []const u8,
};

/// Send `tool` with `arguments_json` to `endpoint`; strings in `arena`.
pub fn callTool(arena: std.mem.Allocator, io: std.Io, endpoint: Endpoint, tool: []const u8, arguments_json: []const u8) error{OutOfMemory}!lane_route.Forwarded {
    var body: Writer.Allocating = .init(arena);
    var json: Stringify = .{ .writer = &body.writer };
    writeRequest(&json, tool, arguments_json) catch return error.OutOfMemory;

    const url = try std.fmt.allocPrint(arena, "http://127.0.0.1:{d}/mcp", .{endpoint.port});
    const bearer = try std.fmt.allocPrint(arena, "Bearer {s}", .{endpoint.token});
    var client: std.http.Client = .{ .allocator = arena, .io = io };
    defer client.deinit();
    var response: Writer.Allocating = .init(arena);
    const result = http_fetch.fetch(&client, .{
        .location = .{ .url = url },
        .method = .POST,
        .payload = body.written(),
        .keep_alive = false,
        .headers = .{
            .content_type = .{ .override = "application/json" },
            .authorization = .{ .override = bearer },
        },
        .extra_headers = &.{.{ .name = "accept", .value = "application/json, text/event-stream" }},
        .response_writer = &response.writer,
    }) catch |err| return .{ .failed = try std.fmt.allocPrint(arena, "its endpoint did not answer ({s})", .{@errorName(err)}) };
    if (result.status == .unauthorized) return .{ .failed = "its endpoint refused the token" };
    if (result.status != .ok) return .{ .failed = try std.fmt.allocPrint(arena, "its endpoint answered HTTP {d}", .{@backingInt(result.status)}) };
    return readReply(arena, response.written());
}

fn writeRequest(json: *Stringify, tool: []const u8, arguments_json: []const u8) Stringify.Error!void {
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
    try json.write(tool);
    try json.objectField("arguments");
    try json.print("{s}", .{arguments_json});
    try json.endObject();
    try json.endObject();
}

/// A JSON-RPC reply to `tools/call` as `Forwarded`: its `result` (raw), or its `error`.
pub fn readReply(arena: std.mem.Allocator, bytes: []const u8) error{OutOfMemory}!lane_route.Forwarded {
    const bad: lane_route.Forwarded = .{ .failed = "its reply was not a JSON-RPC answer" };
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, bytes, .{}) catch return bad;
    if (parsed != .object) return bad;
    if (parsed.object.get("error")) |failure| {
        if (failure != .object) return bad;
        const code = failure.object.get("code") orelse return bad;
        const message = failure.object.get("message") orelse return bad;
        if (code != .integer or message != .string) return bad;
        return .{ .rpc_error = .{ .code = code.integer, .message = message.string } };
    }
    const result = parsed.object.get("result") orelse return bad;
    if (result != .object) return bad;
    return .{ .result = try Stringify.valueAlloc(arena, result, .{}) };
}

test {
    _ = @import("forward_tests.zig");
}
