//! The `eval` tool on a real session: the agent's watch
//! expression comes back as the tool's text, a Lua error is the tool's error,
//! and **no argument makes it write** — the tool has no `allow_writes` to pass,
//! so a write attempted through it is refused and the world is as it was.
const std = @import("std");
const tools = @import("tools.zig");
const ops_mod = @import("../ops/ops.zig");
const agent_api = @import("../agent/api.zig");

const allocator = std.testing.allocator;

fn call(ctx: tools.Context, arena: std.mem.Allocator, arguments_json: []const u8) !std.json.ObjectMap {
    const arguments = try std.json.parseFromSlice(std.json.Value, arena, arguments_json, .{});
    var document: std.Io.Writer.Allocating = .init(arena);
    var out: std.json.Stringify = .{ .writer = &document.writer };
    var problem: []const u8 = "";
    try tools.call(ctx, "eval", arguments.value.object, &out, &problem);
    const reply = try std.json.parseFromSlice(std.json.Value, arena, document.written(), .{});
    return reply.value.object;
}

fn text(reply: std.json.ObjectMap) []const u8 {
    return reply.get("content").?.array.items[0].object.get("text").?.string;
}

test "the eval tool answers a watch expression, reports a Lua error as the tool's error, and never writes" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const length = try tmp.dir.realPath(std.testing.io, &buffer);
    var project = try ops_mod.Project.createWithOptions(allocator, buffer[0..length], "platformer", "proj", .{ .git = false });
    project.deinit();
    const session = try ops_mod.Session.open(allocator, std.testing.io, buffer[0..length]);
    defer session.deinit();
    try session.loadDefaultScene();

    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const ctx: tools.Context = .{ .arena = arena, .io = std.testing.io, .ops = session.ops(), .project_dir = buffer[0..length] };

    const value = try call(ctx, arena, "{\"expression\":\"Player.Transform.position.y\"}");
    try std.testing.expect(value.get("isError") == null);
    try std.testing.expectEqualStrings("0.6", text(value));

    const typo = try call(ctx, arena, "{\"expression\":\"Plyer.Transform\"}");
    try std.testing.expectEqual(true, typo.get("isError").?.bool);
    try std.testing.expect(std.mem.startsWith(u8, text(typo), "console:1:"));

    // An argument the schema does not have changes nothing: read-only it stays.
    const before = session.stateDigest();
    const write = try call(ctx, arena, "{\"expression\":\"Ground.MeshRenderer = { material = 'red' }\",\"allow_writes\":true}");
    try std.testing.expectEqual(true, write.get("isError").?.bool);
    try std.testing.expect(std.mem.indexOf(u8, text(write), "read-only") != null);
    try std.testing.expectEqual(before, session.stateDigest());
}

test "the eval tool is read-only, so the agent's allowlist takes it without a prompt" {
    var listed = false;
    for (agent_api.engine_tool_names) |name| {
        if (std.mem.eql(u8, name, "eval")) listed = true;
    }
    try std.testing.expect(listed);
}
