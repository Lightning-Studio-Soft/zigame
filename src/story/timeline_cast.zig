//! **Who is who in a time line** (docs/STORY.md → "Names"): its rows name
//! entities, and this says which ones those are, this step, in this world.
//!
//! A name is somebody the time line brought itself first, then an entity in the
//! same tree as the time line's own (so a prefab with a time line in it works
//! wherever and as often as it is placed), then anybody in the scene; among
//! equals the lowest id. The same rule every step, with nothing remembered: a
//! name means the same after a jump, a load or a late join.
const std = @import("std");
const world_mod = @import("../ecs/world.zig");
const components = @import("../components/mod.zig");
const footprint = @import("../scene/footprint.zig");
const model_bounds = @import("../assets/model_bounds.zig");
const world_matrices = @import("../scene/world_matrices.zig");
const camera_rig = @import("camera_rig.zig");
const clip_track = @import("clip_track.zig");
const math = @import("../math/vec.zig");
const plan_mod = @import("timeline_plan.zig");

const Allocator = std.mem.Allocator;
const World = world_mod.World;
const Entity = world_mod.Entity;
const Names = plan_mod.Names;

/// **Somebody a time line brought**: a mark beside the entity, in the world so
/// that a rollback and a rewind have it too, and in no file.
pub const Belongs = struct {
    /// The time line's entity.
    owner: Entity,
    /// Its row in `Plan.actors`.
    row: u32,
    /// It stays when the time line is over.
    keep: bool = false,
};

/// **What a time line has on**: a mark beside an emitter it lit, and beside its
/// own entity for the picture and the music, so that each goes off whatever
/// becomes of the time line or its file. In the world, and in no file.
pub const Lit = struct {
    /// The time line's entity an emitter is on for.
    emits_for: Entity = world_mod.null_entity,
    /// The time line beside this mark has the picture, or plays its music.
    films: bool = false,
    plays: bool = false,

    pub fn of(world: *const World, entity: Entity) Lit {
        return if (world.getComponent(entity, Lit)) |mark| mark.* else .{};
    }

    /// Put it beside `entity`; one that says nothing goes.
    pub fn put(self: Lit, world: *World, entity: Entity) void {
        const now = of(world, entity);
        if (std.meta.eql(now, self)) return;
        if (std.meta.eql(self, Lit{})) world.removeComponent(entity, Lit) else world.setComponent(entity, Lit, self) catch {};
    }
};

/// **What a guest's camera has to know of somebody the host moves**: a mark for what
/// is taken off them on the guest's machine (`net/state_sync.stripForClient`). Without
/// it a guest would see the back of whom the host sees the face of.
pub const Stripped = struct {
    /// How tall their capsule was; 0 is no capsule.
    height: f32 = 0,

    /// Before it is taken off. Said again of somebody who has nothing left, it stays.
    pub fn note(world: *World, entity: Entity) void {
        const capsule = world.getComponent(entity, components.CharacterBody);
        if (capsule == null and !isTurnedAlone(world, entity)) return;
        world.setComponent(entity, Stripped, .{ .height = if (capsule) |own| own.height else 0 }) catch {};
    }
};

pub const Cast = struct {
    /// For each of `names`: the entity, and how near a match it is.
    found: std.ArrayList(Found) = .empty,
    names: ?*const Names = null,

    const Found = struct { entity: Entity = world_mod.null_entity, rank: Rank = .nobody };
    const Rank = enum(u8) { brought, same_tree, anybody, nobody };

    pub fn deinit(self: *Cast, allocator: Allocator) void {
        self.found.deinit(allocator);
    }

    /// Look everybody up: one walk over the names of the world.
    pub fn gather(self: *Cast, allocator: Allocator, world: *const World, owner: Entity, names: *const Names) Allocator.Error!void {
        self.forget();
        try self.found.appendNTimes(allocator, .{}, names.count());
        self.names = names;
        if (names.count() == 0) return;
        const root = topOf(world, owner);
        var walk = world.names.iter();
        while (walk.next()) |entry| {
            const index = names.indexOf(entry.component.slice()) orelse continue;
            const rank: Rank = if (isBroughtBy(world, entry.entity, owner))
                .brought
            else if (topOf(world, entry.entity) == root)
                .same_tree
            else
                .anybody;
            const best = &self.found.items[index];
            const better = @backingInt(rank) < @backingInt(best.rank) or (rank == best.rank and entry.entity < best.entity);
            if (better) best.* = .{ .entity = entry.entity, .rank = rank };
        }
    }

    /// The entity a row means by `name`, or null when nobody is called that.
    pub fn find(self: *const Cast, name: []const u8) ?Entity {
        const names = self.names orelse return null;
        const index = names.indexOf(name) orelse return null;
        const found = self.found.items[index];
        return if (found.rank == .nobody) null else found.entity;
    }

    /// Whoever was looked up last is nobody until the next `gather`: the names
    /// are the file's, and go with it when it is read again.
    pub fn forget(self: *Cast) void {
        self.names = null;
        self.found.clearRetainingCapacity();
    }
};

fn isBroughtBy(world: *const World, entity: Entity, owner: Entity) bool {
    const mark = world.getComponent(entity, Belongs) orelse return false;
    return mark.owner == owner;
}

/// The root of the tree `entity` is in.
fn topOf(world: *const World, entity: Entity) Entity {
    var top = entity;
    for (0..max_depth) |_| top = world.getParent(top) orelse break;
    return top;
}

