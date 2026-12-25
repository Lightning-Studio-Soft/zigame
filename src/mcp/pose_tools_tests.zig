//! `pose_bones` through the agent's door, on a real session: a bone turned by
//! what a prompt says, the lines that answer it, and a refusal as an error
//! result in words.
const std = @import("std");
const tools = @import("tools.zig");
const ops_mod = @import("../ops/ops.zig");
const answer_budget = @import("answer_budget.zig");
const climb = @import("../animation/climb_fixture.zig");

const allocator = std.testing.allocator;
const expect = std.testing.expect;

fn call(ctx: tools.Context, arena: std.mem.Allocator, arguments_json: []const u8) !std.json.ObjectMap {
    const arguments = try std.json.parseFromSlice(std.json.Value, arena, arguments_json, .{});
    var document: std.Io.Writer.Allocating = .init(arena);
    var out: std.json.Stringify = .{ .writer = &document.writer };
    var problem: []const u8 = "";
    tools.call(ctx, "pose_bones", arguments.value.object, &out, &problem) catch |err| {
        std.debug.print("\n{s}\n", .{problem});
        return err;
    };
    const reply = try std.json.parseFromSlice(std.json.Value, arena, document.written(), .{});
    return reply.value.object;
}

fn text(reply: std.json.ObjectMap) []const u8 {
    return reply.get("content").?.array.items[0].object.get("text").?.string;
}

fn holds(whole: []const u8, part: []const u8) !void {
    if (std.mem.indexOf(u8, whole, part) != null) return;
    std.debug.print("\nno \"{s}\" in:\n{s}\n", .{ part, whole });
    return error.TestUnexpectedResult;
}

test "pose_bones answers how a character stands within the budget, and a refusal in words" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const length = try tmp.dir.realPath(std.testing.io, &buffer);
    const root = try std.fs.path.join(allocator, &.{ buffer[0..length], "proj" });
    defer allocator.free(root);
    {
        var project = try ops_mod.Project.createWithOptions(allocator, root, "empty", "proj", .{ .git = false });
        defer project.deinit();
        const glb = try climb.climberGlb(allocator);
        defer allocator.free(glb);
        try project.writeFile("assets/climber.glb", glb);
        // More poses than an answer has room for.
        var file: std.Io.Writer.Allocating = .init(allocator);
        defer file.deinit();
        try file.writer.writeAll("{\"poses\": {");
        for (0..120) |index| try file.writer.print("{s}\"A pose with rather a long name, number {d}\": {{\"Head\": [0, {d}, 0]}}", .{ if (index > 0) ", " else "", index, index });
        try file.writer.writeAll("}}");
        try project.writeFile("assets/climber.glb.poses.json", file.written());
    }
    const session = try ops_mod.Session.open(allocator, std.testing.io, root);
    defer session.deinit();
    try session.loadDefaultScene();
    const hero = try session.ops().spawn(.{ .name = "Hero", .components_json = "{\"Transform\":{},\"MeshRenderer\":{\"mesh\":\"assets/climber.glb\"},\"Animator\":{\"clip\":\"Idle\"},\"LimbIk\":{\"limbs\":[{\"bone\":\"LeftHand\"}]}}" });

    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const ctx = tools.Context{ .arena = arena, .io = std.testing.io, .ops = session.ops() };

    const turned = try call(ctx, arena, try std.fmt.allocPrint(arena, "{{\"entity\":{d},\"bones\":{{\"Head\":[0,30,0],\"Spine\":{{\"turn\":[10,0,0],\"mode\":\"add\"}}}}}}", .{hero}));
    try expect(turned.get("isError") == null);
    try expect(text(turned).len < answer_budget.ceiling);
    try holds(text(turned), "2 bones turned by hand");
    try holds(text(turned), "  Head: over [0, 30, 0]\n  Spine: add [10, 0, 0]\n");
    try holds(text(turned), "more (detail names them)");
    const whole = text(try call(ctx, arena, try std.fmt.allocPrint(arena, "{{\"entity\":{d},\"detail\":true}}", .{hero})));
    try holds(whole, "number 119\"");
    try holds(whole, "LeftMiddle1 ");

    // As many turned as there may be: their rows stop at the budget too.
    var many: std.Io.Writer.Allocating = .init(arena);
    try many.writer.print("{{\"entity\":{d},\"bones\":{{", .{hero});
    var added: usize = 0;
    for (climb.nodes) |node| {
        if (node.tip or added == 32) continue;
        try many.writer.print("{s}\"{s}\":{{\"turn\":[1.125,-12.375,103.625],\"move\":[0.125,0.0625,0.03125],\"weight\":0.625}}", .{ if (added > 0) "," else "", node.name });
        added += 1;
    }
    try many.writer.writeAll("}}");
    const crowded = text(try call(ctx, arena, many.written()));
    try expect(crowded.len < answer_budget.ceiling);
    try holds(crowded, "more (detail lists them)");
    try holds(crowded, "bones: detail shows the rest");

    const taken = text(try call(ctx, arena, try std.fmt.allocPrint(arena, "{{\"entity\":{d},\"limb\":\"LeftHand\",\"to\":\"fk\",\"release_all\":true}}", .{hero})));
    try holds(taken, "3 bones turned by hand");
    try expect(std.mem.indexOf(u8, taken, "render_asset") == null);
    const kept = text(try call(ctx, arena, try std.fmt.allocPrint(arena, "{{\"entity\":{d},\"save_as\":\"Look \\\"up\\\"\"}}", .{hero})));
    try expect(kept.len < answer_budget.ceiling);
    try holds(kept, "Look at the pose: render_asset {\"file\":\"assets/climber.glb\",\"clip\":\"Look \\\"up\\\"\"}\n");

    const none = try call(ctx, arena, try std.fmt.allocPrint(arena, "{{\"entity\":{d},\"bones\":{{\"Hed\":[0,30,0]}}}}", .{hero}));
    try expect(none.get("isError").?.bool);
    try holds(text(none), "has no bone \"Hed\" (did you mean \"Head\"?)");
}
