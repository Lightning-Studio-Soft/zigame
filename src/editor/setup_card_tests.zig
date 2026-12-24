//! **The setup card, as a person with no CLI meets it**,
//! through the real chat pane at 1.0 and at
//! 1.75, every click a synthetic mouse on the pane. Each test is a
//! finding of the clean-account live gate (2026-09-27, captures
//! `p14live/clean/p16/`):
//!
//! - arming Install scrolled the chat to the bottom, so Confirm install was
//!   never on screen to press (`12-armed.png` → `13-installing.png`);
//!
//! No real installer, CLI or browser runs: Install is the harmless
//! `echo installed` (`ChatPane.force_fake_install`, the test's
//! `ZIGAME_FAKE_INSTALL`), and discovery looks only in a scratch PATH
//! (`AgentSession.discovery_env`).
const std = @import("std");
const builtin = @import("builtin");
const dvui = @import("dvui");
const agent_mod = @import("../agent/agent.zig");
const session_mod = @import("agent_session.zig");
const ops = @import("../ops/ops.zig");
const chat_pane = @import("chat_pane.zig");
const conversation = @import("conversation.zig");
const Context = @import("context.zig").Context;
const harness_mod = @import("pane_test_harness.zig");
const Patience = @import("../harness/patience.zig").Patience;
const ui_dump = @import("ui_dump.zig");
const ui_lint = @import("ui_lint.zig");
const keyboard_focus = @import("keyboard_focus.zig");
const Shell = @import("shell.zig").Shell;

const ChatPane = chat_pane.ChatPane;
const AgentSession = session_mod.AgentSession;
const Harness = harness_mod.Harness;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const is_windows = builtin.os.tag == .windows;

const scales = [_]f32{ 1, 1.75 };
/// The chat column's logical size: short enough that the setup card and the
/// example prompts under it do not fit, so the list scrolls (the live gate's
/// 1280 x 960 window at 100 % gave the list about 440 px).
const column_width: f32 = 560;
const column_height: f32 = 640;

const claude_index = @backingInt(agent_mod.Provider.claude);
const antigravity_index = @backingInt(agent_mod.Provider.antigravity);

