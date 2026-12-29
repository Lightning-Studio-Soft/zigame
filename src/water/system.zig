//! **The ripples of a World's waters**: the Session's side table over every `Water`
//! one sees into (`Water.isDeep`) that the camera is near, keyed by entity (as
//! `cloth/system.zig` is). docs/RENDERING.md → "Wading".
//!
//! Each step, for each of them:
//!
//! - its square of ripples is laid where the camera looks (`ripples.zig`);
//! - whoever is in it is found: characters by the parts of their bodies in the pose
//!   they are drawn in, what has only a capsule or a collider by that;
//! - each pushes the water by how it moved since the last step (`wading.zig`),
//!   throws some of it and drips when it comes out (`drops.zig`);
//! - the water runs on.
//!
//! The renderer reads it through a hidden `Handle` on the entity
//! (`gpu/world_water.zig`). **For the eye only**: no digest and no save has any of
//! it, a step that runs again leaves it alone, and no rule can ask for it.
const std = @import("std");
const world_mod = @import("../ecs/world.zig");
const components = @import("../components/mod.zig");
const camera_component = @import("../components/camera.zig");
const water_component = @import("../components/water.zig");
const world_matrices = @import("../scene/world_matrices.zig");
const math = @import("../math/vec.zig");
const gltf = @import("../assets/gltf.zig");
const asset_path = @import("../assets/asset_path.zig");
const animation = @import("../animation/animation.zig");
const body_sample = @import("../animation/body_sample.zig");
const body_plan = @import("../physics/body_plan.zig");
const plane_mod = @import("plane.zig");
const ripples = @import("ripples.zig");
const wading = @import("wading.zig");
const drops = @import("drops.zig");
const sound = @import("sound.zig");

const Allocator = std.mem.Allocator;
const World = world_mod.World;
const Entity = world_mod.Entity;
const Water = components.Water;
const Limb = wading.Limb;
const Plane = plane_mod.Plane;

/// The most that wade in one water at once: the nearest to where one looks.
pub const most_figures = 16;
/// How far past the square something is looked for, metres: a whale's middle.
const farthest_middle: f32 = 24;
/// How much longer a part that came out of the water drips, seconds.
const dries: f32 = 1.3;

/// Hidden component on each `Water` that has ripples, for the renderer.
pub const Handle = struct {
    instance: *Instance,
};

/// Somebody in the water, or just out of it.
const Figure = struct {
    limbs: [wading.most_limbs]Limb = undefined,
    count: usize = 0,
    /// How wet each part still is, 1 to 0.
    wet: [wading.most_limbs]f32 = @splat(0),
    seen: u32 = 0,
    /// How hard it pushed the water last, and seconds until it may be heard again.
    pushed: f32 = 0,
    hush: f32 = 0,
    /// Of the model its collider is, measured once.
    bounds: ?gltf.Bounds = null,
};

/// One water's ripples.
pub const Instance = struct {
    entity: Entity,
    field: ripples.Field,
    drops: drops.Drops,
    figures: std.AutoArrayHashMapUnmanaged(Entity, Figure),

    fn clear(self: *Instance) void {
        self.field.clear();
        self.drops.count = 0;
        self.figures.clearRetainingCapacity();
    }
};

/// Something that may be in the water, before its shape is known.
const Near = struct {
    entity: Entity,
    matrix: math.Mat,
    far: f32,
    kind: enum { character, capsule, collider },

    fn before(_: void, one: Near, other: Near) bool {
        if (one.far != other.far) return one.far < other.far;
        return one.entity < other.entity;
    }
};

/// Something in the water that is to be heard.
pub const Heard = struct {
    kind: sound.Kind,
    /// Where, in the world.
    at: [3]f32,
    /// 0 to 1.
    loud: f32,
    /// 1 for a person's leg, less for a larger one.
    pitch: f32,
};

/// How hard water has to be pushed to be heard, and how long one that wades is
/// silent after it was, seconds: a step is one sound.
const heard_from: f32 = 2.4;
const step_seconds: f32 = 0.26;
/// Square metres of water thrown (`wading.Stirred.splash`) that make a splash of it.
const splash_from: f32 = 0.12;
const most_heard = 8;

