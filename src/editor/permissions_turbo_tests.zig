//! **Settings → Permissions → Turbo mode**,
//! through the real preview pane, a live chat (its agent never started: no
//! process, no paid turn) and the shell's hand-over between them, with a
//! real synthetic mouse and keyboard: the built-in `safe` and the person's
//! policies, each with what it allows and refuses and its limits; one that
//! does not load shows `zigame turbo check`'s words and no way on, and so does
//! one that leaves this project out; Turn on turns the chat's Turbo mode on
//! (the chat says so, the page shows the state and a Turn off), Turn off turns
//! it off; Copy safe makes a file to edit and says where; next to a money
//! limit, what Codex does with it. Lint clean at 1.0 and 1.75 at 1100x900 and
//! 800x600, every control reached by Tab, photographed at 1.75. The policies
//! are files in the test's sandbox, never the person's own.
const std = @import("std");
const ds = @import("dvui_ds");
const settings = @import("settings.zig");
const settings_sheet = @import("settings_sheet.zig");
const page_mod = @import("permissions_settings_page.zig");
const section_mod = @import("permissions_turbo.zig");
const preview_pane_mod = @import("preview_pane.zig");
const chat_pane = @import("chat_pane.zig");
const shell = @import("shell.zig");
const context_mod = @import("context.zig");
const harness_mod = @import("pane_test_harness.zig");
const session_mod = @import("agent_session.zig");
const agent_mod = @import("../agent/agent.zig");
const turbo_report = @import("../agent/turbo_report.zig");
const ops_mod = @import("../ops/ops.zig");
const blocking_io = @import("../util/blocking_io.zig");
const fixtures = @import("input_sheet_tests.zig");

const allocator = std.testing.allocator;
const io = std.testing.io;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

/// The person's policies: one with a money limit, one that does not load,
/// one for another folder only.
const night =
    \\{ "version": 1, "projects": ["*"], "allow": ["fetch_asset"], "code_as_you": ["Bash"],
    \\  "max_minutes": 30, "max_cost_usd": 5, "max_tokens": 1000000, "max_turns": 4 }
;
const wild =
    \\{ "version": 1, "projects": ["*"], "allow": ["publish"] }
;
const elsewhere =
    \\{ "version": 1, "projects": ["/somewhere/else"], "allow": ["run_lua"] }
;

