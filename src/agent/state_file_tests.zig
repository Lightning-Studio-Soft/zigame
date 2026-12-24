//! The person's model and effort choice on disk: one writer behind every door,
//! read back per provider, never a value that could be a flag.
const std = @import("std");
const state_file = @import("state_file.zig");
const Project = @import("../project/project.zig").Project;

const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

const Fixture = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    project: Project,

    fn init() !Fixture {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.fs.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(std.testing.io, &buffer);
        const root = try std.fs.path.join(allocator, &.{ buffer[0..length], "game" });
        errdefer allocator.free(root);
        const project = try Project.createWithOptions(allocator, root, "empty", "Choice", .{ .git = false });
        return .{ .tmp = tmp, .root = root, .project = project };
    }

    fn deinit(self: *Fixture) void {
        self.project.deinit();
        allocator.free(self.root);
        self.tmp.cleanup();
    }
};

test "a choice is written per provider, keeps the conversation, and bumps the generation" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try fixture.project.writeFile(state_file.state_file,
        \\{"session_id":"abc-1","provider":"codex","model":"gpt-6-astra","cost_usd":0.5}
    );
    const before = state_file.generation();
    try state_file.writeChoice(allocator, &fixture.project, .codex, "gpt-6-sol", "high");
    try expect(state_file.generation() != before);

    var choice = state_file.readChoice(allocator, &fixture.project, .codex);
    defer choice.deinit();
    try expectEqualStrings("gpt-6-sol", choice.model.?);
    try expectEqualStrings("high", choice.effort.?);

    // The active file keeps its conversation; the reported model was the old choice's.
    const bytes = try fixture.project.readFile(allocator, state_file.state_file, state_file.max_state_bytes);
    defer allocator.free(bytes);
    var parsed = try state_file.parseState(allocator, bytes);
    defer parsed.deinit();
    try expectEqualStrings("abc-1", parsed.value.session_id.?);
    try expect(parsed.value.model == null);
    try expect(parsed.value.cost_usd.? == 0.5);

    // Another provider's choice is its own, and leaves the active file alone.
    try state_file.writeChoice(allocator, &fixture.project, .claude, null, "max");
    var claude = state_file.readChoice(allocator, &fixture.project, .claude);
    defer claude.deinit();
    try expect(claude.model == null);
    try expectEqualStrings("max", claude.effort.?);
    var codex = state_file.readChoice(allocator, &fixture.project, .codex);
    defer codex.deinit();
    try expectEqualStrings("gpt-6-sol", codex.model.?);
}

test "a value that could be a flag is refused, and one already on disk is dropped" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try std.testing.expectError(error.InvalidModel, state_file.writeChoice(allocator, &fixture.project, .claude, "--evil", null));
    try std.testing.expectError(error.InvalidEffort, state_file.writeChoice(allocator, &fixture.project, .claude, null, "high\" -x"));
    try fixture.project.writeFile(".zigame/agent-claude.json",
        \\{"provider":"claude","model_choice":"--x","effort_choice":"--y"}
    );
    var choice = state_file.readChoice(allocator, &fixture.project, .claude);
    defer choice.deinit();
    try expect(choice.model == null);
    try expect(choice.effort == null);
}

test "whose conversation a project has is read from its own files, a file from before accounts too" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try expectEqual(.none, state_file.conversationIn(arena, &fixture.project, .claude));

    // What 1.0.2 left: no word of an account.
    try fixture.project.writeFile(state_file.state_file,
        \\{"session_id":"old-one","provider":"claude","model":"some-model"}
    );
    try expectEqual(.usual, state_file.conversationIn(arena, &fixture.project, .claude));
    try expectEqual(.none, state_file.conversationIn(arena, &fixture.project, .codex));
    // Codex took over since; Claude Code's is in its own file.
    try fixture.project.writeFile(state_file.state_file,
        \\{"session_id":"a-thread","provider":"codex"}
    );
    try fixture.project.writeFile(".zigame/agent-claude.json",
        \\{"session_id":"old-one","provider":"claude"}
    );
    try expectEqual(.usual, state_file.conversationIn(arena, &fixture.project, .claude));
    try expectEqual(.usual, state_file.conversationIn(arena, &fixture.project, .codex));
    try fixture.project.writeFile(state_file.state_file,
        \\{"session_id":null,"provider":"claude","account":"claude-2"}
    );
    try expectEqualStrings("claude-2", state_file.conversationIn(arena, &fixture.project, .claude).of);
}

test "an account's model is its own, and the usual one's stays beside it" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try state_file.writeChoiceOf(allocator, &fixture.project, .claude, null, "opus", null);
    try state_file.writeChoiceOf(allocator, &fixture.project, .claude, "claude-2", "a-gateway-model", "high");
    {
        var usual = state_file.readChoiceOf(allocator, &fixture.project, .claude, null);
        defer usual.deinit();
        try expectEqualStrings("opus", usual.model.?);
        var work = state_file.readChoiceOf(allocator, &fixture.project, .claude, "claude-2");
        defer work.deinit();
        try expectEqualStrings("a-gateway-model", work.model.?);
        try expectEqualStrings("high", work.effort.?);
    }
    // A door without the editor's session goes by the account the project is on.
    try fixture.project.writeFile(state_file.state_file,
        \\{"session_id":null,"provider":"claude","account":"claude-2"}
    );
    try state_file.writeChoice(allocator, &fixture.project, .claude, "another-model", null);
    {
        var active = state_file.readChoice(allocator, &fixture.project, .claude);
        defer active.deinit();
        try expectEqualStrings("another-model", active.model.?);
    }
    // Nothing of the account's is in the file an older zigame reads.
    const text = try fixture.project.readFile(allocator, state_file.state_file, 4096);
    defer allocator.free(text);
    try expect(std.mem.indexOf(u8, text, "another-model") == null);
    const usual_text = try fixture.project.readFile(allocator, ".zigame/agent-claude.json", 4096);
    defer allocator.free(usual_text);
    try expect(std.mem.indexOf(u8, usual_text, "another-model") == null);
}

test "an account's name in a project's file is never a path" {
    var buffer: [state_file.path_len]u8 = undefined;
    try expectEqualStrings(".zigame/agent-claude-2.json", state_file.statePath(&buffer, .claude, "claude-2"));
    try expectEqualStrings(".zigame/agent-claude.json", state_file.statePath(&buffer, .claude, null));
    try expectEqualStrings(".zigame/agent-claude.json", state_file.statePath(&buffer, .claude, "../../../etc/passwd"));
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try fixture.project.writeFile(state_file.state_file,
        \\{"provider":"claude","account":"../../elsewhere"}
    );
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    try expect(state_file.activeAccount(arena_state.allocator(), &fixture.project, .claude) == null);
}
