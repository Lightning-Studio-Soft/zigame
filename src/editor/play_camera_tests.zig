//! **Play shows the game**.
//!
//! The preview opens on the editor's fly camera, and until 2026-10-13 Play
//! left it there: Play on a Fox Islands game showed a
//! camera that never moved while the fox ran off — the game's `FollowCamera`
//! was following, but nobody was looking through it. Play now switches the
//! picture to the game's camera, whoever pressed it (the bar, F5, the agent's
//! `play`), and Stop puts back what was there. The person can still switch to
//! the editor's view while playing; the next Play switches again. A scene
//! with no camera of its own stays on the editor's view.
const std = @import("std");
const ops = @import("../ops/ops.zig");
const ui_dump = @import("ui_dump.zig");
const harness_mod = @import("pane_test_harness.zig");

const Harness = harness_mod.Harness;
const Session = ops.Session;
const allocator = std.testing.allocator;
const expectEqual = std.testing.expectEqual;

/// The preview pane over a template, drawn by the pane harness.
const Editor = struct {
    tmp: std.testing.TmpDir,
    session: *Session,
    scene: *ui_dump.Scene,
    harness: *Harness,

    fn open(template: []const u8) !*Editor {
        const self = try allocator.create(Editor);
        errdefer allocator.destroy(self);
        const harness = try allocator.create(Harness);
        errdefer allocator.destroy(harness);
        harness.* = try harness_mod.openShared(allocator, 1280, 720);
        errdefer harness.deinit();
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var path: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(std.testing.io, &path);
        var project = try ops.Project.createWithOptions(allocator, path[0..length], template, "Camera", .{ .git = false });
        project.deinit();
        const session = try Session.open(allocator, std.testing.io, path[0..length]);
        errdefer session.deinit();
        try session.loadDefaultScene();
        self.* = .{ .tmp = tmp, .session = session, .scene = try ui_dump.Scene.create(allocator, harness, session), .harness = harness };
        try self.settle(5);
        return self;
    }

    fn close(self: *Editor) void {
        const harness = self.harness;
        self.scene.destroy();
        self.session.deinit();
        self.tmp.cleanup();
        allocator.destroy(self);
        harness.deinit();
        allocator.destroy(harness);
    }

    fn settle(self: *Editor, frames: usize) !void {
        for (0..frames) |_| {
            try self.harness.open();
            self.scene.draw();
            try self.harness.close();
        }
    }

    fn camera(self: *Editor) @TypeOf(self.scene.preview.scene.active_camera) {
        return self.scene.preview.scene.active_camera;
    }
};

test "Play switches the preview to the game's camera and Stop puts the editor's back" {
    const editor = try Editor.open("platformer");
    defer editor.close();
    try expectEqual(.editor, editor.camera());

    // The agent's `play` is the same op the bar's Play calls.
    try editor.session.ops().setPlayState(.playing);
    try editor.settle(2);
    try expectEqual(.game, editor.camera());

    try editor.session.ops().setPlayState(.paused);
    try editor.settle(2);
    try expectEqual(.game, editor.camera());

    try editor.session.ops().setPlayState(.stopped);
    try editor.settle(2);
    try expectEqual(.editor, editor.camera());
}

test "the person's choice of the editor's view while playing lasts until Stop, and the next Play shows the game again" {
    const editor = try Editor.open("platformer");
    defer editor.close();
    try editor.session.ops().setPlayState(.playing);
    try editor.settle(2);
    editor.scene.preview.scene.toggleCamera();
    try editor.settle(5);
    try expectEqual(.editor, editor.camera());

    try editor.session.ops().setPlayState(.stopped);
    try editor.settle(2);
    try expectEqual(.editor, editor.camera());
    try editor.session.ops().setPlayState(.playing);
    try editor.settle(2);
    try expectEqual(.game, editor.camera());
}

test "a scene with no camera of its own keeps the editor's view when it plays" {
    const editor = try Editor.open("empty");
    defer editor.close();
    // The empty template's camera, taken away.
    const camera_entity = editor.session.findEntityByName("Camera") orelse return error.TemplateChanged;
    try editor.session.ops().destroy(camera_entity);
    try editor.settle(2);
    try editor.session.ops().setPlayState(.playing);
    try editor.settle(2);
    try expectEqual(.editor, editor.camera());
}
