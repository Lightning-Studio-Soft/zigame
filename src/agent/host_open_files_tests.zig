//! **A chat that is over leaves nothing open**, whichever CLI it was with and
//! however that went: one that is not installed, one that ends at once.
const std = @import("std");
const builtin = @import("builtin");
const agent = @import("agent.zig");
const open_files = @import("../harness/open_files.zig");
const Patience = @import("../harness/patience.zig").Patience;
const stand_in = @import("../util/stand_in_testing.zig");

const testing = std.testing;
const io = testing.io;

const Chat = struct {
    provider: agent.Provider,
    executable: []const u8,
    folder: []const u8,
    installed: bool,

    /// Opens the chat, says something, waits until the CLI is gone, closes it.
    fn openAndClose(self: *const Chat) !void {
        const host: agent.Host = switch (self.provider) {
            // This computer's own policies are none of the test's.
            .gemini => .{ .gemini = try agent.GeminiHost.create(testing.allocator, .{ .system_policies = "no-such-folder" }) },
            .claude, .codex, .antigravity => try .create(testing.allocator, self.provider),
        };
        defer host.destroy();
        const chat = host.interface();
        const opened = chat.spawn(.{
            .provider = self.provider,
            .executable = self.executable,
            .cwd = self.folder,
            .mcp_url = "http://127.0.0.1:1/mcp",
            .approvals_via_mcp = true,
        });
        // Codex starts its program with the first words said to it.
        const started = if (self.provider == .codex) chat.send(.{ .text = "hi" }) else opened;
        if (!self.installed) return testing.expectError(error.NotInstalled, started);
        try started;
        var patience: Patience = .start(io, "the agent's program to end");
        while (host.hasChild()) {
            chat.freeEvents(testing.allocator, try chat.poll(testing.allocator));
            _ = patience.due();
            try io.sleep(.fromMilliseconds(2), .awake);
        }
    }
};

test "a chat leaves nothing open, whether its agent is not installed or ends at once" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const folder = try tmp.dir.realPathFileAlloc(io, ".", arena_state.allocator());
    const missing = if (builtin.os.tag == .windows) "C:/no/such/agent.exe" else "/no/such/agent";
    const ends_at_once = try stand_in.path(arena_state.allocator(), io);
    for (std.enums.values(agent.Provider)) |provider| {
        errdefer std.debug.print("a chat with {t}\n", .{provider});
        try open_files.expectNoneKept(8, &Chat{ .provider = provider, .executable = missing, .folder = folder, .installed = false }, Chat.openAndClose);
        try open_files.expectNoneKept(8, &Chat{ .provider = provider, .executable = ends_at_once, .folder = folder, .installed = true }, Chat.openAndClose);
    }
}
