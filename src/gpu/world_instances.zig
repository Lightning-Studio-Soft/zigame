//! The mesh draws: every `MeshRenderer` collected into instances and pushed as
//! draws, opaque draws batched into instanced runs, translucent ones planned and
//! sorted far to near, placeholders for what is still loading, and the crowds
//! (GPU-driven, or walked on the CPU as the pixel reference) (docs/RENDERING.md ->
//! "Batching", docs/SCALE.md -> "Drawing"). Methods of `WorldRenderer`,
//! re-declared there.

const std = @import("std");
const wgpu = @import("wgpu");
const math = @import("../math/vec.zig");
const World = @import("../ecs/world.zig").World;
const Entity = @import("../ecs/sparse_set.zig").Entity;
const ErasedStore = @import("../ecs/erased_store.zig").ErasedStore;
const components = @import("../components/mod.zig");
const gpu_types = @import("gpu_types.zig");
const forward = @import("forward_pipeline.zig");
const asset_path = @import("../assets/asset_path.zig");
const gltf = @import("../assets/gltf.zig");
const model_bounds = @import("../assets/model_bounds.zig");
const animation = @import("../animation/animation.zig");
const crowd_mod = @import("../crowd/crowd.zig");
const crowd_draw_mod = @import("crowd_draw.zig");
const particle_pipeline_mod = @import("particle_pipeline.zig");
const velocity_pass_mod = @import("velocity_pass.zig");
const layered_pipeline = @import("layered_pipeline.zig");
const asset_cache = @import("../assets/cache.zig");
const culling = @import("culling.zig");
const transparency = @import("transparency.zig");
const Vec = math.Vec;
const Mat = math.Mat;
const InstanceData = gpu_types.InstanceData;
const log = @import("../util/log.zig").scoped(.render);

const world_renderer = @import("world_renderer.zig");
const world_decals = @import("world_decals.zig");
const world_surface = @import("world_surface.zig");
const world_materials = @import("world_materials.zig");
const world_lighting = @import("world_lighting.zig");
const world_shapes = @import("world_shapes.zig");
const world_skinning = @import("world_skinning.zig");
const world_spawner_ghosts = @import("world_spawner_ghosts.zig");
const Primitive = world_renderer.Primitive;
const WorldRenderer = world_renderer.WorldRenderer;
const materialFor = world_materials.materialFor;
const placeholder_material = world_materials.placeholder_material;
const unit_box = world_materials.unit_box;
const min_placeholder_extent = world_materials.min_placeholder_extent;
const ResolvedMaterial = world_materials.ResolvedMaterial;

/// A translucent draw waiting to be sorted: `depth` is the distance from the
/// camera to the instance's origin, and the pass runs farthest first. Its
/// instance is laid out only after the sort (`flushTranslucent`), so equal
/// neighbours in the sorted order sit side by side and merge into one
/// instanced draw (docs/RENDERING.md → "Transparency"). Never moved by the
/// sort — about 300 bytes each; `DepthKey`s are sorted instead.
pub const PendingDraw = struct {
    draw: forward.DrawCommand,
    instance: InstanceData,
    depth: f32,
    /// The box all of it is in, in its own frame; null when it may be
    /// anywhere. Which effects are behind it goes by that.
    bounds: ?culling.Box,

    /// Whether `next`, right after `self` in the sorted order, can join its
    /// instanced draw: the same mesh, material and pipeline variant, and no
    /// skin (each skinned draw has its own joints).
    fn mergesWith(self: *const PendingDraw, next: *const PendingDraw) bool {
        const left = self.draw;
        const right = next.draw;
        return left.skin_vertex_buffer == null and right.skin_vertex_buffer == null and
            left.material_bind_group == right.material_bind_group and
            left.vertex_buffer == right.vertex_buffer and
            left.index_buffer == right.index_buffer and
            left.vertex_count == right.vertex_count and
            left.index_count == right.index_count and
            left.double_sided == right.double_sided and
            left.translucent == right.translucent and
            left.uv_pair_buffer == right.uv_pair_buffer and
            left.occlusion_map == right.occlusion_map and
            left.layers.eql(right.layers) and
            left.layer_textures == right.layer_textures and
            left.surface.eql(right.surface) and
            left.wear.eql(right.wear) and
            left.ground == right.ground and
            left.scene_bind_group == right.scene_bind_group and
            left.custom == right.custom;
    }
};

/// What the translucent sort moves: a pending draw's depth and its index, 8
/// bytes, so sorting four hundred panes never shuffles their draws
/// (the particle collector learned the same: docs/RENDERING.md → "Particles"
/// → "Cost"). Equal depths keep the order they were collected in — what the
/// stable sort of whole draws gave.
const DepthKey = struct {
    depth: f32,
    index: u32,

    fn farthestFirst(_: void, left: DepthKey, right: DepthKey) bool {
        if (left.depth != right.depth) return left.depth > right.depth;
        return left.index < right.index;
    }
};

/// **One opaque draw waiting to be batched** (docs/RENDERING.md → "Batching").
/// Opaque, unskinned draws are collected here during `collectInstances`, then
/// sorted by what the GPU has to switch between them — the material's bind
/// group, the mesh's buffers, the pipeline variant, the shadow flags — and
/// every run of equals becomes ONE instanced `DrawCommand`. Ten thousand cubes
/// in six colours are six draws, not ten thousand: at 1080p on an RTX 4080 the
/// scale scene's render went from 11.2 ms and 10,500 draw calls to (see the
/// doc). The batches go front to back, and so do the instances inside each, so
/// the GPU skips most pixels another mesh will cover (`farDepth`). `order`
/// keeps the sort stable: draws at one depth keep the order the world gave
/// them, which is every draw of a 2D game.
pub const PendingOpaque = struct {
    draw: forward.DrawCommand,
    instance: InstanceData,
    order: u32,
    /// How far from the camera its far side is (`depthStep`).
    depth: u8,
    /// Its mesh's own box; null: it may be anywhere.
    bounds: ?culling.Box,

    /// Whether `other` can be drawn by the same instanced call.
    fn batchesWith(self: *const PendingOpaque, other: *const PendingOpaque) bool {
        const left = self.draw;
        const right = other.draw;
        return left.material_bind_group == right.material_bind_group and
            left.vertex_buffer == right.vertex_buffer and
            left.index_buffer == right.index_buffer and
            left.vertex_count == right.vertex_count and
            left.index_count == right.index_count and
            left.cast_shadows == right.cast_shadows and
            left.lets_light == right.lets_light and
            left.double_sided == right.double_sided and
            left.shadow_only == right.shadow_only and
            left.uv_pair_buffer == right.uv_pair_buffer and
            left.occlusion_map == right.occlusion_map and
            left.layers.eql(right.layers) and
            left.layer_textures == right.layer_textures and
            left.surface.eql(right.surface) and
            left.wear.eql(right.wear) and
            left.ground == right.ground and
            left.scene_bind_group == right.scene_bind_group and
            left.custom == right.custom and
            @as(u32, @bitCast(left.alpha_cutoff)) == @as(u32, @bitCast(right.alpha_cutoff));
    }

    /// What the batching sort moves: the rank of the pending draw's batch
    /// (`batchKey`), nearest first by its nearest member and then in the order
    /// each batch's FIRST member appeared, the draw's own depth, and its own
    /// index (`order`, its position in `opaque_pending`).
    ///
    /// ⚠ **Never the handles' addresses.** Ordering batches by their bind
    /// group and buffer pointers made the draw order depend on where wgpu
    /// happened to allocate them: two surfaces whose depths tie (a cube's
    /// bottom on the ground) swapped winners when unrelated code allocated a
    /// few more buffers, and the editor's live-preview fixture moved a pixel.
    const Key = struct {
        rank: u32,
        order: u32,
    };

    /// Everything two draws must share to be one instanced call
    /// (`batchesWith`), as plain words a hash map can key on. What a wear brings
    /// of its mesh goes with that mesh's buffers: whether it does is enough.
    pub fn batchKey(draw: forward.DrawCommand) [11]usize {
        return .{
            if (draw.scene_bind_group) |group| @intFromPtr(group) else 0,
            @intFromPtr(draw.material_bind_group),
            @intFromPtr(draw.vertex_buffer),
            if (draw.index_buffer) |buffer| @intFromPtr(buffer) else 0,
            draw.vertex_count,
            draw.index_count,
            @as(usize, @as(u32, @bitCast(draw.alpha_cutoff))),
            (@as(usize, @intFromBool(draw.lets_light)) << 27) | (@as(usize, @intFromBool(draw.wear.wet)) << 26) | (@as(usize, @intFromBool(draw.wear.rest != null)) << 25) | (@as(usize, @intFromBool(draw.wear.colors != null)) << 24) |
                (@as(usize, draw.surface.bits.mask) << 16) | (@as(usize, draw.layers.bits.mask) << 5) | (@as(usize, @intFromBool(draw.occlusion_map)) << 4) | (@as(usize, @intFromBool(draw.uv_pair_buffer != null)) << 3) |
                (@as(usize, @intFromBool(draw.shadow_only)) << 2) | (@as(usize, @intFromBool(draw.cast_shadows)) << 1) | @intFromBool(draw.double_sided),
            if (draw.custom) |custom| @intFromPtr(custom) else 0,
            // Nothing lies on a surface with layers.
            if (draw.layer_textures) |textures| @intFromPtr(textures) else @intFromPtr(draw.wear.mask),
            if (draw.ground) |ground| @intFromPtr(ground) else 0,
        };
    }
};

