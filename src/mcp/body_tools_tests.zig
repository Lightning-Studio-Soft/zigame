//! `make_body` and `get_body` through the agent's door, on a real session: a
//! line per part within an answer's budget, what to do next, and a refusal as
//! an error result in words.
const std = @import("std");
const tools = @import("tools.zig");
const ops_mod = @import("../ops/ops.zig");
const answer_budget = @import("answer_budget.zig");
const climb = @import("../animation/climb_fixture.zig");

const allocator = std.testing.allocator;
const expect = std.testing.expect;

fn call(ctx: tools.Context, arena: std.mem.Allocator, name: []const u8, arguments_json: []const u8) !std.json.ObjectMap {
    const arguments = try std.json.parseFromSlice(std.json.Value, arena, arguments_json, .{});
    var document: std.Io.Writer.Allocating = .init(arena);
    var out: std.json.Stringify = .{ .writer = &document.writer };
    var problem: []const u8 = "";
    try tools.call(ctx, name, arguments.value.object, &out, &problem);
    const reply = try std.json.parseFromSlice(std.json.Value, arena, document.written(), .{});
    return reply.value.object;
}

fn text(reply: std.json.ObjectMap) []const u8 {
    return reply.get("content").?.array.items[0].object.get("text").?.string;
}

test "make_body and get_body answer a line per part, and a refusal in words" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const length = try tmp.dir.realPath(std.testing.io, &buffer);
    const root = try std.fs.path.join(allocator, &.{ buffer[0..length], "proj" });
    defer allocator.free(root);
    var project = try ops_mod.Project.createWithOptions(allocator, root, "empty", "proj", .{ .git = false });
    defer project.deinit();
    const glb = try climb.climberGlb(allocator);
    defer allocator.free(glb);
    try project.writeFile("assets/climber.glb", glb);
    const session = try ops_mod.Session.open(allocator, std.testing.io, root);
    defer session.deinit();
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const ctx = tools.Context{ .arena = arena, .io = std.testing.io, .ops = session.ops(), .project_dir = root };

    const none = try call(ctx, arena, "get_body", "{\"model\":\"assets/climber.glb\"}");
    try expect(none.get("isError").?.bool);
    try std.testing.expectEqualStrings("assets/climber.glb has no body yet: make_body fits one to it", text(none));

    const made = text(try call(ctx, arena, "make_body", "{\"model\":\"assets/climber.glb\",\"mass\":70}"));
    try expect(made.len < answer_budget.ceiling);
    try expect(std.mem.startsWith(u8, made, "assets/climber.glb.body.json: "));
    try expect(std.mem.indexOf(u8, made, " kg, 1.") != null);
    try expect(std.mem.indexOf(u8, made, "\n  LeftShin on LeftThigh: capsule ") != null);
    try expect(std.mem.indexOf(u8, made, "render_asset {\"file\":\"assets/climber.glb\",\"body\":true}") != null);

    const read = text(try call(ctx, arena, "get_body", "{\"model\":\"assets/climber.glb\"}"));
    try expect(std.mem.startsWith(u8, made, read));
    const again = try call(ctx, arena, "make_body", "{\"model\":\"assets/climber.glb\"}");
    try expect(again.get("isError").?.bool);
}
