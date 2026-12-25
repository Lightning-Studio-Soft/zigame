//! **A character's body, drawn over it** (docs/PHYSICS.md → "A body from a
//! skeleton"): the shape of each part, and how far each joint bends.
//!
//! - A part is coloured by the side of the body it is on: **blue on the
//!   character's own left, orange on its right, white in the middle**, every
//!   second one down a limb darker, so two neighbours never run together.
//! - At each joint a **yellow** wedge is the range it bends about its axis and
//!   a **pink** arc the range sideways, both from where the joint's part above
//!   holds it: a part outside its wedge is a joint past its limit.
//!
//! The pictures of a body at rest (`ops/body_picture.zig`) and the debug draw
//! of one that moves use the same strokes.
const std = @import("std");
const math = @import("../math/vec.zig");
const pen_mod = @import("pen.zig");
const body_plan = @import("../physics/body_plan.zig");

const Vec = math.Vec;
const Quat = math.Quat;
const Pen = pen_mod.Pen;
const Color = pen_mod.Color;

pub const left_color: Color = .{ 0.25, 0.62, 1.0, 1 };
pub const right_color: Color = .{ 1.0, 0.55, 0.16, 1 };
pub const middle_color: Color = .{ 0.97, 0.97, 0.94, 1 };
pub const bend_color: Color = .{ 1.0, 0.87, 0.2, 1 };
pub const side_color: Color = .{ 0.98, 0.45, 0.85, 1 };

/// Every second part down a limb is this much darker.
const second_shade = 0.62;
/// A part this near the middle of the body, as a share of its reach, is on no side.
const middle_share = 0.03;
/// How long a joint's wedge is, as a share of its part.
const wedge_share = 0.42;
/// A range narrower than this (radians) is not drawn: the joint doesn't bend that way.
const least_range = 0.035;

/// From the model's frame to the world: turned, sized, moved.
pub const Frame = body_plan.Frame;

/// What to draw, and how the character stands.
pub const Look = struct {
    /// The character's own left, in the model's frame (`Rig.left`).
    left: Vec = .{ 1, 0, 0, 0 },
    joints: bool = true,
};

/// Draw `plan` with its parts at `places`.
pub fn draw(pen: *Pen, plan: *const body_plan.Plan, places: []const body_plan.Place, frame: Frame, look: Look) !void {
    for (plan.list(), 0..) |*part, index| {
        try shape(pen, part, places[index], frame, colorOf(plan, index, look.left));
    }
    if (!look.joints) return;
    for (plan.list(), 0..) |*part, index| {
        if (part.above != body_plan.no_part) try joint(pen, part, places[index].at, places[part.above].turn, frame);
    }
}

/// The colour of part `index` (see the file comment).
pub fn colorOf(plan: *const body_plan.Plan, index: usize, left: Vec) Color {
    const first = &plan.parts[0];
    var reach: f32 = 0;
    for (plan.list()) |*part| reach = @max(reach, math.length3(part.origin - first.origin)[0]);
    const part = &plan.parts[index];
    const aside = math.dot3(part.origin + part.middle - first.origin - first.middle, left)[0];
    var color = if (aside > middle_share * reach) left_color else if (aside < -middle_share * reach) right_color else middle_color;
    var deep: usize = 0;
    var walk = part.above;
    while (walk != body_plan.no_part) : (walk = plan.parts[walk].above) deep += 1;
    if (deep % 2 == 1) {
        for (color[0..3]) |*lane| lane.* *= second_shade;
    }
    return color;
}

fn shape(pen: *Pen, part: *const body_plan.Placed, place: body_plan.Place, frame: Frame, color: Color) !void {
    const centre = frame.point(place.point(part.middle));
    const turn = math.qmul(math.qmul(part.turn, place.turn), frame.turn);
    const half = math.vec3(part.half[0], part.half[1], part.half[2]) * math.splat3(frame.scale);
    const radius = part.radius * frame.scale;
    switch (part.shape) {
        .sphere => try pen.sphere(centre, radius, color, .solid),
        .capsule => try pen.capsule(centre, turn, radius, half[1], color, .solid),
        .box => try pen.box(centre, turn, half, color, .solid),
    }
}

/// The two ranges of a joint at `at`, held by a part turned by `held`.
fn joint(pen: *Pen, part: *const body_plan.Placed, at: Vec, held: Quat, frame: Frame) !void {
    const limits = &part.joint;
    const turn = math.qmul(held, frame.turn);
    const along = math.rotate(turn, limits.along);
    const centre = frame.point(at);
    const radius = wedge_share * part.farthest() * frame.scale;
    // +bend takes the part away from `square`, +side toward `across`.
    if (limits.bend[1] - limits.bend[0] > least_range) {
        const toward = -math.rotate(turn, limits.square);
        try pen.arc(centre, along, toward, radius, limits.bend[0], limits.bend[1], arcSegments(limits.bend), bend_color, .solid);
        for (limits.bend) |angle| {
            const end = along * math.splat3(@cos(angle)) + toward * math.splat3(@sin(angle));
            try pen.line(centre, centre + end * math.splat3(radius), bend_color, .solid);
        }
    }
    if (limits.side[1] - limits.side[0] > least_range) {
        const toward = math.rotate(turn, limits.across);
        try pen.arc(centre, along, toward, radius, limits.side[0], limits.side[1], arcSegments(limits.side), side_color, .solid);
    }
}

fn arcSegments(range: [2]f32) usize {
    return @max(3, @as(usize, @intFromFloat(@round((range[1] - range[0]) / std.math.tau * @as(f32, pen_mod.circle_segments)))));
}

test {
    _ = @import("body_draw_tests.zig");
}
