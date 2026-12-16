//! **The chat's doors to what the person always allows**, typed in the
//! real chat pane with real keys and clicks: `/permissions` asks for the
//! Settings page, `/remove_permission` and `/reset_permissions` run the
//! person's ops, and Always allow on a `/` command's OWN confirmation card is
//! the same answer the agent's card writes — the next `/destroy` runs with no
//! card, and the agent's `destroy` would too. No turn is started; the store is
//! a file in the test's sandbox.
const std = @import("std");
const agent_mod = @import("../agent/agent.zig");
const session_mod = @import("agent_session.zig");
const ops_mod = @import("../ops/ops.zig");
const chat_pane = @import("chat_pane.zig");
const conversation = @import("conversation.zig");
const context_mod = @import("context.zig");
const harness_mod = @import("pane_test_harness.zig");
const ui_dump = @import("ui_dump.zig");
const permissions = @import("../project/permissions.zig");
const slash_commands = @import("slash_commands.zig");
const danger_line = @import("permissions_danger_line.zig");
const driver_chat = @import("driver_chat.zig");
const fixtures = @import("input_sheet_tests.zig");

const ChatPane = chat_pane.ChatPane;
const Session = ops_mod.Session;
const allocator = std.testing.allocator;
const io = std.testing.io;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

const Fixture = struct {
    tmp: std.testing.TmpDir,
    store_file: []u8,
    session: *Session,
    agent: *session_mod.AgentSession,
    pane: ChatPane,
    ctx: context_mod.Context = .{ .window = undefined, .now = 1, .dt = 0.016, .settle_pass = true, .text_input_active = false, .fps = 60, .frame_ms = 16 },

    fn init() !Fixture {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var path: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(io, &path);
        const root = try std.fs.path.join(allocator, &.{ path[0..length], "game" });
        defer allocator.free(root);
        const store_file = try std.fs.path.join(allocator, &.{ path[0..length], "config", "permissions.json" });
        errdefer allocator.free(store_file);
        var project = try ops_mod.Project.createWithOptions(allocator, root, "empty", "Slash", .{ .git = true });
        project.deinit();
        const session = try Session.open(allocator, io, root);
        errdefer session.deinit();
        session.permissions_file = store_file;
        try session.loadDefaultScene();
        const agent = try session_mod.AgentSession.createWith(allocator, &session.project, .{ .provider = .claude }, .{
            .provider = .claude,
            .executable = try allocator.dupe(u8, "C:/fake/zigame-slash-test.exe"),
            .version = null,
            .install_hint = agent_mod.discover.installHint(.claude),
        });
        errdefer agent.destroy();
        try agent.setPermissionsFile(store_file);
        try agent.setMcpUrl("http://127.0.0.1:1/mcp");
        agent.status = .ready;
        return .{ .tmp = tmp, .store_file = store_file, .session = session, .agent = agent, .pane = ChatPane.initLive(allocator, session, agent) };
    }

    fn deinit(self: *Fixture) void {
        self.pane.deinit();
        self.agent.destroy();
        self.session.deinit();
        allocator.free(self.store_file);
        self.tmp.cleanup();
    }

    pub fn draw(self: *Fixture) void {
        self.pane.draw(&self.ctx);
    }

    fn count(self: *Fixture, kind: std.meta.Tag(conversation.Entry)) usize {
        var total: usize = 0;
        for (self.pane.convo.entries.items) |entry| {
            if (entry == kind) total += 1;
        }
        return total;
    }

    fn note(self: *Fixture, needle: []const u8) ?[]const u8 {
        var index = self.pane.convo.entries.items.len;
        while (index > 0) {
            index -= 1;
            switch (self.pane.convo.entries.items[index]) {
                .system => |system| if (std.mem.indexOf(u8, system.text, needle) != null) return system.text,
                else => {},
            }
        }
        return null;
    }

    fn allows(self: *Fixture, tool: []const u8) bool {
        return permissions.allowsIn(allocator, io, self.store_file, self.session.project.root, .of(tool));
    }

    fn expectNoTurn(self: *Fixture) !void {
        try expectEqual(@as(usize, 0), self.count(.user));
        try expect(!self.pane.busy);
        try expect(self.agent.host.claude.child == null);
    }
};

fn focusComposer(harness: *harness_mod.Harness, fixture: *Fixture) !void {
    try harness.settle(fixture, 4);
    try harness.open();
    try harness.moveToTag(chat_pane.composer_tag);
    try harness.press();
    try harness.release();
    fixture.draw();
    try harness.close();
    try harness.settle(fixture, 2);
}

