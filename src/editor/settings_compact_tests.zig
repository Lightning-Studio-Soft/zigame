//! **Settings → Coding agents**:
//! the window the agent's CLI compacts at — 200k, 300k (the
//! default), 400k or Auto — is the person's, written to `editor.json` (a file
//! of the test's own, never the person's) the moment it is clicked, and the
//! row lints clean at 1.0 and 1.75. Under it, **Sign in again…**
//!  hands the chat its sign-in.
const std = @import("std");
const ds = @import("dvui_ds");
const settings = @import("settings.zig");
const settings_sheet = @import("settings_sheet.zig");
const preview_pane_mod = @import("preview_pane.zig");
const context_mod = @import("context.zig");
const harness_mod = @import("pane_test_harness.zig");
const ops_mod = @import("../ops/ops.zig");
const blocking_io = @import("../util/blocking_io.zig");
const chat_pane = @import("chat_pane.zig");
const shell = @import("shell.zig");

const allocator = std.testing.allocator;
const io = std.testing.io;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

pub const Fixture = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    store_file: []u8,
    session: *ops_mod.Session,
    preview: preview_pane_mod.PreviewPane,
    store: settings.Store,
    ctx: context_mod.Context,
    harness: *harness_mod.Harness,

    pub fn init(harness: *harness_mod.Harness) !Fixture {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(io, &buffer);
        const root = try std.fs.path.join(allocator, &.{ buffer[0..length], "proj" });
        errdefer allocator.free(root);
        const store_file = try std.fs.path.join(allocator, &.{ buffer[0..length], settings.file_name });
        errdefer allocator.free(store_file);
        var project = try ops_mod.Project.createWithOptions(allocator, root, "empty", "Compact", .{ .git = false });
        project.deinit();
        const session = try ops_mod.Session.open(allocator, blocking_io.io(), root);
        errdefer session.deinit();
        try session.loadDefaultScene();
        return .{
            .tmp = tmp,
            .root = root,
            .store_file = store_file,
            .session = session,
            .preview = preview_pane_mod.PreviewPane.init(allocator, harness.device.device, harness.device.queue, harness.device.instance, &harness.overlay.renderer, session),
            .store = settings.Store.loadPath(allocator, store_file),
            .ctx = .{ .window = undefined, .now = 1.0, .dt = ops_mod.Session.fixed_dt, .settle_pass = true, .text_input_active = false, .fps = 60, .frame_ms = 16 },
            .harness = harness,
        };
    }

    pub fn deinit(self: *Fixture) void {
        self.store.deinit();
        self.preview.deinit();
        self.session.deinit();
        allocator.free(self.store_file);
        allocator.free(self.root);
        self.tmp.cleanup();
    }

    pub fn draw(self: *Fixture) void {
        self.preview.settings_store = &self.store;
        var root = ds.windowFrame(@src()).focused(true).draw();
        self.preview.draw(&self.ctx);
        root.deinit();
        self.ctx.now += ops_mod.Session.fixed_dt;
    }

    pub fn settle(self: *Fixture, count: usize) !void {
        for (0..count) |_| {
            try self.harness.open();
            self.draw();
            try self.harness.close();
        }
    }

    /// Wheel the sheet down until `tag` is on screen.
    pub fn reveal(self: *Fixture, tag: []const u8) !void {
        for (0..60) |_| {
            if (self.harness.window().tags.get(tag)) |found| {
                if (found.visible) return;
            }
            const sheet = self.harness.window().tags.get(settings_sheet.sheet_tag) orelse return error.TagNotFound;
            const middle = sheet.rect.center();
            try self.harness.open();
            try self.harness.moveTo(middle.x, middle.y);
            try self.harness.wheel(-100);
            self.draw();
            try self.harness.close();
        }
        return error.TagNotVisible;
    }

    pub fn click(self: *Fixture, tag: []const u8) !void {
        try self.reveal(tag);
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

    /// What `editor.json` says now, read back as the next editor would.
    fn saved(self: *Fixture) ?u32 {
        var reread = settings.Store.loadPath(allocator, self.store_file);
        defer reread.deinit();
        return reread.current.agent_compact_tokens;
    }
};

