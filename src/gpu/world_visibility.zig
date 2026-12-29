//! What the frame leaves out or fades: frustum culling (`prepareCulling`), the
//! `Occluder` buffer's occlusion test (`prepareOcclusion`), and the follow camera's
//! fade of what stands between it and its target (`prepareFades`, `fadeShareOf`),
//! over boxes measured once per primitive (docs/RENDERING.md -> "Culling",
//! "Fading what is in the way"). Methods of `WorldRenderer`, re-declared there.

const std = @import("std");
const zm = @import("zmath");
const math = @import("../math/vec.zig");
const World = @import("../ecs/world.zig").World;
const Entity = @import("../ecs/sparse_set.zig").Entity;
const components = @import("../components/mod.zig");
const shadow = @import("shadow_system.zig");
const world_matrices_mod = @import("../scene/world_matrices.zig");
const asset_path = @import("../assets/asset_path.zig");
const gltf = @import("../assets/gltf.zig");
const constants = @import("constants.zig");
const culling = @import("culling.zig");
const occlusion_mod = @import("occlusion.zig");
const occluder_fade = @import("occluder_fade.zig");
const Vec = math.Vec;
const Mat = math.Mat;

const world_renderer = @import("world_renderer.zig");
const world_camera = @import("world_camera.zig");
const Primitive = world_renderer.Primitive;
const WorldRenderer = world_renderer.WorldRenderer;
const activeCameraEntity = world_camera.activeCameraEntity;

/// Most entities `WorldRenderer.targetFocus` walks under a target (a rig of
/// a few dozen bones and props is far below it).
const max_focus_entities: usize = 256;

/// What the occluder fade works from this frame: the camera entity, its
/// target and its `FollowCamera`.
const FadeContext = struct {
    camera: Entity,
    target: Entity,
    follow: components.FollowCamera,
};

/// The fade's context, or null when this frame fades nothing: no active
/// camera, no enabled `FollowCamera` with `fade_occluders` on and a live
/// target on it, or a frame not drawn from it — `eye` is not where the
/// active camera stands (the editor's fly camera, a saved view).
fn fadeContext(world: *const World, matrices: *const world_matrices_mod.WorldMatrices, eye: Vec) ?FadeContext {
    const camera = activeCameraEntity(world) orelse return null;
    const follow = world.getComponent(camera, components.FollowCamera) orelse return null;
    if (!follow.enabled or !follow.fade_occluders) return null;
    const target = follow.target;
    if (target == camera or !world.isAlive(target)) return null;
    const own = matrices.worldOf(camera);
    const here = math.vec3(eye[0], eye[1], eye[2]);
    const gap = math.vec3(own[3][0], own[3][1], own[3][2]) - here;
    const tolerance = 1e-3 + 1e-6 * math.length3(here)[0];
    if (!(math.length3(gap)[0] <= tolerance)) return null;
    return .{ .camera = camera, .target = target, .follow = follow.* };
}

/// Whether `entity` is `ancestor` or under it (at most 64 levels up, the
/// hierarchy's own limit).
fn isWithin(world: *const World, entity: Entity, ancestor: Entity) bool {
    var current = entity;
    for (0..64) |_| {
        if (current == ancestor) return true;
        current = world.getParent(current) orelse return false;
    }
    return false;
}

/// The smallest box holding both.
fn unionBox(left: culling.Box, right: culling.Box) culling.Box {
    var out = left;
    for (0..3) |axis| {
        out.min[axis] = @min(left.min[axis], right.min[axis]);
        out.max[axis] = @max(left.max[axis], right.max[axis]);
    }
    return out;
}

/// How many of a map's texels from where a point lies its shadow is looked up
/// at most (`pbr.wgsl`): the widest tent and the comparison's own texel, the
/// offset along the normal, and more than one to spare.
const hard_texels = 6;
/// The same where shadows are soft: they search 64.
const soft_texels = 68;

/// A shader of a person's own may look up the shadow of any place, in view or
/// not (docs/RENDERING.md → "Custom materials"): in a frame that may draw one,
/// every caster a light's maps hold is drawn into them. After `syncKept`, before
/// anything is collected.
pub fn reachForCustom(self: *WorldRenderer, world: *const World) void {
    if (!mayDrawCustom(self, world)) return;
    // Where `prepareCulling` wrote them: a frame that let the atlas go since has another room now.
    for (@constCast(self.cull_reach.lights)) |*light| light.seen = .{};
}

