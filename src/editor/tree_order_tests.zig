//! **The scene tree with a real mouse: dropping BETWEEN rows, and Shift/Ctrl.**
//! (the plan "The entity list
//! becomes a tree" and "Multi-select".)
//!
//! A row's middle half is the row — a drop there reparents, as it always did —
//! and its top and bottom quarter are the gaps beside it: a drop there puts the
//! dragged rows into that position among the siblings, which the ECS now keeps
//! (`World.setParentAt`) and the scene file now records (`"children"`,
//! `"roots"`). Everything here is driven the way a hand drives it:
//!
//!   a real mouse in a real dvui frame, at 100 % and at 175 % → the drawer's
//!   drop zones → `ops.reparent` with an `index` → `InspectDrawer.takeEdit`
//!   → `PendingCheckpoint` → `preview_pane.commitDirectEdit` → **git**
//!
//! and the answers come out of the world, the committed scene file and the
//! project's own history — plus the rendered frame, for the insertion line.
const std = @import("std");
const dvui = @import("dvui");
const ds = @import("dvui_ds");
const harness_mod = @import("pane_test_harness.zig");
const headless = @import("../gpu/headless.zig");
const inspect_drawer = @import("inspect_drawer.zig");
const preview_pane = @import("preview_pane.zig");
const context_mod = @import("context.zig");
const scene_tree = @import("scene_tree.zig");
const ui_dump = @import("ui_dump.zig");
const ops_mod = @import("../ops/ops.zig");
const components = @import("../components/mod.zig");
const world_matrices = @import("../scene/world_matrices.zig");
const math = @import("../math/vec.zig");
const Transform = @import("../math/transform.zig").Transform;

const Session = ops_mod.Session;
const Project = ops_mod.Project;
const Entity = context_mod.Entity;
const Harness = harness_mod.Harness;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

/// The two display scales every test here runs at: the harness default, and
/// 1.75, a common laptop setting.
const scales = [_]f32{ 1, 1.75 };

/// The window, in LOGICAL pixels: the physical target is this times the
/// scale, so both runs lay the drawer out identically and only the pixel grid
/// differs — which is exactly what a DPI change is.
const logical_width: f32 = 700;
const logical_height: f32 = 900;

fn hasGit() bool {
    const result = std.process.run(allocator, std.testing.io, .{ .argv = &.{ "git", "--version" } }) catch return false;
    defer allocator.free(result.stdout);
    defer allocator.free(result.stderr);
    return result.term.success();
}

/// A git-backed `empty` project (its Camera and Sun) plus a Pile holding three
/// crates and a Ground, all committed, with the drawer open over it.
const Fixture = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    session: *Session,
    drawer: inspect_drawer.InspectDrawer = .{},
    pending: preview_pane.PendingCheckpoint = .{},
    ctx: context_mod.Context,
    now: f64 = 1.0,
    camera: Entity = 0,
    sun: Entity = 0,
    pile: Entity = 0,
    crates: [3]Entity = @splat(0),
    ground: Entity = 0,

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

    /// The scene, made through the same ops the agent uses, then committed so
    /// every later checkpoint is measured against a clean tree.
    fn build(self: *Fixture) !void {
        const ops = self.session.ops();
        self.camera = self.session.findEntityByName("Camera") orelse return error.TemplateChanged;
        self.sun = self.session.findEntityByName("Sun") orelse return error.TemplateChanged;
        self.pile = try ops.spawn(.{ .name = "Pile", .components_json = "{\"Transform\":{\"position\":[2,0,-1],\"rotation\":[0,0.38268343,0,0.9238795]}}" });
        for (&self.crates, 0..) |*crate, index| {
            var name_buffer: [16]u8 = undefined;
            var json_buffer: [96]u8 = undefined;
            crate.* = try ops.spawn(.{
                .name = try std.fmt.bufPrint(&name_buffer, "Crate_{d}", .{index + 1}),
                .components_json = try std.fmt.bufPrint(&json_buffer, "{{\"Transform\":{{\"position\":[{d},0.5,0]}},\"MeshRenderer\":{{\"mesh\":\"cube\"}}}}", .{index}),
                .parent = self.pile,
            });
        }
        self.ground = try ops.spawn(.{ .name = "Ground", .components_json = "{\"Transform\":{\"position\":[0,-0.5,3]}}" });
        preview_pane.commitDirectEdit(self.session, allocator, "the pile");
        self.drawer.state.open = true;
        self.drawer.reveal = 1;
    }

    fn drainEdit(self: *Fixture) void {
        if (self.drawer.takeEdit()) |edit| self.pending.add(edit.caption, edit.key, self.now);
    }

    /// Commit whatever the drawer recorded, the way the preview pane does once
    /// a burst goes quiet. Answers false when nothing was pending.
    fn flush(self: *Fixture) bool {
        var buffer: [preview_pane.PendingCheckpoint.caption_bytes]u8 = undefined;
        const caption = self.pending.take(&buffer) orelse return false;
        preview_pane.commitDirectEdit(self.session, allocator, caption);
        return true;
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

    fn expectHead(self: *Fixture, expected: []const u8) !void {
        const raw = try self.git(&.{ "log", "-1", "--format=%s" });
        defer allocator.free(raw);
        try expectEqualStrings(expected, std.mem.trim(u8, raw, " \r\n"));
    }

    /// The scene file as COMMITTED — what a checkout, a teammate and the next
    /// session get, as opposed to what this process holds in memory.
    fn committedScene(self: *Fixture) ![]u8 {
        return self.git(&.{ "show", "HEAD:scenes/main.json" });
    }

    fn children(self: *Fixture, parent: Entity) []const Entity {
        return self.session.world.getChildren(parent) orelse &.{};
    }

    fn roots(self: *Fixture, out: *std.ArrayList(Entity)) ![]const Entity {
        out.clearRetainingCapacity();
        try self.session.world.appendRoots(allocator, out);
        return out.items;
    }

    fn worldPosition(self: *Fixture, entity: Entity) [4]f32 {
        return world_matrices.transformOf(&self.session.world, entity).position;
    }
};