pub const Waters = struct {
    allocator: Allocator,
    instances: std.AutoArrayHashMapUnmanaged(Entity, *Instance) = .empty,
    stirrer: ?*wading.Stirrer = null,
    near: std.ArrayList(Near) = .empty,
    /// Who is in the water already by the parts of a character on it.
    covered: std.ArrayList(Entity) = .empty,
    dropped: std.ArrayList(Entity) = .empty,
    ticks: u32 = 0,
    /// What the last step has to be heard.
    heard: [most_heard]Heard = undefined,
    heard_count: usize = 0,

    pub fn init(allocator: Allocator) Waters {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *Waters) void {
        self.reset();
        self.instances.deinit(self.allocator);
        if (self.stirrer) |stirrer| self.allocator.destroy(stirrer);
        self.near.deinit(self.allocator);
        self.covered.deinit(self.allocator);
        self.dropped.deinit(self.allocator);
        self.* = undefined;
    }

    /// Forget every ripple (Stop, another scene). The world's handles still name
    /// them: every caller replaces the world right after.
    pub fn reset(self: *Waters) void {
        for (self.instances.values()) |instance| self.destroy(instance);
        self.instances.clearRetainingCapacity();
        self.ticks = 0;
    }

    /// The world was put back as it was some steps ago, and the ripples were not:
    /// each handle names what its entity has now, or goes.
    pub fn rebind(self: *Waters, world: *World) void {
        const holders = world.entitiesWith(Handle);
        // Backwards: a handle removed shortens the list from its end.
        var index = holders.len;
        while (index > 0) {
            index -= 1;
            const entity = holders[index];
            const instance = self.instances.get(entity) orelse {
                world.removeComponent(entity, Handle);
                continue;
            };
            if (world.getComponentMut(entity, Handle)) |handle| handle.instance = instance;
        }
    }

    /// One step of `dt` seconds, the world as it stands at `time`, the clock its
    /// large waves are drawn by.
    pub fn tick(self: *Waters, world: *World, library: ?*animation.Library, time: f32, dt: f32) !void {
        if (!(dt > 0) or !std.math.isFinite(dt)) return;
        self.ticks +%= 1;
        self.heard_count = 0;
        const eye = eyeOf(world);
        try self.sync(world, eye, time);
        for (self.instances.values()) |instance| try self.tickOne(world, library, instance, eye, time, dt);
    }

    /// Give every water that wants ripples and is near its own, and take them from
    /// the rest.
    pub fn sync(self: *Waters, world: *World, eye: ?Eye, time: f32) !void {
        self.dropped.clearRetainingCapacity();
        for (self.instances.keys()) |entity| {
            if (!world.isAlive(entity) or !wants(world, entity, eye, 3, time)) try self.dropped.append(self.allocator, entity);
        }
        for (self.dropped.items) |entity| {
            if (world.isAlive(entity)) world.removeComponent(entity, Handle);
            if (self.instances.fetchSwapRemove(entity)) |removed| self.destroy(removed.value);
        }
        self.dropped.clearRetainingCapacity();
        for (world.entitiesWith(Water)) |entity| {
            if (wants(world, entity, eye, 2, time)) try self.dropped.append(self.allocator, entity);
        }
        for (self.dropped.items) |entity| {
            if (self.instances.get(entity)) |instance| {
                if (world.getComponent(entity, Handle) == null) try world.setComponent(entity, Handle, .{ .instance = instance });
                continue;
            }
            const instance = try self.allocator.create(Instance);
            errdefer self.allocator.destroy(instance);
            instance.entity = entity;
            instance.field.init();
            instance.drops = .empty;
            instance.figures = .empty;
            // Every step that can fail before the table has it.
            try self.instances.ensureUnusedCapacity(self.allocator, 1);
            try world.setComponent(entity, Handle, .{ .instance = instance });
            self.instances.putAssumeCapacity(entity, instance);
        }
    }

    fn destroy(self: *Waters, instance: *Instance) void {
        instance.figures.deinit(self.allocator);
        self.allocator.destroy(instance);
    }

    fn tickOne(self: *Waters, world: *World, library: ?*animation.Library, instance: *Instance, eye: ?Eye, time: f32, dt: f32) error{OutOfMemory}!void {
        const water = world.getComponent(instance.entity, Water) orelse return;
        const plane = Plane.of(world_matrices.worldOf(world, instance.entity), water, time) orelse return;
        const cell = areaOf(water) / @as(f32, @floatFromInt(ripples.side));
        if (cell != instance.field.cell) {
            instance.clear();
            instance.field.cell = cell;
        }
        const focus = if (eye) |seen| seen.focusOn(&plane, areaOf(water)) else [2]f32{ 0, 0 };
        instance.field.follow(focus[0], focus[1], ripples.side / 16);
        const stage: Stage = .{
            .world = world,
            .library = library,
            .plane = plane,
            .waves = water_component.waves(.steady, water),
            .time = time,
            .dt = dt,
            .strength = std.math.clamp(water.ripples, 0, 4),
        };
        try self.gather(&stage, &instance.field);
        for (self.near.items) |*near| try self.wade(&stage, instance, near);
        var index: usize = instance.figures.count();
        while (index > 0) {
            index -= 1;
            if (instance.figures.values()[index].seen != self.ticks) instance.figures.swapRemoveAt(index);
        }
        instance.drops.step(&instance.field, plane.half, dt);
        instance.field.step(dt);
    }

    /// What the last step has to be heard, for whoever has a mixer.
    pub fn sounds(self: *const Waters) []const Heard {
        return self.heard[0..self.heard_count];
    }

    /// A leg is heard when it has pushed its hardest, and not again until the next;
    /// what falls in, at once.
    fn listen(self: *Waters, stage: *const Stage, figure: *Figure, stirred: *const wading.Stirred, now: []const Limb) void {
        figure.hush = @max(figure.hush - stage.dt, 0);
        const before = figure.pushed;
        figure.pushed = stirred.hardest;
        const splashes = stirred.splash > splash_from;
        const stepped = before >= heard_from and stirred.hardest <= before;
        if (figure.hush > 0 or self.heard_count == most_heard or !(splashes or stepped)) return;
        var middle: [3]f32 = @splat(0);
        var thick: f32 = 0;
        var count: f32 = 0;
        for (now) |*limb| {
            if (!limb.isFelt()) continue;
            const at = limb.middle();
            middle[0] += at[0];
            middle[2] += at[2];
            thick += if (limb.shape == .rod) limb.radius else @min(limb.half[0], limb.half[2]);
            count += 1;
        }
        if (count == 0) return;
        figure.hush = if (splashes) 2 * step_seconds else step_seconds;
        self.heard[self.heard_count] = .{
            .kind = if (splashes) .splash else .step,
            .at = stage.plane.outside(.{ middle[0] / count, 0, middle[2] / count }),
            .loud = std.math.clamp((if (splashes) 0.45 + stirred.splash else before * 0.07) * @min(stage.strength, 1.5), 0.05, 1),
            .pitch = std.math.clamp(1.12 - 1.3 * thick / count, 0.55, 1.12),
        };
        self.heard_count += 1;
    }

    /// Who may be in the square, the nearest to its middle first.
    fn gather(self: *Waters, stage: *const Stage, field: *const ripples.Field) error{OutOfMemory}!void {
        self.near.clearRetainingCapacity();
        self.covered.clearRetainingCapacity();
        const world = stage.world;
        for (world.entitiesWith(components.Animator)) |entity| try self.consider(stage, field, entity, .character);
        // A character's parts stand for whatever carries it.
        var kept: usize = 0;
        for (self.near.items) |near| {
            if (bodyOf(stage, near.entity, near.matrix) == null) continue;
            self.near.items[kept] = near;
            kept += 1;
            var at: ?Entity = near.entity;
            var steps: u32 = 0;
            while (at) |entity| : (at = world.getParent(entity)) {
                if (steps == 16) break;
                steps += 1;
                try self.covered.append(self.allocator, entity);
            }
        }
        self.near.shrinkRetainingCapacity(kept);
        for (world.entitiesWith(components.CharacterBody)) |entity| try self.consider(stage, field, entity, .capsule);
        for (world.entitiesWith(components.RigidBody)) |entity| {
            const body = world.getComponent(entity, components.RigidBody) orelse continue;
            if (body.motion == .static or body.is_trigger) continue;
            const collider = world.getComponent(entity, components.Collider) orelse continue;
            if (collider.enabled) try self.consider(stage, field, entity, .collider);
        }
        std.mem.sort(Near, self.near.items, {}, Near.before);
        if (self.near.items.len > most_figures) self.near.shrinkRetainingCapacity(most_figures);
    }

    fn consider(self: *Waters, stage: *const Stage, field: *const ripples.Field, entity: Entity, kind: @FieldType(Near, "kind")) error{OutOfMemory}!void {
        if (kind != .character and std.mem.indexOfScalar(Entity, self.covered.items, entity) != null) return;
        const matrix = world_matrices.worldOf(stage.world, entity);
        const at = stage.plane.within(.{ matrix[3][0], matrix[3][1], matrix[3][2] });
        const from = field.start();
        const half = field.width() * 0.5;
        const off = [2]f32{ at[0] - from[0] - half, at[2] - from[1] - half };
        // Also false for a place no number says.
        if (!(@max(@abs(off[0]), @abs(off[1])) < half + farthest_middle and @abs(at[1]) < farthest_middle)) return;
        try self.near.append(self.allocator, .{ .entity = entity, .matrix = matrix, .far = off[0] * off[0] + off[1] * off[1], .kind = kind });
    }

    fn wade(self: *Waters, stage: *const Stage, instance: *Instance, near: *const Near) error{OutOfMemory}!void {
        var now: [wading.most_limbs]Limb = undefined;
        const known = instance.figures.getPtr(near.entity);
        var bounds: ?gltf.Bounds = if (known) |figure| figure.bounds else null;
        const count = switch (near.kind) {
            .character => limbsOf(stage, near, &now),
            .capsule => capsuleOf(stage, near, &now),
            .collider => colliderOf(stage, near, &bounds, &now),
        };
        if (count == 0) return;
        const figure = known orelse new: {
            const made = try instance.figures.getOrPutValue(self.allocator, near.entity, .{});
            break :new made.value_ptr;
        };
        figure.seen = self.ticks;
        figure.bounds = bounds;
        defer {
            @memcpy(figure.limbs[0..count], now[0..count]);
            figure.count = count;
        }
        if (figure.count != count) {
            // First seen, or another shape: nothing it did is known.
            figure.wet = @splat(0);
            return;
        }
        const stirrer = self.stirrer orelse new: {
            const made = try self.allocator.create(wading.Stirrer);
            self.stirrer = made;
            break :new made;
        };
        const before = figure.limbs[0..count];
        const stirred = stirrer.stir(&instance.field, before, now[0..count], stage.strength, stage.dt);
        self.listen(stage, figure, &stirred, now[0..count]);
        if (stirred.count > 0) instance.drops.throw(&stirred, goes(before, now[0..count], stage.dt), stage.strength, stage.dt);
        for (before, now[0..count], figure.wet[0..count]) |*old, *new, *wet| {
            const lowest = new.lowestPlace();
            if (lowest[1] < 0) {
                wet.* = 1;
                continue;
            }
            wet.* *= @exp(-stage.dt / dries);
            if (wet.* < 0.05 or lowest[1] > 6) continue;
            const from = old.lowestPlace();
            const along = [3]f32{ (lowest[0] - from[0]) / stage.dt, (lowest[1] - from[1]) / stage.dt, (lowest[2] - from[2]) / stage.dt };
            instance.drops.drip(lowest, @max(new.radius, 0.02), along, wet.*, stage.strength, stage.dt);
        }
    }
};

