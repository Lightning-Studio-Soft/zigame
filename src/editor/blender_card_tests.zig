//! **The Set up Blender card, as a person meets it**,
//! through the real chat pane at 1.0 and at the
//! 1.75, every click a synthetic mouse on the pane:
//!
//! - `/blender` (the person-only route) opens it on a machine with no
//!   Blender: it says so, names what Install would put where, and lints clean;
//! - Install arms, then confirms into a console card running the harmless
//!   `echo installed` (`ChatPane.force_fake_install`), and the card stays up
//!   with Check again;
//! - a Blender put on the sandbox's PATH by hand is found by Check again,
//!   with its version, and Enable add-on is what is offered next;
//! - Close closes it; a Blender tool's refusal ("Blender is not set up…")
//!   opens it again without a click.
//!
//! No real Blender, installer or network: the session's `blender_host` points
//! at a scratch PATH (`gate23/fixture.zig`'s fake Blender goes there).
const std = @import("std");
const dvui = @import("dvui");
const agent_mod = @import("../agent/agent.zig");
const session_mod = @import("agent_session.zig");
const ops = @import("../ops/ops.zig");
const chat_pane = @import("chat_pane.zig");
const chat_setup = @import("chat_setup.zig");
const blender_card = @import("blender_card.zig");
const conversation = @import("conversation.zig");
const mentions = @import("mentions.zig");
const Context = @import("context.zig").Context;
const harness_mod = @import("pane_test_harness.zig");
const ui_dump = @import("ui_dump.zig");
const headless = @import("../gpu/headless.zig");
const Patience = @import("../harness/patience.zig").Patience;
const gate_fixture = @import("../ops/gate23/fixture.zig");
const agent_api = @import("../agent/api.zig");

const ChatPane = chat_pane.ChatPane;
const AgentSession = session_mod.AgentSession;
const Harness = harness_mod.Harness;
const Dir = std.Io.Dir;
const allocator = std.testing.allocator;
const io = std.testing.io;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

const scales = [_]f32{ 1, 1.75 };
const column_width: f32 = 560;
const column_height: f32 = 720;