/// A batch of opaque draws while they are put in order: the depth of its
/// nearest member, and which batch it was to appear.
const Batch = struct {
    depth: u8,
    first: u32,

    fn nearestFirst(_: void, left: Batch, right: Batch) bool {
        if (left.depth != right.depth) return left.depth < right.depth;
        return left.first < right.first;
    }
};

pub fn collectInstances(self: *WorldRenderer, arena: std.mem.Allocator, world: *const World, camera_pos: Vec) !void {
    self.instances.clearRetainingCapacity();
    self.moved_panes.clearRetainingCapacity();
    self.draws.clearRetainingCapacity();
    self.translucent.clearRetainingCapacity();
    self.opaque_pending.clearRetainingCapacity();
    self.instance_previous.clearRetainingCapacity();
    self.pending_previous.clearRetainingCapacity();
    self.joint_draw_count = 0;
    // No receiver yet: every drawn mesh lowers it (`noteReceiver`).
    self.receiver_floor = std.math.inf(f32);
    self.joint_uploads.clearRetainingCapacity();
    self.pose_cache.clearRetainingCapacity();
    self.pose_evaluations = 0;
    self.heaviest_entity = null;
    self.heaviest_triangles = 0;
    // Phase 22: the styles start over at the PBR entry; no outline yet.
    self.styles.clearRetainingCapacity();
    try self.styles.append(self.allocator, gpu_types.StyleParams.none);
    self.style_lookup.clearRetainingCapacity();
    self.layer_params.clearRetainingCapacity();
    self.layer_lookup.clearRetainingCapacity();
    self.sees_through = false;
    self.outline_draws.clearRetainingCapacity();
    self.fur_draws.clearRetainingCapacity();
    self.fur_cache.begin(self.allocator, world, self.assets.models_gone);
    const stores = Stores.of(world);
    self.surfaces.begin(world);
    self.decal_marks.clear();
    try self.planDecals(arena, world, camera_pos);

    if (self.kept.ready) {
        try self.collectKept(arena, world, &stores, camera_pos);
    } else for (world.entitiesWith(components.MeshRenderer)) |entity| try self.collectEntity(arena, world, &stores, entity, camera_pos);
    try dressWaiting(self, arena, world, &stores, camera_pos);
    // A morphed copy nobody drew this frame is released. Not by a probe's capture:
    // what it does not see, the frame after it may, coming from the copy's shape.
    if (!self.capturing) self.pruneMorphBuffers();
    // Ground from noise and moving water (docs/RENDERING.md → "Terrain
    // and water"): meshes the renderer builds itself, drawn like any other.
    try self.collectTerrains(world, camera_pos);
    try @import("model_scatter.zig").collect(self, world, camera_pos);
    try self.collectWaters(world, camera_pos);
    // Live XPBD cloth meshes (`cloth.Handle`).
    try self.collectCloths(world, camera_pos);
    // The procedural worlds' streamed chunks (docs/PROCGEN.md → "Drawing").
    try self.collectChunks(world, camera_pos);
    self.draw_scene_group = null;
    // Mesh particles are meshes: lit, shadowed, and sorted with the
    // translucent meshes below (docs/RENDERING.md → "Particles").
    // A Spawner's burst before it starts, where Play will put it
    // (docs/EDITOR.md -> "Spawners"); nothing in the world.
    try world_spawner_ghosts.collect(self, world, camera_pos);
    try self.collectMeshParticles(world, camera_pos);
    try self.effect_draw.addDebris(self, camera_pos);
    // A crowd's units are meshes too: one instanced draw per crowd
    // (docs/SCALE.md → "Drawing"), until Phase 25 part 2's GPU-driven path.
    try self.collectCrowds(world);
    if (self.kept.ready) {
        try self.flushKept(arena);
        try self.height_scatter.growth.settle(self);
    } else {
        try self.chooseAmongPending(arena);
        try self.flushOpaque(arena);
    }
    // After the skin and other opaque occluders, before glass.
    try self.draws.appendSlice(self.allocator, self.fur_draws.items);
    self.opaque_count = self.draws.items.len;
    // Refresh the GPU memory sum `frameStats` reports (a compare when the
    // asset cache has not changed).
    _ = self.gpuMemory();
    // Blending needs the far surfaces drawn first, and the depth-test pass
    // needs every opaque surface already there — so: opaque, then sorted.
    // Laid out by `planTranslucent`, once the particle emitters are known.
    if (self.looks.any()) for (self.translucent.items) |*pending| {
        if (pending.draw.water == null) pending.depth = self.looks.depthOf(math.vec3(pending.instance.model_c3[0], pending.instance.model_c3[1], pending.instance.model_c3[2]), pending.depth);
    };
    const keys = try arena.alloc(DepthKey, self.translucent.items.len);
    for (self.translucent.items, keys, 0..) |pending, *key, index| key.* = .{ .depth = pending.depth, .index = @intCast(index) };
    std.mem.sort(DepthKey, keys, {}, DepthKey.farthestFirst);
    self.translucent_order.clearRetainingCapacity();
    try self.translucent_order.ensureTotalCapacity(self.allocator, keys.len);
    for (keys) |key| self.translucent_order.appendAssumeCapacity(key.index);
}

/// The stores the collect loop asks for every entity, looked up once a frame:
/// 10,500 hash lookups were 0.3 ms. Null for a component nobody has, so a
/// scene without a `Lod`, an `Outline` or a `HitFlash` never looks for one.
pub const Stores = struct {
    lod: ?*ErasedStore,
    fur: ?*ErasedStore,
    outline: ?*ErasedStore,
    face: ?*ErasedStore,
    flash: ?*ErasedStore,
    /// Only an entity with `AnimationLayers` asks for a plan.
    layers: ?*ErasedStore,
    /// Set in a world where somebody has bones turned by hand.
    bones: ?*ErasedStore,
    /// Set in a world where a tick bent a limb.
    limbs: ?*ErasedStore,
    /// Set in a world where the physics made something of a pose.
    bodies: ?*ErasedStore,
    /// Somebody has a `SurfaceWear`.
    worn: bool,
    shapes: ?*ErasedStore,
    /// Set where a script wore a shape for this picture alone.
    shown_shapes: ?*ErasedStore,

    pub fn of(world: *const World) Stores {
        return .{
            .lod = world.getStore(components.typeId(components.Lod)),
            .fur = world.getStore(components.typeId(components.Fur)),
            .outline = world.getStore(components.typeId(components.Outline)),
            .face = world.getStore(components.typeId(components.FaceShading)),
            .flash = world.getStore(components.typeId(components.HitFlash)),
            .layers = animation.layers.storeOf(world),
            .bones = animation.bone_turns.storeOf(world),
            .limbs = animation.layers.limbStoreOf(world),
            .bodies = animation.body_pose.storeOf(world),
            .worn = world.entitiesWith(components.SurfaceWear).len > 0,
            .shapes = world.getStore(components.typeId(components.BlendShapes)),
            .shown_shapes = animation.shown_shapes.storeOf(world),
        };
    }

    /// `entity`'s `T` in `store`.
    pub fn get(comptime T: type, store: ?*ErasedStore, entity: Entity) ?*const T {
        const bytes = (store orelse return null).getPtr(entity) orelse return null;
        return @ptrCast(@alignCast(bytes));
    }
};

