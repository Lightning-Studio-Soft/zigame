//! **A field edit in a component card is a checkpoint**, and the words, the
//! width and the precision that make one usable.
//!
//! The Phase 7 gate ran three times and the third one still found this: typing
//! `2.5` into `Transform.position.x` changed the world, wrote no caption, made
//! no `edit:` commit, left nothing for `Ctrl+Z`, and then rode into the next
//! unrelated checkpoint — `edit: Hid Cube_3` carried a position change nobody
//! had asked it to (verified in the gate project's own git log). Every other
//! verb in the editor recorded one; the cards did not, and no test in the repo
//! could have said so, because the checkpoint chain was only ever exercised
//! through a `PreviewPane`, which needs a GPU.
//!
//! So this file drives the chain a person's edit actually takes:
//!
//!   a real mouse in a real dvui frame → the drawer's own number field →
//!   `ops.setComponent` → `InspectDrawer.takeEdit` →
//!   `PendingCheckpoint` → `preview_pane.commitDirectEdit` → **git**
//!
//! and reads the answer out of git rather than out of a return value
//! (AGENTS.md: a destructive op's return value is not evidence).
const std = @import("std");
const dvui = @import("dvui");
const harness_mod = @import("pane_test_harness.zig");
const headless = @import("../gpu/headless.zig");
const inspect_drawer = @import("inspect_drawer.zig");
const preview_pane = @import("preview_pane.zig");
const context_mod = @import("context.zig");
const ops_mod = @import("../ops/ops.zig");
const components = @import("../components/mod.zig");
const Transform = @import("../math/transform.zig").Transform;
const math = @import("../math/vec.zig");
const euler = @import("../math/euler.zig");
const ds = @import("dvui_ds");
const shortcuts = @import("shortcuts.zig");

const Session = ops_mod.Session;
const Project = ops_mod.Project;
const Entity = context_mod.Entity;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqualStrings = std.testing.expectEqualStrings;

/// True when this machine has a usable `git`. A test that cannot run one is
/// skipped, not failed (the rule `history_flow_tests.zig` set).
fn hasGit() bool {
    const result = std.process.run(allocator, std.testing.io, .{ .argv = &.{ "git", "--version" } }) catch return false;
    defer allocator.free(result.stdout);
    defer allocator.free(result.stderr);
    return result.term.success();
}

/// A git-backed project with one named cube at the origin, a session over it,
/// and the drawer that edits it.
const Fixture = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    session: *Session,
    drawer: inspect_drawer.InspectDrawer = .{},
    pending: preview_pane.PendingCheckpoint = .{},
    ctx: context_mod.Context,
    now: f64 = 1.0,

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

    /// One cube, named, at a known place, selected in the drawer.
    fn addCube(self: *Fixture, name: []const u8, position: math.Vec) !Entity {
        const entity = try self.session.world.createNamedEntity(name);
        try self.session.world.setComponent(entity, Transform, .{ .position = position });
        var mesh = components.MeshRenderer{};
        mesh.setMesh("cube");
        try self.session.world.setComponent(entity, components.MeshRenderer, mesh);
        return entity;
    }

    /// Exactly what `PreviewPane.draw` does with a drawer edit, minus the GPU:
    /// take the caption, coalesce it, and commit once the burst goes quiet.
    fn drainEdit(self: *Fixture) void {
        if (self.drawer.takeEdit()) |edit| self.pending.add(edit.caption, edit.key, self.now);
    }

    fn flush(self: *Fixture) void {
        var buffer: [preview_pane.PendingCheckpoint.caption_bytes]u8 = undefined;
        const caption = self.pending.take(&buffer) orelse return;
        preview_pane.commitDirectEdit(self.session, allocator, caption);
    }

    /// `git <args…>` in the project, stdout trimmed. The caller frees.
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

    /// HEAD's subject.
    fn headSubject(self: *Fixture) ![]u8 {
        const raw = try self.git(&.{ "log", "-1", "--format=%s" });
        defer allocator.free(raw);
        return allocator.dupe(u8, std.mem.trim(u8, raw, " \r\n"));
    }

    /// HEAD's patch, so a test can say what the commit does and does NOT carry.
    fn headPatch(self: *Fixture) ![]u8 {
        return self.git(&.{ "show", "--format=", "-U0", "HEAD" });
    }

    /// True when nothing is left uncommitted — the rule a checkpoint has to
    /// leave behind, or the NEXT one swallows whatever is still dirty.
    fn treeIsClean(self: *Fixture) !bool {
        const status = try self.git(&.{ "status", "--porcelain" });
        defer allocator.free(status);
        return std.mem.trim(u8, status, " \r\n").len == 0;
    }
};

