//! **A press on what a step points at does what the step speaks of.** That a step
//! finds a control says nothing about which one: with the step about a video
//! pointed at the camera every other test of the tour passes.
//!
//! A new step that points at a button says here what pressing it does (`rows`).
//! The menu of agents, which only the real chat has, is in
//! `tour_first_launch_tests.zig`.
const std = @import("std");
const Context = @import("context.zig").Context;
const tour_steps = @import("tour_steps.zig");
const ui_dump = @import("ui_dump.zig");
const Editor = @import("tour_pane_tests.zig").Editor;

const expect = std.testing.expect;

/// A step of a feature's "Show me", and what is so once its button was pressed and
/// not before.
const Row = struct {
    feature: []const u8,
    step: usize = 0,
    happened: *const fn (editor: *Editor) bool,
};

const rows = [_]Row{
    .{ .feature = "play", .happened = plays },
    .{ .feature = "play", .step = 1, .happened = showsSpeeds },
    .{ .feature = "record", .happened = records },
    .{ .feature = "pictures", .happened = tookPicture },
    .{ .feature = "faults", .happened = showsLayers },
    .{ .feature = "performance", .happened = showsCosts },
    .{ .feature = "behaviours", .happened = showsValues },
    .{ .feature = "copies", .happened = showsValues },
    .{ .feature = "materials", .happened = showsValues },
    .{ .feature = "particles", .happened = showsValues },
    .{ .feature = "history", .happened = showsSteps },
    .{ .feature = "attach", .happened = asksForFile },
};

fn plays(editor: *Editor) bool {
    return editor.session.play_state == .playing;
}

fn showsSpeeds(editor: *Editor) bool {
    return editor.scene.preview.show_time_menu;
}

fn records(editor: *Editor) bool {
    return editor.scene.preview.isRecording();
}

fn tookPicture(editor: *Editor) bool {
    return editor.scene.preview.last_screenshot != null;
}

fn showsLayers(editor: *Editor) bool {
    return editor.scene.preview.show_debug_menu;
}

fn showsCosts(editor: *Editor) bool {
    return editor.scene.preview.perf_overlay.open;
}

fn showsValues(editor: *Editor) bool {
    return editor.scene.preview.drawer.state.open;
}

fn showsSteps(editor: *Editor) bool {
    return editor.scene.chat.history_popover_open;
}

/// The picker of files stands in for the system's.
var files_asked: usize = 0;

fn asksForFile(_: *Editor) bool {
    return files_asked > 0;
}

fn noFile(_: ?*anyopaque, _: *Context) bool {
    files_asked += 1;
    return false;
}

fn find(feature: []const u8, step: usize) ?*const Row {
    for (&rows) |*row| {
        if (row.step == step and std.mem.eql(u8, row.feature, feature)) return row;
    }
    return null;
}

test "a press on the button a step points at does what the step speaks of" {
    var wrong: usize = 0;
    for (&rows) |*row| {
        errdefer std.debug.print("\"{s}\", step {d}\n", .{ row.feature, row.step + 1 });
        const editor = try Editor.create("sandbox3d", 1280, 720, 1);
        defer editor.destroy();
        const preview = &editor.scene.preview;
        files_asked = 0;
        editor.scene.chat.attach_opener = .{ .open = noFile };
        // A picture is taken of what the game draws.
        editor.scene.live_preview = true;
        editor.session.setRenderer(preview.scene.sessionRenderer());
        try editor.frames(ui_dump.Run.settle_frames);
        editor.walk().show(.{ .feature = tour_steps.find(row.feature) orelse return error.NoSuchFeature });
        for (0..row.step) |_| editor.walk().next();
        try editor.settleStep();
        const step = editor.walk().step() orelse return error.NoSuchStep;
        const target = editor.walk().last_target orelse return error.PointsAtNothing;
        const scale = editor.harness.naturalScale();
        try expect(!row.happened(editor));
        try editor.clickAt(.{ .x = target.centerX() * scale, .y = target.centerY() * scale });
        try editor.frames(1);
        const happened = row.happened(editor);
        if (preview.isRecording()) preview.recorder.cancel();
        if (happened) continue;
        std.debug.print("\"{s}\" ({s}) points at a button that does something else\n", .{ step.title, row.feature });
        wrong += 1;
    }
    try std.testing.expectEqual(0, wrong);
}

test "every step that points at a button of the tool bar says what pressing it does" {
    var missing: usize = 0;
    for (tour_steps.list()) |*feature| for (0..tour_steps.countFor(feature)) |index| {
        const step = tour_steps.stepFor(feature, index);
        if (step.at != .tool or find(feature.key, index) != null) continue;
        std.debug.print("\"{s}\" ({s}, step {d}) points at {s}: what does a press on it do?\n", .{ step.title, feature.key, index + 1, @tagName(step.at.tool) });
        missing += 1;
    };
    try std.testing.expectEqual(0, missing);
}
