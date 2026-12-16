//! **The Phase 12 gate's editor half, as a test.**
//!
//! The gate reads: *a two-level game — a player prefab instanced in both
//! levels with one override, a door trigger that loads level two additively
//! behind a fade, the window title and gravity changed from `/settings`, a sky
//! with reflections on a metal crate — and every change is a plain file the
//! agent reads back correctly in `check`.*
//!
//! `src/ops/gate12_tests.zig` performs that sentence through the ops; this file
//! is the half only a real frame can answer — the clauses a person does with
//! the mouse — driven through the real preview pane at 100 % and 175 % with a
//! real mouse and real keys, on a git-backed **platformer** project, and
//! answered from the committed files, `check` and `git log`:
//!
//!   - *changed from `/settings`*: the Window tab's title and the Physics tab's
//!     gravity typed and applied, each one `edit:` checkpoint;
//!   - *tags in the tree* (Phase 12's "Tags and layers"): the coins found with
//!     `@coin`, selected with one click, their tag coloured from the row menu;
//!   - *a player prefab*: `prefabs/player.json` dragged out of
//!     `/prefabs` onto the floor, standing there as `Player_2` with nothing
//!     but its Transform in the file, and one override typed and reverted in
//!     the drawer's prefab card;
//!   - *scene files*: `/scenes` duplicates, renames, sets the start
//!     scene and creates one, each a plain file and one `edit:` checkpoint
//!     (step 4, filled in by the scenes stream; run with a duplicate recorded
//!     as a note rather than an edit, it failed on the first `expectHead`);
//!   - and, skipping by name until its stream lands, the Environment card
//!     with the metal crate's reflections measured in pixels.
const std = @import("std");
const dvui = @import("dvui");
const ds = @import("dvui_ds");
const harness_mod = @import("pane_test_harness.zig");
const preview_pane_mod = @import("preview_pane.zig");
const inspect_drawer = @import("inspect_drawer.zig");
const tag_chip = @import("tag_chip.zig");
const scenes_sheet = @import("scenes_sheet.zig");
const context_mod = @import("context.zig");
const ops_mod = @import("../ops/ops.zig");
const blocking_io = @import("../util/blocking_io.zig");
const prefabs_sheet = @import("prefabs_sheet.zig");
const prefab_card = @import("prefab_card.zig");
const prefab = @import("../scene/prefab.zig");
const footprint = @import("../scene/footprint.zig");
const components = @import("../components/mod.zig");
const math = @import("../math/vec.zig");
const api = @import("../ops/api.zig");
const environment_card = @import("environment_card.zig");
const world_renderer = @import("../gpu/world_renderer.zig");

const Session = ops_mod.Session;
const Project = ops_mod.Project;
const Entity = context_mod.Entity;
const Harness = harness_mod.Harness;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

const scales = [_]f32{ 1, 1.75 };

/// Frames of quiet after which the preview commits a pending direct edit
/// (`checkpoint_quiet_seconds` is 0.7 s): a little over a second of them.
const quiet_frames: usize = 70;

fn hasGit() bool {
    const result = std.process.run(allocator, std.testing.io, .{ .argv = &.{ "git", "--version" } }) catch return false;
    defer allocator.free(result.stdout);
    defer allocator.free(result.stderr);
    return result.term.success();
}

