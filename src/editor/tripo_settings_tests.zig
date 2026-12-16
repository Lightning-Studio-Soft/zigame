//! **Settings → General → Tripo account…** (D44 → 1, Proposed: the key is
//! "set from Settings or the CLI, never read or set by the agent";
//! docs/ASSETS.md → "Tripo"), through the real preview pane with a real
//! synthetic mouse and keyboard. Every key file is in the test's sandbox
//! (`Session.tripo_host.key_file`), never the person's own `tripo.json`:
//!
//! 1. General says whether the account is linked; the page links it through
//!    a field that draws a dot per character, refuses what is not one key in
//!    `tripo.key.clean`'s words, forgets it, and wipes what was typed after a
//!    save, a refusal, leaving the page and closing the sheet. The key is in
//!    no text the frame draws (`ui dump`), and the page lints clean at 1.0,
//!    1.5, 1.75 and 2.0.
//! 2. A test build that names no key file reads nothing of the person's: there
//!    is nowhere to keep a key; a file zigame did not write is said so.
//! 3. No tool, `/` command or person-only op reaches the key.
//!
//! Written before the page was wired into General: the first run failed at
//! `error.TagNotFound` for `settings.tripo.open`.
const std = @import("std");
const dvui = @import("dvui");
const ds = @import("dvui_ds");
const harness_mod = @import("pane_test_harness.zig");
const preview_pane_mod = @import("preview_pane.zig");
const settings_sheet = @import("settings_sheet.zig");
const page_mod = @import("tripo_settings_page.zig");
const context_mod = @import("context.zig");
const slash = @import("slash_commands.zig");
const ui_lint = @import("ui_lint.zig");
const ops_mod = @import("../ops/ops.zig");
const api = @import("../ops/api.zig");
const blocking_io = @import("../util/blocking_io.zig");
const tripo_key = @import("../tripo/key.zig");

const Session = ops_mod.Session;
const Project = ops_mod.Project;
const Harness = harness_mod.Harness;
const allocator = std.testing.allocator;
const io = std.testing.io;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

/// What the person pastes, and a piece of it no sentence of the page has.
const secret = "tsk_Zq7UnseenKeyValue42";
const secret_piece = "Zq7Unseen";

