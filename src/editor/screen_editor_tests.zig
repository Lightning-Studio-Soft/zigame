//! Phase 11 editor gate: real pointer events over a plain-file screen.
const std = @import("std");
const ops = @import("../ops/ops.zig");
const components = @import("../components/mod.zig");
const screen_layout = @import("../ui/layout.zig");
const drawer = @import("inspect_drawer.zig");
const PreviewPane = @import("preview_pane.zig").PreviewPane;
const Context = @import("context.zig").Context;
const Harness = @import("pane_test_harness.zig").Harness;
const allocator = std.testing.allocator;

/// The gate uses the visible palette and property controls. Scene setup only
/// supplies empty files and the template's game; no widget JSON is supplied.
const ScreenAuthor = struct {
    harness: *Harness,
    fixture: *Fixture,
    const Clip = enum { panel, palette, window };

    fn settle(self: ScreenAuthor) !void {
        try self.harness.settle(self.fixture, 5);
    }

    fn click(self: ScreenAuthor, tag: []const u8, where: Clip) !void {
        for (0..64) |_| {
            try self.harness.open();
            errdefer if (self.harness.encoder != null) self.harness.close() catch {};
            const found = @import("dvui").tagGet(tag) orelse {
                std.debug.print("authoring control missing: {s}\n", .{tag});
                return error.TagNotFound;
            };
            const clip = switch (where) {
                .panel => self.fixture.pane.drawer.panelMeasure().viewport,
                .palette => self.fixture.pane.drawer.chrome.tree_list,
                .window => @import("dvui").Rect.Physical{ .x = 0, .y = 0, .w = @floatFromInt(self.harness.width), .h = @floatFromInt(self.harness.height) },
            };
            const top = @max(clip.y + 2, found.rect.y);
            const bottom = @min(clip.y + clip.h - 2, found.rect.y + found.rect.h);
            const visible = found.visible and bottom - top > @min(found.rect.h * 0.75, 12);
            if (visible) {
                try self.harness.moveTo(found.rect.center().x, (top + bottom) / 2);
                try self.harness.press();
                try self.harness.release();
            } else {
                try self.harness.moveTo(clip.center().x, clip.center().y);
                try self.harness.wheel(if (found.rect.center().y < clip.center().y) 100 else -100);
            }
            self.fixture.draw();
            try self.harness.close();
            try self.settle();
            if (visible) return;
        }
        std.debug.print("authoring control unreachable: {s}\n", .{tag});
        return error.TagNotVisible;
    }

    fn typeInto(self: ScreenAuthor, tag: []const u8, text: []const u8) !void {
        try self.click(tag, .panel);
        try self.harness.open();
        errdefer if (self.harness.encoder != null) self.harness.close() catch {};
        try self.harness.selectAll();
        self.fixture.draw();
        try self.harness.close();
        try self.harness.open();
        try self.harness.typeText(text);
        self.fixture.draw();
        try self.harness.close();
        try self.settle();
        try self.harness.open();
        try self.harness.pressKey(.enter);
        self.fixture.draw();
        try self.harness.close();
        try self.settle();
    }

    fn field(self: ScreenAuthor, component: []const u8, name: []const u8, value: []const u8) !void {
        self.fixture.pane.drawer.tag_field = .{ .component = component, .field = name };
        try self.settle();
        try self.typeInto(drawer.scalar_field_tag, value);
    }

    fn toggle(self: ScreenAuthor, component: []const u8, name: []const u8) !void {
        self.fixture.pane.drawer.tag_field = .{ .component = component, .field = name };
        try self.settle();
        try self.click(drawer.scalar_field_tag, .panel);
    }

    fn vector(self: ScreenAuthor, component: []const u8, name: []const u8, values: [2][]const u8) !void {
        self.fixture.pane.drawer.tag_field = .{ .component = component, .field = name };
        try self.settle();
        for (values, 0..) |value, i| try self.typeInto(drawer.lane_field_tags[i], value);
    }

    fn choice(self: ScreenAuthor, component: []const u8, name: []const u8, labels: []const []const u8, wanted: []const u8) !void {
        self.fixture.pane.drawer.tag_field = .{ .component = component, .field = name };
        try self.settle();
        try self.pick(drawer.scalar_field_tag, labels, wanted);
    }

    fn pick(self: ScreenAuthor, tag: []const u8, labels: []const []const u8, wanted: []const u8) !void {
        const index = for (labels, 0..) |label, i| {
            if (std.mem.eql(u8, label, wanted)) break i;
        } else return error.NoSuchChoice;
        try self.click(tag, .panel);
        try self.click(drawer.item_tags[index], .window);
    }

    fn spawn(self: ScreenAuthor, tag: []const u8, parent: ?u32) !u32 {
        if (parent) |entity| self.fixture.pane.drawer.state.selectAndOpen(entity);
        self.fixture.pane.drawer.palette_at_root = parent == null;
        self.fixture.pane.drawer.openPalette();
        try self.settle();
        try self.click(tag, .palette);
        try std.testing.expect(!self.fixture.pane.drawer.palette_open);
        return self.fixture.pane.drawer.state.selected() orelse error.NoSelection;
    }

    fn begin(self: ScreenAuthor, path: []const u8, name: []const u8) !u32 {
        try self.fixture.session.project.writeFile(path, "{\"zigame_scene\":1,\"entities\":[]}");
        try self.fixture.session.ops().loadScene(path);
        self.fixture.pane.drawer.state.select(null);
        const root = try self.spawn("palette.screen", null);
        try self.field("Screen", "name", name);
        try std.testing.expectEqualStrings(name, self.fixture.session.world.getComponent(root, components.Screen).?.getName());
        return root;
    }

    fn heading(self: ScreenAuthor, parent: u32, text: []const u8) !void {
        const entity = try self.spawn("palette.text", parent);
        try self.field("Text", "text", text);
        try self.field("Text", "text_size", "48");
        try self.drag(entity, 0, -160);
    }

    fn reaction(self: ScreenAuthor, action: []const u8, target: []const u8) !void {
        const rows = @import("reactions_editor.zig");
        try self.click(rows.add_tag, .panel);
        try self.pick(rows.on_tag, &rows.kind_labels, "click");
        try self.pick(rows.do_tag, &rows.action_labels, action);
        if (target.len > 0) try self.typeInto(rows.target_tag, target);
    }

    fn drag(self: ScreenAuthor, entity: u32, dx: f32, dy: f32) !void {
        // Close the drawer so its glass cannot intercept the widget's pointer.
        self.fixture.pane.drawer.state.open = false;
        try self.settle();
        var nodes = try self.fixture.nodes();
        defer nodes.deinit(allocator);
        const index = @import("screen_edit.zig").find(nodes.items, entity) orelse return error.NoWidget;
        const node = nodes.items[index];
        const view = self.fixture.pane.content_rect.?;
        const ratio = view.h / screen_layout.reference_height;
        const x = view.x + node.rect.x + node.rect.w / 2;
        const y = view.y + node.rect.y + node.rect.h / 2;
        try self.harness.dragTo(self.fixture, x, y, x + dx * ratio, y + dy * ratio, 5);
        self.fixture.pane.drawer.state.selectAndOpen(entity);
        try self.settle();
    }
};

