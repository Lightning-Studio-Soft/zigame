//! **What a 3D model on a screen stands on** (docs/UI.md -> "A 3D model on a screen"): a
//! little world of its own with a light and a sky, a turntable in the middle, and on it a
//! model's file or a copy of somebody of the game, seen from as near as its picture has
//! room for all of it.
//!
//! No graphics card is asked for any of this: `model_views.zig` draws it.
const std = @import("std");
const animation = @import("../animation/animation.zig");
const asset_path = @import("../assets/asset_path.zig");
const components = @import("../components/mod.zig");
const gltf = @import("../assets/gltf.zig");
const hierarchy = @import("../scene/hierarchy.zig");
const math = @import("../math/vec.zig");
const model_layout = @import("../ui/model_layout.zig");
const posed_bounds = @import("../assets/posed_bounds.zig");
const presets = @import("../environment/presets.zig");
const sparse_set = @import("../ecs/sparse_set.zig");
const world_camera = @import("world_camera.zig");
const World = @import("../ecs/world.zig").World;

const Allocator = std.mem.Allocator;
const Entity = sparse_set.Entity;
const EntityCamera = world_camera.EntityCamera;
const Look = model_layout.Look;
const Transform = components.Transform;
const null_entity = sparse_set.null_entity;

/// How much is seen from top to bottom, in degrees: little, so that what is near looks no
/// bigger than the rest.
const field_of_view = 28;
/// Room round what is shown, as a share of it.
const margin = 1.05;
/// The most entities of the game one picture is made of.
pub const max_copied = 64;
/// Where its light stands: high, on the left, on the side it is seen from.
const light_elevation = 42;
const light_azimuth = 142;
const light_intensity = 2.6;

/// What of an entity is how it looks. The rest of it plays the game.
const looks = .{
    Transform,
    components.MeshRenderer,
    components.MaterialComponent,
    components.Animator,
    components.AnimationLayers,
    components.BlendTree,
    components.Morph,
    components.BlendShapes,
    components.FaceShading,
    components.Outline,
    components.BoneAttachment,
    components.SurfaceWear,
};

/// Where models come from: the renderer's cache, or a test's own.
pub const Models = struct {
    ctx: *anyopaque,
    findFn: *const fn (ctx: *anyopaque, path: []const u8) Found,

    pub const Found = union(enum) {
        ready: *const gltf.Model,
        /// On its way: it is asked for again.
        loading,
        none,
    };

    pub fn find(self: Models, path: []const u8) Found {
        return self.findFn(self.ctx, path);
    }
};

/// Whether there is something to draw.
pub const Put = enum { ready, loading, nothing };

/// How big what is shown is, round the line it turns about.
const Size = struct {
    /// Half its height.
    half: f32 = 0,
    /// How far it reaches from that line.
    reach: f32 = 0,
};

