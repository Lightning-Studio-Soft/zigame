//! **Several entities selected: the drawer edits the SET.**
//!
//! the plan, "Multi-select", left one thing behind: with three lamps
//! selected the drawer showed the primary with a `+2 more` chip and edited the
//! primary only, so typing an intensity changed one lamp of three and said
//! nothing about the other two. The ruling:
//!
//!  - the cards are the components EVERY selected entity carries; one that only
//!    some carry is named in a line under the cards, not drawn as a card;
//!  - a field whose value differs across the set is drawn **mixed** — an em
//!    dash in a number box or a vector lane, an indeterminate checkbox, a
//!    dropdown with no choice — and greyed;
//!  - committing a field writes THAT field (only that lane, for a vector) to
//!    every selected entity, as ONE `edit:` checkpoint captioned
//!    "Set 3 entities' Light.intensity to 2".
//!
//! Everything here goes the way a person's edit goes — a real mouse and real
//! keys in a real dvui frame, then `InspectDrawer.takeEdit` →
//! `PendingCheckpoint` → `preview_pane.commitDirectEdit` → git — at 1.0 and at
//! 1.75, and reads the mixed state out of the UI dump rather than
//! out of the drawer's own variables.
const std = @import("std");
const dvui = @import("dvui");
const harness_mod = @import("pane_test_harness.zig");
const ui_dump = @import("ui_dump.zig");
const ui_lint = @import("ui_lint.zig");
const inspect_drawer = @import("inspect_drawer.zig");
const preview_pane = @import("preview_pane.zig");
const context_mod = @import("context.zig");
const ops_mod = @import("../ops/ops.zig");
const components = @import("../components/mod.zig");
const Transform = @import("../math/transform.zig").Transform;
const math = @import("../math/vec.zig");

const Session = ops_mod.Session;
const Project = ops_mod.Project;
const Entity = context_mod.Entity;
const LightComponent = components.LightComponent;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

/// The two scales every editor surface is measured at (docs/TESTING.md).
const scales = [_]f32{ 1.0, 1.75 };
/// The logical window: tall enough that both cards and the note are on screen
/// without scrolling, so a tag's rect is always a place a mouse can reach.
const window_width: f32 = 420;
const window_height: f32 = 1100;
/// What a mixed number box, lane, checkbox and dropdown show.
const mixed_text = inspect_drawer.mixed_text;

fn hasGit() bool {
    const result = std.process.run(allocator, std.testing.io, .{ .argv = &.{ "git", "--version" } }) catch return false;
    defer allocator.free(result.stdout);
    defer allocator.free(result.stderr);
    return result.term.success();
}

