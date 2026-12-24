//! **Signing the agent in again**, through the real chat
//! pane at 1.0 and 1.75 over a stand-in `claude` that answers as Claude Code 2.1.332
//! does — no paid turn, no network, no browser. Each test is a person's, from the Mac session on
//! the 1.0 candidate (2026-12-05): the installed Claude Code's login had expired, the first turn
//! failed at once ("Failed to authenticate: OAuth session expired and could not be refreshed"),
//! and "How do I authenticate to claude on zigame? I dont see a button" — then "we should be able
//! to offer re-auth in zigame if needed":
//!
//! - as the agent starts, its own status command is asked (never a model call): signed out, the
//!   setup card's Sign in is up before the person types;
//! - `/login` signs it in again on purpose, without an error first;
//! - a sign-in failure mid-session offers Sign in and Check again — on the card's row too, even
//!   though the expired login's status still said "signed in" — and signing in clears them.
const std = @import("std");
const builtin = @import("builtin");
const dvui = @import("dvui");
const agent_mod = @import("../agent/agent.zig");
const session_mod = @import("agent_session.zig");
const ops = @import("../ops/ops.zig");
const chat_pane = @import("chat_pane.zig");
const conversation = @import("conversation.zig");
const mentions = @import("mentions.zig");
const Context = @import("context.zig").Context;
const harness_mod = @import("pane_test_harness.zig");
const Patience = @import("../harness/patience.zig").Patience;
const ui_lint = @import("ui_lint.zig");

const ChatPane = chat_pane.ChatPane;
const AgentSession = session_mod.AgentSession;
const Harness = harness_mod.Harness;
const SignInStatus = agent_mod.discover.SignInStatus;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const is_windows = builtin.os.tag == .windows;

const scales = [_]f32{ 1, 1.75 };
const column_width: f32 = 560;
const column_height: f32 = 760;
const claude_index = @backingInt(agent_mod.Provider.claude);

/// What the stand-in's `auth status --json` prints, signed in (an expired
/// login too: its credentials are still on disk) and signed out — the
/// latter exits 1, as 2.1.332 does.
const status_in =
    \\{"loggedIn":true,"authMethod":"claude.ai","apiProvider":"firstParty"}
;
const status_out =
    \\{"loggedIn":false,"authMethod":"none","apiProvider":"firstParty"}
;
const init_line =
    \\{"type":"system","subtype":"init","session_id":"reauth-session","model":"fake-model","mcp_servers":[{"name":"zigame","status":"connected"}],"tools":["Read","mcp__zigame__spawn"]}
;
/// A person's Mac, Claude Code 2.1.295, an expired login (c8e0cb30).
const expired_text = "Failed to authenticate: OAuth session expired and could not be refreshed";
const expired_result =
    \\{"type":"result","subtype":"success","is_error":true,"result":"Failed to authenticate: OAuth session expired and could not be refreshed","num_turns":1,"total_cost_usd":0,"duration_ms":100,"session_id":"reauth-session"}
;
const signed_out_result =
    \\{"type":"result","subtype":"success","is_error":true,"result":"Not logged in - Please run /login","num_turns":1,"total_cost_usd":0,"duration_ms":100,"session_id":"reauth-session"}
;
const done_result =
    \\{"type":"result","subtype":"success","is_error":false,"result":"Done.","num_turns":1,"total_cost_usd":0.01,"duration_ms":900,"session_id":"reauth-session"}
;

/// Where the stand-in keeps its sign-in: no file is signed out, `in` signed
/// in, `expired` a login whose status still says signed in but whose turns
/// fail, `garbage` a status that is not one.
const State = enum { out, in, expired, garbage };

