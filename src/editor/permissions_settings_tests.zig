//! **Settings → Permissions**,
//! through the real preview pane with a real synthetic mouse and keyboard:
//! General's Permissions section says how many tools this project always allows
//! and denies and opens the page; the page lists each with its scope, when,
//! and a Remove; Add puts a picked or typed tool on either list, here or for
//! every project; Skip every permission prompt asks first and Cancel leaves it
//! off; Remove makes that
//! one ask again (the agent's next prompt for it is a card), "Ask again for
//! everything" makes them all; Back returns to General; `/permissions`' hand-
//! over opens the page directly. Lint clean at 1.0 and 1.75, and photographed
//! at 1.75. The store is a file in the test's sandbox, never the person's own.
const std = @import("std");
const ds = @import("dvui_ds");
const settings = @import("settings.zig");
const settings_sheet = @import("settings_sheet.zig");
const page_mod = @import("permissions_settings_page.zig");
const preview_pane_mod = @import("preview_pane.zig");
const chat_pane = @import("chat_pane.zig");
const shell = @import("shell.zig");
const context_mod = @import("context.zig");
const harness_mod = @import("pane_test_harness.zig");
const ops_mod = @import("../ops/ops.zig");
const permissions = @import("../project/permissions.zig");
const blocking_io = @import("../util/blocking_io.zig");
const fixtures = @import("input_sheet_tests.zig");

const allocator = std.testing.allocator;
const io = std.testing.io;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

