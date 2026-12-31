//! For the tests of a still whose work the graphics card refuses
//! (docs/RENDERING.md → "GPU errors"): what is made once and kept, a far crowd's
//! cards or a ground's pictures, has to be made again when it was refused. Not a
//! test file itself.
const std = @import("std");
const gpu_errors = @import("gpu_errors.zig");
const headless = @import("headless.zig");
const reference_picture = @import("reference_picture.zig");
const world_renderer = @import("world_renderer.zig");
const World = @import("../ecs/world.zig").World;
const WorldRenderer = world_renderer.WorldRenderer;

const allocator = std.testing.allocator;

pub const Scene = struct {
    device: *headless.HeadlessDevice,
    world: *const World,
    camera: world_renderer.EntityCamera,
    time: f32 = 0,
    /// The project its files are in.
    root: ?[]const u8 = null,
    width: u32 = 160,
    height: u32 = 100,

    /// Whichever piece of a still's work is refused, after a window's frame that got
    /// nothing at all, the still is as if nothing had been. One that is refused for good
    /// is an error, and the next one is whole.
    pub fn expectWhole(self: *const Scene) !void {
        defer gpu_errors.resetForTest();
        gpu_errors.refuseForTest(0, 0);
        var first = self.renderer();
        defer first.deinit();
        const good = try self.still(&first);
        defer allocator.free(good);
        for (0..gpu_errors.submitsForTest()) |submit| {
            errdefer std.debug.print("\nrefused: {d}\n", .{submit});
            var other = self.renderer();
            defer other.deinit();
            try self.ruinedFrame(&other);
            gpu_errors.refuseForTest(@intCast(submit), 1);
            try self.expectStill(&other, good);
        }
        var other = self.renderer();
        defer other.deinit();
        gpu_errors.refuseForTest(0, std.math.maxInt(u32));
        try std.testing.expectError(error.CardRefused, self.still(&other));
        gpu_errors.refuseForTest(0, 0);
        try self.expectStill(&other, good);
    }

    fn renderer(self: *const Scene) WorldRenderer {
        var made = WorldRenderer.init(allocator, self.device.device, self.device.queue);
        if (self.root) |folder| made.setAssetRoot(folder);
        return made;
    }

    fn still(self: *const Scene, through: *WorldRenderer) ![]u8 {
        return headless.renderToPixels(allocator, through, self.device.instance, self.world, self.camera.camera(), self.width, self.height, self.time, null);
    }

    fn expectStill(self: *const Scene, through: *WorldRenderer, good: []const u8) !void {
        const pixels = try self.still(through);
        defer allocator.free(pixels);
        try reference_picture.expectSame(good, pixels);
    }

    fn ruinedFrame(self: *const Scene, through: *WorldRenderer) !void {
        gpu_errors.refuseForTest(0, std.math.maxInt(u32));
        var target = try world_renderer.ColorTarget.create(self.device.device, self.width, self.height);
        defer target.deinit();
        try through.renderWithSettings(self.world, self.camera.camera(), &target, self.time, .{});
    }
};