/// A live chat pane over an `AgentSession` whose only CLI is the stand-in in
/// a scratch PATH (`AgentSession.discovery_env`).
const Fixture = struct {
    tmp: std.testing.TmpDir,
    dir_path: []u8,
    bin_path: []u8,
    state_path: []u8,
    session: *ops.Session,
    agent: *AgentSession,
    pane: ChatPane,
    ctx: Context = .{ .window = undefined, .now = 1, .dt = 0.016, .settle_pass = true, .text_input_active = false, .fps = 60, .frame_ms = 16 },

    /// Heap-allocated: the pane keeps pointers into it.
    fn create(state: State) !*Fixture {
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
        const state_path = try std.fs.path.join(allocator, &.{ dir_path, "state" });
        errdefer allocator.free(state_path);
        try std.Io.Dir.cwd().createDirPath(std.testing.io, bin_path);
        try writeStandIn(bin_path, state_path);
        const root = try std.fs.path.join(allocator, &.{ dir_path, "game" });
        defer allocator.free(root);
        var project = try ops.Project.createWithOptions(allocator, root, "empty", "Reauth", .{ .git = true });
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
        agent.discovery_env = .{ .path = bin_path };
        try agent.rediscover();
        if (!agent.available()) return error.StandInNotFound;
        try agent.setMcpUrl("http://127.0.0.1:1/mcp");
        self.* = .{
            .tmp = tmp,
            .dir_path = dir_path,
            .bin_path = bin_path,
            .state_path = state_path,
            .session = session,
            .agent = agent,
            .pane = ChatPane.initLive(allocator, session, agent),
        };
        // What the editor's shell does (`Shell.init`).
        self.pane.check_sign_in_at_start = true;
        try self.setState(state);
        return self;
    }

    fn destroy(self: *Fixture) void {
        self.pane.deinit();
        self.agent.destroy();
        self.session.deinit();
        allocator.free(self.state_path);
        allocator.free(self.bin_path);
        allocator.free(self.dir_path);
        self.tmp.cleanup();
        allocator.destroy(self);
    }

    fn setState(self: *Fixture, state: State) !void {
        if (state == .out) {
            std.Io.Dir.cwd().deleteFile(std.testing.io, self.state_path) catch |err| switch (err) {
                error.FileNotFound => {},
                else => return err,
            };
            return;
        }
        try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = self.state_path, .data = @tagName(state) });
    }

    pub fn draw(self: *Fixture) void {
        self.pane.pumpAgent();
        self.pane.draw(&self.ctx);
    }

    /// Draw frames until `ready` says so, however long the stand-in takes;
    /// each minute it is still waiting it names `what`.
    fn waitFor(self: *Fixture, harness: *Harness, what: []const u8, comptime ready: fn (*Fixture) bool) !void {
        var patience: Patience = .start(std.testing.io, what);
        while (true) {
            try harness.settle(self, 1);
            if (ready(self)) return;
            if (patience.due()) std.debug.print("  at scale {d}\n", .{harness.scale});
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

    /// Type `text` into the composer and press Enter — how a person sends.
    fn send(self: *Fixture, harness: *Harness, text: []const u8) !void {
        try self.clickTag(harness, chat_pane.composer_tag);
        try harness.open();
        try harness.typeText(text);
        self.draw();
        try harness.close();
        try harness.settle(self, 1);
        try harness.open();
        try harness.pressKey(.enter);
        self.draw();
        try harness.close();
        try harness.settle(self, 2);
    }

    /// Whether the tagged widget was drawn last frame (on screen or not).
    fn drawn(self: *Fixture, harness: *Harness, tag: []const u8) !bool {
        try harness.open();
        defer harness.close() catch {};
        defer self.draw();
        return dvui.tagGet(tag) != null;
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
    /// screen (`setup_card_tests.zig` does the same).
    fn reveal(self: *Fixture, harness: *Harness, tag: []const u8) !void {
        var notches: usize = 0;
        while (notches < 40) : (notches += 1) {
            if (try self.onScreen(harness, tag)) return;
            try harness.open();
            var ticks: f32 = 30;
            if (dvui.tagGet(chat_pane.messages_tag)) |list| {
                // In the list's own left padding, off any console card.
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

    /// The newest system note that contains `needle`, or null.
    fn noteWith(self: *const Fixture, needle: []const u8) ?[]const u8 {
        var found: ?[]const u8 = null;
        for (self.pane.convo.entries.items) |entry| switch (entry) {
            .system => |system| if (std.mem.indexOf(u8, system.text, needle) != null) {
                found = system.text;
            },
            else => {},
        };
        return found;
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

    /// Where the chip that says `label` is drawn, as its tag.
    fn chipTag(self: *const Fixture, label: []const u8) ?[]const u8 {
        for (self.pane.suggestions.slice(), 0..) |chip, index| {
            if (std.mem.eql(u8, chip.label(), label)) return ChatPane.suggestion_tags[index];
        }
        return null;
    }

    fn hasChip(self: *const Fixture, label: []const u8) bool {
        return self.chipTag(label) != null;
    }

    fn printChips(self: *const Fixture, scale: f32, when: []const u8) void {
        std.debug.print("@{d}: {s} the chips are:", .{ scale, when });
        for (self.pane.suggestions.slice()) |chip| std.debug.print(" \"{s}\"", .{chip.label()});
        std.debug.print("\n", .{});
    }
};

/// **The stand-in `claude`**: `auth status --json` from the state file (signed
/// out exits 1), `auth login` completes at once (the browser's own callback)
/// and leaves it signed in, and its spawn prints `init`, then answers each
/// turn from the state: done when signed in, the expired login's own words
/// when expired, "Not logged in" when signed out.
fn writeStandIn(bin_path: []const u8, state_path: []const u8) !void {
    var bin = try std.Io.Dir.cwd().openDir(std.testing.io, bin_path, .{});
    defer bin.close(std.testing.io);
    if (is_windows) {
        const script = try std.fmt.allocPrint(allocator,
            \\$state = '{s}'
            \\function Read-State {{ if (Test-Path $state) {{ (Get-Content -Raw $state).Trim() }} else {{ '' }} }}
            \\$s = Read-State
            \\if ($args.Count -ge 2 -and $args[0] -eq 'auth' -and $args[1] -eq 'status') {{
            \\  if ($s -eq 'in' -or $s -eq 'expired') {{ [Console]::Out.WriteLine('{s}'); exit 0 }}
            \\  if ($s -eq 'garbage') {{ [Console]::Out.WriteLine('error: the status went wrong'); exit 1 }}
            \\  [Console]::Out.WriteLine('{s}'); exit 1
            \\}}
            \\if ($args.Count -ge 2 -and $args[0] -eq 'auth' -and $args[1] -eq 'login') {{
            \\  [Console]::Out.WriteLine('Opening browser to sign in...')
            \\  Set-Content -Path $state -Value 'in' -NoNewline
            \\  [Console]::Out.WriteLine('Login successful.')
            \\  exit 0
            \\}}
            \\if ($args.Count -ge 1 -and $args[0] -eq '--version') {{ [Console]::Out.WriteLine('2.1.332 (Claude Code)'); exit 0 }}
            \\[Console]::Out.WriteLine('{s}'); [Console]::Out.Flush()
            \\while (($l = [Console]::In.ReadLine()) -ne $null) {{
            \\  if ($l.Contains('zigame-startup-')) {{ continue }}
            \\  $s = Read-State
            \\  if ($s -eq 'in') {{ [Console]::Out.WriteLine('{s}') }} elseif ($s -eq 'expired') {{ [Console]::Out.WriteLine('{s}') }} else {{ [Console]::Out.WriteLine('{s}') }}
            \\  [Console]::Out.Flush()
            \\}}
            \\
        , .{ state_path, status_in, status_out, init_line, done_result, expired_result, signed_out_result });
        defer allocator.free(script);
        try bin.writeFile(std.testing.io, .{ .sub_path = "claude.ps1", .data = script });
        try bin.writeFile(std.testing.io, .{ .sub_path = "claude.cmd", .data = "@powershell -NoProfile -ExecutionPolicy Bypass -File \"%~dp0claude.ps1\" %*\r\n" });
        return;
    }
    const script = try std.fmt.allocPrint(allocator,
        \\#!/bin/sh
        \\state='{s}'
        \\s=$(cat "$state" 2>/dev/null)
        \\if [ "$1" = auth ] && [ "$2" = status ]; then
        \\  case "$s" in
        \\    in|expired) echo '{s}'; exit 0;;
        \\    garbage) echo 'error: the status went wrong'; exit 1;;
        \\    *) echo '{s}'; exit 1;;
        \\  esac
        \\fi
        \\if [ "$1" = auth ] && [ "$2" = login ]; then
        \\  echo 'Opening browser to sign in...'
        \\  printf in > "$state"
        \\  echo 'Login successful.'
        \\  exit 0
        \\fi
        \\if [ "$1" = --version ]; then echo '2.1.332 (Claude Code)'; exit 0; fi
        \\echo '{s}'
        \\while read l; do
        \\  case "$l" in *zigame-startup-*) continue;; esac
        \\  s=$(cat "$state" 2>/dev/null)
        \\  case "$s" in
        \\    in) echo '{s}';;
        \\    expired) echo '{s}';;
        \\    *) echo '{s}';;
        \\  esac
        \\done
        \\
    , .{ state_path, status_in, status_out, init_line, done_result, expired_result, signed_out_result });
    defer allocator.free(script);
    try bin.writeFile(std.testing.io, .{ .sub_path = "claude", .data = script });
    try bin.setFilePermissions(std.testing.io, "claude", @fromBackingInt(@intCast(0o755)), .{});
}