/// What one water's step reads.
const Stage = struct {
    world: *World,
    library: ?*animation.Library,
    plane: Plane,
    waves: [3]water_component.Wave,
    time: f32,
    dt: f32,
    strength: f32,

    /// A place in the world, its height over the water as the large waves lift it
    /// there now.
    fn place(self: *const Stage, at: [3]f32) [3]f32 {
        var out = self.plane.within(at);
        out[1] -= self.plane.lift(&self.waves, out[0], out[2], self.time);
        return out;
    }

    /// The same for a rod in the world. Both ends by the water at its middle: it
    /// is no longer than it is.
    fn rod(self: *const Stage, from: [3]f32, to: [3]f32, radius: f32) Limb {
        var ends = [2][3]f32{ self.plane.within(from), self.plane.within(to) };
        const lift = self.plane.lift(&self.waves, (ends[0][0] + ends[1][0]) * 0.5, (ends[0][2] + ends[1][2]) * 0.5, self.time);
        ends[0][1] -= lift;
        ends[1][1] -= lift;
        return Limb.rod(ends[0], ends[1], radius);
    }

    fn box(self: *const Stage, middle: [3]f32, ways: [3][3]f32, half: [3]f32) Limb {
        var out: Limb = .{ .shape = .box, .from = self.place(middle), .half = half };
        for (&out.ways, ways) |*way, given| way.* = self.plane.turned(given);
        out.to = out.from;
        return out;
    }
};

