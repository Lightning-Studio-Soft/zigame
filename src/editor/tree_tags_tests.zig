//! **Tags and layers in the scene tree, with a real mouse and real keys.**
//! (the plan
//! "Tags and layers in the tree".)
//!
//! A tagged row carries its tag as a chip in the tag's colour; a click on it
//! selects every entity with that tag (Ctrl adds them); the row menu selects a
//! tag's or a collision layer's whole group and colours the tag, which is one
//! `set_tag_color` and one `edit:` checkpoint; `%layer` filters by collision
//! layer and turns the chips into layer chips; and while a filter is on, the
//! filter row's "Select N" selects what it matched. Everything is driven the
//! way a hand drives it, at 100 % and 175 %:
//!
//!   a real mouse / real keys → the drawer → `ops.setTagColor` / the
//!   `Selection` → `InspectDrawer.takeEdit` → `PendingCheckpoint` → **git**
//!
//! and the answers come from the selection, the committed `project.json`, the
//! project's own history, the pixels of the rendered frame and the layout lint.
const std = @import("std");
const dvui = @import("dvui");
const ds = @import("dvui_ds");
const harness_mod = @import("pane_test_harness.zig");
const headless = @import("../gpu/headless.zig");
const inspect_drawer = @import("inspect_drawer.zig");
const preview_pane = @import("preview_pane.zig");
const context_mod = @import("context.zig");
const tag_chip = @import("tag_chip.zig");
const tag_colors = @import("../project/tag_colors.zig");
const ops_mod = @import("../ops/ops.zig");
const ui_dump = @import("ui_dump.zig");

const Session = ops_mod.Session;
const Project = ops_mod.Project;
const Entity = context_mod.Entity;
const Harness = harness_mod.Harness;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

const scales = [_]f32{ 1, 1.75 };

/// The window in LOGICAL pixels (the physical target is this times the scale).
const logical_width: f32 = 700;
const logical_height: f32 = 900;

fn hasGit() bool {
    const result = std.process.run(allocator, std.testing.io, .{ .argv = &.{ "git", "--version" } }) catch return false;
    defer allocator.free(result.stdout);
    defer allocator.free(result.stderr);
    return result.term.success();
}