/// The drawer alone in a window at scale 1, so a test names pixels.
const Body = struct {
    fixture: *Fixture,

    pub fn draw(self: *Body) void {
        var area = dvui.overlay(@src(), .{ .expand = .both });
        const viewport = dvui.windowRectScale().rectFromPhysical(area.data().contentRectScale().r);
        // No backdrop capture: this fixture is about editing a field, and a
        // glass panel with no scene behind it falls back to a near-opaque
        // surface, which is the same layout and a thousand times cheaper than
        // a software-rasterised blur per settle frame.
        self.fixture.drawer.draw(&self.fixture.ctx, self.fixture.session, viewport, .{ .backdrop = null });
        area.deinit();
        self.fixture.drainEdit();
    }
};

/// Where a tagged widget is, in physical pixels.
///
/// ⚠ `dvui.tagGet` only answers **between `Window.begin` and `end`** (it reads
/// `currentWindow()`, which panics outside a frame) — and the tag is only
/// registered once the widget has drawn. So the rect comes from one frame and
/// the mouse that aims at it from the next, which is fine the moment the
/// layout has settled.
fn tagRect(harness: *harness_mod.Harness, body: *Body, name: []const u8) !dvui.Rect.Physical {
    try harness.open();
    body.draw();
    const found = dvui.tagGet(name);
    try harness.close();
    const tagged = found orelse return error.TagNotFound;
    try expect(tagged.visible);
    return tagged.rect;
}

/// Click a point, settle, so whatever is under it has the keyboard.
fn clickAt(harness: *harness_mod.Harness, body: *Body, x: f32, y: f32) !void {
    try harness.open();
    try harness.moveTo(x, y);
    try harness.press();
    try harness.release();
    body.draw();
    try harness.close();
    try harness.settle(body, 2);
}

