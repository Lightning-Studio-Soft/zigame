//! **Bones turned by hand, laid over the pose** (docs/RENDERING.md → "Bones
//! turned by hand"): what the rows of a character's `PosedBones` make of what
//! its clips and layers play. They come before the limbs, so a hand that
//! reaches bends the arm as it was posed.
//!
//! A row's degrees are about the model's own axes (`rest_frame.zig`). `over`
//! counts from how the bone stands at rest and takes the place of the clip's
//! turn, `add` follows the clip's.
const std = @import("std");
const gltf = @import("../assets/gltf.zig");
const math = @import("../math/vec.zig");
const world_mod = @import("../ecs/world.zig");
const component_meta = @import("../ecs/component_meta.zig");
const components = @import("../components/mod.zig");
const limb_ik = @import("limb_ik.zig");
const rest_frame = @import("rest_frame.zig");
const Pose = @import("pose.zig").Pose;

const Allocator = std.mem.Allocator;
const World = world_mod.World;
const Entity = world_mod.Entity;
const PosedBones = components.PosedBones;

/// One row as its model takes it. Plain bytes, so a pose cache compares and
/// hashes it whole.
pub const Turned = extern struct {
    /// Index into `model.nodes`.
    node: u32,
    /// 1: after the clip's own turn. 0: in its place.
    adds: u32,
    weight: f32,
    reserved: u32 = 0,
    /// What follows the node's own rotation (x, y, z, w).
    turn: [4]f32,
    /// In the frame the node's translation is in.
    move: [4]f32,

    /// What it makes of where its node is and how it is turned.
    pub fn lay(self: *const Turned, model: *const gltf.Model, translation: *math.Vec, rotation: *math.Quat) void {
        const clip = rotation.*;
        const from = if (self.adds != 0) clip else model.nodes[self.node].rest().turn;
        const wanted = math.qmul(from, self.turn);
        rotation.* = if (self.weight < 1) limb_ik.slerpShort(clip, wanted, self.weight) else wanted;
        const move: math.Vec = self.move;
        translation.* += move * math.splat3(self.weight);
    }
};

comptime {
    std.debug.assert(@sizeOf(Turned) == 48);
}

/// The store of `PosedBones`, or null when nobody has one: asked once a tick or
/// a frame, so a world without them pays one lookup in all.
pub fn storeOf(world: *const World) ?*@import("../ecs/erased_store.zig").ErasedStore {
    const store = world.getStore(component_meta.typeId(PosedBones)) orelse return null;
    return if (store.entities().len > 0) store else null;
}

/// The bones of `model` that `entity` has turned, in order; none when there are
/// none. `lag` seconds before now, for a picture between two steps. They live
/// in `scratch`.
pub fn of(scratch: Allocator, world: *const World, entity: Entity, model: *const gltf.Model, lag: f32) []const Turned {
    const posed = world.getComponent(entity, PosedBones) orelse return &.{};
    if (!posed.enabled or posed.list().len == 0) return &.{};
    const out = scratch.alloc(Turned, posed.list().len) catch return &.{};
    var count: usize = 0;
    for (posed.list()) |*live| {
        const row = live.ago(lag);
        const weight = row.weightNow();
        if (!(weight > 0)) continue;
        const node = limb_ik.nodeNamed(model, row.getBone()) orelse continue;
        out[count] = .{
            .node = node,
            .adds = @intFromBool(row.mode == .add),
            .weight = weight,
            .turn = rest_frame.turnIn(model, node, row.turnNow()),
            .move = rest_frame.moveIn(model, node, row.moveNow()),
        };
        count += 1;
    }
    return out[0..count];
}

/// Lay `turns` over `pose`, the first one first.
pub fn apply(model: *const gltf.Model, pose: *Pose, turns: []const Turned) void {
    for (turns) |*turned| {
        pose.takeApart(turned.node);
        turned.lay(model, &pose.translations[turned.node], &pose.rotations[turned.node]);
    }
}

/// One tick: the turns that are on their way get there by `dt` seconds more.
pub fn tick(world: *World, dt: f32) void {
    if (storeOf(world) == null) return;
    for (world.entitiesWith(PosedBones)) |entity| {
        const posed = world.getComponent(entity, PosedBones) orelse continue;
        if (!posed.changes()) continue;
        const live = world.getComponentMut(entity, PosedBones) orelse continue;
        live.advance(dt);
        // The limb that was to have them is gone.
        if (!world.hasComponent(entity, components.LimbIk)) for (live.listMut()) |*row| if (row.isLed()) row.loseLead();
    }
}

test {
    _ = @import("bone_turns_tests.zig");
}