fn openHarness(scale: f32) !Harness {
    var harness = try harness_mod.openShared(allocator, @intFromFloat(@round(column_width * scale)), @intFromFloat(@round(column_height * scale)));
    harness.scale = scale;
    return harness;
}

/// The pane's frame, linted: no finding at all.
fn expectLintClean(fixture: *Fixture, harness: *Harness, label: []const u8) !void {
    try harness.open();
    try harness.moveTo(1, 1);
    fixture.draw();
    try harness.close();
    try harness.settle(fixture, 3);
    var lint = try harness.lintUi(fixture, allocator);
    defer lint.findings.deinit();
    defer lint.dump.deinit();
    for (lint.findings.items) |finding| {
        std.debug.print("reauth ({s}) @{d}: {s}:{d} {s}: {s}\n", .{ label, harness.scale, finding.src_file, finding.src_line, @tagName(finding.rule), finding.message });
    }
    // Every sentence whole (`ui_lint.wordsCut`), as the setup card's tests ask.
    var cut_words: usize = 0;
    for (lint.dump.frame.widgets) |*widget| {
        if (!widget.visible) continue;
        const cut = ui_lint.wordsCut(lint.dump.frame.widgets, widget);
        if (cut == 0) continue;
        std.debug.print("reauth ({s}) @{d}: \"{s}\" at {s}:{d} is cut by {d:.2} px\n", .{ label, harness.scale, widget.text[0..@min(widget.text.len, 60)], widget.src_file, widget.src_line, cut });
        cut_words += 1;
    }
    try expectEqual(@as(usize, 0), lint.findings.items.len + cut_words);
}