/// Click a tagged field, type into it and press Enter — the whole of what a
/// person does to a number in a component card.
fn typeIntoTag(harness: *harness_mod.Harness, body: *Body, tag: []const u8, text: []const u8) !void {
    const rect = try tagRect(harness, body, tag);
    // The MIDDLE, not the right edge: `tagGet` answers with the widget's outer
    // rect (padding and border included), so a point three pixels inside it is
    // in the frame rather than in the text, and the entry never takes focus —
    // which looks exactly like "typing does not work".
    try clickAt(harness, body, rect.x + rect.w / 2, rect.y + rect.h / 2);

    // ⚠ **Select all first.** A click into a dvui text entry leaves the caret
    // where the POINTER was, not at the end — so typing "45" into a field
    // showing "0" can make "450", which as a rotation is 90° and passed for
    // months as "the drawer wrote the wrong number". Typing a value REPLACES
    // what is there, which is also what a person means by it.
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

test "typing into a component card is one edit: checkpoint, and the next one carries only its own change" {
    if (!hasGit()) return error.SkipZigTest;
    var harness = try harness_mod.openShared(allocator, 420, 900);
    defer harness.deinit();
    var fixture = try Fixture.init();
    defer fixture.deinit();

    const cube = try fixture.addCube("Cube_2", math.vec3(0, 1, 0));
    fixture.drawer.state.select(cube);
    fixture.drawer.state.open = true;
    fixture.drawer.reveal = 1;
    // The one field this test puts a mouse in.
    fixture.drawer.tag_field = .{ .component = "Transform", .field = "position" };

    var body = Body{ .fixture = &fixture };
    try harness.settle(&body, 6);

    // Commit the cube first, so what follows is measured against a clean tree.
    preview_pane.commitDirectEdit(fixture.session, allocator, "placed the cube");
    try expect(try fixture.treeIsClean());

    // The whole of the gate's step 30: type a number into Position X.
    try typeIntoTag(&harness, &body, inspect_drawer.lane_field_tags[0], "2.5");

    // It reached the world…
    const moved = fixture.session.world.getComponent(cube, Transform).?;
    try std.testing.expectApproxEqAbs(@as(f32, 2.5), moved.position[0], 1e-5);
    // …and it left a caption behind, which is what the old code did not.
    try expect(fixture.pending.isPending());

    fixture.flush();
    {
        const subject = try fixture.headSubject();
        defer allocator.free(subject);
        try expectEqualStrings("edit: Set Cube_2 Transform.position.x to 2.5", subject);
    }
    // The commit carries the change, and the tree is settled: nothing is left
    // over for the next checkpoint to swallow.
    {
        const patch = try fixture.headPatch();
        defer allocator.free(patch);
        try expect(std.mem.indexOf(u8, patch, "2.5") != null);
        // Only that change: the cube itself was committed a checkpoint ago.
        try expect(std.mem.indexOf(u8, patch, "\"name\": \"Cube_2\"") == null);
    }
    try expect(try fixture.treeIsClean());

    // A LATER, unrelated edit must contain only itself. This is the half the
    // gate saw fail: `edit: Hid Cube_3` carried the position change too.
    fixture.now += 10;
    fixture.drawer.setVisible(fixture.session, cube, false);
    fixture.drainEdit();
    fixture.flush();
    {
        const subject = try fixture.headSubject();
        defer allocator.free(subject);
        try expectEqualStrings("edit: Hid Cube_2", subject);
    }
    {
        const patch = try fixture.headPatch();
        defer allocator.free(patch);
        try expect(std.mem.indexOf(u8, patch, "\"visible\": false") != null);
        // The position moved a commit ago; it must not be in this one.
        try expect(std.mem.indexOf(u8, patch, "2.5") == null);
    }
    try expect(try fixture.treeIsClean());
}

test "a focused number field shows the exact value, and a blur with nothing typed writes nothing" {
    if (!hasGit()) return error.SkipZigTest;
    var harness = try harness_mod.openShared(allocator, 420, 900);
    defer harness.deinit();
    var fixture = try Fixture.init();
    defer fixture.deinit();

    // The gate's own number: `{d:.4}` rounds it to 0.9018, which is what the
    // field used to show AND what focus used to seed the edit buffer with.
    const exact: f32 = 0.9017979;
    const cube = try fixture.addCube("Cube_2", math.vec3(0, exact, 0));
    fixture.drawer.state.select(cube);
    fixture.drawer.state.open = true;
    fixture.drawer.reveal = 1;
    fixture.drawer.tag_field = .{ .component = "Transform", .field = "position" };

    var body = Body{ .fixture = &fixture };
    try harness.settle(&body, 4);

    // One checkpoint so there is a committed file to compare against.
    preview_pane.commitDirectEdit(fixture.session, allocator, "the cube is placed");
    try expect(try fixture.treeIsClean());

    // Click into Y, then click away — a glance, nothing typed.
    {
        const rect = try tagRect(&harness, &body, inspect_drawer.lane_field_tags[1]);
        try clickAt(&harness, &body, rect.x + rect.w / 2, rect.y + rect.h / 2);
    }
    // What the field is holding while focused is the EXACT value, every digit.
    try expectEqualStrings("0.9017979", fixture.drawer.editingNumberText().?);

    // Click somewhere with no field in it: the blur commits nothing.
    try clickAt(&harness, &body, 10, 880);

    const after = fixture.session.world.getComponent(cube, Transform).?;
    try std.testing.expectEqual(exact, after.position[1]);
    try expect(!fixture.pending.isPending());
    // And the file is byte-identical: a glance is not an edit.
    try expect(try fixture.treeIsClean());
}

test "the property grid: a measured label column, one left edge per card, 24 px targets" {
    var harness = try harness_mod.openShared(allocator, 420, 900);
    defer harness.deinit();
    var fixture = try Fixture.init();
    defer fixture.deinit();

    // A camera and a light: between them they own the longest field names in
    // the registry — "Projection", "Ortho Size", "Cast Shadows", "Receive
    // Shadows" — every one of which the old fixed 62 px column drew with an
    // ellipsis on the end.
    const entity = try fixture.addCube("Cube_2", math.vec3(0, 1, 0));
    try fixture.session.world.setComponent(entity, components.CameraComponent, .{});
    try fixture.session.world.setComponent(entity, components.LightComponent, .{});
    fixture.drawer.state.select(entity);
    fixture.drawer.state.open = true;
    fixture.drawer.reveal = 1;

    var body = Body{ .fixture = &fixture };
    try harness.settle(&body, 6);

    var measured = try harness.lintUi(&body, allocator);
    defer measured.findings.deinit();
    defer measured.dump.deinit();

    // The drawer's own files answer for themselves; the design system's
    // findings are the design system's (docs/TESTING.md → the ratchet).
    var mine: usize = 0;
    for (measured.findings.items) |finding| {
        if (!inspect_drawer.isOwnSource(finding.src_file)) continue;
        mine += 1;
        std.debug.print("{s}:{d}: {s}: {s} {s}\n", .{
            finding.src_file,
            finding.src_line,
            @tagName(finding.rule),
            finding.widget,
            finding.message,
        });
    }
    try std.testing.expectEqual(@as(usize, 0), mine);
}

test "the rotation row is three DEGREE lanes: typing 45 into Y turns the cube 45 degrees" {
    if (!hasGit()) return error.SkipZigTest;
    var harness = try harness_mod.openShared(allocator, 420, 900);
    defer harness.deinit();
    var fixture = try Fixture.init();
    defer fixture.deinit();

    const cube = try fixture.addCube("Cube_2", math.vec3(0, 1, 0));
    fixture.drawer.state.select(cube);
    fixture.drawer.state.open = true;
    fixture.drawer.reveal = 1;
    fixture.drawer.tag_field = .{ .component = "Transform", .field = "rotation" };

    var body = Body{ .fixture = &fixture };
    try harness.settle(&body, 6);
    preview_pane.commitDirectEdit(fixture.session, allocator, "placed the cube");
    try expect(try fixture.treeIsClean());

    // Nobody turns a crate by typing 0.3826 into a W lane.
    try typeIntoTag(&harness, &body, inspect_drawer.lane_field_tags[1], "45");

    const turned = fixture.session.world.getComponent(cube, Transform).?;
    const half = math.toRadians(22.5);
    try std.testing.expectApproxEqAbs(@as(f32, 0), turned.rotation[0], 1e-4);
    try std.testing.expectApproxEqAbs(@sin(half), turned.rotation[1], 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 0), turned.rotation[2], 1e-4);
    try std.testing.expectApproxEqAbs(@cos(half), turned.rotation[3], 1e-4);

    // The caption names the LANE a person typed into, in degrees.
    fixture.flush();
    const subject = try fixture.headSubject();
    defer allocator.free(subject);
    try expectEqualStrings("edit: Set Cube_2 Transform.rotation.y to 45", subject);
}