test "Settings > General > Tripo links the person's key through a hidden field, refuses what is not one, forgets it, and wipes what was typed, at 1.0, 1.5, 1.75 and 2.0" {
    for ([_]f32{ 1, 1.5, 1.75, 2 }) |scale| {
        var harness = try harness_mod.openShared(allocator, @intFromFloat(1280 * scale), @intFromFloat(900 * scale));
        defer harness.deinit();
        harness.scale = scale;
        harness.fixed_clock = true;
        var fixture = try Fixture.init(&harness, true);
        defer fixture.deinit();
        try fixture.settle(4);
        fixture.preview.openSettings();
        try fixture.settle(6);

        // General says it is not linked; its row lints clean.
        try expectEqualStrings("Not linked", page_mod.summary(fixture.page()));
        try fixture.reveal(page_mod.open_tag);
        try fixture.settle(4);
        try fixture.expectCleanLint(scale, "settings_sheet.zig");

        // The page: not set, kept in the sandbox's file, no field yet.
        try fixture.click(page_mod.open_tag);
        try expect(fixture.tagged(page_mod.status_tag) != null);
        try expectEqual(page_mod.State.not_set, fixture.page().state);
        try expectEqualStrings(fixture.key_file, fixture.page().path.?);
        try expect(fixture.tagged(page_mod.field_tag) == null);

        // What is not one key is refused in `clean`'s own words; nothing is
        // written, and what was typed is gone.
        try fixture.click(page_mod.link_tag);
        try expect(fixture.tagged(page_mod.field_tag) != null);
        try fixture.type_(page_mod.field_tag, "tsk_two words");
        try expect(fixture.page().holdsTyped());
        try fixture.click(page_mod.save_tag);
        try expectEqual(page_mod.MessageKind.problem, fixture.page().message_kind);
        try expect(std.mem.indexOf(u8, fixture.page().message(), "one word with no spaces") != null);
        try expect(fixture.tagged(page_mod.message_tag) != null);
        try expect(!fixture.page().holdsTyped());
        try expect(!fixture.keyFileExists());

        // The key, typed: the frame draws a dot per character and nothing of
        // it, and the page lints clean with the field open.
        try fixture.type_(page_mod.field_tag, secret);
        try expect(fixture.page().holdsTyped());
        try fixture.expectNoKeyInDump(true);
        try fixture.expectCleanLint(scale, "tripo_settings_page.zig");

        // Enter keeps it: the person's file, nothing in the project, no
        // checkpoint, and the typed bytes wiped.
        try fixture.pressEnter();
        try expectEqual(page_mod.MessageKind.good, fixture.page().message_kind);
        try expect(!fixture.page().holdsTyped());
        try expectEqual(page_mod.State.set, fixture.page().state);
        try expect(fixture.tagged(page_mod.field_tag) == null);
        {
            const kept = (try tripo_key.load(allocator, io, fixture.key_file)).?;
            defer allocator.free(kept);
            try expectEqualStrings(secret, kept);
        }
        try expect(!fixture.session.project.exists("tripo.json"));
        try expectEqual(@as(usize, 0), fixture.preview.direct_edits.count());
        try fixture.expectNoKeyInDump(false);
        try fixture.expectCleanLint(scale, "tripo_settings_page.zig");

        // Back: General says it is linked.
        try fixture.click(page_mod.back_tag);
        try expectEqualStrings("Linked on this computer", page_mod.summary(fixture.page()));
        try fixture.reveal(page_mod.open_tag);
        try fixture.settle(4);
        try fixture.expectCleanLint(scale, "settings_sheet.zig");

        // Typed, then the page left by General's tab or the sheet closed by
        // Esc: what was typed goes at once, and nothing was saved.
        try fixture.click(page_mod.open_tag);
        try fixture.click(page_mod.link_tag);
        try fixture.type_(page_mod.field_tag, "tsk_left_behind");
        try fixture.click("settings.general-tab");
        try expect(!fixture.page().holdsTyped());
        try fixture.click(page_mod.open_tag);
        try fixture.click(page_mod.link_tag);
        try fixture.type_(page_mod.field_tag, "tsk_closed_on");
        try fixture.pressEscape();
        try expect(!fixture.preview.settings_sheet.open);
        try expect(!fixture.page().holdsTyped());
        {
            const kept = (try tripo_key.load(allocator, io, fixture.key_file)).?;
            defer allocator.free(kept);
            try expectEqualStrings(secret, kept);
        }

        // The sheet opens again where it was, the field closed. Forget the
        // key: the file goes, and General says so.
        fixture.preview.openSettings();
        try fixture.settle(6);
        try expect(fixture.tagged(page_mod.forget_tag) != null);
        try expect(fixture.tagged(page_mod.field_tag) == null);
        try fixture.click(page_mod.forget_tag);
        try expect(!fixture.keyFileExists());
        try expectEqual(page_mod.State.not_set, fixture.page().state);
        try fixture.click(page_mod.back_tag);
        try expectEqualStrings("Not linked", page_mod.summary(fixture.page()));
    }
}

test "Settings > General > Tripo in a test build that names no key file reads nothing of the person's, and says what a file zigame did not write is" {
    {
        var harness = try harness_mod.openShared(allocator, 1280, 900);
        defer harness.deinit();
        harness.fixed_clock = true;
        var fixture = try Fixture.init(&harness, false);
        defer fixture.deinit();
        try fixture.settle(4);
        fixture.preview.openSettings();
        try fixture.settle(6);
        try expectEqualStrings("No config folder here", page_mod.summary(fixture.page()));
        try fixture.click(page_mod.open_tag);
        try expectEqual(page_mod.State.nowhere, fixture.page().state);
        try expect(fixture.page().path == null);
        // Link is greyed: there is nowhere to keep a key.
        try fixture.click(page_mod.link_tag);
        try expect(fixture.tagged(page_mod.field_tag) == null);
    }
    {
        var harness = try harness_mod.openShared(allocator, 1280, 900);
        defer harness.deinit();
        harness.fixed_clock = true;
        var fixture = try Fixture.init(&harness, true);
        defer fixture.deinit();
        try std.Io.Dir.cwd().createDirPath(io, std.fs.path.dirname(fixture.key_file).?);
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = fixture.key_file, .data = "{\"api_key\":\"tsk_x\"}" });
        try fixture.settle(4);
        fixture.preview.openSettings();
        try fixture.settle(6);
        try expectEqualStrings("The key file is not zigame's", page_mod.summary(fixture.page()));
        try fixture.click(page_mod.open_tag);
        try expectEqual(page_mod.State.not_ours, fixture.page().state);
        // Forget deletes it; Link would replace it.
        try fixture.click(page_mod.forget_tag);
        try expect(!fixture.keyFileExists());
    }
}