/// The status asked at the agent's latest start has answered.
fn startAnswered(fixture: *Fixture) bool {
    return fixture.pane.probe == null and fixture.pane.sign_in_checked_spawns == fixture.agent.spawns and
        fixture.pane.sign_in_status[claude_index] != null;
}

fn probeIdle(fixture: *Fixture) bool {
    return fixture.pane.probe == null;
}

fn isReady(fixture: *Fixture) bool {
    return fixture.agent.status == .ready;
}

fn turnEnded(fixture: *Fixture) bool {
    return !fixture.pane.busy and fixture.pane.turn >= 1;
}

fn signInExited(fixture: *Fixture) bool {
    const card = fixture.console(.sign_in) orelse return false;
    return card.handled_exit;
}

test "as the agent starts, a CLI whose own status says signed out brings up the setup card's Sign in before the person types" {
    for (scales) |scale| {
        var harness = try openHarness(scale);
        defer harness.deinit();
        var fixture = try Fixture.create(.out);
        defer fixture.destroy();
        try fixture.agent.spawn();
        try fixture.waitFor(&harness, "the status asked at the start", startAnswered);
        try harness.settle(fixture, 4);

        try expectEqual(@as(?SignInStatus, .signed_out), fixture.pane.sign_in_status[claude_index]);
        try expect(fixture.pane.setupCardShown());
        try expect(fixture.noteWith("Claude Code is not signed in: press Sign in on the card above") != null);
        if (!try fixture.drawn(&harness, chat_pane.setup_sign_in_tags[claude_index])) {
            std.debug.print("@{d}: signed out at the start, but the card has no Sign in\n", .{scale});
            return error.NoSignInButton;
        }
        try expect(try fixture.drawn(&harness, chat_pane.setup_check_again_tag));
        // A hint, not a gate: the CLI still runs and the composer is there.
        try expect(fixture.agent.isRunning());
        try expect(try fixture.drawn(&harness, chat_pane.composer_tag));
        try fixture.reveal(&harness, chat_pane.setup_sign_in_tags[claude_index]);
        try expectLintClean(fixture, &harness, "signed out at the start");
    }
}

