//! **Saved camera views** — `Ctrl+1…9`, `Ctrl+Shift+1…9` and the `/camera`
//! sheet — through both panes with real synthetic keys and a real mouse,
//! and the one render question they raise:
//! does a screenshot from a bookmark show what the person saved.
//!
//! Run first with the chords unhandled and `openCamera` a no-op (2026-09-24):
//! the chord test failed with `expected 1, found 0` saved views after
//! `Ctrl+Shift+3`, the recall with `expected .editor, found .game`, the 2D
//! test with `error.NotSaved`, and the sheet test on its first look for the
//! `camera-sheet` tag. Mutation: rendering a pose with the WORLD's up instead
//! of its own fails "a top-down bookmark renders a picture".
const std = @import("std");
const dvui = @import("dvui");
const harness_mod = @import("pane_test_harness.zig");
const window_keys_tests = @import("window_keys_tests.zig");
const camera_sheet = @import("camera_sheet.zig");
const preview_scene = @import("preview_scene.zig");
const chat_pane = @import("chat_pane.zig");
const model = @import("../project/editor_settings.zig");
const headless = @import("../gpu/headless.zig");
const world_renderer = @import("../gpu/world_renderer.zig");
const ops_mod = @import("../ops/ops.zig");
const math = @import("../math/vec.zig");
const fixtures = @import("input_sheet_tests.zig");

const Fixture = window_keys_tests.Fixture;
const Harness = harness_mod.Harness;
const FlyCamera = preview_scene.FlyCamera;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

/// The platform's primary modifier (Cmd on macOS, Ctrl elsewhere), which the
/// editor's chords take, and Ctrl itself, which the chords on ` and F5 keep on
/// a Mac (`shortcuts.keepsControl`).
const ctrl: dvui.enums.Mod = @import("shortcuts.zig").primary_mod;
const ctrl_shift: dvui.enums.Mod = @fromBackingInt(@intCast(@backingInt(ctrl) | @backingInt(dvui.enums.Mod.lshift)));
const control: dvui.enums.Mod = .lcontrol;
const control_shift: dvui.enums.Mod = @fromBackingInt(@intCast(@backingInt(dvui.enums.Mod.lcontrol) | @backingInt(dvui.enums.Mod.lshift)));

fn openAt(scale: f32) !Harness {
    var harness = try harness_mod.openShared(allocator, @intFromFloat(1400 * scale), @intFromFloat(860 * scale));
    harness.scale = scale;
    return harness;
}

/// What `project.json` says right now (the live manifest the ops keep current).
fn saved(fixture: *Fixture) model.List {
    return model.bookmarksOf(fixture.session.project.manifest().editor);
}

fn expectCameraAt(camera: FlyCamera, expected: FlyCamera) !void {
    // A millimetre and a hundredth of a degree: what the file keeps.
    // A vector cannot be indexed at run time: arrays first.
    const want_pos: [4]f32 = expected.pos;
    const got_pos: [4]f32 = camera.pos;
    const want: [4]f32 = expected.forward();
    const got: [4]f32 = camera.forward();
    for (0..3) |axis| {
        try std.testing.expectApproxEqAbs(want_pos[axis], got_pos[axis], 1e-3);
        try std.testing.expectApproxEqAbs(want[axis], got[axis], 1e-3);
    }
}

/// Click a tagged widget in one frame (press) and the next (release).
fn click(fixture: *Fixture, tag: []const u8) !void {
    const harness = fixture.harness;
    try harness.open();
    errdefer if (harness.encoder != null) harness.close() catch {};
    try harness.moveToTag(tag);
    try harness.press();
    fixture.draw();
    try harness.close();
    try harness.open();
    try harness.release();
    fixture.draw();
    try harness.close();
    try fixture.settle(3);
}

fn typeText(fixture: *Fixture, text: []const u8) !void {
    try fixture.harness.open();
    try fixture.harness.typeText(text);
    fixture.draw();
    try fixture.harness.close();
    try fixture.settle(2);
}