test "a focused rotation lane shows the degrees the quaternion holds, not a quaternion lane" {
    var harness = try harness_mod.openShared(allocator, 420, 900);
    defer harness.deinit();
    var fixture = try Fixture.init();
    defer fixture.deinit();

    const cube = try fixture.addCube("Cube_2", math.vec3(0, 1, 0));
    {
        const quat = euler.quatFromDegrees(.{ 0, 30, 0 });
        var transform: Transform = fixture.session.world.getComponent(cube, Transform).?.*;
        transform.rotation = .{ quat[0], quat[1], quat[2], quat[3] };
        try fixture.session.world.setComponent(cube, Transform, transform);
    }
    fixture.drawer.state.select(cube);
    fixture.drawer.state.open = true;
    fixture.drawer.reveal = 1;
    fixture.drawer.tag_field = .{ .component = "Transform", .field = "rotation" };

    var body = Body{ .fixture = &fixture };
    try harness.settle(&body, 4);

    const rect = try tagRect(&harness, &body, inspect_drawer.lane_field_tags[1]);
    try clickAt(&harness, &body, rect.x + rect.w / 2, rect.y + rect.h / 2);

    // Exact precision on focus still holds — it is now the exact DEGREES the
    // stored quaternion works out to, which is what a person is reading.
    const shown = fixture.drawer.editingNumberText() orelse return error.NoFieldFocused;
    const parsed = try std.fmt.parseFloat(f32, shown);
    try std.testing.expectApproxEqAbs(@as(f32, 30), parsed, 0.01);
    // 0.2588 is the quaternion's Y lane: the number the field used to show.
    try expect(std.mem.indexOf(u8, shown, "0.258") == null);
}