/// Three lamps that agree on some fields and disagree on others, all selected:
///
/// | | position | intensity | cast shadows | type | Spinner |
/// | --- | --- | --- | --- | --- | --- |
/// | Lamp_A (primary) | (0, 1, 0) | 1 | on | directional | yes |
/// | Lamp_B | (2, 1, -1) | 2 | off | point | — |
/// | Lamp_C | (4, 1, 1) | 3 | on | point | — |
///
/// Y is the one lane they share; the Spinner is on the PRIMARY only, so a
/// drawer that still drew the primary's cards would draw three, not two.
const Fixture = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    session: *Session,
    drawer: inspect_drawer.InspectDrawer = .{},
    pending: preview_pane.PendingCheckpoint = .{},
    ctx: context_mod.Context,
    now: f64 = 1.0,
    lamps: [3]Entity = @splat(0),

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
        var fixture: Fixture = .{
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
        fixture.lamps[0] = try fixture.addLamp("Lamp_A", math.vec3(0, 1, 0), .{ .intensity = 1, .cast_shadows = true, .kind = .directional });
        fixture.lamps[1] = try fixture.addLamp("Lamp_B", math.vec3(2, 1, -1), .{ .intensity = 2, .cast_shadows = false, .kind = .point });
        fixture.lamps[2] = try fixture.addLamp("Lamp_C", math.vec3(4, 1, 1), .{ .intensity = 3, .cast_shadows = true, .kind = .point });
        try session.world.setComponent(fixture.lamps[0], components.Spinner, .{});
        // Lamp_A first, so it is the primary (`Selection.addMany`).
        fixture.drawer.state.selection.addMany(&fixture.lamps);
        fixture.drawer.state.open = true;
        fixture.drawer.reveal = 1;
        // Commit the lamps, so every later checkpoint is measured against a
        // clean tree and carries only its own change.
        preview_pane.commitDirectEdit(session, allocator, "placed the lamps");
        return fixture;
    }

    fn deinit(self: *Fixture) void {
        self.drawer.deinit(allocator);
        self.session.deinit();
        allocator.free(self.root);
        self.tmp.cleanup();
    }

    fn addLamp(self: *Fixture, name: []const u8, at: math.Vec, settings: LightComponent) !Entity {
        const entity = try self.session.world.createNamedEntity(name);
        try self.session.world.setComponent(entity, Transform, .{ .position = at });
        try self.session.world.setComponent(entity, LightComponent, settings);
        return entity;
    }

    fn light(self: *Fixture, index: usize) LightComponent {
        return self.session.world.getComponent(self.lamps[index], LightComponent).?.*;
    }

    fn position(self: *Fixture, index: usize) math.Vec {
        return self.session.world.getComponent(self.lamps[index], Transform).?.position;
    }

    /// What `PreviewPane.draw` does with a drawer edit, minus the GPU.
    fn drainEdit(self: *Fixture) void {
        if (self.drawer.takeEdit()) |edit| self.pending.add(edit.caption, edit.key, self.now);
    }

    fn flush(self: *Fixture) void {
        var buffer: [preview_pane.PendingCheckpoint.caption_bytes]u8 = undefined;
        const caption = self.pending.take(&buffer) orelse return;
        preview_pane.commitDirectEdit(self.session, allocator, caption);
    }

    fn git(self: *Fixture, args: []const []const u8) ![]u8 {
        var argv: std.ArrayList([]const u8) = .empty;
        defer argv.deinit(allocator);
        try argv.append(allocator, "git");
        try argv.appendSlice(allocator, args);
        const result = try std.process.run(allocator, std.testing.io, .{
            .argv = argv.items,
            .cwd = .{ .path = self.root },
        });
        defer allocator.free(result.stderr);
        errdefer allocator.free(result.stdout);
        try expect(result.term.success());
        return result.stdout;
    }

    fn headSubject(self: *Fixture) ![]u8 {
        const raw = try self.git(&.{ "log", "-1", "--format=%s" });
        defer allocator.free(raw);
        return allocator.dupe(u8, std.mem.trim(u8, raw, " \r\n"));
    }

    fn commitCount(self: *Fixture) !usize {
        const raw = try self.git(&.{ "rev-list", "--count", "HEAD" });
        defer allocator.free(raw);
        return std.fmt.parseInt(usize, std.mem.trim(u8, raw, " \r\n"), 10);
    }

    fn treeIsClean(self: *Fixture) !bool {
        const status = try self.git(&.{ "status", "--porcelain" });
        defer allocator.free(status);
        return std.mem.trim(u8, status, " \r\n").len == 0;
    }

    /// HEAD's subject must be `wanted`, and HEAD must be exactly one commit
    /// past `before` with nothing left dirty behind it.
    fn expectOneCheckpoint(self: *Fixture, before: usize, wanted: []const u8) !void {
        self.flush();
        const subject = try self.headSubject();
        defer allocator.free(subject);
        try expectEqualStrings(wanted, subject);
        try expectEqual(before + 1, try self.commitCount());
        try expect(try self.treeIsClean());
    }
};

/// The drawer alone in the window, over the whole of it.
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

fn openHarness(scale: f32) !harness_mod.Harness {
    var harness = try harness_mod.openShared(
        allocator,
        @intFromFloat(@round(window_width * scale)),
        @intFromFloat(@round(window_height * scale)),
    );
    harness.scale = scale;
    return harness;
}

/// Where a tagged widget is, in physical pixels (one frame to find it; the
/// mouse that aims at it moves in the next).
fn tagRect(harness: *harness_mod.Harness, body: *Body, name: []const u8) !dvui.Rect.Physical {
    try harness.open();
    body.draw();
    const found = dvui.tagGet(name);
    try harness.close();
    const tagged = found orelse return error.TagNotFound;
    try expect(tagged.visible);
    return tagged.rect;
}

fn clickTag(harness: *harness_mod.Harness, body: *Body, name: []const u8) !void {
    const rect = try tagRect(harness, body, name);
    try harness.clickAt(body, rect.x + rect.w / 2, rect.y + rect.h / 2);
}

