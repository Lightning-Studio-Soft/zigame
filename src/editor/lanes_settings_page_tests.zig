//! Settings → Lanes, driven through the preview pane in the
//! headless harness: the limit's buttons and the upload box change the
//! person's `lanes.json` (a scratch one, `Host.settings_file`) through
//! `lane_keep`, the caption names the remote, nothing in the project changes,
//! and the rows lint clean at 1.0 and 1.75.
const std = @import("std");
const dvui = @import("dvui");
const ds = @import("dvui_ds");
const harness_mod = @import("pane_test_harness.zig");
const preview_pane_mod = @import("preview_pane.zig");
const settings_sheet = @import("settings_sheet.zig");
const page_mod = @import("lanes_settings_page.zig");
const context_mod = @import("context.zig");
const ui_lint = @import("ui_lint.zig");
const slash = @import("slash_commands.zig");
const ops_mod = @import("../ops/ops.zig");
const keep = @import("../lanes/keep.zig");
const git_mod = @import("../history/git.zig");
const blocking_io = @import("../util/blocking_io.zig");

const Session = ops_mod.Session;
const Project = ops_mod.Project;
const Harness = harness_mod.Harness;
const allocator = std.testing.allocator;
const io = std.testing.io;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

test "Settings > Lanes sets how many lane copies are kept and their upload, in the person's own file, and names the remote, at 1.0 and 1.75" {
    for ([_]f32{ 1, 1.75 }) |scale| {
        var harness = try harness_mod.openShared(allocator, @intFromFloat(1280 * scale), @intFromFloat(900 * scale));
        defer harness.deinit();
        harness.scale = scale;
        harness.fixed_clock = true;
        var fixture = try Fixture.init(&harness);
        defer fixture.deinit();
        try fixture.settle(4);
        fixture.preview.openSettings();
        fixture.preview.settings_sheet.go(.lanes, fixture.session, allocator);
        try fixture.settle(6);

        // Read when the sheet opened: the defaults, the remote, no file yet.
        const lanes = &fixture.preview.settings_sheet.lanes_section;
        try expect(lanes.read);
        try expectEqual(keep.default_max_kept, lanes.max_kept);
        try expect(!lanes.upload);
        try expectEqualStrings("origin", lanes.remote());
        var buffer: [240]u8 = undefined;
        try expect(std.mem.indexOf(u8, page_mod.captionText(&buffer, lanes), "Uploads go to origin.") != null);
        try fixture.reveal(page_mod.limit_tags[1]);
        try fixture.settle(4);
        try fixture.expectCleanLint(scale);

        // 5: written to the person's file, said on the strip.
        try fixture.click(page_mod.limit_tags[1]);
        try expectEqual(@as(u32, 5), lanes.max_kept);
        try expectEqual(@as(u32, 5), keep.load(fixture.scratch(), io, fixture.settings_file).max_kept);
        // Upload on.
        try fixture.click(page_mod.upload_tag);
        try expect(lanes.upload);
        const stored = keep.load(fixture.scratch(), io, fixture.settings_file);
        try expect(stored.upload);
        try expectEqual(@as(u32, 5), stored.max_kept);
        try fixture.expectCleanLint(scale);

        // Nothing of the project changed: no checkpoint, no file.
        try expectEqual(@as(usize, 0), fixture.preview.direct_edits.count());
        try expect(!fixture.session.project.exists(keep.file_name));
    }
}

