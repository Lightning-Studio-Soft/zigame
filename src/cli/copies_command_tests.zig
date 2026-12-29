//! `zigame copies <dir> ls|place|remove <id>` on a real Session: the words it is typed with, and what it prints.
const std = @import("std");
const args = @import("args.zig");
const fixtures = @import("../assets/fixtures.zig");
const ops_mod = @import("../ops/ops.zig");
const api = @import("../ops/api.zig");
const copies_command = @import("copies_command.zig");

const Session = ops_mod.Session;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

test "zigame copies: places, lists and removes one by one, and says what is missing" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const length = try tmp.dir.realPath(std.testing.io, &buffer);
    const root = try std.fs.path.join(allocator, &.{ buffer[0..length], "proj" });
    defer allocator.free(root);
    var project = try ops_mod.Project.createWithOptions(allocator, root, "empty", "proj", .{ .git = false });
    project.deinit();
    try tmp.dir.createDirPath(std.testing.io, "proj/assets");
    const mesh = try fixtures.boxGlb(allocator, .{ 0.5, 1, 0.5 });
    defer allocator.free(mesh);
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "proj/assets/post.glb", .data = mesh });
    const session = try Session.open(allocator, std.testing.io, root);
    defer session.deinit();
    try session.loadDefaultScene();
    const posts = try session.ops().spawn(.{ .name = "Posts", .components_json = "{\"Transform\":{},\"ModelScatter\":{\"mesh\":\"assets/post.glb\"}}" });
    const bare = try session.ops().spawn(.{ .name = "Bare", .components_json = "{\"Transform\":{}}" });

    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const Case = struct { words: []const []const u8, entity: ?api.Entity = null, code: ?u8 = copies_command.exit_ok, says: []const u8 };
    for ([_]Case{
        .{ .words = &.{ "copies", ".", "place", "1", "--at", "-3,0,2", "--standing", "--turn", "-90", "--scale", "2" }, .says = "placed 1 in assets/posts.places: 1 now" },
        .{ .words = &.{ "copies", ".", "place", "1", "--at", "5,1,2" }, .says = "placed 1 in assets/posts.places: 2 now" },
        .{ .words = &.{ "copies", ".", "ls", "1" }, .says = "0  at -3.00, 2.00, 2.00  turned 0, -90, 0  size 2.00, 2.00, 2.00\n" },
        .{ .words = &.{ "copies", ".", "ls", "1", "--limit", "1" }, .says = "and 1 more (--limit)" },
        .{ .words = &.{ "copies", ".", "ls", "1", "--at", "5,0,2", "--radius", "1", "--json" }, .says = "{\"file\":\"assets/posts.places\",\"total\":2,\"within\":1,\"copies\":[{\"index\":1,\"position\":[5,1,2]}]}\n" },
        .{ .words = &.{ "copies", ".", "ls", "1", "--radius", "3" }, .code = null, .says = "--radius needs --at x,y,z" },
        .{ .words = &.{ "copies", ".", "remove", "1" }, .code = null, .says = "remove needs --at x,y,z" },
        // Its foot is there: its own middle is two metres up.
        .{ .words = &.{ "copies", ".", "remove", "1", "--at", "-3,0,2" }, .says = "removed 1 from assets/posts.places: 1 now" },
        .{ .words = &.{ "copies", ".", "remove", "1", "--at", "-3,0,2" }, .says = "removed 0 from assets/posts.places: 1 now" },
        .{ .words = &.{ "copies", ".", "remove", "1", "--at", "0,0,0", "--radius", "50" }, .says = "removed 1 from assets/posts.places: 0 now" },
        .{ .words = &.{ "copies", ".", "ls", "2" }, .entity = bare, .code = copies_command.exit_failure, .says = "has no ModelScatter" },
    }) |case| {
        const invocation = try args.parse(case.words);
        var output: std.Io.Writer.Allocating = .init(allocator);
        defer output.deinit();
        errdefer std.debug.print("{s} said: {s}\n", .{ case.words[2], output.written() });
        const request = try copies_command.requestOf(arena, &invocation, case.entity orelse posts, &output.writer);
        try expectEqual(case.code == null, request == null);
        if (request) |wanted| {
            var quiet = wanted;
            quiet.checkpoint = false;
            try expectEqual(case.code.?, try copies_command.run(session.ops(), arena, quiet, invocation.json, &output.writer));
        }
        try expect(std.mem.indexOf(u8, output.written(), case.says) != null);
    }
    try std.testing.expectError(error.UnknownCopiesAction, args.parse(&.{ "copies", ".", "paint", "1" }));
}
