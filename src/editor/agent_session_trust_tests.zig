//! **The trust card at the session** (docs/PRIVACY.md → "Trusting a
//! project"): while the person has not answered it, no CLI starts at all; a
//! folder opened without trusting starts the CLI with the project's own
//! settings off; a trusted one exactly as before. Every CLI here is a
//! stand-in script that prints the argv it was started with — no paid turn.
const std = @import("std");
const builtin = @import("builtin");
const agent_session = @import("agent_session.zig");
const agent = @import("../agent/agent.zig");
const stream = agent.stream;
const Project = @import("../project/project.zig").Project;
const Patience = @import("../harness/patience.zig").Patience;

const AgentSession = agent_session.AgentSession;
const api = agent.api;
const testing = std.testing;
const allocator = testing.allocator;
const expect = testing.expect;
const is_windows = builtin.os.tag == .windows;

const Fixture = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    project: Project,

    fn init() !Fixture {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(std.testing.io, &buffer);
        const root = try std.fs.path.join(allocator, &.{ buffer[0..length], "cloned" });
        errdefer allocator.free(root);
        const project = try Project.createWithOptions(allocator, root, "empty", "Cloned", .{ .git = false });
        return .{ .tmp = tmp, .root = root, .project = project };
    }

    fn deinit(self: *Fixture) void {
        self.project.deinit();
        allocator.free(self.root);
        self.tmp.cleanup();
    }

    /// A stand-in CLI that prints `ARGS <argv>` on stderr and `stdout_line`
    /// on stdout, then exits — after reading its stdin with `reads_prompt`, as
    /// Codex does with the prompt each turn hands it (exiting first makes that
    /// write a broken pipe on a busy machine). Returns its absolute path
    /// (caller frees).
    fn writeCli(self: *Fixture, name: []const u8, stdout_line: []const u8, reads_prompt: bool) ![]u8 {
        var text: std.Io.Writer.Allocating = .init(allocator);
        defer text.deinit();
        const file_name = try std.fmt.allocPrint(allocator, "{s}{s}", .{ name, if (is_windows) ".cmd" else "" });
        defer allocator.free(file_name);
        if (is_windows) {
            try text.writer.print("@echo off\r\necho ARGS %* 1>&2\r\necho {s}\r\n", .{stdout_line});
            if (reads_prompt) try text.writer.writeAll(stream.fake_cli_wait_cmd);
        } else {
            try text.writer.print("#!/bin/sh\necho ARGS \"$@\" >&2\necho '{s}'\n", .{stdout_line});
            if (reads_prompt) try text.writer.writeAll(stream.fake_cli_wait_sh);
        }
        try self.tmp.dir.writeFile(std.testing.io, .{ .sub_path = file_name, .data = text.written() });
        if (!is_windows) try self.tmp.dir.setFilePermissions(std.testing.io, file_name, @fromBackingInt(@intCast(0o755)), .{});
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try self.tmp.dir.realPathFile(std.testing.io, file_name, &buffer);
        return allocator.dupe(u8, buffer[0..length]);
    }

    fn session(self: *Fixture, provider: api.Provider, executable: []const u8) !*AgentSession {
        const live = try AgentSession.createWith(allocator, &self.project, .{}, .{
            .provider = provider,
            .executable = try allocator.dupe(u8, executable),
            .version = null,
            .install_hint = agent.discover.installHint(provider),
        });
        errdefer live.destroy();
        try live.setMcpUrl("http://127.0.0.1:1/mcp");
        return live;
    }
};

const init_line =
    \\{"type":"system","subtype":"init","session_id":"trust-session-1","model":"fake-model","mcp_servers":[{"name":"zigame","status":"connected"}],"tools":["Read"]}
;

/// The first `ARGS …` stderr line of a run, polled with no deadline until the
/// stand-in exits (Codex: until the line). Caller frees.
fn argsOf(live: *AgentSession) ![]u8 {
    var found: ?[]u8 = null;
    errdefer if (found) |text| allocator.free(text);
    var patience: Patience = .start(std.testing.io, "the stand-in's ARGS line");
    while (true) {
        const events = try live.poll(allocator);
        defer live.freeEvents(allocator, events);
        var exited = false;
        for (events) |event| switch (event) {
            .stderr_line => |line| if (found == null and std.mem.startsWith(u8, std.mem.trim(u8, line, " "), "ARGS")) {
                found = try allocator.dupe(u8, line);
            },
            .exited => exited = true,
            .result => exited = true,
            else => {},
        };
        if (found != null and (exited or live.provider == .codex)) return found.?;
        if (exited) return error.NoArgv;
        _ = patience.due();
        try std.Io.sleep(std.testing.io, .fromMilliseconds(10), .awake);
    }
}

test "while the trust card waits for the person, no agent CLI starts at all" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const cli = try fixture.writeCli("pending-claude", init_line, false);
    defer allocator.free(cli);
    const live = try fixture.session(.claude, cli);
    defer live.destroy();
    live.trust = .pending;
    try testing.expectError(error.TrustPending, live.spawn());
    try expect(!live.isRunning());
    try testing.expectEqual(agent_session.Status.stopped, live.status);
    // A restart (a model pick, "Restart agent") is held back the same way.
    try testing.expectError(error.TrustPending, live.restart());
    try expect(!live.isRunning());
}

test "a folder opened without trusting starts Claude Code with the person's settings only; a trusted one as before" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const cli = try fixture.writeCli("args-claude", init_line, false);
    defer allocator.free(cli);
    const live = try fixture.session(.claude, cli);
    defer live.destroy();

    live.trust = .untrusted;
    try live.spawn();
    const untrusted = try argsOf(live);
    defer allocator.free(untrusted);
    try expect(std.mem.indexOf(u8, untrusted, "--setting-sources user") != null);
    try expect(std.mem.indexOf(u8, untrusted, "--strict-mcp-config") != null);

    live.trust = .trusted;
    try live.spawn();
    const trusted = try argsOf(live);
    defer allocator.free(trusted);
    try expect(std.mem.indexOf(u8, trusted, "--setting-sources") == null);
    try expect(std.mem.indexOf(u8, trusted, "--strict-mcp-config") != null);
}

test "a folder opened without trusting runs each Codex turn with no user config and no rules" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const cli = try fixture.writeCli("args-codex", "{\"type\":\"turn.completed\"}", true);
    defer allocator.free(cli);
    const live = try fixture.session(.codex, cli);
    defer live.destroy();
    live.trust = .untrusted;
    try live.spawn();
    try live.send(.{ .text = "hello" });
    const args = try argsOf(live);
    defer allocator.free(args);
    try expect(std.mem.indexOf(u8, args, "exec") != null);
    try expect(std.mem.indexOf(u8, args, "--ignore-user-config") != null);
    try expect(std.mem.indexOf(u8, args, "--ignore-rules") != null);
}