test "gate 11 editor: author title pause health and retry through the palette and drawer" {
    var harness = try @import("pane_test_harness.zig").openShared(allocator, 1600, 1200);
    defer harness.deinit();
    var fixture = try Fixture.initTemplate(&harness, "top_down_2d", false);
    defer fixture.deinit();
    const author = ScreenAuthor{ .harness = &harness, .fixture = &fixture };
    try author.settle();

    const title = try author.begin("ui/title.json", "title");
    const backdrop = try author.spawn("palette.panel", title);
    try author.field("Panel", "color", "background");
    try author.choice("Panel", "width_mode", &.{ "pixels", "percent" }, "percent");
    try author.choice("Panel", "height_mode", &.{ "pixels", "percent" }, "percent");
    try author.vector("Panel", "size", .{ "100", "100" });
    try author.heading(backdrop, "First game");
    const play = try author.spawn("palette.button", backdrop);
    try author.field("Button", "label", "Play");
    try author.reaction("hide screen", "title");
    const rows = @import("reactions_editor.zig");
    // After adding a second row, move the configured row down so the new row
    // is first. Both rows are edited using the real reorder/dropdown controls.
    try author.click(rows.add_tag, .panel);
    try author.click(rows.down_tag, .panel);
    try author.pick(rows.on_tag, &rows.kind_labels, "click");
    try author.pick(rows.do_tag, &rows.action_labels, "show screen");
    try author.typeInto(rows.target_tag, "hud");
    const quit = try author.spawn("palette.button", backdrop);
    try author.field("Button", "label", "Quit");
    try author.drag(quit, 0, 110);
    try author.reaction("quit game", "");
    try fixture.session.ops().saveScene("ui/title.json");
    try fixture.session.ops().loadScene("ui/title.json");
    const saved_play = fixture.session.world.getComponent(play, components.Button).?;
    try std.testing.expectEqualStrings("Play", saved_play.getLabel());
    try std.testing.expectEqual(@as(u8, 2), saved_play.reaction_count);
    try std.testing.expectEqual(components.reactions.Action.show_screen, saved_play.reactions[0].do);
    try std.testing.expectEqual(components.reactions.Action.hide_screen, saved_play.reactions[1].do);
    try std.testing.expectApproxEqAbs(@as(f32, 110), fixture.session.world.getComponent(quit, components.Button).?.offset[1], 1);

    const pause = try author.begin("ui/pause.json", "pause");
    try author.field("Screen", "dim", "0.6");
    try author.heading(pause, "Paused");
    _ = try author.spawn("palette.button", pause);
    try author.field("Button", "label", "Resume");
    try author.reaction("hide screen", "pause");
    try fixture.session.ops().saveScene("ui/pause.json");

    const hud = try author.begin("ui/hud.json", "hud");
    try author.toggle("Screen", "pauses_world");
    try author.toggle("Screen", "captures_input");
    try std.testing.expect(!fixture.session.world.getComponent(hud, components.Screen).?.pauses_world);
    try std.testing.expect(!fixture.session.world.getComponent(hud, components.Screen).?.captures_input);
    const health = try author.spawn("palette.bar", hud);
    try author.field("Bar", "source", "Player/Health.current");
    try author.field("Bar", "max", "100");
    try author.vector("Bar", "offset", .{ "24", "112" });
    _ = try author.spawn("palette.text", hud);
    try author.field("Text", "text", "Health");
    try author.choice("Text", "anchor", &.{ "top_left", "top", "top_right", "left", "center", "right", "bottom_left", "bottom", "bottom_right" }, "top_left");
    try author.choice("Text", "pivot", &.{ "top_left", "top", "top_right", "left", "center", "right", "bottom_left", "bottom", "bottom_right" }, "top_left");
    try author.choice("Text", "text_align", &.{ "left", "center", "right" }, "left");
    try author.toggle("Text", "safe_area");
    try author.vector("Text", "offset", .{ "24", "48" });
    try author.vector("Text", "size", .{ "320", "48" });
    try fixture.session.ops().saveScene("ui/hud.json");
    try fixture.session.ops().loadScene("ui/hud.json");
    try std.testing.expectEqualStrings("Player/Health.current", fixture.session.world.getComponent(health, components.Bar).?.getSource());

    const game_over = try author.begin("ui/game_over.json", "game_over");
    try author.field("Screen", "dim", "0.8");
    try author.heading(game_over, "Game over");
    const retry = try author.spawn("palette.button", game_over);
    try author.field("Button", "label", "Retry");
    // The gate assigns Retry's reaction to the agent, using the same op as MCP.
    try fixture.session.ops().setComponent(.{ .entity = retry, .component = "Button", .fields_json = "{\"reactions\":[{\"on\":\"click\",\"do\":\"load_scene\",\"target\":\"scenes/main.json\"}]}" });
    try fixture.session.ops().saveScene("ui/game_over.json");

    try fixture.session.loadDefaultScene();
    var iter = fixture.session.world.entityIterator();
    const player = while (iter.next()) |entity| {
        if (std.mem.eql(u8, fixture.session.world.getName(entity) orelse "", "Player")) break entity;
    } else return error.NoPlayer;
    try fixture.session.ops().setComponent(.{ .entity = player, .component = "Health", .fields_json = "{\"current\":100,\"max\":100}" });
    try fixture.session.ops().saveScene("scenes/main.json");
    var renderer = try @import("../gpu/headless.zig").SessionRenderer.initOn(allocator, &harness.device, fixture.session.project.root);
    defer renderer.deinit();
    try std.testing.expect(renderer.overlay != null);
    for ([_][2]u32{ .{ 1280, 720 }, .{ 1920, 1080 }, .{ 800, 600 } }) |size| {
        try fixture.session.ops().setPlayState(.stopped);
        try fixture.session.loadDefaultScene();
        fixture.session.ui_width = size[0];
        fixture.session.ui_height = size[1];
        try fixture.session.ops().setPlayState(.playing);
        fixture.session.showStartScreens();
        try fixture.session.ops().step(1);
        try expectScreenFocus(fixture.session, "title", "Play");
        try gateTap(fixture.session, .{ .kind = .key, .name = "Down" });
        try expectScreenFocus(fixture.session, "title", "Quit");
        try gateTap(fixture.session, .{ .kind = .gamepad_button, .name = "dpup" });
        try expectScreenFocus(fixture.session, "title", "Play");
        try gateTap(fixture.session, .{ .kind = .gamepad_button, .name = "dpdown" });
        try expectScreenFocus(fixture.session, "title", "Quit");
        try gateTap(fixture.session, .{ .kind = .key, .name = "Up" });
        try expectScreenFocus(fixture.session, "title", "Play");
        try checkAuthoredScreen(fixture.session, &renderer, "title", size);
        try clickGameButton(fixture.session, "title", "Play");
        try std.testing.expect(fixture.session.screens.find("title") == null);
        try std.testing.expect(fixture.session.screens.find("hud") != null);
        fixture.session.world.getComponentMut(player, components.Health).?.current = 40;
        try fixture.session.ops().step(1);
        const laid = try fixture.session.ops().screenLayout(allocator, .{ .screen = "hud", .width = size[0], .height = size[1] });
        defer ops.Session.freeScreenLayout(allocator, laid);
        var saw_health = false;
        for (laid.widgets) |widget| if (std.mem.eql(u8, widget.kind, "Bar")) {
            saw_health = true;
            try std.testing.expectApproxEqAbs(@as(f32, 0.4), widget.fill, 0.001);
            try std.testing.expectApproxEqAbs(widget.w * 0.4, widget.fill_w, 1.5);
        };
        try std.testing.expect(saw_health);
        try checkAuthoredScreen(fixture.session, &renderer, "hud", size);
        try gateTap(fixture.session, .{ .kind = .key, .name = "Escape" });
        try std.testing.expect(fixture.session.screens.find("pause") != null);
        try expectScreenFocus(fixture.session, "pause", "Resume");
        const before = fixture.session.world.getComponent(player, components.Transform).?.position;
        try fixture.session.ops().injectInput(.{ .kind = .key, .name = "D", .frames = 10 });
        try fixture.session.ops().step(12);
        try std.testing.expectEqual(before, fixture.session.world.getComponent(player, components.Transform).?.position);
        try checkAuthoredScreen(fixture.session, &renderer, "pause", size);
        try gateTap(fixture.session, .{ .kind = .gamepad_button, .name = "south" });
        try std.testing.expect(fixture.session.screens.find("pause") == null);
        fixture.session.world.getComponentMut(player, components.Transform).?.position[0] = 3;
        try fixture.session.ops().showScreen(.{ .name = "game_over" });
        try fixture.session.ops().step(1);
        try expectScreenFocus(fixture.session, "game_over", "Retry");
        try checkAuthoredScreen(fixture.session, &renderer, "game_over", size);
        try gateTap(fixture.session, .{ .kind = .key, .name = "Return" });
        try std.testing.expect(fixture.session.screens.find("game_over") == null);
        try std.testing.expectApproxEqAbs(@as(f32, 0), fixture.session.world.getComponent(player, components.Transform).?.position[0], 0.01);
        // Quit must work too; this flag is the standalone host's exit signal.
        try fixture.session.ops().showScreen(.{ .name = "title" });
        try fixture.session.ops().step(1);
        try clickGameButton(fixture.session, "title", "Quit");
        try std.testing.expect(fixture.session.quit_requested);
    }
}