const Fixture = struct {
    tmp: std.testing.TmpDir,
    dir_path: []u8,
    policies: []u8,
    logs: []u8,
    session: *ops_mod.Session,
    agent: ?*session_mod.AgentSession,
    chat: chat_pane.ChatPane,
    preview: preview_pane_mod.PreviewPane,
    store: settings.Store,
    ctx: context_mod.Context,
    harness: *harness_mod.Harness,

    /// A project, the three policies, and a chat hosting `provider`'s CLI
    /// (never started), or a demo chat with no agent when null.
    fn create(harness: *harness_mod.Harness, provider: ?agent_mod.Provider) !*Fixture {
        const self = try allocator.create(Fixture);
        errdefer allocator.destroy(self);
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(io, &buffer);
        const dir_path = try allocator.dupe(u8, buffer[0..length]);
        errdefer allocator.free(dir_path);
        const policies = try std.fs.path.join(allocator, &.{ dir_path, "config", "turbo" });
        errdefer allocator.free(policies);
        const logs = try std.fs.path.join(allocator, &.{ dir_path, "state", "turbo" });
        errdefer allocator.free(logs);
        try tmp.dir.createDirPath(io, "config/turbo");
        try tmp.dir.writeFile(io, .{ .sub_path = "config/turbo/night.json", .data = night });
        try tmp.dir.writeFile(io, .{ .sub_path = "config/turbo/wild.json", .data = wild });
        try tmp.dir.writeFile(io, .{ .sub_path = "config/turbo/elsewhere.json", .data = elsewhere });

        const root = try std.fs.path.join(allocator, &.{ dir_path, "proj" });
        defer allocator.free(root);
        var project = try ops_mod.Project.createWithOptions(allocator, root, "empty", "Turbo", .{ .git = false });
        project.deinit();
        const session = try ops_mod.Session.open(allocator, blocking_io.io(), root);
        errdefer session.deinit();
        session.permissions_file = try std.fs.path.join(allocator, &.{ dir_path, "config", "permissions.json" });
        try session.loadDefaultScene();

        var agent: ?*session_mod.AgentSession = null;
        if (provider) |which| {
            var discoveries: [session_mod.provider_count]agent_mod.Discovery = undefined;
            inline for (comptime std.enums.values(agent_mod.Provider), 0..) |each, index| discoveries[index] = .{
                .provider = each,
                .executable = try allocator.dupe(u8, "C:/fake/zigame-turbo-switch-test.exe"),
                .version = null,
                .install_hint = agent_mod.discover.installHint(each),
            };
            agent = try session_mod.AgentSession.createWithAll(allocator, &session.project, .{ .provider = which }, discoveries);
        }
        errdefer if (agent) |live| live.destroy();
        self.* = .{
            .tmp = tmp,
            .dir_path = dir_path,
            .policies = policies,
            .logs = logs,
            .session = session,
            .agent = agent,
            .chat = if (agent) |live| chat_pane.ChatPane.initLive(allocator, session, live) else try chat_pane.ChatPane.initDemo(allocator, session),
            .preview = preview_pane_mod.PreviewPane.init(allocator, harness.device.device, harness.device.queue, harness.device.instance, &harness.overlay.renderer, session),
            .store = .{ .allocator = allocator, .path = null, .current = .{}, .saved = .{} },
            .ctx = .{ .window = undefined, .now = 1.0, .dt = ops_mod.Session.fixed_dt, .settle_pass = true, .text_input_active = false, .fps = 60, .frame_ms = 16 },
            .harness = harness,
        };
        // The chat and the page both read the sandbox, never the person's folders.
        self.chat.turbo.folders = .{ .policies = policies, .logs = logs };
        self.preview.settings_sheet.permissions_page.turbo.folder = policies;
        return self;
    }

    fn destroy(self: *Fixture) void {
        self.preview.deinit();
        self.chat.deinit();
        if (self.agent) |live| live.destroy();
        if (self.session.permissions_file) |file| allocator.free(file);
        self.session.deinit();
        allocator.free(self.logs);
        allocator.free(self.policies);
        allocator.free(self.dir_path);
        self.tmp.cleanup();
        allocator.destroy(self);
    }

    /// One frame as the shell runs it: the hand-over between the panes,
    /// then the preview with its sheet.
    pub fn draw(self: *Fixture) void {
        shell.Shell.handOverSheets(&self.chat, &self.preview);
        self.preview.settings_store = &self.store;
        var root = ds.windowFrame(@src()).focused(true).draw();
        self.preview.draw(&self.ctx);
        root.deinit();
        self.ctx.now += ops_mod.Session.fixed_dt;
    }

    fn settle(self: *Fixture, count: usize) !void {
        for (0..count) |_| {
            try self.harness.open();
            self.draw();
            try self.harness.close();
        }
    }

    /// Open Settings straight on the Permissions page.
    fn openPage(self: *Fixture) !void {
        try self.settle(4);
        self.preview.openPermissions();
        try self.settle(6);
        try expect(self.preview.settings_sheet.page == .permissions);
    }

    fn wheelUntil(self: *Fixture, tag: []const u8, step: f32) !void {
        // `step`'s way first, then back the other way.
        for (0..120) |turn| {
            if (self.harness.window().tags.get(tag)) |found| {
                if (found.visible) return;
            }
            try self.wheelOnce(if (turn < 50) step else -step);
        }
        return error.TagNotVisible;
    }

    /// Wheel until the tagged widget's bottom edge sits `slack` pixels above
    /// the bottom of the page's scroll viewport, to the pixel. The picture
    /// crops the widget, but what shows through the sheet's glass behind it
    /// is the window's, so the crop is the same only where the widget sits
    /// at the same place in the window. A count of wheel turns left it
    /// wherever the page above it put it, and that page names the sandbox's
    /// random folder, longer on Windows (`D:\...\.zig-cache\tmp\...`) and in
    /// a worktree: the PC's picture had the block under the sheet's header.
    /// What a wheel notch is worth in pixels is measured, not assumed.
    fn wheelToBottom(self: *Fixture, tag: []const u8, slack: f32) !void {
        try self.wheelUntil(tag, -100);
        // Pixels the widget moves down per notch up, once measured.
        var per_tick: ?f32 = null;
        // A step the pixel grid swallowed is pushed a little further.
        var push: f32 = 0;
        for (0..60) |_| {
            try self.settle(2);
            const before = try self.bottomMiss(tag, slack);
            if (@abs(before) < 0.5) return;
            const way: f32 = if (before > 0) 1 else -1;
            const ticks: f32 = if (per_tick) |rate| -(before + way * push) / rate else -way * 10;
            try self.wheelOnce(ticks);
            try self.settle(2);
            const moved = try self.bottomMiss(tag, slack) - before;
            if (@abs(moved) >= 0.5) {
                if (per_tick == null) per_tick = moved / ticks;
                push = 0;
            } else if (per_tick == null or @abs(ticks * per_tick.?) >= 2) {
                // The page ends before the widget reaches its place.
                return error.PageEndsFirst;
            } else push += 0.5;
        }
        return error.TagNeverPlaced;
    }

    /// How far below its place (`slack` above the bottom of the page's scroll
    /// viewport) the tagged widget's bottom edge is; negative: above it.
    fn bottomMiss(self: *Fixture, tag: []const u8, slack: f32) !f32 {
        const tags = &self.harness.window().tags;
        const viewport = (tags.get(page_mod.viewport_tag) orelse return error.TagNotFound).rect;
        const found = (tags.get(tag) orelse return error.TagNotFound).rect;
        if (found.h + slack > viewport.h) return error.TagTallerThanViewport;
        return (found.y + found.h) - (viewport.y + viewport.h - slack);
    }

    fn wheelOnce(self: *Fixture, step: f32) !void {
        const sheet = self.harness.window().tags.get(settings_sheet.sheet_tag) orelse return error.TagNotFound;
        const middle = sheet.rect.center();
        try self.harness.open();
        try self.harness.moveTo(middle.x, middle.y);
        try self.harness.wheel(step);
        self.draw();
        try self.harness.close();
    }

    fn click(self: *Fixture, tag: []const u8) !void {
        try self.wheelUntil(tag, -100);
        try self.settle(4);
        const found = self.harness.window().tags.get(tag) orelse return error.TagNotFound;
        const middle = found.rect.center();
        try self.harness.open();
        try self.harness.moveTo(middle.x, middle.y);
        try self.harness.press();
        try self.harness.release();
        self.draw();
        try self.harness.close();
        try self.settle(3);
    }

    fn section(self: *Fixture) *section_mod.Section {
        return &self.preview.settings_sheet.permissions_page.turbo;
    }

    fn row(self: *Fixture, name: []const u8) !usize {
        return self.section().indexOf(name) orelse {
            std.debug.print("no Turbo row \"{s}\"\n", .{name});
            return error.TestMissingRow;
        };
    }

    fn turboName(self: *Fixture) ?[]const u8 {
        const live = self.agent orelse return null;
        const mode = live.turboMode() orelse return null;
        return mode.policy.name;
    }

    fn hasNote(self: *const Fixture, needle: []const u8) bool {
        for (self.chat.convo.entries.items) |entry| switch (entry) {
            .system => |note| if (std.mem.indexOf(u8, note.text, needle) != null) return true,
            else => {},
        };
        return false;
    }

    /// Lint findings in the page's own files, printed.
    fn ownFindings(self: *Fixture, label: []const u8) !usize {
        var lint = try self.harness.lintUi(self, allocator);
        defer lint.findings.deinit();
        defer lint.dump.deinit();
        var ours: usize = 0;
        for (lint.findings.items) |finding| {
            if (!settings_sheet.isOwnSource(finding.src_file)) continue;
            std.debug.print("{s} @{d}: {s}:{d} {s}: {s}\n", .{ label, self.harness.scale, finding.src_file, finding.src_line, @tagName(finding.rule), finding.message });
            ours += 1;
        }
        return ours;
    }
};