/// Click a tagged field, select what is in it, type, press Enter.
fn typeIntoTag(harness: *harness_mod.Harness, body: *Body, tag: []const u8, text: []const u8) !void {
    try clickTag(harness, body, tag);
    try harness.open();
    try harness.selectAll();
    body.draw();
    try harness.close();
    try harness.open();
    try harness.typeText(text);
    body.draw();
    try harness.close();
    try harness.settle(body, 2);
    try harness.open();
    try harness.pressKey(.enter);
    body.draw();
    try harness.close();
    try harness.settle(body, 2);
}

/// **What a tagged widget SHOWS, read out of the UI dump**: its own recorded
/// text, or the first text recorded under it that is not a caption (a lane's
/// tag is on the cell, the number box is inside, and since dvui records what a
/// `Label` draws the lane's "X" caption is in the dump too — it comes first, so
/// it is skipped unless nothing else under the tag shows any text). The caller
/// frees.
fn shownText(harness: *harness_mod.Harness, body: *Body, tag: []const u8) ![]u8 {
    var dump = try ui_dump.captureUi(allocator, harness, body, .{ .pane = .drawer, .scale = harness.scale });
    defer dump.deinit();
    const widgets = dump.frame.widgets;
    for (widgets, 0..) |widget, index| {
        if (!std.mem.eql(u8, widget.tag, tag)) continue;
        if (widget.text.len > 0) return allocator.dupe(u8, widget.text);
        var caption: ?[]const u8 = null;
        for (widgets[index + 1 ..]) |under| {
            if (under.depth <= widget.depth) break;
            if (under.text.len == 0) continue;
            if (std.mem.eql(u8, under.name, "Label")) {
                if (caption == null) caption = under.text;
                continue;
            }
            return allocator.dupe(u8, under.text);
        }
        return allocator.dupe(u8, caption orelse "");
    }
    std.debug.print("no widget tagged \"{s}\" in the drawer's dump\n", .{tag});
    return error.TagNotFound;
}

fn expectShows(harness: *harness_mod.Harness, body: *Body, tag: []const u8, wanted: []const u8) !void {
    const shown = try shownText(harness, body, tag);
    defer allocator.free(shown);
    if (!std.mem.eql(u8, shown, wanted)) {
        std.debug.print("\n{s} at scale {d}: shows \"{s}\", wanted \"{s}\"\n", .{ tag, harness.scale, shown, wanted });
    }
    try expectEqualStrings(wanted, shown);
}

test "three lamps selected: a mixed intensity shows a dash, and typing 2 sets all three in ONE checkpoint" {
    if (!hasGit()) return error.SkipZigTest;
    for (scales) |scale| {
        var harness = try openHarness(scale);
        defer harness.deinit();
        var fixture = try Fixture.init();
        defer fixture.deinit();
        var body = Body{ .fixture = &fixture };
        fixture.drawer.tag_field = .{ .component = "Light", .field = "intensity" };
        try harness.settle(&body, 6);

        // 1, 2 and 3: there is no one number to show, so the box says so.
        try expectShows(&harness, &body, inspect_drawer.scalar_field_tag, mixed_text);

        const before = try fixture.commitCount();
        try typeIntoTag(&harness, &body, inspect_drawer.scalar_field_tag, "2");
        for (0..3) |index| try expectEqual(@as(f32, 2), fixture.light(index).intensity);
        // Only the field that was typed into: the rest of each lamp is its own.
        try expect(!fixture.light(1).cast_shadows);
        try expect(fixture.light(2).cast_shadows);
        try fixture.expectOneCheckpoint(before, "edit: Set 3 entities' Light.intensity to 2");

        // And now they agree, the box shows the number again.
        try expectShows(&harness, &body, inspect_drawer.scalar_field_tag, "2");
    }
}

test "a vector: the lanes that differ are dashes, and typing into X writes only X, to all three" {
    if (!hasGit()) return error.SkipZigTest;
    for (scales) |scale| {
        var harness = try openHarness(scale);
        defer harness.deinit();
        var fixture = try Fixture.init();
        defer fixture.deinit();
        var body = Body{ .fixture = &fixture };
        fixture.drawer.tag_field = .{ .component = "Transform", .field = "position" };
        try harness.settle(&body, 6);

        // X and Z differ; Y is 1 on every lamp.
        try expectShows(&harness, &body, inspect_drawer.lane_field_tags[0], mixed_text);
        try expectShows(&harness, &body, inspect_drawer.lane_field_tags[1], "1");
        try expectShows(&harness, &body, inspect_drawer.lane_field_tags[2], mixed_text);

        const before = try fixture.commitCount();
        try typeIntoTag(&harness, &body, inspect_drawer.lane_field_tags[0], "5");
        const z_before = [3]f32{ 0, -1, 1 };
        for (0..3) |index| {
            const moved = fixture.position(index);
            try expectEqual(@as(f32, 5), moved[0]);
            try expectEqual(@as(f32, 1), moved[1]);
            // Z was different on each, and is STILL each one's own.
            try expectEqual(z_before[index], moved[2]);
        }
        try fixture.expectOneCheckpoint(before, "edit: Set 3 entities' Transform.position.x to 5");
        try expectShows(&harness, &body, inspect_drawer.lane_field_tags[0], "5");
        try expectShows(&harness, &body, inspect_drawer.lane_field_tags[2], mixed_text);
    }
}

