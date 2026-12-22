//! **The chat's input as a person meets it**, in the whole window (title bar,
//! chat column, preview) at 1280x720 at 1.0 and at 1.75: empty, with text,
//! with files, while a turn runs, with every prompt skipped, with "Plan
//! first" on, and with the agent picker open. No CLI is started and no turn
//! is spent: the agent is a session whose state the test sets.
//!
//! `ZIGAME_COMPOSER_SHOTS=<folder>` writes each state as a PNG.
const std = @import("std");
const dvui = @import("dvui");
const ds = @import("dvui_ds");
const agent_mod = @import("../agent/agent.zig");
const session_mod = @import("agent_session.zig");
const ops = @import("../ops/ops.zig");
const chat_pane = @import("chat_pane.zig");
const picker = @import("chat_model_picker.zig");
const chat_composer = @import("chat_composer.zig");
const contrast_audit = @import("contrast_audit.zig");
const title_bar = @import("title_bar.zig");
const layout = @import("layout.zig");
const Shell = @import("shell.zig").Shell;
const permissions = @import("../project/permissions.zig");
const harness_mod = @import("pane_test_harness.zig");
const ui_dump = @import("ui_dump.zig");
const headless = @import("../gpu/headless.zig");

const AgentSession = session_mod.AgentSession;
const ChatPane = chat_pane.ChatPane;
const Harness = harness_mod.Harness;
const allocator = std.testing.allocator;
const io = std.testing.io;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;
const expectApproxEqAbs = std.testing.expectApproxEqAbs;

const scales = [_]f32{ 1, 1.75 };

/// The window with a live chat: the title bar over the two panes, laid out as
/// `Shell.draw` does.
const Window = struct {
    tmp: std.testing.TmpDir,
    store_file: []u8,
    session: *ops.Session,
    agent: *AgentSession,
    scene: ui_dump.Scene,
    ratio: f32 = ui_dump.Scene.split_ratio,

    fn create(harness: *Harness) !*Window {
        const self = try allocator.create(Window);
        errdefer allocator.destroy(self);
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var path: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(io, &path);
        const root = try std.fs.path.join(allocator, &.{ path[0..length], "game" });
        defer allocator.free(root);
        const store_file = try std.fs.path.join(allocator, &.{ path[0..length], "config", "permissions.json" });
        errdefer allocator.free(store_file);
        var project = try ops.Project.createWithOptions(allocator, root, "sandbox3d", "Sandbox", .{ .git = true });
        project.deinit();
        const session = try ops.Session.open(allocator, io, root);
        errdefer session.deinit();
        session.permissions_file = store_file;
        try session.loadDefaultScene();
        const agent = try AgentSession.createWith(allocator, &session.project, .{ .provider = .claude }, .{
            .provider = .claude,
            .executable = try allocator.dupe(u8, "C:/fake/zigame-composer-test.exe"),
            .version = null,
            .install_hint = agent_mod.discover.installHint(.claude),
        });
        errdefer agent.destroy();
        try agent.setPermissionsFile(store_file);
        try agent.setMcpUrl("http://127.0.0.1:1/mcp");
        agent.status = .ready;
        self.* = .{ .tmp = tmp, .store_file = store_file, .session = session, .agent = agent, .scene = try .init(allocator, harness, session) };
        self.scene.chat.deinit();
        self.scene.chat = ChatPane.initLive(allocator, session, agent);
        // What the CLI's own `init` reports: the slug it runs.
        agent.model = try allocator.dupe(u8, "claude-opus-5-6");
        self.chat().model = try self.chat().convo.own("claude-opus-5-6");
        self.chat().mcp_connected = true;
        return self;
    }

    fn destroy(self: *Window) void {
        self.scene.deinit();
        self.agent.destroy();
        self.session.deinit();
        allocator.free(self.store_file);
        self.tmp.cleanup();
        allocator.destroy(self);
    }

    fn chat(self: *Window) *ChatPane {
        return &self.scene.chat;
    }

    fn write(self: *Window, text: []const u8) void {
        @memset(&self.chat().composer_buffer, 0);
        @memcpy(self.chat().composer_buffer[0..text.len], text);
    }

    pub fn draw(self: *Window) void {
        var root = title_bar.windowRoot(@src(), true, .square);
        defer root.deinit();
        var shell: Shell = undefined;
        shell.agent = self.agent;
        var caption: [160]u8 = undefined;
        var clicked = false;
        title_bar.draw(&self.scene.ctx, "Sandbox", &.{
            .{ .text = "MCP :7777", .mono = true },
            .{ .text = shell.agentCaption(&caption), .icon = ds.Source.namedIcon("bot", ds.icons.bot), .tag = picker.caption_tag, .clicked = &clicked },
        });
        const total = root.data().contentRect().w;
        self.ratio = layout.snapSplitRatio(Shell.clampRatio(ui_dump.Scene.split_ratio, total), total, Shell.handle_size, dvui.windowNaturalScale());
        var panes = dvui.paned(@src(), .{ .direction = .horizontal, .collapsed_size = 0, .split_ratio = &self.ratio, .handle_size = Shell.handle_size }, .{ .expand = .both, .background = false });
        defer panes.deinit();
        if (panes.showFirst()) self.chat().draw(&self.scene.ctx);
        if (panes.showSecond()) self.scene.preview.draw(&self.scene.ctx);
        if (clicked) self.chat().toggleAgentPicker(title_bar.pressable_caption);
    }

    /// Settle the window, and write it when pictures were asked for.
    fn shot(self: *Window, harness: *Harness, name: []const u8) !void {
        try harness.settle(self, 24);
        const folder = std.c.getenv("ZIGAME_COMPOSER_SHOTS") orelse return;
        const pixels = try headless.readback(allocator, harness.device.instance, harness.device.device, harness.device.queue, &harness.target);
        defer allocator.free(pixels);
        var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const path = try std.fmt.bufPrint(&path_buffer, "{s}/{s}@{d:.2}.png", .{ std.mem.span(folder), name, harness.scale });
        try ui_dump.writeShot(allocator, .{ .pixels = pixels, .width = harness.width, .height = harness.height }, path);
    }
};