/// Everything `entity`'s `MeshRenderer` draws this frame, pushed as draws; or,
/// while a kept draw is made (`Keeping.recorder`), what it draws on any frame,
/// written down there.
pub fn collectEntity(self: *WorldRenderer, arena: std.mem.Allocator, world: *const World, stores: *const Stores, entity: Entity, camera_pos: Vec) !void {
    const recorder = self.kept.recorder;
    const renderer = world.getComponent(entity, components.MeshRenderer) orelse return;
    if (!renderer.visible) return;
    const model = self.world_matrices.worldOf(entity);
    // Where it was last frame, for motion vectors (`model` itself on
    // a frame that draws none).
    const previous_model = self.previousWorld(entity, model);
    self.draw_scene_group = self.probeGroupFor(model);
    self.surface_frame = model;
    self.surface_wear = if (stores.worn) world_surface.wearOf(self, world, entity) else null;
    defer {
        self.surface_frame = null;
        self.surface_wear = null;
    }
    const choice = self.materialChoice(renderer.getMaterial());
    // An inline `Material` component is the more specific authoring and
    // wins; without one, a `MeshRenderer.material` naming a material
    // FILE is loaded and worn instead (docs/ASSETS.md -> "Materials as
    // files"). Neither is required: a plain preset or texture name
    // leaves `overrides` null and nothing changes.
    const overrides = world.getComponent(entity, components.MaterialComponent) orelse
        self.materialFileFor(renderer.getMaterial());
    // The stylized look of this entity (docs/RENDERING.md → "Toon
    // shading" and after): each null when the scene never asked.
    const fur = Stores.get(components.Fur, stores.fur, entity);
    const outline = Stores.get(components.Outline, stores.outline, entity);
    const face = Stores.get(components.FaceShading, stores.face, entity);
    const flash = Stores.get(components.HitFlash, stores.flash, entity);
    // A lamp's glow goes with the sun (docs/RENDERING.md → "Lamps at dusk").
    const glow = world_lighting.nightLevel(self, world, entity);
    const head_model = if (face) |shading| self.headMatrix(world, shading, entity, model) else model;
    // Only glTF primitives can be skinned; a primitive mesh (cube, ...)
    // never reads this.
    // On a live frame, the pose is sampled between the last step's
    // two clocks, at the moment the body is drawn (docs/RENDERING.md
    // → "Smooth motion"); otherwise as the animator stands.
    var presented_animator: components.Animator = undefined;
    const animator_component: ?*const components.Animator = presented: {
        const live = world.getComponent(entity, components.Animator) orelse break :presented null;
        if (self.presentation) |view| {
            if (view.animator(entity, live)) |shown| {
                presented_animator = shown;
                break :presented &presented_animator;
            }
        }
        break :presented live;
    };
    // A `Lod` beside it picks the mesh by the camera's distance, or
    // hides the entity (docs/RENDERING.md → "Level of detail").
    const by_hand = Stores.get(components.Lod, stores.lod, entity);
    const mesh_name = if (by_hand) |lod| blk: {
        const origin = math.vec3(model[3][0], model[3][1], model[3][2]);
        const distance = math.length3(origin - camera_pos)[0];
        if (recorder) |into| into.watching = .{ .origin = origin, .steps = lod.steps(), .level = lod.steps().at(distance) };
        break :blk lod.choose(renderer.getMesh(), distance) orelse {
            if (recorder == null) self.cull_stats.distance +|= 1;
            return;
        };
    } else renderer.getMesh();

    // The occluder fade (docs/RENDERING.md → "Fading what is in the
    // way"): 0 for everything not between the game camera and its
    // target, which leaves the flags exactly what they were.
    const fade = if (recorder == null) self.fadeShareOf(entity) else 0;
    const receiver = self.receiverOf(entity, renderer.receive_decals);
    const flags = gpu_types.InstanceData.Flags{ .receive_shadows = renderer.receive_shadows, .fade = fade, .receiver = receiver };
    // This entity's triangles, all its primitives together.
    var entity_triangles: u64 = 0;
    defer self.noteHeaviest(entity, entity_triangles);

    // As wide on the screen wherever it stands.
    const line_width = if (outline) |line| line.effectiveWidth() else 0;
    const requested = if (fur != null and fur.?.active()) fur else null;
    // Its coat has its turn (`dressWaiting`): it is made ready, and nothing is drawn of it now.
    const dressing = self.fur_cache.turn == entity;

    if (Primitive.fromName(mesh_name)) |primitive| {
        const coat = if (requested != null and requested.?.part_len == 0) requested else null;
        if (requested != null and coat == null) warnFurPart(self, entity, mesh_name, requested.?.partName());
        const mesh = try self.meshBuffer(primitive);
        if (dressing) {
            if (coat) |active| _ = try dressFur(self, arena, world, entity, mesh, model, active, null, 0, primitive, null);
            return;
        }
        var material = self.resolveMaterial(choice.material, choice.texture, overrides, choice.filter);
        if (glow != 1) material.params.emissive *= math.splat(glow);
        self.stylizeMaterial(&material, overrides, face, head_model, flash, false);
        const bounds = self.mesh_bounds[@backingInt(primitive)];
        const padded = withFur(self.withLine(bounds, model, line_width), model, coat);
        const visibility = try self.pushDrawWithin(mesh, model, previous_model, material, flags, renderer.cast_shadows, camera_pos, null, 0, bounds, padded);
        if (coat) |active| {
            if (visibility != .culled) {
                try pushFur(self, arena, world, entity, mesh, model, previous_model, active, null, 0, flags, .{ .primitive = primitive, .box = padded, .casts = renderer.cast_shadows, .visibility = visibility });
            } else if (recorder == null) try self.fur_cache.wait(self.allocator, world, entity, active, mesh.outline_normal_buffer, math.length3(model[3] - camera_pos)[0]);
        }
        if (visibility == .drawn) {
            entity_triangles += meshTriangles(mesh.*);
            if (outline) |line| try self.pushOutline(mesh, model, previous_model, line, null, 0, fade);
        }
    } else if (asset_path.isAssetRef(mesh_name)) {
        // Failures are logged once by the cache; the entity simply does
        // not draw. A model still loading in the background draws a
        // neutral box meanwhile (`pushPlaceholder`).
        const ref = asset_path.parseRef(mesh_name);
        const asset = self.assets.mesh(ref.path) orelse {
            if (!self.assets.isPending(ref.path)) return;
            if (recorder) |into| into.loose = true else try self.pushPlaceholder(world, entity, mesh_name, model, previous_model, flags, camera_pos);
            return;
        };
        if (recorder) |into| if (into.animated and movesByItself(asset, ref.fragment)) {
            into.loose = true;
            return;
        };
        var matched = false;
        var coated = false;
        // One of the looks the file offers, by name.
        const variant: ?u32 = if (renderer.variant_len > 0) asset.model.findVariant(renderer.getVariant()) else null;
        if (variant == null and renderer.variant_len > 0 and !self.warned_unknown_variant) {
            log.warn("entity {d}: {s} has no variant named '{s}' ({d} in the file); drawing its own look", .{ entity, ref.path, renderer.getVariant(), asset.model.variants.len });
            self.warned_unknown_variant = true;
        }
        // What the skeleton is doing, once per entity: every primitive
        // of the model shares it (and the pose cache shares the pose).
        // None while a kept draw is made: nothing in it would show one.
        const posed = recorder == null;
        const recipe: ?animation.Recipe = if (!posed) null else if (animator_component) |state| animation.motion.recipeFor(&asset.model, state, world.getComponent(entity, components.BlendTree)) else null;
        const layered = posed and stores.layers != null and stores.layers.?.getPtr(entity) != null;
        var plan: ?animation.Plan = if (layered)
            self.planFor(arena, world, entity, &asset.model, recipe, animator_component)
        else if (recipe) |base| .{ .base = base } else null;
        // Bones turned by hand (`PosedBones`), over the clips and layers.
        if (posed and stores.bones != null) {
            const lag: f32 = if (self.presentation) |view| view.lag() else 0;
            const bones = animation.bone_turns.of(arena, world, entity, &asset.model, lag);
            if (bones.len > 0) {
                if (plan == null) plan = .{ .base = .{} };
                plan.?.bones = bones;
            }
        }
        // The limbs the tick bent (`LimbIk`), after those.
        if (posed and stores.limbs != null) {
            if (animation.layers.limbsOf(world, entity)) |solve| {
                if (plan == null) plan = .{ .base = .{} };
                plan.?.limbs = solve;
                plan.?.ranges = animation.layers.rangesOf(world, entity, solve);
            }
        }
        // And over all of that what the physics made of it (`Ragdoll`).
        if (posed and stores.bodies != null) {
            if (self.bodyFor(arena, world, entity, model)) |body| {
                if (plan == null) plan = .{ .base = .{} };
                plan.?.body = body;
            }
        }
        // Where the tick found this entity's feet should go (foot IK),
        // or null — then the clip is drawn as it is.
        const ik: ?*const animation.foot_ik.Targets = if (world.getComponent(entity, animation.foot_ik.Targets)) |targets| (if (targets.any() and targets.weight > 0) targets else null) else null;
        const worn = try world_shapes.wornBy(arena, world, stores, entity, asset, if (plan) |*whole| whole else null);
        for (asset.model.primitives, asset.buffers, 0..) |*primitive, *shared_buffer, primitive_index| {
            // `mesh: "x.glb#Name"` draws one primitive: the others are
            // skipped BEFORE their morphs, or an entity per part would
            // morph (and keep a buffer for) every sibling it never draws.
            if (ref.fragment) |fragment| {
                if (!std.mem.eql(u8, primitive.name, fragment)) continue;
            }
            const coat = if (requested != null and (requested.?.part_len == 0 or std.mem.eql(u8, primitive.name, requested.?.partName()))) requested else null;
            coated = coated or coat != null;
            const weights = if (primitive.morph == null) &.{} else try animation.morph.weightsUnder(arena, &asset.model, if (plan) |*whole| &whole.base else null, if (plan) |whole| whole.layers else &.{}, primitive, worn);
            const morphs = weights.len > 0;
            // Its shape is made anew every frame, and dropped after it.
            if (morphs) if (recorder) |into| {
                into.loose = true;
                return;
            };
            matched = true;
            var material = self.modelMaterial(asset, primitive.wear(variant), choice, overrides);
            const placed = math.mul(primitive.transform, model);
            // The full mesh, or the detail level this distance needs — two
            // while one fades into the other (`gpu/world_detail.zig`).
            const detailed = by_hand == null and renderer.detail_levels and !material.isTranslucent();
            // With no Animator (or no clip of that name), the primitive
            // draws through the unskinned pipeline at its rest pose —
            // the mesh's own vertex positions are already the bind pose.
            const animated = shared_buffer.skin_vertex_buffer != null and primitive.skin != null and plan != null;
            if (dressing) {
                const active = coat orelse continue;
                const joint = if (animated) self.skinnedJointOffset(arena, ref.path, asset, primitive.skin.?, &plan.?, ik) else null;
                _ = try dressFur(self, arena, world, entity, shared_buffer, placed, active, if (joint != null) shared_buffer.skin_vertex_buffer else null, joint orelse 0, null, primitive.mesh);
                continue;
            }
            // Where it is, in whatever pose: nobody sees it, nor its shadow,
            // and it is neither posed nor morphed (docs/RENDERING.md →
            // "Unseen characters").
            const box = try self.primitiveBounds(primitive);
            var bounds = self.withLine(box, placed, line_width);
            if (morphs or animated) {
                const poses = animated and world_skinning.canPose(&asset.model, primitive.skin.?);
                bounds = self.withLine(animation.pose_reach.boxOf(&asset.model, primitive, box, if (poses) &plan.? else null, ik, weights), placed, line_width);
                const casts = renderer.cast_shadows and !material.isTranslucent() and !material.params.unlit;
                if (recorder == null and self.isUnseen(withFur(bounds, placed, coat), placed, casts)) {
                    // Its detail level is chosen all the same: it has none to
                    // fade from when it is seen again. And its textures keep the
                    // levels it would need where it stands.
                    _ = try self.partsOf(entity, primitive_index, shared_buffer, if (detailed) box else null, placed, fade);
                    self.askTextures(shared_buffer, &material, placed, bounds, false);
                    if (morphs) self.motion.noteUnseen(self, .{ .shape = .morph, .entity = entity, .part = @intCast(primitive_index) });
                    if (coat) |active| try self.fur_cache.wait(self.allocator, world, entity, active, shared_buffer.outline_normal_buffer, math.length3(model[3] - camera_pos)[0]);
                    continue;
                }
            }
            // A primitive whose morph weights are not all zero draws
            // from this entity's own morphed copy; the rest from the
            // shared buffer, as they always did.
            var buffer: *const forward.MeshBuffer = shared_buffer;
            if (morphs) {
                self.motion.same_mesh = world_skinning.hadSameMesh(self, world, entity);
                if (try self.morphedBuffer(arena, entity, @intCast(primitive_index), primitive, shared_buffer, weights)) |morphed| buffer = morphed;
            }
            const skinned_offset: ?u32 = if (animated) self.skinnedJointOffset(arena, ref.path, asset, primitive.skin.?, &plan.?, ik) else null;
            const skin_vertex_buffer = if (skinned_offset != null) buffer.skin_vertex_buffer else null;
            // It could not be posed after all: it stands as the file has it.
            if (animated and skinned_offset == null) bounds = self.withLine(animation.pose_reach.boxOf(&asset.model, primitive, box, null, null, weights), placed, line_width);
            if (glow != 1) material.params.emissive *= math.splat(glow);
            self.motion.notePose(self, entity, &asset.model, primitive.skin, skinned_offset);
            self.stylizeMaterial(&material, overrides, face, head_model, flash, skin_vertex_buffer != null);
            // A custom material's vertex colours ride the instance's
            // style lane (`custom_vs.wgsl`: 1 = the colour slot is real).
            if (material.custom != null) material.params.style = if (buffer.color_buffer != null and skin_vertex_buffer == null) 1 else 0;
            const placed_previous = math.mul(primitive.transform, previous_model);
            if (recorder) |into| {
                into.local = &primitive.transform;
                into.primitive = @intCast(primitive_index);
                into.levels = if (detailed and box != null and self.detail.on) shared_buffer.levels[0..shared_buffer.level_count] else &.{};
            }
            const parts = try self.partsOf(entity, primitive_index, buffer, if (detailed) box else null, placed, fade);
            for (parts.meshes[0..parts.len], parts.fades[0..parts.len], 0..) |*part, part_fade, part_index| {
                const part_flags = gpu_types.InstanceData.Flags{ .receive_shadows = renderer.receive_shadows, .fade = part_fade, .receiver = receiver };
                const visibility = try self.pushDrawWithin(part, placed, placed_previous, material, part_flags, renderer.cast_shadows and parts.casts(part_index), camera_pos, skin_vertex_buffer, skinned_offset orelse 0, box, withFur(bounds, placed, coat));
                if (coat) |active| {
                    if (visibility != .culled) {
                        try pushFur(self, arena, world, entity, part, placed, placed_previous, active, skin_vertex_buffer, skinned_offset orelse 0, part_flags, .{ .mesh = primitive.mesh, .box = withFur(bounds, placed, coat), .casts = renderer.cast_shadows and parts.casts(part_index), .visibility = visibility });
                    } else if (recorder == null) try self.fur_cache.wait(self.allocator, world, entity, active, part.outline_normal_buffer, math.length3(model[3] - camera_pos)[0]);
                }
                if (visibility == .drawn) {
                    entity_triangles += meshTriangles(part.*);
                    if (outline) |line| try self.pushOutline(part, placed, placed_previous, line, skin_vertex_buffer, skinned_offset orelse 0, part_fade);
                }
            }
        }
        if (matched and requested != null and !coated) warnFurPart(self, entity, mesh_name, requested.?.partName());
        if (!matched and !self.warned_unknown_mesh) {
            log.warn("entity {d}: {s} has no node named '{s}'", .{ entity, ref.path, ref.fragment orelse "" });
            self.warned_unknown_mesh = true;
        }
    } else if (!self.warned_unknown_mesh) {
        log.warn("entity {d}: unknown mesh '{s}' (primitives: cube, sphere, plane, cylinder, cone, torus; or assets/<file>.glb)", .{ entity, mesh_name });
        self.warned_unknown_mesh = true;
    }
}