fn mayDrawCustom(self: *WorldRenderer, world: *const World) bool {
    for (world.entitiesWith(components.Terrain)) |entity| {
        const terrain = world.getComponent(entity, components.Terrain).?;
        const material = world.getComponent(entity, components.MaterialComponent) orelse self.materialFileFor(terrain.getMaterial()) orelse continue;
        if (material.getShader().len > 0) return true;
    }
    for (world.entitiesWith(components.ModelScatter)) |entity| {
        const material = world.getComponent(entity, components.MaterialComponent) orelse continue;
        if (material.getShader().len > 0) return true;
    }
    if (world.rules_grow_models) for (world.entitiesWith(components.TerrainScatter)) |entity| {
        const set = world.getComponent(entity, components.TerrainScatter).?;
        for (set.used()) |*rule| {
            if (!asset_path.isAssetRef(rule.getMesh())) continue;
            const material = self.materialFileFor(rule.modelMaterial()) orelse continue;
            if (material.getShader().len > 0) return true;
        }
    };
    // Counted as each was made.
    if (self.kept.ready) return self.kept.table.custom > 0;
    for (world.entitiesWith(components.MeshRenderer)) |entity| if (wearsCustom(self, world, entity)) return true;
    return false;
}

/// Whether `entity` draws a shader of a person's own where it is in view.
pub fn wearsCustom(self: *WorldRenderer, world: *const World, entity: Entity) bool {
    const renderer = world.getComponent(entity, components.MeshRenderer) orelse return false;
    if (!renderer.visible) return false;
    const worn = world.getComponent(entity, components.MaterialComponent) orelse self.materialFileFor(renderer.getMaterial()) orelse return false;
    return worn.getShader().len > 0;
}

/// Where a frame's lights with maps are written down.
pub fn roomOf(self: *WorldRenderer) struct { lights: []culling.ShadowLight, volumes: []culling.Frustum } {
    if (self.shadow_maps.atlas_active) {
        const atlas = self.shadow_maps.atlas.?;
        return .{ .lights = &atlas.cull_lights, .volumes = &atlas.cull_volumes };
    }
    return .{ .lights = &self.cull_lights, .volumes = &self.cull_volumes };
}

