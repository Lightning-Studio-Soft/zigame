//! What turns to the camera stands for a ball (docs/EFFECTS.md -> "Lit
//! smoke"): here it is a real one. Among crates, walls, stairs and posts each
//! pixel is held against a ray through that ball and those blocks: nothing is
//! lit where a block is before the ball, all is where the blocks are behind its
//! middle, and what hides the middle hides it as it hides anything flat.
const std = @import("std");
const Studio = @import("effects_studio.zig").Studio;
const look_at = @import("../effects/look_at.zig");
const math = @import("../math/vec.zig");
const euler = @import("../math/euler.zig");
const Transform = @import("../math/transform.zig").Transform;
const EntityCamera = @import("world_camera.zig").EntityCamera;
const components = @import("../components/mod.zig");

const testing = std.testing;
const allocator = testing.allocator;

const wide = 480;
const high = 300;
const pixels_each = wide * high;

const Block = struct {
    round: bool = false,
    at: [3]f32,
    size: [3]f32,
    /// Degrees about X, Y and Z.
    turned: [3]f32 = .{ 0, 0, 0 },
};

const Scene = struct {
    name: []const u8,
    blocks: []const Block,
    eye: [3]f32,
    toward: [3]f32,
    place: [3]f32,
    /// Across, metres.
    size: f32,
    flat: bool = false,
};

const floor: Block = .{ .at = .{ 0, -0.25, 0 }, .size = .{ 40, 0.5, 40 } };
const door = [_]Block{ floor, .{ .at = .{ -2.5, 1.3, 0 }, .size = .{ 4, 2.6, 0.2 } }, .{ .at = .{ 2.5, 1.3, 0 }, .size = .{ 4, 2.6, 0.2 } }, .{ .at = .{ 0, 2.35, 0 }, .size = .{ 1, 0.5, 0.2 } } };
const stairs = blk: {
    var steps: [6]Block = undefined;
    for (&steps, 0..) |*step, index| {
        const number: f32 = @floatFromInt(index);
        step.* = .{ .at = .{ 0, 0.1 * (number + 1), -0.3 * number - 2 }, .size = .{ 3, 0.2 * (number + 1), 4 } };
    }
    break :blk [_]Block{floor} ++ steps;
};
const fence = blk: {
    var bars: [21]Block = undefined;
    for (&bars, 0..) |*bar, index| bar.* = .{ .at = .{ (@as(f32, @floatFromInt(index)) - 10) * 0.3, 0.6, 0 }, .size = .{ 0.05, 1.2, 0.05 } };
    break :blk [_]Block{floor} ++ bars ++ [_]Block{.{ .at = .{ 0, 1.2, 0 }, .size = .{ 8, 0.06, 0.06 } }};
};