fn typeAndEnter(harness: *harness_mod.Harness, fixture: *Fixture, text: []const u8) !void {
    var start: usize = 0;
    while (start < text.len) {
        const end = @min(start + 3, text.len);
        try harness.open();
        try harness.typeText(text[start..end]);
        fixture.draw();
        try harness.close();
        start = end;
    }
    try harness.settle(fixture, 1);
    try harness.open();
    try harness.pressKey(.enter);
    fixture.draw();
    try harness.close();
    try harness.settle(fixture, 2);
}

fn clickLabel(harness: *harness_mod.Harness, fixture: *Fixture, label: []const u8) !void {
    try harness.settle(fixture, 2);
    var dump = try ui_dump.captureUi(allocator, harness, fixture, .{ .pane = .shell, .scale = 1 });
    defer dump.deinit();
    for (dump.frame.widgets) |widget| {
        if (!std.mem.eql(u8, widget.text, label)) continue;
        return harness.clickAt(fixture, widget.border.x + widget.border.w / 2, widget.border.y + widget.border.h / 2);
    }
    std.debug.print("no widget shows \"{s}\"\n", .{label});
    return error.LabelNotFound;
}

fn hasGit() bool {
    const result = std.process.run(allocator, io, .{ .argv = &.{ "git", "--version" } }) catch return false;
    defer allocator.free(result.stdout);
    defer allocator.free(result.stderr);
    return result.term.success();
}

test "Always allow on /destroy's own card is the agent's answer too: the next /destroy runs with no card" {
    if (!hasGit()) return error.SkipZigTest;
    var harness = try harness_mod.openShared(allocator, 560, 720);
    defer harness.deinit();
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const first = try fixture.session.ops().spawn(.{ .name = "First" });
    const second = try fixture.session.ops().spawn(.{ .name = "Second" });
    const made = try fixture.session.ops().checkpoint(allocator, .{ .summary = "two crates", .kind = .direct_edit });
    Session.freeCheckpointResult(allocator, made);

    try focusComposer(&harness, &fixture);
    try typeAndEnter(&harness, &fixture, "/destroy First");
    try expectEqual(@as(usize, 1), fixture.count(.approval));
    try clickLabel(&harness, &fixture, "Always allow");
    try expect(!fixture.session.world.isAlive(first));
    // ⚠ Until D33 this click was Allow once under another name: the next
    // /destroy asked again and nothing was kept.
    try expect(fixture.allows("destroy"));
    try expect(fixture.note("Always allowed in this project — destroy") != null);
    // The agent's card would not ask either: one store, one answer.
    try expect(fixture.agent.alwaysAllows(.of("mcp__zigame__destroy")));

    // The click took the keyboard to the card; give it back to the composer.
    try focusComposer(&harness, &fixture);
    try typeAndEnter(&harness, &fixture, "/destroy Second");
    try expectEqual(@as(usize, 0), fixture.count(.approval));
    try expect(!fixture.session.world.isAlive(second));
    try expect(fixture.note("no card: you always allow destroy in this project") != null);
    try fixture.expectNoTurn();
}

test "/remove_permission and /reset_permissions take the answers back; /permissions asks for the Settings page" {
    if (!hasGit()) return error.SkipZigTest;
    var harness = try harness_mod.openShared(allocator, 560, 720);
    defer harness.deinit();
    var fixture = try Fixture.init();
    defer fixture.deinit();
    for ([_][]const u8{ "mcp__zigame__destroy", "mcp__zigame__run_lua", "Bash" }) |tool| {
        try expect(permissions.remember(allocator, io, fixture.store_file, fixture.session.project.root, .of(tool)));
    }
    try focusComposer(&harness, &fixture);

    try typeAndEnter(&harness, &fixture, "/permissions");
    const request = fixture.pane.takeSheetRequest() orelse return error.NoSheetRequested;
    try expect(request.which == .permissions);

    try typeAndEnter(&harness, &fixture, "/remove_permission run_lua");
    try expect(fixture.note("run_lua asks again, from its next call") != null);
    try expect(!fixture.allows("run_lua"));
    try expect(fixture.allows("destroy"));
    // …and the agent's next run_lua prompt is a card again.
    try expect(!fixture.agent.alwaysAllows(.of("mcp__zigame__run_lua")));

    try typeAndEnter(&harness, &fixture, "/reset_permissions");
    try expect(fixture.note("2 tools ask again") != null);
    try expect(!fixture.allows("destroy"));
    try expect(!fixture.allows("Bash"));
    try expectEqual(@as(usize, 0), fixture.count(.checkpoint));
    try fixture.expectNoTurn();
}

