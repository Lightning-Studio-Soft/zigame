//! `set_agent_model` (docs/EDITOR.md → "Choosing the agent and model"): the
//! one op behind the chat's agent picker, `zigame agent-model` and the tool.
const std = @import("std");
const ops_mod = @import("ops.zig");
const state_file = @import("../agent/state_file.zig");

const Session = ops_mod.Session;
const Project = ops_mod.Project;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectError = std.testing.expectError;
const expectEqualStrings = std.testing.expectEqualStrings;

const Fixture = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    session: *Session,

    fn init() !Fixture {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(std.testing.io, &buffer);
        const root = try std.fs.path.join(allocator, &.{ buffer[0..length], "proj" });
        errdefer allocator.free(root);
        var project = try Project.createWithOptions(allocator, root, "empty", "proj", .{ .git = false });
        project.deinit();
        const session = try Session.open(allocator, std.testing.io, root);
        return .{ .tmp = tmp, .root = root, .session = session };
    }

    fn deinit(self: *Fixture) void {
        self.session.deinit();
        allocator.free(self.root);
        self.tmp.cleanup();
    }
};

test "set_agent_model saves the active provider's model and effort, and default clears them" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const ops = fixture.session.ops();

    // Nothing chosen: the CLI's own, for Claude Code (no agent.json yet).
    const none = try ops.setAgentModel(arena, .{});
    try expectEqualStrings("claude", none.provider);
    try expect(none.model == null and none.effort == null);

    const before = state_file.generation();
    const picked = try ops.setAgentModel(arena, .{ .model = "opus", .effort = "high" });
    try expectEqualStrings("opus", picked.model.?);
    try expectEqualStrings("high", picked.effort.?);
    try expect(state_file.generation() > before);

    // A field left out keeps what is chosen.
    const effort_only = try ops.setAgentModel(arena, .{ .effort = "low" });
    try expectEqualStrings("opus", effort_only.model.?);
    try expectEqualStrings("low", effort_only.effort.?);

    const cleared = try ops.setAgentModel(arena, .{ .model = "default", .effort = "default" });
    try expect(cleared.model == null and cleared.effort == null);
}

test "set_agent_model keeps each provider's choice apart and refuses what could be a flag" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const ops = fixture.session.ops();

    _ = try ops.setAgentModel(arena, .{ .provider = "codex", .model = "gpt-6-sol", .effort = "xhigh" });
    const claude = try ops.setAgentModel(arena, .{ .provider = "claude" });
    try expect(claude.model == null);
    const codex = try ops.setAgentModel(arena, .{ .provider = "codex" });
    try expectEqualStrings("gpt-6-sol", codex.model.?);
    try expectEqualStrings("xhigh", codex.effort.?);

    try expectError(error.InvalidField, ops.setAgentModel(arena, .{ .model = "--dangerously-skip-permissions" }));
    try expectError(error.InvalidField, ops.setAgentModel(arena, .{ .effort = "High; rm" }));
    try expectError(error.InvalidField, ops.setAgentModel(arena, .{ .provider = "cursor" }));
}