test "Settings → Coding agents: the compaction window is the person's, written to editor.json at once, and lints clean" {
    for ([_]f32{ 1, 1.75 }) |scale| {
        var harness = try harness_mod.openShared(allocator, 1100, 900);
        defer harness.deinit();
        harness.scale = scale;
        var fixture = try Fixture.init(&harness);
        defer fixture.deinit();
        try fixture.settle(4);
        fixture.preview.openSettings();
        fixture.preview.settings_sheet.go(.agent, fixture.session, allocator);
        try fixture.settle(6);
        try fixture.reveal(settings_sheet.agent_compact_tags[3]);
        try fixture.settle(4);

        var lint = try harness.lintUi(&fixture, allocator);
        defer lint.findings.deinit();
        defer lint.dump.deinit();
        var ours: usize = 0;
        for (lint.findings.items) |finding| {
            if (!settings_sheet.isOwnSource(finding.src_file)) continue;
            std.debug.print("agent compaction @{d}: {s}:{d} {s}: {s}\n", .{ scale, finding.src_file, finding.src_line, @tagName(finding.rule), finding.message });
            ours += 1;
        }
        try expectEqual(@as(usize, 0), ours);

        // Nobody chose yet: the default, and nothing written.
        try expectEqual(@as(?u32, settings.default_agent_compact_tokens), fixture.store.current.agent_compact_tokens);
        try fixture.click(settings_sheet.agent_compact_tags[2]);
        try expectEqual(@as(?u32, 400_000), fixture.store.current.agent_compact_tokens);
        try expectEqual(@as(?u32, 400_000), fixture.saved());
        // Auto: the CLI's own window, kept as an explicit null.
        try fixture.click(settings_sheet.agent_compact_tags[3]);
        try expectEqual(@as(?u32, null), fixture.store.current.agent_compact_tokens);
        try expectEqual(@as(?u32, null), fixture.saved());
        try fixture.click(settings_sheet.agent_compact_tags[0]);
        try expectEqual(@as(?u32, 200_000), fixture.saved());
    }
}

test "Settings → Coding agents: Sign in again… is there without an error first, lints clean, and hands the sign-in to the chat" {
    // — a person signed out, or on another account, finds it here.
    for ([_]f32{ 1, 1.75 }) |scale| {
        var harness = try harness_mod.openShared(allocator, 1100, 900);
        defer harness.deinit();
        harness.scale = scale;
        var fixture = try Fixture.init(&harness);
        defer fixture.deinit();
        try fixture.settle(4);
        fixture.preview.openSettings();
        fixture.preview.settings_sheet.go(.agent, fixture.session, allocator);
        try fixture.settle(6);
        try fixture.reveal(settings_sheet.sign_in_again_tag);
        try fixture.settle(4);

        var lint = try harness.lintUi(&fixture, allocator);
        defer lint.findings.deinit();
        defer lint.dump.deinit();
        var ours: usize = 0;
        for (lint.findings.items) |finding| {
            if (!settings_sheet.isOwnSource(finding.src_file)) continue;
            std.debug.print("sign in again @{d}: {s}:{d} {s}: {s}\n", .{ scale, finding.src_file, finding.src_line, @tagName(finding.rule), finding.message });
            ours += 1;
        }
        try expectEqual(@as(usize, 0), ours);

        try fixture.click(settings_sheet.sign_in_again_tag);
        // The sheet closes onto the chat, where the sign-in runs.
        try expect(!fixture.preview.settings_sheet.open);
        var chat = try chat_pane.ChatPane.initDemo(allocator, fixture.session);
        defer chat.deinit();
        shell.Shell.handOverSheets(&chat, &fixture.preview);
        // The scripted demo has no CLI: it says so rather than doing nothing.
        var said = false;
        for (chat.convo.entries.items) |entry| switch (entry) {
            .system => |system| said = said or std.mem.indexOf(u8, system.text, "no agent to sign in") != null,
            else => {},
        };
        try expect(said);
        // Asked once: the next hand-over finds nothing.
        try expect(!fixture.preview.takeSignInRequest());
    }
}