const scenes = [_]Scene{
    // Their middles are hidden, and they come out before what hides them.
    .{ .name = "low-wall", .blocks = &.{ floor, .{ .at = .{ 0, 0.6, 0 }, .size = .{ 8, 1.2, 0.2 } } }, .eye = .{ 0, 1.7, 4 }, .toward = .{ 0, 0.6, 0 }, .place = .{ 0, 0.5, -0.8 }, .size = 3 },
    .{ .name = "low-crate", .blocks = &.{ floor, .{ .at = .{ 0, 0.5, 0 }, .size = .{ 1.6, 1, 1 } } }, .eye = .{ 0, 1.7, 3.2 }, .toward = .{ 0, 0.6, 0 }, .place = .{ 0, 0.3, -1.4 }, .size = 2.4 },
    // Half in the floor, and deeper.
    .{ .name = "sunk", .blocks = &.{floor}, .eye = .{ 0, 1.7, 4 }, .toward = .{ 0, 0.4, 0 }, .place = .{ 0, -0.3, 0 }, .size = 3 },
    .{ .name = "floor", .blocks = &.{floor}, .eye = .{ 0, 1.6, 4 }, .toward = .{ 0, 0.4, 0 }, .place = .{ 0, 0.3, 0 }, .size = 2 },
    .{ .name = "crate", .blocks = &.{ floor, .{ .at = .{ 0, 0.5, 0 }, .size = .{ 1.6, 1, 1 } } }, .eye = .{ 0, 2.2, 3.2 }, .toward = .{ 0, 1, 0 }, .place = .{ 0, 1.3, -1.7 }, .size = 2 },
    .{ .name = "table", .blocks = &.{ floor, .{ .at = .{ 0, 0.75, 0 }, .size = .{ 2, 0.06, 1.2 } } }, .eye = .{ 0, 1.7, 2.6 }, .toward = .{ 0, 0.8, 0 }, .place = .{ 0, 1.1, -1.8 }, .size = 2 },
    // A room whose front is open above a counter, and one stands close to it.
    .{ .name = "counter", .blocks = &.{ floor, .{ .at = .{ 0, 0.5, 0 }, .size = .{ 6, 1, 0.8 } } }, .eye = .{ 0, 1.6, 1.3 }, .toward = .{ 0, 1, -0.6 }, .place = .{ 0, 1.2, -2.2 }, .size = 3.2 },
    .{ .name = "corner", .blocks = &.{ floor, .{ .at = .{ -1.41, 0.45, -1.41 }, .size = .{ 4, 0.9, 0.2 }, .turned = .{ 0, 45, 0 } }, .{ .at = .{ 1.41, 0.45, -1.41 }, .size = .{ 4, 0.9, 0.2 }, .turned = .{ 0, -45, 0 } } }, .eye = .{ 0, 2, 4 }, .toward = .{ 0, 0.5, 0 }, .place = .{ 0, 0.6, -0.9 }, .size = 4 },
    .{ .name = "house-corner", .blocks = &.{ floor, .{ .at = .{ -1.41, 0.45, -1.41 }, .size = .{ 4, 0.9, 0.2 }, .turned = .{ 0, -45, 0 } }, .{ .at = .{ 1.41, 0.45, -1.41 }, .size = .{ 4, 0.9, 0.2 }, .turned = .{ 0, 45, 0 } } }, .eye = .{ 1.2, 2, 4 }, .toward = .{ 0, 0.5, 0 }, .place = .{ -0.4, 0.7, -1.2 }, .size = 4 },
    .{ .name = "ramp", .blocks = &.{ floor, .{ .at = .{ 0, 0.2, -0.3 }, .size = .{ 6, 0.8, 1.5 }, .turned = .{ 38, 0, 0 } } }, .eye = .{ 0, 1.7, 5 }, .toward = .{ 0, 0.5, 0 }, .place = .{ 0, 0.5, -1.4 }, .size = 4 },
    .{ .name = "leaning", .blocks = &.{ floor, .{ .at = .{ 0, 0.5, 0 }, .size = .{ 5, 1.6, 0.2 }, .turned = .{ -35, 0, 0 } } }, .eye = .{ 0, 1.8, 4.5 }, .toward = .{ 0, 0.6, 0 }, .place = .{ 0, 0.8, -1.2 }, .size = 3.6 },
    .{ .name = "stairs", .blocks = &stairs, .eye = .{ 0, 1.9, 4 }, .toward = .{ 0, 0.7, 0 }, .place = .{ 0, 1.5, -2.2 }, .size = 3 },
    .{ .name = "fence", .blocks = &fence, .eye = .{ 0, 1.7, 3.5 }, .toward = .{ 0, 0.6, 0 }, .place = .{ 0, 0.5, -0.8 }, .size = 3 },
    .{ .name = "door", .blocks = &door, .eye = .{ 0.4, 1.7, 5 }, .toward = .{ 0, 1, 0 }, .place = .{ 0, 0.6, -0.8 }, .size = 4 },
    .{ .name = "door-aside", .blocks = &door, .eye = .{ 2.4, 1.7, 5 }, .toward = .{ 0, 1, 0 }, .place = .{ -0.5, 0.6, -0.8 }, .size = 4 },
    .{ .name = "pillar", .blocks = &.{ floor, .{ .at = .{ 0.4, 1, 0 }, .size = .{ 0.7, 2, 0.7 } } }, .eye = .{ 0, 1.7, 4 }, .toward = .{ 0, 0.8, 0 }, .place = .{ 0, 0.5, -1 }, .size = 3.4 },
    .{ .name = "boulder", .blocks = &.{ floor, .{ .round = true, .at = .{ 0, 1, 0 }, .size = .{ 1.6, 1.6, 1.6 } } }, .eye = .{ 0, 1.9, 4 }, .toward = .{ 0, 1, 0 }, .place = .{ 0.3, 1.4, -2 }, .size = 3 },
    .{ .name = "wall-end", .blocks = &.{ floor, .{ .at = .{ -3, 0.5, 0 }, .size = .{ 4, 1, 0.2 } } }, .eye = .{ 1.5, 1.6, 4 }, .toward = .{ 1.2, 0.8, 0 }, .place = .{ -2, 0.6, -1 }, .size = 4 },
    .{ .name = "no-perspective", .blocks = &.{ floor, .{ .at = .{ 0, 0.5, 0 }, .size = .{ 1.6, 1, 1 } } }, .eye = .{ 0, 3, 5 }, .toward = .{ 0, 1, 0 }, .place = .{ 0, 1.3, -1.7 }, .size = 2, .flat = true },
};

