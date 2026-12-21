//! The limb IK gate, drawn (docs/RENDERING.md → "Limb IK"): the climb of
//! `animation/climb_route.zig` rendered at six moments, from its first holds
//! to standing on the ledge, each once the limbs have settled. Each planted
//! hand, seen from its own side, is drawn green at the contact limb IK
//! planted it on. The strip marks every planted contact with a magenta dot;
//! `ZIGAME_CLIMB_PNG_DIR=<folder>` writes it there as `climb_strip.png` (and
//! `climb_strip_plain.png` without the dots) to look at. Needs a GPU (a
//! headless adapter).
const std = @import("std");
const headless = @import("headless.zig");
const world_renderer = @import("world_renderer.zig");
const components = @import("../components/mod.zig");
const math = @import("../math/vec.zig");
const route = @import("../animation/climb_route.zig");
const png = @import("../image/png.zig");
const blocking_io = @import("../util/blocking_io.zig");

const allocator = std.testing.allocator;
const frame_width: u32 = 320;
const frame_height: u32 = 400;
/// The route's moves before which a frame is drawn, once the limbs have
/// settled: the first holds, two steps up, the overhang, the hands on the
/// ledge, the feet over it, and standing on top.
const moments = [_]usize{ 7, 11, 15, 19, 25, route.route.len };

fn cameraFor(at: math.Vec) world_renderer.EntityCamera {
    const target = at + math.vec3(0, 1.0, 0.3);
    return world_renderer.EntityCamera.lookingAt(target + math.vec3(1.7, 0.6, -2.1), target);
}

/// Where a world point lands in a frame, in pixels.
fn project(view: world_renderer.EntityCamera, point: math.Vec) ?[2]i32 {
    const view_proj = math.mul(view.viewMatrix(), view.projectionMatrix(@as(f32, frame_width) / @as(f32, frame_height)));
    const clip = math.mul(math.vec4(point[0], point[1], point[2], 1), view_proj);
    if (!(clip[3] > 0)) return null;
    const x: i32 = @intFromFloat((clip[0] / clip[3] * 0.5 + 0.5) * @as(f32, frame_width));
    const y: i32 = @intFromFloat((0.5 - clip[1] / clip[3] * 0.5) * @as(f32, frame_height));
    return .{ x, y };
}

/// How far from the palm's centre a hand's green may be drawn: its fingers
/// (the palm itself is the body's colour) lie within a hand's length, about
/// 10 cm, some 30 pixels at the close camera's distance.
const hand_reach_pixels = 32;

/// Whether the hands' green is drawn within a hand's length of `pixel`.
fn handNear(pixels: []const u8, pixel: [2]i32) bool {
    var dy: i32 = -hand_reach_pixels;
    while (dy <= hand_reach_pixels) : (dy += 1) {
        var dx: i32 = -hand_reach_pixels;
        while (dx <= hand_reach_pixels) : (dx += 1) {
            if (dx * dx + dy * dy > hand_reach_pixels * hand_reach_pixels) continue;
            const x = pixel[0] + dx;
            const y = pixel[1] + dy;
            if (x < 0 or y < 0 or x >= frame_width or y >= frame_height) continue;
            const at = (@as(usize, @intCast(y)) * frame_width + @as(usize, @intCast(x))) * 4;
            const red: i32 = pixels[at];
            const green: i32 = pixels[at + 1];
            const blue: i32 = pixels[at + 2];
            if (green > red + 30 and green > blue + 30) return true;
        }
    }
    return false;
}

/// A magenta dot on each planted contact, for the strip; answers how many.
fn markContacts(run: *route.Climb, markers: *std.ArrayList(@import("../ecs/world.zig").Entity)) !usize {
    for (run.ik().list()) |*limb| {
        if (!limb.planted or !limb.has_contact) continue;
        const dot = try run.world.createEntity();
        try run.world.setComponent(dot, components.Transform, .{ .position = limb.contact, .scale = math.vec3(0.1, 0.1, 0.1) });
        var renderer = components.MeshRenderer{ .cast_shadows = false };
        renderer.setMesh("sphere");
        renderer.setMaterial("#ff20e0");
        try run.world.setComponent(dot, components.MeshRenderer, renderer);
        try markers.append(allocator, dot);
    }
    return markers.items.len;
}