test "a quaternion field draws three lanes, and the W lane is not there at all" {
    var harness = try harness_mod.openShared(allocator, 420, 900);
    defer harness.deinit();
    var fixture = try Fixture.init();
    defer fixture.deinit();

    const cube = try fixture.addCube("Cube_2", math.vec3(0, 1, 0));
    fixture.drawer.state.select(cube);
    fixture.drawer.state.open = true;
    fixture.drawer.reveal = 1;
    fixture.drawer.tag_field = .{ .component = "Transform", .field = "rotation" };

    var body = Body{ .fixture = &fixture };
    try harness.settle(&body, 4);

    for (0..3) |lane| _ = try tagRect(&harness, &body, inspect_drawer.lane_field_tags[lane]);
    try std.testing.expectError(error.TagNotFound, tagRect(&harness, &body, inspect_drawer.lane_field_tags[3]));

    // And the rule the drawing is built on, stated where a reader can find it.
    const rotation = for (components.transform_mod.meta.fields) |*descriptor| {
        if (std.mem.eql(u8, descriptor.name, "rotation")) break descriptor;
    } else return error.NoRotationField;
    try std.testing.expectEqual(@as(usize, 3), inspect_drawer.laneCount(rotation));
    try expect(inspect_drawer.isQuaternionField(rotation));
}

test "every lane of a vec3 and a vec4 is drawn inside the drawer, at equal width" {
    var harness = try harness_mod.openShared(allocator, 420, 900);
    defer harness.deinit();
    var fixture = try Fixture.init();
    defer fixture.deinit();

    const cube = try fixture.addCube("Cube_2", math.vec3(0.65175986, 0.9017979, 0.80694103));
    fixture.drawer.state.select(cube);
    fixture.drawer.state.open = true;
    fixture.drawer.reveal = 1;

    var body = Body{ .fixture = &fixture };
    // `Transform.position` is a vec3 and `Transform.rotation` a vec4 — the
    // quaternion whose W lane was NEVER on screen, at any window size, because
    // a text entry's minimum width grows with its content and a dvui
    // horizontal box overflows rather than shrinking.
    const cases = [_]struct { field: []const u8, lanes: usize }{
        .{ .field = "position", .lanes = 3 },
        .{ .field = "rotation", .lanes = 3 },
    };
    for (cases) |case| {
        fixture.drawer.tag_field = .{ .component = "Transform", .field = case.field };
        try harness.settle(&body, 4);

        var rects: [4]dvui.Rect.Physical = undefined;
        for (0..case.lanes) |lane| {
            rects[lane] = tagRect(&harness, &body, inspect_drawer.lane_field_tags[lane]) catch |err| {
                std.debug.print("{s} lane {d}: {s}\n", .{ case.field, lane, @errorName(err) });
                return err;
            };
        }
        // Every lane is inside the window — the failure was the LAST one being
        // pushed past the right edge, where dvui simply does not draw it.
        for (rects[0..case.lanes]) |rect| {
            try expect(rect.x >= 0);
            try expect(rect.x + rect.w <= 420);
            try expect(rect.w > 0);
        }
        // …in order, not on top of one another…
        for (1..case.lanes) |lane| try expect(rects[lane].x >= rects[lane - 1].x + rects[lane - 1].w);
        // …and all the same width, which is what makes a vector read as one
        // value rather than as a wide number and some offcuts. Within ONE
        // physical pixel, which is the rule `laneWidths` states and
        // `inspect_drawer_tests` asserts: every boundary lands on the grid and
        // the lanes fill the span exactly, so a span that is not a multiple of
        // the lane count cannot give three identical lanes. The harness is at
        // scale 1, so one physical pixel is one logical one. (This read 0.5
        // until the drawer became a `ds.glass` panel with a hairline on BOTH
        // sides and the content width changed parity — the assertion was
        // luckier than the rule, not stricter than it.)
        for (1..case.lanes) |lane| try std.testing.expectApproxEqAbs(rects[0].w, rects[lane].w, 1.0001);
    }
}