fn says(text: []const u8, words: []const u8) !void {
    if (std.mem.indexOf(u8, text, words) != null) return;
    std.debug.print("\"{s}\" is not in \"{s}\"\n", .{ words, text });
    return error.TestMissingWords;
}

/// Whether the keyboard is on the widget tagged `tag`.
fn keyboardOn(harness: *harness_mod.Harness, tag: []const u8) bool {
    const win = harness.window();
    const found = win.tags.get(tag) orelse return false;
    const panel = win.subwindows.focused() orelse return false;
    const id = panel.focused_widget_id orelse return false;
    return id == found.id;
}

/// Press Tab until the keyboard has been on every one of `tags`.
fn tabReaches(fixture: *Fixture, tags: []const []const u8) !void {
    var seen: [16]bool = @splat(false);
    var presses: usize = 0;
    while (presses < 300) : (presses += 1) {
        var all = true;
        for (tags, 0..) |tag, index| {
            if (keyboardOn(fixture.harness, tag)) seen[index] = true;
            if (!seen[index]) all = false;
        }
        if (all) return;
        try fixture.harness.open();
        try fixture.harness.pressKey(.tab);
        fixture.draw();
        try fixture.harness.close();
    }
    for (tags, 0..) |tag, index| if (!seen[index]) std.debug.print("Tab never reached {s}\n", .{tag});
    return error.KeyboardNeverReached;
}

