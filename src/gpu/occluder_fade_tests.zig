//! The fade decision and its easing without a device (`gpu/occluder_fade.zig`):
//! which boxes stand between the game camera and its target, which are too
//! close to the lens, which never fade (the ground under the target, a room
//! the target is in), and how a fade moves from one frame to the next.
const std = @import("std");
const occluder_fade = @import("occluder_fade.zig");

const Box = occluder_fade.Box;
const Sight = occluder_fade.Sight;
const Fades = occluder_fade.Fades;
const allocator = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectApproxEqAbs = std.testing.expectApproxEqAbs;

/// A box `half` metres either side of `center` on every axis.
fn cube(center: [3]f32, half: f32) Box {
    return .{
        .min = .{ center[0] - half, center[1] - half, center[2] - half },
        .max = .{ center[0] + half, center[1] + half, center[2] + half },
    };
}

/// A third-person view: the camera 3.3 m above and 6.6 m behind a target
/// whose middle is half a metre off the ground (Fox Islands' framing).
const eye = [3]f32{ 0, 3.8, 6.6 };
const focus = [3]f32{ 0, 0.5, 0 };

test "a box on the line from the camera to the target fades; one beside it does not" {
    const sight = Sight.init(eye, focus, 0.75, 1.0);
    // Halfway along the line.
    try expect(sight.blocks(cube(.{ 0, 2.15, 3.3 }, 0.4)));
    // Three metres to the side of the same point.
    try expect(!sight.blocks(cube(.{ 3, 2.15, 3.3 }, 0.4)));
    // A pine's tall box standing just off the line still reaches it.
    try expect(sight.blocks(.{ .min = .{ 0.3, 0, 2.5 }, .max = .{ 1.5, 4, 3.5 } }));
}

test "the radius is widest at the camera and nothing at the target" {
    const sight = Sight.init(eye, focus, 1.0, 0);
    // 0.6 m beside the line, one metre from the camera: inside the cone.
    try expect(sight.blocks(cube(.{ 0.6 + 0.1, 3.8 - 0.5, 6.6 - 0.86 }, 0.1)));
    // 0.6 m beside the line, one metre from the target: outside it.
    try expect(!sight.blocks(cube(.{ 0.6 + 0.1, 0.5 + 0.45, 0.89 }, 0.1)));
}

test "the ground the target stands on never fades, however small the target or wide the radius" {
    // A small critter: its middle 15 cm above a flat island top.
    const low_focus = [3]f32{ 0, 0.15, 0 };
    const ground = Box{ .min = .{ -5, -1, -5 }, .max = .{ 5, 0, 5 } };
    const plane = Box{ .min = .{ -5, 0, -5 }, .max = .{ 5, 0, 5 } };
    for ([_]f32{ 0.25, 0.75, 2.0 }) |radius| {
        const sight = Sight.init(eye, low_focus, radius, 1.0);
        try expect(!sight.blocks(ground));
        try expect(!sight.blocks(plane));
    }
}

test "what lies wholly below both ends or wholly above them never fades: a floor under a low camera, a ceiling" {
    // A kart's chase camera, 60 cm over the road, its target's middle 40 cm up.
    const low_eye = [3]f32{ 0, 0.6, 3 };
    const kart = [3]f32{ 0, 0.4, 0 };
    const road = Box{ .min = .{ -20, -0.5, -20 }, .max = .{ 20, 0, 20 } };
    const sight = Sight.init(low_eye, kart, 0.75, 1.0);
    try expect(!sight.blocks(road));
    // A flower bed at the camera's feet, well inside the near distance.
    try expect(!sight.blocks(.{ .min = .{ -0.5, 0, 2.5 }, .max = .{ 0.5, 0.3, 3.5 } }));
    // A corridor's ceiling 40 cm over the camera.
    const corridor_eye = [3]f32{ 0, 2.0, 4 };
    const ceiling = Box{ .min = .{ -2, 2.4, -10 }, .max = .{ 2, 2.6, 10 } };
    try expect(!Sight.init(corridor_eye, focus, 0.75, 1.0).blocks(ceiling));
    // A crate at the kart's height, on the line: that one fades.
    try expect(sight.blocks(cube(.{ 0, 0.5, 1.5 }, 0.3)));
}