/// Whether an animation shows in `asset`, or in its one node `fragment`: a skin
/// it bends or shapes it blends.
fn movesByItself(asset: *const asset_cache.MeshAsset, fragment: ?[]const u8) bool {
    for (asset.model.primitives, asset.buffers) |*primitive, *buffer| {
        if (fragment) |name| if (!std.mem.eql(u8, primitive.name, name)) continue;
        if (primitive.morph != null or (primitive.skin != null and buffer.skin_vertex_buffer != null)) return true;
    }
    return false;
}

/// Where every translucent draw goes this frame (docs/RENDERING.md →
/// "Transparency"): plan the emitters and the effects among the sorted
/// translucent meshes, lay the meshes out (merged runs never spanning a
/// point where one of those is drawn), and put the emitter draws in the
/// plan's order.
/// Everything it returns lives in `arena`.
pub fn planTranslucent(self: *WorldRenderer, arena: std.mem.Allocator) !transparency.Plan {
    const mesh_depths = try arena.alloc(f32, self.translucent_order.items.len);
    for (self.translucent_order.items, mesh_depths) |index, *depth| depth.* = self.translucent.items[index].depth;
    const result = try transparency.planWith(arena, mesh_depths, self.particle_depths.items, try self.effect_draw.placeAmong(self, arena));
    try self.flushTranslucent(result.breaks);
    // The emitters in drawing order: every step and the after-sprites
    // range index this reordered list.
    const reordered = try arena.alloc(particle_pipeline_mod.DrawCommand, self.particle_draws.items.len);
    for (result.emitter_order, reordered) |index, *draw| draw.* = self.particle_draws.items[index];
    @memcpy(self.particle_draws.items, reordered);
    return result;
}