pub const Stage = struct {
    world: World,
    sun: Entity = null_entity,
    table: Entity = null_entity,
    /// What stands on the table itself; the rest of it hangs on this.
    stood: Entity = null_entity,
    /// Who of the game is here, the one that is shown first, and what stands for them.
    whose: [max_copied]Entity = undefined,
    copies: [max_copied]Entity = undefined,
    copied: usize = 0,
    /// What the copies were made after: the game's world and the meshes they have.
    seen: u64 = 0,
    meshes: u64 = 0,
    size: Size = .{},
    /// The middle of the box round a copy, which is where the table turns.
    middle: [3]f32 = @splat(0),
    /// Degrees the table is turned for the front to be seen: a file's is +Z, an entity's
    /// is where it goes, -Z.
    front: f32 = 0,
    /// How long the clip is that it plays by itself, 0 for none.
    clip_seconds: f32 = 0,

    pub fn init(allocator: Allocator) Stage {
        return .{ .world = World.init(allocator) };
    }

    pub fn deinit(self: *Stage) void {
        self.world.deinit();
        self.* = undefined;
    }

    /// Whether it looks the same as long as nobody turns it.
    pub fn isStill(self: *const Stage) bool {
        return self.clip_seconds == 0;
    }

    /// Stand the file `look` names on the table.
    pub fn putModel(self: *Stage, scratch: Allocator, models: Models, look: *const Look) error{OutOfMemory}!Put {
        var clip: ?*const gltf.Animation = null;
        const box = measured: {
            if (!asset_path.isAssetRef(look.model)) break :measured boxOfShape(look.model) orelse return .nothing;
            const ref = asset_path.parseRef(look.model);
            const model = switch (models.find(ref.path)) {
                .ready => |found| found,
                .loading => return .loading,
                .none => return .nothing,
            };
            clip = if (look.clip.len != 0) model.findAnimation(look.clip) else idleOf(model);
            break :measured try posed_bounds.of(scratch, model, ref.fragment, clip) orelse return .nothing;
        };
        self.begin(look) catch return error.OutOfMemory;
        const middle = middleOf(box);
        const size = sizeOf(box, middle);
        // As big as any other: what is as small as a ring or as big as a ship has the same
        // light and the same shadows on it.
        const scale = 1 / @max(size.half, size.reach, 1e-6);
        self.size = .{ .half = size.half * scale, .reach = size.reach * scale };
        self.front = 0;
        self.clip_seconds = if (clip) |playing| playing.duration else 0;
        const world = &self.world;
        self.stood = world.createEntity() catch return error.OutOfMemory;
        world.setParent(self.stood, self.table) catch return error.OutOfMemory;
        world.setComponent(self.stood, Transform, .{
            .position = math.vec3(-middle[0] * scale, -middle[1] * scale, -middle[2] * scale),
            .scale = math.vec3(scale, scale, scale),
        }) catch return error.OutOfMemory;
        var mesh = components.MeshRenderer{};
        mesh.setMesh(look.model);
        world.setComponent(self.stood, components.MeshRenderer, mesh) catch return error.OutOfMemory;
        if (clip) |playing| world.setComponent(self.stood, components.Animator, playingClip(playing.name)) catch return error.OutOfMemory;
        return .ready;
    }

    /// Stand a copy of `who`, with all that hangs on them, on the table: made anew when they
    /// have other parts than last time or `is_new` says so, else brought up to how they
    /// look now.
    pub fn putEntity(self: *Stage, scratch: Allocator, models: Models, game: *const World, who: Entity, look: *const Look, is_new: bool) error{OutOfMemory}!Put {
        if (!is_new and self.copied != 0 and self.whose[0] == who and self.seen == game.write_revision) return .ready;
        var found: [max_copied]Entity = undefined;
        const all = partsOf(game, who, &found);
        const meshes = meshesOf(game, all);
        const is_other = is_new or meshes != self.meshes or !std.mem.eql(Entity, all, self.whose[0..self.copied]);
        if (is_other) {
            // Whoever is still loading would be measured without what is missing.
            for (all) |entity| {
                const mesh = game.getComponent(entity, components.MeshRenderer) orelse continue;
                if (!asset_path.isAssetRef(mesh.getMesh())) continue;
                if (models.find(asset_path.parseRef(mesh.getMesh()).path) == .loading) return .loading;
            }
            self.copied = 0;
            self.begin(look) catch return error.OutOfMemory;
            for (all, 0..) |entity, index| {
                self.whose[index] = entity;
                self.copies[index] = self.world.createEntity() catch return error.OutOfMemory;
            }
            self.copied = all.len;
            self.stood = self.copies[0];
            for (all, self.copies[0..all.len]) |entity, copy| {
                // What hangs on a bone from elsewhere in the game has no parent here either.
                const parent = if (entity == who) self.table else self.copyOf(game.getParent(entity) orelse null_entity) orelse continue;
                self.world.setParent(copy, parent) catch return error.OutOfMemory;
            }
        }
        for (all, self.copies[0..all.len]) |entity, copy| try self.dress(game, entity, copy);
        // It stands on the table and not where it is in the game, as big as it is there.
        const placed = hierarchy.decompose(hierarchy.worldMatrix(game, who));
        self.world.setComponent(self.stood, Transform, .{ .scale = placed.scale }) catch return error.OutOfMemory;
        self.clip_seconds = 0;
        if (look.clip.len != 0) self.pose(models, look.clip) catch return error.OutOfMemory;
        if (is_other) {
            const box = try self.measure(scratch, models, look) orelse {
                self.copied = 0;
                return .nothing;
            };
            self.meshes = meshes;
            self.front = 180;
            self.middle = middleOf(box);
            self.size = sizeOf(box, self.middle);
        }
        if (self.world.getComponentMut(self.stood, Transform)) |place| place.position = math.vec3(-self.middle[0], -self.middle[1], -self.middle[2]);
        self.seen = game.write_revision;
        return .ready;
    }

    /// Turned this far, and so long after it was first there. `clips` are the game's, to
    /// have in a hand what is held in it.
    pub fn turn(self: *Stage, degrees: f32, seconds: f64, clips: ?*animation.Library) void {
        if (self.world.getComponentMut(self.table, Transform)) |table| {
            table.rotation = math.quatFromNormAxisAngle(math.vec3_up, math.toRadians(degrees + self.front));
        }
        if (self.clip_seconds > 0) {
            const time: f32 = @floatCast(@mod(seconds, self.clip_seconds));
            for (self.world.entitiesWith(components.Animator)) |entity| {
                if (self.world.getComponentMut(entity, components.Animator)) |animator| animator.time = time;
            }
        }
        const library = clips orelse return;
        if (self.world.entitiesWith(components.BoneAttachment).len != 0) animation.tickWith(&self.world, .{ .library = library }, 0);
    }

    /// From where it is seen in a picture `aspect` times as wide as it is high, all of it in
    /// sight whichever way it is turned at a zoom of 1. Its shadows reach as far.
    pub fn camera(self: *Stage, look: *const Look, aspect: f32) EntityCamera {
        const pitch = math.toRadians(look.pitch);
        const across = @cos(pitch);
        const above = @abs(@sin(pitch));
        const half = @max(self.size.half, 1e-4);
        const reach = @max(self.size.reach, 1e-4);
        const tall = @tan(math.toRadians(field_of_view) / 2);
        const wide = tall * @max(aspect, 0.01);
        // Its nearest edge, and how far that has to be off for its height and its width.
        const nearest = reach * across + half * above;
        const off = @max((half * across + reach * above) / tall, reach / wide) * margin / look.zoom;
        const distance = nearest + off;
        const around = @sqrt(half * half + reach * reach);
        const forward = math.vec3(0, -@sin(pitch), -across);
        const aim = math.vec3(0, half * (2 * look.aim - 1), 0);
        if (self.world.getComponentMut(self.sun, components.LightComponent)) |sun| sun.shadow_distance = distance + around;
        return .{
            .pos = aim - forward * math.splat3(distance),
            .forward = forward,
            .up = math.vec3(0, across, -@sin(pitch)),
            .fov_y = math.toRadians(field_of_view),
            // A clip may reach out of the box it began in.
            .near = @max(distance - 3 * around, distance / 200),
            .far = distance + 3 * around,
        };
    }

    /// An empty table, lit.
    fn begin(self: *Stage, look: *const Look) !void {
        const world = &self.world;
        world.clear();
        self.copied = 0;
        self.meshes = 0;
        const sky = world.createEntity() catch return error.OutOfMemory;
        try world.setComponent(sky, components.Environment, .{
            .zenith_color = .{ 0.70, 0.76, 0.86, 1 },
            .horizon_color = .{ 0.52, 0.54, 0.58, 1 },
            .ground_color = .{ 0.24, 0.22, 0.20, 1 },
            .sky_intensity = look.light,
            .shadow_quality = .medium,
        });
        self.sun = world.createEntity() catch return error.OutOfMemory;
        try world.setComponent(self.sun, Transform, .{ .rotation = presets.rotationToward(presets.sunDirection(light_elevation, light_azimuth)) });
        try world.setComponent(self.sun, components.LightComponent, .{ .intensity = light_intensity * look.light });
        self.table = world.createEntity() catch return error.OutOfMemory;
        try world.setComponent(self.table, Transform, .{});
    }

    fn copyOf(self: *const Stage, entity: Entity) ?Entity {
        const at = std.mem.indexOfScalar(Entity, self.whose[0..self.copied], entity) orelse return null;
        return self.copies[at];
    }

    /// Give `copy` what `entity` of the game looks like now.
    fn dress(self: *Stage, game: *const World, entity: Entity, copy: Entity) error{OutOfMemory}!void {
        inline for (looks) |Part| {
            if (game.getComponent(entity, Part)) |given| {
                var part = given.*;
                // Whom of the game it goes by is copied as well, or nobody.
                if (Part == components.BoneAttachment and part.target != null_entity) {
                    part.target = self.copyOf(part.target) orelse null_entity;
                    if (part.target == null_entity) part.enabled = false;
                }
                if (Part == components.FaceShading) part.head = self.copyOf(part.head) orelse null_entity;
                // The table turns: the snow stays where it lies on them.
                if (Part == components.SurfaceWear) part.moves = true;
                self.world.setComponent(copy, Part, part) catch return error.OutOfMemory;
            } else self.world.removeComponent(copy, Part);
        }
    }

    /// Everybody whose model has the clip plays it and nothing else.
    fn pose(self: *Stage, models: Models, name: []const u8) !void {
        for (self.copies[0..self.copied]) |copy| {
            const mesh = self.world.getComponent(copy, components.MeshRenderer) orelse continue;
            const model = switch (models.find(asset_path.parseRef(mesh.getMesh()).path)) {
                .ready => |found| found,
                else => continue,
            };
            const clip = model.findAnimation(name) orelse continue;
            try self.world.setComponent(copy, components.Animator, playingClip(name));
            self.world.removeComponent(copy, components.AnimationLayers);
            self.world.removeComponent(copy, components.BlendTree);
            self.clip_seconds = @max(self.clip_seconds, clip.duration);
        }
    }

    /// The box round the copies as they stand at rest. What hangs on a bone is not asked, so
    /// somebody is as big with a sword in the hand as without one.
    fn measure(self: *Stage, scratch: Allocator, models: Models, look: *const Look) error{OutOfMemory}!?gltf.Bounds {
        var box = gltf.Bounds.empty;
        var is_any = false;
        for (self.copies[0..self.copied]) |copy| {
            const mesh = self.world.getComponent(copy, components.MeshRenderer) orelse continue;
            if (!mesh.visible or self.isHanging(copy)) continue;
            const own = try self.boxOf(scratch, models, copy, mesh.getMesh(), look) orelse continue;
            const placed = own.transformed(hierarchy.worldMatrix(&self.world, copy));
            box.include(placed.min);
            box.include(placed.max);
            is_any = true;
        }
        return if (is_any) box else null;
    }

    /// The box round what one of them draws: a model in the clip that is asked for, the one
    /// it stands about with or the one it plays now, or a shape of the engine's.
    fn boxOf(self: *const Stage, scratch: Allocator, models: Models, copy: Entity, mesh: []const u8, look: *const Look) error{OutOfMemory}!?gltf.Bounds {
        if (!asset_path.isAssetRef(mesh)) return boxOfShape(mesh);
        const ref = asset_path.parseRef(mesh);
        const model = switch (models.find(ref.path)) {
            .ready => |found| found,
            else => return null,
        };
        const plays = if (self.world.getComponent(copy, components.Animator)) |animator| animator.getClip() else "";
        return posed_bounds.of(scratch, model, ref.fragment, model.findAnimation(look.clip) orelse idleOf(model) orelse model.findAnimation(plays));
    }

    fn isHanging(self: *const Stage, copy: Entity) bool {
        var at: ?Entity = copy;
        while (at) |entity| : (at = self.world.getParent(entity)) {
            if (self.world.getComponent(entity, components.BoneAttachment)) |attached| if (attached.enabled) return true;
        }
        return false;
    }
};