test "a mixed checkbox is indeterminate, and one click turns it on for all three" {
    if (!hasGit()) return error.SkipZigTest;
    for (scales) |scale| {
        var harness = try openHarness(scale);
        defer harness.deinit();
        var fixture = try Fixture.init();
        defer fixture.deinit();
        var body = Body{ .fixture = &fixture };
        fixture.drawer.tag_field = .{ .component = "Light", .field = "cast_shadows" };
        try harness.settle(&body, 6);

        try expectShows(&harness, &body, inspect_drawer.scalar_field_tag, mixed_text);
        const before = try fixture.commitCount();
        try clickTag(&harness, &body, inspect_drawer.scalar_field_tag);
        for (0..3) |index| try expect(fixture.light(index).cast_shadows);
        try fixture.expectOneCheckpoint(before, "edit: Set 3 entities' Light.cast_shadows to on");
        try expectShows(&harness, &body, inspect_drawer.scalar_field_tag, "on");
    }
}

test "a mixed dropdown has no choice, and picking one sets all three" {
    if (!hasGit()) return error.SkipZigTest;
    for (scales) |scale| {
        var harness = try openHarness(scale);
        defer harness.deinit();
        var fixture = try Fixture.init();
        defer fixture.deinit();
        var body = Body{ .fixture = &fixture };
        fixture.drawer.tag_field = .{ .component = "Light", .field = "kind" };
        try harness.settle(&body, 6);

        try expectShows(&harness, &body, inspect_drawer.scalar_field_tag, mixed_text);
        const before = try fixture.commitCount();
        try clickTag(&harness, &body, inspect_drawer.scalar_field_tag);
        try harness.settle(&body, 2);
        // `spot` is the third variant; picking it is a choice NONE of the
        // three had, so nothing about it can be a no-op.
        try clickTag(&harness, &body, inspect_drawer.item_tags[2]);
        for (0..3) |index| try expectEqual(components.light_mod.LightKind.spot, fixture.light(index).kind);
        try fixture.expectOneCheckpoint(before, "edit: Set 3 entities' Light.kind to spot");
        try expectShows(&harness, &body, inspect_drawer.scalar_field_tag, "spot");
    }
}

test "only the components every selected entity carries are cards; the rest are named under them" {
    for (scales) |scale| {
        var harness = try openHarness(scale);
        defer harness.deinit();
        var fixture = try Fixture.init();
        defer fixture.deinit();
        var body = Body{ .fixture = &fixture };
        try harness.settle(&body, 6);

        // Transform and Light, not the primary's Spinner.
        try expectEqual(@as(usize, 2), fixture.drawer.panelCardTops().len);
        try expectShows(&harness, &body, inspect_drawer.partial_note_tag, "Not on all 3: Spinner");

        // One lamp alone is the old drawer: all three of ITS cards.
        fixture.drawer.state.select(fixture.lamps[0]);
        try harness.settle(&body, 4);
        try expectEqual(@as(usize, 3), fixture.drawer.panelCardTops().len);
    }
}

test "the multi-select drawer keeps the property grid: no layout finding at 1.0 or 1.75" {
    for (scales) |scale| {
        var harness = try openHarness(scale);
        defer harness.deinit();
        var fixture = try Fixture.init();
        defer fixture.deinit();
        var body = Body{ .fixture = &fixture };
        try harness.settle(&body, 8);

        // Mixed fields on screen (X and Z, intensity, cast shadows, type) AND
        // a Light's colour row, whose four lanes and swatch are the tightest
        // row the grid has: the A lane drew as a 3 px box before this test.
        var measured = try harness.lintUi(&body, allocator);
        defer measured.findings.deinit();
        defer measured.dump.deinit();
        var mine: usize = 0;
        for (measured.findings.items) |finding| {
            if (!inspect_drawer.isOwnSource(finding.src_file)) continue;
            mine += 1;
            std.debug.print("scale {d}: {s}:{d}: {s}: {s} {s}\n", .{
                scale,
                finding.src_file,
                finding.src_line,
                @tagName(finding.rule),
                finding.widget,
                finding.message,
            });
        }
        try expectEqual(@as(usize, 0), mine);
    }
}

