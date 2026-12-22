//! **Fine ground under hands and feet** (docs/PROCGEN.md → "Streaming"). A
//! `Planet` or a `TerrainVolume` is meshed coarser the further the camera is,
//! and the coarser rock is centimetres away from the one a hand took hold of.
//! So where a limb of a `LimbIk` holds on, or is going, the ground is the finest
//! there is, however far the camera is.
//!
//! The holds are read off the components, so they are the same after a loaded
//! save and on every peer, and twice a tick: with the rest of the ground, before
//! the step, and again when the scripts have said where the limbs go, before the
//! limbs look for it (`tick_ops.zig`).
const std = @import("std");
const ops_mod = @import("ops.zig");
const procgen_ops = @import("procgen_ops.zig");
const voxel_ground_ops = @import("voxel_ground_ops.zig");
const components = @import("../components/mod.zig");
const chunk_world = @import("../procgen/chunk_world.zig");
const edits_mod = @import("../procgen/edits.zig");
const planet = @import("../procgen/planet.zig");
const hierarchy = @import("../scene/hierarchy.zig");
const log = @import("../util/log.zig").scoped(.procgen);

const Session = ops_mod.Session;
const Box = edits_mod.Box;
const Limb = components.limb_ik_mod.Limb;

/// How far around a hold the ground is fine, metres for a character at scale 1:
/// what the fingers close on, and what is met on the last way there.
const around: f32 = 0.5;
/// The most holds looked after, those nearest to the camera: a crowd of climbers
/// far away costs no more than these.
pub const most: usize = 64;

/// A place a limb holds or looks for, in the world: the way of its cast.
const Hold = struct {
    from: [3]f32,
    to: [3]f32,
    reach: f32,
    distance: f32,
};

/// The nearest `most` holds, nearest first.
const Holds = struct {
    items: [most]Hold = undefined,
    count: usize = 0,
    camera: ?[3]f32,

    fn add(self: *Holds, from: [3]f32, to: [3]f32, reach: f32) void {
        var hold = Hold{ .from = from, .to = to, .reach = reach, .distance = 0 };
        if (self.camera) |camera| hold.distance = chunk_world.distanceToBox(camera, .{ .min = from, .max = from });
        // What is no place at all is no hold.
        if (!std.math.isFinite(hold.distance)) return;
        var index = self.count;
        while (index > 0 and self.items[index - 1].distance > hold.distance) index -= 1;
        if (index == most) return;
        const last: usize = @min(self.count, most - 1);
        std.mem.copyBackwards(Hold, self.items[index + 1 .. last + 1], self.items[index..last]);
        self.items[index] = hold;
        self.count = last + 1;
    }

    fn of(session: *Session) Holds {
        var self = Holds{ .camera = procgen_ops.cameraFocus(session) };
        const world = &session.world;
        for (world.entitiesWith(components.LimbIk)) |entity| {
            const ik = world.getComponent(entity, components.LimbIk) orelse continue;
            if (!ik.enabled) continue;
            const scale = hierarchy.worldTransform(world, entity).scale;
            const reach = around * @max(1, @abs(scale[0]), @abs(scale[1]), @abs(scale[2]));
            for (ik.list()) |*limb| self.addLimb(limb, reach);
        }
        return self;
    }

    fn addLimb(self: *Holds, limb: *const Limb, reach: f32) void {
        const goal = lanesOf(limb.goal);
        if (limb.planted or limb.stepping()) self.add(goal, goal, reach);
        const target = lanesOf(limb.target);
        switch (limb.mode) {
            .free => {},
            .reach => self.add(target, target, reach),
            .find => {
                const cast = lanesOf(limb.cast);
                var from = target;
                var to = target;
                for (0..3) |axis| {
                    from[axis] -= cast[axis] * 0.5;
                    to[axis] += cast[axis] * 0.5;
                }
                self.add(from, to, reach);
            },
        }
    }
};

fn lanesOf(place: @Vector(4, f32)) [3]f32 {
    return .{ place[0], place[1], place[2] };
}

/// The box around a hold where the instance's chunks are.
fn boxOf(session: *Session, instance: *const planet.Instance, hold: Hold) Box {
    const from = procgen_ops.toLocal(session, instance.entity, hold.from);
    const to = procgen_ops.toLocal(session, instance.entity, hold.to);
    var box: Box = undefined;
    for (0..3) |axis| {
        box.min[axis] = @min(from[axis], to[axis]) - hold.reach;
        box.max[axis] = @max(from[axis], to[axis]) + hold.reach;
    }
    return box;
}

/// From the tick, before the ground is chosen: every world is told where the
/// limbs hold on.
pub fn tell(session: *Session) void {
    var instances = session.procgen.registry.iterator();
    const first = instances.next() orelse return;
    const holds = Holds.of(session);
    var instance = first.*;
    while (true) {
        _ = tellOne(session, instance, &holds);
        instance = (instances.next() orelse return).*;
    }
}

/// From the tick, once the scripts have said where the limbs go and before those
/// look: the ground there is fine from here on.
pub fn tellAgain(session: *Session) void {
    var instances = session.procgen.registry.iterator();
    if (session.procgen.registry.count() == 0) return;
    const holds = Holds.of(session);
    var other = false;
    while (instances.next()) |entry| {
        const instance = entry.*;
        if (!tellOne(session, instance, &holds)) continue;
        const reach = voxel_ground_ops.reach_chunks * instance.world.chunkSize(0);
        instance.world.updateNear(instance.world.camera, reach) catch |err| log.warn("entity {d}: build failed ({s})", .{ instance.entity, @errorName(err) });
        other = true;
    }
    if (other) voxel_ground_ops.wantedAgain(session);
}

/// Answers whether that is other ground than before.
fn tellOne(session: *Session, instance: *planet.Instance, holds: *const Holds) bool {
    var boxes: [most]Box = undefined;
    for (holds.items[0..holds.count], boxes[0..holds.count]) |hold, *box| box.* = boxOf(session, instance, hold);
    return instance.world.keepFine(boxes[0..holds.count]) catch |err| {
        log.warn("entity {d}: the ground under its climbers is not kept fine ({s})", .{ instance.entity, @errorName(err) });
        return false;
    };
}

/// The game is over, or another world is here: nobody holds on to anything.
pub fn letGo(session: *Session) void {
    var instances = session.procgen.registry.iterator();
    while (instances.next()) |entry| _ = entry.*.world.keepFine(&.{}) catch false;
}

test {
    _ = @import("held_ground_ops_tests.zig");
}