/// A git-backed platformer project and the real preview pane over it.
const Gate = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    session: *Session,
    preview: preview_pane_mod.PreviewPane,
    ctx: context_mod.Context,
    harness: *Harness,

    fn init(harness: *Harness) !Gate {
        return initWith(harness, "platformer");
    }

    /// The same, from another template (step 5's sandbox opens under a sky).
    fn initWith(harness: *Harness, template: []const u8) !Gate {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(std.testing.io, &buffer);
        const root = try std.fs.path.join(allocator, &.{ buffer[0..length], "game" });
        errdefer allocator.free(root);
        var project = try Project.createWithOptions(allocator, root, template, "Gate12", .{ .git = true });
        project.deinit();
        const session = try Session.open(allocator, blocking_io.io(), root);
        errdefer session.deinit();
        try session.loadDefaultScene();
        return .{
            .tmp = tmp,
            .root = root,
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

    fn deinit(self: *Gate) void {
        self.preview.deinit();
        self.session.deinit();
        allocator.free(self.root);
        self.tmp.cleanup();
    }

    pub fn draw(self: *Gate) void {
        var root = ds.windowFrame(@src()).focused(true).draw();
        self.preview.draw(&self.ctx);
        root.deinit();
        self.session.tick(Session.fixed_dt);
        self.ctx.now += Session.fixed_dt;
    }

    fn settle(self: *Gate, count: usize) !void {
        for (0..count) |_| {
            try self.harness.open();
            self.draw();
            try self.harness.close();
        }
    }

    fn tagged(self: *Gate, name: []const u8) ?dvui.TagData {
        return self.harness.window().tags.get(name);
    }

    /// Press on a tagged widget one frame, release it the next.
    fn clickTag(self: *Gate, tag: []const u8) !void {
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

    /// Click the way a hand does: arrive, rest two frames, press, release.
    /// `clickTag` presses on the frame the pointer arrives, which lands on
    /// whatever was under it the frame before — in `/scenes`, the tooltip of
    /// the button the last click rested on, which hangs over the next row.
    fn restAndClick(self: *Gate, tag: []const u8) !void {
        try self.harness.open();
        errdefer if (self.harness.encoder != null) self.harness.close() catch {};
        try self.harness.moveToTag(tag);
        self.draw();
        try self.harness.close();
        try self.settle(2);
        try self.harness.open();
        try self.harness.press();
        self.draw();
        try self.harness.close();
        try self.harness.open();
        try self.harness.release();
        self.draw();
        try self.harness.close();
        try self.settle(4);
    }

    /// Type into whatever has the keyboard.
    fn typeText(self: *Gate, text: []const u8) !void {
        try self.harness.open();
        try self.harness.typeText(text);
        self.draw();
        try self.harness.close();
        try self.settle(2);
    }

    /// One key press.
    fn key(self: *Gate, code: dvui.enums.Key) !void {
        try self.harness.open();
        try self.harness.pressKey(code);
        self.draw();
        try self.harness.close();
        try self.settle(3);
    }

    /// Click a field, select what it holds, type over it.
    fn typeInto(self: *Gate, tag: []const u8, text: []const u8) !void {
        try self.clickTag(tag);
        try self.harness.open();
        try self.harness.selectAll();
        self.draw();
        try self.harness.close();
        try self.harness.open();
        try self.harness.typeText(text);
        self.draw();
        try self.harness.close();
        try self.settle(3);
    }

    fn click(self: *Gate, point: dvui.Point.Physical) !void {
        try self.harness.open();
        try self.harness.moveTo(point.x, point.y);
        try self.harness.press();
        try self.harness.release();
        self.draw();
        try self.harness.close();
        try self.settle(3);
    }

    fn git(self: *Gate, args: []const []const u8) ![]u8 {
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

    fn expectHead(self: *Gate, subject: []const u8) !void {
        const raw = try self.git(&.{ "log", "-1", "--format=%s" });
        defer allocator.free(raw);
        try expectEqualStrings(subject, std.mem.trim(u8, raw, " \r\n"));
    }

    /// `project.json` as committed, parsed into `arena`.
    fn committedManifest(self: *Gate, arena: std.mem.Allocator) !std.json.Value {
        const bytes = try self.git(&.{ "show", "HEAD:project.json" });
        defer allocator.free(bytes);
        return std.json.parseFromSliceLeaky(std.json.Value, arena, bytes, .{ .allocate = .alloc_always });
    }

    /// `check` answers no errors.
    fn expectCheckClean(self: *Gate) !void {
        const result = try self.session.ops().check(allocator);
        defer Session.freeCheckResult(allocator, result);
        for (result.diagnostics) |diagnostic| {
            if (diagnostic.severity == .err) std.debug.print("check: {s}: {s}\n", .{ diagnostic.path orelse "-", diagnostic.message });
        }
        try expect(result.ok);
    }

    fn expectLintClean(self: *Gate, label: []const u8) !void {
        var lint = try self.harness.lintUi(self, allocator);
        defer lint.findings.deinit();
        defer lint.dump.deinit();
        for (lint.findings.items) |finding| {
            std.debug.print("gate 12 ({s}) @{d}: {s}:{d} {s}: {s}\n", .{ label, self.harness.scale, finding.src_file, finding.src_line, @tagName(finding.rule), finding.message });
        }
        try expectEqual(@as(usize, 0), lint.findings.items.len);
    }
};

fn number(value: std.json.Value) !f64 {
    return switch (value) {
        .integer => |whole| @floatFromInt(whole),
        .float => |real| real,
        else => error.NotANumber,
    };
}

// ─── Step 1: the window title and gravity, from /settings ──────────────────

test "gate 12 editor step 1: the window title and gravity are typed into /settings with a real mouse and keys, each an edit checkpoint, and check reads them back" {
    if (!hasGit()) return error.SkipZigTest;
    for (scales) |scale| {
        var harness = try harness_mod.openShared(allocator, 1920, 1440);
        defer harness.deinit();
        harness.scale = scale;
        var gate = try Gate.init(&harness);
        defer gate.deinit();
        try gate.settle(6);
        gate.preview.openSettings();
        try gate.settle(6);

        try gate.clickTag("settings.window-tab");
        try gate.typeInto("settings.window.title", "Two Levels");
        try gate.clickTag("settings.window.apply");
        try expect(gate.tagged("settings.window.problem") == null);
        try gate.expectLintClean("window tab");
        try gate.settle(quiet_frames);
        try gate.expectHead("edit: Window settings saved for the next game run");

        try gate.clickTag("settings.physics-tab");
        try gate.typeInto("physics.gravity.y", "-12");
        try gate.clickTag("physics.apply");
        try expect(gate.tagged("physics.problem") == null);
        try gate.expectLintClean("physics tab");
        try gate.settle(quiet_frames);
        try gate.expectHead("edit: Updated physics settings");

        // The committed file says both, the way an agent reads it.
        var arena_state = std.heap.ArenaAllocator.init(allocator);
        defer arena_state.deinit();
        const manifest = try gate.committedManifest(arena_state.allocator());
        try expectEqualStrings("Two Levels", manifest.object.get("window").?.object.get("title").?.string);
        const gravity = manifest.object.get("gravity").?.array.items;
        try expectEqual(@as(f64, -12), try number(gravity[1]));
        // …the live session and `check` agree.
        try expectEqual(@as(f32, -12), (try gate.session.project.manifest().physicsSettings()).gravity[1]);
        try gate.expectCheckClean();
    }
}

// ─── Step 2: tags and layers in the tree ──────────────────────────────────

/// The template's coins, by name.
fn coins(gate: *Gate, out: []Entity) usize {
    var count: usize = 0;
    var iterator = gate.session.world.entityIterator();
    while (iterator.next()) |entity| {
        const name = gate.session.world.getName(entity) orelse continue;
        if (!std.mem.eql(u8, name, "Coin") or count == out.len) continue;
        out[count] = entity;
        count += 1;
    }
    return count;
}

test "gate 12 editor step 2: the coins are found by tag, selected with one click, and their tag coloured from the row menu into project.json" {
    if (!hasGit()) return error.SkipZigTest;
    for (scales) |scale| {
        var harness = try harness_mod.openShared(allocator, 1920, 1440);
        defer harness.deinit();
        harness.scale = scale;
        var gate = try Gate.init(&harness);
        defer gate.deinit();
        var found: [16]Entity = undefined;
        const coin_count = coins(&gate, &found);
        try expectEqual(@as(usize, 10), coin_count);
        gate.preview.drawer.state.open = true;
        gate.preview.drawer.reveal = 1;
        try gate.settle(8);

        // `@coin`: ten rows, each with its chip; "Select 10" takes them all.
        try gate.typeInto(inspect_drawer.tree_filter_tag, "@coin");
        try expectEqual(@as(usize, 10), gate.preview.drawer.tree.rowSlice().len);
        try gate.clickTag(inspect_drawer.select_matches_tag);
        try expectEqual(@as(usize, 10), gate.preview.drawer.state.selection.count());
        // …and the session's selection is the same ten: what the agent's
        // `get_selection` answers.
        {
            const selection = try gate.session.ops().getSelection(allocator);
            defer Session.freeSelection(allocator, selection);
            try expectEqual(@as(usize, 10), selection.entities.len);
        }
        // One click on a coin's chip does the same, with nothing selected.
        try gate.click(.{ .x = 4, .y = 4 });
        gate.preview.drawer.state.select(null);
        try gate.settle(3);
        const chip = gate.preview.drawer.chipRect(found[0]) orelse return error.NoChip;
        try gate.click(.{ .x = chip.x + chip.w / 2, .y = chip.y + chip.h / 2 });
        try expectEqual(@as(usize, 10), gate.preview.drawer.state.selection.count());

        // Right-click the first coin's row, pick yellow.
        const list = gate.preview.drawer.chrome.tree_list;
        try harness.open();
        try harness.moveTo(list.x + list.w * 0.3, chip.y + chip.h / 2);
        try harness.pressButton(.right);
        try harness.releaseButton(.right);
        gate.draw();
        try harness.close();
        try gate.settle(3);
        try gate.expectLintClean("row menu");
        try gate.clickTag(tag_chip.swatch_tags[2]); // yellow
        try gate.settle(quiet_frames);
        try gate.expectHead("edit: Coloured the coin tag yellow");
        var arena_state = std.heap.ArenaAllocator.init(allocator);
        defer arena_state.deinit();
        const manifest = try gate.committedManifest(arena_state.allocator());
        try expectEqualStrings("yellow", manifest.object.get("editor").?.object.get("tag_colors").?.object.get("coin").?.string);
        try gate.expectCheckClean();
    }
}

// ─── Steps the other streams own ──────────────────────────────────────────

/// The committed `scenes/main.json` entry of `name`, parsed into `arena`.
fn committedEntry(gate: *Gate, arena: std.mem.Allocator, name: []const u8) !std.json.ObjectMap {
    const bytes = try gate.git(&.{ "show", "HEAD:scenes/main.json" });
    defer allocator.free(bytes);
    const document = try std.json.parseFromSliceLeaky(std.json.Value, arena, bytes, .{ .allocate = .alloc_always });
    for (document.object.get("entities").?.array.items) |entity| {
        const found = entity.object.get("name") orelse continue;
        if (found == .string and std.mem.eql(u8, found.string, name)) return entity.object;
    }
    return error.NoSuchEntityInFile;
}

/// Wheel the drawer's property panel (down: negative) until `tag` is on
/// screen, the way a person scrolls to a card.
fn wheelPanelTo(gate: *Gate, tag: []const u8, direction: f32) !void {
    var notches: usize = 0;
    while (notches < 60) : (notches += 1) {
        const panel = gate.preview.drawer.panelMeasure().viewport;
        // WHOLLY inside the panel: a field half under its edge is "visible",
        // and a click at its middle lands on the clip, not on the field.
        if (gate.tagged(tag)) |found| {
            const inside = found.visible and found.rect.y >= panel.y and found.rect.y + found.rect.h <= panel.y + panel.h;
            if (inside) return;
        }
        try gate.harness.open();
        try gate.harness.moveTo(panel.x + panel.w * 0.15, panel.y + panel.h * 0.5);
        try gate.harness.wheel(direction * 60);
        gate.draw();
        try gate.harness.close();
        try gate.settle(3);
    }
    return error.NeverScrolledIntoView;
}

test "gate 12 editor step 3: a prefab dragged out of /prefabs into the view is an instance that stores no copy" {
    // PREFABS, filled in by the prefabs stream. One expectation moved,
    // and why: the comment written first asked for the ROOT's y within 0.05 m
    // of the ground's top; a prefab now STANDS on the point like a dropped
    // model (`instantiate` `standing`, `scene/footprint.zig`), so it is the
    // instance's LOWEST point that is at the ground — a player whose origin is
    // the middle of its capsule would otherwise be half in the floor.
    if (!hasGit()) return error.SkipZigTest;
    for (scales) |scale| {
        var harness = try harness_mod.openShared(allocator, 1920, 1440);
        defer harness.deinit();
        harness.scale = scale;
        var gate = try Gate.init(&harness);
        defer gate.deinit();
        try gate.settle(6);

        // The fixture: `prefabs/player.json` made from the platformer's Player
        // first, through `make_prefab`, as its own checkpoint.
        {
            const made = try gate.session.ops().makePrefab(allocator, .{ .entity = gate.session.findEntityByName("Player").? });
            defer Session.freeMadePrefab(allocator, made);
            try expectEqualStrings("prefabs/player.json", made.path);
            const done = try gate.session.ops().checkpoint(allocator, .{ .summary = "Made prefab prefabs/player.json from Player", .kind = .direct_edit });
            Session.freeCheckpointResult(allocator, done);
        }

        // 1. `/prefabs` lists the player, and the frame lints clean.
        gate.preview.openPrefabs();
        try gate.settle(6);
        try expect(gate.tagged(prefabs_sheet.sheet_tag) != null);
        try expectEqual(@as(usize, 1), gate.preview.prefabs_sheet.count);
        try expectEqualStrings("prefabs/player.json", gate.preview.prefabs_sheet.rows[0].path());
        try expectEqualStrings("Player", gate.preview.prefabs_sheet.rows[0].name());
        try gate.expectLintClean("/prefabs");

        // 2. Drag the row out and let go over the ground at a known pixel: the
        //    bottom-left of the picture, clear of the sheet, where the camera
        //    sees open floor.
        const picture = gate.preview.content_rect.?;
        const target: dvui.Point.Physical = .{ .x = picture.x + picture.w * 0.1, .y = picture.y + picture.h * 0.9 };
        const sheet = gate.tagged(prefabs_sheet.sheet_tag).?.rect;
        try expect(!sheet.contains(target));
        // The ground point under that pixel, by the ray the drop itself casts.
        const ground: [4]f32 = blk: {
            const matrices = gate.preview.scene.cameraMatrices(picture.w / picture.h);
            const ray = inspect_drawer.rayThroughPixel(matrices.view, matrices.proj, picture.w, picture.h, target.x - picture.x, target.y - picture.y);
            const distance = inspect_drawer.rayHit(&gate.session.world, ray) orelse return error.NoGroundUnderThePointer;
            break :blk ray.origin + ray.direction * math.splat(distance);
        };
        // It IS the ground's top face (the platformer's Ground stands at y 0).
        try std.testing.expectApproxEqAbs(@as(f32, 0), ground[1], 1e-3);
        const row = gate.tagged(prefabs_sheet.rowTag(0)).?.rect;
        const from = row.topLeft().plus(.{ .x = 24 * scale, .y = row.h / 2 });
        try harness.dragTo(&gate, from.x, from.y, target.x, target.y, 8);

        // ONE new entity, `Player_2`, an instance of the player, standing on
        // the ground point: its x/z on the point, its lowest point at the
        // ground's top.
        const dropped = gate.session.findEntityByName("Player_2") orelse return error.NoPlayer2;
        try expect(gate.session.findEntityByName("Player_3") == null);
        {
            const roots = try prefab.instanceRoots(allocator, &gate.session.world);
            defer allocator.free(roots);
            try expectEqual(@as(usize, 2), roots.len);
        }
        const placed: [4]f32 = gate.session.world.getComponent(dropped, components.Transform).?.position;
        try std.testing.expectApproxEqAbs(ground[0], placed[0], 0.05);
        try std.testing.expectApproxEqAbs(ground[2], placed[2], 0.05);
        try std.testing.expectApproxEqAbs(@as(f32, 0), footprint.lowestPoint(&gate.session.world, dropped, null).?, 0.05);
        // …not half in the floor: its middle is above the ground.
        try expect(placed[1] > 0.4);

        // 3. One `edit:` checkpoint, and the committed entry names the prefab
        //    and stores only where it stands.
        try gate.settle(quiet_frames);
        try gate.expectHead("edit: Added Player_2 from prefabs/player.json");
        {
            var arena_state = std.heap.ArenaAllocator.init(allocator);
            defer arena_state.deinit();
            const entry = try committedEntry(&gate, arena_state.allocator(), "Player_2");
            try expectEqualStrings("prefabs/player.json", entry.get("prefab").?.string);
            const stored = entry.get("components").?.object;
            try expectEqual(@as(usize, 1), stored.count());
            const transform = stored.get("Transform").?.object;
            try expectEqual(@as(usize, 1), transform.count());
            const position = transform.get("position").?.array.items;
            for (0..3) |axis| try std.testing.expectApproxEqAbs(@as(f64, placed[axis]), try number(position[axis]), 1e-4);
        }
        try gate.expectCheckClean();

        // 4. The drawer on Player_2: Apply to prefab and Revert are tagged
        //    buttons; PlayerController.speed typed to 9, then that override's
        //    own Revert puts 6 back and leaves the entry override-free.
        try gate.clickTag(prefabs_sheet.close_tag);
        try expect(!gate.preview.prefabs_sheet.open);
        gate.preview.drawer.state.selectAndOpen(dropped);
        gate.preview.drawer.reveal = 1;
        gate.preview.drawer.tag_field = .{ .component = "PlayerController", .field = "speed" };
        try gate.settle(8);
        try expect(gate.tagged(prefab_card.apply_tag) != null);
        try expect(gate.tagged(prefab_card.revert_all_tag) != null);
        try wheelPanelTo(&gate, inspect_drawer.scalar_field_tag, -1);
        try gate.typeInto(inspect_drawer.scalar_field_tag, "9");
        try harness.open();
        try harness.pressKey(.enter);
        gate.draw();
        try harness.close();
        try gate.settle(3);
        const controller = gate.session.world.getComponent(dropped, components.PlayerController).?;
        try expectEqual(@as(f32, 9), controller.speed);
        try gate.settle(quiet_frames);
        // Back up to the card: the one override is its first row.
        try wheelPanelTo(&gate, prefab_card.revertTag(0), 1);
        try expectEqual(@as(usize, 1), gate.preview.drawer.prefab_marks_drawn);
        try gate.clickTag(prefab_card.revertTag(0));
        try expectEqual(@as(f32, 6), gate.session.world.getComponent(dropped, components.PlayerController).?.speed);
        try gate.settle(quiet_frames);
        try gate.expectHead("edit: Reverted Player_2's PlayerController.speed");
        {
            var arena_state = std.heap.ArenaAllocator.init(allocator);
            defer arena_state.deinit();
            const entry = try committedEntry(&gate, arena_state.allocator(), "Player_2");
            const stored = entry.get("components").?.object;
            try expectEqual(@as(usize, 1), stored.count());
            try expect(stored.get("Transform") != null);
        }
        try gate.expectCheckClean();
    }
}

test "gate 12 editor step 4: the /scenes sheet creates, duplicates, renames and sets the start scene, each a plain file" {
    // SCENES. On this fixture, with a real mouse at 1.0 and 1.75:
    if (!hasGit()) return error.SkipZigTest;
    for (scales) |scale| {
        var harness = try harness_mod.openShared(allocator, 1920, 1440);
        defer harness.deinit();
        harness.scale = scale;
        var gate = try Gate.init(&harness);
        defer gate.deinit();
        try gate.settle(6);
        // (The chat's `/scenes` and the F1 row land here; `scenes_sheet_tests`
        // drives the command itself.)
        gate.preview.openScenes();
        try gate.settle(6);
        const sheet = &gate.preview.scenes_sheet;

        //  1. `/scenes` lists `scenes/main.json` marked as the start scene;
        //     zero lint findings in the frame.
        const main = sheet.indexOf("scenes/main.json") orelse return error.NoMainRow;
        try expect(sheet.rows[main].start);
        try expect(gate.tagged(scenes_sheet.sheet_tag) != null);
        try gate.expectLintClean("scenes sheet");

        //  2. Duplicate on it writes `scenes/main_2.json` — the first free
        //     `<name>_2.json`, `_3`, … — with the bytes of `scenes/main.json`;
        //     one `edit:` checkpoint.
        try gate.restAndClick(scenes_sheet.rowTag("scenes.duplicate.", main));
        {
            const original = try gate.session.project.readFile(allocator, "scenes/main.json", 1 << 22);
            defer allocator.free(original);
            const copy = try gate.session.project.readFile(allocator, "scenes/main_2.json", 1 << 22);
            defer allocator.free(copy);
            try expectEqualStrings(original, copy);
        }
        try gate.settle(quiet_frames);
        try gate.expectHead("edit: Duplicated scenes/main.json as scenes/main_2.json");
        try gate.expectCheckClean();

        //     Rename it to `level2`: the field opens with the path selected, a
        //     bare name means `scenes/<name>.json`, Enter renames. Every
        //     `SceneLoader.scene` / `load_scene` row naming the old path is
        //     rewritten — none in the template, so the caption says 0 (the ops
        //     gate's door and `scene_ops_tests` are the cases that have some).
        const copy_row = sheet.indexOf("scenes/main_2.json") orelse return error.NoCopyRow;
        try gate.restAndClick(scenes_sheet.rowTag("scenes.rename.", copy_row));
        try expect(gate.tagged(scenes_sheet.name_field_tag) != null);
        try gate.typeText("level2");
        try gate.key(.enter);
        try expect(gate.session.project.exists("scenes/level2.json"));
        try expect(!gate.session.project.exists("scenes/main_2.json"));
        try gate.settle(quiet_frames);
        try gate.expectHead("edit: Renamed scenes/main_2.json to scenes/level2.json (0 references)");
        try gate.expectCheckClean();

        //  3. Start on `level2` writes `"default_scene": "scenes/level2.json"`
        //     to `project.json`, committed; one `edit:` checkpoint.
        const level_row = sheet.indexOf("scenes/level2.json") orelse return error.NoLevelRow;
        try gate.restAndClick(scenes_sheet.rowTag("scenes.start.", level_row));
        try gate.settle(quiet_frames);
        try gate.expectHead("edit: Made scenes/level2.json the start scene");
        {
            var arena_state = std.heap.ArenaAllocator.init(allocator);
            defer arena_state.deinit();
            const manifest = try gate.committedManifest(arena_state.allocator());
            try expectEqualStrings("scenes/level2.json", manifest.object.get("default_scene").?.string);
        }
        try gate.expectCheckClean();

        //  4. New: a name in the footer and the button make an empty
        //     `scenes/<name>.json` that `check` accepts; one `edit:` checkpoint.
        try gate.restAndClick(scenes_sheet.new_field_tag);
        try gate.typeText("level3");
        try gate.restAndClick(scenes_sheet.new_tag);
        try gate.settle(quiet_frames);
        try gate.expectHead("edit: Created scenes/level3.json");
        {
            const made = try gate.git(&.{ "show", "HEAD:scenes/level3.json" });
            defer allocator.free(made);
            try expect(std.mem.indexOf(u8, made, "\"zigame_scene\"") != null);
            try expect(std.mem.indexOf(u8, made, "\"name\"") == null);
        }
        try gate.expectCheckClean();
        try gate.expectLintClean("scenes sheet, four files");
    }
}

test "gate 12 editor step 5: the Environment card gives the sandbox a sky, and the metal crate reflects it" {
    // ENVIRONMENT, filled in by the environment stream. Three readings
    // of the comment written first, and why:
    //  - "a `metal` cube at the origin": the sandbox has shipped its own metal
    //    `Crate` (`assets/materials/metal.json`, metallic 1, roughness 0.25)
    //    since D20, at (-1.9, 0.5, -0.4); the origin holds its blue `Cube`. The
    //    crate is measured where it stands, through the same projection.
    //  - "image-based lighting OFF, toggled through the card": the component
    //    has no separate switch (the two intensities are the dials, 0 is
    //    off), so OFF is Ambient Intensity and Reflection Intensity each typed
    //    to 0 in the card — two edits, two checkpoints.
    //  - "its sky, ambient/IBL and sun-preset rows are tagged": the preset row
    //    is ONE row of three tagged buttons (`environment_card.tags`); the Sky
    //    and the intensity rows are tagged the way every drawer field is, by
    //    `tag_field`.
    // "Rendered through the preview's own renderer" is `probe_pixels` with the
    // session's renderer set to the preview's scene, the game camera, 640x360.
    if (!hasGit()) return error.SkipZigTest;
    for (scales) |scale| {
        var harness = try harness_mod.openShared(allocator, 1920, 1440);
        defer harness.deinit();
        harness.scale = scale;
        var gate = try Gate.initWith(&harness, "sandbox3d");
        defer gate.deinit();
        try gate.settle(6);
        gate.session.setRenderer(gate.preview.scene.sessionRenderer());
        defer gate.session.setRenderer(null);

        const world = &gate.session.world;
        const sky = components.environment_mod.owner(world) orelse return error.NoSkyInTheSandbox;
        const crate = gate.session.findEntityByName("Crate") orelse return error.NoCrate;
        try expectEqualStrings("assets/materials/metal.json", world.getComponent(crate, components.MeshRenderer).?.getMaterial());

        // 1. The card, on the scene's environment entity: the preset row, the
        //    Sky row, and zero lint findings in the frame.
        gate.preview.drawer.state.selectAndOpen(sky);
        gate.preview.drawer.reveal = 1;
        gate.preview.drawer.tag_field = .{ .component = "Environment", .field = "sky" };
        try gate.settle(8);
        for (environment_card.tags) |tag| try expect(gate.tagged(tag) != null);
        try expect(gate.tagged(inspect_drawer.scalar_field_tag) != null);
        try gate.expectLintClean("the Environment card");

        // 2. The top 10 % of the picture is the SKY, not the clear colour.
        const top: api.ProbeRequest = .{ .height = 36, .render_width = 640, .render_height = 360 };
        const clear = world_renderer.clear_color;
        const clear_luma: f32 = @floatCast(0.2126 * clear[0] + 0.7152 * clear[1] + 0.0722 * clear[2]);
        const gradient_top = try gate.session.ops().probePixels(top);
        try expect(@abs(gradient_top.luma_mean - clear_luma) > 0.1);
        //    …and switching the sky from gradient to colour, in the card's own
        //    dropdown, changes it.
        try gate.clickTag(inspect_drawer.scalar_field_tag);
        try gate.clickTag(inspect_drawer.item_tags[0]);
        try expectEqual(components.EnvironmentSky.color, world.getComponent(sky, components.Environment).?.sky);
        const colour_top = try gate.session.ops().probePixels(top);
        std.debug.print("gate 12 E5 @{d}: top 10% luma: clear {d:.3}, gradient {d:.3}, colour {d:.3}\n", .{ scale, clear_luma, gradient_top.luma_mean, colour_top.luma_mean });
        try expect(@abs(colour_top.luma_mean - clear_luma) > 0.1);
        try expect(@abs(colour_top.luma_mean - gradient_top.luma_mean) > 0.02);
        try gate.settle(quiet_frames);
        try gate.expectHead("edit: Set Environment Environment.sky to color");

        // 3. Metals stop reading black: the crate with the sky's light on, then
        //    off, over the middle of its own screen rectangle.
        const patch = crateRect(world, crate, 640, 360);
        const lit = try gate.session.ops().probePixels(patch);
        for ([_][]const u8{ "ambient_intensity", "reflection_intensity" }) |field| {
            gate.preview.drawer.tag_field = .{ .component = "Environment", .field = field };
            try gate.settle(3);
            try wheelPanelTo(&gate, inspect_drawer.scalar_field_tag, -1);
            try gate.typeInto(inspect_drawer.scalar_field_tag, "0");
            try harness.open();
            try harness.pressKey(.enter);
            gate.draw();
            try harness.close();
            try gate.settle(quiet_frames);
            var subject_buffer: [96]u8 = undefined;
            try gate.expectHead(try std.fmt.bufPrint(&subject_buffer, "edit: Set Environment Environment.{s} to 0", .{field}));
        }
        const environment = world.getComponent(sky, components.Environment).?;
        try expectEqual(@as(f32, 0), environment.ambient_intensity);
        try expectEqual(@as(f32, 0), environment.reflection_intensity);
        const dark = try gate.session.ops().probePixels(patch);
        std.debug.print("gate 12 E5 @{d}: metal crate luma, sky light on {d:.3}, off {d:.3} ({d}x{d} at {d},{d})\n", .{ scale, lit.luma_mean, dark.luma_mean, patch.width, patch.height, patch.x, patch.y });
        try expect(lit.luma_mean > 0.15);
        try expect(lit.luma_mean >= 2 * dark.luma_mean);

        // 4. The committed scene holds ONE Environment row, carrying the card's
        //    three edits by name, and `check` has zero errors.
        {
            var arena_state = std.heap.ArenaAllocator.init(allocator);
            defer arena_state.deinit();
            const bytes = try gate.git(&.{ "show", "HEAD:scenes/main.json" });
            defer allocator.free(bytes);
            const document = try std.json.parseFromSliceLeaky(std.json.Value, arena_state.allocator(), bytes, .{ .allocate = .alloc_always });
            var rows: usize = 0;
            for (document.object.get("entities").?.array.items) |entity| {
                const parts = entity.object.get("components") orelse continue;
                const row = parts.object.get("Environment") orelse continue;
                rows += 1;
                try expectEqualStrings("color", row.object.get("sky").?.string);
                try expectEqual(@as(f64, 0), try number(row.object.get("ambient_intensity").?));
                try expectEqual(@as(f64, 0), try number(row.object.get("reflection_intensity").?));
            }
            try expectEqual(@as(usize, 1), rows);
        }
        try gate.expectCheckClean();
    }
}

/// The middle half of where `entity`'s unit cube lands in a `width x height`
/// render from the scene's game camera — clear of the crate's silhouette, so
/// every pixel measured is the metal.
fn crateRect(world: *const @import("../ecs/world.zig").World, entity: Entity, width: u32, height: u32) api.ProbeRequest {
    const camera = world_renderer.gameCamera(world);
    const aspect = @as(f32, @floatFromInt(width)) / @as(f32, @floatFromInt(height));
    const view_proj = math.mul(camera.viewMatrix(), camera.projectionMatrix(aspect));
    const model = @import("../scene/world_matrices.zig").worldOf(world, entity);
    var low = [2]f32{ std.math.inf(f32), std.math.inf(f32) };
    var high = [2]f32{ -std.math.inf(f32), -std.math.inf(f32) };
    for (0..8) |corner| {
        const local = math.vec4(
            if (corner & 1 == 0) -0.5 else 0.5,
            if (corner & 2 == 0) -0.5 else 0.5,
            if (corner & 4 == 0) -0.5 else 0.5,
            1,
        );
        const clip = math.mul(math.mul(local, model), view_proj);
        const x = (clip[0] / clip[3] * 0.5 + 0.5) * @as(f32, @floatFromInt(width));
        const y = (1 - (clip[1] / clip[3] * 0.5 + 0.5)) * @as(f32, @floatFromInt(height));
        low = .{ @min(low[0], x), @min(low[1], y) };
        high = .{ @max(high[0], x), @max(high[1], y) };
    }
    const quarter = [2]f32{ (high[0] - low[0]) / 4, (high[1] - low[1]) / 4 };
    return .{
        .x = @intFromFloat(@max(0, low[0] + quarter[0])),
        .y = @intFromFloat(@max(0, low[1] + quarter[1])),
        .width = @intFromFloat(@max(1, 2 * quarter[0])),
        .height = @intFromFloat(@max(1, 2 * quarter[1])),
        .render_width = width,
        .render_height = height,
    };
}