test "as the agent starts, a status that says signed in, or cannot say, changes nothing" {
    var harness = try openHarness(1);
    defer harness.deinit();
    for ([_]State{ .in, .garbage }) |state| {
        var fixture = try Fixture.create(state);
        defer fixture.destroy();
        try fixture.agent.spawn();
        try fixture.waitFor(&harness, "the status asked at the start", startAnswered);
        try harness.settle(fixture, 4);
        try expectEqual(@as(?SignInStatus, if (state == .in) .signed_in else .unknown), fixture.pane.sign_in_status[claude_index]);
        try expect(!fixture.pane.setupCardShown());
        try expect(fixture.noteWith("not signed in") == null);
        try expect(!try fixture.drawn(&harness, chat_pane.setup_sign_in_tags[claude_index]));
        // Asked once per start: a frame later nothing is asked again.
        try harness.settle(fixture, 4);
        try expect(fixture.pane.probe == null);
    }
}

test "/login and /signin are the sign-in, listed in the / popup" {
    try expect(mentions.parseCommand("/login").? == .login);
    try expect(mentions.parseCommand("/signin").? == .login);
    var out: [mentions.max_candidates]mentions.Candidate = undefined;
    const shown = mentions.commandCandidates("log", &out);
    try expect(shown >= 1);
    try std.testing.expectEqualStrings("login", out[0].name);
}

test "/login signs the agent in again on purpose: its own sign-in in a console card, and Check again starts it on the new one" {
    for (scales) |scale| {
        var harness = try openHarness(scale);
        defer harness.deinit();
        // Signed in and running — the person wants to sign in again anyway
        // (another account, or a login they know has run out).
        var fixture = try Fixture.create(.in);
        defer fixture.destroy();
        try fixture.agent.spawn();
        try fixture.waitFor(&harness, "the stand-in's init", isReady);
        try fixture.waitFor(&harness, "the status asked at the start", startAnswered);
        try expect(!fixture.pane.setupCardShown());
        try fixture.setState(.out);

        try fixture.send(&harness, "/login");
        const card = fixture.console(.sign_in) orelse {
            std.debug.print("@{d}: /login started no sign-in\n", .{scale});
            return error.NoSignInCard;
        };
        try expect(std.mem.indexOf(u8, card.process.commandText(), "auth login") != null);
        try expect(fixture.pane.setupCardShown());
        try fixture.waitFor(&harness, "the sign-in to finish", signInExited);
        try fixture.waitFor(&harness, "the status after the sign-in", probeIdle);
        try harness.settle(fixture, 4);
        try expectEqual(@as(?SignInStatus, .signed_in), fixture.pane.sign_in_status[claude_index]);
        try expect(fixture.noteWith("Signed in. Click Check again.") != null);
        try fixture.reveal(&harness, chat_pane.setup_check_again_tag);
        try expectLintClean(fixture, &harness, "signed in again, before Check again");

        // Check again: the card goes and the CLI starts again, on the new sign-in.
        const spawns = fixture.agent.spawns;
        try fixture.clickTag(&harness, chat_pane.setup_check_again_tag);
        try fixture.waitFor(&harness, "Check again's status check", probeIdle);
        try harness.settle(fixture, 4);
        try expect(!fixture.pane.setupCardShown());
        try expectEqual(spawns + 1, fixture.agent.spawns);
        try expect(fixture.agent.isRunning());
    }
}