fn cameraOf(scene: *const Scene, aside: f32) EntityCamera {
    var camera: EntityCamera = .lookingAt(math.vec3(scene.eye[0] + aside, scene.eye[1], scene.eye[2]), math.vec3(scene.toward[0] + aside, scene.toward[1], scene.toward[2]));
    if (scene.flat) {
        camera.mode = .orthographic;
        camera.ortho_size = 2;
    }
    return camera;
}

fn build(studio: *Studio, scene: *const Scene) !void {
    try studio.world.setComponent(studio.sun, components.LightComponent, .{ .kind = .directional, .intensity = 0.3, .color = .{ 0.55, 0.7, 1, 1 } });
    try studio.world.setComponent(studio.camera, components.PostProcess, .{});
    for (scene.blocks) |*block| {
        const entity = try studio.world.createNamedEntity("Block");
        try studio.world.setComponent(entity, Transform, .{ .position = math.vec3(block.at[0], block.at[1], block.at[2]), .rotation = euler.quatFromDegrees(block.turned), .scale = math.vec3(block.size[0], block.size[1], block.size[2]) });
        var mesh: components.MeshRenderer = .{};
        mesh.setMesh(if (block.round) "sphere" else "cube");
        mesh.setMaterial("#8a8680");
        try studio.world.setComponent(entity, components.MeshRenderer, mesh);
    }
    studio.eye = cameraOf(scene, 0);
}

const Kind = enum { glow, puff, beam };

/// A beam lies along x, so far to either side of its place, half as wide as a
/// glow there.
const along = 1.5;

fn radiusOf(scene: *const Scene, kind: Kind) f32 {
    return if (kind == .beam) scene.size / 4 else scene.size / 2;
}

/// One ball of light, three puffs on one another or a beam, `hard`: cut by the
/// picture's depth.
fn play(studio: *Studio, scene: *const Scene, kind: Kind, hard: bool) !void {
    const soft = if (hard) ", \"soft\": 0" else "";
    var text: [512]u8 = undefined;
    try studio.put("one", switch (kind) {
        .glow => try std.fmt.bufPrint(&text, "{{\"length\": 9, \"emitters\": [{{\"name\": \"one\", \"burst\": 1, \"life\": 9, \"speed\": 0, \"size\": {d}, \"sprite\": \"soft\", \"color\": \"#ff8040\", \"glow\": 1, \"blend\": \"additive\"{s}}}]}}", .{ scene.size, soft }),
        .puff => try std.fmt.bufPrint(&text, "{{\"length\": 9, \"emitters\": [{{\"name\": \"one\", \"burst\": 3, \"life\": 9, \"speed\": 0, \"size\": {d}, \"sprite\": \"soft\", \"color\": \"#ffffff\"{s}}}]}}", .{ scene.size, soft }),
        .beam => try std.fmt.bufPrint(&text, "{{\"length\": 9, \"beams\": [{{\"name\": \"one\", \"toward\": \"place\", \"from\": [{d}, 0, 0], \"to\": [{d}, 0, 0], \"width\": {d}, \"color\": \"#40ff60\", \"glow\": 1{s}}}]}}", .{ -along, along, scene.size / 2, soft }),
    });
    studio.system.clear();
    _ = try studio.play(&.{ .name = "one", .seed = 3, .place = .{ .position = scene.place } });
    studio.run(6);
}

