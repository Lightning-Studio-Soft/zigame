//! `check_colorblind` as an agent calls it: after a screenshot, which colours of
//! it look alike to whom.
const std = @import("std");
const tools = @import("tools.zig");
const berries = @import("../ops/color_ops_tests.zig").berries;
const ops_mod = @import("../ops/ops.zig");

const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqualStrings = std.testing.expectEqualStrings;

const Caller = struct {
    ctx: tools.Context,
    problem: []const u8 = "",
    failed: bool = false,

    fn text(self: *Caller, arguments_json: []const u8) ![]const u8 {
        const arena = self.ctx.arena;
        const arguments = try std.json.parseFromSliceLeaky(std.json.Value, arena, arguments_json, .{});
        var document: std.Io.Writer.Allocating = .init(arena);
        var out: std.json.Stringify = .{ .writer = &document.writer };
        try tools.call(self.ctx, "check_colorblind", arguments.object, &out, &self.problem);
        const reply = try std.json.parseFromSliceLeaky(std.json.Value, arena, document.written(), .{});
        self.failed = if (reply.object.get("isError")) |flag| flag == .bool and flag.bool else false;
        return reply.object.get("content").?.array.items[0].object.get("text").?.string;
    }
};

test "an agent asks which colours of a picture look alike, to whom and where" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = buffer[0..try tmp.dir.realPath(std.testing.io, &buffer)];
    var project = try ops_mod.Project.createWithOptions(allocator, root, "empty", "Berries", .{ .git = false });
    project.deinit();
    const session = try ops_mod.Session.open(allocator, std.testing.io, root);
    defer session.deinit();
    const bytes = try berries();
    defer allocator.free(bytes);
    try session.project.writeFile("shot.png", bytes);
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var caller: Caller = .{ .ctx = .{ .ops = session.agentOps(), .arena = arena, .io = std.testing.io } };

    const answer = try std.json.parseFromSliceLeaky(std.json.Value, arena, try caller.text("{\"picture\":\"shot.png\",\"seen_by\":\"deutan\"}"), .{});
    try expect(!caller.failed);
    const alike = answer.object.get("alike").?.array.items;
    try expect(alike.len >= 1);
    var named = false;
    for (alike) |pair| {
        const second = pair.object.get("second").?.object;
        try expectEqualStrings("#5c8228", pair.object.get("first").?.object.get("color").?.string);
        try expectEqualStrings("#aa5a28", second.get("color").?.string);
        // The berries' middle in the picture's own pixels.
        try std.testing.expectEqual(@as(i64, 90), second.get("around").?.array.items[0].integer);
        try std.testing.expectEqual(@as(i64, 60), second.get("around").?.array.items[1].integer);
        try expect(pair.object.get("apart_to_them").?.integer < 10);
        named = named or std.mem.eql(u8, pair.object.get("to").?.string, "deutan");
    }
    try expect(named);
    try expect(std.mem.endsWith(u8, answer.object.get("picture").?.string, "shot.deutan.png"));

    const refusal = try caller.text("{\"picture\":\"gone.png\"}");
    try expect(caller.failed and std.mem.indexOf(u8, refusal, "screenshot makes a picture") != null);
    try std.testing.expectError(error.InvalidParams, caller.text("{\"picture\":\"shot.png\",\"seen_by\":\"cats\"}"));
    try expectEqualStrings("argument \"seen_by\" must be protan, deutan or tritan", caller.problem);
}