/// A git-backed `empty` project (Camera, Sun) plus two enemies on the `enemy`
/// layer, two coins, a hero on the `player` layer and an untagged wall on the
/// default one — committed, with the drawer open over it.
const Fixture = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    session: *Session,
    drawer: inspect_drawer.InspectDrawer = .{},
    pending: preview_pane.PendingCheckpoint = .{},
    ctx: context_mod.Context,
    now: f64 = 1.0,
    goblin: Entity = 0,
    orc: Entity = 0,
    coins: [2]Entity = @splat(0),
    hero: Entity = 0,
    wall: Entity = 0,

    fn init() !Fixture {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(std.testing.io, &buffer);
        const root = try std.fs.path.join(allocator, &.{ buffer[0..length], "proj" });
        errdefer allocator.free(root);
        var project = try Project.createWithOptions(allocator, root, "empty", "proj", .{ .git = true });
        project.deinit();
        const session = try Session.open(allocator, std.testing.io, root);
        errdefer session.deinit();
        try session.loadDefaultScene();
        return .{
            .tmp = tmp,
            .root = root,
            .session = session,
            .ctx = .{
                .window = undefined,
                .now = 1,
                .dt = 1.0 / 60.0,
                .settle_pass = true,
                .text_input_active = false,
                .fps = 60,
                .frame_ms = 16,
            },
        };
    }

    fn deinit(self: *Fixture) void {
        self.drawer.deinit(allocator);
        self.session.deinit();
        allocator.free(self.root);
        self.tmp.cleanup();
    }

    fn build(self: *Fixture) !void {
        const ops = self.session.ops();
        try ops.setPhysicsSettings("{\"collision\":{\"layers\":[\"default\",\"player\",\"enemy\"]}}");
        self.goblin = try ops.spawn(.{ .name = "Goblin", .components_json = "{\"Tag\":{\"value\":\"enemy\"},\"Collider\":{\"shape\":\"box\",\"layer\":\"enemy\"}}" });
        self.orc = try ops.spawn(.{ .name = "Orc", .components_json = "{\"Tag\":{\"value\":\"enemy\"},\"Collider\":{\"shape\":\"box\",\"layer\":\"enemy\"}}" });
        self.coins[0] = try ops.spawn(.{ .name = "Coin_1", .components_json = "{\"Tag\":{\"value\":\"coin\"}}" });
        self.coins[1] = try ops.spawn(.{ .name = "Coin_2", .components_json = "{\"Tag\":{\"value\":\"coin\"}}" });
        self.hero = try ops.spawn(.{ .name = "Hero", .components_json = "{\"Tag\":{\"value\":\"player\"},\"CharacterBody\":{\"layer\":\"player\"}}" });
        self.wall = try ops.spawn(.{ .name = "Wall", .components_json = "{\"Collider\":{\"shape\":\"box\"}}" });
        preview_pane.commitDirectEdit(self.session, allocator, "the cast");
        self.drawer.state.open = true;
        self.drawer.reveal = 1;
    }

    fn drainEdit(self: *Fixture) void {
        if (self.drawer.takeEdit()) |edit| self.pending.add(edit.caption, edit.key, self.now);
    }

    /// Commit whatever the drawer recorded, as the preview pane does once a
    /// burst goes quiet. False when nothing was pending.
    fn flush(self: *Fixture) bool {
        var buffer: [preview_pane.PendingCheckpoint.caption_bytes]u8 = undefined;
        const caption = self.pending.take(&buffer) orelse return false;
        preview_pane.commitDirectEdit(self.session, allocator, caption);
        return true;
    }

    fn git(self: *Fixture, args: []const []const u8) ![]u8 {
        var argv: std.ArrayList([]const u8) = .empty;
        defer argv.deinit(allocator);
        try argv.appendSlice(allocator, &.{ "git", "--git-dir=.git", "--work-tree=." });
        try argv.appendSlice(allocator, args);
        const result = try std.process.run(allocator, std.testing.io, .{ .argv = argv.items, .cwd = .{ .path = self.root } });
        defer allocator.free(result.stderr);
        errdefer allocator.free(result.stdout);
        try expect(result.term.success());
        return result.stdout;
    }

    fn expectHead(self: *Fixture, expected: []const u8) !void {
        const raw = try self.git(&.{ "log", "-1", "--format=%s" });
        defer allocator.free(raw);
        try expectEqualStrings(expected, std.mem.trim(u8, raw, " \r\n"));
    }

    fn committedManifest(self: *Fixture) ![]u8 {
        return self.git(&.{ "show", "HEAD:project.json" });
    }

    fn selected(self: *Fixture) []const Entity {
        return self.drawer.state.selection.slice();
    }
};

const Body = struct {
    fixture: *Fixture,

    pub fn draw(self: *Body) void {
        var area = dvui.overlay(@src(), .{ .expand = .both });
        const viewport = dvui.windowRectScale().rectFromPhysical(area.data().contentRectScale().r);
        self.fixture.drawer.draw(&self.fixture.ctx, self.fixture.session, viewport, .{ .backdrop = null });
        area.deinit();
        self.fixture.drainEdit();
    }
};

fn openHarness(scale: f32) !Harness {
    var harness = try harness_mod.openShared(allocator, @intFromFloat(logical_width * scale), @intFromFloat(logical_height * scale));
    harness.scale = scale;
    return harness;
}

// ─── Gestures ───────────────────────────────────────────────────────────────

/// Press and release on `point` with `mod` held.
fn clickWith(harness: *Harness, body: *Body, point: dvui.Point.Physical, mod: dvui.enums.Mod) !void {
    try harness.open();
    if (mod != .none) try harness.holdMod(mod);
    try harness.moveTo(point.x, point.y);
    try harness.press();
    try harness.release();
    if (mod != .none) try harness.releaseMod(mod);
    body.draw();
    try harness.close();
    try harness.settle(body, 2);
}