/// Where one looks from, and which way.
const Eye = struct {
    at: [3]f32,
    ahead: [3]f32,

    /// The place on the water that its square is laid round: where one looks at it,
    /// but no farther out than the water before one's feet stays in it.
    fn focusOn(self: Eye, plane: *const Plane, area: f32) [2]f32 {
        const at = plane.within(self.at);
        const ahead = plane.turned(self.ahead);
        const flat = @sqrt(ahead[0] * ahead[0] + ahead[2] * ahead[2]);
        const farthest = 0.4 * area + 1.5 * @abs(at[1]);
        const meets = if (at[1] * ahead[1] < 0) @abs(at[1] / ahead[1]) * flat else farthest;
        const out = if (flat > 1e-5) @min(meets, farthest) / flat else 0;
        return .{
            std.math.clamp(at[0] + ahead[0] * out, -plane.half[0], plane.half[0]),
            std.math.clamp(at[2] + ahead[2] * out, -plane.half[1], plane.half[1]),
        };
    }
};

fn eyeOf(world: *const World) ?Eye {
    const entity = camera_component.activeEntity(world) orelse return null;
    const matrix = world_matrices.worldOf(world, entity);
    var ahead = [3]f32{ -matrix[2][0], -matrix[2][1], -matrix[2][2] };
    const long = @sqrt(ahead[0] * ahead[0] + ahead[1] * ahead[1] + ahead[2] * ahead[2]);
    if (!(long > 1e-6) or !std.math.isFinite(long + matrix[3][0] + matrix[3][1] + matrix[3][2])) return null;
    for (&ahead) |*lane| lane.* /= long;
    return .{ .at = .{ matrix[3][0], matrix[3][1], matrix[3][2] }, .ahead = ahead };
}