/// A live chat pane whose session looks for Blender in a scratch PATH that
/// starts empty.
const Fixture = struct {
    tmp: std.testing.TmpDir,
    dir_path: []u8,
    bin_path: []u8,
    session: *ops.Session,
    agent: *AgentSession,
    pane: ChatPane,
    ctx: Context = .{ .window = undefined, .now = 1, .dt = 0.016, .settle_pass = true, .text_input_active = false, .fps = 60, .frame_ms = 16 },

    fn create() !*Fixture {
        const self = try allocator.create(Fixture);
        errdefer allocator.destroy(self);
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(io, &buffer);
        const dir_path = try allocator.dupe(u8, buffer[0..length]);
        errdefer allocator.free(dir_path);
        const bin_path = try std.fs.path.join(allocator, &.{ dir_path, "bin" });
        errdefer allocator.free(bin_path);
        try Dir.cwd().createDirPath(io, bin_path);
        const root = try std.fs.path.join(allocator, &.{ dir_path, "game" });
        defer allocator.free(root);
        var project = try ops.Project.createWithOptions(allocator, root, "empty", "Art", .{ .git = true });
        project.deinit();
        const session = try ops.Session.open(allocator, io, root);
        errdefer session.deinit();
        try session.loadDefaultScene();
        // A pin of its own, so the card offers Install on every host: macOS has
        // none (`install.pinFor`), and the Mac running the suite drew no Install
        // button (2026-11-11). Only the setup's fake command ever runs.
        session.blender_host = .{
            .env = .{ .path = bin_path, .home = dir_path, .app_data = dir_path, .local_app_data = dir_path, .xdg_config_home = dir_path, .xdg_data_home = dir_path, .tools_dir = dir_path },
            .pin = @import("../blender/install.zig").pinFor(.linux, .x86_64),
        };
        var discoveries: [session_mod.provider_count]agent_mod.Discovery = undefined;
        inline for (comptime std.enums.values(agent_mod.Provider), 0..) |provider, index| discoveries[index] = .{
            .provider = provider,
            .executable = null,
            .version = null,
            .install_hint = agent_mod.discover.installHint(provider),
        };
        const agent = try AgentSession.createWithAll(allocator, &session.project, .{ .provider = .claude }, discoveries);
        errdefer agent.destroy();
        try agent.setMcpUrl("http://127.0.0.1:1/mcp");
        self.* = .{
            .tmp = tmp,
            .dir_path = dir_path,
            .bin_path = bin_path,
            .session = session,
            .agent = agent,
            .pane = ChatPane.initLive(allocator, session, agent),
        };
        self.agent.discovery_env = .{ .path = self.bin_path };
        self.pane.force_fake_install = true;
        return self;
    }

    fn destroy(self: *Fixture) void {
        self.pane.deinit();
        self.agent.destroy();
        self.session.deinit();
        allocator.free(self.bin_path);
        allocator.free(self.dir_path);
        self.tmp.cleanup();
        allocator.destroy(self);
    }

    pub fn draw(self: *Fixture) void {
        self.pane.pumpAgent();
        self.pane.draw(&self.ctx);
    }

    /// Frames until `ready`: what a child process or a worker does comes when
    /// it comes, so there is no deadline (`what` names the wait each minute).
    fn waitFor(self: *Fixture, harness: *Harness, what: []const u8, comptime ready: fn (*Fixture) bool) !void {
        var patience: Patience = .start(io, what);
        while (true) {
            try harness.settle(self, 1);
            if (ready(self)) return;
            _ = patience.due();
            try std.Io.sleep(io, .fromMilliseconds(5), .awake);
        }
    }

    /// Press and release on the middle of a tagged widget, in one frame.
    fn clickTag(self: *Fixture, harness: *Harness, tag: []const u8) !void {
        try harness.settle(self, 3);
        try harness.open();
        errdefer harness.close() catch {};
        harness.moveToTag(tag) catch |err| {
            std.debug.print("@{d}: cannot reach \"{s}\" ({s})\n", .{ harness.scale, tag, @errorName(err) });
            return err;
        };
        try harness.press();
        try harness.release();
        self.draw();
        try harness.close();
        try harness.settle(self, 3);
    }

    /// Whether the tagged widget sits wholly inside the message list's
    /// visible region this frame.
    fn onScreen(self: *Fixture, harness: *Harness, tag: []const u8) !bool {
        try harness.open();
        defer harness.close() catch {};
        defer self.draw();
        const list = dvui.tagGet(chat_pane.messages_tag) orelse return false;
        const found = dvui.tagGet(tag) orelse return false;
        if (!found.visible) return false;
        return found.rect.y >= list.rect.y - 0.5 and found.rect.y + found.rect.h <= list.rect.y + list.rect.h + 0.5;
    }

    /// Wheel over the message list towards the tagged widget until it is on
    /// screen (the setup card test's own walk): a click lands only on a
    /// button that is wholly inside the list.
    fn scrollTo(self: *Fixture, harness: *Harness, tag: []const u8, limit: usize) !void {
        var notches: usize = 0;
        while (notches < limit) : (notches += 1) {
            if (try self.onScreen(harness, tag)) return;
            try harness.open();
            var ticks: f32 = 30;
            if (dvui.tagGet(chat_pane.messages_tag)) |list| {
                try harness.moveTo(list.rect.x + 3, list.rect.center().y);
                if (dvui.tagGet(tag)) |found| {
                    if (found.rect.y > list.rect.y) ticks = -30;
                }
            }
            try harness.wheel(ticks);
            self.draw();
            try harness.close();
            try harness.settle(self, 2);
        }
        if (!try self.onScreen(harness, tag)) {
            std.debug.print("@{d}: \"{s}\" never came on screen\n", .{ harness.scale, tag });
            return error.NotOnScreen;
        }
    }

    /// Scroll to a tagged button, then click it.
    /// A click whose frame is the last one drawn: for a check that must
    /// see the state the click made before anything else moves it.
    fn clickTagUnsettled(self: *Fixture, harness: *Harness, tag: []const u8) !void {
        try harness.settle(self, 3);
        try harness.open();
        errdefer harness.close() catch {};
        try harness.moveToTag(tag);
        try harness.press();
        try harness.release();
        self.draw();
        try harness.close();
    }

    fn scrollAndClick(self: *Fixture, harness: *Harness, tag: []const u8) !void {
        try self.scrollTo(harness, tag, 40);
        try self.clickTag(harness, tag);
    }

    /// Whether the tagged widget was drawn last frame.
    fn drawn(self: *Fixture, harness: *Harness, tag: []const u8) !bool {
        try harness.open();
        defer harness.close() catch {};
        defer self.draw();
        return dvui.tagGet(tag) != null;
    }

    /// `/blender`, the way the composer and the console run a line: the
    /// person-only route to the card.
    fn typeSlashBlender(self: *Fixture, harness: *Harness) !void {
        try harness.settle(self, 2);
        const runner = self.pane.consoleCommands();
        _ = runner.run(runner.ctx, "/blender");
        try harness.settle(self, 3);
    }

    fn console(self: *Fixture, purpose: conversation.ConsolePurpose) ?*conversation.Console {
        var found: ?*conversation.Console = null;
        for (self.pane.convo.entries.items) |*entry| switch (entry.*) {
            .console => |*card| if (card.purpose == purpose) {
                found = card;
            },
            else => {},
        };
        return found;
    }

    fn noteWith(self: *Fixture, needle: []const u8) ?[]const u8 {
        var found: ?[]const u8 = null;
        for (self.pane.convo.entries.items) |entry| switch (entry) {
            .system => |system| if (std.mem.indexOf(u8, system.text, needle) != null) {
                found = system.text;
            },
            else => {},
        };
        return found;
    }
};