/// An `Animator` that shows one clip where it is told to and never moves on by itself.
fn playingClip(name: []const u8) components.Animator {
    var animator = components.Animator{ .playing = false };
    animator.setClip(name);
    return animator;
}

/// The clip a model stands about with, by its name.
pub fn idleOf(model: *const gltf.Model) ?*const gltf.Animation {
    for (model.animations) |*clip| if (std.ascii.findIgnoreCase(clip.name, "idle") != null) return clip;
    return null;
}

/// The box round one of the engine's own shapes, by its name (`MeshRenderer.mesh`).
fn boxOfShape(name: []const u8) ?gltf.Bounds {
    const Shape = enum { cube, sphere, plane, cylinder, cone, torus };
    const half: [3]f32 = switch (std.meta.stringToEnum(Shape, name) orelse return null) {
        .cube, .sphere, .cylinder, .cone => .{ 0.5, 0.5, 0.5 },
        .plane => .{ 5, 0, 5 },
        .torus => .{ 0.65, 0.15, 0.65 },
    };
    return .{ .min = .{ -half[0], -half[1], -half[2] }, .max = half };
}

/// `who`, everything under them and everything that hangs on a bone of one of these, in an
/// order that is the same as long as they are: parents before their children.
fn partsOf(game: *const World, who: Entity, out: *[max_copied]Entity) []const Entity {
    var count: usize = 0;
    add(game, who, out, &count);
    var from: usize = 0;
    while (from < count) {
        const till = count;
        for (game.entitiesWith(components.BoneAttachment)) |entity| {
            const target = game.getComponent(entity, components.BoneAttachment).?.target;
            if (target == null_entity or std.mem.indexOfScalar(Entity, out[from..till], target) == null) continue;
            add(game, entity, out, &count);
        }
        from = till;
    }
    return out[0..count];
}