test "the key a / command's card remembers is the tool it runs, and a /tool's is its tool at its file digest" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    _ = try fixture.session.ops().spawn(.{ .name = "Crate" });
    const destroy = (try slash_commands.alwaysAllowKey(arena, fixture.session, "/destroy Crate")).?;
    try std.testing.expectEqualStrings("destroy", destroy.tool);
    try expect(destroy.digest == null);
    const scene = (try slash_commands.alwaysAllowKey(arena, fixture.session, "/delete_scene scenes/old.json")).?;
    try std.testing.expectEqualStrings("delete_scene", scene.tool);
    try fixture.session.project.writeFile("tools/waves.lua",
        \\register_tool { name = "spawn_wave", description = "A wave.", handler = function() return 1 end }
    );
    const tool = (try slash_commands.alwaysAllowKey(arena, fixture.session, "/tool spawn_wave")).?;
    try std.testing.expectEqualStrings("project_spawn_wave", tool.tool);
    const listed = try fixture.session.ops().listProjectTools(arena);
    try expectEqual(listed.find("spawn_wave").?.digest, tool.digest.?);
    // A /tool naming nothing registered has nothing to remember.
    try expect((try slash_commands.alwaysAllowKey(arena, fixture.session, "/tool nope")) == null);
}

// ─── D49 ─────────────────────────────────────────────────────────────────────

fn denies(self: *Fixture, tool: []const u8) bool {
    return permissions.deniesIn(allocator, io, self.store_file, self.session.project.root, tool);
}

test "D49: /allow_permission and /deny_permission add a tool here or, with all, for every project; /remove_permission takes it off both lists" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const said = struct {
        fn text(outcome: slash_commands.Outcome) []const u8 {
            return switch (outcome) {
                .done => |done| done.text,
                else => "",
            };
        }
    };
    const added = try slash_commands.run(arena, fixture.session, "/allow_permission WebFetch all", .{});
    try expect(std.mem.indexOf(u8, said.text(added), "WebFetch is always allowed in every project") != null);
    var store = permissions.loadFile(allocator, io, fixture.store_file);
    defer store.deinit();
    try expectEqual(@as(usize, 1), store.toolsOf("").len);

    const denied = try slash_commands.run(arena, fixture.session, "/deny_permission Bash", .{});
    try expect(std.mem.indexOf(u8, said.text(denied), "Bash is always denied in this project") != null);
    try expect(denies(&fixture, "Bash"));
    // The agent's bridge refuses it from the next prompt.
    const never = try slash_commands.run(arena, fixture.session, "/deny_permission ask_person", .{});
    try expect(never.done.failed);
    try expect(std.mem.indexOf(u8, said.text(never), "always asks") != null);

    const removed = try slash_commands.run(arena, fixture.session, "/remove_permission Bash", .{});
    try expect(std.mem.indexOf(u8, said.text(removed), "Bash asks again") != null);
    try expect(!denies(&fixture, "Bash"));
    const removed_all = try slash_commands.run(arena, fixture.session, "/remove_permission WebFetch all", .{});
    try expect(!removed_all.done.failed);
    try expect(!permissions.allowsIn(allocator, io, fixture.store_file, fixture.session.project.root, .of("WebFetch")));
}

test "D49: with every prompt skipped a / command's own card does not come up — except for a tool the person always denies" {
    if (!hasGit()) return error.SkipZigTest;
    var fixture = try Fixture.init();
    defer fixture.deinit();
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const first = try fixture.session.ops().spawn(.{ .name = "First" });
    _ = try fixture.session.ops().spawn(.{ .name = "Second" });
    const made = try fixture.session.ops().checkpoint(allocator, .{ .summary = "two crates", .kind = .direct_edit });
    Session.freeCheckpointResult(allocator, made);

    const asks = try slash_commands.run(arena, fixture.session, "/destroy First", .{});
    try expect(asks == .confirm);
    const skipped = try slash_commands.run(arena, fixture.session, "/destroy First", .{ .skip_prompts = true });
    try expect(skipped == .done);
    try expect(!fixture.session.world.isAlive(first));
    try expect(std.mem.indexOf(u8, skipped.done.text, "every permission prompt is skipped") != null);

    try expect(try permissions.denyIn(allocator, io, fixture.store_file, fixture.session.project.root, "destroy", .project));
    const denied = try slash_commands.run(arena, fixture.session, "/destroy Second", .{ .skip_prompts = true });
    try expect(denied == .confirm);
}

test "D49: the chat skips a / command's card while the agent session skips every prompt" {
    if (!hasGit()) return error.SkipZigTest;
    var harness = try harness_mod.openShared(allocator, 560, 720);
    defer harness.deinit();
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const first = try fixture.session.ops().spawn(.{ .name = "First" });
    const made = try fixture.session.ops().checkpoint(allocator, .{ .summary = "a crate", .kind = .direct_edit });
    Session.freeCheckpointResult(allocator, made);
    try permissions.setBypassIn(allocator, io, fixture.store_file, fixture.session.project.root, true);
    fixture.agent.followPermissions(false);
    try expect(fixture.agent.bypassOn());
    try focusComposer(&harness, &fixture);
    try typeAndEnter(&harness, &fixture, "/destroy First");
    try expectEqual(@as(usize, 0), fixture.count(.approval));
    try expect(!fixture.session.world.isAlive(first));
    try fixture.expectNoTurn();
}

