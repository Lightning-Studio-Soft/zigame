//! **The Session's physics** (docs/PHYSICS.md): a fresh physics world on
//! every reset, the project's physics settings, and the physics kit's ops
//! — a ragdoll written into the scene, a Breakable broken, an active
//! ragdoll's pose. `Session` wires them into its vtable.
const std = @import("std");
const api = @import("api.zig");
const ops_mod = @import("ops.zig");
const math = @import("../math/vec.zig");
const components = @import("../components/mod.zig");
const procgen_ops = @import("procgen_ops.zig");
const physics = @import("../physics/physics.zig");
const Entity = api.Entity;
const Allocator = std.mem.Allocator;
const log = @import("../util/log.zig").scoped(.ops);

const Session = ops_mod.Session;

fn from(ctx: *anyopaque) *Session {
    return @ptrCast(@alignCast(ctx));
}

/// Log the detail of a failure and return its `api.Error`.
fn fail(comptime what: []const u8, detail: anytype, mapped: api.Error) api.Error {
    log.err(what ++ ": {s}", .{detail});
    return mapped;
}

/// Drop every physics body — and every crowd's rows, for the same reason.
/// The world they were mirroring is about to be replaced (Stop restores
/// the snapshot, a scene load brings a new world), so the bodies describe
/// entities that will not exist; the next tick's `sync` rebuilds them from
/// whatever the world holds then (the crowds with their starting units).
pub fn resetPhysics(self: *Session) void {
    if (self.physics) |simulation| simulation.reset();
    procgen_ops.onReset(self);
    // The kit's links and pending pieces describe that world too.
    if (self.kit) |*kit| kit.reset();
    self.crowds.reset();
    self.cloths.reset();
    self.waters.reset();
    self.nav.reset();
    self.nav_asking.reset();
    self.effects.clear();
}

/// The `getPhysicsSettings` op: `Session.ops()` calls it through the vtable.
pub fn opGetPhysicsSettings(ctx: *anyopaque, allocator: Allocator) api.Error![]u8 {
    const self = from(ctx);
    const bytes = self.project.readFile(allocator, "project.json", 1 << 20) catch return error.IoFailed;
    defer allocator.free(bytes);
    const parsed = @import("../project/manifest.zig").parse(allocator, bytes) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.InvalidField,
    };
    defer parsed.deinit();
    const value = parsed.value.physicsSettings() catch return error.InvalidField;
    var writer: std.Io.Writer.Allocating = .init(allocator);
    defer writer.deinit();
    std.json.Stringify.value(value, .{ .whitespace = .indent_2 }, &writer.writer) catch return error.OutOfMemory;
    return writer.toOwnedSlice();
}

/// The `setPhysicsSettings` op: `Session.ops()` calls it through the vtable.
pub fn opSetPhysicsSettings(ctx: *anyopaque, json: []const u8) api.Error!void {
    const self = from(ctx);
    if (self.play_state != .stopped) return error.PlayInProgress;
    const model = @import("../project/physics_settings.zig");
    const patch = model.manifestPatch(self.allocator, json) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => fail("set_physics_settings", "expected mode, gravity and/or collision settings", error.InvalidField),
    };
    defer self.allocator.free(patch);
    const candidate = self.project.manifestWithPatch(self.allocator, patch) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.InvalidManifest, error.InvalidManifestKey => error.InvalidField,
        else => error.IoFailed,
    };
    defer self.allocator.free(candidate);
    const parsed = @import("../project/manifest.zig").parse(self.allocator, candidate) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => fail("set_physics_settings", "invalid mode, gravity, layer names or ignored pairs", error.InvalidField),
    };
    defer parsed.deinit();
    const value = parsed.value.physicsSettings() catch return error.InvalidField;
    const replacement = physics.PhysicsWorld.createConfigured(self.allocator, self.project.root, value) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => fail("set_physics_settings", "could not prepare the requested simulation", error.NotSupported),
    };
    errdefer replacement.destroy();
    self.project.replaceManifest(candidate) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.InvalidManifest => error.InvalidField,
        else => error.IoFailed,
    };
    installPhysics(self, replacement);
}

/// Make `replacement` the session's simulation (the scripts' too),
/// destroy the one it replaces and let the physics kit forget its bodies.
/// Stopped only: what `set_physics_settings` and a hand edit of
/// `project.json` (`hot_reload_ops`) both end in.
pub fn installPhysics(self: *Session, replacement: *physics.PhysicsWorld) void {
    procgen_ops.forgetPhysics(self);
    const previous = self.physics;
    self.physics = replacement;
    if (self.scripts) |scripts| scripts.physics = replacement;
    if (self.kit) |*kit| {
        kit.reset();
        // Its table may stand in the memory of the one that goes.
        kit.ropes.standIn(self.allocator) catch {};
    }
    if (previous) |simulation| simulation.destroy();
}