fn areaOf(water: *const Water) f32 {
    return if (std.math.isFinite(water.ripple_area)) std.math.clamp(water.ripple_area, 4, 400) else 16;
}

/// Whether the water on `entity` has ripples: one that is seen into, with the camera
/// no farther than `times` its square from it.
fn wants(world: *const World, entity: Entity, eye: ?Eye, times: f32, time: f32) bool {
    const water = world.getComponent(entity, Water) orelse return false;
    if (!water.isDeep() or !(water.ripples > 0)) return false;
    const plane = Plane.of(world_matrices.worldOf(world, entity), water, time) orelse return false;
    const seen = eye orelse return true;
    const at = plane.within(seen.at);
    const near = times * areaOf(water);
    return plane.holds(at[0], at[2], near) and @abs(at[1]) < near;
}

/// How fast most of what moved in the water went along it, metres a second.
fn goes(before: []const Limb, now: []const Limb, dt: f32) [2]f32 {
    var sum: [2]f32 = @splat(0);
    var counted: f32 = 0;
    for (before, now) |*old, *new| {
        if (!new.isFelt()) continue;
        const from = old.middle();
        const to = new.middle();
        sum[0] += (to[0] - from[0]) / dt;
        sum[1] += (to[2] - from[2]) / dt;
        counted += 1;
    }
    if (counted == 0) return sum;
    return .{ sum[0] / counted, sum[1] / counted };
}

const Skinned = struct { loaded: *const animation.library.Entry, body: *const @import("../physics/body_cache.zig").Entry };

/// The parts of the character `entity` draws, or null for one that has none.
fn bodyOf(stage: *const Stage, entity: Entity, matrix: math.Mat) ?Skinned {
    const library = stage.library orelse return null;
    const mesh = body_sample.meshOf(stage.world, entity) orelse return null;
    const loaded = library.get(mesh) orelse return null;
    if (loaded.model.skins.len == 0) return null;
    const file = if (stage.world.getComponent(entity, components.Ragdoll)) |ragdoll| ragdoll.getBody() else "";
    const body = library.body(mesh, file) orelse return null;
    return if (body.unfit(matrix) == null) .{ .loaded = loaded, .body = body } else null;
}

