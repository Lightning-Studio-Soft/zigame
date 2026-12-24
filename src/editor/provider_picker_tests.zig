//! Provider choices must be reachable by a real pointer in the normal editor:
//! the agent picker's rail (`chat_model_picker.zig`), opened as the title
//! bar's caption, the composer's model pill and Ctrl+Shift+M open it.
const std = @import("std");
const agent_mod = @import("../agent/agent.zig");
const session_mod = @import("agent_session.zig");
const ops = @import("../ops/ops.zig");
const ChatPane = @import("chat_pane.zig").ChatPane;
const picker = @import("chat_model_picker.zig");
const Context = @import("context.zig").Context;
const harness_mod = @import("pane_test_harness.zig");
const allocator = std.testing.allocator;

const Fixture = struct {
    tmp: std.testing.TmpDir,
    session: *ops.Session,
    agent: *session_mod.AgentSession,
    pane: ChatPane,
    ctx: Context = .{ .window = undefined, .now = 1, .dt = 0.016, .settle_pass = true, .text_input_active = false, .fps = 60, .frame_ms = 16 },

    fn init() !Fixture {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var path: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(std.testing.io, &path);
        var project = try ops.Project.createWithOptions(allocator, path[0..length], "empty", "Provider choice", .{ .git = true });
        project.deinit();
        const session = try ops.Session.open(allocator, std.testing.io, path[0..length]);
        errdefer session.deinit();
        try session.loadDefaultScene();
        var discoveries: [session_mod.provider_count]agent_mod.Discovery = undefined;
        inline for (comptime std.enums.values(agent_mod.Provider), 0..) |provider, index| discoveries[index] = .{
            .provider = provider,
            .executable = try allocator.dupe(u8, "C:/fake/zigame-provider-test.exe"),
            .version = null,
            .install_hint = agent_mod.discover.installHint(provider),
        };
        const agent = try session_mod.AgentSession.createWithAll(allocator, &session.project, .{ .provider = .claude }, discoveries);
        errdefer agent.destroy();
        try agent.setMcpUrl("http://127.0.0.1:1/mcp");
        agent.status = .ready;
        return .{ .tmp = tmp, .session = session, .agent = agent, .pane = ChatPane.initLive(allocator, session, agent) };
    }

    fn deinit(self: *Fixture) void {
        self.pane.deinit();
        self.agent.destroy();
        self.session.deinit();
        self.tmp.cleanup();
    }

    pub fn draw(self: *Fixture) void {
        self.pane.draw(&self.ctx);
    }
};

fn click(harness: *harness_mod.Harness, fixture: *Fixture, tag: []const u8) !void {
    if (!fixture.pane.picker.open) fixture.pane.toggleAgentPicker(null);
    try harness.settle(fixture, 5);
    try harness.open();
    errdefer harness.close() catch unreachable;
    try harness.moveToTag(tag);
    try harness.press();
    try harness.release();
    fixture.draw();
    try harness.close();
}

test "Codex can be selected in the agent picker at desktop and compact 175 percent widths" {
    for ([_]f32{ 1, 1.75 }) |scale| {
        // The editor's smallest window (`Shell.min_window_width`, 646 logical
        // px) at 1.75: the picker hangs over the whole window.
        var harness = try harness_mod.openShared(allocator, 1140, 800);
        defer harness.deinit();
        harness.scale = scale;
        var fixture = try Fixture.init();
        defer fixture.deinit();
        try fixture.pane.convo.appendSystem("An existing conversation stays visible while changing agents.");
        const messages = fixture.pane.convo.entries.items.len;
        try click(&harness, &fixture, picker.provider_tags[1]);
        try std.testing.expectEqual(agent_mod.Provider.codex, fixture.agent.provider);
        try std.testing.expect(fixture.pane.convo.entries.items.len > messages);
        // Starting Codex only configures its host; no paid turn or child is started.
        try std.testing.expect(fixture.agent.host.codex.child == null);
        try std.testing.expect(fixture.session.project.exists(session_mod.state_file));
        var lint = try harness.lintUi(&fixture, allocator);
        defer lint.findings.deinit();
        defer lint.dump.deinit();
        for (lint.findings.items) |finding| {
            std.debug.print("provider picker @{d}: {s}:{d} {s}: {s}\n", .{ scale, finding.src_file, finding.src_line, @tagName(finding.rule), finding.message });
            for (lint.dump.frame.widgets) |widget| {
                if (widget.src_line != finding.src_line or !std.mem.eql(u8, widget.src_file, finding.src_file)) continue;
                if (widget.parent) |parent| {
                    const owner = lint.dump.frame.widgets[parent];
                    std.debug.print("  owner {s}:{d} {s}, rect {any}, min {any}\n", .{ owner.src_file, owner.src_line, owner.label(), widget.border, widget.min_size });
                }
            }
        }
        try std.testing.expectEqual(@as(usize, 0), lint.findings.items.len);
    }
}