/// A live chat pane over an `AgentSession` that found no CLI, whose
/// rediscovery looks only in `bin` (empty until a test puts a stand-in there).
const Fixture = struct {
    tmp: std.testing.TmpDir,
    dir_path: []u8,
    bin_path: []u8,
    session: *ops.Session,
    agent: *AgentSession,
    pane: ChatPane,
    ctx: Context = .{ .window = undefined, .now = 1, .dt = 0.016, .settle_pass = true, .text_input_active = false, .fps = 60, .frame_ms = 16 },
    /// Draw the editor's keyboard focus ring after the pane, as the shell does.
    ring: bool = false,

    /// Heap-allocated: the pane keeps pointers into it.
    fn create() !*Fixture {
        const self = try allocator.create(Fixture);
        errdefer allocator.destroy(self);
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(std.testing.io, &buffer);
        const dir_path = try allocator.dupe(u8, buffer[0..length]);
        errdefer allocator.free(dir_path);
        const bin_path = try std.fs.path.join(allocator, &.{ dir_path, "bin" });
        errdefer allocator.free(bin_path);
        try std.Io.Dir.cwd().createDirPath(std.testing.io, bin_path);
        const root = try std.fs.path.join(allocator, &.{ dir_path, "game" });
        defer allocator.free(root);
        var project = try ops.Project.createWithOptions(allocator, root, "empty", "Setup", .{ .git = true });
        project.deinit();
        const session = try ops.Session.open(allocator, std.testing.io, root);
        errdefer session.deinit();
        try session.loadDefaultScene();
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
        // What `Shell.draw` does last: the keyboard's focus ring, over
        // everything the panel drew.
        if (self.ring) keyboard_focus.drawRing();
    }

    /// Draw frames until `ready` says so, however long the process takes
    /// (it answers on its own clock); each minute it is still waiting it
    /// names `what`.
    fn waitFor(self: *Fixture, harness: *Harness, what: []const u8, comptime ready: fn (*Fixture) bool) !void {
        var patience: Patience = .start(std.testing.io, what);
        while (true) {
            try harness.settle(self, 1);
            if (ready(self)) return;
            _ = patience.due();
            try std.Io.sleep(std.testing.io, .fromMilliseconds(5), .awake);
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

    /// Wheel over the message list, towards the tagged widget, until it is on
    /// screen (or give up after `limit` notches). A notch here is what the
    /// harness hands dvui as-is, so it is a few dozen pixels, not three.
    fn scrollTo(self: *Fixture, harness: *Harness, tag: []const u8, limit: usize) !void {
        var notches: usize = 0;
        while (notches < limit) : (notches += 1) {
            if (try self.onScreen(harness, tag)) return;
            try harness.open();
            var ticks: f32 = 30;
            if (dvui.tagGet(chat_pane.messages_tag)) |list| {
                // In the list's own left padding: over a console card, the
                // wheel scrolls the card's output instead of the list.
                try harness.moveTo(list.rect.x + 3, list.rect.center().y);
                if (dvui.tagGet(tag)) |found| {
                    // Below the list: wheel down (negative); above: up.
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

    /// The newest console card of `purpose`, or null.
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
};

/// The sign-in code the stand-in accepts.
const stand_in_code = "CODE-1234";
/// The link the stand-in's `auth login` prints: longer than the card is wide
/// (the real one is ~400 characters: a client id, a redirect, a PKCE
/// challenge and a state), which is what the live gate could not read.
const stand_in_link = "https://claude.ai/oauth/authorize?code=true&client_id=zigame-stand-in&response_type=code" ++
    "&redirect_uri=https%3A%2F%2Fplatform.claude.com%2Foauth%2Fcode%2Fcallback&scope=org%3Acreate_api_key+user%3Aprofile+user%3Ainference" ++
    "&code_challenge=Zm9yIHRoZSBzZXR1cCBjYXJkIHRlc3Qgb25seSwgbm90IGEgc2VjcmV0&code_challenge_method=S256" ++
    "&state=c3RhbmQtaW4tc3RhdGUtdGhhdC1ydW5zLXBhc3QtdGhlLWVkZ2Utb2YtdGhlLWNhcmQtYnktYS1sb25nLXdheQ";

/// **A stand-in `claude`** in the fixture's scratch PATH, answering the three
/// things the setup card runs as Claude Code does: `auth status --json`
/// (`{"loggedIn":…}`, true once a sign-in succeeded; signed out it exits 1,
/// as 2.1.332 does), `auth login` (2.1.283's
/// (the two lines, then "Paste code here if prompted > " and a wait for one
/// line on stdin — the manual code flow a sign-in takes when no browser
/// opens), and anything else (the agent's own spawn) idles on stdin. Returns
/// nothing: discovery finds it by name.
fn writeStandIn(fixture: *Fixture) !void {
    const marker = try std.fs.path.join(allocator, &.{ fixture.dir_path, "signed-in" });
    defer allocator.free(marker);
    var bin = try std.Io.Dir.cwd().openDir(std.testing.io, fixture.bin_path, .{});
    defer bin.close(std.testing.io);
    if (is_windows) {
        const script = try std.fmt.allocPrint(allocator,
            \\$marker = '{s}'
            \\if ($args.Count -ge 2 -and $args[0] -eq 'auth' -and $args[1] -eq 'status') {{
            \\  if (Test-Path $marker) {{ [Console]::Out.WriteLine('{{"loggedIn":true,"apiProvider":"firstParty"}}'); exit 0 }}
            \\  [Console]::Out.WriteLine('{{"loggedIn":false,"authMethod":"none","apiProvider":"firstParty"}}'); exit 1
            \\}}
            \\if ($args.Count -ge 2 -and $args[0] -eq 'auth' -and $args[1] -eq 'login') {{
            \\  [Console]::Out.WriteLine('Opening browser to sign in...')
            \\  [Console]::Out.WriteLine('If the browser didn''t open, visit: {s}')
            \\  [Console]::Out.Write('Paste code here if prompted > ')
            \\  [Console]::Out.Flush()
            \\  $code = [Console]::In.ReadLine()
            \\  if ($code -eq '{s}') {{ Set-Content -Path $marker -Value 'ok'; [Console]::Out.WriteLine('Login successful.'); exit 0 }}
            \\  [Console]::Out.WriteLine('That code was not accepted.')
            \\  exit 1
            \\}}
            \\if ($args.Count -ge 1 -and $args[0] -eq '--version') {{ [Console]::Out.WriteLine('2.1.283 (Claude Code)'); exit 0 }}
            \\while ([Console]::In.ReadLine() -ne $null) {{ }}
            \\
        , .{ marker, stand_in_link, stand_in_code });
        defer allocator.free(script);
        try bin.writeFile(std.testing.io, .{ .sub_path = "claude.ps1", .data = script });
        try bin.writeFile(std.testing.io, .{ .sub_path = "claude.cmd", .data = "@powershell -NoProfile -ExecutionPolicy Bypass -File \"%~dp0claude.ps1\" %*\r\n" });
        return;
    }
    const script = try std.fmt.allocPrint(allocator,
        \\#!/bin/sh
        \\marker='{s}'
        \\if [ "$1" = auth ] && [ "$2" = status ]; then
        \\  if [ -f "$marker" ]; then echo '{{"loggedIn":true,"apiProvider":"firstParty"}}'; exit 0; fi
        \\  echo '{{"loggedIn":false,"authMethod":"none","apiProvider":"firstParty"}}'
        \\  exit 1
        \\fi
        \\if [ "$1" = auth ] && [ "$2" = login ]; then
        \\  echo 'Opening browser to sign in...'
        \\  echo "If the browser didn't open, visit: {s}"
        \\  printf 'Paste code here if prompted > '
        \\  read code
        \\  if [ "$code" = '{s}' ]; then echo ok > "$marker"; echo 'Login successful.'; exit 0; fi
        \\  echo 'That code was not accepted.'
        \\  exit 1
        \\fi
        \\if [ "$1" = --version ]; then echo '2.1.283 (Claude Code)'; exit 0; fi
        \\while read l; do :; done
        \\
    , .{ marker, stand_in_link, stand_in_code });
    defer allocator.free(script);
    try bin.writeFile(std.testing.io, .{ .sub_path = "claude", .data = script });
    try bin.setFilePermissions(std.testing.io, "claude", @fromBackingInt(@intCast(0o755)), .{});
}

/// **A stand-in `agy`** in the scratch PATH, with the words of Antigravity CLI
/// 1.6.3 where no browser can start: `login --status` and `login`, which waits
/// for a code, both on stderr. Anything else idles on stdin.
fn writeAntigravityStandIn(fixture: *Fixture) !void {
    const marker = try std.fs.path.join(allocator, &.{ fixture.dir_path, "signed-in" });
    defer allocator.free(marker);
    var bin = try std.Io.Dir.cwd().openDir(std.testing.io, fixture.bin_path, .{});
    defer bin.close(std.testing.io);
    if (is_windows) {
        const script = try std.fmt.allocPrint(allocator,
            \\$marker = '{s}'
            \\if ($args.Count -ge 1 -and $args[0] -eq 'login') {{
            \\  if ($args.Count -ge 2 -and $args[1] -eq '--status') {{
            \\    if (Test-Path $marker) {{ exit 0 }}
            \\    [Console]::Error.WriteLine('Error: not signed in; run ''antigravity login'' to sign in'); exit 1
            \\  }}
            \\  [Console]::Error.WriteLine('Open this URL in a browser to sign in with Google:')
            \\  [Console]::Error.WriteLine('')
            \\  [Console]::Error.WriteLine('  {s}')
            \\  [Console]::Error.WriteLine('')
            \\  [Console]::Error.WriteLine('Paste the authorization code (or full callback URL) and press Enter:')
            \\  [Console]::Error.Flush()
            \\  $code = [Console]::In.ReadLine()
            \\  if ($code -eq '{s}') {{ Set-Content -Path $marker -Value 'ok'; exit 0 }}
            \\  [Console]::Error.WriteLine('Error: login cancelled: no authorization code was entered')
            \\  exit 1
            \\}}
            \\if ($args.Count -ge 1 -and $args[0] -eq '--version') {{ [Console]::Out.WriteLine('1.6.3'); exit 0 }}
            \\while ([Console]::In.ReadLine() -ne $null) {{ }}
            \\
        , .{ marker, stand_in_google_link, stand_in_code });
        defer allocator.free(script);
        try bin.writeFile(std.testing.io, .{ .sub_path = "agy.ps1", .data = script });
        try bin.writeFile(std.testing.io, .{ .sub_path = "agy.cmd", .data = "@powershell -NoProfile -ExecutionPolicy Bypass -File \"%~dp0agy.ps1\" %*\r\n" });
        return;
    }
    const script = try std.fmt.allocPrint(allocator,
        \\#!/bin/sh
        \\marker='{s}'
        \\if [ "$1" = login ]; then
        \\  if [ "$2" = --status ]; then
        \\    if [ -f "$marker" ]; then exit 0; fi
        \\    echo "Error: not signed in; run 'antigravity login' to sign in" >&2
        \\    exit 1
        \\  fi
        \\  printf 'Open this URL in a browser to sign in with Google:\n\n  %s\n\n' '{s}' >&2
        \\  echo 'Paste the authorization code (or full callback URL) and press Enter:' >&2
        \\  read code
        \\  if [ "$code" = '{s}' ]; then echo ok > "$marker"; exit 0; fi
        \\  echo 'Error: login cancelled: no authorization code was entered' >&2
        \\  exit 1
        \\fi
        \\if [ "$1" = --version ]; then echo 1.6.3; exit 0; fi
        \\while read l; do :; done
        \\
    , .{ marker, stand_in_google_link, stand_in_code });
    defer allocator.free(script);
    try bin.writeFile(std.testing.io, .{ .sub_path = "agy", .data = script });
    try bin.setFilePermissions(std.testing.io, "agy", @fromBackingInt(@intCast(0o755)), .{});
}

const stand_in_google_link = "https://accounts.google.com/o/oauth2/auth?client_id=zigame-stand-in&response_type=code&scope=openid";

fn openHarness(scale: f32) !Harness {
    var harness = try harness_mod.openShared(allocator, @intFromFloat(@round(column_width * scale)), @intFromFloat(@round(column_height * scale)));
    harness.scale = scale;
    return harness;
}

/// Press Tab until the keyboard is on a widget in the transcript — where the
/// live gate's keyboard was (the tour and the example chips are keyboard
/// stops in the list).
fn tabIntoTranscript(fixture: *Fixture, harness: *Harness) !void {
    var presses: usize = 0;
    while (presses < 40 and !fixture.pane.keyboard_in_transcript) : (presses += 1) {
        try harness.open();
        try harness.pressKey(.tab);
        fixture.draw();
        try harness.close();
        try harness.settle(fixture, 1);
    }
    if (!fixture.pane.keyboard_in_transcript) return error.KeyboardNeverInTranscript;
}

/// The pane as a PNG in `.zig-cache/ui-review/`, for a person to look at.
fn writeReview(harness: *Harness, name: []const u8) !void {
    const pixels = try harness.readback(allocator);
    defer allocator.free(pixels);
    var path: [96]u8 = undefined;
    try ui_dump.writeShot(allocator, .{ .width = harness.width, .height = harness.height, .pixels = pixels }, try std.fmt.bufPrint(&path, ".zig-cache/ui-review/{s}", .{name}));
}

/// The pane's frame, linted: no finding at all.
fn expectLintClean(fixture: *Fixture, harness: *Harness, label: []const u8) !void {
    var lint = try harness.lintUi(fixture, allocator);
    defer lint.findings.deinit();
    defer lint.dump.deinit();
    for (lint.findings.items) |finding| {
        std.debug.print("setup card ({s}) @{d}: {s}:{d} {s}: {s}\n", .{ label, harness.scale, finding.src_file, finding.src_line, @tagName(finding.rule), finding.message });
    }
    // Every sentence on the card is whole (`ui_lint.wordsCut`): its two
    // explanations were labels, and at 13 px the 560 px chat cut both with
    // "…" — a label that expands across its row is no lint rule's.
    var cut_words: usize = 0;
    for (lint.dump.frame.widgets) |*widget| {
        if (!widget.visible) continue;
        const cut = ui_lint.wordsCut(lint.dump.frame.widgets, widget);
        if (cut == 0) continue;
        std.debug.print("setup card ({s}) @{d}: \"{s}\" at {s}:{d} is cut by {d:.2} px\n", .{ label, harness.scale, widget.text[0..@min(widget.text.len, 60)], widget.src_file, widget.src_line, cut });
        cut_words += 1;
    }
    try expectEqual(@as(usize, 0), lint.findings.items.len + cut_words);
}

fn installFinished(fixture: *Fixture) bool {
    const card = fixture.console(.install) orelse return false;
    return card.handled_exit;
}

test "the setup card opens at its title, with Claude Code's Install in view" {
    // A chat opens at its end, and so did this card, taller than the chat: in a
    // window of 1280 x 720 its title and the first CLI's name were out of view.
    for (scales) |scale| {
        var harness = try openHarness(scale);
        defer harness.deinit();
        var fixture = try Fixture.create();
        defer fixture.destroy();
        try harness.settle(fixture, 12);
        // The chat goes back to its end by itself when it is there: not here.
        fixture.ctx.now += 5;
        try harness.settle(fixture, 6);
        const list = &fixture.pane.scroll_info;
        try expect(list.virtual_size.h > list.viewport.h + 20);
        if (fixture.pane.scroll.wrote != 0) {
            std.debug.print("@{d}: the card opens {d:.0} px under its title\n", .{ scale, fixture.pane.scroll.wrote });
            return error.TitleOutOfView;
        }
        try expect(try fixture.onScreen(&harness, chat_pane.setup_install_tags[claude_index]));
    }
}

test "arming Install keeps a scrolled-up chat where it is: Confirm install stays on screen and a second click installs" {
    for (scales) |scale| {
        var harness = try openHarness(scale);
        defer harness.deinit();
        var fixture = try Fixture.create();
        defer fixture.destroy();
        try harness.settle(fixture, 6);

        // The keyboard is in the transcript and the person scrolls up to the
        // card with the wheel — the live gate's state before the click.
        try tabIntoTranscript(fixture, &harness);
        try fixture.scrollTo(&harness, chat_pane.setup_install_tags[claude_index], 40);

        // Click Install with the mouse: it arms.
        try fixture.clickTag(&harness, chat_pane.setup_install_tags[claude_index]);
        try expect(fixture.pane.install_armed_until[claude_index] > fixture.ctx.now);
        try harness.settle(fixture, 6);
        if (!try fixture.onScreen(&harness, chat_pane.setup_install_tags[claude_index])) {
            std.debug.print("@{d}: arming Install scrolled Confirm install off screen\n", .{scale});
            return error.ConfirmScrolledAway;
        }
        try expectLintClean(fixture, &harness, "armed Install");

        // The second click runs it.
        try fixture.clickTag(&harness, chat_pane.setup_install_tags[claude_index]);
        const card = fixture.console(.install) orelse return error.NoInstallCard;
        try expect(std.mem.indexOf(u8, card.process.commandText(), "echo installed") != null);
        try fixture.waitFor(&harness, "the fake install to exit", installFinished);
    }
}

/// Install claude through the card (arm, confirm) and wait until it is done:
/// the fake install exited and whatever the pane asked afterwards answered.
fn installThroughCard(fixture: *Fixture, harness: *Harness) !void {
    try fixture.scrollTo(harness, chat_pane.setup_install_tags[claude_index], 40);
    try fixture.clickTag(harness, chat_pane.setup_install_tags[claude_index]);
    try fixture.clickTag(harness, chat_pane.setup_install_tags[claude_index]);
    try fixture.waitFor(harness, "the fake install to exit", installFinished);
    try fixture.waitFor(harness, "the check after the install", probeIdle);
    try harness.settle(fixture, 4);
}

fn probeIdle(fixture: *Fixture) bool {
    return fixture.pane.probe == null;
}

/// Whether the tagged widget was drawn last frame (on screen or not).
fn drawn(fixture: *Fixture, harness: *Harness, tag: []const u8) !bool {
    try harness.open();
    defer harness.close() catch {};
    defer fixture.draw();
    return dvui.tagGet(tag) != null;
}

/// The newest system note that contains `needle`, or null.
fn noteWith(fixture: *Fixture, needle: []const u8) ?[]const u8 {
    var found: ?[]const u8 = null;
    for (fixture.pane.convo.entries.items) |entry| switch (entry) {
        .system => |system| if (std.mem.indexOf(u8, system.text, needle) != null) {
            found = system.text;
        },
        else => {},
    };
    return found;
}

test "after Install finds the CLI, the card stays with Sign in and Check again, and the note names only buttons that are there" {
    // The live gate (22-chat-up.png): once `claude` was found the card went
    // (the CLI exists), the chat said "claude installed. Sign in, then Check
    // again." — and there was no Sign in and no Check again anywhere.
    for (scales) |scale| {
        var harness = try openHarness(scale);
        defer harness.deinit();
        harness.drawn = true;
        var fixture = try Fixture.create();
        defer fixture.destroy();
        try harness.settle(fixture, 6);
        // The installer "puts" claude in the scratch PATH; rediscovery finds it.
        try writeStandIn(fixture);
        try installThroughCard(fixture, &harness);
        try expect(fixture.agent.available());

        const note = noteWith(fixture, "installed") orelse return error.NoInstallNote;
        if (!try drawn(fixture, &harness, chat_pane.setup_sign_in_tags[claude_index])) {
            std.debug.print("@{d}: \"{s}\" — but the card has no Sign in\n", .{ scale, note });
            return error.NoSignInButton;
        }
        try expect(try drawn(fixture, &harness, chat_pane.setup_check_again_tag));
        try expect(std.mem.indexOf(u8, note, "Sign in") != null);
        // The CLI's own status was asked after the install, off the frame.
        try expectEqual(@as(?agent_mod.discover.SignInStatus, .signed_out), fixture.pane.sign_in_status[claude_index]);
        // Scrolled to, the row is on screen and the card lints clean.
        try fixture.scrollTo(&harness, chat_pane.setup_sign_in_tags[claude_index], 40);
        try expectLintClean(fixture, &harness, "installed, not signed in");
        try writeReview(&harness, if (scale == 1) "setup-installed-100.png" else "setup-installed-175.png");
    }
}

fn signInExited(fixture: *Fixture) bool {
    const card = fixture.console(.sign_in) orelse return false;
    return card.handled_exit;
}

/// The sign-in's output has reached the link line (or the child ended).
/// As if the sign-in had been running for `elapsed_ms`.
fn setElapsed(fixture: *Fixture, elapsed_ms: i64) void {
    const process = fixture.console(.sign_in).?.process;
    process.mutex.lockUncancelable(process.io);
    defer process.mutex.unlock(process.io);
    process.start_ms = std.Io.Timestamp.now(process.io, .awake).toMilliseconds() - elapsed_ms;
}

fn linkCaptured(fixture: *Fixture) bool {
    const card = fixture.console(.sign_in) orelse return false;
    if (card.process.snapshotStatus().status != .running) return true;
    const snapshot = card.process.lockLines();
    defer snapshot.unlock();
    for (0..snapshot.len()) |index| {
        if (std.mem.indexOf(u8, snapshot.get(index), "visit:") != null) return true;
    }
    return false;
}

/// **Where the whole link is drawn, readable**: the visible text block that
/// shows the link itself (not a console line that merely contains it — that
/// one is cut at the card's edge), wrapped within the message list's width
/// onto more than one line. Null when nothing shows it so. (dvui's capture
/// keeps a label's first 256 bytes, so the text is matched on its start.)
fn wholeLink(fixture: *Fixture, harness: *Harness) !?@import("ui_lint.zig").Rect {
    var lint = try harness.lintUi(fixture, allocator);
    defer lint.findings.deinit();
    defer lint.dump.deinit();
    var list: ?@import("ui_lint.zig").Rect = null;
    for (lint.dump.frame.widgets) |widget| {
        if (std.mem.eql(u8, widget.tag, chat_pane.messages_tag)) list = widget.physical;
    }
    const bounds = list orelse return null;
    const head = stand_in_link[0..200];
    for (lint.dump.frame.widgets) |widget| {
        if (!widget.visible or !std.mem.startsWith(u8, widget.text, head)) continue;
        const inside = widget.physical.x >= bounds.x and widget.physical.x + widget.physical.w <= bounds.x + bounds.w + 0.5;
        const wrapped = widget.physical.h > 2 * 13 * harness.scale;
        if (inside and wrapped) return widget.physical;
        std.debug.print("  the link is drawn but not readable: {d}x{d} at x {d} in a list {d} wide\n", .{ widget.physical.w, widget.physical.h, widget.physical.x, bounds.w });
    }
    return null;
}

test "a sign-in whose browser never opens: the whole link with Open and Copy link, and a code field that finishes it" {
    // The live gate (27-chat-bottom.png): `claude auth login` printed "If the
    // browser didn't open, visit: <url>" — cut at the card's width, unreadable
    // and uncopyable — then waited for "Paste code here if prompted >" on a
    // stdin the card had closed. A sign-in on a machine where no browser
    // opens (remote desktop, no default browser) could never finish.
    for (scales) |scale| {
        var harness = try openHarness(scale);
        defer harness.deinit();
        harness.drawn = true;
        var fixture = try Fixture.create();
        defer fixture.destroy();
        // Open link and Copy link reach this, never the desktop's browser or
        // clipboard.
        var recorder: chat_pane.LinkRecorder = .{};
        fixture.pane.link_recorder = &recorder;
        try harness.settle(fixture, 6);
        try writeStandIn(fixture);
        try installThroughCard(fixture, &harness);

        // Sign in: arm, confirm.
        try fixture.scrollTo(&harness, chat_pane.setup_sign_in_tags[claude_index], 40);
        try fixture.clickTag(&harness, chat_pane.setup_sign_in_tags[claude_index]);
        try fixture.clickTag(&harness, chat_pane.setup_sign_in_tags[claude_index]);
        _ = fixture.console(.sign_in) orelse return error.NoSignInCard;
        try fixture.waitFor(&harness, "the sign-in's link", linkCaptured);
        try harness.settle(fixture, 6);

        // The WHOLE link is on the card, where a person can read it.
        if (try wholeLink(fixture, &harness) == null) {
            std.debug.print("@{d}: the sign-in card does not show the whole link\n", .{scale});
            return error.LinkNotShown;
        }
        var link_buffer: [4096]u8 = undefined;
        try std.testing.expectEqualStrings(stand_in_link, fixture.console(.sign_in).?.process.linkText(&link_buffer));
        try expectLintClean(fixture, &harness, "sign-in waiting for a code");
        // The frame in which the seconds get wider keeps Stop whole too.
        for ([_]i64{ 10_040, 44_440, 100_040, 888_840 }) |elapsed_ms| {
            setElapsed(fixture, 1_140);
            try harness.settle(fixture, 3);
            setElapsed(fixture, elapsed_ms);
            try expectLintClean(fixture, &harness, "the seconds grew");
        }
        try writeReview(&harness, if (scale == 1) "setup-sign-in-code-100.png" else "setup-sign-in-code-175.png");

        // Copy link and Open link hand over the whole of it.
        try fixture.clickTag(&harness, chat_pane.console_copy_link_tag);
        try std.testing.expectEqualStrings(stand_in_link, recorder.copied());
        try fixture.clickTag(&harness, chat_pane.console_open_link_tag);
        try std.testing.expectEqualStrings(stand_in_link, recorder.opened());

        // The code the browser showed goes into the field; Enter sends it.
        try fixture.clickTag(&harness, chat_pane.console_code_tag);
        try harness.open();
        try harness.typeText(stand_in_code);
        fixture.draw();
        try harness.close();
        try harness.settle(fixture, 1);
        try harness.open();
        try harness.pressKey(.enter);
        fixture.draw();
        try harness.close();
        try fixture.waitFor(&harness, "the sign-in to finish", signInExited);
        try fixture.waitFor(&harness, "the status after the sign-in", probeIdle);
        try harness.settle(fixture, 4);

        const card = fixture.console(.sign_in).?;
        const info = card.process.snapshotStatus();
        try expectEqual(@as(?i32, 0), info.exit_code);
        try expectEqual(@as(?agent_mod.discover.SignInStatus, .signed_in), fixture.pane.sign_in_status[claude_index]);
        try expect(noteWith(fixture, "Signed in. Click Check again.") != null);
        // The row says so, and Check again is still there to press.
        try expect(!try drawn(fixture, &harness, chat_pane.setup_sign_in_tags[claude_index]));
        try expect(try drawn(fixture, &harness, chat_pane.setup_check_again_tag));
        try fixture.scrollTo(&harness, chat_pane.setup_check_again_tag, 40);
        try expectLintClean(fixture, &harness, "signed in");

        // Check again: the CLI says it is signed in, so the card goes and the
        // agent starts.
        try fixture.clickTag(&harness, chat_pane.setup_check_again_tag);
        try fixture.waitFor(&harness, "Check again's status check", probeIdle);
        try harness.settle(fixture, 4);
        try expect(!fixture.pane.setup_open);
        try expect(!try drawn(fixture, &harness, chat_pane.setup_check_again_tag));
        try expect(fixture.agent.isRunning());
    }
}

fn googleLinkCaptured(fixture: *Fixture) bool {
    const card = fixture.console(.sign_in) orelse return false;
    if (card.process.snapshotStatus().status != .running) return true;
    var buffer: [512]u8 = undefined;
    return card.process.linkText(&buffer).len > 0;
}

test "Antigravity CLI is installed, signed in with the browser's code and started from the card alone" {
    for (scales) |scale| {
        var harness = try openHarness(scale);
        defer harness.deinit();
        harness.drawn = true;
        var fixture = try Fixture.create();
        defer fixture.destroy();
        try fixture.agent.switchProvider(.antigravity);
        var recorder: chat_pane.LinkRecorder = .{};
        fixture.pane.link_recorder = &recorder;
        try harness.settle(fixture, 6);
        const install = chat_pane.setup_install_tags[antigravity_index];
        const sign_in = chat_pane.setup_sign_in_tags[antigravity_index];
        try fixture.scrollTo(&harness, install, 60);
        try writeReview(&harness, if (scale == 1) "setup-antigravity-100.png" else "setup-antigravity-175.png");

        // Its installer needs no npm: the second click runs it at once.
        try writeAntigravityStandIn(fixture);
        try fixture.clickTag(&harness, install);
        try expectLintClean(fixture, &harness, "armed Antigravity install");
        try fixture.clickTag(&harness, install);
        try expect(noteWith(fixture, "looking for npm") == null);
        try fixture.waitFor(&harness, "the fake install to exit", installFinished);
        try fixture.waitFor(&harness, "the check after the install", probeIdle);
        try harness.settle(fixture, 4);
        try expect(noteWith(fixture, "Antigravity CLI installed.") != null);
        try expectEqual(@as(?agent_mod.discover.SignInStatus, .signed_out), fixture.pane.sign_in_status[antigravity_index]);

        try fixture.scrollTo(&harness, sign_in, 60);
        try fixture.clickTag(&harness, sign_in);
        try fixture.clickTag(&harness, sign_in);
        const card = fixture.console(.sign_in) orelse return error.NoSignInCard;
        try expect(std.mem.indexOf(u8, card.process.commandText(), "agy login") != null);
        try fixture.waitFor(&harness, "the sign-in's link", googleLinkCaptured);
        try harness.settle(fixture, 6);
        try fixture.clickTag(&harness, chat_pane.console_open_link_tag);
        try std.testing.expectEqualStrings(stand_in_google_link, recorder.opened());
        try expectLintClean(fixture, &harness, "Antigravity's sign-in waiting for a code");

        try fixture.clickTag(&harness, chat_pane.console_code_tag);
        try harness.open();
        try harness.typeText(stand_in_code);
        fixture.draw();
        try harness.close();
        try harness.settle(fixture, 1);
        try fixture.clickTag(&harness, chat_pane.console_send_tag);
        try fixture.waitFor(&harness, "the sign-in to finish", signInExited);
        try fixture.waitFor(&harness, "the status after the sign-in", probeIdle);
        try harness.settle(fixture, 4);
        try expectEqual(@as(?agent_mod.discover.SignInStatus, .signed_in), fixture.pane.sign_in_status[antigravity_index]);
        try expect(noteWith(fixture, "Signed in. Click Check again.") != null);

        try fixture.scrollTo(&harness, chat_pane.setup_check_again_tag, 60);
        try fixture.clickTag(&harness, chat_pane.setup_check_again_tag);
        try fixture.waitFor(&harness, "Check again's status check", probeIdle);
        try harness.settle(fixture, 4);
        try expect(!fixture.pane.setup_open);
        try expect(fixture.agent.isRunning());
    }
}

/// Pixels that differ between two readbacks OUTSIDE `keep` (physical), past a
/// small tolerance per channel.
fn differOutside(before: []const u8, after: []const u8, width: u32, keep: dvui.Rect.Physical) usize {
    var count: usize = 0;
    const pixels = before.len / 4;
    for (0..pixels) |index| {
        const x: f32 = @floatFromInt(index % width);
        const y: f32 = @floatFromInt(index / width);
        if (x >= keep.x and x < keep.x + keep.w and y >= keep.y and y < keep.y + keep.h) continue;
        for (0..4) |channel| {
            const left: i32 = before[index * 4 + channel];
            const right: i32 = after[index * 4 + channel];
            if (@abs(left - right) > 8) {
                count += 1;
                break;
            }
        }
    }
    return count;
}

test "the keyboard's focus ring stays inside the list: a focused button scrolled out of view rings nothing over the header" {
    // The live gate (14-install-progress.png, 28-card-check.png,
    // 29-check-visible.png): a blue rectangle floating over the pane's
    // header — the ring of a setup-card button that had scrolled out of the
    // chat, drawn with the whole window as its clip.
    for (scales) |scale| {
        var harness = try openHarness(scale);
        defer harness.deinit();
        harness.drawn = true;
        harness.fixed_clock = true;
        var fixture = try Fixture.create();
        defer fixture.destroy();
        fixture.ring = true;
        // A conversation long enough to scroll the card well out of view.
        for (0..12) |_| try fixture.pane.convo.appendSystem("a note from earlier in the conversation, long enough to take a line of its own");
        try harness.settle(fixture, 6);

        // The keyboard onto the setup card's Install (Tab, as a person does).
        const install = chat_pane.setup_install_tags[claude_index];
        var presses: usize = 0;
        while (presses < 40) : (presses += 1) {
            try harness.open();
            const on_install = if (dvui.tagGet(install)) |found| dvui.focusedWidgetId() == found.id else false;
            if (on_install) {
                fixture.draw();
                try harness.close();
                break;
            }
            try harness.pressKey(.tab);
            fixture.draw();
            try harness.close();
            try harness.settle(fixture, 1);
        } else return error.NeverFocusedInstall;

        // Scroll the list down with the wheel (which leaves the keyboard where
        // it is) until Install is above the visible region.
        var notches: usize = 0;
        while (notches < 40) : (notches += 1) {
            try harness.open();
            const list = dvui.tagGet(chat_pane.messages_tag) orelse return error.NoList;
            const found = dvui.tagGet(install) orelse return error.NoInstall;
            if (found.rect.y + found.rect.h < list.rect.y) {
                fixture.draw();
                try harness.close();
                break;
            }
            try harness.moveTo(list.rect.x + 3, list.rect.center().y);
            try harness.wheel(-30);
            fixture.draw();
            try harness.close();
            try harness.settle(fixture, 2);
        } else return error.NeverScrolledOut;
        try harness.settle(fixture, 4);

        // The same frame with the keyboard on Install, and with it nowhere.
        var list_rect: dvui.Rect.Physical = .{};
        try harness.open();
        list_rect = (dvui.tagGet(chat_pane.messages_tag) orelse return error.NoList).rect;
        fixture.draw();
        try harness.close();
        const focused = try harness.readback(allocator);
        defer allocator.free(focused);
        try harness.open();
        dvui.focusWidget(null, null, null);
        fixture.draw();
        try harness.close();
        try harness.settle(fixture, 3);
        const unfocused = try harness.readback(allocator);
        defer allocator.free(unfocused);

        const outside = differOutside(focused, unfocused, harness.width, list_rect);
        if (outside > 0) {
            std.debug.print("@{d}: the ring of a button scrolled out of the list changed {d} pixels outside it\n", .{ scale, outside });
            try writeReview(&harness, "focus-ring-outside.png");
            return error.RingOutsideItsScrollArea;
        }
    }
}

/// Whether any widget of one frame shows `needle`: the whole text when
/// `whole`, else anywhere in it. Off screen counts: the card is taller than
/// the column.
fn showsText(fixture: *Fixture, harness: *Harness, needle: []const u8, whole: bool) !bool {
    var lint = try harness.lintUi(fixture, allocator);
    defer lint.findings.deinit();
    defer lint.dump.deinit();
    for (lint.dump.frame.widgets) |widget| {
        if (whole and std.mem.eql(u8, widget.text, needle)) return true;
        if (!whole and std.mem.indexOf(u8, widget.text, needle) != null) return true;
    }
    return false;
}

test "the setup card names each CLI as the header does, and says what account it needs and what the work spends" {
    // The first-hour walk (2026-12-05, F5): the rows read "claude" and
    // "codex" under a header whose pills say "Claude" and "Codex", and
    // nothing said a newcomer needs an account, or that the agent's work is
    // paid from their plan or their API credits. Which account, as each maker
    // has it: a free Claude account is not enough, a free ChatGPT one is, and
    // Gemini CLI takes no personal Google account.
    for (scales) |scale| {
        var harness = try openHarness(scale);
        defer harness.deinit();
        var fixture = try Fixture.create();
        defer fixture.destroy();
        try harness.settle(fixture, 6);
        for ([_][]const u8{ "Claude Code", "Codex", "Gemini CLI", "Antigravity CLI" }) |name| {
            if (!try showsText(fixture, &harness, name, true)) {
                std.debug.print("@{d}: the card has no row named \"{s}\"\n", .{ scale, name });
                return error.NameNotShown;
            }
        }
        for ([_][]const u8{ "claude", "codex" }) |name| try expect(!try showsText(fixture, &harness, name, true));
        for ([_][]const u8{ "Needs a paid Claude plan or an Anthropic API key", "Works with a ChatGPT account, a free one too", "your plan or API credits", "Needs a paid Gemini API key", "Google closed it to personal accounts", "Works with a personal Google account, a free one too" }) |needle| {
            if (!try showsText(fixture, &harness, needle, false)) {
                std.debug.print("@{d}: the card does not say \"{s}\"\n", .{ scale, needle });
                return error.AccountNotSaid;
            }
        }
        try expectLintClean(fixture, &harness, "names and accounts");
    }
}

test "the setup card says when the agy on this computer is another program" {
    for (scales) |scale| {
        var harness = try openHarness(scale);
        defer harness.deinit();
        var fixture = try Fixture.create();
        defer fixture.destroy();
        const found = &fixture.agent.discoveries[@backingInt(agent_mod.Provider.antigravity)];
        const needle = "Another program is called agy here";
        try harness.settle(fixture, 6);
        try expect(!try showsText(fixture, &harness, needle, false));
        found.other_program = try allocator.dupe(u8, "/opt/some-editor/bin/agy");
        try harness.settle(fixture, 6);
        try expect(try showsText(fixture, &harness, needle, false));
        try expectLintClean(fixture, &harness, "another agy");
    }
}

test "what each Install runs is said whole before the click that runs it" {
    // The narrowest chat, too: the longest command is wider than that.
    for (scales) |scale| for ([_]f32{ column_width, Shell.chat_min_width }) |width| {
        // Tall enough to show every row at once.
        var harness = try harness_mod.openShared(allocator, @intFromFloat(@round(width * scale)), @intFromFloat(@round(1500 * scale)));
        defer harness.deinit();
        harness.scale = scale;
        var fixture = try Fixture.create();
        defer fixture.destroy();
        // The real commands' words. ⚠ Armed by hand: with the fake install off
        // a click on one of these buttons would run its installer.
        fixture.pane.force_fake_install = false;
        for (&fixture.pane.install_armed_until) |*until| until.* = fixture.ctx.now + chat_pane.confirm_window_seconds;
        try harness.settle(fixture, 6);
        for (agent_mod.api.offered_providers) |provider| {
            var buffer: [192]u8 = undefined;
            const line = try std.fmt.bufPrint(&buffer, "This runs `{s}` on your machine.", .{agent_mod.discover.installHint(provider)});
            errdefer std.debug.print("{d} px @{d}: not on the card: {s}\n", .{ width, scale, line });
            try expect(try showsText(fixture, &harness, line, true));
        }
        try expectLintClean(fixture, &harness, if (width == column_width) "every Install armed" else "every Install armed, narrow");
    };
}

test "while a found CLI is not signed in, the strip under the chat leaves Sign in to the card, and the setup notes are not below the example chips" {
    // The first-hour walk (2026-12-05, F6 and F7, `13-signin.png`): the card said
    // Sign in while the strip under the chat said "Agent not running" with a
    // Restart agent button, which only fails again; and the example chips sat
    // between the card and the notes it wrote ("claude is not signed in
    // yet…", the sign-in's own console card).
    const prompts_mod = @import("../project/prompts.zig");
    const prompt_chips = @import("prompt_chips.zig");
    for (scales) |scale| {
        var harness = try openHarness(scale);
        defer harness.deinit();
        var fixture = try Fixture.create();
        defer fixture.destroy();
        fixture.pane.example_prompts = try prompts_mod.parse(allocator, "{\"prompts\":[\"Make the enemies walk faster\"]}");
        try harness.settle(fixture, 6);
        try writeStandIn(fixture);
        try installThroughCard(fixture, &harness);
        try expect(fixture.agent.available());
        try expectEqual(@as(?agent_mod.discover.SignInStatus, .signed_out), fixture.pane.sign_in_status[claude_index]);

        if (try showsText(fixture, &harness, "Restart agent", true)) {
            std.debug.print("@{d}: the strip offers Restart agent beside the card's Sign in\n", .{scale});
            return error.RestartCompetes;
        }
        try expect(try showsText(fixture, &harness, "Sign in on the card above to start the agent", true));
        // The notes follow the card: the chips, which fill a composer the
        // strip has taken the place of, are not drawn between them.
        if (try drawn(fixture, &harness, prompt_chips.group_tag)) {
            std.debug.print("@{d}: the example chips sit between the setup card and its notes\n", .{scale});
            return error.ChipsAboveNotes;
        }
        try expectLintClean(fixture, &harness, "found, not signed in");
    }
}