/// Lay the sorted translucent draws out after the opaque ones, their
/// instances in the same order, and merge every run of equal neighbours
/// into one instanced draw (docs/RENDERING.md → "Transparency"). A GPU
/// blends the instances of one draw in instance order, so a merged run is
/// the same pixels as one draw each — only fewer calls. A run never
/// crosses a `break` (an item an emitter or an effect is drawn just before).
pub fn flushTranslucent(self: *WorldRenderer, breaks: []const u32) !void {
    const pending = self.translucent.items;
    const order = self.translucent_order.items;
    self.translucent_item_draw.clearRetainingCapacity();
    try self.translucent_item_draw.ensureTotalCapacity(self.allocator, order.len);
    try self.instances.ensureUnusedCapacity(self.allocator, order.len);
    var next_break: usize = 0;
    for (order, 0..) |pending_index, index| {
        const item = &pending[pending_index];
        const offset: u32 = @intCast(self.instances.items.len);
        self.instances.appendAssumeCapacity(item.instance);
        // In step with the instances. The velocity pass skips translucent
        // draws, so the instance's own matrix ("did not move") is enough.
        if (self.velocity_frame) try self.instance_previous.append(self.allocator, .{ .columns = item.instance.model_c0 ++ item.instance.model_c1 ++ item.instance.model_c2 ++ item.instance.model_c3 });
        const breaks_here = next_break < breaks.len and breaks[next_break] == index;
        if (breaks_here) next_break += 1;
        if (index > 0 and !breaks_here and pending[order[index - 1]].mergesWith(item)) {
            self.draws.items[self.draws.items.len - 1].instance_count += 1;
        } else {
            var draw = item.draw;
            draw.instance_offset = offset;
            draw.instance_count = 1;
            try self.draws.append(self.allocator, draw);
        }
        // Equal materials but for the style each instance carries: one toon
        // member and the whole draw takes the pipeline that can shade it.
        if (item.draw.toon) self.draws.items[self.draws.items.len - 1].toon = true;
        self.translucent_item_draw.appendAssumeCapacity(@intCast(self.draws.items.len - 1));
    }
}

/// The draws holding sorted translucent items `[range.start, range.end)`.
pub fn translucentDraws(self: *const WorldRenderer, range: transparency.Range) []const forward.DrawCommand {
    if (range.end <= range.start) return &.{};
    const first = self.translucent_item_draw.items[range.start];
    const last = self.translucent_item_draw.items[range.end - 1];
    return self.draws.items[first .. last + 1];
}

/// A view depth as one of 256 steps, eight to the doubling from a quarter of a
/// metre: near enough to sort by, and coarse enough that two things moving
/// side by side do not swap places every frame. An orthographic camera gives
/// every draw the same one.
pub fn depthStep(depth: f32) u8 {
    if (!(depth > 0.25)) return 0;
    // A float's exponent and first three mantissa bits are its logarithm in
    // eighths of a doubling.
    const nearest: u32 = @bitCast(@as(f32, 0.25));
    return @intCast(@min((@as(u32, @bitCast(depth)) - nearest) >> 20, 255));
}

/// How far along the view the far side of a mesh is. The far side and not the
/// middle: a floor reaches past all that stands on it, so it is drawn after
/// it, and whatever is wholly in front of another is drawn before it.
pub fn farDepth(self: *const WorldRenderer, local_bounds: ?culling.Box, model: Mat) f32 {
    const row = self.view_depth;
    var along: [3]f32 = undefined;
    for (&along, 0..) |*value, axis| value.* = model[axis][0] * row[0] + model[axis][1] * row[1] + model[axis][2] * row[2];
    var depth = model[3][0] * row[0] + model[3][1] * row[1] + model[3][2] * row[2] + row[3];
    if (local_bounds) |bounds| {
        for (along, 0..) |value, axis| depth += @max(value * bounds.min[axis], value * bounds.max[axis]);
    }
    return depth;
}

/// Put `keys` in order: by rank, by depth, by the order they came in. Two
/// counting passes, since a rank and a depth step are both small numbers.
fn sortOpaque(arena: std.mem.Allocator, pending: []const PendingOpaque, ranks: []const u32, rank_count: usize) ![]PendingOpaque.Key {
    const keys = try arena.alloc(PendingOpaque.Key, pending.len);
    const by_depth = try arena.alloc(u32, pending.len);
    var depth_start: [257]u32 = @splat(0);
    for (pending) |*item| depth_start[@as(usize, item.depth) + 1] += 1;
    for (1..depth_start.len) |index| depth_start[index] += depth_start[index - 1];
    for (pending, 0..) |*item, index| {
        by_depth[depth_start[item.depth]] = @intCast(index);
        depth_start[item.depth] += 1;
    }
    const rank_start = try arena.alloc(u32, rank_count + 1);
    @memset(rank_start, 0);
    for (ranks) |rank| rank_start[rank + 1] += 1;
    for (1..rank_start.len) |index| rank_start[index] += rank_start[index - 1];
    for (by_depth) |index| {
        const rank = ranks[index];
        keys[rank_start[rank]] = .{ .rank = rank, .order = index };
        rank_start[rank] += 1;
    }
    return keys;
}

/// Sort the pending opaque draws into batches, nearest first, and emit each
/// batch as one instanced draw, its instances laid out contiguously
/// (`PendingOpaque`).
pub fn flushOpaque(self: *WorldRenderer, arena: std.mem.Allocator) !void {
    const pending = self.opaque_pending.items;
    // Sort 8-byte keys, never the 300-byte pending draws themselves: moving
    // those through the sort was most of its cost at 10,500 meshes (the
    // translucent sort learned the same).
    const ranks = try arena.alloc(u32, pending.len);
    var batches: std.AutoHashMapUnmanaged([11]usize, u32) = .empty;
    // Each batch by its nearest member, and by where its first one appeared.
    var nearest: std.ArrayList(Batch) = .empty;
    for (pending, ranks) |*item, *rank| {
        const slot = try batches.getOrPut(arena, PendingOpaque.batchKey(item.draw));
        if (!slot.found_existing) {
            slot.value_ptr.* = @intCast(nearest.items.len);
            try nearest.append(arena, .{ .depth = item.depth, .first = slot.value_ptr.* });
        }
        rank.* = slot.value_ptr.*;
        nearest.items[rank.*].depth = @min(nearest.items[rank.*].depth, item.depth);
    }
    std.mem.sort(Batch, nearest.items, {}, Batch.nearestFirst);
    const place = try arena.alloc(u32, nearest.items.len);
    for (nearest.items, 0..) |batch, index| place[batch.first] = @intCast(index);
    for (ranks) |*rank| rank.* = place[rank.*];
    const keys = try sortOpaque(arena, pending, ranks, place.len);
    try self.instances.ensureUnusedCapacity(self.allocator, pending.len);
    if (self.velocity_frame) try self.instance_previous.ensureUnusedCapacity(self.allocator, pending.len);
    var run_start: ?*const PendingOpaque = null;
    for (keys) |key| {
        const item = &pending[key.order];
        const offset: u32 = @intCast(self.instances.items.len);
        self.instances.appendAssumeCapacity(item.instance);
        if (self.velocity_frame) self.instance_previous.appendAssumeCapacity(self.pending_previous.items[item.order]);
        if (run_start) |start| {
            if (start.batchesWith(item)) {
                const draw = &self.draws.items[self.draws.items.len - 1];
                draw.instance_count += 1;
                // As in `flushTranslucent`: one toon member makes it toon,
                // and one that fades gives it holes.
                draw.toon = draw.toon or item.draw.toon;
                draw.holes = draw.holes or item.draw.holes;
                continue;
            }
        }
        var draw = item.draw;
        draw.instance_offset = offset;
        draw.instance_count = 1;
        try self.draws.append(self.allocator, draw);
        run_start = item;
    }
}

/// **What a model that is still loading draws** (docs/ASSETS.md →
/// "Loading in the background"): the unit `cube` stretched over the box
/// the model is known to fill — the cache's last measurement of this
/// reference, else the entity's `MeshBounds` if a host measured it, else a
/// unit box at the entity's origin — in `placeholder_material`, casting no
/// shadow. The frame never waits for the file.
pub fn pushPlaceholder(
    self: *WorldRenderer,
    world: *const World,
    entity: Entity,
    reference: []const u8,
    model: Mat,
    previous_model: Mat,
    flags: InstanceData.Flags,
    camera_pos: Vec,
) !void {
    const box = self.assets.knownBounds(reference) orelse if (model_bounds.of(world, entity)) |measured|
        gltf.Bounds{ .min = measured.min, .max = measured.max }
    else
        unit_box;
    var extent: [3]f32 = undefined;
    var center: [3]f32 = undefined;
    for (0..3) |axis| {
        extent[axis] = @max(box.max[axis] - box.min[axis], min_placeholder_extent);
        center[axis] = (box.max[axis] + box.min[axis]) * 0.5;
    }
    const placement = math.mul(math.scaling(extent[0], extent[1], extent[2]), math.translation(center[0], center[1], center[2]));
    const mesh = try self.meshBuffer(.cube);
    _ = try self.pushDraw(mesh, math.mul(placement, model), math.mul(placement, previous_model), .{ .params = placeholder_material }, flags, false, camera_pos, null, 0, self.mesh_bounds[@backingInt(Primitive.cube)]);
}

pub fn noteHeaviest(self: *WorldRenderer, entity: Entity, triangles: u64) void {
    if (triangles > self.heaviest_triangles) {
        self.heaviest_entity = entity;
        self.heaviest_triangles = triangles;
    }
}

pub fn meshTriangles(mesh: forward.MeshBuffer) u64 {
    const corners: u64 = if (mesh.index_buffer != null) mesh.index_count else mesh.vertex_count;
    return corners / 3;
}