const Fixture = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    store_file: []u8,
    session: *ops_mod.Session,
    preview: preview_pane_mod.PreviewPane,
    store: settings.Store,
    ctx: context_mod.Context,
    harness: *harness_mod.Harness,

    fn init(harness: *harness_mod.Harness) !Fixture {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(io, &buffer);
        const root = try std.fs.path.join(allocator, &.{ buffer[0..length], "proj" });
        errdefer allocator.free(root);
        const store_file = try std.fs.path.join(allocator, &.{ buffer[0..length], "config", "permissions.json" });
        errdefer allocator.free(store_file);
        var project = try ops_mod.Project.createWithOptions(allocator, root, "empty", "Always", .{ .git = false });
        project.deinit();
        const session = try ops_mod.Session.open(allocator, blocking_io.io(), root);
        errdefer session.deinit();
        session.permissions_file = store_file;
        try session.loadDefaultScene();
        return .{
            .tmp = tmp,
            .root = root,
            .store_file = store_file,
            .session = session,
            .preview = preview_pane_mod.PreviewPane.init(allocator, harness.device.device, harness.device.queue, harness.device.instance, &harness.overlay.renderer, session),
            .store = .{ .allocator = allocator, .path = null, .current = .{}, .saved = .{} },
            .ctx = .{ .window = undefined, .now = 1.0, .dt = ops_mod.Session.fixed_dt, .settle_pass = true, .text_input_active = false, .fps = 60, .frame_ms = 16 },
            .harness = harness,
        };
    }

    fn deinit(self: *Fixture) void {
        self.preview.deinit();
        self.session.deinit();
        allocator.free(self.store_file);
        allocator.free(self.root);
        self.tmp.cleanup();
    }

    /// Three answers at fixed old times, so the dates on the page never move.
    fn seed(self: *Fixture) !void {
        const planted = try std.json.Stringify.valueAlloc(allocator, .{ .projects = .{.{ .path = self.session.project.root, .tools = .{
            .{ .tool = "run_lua", .allowed_at = 1784390400 },
            .{ .tool = "project_spawn_wave", .digest = "00000000000000ab", .allowed_at = 1784304000 },
            .{ .tool = "build_native", .allowed_at = 1784217600 },
        } }} }, .{});
        defer allocator.free(planted);
        try self.tmp.dir.createDirPath(io, "config");
        try self.tmp.dir.writeFile(io, .{ .sub_path = "config/permissions.json", .data = planted });
    }

    fn allows(self: *Fixture, key: permissions.Key) bool {
        return permissions.allowsIn(allocator, io, self.store_file, self.session.project.root, key);
    }

    pub fn draw(self: *Fixture) void {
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

    /// Wheel the sheet down until `tag` is on screen (Privacy is General's last section).
    fn reveal(self: *Fixture, tag: []const u8) !void {
        return self.wheelUntil(tag, -100);
    }

    /// Wheel the sheet back up until `tag` is on screen.
    fn revealAbove(self: *Fixture, tag: []const u8) !void {
        return self.wheelUntil(tag, 100);
    }

    fn wheelUntil(self: *Fixture, tag: []const u8, step: f32) !void {
        for (0..60) |_| {
            if (self.harness.window().tags.get(tag)) |found| {
                if (found.visible) return;
            }
            const sheet = self.harness.window().tags.get(settings_sheet.sheet_tag) orelse return error.TagNotFound;
            const middle = sheet.rect.center();
            try self.harness.open();
            try self.harness.moveTo(middle.x, middle.y);
            try self.harness.wheel(step);
            self.draw();
            try self.harness.close();
        }
        return error.TagNotVisible;
    }

    fn click(self: *Fixture, tag: []const u8) !void {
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

    fn page(self: *Fixture) *page_mod.Page {
        return &self.preview.settings_sheet.permissions_page;
    }

    /// Lint findings in this surface's own files, printed.
    fn ownFindings(self: *Fixture, label: []const u8) !usize {
        var lint = try self.harness.lintUi(self, allocator);
        defer lint.findings.deinit();
        defer lint.dump.deinit();
        var ours: usize = 0;
        for (lint.findings.items) |finding| {
            const mine = std.mem.endsWith(u8, finding.src_file, "settings_sheet.zig") or std.mem.endsWith(u8, finding.src_file, "permissions_settings_page.zig");
            if (!mine) continue;
            std.debug.print("{s} @{d}: {s}:{d} {s}: {s}\n", .{ label, self.harness.scale, finding.src_file, finding.src_line, @tagName(finding.rule), finding.message });
            ours += 1;
        }
        return ours;
    }
};

test "Settings > Permissions lists each tool with when, Remove makes one ask again, Ask again for everything makes all, at 1.0 and 1.75" {
    for ([_]f32{ 1, 1.75 }) |scale| {
        var harness = try harness_mod.openShared(allocator, @intFromFloat(1100 * scale), @intFromFloat(900 * scale));
        defer harness.deinit();
        harness.scale = scale;
        harness.fixed_clock = true;
        var fixture = try Fixture.init(&harness);
        defer fixture.deinit();
        try fixture.seed();
        try fixture.settle(6);
        fixture.preview.openSettings();
        try fixture.settle(6);

        // General's last section, Permissions, says how many.
        try fixture.reveal(page_mod.open_tag);
        try fixture.settle(4);
        var summary_buffer: [48]u8 = undefined;
        try expectEqualStrings("3 allowed · 0 denied", page_mod.summary(&summary_buffer, fixture.page()));
        try expectEqual(@as(usize, 0), try fixture.ownFindings("General > Permissions"));
        if (scale == 1.75) {
            try fixture.settle(24);
            try fixtures.blessTagged(&harness, &fixture, "settings_always_allowed@1.75", settings_sheet.sheet_tag, 8, &.{"settings_sheet.zig"}, 0);
        }

        // The page: newest first, each with when and a Remove.
        try fixture.click(page_mod.open_tag);
        try expect(fixture.preview.settings_sheet.page == .permissions);
        try expectEqual(@as(usize, 3), fixture.page().slice().len);
        try expectEqualStrings("run_lua", fixture.page().slice()[0].name());
        try expectEqualStrings("project_spawn_wave", fixture.page().slice()[1].name());
        try expect(fixture.harness.window().tags.get(page_mod.remove_tags[2]) != null);
        try expectEqual(@as(usize, 0), try fixture.ownFindings("Permissions page"));
        if (scale == 1.75) {
            // The pointer stays where "Permissions…" was, which lands on a
            // Remove once General grows (its Lanes section did): park it, so
            // the picture is the page and not wherever the click was.
            try fixture.harness.open();
            try fixture.harness.moveTo(1, 1);
            fixture.draw();
            try fixture.harness.close();
            try fixture.settle(24);
            try fixtures.blessTagged(&harness, &fixture, "settings_permissions@1.75", settings_sheet.sheet_tag, 8, &.{ "settings_sheet.zig", "permissions_settings_page.zig" }, 0);
        }

        // Remove the first: it asks again, the others still do not.
        try fixture.click(page_mod.remove_tags[0]);
        try expect(!fixture.allows(.of("mcp__zigame__run_lua")));
        try expect(fixture.allows(.of("mcp__zigame__build_native")));
        try expect(fixture.allows(.{ .tool = "project_spawn_wave", .digest = 0xab }));
        try expectEqual(@as(usize, 2), fixture.page().slice().len);
        try expect(std.mem.indexOf(u8, fixture.page().message(), "run_lua asks again") != null);
        try expect(fixture.harness.window().tags.get(page_mod.message_tag) != null);

        // Ask again for everything.
        try fixture.click(page_mod.reset_tag);
        try expect(!fixture.allows(.of("build_native")));
        try expect(!fixture.allows(.{ .tool = "project_spawn_wave", .digest = 0xab }));
        try expectEqual(@as(usize, 0), fixture.page().slice().len);
        try expectEqual(@as(usize, 0), try fixture.ownFindings("Permissions page, empty"));

        // Back to General, which now says so.
        try fixture.click(page_mod.back_tag);
        try expect(fixture.preview.settings_sheet.page == .general);
        try expectEqualStrings("Nothing yet", page_mod.summary(&summary_buffer, fixture.page()));
        // Nothing of it is a project change: no edit to record, no file in the project.
        try expectEqual(@as(usize, 0), fixture.preview.direct_edits.count());
        try expect(!fixture.session.project.exists("permissions.json"));
    }
}

test "/permissions' hand-over opens Settings straight on the page" {
    var harness = try harness_mod.openShared(allocator, 1100, 900);
    defer harness.deinit();
    var fixture = try Fixture.init(&harness);
    defer fixture.deinit();
    try fixture.seed();
    var chat = try chat_pane.ChatPane.initDemo(allocator, fixture.session);
    defer chat.deinit();
    // What the chat's `/permissions` leaves for the shell between frames.
    chat.sheet_request = .{ .which = .permissions };
    shell.Shell.handOverSheets(&chat, &fixture.preview);
    try fixture.settle(6);
    try expect(fixture.preview.settings_sheet.open);
    try expect(fixture.preview.settings_sheet.page == .permissions);
    try expectEqual(@as(usize, 3), fixture.page().slice().len);
    try expect(fixture.harness.window().tags.get(page_mod.back_tag) != null);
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
    while (presses < 240) : (presses += 1) {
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

fn typeInto(fixture: *Fixture, tag: []const u8, text: []const u8) !void {
    try fixture.click(tag);
    try fixture.harness.open();
    try fixture.harness.typeText(text);
    fixture.draw();
    try fixture.harness.close();
    try fixture.settle(2);
}

fn denies(self: *Fixture, tool: []const u8) bool {
    return permissions.deniesIn(allocator, io, self.store_file, self.session.project.root, tool);
}

test "D49: Settings > Permissions adds a picked tool to Always denied and a typed one to Always allowed for every project, at 800x600 at 1.0 and 1.75, lint clean, every control on the keyboard" {
    for ([_]f32{ 1, 1.75 }) |scale| {
        var harness = try harness_mod.openShared(allocator, @intFromFloat(800 * scale), @intFromFloat(600 * scale));
        defer harness.deinit();
        harness.scale = scale;
        harness.fixed_clock = true;
        var fixture = try Fixture.init(&harness);
        defer fixture.deinit();
        try fixture.seed();
        try fixture.settle(6);
        fixture.preview.openSettings();
        try fixture.settle(6);

        // The door is General's last section, Permissions.
        try fixture.reveal(page_mod.open_tag);
        try fixture.click(page_mod.open_tag);
        try expect(fixture.preview.settings_sheet.page == .permissions);

        // A suggestion fills the field; Deny puts it on Always denied.
        try fixture.click(page_mod.suggestion_tags[0]);
        try expectEqualStrings("Bash", fixture.page().typedName());
        try fixture.click(page_mod.deny_tag);
        try expect(denies(&fixture, "Bash"));
        try expectEqual(@as(usize, 1), fixture.page().deniedSlice().len);
        try expectEqualStrings("Bash", fixture.page().deniedSlice()[0].name());
        try expectEqualStrings("", fixture.page().typedName());

        // A typed name, for every project: honoured in another project too.
        try typeInto(&fixture, page_mod.field_tag, "WebFetch");
        try fixture.click(page_mod.all_projects_tag);
        try expect(fixture.page().all_projects);
        try fixture.click(page_mod.allow_tag);
        try expect(permissions.allowsIn(allocator, io, fixture.store_file, "/somewhere/else", .of("WebFetch")));
        var found_every = false;
        for (fixture.page().slice()) |*entry| {
            if (std.mem.eql(u8, entry.name(), "WebFetch")) found_every = entry.all_projects;
        }
        try expect(found_every);
        var summary_buffer: [48]u8 = undefined;
        try expectEqualStrings("4 allowed · 1 denied", page_mod.summary(&summary_buffer, fixture.page()));

        // The plan card and a question can never be on a list.
        try typeInto(&fixture, page_mod.field_tag, "ask_person");
        try fixture.click(page_mod.allow_tag);
        try expect(fixture.page().message_is_problem);
        try expect(!fixture.allows(.of("ask_person")));

        try expectEqual(@as(usize, 0), try fixture.ownFindings("Permissions page at 800x600"));
        if (scale == 1.75) {
            // Both lists in the picture: the top of Always allowed in view.
            try fixture.revealAbove(page_mod.remove_tags[0]);
            try fixture.settle(24);
            try fixtures.blessTagged(&harness, &fixture, "settings_permissions_lists@1.75", settings_sheet.sheet_tag, 8, &.{ "settings_sheet.zig", "permissions_settings_page.zig" }, 0);
        }

        // Every control is on the keyboard: Remove on both lists, a
        // suggestion, Allow and Deny (with a name typed), the switch and Back.
        // "Web" leaves suggestions (WebFetch, WebSearch) and a name to add.
        fixture.page().setTyped("Web");
        try fixture.settle(2);
        try tabReaches(&fixture, &.{ page_mod.remove_tags[0], page_mod.remove_denied_tags[0], page_mod.suggestion_tags[0], page_mod.allow_tag, page_mod.deny_tag, page_mod.bypass_tag, page_mod.back_tag });

        // Remove on Always denied: Bash asks again.
        try fixture.click(page_mod.remove_denied_tags[0]);
        try expect(!denies(&fixture, "Bash"));
        try expectEqual(@as(usize, 0), fixture.page().deniedSlice().len);
    }
}

test "D49: Skip every permission prompt asks first — Cancel leaves it off, Skip every prompt turns it on, Turn off asks again; an untrusted project is told to trust it first" {
    var harness = try harness_mod.openShared(allocator, @intFromFloat(800 * 1.75), @intFromFloat(600 * 1.75));
    defer harness.deinit();
    harness.scale = 1.75;
    harness.fixed_clock = true;
    var fixture = try Fixture.init(&harness);
    defer fixture.deinit();
    try fixture.settle(6);
    fixture.preview.openSettings();
    try fixture.settle(6);
    try fixture.click(page_mod.open_tag);
    const root = fixture.session.project.root;

    // The button only opens the confirmation, which says what runs unasked.
    try fixture.click(page_mod.bypass_tag);
    try expect(fixture.page().confirming);
    try expect(!permissions.bypassIn(allocator, io, fixture.store_file, root));
    try expect(fixture.harness.window().tags.get(page_mod.bypass_confirm_tag) != null);
    try fixture.reveal(page_mod.bypass_confirm_tag);
    try fixture.settle(4);
    try expectEqual(@as(usize, 0), try fixture.ownFindings("the confirmation"));
    try fixture.settle(24);
    try fixtures.blessTagged(&harness, &fixture, "settings_permissions_confirm@1.75", settings_sheet.sheet_tag, 8, &.{ "settings_sheet.zig", "permissions_settings_page.zig" }, 0);

    // Cancel: still off.
    try fixture.click(page_mod.bypass_cancel_tag);
    try expect(!fixture.page().confirming);
    try expect(!permissions.bypassIn(allocator, io, fixture.store_file, root));
    try expect(!fixture.page().skipping());

    // Skip every prompt: on, kept for the person — nothing in the project.
    try fixture.click(page_mod.bypass_tag);
    try fixture.click(page_mod.bypass_confirm_tag);
    try expect(permissions.bypassIn(allocator, io, fixture.store_file, root));
    try expect(fixture.page().skipping());
    var summary_buffer: [48]u8 = undefined;
    try expectEqualStrings("Every prompt skipped", page_mod.summary(&summary_buffer, fixture.page()));
    try expect(!fixture.session.project.exists("permissions.json"));
    try expectEqual(@as(usize, 0), fixture.preview.direct_edits.count());

    // Turn off.
    try fixture.click(page_mod.bypass_off_tag);
    try expect(!permissions.bypassIn(allocator, io, fixture.store_file, root));
    try expect(!fixture.page().skipping());

    // An untrusted project: no way on, and it says why.
    fixture.session.trusted = false;
    fixture.page().show(fixture.session, allocator);
    try fixture.settle(4);
    try expect(fixture.harness.window().tags.get(page_mod.bypass_tag) == null);
    try expect(!fixture.page().trusted);
}