fn gateTap(session: *ops.Session, input: @import("../ops/api.zig").InjectInputRequest) !void {
    try session.ops().injectInput(input);
    try session.ops().step(2);
}

fn expectScreenFocus(session: *ops.Session, screen: []const u8, label: []const u8) !void {
    const laid = try session.ops().screenLayout(allocator, .{ .screen = screen, .width = session.ui_width, .height = session.ui_height });
    defer ops.Session.freeScreenLayout(allocator, laid);
    for (laid.widgets) |widget| if (widget.focused) {
        try std.testing.expectEqualStrings(label, widget.text);
        return;
    };
    return error.NoFocusedWidget;
}

fn clickGameButton(session: *ops.Session, screen: []const u8, label: []const u8) !void {
    const laid = try session.ops().screenLayout(allocator, .{ .screen = screen, .width = session.ui_width, .height = session.ui_height });
    defer ops.Session.freeScreenLayout(allocator, laid);
    for (laid.widgets) |widget| {
        if (!std.mem.eql(u8, widget.kind, "Button") or !std.mem.eql(u8, widget.text, label)) continue;
        return gateTap(session, .{ .kind = .mouse_button, .name = "left", .x = widget.x + widget.w / 2, .y = widget.y + widget.h / 2 });
    }
    return error.NoSuchButton;
}

