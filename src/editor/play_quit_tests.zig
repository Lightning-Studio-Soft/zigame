//! **A game's Quit stops play in the editor**.
//!
//! A `quit_game` row (the title's or the win screen's Quit button) sets the
//! Session's `quit_requested`, which `zigame run` and a packaged game answer
//! by closing their window. The editor read it nowhere: a person clicked
//! Quit at the end of run 4's Fox Islands and nothing happened. In the editor
//! the game is the preview, so its Quit is Stop — the same Stop the bar's
//! button makes, putting the scene back — and the request is spent, so the
//! next Play does not stop at once.
const std = @import("std");
const ops = @import("../ops/ops.zig");
const ui_dump = @import("ui_dump.zig");
const harness_mod = @import("pane_test_harness.zig");

const Harness = harness_mod.Harness;
const Session = ops.Session;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

const Editor = struct {
    tmp: std.testing.TmpDir,
    session: *Session,
    scene: *ui_dump.Scene,
    harness: *Harness,

    fn open() !*Editor {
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
        var project = try ops.Project.createWithOptions(allocator, path[0..length], "platformer", "Quit", .{ .git = false });
        project.deinit();
        const session = try Session.open(allocator, std.testing.io, path[0..length]);
        errdefer session.deinit();
        try session.loadDefaultScene();
        self.* = .{ .tmp = tmp, .session = session, .scene = try ui_dump.Scene.create(allocator, harness, session), .harness = harness };
        try self.settle(3);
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
};

test "a game's Quit stops play in the editor, and the next Play plays" {
    const editor = try Editor.open();
    defer editor.close();
    try editor.session.ops().setPlayState(.playing);
    try editor.settle(2);

    // What a Quit button's `quit_game` row leaves behind
    // (`screen_editor_tests.zig` clicks one).
    editor.session.quit_requested = true;
    try editor.settle(2);
    try expectEqual(.stopped, editor.session.play_state);
    try expect(!editor.session.quit_requested);

    try editor.session.ops().setPlayState(.playing);
    try editor.settle(3);
    try expectEqual(.playing, editor.session.play_state);
}
