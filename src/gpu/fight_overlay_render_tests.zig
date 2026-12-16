//! **The Phase 24 gate's overlay screenshot** (docs/FIGHTING.md →
//! "Presentation"): the Afterimage example playing, a jab on its active
//! frames, `ops.screenshot` with the `hitboxes` debug-draw layer — the hurt
//! boxes (green) and the jab's hit box (red) are in the picture, and nothing
//! of them is there with the layer off. Measured on a real device through the
//! agent's door, read back from the PNG it wrote.
const std = @import("std");
const headless = @import("headless.zig");
const ops_mod = @import("../ops/ops.zig");
const api = @import("../ops/api.zig");
const project_mod = @import("../project/project.zig");
const png = @import("../image/png.zig");
const blocking_io = @import("../util/blocking_io.zig");
const builder = @import("../debug_draw/builder.zig");

const Session = ops_mod.Session;
const allocator = std.testing.allocator;
const expect = std.testing.expect;

const shot_width: u32 = 960;
const shot_height: u32 = 540;

/// Pixels close to `color` (0…1 channels) that are NOT close to it in `without`.
fn newPixelsNear(with_layer: png.Image, without: png.Image, color: [4]f32) usize {
    const target = [3]i32{ @intFromFloat(color[0] * 255), @intFromFloat(color[1] * 255), @intFromFloat(color[2] * 255) };
    var count: usize = 0;
    var index: usize = 0;
    while (index + 3 < with_layer.rgba.len) : (index += 4) {
        const near = struct {
            fn check(pixels: []const u8, at: usize, want: [3]i32) bool {
                for (0..3) |channel| {
                    if (@abs(@as(i32, pixels[at + channel]) - want[channel]) > 40) return false;
                }
                return true;
            }
        }.check;
        if (near(with_layer.rgba, index, target) and !near(without.rgba, index, target)) count += 1;
    }
    return count;
}

test "gate 24: the hitbox overlay shows the fighters' hurt boxes and a jab's hit box" {
    const device = try headless.sharedDevice();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const length = try tmp.dir.realPath(std.testing.io, &buffer);
    const root = try std.fs.path.join(allocator, &.{ buffer[0..length], "afterimage" });
    defer allocator.free(root);
    var project = try project_mod.Project.createWithOptions(allocator, root, "afterimage", "Afterimage", .{ .git = false });
    project.deinit();
    const session = try Session.open(allocator, blocking_io.io(), root);
    defer session.deinit();
    try session.loadDefaultScene();
    var renderer = try headless.SessionRenderer.initOn(allocator, device, root);
    defer renderer.deinit();
    session.setRenderer(renderer.renderer());
    defer session.setRenderer(null);

    const ops = session.ops();
    try ops.setPlayState(.playing);
    try ops.step(62); // past the round's intro
    try ops.injectInput(.{ .kind = .action, .name = "light", .phase = .press });
    try ops.step(5); // the jab's frame 5: its hit box is out

    const shots = [_]struct { path: []const u8, debug: api.DebugDraw }{
        .{ .path = ".zigame/screenshots/fight-overlay.png", .debug = .{ .hitboxes = true } },
        .{ .path = ".zigame/screenshots/fight-plain.png", .debug = .{} },
    };
    var images: [2]png.Image = undefined;
    for (shots, 0..) |shot, index| {
        try ops.screenshot(.{ .path = shot.path, .width = shot_width, .height = shot_height, .debug_draw = shot.debug });
        const bytes = try session.project.readFile(allocator, shot.path, 64 << 20);
        defer allocator.free(bytes);
        images[index] = try png.decode(allocator, bytes);
    }
    defer for (&images) |*image| image.deinit(allocator);

    const hurt = newPixelsNear(images[0], images[1], builder.fight_hurt_color);
    const hit = newPixelsNear(images[0], images[1], builder.fight_hit_color);
    const push = newPixelsNear(images[0], images[1], builder.fight_push_color);
    errdefer std.debug.print("overlay pixels: hurt {d}, hit {d}, push {d}\n", .{ hurt, hit, push });
    // Two fighters' hurt-box outlines (each over a metre tall on screen), the jab's box, the push boxes.
    try expect(hurt > 400);
    try expect(hit > 60);
    try expect(push > 100);
    // With the layer off, the picture carries none of it.
    try expect(newPixelsNear(images[1], images[0], builder.fight_hurt_color) < 20);
}