fn checkAuthoredScreen(session: *ops.Session, renderer: *@import("../gpu/headless.zig").SessionRenderer, name: []const u8, size: [2]u32) !void {
    const laid = try session.ops().screenLayout(allocator, .{ .screen = name, .width = size[0], .height = size[1] });
    defer ops.Session.freeScreenLayout(allocator, laid);
    for (laid.findings) |finding| std.debug.print("authored {s} {d}x{d}: {s} {s}: {s}\n", .{ name, size[0], size[1], finding.rule, finding.widget, finding.detail });
    try std.testing.expectEqual(@as(usize, 0), laid.findings.len);
    const pixels = try renderer.renderer().renderSession(allocator, session, .game, size[0], size[1]);
    defer allocator.free(pixels);
    // All three sizes render. Keep the small-window image as the fixture,
    // where clipping or overlap would matter most to a person playing it.
    if (size[0] != 800) return;
    var buffer: [64]u8 = undefined;
    const key = try std.fmt.bufPrint(&buffer, "gate11_authored_{s}", .{name});
    try @import("../gpu/reference_picture.zig").expect(.ui, key, .{ .pixels = pixels, .width = size[0], .height = size[1] });
}

test "the theme command is available without an agent turn" {
    const command = @import("mentions.zig").parseCommand("/theme").?;
    try std.testing.expect(command != .unknown);
}

test "the screens command is available without an agent turn" {
    try std.testing.expect(@import("mentions.zig").parseCommand("/screens").? != .unknown);
}

test "screen picker saves widget edits when returning to the game at both scales" {
    const device = try @import("../gpu/headless.zig").sharedDevice();
    for ([_]f32{ 1, 1.75 }) |scale| {
        var harness = try Harness.initOn(allocator, device.*, 1200, 900);
        defer harness.deinit();
        harness.scale = scale;
        var fixture = try Fixture.initTemplate(&harness, "top_down_2d", false);
        defer fixture.deinit();
        fixture.pane.openScreens();
        try harness.settle(&fixture, 10);
        var lint = try harness.lintUi(&fixture, allocator);
        defer lint.findings.deinit();
        defer lint.dump.deinit();
        for (lint.findings.items) |finding| std.debug.print("screens @{d}: {s}:{d} {s}: {s}\n", .{ scale, finding.src_file, finding.src_line, @tagName(finding.rule), finding.message });
        try std.testing.expectEqual(@as(usize, 0), lint.findings.items.len);
        try clickTag(&harness, &fixture, "screens.first");
        try std.testing.expectEqualStrings("ui/title.json", fixture.session.scene_path.?);
        var nodes = try fixture.nodes();
        defer nodes.deinit(allocator);
        var chosen: ?screen_layout.Node = null;
        for (nodes.items) |node| if (fixture.session.world.getComponent(node.entity, components.Button) != null) {
            chosen = node;
            break;
        };
        const widget = chosen.?;
        const view = fixture.pane.content_rect.?;
        const x = view.x + widget.rect.x + widget.rect.w / 2;
        const y = view.y + widget.rect.y + widget.rect.h / 2;
        try harness.dragTo(&fixture, x, y, x + 35, y + 20, 5);
        const moved = fixture.session.world.getComponent(widget.entity, components.Button).?.offset;
        fixture.pane.openScreens();
        try harness.settle(&fixture, 5);
        try clickTag(&harness, &fixture, "screens.game");
        try std.testing.expectEqualStrings("scenes/main.json", fixture.session.scene_path.?);
        try std.testing.expect(screen_layout.rootOf(&fixture.session.world) == null);
        fixture.pane.openScreens();
        try harness.settle(&fixture, 5);
        try clickTag(&harness, &fixture, "screens.first");
        const saved = fixture.session.world.getComponent(widget.entity, components.Button).?.offset;
        try std.testing.expectEqual(moved, saved);
    }
}