/// What the pill and the title bar say.
fn expectNames(window: *Window, pill: []const u8, caption: []const u8) !void {
    var pill_buffer: [chat_composer.pill_max_len]u8 = undefined;
    try expectEqualStrings(pill, window.chat().modelPillLabel(&pill_buffer) orelse return error.NoPill);
    var shell: Shell = undefined;
    shell.agent = window.agent;
    var caption_buffer: [160]u8 = undefined;
    try expectEqualStrings(caption, shell.agentCaption(&caption_buffer));
}

/// The input and the picker, measured: every text on the pill's tint and in
/// the picker reads at 4.5:1 on a highlighted fill, no lint finding is theirs,
/// and the pill and Send are whole and inside the chat column.
fn expectSound(window: *Window, harness: *Harness, state: []const u8) !void {
    var lint = try harness.lintUi(window, allocator);
    defer lint.findings.deinit();
    defer lint.dump.deinit();
    var ours: usize = 0;
    for (lint.findings.items) |finding| {
        const mine = for (own_files) |name| {
            if (std.mem.endsWith(u8, finding.src_file, name)) break true;
        } else false;
        if (!mine) continue;
        // The picker hangs over the window, not in the chat column its widget
        // tree puts it in: where it lies is measured below.
        if ((finding.rule == .contained or finding.rule == .row_centre or finding.rule == .overlap) and std.mem.endsWith(u8, finding.src_file, "chat_model_picker.zig")) continue;
        std.debug.print("{s} @{d}: {s}:{d} {s}: {s}\n", .{ state, harness.scale, finding.src_file, finding.src_line, @tagName(finding.rule), finding.message });
        ours += 1;
    }
    try expectEqual(@as(usize, 0), ours);

    const theme = ds.tokens.current;
    const surfaces = contrast_audit.highlightSurfaces(theme) ++ [_]dvui.Color{ theme.dangerSoft(), theme.dangerSoftHover() };
    const pairs = try contrast_audit.measure(allocator, lint.dump.frame, .{ .page = theme.surface_0, .only_on = &surfaces });
    defer allocator.free(pairs);
    for (pairs) |pair| {
        const widget = lint.dump.frame.widgets[pair.widget];
        const mine = for (own_files) |name| {
            if (std.mem.endsWith(u8, widget.src_file, name)) break true;
        } else false;
        if (!mine or pair.passes()) continue;
        std.debug.print("{s} @{d}: \"{s}\" reads at {d:.2}:1\n", .{ state, harness.scale, widget.text, pair.ratio });
        return error.LowContrast;
    }

    const win = harness.window();
    const pill = win.tags.get(chat_pane.model_pill_tag) orelse return error.NoPill;
    const send = win.tags.get(chat_pane.send_tag) orelse return error.NoSend;
    if (win.tags.get(picker.tag)) |card| {
        try expect(card.rect.x >= 0 and card.rect.y >= 0);
        try expect(card.rect.x + card.rect.w <= @as(f32, @floatFromInt(harness.width)) and card.rect.y + card.rect.h <= @as(f32, @floatFromInt(harness.height)));
    }
    try expect(pill.visible and send.visible);
    try expect(pill.rect.x + pill.rect.w <= send.rect.x + 0.5);
    try expectApproxEqAbs(send.rect.h, send.rect.w, 1);
}