test "Turbo mode's switch in Settings > Permissions: each policy with what it allows and refuses, one that does not load in check's words, Turn on and Turn off through the chat, a copy of safe to edit, lint clean at 1.0 and 1.75, every control on the keyboard" {
    for ([_]f32{ 1, 1.75 }) |scale| {
        var harness = try harness_mod.openShared(allocator, @intFromFloat(1100 * scale), @intFromFloat(900 * scale));
        defer harness.deinit();
        harness.scale = scale;
        harness.fixed_clock = true;
        const fixture = try Fixture.create(&harness, .claude);
        defer fixture.destroy();
        try fixture.openPage();
        const section = fixture.section();

        // safe first, then the person's files by name; nothing is on.
        try expectEqual(@as(usize, 4), section.rows().len);
        try expectEqualStrings("safe", section.rows()[0].name);
        var buffer: [1024]u8 = undefined;
        try says(section.stateText(&buffer), "Off");
        const safe_row: usize = 0;
        try says(section.rulesText(&buffer, safe_row), "Allows run_lua");
        try says(section.rulesText(&buffer, safe_row), "Runs no code as you");
        try says(section.rulesText(&buffer, safe_row), "Refuses everything else");
        try says(section.limitsText(&buffer, safe_row), "At most 60 min, $5.00, 20,000,000 tokens, 20 turns; any project");
        try expect(section.blockedText(&buffer, safe_row, fixture.session.project.root) == null);

        // night: what runs as the person, and its money limit under Codex.
        const night_row = try fixture.row("night");
        try says(section.rulesText(&buffer, night_row), "Allows fetch_asset. Runs code as you: Bash.");
        try says(section.moneyNote(&buffer, night_row).?, "Only Claude Code reports money. Under Codex and Antigravity CLI a run ends instead after 30 min, 1,000,000 tokens or 4 turns.");
        try expect(section.moneyNote(&buffer, try fixture.row("elsewhere")) == null);

        // wild does not load: the page says what `zigame turbo check wild` says.
        const wild_row = try fixture.row("wild");
        var check: std.Io.Writer.Allocating = .init(allocator);
        defer check.deinit();
        try expect(!try turbo_report.writeCheck(&check.writer, allocator, io, fixture.policies, "wild"));
        try expectEqualStrings(std.mem.trimEnd(u8, check.written(), "\n"), section.blockedText(&buffer, wild_row, fixture.session.project.root).?);
        // elsewhere leaves this project out.
        try says(section.blockedText(&buffer, try fixture.row("elsewhere"), fixture.session.project.root).?, "Not for this project");

        // Turn on wild or elsewhere: nothing happens.
        try fixture.click(section_mod.on_tags[wild_row]);
        try fixture.click(section_mod.on_tags[try fixture.row("elsewhere")]);
        try expect(fixture.turboName() == null);
        try expectEqual(@as(usize, 0), try fixture.ownFindings("Turbo, off"));

        // Turn on night: the chat's Turbo mode, and the chat says so.
        try fixture.click(section_mod.on_tags[night_row]);
        try expectEqualStrings("night", fixture.turboName() orelse return error.TestTurboOff);
        try expect(fixture.hasNote("Turbo mode on under the policy 'night'"));
        try says(section.noteText(), "Turbo mode on under the policy 'night'");
        try says(section.stateText(&buffer), "On under 'night'");
        try expect(section.isOn(night_row));
        try expect(fixture.harness.window().tags.get(section_mod.off_tag) != null);
        try expectEqual(@as(usize, 0), try fixture.ownFindings("Turbo, on"));
        if (scale == 1.75) {
            // night on, with what it allows, its limits and the Codex note:
            // its block alone, since the rest names the sandbox's random folder.
            try fixture.wheelToBottom(section_mod.policy_tags[night_row], 16);
            try fixture.settle(24);
            // A 4 px margin, not 8: at 8 the crop reached the sheet's scroll
            // thumb, whose length follows the whole page, and the page names
            // the sandbox's random folder, which wraps differently run to run
            // (the thumb's ends moved by under a pixel: 9 pixels differed).
            try fixtures.blessTagged(&harness, fixture, "settings_permissions_turbo@1.75", section_mod.policy_tags[night_row], 4, &settings_sheet.source_files, 0);
        }

        // Turn on safe: it takes over from night.
        try fixture.click(section_mod.on_tags[safe_row]);
        try expectEqualStrings("safe", fixture.turboName() orelse return error.TestTurboOff);
        try expect(!section.isOn(night_row));

        // Turn off.
        try fixture.click(section_mod.off_tag);
        try expect(fixture.turboName() == null);
        try expect(fixture.hasNote("Turbo mode off"));
        try says(section.stateText(&buffer), "Off");

        // A copy of safe under a new name: a file to edit, and where it is.
        try says(section.whereText(&buffer), fixture.policies);
        try fixture.click(section_mod.name_tag);
        try fixture.harness.open();
        try fixture.harness.typeText("weekend");
        fixture.draw();
        try fixture.harness.close();
        try fixture.settle(2);
        try expectEqualStrings("weekend", section.typedName());
        try fixture.click(section_mod.copy_tag);
        try expect(!section.copyFailed());
        try says(section.copyNote(), "weekend.json");
        try expectEqualStrings("", section.typedName());
        const made = try fixture.tmp.dir.readFileAlloc(io, "config/turbo/weekend.json", allocator, .limited(64 * 1024));
        defer allocator.free(made);
        try expectEqualStrings(agent_mod.turbo.safe_file, made);
        const weekend_row = try fixture.row("weekend");
        try says(section.rulesText(&buffer, weekend_row), "Allows run_lua");
        // The same name again: refused, and the file stays.
        section.setTyped("weekend");
        try fixture.settle(2);
        try fixture.click(section_mod.copy_tag);
        try expect(section.copyFailed());
        try says(section.copyNote(), "already");
        try expectEqual(@as(usize, 0), try fixture.ownFindings("Turbo, copied"));

        // Every control is on the keyboard: a Turn on, the copy's name and
        // its button (with a name typed), and Turn off while on.
        section.setTyped("day");
        try fixture.click(section_mod.on_tags[night_row]);
        try tabReaches(fixture, &.{ section_mod.on_tags[safe_row], section_mod.off_tag, section_mod.name_tag, section_mod.copy_tag });
        try fixture.click(section_mod.off_tag);
        try expect(fixture.turboName() == null);
        // Nothing of it is the project's.
        try expectEqual(@as(usize, 0), fixture.preview.direct_edits.count());
    }
}