fn add(game: *const World, entity: Entity, out: *[max_copied]Entity, count: *usize) void {
    if (count.* == out.len or std.mem.indexOfScalar(Entity, out[0..count.*], entity) != null) return;
    var at = count.*;
    out[at] = entity;
    count.* += 1;
    while (at < count.*) : (at += 1) {
        for (game.getChildren(out[at]) orelse &.{}) |child| {
            if (count.* == out.len) return;
            if (std.mem.indexOfScalar(Entity, out[0..count.*], child) != null) continue;
            out[count.*] = child;
            count.* += 1;
        }
    }
}

/// Which meshes these have, as one number: other ones are another size.
fn meshesOf(game: *const World, all: []const Entity) u64 {
    var hasher = std.hash.Wyhash.init(3);
    for (all) |entity| {
        const mesh = game.getComponent(entity, components.MeshRenderer) orelse continue;
        if (game.hasComponent(entity, components.BoneAttachment)) continue;
        hasher.update(std.mem.asBytes(&entity));
        hasher.update(if (mesh.visible) "shown" else "hidden");
        hasher.update(mesh.getMesh());
    }
    return hasher.final() | 1;
}

fn middleOf(box: gltf.Bounds) [3]f32 {
    return .{ (box.min[0] + box.max[0]) / 2, (box.min[1] + box.max[1]) / 2, (box.min[2] + box.max[2]) / 2 };
}

fn sizeOf(box: gltf.Bounds, middle: [3]f32) Size {
    const wide = box.max[0] - middle[0];
    const deep = box.max[2] - middle[2];
    return .{ .half = box.max[1] - middle[1], .reach = @sqrt(wide * wide + deep * deep) };
}

test {
    _ = @import("model_stage_tests.zig");
}
