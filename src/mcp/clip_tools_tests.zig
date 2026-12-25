//! `borrow_clips` through the agent's door, on a real session: a walk borrowed
//! by what a prompt says, the lines that answer it within the budget however
//! many clips there are, and a refusal as an error result in words.
const std = @import("std");
const tools = @import("tools.zig");
const ops_mod = @import("../ops/ops.zig");
const answer_budget = @import("answer_budget.zig");
const figures = @import("../animation/figure_fixture.zig");

const allocator = std.testing.allocator;
const expect = std.testing.expect;

fn call(ctx: tools.Context, arena: std.mem.Allocator, arguments_json: []const u8) !std.json.ObjectMap {
    const arguments = try std.json.parseFromSlice(std.json.Value, arena, arguments_json, .{});
    var document: std.Io.Writer.Allocating = .init(arena);
    var out: std.json.Stringify = .{ .writer = &document.writer };
    var problem: []const u8 = "";
    tools.call(ctx, "borrow_clips", arguments.value.object, &out, &problem) catch |err| {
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

test "borrow_clips answers how each clip came over within the budget, and a refusal in words" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const length = try tmp.dir.realPath(std.testing.io, &buffer);
    const root = try std.fs.path.join(allocator, &.{ buffer[0..length], "proj" });
    defer allocator.free(root);
    {
        var project = try ops_mod.Project.createWithOptions(allocator, root, "empty", "proj", .{ .git = false });
        defer project.deinit();
        const hero = try figures.heroGlb(allocator);
        defer allocator.free(hero);
        try project.writeFile("assets/hero.glb", hero);
        const stocky = try figures.stockyGlb(allocator);
        defer allocator.free(stocky);
        try project.writeFile("assets/stocky.glb", stocky);
    }
    const session = try ops_mod.Session.open(allocator, std.testing.io, root);
    defer session.deinit();
    try session.loadDefaultScene();
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const ctx = tools.Context{ .arena = arena, .io = std.testing.io, .ops = session.ops() };

    const first = try call(ctx, arena, "{\"model\":\"assets/stocky.glb\",\"from\":\"assets/hero.glb\",\"clips\":{\"Go\":\"Walk\",\"Crawl\":\"Crawl\"}}");
    try expect(first.get("isError") == null);
    try holds(text(first), "assets/stocky.glb plays 2 clips of assets/hero.glb\n");
    try holds(text(first), "  \"Go\" (their \"Walk\") 1.00 s\n");
    try holds(text(first), "  \"Crawl\" 1.40 s, hands held to the ground for ");
    try holds(text(first), "as its legs are long\n");
    try holds(text(first), "written to assets/stocky.glb.clips.json\n");
    try holds(text(first), "Look at each of them: render_asset {\"file\":\"assets/stocky.glb\",\"clip\":\"Go\"}.");

    // By the names they have there, as a list.
    try holds(text(try call(ctx, arena, "{\"model\":\"assets/stocky.glb\",\"from\":\"assets/hero.glb\",\"clips\":[\"Idle\"]}")), "assets/stocky.glb plays 3 clips of assets/hero.glb\n");
    const wrong = try call(ctx, arena, "{\"model\":\"assets/stocky.glb\",\"from\":\"assets/hero.glb\",\"clips\":\"Idle\"}");
    try expect(wrong.get("isError").?.bool);
    try holds(text(wrong), "or a list of names");

    // As many clips as fit in a file: their rows stop at the budget.
    var many: std.Io.Writer.Allocating = .init(arena);
    try many.writer.writeAll("{\"model\":\"assets/stocky.glb\",\"from\":\"assets/hero.glb\",\"clips\":{");
    for (0..60) |index| try many.writer.print("{s}\"A clip with rather a long name, number {d}\":\"Clap\"", .{ if (index > 0) "," else "", index });
    try many.writer.writeAll("}}");
    const crowded = text(try call(ctx, arena, many.written()));
    try expect(crowded.len < answer_budget.ceiling);
    try holds(crowded, "assets/stocky.glb plays 63 clips of assets/hero.glb\n");
    try holds(crowded, "more (detail lists them)\n");
    const whole = text(try call(ctx, arena, "{\"model\":\"assets/stocky.glb\",\"detail\":true}"));
    try holds(whole, "number 59\"");
    try holds(whole, "    spine_01 follows Hips and Spine, 67 % of the way (by place)\n");

    const refused = try call(ctx, arena, "{\"model\":\"assets/stocky.glb\",\"from\":\"assets/hero.glb\",\"clips\":{\"Fly\":\"Fly\"}}");
    try expect(refused.get("isError").?.bool);
    try holds(text(refused), "assets/hero.glb has no clip \"Fly\"");
}