const Ray = struct { start: math.Vec, way: math.Vec };

fn rayAt(camera: *const EntityCamera, column: f32, row: f32) Ray {
    const ahead = math.normalize3(camera.forward);
    const right = math.normalize3(math.cross3(ahead, camera.up));
    const up = math.cross3(right, ahead);
    const across = (column / wide * 2 - 1) * wide / high;
    const above = 1 - row / high * 2;
    if (camera.mode == .orthographic) return .{ .start = camera.pos + right * math.splat3(across * camera.ortho_size) + up * math.splat3(above * camera.ortho_size), .way = ahead };
    const reach = @tan(camera.fov_y / 2);
    return .{ .start = camera.pos, .way = math.normalize3(ahead + right * math.splat3(across * reach) + up * math.splat3(above * reach)) };
}

/// Where a ray goes into something and how far it is to halfway through it.
const Way = struct { front: f32, half: f32 };

fn through(ray: Ray, middle: math.Vec, radius: f32) ?Way {
    const to_middle = middle - ray.start;
    const near = math.dot3(to_middle, ray.way)[0];
    const beside = to_middle - ray.way * math.splat3(near);
    const left = radius * radius - math.dot3(beside, beside)[0];
    return if (left <= 0) null else .{ .front = near - @sqrt(left), .half = near };
}

/// The same for a rod along x that goes on without end: what is drawn of it
/// ends by itself.
fn throughRod(ray: Ray, middle: math.Vec, radius: f32) ?Way {
    const from: [4]f32 = ray.start - middle;
    const way: [4]f32 = ray.way;
    const square = way[1] * way[1] + way[2] * way[2];
    const mixed = from[1] * way[1] + from[2] * way[2];
    const left = mixed * mixed - square * (from[1] * from[1] + from[2] * from[2] - radius * radius);
    return if (left <= 0) null else .{ .front = (-mixed - @sqrt(left)) / square, .half = -mixed / square };
}

fn throughPart(ray: Ray, scene: *const Scene, kind: Kind) ?Way {
    const middle = math.vec3(scene.place[0], scene.place[1], scene.place[2]);
    return if (kind == .beam) throughRod(ray, middle, radiusOf(scene, kind)) else through(ray, middle, radiusOf(scene, kind));
}

const Seen = struct { far: f32 = 1e6, block: usize = 1000 };

/// How far off the first block on the way of `ray` is, and which.
fn seen(scene: *const Scene, ray: Ray) Seen {
    var nearest: Seen = .{};
    for (scene.blocks, 0..) |*block, index| {
        const middle = math.vec3(block.at[0], block.at[1], block.at[2]);
        if (block.round) {
            const hit = through(ray, middle, block.size[0] / 2) orelse continue;
            if (hit.front > 0 and hit.front < nearest.far) nearest = .{ .far = hit.front, .block = index };
            continue;
        }
        const turned = euler.quatFromDegrees(block.turned);
        const back: math.Quat = .{ -turned[0], -turned[1], -turned[2], turned[3] };
        const start: [4]f32 = math.rotate(back, ray.start - middle);
        const way: [4]f32 = math.rotate(back, ray.way);
        var in: f32 = -1e6;
        var out: f32 = 1e6;
        for (0..3) |axis| {
            const step = if (@abs(way[axis]) < 1e-9) 1e-9 else way[axis];
            const one = (-block.size[axis] / 2 - start[axis]) / step;
            const other = (block.size[axis] / 2 - start[axis]) / step;
            in = @max(in, @min(one, other));
            out = @min(out, @max(one, other));
        }
        if (in < out and in > 0 and in < nearest.far) nearest = .{ .far = in, .block = index };
    }
    return nearest;
}

/// What each pixel of the picture shows.
fn seenByAll(scene: *const Scene, camera: *const EntityCamera) ![]Seen {
    const all = try allocator.alloc(Seen, pixels_each);
    for (all, 0..) |*one, pixel| one.* = seen(scene, rayAtPixel(camera, pixel));
    return all;
}

