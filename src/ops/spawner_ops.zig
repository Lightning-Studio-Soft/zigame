//! **The ops layer's side of the `Spawner`** (`components/spawner.zig`,
//! docs/PROJECT_FORMAT.md → "Spawners"): the starting velocity a variation
//! row gives a copy, handed to its body once the physics step has made it;
//! the variation rows checked at every door that sets a component; and
//! `unpack_spawner`, which turns a burst into ordinary entities.
const std = @import("std");
const api = @import("api.zig");
const ops_mod = @import("ops.zig");
const components = @import("../components/mod.zig");
const physics = @import("../physics/physics.zig");
const world_mod = @import("../ecs/world.zig");
const component_meta = @import("../ecs/component_meta.zig");
const script_ops = @import("script_ops.zig");
const scene_ops = @import("scene_ops.zig");

const spawner_mod = components.spawner_mod;
const Spawner = spawner_mod.Spawner;
const SpawnCopy = spawner_mod.SpawnCopy;
const World = world_mod.World;
const ComponentMeta = component_meta.ComponentMeta;
const Entity = api.Entity;
const Session = ops_mod.Session;
const log = @import("../util/log.zig").scoped(.ops);

fn from(ctx: *anyopaque) *Session {
    return @ptrCast(@alignCast(ctx));
}

/// **Give each new copy the velocity its variation row drew**, right after
/// `sync` made its body and before the step moves it: the tick calls this
/// once a frame. A copy without a body yet keeps waiting; one given its
/// velocity is never touched again.
pub fn launchCopies(simulation: *physics.PhysicsWorld, world: *World) void {
    for (world.entitiesWith(SpawnCopy)) |copy| {
        const marker = world.getComponent(copy, SpawnCopy) orelse continue;
        if (!marker.launch) continue;
        if (!simulation.hasBody(copy)) continue;
        _ = simulation.setVelocity(copy, marker.velocity);
        if (world.getComponentMut(copy, SpawnCopy)) |writable| writable.launch = false;
    }
}

/// Whether `bytes` (a component of kind `meta`) are a `Spawner` whose
/// variation rows name something they cannot vary; the reason is in
/// `reason`. Any other component passes.
pub fn badRows(self: *const Session, meta: *const ComponentMeta, bytes: [*]const u8, reason: *spawner_mod.layout.Reason) bool {
    if (meta.type_id != components.typeId(Spawner)) return false;
    const spawner: *const Spawner = @ptrCast(@alignCast(bytes));
    return !spawner_mod.layout.check(&self.registry, spawner.variationRows(), reason);
}

/// `badRows` as an `api.Error`, the reason logged: what `set_component`
/// and `spawn` answer for a row naming a component or field that is not there.
pub fn refuseBadRows(self: *const Session, meta: *const ComponentMeta, bytes: [*]const u8) api.Error!void {
    var reason: spawner_mod.layout.Reason = .{};
    if (!badRows(self, meta, bytes, &reason)) return;
    log.err("invalid field: {s}", .{reason.text()});
    return error.InvalidField;
}

const Claim = struct {
    session: *Session,
    spawner: Entity,

    fn each(ctx: *anyopaque, copy: Entity) void {
        const self: *Claim = @ptrCast(@alignCast(ctx));
        scene_ops.claimLike(self.session, copy, self.spawner);
    }
};

/// Put every copy of `spawner` in the spawner's scene (`spawn_now`); while
/// the editor is stopped, also take their markers off, so what the verb made
/// is the scene's own, saved like anything else.
pub fn claimCopies(self: *Session, spawner: Entity) void {
    var claim: Claim = .{ .session = self, .spawner = spawner };
    if (self.play_state == .stopped) {
        spawner_mod.unmark(&self.world, spawner, .{ .ctx = &claim, .call = Claim.each });
        return;
    }
    for (self.world.entitiesWith(SpawnCopy)) |copy| {
        const marker = self.world.getComponent(copy, SpawnCopy) orelse continue;
        if (marker.spawner == spawner) Claim.each(&claim, copy);
    }
}
/// `unpack_spawner`: the burst's copies made now, as ordinary entities the
/// scene saves, where the editor drew them; the spawner's burst goes to 0.
/// Stopped only: a running game's copies go at Stop whatever happens.
pub fn opUnpackSpawner(ctx: *anyopaque, entity: Entity) api.Error!api.UnpackedSpawner {
    const self = from(ctx);
    if (!self.world.isAlive(entity)) return .{ .refused = "no such entity" };
    const settings = self.world.getComponent(entity, Spawner) orelse return .{ .refused = "that entity has no Spawner" };
    if (self.play_state != .stopped) return .{ .refused = "stop the game first: unpacking changes the scene, and a running game's copies go at Stop" };
    if (settings.burst == 0) return .{ .refused = "its burst is 0: there are no copies to unpack (spawn_now makes one at a time)" };
    var context = script_ops.behaviourContext(self);
    // Each copy joins the spawner's scene, as a copy made in play does.
    var claim: Claim = .{ .session = self, .spawner = entity };
    const made = spawner_mod.unpack(&context, entity, .{ .ctx = &claim, .call = Claim.each });
    const first = made.first orelse return .{ .refused = "nothing was made: the spawner has no template (prefab or prefab_path)" };
    self.recordEvent(.spawn, first, "{}");
    log.info("unpack_spawner: {d} entities from spawner {d}", .{ made.count, entity });
    return .{ .copies = made.count, .first = first };
}

test {
    _ = @import("spawner_ops_tests.zig");
}
