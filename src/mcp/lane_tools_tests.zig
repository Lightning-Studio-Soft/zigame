//! `lane_new`, `lane_ls` and `lane_stop` through the agent's door, and
//! `zigame lanes` through the terminal's, on a real session over a scratch git
//! project (no workers: the host here runs none). `lane_rm` is no tool.
const std = @import("std");
const tools = @import("tools.zig");
const api = @import("../ops/api.zig");
const ops_mod = @import("../ops/ops.zig");
const git_mod = @import("../history/git.zig");
const lanes_commands = @import("../cli/lanes_commands.zig");

const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqualStrings = std.testing.expectEqualStrings;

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

fn isError(reply: std.json.ObjectMap) bool {
    const flag = reply.get("isError") orelse return false;
    return flag == .bool and flag.bool;
}

fn contains(haystack: []const u8, needle: []const u8) bool {
    return std.mem.indexOf(u8, haystack, needle) != null;
}

const Fixture = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    session: *ops_mod.Session,
    arena_state: std.heap.ArenaAllocator,

    fn init(self: *Fixture) !void {
        self.tmp = std.testing.tmpDir(.{});
        errdefer self.tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try self.tmp.dir.realPath(std.testing.io, &buffer);
        self.root = try std.fs.path.join(allocator, &.{ buffer[0..length], "proj" });
        errdefer allocator.free(self.root);
        var project = try ops_mod.Project.createWithOptions(allocator, self.root, "empty", "proj", .{ .git = true });
        project.deinit();
        var runner: git_mod.Runner = .{ .io = std.testing.io, .root = self.root };
        if (!(runner.succeeds(allocator, &.{ "rev-parse", "--verify", "--quiet", "HEAD" }) catch false)) {
            std.debug.print("git not available in this environment; skipping\n", .{});
            return error.SkipZigTest;
        }
        self.session = try ops_mod.Session.open(allocator, std.testing.io, self.root);
        self.arena_state = .init(allocator);
    }

    fn deinit(self: *Fixture) void {
        self.arena_state.deinit();
        self.session.deinit();
        allocator.free(self.root);
        self.tmp.cleanup();
    }

    fn ctx(self: *Fixture) tools.Context {
        return .{ .arena = self.arena_state.allocator(), .io = std.testing.io, .ops = self.session.ops(), .project_dir = self.root };
    }
};

test "lane_new, lane_ls and lane_stop answer in a line each; a lane there is not is named with the lanes there are" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const arena = fixture.arena_state.allocator();

    const made = try call(fixture.ctx(), arena, "lane_new", "{\"agent_id\":\"c0ffee\",\"label\":\"Try a red sky\"}");
    try expect(!isError(made));
    try std.testing.expectStringStartsWith(text(made), "Made lane try-a-red-sky. try-a-red-sky: .claude/worktrees/try-a-red-sky on lane/try-a-red-sky, no worker, agent c0ffee, \"Try a red sky\"");
    try expect(contains(text(made), "\"lane\":\"try-a-red-sky\""));

    const kept = try call(fixture.ctx(), arena, "lane_new", "{\"agent_id\":\"c0ffee\"}");
    try std.testing.expectStringStartsWith(text(kept), "Kept lane try-a-red-sky.");

    const listed = try call(fixture.ctx(), arena, "lane_ls", "{}");
    try std.testing.expectStringStartsWith(text(listed), "1 lane(s); this host runs no workers:\ntry-a-red-sky: ");

    const unknown = try call(fixture.ctx(), arena, "lane_stop", "{\"name\":\"sea\"}");
    try expect(isError(unknown));
    try expectEqualStrings("Not stopped: no lane 'sea'; the lanes are: try-a-red-sky.", text(unknown));

    // Taking a lane away is the person's: there is no such tool.
    try std.testing.expectError(error.UnknownTool, call(fixture.ctx(), arena, "lane_rm", "{\"name\":\"try-a-red-sky\"}"));
    var forbidden = false;
    for (api.forbidden_tool_names) |name| forbidden = forbidden or std.mem.eql(u8, name, "lane_rm");
    try expect(forbidden);
}

test "zigame lanes: new, ls, rm (keeping the branch), and a refusal exits 1" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const arena = fixture.arena_state.allocator();
    var printed: std.Io.Writer.Allocating = .init(arena);
    const out = &printed.writer;

    try std.testing.expectEqual(lanes_commands.exit_ok, try lanes_commands.run(arena, fixture.session.ops(), .{ .new = .{ .name = "sky", .label = "a red sky" } }, false, out));
    try std.testing.expectEqual(lanes_commands.exit_ok, try lanes_commands.run(arena, fixture.session.ops(), .ls, false, out));
    try std.testing.expectEqual(lanes_commands.exit_failure, try lanes_commands.run(arena, fixture.session.ops(), .{ .stop = "sky" }, false, out));
    try std.testing.expectEqual(lanes_commands.exit_ok, try lanes_commands.run(arena, fixture.session.ops(), .{ .rm = .{ .name = "sky" } }, false, out));
    try std.testing.expectEqual(lanes_commands.exit_failure, try lanes_commands.run(arena, fixture.session.ops(), .{ .rm = .{ .name = "sky" } }, true, out));
    try expectEqualStrings(
        \\made: sky: .claude/worktrees/sky on lane/sky, no worker, "a red sky"
        \\sky: .claude/worktrees/sky on lane/sky, no worker, "a red sky"
        \\zigame: this host runs no lane workers (the editor and `zigame mcp` do)
        \\removed; its work is kept on the branch fork/sky
        \\{"refused":"no lane 'sky': there are no lanes yet (lane_new makes one)","lane":null,"existed":false,"kept_as":"","names":[]}
        \\
    , printed.written());
}
