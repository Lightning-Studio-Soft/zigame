//! **What a film camera has that the game's own have not** (docs/STORY.md →
//! "The picture"): a mark beside the `Camera` a time line or a conversation
//! films with. It is in the world, so that a rollback has it too, in no file and
//! in no digest. It is read only where the picture is taken: how much of a shot
//! a window shows depends on the window's shape, which is another on every
//! machine, and nothing of the game may depend on that.
const std = @import("std");
const zm = @import("zmath");
const math = @import("../math/vec.zig");
const Transform = @import("../math/transform.zig").Transform;
const world_mod = @import("../ecs/world.zig");

const World = world_mod.World;
const Entity = world_mod.Entity;

/// The narrowest picture a shot without bars is made for, width by height. A
/// window narrower than this shows more above and below, not less beside: whom
/// the shot is about stays in it.
pub const least_shape: f32 = 4.0 / 3.0;

/// How deep what is sharp is, in shares of how far away it is.
const sharp_share: f32 = 0.3;

pub const Lens = struct {
    /// Metres to what is sharp, and how blurred the rest is; 0 for not at all.
    focus: f32 = 10,
    blur: f32 = 0,
    /// The shape of the picture that is seen whole, width by height.
    shape: f32 = least_shape,
    /// How far that holds: 1 on a shot, 0 on the player's own camera, and
    /// between them on the way from one to the other, so that no glide jumps.
    film: f32 = 0,
    /// Its angle of view a step ago (half its height, for a flat one): a frame
    /// drawn between two steps zooms as evenly as it moves.
    before: f32 = 0,
    /// Whose look (`PostProcess`) the picture has, or nobody's in particular.
    look: Entity = world_mod.null_entity,
    /// How often it has cut: a frame is not mixed with the one before a cut.
    cuts: u32 = 0,
    /// What of its place (metres, in the world) and of its turn is the hand that
    /// holds it or a shake, now and a step ago. The camera's own `Transform` has
    /// all of it: that is the game's, the same on every machine.
    swing: [3]f32 = .{ 0, 0, 0 },
    lean: [4]f32 = .{ 0, 0, 0, 1 },
    swing_before: [3]f32 = .{ 0, 0, 0 },
    lean_before: [4]f32 = .{ 0, 0, 0, 1 },

    /// How many times as tall as the shot says the picture is in a window of
    /// this shape, so that all of its width is in it.
    pub fn taller(self: Lens, aspect: f32) f32 {
        if (!(aspect > 0) or !(self.film > 0)) return 1;
        return 1 + self.film * (@max(1, self.shape / aspect) - 1);
    }

    /// The angle of view, top to bottom, in radians: `angle` made that much taller.
    pub fn angleIn(self: Lens, angle: f32, aspect: f32) f32 {
        const times = self.taller(aspect);
        return if (times == 1) angle else 2 * std.math.atan(@tan(angle * 0.5) * times);
    }

    /// **Where a picture is drawn from for somebody who wants `share` of the
    /// shake** (`ecs/viewer.zig`): `place` is the camera's own in the world, in a
    /// frame that is `alpha` of the way from the step before to the last one.
    pub fn shownAt(self: Lens, place: Transform, share: f32, alpha: f32) Transform {
        const less = 1 - std.math.clamp(share, 0, 1);
        if (less == 0) return place;
        var out = place;
        var swing: [3]f32 = undefined;
        for (&swing, self.swing_before, self.swing) |*lane, before, now| lane.* = (before + (now - before) * alpha) * less;
        out.position -= math.Vec{ swing[0], swing[1], swing[2], 0 };
        const lean = math.slerp(zm.loadArr4(self.lean_before), zm.loadArr4(self.lean), alpha);
        const back = math.slerp(math.qidentity, zm.inverse(lean), less);
        out.rotation = zm.normalize4(math.qmul(back, place.rotation));
        return out;
    }

    /// Metres of depth that are sharp.
    pub fn depth(self: Lens) f32 {
        return @max(self.focus * sharp_share, 0.05);
    }
};

/// The lens of a camera a story films with, or null for one of the game's.
pub fn of(world: *const World, camera: Entity) ?Lens {
    const lens = world.getComponent(camera, Lens) orelse return null;
    return lens.*;
}

/// How often any film of this world has cut. Another number than the frame
/// before had: another picture.
pub fn cutsIn(world: *const World) u32 {
    var sum: u32 = 0;
    for (world.entitiesWith(Lens)) |entity| sum +%= world.getComponent(entity, Lens).?.cuts;
    return sum;
}

test {
    _ = @import("film_lens_tests.zig");
}