fn rayAtPixel(camera: *const EntityCamera, pixel: usize) Ray {
    return rayAt(camera, @as(f32, @floatFromInt(pixel % wide)) + 0.5, @as(f32, @floatFromInt(pixel / wide)) + 0.5);
}

/// Whether something else is seen `steps` pixels beside it: a pixel on the edge
/// of a block is half of each.
fn onEdge(there: []const Seen, pixel: usize, steps: usize) bool {
    const column = pixel % wide;
    const row = pixel / wide;
    const own = there[pixel];
    for ([_]usize{ row -| steps, @min(row + steps, high - 1) }) |other_row| for ([_]usize{ column -| steps, @min(column + steps, wide - 1) }) |other_column| {
        const beside = there[other_row * wide + other_column];
        if (beside.block != own.block or @abs(beside.far - own.far) > 0.25) return true;
    };
    return false;
}

/// How much of its middle one sees, or of all of its axis: 0, 1, or null for
/// some of it.
fn middleSeen(scene: *const Scene, camera: *const EntityCamera, kind: Kind) ?f32 {
    const ahead = math.normalize3(camera.forward);
    const right = math.normalize3(math.cross3(ahead, camera.up));
    const up = math.cross3(right, ahead);
    const middle = math.vec3(scene.place[0], scene.place[1], scene.place[2]);
    var free: usize = 0;
    for (0..64) |look| {
        const turn = @as(f32, @floatFromInt(look)) * 0.7853982;
        const out = radiusOf(scene, kind) * 0.36 * @as(f32, @floatFromInt(look / 8)) / 7;
        const beside: f32 = if (kind == .beam) (@as(f32, @floatFromInt(look * 5 % 64)) / 63 * 2 - 1) * along else 0;
        const spot = middle + math.vec3(beside, 0, 0) + right * math.splat3(@cos(turn) * out) + up * math.splat3(@sin(turn) * out);
        const away = if (camera.mode == .orthographic) math.dot3(spot - camera.pos, ahead)[0] else math.length3(spot - camera.pos)[0];
        const ray: Ray = if (camera.mode == .orthographic) .{ .start = spot - ahead * math.splat3(away), .way = ahead } else .{ .start = camera.pos, .way = math.normalize3(spot - camera.pos) };
        free += @intFromBool(seen(scene, ray).far >= away);
    }
    return if (free == 0) 0 else if (free == 64) 1 else null;
}

fn differenceAt(pixels: []const u8, other: []const u8, pixel: usize) i32 {
    var most: i32 = 0;
    for (pixels[pixel * 4 ..][0..3], other[pixel * 4 ..][0..3]) |one, was| most = @max(most, @as(i32, @intCast(@abs(@as(i32, one) - was))));
    return most;
}

fn pictureOf(studio: *Studio, scene: *const Scene, kind: Kind, hard: bool) ![]u8 {
    try play(studio, scene, kind, hard);
    return studio.picture(wide, high);
}