const Fixture = struct {
    tmp: std.testing.TmpDir,
    arena_state: std.heap.ArenaAllocator,
    root: []const u8,
    settings_file: []const u8,
    session: *Session,
    preview: preview_pane_mod.PreviewPane,
    ctx: context_mod.Context,
    harness: *Harness,

    fn init(harness: *Harness) !Fixture {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var arena_state: std.heap.ArenaAllocator = .init(allocator);
        errdefer arena_state.deinit();
        const arena = arena_state.allocator();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(io, &buffer);
        const sandbox = try arena.dupe(u8, buffer[0..length]);
        const root = try std.fs.path.join(arena, &.{ sandbox, "proj" });
        const settings_file = try std.fs.path.join(arena, &.{ sandbox, "config", "zigame", keep.file_name });
        var project = try Project.createWithOptions(allocator, root, "sandbox3d", "Lanes", .{ .git = true });
        project.deinit();
        // A remote by path, never the network: only its name is read here.
        var runner: git_mod.Runner = .{ .io = io, .root = root };
        if (!(runner.succeeds(arena, &.{ "remote", "add", "origin", sandbox }) catch false)) return error.SkipZigTest;
        const session = try Session.open(allocator, blocking_io.io(), root);
        errdefer session.deinit();
        // ⚠ Before the sheet reads it: never the person's own file.
        session.lanes.settings_file = settings_file;
        try session.loadDefaultScene();
        return .{
            .tmp = tmp,
            .arena_state = arena_state,
            .root = root,
            .settings_file = settings_file,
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
        self.arena_state.deinit();
        self.tmp.cleanup();
    }

    fn scratch(self: *Fixture) std.mem.Allocator {
        return self.arena_state.allocator();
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

    /// Wheel the page down until `tag` is on screen.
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

    /// No layout finding in the section's file, and nothing it draws cut short.
    fn expectCleanLint(self: *Fixture, scale: f32) !void {
        const file = "lanes_settings_page.zig";
        var lint = try self.harness.lintUi(self, allocator);
        defer lint.dump.deinit();
        defer lint.findings.deinit();
        var ours: usize = 0;
        for (lint.findings.items) |finding| {
            if (!std.mem.endsWith(u8, finding.src_file, file)) continue;
            std.debug.print("lanes settings lint @{d}: {s}:{d}: {s}: {s}\n", .{ scale, finding.src_file, finding.src_line, @tagName(finding.rule), finding.message });
            ours += 1;
        }
        const widgets = lint.dump.frame.widgets;
        for (widgets) |*widget| {
            if (!widget.visible or !std.mem.endsWith(u8, widget.src_file, file)) continue;
            const cut = ui_lint.wordsCut(widgets, widget);
            if (cut == 0) continue;
            std.debug.print("lanes settings @{d}: \"{s}\" at {s}:{d} is cut by {d:.2} px\n", .{ scale, widget.text[0..@min(widget.text.len, 60)], widget.src_file, widget.src_line, cut });
            ours += 1;
        }
        try expectEqual(@as(usize, 0), ours);
    }
};

test "/lane_keep says the kept-copies settings and changes them, a number and on|off in either order, and refuses what is neither" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const base = buffer[0..try tmp.dir.realPath(io, &buffer)];
    const root = try std.fs.path.join(arena, &.{ base, "proj" });
    const file = try std.fs.path.join(arena, &.{ base, "config", keep.file_name });
    var project = try Project.createWithOptions(allocator, root, "empty", "proj", .{ .git = true });
    project.deinit();
    const session = try Session.open(allocator, io, root);
    defer session.deinit();
    session.lanes.settings_file = file;

    const said = try slash.run(arena, session, "/lane_keep", .{});
    try expect(!said.done.failed);
    try expect(std.mem.indexOf(u8, said.done.text, "keeps up to 20 lane copies as forks (0 now)") != null);
    const set = try slash.run(arena, session, "/lane_keep on 5", .{});
    try expect(!set.done.failed);
    try expect(std.mem.indexOf(u8, set.done.text, "keeps up to 5 lane copies") != null);
    const stored = keep.load(arena, io, file);
    try expectEqual(@as(u32, 5), stored.max_kept);
    try expect(stored.upload);
    const refused = try slash.run(arena, session, "/lane_keep lots", .{});
    try expect(refused.done.failed);
    try expect(std.mem.indexOf(u8, refused.done.text, "lots is neither a number of copies nor on|off") != null);
    const too_many = try slash.run(arena, session, "/lane_keep 5000", .{});
    try expect(too_many.done.failed);
    try expect(std.mem.indexOf(u8, too_many.done.text, "the limit of kept lane copies is 0 to 1000") != null);
    try expectEqual(@as(u32, 5), keep.load(arena, io, file).max_kept);
}
