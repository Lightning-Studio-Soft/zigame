//! Tests for where a shot puts the camera (`camera_rig.zig`): everybody it is
//! about is in the picture, at the size asked for.
const std = @import("std");
const testing = std.testing;
const zm = @import("zmath");
const math = @import("../math/vec.zig");
const camera_rig = @import("camera_rig.zig");
const file_mod = @import("timeline_file.zig");

const Shot = file_mod.Shot;
const View = camera_rig.View;

/// Two people five metres apart who look at each other, and a crate.
const Set = struct {
    hero: [3]f32 = .{ 0, 0.9, 0 },
    guard: [3]f32 = .{ 5, 0.9, 0 },
    /// Where the hero's face is, when their model says so.
    face: ?camera_rig.Face = null,
    wall_at: ?f32 = null,
    /// The player's camera, when it is not the usual one.
    own: View = .{ .position = .{ 0, 3, 6 }, .fov = 60 },
    /// How far the world was moved along X since the shot was written.
    gone: f32 = 0,

    fn stage(self: *const Set) camera_rig.Stage {
        return .{ .ctx = self, .body = body, .camera = camera, .wall = if (self.wall_at != null) wall else null, .here = here };
    }

    fn here(ctx: *const anyopaque, place: [3]f32) [3]f32 {
        return .{ place[0] + of(ctx).gone, place[1], place[2] };
    }

    fn of(ctx: *const anyopaque) *const Set {
        return @ptrCast(@alignCast(ctx));
    }

    fn body(ctx: *const anyopaque, name: []const u8) ?camera_rig.Body {
        const self = of(ctx);
        // The hero looks along +X, the guard along -X.
        if (std.mem.eql(u8, name, "Hero")) {
            var hero = person(self.hero, -90);
            hero.face = self.face;
            return hero;
        }
        if (std.mem.eql(u8, name, "Guard")) return person(self.guard, 90);
        if (std.mem.eql(u8, name, "Crate")) return .{ .position = .{ 0, 0.5, -4 }, .feet = 0, .height = 1 };
        return null;
    }

    fn person(place: [3]f32, yaw: f32) camera_rig.Body {
        const turn = math.quatFromAxisAngle(math.vec3_up, math.toRadians(yaw));
        return .{ .position = place, .rotation = .{ turn[0], turn[1], turn[2], turn[3] }, .feet = place[1] - 0.9, .height = 1.8, .character = true };
    }

    fn camera(ctx: *const anyopaque, name: []const u8) ?View {
        return if (std.mem.eql(u8, name, "game")) of(ctx).own else null;
    }

    fn wall(ctx: *const anyopaque, _: [3]f32, _: [3]f32) ?f32 {
        return of(ctx).wall_at;
    }
};

/// Where a point is in the picture: -1 to 1 across and up, and its distance.
fn project(view: View, place: [3]f32) struct { across: f32, up: f32, depth: f32 } {
    const turn = zm.loadArr4(view.rotation);
    const to = math.vec3(place[0] - view.position[0], place[1] - view.position[1], place[2] - view.position[2]);
    const depth = math.dot3(to, zm.rotate(turn, math.vec3_forward))[0];
    const half = @tan(math.toRadians(view.fov * 0.5));
    return .{
        .across = math.dot3(to, zm.rotate(turn, math.vec3_right))[0] / (depth * half * camera_rig.default_aspect),
        .up = math.dot3(to, zm.rotate(turn, math.vec3_up))[0] / (depth * half),
        .depth = depth,
    };
}

