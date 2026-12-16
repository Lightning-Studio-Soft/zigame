//! **A number box is never narrower than its value.**
//!
//! `tests/ui/drawer_end@1.75.png` shows the Spinner's Speed as `4⁝`: the box on
//! the slider's row was a flat 68 logical px whatever the number in it, the
//! slider beside it expanded into the row first, and the two left the value
//! with room for about one glyph. Every rule in `ui_lint.zig` said the layout
//! was perfect, because `elided` compares what a widget ASKED for with what it
//! got — and a control asking for a constant is by definition never elided.
//!
//! The ruling: **a number box's minimum width is measured from the widest text
//! it can show at its font** — the formatted value, the exact spelling it swaps
//! to while focused, a sign, and a unit if it ever has one — never from a
//! constant; and **the slider yields width first**.
//!
//! So this file is the sweep the ruling asks for: every number field the drawer
//! draws, at 1.0, 1.75 and 2.0, with the `clipped` rule over it — the Transform
//! lanes at their widest value, the ranged sliders' boxes, the camera's
//! FOV / Ortho / Near / Far / Priority rows, and the import card. The rule
//! itself has its own passing and failing synthetic frames in
//! `ui_lint_tests.zig`; what is measured here is the real drawer.
const std = @import("std");
const dvui = @import("dvui");
const ui_dump = @import("ui_dump.zig");
const ui_lint = @import("ui_lint.zig");
const inspect_drawer = @import("inspect_drawer.zig");
const ops_mod = @import("../ops/ops.zig");
const project_mod = @import("../project/project.zig");
const blocking_io = @import("../util/blocking_io.zig");
const fixtures = @import("../assets/fixtures.zig");
const math = @import("../math/vec.zig");
const components = @import("../components/mod.zig");
const Transform = @import("../math/transform.zig").Transform;

const Session = ops_mod.Session;
const Project = project_mod.Project;
const Entity = @import("context.zig").Entity;
const allocator = std.testing.allocator;

/// Every scale the editor is measured at. A glyph is the same logical width at
/// all three; what changes is where its box's edges land, and a box rounded
/// DOWN to the grid at one scale and not at another is exactly how a value
/// fits at 1.0 and is cut at 1.75.
const scales = [_]f32{ 1.0, 1.75, 2.0 };

/// **A value wide enough to test the rule and narrow enough to be real.** The
/// drawer shortens a long number to `number_display_max` characters before it
/// shows it (`writeNumberText`), so "the widest a lane can be asked to draw" is
/// a value that survives that: eight characters of digits, a sign, and a
/// decimal point.
const widest_lane_value: f32 = -1234.5678;