/// What the pill's tooltip ends with, whatever is on.
const pill_tooltip_words = "Agent, model, reasoning and permissions";

/// Whether any widget of the frame holds `words`.
fn shows(window: *Window, harness: *Harness, words: []const u8) !bool {
    var lint = try harness.lintUi(window, allocator);
    defer lint.findings.deinit();
    defer lint.dump.deinit();
    for (lint.dump.frame.widgets) |widget| if (std.mem.indexOf(u8, widget.text, words) != null) return true;
    return false;
}

const own_files = [_][]const u8{ "chat_composer.zig", "chat_model_picker.zig", "composer.zig", "agent_picker.zig" };

test "the composer in every state a person meets, in the whole window at 1.0 and 1.75: models by name, sound layout, the state said in words" {
    for (scales) |scale| {
        var harness = try harness_mod.openShared(allocator, 1280, 720);
        defer harness.deinit();
        harness.scale = scale;
        harness.fixed_clock = true;
        const window = try Window.create(&harness);
        defer window.destroy();
        var tooltip_buffer: [512]u8 = undefined;

        try window.shot(&harness, "empty");
        try expectNames(window, "Opus 5.6", "Agent: Claude Code · Opus 5.6");
        // The slug is one hover away, for a command line or a file.
        try expect(std.mem.indexOf(u8, window.chat().modelPillTooltip(&tooltip_buffer), "claude-opus-5-6") != null);
        try expectSound(window, &harness, "empty");
        window.write("make the ball bounce higher and give it a soft red glow");
        try window.shot(&harness, "text");
        try expectSound(window, &harness, "text");
        window.write("use @assets/textures/brick.png on the wall and match @notes/level-one.md");
        try window.shot(&harness, "files");
        window.write("");
        window.chat().busy = true;
        try window.shot(&harness, "busy");
        try expectSound(window, &harness, "busy");
        window.chat().busy = false;

        window.chat().plan_first = true;
        try window.shot(&harness, "plan");
        try expectNames(window, "Plan first · Opus 5.6", "Agent: Claude Code · Opus 5.6");
        try expectSound(window, &harness, "plan");
        window.chat().plan_first = false;

        window.chat().toggleAgentPicker(null);
        try window.shot(&harness, "picker");
        try expectSound(window, &harness, "picker");
        try expect(harness.window().tags.get(picker.plan_first_tag) != null);
        try expect(harness.window().tags.get(picker.skipped_tag) == null);
        window.chat().toggleAgentPicker(null);

        try permissions.setBypassIn(allocator, io, window.store_file, window.session.project.root, true);
        window.agent.followPermissions(false);
        try expect(window.agent.bypassOn());
        try window.shot(&harness, "skip");
        try expectSound(window, &harness, "skip");
        // The longest it gets: both states on, and an effort.
        window.chat().plan_first = true;
        window.agent.effort_choice = try allocator.dupe(u8, "xhigh");
        try window.shot(&harness, "skip_plan");
        try expectNames(window, "Plan first · Opus 5.6 · Extra high", "Agent: Claude Code · Opus 5.6");
        try expect(std.mem.indexOf(u8, window.chat().modelPillTooltip(&tooltip_buffer), "Every permission prompt is skipped") != null);
        try expectSound(window, &harness, "skip_plan");
        // From the pill, as a person opens it: over it, inside the window.
        const pill = harness.window().tags.get(chat_pane.model_pill_tag) orelse return error.NoPill;
        try harness.open();
        try harness.moveTo(pill.rect.x + pill.rect.w / 2, pill.rect.y + pill.rect.h / 2);
        window.draw();
        try harness.close();
        try window.shot(&harness, "skip_hover");
        try expect(try shows(window, &harness, pill_tooltip_words));
        try harness.clickAt(window, pill.rect.x + pill.rect.w / 2, pill.rect.y + pill.rect.h / 2);
        try window.shot(&harness, "skip_picker");
        // The pill's tooltip does not stay under the picker it opened.
        try expect(!try shows(window, &harness, pill_tooltip_words));
        try expectSound(window, &harness, "skip_picker");
        // The last reasoning level is whole above the footer, at 1.75 too.
        const last_level = harness.window().tags.get(picker.effort_tags[5]) orelse return error.NoLevel;
        const modes = harness.window().tags.get(picker.mode_tags[0]) orelse return error.NoModes;
        try expect(last_level.visible and last_level.rect.y + last_level.rect.h <= modes.rect.y);
        try expect(harness.window().tags.get(picker.skipped_tag) != null);
    }
}