test "Turbo mode's switch at 800x600 under Codex: the money limit cannot apply and the page says so, lint clean at 1.0 and 1.75" {
    for ([_]f32{ 1, 1.75 }) |scale| {
        var harness = try harness_mod.openShared(allocator, @intFromFloat(800 * scale), @intFromFloat(600 * scale));
        defer harness.deinit();
        harness.scale = scale;
        harness.fixed_clock = true;
        const fixture = try Fixture.create(&harness, .codex);
        defer fixture.destroy();
        try fixture.tmp.dir.writeFile(io, .{ .sub_path = "config/turbo/money.json", .data = "{ \"version\": 1, \"projects\": [\"*\"], \"max_cost_usd\": 5 }" });
        try fixture.openPage();
        const section = fixture.section();
        var buffer: [1024]u8 = undefined;
        const night_row = try fixture.row("night");
        const note = section.moneyNote(&buffer, night_row).?;
        try says(note, "Codex CLI reports no money, so the $5.00 limit cannot apply here: a run ends after 30 min, 1,000,000 tokens or 4 turns.");
        try fixture.wheelUntil(section_mod.money_tags[night_row], -100);
        try expectEqual(@as(usize, 0), try fixture.ownFindings("Turbo under Codex"));

        // Money is the only limit this one names: its row says what to add, and its button does nothing.
        const money_row = try fixture.row("money");
        const why = section.blockedText(&buffer, money_row, fixture.session.project.root).?;
        try says(why, "Codex CLI reports no money, and $5.00 is the only limit 'money' names. Add \"max_minutes\", \"max_turns\" or \"max_tokens\" to it.");
        var other: [1024]u8 = undefined;
        try expect(section.moneyNote(&other, money_row) == null);
        try fixture.wheelUntil(section_mod.blocked_tags[money_row], -100);
        try expectEqual(@as(usize, 0), try fixture.ownFindings("Turbo under Codex, money alone"));
        try fixture.click(section_mod.on_tags[money_row]);
        try expect(fixture.turboName() == null);

        try fixture.click(section_mod.on_tags[night_row]);
        try expectEqualStrings("night", fixture.turboName() orelse return error.TestTurboOff);
        try expectEqual(@as(usize, 0), try fixture.ownFindings("Turbo under Codex, on"));
        // The chat said it too, before any run.
        try expect(fixture.hasNote("Codex CLI reports no money, so the $5.00 limit cannot apply here: a run ends after 30 min, 1,000,000 tokens or 4 turns."));
        try fixture.click(section_mod.off_tag);
        try expect(fixture.turboName() == null);
    }
}