/// Set this frame's culling volumes (docs/RENDERING.md → "Culling"): the
/// camera's frustum, and every light with a shadow map, with whose shadow under
/// it can be seen. `view_proj` is without TAA's shift: that is less than half a
/// pixel, and a pixel shows what is at its middle, so what the shifted picture
/// shows at its very edge is still inside. With `culling_enabled` off there is no
/// view, and nothing is culled.
pub fn prepareCulling(self: *WorldRenderer, view_proj: Mat, frame: *const shadow.ShadowFrameData, lights: []const @import("../scene/light/light.zig").GpuLight) void {
    self.cull_stats = .{};
    self.views.beginFrame();
    self.view_depth = .{ view_proj[0][3], view_proj[1][3], view_proj[2][3], view_proj[3][3] };
    self.view_up = math.length3(math.vec3(view_proj[0][1], view_proj[1][1], view_proj[2][1]))[0];
    if (!self.culling_enabled) {
        self.cull_view = null;
        self.cull_reach = .{};
        return;
    }
    self.cull_view = culling.Frustum.fromViewProj(view_proj);
    const sight = culling.Sight.of(view_proj);
    const room = roomOf(self);
    var count: usize = 0;
    if (frame.has_directional) {
        const cascades = frame.cascades[0..std.math.clamp(frame.cascade_count, 1, constants.MAX_SUN_CASCADES)];
        const volumes = room.volumes[0..cascades.len];
        var texel: f32 = 0;
        for (cascades, volumes) |*cascade, *volume| {
            volume.* = .fromViewProj(cascade.view_proj);
            texel = @max(texel, cascade.texel_world);
        }
        // The sun shines the way the depth of its maps grows.
        const depth = &cascades[0].view_proj;
        const margin = texel * @as(f32, if (frame.sun_penumbra > 0) soft_texels else hard_texels);
        // The matrix is fitted to the view, and its last digits turn with it. The direction is the sun's alone.
        const way = cascades[0].direction;
        room.lights[count] = .{
            .seen = culling.castersInto(&sight, .{ -depth[0][2], -depth[1][2], -depth[2][2], 0 }, margin),
            .holds = .{ .boxes = volumes },
            .sun = .{ way[0], way[1], way[2] },
        };
        count += 1;
    }
    for (frame.spot_shadows[0..@min(frame.spot_shadow_count, constants.MAX_SPOT_SHADOWS)], 0..) |*spot, slot| {
        if (spot.light_index >= lights.len) continue;
        const light = lights[spot.light_index];
        const volume = &room.volumes[constants.MAX_SUN_CASCADES + slot];
        volume.* = .fromViewProj(spot.view_proj);
        const texel = 2 * spot.far * spot.tan_half_fov / @as(f32, constants.SPOT_SHADOW_SIZE);
        const margin = texel * @as(f32, if (spot.radius > 0) soft_texels else hard_texels);
        room.lights[count] = .{ .seen = culling.castersInto(&sight, .{ light.pos_x, light.pos_y, light.pos_z, 1 }, margin), .holds = .{ .boxes = volume[0..1] } };
        count += 1;
    }
    for (frame.local_shadows[0..@min(frame.local_shadow_count, constants.MAX_SHADOW_CASTING_LIGHTS)]) |local| {
        if (local.light_index >= lights.len) continue;
        const light = lights[local.light_index];
        // The cube map's far plane is the range (at least 0.2 m, as
        // `shadow_system.buildPointLightMatrices` clamps it).
        const range = @max(local.range, 0.2);
        const margin = 2 * range / @as(f32, constants.POINT_SHADOW_SIZE) * hard_texels;
        room.lights[count] = .{
            .seen = culling.castersInto(&sight, .{ light.pos_x, light.pos_y, light.pos_z, 1 }, margin),
            .holds = .{ .ball = .{ .center = .{ light.pos_x, light.pos_y, light.pos_z }, .radius = range } },
        };
        count += 1;
    }
    // A probe's capture draws none of the atlas's maps.
    if (self.shadow_maps.atlas_active and !self.capturing) for (&self.shadow_maps.atlas.?.slots, 0..) |*slot, index| {
        if (!slot.used or slot.side == 0) continue;
        const lamp = &slot.wanted;
        const texel = 2 * lamp.range * lamp.lens[2] / @as(f32, @floatFromInt(slot.side));
        const margin = texel * @as(f32, if (lamp.lens[3] > 0) soft_texels else hard_texels);
        const volume = &room.volumes[constants.MAX_SUN_CASCADES + constants.MAX_SPOT_SHADOWS + index];
        if (lamp.spot) volume.* = .fromViewProj(lamp.matrices[0]);
        room.lights[count] = .{
            .seen = culling.castersInto(&sight, lamp.position ++ [1]f32{1}, margin),
            .holds = if (lamp.spot) .{ .boxes = volume[0..1] } else .{ .ball = .{ .center = lamp.position, .radius = lamp.range } },
        };
        count += 1;
    };
    self.cull_reach = .{ .lights = room.lights[0..count] };
}

/// Where a draw bounded by `local_bounds` (null: never culled) placed by
/// `model` goes this frame.
pub fn visibilityOf(self: *WorldRenderer, local_bounds: ?culling.Box, model: Mat, casts: bool) culling.Visibility {
    if (self.cull_view == null) return .drawn;
    const bounds = local_bounds orelse return .drawn;
    return worldVisibility(self, culling.transformBox(bounds, model), casts);
}

/// When the detail decision already required a box in world space.
pub fn worldVisibility(self: *WorldRenderer, box: culling.Box, casts: bool) culling.Visibility {
    const view = self.cull_view orelse return .drawn;
    const visibility = culling.classify(box, view, casts, self.cull_reach);
    if (visibility != .drawn or !self.occludedBox(box)) return visibility;
    // In the frustum but behind a wall: the shadow passes may still want it.
    return if (casts and self.cull_reach.reaches(box)) .shadow_only else .culled;
}

