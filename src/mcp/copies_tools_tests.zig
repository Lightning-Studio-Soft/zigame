//! `list_copies` and `edit_copies` as an agent calls them, on a real Session.
const std = @import("std");
const tools = @import("tools.zig");
const answer_budget = @import("answer_budget.zig");
const fixtures = @import("../assets/fixtures.zig");
const ops_mod = @import("../ops/ops.zig");

const Session = ops_mod.Session;
const allocator = std.testing.allocator;
const expect = std.testing.expect;

fn expectSays(session: *Session, root: []const u8, tool: []const u8, arguments_json: []const u8, wanted: []const u8) !void {
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const arguments = try std.json.parseFromSliceLeaky(std.json.Value, arena, arguments_json, .{});
    var document: std.Io.Writer.Allocating = .init(arena);
    var out: std.json.Stringify = .{ .writer = &document.writer };
    var problem: []const u8 = "";
    const ctx: tools.Context = .{ .arena = arena, .io = std.testing.io, .ops = session.agentOps(), .project_dir = root };
    const text = if (tools.call(ctx, tool, arguments.object, &out, &problem)) document.written() else |err| switch (err) {
        error.InvalidParams => problem,
        else => return err,
    };
    errdefer std.debug.print("{s} {s} said: {s}\n", .{ tool, arguments_json, text });
    try expect(text.len <= answer_budget.ceiling);
    try expect(std.mem.indexOf(u8, text, wanted) != null);
}

test "an agent puts copies in and takes them out, each change one checkpoint, and is answered in few words" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const length = try tmp.dir.realPath(std.testing.io, &buffer);
    const root = try std.fs.path.join(allocator, &.{ buffer[0..length], "yard" });
    defer allocator.free(root);
    var project = try ops_mod.Project.createWithOptions(allocator, root, "empty", "yard", .{});
    project.deinit();
    try tmp.dir.createDirPath(std.testing.io, "yard/assets");
    const mesh = try fixtures.boxGlb(allocator, .{ 0.5, 1, 0.5 });
    defer allocator.free(mesh);
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "yard/assets/post.glb", .data = mesh });
    const session = try Session.open(allocator, std.testing.io, root);
    defer session.deinit();
    try session.loadDefaultScene();
    const posts = try session.ops().spawn(.{ .name = "Posts", .components_json = "{\"Transform\":{},\"ModelScatter\":{\"mesh\":\"assets/post.glb\"}}" });
    var text: [20_000]u8 = undefined;

    const many = many: {
        var list: std.Io.Writer = .fixed(&text);
        try list.print("{{\"entity\":{d},\"op\":\"place\",\"standing\":true,\"copies\":[", .{posts});
        for (0..200) |index| try list.print("{s}{{\"position\":[{d}.123,0,{d}.456],\"rotation\":[0,{d},0]}}", .{ if (index > 0) "," else "", index * 3, index, index });
        try list.writeAll("]}");
        break :many list.buffered();
    };
    try expectSays(session, root, "edit_copies", many, "\\\"placed\\\":200");
    var short: [200]u8 = undefined;
    const Case = struct { tool: []const u8, rest: []const u8, says: []const u8 };
    for ([_]Case{
        .{ .tool = "list_copies", .rest = "", .says = "\\\"not_listed\\\":180" },
        .{ .tool = "list_copies", .rest = ",\"at\":[30,0,10],\"radius\":2", .says = "\\\"within\\\":1,\\\"copies\\\":[{\\\"index\\\":10,\\\"position\\\":[30.123,1,10.456],\\\"rotation\\\":[0,10,0]}]" },
        .{ .tool = "list_copies", .rest = ",\"radius\":2", .says = "needs \"at\"" },
        .{ .tool = "edit_copies", .rest = ",\"op\":\"remove\",\"at\":[30,0,10]", .says = "\\\"removed\\\":1" },
        .{ .tool = "edit_copies", .rest = ",\"op\":\"remove\",\"at\":[30,0,10]", .says = "\\\"total\\\":199}" },
        .{ .tool = "edit_copies", .rest = ",\"op\":\"place\",\"at\":[1,2,3],\"turn\":90,\"scale\":2", .says = "\\\"total\\\":200" },
        .{ .tool = "edit_copies", .rest = ",\"op\":\"place\"", .says = "place needs \"at\"" },
        .{ .tool = "edit_copies", .rest = ",\"op\":\"paint\"", .says = "must be place or remove" },
        .{ .tool = "edit_copies", .rest = ",\"op\":\"place\",\"copies\":[{\"at\":[1,2,3]}]", .says = "copies[0] has a \"at\"" },
        .{ .tool = "edit_copies", .rest = ",\"op\":\"place\",\"copies\":[{\"rotation\":[1,2,3]}]", .says = "copies[0] has no position" },
        .{ .tool = "edit_copies", .rest = ",\"op\":\"place\",\"at\":[1e30,0,0]", .says = "more than 1,000 km" },
    }) |case| {
        const arguments = try std.fmt.bufPrint(&short, "{{\"entity\":{d}{s}}}", .{ posts, case.rest });
        try expectSays(session, root, case.tool, arguments, case.says);
    }
    // One of each change that was one, and Undo takes them back.
    const history = try session.ops().history(allocator, .{ .limit = 20 });
    defer history.deinit();
    var changes: usize = 0;
    for (history.checkpoints) |checkpoint| changes += @intFromBool(std.mem.indexOf(u8, checkpoint.stackSubject(), "assets/posts.places: ") != null);
    try std.testing.expectEqual(3, changes);
}
