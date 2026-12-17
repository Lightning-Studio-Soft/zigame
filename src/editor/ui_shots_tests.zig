//! **The fixtures: a PNG per pane, so a look change is a reviewable diff.**
//!
//! The lint measures geometry; a fixture catches everything geometry cannot —
//! a colour, a font weight, a missing icon, a border that stopped drawing. Each
//! pane is rendered headless at 1.0 and 1.75 and compared with the recorded
//! `tests/ui/<pane>@<scale>.png`, one set for every machine, at the one measured
//! tolerance (`gpu/reference_picture.zig`). A mismatch writes the drawn picture
//! and what differs beside it; `ZIGAME_UI_FIXTURES=write` records a change you
//! MEANT.
//!
//! A machine with no headless GPU adapter skips, as every pane test here does.
const std = @import("std");
const reference_picture = @import("../gpu/reference_picture.zig");
const ui_dump = @import("ui_dump.zig");
const preview_pane = @import("preview_pane.zig");
const inspect_drawer = @import("inspect_drawer.zig");
const ops_mod = @import("../ops/ops.zig");
const project_mod = @import("../project/project.zig");
const blocking_io = @import("../util/blocking_io.zig");
const fixtures = @import("../assets/fixtures.zig");

const Session = ops_mod.Session;
const Project = project_mod.Project;
const Pane = ui_dump.Pane;
const allocator = std.testing.allocator;

test "every pane looks like its recorded picture" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const length = try tmp.dir.realPath(std.testing.io, &path_buffer);
    const root = try std.fs.path.join(allocator, &.{ path_buffer[0..length], "proj" });
    defer allocator.free(root);
    // **No git, on purpose.** A git-backed project draws the checkpoint strip,
    // and that row carries a commit sha and a relative time — neither of which
    // is the same twice, so a fixture with it in could never match. The lint
    // baseline IS measured with git (the strip is part of the layout it has to
    // see); a picture and a measurement want different things here, and this is
    // the one place they differ. docs/TESTING.md says so too.
    var project = try Project.createWithOptions(allocator, root, "sandbox3d", "UiShots", .{ .git = false });
    project.deinit();

    var wrong: usize = 0;
    for (std.meta.tags(Pane)) |pane| {
        for (ui_dump.scales) |scale| {
            const session = try Session.open(allocator, blocking_io.io(), root);
            defer session.deinit();
            try session.loadDefaultScene();
            var run = try ui_dump.Run.open(allocator, session, pane, scale, .rest);
            defer run.deinit();
            // One captured frame, read back and cropped to the pane's own rect
            // (`Run.shot`): a fixture of the whole window would fail whenever
            // any OTHER pane changed, and would say nothing about this one.
            var image = try run.shot(allocator);
            defer image.deinit(allocator);

            var key_buffer: [64]u8 = undefined;
            const key = ui_dump.keyFor(&key_buffer, pane, scale);
            if (!(try reference_picture.check(.ui, key, image.picture())).ok()) wrong += 1;
        }
    }
    try std.testing.expectEqual(@as(usize, 0), wrong);
}

test "the drawer and the tool bar over a LIVE preview" {
    // The other fixtures picture the chrome over "preparing preview…", because
    // nothing in the harness renders the 3-D scene. That is fine for measuring
    // a layout and useless for judging a surface that is supposed to sit OVER
    // something: a glass drawer over black is indistinguishable from an opaque
    // one. This fixture renders the sandbox scene into the preview's texture
    // first (`ui_dump.Scene.live_preview`), so the drawer, the floating tool
    // bar and the status pills are seen against a picture.
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const length = try tmp.dir.realPath(std.testing.io, &path_buffer);
    const root = try std.fs.path.join(allocator, &.{ path_buffer[0..length], "proj" });
    defer allocator.free(root);
    var project = try Project.createWithOptions(allocator, root, "sandbox3d", "UiShots", .{ .git = false });
    project.deinit();

    const session = try Session.open(allocator, blocking_io.io(), root);
    defer session.deinit();
    try session.loadDefaultScene();
    var run = try ui_dump.Run.open(allocator, session, .preview, 1.75, .rest);
    defer run.deinit();
    run.scene.live_preview = true;
    run.scene.preview.drawer.state.open = true;
    run.scene.preview.drawer.reveal = 1;
    // Long enough for the resize debounce to settle and the target to exist.
    try run.settle(ui_dump.Run.settle_frames);

    var image = try run.shot(allocator);
    defer image.deinit(allocator);

    try reference_picture.expect(.ui, "drawer_live@1.75", image.picture());
}