/// Whether nothing of a draw shows this frame, nor its shadow: `visibilityOf`'s
/// `.culled`, asked before the work of making the draw (a pose, a morph, an
/// upload). Counted as left out when it says so, else not: the draw will be.
pub fn isUnseen(self: *WorldRenderer, local_bounds: ?culling.Box, model: Mat, casts: bool) bool {
    const counted = self.cull_stats;
    if (self.visibilityOf(local_bounds, model, casts) == .culled) {
        self.cull_stats.meshes +|= 1;
        return true;
    }
    self.cull_stats = counted;
    return false;
}

/// Whether `box` (world space) is wholly hidden behind this frame's
/// occluders — counted in `cull_stats.occluded` when it is.
pub fn occludedBox(self: *WorldRenderer, box: culling.Box) bool {
    if (!self.occlusion_active) return false;
    const buffer = self.occlusion orelse return false;
    if (!buffer.occluded(box)) return false;
    self.cull_stats.occluded +|= 1;
    self.views.noteHidden(self.allocator, box);
    return true;
}

/// Fill this frame's occlusion buffer (docs/RENDERING.md → "Occlusion
/// culling") with every enabled `Occluder` the camera can see that is
/// really solid: a visible `MeshRenderer` drawing the `cube` or `plane`
/// primitive (after its `Lod`) in an opaque material with no alpha test.
/// No such occluder, no occlusion: nothing is tested this frame.
pub fn prepareOcclusion(self: *WorldRenderer, world: *const World, view_proj: Mat, camera_pos: Vec) !void {
    self.occlusion_active = false;
    const view = self.cull_view orelse return;
    const entities = world.entitiesWith(components.Occluder);
    if (entities.len == 0) return;
    const buffer = self.occlusion orelse blk: {
        const created = try self.allocator.create(occlusion_mod.Buffer);
        created.* = .{};
        self.occlusion = created;
        break :blk created;
    };
    buffer.clear(view_proj);
    for (entities) |entity| {
        const marker = world.getComponent(entity, components.Occluder) orelse continue;
        if (!marker.enabled) continue;
        // Drawn faded, it hides nothing: what is behind shows through.
        if (self.fadeShareOf(entity) > 0) continue;
        const renderer = world.getComponent(entity, components.MeshRenderer) orelse continue;
        if (!renderer.visible) continue;
        const model = self.world_matrices.worldOf(entity);
        const mesh_name = if (world.getComponent(entity, components.Lod)) |lod| blk: {
            const origin = math.vec3(model[3][0], model[3][1], model[3][2]);
            break :blk lod.choose(renderer.getMesh(), math.length3(origin - camera_pos)[0]) orelse continue;
        } else renderer.getMesh();
        const primitive = Primitive.fromName(mesh_name) orelse continue;
        const shape: occlusion_mod.Buffer.Shape = switch (primitive) {
            .cube => .solid,
            .plane => .plane,
            else => continue,
        };
        const choice = self.materialChoice(renderer.getMaterial());
        const overrides = world.getComponent(entity, components.MaterialComponent) orelse self.materialFileFor(renderer.getMaterial());
        const material = self.resolveMaterial(choice.material, choice.texture, overrides, choice.filter);
        // See-through or cut out: it does not hide what is behind it.
        if (material.isTranslucent() or material.params.alpha_cutoff > 0) continue;
        _ = try self.meshBuffer(primitive);
        const bounds = self.mesh_bounds[@backingInt(primitive)] orelse continue;
        if (!view.intersects(culling.transformBox(bounds, model))) continue;
        buffer.addBox(bounds, model, shape);
    }
    self.occlusion_active = buffer.faces > 0;
}