fn openHarness(scale: f32) !Harness {
    var harness = try harness_mod.openShared(allocator, @intFromFloat(@round(column_width * scale)), @intFromFloat(@round(column_height * scale)));
    harness.scale = scale;
    return harness;
}

fn expectLintClean(fixture: *Fixture, harness: *Harness, label: []const u8) !void {
    var lint = try harness.lintUi(fixture, allocator);
    defer lint.findings.deinit();
    defer lint.dump.deinit();
    for (lint.findings.items) |finding| {
        std.debug.print("blender card ({s}) @{d}: {s}:{d} {s}: {s}\n", .{ label, harness.scale, finding.src_file, finding.src_line, @tagName(finding.rule), finding.message });
    }
    try expectEqual(@as(usize, 0), lint.findings.items.len);
}

fn writeReview(harness: *Harness, name: []const u8) !void {
    const pixels = try headless.readback(allocator, harness.device.instance, harness.device.device, harness.device.queue, &harness.target);
    defer allocator.free(pixels);
    var path: [96]u8 = undefined;
    try ui_dump.writeShot(allocator, .{ .width = harness.width, .height = harness.height, .pixels = pixels }, try std.fmt.bufPrint(&path, ".zig-cache/ui-review/{s}", .{name}));
}

fn setupFinished(fixture: *Fixture) bool {
    const card = fixture.console(.blender_setup) orelse return false;
    return card.handled_exit;
}

test "the words a tool's refusal carries open the card; other errors do not" {
    try expect(blender_card.mentionsMissingBlender(@import("../ops/blender_ops.zig").not_set_up_sentence));
    try expect(blender_card.mentionsMissingBlender("refused\nBlender is not set up on this machine, so the art pipeline cannot run."));
    try expect(!blender_card.mentionsMissingBlender("NotFound: entity, component, scene or file does not exist"));
    try expect(!blender_card.mentionsMissingBlender(""));
}

