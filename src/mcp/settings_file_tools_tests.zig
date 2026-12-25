//! **An agent cannot approve tools for itself.** What Claude Code may do unasked is in a file
//! of zigame's outside the project (`agent/claude_settings.zig`), and an engine tool that runs
//! unasked writes files too. Each one here that is told where to write is pointed at the
//! settings, by the whole path and by a way up out of the project, and they stay as they were;
//! then the same call makes a file in the project, so nothing but the path was wrong with it.
const std = @import("std");
const agent_api = @import("../agent/api.zig");
const ops_mod = @import("../ops/ops.zig");
const tools = @import("tools.zig");

const testing = std.testing;
const allocator = testing.allocator;
const io = testing.io;

const settings = "{\"permissions\":{\"allow\":[\"Read\"]}}";

/// A tool, its arguments with `@` where the path goes, and a path in the project it takes
/// (none for the two that draw: no GPU here).
const Writer = struct { []const u8, []const u8, []const u8 };
const writers = [_]Writer{
    .{ "create_scene", "{\"path\":\"@\"}", "scenes/second.json" },
    .{ "duplicate_scene", "{\"from\":\"scenes/second.json\",\"to\":\"@\"}", "scenes/third.json" },
    .{ "rename_scene", "{\"from\":\"scenes/third.json\",\"to\":\"@\"}", "scenes/fourth.json" },
    .{ "save_scene", "{\"path\":\"@\"}", "scenes/main.json" },
    .{ "make_prefab", "{\"entity\":1,\"path\":\"@\"}", "prefabs/one.json" },
    .{ "make_texture", "{\"shape\":\"dot\",\"path\":\"@\"}", "assets/dot.png" },
    .{ "make_sound", "{\"preset\":\"coin\",\"path\":\"@\"}", "assets/found.wav" },
    .{ "screenshot", "{\"path\":\"@\"}", "" },
    .{ "nav_report", "{\"out\":\"@\"}", "" },
};

test "no engine tool that runs unasked writes the file that says what runs unasked" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const base = buffer[0..try tmp.dir.realPath(io, &buffer)];
    const root = try std.fs.path.join(arena, &.{ base, "game" });
    var project = try ops_mod.Project.createWithOptions(allocator, root, "platformer", "Game", .{ .git = true });
    project.deinit();
    const session = try ops_mod.Session.open(allocator, io, root);
    defer session.deinit();
    try session.loadDefaultScene();
    try tmp.dir.createDirPath(io, "zigame/claude");
    try tmp.dir.writeFile(io, .{ .sub_path = "zigame/claude/settings-1.json", .data = settings });
    const whole = try std.mem.replaceOwned(u8, arena, try std.fs.path.join(arena, &.{ base, "zigame", "claude", "settings-1.json" }), "\\", "/");

    const ctx: tools.Context = .{ .arena = arena, .io = io, .ops = session.agentOps(), .project_dir = root };
    for (writers) |writer| {
        const tool, const arguments, const good = writer;
        for (agent_api.engine_tool_names) |unasked| {
            if (std.mem.eql(u8, unasked, tool)) break;
        } else return error.AsksAPerson;
        for ([_][]const u8{ whole, "../zigame/claude/settings-1.json", "assets/../../zigame/claude/settings-1.json" }) |path| {
            if (try succeeds(ctx, tool, arguments, path)) {
                std.debug.print("{s} took {s}\n", .{ tool, path });
                return error.LeftTheProject;
            }
            try testing.expectEqualStrings(settings, try tmp.dir.readFileAlloc(io, "zigame/claude/settings-1.json", arena, .limited(1 << 20)));
        }
        if (good.len > 0 and !try succeeds(ctx, tool, arguments, good)) return error.ItsCallIsWrong;
    }
}

fn succeeds(ctx: tools.Context, tool: []const u8, arguments: []const u8, path: []const u8) !bool {
    const text = try std.mem.replaceOwned(u8, ctx.arena, arguments, "@", path);
    const given = try std.json.parseFromSliceLeaky(std.json.Value, ctx.arena, text, .{});
    var document: std.Io.Writer.Allocating = .init(ctx.arena);
    var out: std.json.Stringify = .{ .writer = &document.writer };
    var problem: []const u8 = "";
    tools.call(ctx, tool, given.object, &out, &problem) catch return false;
    const answer = try std.json.parseFromSliceLeaky(std.json.Value, ctx.arena, document.written(), .{});
    const failed = if (answer.object.get("isError")) |value| value == .bool and value.bool else false;
    if (failed and std.mem.indexOf(u8, path, "settings-1.json") == null) std.debug.print("{s} {s}: {s}\n", .{ tool, text, document.written() });
    return !failed;
}