/// The drawer alone in a window; every frame's edit goes to the pending
/// checkpoint, as `PreviewPane.draw` would take it.
const Body = struct {
    fixture: *Fixture,

    pub fn draw(self: *Body) void {
        var area = dvui.overlay(@src(), .{ .expand = .both });
        const viewport = dvui.windowRectScale().rectFromPhysical(area.data().contentRectScale().r);
        // No backdrop: the glass falls back to its opaque surface, same layout.
        self.fixture.drawer.draw(&self.fixture.ctx, self.fixture.session, viewport, .{ .backdrop = null });
        area.deinit();
        self.fixture.drainEdit();
    }
};

fn openHarness(scale: f32) !Harness {
    var harness = try harness_mod.openShared(
        allocator,
        @intFromFloat(logical_width * scale),
        @intFromFloat(logical_height * scale),
    );
    harness.scale = scale;
    return harness;
}

// ─── Where the rows are ─────────────────────────────────────────────────────

/// One row SLOT of the list: the physical band the pointer answers over. The
/// slots do not move when the rows are reordered — row `i` of the model is
/// always drawn in slot `i` of an unscrolled list — so one sweep serves a
/// whole test.
const Slot = struct { top: f32, bottom: f32 };

const RowMap = struct {
    slots: [16]Slot = undefined,
    len: usize = 0,
    /// Over the names: right of the indent and the icon, left of the id and
    /// the eye, lock and `⋯` buttons, which claim their own presses.
    x: f32 = 0,
    /// The visible list, for "under the last row".
    list: dvui.Rect.Physical = .{},
    /// Whose rows these are: the drawer alone, or the one inside a preview.
    drawer: *const inspect_drawer.InspectDrawer,

    fn slotOf(self: *const RowMap, entity: Entity) !Slot {
        const index = self.drawer.tree.rowIndexOf(entity) orelse return error.RowNotShown;
        if (index >= self.len) return error.RowNotOnScreen;
        return self.slots[index];
    }

    /// A point `fraction` of the way down `entity`'s row.
    fn at(self: *const RowMap, entity: Entity, fraction: f32) !dvui.Point.Physical {
        const slot = try self.slotOf(entity);
        return .{ .x = self.x, .y = slot.top + (slot.bottom - slot.top) * fraction };
    }
};