/// **A crowd's units** (docs/SCALE.md → "Drawing"): every `Crowd`'s rows,
/// read through the hidden `crowd.Handle` its side table put on the
/// entity, drawn GPU-driven (`gpu/crowd_draw.zig`): the rows copied up, a
/// cull pass on the GPU, indirect draws — the CPU walks them only until
/// their first step (`Simulation.drawnUnits`). Each
/// unit is the crowd's primitive, `radius` wide, `unit_height` tall,
/// standing on the row's y, facing its `hx/hz`, wearing `material`.
/// Opaque, shadow-casting; the GPU keeps where each stood for the motion
/// vectors (`gpu/crowd_motion.zig`).
pub fn collectCrowds(self: *WorldRenderer, world: *const World) !void {
    const began = self.work.begin(world.entitiesWith(components.Crowd).len != 0);
    defer self.work.end(.drawn_crowds, began);
    if (!self.crowd_gpu_driven) return self.collectCrowdsOnCpu(world);
    // How far down a crowd's shadow can travel (docs/SCALE.md →
    // "Drawing"): to the lowest receiver of the frame — every draw
    // collected before the crowds, and every crowd's own ground, since a
    // unit receives its neighbours' shadows.
    var floor = self.receiver_floor;
    for (world.entitiesWith(components.Crowd)) |entity| {
        const handle = world.getComponent(entity, crowd_mod.Handle) orelse continue;
        const sim = &handle.instance.sim;
        if (sim.units.count == 0) continue;
        floor = @min(floor, self.crowd_draw.groundFloor(entity, sim.field.ground, handle.instance.ground_signature));
    }
    self.crowd_cull.floor = floor;
    for (world.entitiesWith(components.Crowd)) |entity| {
        const settings = world.getComponent(entity, components.Crowd) orelse continue;
        const handle = world.getComponent(entity, crowd_mod.Handle) orelse continue;
        const rows = try handle.instance.sim.drawnUnits(self.allocator, &self.crowd_draw.heights);
        if (rows.count == 0) continue;
        const primitive = Primitive.fromName(settings.getMesh()) orelse .cube;
        const buffer = try self.meshBuffer(primitive);
        // A skinned model, baked to vertex animation once (docs/SCALE.md
        // → "Vertex animation"); while it loads, the units draw `mesh`.
        const clips = crowd_draw_mod.Clips{
            .walk = settings.getWalkClip(),
            .idle = settings.getIdleClip(),
            .attack = settings.getAttackClip(),
            .climb = settings.getClimbClip(),
        };
        var vat: ?*const crowd_draw_mod.VatGpu = null;
        if (settings.getModel().len > 0 and asset_path.isAssetRef(settings.getModel())) {
            const ref = asset_path.parseRef(settings.getModel());
            if (self.assets.mesh(ref.path)) |asset| {
                vat = try self.crowd_draw.vatFor(&asset.model, settings.getModel(), clips, self.assets.generation);
            }
        }
        // Its mid-distance mesh, baked with the same clips (docs/SCALE.md →
        // "A mid-distance mesh"); while it loads, the model draws.
        var lod: ?*const crowd_draw_mod.VatGpu = null;
        if (vat != null and settings.lod_distance > 0 and settings.getLodModel().len > 0 and asset_path.isAssetRef(settings.getLodModel())) {
            const ref = asset_path.parseRef(settings.getLodModel());
            if (self.assets.mesh(ref.path)) |asset| {
                lod = try self.crowd_draw.vatFor(&asset.model, settings.getLodModel(), clips, self.assets.generation);
            }
        }
        // What the units attack and from how far, as the simulation
        // counts it (read, never written): a unit in reach shows the attack.
        const sim = &handle.instance.sim;
        const attacking = sim.settings.attack_damage > 0 and clips.attack.len > 0;
        const prepared = try self.crowd_draw.prepare(entity, &rows, .{
            .mesh = buffer,
            .bounds = self.mesh_bounds[@backingInt(primitive)] orelse .{ .min = .{ -0.5, -0.5, -0.5 }, .max = .{ 0.5, 0.5, 0.5 } },
            .material = materialFor(settings.getMaterial()),
            .material_group = self.assets.materialGroup(.{}, .linear),
            .wide = @max(settings.radius, 0.01) * 2,
            .tall = @max(settings.unit_height, 0.01),
            .seed = settings.seed,
            .followers = settings.followers,
            .crowd = handle.instance.serial,
            .closed = primitive != .plane,
            .impostor_distance = settings.impostor_distance,
            .vat = vat,
            .model_look = settings.look == .model,
            .lod = lod,
            .lod_distance = settings.lod_distance,
            .attackables = if (attacking) sim.attackables.items else &.{},
            .attack_range = if (attacking) sim.settings.attack_range else 0,
            .climb_threshold = if (clips.climb.len > 0) @max(settings.unit_height, 0.01) * crowd_draw_mod.climb_share else 0,
        }, &self.crowd_cull, self.crowd_hdr, &self.pipeline);
        const box = unitsBox(rows, settings);
        for (prepared.slice()) |draw| {
            var placed = draw;
            placed.shadow_box = box;
            try self.draws.append(self.allocator, placed);
        }
    }
}

/// Where all of a crowd is. A model's clips may swing out of a unit's own box:
/// twice as tall and as wide is room for them.
fn unitsBox(rows: anytype, settings: *const components.Crowd) ?culling.Box {
    if (rows.count == 0) return null;
    const count: usize = rows.count;
    const room = 2 * @max(settings.unit_height, 0.01) + 2 * @max(settings.radius, 0.01) + 1;
    var box: culling.Box = undefined;
    inline for (.{ rows.x, rows.y, rows.z }, 0..) |places, axis| {
        const least, const greatest = std.mem.minMax(f32, places[0..count]);
        if (!std.math.isFinite(least) or !std.math.isFinite(greatest)) return null;
        box.min[axis] = least - room;
        box.max[axis] = greatest + room;
    }
    return box;
}

/// Part 1's crowd path (`crowd_gpu_driven` off): every live row walked
/// on the CPU into ONE instanced draw of the crowd's primitive per crowd
/// — the reference the GPU-driven path is held to, pixel for pixel.
pub fn collectCrowdsOnCpu(self: *WorldRenderer, world: *const World) !void {
    for (world.entitiesWith(components.Crowd)) |entity| {
        const settings = world.getComponent(entity, components.Crowd) orelse continue;
        const handle = world.getComponent(entity, crowd_mod.Handle) orelse continue;
        const rows = try handle.instance.sim.drawnUnits(self.allocator, &self.crowd_draw.heights);
        const count: usize = rows.count;
        if (count == 0) continue;
        const primitive = Primitive.fromName(settings.getMesh()) orelse .cube;
        const buffer = try self.meshBuffer(primitive);
        const params = materialFor(settings.getMaterial());
        const wide = @max(settings.radius, 0.01) * 2;
        const tall = @max(settings.unit_height, 0.01);
        const first: u32 = @intCast(self.instances.items.len);
        try self.instances.ensureUnusedCapacity(self.allocator, count);
        if (self.velocity_frame) try self.instance_previous.ensureUnusedCapacity(self.allocator, count);
        for (0..count) |index| {
            if (!rows.isAlive(@intCast(index))) continue;
            const hx = rows.hx[index];
            const hz = rows.hz[index];
            // Row vectors: the local X axis faces the unit, Y is up, Z is
            // their cross product; the primitive is centred, so it is
            // lifted by half its height to stand on the row's y.
            const matrix = Mat{
                math.vec4(hx * wide, 0, hz * wide, 0),
                math.vec4(0, tall, 0, 0),
                math.vec4(-hz * wide, 0, hx * wide, 0),
                math.vec4(rows.x[index], rows.y[index] + tall * 0.5, rows.z[index], 1),
            };
            self.instances.appendAssumeCapacity(InstanceData.fromMatrixWithFlags(matrix, params, .{}));
            if (self.velocity_frame) self.instance_previous.appendAssumeCapacity(velocity_pass_mod.PreviousModel.of(matrix));
        }
        const made: u32 = @intCast(self.instances.items.len - first);
        if (made == 0) continue;
        try self.draws.append(self.allocator, .{
            .vertex_buffer = buffer.vertex_buffer,
            .vertex_count = buffer.vertex_count,
            .index_buffer = buffer.index_buffer,
            .index_count = buffer.index_count,
            .instance_buffer = self.instance_buffer,
            .instance_offset = first,
            .instance_count = made,
            .material_bind_group = self.assets.materialGroup(.{}, .linear),
            .cast_shadows = true,
            .alpha_cutoff = 0,
            .translucent = false,
            .double_sided = false,
            .toon = params.style > 0,
            .skin_vertex_buffer = null,
            .joint_offset = 0,
        });
    }
}