test "Add component offers what ANY selected entity lacks, and adds it to exactly those" {
    if (!hasGit()) return error.SkipZigTest;
    var harness = try openHarness(1.0);
    defer harness.deinit();
    var fixture = try Fixture.init();
    defer fixture.deinit();
    // Lamp_B already has a MeshRenderer; the other two do not.
    var mesh = components.MeshRenderer{};
    mesh.setMesh("sphere");
    try fixture.session.world.setComponent(fixture.lamps[1], components.MeshRenderer, mesh);
    preview_pane.commitDirectEdit(fixture.session, allocator, "a mesh on one lamp");
    var body = Body{ .fixture = &fixture };
    try harness.settle(&body, 6);

    // Offered, because two of the three lack it.
    const index = for (fixture.drawer.add_names, 0..) |name, position| {
        if (std.mem.eql(u8, name, "MeshRenderer")) break position;
    } else return error.MeshRendererNotOffered;
    try expect(index < inspect_drawer.max_tagged_items);

    const before = try fixture.commitCount();
    try clickTag(&harness, &body, inspect_drawer.add_component_tag);
    try harness.settle(&body, 2);
    try clickTag(&harness, &body, inspect_drawer.item_tags[index]);
    for (fixture.lamps) |lamp| try expect(fixture.session.world.getComponent(lamp, components.MeshRenderer) != null);
    // Lamp_B's own mesh was left alone: an add is not a reset.
    try expectEqualStrings("sphere", fixture.session.world.getComponent(fixture.lamps[1], components.MeshRenderer).?.getMesh());
    try fixture.expectOneCheckpoint(before, "edit: Added MeshRenderer to 2 entities");
}

test "a set edit while playing is kept for all three by keep_play_changes, as one checkpoint" {
    if (!hasGit()) return error.SkipZigTest;
    var harness = try openHarness(1.0);
    defer harness.deinit();
    var fixture = try Fixture.init();
    defer fixture.deinit();
    var body = Body{ .fixture = &fixture };
    fixture.drawer.tag_field = .{ .component = "Light", .field = "intensity" };
    try harness.settle(&body, 6);

    const ops = fixture.session.ops();
    try ops.setPlayState(.playing);
    try typeIntoTag(&harness, &body, inspect_drawer.scalar_field_tag, "7");
    for (0..3) |index| try expectEqual(@as(f32, 7), fixture.light(index).intensity);
    // One change per lamp, for the Keep card — and no checkpoint while
    // playing (the preview's pending edit is dropped: the world is a snapshot).
    try expectEqual(@as(usize, 3), fixture.session.play_changes.count());
    fixture.pending = .{};

    try ops.setPlayState(.stopped);
    try expectEqual(@as(f32, 1), fixture.light(0).intensity);
    const before = try fixture.commitCount();
    const kept = try ops.keepPlayChanges(allocator);
    defer Session.freeKeptPlayChanges(allocator, kept);
    try expectEqual(@as(u32, 3), kept.kept);
    for (0..3) |index| try expectEqual(@as(f32, 7), fixture.light(index).intensity);
    try fixture.expectOneCheckpoint(before, "edit: Kept 3 play-mode changes");
}

test "the x on a shared card takes the component off every selected entity, in one checkpoint" {
    if (!hasGit()) return error.SkipZigTest;
    var harness = try openHarness(1.0);
    defer harness.deinit();
    var fixture = try Fixture.init();
    defer fixture.deinit();
    var body = Body{ .fixture = &fixture };
    try harness.settle(&body, 6);

    const before = try fixture.commitCount();
    // Light is the second card; its header's `×` is the second
    // `remove_component` button, which the card tags for a test.
    try clickTag(&harness, &body, inspect_drawer.remove_component_tags[1]);
    for (fixture.lamps) |lamp| try expect(fixture.session.world.getComponent(lamp, LightComponent) == null);
    try fixture.expectOneCheckpoint(before, "edit: Removed Light from 3 entities");
}