test "Ctrl+Shift+3 saves the view and Ctrl+3 brings it back, from over the chat with the composer focused" {
    for ([_]f32{ 1, 1.75 }) |scale| {
        var harness = try openAt(scale);
        defer harness.deinit();
        var fixture = try Fixture.init(&harness);
        defer fixture.deinit();
        try fixture.settle(6);
        try fixture.typeInComposer("hi");
        const over_chat = fixture.overChat();
        try fixture.pointAt(over_chat.x, over_chat.y);
        try expect(fixture.composerFocused());

        const there = FlyCamera.lookingAt(math.vec3(3, 4, 5), math.vec3(0, 0.5, 0));
        fixture.preview.scene.editor_camera = there;
        try fixture.chord(.three, control_shift);
        const list = saved(&fixture);
        try expectEqual(@as(usize, 1), list.len);
        const bookmark = list.atSlot(3) orelse return error.NotSaved;
        try expectEqualStrings("View 3", bookmark.name);
        try expectEqual(model.Projection.perspective, bookmark.projection);
        try expectEqual(@as(usize, 1), fixture.preview.direct_edits.count());

        // Somewhere else, then back with the digit alone.
        fixture.preview.scene.editor_camera = FlyCamera.lookingAt(math.vec3(-8, 1, 0), math.vec3(0, 0, 0));
        try fixture.chord(.three, ctrl);
        try expectCameraAt(fixture.preview.scene.editor_camera, there);
        // …on the keypad too.
        fixture.preview.scene.editor_camera = FlyCamera.lookingAt(math.vec3(-8, 1, 0), math.vec3(0, 0, 0));
        try fixture.chord(.kp_3, ctrl);
        try expectCameraAt(fixture.preview.scene.editor_camera, there);

        // An empty slot moves nothing and says how to fill it.
        fixture.preview.scene.editor_camera = FlyCamera.lookingAt(math.vec3(-8, 1, 0), math.vec3(0, 0, 0));
        try fixture.chord(.seven, ctrl);
        try std.testing.expectApproxEqAbs(@as(f32, -8), fixture.preview.scene.editor_camera.pos[0], 1e-6);
        try expect(std.mem.indexOf(u8, fixture.preview.notice[0..fixture.preview.notice_len], "Ctrl+Shift+7") != null);

        // The composer lost nothing to any of it.
        try expectEqualStrings("hi", fixture.composerText());
        try expect(fixture.composerFocused());

        // Saving over a named view keeps its name.
        try fixture.session.ops().setCameraBookmark("{\"slot\":3,\"name\":\"Porch\"}");
        fixture.preview.scene.editor_camera = FlyCamera.lookingAt(math.vec3(1, 2, 9), math.vec3(0, 0, 0));
        try fixture.chord(.three, control_shift);
        const moved = saved(&fixture).atSlot(3).?;
        try expectEqualStrings("Porch", moved.name);
        try std.testing.expectApproxEqAbs(@as(f32, 9), moved.position[2], 1e-3);
    }
}

test "a saved pose is written the way a person reads it, however far the camera has turned" {
    // Two full turns and 38.94° more: the file says 38.94, not 758.94 and not
    // 38.940002 (f32 arithmetic on the way would give either).
    var camera = FlyCamera.lookingAt(math.vec3(1.23456, 2, -3.5), math.vec3(0, 0, 0));
    camera.yaw = math.toRadians(38.94 + 720.0);
    camera.pitch = math.toRadians(-25.7);
    var buffer: [320]u8 = undefined;
    const json = camera_sheet.requestJson(&buffer, 4, camera) orelse return error.NoRequest;
    try expect(std.mem.indexOf(u8, json, "\"position\":[1.235,2,-3.5]") != null);
    try expect(std.mem.indexOf(u8, json, "\"yaw\":38.94,\"pitch\":-25.7") != null);
    try expect(std.mem.indexOf(u8, json, "\"projection\":\"perspective\"") != null);
    // Round-trips through the model and back onto a camera.
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const list = try model.setBookmark(arena.allocator(), .{}, json);
    var back = FlyCamera.lookingAt(math.vec3(0, 0, 9), math.vec3(0, 0, 0));
    camera_sheet.applyTo(list.atSlot(4).?, &back);
    try expectCameraAt(back, camera);
}