/// A drawn mesh can receive the sun's shadow: lower the frame's receiver
/// floor to its box's bottom (docs/SCALE.md → "Drawing"). A draw with no
/// box (a skinned pose can leave its bind box) leaves no floor at all.
pub fn noteReceiver(self: *WorldRenderer, local_bounds: ?culling.Box, model: Mat) void {
    const bounds = local_bounds orelse {
        self.receiver_floor = -crowd_draw_mod.unbounded;
        return;
    };
    // The world box's lowest y (`culling.transformBox`'s y row alone).
    const center = bounds.center();
    var lowest = center[0] * model[0][1] + center[1] * model[1][1] + center[2] * model[2][1] + model[3][1];
    for (0..3) |axis| lowest -= (bounds.max[axis] - bounds.min[axis]) * 0.5 * @abs(model[axis][1]);
    if (lowest < self.receiver_floor or std.math.isNan(lowest)) self.receiver_floor = if (std.math.isNan(lowest)) -crowd_draw_mod.unbounded else lowest;
}

/// One instance of a mesh and the draw of it alone.
pub const Made = struct {
    draw: forward.DrawCommand,
    instance: InstanceData,
    /// What the layers it wears are drawn with, when it wears any: the instance
    /// names an entry of `layer_params` by `flags.w`, which the caller sets.
    layers: ?layered_pipeline.LayerParams = null,
    /// The same for the parts of its surface, an entry of `surfaces`.
    surface: ?world_surface.Numbers = null,
};

/// `mesh` in `material`, placed by `model`: unskinned, in view, its instance
/// the first of the frame's.
pub fn madeDraw(self: *WorldRenderer, mesh: *const forward.MeshBuffer, model: Mat, material: ResolvedMaterial, flags: InstanceData.Flags, cast_shadows: bool) Made {
    const translucent = material.isTranslucent();
    const layers = material.layers.numbers.worn();
    const layered = !layers.eql(.empty);
    const surface = material.surface.parts();
    const surfaced = !surface.eql(.empty);
    return .{
        .draw = .{
            .vertex_buffer = mesh.vertex_buffer,
            .vertex_count = mesh.vertex_count,
            .index_buffer = mesh.index_buffer,
            .index_count = mesh.index_count,
            .instance_buffer = self.instance_buffer,
            .instance_offset = 0,
            .instance_count = 1,
            .material_bind_group = self.assets.nearGroup(material.maps, material.filter),
            .roughness_map = material.maps.metallic_roughness != null,
            .occlusion_map = material.occlusion_map,
            .uv_pair_buffer = if (material.readsSecondUv()) mesh.uv_pair_buffer else null,
            .layers = layers,
            .layer_textures = if (layered) material.layers.textures else null,
            .surface = surface,
            .wear = material.surface.wearMaps(mesh),
            .ground = material.ground,
            .color_buffer = mesh.color_buffer,
            .custom = material.custom,
            // A blended surface has no single depth to write into the shadow map,
            // and an unlit one is not in the lighting model at all.
            .cast_shadows = cast_shadows and !translucent and !material.params.unlit,
            .lets_light = material.letsLight(self.glass_casts),
            // Above 0 the shadow pass uses its alpha-tested pipeline for this
            // draw, so a cut-out surface casts the shape it actually draws.
            .alpha_cutoff = material.params.alpha_cutoff,
            .translucent = translucent,
            .double_sided = material.double_sided,
            .toon = material.params.style > 0 and !layered and !surfaced,
            .holes = material.params.alpha_cutoff > 0 or flags.fade != 0,
            .scene_bind_group = self.draw_scene_group,
        },
        .instance = InstanceData.fromMatrixWithFlags(model, material.params, flags),
        .layers = if (layered) .of(&material.layers.numbers, material.layers.textures, material.layers.renamed, material.maps.second_uv, meanScale(model)) else null,
        .surface = if (surfaced) self.surfaces.numbersOf(&material.surface, mesh.uv_bounds, &material.params, &(self.surface_frame orelse model)) else null,
    };
}

/// How many metres one of a mesh's own is, on average over its axes: what a
/// file's `thickness` is measured in.
fn meanScale(model: Mat) f32 {
    const volume = @abs(math.dot3(math.vec3(model[0][0], model[0][1], model[0][2]), math.cross3(math.vec3(model[1][0], model[1][1], model[1][2]), math.vec3(model[2][0], model[2][1], model[2][2])))[0]);
    return if (std.math.isFinite(volume)) std.math.cbrt(volume) else 1;
}

/// One instance + one draw of `mesh` placed by `model`. Opaque draws go
/// straight out; translucent ones wait for the sort at the end of the frame.
///
/// `local_bounds` is the mesh's box in its own frame (null: never culled);
/// out of view, the draw is dropped — or kept for the shadow passes alone
/// when its shadow can reach the picture (docs/RENDERING.md → "Culling").
/// Returns where it went.
pub fn pushDraw(
    self: *WorldRenderer,
    mesh: *const forward.MeshBuffer,
    model: Mat,
    /// Where it was drawn on the last velocity frame (motion vectors).
    previous_model: Mat,
    material: ResolvedMaterial,
    flags: InstanceData.Flags,
    cast_shadows: bool,
    camera_pos: Vec,
    skin_vertex_buffer: ?wgpu.WGPUBuffer,
    joint_offset: u32,
    local_bounds: ?culling.Box,
) !culling.Visibility {
    return self.pushDrawWithin(mesh, model, previous_model, material, flags, cast_shadows, camera_pos, skin_vertex_buffer, joint_offset, local_bounds, local_bounds);
}

/// `pushDraw` for a mesh of which more may be drawn than its own box holds
/// (`mesh_bounds`, its place among the draws): `within` holds all of it, in
/// whatever pose, with the line around it (null: it may be anywhere).
pub fn pushDrawWithin(
    self: *WorldRenderer,
    mesh: *const forward.MeshBuffer,
    model: Mat,
    previous_model: Mat,
    material: ResolvedMaterial,
    flags: InstanceData.Flags,
    cast_shadows: bool,
    camera_pos: Vec,
    skin_vertex_buffer: ?wgpu.WGPUBuffer,
    joint_offset: u32,
    mesh_bounds: ?culling.Box,
    within: ?culling.Box,
) !culling.Visibility {
    return pushWithVisibility(self, mesh, model, previous_model, material, flags, cast_shadows, camera_pos, skin_vertex_buffer, joint_offset, mesh_bounds, within, null);
}

/// A model scatter has already tested the box once for the whole copy,
/// including both meshes of a fade. Reuse that result for each draw.
pub fn pushWithVisibility(
    self: *WorldRenderer,
    mesh: *const forward.MeshBuffer,
    model: Mat,
    previous_model: Mat,
    material: ResolvedMaterial,
    flags: InstanceData.Flags,
    cast_shadows: bool,
    camera_pos: Vec,
    skin_vertex_buffer: ?wgpu.WGPUBuffer,
    joint_offset: u32,
    mesh_bounds: ?culling.Box,
    within: ?culling.Box,
    known: ?culling.Visibility,
) !culling.Visibility {
    if (self.kept.recorder) |into| {
        try into.note(self, mesh, model, material, flags, cast_shadows, mesh_bounds);
        // Not in this picture: nothing else is to be drawn over it.
        return .culled;
    }
    const translucent = material.isTranslucent();
    // The same rule `DrawCommand.cast_shadows` is built from.
    const casts = cast_shadows and !translucent and !material.params.unlit;
    const visibility = known orelse self.visibilityOf(within, model, casts);
    self.askTextures(mesh, &material, model, within, visibility == .drawn);
    switch (visibility) {
        .drawn => self.noteReceiver(within, model),
        .shadow_only => {
            self.cull_stats.meshes +|= 1;
            self.cull_stats.shadow_only +|= 1;
        },
        .culled => {
            self.cull_stats.meshes +|= 1;
            return .culled;
        },
    }
    // What reads them (`moved_panes.zig`) belongs to the vectors that follow
    // everything: 1.0's have no list to pay for.
    if (translucent and self.velocity_frame and self.follows_all) if (within orelse mesh_bounds) |box| {
        const bends = skin_vertex_buffer != null;
        if (bends or !std.mem.eql(u8, std.mem.asBytes(&model), std.mem.asBytes(&previous_model))) {
            try self.moved_panes.append(self.allocator, .{ .box = box, .now = model, .before = previous_model, .bends = bends });
        }
    };
    // Whose it is only a decal asks.
    var plain = flags;
    plain.receiver = world_decals.anyone;
    var made = self.madeDraw(mesh, model, material, plain, cast_shadows);
    if (made.layers) |numbers| {
        if (visibility == .drawn and made.draw.seesThrough()) self.sees_through = true;
        made.instance.flags[3] = @floatFromInt(self.internLayers(numbers));
    } else if (made.surface) |*numbers| made.instance.flags[3] = @floatFromInt(self.surfaces.add(self.allocator, numbers));
    const instance = made.instance;
    // Opaque and unskinned: batched with its equals once every entity is
    // in (`flushOpaque`), so its instance is laid out there too.
    const batched = !translucent and skin_vertex_buffer == null;
    const index: u32 = @intCast(self.instances.items.len);
    // A translucent instance is laid out after the sort
    // (`flushTranslucent`, which gives it its previous model too); only an
    // opaque skinned one goes in now.
    if (!batched and !translucent) {
        try self.instances.append(self.allocator, instance);
        if (self.velocity_frame) try self.instance_previous.append(self.allocator, velocity_pass_mod.PreviousModel.of(previous_model));
    }
    var command = made.draw;
    command.instance_offset = index;
    command.skin_vertex_buffer = skin_vertex_buffer;
    command.joint_offset = joint_offset;
    command.previous_vertex_buffer = mesh.previous_vertex_buffer;
    command.previous_joint_offset = if (skin_vertex_buffer != null) self.motion.pose_before else null;
    command.shadow_only = visibility == .shadow_only;
    if (visibility == .drawn) try self.markDraw(&command, &instance, flags.receiver, within, model);
    command.shadow_box = if (casts and within != null) culling.transformBox(within.?, model) else null;
    if (batched) {
        try self.opaque_pending.append(self.allocator, .{
            .draw = command,
            .instance = instance,
            .order = @intCast(self.opaque_pending.items.len),
            .depth = depthStep(farDepth(self, mesh_bounds, model)),
            .bounds = within,
        });
        if (self.velocity_frame) try self.pending_previous.append(self.allocator, velocity_pass_mod.PreviousModel.of(previous_model));
        return visibility;
    }
    if (!translucent) {
        try self.draws.append(self.allocator, command);
        return visibility;
    }
    const origin = math.vec3(model[3][0], model[3][1], model[3][2]);
    try self.translucent.append(self.allocator, .{ .draw = command, .instance = instance, .depth = math.length3(origin - camera_pos)[0], .bounds = within orelse mesh_bounds });
    return visibility;
}

