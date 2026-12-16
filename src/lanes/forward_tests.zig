//! A lane's call end to end in one process: a "worker" MCP server behind a
//! bearer token, a "main" one whose router forwards a call naming the lane to
//! it (`forward.callTool`), each over its own stub world. The worker
//! processes of the real thing are `lanes/workers_e2e_tests.zig`'s.
const std = @import("std");
const forward = @import("forward.zig");
const lane_route = @import("../mcp/lane_route.zig");
const server_mod = @import("../mcp/server.zig");
const stub_ops = @import("../mcp/stub_ops.zig");

const testing = std.testing;
const io = testing.io;
const expect = testing.expect;
const expectEqual = testing.expectEqual;

const token = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";

/// Forwards lane "w" to one endpoint; any other lane has no worker.
const OneLane = struct {
    endpoint: forward.Endpoint,
    const vtable: lane_route.Router.VTable = .{ .forward = send };
    fn router(self: *OneLane) lane_route.Router {
        return .{ .ctx = self, .vtable = &vtable };
    }
    fn send(ctx: *anyopaque, arena: std.mem.Allocator, lane: []const u8, tool: []const u8, arguments_json: []const u8) error{OutOfMemory}!lane_route.Forwarded {
        const self: *OneLane = @ptrCast(@alignCast(ctx));
        if (!std.mem.eql(u8, lane, "w")) return .{ .not_running = .{} };
        return forward.callTool(arena, io, self.endpoint, tool, arguments_json);
    }
};

fn entityCount(stub: *stub_ops.StubOps) !usize {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    return (try stub.ops().listEntities(arena_state.allocator())).len;
}

fn textOf(arena: std.mem.Allocator, forwarded: lane_route.Forwarded) ![]const u8 {
    const result = try std.json.parseFromSliceLeaky(std.json.Value, arena, forwarded.result, .{});
    return result.object.get("content").?.array.items[0].object.get("text").?.string;
}

test "a call naming a lane reaches only that lane's world; a wrong token, bad arguments and a worker that is gone are each said" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const lane_world = try stub_ops.StubOps.create(testing.allocator, io);
    defer lane_world.destroy();
    const main_world = try stub_ops.StubOps.create(testing.allocator, io);
    defer main_world.destroy();
    const lane_count_before = try entityCount(lane_world);
    const main_count_before = try entityCount(main_world);

    const worker = try server_mod.Server.start(testing.allocator, .{ .port = 0, .io = io, .bearer_token = token }, lane_world.ops());
    var worker_running = true;
    defer if (worker_running) worker.stop();
    var one: OneLane = .{ .endpoint = .{ .port = worker.port(), .token = token } };
    const main = try server_mod.Server.start(testing.allocator, .{ .port = 0, .io = io, .lanes = one.router() }, main_world.ops());
    defer main.stop();

    // Straight to the worker.
    const direct = try forward.callTool(arena, io, one.endpoint, "spawn", "{\"name\":\"Box\"}");
    try expect(direct == .result);
    try expectEqual(lane_count_before + 1, try entityCount(lane_world));

    // Through the main server's door, with `lane`.
    const main_endpoint: forward.Endpoint = .{ .port = main.port(), .token = "unused" };
    const routed = try forward.callTool(arena, io, main_endpoint, "spawn", "{\"name\":\"Crate\",\"lane\":\"w\"}");
    try expect(routed == .result);
    try expectEqual(lane_count_before + 2, try entityCount(lane_world));
    try expectEqual(main_count_before, try entityCount(main_world));
    // And without: the main world.
    _ = try forward.callTool(arena, io, main_endpoint, "spawn", "{\"name\":\"Home\"}");
    try expectEqual(main_count_before + 1, try entityCount(main_world));
    try expectEqual(lane_count_before + 2, try entityCount(lane_world));

    // The worker's own argument check comes back as the call's.
    const bad = try forward.callTool(arena, io, main_endpoint, "spawn", "{\"name\":7,\"lane\":\"w\"}");
    try expect(bad == .rpc_error);
    try expectEqual(lane_route.invalid_params, bad.rpc_error.code);

    // The token is checked.
    const wrong_token: [64]u8 = @splat('f');
    const wrong = try forward.callTool(arena, io, .{ .port = worker.port(), .token = &wrong_token }, "list_entities", "{}");
    try testing.expectEqualStrings("its endpoint refused the token", wrong.failed);

    // A worker that is gone: the lane's call fails in words, the main copy answers.
    worker.stop();
    worker_running = false;
    const gone = try forward.callTool(arena, io, main_endpoint, "list_entities", "{\"lane\":\"w\"}");
    try expect(gone == .result);
    try std.testing.expectStringStartsWith(try textOf(arena, gone), "lane 'w' did not answer: its endpoint did not answer (");
    const home = try forward.callTool(arena, io, main_endpoint, "list_entities", "{}");
    try expect(home == .result);
}