test "limb IK gate, drawn: six moments of the climb, each planted hand drawn on its hold, the contacts marked in a strip" {
    const device = try headless.sharedDevice();
    var run: route.Climb = undefined;
    try run.init(allocator);
    defer run.deinit();
    var renderer = world_renderer.WorldRenderer.init(allocator, device.device, device.queue);
    defer renderer.deinit();
    renderer.setAssetRoot(run.project.root());

    const strip_width = frame_width * moments.len;
    const strip = try allocator.alloc(u8, strip_width * frame_height * 4);
    defer allocator.free(strip);
    const plain_strip = try allocator.alloc(u8, strip_width * frame_height * 4);
    defer allocator.free(plain_strip);
    // Every hand close-up, side by side: two hands at each moment at most.
    const hand_slots = 2 * moments.len;
    const hands_strip = try allocator.alloc(u8, frame_width * hand_slots * frame_height * 4);
    defer allocator.free(hands_strip);
    @memset(hands_strip, 0);
    var hands_checked: usize = 0;
    var hands_missed: usize = 0;
    for (moments, 0..) |moment, index| {
        while (run.driver.move < moment and run.frames < 60 * 60) run.step();
        run.settle();
        const at = run.world.getComponent(run.climber, components.Transform).?.position;
        const view = cameraFor(at);
        const plain = try headless.renderToPixels(allocator, &renderer, device.instance, &run.world, view.camera(), frame_width, frame_height, 0, null);
        defer allocator.free(plain);
        for (run.ik().list()[0..2]) |*hand| {
            if (!hand.planted or !hand.has_contact) continue;
            // From the hand's own side, behind and above: no body between.
            const side: f32 = if (hand.contact[0] >= at[0]) 1 else -1;
            const close = world_renderer.EntityCamera.lookingAt(hand.contact + math.vec3(side * 0.9, 0.6, -1.2), hand.contact);
            const seen = try headless.renderToPixels(allocator, &renderer, device.instance, &run.world, close.camera(), frame_width, frame_height, 0, null);
            defer allocator.free(seen);
            const slot = hands_checked + hands_missed;
            for (0..frame_height) |row| {
                @memcpy(hands_strip[(row * frame_width * hand_slots + slot * frame_width) * 4 ..][0 .. frame_width * 4], seen[row * frame_width * 4 ..][0 .. frame_width * 4]);
            }
            const pixel = project(close, hand.contact) orelse continue;
            if (!handNear(seen, pixel)) {
                std.debug.print("moment {d}: no hand drawn at the {s}'s contact ({d}, {d})\n", .{ index, hand.getName(), pixel[0], pixel[1] });
                var name_buffer: [64]u8 = undefined;
                keep(std.fmt.bufPrint(&name_buffer, "climb_miss_{d}_{s}", .{ index, hand.getName() }) catch "climb_miss", seen, frame_width, frame_height);
                hands_missed += 1;
                continue;
            }
            hands_checked += 1;
        }
        var markers: std.ArrayList(@import("../ecs/world.zig").Entity) = .empty;
        defer markers.deinit(allocator);
        _ = try markContacts(&run, &markers);
        const marked = try headless.renderToPixels(allocator, &renderer, device.instance, &run.world, view.camera(), frame_width, frame_height, 0, null);
        defer allocator.free(marked);
        for (markers.items) |dot| run.world.destroyEntity(dot);
        for (0..frame_height) |row| {
            const from = marked[row * frame_width * 4 ..][0 .. frame_width * 4];
            @memcpy(strip[(row * strip_width + index * frame_width) * 4 ..][0 .. frame_width * 4], from);
            @memcpy(plain_strip[(row * strip_width + index * frame_width) * 4 ..][0 .. frame_width * 4], plain[row * frame_width * 4 ..][0 .. frame_width * 4]);
        }
    }
    keep("climb_strip", strip, strip_width, frame_height);
    keep("climb_strip_plain", plain_strip, strip_width, frame_height);
    keep("climb_hands", hands_strip, frame_width * hand_slots, frame_height);
    // Every planted hand drawn on its hold, in most of the moments.
    try std.testing.expectEqual(@as(usize, 0), hands_missed);
    try std.testing.expect(hands_checked >= 6);
}

/// With `ZIGAME_CLIMB_PNG_DIR` set, the strip is written there to look at.
fn keep(name: []const u8, rgba: []u8, width: u32, height: u32) void {
    const folder = std.c.getenv("ZIGAME_CLIMB_PNG_DIR") orelse return;
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path = std.fmt.bufPrint(&path_buffer, "{s}/{s}.png", .{ std.mem.span(folder), name }) catch return;
    for (0..rgba.len / 4) |pixel| rgba[pixel * 4 + 3] = 255;
    const encoded = png.encodeRgba(allocator, width, height, rgba) catch return;
    defer allocator.free(encoded);
    std.Io.Dir.cwd().writeFile(blocking_io.io(), .{ .sub_path = path, .data = encoded }) catch return;
    std.debug.print("wrote {s}\n", .{path});
}