/// **Which meshes the game camera fades this frame** (docs/RENDERING.md →
/// "Fading what is in the way"), into `fade_shares` by entity id. Only
/// when the frame is drawn from the scene's active camera (`eye` at its
/// world position) and that camera's enabled `FollowCamera` has a live
/// target and `fade_occluders` on — the editor's fly camera, a saved
/// view and a probe's capture fade nothing. Each `MeshRenderer`'s world
/// box (every primitive of a model, its `Lod`'s choice) goes through
/// `occluder_fade.Sight` from the eye to the middle of the target's own
/// meshes, and a box that holds the target (a canopy over it) through its
/// model's own triangles (`meshCrosses`); the target, the camera and
/// everything under either never fade.
/// A live frame eases each fade by the scene clock (`fades`); a readback
/// shows each where it is going and leaves the table alone.
pub fn prepareFades(self: *WorldRenderer, world: *const World, eye: Vec, time: f32) !void {
    self.fade_shares.clearRetainingCapacity();
    self.faded_count = 0;
    // A reflection probe's capture is the room, not the player's view —
    // and it runs inside another render: the table is the outer frame's.
    if (self.capturing) return;
    const context = fadeContext(world, &self.world_matrices, eye) orelse {
        // Another view came between: the game camera's next frame
        // starts settled, never from a fade half a minute old.
        if (!self.readback) self.fades.forget();
        return;
    };
    const follow = context.follow;
    const focus = try self.targetFocus(world, context.target, eye);
    const sight = occluder_fade.Sight.init(.{ eye[0], eye[1], eye[2] }, focus, follow.fade_radius, follow.fade_near);
    const fan = sight.fan();
    const limit = world.idLimit();
    const step: ?occluder_fade.Step = if (self.readback) null else try self.fades.begin(self.allocator, time, world.write_revision >> 40, limit);
    try self.fade_shares.resize(self.allocator, limit);
    @memset(self.fade_shares.items, 0);
    for (world.entitiesWith(components.MeshRenderer)) |entity| {
        const renderer = world.getComponent(entity, components.MeshRenderer) orelse continue;
        if (!renderer.visible) continue;
        const model = self.world_matrices.worldOf(entity);
        const box = (try self.entityBox(world, entity, renderer, model, eye)) orelse continue;
        const verdict = sight.judge(box);
        // The player never fades, nor anything the camera carries.
        const wanted = verdict != .clear and !isWithin(world, entity, context.target) and !isWithin(world, entity, context.camera) and switch (verdict) {
            .clear => false,
            .blocked => true,
            .look_closer => try self.meshCrosses(world, entity, renderer, model, eye, &fan),
        };
        const amount: f32 = if (step) |moved| self.fades.advance(entity, wanted, moved) else if (wanted) 1 else 0;
        const share = occluder_fade.removedFraction(amount, follow.fade_opacity);
        self.fade_shares.items[entity] = share;
        if (share > 0) self.faded_count +|= 1;
    }
}

/// The share of `entity`'s pixels the last render's occluder fade removed
/// (docs/RENDERING.md → "Fading what is in the way"): 0 for anything
/// nothing faded, and for every entity on a frame that faded nothing.
pub fn fadeShareOf(self: *const WorldRenderer, entity: Entity) f32 {
    const index: usize = entity;
    return if (index < self.fade_shares.items.len) self.fade_shares.items[index] else 0;
}

/// The middle of what the target draws — every visible `MeshRenderer` at
/// or under it — or its own world position when it draws nothing: the
/// point the fade keeps a clear line to. A model whose origin is at its
/// feet is aimed at its middle, so the ground it stands on is not on the
/// line.
pub fn targetFocus(self: *WorldRenderer, world: *const World, target: Entity, eye: Vec) ![3]f32 {
    var stack: [max_focus_entities]Entity = undefined;
    var count: usize = 1;
    stack[0] = target;
    var visited: usize = 0;
    var bounds: ?culling.Box = null;
    while (count > 0 and visited < max_focus_entities) : (visited += 1) {
        count -= 1;
        const entity = stack[count];
        if (world.getComponent(entity, components.MeshRenderer)) |renderer| {
            if (renderer.visible) {
                if (try self.entityBox(world, entity, renderer, self.world_matrices.worldOf(entity), eye)) |box| {
                    bounds = if (bounds) |sofar| unionBox(sofar, box) else box;
                }
            }
        }
        for (world.getChildren(entity) orelse &.{}) |child| {
            if (count < stack.len) {
                stack[count] = child;
                count += 1;
            }
        }
    }
    if (bounds) |box| return box.center();
    const own = self.world_matrices.worldOf(target);
    return .{ own[3][0], own[3][1], own[3][2] };
}