/// Sweep the list one physical pixel at a time and record where each row
/// starts and ends ANSWERING THE POINTER — the geometric hover the drop zones
/// are computed from, so a point this map calls "the top quarter" is the top
/// quarter the drawer sees.
fn mapRows(harness: *Harness, body: anytype, drawer: *const inspect_drawer.InspectDrawer) !RowMap {
    var map: RowMap = .{ .list = drawer.chrome.tree_list, .drawer = drawer };
    try expect(map.list.h > 0);
    map.x = map.list.x + map.list.w * 0.42;
    var current: ?Entity = null;
    var y = map.list.y;
    const bottom = map.list.y + map.list.h;
    while (y < bottom) : (y += 1) {
        try harness.open();
        try harness.moveTo(map.x, y);
        body.draw();
        try harness.close();
        const hovered = drawer.hoveredRow();
        if (hovered != current) {
            if (current != null) map.slots[map.len - 1].bottom = y;
            if (hovered != null) {
                if (map.len == map.slots.len) break;
                map.slots[map.len] = .{ .top = y, .bottom = bottom };
                map.len += 1;
            }
            current = hovered;
        }
    }
    try expectEqual(drawer.tree.rowSlice().len, map.len);
    return map;
}

// ─── Gestures ───────────────────────────────────────────────────────────────

/// Press on `from` and travel to `to` in `steps` frames, then rest there for
/// two more — the pointer still DOWN, so the caller can look at what the drag
/// shows before it lets go (`release`).
fn dragAndHold(harness: *Harness, body: anytype, from: dvui.Point.Physical, to: dvui.Point.Physical) !void {
    try harness.open();
    try harness.moveTo(from.x, from.y);
    try harness.press();
    body.draw();
    try harness.close();
    const steps: usize = 6;
    for (1..steps + 1) |step| {
        const fraction = @as(f32, @floatFromInt(step)) / @as(f32, @floatFromInt(steps));
        try harness.open();
        try harness.moveTo(from.x + (to.x - from.x) * fraction, from.y + (to.y - from.y) * fraction);
        body.draw();
        try harness.close();
    }
    try harness.settle(body, 2);
}

fn release(harness: *Harness, body: anytype) !void {
    try harness.open();
    try harness.release();
    body.draw();
    try harness.close();
    try harness.settle(body, 2);
}

fn dragTo(harness: *Harness, body: anytype, from: dvui.Point.Physical, to: dvui.Point.Physical) !void {
    try dragAndHold(harness, body, from, to);
    try release(harness, body);
}

