//! **Two editors on one project, each with its own Claude Code**: the lanes' hooks post to the
//! editor that started the agent, whichever of them started last. Every CLI here is a stand-in
//! that waits for its input to end — no paid turn.
const std = @import("std");
const builtin = @import("builtin");
const agent = @import("../agent/agent.zig");
const agent_session = @import("agent_session.zig");
const hooks_mod = @import("../lanes/hooks.zig");
const ops_mod = @import("../ops/ops.zig");

const AgentSession = agent_session.AgentSession;
const testing = std.testing;
const allocator = testing.allocator;
const io = testing.io;
const expect = testing.expect;
const is_windows = builtin.os.tag == .windows;

const Fixture = struct {
    tmp: testing.TmpDir,
    arena_state: std.heap.ArenaAllocator,
    base: []const u8,
    cli: []const u8,
    session: *ops_mod.Session,
    hooks: *hooks_mod.Hooks,

    fn init() !Fixture {
        var tmp = testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var arena_state = std.heap.ArenaAllocator.init(allocator);
        errdefer arena_state.deinit();
        const arena = arena_state.allocator();
        const base = try tmp.dir.realPathFileAlloc(io, ".", arena);
        const root = try std.fs.path.join(arena, &.{ base, "game" });
        var project = try ops_mod.Project.createWithOptions(allocator, root, "empty", "Game", .{ .git = false });
        project.deinit();
        const name = if (is_windows) "waiting-claude.cmd" else "waiting-claude";
        try tmp.dir.writeFile(io, .{ .sub_path = name, .data = if (is_windows) "@echo off\r\nset /p line=\r\nfindstr x >nul\r\n" else "#!/bin/sh\ncat >/dev/null\n" });
        if (!is_windows) try tmp.dir.setFilePermissions(io, name, @fromBackingInt(@intCast(0o755)), .{});
        const session = try ops_mod.Session.open(allocator, io, root);
        errdefer session.deinit();
        const cli = try std.fs.path.join(arena, &.{ base, name });
        const hooks = try hooks_mod.Hooks.create(allocator, io, .{ .project_root = root, .ops = session.ops(), .router = null });
        return .{ .tmp = tmp, .arena_state = arena_state, .base = base, .cli = cli, .session = session, .hooks = hooks };
    }

    fn deinit(self: *Fixture) void {
        self.hooks.destroy();
        self.session.deinit();
        self.arena_state.deinit();
        self.tmp.cleanup();
    }

    /// The agent of an editor whose engine listens on `port`, started.
    fn editorOn(self: *Fixture, port: u16) !*AgentSession {
        const live = try AgentSession.createWith(allocator, &self.session.project, .{}, .{
            .provider = .claude,
            .executable = try allocator.dupe(u8, self.cli),
            .version = null,
            .install_hint = agent.discover.installHint(.claude),
        });
        errdefer live.destroy();
        const arena = self.arena_state.allocator();
        try live.setPermissionsFile(try std.fs.path.join(arena, &.{ self.base, "config", "permissions.json" }));
        try live.setClaudeSettingsFolder(try std.fs.path.join(arena, &.{ self.base, "state" }));
        try live.setMcpUrl(try std.fmt.allocPrint(arena, "http://127.0.0.1:{d}/mcp", .{port}));
        live.useLaneHooks(self.hooks);
        try live.spawn();
        return live;
    }

    /// Whether the file for `port` has the approved tools and the hooks of that port only.
    fn expectOwn(self: *Fixture, port: u16) !void {
        const arena = self.arena_state.allocator();
        const text = try self.tmp.dir.readFileAlloc(io, try std.fmt.allocPrint(arena, "state/settings-{d}.json", .{port}), arena, .limited(1 << 20));
        const wanted = try agent.ClaudeHost.settingsJson(arena, &agent.api.default_allowed_tools, try std.fmt.allocPrint(arena, "http://127.0.0.1:{d}/hooks/", .{port}));
        try testing.expectEqualStrings(wanted, text);
    }

    fn isThere(self: *Fixture, path: []const u8) bool {
        self.tmp.dir.access(io, path, .{}) catch return false;
        return true;
    }
};

test "two editors on one project: each Claude Code has the settings of the editor that started it, until that one closes" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    {
        const first = try fixture.editorOn(51801);
        defer first.destroy();
        {
            const second = try fixture.editorOn(51802);
            defer second.destroy();
            try fixture.expectOwn(51801);
            try fixture.expectOwn(51802);
            // Started again a moment later, as after a change of the model.
            try first.restart();
            try fixture.expectOwn(51801);
            try fixture.expectOwn(51802);
        }
        try expect(!fixture.isThere("state/settings-51802.json"));
        try fixture.expectOwn(51801);
    }
    try expect(!fixture.isThere("state/settings-51801.json"));
    // None of it was ever in the project.
    try expect(!fixture.isThere("game/.zigame/claude"));
}

test "what an editor that crashed left on a port is written anew, and gone when the next one closes" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try fixture.tmp.dir.createDirPath(io, "state");
    try fixture.tmp.dir.writeFile(io, .{ .sub_path = "state/settings-51801.json", .data = "{\"permissions\":{\"allow\":[\"Bash\"]}}" });
    const live = try fixture.editorOn(51801);
    fixture.expectOwn(51801) catch |err| {
        live.destroy();
        return err;
    };
    live.destroy();
    try expect(!fixture.isThere("state/settings-51801.json"));
}