/// `make_ragdoll` (docs/PHYSICS.md -> "Ragdolls"): the humanoid written
/// as ordinary entities, exactly as `spawn` writes one — no checkpoint of
/// its own (the CLI saves the scene, the agent ends its turn in one).
pub fn opMakeRagdoll(ctx: *anyopaque, request: api.MakeRagdollRequest) api.Error!Entity {
    const self = from(ctx);
    if (!std.math.isFinite(request.height) or request.height < 0.3 or request.height > 10) {
        return fail("make_ragdoll", "height is metres, 0.3 to 10", error.InvalidField);
    }
    if (!std.math.isFinite(request.mass) or !(request.mass > 0)) {
        return fail("make_ragdoll", "mass is kilograms, more than 0", error.InvalidField);
    }
    if (request.parent) |parent| {
        if (!self.world.isAlive(parent)) return fail("make_ragdoll", "the parent is not in the scene", error.NotFound);
    }
    const at = request.position orelse [3]f32{ 0, 0, 0 };
    const made = physics.ragdoll.spawnHumanoid(&self.world, .{
        .at = math.vec3(at[0], at[1], at[2]),
        .height = request.height,
        .mass = request.mass,
        .name = request.name orelse "Ragdoll",
        .parent = request.parent orelse @import("../ecs/sparse_set.zig").null_entity,
    }) catch return error.OutOfMemory;
    self.recordEvent(.spawn, made.root, "{}");
    log.info("made a ragdoll: {d} \"{s}\" ({d} bodies)", .{ made.root, request.name orelse "Ragdoll", made.parts.len });
    return made.root;
}

/// `break_now` (docs/PHYSICS.md -> "Destruction"): shatter a Breakable
/// whatever hit it. While the simulation is live the pieces get bodies
/// and the intact body's velocity at once; stopped, they are laid down
/// at rest for the next Play to build.
pub fn opBreakNow(ctx: *anyopaque, entity: api.Entity) api.Error!u32 {
    const self = from(ctx);
    if (!self.world.isAlive(entity)) return fail("break_now", "no such entity", error.NotFound);
    const kit = if (self.kit) |*kit| kit else return fail("break_now", "this session has no physics kit", error.NotSupported);
    const live = if (self.play_state != .stopped) self.physics else null;
    const pieces = kit.breakNow(live, &self.world, self.project.root, entity) catch |err| return switch (err) {
        error.NotBreakable => fail("break_now", "that entity has no Breakable", error.InvalidComponent),
        error.AlreadyBroken => fail("break_now", "it already broke", error.InvalidField),
        error.OutOfMemory => error.OutOfMemory,
    };
    log.info("break_now: {d} broke into {d} piece(s)", .{ entity, pieces });
    return pieces;
}

/// `ragdoll_pose` (docs/PHYSICS.md -> "Active ragdolls"): the dials are
/// the component's saved fields, the pose its runtime targets.
pub fn opRagdollPose(ctx: *anyopaque, request: api.RagdollPoseRequest) api.Error!void {
    const self = from(ctx);
    if (!self.world.isAlive(request.entity)) return fail("ragdoll_pose", "no such entity", error.NotFound);
    const skinned = components.ragdoll_mod.below(&self.world, request.entity) != null;
    if (!skinned and !physics.ragdoll_pose.isRagdollRoot(&self.world, request.entity)) {
        return fail("ragdoll_pose", "that entity is not a ragdoll's root (no jointed children)", error.InvalidComponent);
    }
    if (skinned and request.pose_json != null) {
        return fail("ragdoll_pose", "a skinned character holds the pose its clips give it: strength, balance and limp are set here, and pose_bones turns its bones", error.InvalidField);
    }
    for ([_]?f32{ request.strength, request.balance }) |dial| {
        const value = dial orelse continue;
        if (!std.math.isFinite(value) or value < 0 or value > 2) return fail("ragdoll_pose", "strength and balance are 0 to 2", error.InvalidField);
    }
    const root = components.ragdoll_mod.strengthOn(&self.world, request.entity);
    if (self.world.getComponent(root, components.ActiveRagdoll) == null) {
        self.world.setComponent(root, components.ActiveRagdoll, .{}) catch return error.OutOfMemory;
    }
    const doll = self.world.getComponentMut(root, components.ActiveRagdoll).?;
    if (request.strength) |value| doll.strength = value;
    if (request.balance) |value| doll.balance = value;
    if (request.limp) |value| doll.limp = value;
    if (request.pose_json) |json| {
        _ = physics.ragdoll_pose.applyJson(self.allocator, &self.world, request.entity, json) catch |err| return switch (err) {
            error.NoSuchPart => fail("ragdoll_pose", "the pose names a part the ragdoll does not have", error.InvalidField),
            error.InvalidPose => fail("ragdoll_pose", "the pose is an object of part name -> angle, [x, y, z] degrees, {angle|degrees, strength} or null", error.InvalidField),
            error.NoActiveRagdoll => fail("ragdoll_pose", "no ActiveRagdoll on that entity", error.InvalidComponent),
            error.OutOfMemory => error.OutOfMemory,
        };
    }
    log.info("ragdoll_pose: {d}", .{request.entity});
}