test "one actor fills the picture as the size says, and looks into it" {
    const set: Set = .{};
    const sizes = [_]file_mod.Size{ .detail, .close, .medium, .full, .wide };
    // How much of the height of the picture head to feet is: more than all of
    // it close, a third of it wide.
    var before: f32 = 100;
    for (sizes) |size| {
        const shot: Shot = .{ .frame = &.{"Hero"}, .size = size };
        const view = camera_rig.view(&shot, 0, set.stage(), 0);
        const eyes = project(view, .{ 0, 1.8 * 0.93, 0 });
        const feet = project(view, .{ 0, 0, 0 });
        const tall = (eyes.up - feet.up) / 2;
        try testing.expect(tall < before);
        before = tall;
        // The eyes are always in the picture, in its upper part.
        try testing.expect(@abs(eyes.across) < 0.6);
        try testing.expect(eyes.up > 0 and eyes.up < 0.9);
        try testing.expect(eyes.depth > 0.3);
    }
    const full = camera_rig.view(&.{ .frame = &.{"Hero"}, .size = .full }, 0, set.stage(), 0);
    try testing.expect(project(full, .{ 0, 0, 0 }).up > -1);
    try testing.expect(project(full, .{ 0, 1.8, 0 }).up < 1);
    // A close-up from the front: the camera is on the side it faces, +X.
    const close = camera_rig.view(&.{ .frame = &.{"Hero"}, .size = .close, .side = 0 }, 0, set.stage(), 0);
    try testing.expect(close.position[0] > 0.8 and @abs(close.position[2]) < 0.05);
    // Its left side is -Z.
    const profile = camera_rig.view(&.{ .frame = &.{"Hero"}, .side = 90 }, 0, set.stage(), 0);
    try testing.expect(profile.position[2] < -0.8 and @abs(profile.position[0]) < 0.8);
}

test "somebody who sits is as high in the picture as somebody who stands, and a big head is whole" {
    const stands: Set = .{};
    // On a chair, leaning forward.
    const eyes = [3]f32{ 0.25, 1.2, 0 };
    const sits: Set = .{ .face = .{ .eyes = eyes, .crown = 0.12 } };
    // Half of it is its head.
    const toy: Set = .{ .face = .{ .eyes = eyes, .crown = 0.6 } };
    for ([_]file_mod.Size{ .detail, .close, .medium }) |size| {
        const shot: Shot = .{ .frame = &.{"Hero"}, .size = size, .side = 0 };
        const usual = project(camera_rig.view(&shot, 0, stands.stage(), 0), .{ 0, 1.8 * 0.93, 0 });
        const seen = project(camera_rig.view(&shot, 0, sits.stage(), 0), eyes);
        try testing.expectApproxEqAbs(usual.up, seen.up, 0.02);
        try testing.expectApproxEqAbs(@as(f32, 0), seen.across, 0.02);
        try testing.expectApproxEqAbs(usual.depth, seen.depth, 0.05);
        // Above the middle, where a face is in a picture.
        if (size != .detail) try testing.expect(seen.up > 0.1);

        const top = project(camera_rig.view(&shot, 0, toy.stage(), 0), .{ eyes[0], eyes[1] + 0.6, 0 });
        if (size == .detail) try testing.expect(top.up > 1) else try testing.expect(top.up < 1);
    }
    // From the ground up it is the whole of them, however they are.
    const whole: Shot = .{ .frame = &.{"Hero"}, .size = .full, .side = 0 };
    try testing.expect(project(camera_rig.view(&whole, 0, sits.stage(), 0), .{ 0, 0, 0 }).up > -1);

    // The camera looks at them where they are, too, and the lens is on their eyes.
    const look: Shot = .{ .position = .{ 3, 1.2, 0 }, .look_at = "Hero", .focus = "Hero" };
    const found = camera_rig.view(&look, 0, sits.stage(), 0);
    try testing.expectApproxEqAbs(@as(f32, 0.11 * 1.8), project(found, eyes).up * project(found, eyes).depth * @tan(math.toRadians(found.fov * 0.5)), 0.02);
    try testing.expectApproxEqAbs(@as(f32, 2.75), found.focus, 0.05);
}

test "two actors are both in the picture wherever they go, and from whichever side" {
    var set: Set = .{};
    const sides = [_]f32{ 90, -90, 45, 20, 0, 180, 135 };
    const places = [_][3]f32{ .{ 5, 0.9, 0 }, .{ 0.8, 0.9, 0.3 }, .{ -12, 3.9, 9 }, .{ 2, 0.9, -2 } };
    for (places) |place| {
        set.guard = place;
        for (sides) |side| {
            for ([_]file_mod.Size{ .close, .medium, .full, .wide }) |size| {
                const shot: Shot = .{ .frame = &.{ "Hero", "Guard" }, .size = size, .side = side };
                const view = camera_rig.view(&shot, 0, set.stage(), 0);
                for ([2][3]f32{ set.hero, place }) |stands| {
                    const eyes = project(view, .{ stands[0], stands[1] - 0.9 + 1.8 * 0.93, stands[2] });
                    try testing.expect(eyes.depth > 0);
                    try testing.expect(@abs(eyes.across) < 1 and @abs(eyes.up) < 1);
                }
            }
        }
    }
}

