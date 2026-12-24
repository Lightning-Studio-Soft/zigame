//! **A window over the picture owns the pointer under it.** The agent and
//! model picker is a `ds.popover` that can hang over the game's picture, and
//! the preview read the mouse under it as its own: a wheel that scrolled the
//! picker's list also moved the scene's camera. These tests hang a popover
//! over the middle of the picture, in the whole shell (chat and preview), and
//! send the wheel there.
const std = @import("std");
const dvui = @import("dvui");
const ds = @import("dvui_ds");
const ops = @import("../ops/ops.zig");
const ui_dump = @import("ui_dump.zig");
const harness_mod = @import("pane_test_harness.zig");

const Harness = harness_mod.Harness;
const Session = ops.Session;
const allocator = std.testing.allocator;

/// The popover's tag.
const cover_tag = "test.popover-over-picture";

/// The shell over a new project, with a popover the test can hang over the
/// middle of the picture.
const Shell = struct {
    tmp: std.testing.TmpDir,
    session: *Session,
    scene: *ui_dump.Scene,
    harness: *Harness,
    /// Draw the popover.
    cover: bool = false,

    fn init(harness: *Harness) !*Shell {
        const self = try allocator.create(Shell);
        errdefer allocator.destroy(self);
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var path: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(std.testing.io, &path);
        var project = try ops.Project.createWithOptions(allocator, path[0..length], "platformer", "Cover", .{ .git = false });
        project.deinit();
        const session = try Session.open(allocator, std.testing.io, path[0..length]);
        errdefer session.deinit();
        try session.loadDefaultScene();
        self.* = .{
            .tmp = tmp,
            .session = session,
            .scene = try ui_dump.Scene.create(allocator, harness, session),
            .harness = harness,
        };
        return self;
    }

    fn deinit(self: *Shell) void {
        self.scene.destroy();
        self.session.deinit();
        self.tmp.cleanup();
        allocator.destroy(self);
    }

    pub fn draw(self: *Shell) void {
        self.scene.draw();
        if (!self.cover) return;
        // Drawn after the shell, as the picker is: the picture has already
        // read the frame's events when the popover draws.
        const middle = self.pictureCentre();
        const scale = dvui.windowNaturalScale();
        const anchor: dvui.Rect.Natural = .{ .x = middle.x / scale - 120, .y = middle.y / scale - 100, .w = 1, .h = 1 };
        var pop = ds.popover(@src()).anchor(anchor).width(240).maxHeight(200).tag(cover_tag).open();
        defer pop.deinit();
        for (0..8) |row| dvui.labelNoFmt(@src(), "A row of the list", .{}, .{ .id_extra = row });
    }

    fn settle(self: *Shell, frames: usize) !void {
        for (0..frames) |_| {
            try self.harness.open();
            self.draw();
            try self.harness.close();
        }
    }

    /// The middle of the picture, in physical pixels.
    fn pictureCentre(self: *Shell) dvui.Point.Physical {
        const rect = self.scene.preview.content_rect.?;
        return .{ .x = rect.x + rect.w / 2, .y = rect.y + rect.h / 2 };
    }

    /// One notch of the wheel over the middle of the picture.
    fn wheelOverPicture(self: *Shell) !void {
        const middle = self.pictureCentre();
        try self.harness.open();
        try self.harness.moveTo(middle.x, middle.y);
        try self.harness.wheel(dvui.scroll_speed);
        self.draw();
        try self.harness.close();
        try self.settle(1);
    }

    /// Where the popover was drawn last frame, read inside a frame (dvui
    /// keeps tags per window).
    fn coverShown(self: *Shell) !dvui.TagData {
        try self.harness.open();
        const found = dvui.tagGet(cover_tag);
        self.draw();
        try self.harness.close();
        return found orelse error.TagNotFound;
    }

    /// Where the scene's camera is and how it looks.
    fn camera(self: *Shell) [6]f32 {
        const fly = self.scene.preview.scene.editor_camera;
        return .{ fly.pos[0], fly.pos[1], fly.pos[2], fly.yaw, fly.pitch, fly.ortho_size };
    }
};

test "a wheel over a popover above the picture leaves the scene's camera where it was" {
    var harness = try harness_mod.openShared(allocator, 1280, 720);
    defer harness.deinit();
    const shell = try Shell.init(&harness);
    defer shell.deinit();
    try shell.settle(4);

    // With nothing over it, the wheel over the picture moves the camera: the
    // fixture's wheel does reach the scene.
    const bare = shell.camera();
    try shell.wheelOverPicture();
    try std.testing.expect(!std.mem.eql(f32, &bare, &shell.camera()));

    // A popover over the same point: the wheel is the popover's.
    shell.cover = true;
    try shell.settle(3);
    const shown = try shell.coverShown();
    try std.testing.expect(shown.visible and shown.rect.contains(shell.pictureCentre()));
    const covered = shell.camera();
    try shell.wheelOverPicture();
    try std.testing.expectEqualSlices(f32, &covered, &shell.camera());
}
