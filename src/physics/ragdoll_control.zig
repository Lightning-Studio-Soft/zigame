//! **What a script, the agent and the game do to a character that can fall**
//! (docs/PHYSICS.md → "A character that falls"): find it from what carries it,
//! name a part of it, push it, make it fall, and get it up again. The
//! component says what is wanted; the simulation's next step does it.
const std = @import("std");
const math = @import("../math/vec.zig");
const world_mod = @import("../ecs/world.zig");
const components = @import("../components/mod.zig");
const gltf = @import("../assets/gltf.zig");
const body_sample = @import("../animation/body_sample.zig");
const library_mod = @import("../animation/library.zig");
const world_matrices = @import("../scene/world_matrices.zig");
const body_cache = @import("body_cache.zig");
const body_plan = @import("body_plan.zig");
const PhysicsWorld = @import("world.zig").PhysicsWorld;

const World = world_mod.World;
const Entity = world_mod.Entity;
const Vec = math.Vec;

/// A push on one part of a character.
pub const Push = struct {
    /// Newton-seconds, in the world.
    impulse: Vec,
    /// Which part; the pelvis is 0.
    part: u8 = 0,
    /// Where in the world. Null: the middle of the part.
    point: ?Vec = null,
};

/// One character that can fall, as found by `of`.
pub const Character = struct {
    /// The entity with the `Ragdoll`.
    entity: Entity,
    body: *const body_cache.Entry,
    model: *const gltf.Model,

    /// The part `name` means (`body_cache.Entry.partNamed`). Null for none.
    pub fn partNamed(self: *const Character, name: []const u8) ?u8 {
        return self.body.partNamed(self.model, name);
    }

    /// The bone part `part` starts at.
    pub fn boneOf(self: *const Character, part: u8) []const u8 {
        if (part >= self.body.plan.count) return "";
        return self.model.nodes[self.body.plan.parts[part].bone].name;
    }

    /// What a hit on part `part` calls that place: `head`, `left arm`.
    pub fn regionOf(self: *const Character, part: u8) []const u8 {
        if (part >= self.body.plan.count) return "";
        return self.body.regions[part].label();
    }

    /// Why its body can't stand where and how it is drawn now; null when it can.
    pub fn whyNot(self: *const Character, world: *const World) ?[]const u8 {
        return self.body.unfit(world_matrices.worldOf(world, self.entity));
    }
};

/// The character `entity` is or carries, or null: no `Ragdoll` on it or below
/// it, or a model with no skeleton.
pub fn of(world: *const World, library: *library_mod.Library, entity: Entity) ?Character {
    const owner = components.ragdoll_mod.below(world, entity) orelse return null;
    const ragdoll = world.getComponent(owner, components.Ragdoll) orelse return null;
    const mesh = body_sample.meshOf(world, owner) orelse return null;
    const body = library.body(mesh, ragdoll.getBody()) orelse return null;
    const loaded = library.get(mesh) orelse return null;
    return .{ .entity = owner, .body = body, .model = &loaded.model };
}

/// Make it fall now, with the speed its bones have and `thrown` on top; one that
/// lies is pushed where it lies. False when the simulation has no such
/// character (a 2D project, a model that is mirrored or flat), when another
/// machine says whether this one falls (docs/NETWORKING.md → "Characters that
/// fall"), and while a film has it (docs/STORY.md → "Somebody who falls"), as it
/// is for `push` and `getUp`.
pub fn fall(world: *World, simulation: *PhysicsWorld, character: *const Character, thrown: ?Push) bool {
    const ragdoll = ownRagdoll(world, character) orelse return false;
    if (ragdoll.heldAs() != .free) return false;
    if (!simulation.canFall() or character.whyNot(world) != null) return false;
    ragdoll.fall();
    const hit = thrown orelse return true;
    return simulation.pushPart(character.entity, hit.part, hit.impulse, hit.point);
}

/// Push it: one that stands rocks where it is hit, and falls once what pushed
/// it lately comes to `Ragdoll.knock_down`, or to more than its own strength
/// can take; one that lies is moved. True when this push knocked it over.
pub fn push(world: *World, simulation: *PhysicsWorld, character: *const Character, hit: Push) bool {
    const ragdoll = ownRagdoll(world, character) orelse return false;
    if (character.whyNot(world) != null) return false;
    if (!simulation.pushPart(character.entity, hit.part, hit.impulse, hit.point)) return false;
    if (ragdoll.state == .limp or ragdoll.heldAs() != .free) return false;
    const over = simulation.knocksOver(character.entity, ragdoll) orelse unknown: {
        // Not in the simulation before its next step: this is all that pushed it.
        const scale = body_plan.Frame.of(world_matrices.worldOf(world, character.entity)).scale;
        const speed = math.length3(hit.impulse)[0] / @max(character.body.mass * character.body.heavier(ragdoll.mass, scale), 1e-3);
        break :unknown ragdoll.knock_down > 0 and speed >= ragdoll.knock_down;
    };
    if (!over) return false;
    ragdoll.fall();
    return true;
}

/// Get it up from where it lies. False when it doesn't lie.
pub fn getUp(world: *World, character: *const Character) bool {
    const ragdoll = ownRagdoll(world, character) orelse return false;
    if (ragdoll.state != .limp or ragdoll.heldAs() != .free) return false;
    ragdoll.rise();
    return true;
}

/// The character's `Ragdoll`, where this machine is the one that decides.
fn ownRagdoll(world: *World, character: *const Character) ?*components.Ragdoll {
    if (components.ragdoll_mod.isLed(world, character.entity)) return null;
    return world.getComponentMut(character.entity, components.Ragdoll);
}

test {
    _ = @import("ragdoll_control_tests.zig");
}
