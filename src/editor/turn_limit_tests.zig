//! **A turn that ends on its step limit says so, and keeps what it built**.
//! The baseline run of
//! 2026-10-10 (docs/GAME_QUALITY.md, shortfall 7): both unattended turns hit
//! `zigame editor --say`'s 40-step cap mid-work, and the chat said only "turn
//! ended: Reached max turns (40)" — then offered "Fix the error", as if the
//! agent had failed. The cap is a budget, not an error: the chat says which
//! limit stopped it and how to raise it, the work is checkpointed like any
//! turn's, and the next step offered is to carry on.
const std = @import("std");
const agent_mod = @import("../agent/agent.zig");
const session_mod = @import("agent_session.zig");
const ops = @import("../ops/ops.zig");
const chat_pane = @import("chat_pane.zig");
const turn_summary = @import("turn_summary.zig");
const log_buffer = @import("../ops/log_buffer.zig");

const ChatPane = chat_pane.ChatPane;
const AgentSession = session_mod.AgentSession;
const allocator = std.testing.allocator;
const io = std.testing.io;
const expect = std.testing.expect;

/// A git project, an agent session capped at `max_turns` with no CLI behind
/// it, and the chat pane over both — events are folded in by hand.
const Fixture = struct {
    tmp: std.testing.TmpDir,
    session: *ops.Session,
    agent: *AgentSession,
    pane: ChatPane,

    fn create(max_turns: ?u32) !*Fixture {
        const self = try allocator.create(Fixture);
        errdefer allocator.destroy(self);
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(io, &buffer);
        const root = try std.fs.path.join(allocator, &.{ buffer[0..length], "game" });
        defer allocator.free(root);
        var project = try ops.Project.createWithOptions(allocator, root, "empty", "Capped", .{ .git = true });
        project.deinit();
        const session = try ops.Session.open(allocator, io, root);
        errdefer session.deinit();
        try session.loadDefaultScene();
        var discoveries: [session_mod.provider_count]agent_mod.Discovery = undefined;
        inline for (comptime std.enums.values(agent_mod.Provider), 0..) |provider, index| discoveries[index] = .{
            .provider = provider,
            .executable = null,
            .version = null,
            .install_hint = agent_mod.discover.installHint(provider),
        };
        const agent = try AgentSession.createWithAll(allocator, &session.project, .{ .provider = .claude, .max_turns = max_turns }, discoveries);
        errdefer agent.destroy();
        self.* = .{ .tmp = tmp, .session = session, .agent = agent, .pane = ChatPane.initLive(allocator, session, agent) };
        return self;
    }

    fn destroy(self: *Fixture) void {
        self.pane.deinit();
        self.agent.destroy();
        self.session.deinit();
        self.tmp.cleanup();
        allocator.destroy(self);
    }

    /// The index of the last system row holding `needle`, if any.
    fn noteIndex(self: *Fixture, needle: []const u8) ?usize {
        var found: ?usize = null;
        for (self.pane.convo.entries.items, 0..) |entry, index| switch (entry) {
            .system => |system| if (std.mem.indexOf(u8, system.text, needle) != null) {
                found = index;
            },
            else => {},
        };
        return found;
    }

    fn noteText(self: *Fixture, index: usize) []const u8 {
        return self.pane.convo.entries.items[index].system.text;
    }

    /// The index of the turn's checkpoint row and how many files it says changed.
    fn checkpoint(self: *Fixture) ?struct { index: usize, files: u32 } {
        for (self.pane.convo.entries.items, 0..) |entry, index| switch (entry) {
            .checkpoint => |row| return .{ .index = index, .files = row.files_changed },
            else => {},
        };
        return null;
    }

    fn hasChip(self: *Fixture, action: turn_summary.Action) bool {
        for (self.pane.suggestions.slice()) |offered| {
            if (offered == action) return true;
        }
        return false;
    }
};

/// What Claude Code reports when `--max-turns` ends a turn (docs/),
/// as the parser hands it over.
fn cappedResult(steps: u32) agent_mod.api.Event {
    return .{ .result = .{
        .ok = false,
        .text = "Reached max turns (40)",
        .num_turns = steps,
        .cost_usd = 0,
        .duration_ms = 1200,
        .session_id = "s",
        .turn_limit = true,
    } };
}

test "a turn cut off at its step limit says which limit and how to raise it, and its work is checkpointed" {
    const fixture = try Fixture.create(40);
    defer fixture.destroy();
    // The work the turn got done before the cap: an entity in the scene.
    _ = try fixture.session.ops().spawn(.{ .name = "Fox", .components_json = "{\"Transform\":{\"position\":[0,1,0]}}" });

    try fixture.pane.foldEventForTest(cappedResult(40));

    const note = fixture.noteIndex("40 steps") orelse {
        std.debug.print("no row says the turn stopped at its 40-step limit\n", .{});
        return error.NoTurnLimitNote;
    };
    const said = fixture.noteText(note);
    try expect(std.mem.indexOf(u8, said, "--max-turns") != null);
    // Not dressed up as a failure.
    try expect(std.mem.indexOf(u8, said, "turn ended:") == null);
    // What it built is the turn's checkpoint, right under the note.
    const row = fixture.checkpoint() orelse return error.NoCheckpoint;
    try expect(row.files >= 1);
    try expect(row.index > note);
    const scene = try fixture.session.project.readFile(allocator, fixture.session.project.defaultScenePath(), 1 << 20);
    defer allocator.free(scene);
    try expect(std.mem.indexOf(u8, scene, "\"Fox\"") != null);
    // The next step is to carry on, not to "fix" a budget.
    try expect(fixture.hasChip(.carry_on));
    try expect(!fixture.hasChip(.fix_error));
}

test "an error logged before the chat was there is not the turn's to fix" {
    log_buffer.push(.err, "turn limit test: something else broke earlier");
    defer log_buffer.clear();
    const fixture = try Fixture.create(40);
    defer fixture.destroy();
    try fixture.pane.foldEventForTest(cappedResult(40));
    try expect(fixture.hasChip(.carry_on));
    try expect(!fixture.hasChip(.fix_error));
}

test "a turn the CLI's own limit stopped, with no cap of the editor's, still says so" {
    const fixture = try Fixture.create(null);
    defer fixture.destroy();
    try fixture.pane.foldEventForTest(cappedResult(25));
    const note = fixture.noteIndex("step limit") orelse return error.NoTurnLimitNote;
    try expect(std.mem.indexOf(u8, fixture.noteText(note), "--max-turns") != null);
}