/// Press on a tagged widget one frame, release it the next.
fn clickTag(harness: *Harness, body: *Body, tag: []const u8) !void {
    try harness.open();
    errdefer if (harness.encoder != null) harness.close() catch {};
    try harness.moveToTag(tag);
    try harness.press();
    body.draw();
    try harness.close();
    try harness.open();
    try harness.release();
    body.draw();
    try harness.close();
    try harness.settle(body, 3);
}

/// Right-click `entity`'s row over its name, and settle with the menu up.
fn openRowMenu(harness: *Harness, body: *Body, entity: Entity) !void {
    const chip = body.fixture.drawer.chipRect(entity);
    const list = body.fixture.drawer.chrome.tree_list;
    const row_y = if (chip) |rect| rect.y + rect.h / 2 else return error.NoChipOnRow;
    try harness.open();
    try harness.moveTo(list.x + list.w * 0.3, row_y);
    try harness.pressButton(.right);
    try harness.releaseButton(.right);
    body.draw();
    try harness.close();
    try harness.settle(body, 3);
    try expectEqual(@as(?Entity, entity), body.fixture.drawer.row_menu_shown);
}

/// Type `text` into the tree's filter (click it, select all, type).
fn typeFilter(harness: *Harness, body: *Body, text: []const u8) !void {
    try clickTag(harness, body, inspect_drawer.tree_filter_tag);
    try harness.open();
    try harness.selectAll();
    body.draw();
    try harness.close();
    try harness.open();
    if (text.len == 0) try harness.pressKey(.backspace) else try harness.typeText(text);
    body.draw();
    try harness.close();
    try harness.settle(body, 3);
}

fn chipCentre(fixture: *Fixture, entity: Entity) !dvui.Point.Physical {
    const rect = fixture.drawer.chipRect(entity) orelse return error.NoChipOnRow;
    return .{ .x = rect.x + rect.w / 2, .y = rect.y + rect.h / 2 };
}

// ─── The picture ────────────────────────────────────────────────────────────

/// The colour of the pill at the left end of `entity`'s chip, where its fill
/// shows and no letter is (the word is centred, with 6 px either side).
fn chipFill(harness: *Harness, fixture: *Fixture, entity: Entity) ![3]u8 {
    const rect = fixture.drawer.chipRect(entity) orelse return error.NoChipOnRow;
    const pixels = try headless.readback(allocator, harness.device.instance, harness.device.device, harness.device.queue, &harness.target);
    defer allocator.free(pixels);
    const x: usize = @intFromFloat(@floor(rect.x + 3 * harness.scale));
    const y: usize = @intFromFloat(@floor(rect.y + rect.h / 2));
    const at = (y * harness.width + x) * 4;
    return .{ pixels[at], pixels[at + 1], pixels[at + 2] };
}

/// The frame as it is now, saved for a person to read:
/// `.zig-cache/ui-review/<name>@<scale>.png`.
fn saveShot(harness: *Harness, name: []const u8) !void {
    const pixels = try headless.readback(allocator, harness.device.instance, harness.device.device, harness.device.queue, &harness.target);
    defer allocator.free(pixels);
    var path_buffer: [96]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buffer, ".zig-cache/ui-review/{s}@{d:.2}.png", .{ name, harness.scale });
    try ui_dump.writeShot(allocator, .{ .pixels = pixels, .width = harness.width, .height = harness.height }, path);
}

fn expectColor(want: dvui.Color, got: [3]u8, label: []const u8) !void {
    const close = channelNear(got[0], want.r) and channelNear(got[1], want.g) and channelNear(got[2], want.b);
    if (!close) {
        std.debug.print("{s}: wanted ({d},{d},{d}), drew ({d},{d},{d})\n", .{ label, want.r, want.g, want.b, got[0], got[1], got[2] });
        return error.WrongColour;
    }
}

fn channelNear(value: u8, want: u8) bool {
    const difference = @as(i16, value) - @as(i16, want);
    return @abs(difference) <= 6;
}