test {
    _ = @import("draw_order_tests.zig");
}

fn warnFurPart(self: *WorldRenderer, entity: Entity, mesh: []const u8, part: []const u8) void {
    if (self.warned_unknown_fur_part) return;
    self.warned_unknown_fur_part = true;
    log.warn("entity {d}: {s} has no node matching Fur.part '{s}', showing bare skin", .{ entity, mesh, part });
}

fn withFur(bounds: ?culling.Box, model: Mat, coat: ?*const components.Fur) ?culling.Box {
    const active = coat orelse return bounds;
    return world_skinning.growWorld(bounds orelse return null, model, active.length * (1.25 + active.gravity + math.length3(active.wind)[0]));
}

const FurPart = struct {
    primitive: ?Primitive = null,
    mesh: ?@import("../scene/mesh/mesh.zig").Mesh = null,
    box: ?culling.Box,
    casts: bool,
    visibility: culling.Visibility,
};

/// How long a unit is in the space `matrix` leads to.
fn basis(matrix: Mat) f32 {
    return (math.length3(matrix[0])[0] + math.length3(matrix[1])[0] + math.length3(matrix[2])[0]) / 3;
}

/// How long the coats that nobody sees may hold up a world's first picture: whoever presses Play waits for it.
const dress_at_first = 60 * std.time.ns_per_ms;

/// Make coats ready that wait out of view, the nearest first: for a while in a world's first picture, then one a picture. The clock only says when a
/// coat's buffers are made, and no picture shows that.
fn dressWaiting(self: *WorldRenderer, arena: std.mem.Allocator, world: *const World, stores: *const Stores, camera_pos: Vec) !void {
    const cache = &self.fur_cache;
    const Waiting = @TypeOf(cache.*).Waiting;
    std.mem.sort(Waiting, cache.waiting.items, {}, Waiting.isNearer);
    defer cache.turn = null;
    const io = @import("../util/blocking_io.zig").io();
    const from = std.Io.Timestamp.now(io, .awake).nanoseconds;
    for (cache.waiting.items) |one| {
        cache.turn = one.id;
        try collectEntity(self, arena, world, stores, one.id, camera_pos);
        if (!cache.first or std.Io.Timestamp.now(io, .awake).nanoseconds - from > dress_at_first) return;
    }
}

/// Have what a coat needs before it is drawn over one mesh: its maps, its undercoat, and the edges of its map, which it returns. Null: it has none.
fn dressFur(self: *WorldRenderer, arena: std.mem.Allocator, world: *const World, entity: Entity, mesh: *const forward.MeshBuffer, model: Mat, coat: *const components.Fur, skin: ?wgpu.WGPUBuffer, joint: u32, primitive: ?Primitive, cpu: ?@import("../scene/mesh/mesh.zig").Mesh) !?wgpu.WGPUBuffer {
    const normals = mesh.outline_normal_buffer orelse return null;
    if (self.fur_cache.turn == entity and self.fur_cache.isPainted(world, entity, coat)) {
        _ = try self.fur_cache.placesOf(self, arena, .{ .hull = normals, .primitive = primitive, .mesh = cpu });
        return try self.fur_cache.neighbours(self, arena, normals, primitive, cpu);
    }
    const maps = try self.fur_cache.pictures(self, world, entity, coat) orelse return null;
    var scale = basis(model);
    if (skin != null) for (self.joint_uploads.items) |*upload| if (upload.offset == joint and upload.joints.len > 0) {
        scale *= basis(upload.joints[0]);
        break;
    };
    try self.fur_cache.undercoat(self, arena, entity, maps, .{ .hull = normals, .primitive = primitive, .mesh = cpu }, coat.length, scale);
    return try self.fur_cache.neighbours(self, arena, normals, primitive, cpu);
}

fn pushFur(self: *WorldRenderer, arena: std.mem.Allocator, world: *const World, entity: Entity, mesh: *const forward.MeshBuffer, model: Mat, previous: Mat, coat: *const components.Fur, skin: ?wgpu.WGPUBuffer, joint: u32, flags: InstanceData.Flags, part: FurPart) !void {
    const edges = try dressFur(self, arena, world, entity, mesh, model, coat, skin, joint, part.primitive, part.mesh) orelse return;
    try self.fur_cache.drawn.append(self.allocator, .{ .entity = entity, .hull = @intFromPtr(mesh.outline_normal_buffer.?) });
    const bounds = if (part.box) |local| culling.transformBox(local, model) else null;
    const metre = if (bounds) |box| blk: {
        const middle = box.center();
        var radius_sq: f32 = 0;
        for (box.min, box.max) |lo, hi| radius_sq += (hi - lo) * (hi - lo) * 0.25;
        break :blk self.fur_view.allowed(.{ middle[0], middle[1], middle[2] }, @sqrt(radius_sq), 1, 1);
    } else 0;
    const medium = switch (self.picture_quality) {
        .project, .auto => @import("adapter_class.zig").isOwnCard(),
        .standard, .balanced => true,
        .low, .minimum => false,
    };
    const plan = coat.sampling(metre, medium);
    const count = plan.layers;
    const first: u32 = @intCast(self.instances.items.len);
    // One indexed call. Submit the tips first so that covered fragments
    // nearer the skin fail the depth test before shading.
    var instance = InstanceData.fromMatrix(model, .{});
    instance.normal_c0 = .{ coat.length, coat.density, coat.root_thickness, coat.tip_thickness };
    instance.normal_c1 = .{ coat.clump, coat.curl, coat.gravity, coat.shine };
    instance.normal_c2 = .{ coat.wind[0], coat.wind[1], coat.wind[2], self.frame_time };
    instance.material = coat.root_tint;
    instance.material[3] = self.fur_sample;
    instance.emissive = coat.tip_tint;
    instance.emissive[3] = @floatFromInt(std.math.clamp(coat.layers, 8, 96));
    instance.flags = .{ @floatFromInt(@intFromBool(flags.receive_shadows)), flags.fade, plan.budget, 0 };
    const sample = self.fur_sample * 0.618034;
    const phase = sample - @floor(sample);
    for (0..count) |layer| {
        const index: f32 = @floatFromInt(layer);
        instance.flags[3] = if (plan.budget > 0) index + phase else (@as(f32, @floatFromInt(count)) - index - phase) / @as(f32, @floatFromInt(count));
        try self.instances.append(self.allocator, instance);
        if (self.velocity_frame) try self.instance_previous.append(self.allocator, velocity_pass_mod.PreviousModel.of(previous));
    }
    try self.fur_draws.append(self.allocator, .{
        .fur = true,
        .fur_shadow_layers = plan.shadows,
        .cast_shadows = part.casts,
        .shadow_only = part.visibility == .shadow_only,
        .shadow_box = bounds,
        // `fur_maps.Cache.bind` gives it its groups.
        .material_bind_group = null,
        // The optional colour slot carries four UV taps for this pipeline.
        .color_buffer = edges,
        .vertex_buffer = mesh.vertex_buffer,
        .vertex_count = mesh.vertex_count,
        .index_buffer = mesh.index_buffer,
        .index_count = mesh.index_count,
        .instance_buffer = self.instance_buffer,
        .instance_offset = first,
        .instance_count = count,
        .skin_vertex_buffer = skin,
        .joint_offset = joint,
        .outline_normal_buffer = mesh.outline_normal_buffer,
        .previous_vertex_buffer = mesh.previous_vertex_buffer,
        .previous_joint_offset = if (skin != null) self.motion.pose_before else null,
    });
}