// **The Phase 9 surfaces**: the `/assets` sheet, the drawer with an
// Import-settings card in it, and the preview while a file is hovering.
//
// Three fixtures and three lints in one test, because all three need the same
// thing no other fixture does: a project with real assets in it. Each is
// rendered at 1.75, the scale a person's display runs at and the one where a
// fractional edge shows.
test "the assets sheet, the import-settings card and the drop target" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const length = try tmp.dir.realPath(std.testing.io, &path_buffer);
    const root = try std.fs.path.join(allocator, &.{ path_buffer[0..length], "proj" });
    defer allocator.free(root);
    const outside = try std.fs.path.join(allocator, &.{ path_buffer[0..length], "desktop" });
    defer allocator.free(outside);
    try std.Io.Dir.cwd().createDirPath(blocking_io.io(), outside);
    // No git, like every other fixture: a checkpoint row carries a sha and a
    // relative time, and neither is the same twice.
    var project = try Project.createWithOptions(allocator, root, "sandbox3d", "UiShots", .{ .git = false });
    project.deinit();

    const session = try Session.open(allocator, blocking_io.io(), root);
    defer session.deinit();
    try session.loadDefaultScene();

    // One picture and one sound, imported the way a drop does — so the sheet
    // has rows with sizes and where-used counts, and the drawer has a card.
    const texture = try fixtures.checkerPng(allocator, 4, 8, .{ 235, 235, 235, 255 }, .{ 30, 30, 34, 255 });
    defer allocator.free(texture);
    const texture_source = try std.fs.path.join(allocator, &.{ outside, "crate.png" });
    defer allocator.free(texture_source);
    try std.Io.Dir.cwd().writeFile(blocking_io.io(), .{ .sub_path = texture_source, .data = texture });
    const sound_source = try std.fs.path.join(allocator, &.{ outside, "coin.wav" });
    defer allocator.free(sound_source);
    try std.Io.Dir.cwd().writeFile(blocking_io.io(), .{
        .sub_path = sound_source,
        .data = "RIFF" ++ [_]u8{ 0, 0, 0, 0 } ++ "WAVEfmt " ++ [_]u8{ 16, 0, 0, 0 },
    });
    const picture = try session.ops().importAsset(allocator, .{
        .source_path = texture_source,
        .place = .{ 1.5, 0, -2 },
        .checkpoint = false,
    });
    defer Session.freeImportResult(allocator, picture);
    const sound = try session.ops().importAsset(allocator, .{
        .source_path = sound_source,
        .place = .{ -2, 0, 1 },
        .checkpoint = false,
    });
    defer Session.freeImportResult(allocator, sound);

    var run = try ui_dump.Run.open(allocator, session, .preview, 1.75, .rest);
    defer run.deinit();

    // 1. The `/assets` sheet, centred on the free area.
    run.scene.preview.openAssets("");
    try run.settle(ui_dump.Run.settle_frames);
    try blessAndLint(&run, "assets_sheet@1.75");
    run.scene.preview.assets.open = false;
    try run.settle(4);

    // 2. The preview with a file hovering: the accent frame and the pill.
    const picture_rect = run.scene.preview.content_rect orelse return error.NoPicture;
    run.scene.preview.dropHover(&.{sound_source}, .{
        .x = picture_rect.x + picture_rect.w * 0.5,
        .y = picture_rect.y + picture_rect.h * 0.5,
    });
    try run.settle(4);
    try blessAndLint(&run, "preview_drop@1.75");
    run.scene.preview.dropHover(&.{}, null);
    try run.settle(4);

    // 3. The drawer, with the imported SOUND's entity selected: the
    //    Import-settings card at the top of the property panel, above the
    //    components.
    if (sound.entity) |entity| run.scene.preview.drawer.state.selectAndOpen(entity);
    run.scene.preview.drawer.reveal = 1;
    try run.settle(ui_dump.Run.settle_frames);
    try blessAndLint(&run, "drawer_import@1.75");
}