/// A project with one imported picture in it, so the drawer has an
/// Import-settings card as well as components.
///
/// On the heap: a `ui_dump.Run` is ~440 KB, and returned by value it sat on
/// the 1 MB test stack more than once — 2 KB more in a Settings page
/// overflowed it on 2026-09-27.
const Fixture = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    outside: []u8,
    session: *Session,
    run: ui_dump.Run,
    /// The entity `zigame asset add` made for the picture — the one whose
    /// property panel carries the import card.
    picture: ?Entity,

    fn open(scale: f32) !*Fixture {
        const self = try allocator.create(Fixture);
        errdefer allocator.destroy(self);
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(std.testing.io, &buffer);
        const root = try std.fs.path.join(allocator, &.{ buffer[0..length], "proj" });
        errdefer allocator.free(root);
        const outside = try std.fs.path.join(allocator, &.{ buffer[0..length], "desktop" });
        errdefer allocator.free(outside);
        try std.Io.Dir.cwd().createDirPath(blocking_io.io(), outside);
        // No git: nothing here reads the history, and a checkpoint strip costs
        // a `git init` per run.
        var project = try Project.createWithOptions(allocator, root, "sandbox3d", "NumberWidth", .{ .git = false });
        project.deinit();
        const session = try Session.open(allocator, blocking_io.io(), root);
        errdefer session.deinit();
        try session.loadDefaultScene();

        const texture = try fixtures.checkerPng(allocator, 4, 8, .{ 235, 235, 235, 255 }, .{ 30, 30, 34, 255 });
        defer allocator.free(texture);
        const source = try std.fs.path.join(allocator, &.{ outside, "crate.png" });
        defer allocator.free(source);
        try std.Io.Dir.cwd().writeFile(blocking_io.io(), .{ .sub_path = source, .data = texture });
        const imported = try session.ops().importAsset(allocator, .{
            .source_path = source,
            .place = .{ 1.5, 0, -2 },
            .checkpoint = false,
        });
        defer Session.freeImportResult(allocator, imported);

        self.tmp = tmp;
        self.root = root;
        self.outside = outside;
        self.session = session;
        self.picture = imported.entity;
        // Written in place: never a stack copy of the run.
        self.run = try ui_dump.Run.open(allocator, session, .drawer, scale, .rest);
        return self;
    }

    fn deinit(self: *Fixture) void {
        self.run.deinit();
        self.session.deinit();
        allocator.free(self.outside);
        allocator.free(self.root);
        self.tmp.cleanup();
        allocator.destroy(self);
    }

    fn entityNamed(self: *Fixture, name: []const u8) !Entity {
        var iterator = self.session.world.entityIterator();
        while (iterator.next()) |entity| {
            const found = self.session.world.getName(entity) orelse continue;
            if (std.mem.eql(u8, found, name)) return entity;
        }
        std.debug.print("no entity named \"{s}\" in the sandbox scene\n", .{name});
        return error.NoSuchEntity;
    }

    fn selectEntity(self: *Fixture, entity: Entity) !void {
        self.run.scene.preview.drawer.state.selectAndOpen(entity);
        self.run.scene.preview.drawer.reveal = 1;
        try self.run.settle(ui_dump.Run.settle_frames);
    }

    fn select(self: *Fixture, name: []const u8) !void {
        try self.selectEntity(try self.entityNamed(name));
    }

    /// **Every number box in the drawer, measured.** Prints each `clipped`
    /// finding the drawer's own file produced and answers how many there were.
    fn clippedFields(self: *Fixture, what: []const u8, scale: f32) !usize {
        var result = try self.run.harness.lintUi(&self.run.scene, allocator);
        defer result.dump.deinit();
        defer result.findings.deinit();
        var count: usize = 0;
        for (result.findings.items) |finding| {
            if (finding.rule != .clipped) continue;
            // The design system's own findings arrive by a package hash and are
            // not this test's business; the drawer's are.
            if (!inspect_drawer.isOwnSource(finding.src_file)) continue;
            std.debug.print("{s} @{d:.2}: {s}:{d}: {s}\n", .{
                what,
                scale,
                finding.src_file,
                finding.src_line,
                finding.message,
            });
            count += 1;
        }
        return count;
    }

    /// The number fields the frame actually recorded, so a green run cannot be
    /// green because nothing was measured (`ui_dump.noteTextWidth`).
    fn measuredFields(self: *Fixture) !usize {
        var dump = try self.run.capture(allocator);
        defer dump.deinit();
        var count: usize = 0;
        for (dump.frame.widgets) |widget| {
            if (widget.text.len > 0 and widget.text_width > 0) count += 1;
        }
        return count;
    }

    /// Whether any field on screen shows `text`. Used to prove the lanes really
    /// re-spelled their number rather than passing because nothing was drawn.
    fn showsText(self: *Fixture, text: []const u8) !bool {
        var dump = try self.run.capture(allocator);
        defer dump.deinit();
        for (dump.frame.widgets) |widget| {
            if (std.mem.eql(u8, widget.text, text)) return true;
        }
        return false;
    }
};