/// Deepest tree walked: a world holds no loop, and this bounds a broken one.
const max_depth: usize = 64;
/// Most entities of one body measured.
const max_parts: usize = 64;

/// Where somebody stands and how tall they are, for the camera. A character is
/// as tall as its capsule, anything else as tall as what is drawn of it and of
/// everything under it; an entity that shows nothing is a point.
pub fn bodyOf(world: *const World, entity: Entity, models: ?model_bounds.Lookup) camera_rig.Body {
    const transform = world_matrices.transformOf(world, entity);
    var body: camera_rig.Body = .{
        .position = .{ transform.position[0], transform.position[1], transform.position[2] },
        .rotation = .{ transform.rotation[0], transform.rotation[1], transform.rotation[2], transform.rotation[3] },
        .feet = transform.position[1],
        .height = 0,
        .character = isCharacter(world, entity),
    };
    if (capsuleOf(world, entity)) |height| {
        body.height = height;
        body.feet = transform.position[1] - height * 0.5;
        body.front = frontOf(world, entity, true);
        return body;
    }
    var low: f32 = std.math.inf(f32);
    var high: f32 = -std.math.inf(f32);
    var parts: usize = 0;
    span(world, entity, models, &low, &high, &parts, 0);
    if (high > low) {
        body.feet = low;
        body.height = high - low;
    }
    body.front = frontOf(world, entity, high > low);
    return body;
}

/// How tall the capsule of a character is.
fn capsuleOf(world: *const World, entity: Entity) ?f32 {
    if (world.getComponent(entity, components.CharacterBody)) |capsule| return capsule.height;
    const mark = world.getComponent(entity, Stripped) orelse return null;
    return if (mark.height > 0) mark.height else null;
}

/// Somebody with a face: it walks, or it plays clips.
fn isCharacter(world: *const World, entity: Entity) bool {
    if (capsuleOf(world, entity) != null) return true;
    if (world.hasComponent(entity, components.Animator)) return true;
    for (world.getChildren(entity) orelse &.{}) |child| {
        if (world.hasComponent(child, components.Animator)) return true;
    }
    return false;
}

/// The way a character's face is, or a thing's front. A model file faces its +Z, as
/// glTF has it, however that is turned under what moves it. What is built of cubes has
/// its front there too, so a model may take its place and the picture stays. Null for
/// what faces its own −Z: whoever the engine turns to where they go, when no model is
/// drawn of them, and what is not seen (a light, a camera, a mark).
fn frontOf(world: *const World, entity: Entity, is_drawn: bool) ?[3]f32 {
    var faces = modelOf(world, entity);
    if (!isTurned(world, entity)) {
        if (!is_drawn and faces == null) return null;
        // What is put together of several has no front but its own.
        const parts = world.getChildren(entity) orelse &.{};
        if (faces == null or parts.len > 1) faces = entity;
    }
    const front = math.rotate(world_matrices.transformOf(world, faces orelse return null).rotation, math.vec3(0, 0, 1));
    return .{ front[0], front[1], front[2] };
}

/// The engine turns it to where it goes, or to what it looks at, and that is with its −Z.
fn isTurned(world: *const World, entity: Entity) bool {
    return isTurnedAlone(world, entity) or isCharacter(world, entity) or world.hasComponent(entity, Stripped);
}

/// …also when it is no character.
fn isTurnedAlone(world: *const World, entity: Entity) bool {
    if (world.getComponent(entity, components.Mover)) |mover| if (mover.mode == .look_at) return true;
    if (world.getComponent(entity, components.NavAgent)) |agent| if (agent.facing != .none) return true;
    return world.hasComponent(entity, components.Vehicle);
}

/// Which entity has the model that is drawn of somebody: whoever plays its clips,
/// itself or a child of it.
pub fn modelOf(world: *const World, entity: Entity) ?Entity {
    if (clip_track.animatedBy(world, entity)) |player| {
        if (isModel(world, player)) return player;
    }
    if (isModel(world, entity)) return entity;
    for (world.getChildren(entity) orelse &.{}) |child| {
        if (isModel(world, child)) return child;
    }
    return null;
}

fn isModel(world: *const World, entity: Entity) bool {
    const drawn = world.getComponent(entity, components.MeshRenderer) orelse return false;
    return model_bounds.isModelReference(drawn.getMesh());
}

/// From how low to how high `entity` and what is under it is drawn.
fn span(world: *const World, entity: Entity, models: ?model_bounds.Lookup, low: *f32, high: *f32, parts: *usize, depth: usize) void {
    if (depth > max_depth or parts.* >= max_parts) return;
    parts.* += 1;
    if (footprint.drawnSpan(world, entity, models) orelse spriteSpan(world, entity)) |edges| {
        low.* = @min(low.*, edges[0]);
        high.* = @max(high.*, edges[1]);
    }
    for (world.getChildren(entity) orelse &.{}) |child| span(world, child, models, low, high, parts, depth + 1);
}

/// A sprite's lowest and highest edge; a turned one is taken for upright.
fn spriteSpan(world: *const World, entity: Entity) ?[2]f32 {
    const sprite = world.getComponent(entity, components.Sprite) orelse return null;
    const transform = world_matrices.transformOf(world, entity);
    const height = sprite.size[1] * @abs(transform.scale[1]);
    const low = transform.position[1] - height * sprite.pivot[1];
    return .{ low, low + height };
}

test {
    _ = @import("timeline_cast_tests.zig");
}