/// Compare (or write) one fixture AND lint the same frame: a new surface has to
/// look right and measure right, and both questions are asked of the frame that
/// is on screen right now.
fn blessAndLint(run: *ui_dump.Run, key: []const u8) !void {
    var result = try run.harness.lintUi(&run.scene, allocator);
    defer result.dump.deinit();
    defer result.findings.deinit();
    var ours: usize = 0;
    for (result.findings.items) |finding| {
        // The design system's own findings are somebody else's to fix and
        // arrive by a package hash (docs/TESTING.md → "The ratchet"); this
        // asks only about the editor's own files.
        // …and only about the files these three surfaces are DRAWN in: the
        // chat pane is in the same frame and is the lint ratchet's business,
        // not this test's.
        if (!std.mem.endsWith(u8, finding.src_file, "assets_sheet.zig") and
            !preview_pane.ownsSourceFile(finding.src_file) and
            !inspect_drawer.isOwnSource(finding.src_file)) continue;
        std.debug.print("{s}: {s}:{d}: {s}: {s}\n", .{
            key,
            finding.src_file,
            finding.src_line,
            @tagName(finding.rule),
            finding.message,
        });
        ours += 1;
    }
    // **Zero, on every surface.** This was a ratchet that allowed the
    // `/assets` sheet five `snapped` findings — its rows each inheriting half
    // a physical pixel from the glass panel around them at 175 % (Phase 9's
    // "the glass hairline strokes centred on its own edge"), six before the
    // design system fixed the filter field's height. Both halves were dvui's
    // and are fixed there (2026-09-24): the layout rounds every laid-out
    // border rect to whole physical pixels under `snap_to_pixels`, so the rows
    // stop inheriting the fraction, and a rounded stroke on the GPU lands on
    // its path (`chrome_tests.zig` → "the glass hairline is one whole physical
    // pixel on the GPU…").
    if (ours != 0) {
        std.debug.print("{s}: {d} finding(s) in the editor's own files\n", .{ key, ours });
        return error.LintFindings;
    }

    var image = try run.shot(allocator);
    defer image.deinit(allocator);
    try reference_picture.expect(.ui, key, image.picture());
}

// **The game's picture in a screenshot.** Every fixture above but the live one
// draws the preview as "preparing preview…", which is right for measuring a
// layout and useless for a picture of anything that happens IN the game's
// picture: a popover over it, a camera that moved. A run asked for
// `live_preview` (`zigame ui shots --live`) renders the scene into the
// preview from its first frame, the way the running editor does, and still on
// the run's fixed clock.
test "ui_shots: a run asked for the live picture shows the scene in the preview, and one not asked shows the placeholder" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const length = try tmp.dir.realPath(std.testing.io, &path_buffer);
    const root = try std.fs.path.join(allocator, &.{ path_buffer[0..length], "proj" });
    defer allocator.free(root);
    var project = try Project.createWithOptions(allocator, root, "sandbox3d", "UiShots", .{ .git = false });
    project.deinit();
    const session = try Session.open(allocator, blocking_io.io(), root);
    defer session.deinit();
    try session.loadDefaultScene();

    for ([_]bool{ false, true }) |live| {
        var run = try ui_dump.Run.openWith(allocator, session, .shell, .{ .scale = 1, .live_preview = live });
        defer run.deinit();
        var shot = try run.shot(allocator);
        defer shot.deinit(allocator);
        // For a person to look at (`.zig-cache/ui-review/`): the pair a pull
        // request shows.
        try ui_dump.writeShot(allocator, shot, if (live) ".zig-cache/ui-review/preview-live@1.00.png" else ".zig-cache/ui-review/preview-placeholder@1.00.png");

        // The sandbox from the editor's camera: sky across the top of the
        // picture, the ground plane across its bottom. The placeholder is the
        // pane's dark background with one line of text in its middle.
        const picture = run.scene.preview.content_rect.?;
        const sky = bandMean(shot, picture, 0.05, 0.15);
        const ground = bandMean(shot, picture, 0.85, 0.95);
        if (live) {
            try std.testing.expect(luminance(sky) > 0.35);
            try std.testing.expect(sky[2] > sky[0]);
            try std.testing.expect(luminance(ground) > 0.35);
        } else {
            try std.testing.expect(luminance(sky) < 0.15);
            try std.testing.expect(luminance(ground) < 0.15);
        }
    }
}

/// The mean colour, 0 to 1 per channel, of a band of the picture's rows
/// (`from` to `to` as fractions of its height), a twentieth of its width in
/// from each side so no edge or corner of the pane is counted.
fn bandMean(shot: ui_dump.Shot, picture: anytype, from: f32, to: f32) [3]f32 {
    const left: usize = @intFromFloat(@ceil(picture.x + picture.w * 0.05));
    const right: usize = @intFromFloat(@floor(picture.x + picture.w * 0.95));
    const top: usize = @intFromFloat(@ceil(picture.y + picture.h * from));
    const bottom: usize = @intFromFloat(@floor(picture.y + picture.h * to));
    var sum: [3]f64 = .{ 0, 0, 0 };
    var count: f64 = 0;
    for (top..bottom) |row| {
        for (left..right) |column| {
            const at = (row * shot.width + column) * 4;
            for (0..3) |channel| sum[channel] += @floatFromInt(shot.pixels[at + channel]);
            count += 1;
        }
    }
    var mean: [3]f32 = undefined;
    for (0..3) |channel| mean[channel] = @floatCast(sum[channel] / @max(count, 1) / 255);
    return mean;
}

/// How light a colour looks (Rec. 709 weights).
fn luminance(colour: [3]f32) f32 {
    return 0.2126 * colour[0] + 0.7152 * colour[1] + 0.0722 * colour[2];
}