test "a recalled view shows the editor camera, not the game's" {
    var harness = try openAt(1);
    defer harness.deinit();
    var fixture = try Fixture.init(&harness);
    defer fixture.deinit();
    try fixture.settle(6);
    try fixture.session.ops().setCameraBookmark("{\"slot\":1,\"name\":\"Overview\",\"position\":[6,5,6],\"look_at\":[0,0,0]}");
    fixture.preview.scene.active_camera = .game;
    const over_picture = fixture.overPicture();
    try fixture.pointAt(over_picture.x, over_picture.y);
    try fixture.chord(.one, ctrl);
    try expectEqual(preview_scene.CameraKind.editor, fixture.preview.scene.active_camera);
    try std.testing.expectApproxEqAbs(@as(f32, 6), fixture.preview.scene.editor_camera.pos[0], 1e-4);
}

test "a 2D project's view comes back orthographic, zoom and all" {
    var harness = try openAt(1);
    defer harness.deinit();
    var fixture = try Fixture.initTemplate(&harness, "top_down_2d");
    defer fixture.deinit();
    try fixture.settle(6);
    const camera = &fixture.preview.scene.editor_camera;
    try expectEqual(.orthographic, camera.mode);
    camera.ortho_size = 3.5;
    camera.pos = camera.pos + math.vec3(2, 0, -1);
    const there = camera.*;
    const over_picture = fixture.overPicture();
    try fixture.pointAt(over_picture.x, over_picture.y);
    try fixture.chord(.two, control_shift);
    const bookmark = saved(&fixture).atSlot(2) orelse return error.NotSaved;
    try expectEqual(model.Projection.orthographic, bookmark.projection);
    try std.testing.expectApproxEqAbs(@as(f32, 3.5), bookmark.ortho_size, 1e-3);
    // Straight down (the template's camera), and it stays a picture: `up` is
    // perpendicular to the view, not the world's.
    try std.testing.expectApproxEqAbs(@as(f32, -90), bookmark.pitch, 1e-2);

    camera.ortho_size = 12;
    camera.pos = math.vec3(0, 20, 0);
    try fixture.chord(.two, ctrl);
    try std.testing.expectApproxEqAbs(@as(f32, 3.5), camera.ortho_size, 1e-3);
    try expectCameraAt(camera.*, there);
}

