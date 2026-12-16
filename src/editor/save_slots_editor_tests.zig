//! **The slot picker, built the way a non-developer builds it** (docs/UI.md →
//! "Saved games: the slot picker"): from the screen's Add palette and the
//! drawer's reaction rows, with the pane harness's real pointer and keys, at
//! 1.0 and 1.75 — then played in the same editor preview with the mouse.
//!
//! The engine half (the rows, the order, the confirmation, the load) is
//! `src/ops/save_picker_tests.zig`; this file proves the two editor claims:
//! the palette offers the widget, and a person can finish wiring it without
//! typing JSON.
const std = @import("std");
const ops = @import("../ops/ops.zig");
const components = @import("../components/mod.zig");
const screen_layout = @import("../ui/layout.zig");
const drawer = @import("inspect_drawer.zig");
const rows = @import("reactions_editor.zig");
const PreviewPane = @import("preview_pane.zig").PreviewPane;
const Context = @import("context.zig").Context;
const Harness = @import("pane_test_harness.zig").Harness;
const allocator = std.testing.allocator;

const Fixture = struct {
    tmp: std.testing.TmpDir,
    session: *ops.Session,
    pane: PreviewPane,
    tick: bool = false,
    ctx: Context = .{ .window = undefined, .now = 1, .dt = ops.Session.fixed_dt, .settle_pass = true, .text_input_active = false, .fps = 60, .frame_ms = 16 },

    /// The top-down template, its title open for editing WITHOUT the picker
    /// the template ships — so everything picker-shaped below came from the
    /// palette.
    fn init(harness: *Harness) !Fixture {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var path: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(std.testing.io, &path);
        var project = try ops.Project.createWithOptions(allocator, path[0..length], "top_down_2d", "Slots", .{ .git = false });
        defer project.deinit();
        const session = try ops.Session.open(allocator, std.testing.io, path[0..length]);
        errdefer session.deinit();
        try session.ops().loadScene("ui/title.json");
        var doomed: [4]u32 = undefined;
        var count: usize = 0;
        for (session.world.entitiesWith(components.SaveSlots)) |entity| {
            doomed[count] = entity;
            count += 1;
        }
        for (doomed[0..count]) |entity| try session.ops().destroy(entity);
        try session.ops().saveScene("ui/title.json");
        return .{ .tmp = tmp, .session = session, .pane = PreviewPane.init(allocator, harness.device.device, harness.device.queue, harness.device.instance, &harness.overlay.renderer, session) };
    }

    fn deinit(self: *Fixture) void {
        self.pane.deinit();
        self.session.deinit();
        self.tmp.cleanup();
    }

    pub fn draw(self: *Fixture) void {
        self.pane.draw(&self.ctx);
        if (self.tick) self.session.tick(ops.Session.fixed_dt);
        self.ctx.now += ops.Session.fixed_dt;
    }

    fn find(self: *Fixture, name: []const u8) !u32 {
        var iter = self.session.world.entityIterator();
        while (iter.next()) |entity| {
            if (std.mem.eql(u8, self.session.world.getName(entity) orelse "", name)) return entity;
        }
        return error.NoSuchEntity;
    }
};

const Clip = enum { panel, palette, window };

/// One lint finding's identity: where it comes from and which rule.
fn findingKey(file: []const u8, line: u32, rule: usize) u64 {
    var hasher = std.hash.Wyhash.init(rule);
    hasher.update(file);
    hasher.update(std.mem.asBytes(&line));
    return hasher.final();
}

/// Click the widget tagged `tag`, scrolling its list until it is on screen —
/// the pointer a person moves, not a call into the drawer.
fn click(harness: *Harness, fixture: *Fixture, tag: []const u8, where: Clip) !void {
    for (0..64) |_| {
        try harness.open();
        errdefer if (harness.encoder != null) harness.close() catch {};
        const found = @import("dvui").tagGet(tag) orelse {
            std.debug.print("control missing: {s}\n", .{tag});
            return error.TagNotFound;
        };
        const clip = switch (where) {
            .panel => fixture.pane.drawer.panelMeasure().viewport,
            .palette => fixture.pane.drawer.chrome.tree_list,
            .window => @import("dvui").Rect.Physical{ .x = 0, .y = 0, .w = @floatFromInt(harness.width), .h = @floatFromInt(harness.height) },
        };
        const top = @max(clip.y + 2, found.rect.y);
        const bottom = @min(clip.y + clip.h - 2, found.rect.y + found.rect.h);
        const visible = found.visible and bottom - top > @min(found.rect.h * 0.75, 12);
        if (visible) {
            try harness.moveTo(found.rect.center().x, (top + bottom) / 2);
            try harness.press();
            try harness.release();
        } else {
            try harness.moveTo(clip.center().x, clip.center().y);
            try harness.wheel(if (found.rect.center().y < clip.center().y) 100 else -100);
        }
        fixture.draw();
        try harness.close();
        try harness.settle(fixture, 5);
        if (visible) return;
    }
    std.debug.print("control unreachable: {s}\n", .{tag});
    return error.TagNotVisible;
}

