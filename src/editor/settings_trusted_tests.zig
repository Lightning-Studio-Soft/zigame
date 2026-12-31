//! **Settings → Privacy → Trusted projects** (docs/PRIVACY.md → "Trusting a project"): every folder
//! this person trusted is listed with Remove, a removed one is unknown again
//! (so the card asks the next time it opens), and the section lints clean at
//! 1.0 and 1.75. The list is a file of the test's own, never the person's.
const std = @import("std");
const ds = @import("dvui_ds");
const settings = @import("settings.zig");
const settings_sheet = @import("settings_sheet.zig");
const trusted_projects = @import("trusted_projects.zig");
const preview_pane_mod = @import("preview_pane.zig");
const context_mod = @import("context.zig");
const harness_mod = @import("pane_test_harness.zig");
const ops_mod = @import("../ops/ops.zig");
const blocking_io = @import("../util/blocking_io.zig");
const whole_file_testing = @import("../util/whole_file_testing.zig");

const allocator = std.testing.allocator;
const io = std.testing.io;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

const digest: []const u8 = &@as([64]u8, @splat('d'));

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
        const store_file = try std.fs.path.join(allocator, &.{ buffer[0..length], "config", "trusted.json" });
        errdefer allocator.free(store_file);
        var project = try ops_mod.Project.createWithOptions(allocator, root, "empty", "Trusted", .{ .git = false });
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

    /// Wheel the sheet down until `tag` is on screen.
    fn reveal(self: *Fixture, tag: []const u8) !void {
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
};

test "Settings lists the trusted projects, and Remove makes the trust card ask again" {
    for ([_]f32{ 1, 1.75 }) |scale| {
        var harness = try harness_mod.openShared(allocator, 1100, 900);
        defer harness.deinit();
        harness.scale = scale;
        var fixture = try Fixture.init(&harness);
        defer fixture.deinit();
        try expect(trusted_projects.remember(allocator, io, fixture.store_file, "D:\\games\\First Game", digest));
        try expect(trusted_projects.remember(allocator, io, fixture.store_file, "D:\\games\\Second Game", digest));
        fixture.preview.settings_sheet.privacy_page.file_override = fixture.store_file;
        try fixture.settle(4);
        fixture.preview.openSettings();
        fixture.preview.settings_sheet.go(.privacy, fixture.session, allocator);
        try fixture.settle(6);
        try fixture.reveal(settings_sheet.trusted_remove_tags[1]);
        try fixture.settle(4);

        var lint = try harness.lintUi(&fixture, allocator);
        defer lint.findings.deinit();
        defer lint.dump.deinit();
        var ours: usize = 0;
        for (lint.findings.items) |finding| {
            if (!settings_sheet.isOwnSource(finding.src_file)) continue;
            std.debug.print("trusted projects @{d}: {s}:{d} {s}: {s}\n", .{ scale, finding.src_file, finding.src_line, @tagName(finding.rule), finding.message });
            ours += 1;
        }
        try expectEqual(@as(usize, 0), ours);

        // Another zigame hangs with the list: the folder is still trusted, and the page says so.
        const page = &fixture.preview.settings_sheet.privacy_page;
        {
            var hung: whole_file_testing.Hung = try .begin(io, fixture.store_file);
            defer hung.end(io);
            try fixture.click(settings_sheet.trusted_remove_tags[0]);
        }
        try expect(page.refused);
        try expectEqual(@as(usize, 2), page.trusted.?.items().len);

        // Newest first: row 0 is the second folder trusted.
        try fixture.click(settings_sheet.trusted_remove_tags[0]);
        try expect(!page.refused);
        var list = trusted_projects.loadFile(allocator, io, fixture.store_file);
        defer list.deinit();
        try expectEqual(@as(usize, 1), list.items().len);
        try expectEqual(trusted_projects.Standing.unknown, list.standing("D:\\games\\Second Game", digest));
        try expectEqual(trusted_projects.Standing.trusted, list.standing("D:\\games\\First Game", digest));
    }
}

test "a newcomer's trusted projects in deep folders keep their names and their Remove in view" {
    const deep = "/home/alex/Documents/Game projects/summer jam 2026/first attempts/the forest ones";
    for ([_]f32{ 1, 1.75 }) |scale| {
        var harness = try harness_mod.openShared(allocator, 1100, 900);
        defer harness.deinit();
        harness.scale = scale;
        var fixture = try Fixture.init(&harness);
        defer fixture.deinit();
        try expect(trusted_projects.remember(allocator, io, fixture.store_file, deep ++ "/Fox Game", digest));
        try expect(trusted_projects.remember(allocator, io, fixture.store_file, deep ++ "/Mushroom Forest", digest));
        fixture.preview.settings_sheet.privacy_page.file_override = fixture.store_file;
        try fixture.settle(4);
        fixture.preview.openSettings();
        fixture.preview.settings_sheet.go(.privacy, fixture.session, allocator);
        try fixture.settle(6);
        try fixture.reveal(settings_sheet.trusted_remove_tags[1]);
        try fixture.settle(4);

        // Each row's Remove is whole and inside the sheet.
        const sheet = harness.window().tags.get(settings_sheet.sheet_tag) orelse return error.TagNotFound;
        for (settings_sheet.trusted_remove_tags[0..2]) |tag| {
            const remove = harness.window().tags.get(tag) orelse return error.TagNotFound;
            if (!remove.visible or remove.rect.w < 1 or remove.rect.x + remove.rect.w > sheet.rect.x + sheet.rect.w + 0.5) {
                std.debug.print("@{d}: {s} at x {d} w {d}, the sheet ends at {d}\n", .{ scale, tag, remove.rect.x, remove.rect.w, sheet.rect.x + sheet.rect.w });
                return error.RemoveOutOfView;
            }
        }
        // Each row starts with its folder's name, so the cut end is the parent's.
        var out: std.Io.Writer.Allocating = .init(allocator);
        defer out.deinit();
        try harness.dumpUi(&fixture, &out.writer, .tree);
        for ([_][]const u8{ "\"Fox Game · /home/alex/", "\"Mushroom Forest · /home/alex/" }) |row| {
            if (std.mem.indexOf(u8, out.written(), row) == null) {
                std.debug.print("@{d}: no row starts {s}\n", .{ scale, row });
                return error.RowWithoutItsName;
            }
        }
    }
}