/// Zero layout findings in the frame `body` draws — the drawer with whatever
/// it has open (the tree, a filter, a row menu with its swatches).
fn expectLintClean(harness: *Harness, body: *Body, label: []const u8) !void {
    var lint = try harness.lintUi(body, allocator);
    defer lint.findings.deinit();
    defer lint.dump.deinit();
    for (lint.findings.items) |finding| {
        std.debug.print("tree tags ({s}) @{d}: {s}:{d} {s}: {s}\n", .{ label, harness.scale, finding.src_file, finding.src_line, @tagName(finding.rule), finding.message });
    }
    try expectEqual(@as(usize, 0), lint.findings.items.len);
}

// ─── Tests ──────────────────────────────────────────────────────────────────

test "a tagged row shows its tag as a chip in the tag's colour, and a click on it selects every entity with the tag, at 100 and 175 percent" {
    if (!hasGit()) return error.SkipZigTest;
    for (scales) |scale| {
        var harness = try openHarness(scale);
        defer harness.deinit();
        var fixture = try Fixture.init();
        defer fixture.deinit();
        try fixture.build();
        var body = Body{ .fixture = &fixture };
        try harness.settle(&body, 6);

        // Chips on the tagged rows, none on the untagged ones.
        for ([_]Entity{ fixture.goblin, fixture.orc, fixture.coins[0], fixture.coins[1], fixture.hero }) |entity| {
            try expect(fixture.drawer.chipRect(entity) != null);
        }
        try expect(fixture.drawer.chipRect(fixture.wall) == null);
        // Each drawn in its tag's (automatic) colour, as the tonal chip.
        try expectColor(tag_chip.tagColors(tag_colors.automatic("enemy").rgb).fill, try chipFill(&harness, &fixture, fixture.goblin), "enemy chip");
        try expectColor(tag_chip.tagColors(tag_colors.automatic("coin").rgb).fill, try chipFill(&harness, &fixture, fixture.coins[0]), "coin chip");
        try saveShot(&harness, "tree-tags");

        // A click on the Orc's chip: both enemies, the Orc still the primary.
        try clickWith(&harness, &body, try chipCentre(&fixture, fixture.orc), .none);
        try std.testing.expectEqualSlices(Entity, &.{ fixture.goblin, fixture.orc }, fixture.selected());
        try expectEqual(@as(?Entity, fixture.orc), fixture.drawer.state.selection.primary());
        // Ctrl-click a coin's chip: the coins join them.
        try clickWith(&harness, &body, try chipCentre(&fixture, fixture.coins[1]), @import("shortcuts.zig").primary_mod);
        try expectEqual(@as(usize, 4), fixture.selected().len);
        for (fixture.coins) |coin| try expect(fixture.drawer.state.selection.isSelected(coin));
        // A plain click on a chip replaces the set.
        try clickWith(&harness, &body, try chipCentre(&fixture, fixture.hero), .none);
        try std.testing.expectEqualSlices(Entity, &.{fixture.hero}, fixture.selected());

        // Selecting is not an edit: nothing to commit.
        try expect(!fixture.flush());
        try expectLintClean(&harness, &body, "chips");
    }
}

test "the row menu colours a tag: one set_tag_color, one edit checkpoint, and the chip repaints, at 100 and 175 percent" {
    if (!hasGit()) return error.SkipZigTest;
    for (scales) |scale| {
        var harness = try openHarness(scale);
        defer harness.deinit();
        var fixture = try Fixture.init();
        defer fixture.deinit();
        try fixture.build();
        var body = Body{ .fixture = &fixture };
        try harness.settle(&body, 6);

        try openRowMenu(&harness, &body, fixture.goblin);
        try saveShot(&harness, "tree-tag-menu");
        // The menu, swatches and all, lints clean.
        try expectLintClean(&harness, &body, "row menu");
        try clickTag(&harness, &body, tag_chip.swatch_tags[0]); // red
        try expect(fixture.drawer.row_menu_shown == null);

        try expect(fixture.flush());
        try fixture.expectHead("edit: Coloured the enemy tag red");
        {
            const manifest = try fixture.committedManifest();
            defer allocator.free(manifest);
            try expect(std.mem.indexOf(u8, manifest, "\"enemy\": \"red\"") != null);
        }
        try harness.settle(&body, 2);
        try expectColor(tag_chip.tagColors(tag_colors.swatchNamed("red").?.rgb).fill, try chipFill(&harness, &fixture, fixture.orc), "the other enemy, red");

        // Back to automatic: the entry goes, and so does `tag_colors`.
        try openRowMenu(&harness, &body, fixture.orc);
        try saveShot(&harness, "tree-tag-menu-red");
        try expectLintClean(&harness, &body, "row menu, red chosen");
        try clickTag(&harness, &body, tag_chip.auto_tag);
        try expect(fixture.flush());
        try fixture.expectHead("edit: Gave the enemy tag its automatic colour");
        {
            const manifest = try fixture.committedManifest();
            defer allocator.free(manifest);
            try expect(std.mem.indexOf(u8, manifest, "tag_colors") == null);
        }
    }
}