/// Add from the screen's palette under `parent`, as the Add button does.
fn spawn(harness: *Harness, fixture: *Fixture, tag: []const u8, parent: u32) !u32 {
    fixture.pane.drawer.state.selectAndOpen(parent);
    fixture.pane.drawer.palette_at_root = false;
    fixture.pane.drawer.openPalette();
    try harness.settle(fixture, 5);
    try click(harness, fixture, tag, .palette);
    try std.testing.expect(!fixture.pane.drawer.palette_open);
    return fixture.pane.drawer.state.selected() orelse error.NoSelection;
}

fn pick(harness: *Harness, fixture: *Fixture, tag: []const u8, labels: []const []const u8, wanted: []const u8) !void {
    const index = for (labels, 0..) |label, i| {
        if (std.mem.eql(u8, label, wanted)) break i;
    } else return error.NoSuchChoice;
    try click(harness, fixture, tag, .panel);
    try click(harness, fixture, drawer.item_tags[index], .window);
}

fn typeInto(harness: *Harness, fixture: *Fixture, tag: []const u8, text: []const u8) !void {
    try click(harness, fixture, tag, .panel);
    try harness.open();
    errdefer if (harness.encoder != null) harness.close() catch {};
    try harness.selectAll();
    fixture.draw();
    try harness.close();
    try harness.open();
    try harness.typeText(text);
    fixture.draw();
    try harness.close();
    try harness.settle(fixture, 5);
    try harness.open();
    try harness.pressKey(.enter);
    fixture.draw();
    try harness.close();
    try harness.settle(fixture, 5);
}