test "Gemini and Antigravity can be selected at every scale, and nothing calls them untested" {
    const Case = struct { scale: f32, provider: agent_mod.Provider, name: []const u8 };
    var cases: [8]Case = undefined;
    for ([_]f32{ 1, 1.25, 1.5, 1.75 }, 0..) |scale, index| {
        cases[index * 2] = .{ .scale = scale, .provider = .gemini, .name = "\"Gemini CLI\"" };
        cases[index * 2 + 1] = .{ .scale = scale, .provider = .antigravity, .name = "\"Antigravity CLI\"" };
    }
    for (cases) |case| {
        const scale = case.scale;
        var harness = try harness_mod.openShared(allocator, 1140, 800);
        defer harness.deinit();
        harness.scale = scale;
        var fixture = try Fixture.init();
        defer fixture.deinit();
        fixture.pane.toggleAgentPicker(null);
        try harness.settle(&fixture, 5);
        var lint = try harness.lintUi(&fixture, allocator);
        defer lint.findings.deinit();
        defer lint.dump.deinit();
        for (lint.findings.items) |finding| {
            std.debug.print("every provider @{d}: {s}:{d} {s}: {s}\n", .{ scale, finding.src_file, finding.src_line, @tagName(finding.rule), finding.message });
        }
        try std.testing.expectEqual(@as(usize, 0), lint.findings.items.len);
        // The fixture's program does not exist, so the choice starts nothing.
        const place = std.mem.indexOfScalar(agent_mod.Provider, &agent_mod.api.offered_providers, case.provider).?;
        try click(&harness, &fixture, picker.provider_tags[place]);
        try std.testing.expectEqual(case.provider, fixture.agent.provider);
        // The picker now heads its list with its name, and calls it nothing else.
        try harness.settle(&fixture, 5);
        var tree: std.Io.Writer.Allocating = .init(allocator);
        defer tree.deinit();
        try harness.dumpUi(&fixture, &tree.writer, .tree);
        try std.testing.expect(std.mem.indexOf(u8, tree.written(), case.name) != null);
        try std.testing.expect(std.mem.indexOf(u8, tree.written(), "ntested") == null);
    }
}

test "the picker cannot switch the agent during a running turn" {
    var harness = try harness_mod.openShared(allocator, 520, 720);
    defer harness.deinit();
    var fixture = try Fixture.init();
    defer fixture.deinit();
    fixture.pane.busy = true;
    try click(&harness, &fixture, picker.provider_tags[1]);
    try std.testing.expectEqual(agent_mod.Provider.claude, fixture.agent.provider);
}

test "the title bar identifies Codex instead of calling every provider Claude Code" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try fixture.agent.switchProvider(.codex);
    fixture.agent.status = .ready;
    var shell: @import("shell.zig").Shell = undefined;
    shell.agent = fixture.agent;
    var caption: [160]u8 = undefined;
    try std.testing.expectEqualStrings("Agent: Codex CLI", shell.agentCaption(&caption));
}