test "/blender opens the card on a machine with no Blender: it says so, Install arms then runs the setup in a console card, and Check again finds a Blender put on PATH" {
    for (scales) |scale| {
        var harness = try openHarness(scale);
        defer harness.deinit();
        var fixture = try Fixture.create();
        defer fixture.destroy();
        try harness.settle(fixture, 6);
        try expect(!try fixture.drawn(&harness, blender_card.card_tag));

        // /blender: the card, with nothing found.
        try fixture.typeSlashBlender(&harness);
        try expect(fixture.pane.blender_card.open);
        try expect(try fixture.drawn(&harness, blender_card.card_tag));
        try expect(try fixture.drawn(&harness, blender_card.install_tag));
        try expect(try fixture.drawn(&harness, blender_card.check_again_tag));
        try expectEqual(@as(u32, 1), fixture.pane.blender_card.refreshes);
        const status = fixture.pane.blender_card.status orelse return error.NoStatus;
        try expect(!status.found);
        try expectEqual(blender_card.Need.install, fixture.pane.blender_card.need());
        try expectLintClean(fixture, &harness, "not found");
        try writeReview(&harness, if (scale == 1) "blender-card-missing-100.png" else "blender-card-missing-175.png");

        // Install: arms (nothing runs), then the confirming click runs the
        // fake setup in a console card; the card stays up.
        try fixture.scrollAndClick(&harness, blender_card.install_tag);
        try expect(fixture.pane.blender_card.install_armed_until > fixture.ctx.now);
        try expect(fixture.console(.blender_setup) == null);
        try expectLintClean(fixture, &harness, "armed");
        // `installing` is read in the frame the console card appears, never
        // after `clickTag`'s three settling frames: `echo installed` can exit
        // inside them, and then the card has already read what it left
        // (at 1.75 it had, every run, once the editor's text went to 13 px).
        try fixture.scrollTo(&harness, blender_card.install_tag, 40);
        try fixture.clickTagUnsettled(&harness, blender_card.install_tag);
        var frames: usize = 0;
        while (fixture.console(.blender_setup) == null and frames < 3) : (frames += 1) try harness.settle(fixture, 1);
        const card = fixture.console(.blender_setup) orelse return error.NoSetupCard;
        try expect(std.mem.indexOf(u8, card.process.commandText(), "echo installed") != null);
        try expect(fixture.pane.blender_card.installing);
        try fixture.waitFor(&harness, "the fake setup to exit", setupFinished);
        try harness.settle(fixture, 4);
        try expect(!fixture.pane.blender_card.installing);
        try expect(fixture.pane.blender_card.open);
        // The fake install put nothing on the machine: still not found, said so.
        try expect(fixture.noteWith("still not found") != null);
        try expect(try fixture.drawn(&harness, blender_card.check_again_tag));

        // The person puts a Blender on PATH; Check again finds it.
        const fake = try gate_fixture.writeFakeBlender(allocator, fixture.bin_path, .{});
        allocator.free(fake);
        try fixture.scrollAndClick(&harness, blender_card.check_again_tag);
        const found = fixture.pane.blender_card.status orelse return error.NoStatus;
        try expect(found.found);
        try std.testing.expectEqualStrings(gate_fixture.default_version, found.version);
        try expect(!found.addon_installed);
        try expectEqual(blender_card.Need.enable_addon, fixture.pane.blender_card.need());
        try expect(fixture.noteWith("Blender 5.2.2 found") != null);
        try expectLintClean(fixture, &harness, "found, add-on missing");
        try writeReview(&harness, if (scale == 1) "blender-card-found-100.png" else "blender-card-found-175.png");

        // Close.
        try fixture.scrollAndClick(&harness, blender_card.close_tag);
        try expect(!fixture.pane.blender_card.open);
        try expect(!try fixture.drawn(&harness, blender_card.card_tag));
    }
}