test "Continue and Save slots come from the screen palette, take a reaction row in the drawer, and a click in the preview loads" {
    const device = try @import("../gpu/headless.zig").sharedDevice();
    for ([_]f32{ 1, 1.75 }) |scale| {
        var harness = try Harness.initOn(allocator, device.*, 1600, 1200);
        defer harness.deinit();
        harness.scale = scale;
        var fixture = try Fixture.init(&harness);
        defer fixture.deinit();
        try harness.settle(&fixture, 5);
        const backdrop = try fixture.find("Backdrop");

        // What the editor's lint says about an ordinary Button's card in this
        // window: the yardstick for the picker's card below.
        var baseline: std.AutoHashMap(u64, void) = .init(allocator);
        defer baseline.deinit();
        {
            const button = try spawn(&harness, &fixture, "palette.button", backdrop);
            var lint = try harness.lintUi(&fixture, allocator);
            defer lint.findings.deinit();
            defer lint.dump.deinit();
            for (lint.findings.items) |finding| try baseline.put(findingKey(finding.src_file, finding.src_line, @backingInt(finding.rule)), {});
            try fixture.session.ops().destroy(button);
            try harness.settle(&fixture, 3);
        }

        // Two palette rows, two clicks: a Continue and a list, each already a
        // `SaveSlots` that closes the screen it is on when it loads.
        const resume_game = try spawn(&harness, &fixture, "palette.continue", backdrop);
        const saves = try spawn(&harness, &fixture, "palette.save_slots", backdrop);
        const continue_widget = fixture.session.world.getComponent(resume_game, components.SaveSlots).?;
        try std.testing.expectEqual(components.SaveSlotsMode.latest, continue_widget.mode);
        try std.testing.expectEqualStrings("Continue", continue_widget.getRowText());
        try std.testing.expectEqual(components.SaveSlotsMode.list, fixture.session.world.getComponent(saves, components.SaveSlots).?.mode);
        // The drawer showing the new widget's card, and the preview with its
        // placeholder, add no layout finding of their own (the editor's lint).
        // At 1.75 the shared dropdown already has sub-pixel edges on EVERY
        // card (a Button's included), so what is asserted is "nothing a
        // Button's card does not also have", measured in this very window.
        {
            var lint = try harness.lintUi(&fixture, allocator);
            defer lint.findings.deinit();
            defer lint.dump.deinit();
            var novel: usize = 0;
            for (lint.findings.items) |finding| {
                if (baseline.contains(findingKey(finding.src_file, finding.src_line, @backingInt(finding.rule)))) continue;
                std.debug.print("slots @{d}: {s}:{d} {s}: {s}\n", .{ scale, finding.src_file, finding.src_line, @tagName(finding.rule), finding.message });
                novel += 1;
            }
            try std.testing.expectEqual(@as(usize, 0), novel);
        }

        // The one thing the palette cannot know: where the game goes next.
        // A second reaction row on the list, with the drawer's own controls.
        fixture.pane.drawer.state.selectAndOpen(saves);
        try harness.settle(&fixture, 5);
        try click(&harness, &fixture, rows.add_tag, .panel);
        try click(&harness, &fixture, rows.down_tag, .panel);
        try pick(&harness, &fixture, rows.on_tag, &rows.kind_labels, "click");
        try pick(&harness, &fixture, rows.do_tag, &rows.action_labels, "show screen");
        try typeInto(&harness, &fixture, rows.target_tag, "hud");
        const list = fixture.session.world.getComponent(saves, components.SaveSlots).?;
        try std.testing.expectEqual(@as(u8, 2), list.reaction_count);

        // In the editor the file has no saves to read: both widgets draw a
        // placeholder where their rows will go, and nothing overlaps.
        {
            var nodes: std.ArrayList(screen_layout.Node) = .empty;
            defer nodes.deinit(allocator);
            try screen_layout.layout(allocator, &fixture.session.world, .{ .width = 1280, .height = 720, .theme = &fixture.session.theme, .measure = screen_layout.syntheticMeasure() }, &nodes);
            var placeholders: usize = 0;
            for (nodes.items) |node| {
                if (node.kind == .save_slots and node.border > 0) placeholders += 1;
            }
            try std.testing.expectEqual(@as(usize, 2), placeholders);
        }
        try fixture.session.ops().saveScene("ui/title.json");

        // Play it: a save exists (made with no pickup taken), the game has
        // moved on since, and the title comes up with a Continue; a click on
        // it in the running preview loads the save and closes the title.
        try fixture.session.loadDefaultScene();
        try fixture.session.ops().saveGame(.{ .slot = "slot1" });
        try fixture.session.ops().setVariable(.{ .name = "coins", .number = 2 });
        fixture.tick = true;
        try fixture.session.ops().setPlayState(.playing);
        fixture.session.showStartScreens();
        try harness.settle(&fixture, 10);
        const view = fixture.pane.content_rect.?;
        fixture.session.ui_width = @intFromFloat(view.w);
        fixture.session.ui_height = @intFromFloat(view.h);
        try harness.settle(&fixture, 2);
        const laid = try fixture.session.ops().screenLayout(allocator, .{ .screen = "title", .width = fixture.session.ui_width, .height = fixture.session.ui_height });
        defer ops.Session.freeScreenLayout(allocator, laid);
        for (laid.findings) |finding| std.debug.print("title @{d}: {s} {s}: {s}\n", .{ scale, finding.rule, finding.widget, finding.detail });
        try std.testing.expectEqual(@as(usize, 0), laid.findings.len);
        var clicked = false;
        for (laid.widgets) |widget| {
            if (!std.mem.eql(u8, widget.name, "slot1.continue")) continue;
            try std.testing.expectEqualStrings("Continue", widget.text);
            try harness.clickAt(&fixture, view.x + widget.x + widget.w / 2, view.y + widget.y + widget.h / 2);
            fixture.session.tick(ops.Session.fixed_dt);
            clicked = true;
        }
        try std.testing.expect(clicked);
        try std.testing.expect(fixture.session.screens.find("title") == null);
        try std.testing.expectEqual(@as(?f64, 0), components.variables_mod.getNumber(&fixture.session.world, "coins"));
    }
}