test "a box that holds the target is looked at closer; one the size of a level never fades" {
    const sight = Sight.init(eye, focus, 0.75, 1.0);
    // A level mesh whose box holds the target and the camera alike.
    try expectEqual(occluder_fade.Verdict.clear, sight.judge(.{ .min = .{ -50, -2, -50 }, .max = .{ 50, 20, 50 } }));
    // A hill the target walks over, whose box rises above the target's middle:
    // in the way or not, only its triangles can say.
    const hill = Box{ .min = .{ -4, -1, -4 }, .max = .{ 4, 1.2, 4 } };
    try expectEqual(occluder_fade.Verdict.look_closer, sight.judge(hill));
    try expect(!sight.blocks(hill));
    // A tree whose canopy is over the target.
    try expectEqual(occluder_fade.Verdict.look_closer, sight.judge(.{ .min = .{ -1.3, 0, -1.3 }, .max = .{ 1.3, 3.5, 1.3 } }));
}

test "a canopy over the target fades when its triangles cross the line to the lens, and not otherwise" {
    const fan = Sight.init(eye, focus, 0.75, 1.0).fan();
    // A leaf half a metre up the line toward the camera, square to it.
    const leaf_center = [3]f32{ 0, 0.5 + 0.5 * 0.447, 0.5 * 0.894 };
    try expect(fan.hitsTriangle(.{ -0.5, leaf_center[1] - 0.3, leaf_center[2] }, .{ 0.5, leaf_center[1] - 0.3, leaf_center[2] }, .{ 0, leaf_center[1] + 0.4, leaf_center[2] }));
    // The same leaf on the far side of the target: behind it, not in front.
    try expect(!fan.hitsTriangle(.{ -0.5, 0.2, -0.45 }, .{ 0.5, 0.2, -0.45 }, .{ 0, 0.9, -0.45 }));
    // Two metres to the side.
    try expect(!fan.hitsTriangle(.{ 1.5, 1.0, 1.0 }, .{ 2.5, 1.0, 1.0 }, .{ 2, 2.0, 1.0 }));
    // The ground right under the target, wider than anything.
    try expect(!fan.hitsTriangle(.{ -5, 0, -5 }, .{ 5, 0, -5 }, .{ 0, 0, 5 }));
    // A trunk beside the line near the lens, 0.6 m off it: the line misses
    // it, the ring around the lens does not.
    try expect(fan.hitsTriangle(.{ 0.6, 2.5, 4.8 }, .{ 0.6, 4.2, 4.8 }, .{ 0.6, 3.3, 6.2 }));
    const narrow = Sight.init(eye, focus, 0.25, 1.0).fan();
    try expect(!narrow.hitsTriangle(.{ 0.6, 2.5, 4.8 }, .{ 0.6, 4.2, 4.8 }, .{ 0.6, 3.3, 6.2 }));
}

test "a fan carried into a mesh's own space crosses the triangles it crossed in the world" {
    const fan = Sight.init(eye, focus, 0.75, 1.0).fan();
    // A mesh placed 3 m along x, scaled 2 and turned a quarter about y; its
    // stored triangle sits where the leaf above is in the world.
    const angle: f32 = std.math.pi / 2.0;
    const cosine = @cos(angle);
    const sine = @sin(angle);
    // World = [x y z 1] · rows: rotate about y, scale 2, then move.
    const world_rows = [4][4]f32{
        .{ 2 * cosine, 0, -2 * sine, 0 },
        .{ 0, 2, 0, 0 },
        .{ 2 * sine, 0, 2 * cosine, 0 },
        .{ 3, 0, 0, 1 },
    };
    // The inverse: move back, unscale, turn back.
    const inverse_rows = [4][4]f32{
        .{ 0.5 * cosine, 0, 0.5 * sine, 0 },
        .{ 0, 0.5, 0, 0 },
        .{ -0.5 * sine, 0, 0.5 * cosine, 0 },
        .{ -3 * 0.5 * cosine, 0, -3 * 0.5 * sine, 1 },
    };
    const local = fan.transformed(inverse_rows);
    const leaf = [3][3]f32{ .{ -0.5, 0.42, 0.447 }, .{ 0.5, 0.42, 0.447 }, .{ 0, 1.12, 0.447 } };
    // The leaf's corners in the mesh's own space.
    var stored: [3][3]f32 = undefined;
    for (leaf, &stored) |corner, *out| out.* = transformPointForTest(corner, inverse_rows);
    try expect(fan.hitsTriangle(leaf[0], leaf[1], leaf[2]));
    try expect(local.hitsTriangle(stored[0], stored[1], stored[2]));
    // And back: the stored corners through the world matrix are the leaf.
    for (stored, leaf) |corner, expected| {
        const back = transformPointForTest(corner, world_rows);
        for (0..3) |axis| try expectApproxEqAbs(expected[axis], back[axis], 1e-4);
    }
}