/// A click with `mod` held for it (dvui stamps a mouse event with the last
/// KEY event's modifiers, so the key goes down first).
fn clickWith(harness: *Harness, body: anytype, point: dvui.Point.Physical, mod: dvui.enums.Mod) !void {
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

// ─── The picture ────────────────────────────────────────────────────────────

/// How many pixels in the physical band `top .. top + height`, right of
/// `left`, are the accent colour — the insertion line, and nothing else the
/// tree paints in a solid accent that wide.
fn accentPixels(harness: *Harness, left: f32, top: f32, height: f32, save_as: ?[]const u8) !usize {
    const pixels = try headless.readback(allocator, harness.device.instance, harness.device.device, harness.device.queue, &harness.target);
    defer allocator.free(pixels);
    if (save_as) |path| {
        try ui_dump.writeShot(allocator, .{ .pixels = pixels, .width = harness.width, .height = harness.height }, path);
    }
    const accent = ds.tokens.current.accent;
    const x_from: usize = @intFromFloat(@max(0, left));
    const y_from: usize = @intFromFloat(@max(0, @floor(top)));
    const y_to: usize = @min(harness.height, @as(usize, @intFromFloat(@ceil(top + height))));
    var count: usize = 0;
    for (y_from..y_to) |y| {
        for (x_from..harness.width) |x| {
            const at = (y * harness.width + x) * 4;
            const close = channelNear(pixels[at], accent.r) and channelNear(pixels[at + 1], accent.g) and channelNear(pixels[at + 2], accent.b);
            if (close) count += 1;
        }
    }
    return count;
}

fn channelNear(value: u8, want: u8) bool {
    const difference = @as(i16, value) - @as(i16, want);
    return @abs(difference) <= 6;
}

/// **The tree lints clean**: no layout finding on any widget drawn inside the
/// tree's list. Findings elsewhere in the drawer are printed, not failed —
/// they are the property panel's (the `+N more` chip of a multi-selection and
/// the Add-component dropdown at 175 %, the second of which
/// `tests/ui/lint-baseline.json` already carries) and not what this file is
/// about.
fn expectNoTreeLint(harness: *Harness, body: *Body, label: []const u8) !void {
    var lint = try harness.lintUi(body, allocator);
    defer lint.findings.deinit();
    defer lint.dump.deinit();
    const list = body.fixture.drawer.chrome.tree_list;
    var in_tree: usize = 0;
    for (lint.findings.items) |finding| {
        const inside = for (lint.dump.frame.widgets) |widget| {
            if (widget.src_line != finding.src_line or !std.mem.eql(u8, widget.src_file, finding.src_file)) continue;
            const rect = widget.physical;
            const overlaps = rect.x < list.x + list.w and rect.right() > list.x and rect.y < list.y + list.h and rect.bottom() > list.y;
            if (overlaps) break true;
        } else false;
        if (inside) in_tree += 1;
        std.debug.print("tree order ({s}) @{d}{s}: {s}:{d} {s}: {s}\n", .{
            label,
            harness.scale,
            if (inside) " IN THE TREE" else "",
            finding.src_file,
            finding.src_line,
            @tagName(finding.rule),
            finding.message,
        });
    }
    try expectEqual(@as(usize, 0), in_tree);
}

// ─── Tests ──────────────────────────────────────────────────────────────────

test "a row dropped in the gap above another moves there, after a line says so, at 100 and 175 percent" {
    if (!hasGit()) return error.SkipZigTest;
    for (scales) |scale| {
        var harness = try openHarness(scale);
        defer harness.deinit();
        var fixture = try Fixture.init();
        defer fixture.deinit();
        try fixture.build();
        var body = Body{ .fixture = &fixture };
        try harness.settle(&body, 6);
        const rows = try mapRows(&harness, &body, &fixture.drawer);
        const crates = fixture.crates;
        const before: Transform = fixture.session.world.getComponent(crates[2], Transform).?.*;

        // Crate_3 by its middle, into the top quarter of Crate_1.
        const from = try rows.at(crates[2], 0.5);
        const onto = try rows.at(crates[0], 0.12);
        try dragAndHold(&harness, &body, from, onto);

        // Before the release: a line on Crate_1's top edge, indented one level
        // (a sibling in the pile), and no row highlighted as a drop target.
        const line = fixture.drawer.drag_line orelse return error.NoInsertionLine;
        try expectEqual(crates[0], line.entity);
        try expectEqual(scene_tree.DropLine.Edge.top, line.edge);
        try expectEqual(@as(u16, 1), line.depth);
        try expectEqual(@as(?Entity, null), fixture.drawer.drag_target);
        // …and it is really painted: a solid accent run along that edge.
        const slot = try rows.slotOf(crates[0]);
        var path_buffer: [96]u8 = undefined;
        const path = try std.fmt.bufPrint(&path_buffer, ".zig-cache/ui-review/tree-drop-line@{d:.2}.png", .{scale});
        const painted = try accentPixels(&harness, rows.list.x, slot.top, 2 * scale, path);
        // The line runs from the depth-1 icon column to the list's right edge:
        // well over 200 logical px, two logical px thick.
        try expect(@as(f32, @floatFromInt(painted)) > 200 * scale * 1.5 * scale);
        // Mid-drag, the drawer still lints clean.
        try expectNoTreeLint(&harness, &body, "mid-drag");

        try release(&harness, &body);
        try std.testing.expectEqualSlices(Entity, &.{ crates[2], crates[0], crates[1] }, fixture.children(fixture.pile));
        // A reorder is not a reparent: the Transform is bit for bit what it was.
        try expect(std.mem.eql(u8, std.mem.asBytes(&before), std.mem.asBytes(fixture.session.world.getComponent(crates[2], Transform).?)));
        try expectEqual(@as(?scene_tree.DropLine, null), fixture.drawer.drag_line);

        // One edit, one checkpoint, and the order is in the committed file.
        try expect(fixture.flush());
        try fixture.expectHead("edit: Moved Crate_3 above Crate_1");
        const scene = try fixture.committedScene();
        defer allocator.free(scene);
        var expected_buffer: [48]u8 = undefined;
        const expected = try std.fmt.bufPrint(&expected_buffer, "\"children\": [{d}, {d}, {d}]", .{ crates[2], crates[0], crates[1] });
        try expect(std.mem.indexOf(u8, scene, expected) != null);
    }
}

test "the bottom quarter, the space under the last row, and the middle of a row, at 100 and 175 percent" {
    if (!hasGit()) return error.SkipZigTest;
    for (scales) |scale| {
        var harness = try openHarness(scale);
        defer harness.deinit();
        var fixture = try Fixture.init();
        defer fixture.deinit();
        try fixture.build();
        var body = Body{ .fixture = &fixture };
        try harness.settle(&body, 6);
        const rows = try mapRows(&harness, &body, &fixture.drawer);
        const crates = fixture.crates;
        var root_list: std.ArrayList(Entity) = .empty;
        defer root_list.deinit(allocator);

        // Ground (a root) into the bottom quarter of Crate_1: into the pile,
        // second — a reparent AND a position, keeping the world transform.
        const ground_world = fixture.worldPosition(fixture.ground);
        try dragTo(&harness, &body, try rows.at(fixture.ground, 0.5), try rows.at(crates[0], 0.88));
        try std.testing.expectEqualSlices(Entity, &.{ crates[0], fixture.ground, crates[1], crates[2] }, fixture.children(fixture.pile));
        const ground_now = fixture.worldPosition(fixture.ground);
        for (0..3) |lane| try std.testing.expectApproxEqAbs(ground_world[lane], ground_now[lane], 1e-4);
        try expect(fixture.flush());
        try fixture.expectHead("edit: Moved Ground below Crate_1");

        // The Camera into the empty space under the last row: the end of the
        // scene roots, which is also where the file says it is.
        const last = fixture.drawer.tree.rowSlice()[fixture.drawer.tree.rowSlice().len - 1].entity;
        const last_slot = try rows.slotOf(last);
        try expect(rows.list.y + rows.list.h - last_slot.bottom > 10 * scale);
        const under = dvui.Point.Physical{ .x = rows.x, .y = last_slot.bottom + 6 * scale };
        try dragAndHold(&harness, &body, try rows.at(fixture.camera, 0.5), under);
        const end_line = fixture.drawer.drag_line orelse return error.NoInsertionLine;
        try expectEqual(last, end_line.entity);
        try expectEqual(@as(u16, 0), end_line.depth);
        try release(&harness, &body);
        const now_roots = try fixture.roots(&root_list);
        try expectEqual(fixture.camera, now_roots[now_roots.len - 1]);
        try expect(fixture.flush());
        try fixture.expectHead("edit: Moved Camera to the end of the scene");
        {
            const scene = try fixture.committedScene();
            defer allocator.free(scene);
            var expected_buffer: [48]u8 = undefined;
            const expected = try std.fmt.bufPrint(&expected_buffer, "\"roots\": [{d}, {d}, {d}]", .{ fixture.sun, fixture.pile, fixture.camera });
            try expect(std.mem.indexOf(u8, scene, expected) != null);
        }

        // The middle of a row is still the reparent it always was.
        try dragTo(&harness, &body, try rows.at(crates[2], 0.5), try rows.at(fixture.sun, 0.5));
        try expectEqual(@as(?Entity, fixture.sun), fixture.session.world.getParent(crates[2]));
        try expect(fixture.flush());
        try fixture.expectHead("edit: Parented Crate_3 under Sun");
    }
}

test "a dragged selection lands together, in row order, above the row it was dropped on" {
    if (!hasGit()) return error.SkipZigTest;
    var harness = try openHarness(1.75);
    defer harness.deinit();
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try fixture.build();
    var body = Body{ .fixture = &fixture };
    try harness.settle(&body, 6);
    const rows = try mapRows(&harness, &body, &fixture.drawer);
    const crates = fixture.crates;

    // Crate_3 then Crate_2, selected in THAT order; dragged by Crate_2 to the
    // top of the pile. They land in the order they were on screen.
    try clickWith(&harness, &body, try rows.at(crates[2], 0.5), .none);
    try clickWith(&harness, &body, try rows.at(crates[1], 0.5), @import("shortcuts.zig").primary_mod);
    try expectEqual(@as(usize, 2), fixture.drawer.state.selection.count());
    try dragTo(&harness, &body, try rows.at(crates[1], 0.5), try rows.at(crates[0], 0.1));
    try std.testing.expectEqualSlices(Entity, &.{ crates[1], crates[2], crates[0] }, fixture.children(fixture.pile));
    try expect(fixture.flush());
    try fixture.expectHead("edit: Moved 2 entities above Crate_1");
}

test "a drop into the gap a row is already in changes nothing and records nothing" {
    if (!hasGit()) return error.SkipZigTest;
    var harness = try openHarness(1);
    defer harness.deinit();
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try fixture.build();
    var body = Body{ .fixture = &fixture };
    try harness.settle(&body, 6);
    const rows = try mapRows(&harness, &body, &fixture.drawer);
    const crates = fixture.crates;

    // Crate_2 into the gap under Crate_1 — which is where it already is. A
    // caption here would be a checkpoint claiming a move nobody made.
    try dragTo(&harness, &body, try rows.at(crates[1], 0.5), try rows.at(crates[0], 0.9));
    try std.testing.expectEqualSlices(Entity, &.{ crates[0], crates[1], crates[2] }, fixture.children(fixture.pile));
    try expect(!fixture.flush());
    try fixture.expectHead("edit: the pile");
}

test "Shift-click takes the visible rows between, Ctrl-click toggles one, at 100 and 175 percent" {
    if (!hasGit()) return error.SkipZigTest;
    for (scales) |scale| {
        var harness = try openHarness(scale);
        defer harness.deinit();
        var fixture = try Fixture.init();
        defer fixture.deinit();
        try fixture.build();
        var body = Body{ .fixture = &fixture };
        try harness.settle(&body, 6);
        const rows = try mapRows(&harness, &body, &fixture.drawer);
        const selection = &fixture.drawer.state.selection;
        const crates = fixture.crates;

        // Rows: Camera, Sun, Pile, Crate_1, Crate_2, Crate_3, Ground.
        try clickWith(&harness, &body, try rows.at(fixture.sun, 0.5), .none);
        try clickWith(&harness, &body, try rows.at(crates[1], 0.5), .lshift);
        try expectEqual(@as(usize, 4), selection.count());
        for ([_]Entity{ fixture.sun, fixture.pile, crates[0], crates[1] }) |entity| try expect(selection.isSelected(entity));
        try expectEqual(@as(?Entity, crates[1]), selection.primary());

        // Shift back up from the same anchor shrinks the range, not grows it.
        try clickWith(&harness, &body, try rows.at(fixture.pile, 0.5), .lshift);
        try expectEqual(@as(usize, 2), selection.count());
        try expect(selection.isSelected(fixture.sun) and selection.isSelected(fixture.pile));

        // Ctrl toggles one row: out, then in again, the rest untouched.
        try clickWith(&harness, &body, try rows.at(fixture.sun, 0.5), @import("shortcuts.zig").primary_mod);
        try expectEqual(@as(usize, 1), selection.count());
        try expect(!selection.isSelected(fixture.sun));
        try clickWith(&harness, &body, try rows.at(fixture.ground, 0.5), @import("shortcuts.zig").primary_mod);
        try expectEqual(@as(usize, 2), selection.count());
        try expectEqual(@as(?Entity, fixture.ground), selection.primary());

        // Nothing here was an edit: no caption, no checkpoint.
        try expect(!fixture.flush());
        try expectNoTreeLint(&harness, &body, "multi-select");

        // A plain click replaces the set.
        try clickWith(&harness, &body, try rows.at(crates[2], 0.5), .none);
        try expectEqual(@as(usize, 1), selection.count());
        try expect(selection.isSelected(crates[2]));
    }
}

// ─── A screen: the menu the tree reorders is the menu the game draws ─────────

/// A title menu as a person would author it: ids in creation order, Play,
/// Options, Quit.
const menu_json =
    \\{"zigame_scene": 1, "entities": [
    \\  {"id": 0, "name": "Screen", "components": {"Screen": {"name": "menu"}}},
    \\  {"id": 1, "name": "Menu", "parent": 0, "components": {"Panel": {
    \\    "layout": "column", "gap": 20, "padding": 0, "size": [100, 100],
    \\    "width_mode": "percent", "height_mode": "percent"}}},
    \\  {"id": 2, "name": "Play", "parent": 1, "components": {"Button": {"label": "Play", "size": [360, 90]}}},
    \\  {"id": 3, "name": "Options", "parent": 1, "components": {"Button": {"label": "Options", "size": [360, 90]}}},
    \\  {"id": 4, "name": "Quit", "parent": 1, "components": {"Button": {"label": "Quit", "size": [360, 90]}}}
    \\]}
;
const menu_play: Entity = 2;
const menu_options: Entity = 3;
const menu_quit: Entity = 4;

/// The screen open in the editor: the whole preview pane (its picture is the
/// screen's own layout, `PreviewPane.screen_nodes`) with the drawer's tree.
const ScreenFixture = struct {
    tmp: std.testing.TmpDir,
    session: *Session,
    pane: preview_pane.PreviewPane,
    ctx: context_mod.Context = .{ .window = undefined, .now = 1, .dt = Session.fixed_dt, .settle_pass = true, .text_input_active = false, .fps = 60, .frame_ms = 16 },

    fn init(harness: *Harness) !ScreenFixture {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(std.testing.io, &buffer);
        var project = try Project.createWithOptions(allocator, buffer[0..length], "empty", "Menu", .{ .git = false });
        defer project.deinit();
        try project.writeFile("ui/menu.json", menu_json);
        const session = try Session.open(allocator, std.testing.io, buffer[0..length]);
        errdefer session.deinit();
        try session.ops().loadScene("ui/menu.json");
        return .{
            .tmp = tmp,
            .session = session,
            .pane = preview_pane.PreviewPane.init(allocator, harness.device.device, harness.device.queue, harness.device.instance, &harness.overlay.renderer, session),
        };
    }

    fn deinit(self: *ScreenFixture) void {
        self.pane.deinit();
        self.session.deinit();
        self.tmp.cleanup();
    }

    pub fn draw(self: *ScreenFixture) void {
        self.pane.draw(&self.ctx);
        self.ctx.now += Session.fixed_dt;
    }

    /// Where `entity` is drawn in the preview, in window pixels.
    fn drawnAt(self: *ScreenFixture, entity: Entity) !dvui.Rect.Physical {
        const view = self.pane.content_rect orelse return error.NoPreview;
        for (self.pane.screen_nodes.items) |node| {
            if (node.entity != entity) continue;
            return .{ .x = view.x + node.rect.x, .y = view.y + node.rect.y, .w = node.rect.w, .h = node.rect.h };
        }
        return error.NotDrawn;
    }
};

test "dragging a menu button's row above another reorders the menu the preview draws, at 100 and 175 percent" {
    const device = try headless.sharedDevice();
    for (scales) |scale| {
        var harness = try Harness.initOn(allocator, device.*, @intFromFloat(1100 * scale), @intFromFloat(800 * scale));
        defer harness.deinit();
        harness.scale = scale;
        var fixture = try ScreenFixture.init(&harness);
        defer fixture.deinit();
        fixture.pane.drawer.state.open = true;
        fixture.pane.drawer.reveal = 1;
        try harness.settle(&fixture, 8);
        // Before: the menu reads Play, Options, Quit from the top.
        try expect((try fixture.drawnAt(menu_play)).y < (try fixture.drawnAt(menu_quit)).y);

        // Quit's row into the gap above Play's, in the drawer's tree.
        const rows = try mapRows(&harness, &fixture, &fixture.pane.drawer);
        try dragTo(&harness, &fixture, try rows.at(menu_quit, 0.5), try rows.at(menu_play, 0.12));
        try std.testing.expectEqualSlices(Entity, &.{ menu_quit, menu_play, menu_options }, fixture.session.world.getChildren(1).?);

        // The preview draws the menu from the same layout the game does: Quit
        // is the top button now, one row above Play.
        const quit = try fixture.drawnAt(menu_quit);
        const play = try fixture.drawnAt(menu_play);
        const options = try fixture.drawnAt(menu_options);
        try expect(quit.y < play.y and play.y < options.y);

        // …and a click on the top button of the picture is a click on Quit:
        // the hit test walks the same list. (The drawer goes first, so its
        // glass is not what the press lands on.)
        fixture.pane.drawer.state.open = false;
        fixture.pane.drawer.state.select(null);
        try harness.settle(&fixture, 4);
        const top = try fixture.drawnAt(menu_quit);
        try harness.clickAt(&fixture, top.x + top.w / 2, top.y + top.h / 2);
        try expectEqual(@as(?Entity, menu_quit), fixture.pane.drawer.state.selected());

        // Saved, it is the file's order too: `"children": [4, 2, 3]`.
        try fixture.session.ops().saveScene("ui/menu.json");
        const saved = try fixture.session.project.readFile(allocator, "ui/menu.json", 1 << 20);
        defer allocator.free(saved);
        try expect(std.mem.indexOf(u8, saved, "\"children\": [4, 2, 3]") != null);
    }
}
