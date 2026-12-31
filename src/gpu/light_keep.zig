//! **What the picture of the light keeps for the next one** (docs/RENDERING.md → "The picture of the light",
//! `shaders/light_keep.wgsl`). A texel asks the probes once in a few pictures, and between those it has what the texel
//! had that showed the same place in the picture before. Here is what the shader has to know of that picture: how its
//! camera stood, and that it was of the same light.
//!
//! A picture that has to be the same whatever was drawn before it (`Memory.pictures` = 1: a still, one of a film, a
//! reflection probe's) asks for every texel. ⚠ A window's picture drawn between two of a film would else be the one
//! before, and the film another one each time.
const std = @import("std");
const light_probes = @import("light_probes.zig");
const shadow_contact = @import("shadow_contact.zig");
const Box = @import("trace_bvh.zig").Box;
const Movers = @import("light_movers.zig");

/// `ProbeKeepView` in light_keep.wgsl.
pub const View = extern struct {
    before: shadow_contact.Frame,
    moved: [4]f32,
    now: [4]u32,
    /// Of each level its lowest corner, and then its highest one.
    anew: [2 * light_probes.most_levels][4]f32,
    /// Who is on their way, as many as `now[2]` says.
    movers: [Movers.most]Movers.Mover,
    limbs: [Movers.most_known]Movers.Limb,
};

/// The most pictures a texel can have its light for: its age is told in two bits.
pub const most_pictures = 4;

/// What a picture says of itself.
pub const Memory = struct {
    /// What its light is of: the light of another field of probes, or of one that began anew, is not this one's.
    of: u32 = 0,
    /// How far the world's origin has come, in metres.
    origin: [3]f64 = @splat(0),
    /// After how many pictures a texel asks again. With 1 every texel asks in every picture.
    pictures: u32 = 1,
    /// Where probes of each level have just gone to another place (`LightProbes.placedAnew`): all around them ask. ⚠ The light
    /// of those leaps in one picture, and beside a door that has just closed one saw the old one for a picture more.
    anew: [light_probes.most_levels]Box = @splat(light_probes.nowhere),
    /// Who is on their way, and their limbs (`light_movers.zig`). They have nothing to do with the picture before.
    movers: []const Movers.Mover = &.{},
    limbs: []const Movers.Limb = &.{},
};

/// The picture before, for as long as its texels are there.
pub const Before = struct {
    frame: shadow_contact.Frame,
    of: u32,
    origin: [3]f64,
};

/// How the shader finds the texels of the picture `before` in the one that `frame` shows.
pub fn viewOf(before: ?*const Before, frame: *const shadow_contact.Frame, memory: Memory) View {
    var view = View{ .before = frame.*, .moved = @splat(0), .now = .{ std.math.clamp(memory.pictures, 1, most_pictures), 0, 0, 0 }, .anew = @splat(@splat(0)), .movers = @splat(.{ .middle = @splat(0), .half = @splat(0), .way = @splat(0) }), .limbs = @splat(.{ .middle = @splat(0), .turn = @splat(0), .half = @splat(0) }) };
    view.now[2] = @intCast(memory.movers.len);
    @memcpy(view.movers[0..memory.movers.len], memory.movers);
    @memcpy(view.limbs[0..memory.limbs.len], memory.limbs);
    const was = before orelse return view;
    if (memory.pictures <= 1 or was.of != memory.of) return view;
    view.before = was.frame;
    for (view.moved[0..3], frame.rays.eye[0..3], was.frame.rays.eye[0..3], memory.origin, was.origin) |*metres, here, there, origin, before_it| {
        metres.* = @floatCast(@as(f64, here) - there + origin - before_it);
    }
    view.moved[3] = 1;
    for (memory.anew, 0..) |box, level| {
        view.anew[2 * level][0..3].* = box.min;
        view.anew[2 * level + 1][0..3].* = box.max;
        if (box.min[0] <= box.max[0]) view.now[1] = @intCast(level + 1);
    }
    return view;
}

test {
    _ = @import("light_keep_tests.zig");
    _ = @import("light_keep_render_tests.zig");
}