test "Settings > General > Tripo: no tool, / command or person-only op reaches the key" {
    // The page calls `tripo.key` as the CLI does; there is no op behind it,
    // because a person-only op must have a `/` door (`slash_commands_tests`)
    // and a `/` command would put the key in the chat.
    for (api.tools) |tool| {
        try expect(std.mem.indexOf(u8, tool.name, "key") == null or std.mem.indexOf(u8, tool.name, "tripo") == null);
        try expect(std.mem.indexOf(u8, tool.name, "api_key") == null);
    }
    for (slash.commands) |command| {
        try expect(std.mem.indexOf(u8, command.name, "key") == null or std.mem.indexOf(u8, command.name, "tripo") == null);
    }
    for (api.forbidden_tool_names) |name| try expect(std.mem.indexOf(u8, name, "tripo") == null);
}

// ─── Fixture ─────────────────────────────────────────────────────────────────

/// The preview alone, the way the other `/settings` tests draw it, with the
/// person's key file in the sandbox (or, `named` false, none at all).
const Fixture = struct {
    tmp: std.testing.TmpDir,
    sandbox: []u8,
    root: []u8,
    key_file: []u8,
    session: *Session,
    preview: preview_pane_mod.PreviewPane,
    ctx: context_mod.Context,
    harness: *Harness,

    fn init(harness: *Harness, named: bool) !Fixture {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(io, &buffer);
        const sandbox = try allocator.dupe(u8, buffer[0..length]);
        errdefer allocator.free(sandbox);
        const root = try std.fs.path.join(allocator, &.{ sandbox, "proj" });
        errdefer allocator.free(root);
        const key_file = try std.fs.path.join(allocator, &.{ sandbox, "config", "zigame", tripo_key.file_name });
        errdefer allocator.free(key_file);
        var project = try Project.createWithOptions(allocator, root, "sandbox3d", "Tripo", .{ .git = false });
        project.deinit();
        const session = try Session.open(allocator, blocking_io.io(), root);
        errdefer session.deinit();
        // ⚠ Before anything reads the key: never the person's own file.
        if (named) session.tripo_host.key_file = key_file;
        try session.loadDefaultScene();
        return .{
            .tmp = tmp,
            .sandbox = sandbox,
            .root = root,
            .key_file = key_file,
            .session = session,
            .preview = preview_pane_mod.PreviewPane.init(
                allocator,
                harness.device.device,
                harness.device.queue,
                harness.device.instance,
                &harness.overlay.renderer,
                session,
            ),
            .ctx = .{
                .window = undefined,
                .now = 1.0,
                .dt = Session.fixed_dt,
                .settle_pass = true,
                .text_input_active = false,
                .fps = 60,
                .frame_ms = 16,
            },
            .harness = harness,
        };
    }

    fn deinit(self: *Fixture) void {
        self.preview.deinit();
        self.session.deinit();
        allocator.free(self.key_file);
        allocator.free(self.root);
        allocator.free(self.sandbox);
        self.tmp.cleanup();
    }

    fn page(self: *Fixture) *page_mod.Page {
        return &self.preview.settings_sheet.tripo_page;
    }

    fn keyFileExists(self: *Fixture) bool {
        std.Io.Dir.cwd().access(io, self.key_file, .{}) catch return false;
        return true;
    }

    pub fn draw(self: *Fixture) void {
        var root = ds.windowFrame(@src()).focused(true).draw();
        self.preview.draw(&self.ctx);
        root.deinit();
        self.session.tick(Session.fixed_dt);
        self.ctx.now += Session.fixed_dt;
    }

    fn settle(self: *Fixture, count: usize) !void {
        for (0..count) |_| {
            try self.harness.open();
            self.draw();
            try self.harness.close();
        }
    }

    fn tagged(self: *Fixture, name: []const u8) ?dvui.TagData {
        return self.harness.window().tags.get(name);
    }

    /// Wheel General down until `tag` is on screen (Tripo is its last
    /// section).
    fn reveal(self: *Fixture, tag: []const u8) !void {
        for (0..60) |_| {
            if (self.tagged(tag)) |found| if (found.visible) return;
            const sheet = self.tagged(settings_sheet.sheet_tag) orelse return error.TagNotFound;
            const middle = sheet.rect.center();
            try self.harness.open();
            try self.harness.moveTo(middle.x, middle.y);
            try self.harness.wheel(-100);
            self.draw();
            try self.harness.close();
        }
        return error.TagNotVisible;
    }

    fn click(self: *Fixture, tag: []const u8) !void {
        if (self.tagged(tag)) |found| if (!found.visible) {
            try self.reveal(tag);
            // A wheel scroll glides on for a few frames; aim once it stopped.
            try self.settle(4);
        };
        try self.harness.open();
        errdefer if (self.harness.encoder != null) self.harness.close() catch {};
        try self.harness.moveToTag(tag);
        try self.harness.press();
        self.draw();
        try self.harness.close();
        try self.harness.open();
        try self.harness.release();
        self.draw();
        try self.harness.close();
        try self.settle(4);
    }

    fn key(self: *Fixture, code: dvui.enums.Key) !void {
        try self.harness.open();
        errdefer if (self.harness.encoder != null) self.harness.close() catch {};
        try self.harness.pressKey(code);
        self.draw();
        try self.harness.close();
        try self.settle(3);
    }

    fn pressEnter(self: *Fixture) !void {
        return self.key(.enter);
    }

    fn pressEscape(self: *Fixture) !void {
        return self.key(.escape);
    }

    fn type_(self: *Fixture, tag: []const u8, value: []const u8) !void {
        try self.click(tag);
        try self.harness.open();
        errdefer if (self.harness.encoder != null) self.harness.close() catch {};
        try self.harness.selectAll();
        self.draw();
        try self.harness.close();
        try self.harness.open();
        try self.harness.typeText(value);
        self.draw();
        try self.harness.close();
        try self.settle(3);
    }

    /// One frame as `ui dump` writes it: nothing of the key in any text it
    /// draws, and — while the field holds it — a dot for each character.
    fn expectNoKeyInDump(self: *Fixture, typed: bool) !void {
        for ([_]@import("ui_dump.zig").Format{ .tree, .json }) |format| {
            var out: std.Io.Writer.Allocating = .init(allocator);
            defer out.deinit();
            try self.harness.dumpUi(self, &out.writer, format);
            const text = out.written();
            // The dump has the page in it, so its silence about the key counts.
            try expect(std.mem.indexOf(u8, text, "tripo_settings_page.zig") != null);
            try expect(std.mem.indexOf(u8, text, secret_piece) == null);
            if (typed and format == .tree) try expect(std.mem.indexOf(u8, text, "●●●●") != null);
        }
    }

    /// No layout finding in `file` in this frame, and no sentence or button
    /// caption it draws on screen cut short (`ui_lint.wordsCut`, the rule every
    /// blessed surface is held to).
    fn expectCleanLint(self: *Fixture, scale: f32, file: []const u8) !void {
        var lint = try self.harness.lintUi(self, allocator);
        defer lint.dump.deinit();
        defer lint.findings.deinit();
        var ours: usize = 0;
        for (lint.findings.items) |finding| {
            if (!std.mem.endsWith(u8, finding.src_file, file)) continue;
            std.debug.print("tripo settings lint @{d}: {s}:{d}: {s}: {s}\n", .{ scale, finding.src_file, finding.src_line, @tagName(finding.rule), finding.message });
            ours += 1;
        }
        const widgets = lint.dump.frame.widgets;
        for (widgets) |*widget| {
            if (!widget.visible or !std.mem.endsWith(u8, widget.src_file, file)) continue;
            const cut = ui_lint.wordsCut(widgets, widget);
            if (cut == 0) continue;
            std.debug.print("tripo settings @{d}: \"{s}\" at {s}:{d} is cut by {d:.2} px\n", .{ scale, widget.text[0..@min(widget.text.len, 60)], widget.src_file, widget.src_line, cut });
            ours += 1;
        }
        try expectEqual(@as(usize, 0), ours);
    }
};