test "over a shoulder: the near one on one side and close, the other on the other" {
    const set: Set = .{};
    const shot: Shot = .{ .frame = &.{"Guard"}, .over = "Hero", .size = .close };
    const view = camera_rig.view(&shot, 0, set.stage(), 0);
    const near = project(view, .{ 0, 1.8 * 0.93, 0 });
    const far = project(view, .{ 5, 1.8 * 0.93, 0 });
    try testing.expect(near.depth > 0.5 and near.depth < 1.5);
    try testing.expect(near.across < -0.4);
    try testing.expect(far.across > 0.05 and far.across < 0.6);
    try testing.expect(@abs(far.up) < 0.7);
    // The other shoulder is the mirror of it.
    const other = camera_rig.view(&.{ .frame = &.{"Guard"}, .over = "Hero", .size = .close, .side = -1 }, 0, set.stage(), 0);
    try testing.expectApproxEqAbs(-near.across, project(other, .{ 0, 1.8 * 0.93, 0 }).across, 0.01);
}

test "a wall behind the camera brings it nearer, not through" {
    const open: Set = .{};
    const shot: Shot = .{ .frame = &.{"Hero"}, .size = .wide };
    const free = camera_rig.view(&shot, 0, open.stage(), 0);
    const walled: Set = .{ .wall_at = 2 };
    const held = camera_rig.view(&shot, 0, walled.stage(), 0);
    const far = project(free, .{ 0, 0.9, 0 }).depth;
    const near = project(held, .{ 0, 0.9, 0 }).depth;
    try testing.expect(far > 4);
    try testing.expect(near < 2.2 and near > 1);
}

test "a place, a look, a path, a zoom and a ride" {
    const set: Set = .{};
    const still = camera_rig.view(&.{ .position = .{ 0, 5, 10 }, .look_at = "Guard" }, 3, set.stage(), 0);
    try testing.expectEqual([3]f32{ 0, 5, 10 }, still.position);
    const seen = project(still, .{ 5, 1.8 * 0.82, 0 });
    try testing.expect(@abs(seen.across) < 1e-3 and @abs(seen.up) < 1e-3);

    const travel: Shot = .{ .at = 2, .points = &.{ .{ 0, 2, 8 }, .{ 8, 2, 8 } }, .seconds = 4, .travel = .linear, .fov = 50, .fov_end = 30, .look_point = .{ 0, 0, 0 } };
    const half = camera_rig.view(&travel, 4, set.stage(), 0);
    try testing.expectApproxEqAbs(@as(f32, 4), half.position[0], 0.02);
    try testing.expectApproxEqAbs(@as(f32, 40), half.fov, 1e-3);
    // It waits at the end.
    try testing.expectApproxEqAbs(@as(f32, 8), camera_rig.view(&travel, 60, set.stage(), 0).position[0], 1e-3);

    // Half a metre behind and above somebody who looks along +X.
    const ride = camera_rig.view(&.{ .on = "Hero", .position = .{ 0, 1, 2 } }, 0, set.stage(), 0);
    try testing.expectApproxEqAbs(@as(f32, -2), ride.position[0], 1e-4);
    try testing.expectApproxEqAbs(@as(f32, 1.9), ride.position[1], 1e-4);
    try testing.expect(project(ride, .{ 10, 1.9, 0 }).depth > 11.9);
}

test "whoever rides on somebody and says no more is where they are" {
    const set: Set = .{};
    const ride = camera_rig.view(&.{ .on = "Guard" }, 0, set.stage(), 0);
    try testing.expectEqual(set.guard, ride.position);
    try testing.expect(project(ride, .{ 0, 0.9, 0 }).depth > 4.9);
    // And looks where the shot says.
    const back = camera_rig.view(&.{ .on = "Guard", .look_point = .{ 9, 0.9, 0 } }, 0, set.stage(), 0);
    try testing.expectEqual(set.guard, back.position);
    try testing.expect(project(back, .{ 9, 0.9, 0 }).depth > 3.9);
}