test "the row menu selects a tag's whole group, or a collision layer's" {
    if (!hasGit()) return error.SkipZigTest;
    var harness = try openHarness(1.75);
    defer harness.deinit();
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try fixture.build();
    var body = Body{ .fixture = &fixture };
    try harness.settle(&body, 6);

    try openRowMenu(&harness, &body, fixture.coins[0]);
    try clickTag(&harness, &body, inspect_drawer.select_tagged_tag);
    try std.testing.expectEqualSlices(Entity, &fixture.coins, fixture.selected());
    try expectEqual(@as(?Entity, fixture.coins[0]), fixture.drawer.state.selection.primary());

    // The goblin's layer is `enemy`: the menu names it, and takes both.
    try openRowMenu(&harness, &body, fixture.goblin);
    try clickTag(&harness, &body, inspect_drawer.select_layer_tag);
    try std.testing.expectEqualSlices(Entity, &.{ fixture.goblin, fixture.orc }, fixture.selected());
    try expect(!fixture.flush());
}

test "%layer filters by collision layer, the chips show the layer, and Select N takes what the filter matched, at 100 and 175 percent" {
    if (!hasGit()) return error.SkipZigTest;
    for (scales) |scale| {
        var harness = try openHarness(scale);
        defer harness.deinit();
        var fixture = try Fixture.init();
        defer fixture.deinit();
        try fixture.build();
        var body = Body{ .fixture = &fixture };
        try harness.settle(&body, 6);

        try typeFilter(&harness, &body, "%enemy");
        // Only the two on the layer are rows now, each with a LAYER chip in
        // the neutral tone.
        try expectEqual(@as(usize, 2), fixture.drawer.tree.rowSlice().len);
        try expectColor(tag_chip.layerColors().fill, try chipFill(&harness, &fixture, fixture.goblin), "layer chip");
        try saveShot(&harness, "tree-layer-filter");
        try expectLintClean(&harness, &body, "layer filter");

        // "Select 2": both, the first row the primary.
        try clickTag(&harness, &body, inspect_drawer.select_matches_tag);
        try std.testing.expectEqualSlices(Entity, &.{ fixture.goblin, fixture.orc }, fixture.selected());

        // `%default`: the untagged wall is on the default layer, and its layer
        // chip selects it (and nothing that does not collide).
        try typeFilter(&harness, &body, "%default");
        try expectEqual(@as(usize, 1), fixture.drawer.tree.rowSlice().len);
        try clickWith(&harness, &body, try chipCentre(&fixture, fixture.wall), .none);
        try std.testing.expectEqualSlices(Entity, &.{fixture.wall}, fixture.selected());

        // `@coin`: the tag filter, and Select 2 takes the coins.
        try typeFilter(&harness, &body, "@coin");
        try clickTag(&harness, &body, inspect_drawer.select_matches_tag);
        try std.testing.expectEqualSlices(Entity, &fixture.coins, fixture.selected());

        // No filter: no Select button at all.
        try typeFilter(&harness, &body, "");
        try expect(harness.window().tags.get(inspect_drawer.select_matches_tag) == null);
        try expect(!fixture.flush());
    }
}
