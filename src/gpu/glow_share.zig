//! **How much of its glow a thing throws on what is around it** when light bounces
//! (docs/RENDERING.md → "What glows"). A probe finds what glows with the rays it sends in
//! every direction, and something small is met by a few of them, by chance: the walls
//! beside it get blotches, and the next quality has them elsewhere. So a thing that shows
//! little of itself throws nothing at any quality, a large one all of it, and in between a
//! part, for a thing that grows. How it looks, and a traced picture, are left as they are.
//!
//! What counts is how much of it can be seen, not how thin it is: a screen 2 cm deep lights
//! a room, a bulb of 10 cm lights it as badly as a wire.
//!
//! Core tier: no GPU. `zigame check` asks the same thing of a scene
//! (`project/glow_check.zig`).
const std = @import("std");
const math = @import("../math/vec.zig");

/// Square metres a thing shows of itself, below which it throws nothing, and from which
/// it throws all it has. A strip 4 cm wide shows the first. The tube in a ceiling, 1.2 m by
/// 10 cm, and a strip 6 cm high along a wall show the second: they are often all the light
/// of a corridor. In between a thing throws only a part, but what is all the light of a dark
/// room has its blotches at any strength: neon letters that show 0.08 had them at `high`.
pub const none_below: f32 = 0.08;
pub const all_from: f32 = 0.12;
/// How much of a long thing is near any one place, in metres: a strip along a whole
/// street is as thin for the wall beside it as one of 2 m.
pub const reach: f32 = 2;

/// Square metres of a mesh that look along each of its own three axes, there and back:
/// one side of a panel, half of a ball, all the letters of a sign, however far apart.
pub const Faces = extern struct {
    along: [3]f32 = @splat(0),
    against: [3]f32 = @splat(0),

    /// One more triangle, by two of its edges.
    pub fn add(self: *Faces, edge_ab: [3]f32, edge_ac: [3]f32) void {
        const twice_across = [3]f32{
            edge_ab[1] * edge_ac[2] - edge_ab[2] * edge_ac[1],
            edge_ab[2] * edge_ac[0] - edge_ab[0] * edge_ac[2],
            edge_ab[0] * edge_ac[1] - edge_ab[1] * edge_ac[0],
        };
        for (&self.along, &self.against, twice_across) |*front, *back, twice| {
            if (twice > 0) front.* += twice * 0.5 else back.* -= twice * 0.5;
        }
    }
};

/// How much a mesh shows of itself, in square metres: from the side that shows most, and
/// of a long one only as much as is near one place. `sides` are its own box's, `scale` how
/// much larger it stands in the world along each of its axes.
pub fn shown(faces: Faces, sides: [3]f32, scale: [3]f32) f32 {
    var most: f32 = 0;
    for (0..3) |axis| {
        most = @max(most, @max(faces.along[axis], faces.against[axis]) * across(scale, axis));
    }
    var near: [3]f32 = undefined;
    for (&near, sides, scale) |*part, side, larger| part.* = @min(reach / @max(@abs(side * larger), reach), 1);
    // Its two longest sides: what is seen of it is a surface.
    return most * near[0] * near[1] * near[2] / @max(near[0], near[1], near[2]);
}

/// A place on a mesh, one of many spread evenly over it, and which way it faces there.
pub const Mark = struct {
    at: [3]f32,
    outward: [3]f32,
    /// Where in the mesh's pictures it lies.
    uv: [2]f32,
};

/// So many of them a mesh is looked at in: a line of 1 cm on a panel of 1 m has 10 or more.
pub const mark_count = 2048;

/// How much of a mesh glows by the picture it wears, in square metres and close together:
/// `marks` are places all over its `area`, `lights` how bright the picture is at each. Two
/// lines painted on a wall show what two such strips do, the lit windows of a house the
/// windows of one floor, a picture that glows all over what `shown` says.
pub fn painted(marks: []const Mark, lights: []const f32, area: f32, scale: [3]f32) f32 {
    var all: f32 = 0;
    for (lights) |light| all += light;
    if (!(all > 0)) return 0;
    var most: f32 = 0;
    var passed: f32 = 0;
    var next = all / places_looked_from * 0.5;
    for (marks, lights) |mark, light| {
        passed += light;
        if (passed < next) continue;
        while (next <= passed) next += all / places_looked_from;
        most = @max(most, paintedAround(mark.at, marks, lights, scale));
    }
    return most * area / @as(f32, @floatFromInt(marks.len));
}

/// From so many of the places that glow it is counted what else does near them.
const places_looked_from = 8;

fn paintedAround(at: [3]f32, marks: []const Mark, lights: []const f32, scale: [3]f32) f32 {
    var along: [3]Glowing = @splat(.{});
    var against: [3]Glowing = @splat(.{});
    for (marks, lights) |mark, light| {
        if (light == 0) continue;
        var near = true;
        for (mark.at, at, scale) |there, here, larger| near = near and @abs((there - here) * larger) <= reach / 2;
        if (!near) continue;
        for (&along, &against, mark.outward) |*front, *back, faces| (if (faces > 0) front else back).add(@abs(faces), light);
    }
    var most: f32 = 0;
    for (0..3) |axis| most = @max(most, @max(along[axis].size(), against[axis].size()) * across(scale, axis));
    return most;
}

/// Places that glow by different amounts, and how many as bright as the brighter ones
/// they come to: a dim picture around a bright line adds little.
const Glowing = struct {
    light: f32 = 0,
    squares: f32 = 0,

    fn add(self: *Glowing, much: f32, light: f32) void {
        self.light += much * light;
        self.squares += much * light * light;
    }

    fn size(self: Glowing) f32 {
        return if (self.squares > 0) self.light * self.light / self.squares else 0;
    }
};

/// How much larger a surface that looks along `axis` stands in the world.
fn across(scale: [3]f32, axis: usize) f32 {
    return @abs(scale[(axis + 1) % 3] * scale[(axis + 2) % 3]);
}

/// The same as `shown` where `matrix` stands it.
pub fn shownAt(faces: Faces, sides: [3]f32, matrix: math.Mat) f32 {
    return shown(faces, sides, scaleOf(matrix));
}

/// How much larger `matrix` makes a thing along each of its own axes.
pub fn scaleOf(matrix: math.Mat) [3]f32 {
    var scale: [3]f32 = undefined;
    for (&scale, 0..) |*length, axis| {
        const row: [4]f32 = matrix[axis];
        length.* = @sqrt(row[0] * row[0] + row[1] * row[1] + row[2] * row[2]);
    }
    return scale;
}

/// The part of its glow that something throws which shows `metres` square of itself.
/// All of it when that is no number: nobody's light is lost for a broken mesh.
pub fn share(metres: f32) f32 {
    if (!(metres < all_from)) return 1;
    const along = @max((metres - none_below) / (all_from - none_below), 0);
    return along * along * (3 - 2 * along);
}

test {
    _ = @import("glow_share_tests.zig");
}