test "screen picker opened directly in a UI file finds the game without losing edits" {
    var harness = try @import("pane_test_harness.zig").openShared(allocator, 1200, 900);
    defer harness.deinit();
    var fixture = try Fixture.initTemplate(&harness, "top_down_2d", true);
    defer fixture.deinit();
    try fixture.session.ops().setComponent(.{ .entity = 1, .component = "Button", .fields_json = "{\"label\":\"My unsaved button\"}" });
    fixture.pane.openScreens();
    try harness.settle(&fixture, 8);
    try std.testing.expectEqual(@as(usize, 4), fixture.pane.screens_sheet.count);
    try std.testing.expectEqualStrings("ui/title.json", fixture.session.scene_path.?);
    try std.testing.expectEqualStrings("My unsaved button", fixture.session.world.getComponent(1, components.Button).?.getLabel());
    try clickTag(&harness, &fixture, "screens.game");
    try std.testing.expectEqualStrings("scenes/main.json", fixture.session.scene_path.?);
    fixture.pane.openScreens();
    try harness.settle(&fixture, 6);
    try clickTag(&harness, &fixture, "screens.first");
    try std.testing.expectEqualStrings("ui/title.json", fixture.session.scene_path.?);
    try std.testing.expectEqualStrings("My unsaved button", fixture.session.world.getComponent(1, components.Button).?.getLabel());
}

const fixture_json =
    \\{"zigame_scene":1,"entities":[
    \\{"id":0,"name":"Title","parent":null,"components":{"Screen":{"name":"title"}}},
    \\{"id":1,"name":"Play","parent":0,"components":{"Button":{"label":"Play","anchor":"center","pivot":"center","size":[400,100],"safe_area":false}}}
    \\]}
;