/// Sweep one scale: the Cube (Transform, MeshRenderer, the Spinner's ranged
/// Speed), the Camera (FOV, Ortho size, Near, Far, Priority) and the imported
/// picture (the Import-settings card), each with the Transform lanes pushed to
/// the widest value the drawer will draw.
fn sweep(scale: f32) !void {
    const fixture = Fixture.open(scale) catch |err| switch (err) {
        error.SkipZigTest => return error.SkipZigTest,
        else => return err,
    };
    defer fixture.deinit();

    var total: usize = 0;
    var measured: usize = 0;

    // 1. The Cube at rest: Transform, MeshRenderer and the Spinner, whose Speed
    //    is the box the ruling came from.
    try fixture.select("Cube");
    measured = @max(measured, try fixture.measuredFields());
    total += try fixture.clippedFields("Cube at rest", scale);

    // 2. …and with every Transform lane at its widest.
    const cube = try fixture.entityNamed("Cube");
    try fixture.session.world.setComponent(cube, Transform, .{
        .position = math.vec3(widest_lane_value, widest_lane_value, widest_lane_value),
        .scale = math.vec3(widest_lane_value, widest_lane_value, widest_lane_value),
    });
    try fixture.run.settle(ui_dump.Run.settle_frames);
    measured = @max(measured, try fixture.measuredFields());
    total += try fixture.clippedFields("Cube with wide lanes", scale);
    // …and the lanes really did give way. A lane cannot grow, so the number is
    // re-spelled to fit it (`FieldOpts.fit_value`); if the box were somehow
    // wide enough for the full spelling this assertion would be wrong, and the
    // `clipped` count above would be the thing that caught it. Both together
    // say "it fits AND it fits because the value gave way", which is the rule.
    var full: [inspect_drawer.number_text_max]u8 = @splat(0);
    const unfitted = inspect_drawer.writeNumberText(&full, widest_lane_value);
    if (try fixture.showsText(unfitted)) {
        std.debug.print(
            "a lane still shows the unshortened \"{s}\" at scale {d:.2}\n",
            .{ unfitted, scale },
        );
        return error.LaneNeverFitted;
    }

    // 3. The Camera: FOV and Ortho size are ranged (a slider and a box), Near,
    //    Far and Priority are plain.
    try fixture.select("Camera");
    measured = @max(measured, try fixture.measuredFields());
    total += try fixture.clippedFields("Camera", scale);

    // …and the same camera as an orthographic one, so the Ortho size row draws.
    try fixture.session.world.setComponent(cube, Transform, .{});
    const camera_entity = try fixture.entityNamed("Camera");
    if (fixture.session.world.getComponentMut(camera_entity, components.camera_mod.CameraComponent)) |camera| {
        camera.mode = .orthographic;
    }
    try fixture.run.settle(ui_dump.Run.settle_frames);
    measured = @max(measured, try fixture.measuredFields());
    total += try fixture.clippedFields("Camera (orthographic)", scale);

    // 4. The import card, on the entity the picture was dropped as.
    if (fixture.picture) |entity| {
        try fixture.selectEntity(entity);
        measured = @max(measured, try fixture.measuredFields());
        total += try fixture.clippedFields("the import card", scale);
    }

    // A sweep that measured nothing would pass for the wrong reason: the fields
    // have to be telling the dump what they show (`ui_dump.noteTextWidth`).
    if (measured == 0) {
        std.debug.print("no field recorded its text at scale {d:.2}\n", .{scale});
        return error.NothingMeasured;
    }
    if (total != 0) {
        std.debug.print(
            "{d} number box(es) in the drawer are narrower than their value at scale {d:.2}\n",
            .{ total, scale },
        );
        return error.NumberBoxClipped;
    }
}

test "no number box in the drawer is narrower than its value, at 1.0" {
    try sweep(1.0);
}

test "no number box in the drawer is narrower than its value, at 1.75" {
    try sweep(1.75);
}

test "no number box in the drawer is narrower than its value, at 2.0" {
    try sweep(2.0);
}

test "widestNumberText is the exact spelling with room for a sign" {
    var buffer: [inspect_drawer.number_text_max + 1]u8 = @splat(0);
    try std.testing.expectEqualStrings("-45", inspect_drawer.widestNumberText(&buffer, 45));
    // A value that already has a sign still gets one: a field that grows when a
    // minus is typed is the same defect one step later.
    try std.testing.expectEqualStrings("--45", inspect_drawer.widestNumberText(&buffer, -45));
    // …and it is the EXACT spelling, not the rounded one the box shows at rest:
    // the box has to hold what focusing it will put there.
    var shown: [inspect_drawer.number_text_max]u8 = @splat(0);
    const rounded = inspect_drawer.writeNumberText(&shown, 0.9017979);
    const widest = inspect_drawer.widestNumberText(&buffer, 0.9017979);
    try std.testing.expect(widest.len > rounded.len + 1);
}

test "widestIntText is the digits with room for a sign" {
    var buffer: [inspect_drawer.number_text_max + 1]u8 = @splat(0);
    try std.testing.expectEqualStrings("-7", inspect_drawer.widestIntText(&buffer, 7));
    try std.testing.expectEqualStrings("--7", inspect_drawer.widestIntText(&buffer, -7));
}