test "effects: a glow, a puff and a beam are seen before nothing their ball or rod does not reach, and whole before what is behind its middle" {
    var bad: usize = 0;
    var hidden: usize = 0;
    var whole: usize = 0;
    for (&scenes) |*scene| {
        var studio = try Studio.init(.none);
        defer studio.deinit();
        try build(&studio, scene);
        const camera = cameraOf(scene, 0);
        const empty = try studio.picture(wide, high);
        defer allocator.free(empty);
        const all_there = try seenByAll(scene, &camera);
        defer allocator.free(all_there);
        for (std.enums.values(Kind)) |kind| for ([_]bool{ false, true }) |half| {
            const share = middleSeen(scene, &camera, kind);
            studio.renderer.effect_draw.halving = if (half) .always else .never;
            const own = try pictureOf(&studio, scene, kind, false);
            defer allocator.free(own);
            const hard = try pictureOf(&studio, scene, kind, true);
            defer allocator.free(hard);
            var name: [64]u8 = undefined;
            look_at.save(allocator, try std.fmt.bufPrint(&name, "ball-{s}-{t}{s}", .{ scene.name, kind, if (half) "-half" else "" }), own, wide, high);
            // Lit before what hides it, or before what hides its middle and is
            // dark where it is cut hard; and dark where it should be whole.
            var over: [2]usize = @splat(0);
            var worst: i32 = 0;
            var missing: usize = 0;
            var held: usize = 0;
            for (all_there, 0..) |there, pixel| {
                if (onEdge(all_there, pixel, if (half) 3 else 2)) continue;
                held += 1;
                const is = differenceAt(own, empty, pixel);
                const was = differenceAt(hard, empty, pixel);
                if (is == 0 and was == 0) continue;
                const ball = throughPart(rayAtPixel(&camera, pixel), scene, kind);
                if (is > 3 and (ball == null or there.far < ball.?.front - 0.03 * scene.size)) {
                    over[0] += 1;
                    worst = @max(worst, is);
                }
                if (is > 0 and was == 0 and share == 0) {
                    over[1] += 1;
                    worst = @max(worst, is);
                }
                if (share != 1 or ball == null) continue;
                if (there.far > ball.?.half and 2 * is < was) missing += 1;
            }
            try testing.expect(held > pixels_each / 2);
            hidden += @intFromBool(share == 0);
            whole += @intFromBool(share == 1);
            if (over[0] + over[1] + missing == 0) continue;
            std.debug.print("{s}, {t}{s}, middle {?d}: {d} pixels lit before what the ball does not reach, {d} before what hides its middle (by up to {d}), {d} dark that should not be\n", .{ scene.name, kind, if (half) " at half the resolution" else "", share, over[0], over[1], worst, missing });
            bad += 1;
        };
    }
    errdefer std.debug.print("{d} whose middle is hidden, {d} where all of it is seen\n", .{ hidden, whole });
    try testing.expectEqual(@as(usize, 0), bad);
    try testing.expect(hidden >= 10 and whole >= 30);
}

test "effects: no piece of a glow jumps while the camera moves slowly past what hides some of it" {
    // Of the scenes above those where an edge passes before the middle.
    const passed = [_][]const u8{ "fence", "door", "door-aside", "pillar", "boulder", "wall-end", "house-corner" };
    const across = 320;
    const down = 200;
    var bad: usize = 0;
    var tried: usize = 0;
    for (&scenes) |*scene| {
        for (passed) |name| {
            if (std.mem.eql(u8, name, scene.name)) break;
        } else continue;
        tried += 1;
        var studio = try Studio.init(.none);
        defer studio.deinit();
        try build(&studio, scene);
        var most: [2]usize = @splat(0);
        for (&most, [_]bool{ false, true }) |*jump, hard| {
            try play(&studio, scene, .glow, hard);
            var last: ?[]u8 = null;
            defer if (last) |pixels| allocator.free(pixels);
            for (0..28) |step| {
                // Half a centimetre a picture: a slow walk is three times as fast.
                studio.eye = cameraOf(scene, 0.005 * @as(f32, @floatFromInt(step)));
                const now = try studio.picture(across, down);
                if (last) |was| {
                    var changed: usize = 0;
                    for (0..across * down) |pixel| changed += @intFromBool(differenceAt(now, was, pixel) > 24);
                    jump.* = @max(jump.*, changed);
                    allocator.free(was);
                }
                last = now;
            }
        }
        if (most[0] <= most[1] + across * down / 1000) continue;
        std.debug.print("{s}: {d} pixels change by a tenth from one picture to the next, {d} where it is cut hard\n", .{ scene.name, most[0], most[1] });
        bad += 1;
    }
    try testing.expectEqual(passed.len, tried);
    try testing.expectEqual(@as(usize, 0), bad);
}

const Sort = struct { name: []const u8, part: []const u8 };
const edges = [_][]const u8{ "left", "right", "top", "bottom" };

