//! The example prompts in the empty chat, through the real chat pane: shown,
//! pressed with a real pointer, and never sent.
const std = @import("std");
const dvui = @import("dvui");
const agent_mod = @import("../agent/agent.zig");
const session_mod = @import("agent_session.zig");
const ops = @import("../ops/ops.zig");
const chat_pane = @import("chat_pane.zig");
const prompt_chips = @import("prompt_chips.zig");
const prompts = @import("../project/prompts.zig");
const templates = @import("../project/templates.zig");
const Context = @import("context.zig").Context;
const harness_mod = @import("pane_test_harness.zig");
const tour_pane_tests = @import("tour_pane_tests.zig");

const ChatPane = chat_pane.ChatPane;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

test "the chips show only on an empty chat with an empty box" {
    try expect(prompt_chips.shouldShow(false, true));
    // A message has been sent: the chat is not empty any more.
    try expect(!prompt_chips.shouldShow(true, true));
    // Something is typed: a click must never overwrite it.
    try expect(!prompt_chips.shouldShow(false, false));
}

/// A LIVE chat pane (the agent host with a found, "ready" CLI and no child
/// process) over a fresh project — the pane a person sees the first time.
const Fixture = struct {
    tmp: std.testing.TmpDir,
    session: *ops.Session,
    agent: *session_mod.AgentSession,
    pane: ChatPane,
    ctx: Context = .{ .window = undefined, .now = 1, .dt = 0.016, .settle_pass = true, .text_input_active = false, .fps = 60, .frame_ms = 16 },

    fn init(template: []const u8) !Fixture {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var path: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(std.testing.io, &path);
        var project = try ops.Project.createWithOptions(allocator, path[0..length], template, "First hour", .{ .git = false });
        project.deinit();
        const session = try ops.Session.open(allocator, std.testing.io, path[0..length]);
        errdefer session.deinit();
        try session.loadDefaultScene();
        var discoveries: [session_mod.provider_count]agent_mod.Discovery = undefined;
        inline for (comptime std.enums.values(agent_mod.Provider), 0..) |provider, index| discoveries[index] = .{
            .provider = provider,
            .executable = try allocator.dupe(u8, "C:/fake/zigame-prompt-test.exe"),
            .version = null,
            .install_hint = agent_mod.discover.installHint(provider),
        };
        const agent = try session_mod.AgentSession.createWithAll(allocator, &session.project, .{ .provider = .claude }, discoveries);
        errdefer agent.destroy();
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

fn visible(name: []const u8) bool {
    const found = dvui.tagGet(name) orelse return false;
    return found.visible;
}

test "a fresh platformer's empty chat offers its three prompts, and a click fills the box without sending" {
    for ([_]f32{ 1, 1.75 }) |scale| {
        var harness = try harness_mod.openShared(allocator, 560, 760);
        defer harness.deinit();
        harness.scale = scale;
        var fixture = try Fixture.init("platformer");
        defer fixture.deinit();

        // What the template ships, read from the project's own file.
        try expectEqual(prompts.template_count, fixture.pane.example_prompts.count);
        try harness.settle(&fixture, 6);
        try harness.open();
        for (0..prompts.template_count) |index| try expect(visible(prompt_chips.chip_tags[index]));
        try expect(!visible(prompt_chips.chip_tags[prompts.template_count]));
        fixture.draw();
        try harness.close();

        // Measured, not photographed: the chips add no layout finding.
        {
            var lint = try harness.lintUi(&fixture, allocator);
            defer lint.findings.deinit();
            defer lint.dump.deinit();
            for (lint.findings.items) |finding| {
                std.debug.print("prompt chips @{d}: {s}:{d} {s}: {s}\n", .{ scale, finding.src_file, finding.src_line, @tagName(finding.rule), finding.message });
            }
            try expectEqual(@as(usize, 0), lint.findings.items.len);
        }

        const before = fixture.pane.convo.entries.items.len;
        const wanted = fixture.pane.example_prompts.get(0);
        try harness.open();
        try harness.moveToTag(prompt_chips.chip_tags[0]);
        try harness.press();
        try harness.release();
        fixture.draw();
        try harness.close();
        try harness.settle(&fixture, 3);

        // The sentence is in the box, and the box has the keyboard…
        try expectEqualStrings(wanted, std.mem.sliceTo(&fixture.pane.composer_buffer, 0));
        try harness.open();
        const composer = dvui.tagGet(chat_pane.composer_tag).?;
        try expectEqual(composer.id, dvui.focusedWidgetId().?);
        // …and the chips stepped aside for it.
        try expect(!visible(prompt_chips.chip_tags[0]));
        // What is typed next follows the sentence.
        try harness.typeText(", twice");
        fixture.draw();
        try harness.close();
        const after = std.mem.sliceTo(&fixture.pane.composer_buffer, 0);
        try expect(std.mem.startsWith(u8, after, wanted));
        try expectEqualStrings(", twice", after[wanted.len..]);

        // Nothing went anywhere: no user message, no turn in flight, not even
        // the "Not sent" a send would have produced.
        try expect(!fixture.pane.hasUserMessage());
        try expect(!fixture.pane.busy);
        try expectEqual(before, fixture.pane.convo.entries.items.len);
    }
}

test "under the prompts is the way to what zigame can do, and a project without prompts has it alone" {
    var harness = try harness_mod.openShared(allocator, 560, 760);
    defer harness.deinit();
    var fixture = try Fixture.init("platformer");
    defer fixture.deinit();
    for ([_]usize{ prompts.template_count, 0 }) |count| {
        if (count == 0) fixture.pane.example_prompts = .{};
        try harness.settle(&fixture, 6);
        try harness.open();
        try expectEqual(count > 0, visible(prompt_chips.chip_tags[0]));
        try harness.moveToTag(prompt_chips.features_tag);
        try harness.press();
        try harness.release();
        fixture.draw();
        try harness.close();
        const asked = fixture.pane.sheet_request orelse return error.NothingAsked;
        fixture.pane.sheet_request = null;
        try expect(asked.which == .features);
        // It opens a sheet: the box stays empty and nothing is sent.
        try expect(fixture.pane.composerIsEmpty());
        try expect(!fixture.pane.hasUserMessage());
    }
}

test "the way to what zigame can do begins where the lines above it begin, at 1.0 and 1.75" {
    for ([_]f32{ 1, 1.75 }) |scale| {
        var harness = try harness_mod.openShared(allocator, @intFromFloat(@round(560 * scale)), @intFromFloat(@round(760 * scale)));
        defer harness.deinit();
        harness.scale = scale;
        var fixture = try Fixture.init("platformer");
        defer fixture.deinit();
        try harness.settle(&fixture, 6);
        var lint = try harness.lintUi(&fixture, allocator);
        defer lint.findings.deinit();
        defer lint.dump.deinit();
        var line: ?f32 = null;
        var button: ?f32 = null;
        for (lint.dump.frame.widgets) |*widget| {
            if (std.mem.startsWith(u8, widget.text, "Try one of these")) line = widget.content.x;
            if (std.mem.eql(u8, widget.tag, prompt_chips.features_tag)) button = widget.content.x;
        }
        try std.testing.expectApproxEqAbs(line orelse return error.NoHeading, button orelse return error.NoButton, 0.6);
    }
}

test "every template's and example's chips lint clean, one-line prompts included, at 1.0 and 1.75" {
    for (templates.all ++ templates.examples) |template| {
        for ([_]f32{ 1, 1.75 }) |scale| {
            var harness = try harness_mod.openShared(allocator, @intFromFloat(@round(560 * scale)), @intFromFloat(@round(760 * scale)));
            defer harness.deinit();
            harness.scale = scale;
            harness.drawn = tour_pane_tests.wantsPictures();
            var fixture = try Fixture.init(template.name);
            defer fixture.deinit();
            try harness.settle(&fixture, 6);
            try harness.open();
            try expect(visible(prompt_chips.chip_tags[0]));
            fixture.draw();
            try harness.close();
            if (std.mem.eql(u8, template.name, "platformer")) try tour_pane_tests.savePicture(&harness, "empty-chat");
            var lint = try harness.lintUi(&fixture, allocator);
            defer lint.findings.deinit();
            defer lint.dump.deinit();
            for (lint.findings.items) |finding| {
                std.debug.print("{s} chips @{d}: {s}:{d} {s}: {s}\n", .{ template.name, scale, finding.src_file, finding.src_line, @tagName(finding.rule), finding.message });
            }
            try expectEqual(@as(usize, 0), lint.findings.items.len);
        }
    }
}

test "the chips never overwrite a message being written, and come back after /clear" {
    var harness = try harness_mod.openShared(allocator, 560, 760);
    defer harness.deinit();
    var fixture = try Fixture.init("top_down_2d");
    defer fixture.deinit();

    // Typing hides them.
    fixture.pane.composer_buffer[0] = 'h';
    try harness.settle(&fixture, 4);
    try harness.open();
    try expect(!visible(prompt_chips.chip_tags[0]));
    fixture.draw();
    try harness.close();
    // And even called directly, a fill leaves the typed text alone.
    fixture.pane.fillComposer("Make the enemies walk faster");
    try expectEqualStrings("h", std.mem.sliceTo(&fixture.pane.composer_buffer, 0));

    // Once a message is in the conversation, the chat is not empty.
    @memset(&fixture.pane.composer_buffer, 0);
    try fixture.pane.convo.appendUser("make the pickups spin");
    try harness.settle(&fixture, 4);
    try harness.open();
    try expect(!visible(prompt_chips.chip_tags[0]));
    fixture.draw();
    try harness.close();

    // `/clear` empties it, and re-reads the file: an edited prompts.json is
    // what the chips offer now.
    try fixture.session.project.writeFile(prompts.file_name, "{\"prompts\": [\"Paint the walls green\"]}");
    const typed = "/clear";
    @memcpy(fixture.pane.composer_buffer[0..typed.len], typed);
    try harness.open();
    try harness.moveToTag(chat_pane.composer_tag);
    try harness.press();
    try harness.release();
    fixture.draw();
    try harness.close();
    try harness.open();
    try harness.pressKey(.enter);
    fixture.draw();
    try harness.close();
    try harness.settle(&fixture, 4);
    try expect(!fixture.pane.hasUserMessage());
    try expectEqual(@as(usize, 1), fixture.pane.example_prompts.count);
    try expectEqualStrings("Paint the walls green", fixture.pane.example_prompts.get(0));
    try harness.open();
    try expect(visible(prompt_chips.chip_tags[0]));
    try expect(!visible(prompt_chips.chip_tags[1]));
    fixture.draw();
    try harness.close();
}

test "a project without a prompts.json opens on a chat with no chips" {
    var harness = try harness_mod.openShared(allocator, 560, 760);
    defer harness.deinit();
    var fixture = try Fixture.init("empty");
    defer fixture.deinit();
    try fixture.session.project.writeFile(prompts.file_name, "");
    fixture.pane.loadPrompts();
    try expectEqual(@as(usize, 0), fixture.pane.example_prompts.count);
    try harness.settle(&fixture, 4);
    try harness.open();
    try expect(!visible(prompt_chips.chip_tags[0]));
    fixture.draw();
    try harness.close();
    // The template does ship them, of course.
    try expect(templates.find("empty") != null);
}

// Runs 8 and 9: the platformer template's three on a fighting game grown from
// it ("Add a fourth level with two moving platforms after The Guard").
test "a game that opens somewhere its template did not offers none of the template's prompts, and its own once it writes them" {
    var harness = try harness_mod.openShared(allocator, 560, 760);
    defer harness.deinit();
    var fixture = try Fixture.init("platformer_game");
    defer fixture.deinit();
    try expectEqual(prompts.template_count, fixture.pane.example_prompts.count);

    const project = &fixture.session.project;
    const main_scene = try project.readFile(allocator, templates.template_scene, 1 << 20);
    defer allocator.free(main_scene);
    try project.writeFile("scenes/fight.json", main_scene);
    const manifest = try project.readFile(allocator, "project.json", 1 << 20);
    defer allocator.free(manifest);
    const moved = try std.mem.replaceOwned(u8, allocator, manifest, "\"default_scene\": \"scenes/main.json\"", "\"default_scene\": \"scenes/fight.json\"");
    defer allocator.free(moved);
    try project.writeFile("project.json", moved);
    try project.reloadManifest(allocator);
    fixture.pane.loadPrompts();
    try expectEqual(@as(usize, 0), fixture.pane.example_prompts.count);
    try harness.settle(&fixture, 4);
    try harness.open();
    try expect(!visible(prompt_chips.chip_tags[0]));
    fixture.draw();
    try harness.close();

    // The agent writes three about the fight: those are offered.
    try project.writeFile(prompts.file_name, "{\"prompts\": [\"Give Kai a rising uppercut on 623H\", \"Show the frame data of every move\"]}");
    fixture.pane.loadPrompts();
    try expectEqual(@as(usize, 2), fixture.pane.example_prompts.count);
    try expectEqualStrings("Give Kai a rising uppercut on 623H", fixture.pane.example_prompts.get(0));
}