fn transformPointForTest(point: [3]f32, rows: [4][4]f32) [3]f32 {
    var out: [3]f32 = undefined;
    for (0..3) |column| {
        out[column] = point[0] * rows[0][column] + point[1] * rows[1][column] + point[2] * rows[2][column] + rows[3][column];
    }
    return out;
}

test "anything within the near distance of the lens fades, even off the line" {
    // 0.8 m to the side of the camera, nowhere near the line to the target.
    const beside = cube(.{ eye[0] + 0.9, eye[1], eye[2] }, 0.1);
    try expect(Sight.init(eye, focus, 0.25, 1.0).blocks(beside));
    try expect(!Sight.init(eye, focus, 0.25, 0.5).blocks(beside));
    // The camera inside a bush.
    try expect(Sight.init(eye, focus, 0.25, 0).blocks(cube(eye, 0.5)));
}

test "what stands behind the target never fades" {
    const sight = Sight.init(eye, focus, 0.75, 1.0);
    // On the line, carried on past the target.
    try expect(!sight.blocks(cube(.{ 0, -0.5, -2 }, 0.4)));
    try expect(!sight.blocks(cube(.{ 0, 0.5, -3 }, 0.6)));
}

test "a box or a view that is not a number never fades" {
    const nan = std.math.nan(f32);
    const sight = Sight.init(eye, focus, 0.75, 1.0);
    try expect(!sight.blocks(.{ .min = .{ nan, 0, 0 }, .max = .{ 1, 1, 1 } }));
    const broken = Sight.init(.{ nan, 0, 0 }, focus, 0.75, 1.0);
    try expect(!broken.blocks(cube(.{ 0, 2.15, 3.3 }, 0.4)));
    // A negative or infinite radius is no radius.
    try expect(!Sight.init(eye, focus, -3, -1).blocks(cube(.{ 2, 2.15, 3.3 }, 0.4)));
    try expect(!Sight.init(eye, focus, std.math.inf(f32), 0).blocks(cube(.{ 3, 2.15, 3.3 }, 0.4)));
}

test "a fade eases in and back out over a quarter of a second, and the first frame starts settled" {
    var fades: Fades = .{};
    defer fades.deinit(allocator);
    // A fresh table snaps: the first frame a renderer draws is already faded.
    var step = try fades.begin(allocator, 0, 1, 8);
    try expectEqual(@as(f32, 1), fades.advance(3, true, step));
    try expectEqual(@as(f32, 0), fades.advance(4, false, step));
    // Out of the way again: it eases back in over `ease_seconds`.
    step = try fades.begin(allocator, 0.1, 1, 8);
    const early = fades.advance(3, false, step);
    try expect(early > 0 and early < 1);
    step = try fades.begin(allocator, 0.2, 1, 8);
    const later = fades.advance(3, false, step);
    try expect(later < early and later > 0);
    step = try fades.begin(allocator, 0.3, 1, 8);
    try expectEqual(@as(f32, 0), fades.advance(3, false, step));
    // A newly blocking mesh eases in from nothing, never pops.
    step = try fades.begin(allocator, 0.35, 1, 8);
    const rising = fades.advance(4, true, step);
    try expect(rising > 0 and rising < 0.5);
}