test "the context ring holds the undos and redos, not just the edits" {
    if (!hasGit()) return error.SkipZigTest;
    var fixture = try Fixture.init();
    defer fixture.deinit();

    const cube = try fixture.addCube("Cube_2", math.vec3(0, 1, 0));
    preview_pane.commitDirectEdit(fixture.session, allocator, "placed the cube");
    try fixture.session.ops().setComponent(.{
        .entity = cube,
        .component = "Transform",
        .fields_json = "{\"position\":[2.5,1,0]}",
    });
    preview_pane.commitDirectEdit(fixture.session, allocator, "Set Cube_2 Transform.position.x to 2.5");

    // What the ring is: the last three things the PERSON did, in the words the
    // checkpoints used. It held the edits and not the moves through them, so a
    // person who undid something and asked "what did I just do" was answered
    // from a list that did not mention it.
    var ring: context_mod.DirectEdits = .{};
    ring.note("Set Cube_2 Transform.position.x to 2.5");

    var buffer: [context_mod.DirectEdits.caption_bytes]u8 = undefined;
    {
        const undone = try fixture.session.undoLastCheckpoint(allocator);
        defer Session.freeUndoResult(allocator, undone);
        ring.note(preview_pane.historyActionCaption(&buffer, "Undid", undone.caption()));
    }
    try expectEqualStrings("Undid: Set Cube_2 Transform.position.x to 2.5", ring.get(0).?);

    {
        const redone = try fixture.session.redoLastUndo(allocator);
        defer Session.freeRedoResult(allocator, redone);
        ring.note(preview_pane.historyActionCaption(&buffer, "Redid", redone.caption()));
    }
    try expectEqualStrings("Redid: Set Cube_2 Transform.position.x to 2.5", ring.get(0).?);
    try expectEqualStrings("Undid: Set Cube_2 Transform.position.x to 2.5", ring.get(1).?);
    try expectEqualStrings("Set Cube_2 Transform.position.x to 2.5", ring.get(2).?);
}

test "a checkpoint commits a scene that Ctrl+S already wrote" {
    // The gate run's other half: `checkpoint: nothing to commit (scene saved)`
    // in the log while `scenes/main.json` on disk held an edit that never
    // reached a commit. The suspicion was an ordering bug — `opCheckpoint`
    // saves the open scene, THEN `git add -A`, THEN commits — so this drives
    // exactly that sequence: a world edit, a `Ctrl+S` that writes it to disk
    // and commits nothing, and then an unrelated checkpoint.
    if (!hasGit()) return error.SkipZigTest;
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const ops = fixture.session.ops();

    const cube = try fixture.addCube("Cube_2", math.vec3(0, 1, 0));
    preview_pane.commitDirectEdit(fixture.session, allocator, "placed the cube");
    try expect(try fixture.treeIsClean());

    try ops.setComponent(.{
        .entity = cube,
        .component = "Transform",
        .fields_json = "{\"position\":[2.5,1,0]}",
    });
    // `Ctrl+S`: the file changes, the history does not.
    const scene = try allocator.dupe(u8, fixture.session.scene_path.?);
    defer allocator.free(scene);
    try ops.saveScene(scene);
    try expect(!try fixture.treeIsClean());

    // The next checkpoint MUST carry it. It does — the checkpoint path is
    // save-then-add-then-commit, and a dirty file is committed whoever wrote
    // it. What the gate saw was a checkpoint on a genuinely clean tree; the
    // swallowing was the missing caption (the test above), not this ordering.
    const result = try ops.checkpoint(allocator, .{ .summary = "something else", .kind = .direct_edit });
    defer Session.freeCheckpointResult(allocator, result);
    try expect(result.commit.len > 0);
    try expect(try fixture.treeIsClean());
    const patch = try fixture.headPatch();
    defer allocator.free(patch);
    try expect(std.mem.indexOf(u8, patch, "2.5") != null);
}