/// How many of `sorts`, each played at the four `places`, one over each edge of
/// the picture, are not there as they are in the middle of a larger one: by more
/// than the first of `limits`, or than the second at half the resolution. Only
/// what is nearer than `deep` pixels to an edge is held; at least `least` pixels of
/// each are seen.
fn otherOverEdges(studio: *Studio, scene: *const Scene, sorts: []const Sort, places: *const [4][3]f32, limits: [2]i32, deep: usize, least: usize) !usize {
    const more = 32;
    var bad: usize = 0;
    for ([_][2]u32{ .{ 128, 96 }, .{ 129, 97 }, .{ 131, 98 } }) |size| for (sorts) |*sort| for ([_]bool{ false, true }) |half| {
        studio.renderer.effect_draw.halving = if (half) .always else .never;
        var text: [900]u8 = undefined;
        try studio.put("one", try std.fmt.bufPrint(&text, "{{\"length\": 9, {s}}}", .{sort.part}));
        for (places, edges) |place, edge| {
            studio.system.clear();
            _ = try studio.play(&.{ .name = "one", .seed = 3, .place = .{ .position = place } });
            studio.run(6);
            studio.eye = cameraOf(scene, 0);
            const reach = @tan(studio.eye.fov_y / 2);
            const small = try studio.picture(size[0], size[1]);
            defer allocator.free(small);
            // The same pixels, with sixteen more on every side.
            studio.eye.fov_y = 2 * std.math.atan(reach * @as(f32, @floatFromInt(size[1] + more)) / @as(f32, @floatFromInt(size[1])));
            const large = try studio.picture(size[0] + more, size[1] + more);
            defer allocator.free(large);
            // And without it: the block's shade is not to the last bit the same.
            studio.system.clear();
            const large_empty = try studio.picture(size[0] + more, size[1] + more);
            defer allocator.free(large_empty);
            studio.eye = cameraOf(scene, 0);
            const small_empty = try studio.picture(size[0], size[1]);
            defer allocator.free(small_empty);
            var most: i32 = 0;
            var lit: usize = 0;
            var at: [2]usize = .{ 0, 0 };
            for (0..size[1]) |row| for (0..size[0]) |column| {
                const pixel = (row * size[0] + column) * 4;
                const there = ((row + more / 2) * (size[0] + more) + column + more / 2) * 4;
                var beneath: i32 = 0;
                for (small_empty[pixel..][0..3], large_empty[there..][0..3]) |one, two| beneath = @max(beneath, @as(i32, @intCast(@abs(@as(i32, one) - two))));
                lit += @intFromBool(differenceAt(small, small_empty, row * size[0] + column) > 24);
                // (Farther in, where the block meets the floor, the last bit of a
                // depth says which of four pixels the small picture takes.)
                if (@min(column, row, size[0] - 1 - column, size[1] - 1 - row) >= deep) continue;
                for (small[pixel..][0..3], large[there..][0..3]) |one, two| {
                    const apart: i32 = @as(i32, @intCast(@abs(@as(i32, one) - two))) - beneath;
                    if (apart > most) {
                        most = apart;
                        at = .{ column, row };
                    }
                }
            };
            // (It is there, over the edge.)
            if (lit < least) std.debug.print("a {s} over the {s} edge lights {d} pixels\n", .{ sort.name, edge, lit });
            try testing.expect(lit >= least);
            if (most <= limits[@intFromBool(half)]) continue;
            var name: [64]u8 = undefined;
            look_at.save(allocator, try std.fmt.bufPrint(&name, "edge-{s}-{s}-{d}{s}", .{ sort.name, edge, size[0], if (half) "-half" else "" }), small, size[0], size[1]);
            std.debug.print("a {s} over the {s} edge of {d}x{d}{s}: other by {d} at {d}, {d}\n", .{ sort.name, edge, size[0], size[1], if (half) " at half the resolution" else "", most, at[0], at[1] });
            bad += 1;
        }
    };
    return bad;
}