test "a Blender tool refused for want of Blender opens the card by itself; Settings' row asks for it through the shell" {
    var harness = try openHarness(1);
    defer harness.deinit();
    var fixture = try Fixture.create();
    defer fixture.destroy();
    try harness.settle(fixture, 4);
    // What the agent's `blender_run` answers on this machine, folded as the
    // pane folds every tool use and its result.
    try fixture.pane.foldEventForTest(.{ .tool_use = .{ .id = "tool-1", .name = "mcp__zigame__blender_run", .input_json = "{\"file\":\"art/hero.blend\",\"stage\":\"character\"}" } });
    try expect(!fixture.pane.blender_card.open);
    try fixture.pane.foldEventForTest(.{ .tool_result = .{ .tool_use_id = "tool-1", .content = @import("../ops/blender_ops.zig").not_set_up_sentence, .is_error = true } });
    try expect(fixture.pane.blender_card.open);
    try harness.settle(fixture, 3);
    try expect(try fixture.drawn(&harness, blender_card.card_tag));
    fixture.pane.blender_card.close();
    // The other door: the Settings sheet's outcome, carried by the shell.
    fixture.pane.openBlenderCard();
    try expect(fixture.pane.blender_card.open);
    try expectEqual(@as(u32, 2), fixture.pane.blender_card.refreshes);
}

/// Wait until a console process has printed `count` lines, however late its
/// child writes them.
fn waitForLines(process: *conversation.ConsoleProcess, count: usize) !void {
    var patience: Patience = .start(io, "the console's lines");
    while (true) {
        const printed = blk: {
            const snapshot = process.lockLines();
            defer snapshot.unlock();
            break :blk snapshot.len();
        };
        if (printed >= count) return;
        if (patience.due()) std.debug.print("  {d} of {d} lines so far\n", .{ printed, count });
        try std.Io.sleep(io, .fromMilliseconds(10), .awake);
    }
}

test "a command's output box stays where the person scrolled while more output arrives, and follows again at its end" {
    var harness = try openHarness(1.75);
    defer harness.deinit();
    const fixture = try Fixture.create();
    defer fixture.destroy();

    // 60 lines, then 30 more for each line it is sent; it is still running at
    // the end, as an installer is.
    const argv: []const []const u8 = if (@import("builtin").os.tag == .windows)
        &.{ "powershell.exe", "-NoProfile", "-Command", "1..60 | % { 'line ' + $_ }; while ($null -ne [Console]::In.ReadLine()) { 1..30 | % { 'more ' + $_ } }" }
    else
        &.{ "sh", "-c", "i=1; while [ $i -le 60 ]; do echo \"line $i\"; i=$((i+1)); done; while read l; do i=1; while [ $i -le 30 ]; do echo \"more $i\"; i=$((i+1)); done; done" };
    const process = try conversation.ConsoleProcess.startWith(allocator, argv, ".", "sixty lines", .{ .stdin = .pipe });
    _ = fixture.pane.convo.appendConsole(process, .generic, "", "") catch |err| {
        process.destroy();
        return err;
    };
    try waitForLines(process, 60);
    try harness.settle(fixture, 4);
    const card = fixture.console(.generic) orelse return error.NoConsoleCard;
    try expect(card.follow.following);
    const end = card.follow.left_at;
    try expect(end > 100);

    // The wheel, over the output, a little way up.
    try fixture.scrollTo(&harness, chat_setup.console_output_tag, 40);
    try harness.open();
    try harness.moveToTag(chat_setup.console_output_tag);
    try harness.wheel(3);
    fixture.draw();
    try harness.close();
    try harness.settle(fixture, 3);
    const read_at = card.follow.left_at;
    try expect(read_at < end - 2);

    // More output: the box stays on the line being read.
    try process.sendLine("go");
    try waitForLines(process, 90);
    try harness.settle(fixture, 4);
    try expect(!card.follow.following);
    try expectEqual(read_at, card.follow.left_at);

    // Back at the end, it follows the next output.
    try harness.open();
    try harness.moveToTag(chat_setup.console_output_tag);
    try harness.wheel(-5000);
    fixture.draw();
    try harness.close();
    try harness.settle(fixture, 3);
    const new_end = card.follow.left_at;
    try expect(card.follow.following);
    try expect(new_end > end);
    try process.sendLine("go");
    try waitForLines(process, 120);
    try harness.settle(fixture, 4);
    try expect(card.follow.left_at > new_end);
}