test "Turbo mode's switch under Gemini CLI, where no policy can run: the money line speaks of the ones that can" {
    var harness = try harness_mod.openShared(allocator, 1100, 900);
    defer harness.deinit();
    harness.fixed_clock = true;
    const fixture = try Fixture.create(&harness, .gemini);
    defer fixture.destroy();
    try fixture.tmp.dir.writeFile(io, .{ .sub_path = "config/turbo/money.json", .data = "{ \"version\": 1, \"projects\": [\"*\"], \"max_cost_usd\": 5 }" });
    try fixture.openPage();
    const section = fixture.section();
    var buffer: [1024]u8 = undefined;
    for ([_][]const u8{ "night", "money" }) |name| {
        const note = section.moneyNote(&buffer, try fixture.row(name)).?;
        try says(note, "Only Claude Code reports money");
        try expect(std.mem.indexOf(u8, note, "Gemini") == null);
    }
    try expectEqual(@as(usize, 0), try fixture.ownFindings("Turbo under Gemini"));
}

test "Turbo mode's switch with no agent in the chat: it says so and nothing can be turned on" {
    var harness = try harness_mod.openShared(allocator, 1100, 900);
    defer harness.deinit();
    harness.fixed_clock = true;
    const fixture = try Fixture.create(&harness, null);
    defer fixture.destroy();
    try fixture.openPage();
    const section = fixture.section();
    var buffer: [1024]u8 = undefined;
    try says(section.stateText(&buffer), "needs the agent");
    try expect(section.blockedText(&buffer, 0, fixture.session.project.root) != null);
    try fixture.click(section_mod.on_tags[0]);
    // The chat was never asked (a demo pane would answer "needs the agent").
    try expect(!fixture.hasNote("Turbo mode"));
}