test "effects: what goes over an edge of the picture is there as it is in the middle of a larger one" {
    var studio = try Studio.init(.none);
    defer studio.deinit();
    // One looks down at a floor that fills the picture, and at a wall.
    const scene: Scene = .{ .name = "edges", .blocks = &.{ floor, .{ .at = .{ 0.4, 0.4, -0.6 }, .size = .{ 0.8, 0.8, 0.3 }, .turned = .{ 0, 30, 0 } } }, .eye = .{ 0, 3, 3 }, .toward = .{ 0, 0, 0 }, .place = .{ 0, 0, 0 }, .size = 1 };
    try build(&studio, &scene);
    const sorts = [_]Sort{
        .{ .name = "glow", .part = "\"emitters\": [{\"name\": \"one\", \"burst\": 1, \"life\": 9, \"speed\": 0, \"sprite\": \"glow\", \"size\": 2.6, \"color\": \"#ff8040\", \"glow\": 0.7, \"blend\": \"additive\"}]" },
        .{ .name = "puff", .part = "\"emitters\": [{\"name\": \"one\", \"burst\": 3, \"life\": 9, \"speed\": 0, \"sprite\": \"soft\", \"size\": 2.6, \"color\": \"#c0c0c0\"}]" },
        .{ .name = "door", .part = "\"emitters\": [{\"name\": \"one\", \"burst\": 1, \"life\": 9, \"speed\": 0, \"facing\": \"front\", \"sprite\": \"soft\", \"size\": 2.6, \"color\": \"#4080c0\"}]" },
        .{ .name = "rays", .part = "\"beams\": [{\"name\": \"one\", \"toward\": \"place\", \"from\": [-3, 0.05, 0.1], \"to\": [3, 0.05, -0.1], \"color\": \"#40c060\", \"width\": 0.25}, {\"name\": \"two\", \"toward\": \"place\", \"from\": [0.1, 0.05, -3], \"to\": [-0.1, 0.05, 3], \"color\": \"#40c060\", \"width\": 0.25}]" },
    };
    // Over the middle of each edge, on the floor there: as far out as the
    // picture sees across, half as far up, a little less down.
    try testing.expectEqual(@as(usize, 0), try otherOverEdges(&studio, &scene, &sorts, &.{ .{ -2, 0.1, 0 }, .{ 2, 0.1, 0 }, .{ 0, 0.1, -2.2 }, .{ 0, 0.1, 1.3 } }, .{ 2, 6 }, 16, 200));
}

test "effects: what meets the floor or a wall at an edge of the picture fades there as it does in the middle of a larger one" {
    var studio = try Studio.init(.none);
    defer studio.deinit();
    // The first and the last column show a wall along which one looks, the first
    // row a step and the last one the floor. A pixel there has a neighbour on one
    // side only, and how much of a part is left depends on which way the surface
    // in it looks.
    const scene: Scene = .{ .name = "walls", .blocks = &.{ floor, .{ .at = .{ -2.9, 2, 0 }, .size = .{ 0.4, 4, 9 } }, .{ .at = .{ 2.9, 2, 0 }, .size = .{ 0.4, 4, 9 } }, .{ .at = .{ 0, 0.75, -3 }, .size = .{ 5.4, 1.5, 4.2 } } }, .eye = .{ 0, 3, 3 }, .toward = .{ 0, 0, 0 }, .place = .{ 0, 0, 0 }, .size = 1 };
    try build(&studio, &scene);
    const sorts = [_]Sort{
        .{ .name = "door-foot", .part = "\"emitters\": [{\"name\": \"one\", \"burst\": 1, \"life\": 9, \"speed\": 0, \"facing\": \"front\", \"sprite\": \"soft\", \"size\": 2.6, \"color\": \"#4080c0\"}]" },
        .{ .name = "glow-foot", .part = "\"emitters\": [{\"name\": \"one\", \"burst\": 1, \"life\": 9, \"speed\": 0, \"soft\": 0.8, \"sprite\": \"glow\", \"size\": 2.6, \"color\": \"#ff8040\", \"glow\": 0.7, \"blend\": \"additive\"}]" },
    };
    // (At half the resolution the outermost pixel has no small one beyond it to be
    // mixed with. It misses a quarter of the step to that one, and the light here
    // is steep: 10 of 255 at most, where a wrong slope makes up to 76.
    // Four pixels deep, for farther in the wall meets the floor.)
    try testing.expectEqual(@as(usize, 0), try otherOverEdges(&studio, &scene, &sorts, &.{ .{ -2.6, 0.6, 0 }, .{ 2.6, 0.6, 0 }, .{ 0, 1.6, -1.25 }, .{ 0, 0.1, 2.15 } }, .{ 2, 12 }, 4, 40));
}