const Fixture = struct {
    tmp: std.testing.TmpDir,
    session: *ops.Session,
    pane: PreviewPane,
    tick: bool = false,
    ctx: Context = .{ .window = undefined, .now = 1, .dt = ops.Session.fixed_dt, .settle_pass = true, .text_input_active = false, .fps = 60, .frame_ms = 16 },

    fn init(harness: *Harness) !Fixture {
        return initTemplate(harness, "empty", true);
    }

    fn initTemplate(harness: *Harness, template: []const u8, authored: bool) !Fixture {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var path: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(std.testing.io, &path);
        var project = try ops.Project.createWithOptions(allocator, path[0..length], template, "Screen editor", .{ .git = false });
        defer project.deinit();
        if (authored) try project.writeFile("ui/title.json", fixture_json);
        const session = try ops.Session.open(allocator, std.testing.io, path[0..length]);
        errdefer session.deinit();
        if (authored) try session.ops().loadScene("ui/title.json") else try session.loadDefaultScene();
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

    fn nodes(self: *Fixture) !std.ArrayList(screen_layout.Node) {
        const rect = self.pane.content_rect.?;
        var result: std.ArrayList(screen_layout.Node) = .empty;
        errdefer result.deinit(allocator);
        try screen_layout.layout(allocator, &self.session.world, .{ .width = @intFromFloat(rect.w), .height = @intFromFloat(rect.h), .theme = &self.session.theme }, &result);
        return result;
    }
};

test "screen palette offers all six widgets as ordinary scene components" {
    for ([_][]const u8{ "Screen", "Panel", "Text", "Button", "Bar", "Image" }) |name| {
        var found = false;
        for (drawer.palette) |entry| {
            if (!std.mem.eql(u8, entry.title, name)) continue;
            found = true;
            var buffer: [drawer.palette_json_bytes]u8 = undefined;
            const json = try drawer.spawnJson(entry, null, &buffer);
            const parsed = try std.json.parseFromSlice(std.json.Value, allocator, json, .{});
            defer parsed.deinit();
            try std.testing.expect(parsed.value.object.contains(name));
            try std.testing.expect(!parsed.value.object.contains("Transform"));
        }
        if (!found) std.debug.print("missing screen palette entry: {s}\n", .{name});
        try std.testing.expect(found);
    }
}

test "screen preview clicks and drags a widget at desktop and fractional scale" {
    const device = try @import("../gpu/headless.zig").sharedDevice();
    for ([_]f32{ 1, 1.75 }) |scale| {
        var harness = try Harness.initOn(allocator, device.*, 1200, 800);
        defer harness.deinit();
        harness.scale = scale;
        var fixture = try Fixture.init(&harness);
        defer fixture.deinit();
        try harness.settle(&fixture, 10);
        var nodes = try fixture.nodes();
        defer nodes.deinit(allocator);
        const view = fixture.pane.content_rect.?;
        const widget = nodes.items[1].rect;
        const x = view.x + widget.x + widget.w / 2;
        const y = view.y + widget.y + widget.h / 2;
        try harness.clickAt(&fixture, x, y);
        try std.testing.expectEqual(@as(?u32, 1), fixture.pane.drawer.state.selected());
        try harness.dragTo(&fixture, x, y, x + 60, y + 30, 6);
        const button = fixture.session.world.getComponent(1, components.Button).?;
        const ratio = view.h / screen_layout.reference_height;
        // To the nearest WHOLE authored pixel (docs/UI.md -> "Units, and
        // whole pixels"): 60 physical pixels is 90.76 authored at this height.
        try std.testing.expectEqual(@round(60 / ratio), button.offset[0]);
        try std.testing.expectEqual(@round(30 / ratio), button.offset[1]);
        // The on-disk scene, not the drag's return value, is the editing contract.
        try fixture.session.ops().saveScene("ui/title.json");
        try fixture.session.ops().loadScene("ui/title.json");
        const saved = fixture.session.world.getComponent(1, components.Button).?;
        try std.testing.expectEqual(@round(60 / ratio), saved.offset[0]);
    }
}

/// Whether every lane is a whole number: what an authored unit (a pixel at
/// 1080p) is, and what a person reading `ui/title.json` expects to see.
fn whole(values: @Vector(4, f32)) bool {
    return @round(values[0]) == values[0] and @round(values[1]) == values[1];
}

test "a plain drag, resize and anchor change write whole authored pixels at desktop and fractional scale" {
    // The live drive's `ui/title.json` after one drag, one resize and one
    // Alt-anchor at 175 %: `offset [63.144836, 291.7727]`, `size [387.57867,
    // 104.515594]`. A physical pixel is 1080/height of an authored one, so any
    // drag that does not round writes a fraction nobody asked for.
    const device = try @import("../gpu/headless.zig").sharedDevice();
    for ([_]f32{ 1, 1.75 }) |scale| {
        var harness = try Harness.initOn(allocator, device.*, 1200, 800);
        defer harness.deinit();
        harness.scale = scale;
        var fixture = try Fixture.init(&harness);
        defer fixture.deinit();
        try harness.settle(&fixture, 10);
        const view = fixture.pane.content_rect.?;
        const ratio = view.h / screen_layout.reference_height;

        // Move: 37 x 23 physical pixels is a fraction of an authored one at
        // any window height that is not a divisor of 1080.
        var nodes = try fixture.nodes();
        const start = nodes.items[1].rect;
        nodes.deinit(allocator);
        const x = view.x + start.x + start.w / 2;
        const y = view.y + start.y + start.h / 2;
        // The drag's own press selects the widget (no separate click, which
        // with the press would be a double-click and open the drawer over
        // the picture's right edge).
        try harness.dragTo(&fixture, x, y, x + 37, y + 23, 6);
        try std.testing.expectEqual(@as(?u32, 1), fixture.pane.drawer.state.selected());
        const moved = fixture.session.world.getComponent(1, components.Button).?.*;
        if (!whole(moved.offset)) std.debug.print("@{d}: drag wrote offset {any}\n", .{ scale, moved.offset });
        try std.testing.expect(whole(moved.offset));
        try std.testing.expectApproxEqAbs(37 / ratio, moved.offset[0], 0.5);
        try std.testing.expectApproxEqAbs(23 / ratio, moved.offset[1], 0.5);

        // Resize from the corner handle.
        fixture.pane.drawer.state.open = false;
        try harness.settle(&fixture, 3);
        nodes = try fixture.nodes();
        const placed = nodes.items[1].rect;
        nodes.deinit(allocator);
        const corner_x = view.x + placed.right();
        const corner_y = view.y + placed.bottom();
        try harness.dragTo(&fixture, corner_x, corner_y, corner_x + 29, corner_y + 17, 5);
        const resized = fixture.session.world.getComponent(1, components.Button).?.*;
        if (!whole(resized.size) or !whole(resized.offset)) std.debug.print("@{d}: resize wrote size {any} offset {any}\n", .{ scale, resized.size, resized.offset });
        try std.testing.expect(whole(resized.size));
        try std.testing.expect(whole(resized.offset));
        try std.testing.expect(resized.size[0] > moved.size[0]);

        // Alt-click the parent's bottom-left anchor: the widget stays where it
        // is, re-expressed from the new corner — in whole pixels.
        try harness.open();
        try harness.holdMod(.lalt);
        try harness.moveTo(view.x + 7, view.y + view.h - 7);
        try harness.press();
        try harness.release();
        fixture.draw();
        try harness.close();
        try harness.open();
        try harness.releaseMod(.lalt);
        fixture.draw();
        try harness.close();
        const anchored = fixture.session.world.getComponent(1, components.Button).?.*;
        try std.testing.expectEqual(screen_layout.Anchor.bottom_left, anchored.anchor);
        if (!whole(anchored.offset)) std.debug.print("@{d}: anchor wrote offset {any}\n", .{ scale, anchored.offset });
        try std.testing.expect(whole(anchored.offset));

        // Ctrl still snaps to the 16 px grid.
        fixture.pane.drawer.state.open = false;
        try harness.settle(&fixture, 3);
        nodes = try fixture.nodes();
        const now = nodes.items[1].rect;
        nodes.deinit(allocator);
        const cx = view.x + now.x + now.w / 2;
        const cy = view.y + now.y + now.h / 2;
        try harness.open();
        try harness.holdMod(@import("shortcuts.zig").primary_mod);
        fixture.draw();
        try harness.close();
        try harness.dragTo(&fixture, cx, cy, cx + 41, cy - 19, 5);
        try harness.open();
        try harness.releaseMod(@import("shortcuts.zig").primary_mod);
        fixture.draw();
        try harness.close();
        const snapped = fixture.session.world.getComponent(1, components.Button).?.*;
        try std.testing.expectEqual(@as(f32, 0), @mod(snapped.offset[0], 16));
        try std.testing.expectEqual(@as(f32, 0), @mod(snapped.offset[1], 16));

        // …and the file says the same whole numbers.
        try fixture.session.ops().saveScene("ui/title.json");
        try fixture.session.ops().loadScene("ui/title.json");
        const saved = fixture.session.world.getComponent(1, components.Button).?.*;
        try std.testing.expect(whole(saved.offset) and whole(saved.size));
    }
}

test "screen handles resize and reanchor without moving the opposite corner; Escape restores a drag" {
    const device = try @import("../gpu/headless.zig").sharedDevice();
    var harness = try Harness.initOn(allocator, device.*, 1200, 800);
    defer harness.deinit();
    var fixture = try Fixture.init(&harness);
    defer fixture.deinit();
    fixture.pane.drawer.state.select(1);
    try harness.settle(&fixture, 8);
    var nodes = try fixture.nodes();
    defer nodes.deinit(allocator);
    const view = fixture.pane.content_rect.?;
    const rect = nodes.items[1].rect;
    const scale = view.h / screen_layout.reference_height;
    const x = view.x + rect.right();
    const y = view.y + rect.bottom();
    try harness.dragTo(&fixture, x, y, x + 40, y + 20, 5);
    nodes.deinit(allocator);
    nodes = try fixture.nodes();
    try std.testing.expectApproxEqAbs(rect.x, nodes.items[1].rect.x, 1);
    try std.testing.expectApproxEqAbs(rect.y, nodes.items[1].rect.y, 1);
    try std.testing.expectApproxEqAbs(rect.w + 40, nodes.items[1].rect.w, 1);
    const after_resize = fixture.session.world.getComponent(1, components.Button).?.*;
    try std.testing.expectApproxEqAbs(400 + 40 / scale, after_resize.size[0], 1);
    // Alt-click the parent's bottom-left anchor, then read the unchanged picture bounds.
    try harness.open();
    errdefer if (harness.encoder != null) harness.close() catch {};
    try harness.holdMod(.lalt);
    try harness.moveTo(view.x + 7, view.y + view.h - 7);
    try harness.press();
    try harness.release();
    fixture.draw();
    try harness.close();
    try harness.open();
    try harness.releaseMod(.lalt);
    fixture.draw();
    try harness.close();
    const anchored = fixture.session.world.getComponent(1, components.Button).?.*;
    try std.testing.expectEqual(screen_layout.Anchor.bottom_left, anchored.anchor);
    nodes.deinit(allocator);
    nodes = try fixture.nodes();
    try std.testing.expectApproxEqAbs(rect.x, nodes.items[1].rect.x, 1);
    try std.testing.expectApproxEqAbs(rect.y, nodes.items[1].rect.y, 1);
    const center = nodes.items[1].rect;
    const cx = view.x + center.x + center.w / 2;
    const cy = view.y + center.y + center.h / 2;
    try harness.open();
    try harness.moveTo(cx, cy);
    try harness.press();
    fixture.draw();
    try harness.close();
    try harness.open();
    try harness.moveTo(cx + 90, cy + 30);
    fixture.draw();
    try harness.close();
    try harness.open();
    try harness.pressKey(.escape);
    fixture.draw();
    try harness.close();
    const cancelled = fixture.session.world.getComponent(1, components.Button).?;
    try std.testing.expectEqual(anchored.offset, cancelled.offset);
    try std.testing.expect(fixture.pane.screen_drag == null);
    try harness.open();
    try harness.release();
    fixture.draw();
    try harness.close();
}

test "the screen Add menu creates a visible button in the selected screen" {
    var harness = try @import("pane_test_harness.zig").openShared(allocator, 1200, 900);
    defer harness.deinit();
    var fixture = try Fixture.init(&harness);
    defer fixture.deinit();
    fixture.pane.drawer.state.selectAndOpen(0);
    fixture.pane.drawer.openPalette();
    try harness.settle(&fixture, 8);
    try harness.open();
    errdefer if (harness.encoder != null) harness.close() catch {};
    try harness.moveToTag("palette.button");
    try harness.press();
    try harness.release();
    fixture.draw();
    try harness.close();
    const selected = fixture.pane.drawer.state.selected().?;
    try std.testing.expect(selected != 0 and selected != 1);
    try std.testing.expect(fixture.session.world.getComponent(selected, components.Button) != null);
    try std.testing.expectEqual(@as(?u32, 0), fixture.session.world.getParent(selected));
    var nodes = try fixture.nodes();
    defer nodes.deinit(allocator);
    try std.testing.expect(@import("screen_edit.zig").find(nodes.items, selected) != null);
}

test "a palette widget can be renamed through its actual drawer field and saved" {
    const device = try @import("../gpu/headless.zig").sharedDevice();
    for ([_]f32{ 1, 1.75 }) |scale| {
        var harness = try Harness.initOn(allocator, device.*, 1500, 1100);
        defer harness.deinit();
        harness.scale = scale;
        var fixture = try Fixture.init(&harness);
        defer fixture.deinit();
        fixture.pane.drawer.state.selectAndOpen(0);
        fixture.pane.drawer.openPalette();
        try harness.settle(&fixture, 8);
        for (0..12) |_| {
            try harness.open();
            errdefer if (harness.encoder != null) harness.close() catch {};
            const row = @import("dvui").tagGet("palette.button") orelse return error.TagNotFound;
            const list = fixture.pane.drawer.chrome.tree_list;
            const top = @max(list.y, row.rect.y);
            const bottom = @min(list.y + list.h, row.rect.y + row.rect.h);
            if (row.visible and bottom - top > 4) {
                // A partly visible row's centre can be outside its scroll clip.
                try harness.moveTo(row.rect.x + row.rect.w / 2, (top + bottom) / 2);
                try harness.press();
                try harness.release();
            } else {
                try harness.moveTo(list.x + list.w / 2, list.y + list.h / 2);
                try harness.wheel(-60);
            }
            fixture.draw();
            try harness.close();
            try harness.settle(&fixture, 3);
            if (!fixture.pane.drawer.palette_open) break;
        }
        const selected = fixture.pane.drawer.state.selected().?;
        try std.testing.expect(selected != 1);
        try std.testing.expect(fixture.session.world.getComponent(selected, components.Button) != null);
        fixture.pane.drawer.tag_field = .{ .component = "Button", .field = "label" };
        try harness.settle(&fixture, 8);
        try clickTag(&harness, &fixture, drawer.scalar_field_tag);
        try harness.open();
        errdefer if (harness.encoder != null) harness.close() catch {};
        try harness.selectAll();
        fixture.draw();
        try harness.close();
        try harness.open();
        try harness.typeText("Retry");
        fixture.draw();
        try harness.close();
        try harness.settle(&fixture, 2);
        try harness.open();
        try harness.pressKey(.enter);
        fixture.draw();
        try harness.close();
        try fixture.session.ops().saveScene("ui/title.json");
        try fixture.session.ops().loadScene("ui/title.json");
        try std.testing.expectEqualStrings("Retry", fixture.session.world.getComponent(selected, components.Button).?.getLabel());
    }
}

test "theme sheet presets and field edits persist and fit at fractional scale" {
    const device = try @import("../gpu/headless.zig").sharedDevice();
    for ([_]f32{ 1, 1.75 }) |scale| {
        var harness = try Harness.initOn(allocator, device.*, 1200, 1000);
        defer harness.deinit();
        harness.scale = scale;
        var fixture = try Fixture.init(&harness);
        defer fixture.deinit();
        fixture.pane.openTheme();
        try harness.settle(&fixture, 10);
        try clickTag(&harness, &fixture, "theme.pixel");
        try std.testing.expectEqual(@as(f32, 0), fixture.session.theme.radius);
        try std.testing.expectEqualStrings("mono", fixture.session.theme.getFont());
        try clickTag(&harness, &fixture, "theme.rounded");
        try std.testing.expectEqual(@as(f32, 20), fixture.session.theme.radius);
        try clickTag(&harness, &fixture, "theme.field.accent");
        try harness.open();
        errdefer if (harness.encoder != null) harness.close() catch {};
        try harness.selectAll();
        try harness.typeText("#44aaff");
        fixture.draw();
        try harness.close();
        try clickTag(&harness, &fixture, "theme.apply");
        try std.testing.expectApproxEqAbs(@as(f32, 68.0 / 255.0), fixture.session.theme.accent[0], 0.001);
        const bytes = try fixture.session.project.readFile(allocator, "project.json", 64 * 1024);
        defer allocator.free(bytes);
        try std.testing.expect(std.mem.indexOf(u8, bytes, "#44aaff") != null);
        var lint = try harness.lintUi(&fixture, allocator);
        defer lint.findings.deinit();
        defer lint.dump.deinit();
        for (lint.findings.items) |finding| std.debug.print("theme @{d}: {s}:{d} {s}: {s}\n", .{ scale, finding.src_file, finding.src_line, @tagName(finding.rule), finding.message });
        try std.testing.expectEqual(@as(usize, 0), lint.findings.items.len);
    }
}

test "theme sheet fits a small preview at 175 percent" {
    var harness = try @import("pane_test_harness.zig").openShared(allocator, 700, 550);
    defer harness.deinit();
    harness.scale = 1.75;
    var fixture = try Fixture.init(&harness);
    defer fixture.deinit();
    fixture.pane.openTheme();
    try harness.settle(&fixture, 12);
    var lint = try harness.lintUi(&fixture, allocator);
    defer lint.findings.deinit();
    defer lint.dump.deinit();
    for (lint.findings.items) |finding| std.debug.print("small theme: {s}:{d} {s}: {s}\n", .{ finding.src_file, finding.src_line, @tagName(finding.rule), finding.message });
    try std.testing.expectEqual(@as(usize, 0), lint.findings.items.len);
}

fn clickTag(harness: *Harness, fixture: *Fixture, tag: []const u8) !void {
    try harness.open();
    errdefer if (harness.encoder != null) harness.close() catch {};
    try harness.moveToTag(tag);
    try harness.press();
    try harness.release();
    fixture.draw();
    try harness.close();
    try harness.settle(fixture, 3);
}

test "a running preview sends an offset mouse click to the Play button" {
    var harness = try @import("pane_test_harness.zig").openShared(allocator, 1200, 800);
    defer harness.deinit();
    var fixture = try Fixture.initTemplate(&harness, "top_down_2d", false);
    defer fixture.deinit();
    fixture.tick = true;
    try fixture.session.ops().setPlayState(.playing);
    fixture.session.showStartScreens();
    try harness.settle(&fixture, 10);
    const view = fixture.pane.content_rect.?;
    fixture.session.ui_width = @intFromFloat(view.w);
    fixture.session.ui_height = @intFromFloat(view.h);
    const resolved = try fixture.session.ops().screenLayout(allocator, .{ .screen = "title", .width = fixture.session.ui_width, .height = fixture.session.ui_height });
    defer ops.Session.freeScreenLayout(allocator, resolved);
    for (resolved.widgets) |widget| {
        if (!std.mem.eql(u8, widget.name, "PlayButton")) continue;
        try harness.clickAt(&fixture, view.x + widget.x + widget.w / 2, view.y + widget.y + widget.h / 2);
        fixture.session.tick(ops.Session.fixed_dt);
    }
    try std.testing.expect(fixture.session.screens.find("title") == null);
    try harness.open();
    errdefer if (harness.encoder != null) harness.close() catch {};
    try harness.pressKey(.escape);
    fixture.draw();
    try harness.close();
    try std.testing.expect(fixture.session.screens.find("pause") != null);
    try harness.settle(&fixture, 2);
    try harness.open();
    try harness.pressKey(.escape);
    fixture.draw();
    try harness.close();
    try std.testing.expect(fixture.session.screens.find("pause") == null);
}