test "a world that was moved is filmed as it was before: places, paths, looks and rides, deep and flat" {
    const shots = [_]Shot{
        .{ .position = .{ 0, 5, 10 }, .look_at = "Guard" },
        .{ .position = .{ 0, 5, 10 }, .look_point = .{ 2, 1, 0 } },
        .{ .points = &.{ .{ 0, 2, 8 }, .{ 4, 3, 8 }, .{ 8, 2, 8 } }, .seconds = 4 },
        .{ .points = &.{ .{ 0, 2, 8 }, .{ 8, 2, 8 } }, .seconds = 4, .look_point = .{ 0, 0, 0 } },
        .{ .on = "Hero", .position = .{ 0, 1, 2 } },
        .{ .on = "Hero", .position = .{ 0, 1, 2 }, .look_point = .{ 9, 0, 9 } },
        .{ .on = "Hero" },
        .{ .frame = &.{ "Hero", "Guard" } },
        .{ .look_at = "Guard" },
        .{ .camera = "game" },
    };
    const gone: f32 = -1536;
    for ([_]f32{ 0, 5 }) |flat| {
        var still: Set = .{};
        still.own.flat = flat;
        var moved = still;
        moved.gone = gone;
        moved.hero[0] += gone;
        moved.guard[0] += gone;
        moved.own.position[0] += gone;
        for (&shots, 0..) |*shot, index| {
            const wanted = camera_rig.view(shot, 1.5, still.stage(), 0);
            const found = camera_rig.view(shot, 1.5, moved.stage(), 0);
            errdefer std.debug.print("shot {d}, flat {d}: from {any}, not {any} less {d} m\n", .{ index, flat, found.position, wanted.position, -gone });
            try testing.expectApproxEqAbs(wanted.position[0] + gone, found.position[0], 2e-3);
            for (wanted.position[1..], found.position[1..]) |want, have| try testing.expectApproxEqAbs(want, have, 2e-3);
            for (wanted.rotation, found.rotation) |want, have| try testing.expectApproxEqAbs(want, have, 1e-3);
        }
    }
}

test "a zoom shows that much less, over time as well" {
    const set: Set = .{};
    const near = camera_rig.view(&.{ .position = .{ 0, 5, 10 }, .fov = 60, .zoom = 2 }, 0, set.stage(), 0);
    try testing.expectApproxEqAbs(@tan(math.toRadians(30)) / 2, @tan(math.toRadians(near.fov * 0.5)), 1e-5);
    const push: Shot = .{ .camera = "game", .zoom_end = 3, .seconds = 2, .travel = .linear };
    try testing.expectEqual(@as(f32, 60), camera_rig.view(&push, 0, set.stage(), 0).fov);
    const half = camera_rig.view(&push, 1, set.stage(), 0);
    try testing.expectApproxEqAbs(@tan(math.toRadians(30)) / 2, @tan(math.toRadians(half.fov * 0.5)), 1e-5);
    // It is the player's own no more once it has something of the shot's.
    try testing.expect(!push.givesBack() and (Shot{ .camera = "game" }).givesBack());
}

/// Where a point is in a flat picture: -1 to 1 across what every window shows, and up.
fn projectFlat(view: View, place: [3]f32) [2]f32 {
    const turn = zm.loadArr4(view.rotation);
    const to = math.vec3(place[0] - view.position[0], place[1] - view.position[1], place[2] - view.position[2]);
    return .{
        math.dot3(to, zm.rotate(turn, math.vec3_right))[0] / (view.flat * camera_rig.default_shape),
        math.dot3(to, zm.rotate(turn, math.vec3_up))[0] / view.flat,
    };
}