test "/camera: save here, go to, rename, save over and delete with a real mouse, at 1.0 and 1.75" {
    for ([_]f32{ 1, 1.75 }) |scale| {
        var harness = try openAt(scale);
        defer harness.deinit();
        harness.fixed_clock = true;
        var fixture = try Fixture.init(&harness);
        defer fixture.deinit();
        try fixture.settle(6);

        // The chat's `/camera` asks for the sheet; the shell hands the request
        // to the preview (`Shell.update`), which is the one line done by hand.
        try fixture.typeInComposer("/camera");
        try fixture.chord(.enter, .none);
        const request = fixture.chat.takeSheetRequest() orelse return error.NoSheetRequest;
        try expectEqual(.camera, request.which);
        fixture.preview.openCamera();
        try fixture.settle(4);
        try expect(harness.window().tags.get(camera_sheet.sheet_tag) != null);
        try expect(harness.window().tags.get("camera.save.2") != null);

        // Save here (slot 2).
        const first = FlyCamera.lookingAt(math.vec3(3, 4, 5), math.vec3(0, 0.5, 0));
        fixture.preview.scene.editor_camera = first;
        try click(&fixture, "camera.save.2");
        try expectEqualStrings("View 2", saved(&fixture).atSlot(2).?.name);
        try expect(harness.window().tags.get("camera.go.2") != null);
        const edits = fixture.preview.direct_edits.count();
        try expect(edits >= 1);

        // Go to.
        fixture.preview.scene.editor_camera = FlyCamera.lookingAt(math.vec3(-8, 1, 0), math.vec3(0, 0, 0));
        try click(&fixture, "camera.go.2");
        try expectCameraAt(fixture.preview.scene.editor_camera, first);

        // Rename: the field opens focused with the old name selected, typing
        // replaces it, Enter saves it.
        try click(&fixture, "camera.rename.2");
        try fixture.settle(2);
        try expect(harness.window().tags.get(camera_sheet.name_field_tag) != null);
        try typeText(&fixture, "Porch");
        try fixture.chord(.enter, .none);
        try expectEqualStrings("Porch", saved(&fixture).atSlot(2).?.name);
        try expect(harness.window().tags.get(camera_sheet.name_field_tag) == null);

        // A name `--camera` could not use is explained, and Esc backs out.
        try click(&fixture, "camera.rename.2");
        try fixture.settle(2);
        try typeText(&fixture, "game");
        try fixture.chord(.enter, .none);
        try expect(harness.window().tags.get(camera_sheet.problem_tag) != null);
        try expectEqualStrings("Porch", saved(&fixture).atSlot(2).?.name);
        try fixture.chord(.escape, .none);
        try expect(harness.window().tags.get(camera_sheet.name_field_tag) == null);
        try expect(fixture.preview.camera_sheet.open);

        // The layout, at this scale, with a filled row and eight empty ones.
        var lint = try harness.lintUi(&fixture, allocator);
        defer lint.dump.deinit();
        defer lint.findings.deinit();
        var ours: usize = 0;
        for (lint.findings.items) |finding| {
            if (!std.mem.endsWith(u8, finding.src_file, "camera_sheet.zig")) continue;
            std.debug.print("camera sheet lint @{d}: {s}:{d}: {s}: {s}\n", .{ scale, finding.src_file, finding.src_line, @tagName(finding.rule), finding.message });
            ours += 1;
        }
        try expectEqual(@as(usize, 0), ours);
        if (scale == 1.75) {
            try fixture.settle(24);
            try fixtures.blessTagged(&harness, &fixture, "camera_sheet@1.75", camera_sheet.sheet_tag, 8, &.{"camera_sheet.zig"}, 0);
        }

        // Save over: the pose changes, the name stays.
        fixture.preview.scene.editor_camera = FlyCamera.lookingAt(math.vec3(1, 2, 9), math.vec3(0, 0, 0));
        try click(&fixture, "camera.overwrite.2");
        const moved = saved(&fixture).atSlot(2).?;
        try expectEqualStrings("Porch", moved.name);
        try std.testing.expectApproxEqAbs(@as(f32, 9), moved.position[2], 1e-3);

        // Delete, then the footer's Save uses the first free slot.
        try click(&fixture, "camera.delete.2");
        try expectEqual(@as(usize, 0), saved(&fixture).len);
        try expect(harness.window().tags.get("camera.save.2") != null);
        try click(&fixture, camera_sheet.save_tag);
        try expectEqualStrings("View 1", saved(&fixture).atSlot(1).?.name);
        try expect(fixture.preview.direct_edits.count() > edits);

        // Esc closes it.
        try fixture.chord(.escape, .none);
        try expect(!fixture.preview.camera_sheet.open);
    }
}

/// Mean Rec. 709 luma of RGBA8 pixels, 0 … 1.
fn meanLuma(pixels: []const u8) f64 {
    var total: f64 = 0;
    var index: usize = 0;
    while (index + 3 < pixels.len) : (index += 4) {
        total += 0.2126 * @as(f64, @floatFromInt(pixels[index])) + 0.7152 * @as(f64, @floatFromInt(pixels[index + 1])) + 0.0722 * @as(f64, @floatFromInt(pixels[index + 2]));
    }
    return total / @as(f64, @floatFromInt(pixels.len / 4)) / 255.0;
}

/// Share of pixels that differ by more than a couple of levels anywhere.
fn differingShare(one: []const u8, other: []const u8) f64 {
    var differing: usize = 0;
    var index: usize = 0;
    while (index + 3 < one.len) : (index += 4) {
        for (0..3) |channel| {
            const a: i32 = one[index + channel];
            const b: i32 = other[index + channel];
            if (@abs(a - b) > 3) {
                differing += 1;
                break;
            }
        }
    }
    return @as(f64, @floatFromInt(differing)) / @as(f64, @floatFromInt(one.len / 4));
}