fn limbsOf(stage: *const Stage, near: *const Near, out: *[wading.most_limbs]Limb) usize {
    const skinned = bodyOf(stage, near.entity, near.matrix) orelse return 0;
    const frame = body_plan.Frame.of(near.matrix);
    const plan = &skinned.body.plan;
    // None of it can touch the water: its pose is not worth making.
    const middle = stage.place(three(frame.point(plan.parts[0].origin)));
    const reach = skinned.body.reach * frame.scale;
    if (middle[1] - reach > 0 or middle[1] + reach < -2) return 0;
    const places = body_sample.placesOf(stage.library.?.frameAllocator(), stage.world, near.entity, skinned.loaded, skinned.body, .shown) orelse return 0;
    for (plan.list(), places[0..plan.count], out[0..plan.count]) |*part, inner, *limb| {
        const place = frame.place(inner);
        const at = place.point(part.middle * math.splat3(frame.scale));
        const turn = math.qmul(part.turn, place.turn);
        const half = [3]f32{ part.half[0] * frame.scale, part.half[1] * frame.scale, part.half[2] * frame.scale };
        limb.* = switch (part.shape) {
            .sphere => stage.rod(three(at), three(at), part.radius * frame.scale),
            .capsule => ends: {
                const along = math.rotate(turn, math.vec3(0, half[1], 0));
                break :ends stage.rod(three(at - along), three(at + along), part.radius * frame.scale);
            },
            .box => stage.box(three(at), .{
                three(math.rotate(turn, math.vec3(1, 0, 0))),
                three(math.rotate(turn, math.vec3(0, 1, 0))),
                three(math.rotate(turn, math.vec3(0, 0, 1))),
            }, half),
        };
    }
    return plan.count;
}

fn capsuleOf(stage: *const Stage, near: *const Near, out: *[wading.most_limbs]Limb) usize {
    const body = stage.world.getComponent(near.entity, components.CharacterBody) orelse return 0;
    const high = @max(body.capsuleHeight() * 0.5 - body.radius, 0);
    const middle = near.matrix[3][1] + body.capsuleOffset();
    out[0] = stage.rod(
        .{ near.matrix[3][0], middle - high, near.matrix[3][2] },
        .{ near.matrix[3][0], middle + high, near.matrix[3][2] },
        body.radius,
    );
    return 1;
}

fn colliderOf(stage: *const Stage, near: *const Near, bounds: *?gltf.Bounds, out: *[wading.most_limbs]Limb) usize {
    const given = stage.world.getComponent(near.entity, components.Collider) orelse return 0;
    const collider = given.withOwnModel(stage.world.getComponent(near.entity, components.MeshRenderer));
    var ways: [3][3]f32 = undefined;
    var size: [3]f32 = undefined;
    for (&ways, &size, 0..) |*way, *long, axis| {
        long.* = math.length3(near.matrix[axis])[0];
        if (!(long.* > 1e-6)) return 0;
        way.* = three(near.matrix[axis] / math.splat3(long.*));
        if (!collider.scaled) long.* = 1;
    }
    var middle = three(collider.offset);
    var half = three(collider.size);
    if (collider.shape.fromMesh() and !collider.needsModel()) {
        if (bounds.* == null) bounds.* = boundsOf(stage, collider.getMesh());
        if (bounds.*) |box| for (&middle, &half, box.min, box.max) |*lane, *wide, low, high| {
            lane.* += (low + high) * 0.5;
            wide.* = (high - low) * 0.5;
        };
    }
    var at = three(near.matrix[3]);
    for (ways, size, middle) |way, long, off| for (&at, way) |*lane, share| {
        lane.* += share * long * off;
    };
    switch (collider.shape) {
        .sphere => out[0] = stage.rod(at, at, collider.radius * size[1]),
        .capsule => {
            const high = @max(collider.height * 0.5 - collider.radius, 0) * size[1];
            const along = [3]f32{ ways[1][0] * high, ways[1][1] * high, ways[1][2] * high };
            out[0] = stage.rod(
                .{ at[0] - along[0], at[1] - along[1], at[2] - along[2] },
                .{ at[0] + along[0], at[1] + along[1], at[2] + along[2] },
                collider.radius * size[1],
            );
        },
        .plane => return 0,
        else => {
            for (&half, size) |*wide, long| wide.* *= long;
            out[0] = stage.box(at, ways, half);
        },
    }
    return 1;
}

fn boundsOf(stage: *const Stage, mesh: []const u8) ?gltf.Bounds {
    const library = stage.library orelse return null;
    const loaded = library.get(mesh) orelse return null;
    const own = loaded.model.boundsNamed(asset_path.parseRef(mesh).fragment) orelse return null;
    return own.transformed(loaded.import_root);
}

fn three(value: math.Vec) [3]f32 {
    return .{ value[0], value[1], value[2] };
}

test {
    _ = @import("system_tests.zig");
}
