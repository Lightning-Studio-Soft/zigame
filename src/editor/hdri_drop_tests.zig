//! **A `.hdr` dropped on the picture becomes the sky** (docs/ASSETS.md →
//! "Dropping a file on the picture"), through the real preview pane at 100 %
//! and 175 %: the hover pill says so, the release goes through
//! `PreviewPane.dropFiles` — the one function the SDL drop and the gate share
//! — and the answer comes from the world, from git and from the picture's own
//! pixels.
//!
//! Written against the drop target that did not know `.hdr`: the pill said
//! "The engine reads .png .glb …", the release was refused with that sentence
//! in the strip, and the Environment kept its gradient.
const std = @import("std");
const dvui = @import("dvui");
const ds = @import("dvui_ds");
const harness_mod = @import("pane_test_harness.zig");
const preview_pane_mod = @import("preview_pane.zig");
const context_mod = @import("context.zig");
const ops_mod = @import("../ops/ops.zig");
const blocking_io = @import("../util/blocking_io.zig");
const components = @import("../components/mod.zig");
const hdr = @import("../image/hdr.zig");
const api = @import("../ops/api.zig");

const Session = ops_mod.Session;
const Project = ops_mod.Project;
const Harness = harness_mod.Harness;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

fn hasGit() bool {
    const result = std.process.run(allocator, std.testing.io, .{ .argv = &.{ "git", "--version" } }) catch return false;
    defer allocator.free(result.stdout);
    defer allocator.free(result.stderr);
    return result.term.success();
}

/// The sandbox (a gradient sky), the real preview pane over it, and a folder
/// outside the project holding the file to drop.
const Rig = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    source: []u8,
    session: *Session,
    preview: preview_pane_mod.PreviewPane,
    ctx: context_mod.Context,
    harness: *Harness,

    fn init(harness: *Harness) !Rig {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = try tmp.dir.realPath(std.testing.io, &buffer);
        const root = try std.fs.path.join(allocator, &.{ buffer[0..length], "game" });
        errdefer allocator.free(root);
        const source = try std.fs.path.join(allocator, &.{ buffer[0..length], "Evening.hdr" });
        errdefer allocator.free(source);
        // A 2:1 panorama: a warm orange band everywhere, so the whole top of
        // the picture turns orange when it becomes the sky.
        var rgb: [64 * 32 * 3]f32 = undefined;
        for (0..64 * 32) |index| @memcpy(rgb[index * 3 ..][0..3], &[3]f32{ 0.9, 0.35, 0.08 });
        const bytes = try hdr.encode(allocator, 64, 32, &rgb, .rle);
        defer allocator.free(bytes);
        try std.Io.Dir.cwd().writeFile(blocking_io.io(), .{ .sub_path = source, .data = bytes });

        var project = try Project.createWithOptions(allocator, root, "sandbox3d", "Sky", .{ .git = true });
        project.deinit();
        const session = try Session.open(allocator, blocking_io.io(), root);
        errdefer session.deinit();
        try session.loadDefaultScene();
        return .{
            .tmp = tmp,
            .root = root,
            .source = source,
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

    fn deinit(self: *Rig) void {
        self.preview.deinit();
        self.session.deinit();
        allocator.free(self.root);
        allocator.free(self.source);
        self.tmp.cleanup();
    }

    pub fn draw(self: *Rig) void {
        var root = ds.windowFrame(@src()).focused(true).draw();
        self.preview.draw(&self.ctx);
        root.deinit();
        self.session.tick(Session.fixed_dt);
        self.ctx.now += Session.fixed_dt;
    }

    fn settle(self: *Rig, count: usize) !void {
        for (0..count) |_| {
            try self.harness.open();
            self.draw();
            try self.harness.close();
        }
    }

    fn headSubject(self: *Rig) ![]u8 {
        const result = try std.process.run(allocator, std.testing.io, .{
            .argv = &.{ "git", "--git-dir=.git", "--work-tree=.", "log", "-1", "--format=%s" },
            .cwd = .{ .path = self.root },
        });
        defer allocator.free(result.stderr);
        defer allocator.free(result.stdout);
        return allocator.dupe(u8, std.mem.trim(u8, result.stdout, " \r\n"));
    }
};

test "a .hdr dropped on the picture becomes the sky, at 100 % and 175 %" {
    if (!hasGit()) return error.SkipZigTest;
    for ([_]f32{ 1, 1.75 }) |scale| {
        var harness = try harness_mod.openShared(allocator, 1600, 1100);
        defer harness.deinit();
        harness.scale = scale;
        var rig = try Rig.init(&harness);
        defer rig.deinit();
        try rig.settle(6);
        rig.session.setRenderer(rig.preview.scene.sessionRenderer());
        defer rig.session.setRenderer(null);

        const top: api.ProbeRequest = .{ .height = 36, .render_width = 640, .render_height = 360 };
        const before = try rig.session.ops().probePixels(top);

        // The hover says what the release will do.
        const picture = rig.preview.content_rect orelse return error.NoPicture;
        const where: dvui.Point.Physical = .{ .x = picture.x + picture.w * 0.5, .y = picture.y + picture.h * 0.3 };
        rig.preview.dropHover(&.{rig.source}, where);
        try rig.settle(2);
        try expectEqualStrings("Drop to make this the sky", rig.preview.dropHintText());
        try expect(rig.preview.drop_ok);

        // The release: the file lands in assets/skies and the scene's
        // Environment (the sandbox's own) wears it.
        rig.preview.dropFiles(&.{rig.source}, where);
        try rig.settle(4);
        try expect(rig.session.project.exists("assets/skies/Evening.hdr"));
        try expectEqual(@as(usize, 1), components.environment_mod.count(&rig.session.world));
        const environment = components.environment_mod.active(&rig.session.world).?;
        try expectEqual(components.EnvironmentSky.hdri, environment.sky);
        try expectEqualStrings("assets/skies/Evening.hdr", environment.getHdri());

        // One `edit:` checkpoint, the op's own.
        const subject = try rig.headSubject();
        defer allocator.free(subject);
        try expectEqualStrings("edit: Set the sky to Evening.hdr", subject);

        // The picture: the top of the frame is the orange panorama now, where
        // it was the blue gradient.
        const after = try rig.session.ops().probePixels(top);
        std.debug.print("hdri drop @{d}: top 10% before r {d:.2} b {d:.2}, after r {d:.2} b {d:.2}\n", .{ scale, before.red_mean, before.blue_mean, after.red_mean, after.blue_mean });
        try expect(before.blue_mean > before.red_mean);
        try expect(after.red_mean > after.blue_mean + 0.3);
    }
}