/// Whether one of the triangles `entity`'s model draws crosses `fan` —
/// the closer look a box around the target gets (`Verdict.look_closer`):
/// the canopy over the player is in the way, the island under it is not.
/// The fan goes into each primitive's own space rather than every vertex
/// into the world's. A primitive mesh (a cube, a sphere) is its box and
/// is never looked into: false.
pub fn meshCrosses(self: *WorldRenderer, world: *const World, entity: Entity, renderer: *const components.MeshRenderer, model: Mat, eye: Vec, fan: *const occluder_fade.Fan) !bool {
    const mesh_name = if (world.getComponent(entity, components.Lod)) |lod| blk: {
        const origin = math.vec3(model[3][0], model[3][1], model[3][2]);
        break :blk lod.choose(renderer.getMesh(), math.length3(origin - eye)[0]) orelse return false;
    } else renderer.getMesh();
    if (!asset_path.isAssetRef(mesh_name)) return false;
    const ref = asset_path.parseRef(mesh_name);
    const asset = self.assets.mesh(ref.path) orelse return false;
    for (asset.model.primitives) |*primitive| {
        if (ref.fragment) |fragment| {
            if (!std.mem.eql(u8, primitive.name, fragment)) continue;
        }
        const inverse = zm.inverse(math.mul(primitive.transform, model));
        const local = fan.transformed(.{ inverse[0], inverse[1], inverse[2], inverse[3] });
        const vertices = primitive.mesh.vertices;
        const indices = primitive.mesh.indices;
        var corner: usize = 0;
        while (corner + 2 < indices.len) : (corner += 3) {
            const first = indices[corner];
            const second = indices[corner + 1];
            const third = indices[corner + 2];
            if (first >= vertices.len or second >= vertices.len or third >= vertices.len) continue;
            const a = vertices[first];
            const b = vertices[second];
            const c = vertices[third];
            if (local.hitsTriangle(.{ a.px, a.py, a.pz }, .{ b.px, b.py, b.pz }, .{ c.px, c.py, c.pz })) return true;
        }
    }
    return false;
}

/// The world box of everything `entity`'s `MeshRenderer` draws this
/// frame — its `Lod`'s choice, every primitive of a model (a skinned one
/// at its bind pose) — or null when it draws nothing yet: a model still
/// loading, an unknown mesh, a `Lod` past its cull distance.
pub fn entityBox(self: *WorldRenderer, world: *const World, entity: Entity, renderer: *const components.MeshRenderer, model: Mat, eye: Vec) !?culling.Box {
    const mesh_name = if (world.getComponent(entity, components.Lod)) |lod| blk: {
        const origin = math.vec3(model[3][0], model[3][1], model[3][2]);
        break :blk lod.choose(renderer.getMesh(), math.length3(origin - eye)[0]) orelse return null;
    } else renderer.getMesh();
    if (Primitive.fromName(mesh_name)) |primitive| {
        _ = try self.meshBuffer(primitive);
        const bounds = self.mesh_bounds[@backingInt(primitive)] orelse return null;
        return culling.transformBox(bounds, model);
    }
    if (!asset_path.isAssetRef(mesh_name)) return null;
    const ref = asset_path.parseRef(mesh_name);
    const asset = self.assets.mesh(ref.path) orelse return null;
    var out: ?culling.Box = null;
    for (asset.model.primitives) |*primitive| {
        if (ref.fragment) |fragment| {
            if (!std.mem.eql(u8, primitive.name, fragment)) continue;
        }
        const bounds = (try self.primitiveBounds(primitive)) orelse continue;
        const box = culling.transformBox(bounds, math.mul(primitive.transform, model));
        out = if (out) |sofar| unionBox(sofar, box) else box;
    }
    return out;
}

/// A glTF primitive's box in its own frame (its vertices, before the
/// node transform), measured once and kept until the asset cache changes.
pub fn primitiveBounds(self: *WorldRenderer, primitive: *const gltf.Primitive) !?culling.Box {
    if (primitive.local_bounds) |box| return .{ .min = box.min, .max = box.max };
    if (self.primitive_bounds_generation != self.assets.generation) {
        self.primitive_bounds.clearRetainingCapacity();
        self.primitive_bounds_generation = self.assets.generation;
    }
    const slot = try self.primitive_bounds.getOrPut(self.allocator, @intFromPtr(primitive));
    if (!slot.found_existing) slot.value_ptr.* = culling.boxOfVertices(primitive.mesh.vertices);
    return slot.value_ptr.*;
}