test "a screenshot from a bookmark is the view that was saved, in both screenshot backends" {
    // Headless (`zigame screenshot --camera Overview`, `zigame mcp`): a view
    // saved at the editor's default vantage renders what the `editor` camera
    // choice renders there.
    var harness = try openAt(1);
    defer harness.deinit();
    var fixture = try Fixture.init(&harness);
    defer fixture.deinit();
    try fixture.settle(4);
    try fixture.session.ops().setCameraBookmark("{\"slot\":1,\"name\":\"Overview\",\"position\":[4.2,3,5.2],\"look_at\":[0,0.6,0]}");
    const pose = ops_mod.poseOf(saved(&fixture).atSlot(1).?);

    var renderer = try headless.SessionRenderer.initOn(allocator, &harness.device, fixture.session.project.root);
    defer renderer.deinit();
    const backend = renderer.renderer();
    const from_bookmark = try backend.renderPose(allocator, fixture.session, pose, 320, 180);
    defer allocator.free(from_bookmark);
    const from_default = try backend.renderSession(allocator, fixture.session, .editor, 320, 180);
    defer allocator.free(from_default);
    try expect(meanLuma(from_bookmark) > 0.02);
    try std.testing.expectApproxEqAbs(meanLuma(from_default), meanLuma(from_bookmark), 0.005);
    try expect(differingShare(from_default, from_bookmark) < 0.01);

    // The editor's own backend (the agent's `screenshot` while the editor is
    // open): the bookmark again, against the fly camera recalled onto it.
    camera_sheet.applyTo(saved(&fixture).atSlot(1).?, &fixture.preview.scene.editor_camera);
    const live = fixture.preview.scene.sessionRenderer();
    const live_bookmark = try live.renderPose(allocator, fixture.session, pose, 320, 180);
    defer allocator.free(live_bookmark);
    const live_editor = try live.renderSession(allocator, fixture.session, .editor, 320, 180);
    defer allocator.free(live_editor);
    try std.testing.expectApproxEqAbs(meanLuma(live_editor), meanLuma(live_bookmark), 0.005);
    try expect(differingShare(live_editor, live_bookmark) < 0.01);
}

test "a top-down bookmark renders a picture, not a black frame" {
    // Straight down is where `lookAtRh` with the world's up goes NaN;
    // the pose's own up is what keeps it a picture.
    var harness = try openAt(1);
    defer harness.deinit();
    var fixture = try Fixture.initTemplate(&harness, "top_down_2d");
    defer fixture.deinit();
    try fixture.settle(4);
    var renderer = try headless.SessionRenderer.initOn(allocator, &harness.device, fixture.session.project.root);
    defer renderer.deinit();
    const backend = renderer.renderer();
    const game = try backend.renderSession(allocator, fixture.session, .game, 320, 180);
    defer allocator.free(game);

    // The game camera's own pose, saved as a view.
    const scene_camera = world_renderer.gameCamera(&fixture.session.world);
    var fly: FlyCamera = .{ .pos = scene_camera.pos, .yaw = 0, .pitch = 0, .mode = scene_camera.mode, .ortho_size = scene_camera.ortho_size };
    fly.aim(scene_camera.forward, scene_camera.up);
    var request: [320]u8 = undefined;
    try fixture.session.ops().setCameraBookmark(camera_sheet.requestJson(&request, 4, fly).?);
    const pose = ops_mod.poseOf(saved(&fixture).atSlot(4).?);
    try expect(pose.orthographic);
    const from_bookmark = try backend.renderPose(allocator, fixture.session, pose, 320, 180);
    defer allocator.free(from_bookmark);
    try std.testing.expectApproxEqAbs(meanLuma(game), meanLuma(from_bookmark), 0.01);
    try expect(differingShare(game, from_bookmark) < 0.02);
}