test "a flat camera slides and is never turned: a place, somebody, two of them, a zoom" {
    const set: Set = .{ .own = .{ .position = .{ 0, 0, 10 }, .flat = 5, .film = 0 } };
    const upright = [4]f32{ 0, 0, 0, 1 };
    // What a shot names is in the middle, whatever depth it was written with.
    for ([_]f32{ 0, 4, 20 }) |depth| {
        const view = camera_rig.view(&.{ .position = .{ 12, 3, depth } }, 0, set.stage(), 0);
        try testing.expectEqual([3]f32{ 12, 3, 10 }, view.position);
        try testing.expectEqual(upright, view.rotation);
        try testing.expectEqual([2]f32{ 5, 1 }, .{ view.flat, view.film });
    }
    const looks = camera_rig.view(&.{ .position = .{ 0, 9, 0 }, .look_at = "Guard", .zoom = 2.5 }, 0, set.stage(), 0);
    try testing.expectEqual(@as(f32, 5), looks.position[0]);
    try testing.expectEqual([2]f32{ 10, 2 }, .{ looks.position[2], looks.flat });
    // Both are in it, whoever goes where, and it is no larger than that takes.
    for ([_][3]f32{ .{ 5, 0.9, 0 }, .{ -30, 0.9, 0 }, .{ 0.5, 12, 0 } }) |guard| {
        var apart = set;
        apart.guard = guard;
        const both = camera_rig.view(&.{ .frame = &.{ "Hero", "Guard" }, .size = .full }, 0, apart.stage(), 0);
        var most: f32 = 0;
        for ([_][3]f32{ apart.hero, guard }) |place| for ([_]f32{ -0.9, 0.9 }) |end| {
            const seen = projectFlat(both, .{ place[0], place[1] + end, place[2] });
            most = @max(most, @max(@abs(seen[0]), @abs(seen[1])));
        };
        try testing.expect(most < 1 and most > 0.6);
        try testing.expectEqual(upright, both.rotation);
    }
    // Travel, and nobody found.
    const travel: Shot = .{ .points = &.{ .{ 0, 2, 0 }, .{ 8, 2, 0 } }, .seconds = 4, .travel = .linear };
    try testing.expectApproxEqAbs(@as(f32, 4), camera_rig.view(&travel, 2, set.stage(), 0).position[0], 0.02);
    try testing.expectEqual(set.own.position, camera_rig.view(&.{ .frame = &.{"Nobody"} }, 0, set.stage(), 0).position);
}

test "a flat camera that looks down keeps its height and has what it is about in the middle" {
    const turn = @import("../math/euler.zig").quatFromDegrees(.{ -40, 30, 0 });
    const set: Set = .{ .own = .{ .position = .{ 6, 12, 9 }, .rotation = turn, .flat = 7, .film = 0 } };
    for ([_]Shot{ .{ .look_at = "Guard" }, .{ .look_at = "Crate" }, .{ .position = .{ 40, 0, -25 } } }, [_][3]f32{ .{ 5, 1.476, 0 }, .{ 0, 0.5, -4 }, .{ 40, 0, -25 } }) |shot, about| {
        const view = camera_rig.view(&shot, 0, set.stage(), 0);
        try testing.expectApproxEqAbs(@as(f32, 12), view.position[1], 1e-3);
        const seen = projectFlat(view, about);
        try testing.expectApproxEqAbs(@as(f32, 0), seen[0], 1e-3);
        try testing.expectApproxEqAbs(@as(f32, 0), seen[1], 1e-3);
        try testing.expectEqual(turn, view.rotation);
    }
}

test "what shakes a deep picture slides a flat one as far" {
    const shift = [3]f32{ 0, 0, 0 };
    const deep = camera_rig.swayed(.{ .fov = camera_rig.default_fov }, .{ .shift = shift, .turn = .{ 2, 0, 0 } });
    const flat = camera_rig.swayed(.{ .flat = 5 }, .{ .shift = shift, .turn = .{ 2, 0, 1 } });
    // Up by two degrees: what was in the middle is as much lower in either.
    try testing.expectApproxEqAbs(project(deep, .{ 0, 0, -8 }).up, projectFlat(flat, .{ 0, 0, -8 })[1], 0.01);
    // It may tilt, and does not lean.
    try testing.expectEqual([2]f32{ 0, 0 }, .{ flat.rotation[0], flat.rotation[1] });
    try testing.expect(flat.rotation[2] != 0);
}

test "a picture knows what of it is the hand and the shake, on a glide too" {
    const still: camera_rig.View = .{ .position = .{ 1, 2, 3 }, .rotation = @import("../math/euler.zig").quatFromDegrees(.{ -20, 65, 4 }) };
    const other: camera_rig.View = .{ .position = .{ 4, 1, -2 }, .rotation = @import("../math/euler.zig").quatFromDegrees(.{ 5, 20, 0 }) };
    const hand = camera_rig.swayed(still, .{ .shift = .{ 0.1, -0.05, 0.02 }, .turn = .{ 1, -2, 0.5 } });
    const both = camera_rig.swayed(hand, .{ .shift = .{ -0.3, 0.2, 0.1 }, .turn = .{ -2, 1, 3 } });
    for ([_]camera_rig.View{ both, camera_rig.blend(both, other, 0.25) }, [_]camera_rig.View{ still, camera_rig.blend(still, other, 0.25) }) |shaken, wanted| {
        for (shaken.position, shaken.swing, wanted.position) |place, swing, calm| try testing.expectApproxEqAbs(calm, place - swing, 1e-5);
        const calm = zm.qmul(zm.inverse(zm.loadArr4(shaken.lean)), zm.loadArr4(shaken.rotation));
        // Half a degree, on a glide between two pictures that far apart.
        try testing.expectApproxEqAbs(@as(f32, 1), @abs(zm.dot4(calm, zm.loadArr4(wanted.rotation))[0]), 1e-5);
    }
}