test "the clock standing still holds every fade; a jump, a rewind or another world snaps it" {
    var fades: Fades = .{};
    defer fades.deinit(allocator);
    var step = try fades.begin(allocator, 1.0, 7, 4);
    _ = fades.advance(2, false, step);
    step = try fades.begin(allocator, 1.1, 7, 4);
    const partway = fades.advance(2, true, step);
    try expect(partway > 0 and partway < 1);
    // Paused: the same time again.
    step = try fades.begin(allocator, 1.1, 7, 4);
    try expectEqual(partway, fades.advance(2, true, step));
    // A second-long gap (a load, a fresh Play): settled at once.
    step = try fades.begin(allocator, 2.5, 7, 4);
    try expectEqual(@as(f32, 1), fades.advance(2, true, step));
    // Back to 0 (Stop, then Play): settled.
    step = try fades.begin(allocator, 0, 7, 4);
    try expectEqual(@as(f32, 0), fades.advance(2, false, step));
    // Another world at the same time: settled.
    step = try fades.begin(allocator, 0.01, 8, 4);
    try expectEqual(@as(f32, 1), fades.advance(2, true, step));
    // Forgotten (the game camera was not drawn): the next frame settles.
    fades.forget();
    step = try fades.begin(allocator, 0.02, 8, 4);
    try expectEqual(@as(f32, 0), fades.advance(2, false, step));
}

test "an entity not drawn last frame starts from nothing" {
    var fades: Fades = .{};
    defer fades.deinit(allocator);
    var step = try fades.begin(allocator, 0, 1, 4);
    try expectEqual(@as(f32, 1), fades.advance(1, true, step));
    // Frame 2 does not visit entity 1 (culled, or it lost its mesh).
    step = try fades.begin(allocator, 0.05, 1, 4);
    // Frame 3 sees it again, still in the way: it eases in from 0.
    step = try fades.begin(allocator, 0.1, 1, 4);
    const again = fades.advance(1, true, step);
    try expect(again > 0 and again < 0.5);
    // The world grew: new ids start from nothing too.
    step = try fades.begin(allocator, 0.15, 1, 64);
    try expectEqual(@as(f32, 0), fades.advance(40, false, step));
}

test "the packed flag keeps receive-shadows exact and carries the fade beside it" {
    // Unfaded, the lane is exactly what it always was: 0 or 1.
    try expectEqual(@as(f32, 1), occluder_fade.packFlag(true, 0));
    try expectEqual(@as(f32, 0), occluder_fade.packFlag(false, 0));
    // Faded: bit 0 still says whether it receives shadows, bits 1..8 the fade.
    const packed_lane = occluder_fade.packFlag(true, 0.75);
    const bits: u32 = @intFromFloat(packed_lane);
    try expectEqual(@as(u32, 1), bits & 1);
    try expectEqual(@as(u32, 191), (bits >> 1) & 255);
    try expectEqual(@as(u32, 0), @as(u32, @intFromFloat(occluder_fade.packFlag(false, 1))) & 1);
    try expectEqual(@as(u32, 255), (@as(u32, @intFromFloat(occluder_fade.packFlag(false, 1))) >> 1) & 255);
    // Out of range or not a number: clamped, never a stray bit.
    try expectEqual(@as(f32, 1), occluder_fade.packFlag(true, std.math.nan(f32)));
    // Below 0 (a detail level coming in): bit 13, the same share beside it.
    try expectEqual(occluder_fade.packFlag(true, 0.75) + 8192, occluder_fade.packFlag(true, -0.75));
    try expectEqual(occluder_fade.packFlag(false, -1), occluder_fade.packFlag(false, -2));
    try expectEqual(@as(f32, 0), occluder_fade.packFlag(false, -0.0));
}

test "what is left of a faded mesh follows the opacity dial" {
    // Fully faded with 25 % left: three quarters of its pixels go.
    try expectApproxEqAbs(@as(f32, 0.75), occluder_fade.removedFraction(1, 0.25), 1e-6);
    // Opacity 1 never fades; opacity 0 removes it completely.
    try expectEqual(@as(f32, 0), occluder_fade.removedFraction(1, 1));
    try expectEqual(@as(f32, 1), occluder_fade.removedFraction(1, 0));
    // Halfway through the ease, half of that.
    try expectApproxEqAbs(@as(f32, 0.375), occluder_fade.removedFraction(0.5, 0.25), 1e-6);
    // A dial out of range is held to it.
    try expectEqual(@as(f32, 0), occluder_fade.removedFraction(1, 7));
    try expectEqual(@as(f32, 1), occluder_fade.removedFraction(1, -1));
}