test "the F1 sheet has room for its widest row, both columns" {
    // A cheat sheet whose right column ends in an ellipsis is not one: the
    // sheet read "Add to or remove from the selectio…" for a whole gate run,
    // because dvui draws a scroll bar OVER the content rather than beside it.
    // Measured with the real font in a real frame — a label's own clipping is
    // silent, so the only honest test is the width the text needs against the
    // width the column has.
    var harness = try harness_mod.openShared(allocator, 700, 600);
    defer harness.deinit();

    var widest_description: f32 = 0;
    var widest_key: f32 = 0;
    var widest_text: []const u8 = "";
    const Probe = struct {
        description: *f32,
        key: *f32,
        text: *[]const u8,
        pub fn draw(self: *@This()) void {
            const font = ds.font(ds.tokens.current.font_size_md);
            const mono = ds.fontMono(ds.tokens.current.font_size_sm);
            for (shortcuts.table) |entry| {
                const size = font.textSize(entry.description);
                if (size.w > self.description.*) {
                    self.description.* = size.w;
                    self.text.* = entry.description;
                }
                var key_buffer: [40]u8 = undefined;
                const chord_text = shortcuts.bindingText(&key_buffer, entry.binding);
                const chord = mono.textSize(chord_text);
                self.key.* = @max(self.key.*, chord.w);
            }
        }
    };
    var probe = Probe{ .description = &widest_description, .key = &widest_key, .text = &widest_text };
    try harness.frame(&probe);

    if (widest_description > preview_pane.shortcutDescriptionWidth()) {
        std.debug.print("\n\"{s}\" needs {d} px, the column has {d}\n", .{
            widest_text,
            widest_description,
            preview_pane.shortcutDescriptionWidth(),
        });
    }
    if (widest_key > preview_pane.shortcutKeyWidth()) {
        std.debug.print("\nwidest chord {d} px, the column has {d}\n", .{ widest_key, preview_pane.shortcutKeyWidth() });
    }
    try expect(widest_description <= preview_pane.shortcutDescriptionWidth());
    try expect(widest_key <= preview_pane.shortcutKeyWidth());
}

/// One cycle of this file's fixture: a window on the shared device, the real
/// drawer drawn into it, then both given back.
fn drawerCycle(body: *Body) !void {
    var harness = try harness_mod.openShared(allocator, 420, 900);
    defer harness.deinit();
    harness.drawn = true;
    try harness.settle(body, 3);
    try expect(harness.picture == .whole);
}

test "the drawer's frames give the shared device back" {
    // Every test here now draws on the one device the binary shares, so a
    // texture this file forgets is charged to whichever LATER test asks for the
    // biggest one — a different, innocent test each run (docs/TESTING.md). Three cycles of the real fixture, and the census
    // has to be where it started.
    const device = try headless.sharedDevice();
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const cube = try fixture.addCube("Cube_census", math.vec3(0, 1, 0));
    fixture.drawer.state.select(cube);
    fixture.drawer.state.open = true;
    fixture.drawer.reveal = 1;
    var body = Body{ .fixture = &fixture };

    // Warm up first: what a process builds ONCE is not a leak.
    try drawerCycle(&body);
    const guard = headless.CensusGuard.take(device.instance);
    for (0..3) |_| try drawerCycle(&body);
    try guard.expectFlat("three inspect-drawer harness cycles");
}