test "D49: /bypass_permissions on only opens the Permissions page; off asks again at once" {
    if (!hasGit()) return error.SkipZigTest;
    var harness = try harness_mod.openShared(allocator, 560, 720);
    defer harness.deinit();
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try focusComposer(&harness, &fixture);

    // On is the page's confirmation, never the command's own doing.
    try typeAndEnter(&harness, &fixture, "/bypass_permissions on");
    const request = fixture.pane.takeSheetRequest() orelse return error.NoSheetRequested;
    try expect(request.which == .permissions);
    try expect(!permissions.bypassIn(allocator, io, fixture.store_file, fixture.session.project.root));
    try expect(!fixture.agent.bypassOn());

    try permissions.setBypassIn(allocator, io, fixture.store_file, fixture.session.project.root, true);
    fixture.agent.followPermissions(false);
    try expect(fixture.agent.bypassOn());
    try typeAndEnter(&harness, &fixture, "/bypass_permissions off");
    try expect(!permissions.bypassIn(allocator, io, fixture.store_file, fixture.session.project.root));
    try expect(!fixture.agent.bypassOn());
    try expect(fixture.note("Every permission prompt asks again") != null);
    try expectEqual(@as(usize, 0), fixture.count(.checkpoint));
    try fixture.expectNoTurn();
}

/// Whether the keyboard is on the widget tagged `tag`.
fn keyboardOn(harness: *harness_mod.Harness, tag: []const u8) bool {
    const win = harness.window();
    const found = win.tags.get(tag) orelse return false;
    const panel = win.subwindows.focused() orelse return false;
    const id = panel.focused_widget_id orelse return false;
    return id == found.id;
}

test "D49: while every prompt is skipped a danger line over the chat says so, at 800x600 at 1.0 and 1.75, lint clean; its Turn off is on the keyboard; editor_status says so too" {
    if (!hasGit()) return error.SkipZigTest;
    for ([_]f32{ 1, 1.75 }) |scale| {
        var harness = try harness_mod.openShared(allocator, @intFromFloat(800 * scale), @intFromFloat(600 * scale));
        defer harness.deinit();
        harness.scale = scale;
        harness.fixed_clock = true;
        var fixture = try Fixture.init();
        defer fixture.deinit();
        try harness.settle(&fixture, 4);
        try expect(harness.window().tags.get(danger_line.tag) == null);

        try permissions.setBypassIn(allocator, io, fixture.store_file, fixture.session.project.root, true);
        fixture.agent.followPermissions(false);
        try harness.settle(&fixture, 6);
        const line = harness.window().tags.get(danger_line.tag) orelse return error.NoDangerLine;
        try expect(line.visible);
        {
            var lint = try harness.lintUi(&fixture, allocator);
            defer lint.findings.deinit();
            defer lint.dump.deinit();
            var ours: usize = 0;
            for (lint.findings.items) |finding| {
                if (!std.mem.endsWith(u8, finding.src_file, "permissions_danger_line.zig")) continue;
                std.debug.print("@{d}: {s}:{d} {s}: {s}\n", .{ scale, finding.src_file, finding.src_line, @tagName(finding.rule), finding.message });
                ours += 1;
            }
            try expectEqual(@as(usize, 0), ours);
        }
        if (scale == 1.75) {
            try harness.settle(&fixture, 24);
            try fixtures.blessTagged(&harness, &fixture, "chat_bypass_line@1.75", danger_line.tag, 4, &.{"permissions_danger_line.zig"}, 0);
        }

        // The driver is told, and has no door to change it.
        var buffer: [4096]u8 = undefined;
        var writer: std.Io.Writer = .fixed(&buffer);
        try driver_chat.status(&writer, &fixture.pane);
        try expect(std.mem.indexOf(u8, writer.buffered(), "every permission prompt is skipped in this project") != null);

        // Tab reaches Turn off, and Space presses it.
        var presses: usize = 0;
        while (presses < 120 and !keyboardOn(&harness, danger_line.off_tag)) : (presses += 1) {
            try harness.open();
            try harness.pressKey(.tab);
            fixture.draw();
            try harness.close();
        }
        try expect(keyboardOn(&harness, danger_line.off_tag));
        try harness.open();
        try harness.pressKey(.space);
        fixture.draw();
        try harness.close();
        try harness.settle(&fixture, 4);
        try expect(!fixture.agent.bypassOn());
        try expect(!permissions.bypassIn(allocator, io, fixture.store_file, fixture.session.project.root));
        try expect(harness.window().tags.get(danger_line.tag) == null);
        try fixture.expectNoTurn();
    }
}
