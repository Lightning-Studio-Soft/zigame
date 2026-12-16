//! `zigame lanes <dir> keep` and `rm` past the limit, through
//! `lanes_commands.run` on a Session over a scratch git project. The
//! person's settings file is a scratch one (`Host.settings_file`).
const std = @import("std");
const lanes_commands = @import("lanes_commands.zig");
const ops_mod = @import("../ops/ops.zig");
const Project = @import("../project/project.zig").Project;
const git_mod = @import("../history/git.zig");

const testing = std.testing;
const expectEqual = testing.expectEqual;
const expectEqualStrings = testing.expectEqualStrings;

test "zigame lanes keep says and changes the kept-copies settings; rm past the limit names what it deleted" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const base = buffer[0..try tmp.dir.realPath(testing.io, &buffer)];
    const root = try std.fs.path.join(arena, &.{ base, "proj" });
    var project = try Project.createWithOptions(testing.allocator, root, "empty", "proj", .{ .git = true });
    project.deinit();
    var runner: git_mod.Runner = .{ .io = testing.io, .root = root };
    if (!(runner.succeeds(arena, &.{ "rev-parse", "--verify", "--quiet", "HEAD" }) catch false)) return error.SkipZigTest;
    const session = try ops_mod.Session.open(testing.allocator, testing.io, root);
    defer session.deinit();
    const file = try std.fs.path.join(arena, &.{ base, "config", "lanes.json" });
    session.lanes = .{ .now = 1765400000, .settings_file = file };
    const ops = session.ops();
    var printed: std.Io.Writer.Allocating = .init(arena);
    const out = &printed.writer;

    try expectEqual(lanes_commands.exit_ok, try lanes_commands.run(arena, ops, .{ .keep = .{} }, false, out));
    try expectEqual(lanes_commands.exit_ok, try lanes_commands.run(arena, ops, .{ .keep = .{ .max_kept = 1, .upload = false } }, false, out));
    try expectEqual(lanes_commands.exit_failure, try lanes_commands.run(arena, ops, .{ .keep = .{ .max_kept = 1001 } }, false, out));
    for ([_][]const u8{ "a", "b" }) |name| {
        try expectEqual(lanes_commands.exit_ok, try lanes_commands.run(arena, ops, .{ .new = .{ .name = name } }, false, out));
        try expectEqual(lanes_commands.exit_ok, try lanes_commands.run(arena, ops, .{ .rm = .{ .name = name } }, false, out));
    }
    try expectEqual(lanes_commands.exit_ok, try lanes_commands.run(arena, ops, .{ .keep = .{} }, true, out));
    const expected = try std.fmt.allocPrint(arena,
        \\keeps up to 20 lane copies as forks (0 now); does not upload them (the project has no git remote)
        \\(your setting, for every project: {s})
        \\keeps up to 1 lane copy as forks (0 now); does not upload them (the project has no git remote)
        \\(your setting, for every project: {s})
        \\zigame: the limit of kept lane copies is 0 to 1000
        \\made: a: .claude/worktrees/a on lane/a, no worker
        \\removed; its work is kept on the branch fork/a
        \\made: b: .claude/worktrees/b on lane/b, no worker
        \\removed; its work is kept on the branch fork/b; past the limit of 1 kept lane copies, deleted the oldest: fork/a
        \\{{"refused":"","max_kept":1,"upload":false,"remote":"","kept":["fork/b"],"file":{f}}}
        \\
    , .{ file, file, std.json.fmt(file, .{}) });
    try expectEqualStrings(expected, printed.written());
}

test "zigame lanes <dir> keep parses --max-kept and --upload / --no-upload, and nothing else" {
    const args = @import("args.zig");
    const said = try args.parse(&.{ "lanes", "game", "keep" });
    try expectEqual(args.LanesAction.keep, said.lanes_action.?);
    try testing.expect(said.max_kept == null and !said.upload and !said.no_upload);
    const set = try args.parse(&.{ "lanes", "game", "keep", "--max-kept", "5", "--no-upload" });
    try expectEqual(@as(u32, 5), set.max_kept.?);
    try testing.expect(set.no_upload and !set.upload);
    const on = try args.parse(&.{ "lanes", "game", "keep", "--upload" });
    try testing.expect(on.upload);
    try testing.expectError(error.InvalidOptionValue, args.parse(&.{ "lanes", "game", "keep", "--max-kept", "lots" }));
    try testing.expectError(error.TooManyArguments, args.parse(&.{ "lanes", "game", "keep", "5" }));
}