test "a sign-in that fails mid-session, in an expired login's own words, offers Sign in and Check again on the card and the chips; signing in clears them" {
    for (scales) |scale| {
        var harness = try openHarness(scale);
        defer harness.deinit();
        // The Mac: the login has expired, but its credentials are on disk,
        // so the status asked at the start says "signed in".
        var fixture = try Fixture.create(.expired);
        defer fixture.destroy();
        try fixture.agent.spawn();
        try fixture.waitFor(&harness, "the stand-in's init", isReady);
        try fixture.waitFor(&harness, "the status asked at the start", startAnswered);
        try expect(!fixture.pane.setupCardShown());

        try fixture.send(&harness, "Make a red ball bounce on the ground");
        try fixture.waitFor(&harness, "the expired login's failure", turnEnded);
        try harness.settle(fixture, 4);
        try expect(fixture.pane.auth_error);
        try expect(fixture.noteWith(expired_text) != null);
        if (!fixture.hasChip("Sign in") or !fixture.hasChip("Check again") or fixture.hasChip("Fix the error")) {
            fixture.printChips(scale, "after the expired login,");
            return error.WrongNextSteps;
        }
        // The card's row offers Sign in, not the stale "Signed in" its
        // status said at the start.
        if (!try fixture.drawn(&harness, chat_pane.setup_sign_in_tags[claude_index])) {
            std.debug.print("@{d}: the expired login's row has no Sign in\n", .{scale});
            return error.NoSignInButton;
        }
        try expectLintClean(fixture, &harness, "expired login");

        // Sign in: the chip arms the card's row, a click confirms it.
        try fixture.clickTag(&harness, fixture.chipTag("Sign in") orelse return error.NoSignInChip);
        try harness.settle(fixture, 4);
        try fixture.clickTag(&harness, chat_pane.setup_sign_in_tags[claude_index]);
        _ = fixture.console(.sign_in) orelse return error.NoSignInCard;
        try fixture.waitFor(&harness, "the sign-in to finish", signInExited);
        try fixture.waitFor(&harness, "the status after the sign-in", probeIdle);
        try harness.settle(fixture, 4);
        try expect(fixture.noteWith("Signed in. Click Check again.") != null);

        // Check again — the card's own button, which a person on the card
        // presses: the card and the chip it left go, the CLI restarts.
        try expect(fixture.hasChip("Check again"));
        try fixture.reveal(&harness, chat_pane.setup_check_again_tag);
        try fixture.clickTag(&harness, chat_pane.setup_check_again_tag);
        try fixture.waitFor(&harness, "Check again's status check", probeIdle);
        try fixture.waitFor(&harness, "the restarted stand-in's init", isReady);
        try harness.settle(fixture, 4);
        try expect(!fixture.pane.auth_error);
        try expect(!fixture.pane.setupCardShown());
        if (fixture.hasChip("Sign in") or fixture.hasChip("Check again")) {
            fixture.printChips(scale, "signed in again,");
            return error.SignInChipsStayed;
        }
        try expectLintClean(fixture, &harness, "signed in again");

        // And the next turn works.
        const turns = fixture.pane.turn;
        try fixture.send(&harness, "Make a red ball bounce on the ground");
        try fixture.waitFor(&harness, "the turn after signing in", struct {
            fn ended(f: *Fixture) bool {
                return !f.pane.busy and f.pane.turn >= 2;
            }
        }.ended);
        try expectEqual(turns + 1, fixture.pane.turn);
        try expect(!fixture.pane.auth_error);
    }
}