test "focus follows an actor, and nobody found leaves the player's picture" {
    const set: Set = .{};
    const shot: Shot = .{ .position = .{ 0, 1.6, 3 }, .look_at = "Hero", .focus = "Hero", .blur = 0.8 };
    const view = camera_rig.view(&shot, 0, set.stage(), 0);
    try testing.expectApproxEqAbs(@as(f32, 3), view.focus, 0.05);
    try testing.expectEqual(@as(f32, 0.8), view.blur);
    const lost = camera_rig.view(&.{ .frame = &.{"Nobody"} }, 0, set.stage(), 0);
    try testing.expectEqual([3]f32{ 0, 3, 6 }, lost.position);
}

test "between two views: the ends are exact and the turn is the short one" {
    const first: View = .{ .position = .{ 0, 0, 0 }, .rotation = .{ 0, 0, 0, 1 }, .fov = 40 };
    const second: View = .{ .position = .{ 2, 0, 0 }, .rotation = .{ 0, -0.70710677, 0, -0.70710677 }, .fov = 60, .blur = 1, .focus = 7 };
    try testing.expectEqual(first, camera_rig.blend(first, second, 0));
    try testing.expectEqual(second, camera_rig.blend(first, second, 1));
    const middle = camera_rig.blend(first, second, 0.5);
    try testing.expectEqual([3]f32{ 1, 0, 0 }, middle.position);
    try testing.expectEqual(@as(f32, 50), middle.fov);
    try testing.expectApproxEqAbs(@as(f32, 0.38268), @abs(middle.rotation[1]), 1e-3);
    // Out of nothing blurred it is what the second has sharp, 5 metres to the left
    // of the first, that is sharp all the way.
    try testing.expectApproxEqAbs(@sqrt(@as(f32, 0.5)) * 6, middle.focus, 1e-3);
    // A flat picture and a deep one have none between them: the second's kind.
    const low: View = .{ .flat = 2, .film = 0 };
    try testing.expectEqual(@as(f32, 3), camera_rig.blend(low, .{ .flat = 4 }, 0.5).flat);
    try testing.expectEqual(@as(f32, 4), camera_rig.blend(first, .{ .flat = 4 }, 0.1).flat);
    try testing.expectEqual(@as(f32, 0), camera_rig.blend(low, second, 0.1).flat);
    try testing.expectEqual(@as(f32, 0.5), camera_rig.blend(low, second, 0.5).film);
}

test "who is in focus stays in focus all the way to the next picture, while the blur goes" {
    const eyes = [3]f32{ 0, 1.674, 0 };
    const close = camera_rig.view(&.{ .frame = &.{"Hero"}, .size = .close, .side = 0, .focus = "Hero", .blur = 0.8 }, 0, (Set{}).stage(), 0);
    const far: View = .{ .position = .{ 9, 3, 2 }, .rotation = camera_rig.lookAlong(math.vec3(-9, -1.5, -2)).?, .fov = 60 };
    // This one looks another way: on the way to it they leave the picture.
    const away: View = .{ .position = .{ -1, 3, 9 }, .fov = 60 };
    for (1..10) |tenth| {
        const amount = @as(f32, @floatFromInt(tenth)) / 10;
        // Back to the player's camera, and from that to the face.
        for ([_]View{ camera_rig.blend(close, far, amount), camera_rig.blend(far, close, 1 - amount) }) |seen| {
            try testing.expectApproxEqRel(project(seen, eyes).depth, seen.focus, 0.05);
            try testing.expectApproxEqAbs(0.8 * (1 - amount), seen.blur, 1e-5);
        }
        const turned = camera_rig.blend(close, away, amount);
        const metres = math.length3(math.vec3(eyes[0], eyes[1], eyes[2]) - math.vec3(turned.position[0], turned.position[1], turned.position[2]))[0];
        try testing.expect(turned.focus > metres * 0.45 and turned.focus < metres * 1.05);
    }
}
