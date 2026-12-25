//! **What a scene is drawn through, made before it is seen** (docs/RENDERING.md
//! → "Spikes"): the pipelines of surfaces with depth, detail or wear, of lit
//! decals, and of what a decal or a reflection has to know of a surface, for all
//! a world holds, shown or not, and for the prefabs it names.
//!
//! A frame asks for the same ones as it draws, so one that is missed here comes
//! a moment late and never wrong: what a script makes, and what a model wears
//! that is not loaded yet, since only its file says how it is drawn. Nothing but
//! material files, a few lines each, is loaded for this: a picture counts as
//! there, a model that is not is left out.
const std = @import("std");
const math = @import("../math/vec.zig");
const world_mod = @import("../ecs/world.zig");
const components = @import("../components/mod.zig");
const forward = @import("forward_pipeline.zig");
const post_pipeline = @import("post_pipeline.zig");
const decal_pipeline = @import("decal_pipeline.zig");
const surface_pass = @import("post_reflection_surface.zig");
const surface_pipeline = @import("surface_pipeline.zig");
const asset_path = @import("../assets/asset_path.zig");
const prefab = @import("../scene/prefab.zig");
const rendering_settings = @import("../project/rendering_settings.zig");
const world_camera = @import("world_camera.zig");
const world_downfall = @import("world_downfall.zig");
const world_instances = @import("world_instances.zig");
const world_materials = @import("world_materials.zig");
const world_renderer = @import("world_renderer.zig");
const world_surface = @import("world_surface.zig");

const Entity = world_mod.Entity;
const Material = components.MaterialComponent;
const World = world_mod.World;
const WorldRenderer = world_renderer.WorldRenderer;

/// Which scene was gone over last.
pub const Warmed = struct {
    /// Its world's epoch.
    world: ?u64 = null,
    /// With all it shows loaded.
    whole: bool = false,
};

/// Have made what `world` is drawn through: once when it is new, and once more
/// when all it shows is loaded. With `wait`, a new one's is there when this
/// returns; else it is made beside the frames, as what comes later is.
pub fn warmScene(self: *WorldRenderer, world: *const World, prefabs: *prefab.Library, settings: rendering_settings.Settings, wait: bool) void {
    const epoch = world.write_revision >> world_mod.world_epoch_shift;
    const seen = self.warmed.world == epoch;
    if (seen and (self.warmed.whole or self.assets.pendingCount() > 0)) return;
    self.warmed = .{ .world = epoch, .whole = seen };
    // Which of them it asks for: a scene with a `Weather` has its own, and one with
    // bounced light too. Both are known first, or a host that warmed up makes them twice.
    const pictures = Pictures.of(world, settings);
    const probes = self.pipeline.probes;
    self.pipeline.probes = pictures.bounced;
    world_downfall.choose(self, world, components.environment_mod.active(world) != null, settings);
    self.pipeline.probes = probes;

    const builder = &self.pipeline.builder;
    builder.begin(self.allocator, true);
    // What is asked for ahead no frame went without.
    const lacked = builder.lacked;
    defer builder.lacked = lacked;
    // Who waits has the material files read here and now. A frame that keeps
    // nobody waiting has them read beside it, as it has all else, and the scene
    // is gone over once more when they are there.
    const loading = if (wait and !seen) self.assets.resolveEverything() else self.assets.loading;
    defer self.assets.restoreLoading(loading);
    self.assets.stand_in = &self.pipeline.white_texture;
    defer self.assets.stand_in = null;
    defer self.surface_wear = null;

    _ = self.frame_arena.reset(.retain_capacity);
    var walk = Walk{ .renderer = self, .prefabs = prefabs, .arena = self.frame_arena.allocator(), .pictures = pictures };
    // The plain ones for light probes, which a host that warmed up lacks until a
    // scene has them.
    self.pipeline.useProbes(pictures.bounced);
    self.pipeline.probes = probes;
    // With no memory left the frames ask.
    walk.gather(world) catch {};
    walk.go();
    self.warmKept(walk.counted.draws, walk.counted.triangles, walk.pictures.moving);
    self.warmShadowMaps();
    if (!wait or seen) return;
    if (walk.plain.items.len > 0) self.pipeline.ensureLitTogether(walk.plain.items);
    builder.finish();
}

/// What the things of a scene are drawn into.
const Pictures = struct {
    /// `[hdr]`: a camera with post-processing has the one kind, one without the
    /// other.
    cameras: [2]bool = @splat(false),
    /// `[velocity]`: whether one asks where everything was in the frame before,
    /// as a camera's may and a probe's never does.
    moving: [2]bool,
    /// A reflection probe takes its own, with no post-processing, in which no
    /// decal knows what is under it.
    probes: bool,
    /// Up to how rough a thing mirrors the screen; 0, nothing does.
    mirrors: f32 = 0,
    /// The light from around is the light probes' (`ForwardPipeline.probes`).
    bounced: bool = false,

    fn of(world: *const World, settings: rendering_settings.Settings) Pictures {
        const probes = world.entitiesWith(components.ReflectionProbe).len > 0;
        var out = Pictures{ .probes = probes, .moving = .{ probes, false } };
        if (components.environment_mod.active(world)) |environment| out.bounced = environment.bounced_light != .off;
        out.add(world_camera.activePostParamsWithSettings(world, 0, settings));
        // And every other camera, which may be the active one later.
        for (world.entitiesWith(components.CameraComponent)) |entity| out.add(world_camera.postParamsOf(world, entity, 0, settings));
        // A shot that blurs what is not in focus does that to a game without any
        // post-processing, from one frame to the next.
        if (world.entitiesWith(components.Timeline).len + world.entitiesWith(components.Talk).len > 0) out.add(.{ .depth_of_field = 1 });
        return out;
    }

    fn add(self: *Pictures, params: ?post_pipeline.Params) void {
        self.cameras[@intFromBool(params != null)] = true;
        self.moving[@intFromBool(params != null and params.?.wantsVelocity())] = true;
        const graded = params orelse return;
        if (graded.ssr > 0) self.mirrors = @max(self.mirrors, graded.ssr_max_roughness);
    }

    fn has(self: *const Pictures, hdr: bool) bool {
        return self.cameras[@intFromBool(hdr)] or (self.probes and !hdr);
    }
};

/// Which meshes the decals ask what they are (`world_decals.askedByDecals`).
const Asked = enum { none, some, all };

const Walk = struct {
    renderer: *WorldRenderer,
    prefabs: *prefab.Library,
    arena: std.mem.Allocator,
    pictures: Pictures,
    /// The scene, then the prefabs it and they name, each once.
    worlds: std.ArrayList(*const World) = .empty,
    named: std.StringHashMapUnmanaged(void) = .empty,
    asked: Asked = .none,
    /// A mesh was asked: every decal is drawn with the answers.
    answered: bool = false,
    /// What plain meshes need that no start-up makes
    /// (`ForwardPipeline.warmUp`), each once: one that has to wait for its own
    /// pipeline is drawn as those are.
    plain: std.ArrayList(forward.LitVariant) = .empty,
    /// How many draws its meshes are, and of how many triangles.
    counted: struct { draws: usize = 0, triangles: u64 = 0 } = .{},

    fn gather(self: *Walk, world: *const World) !void {
        try self.worlds.append(self.arena, world);
        var next: usize = 0;
        while (next < self.worlds.items.len) : (next += 1) {
            const one = self.worlds.items[next];
            for (one.entitiesWith(components.Spawner)) |entity| try self.addPrefab(one.getComponent(entity, components.Spawner).?.getPrefabPath());
            for (one.entitiesWith(components.ScriptComponent)) |entity| {
                // In whichever of the script's own fields it is.
                var rest: []const u8 = &one.getComponent(entity, components.ScriptComponent).?.values;
                while (std.mem.indexOf(u8, rest, "prefabs/")) |start| {
                    const end = std.mem.indexOfScalarPos(u8, rest, start, 0) orelse rest.len;
                    try self.addPrefab(rest[start..end]);
                    rest = rest[end..];
                }
            }
        }
    }

    fn addPrefab(self: *Walk, path: []const u8) !void {
        if (!std.mem.endsWith(u8, path, ".json") or self.named.contains(path)) return;
        try self.named.put(self.arena, path, {});
        // One that does not load is spoken of by whoever makes it.
        var diag = prefab.Diag{};
        const made = self.prefabs.base(path, &diag) catch return;
        try self.worlds.append(self.arena, &made.world);
    }

    fn go(self: *Walk) void {
        for (self.worlds.items) |world| self.lookAtDecals(world);
        for (self.worlds.items) |world| self.askForMeshes(world);
        for (self.worlds.items) |world| self.askForDecals(world);
    }

    fn lookAtDecals(self: *Walk, world: *const World) void {
        for (world.entitiesWith(components.Decal)) |entity| {
            const decal = world.getComponent(entity, components.Decal).?;
            if (decal.only_parent or decal.lit) self.asked = .all;
            if (self.asked == .none) self.asked = .some;
        }
    }

    fn askForDecals(self: *Walk, world: *const World) void {
        for (world.entitiesWith(components.Decal)) |entity| {
            const decal = world.getComponent(entity, components.Decal).?;
            var variant = decal_pipeline.Variant{
                .hdr = false,
                .blend = switch (decal.blend) {
                    .alpha => .alpha,
                    .multiply => .multiply,
                },
                .lit = decal.lit,
                .surfaces = false,
            };
            variant.probes = variant.lit and self.pictures.bounced;
            if (self.pictures.probes) self.askForDecal(variant);
            variant.surfaces = variant.lit or self.answered;
            for ([_]bool{ false, true }) |hdr| if (self.pictures.cameras[@intFromBool(hdr)]) {
                variant.hdr = hdr;
                self.askForDecal(variant);
            };
        }
    }

    fn askForDecal(self: *Walk, variant: decal_pipeline.Variant) void {
        _ = self.renderer.decal_pipeline.ask(&self.renderer.pipeline.builder, variant);
    }

    /// Everything that is drawn in a material that can have parts.
    fn askForMeshes(self: *Walk, world: *const World) void {
        const renderer = self.renderer;
        // What it knows of who wears what is of one world.
        renderer.surfaces.begin(world);
        for (world.entitiesWith(components.MeshRenderer)) |entity| {
            const mesh = world.getComponent(entity, components.MeshRenderer).?;
            const thing = Thing.of(self, world, entity, mesh.getMaterial(), !mesh.receive_decals);
            self.askForMesh(&thing, mesh, mesh.getMesh());
            const lod = world.getComponent(entity, components.Lod) orelse continue;
            // Drawn in its place and not beside it.
            const counted = self.counted;
            defer self.counted = counted;
            for ([_][]const u8{ lod.getMesh1(), lod.getMesh2() }) |name| if (name.len > 0) self.askForMesh(&thing, mesh, name);
        }
        for (world.entitiesWith(components.Terrain)) |entity| {
            const thing = Thing.of(self, world, entity, world.getComponent(entity, components.Terrain).?.getMaterial(), false);
            var material = thing.own(self);
            // With materials of its own it is drawn by another shader.
            const ground = world.getComponent(entity, components.TerrainMaterials);
            const several = ground != null and ground.?.material_count > 0;
            if (several) material.surface = .{} else world_surface.putWear(renderer, thing.overrides, &material);
            self.ask(&thing, &material, .{ .ground = several });
        }
        for (world.entitiesWith(components.Cloth)) |entity| {
            const cloth = world.getComponent(entity, components.Cloth).?;
            const thing = Thing.of(self, world, entity, cloth.getMaterial(), false);
            var material = thing.own(self);
            material.double_sided = material.double_sided or cloth.double_sided;
            self.ask(&thing, &material, .{});
        }
    }

    fn askForMesh(self: *Walk, thing: *const Thing, mesh: *const components.MeshRenderer, name: []const u8) void {
        const renderer = self.renderer;
        if (world_renderer.Primitive.fromName(name)) |primitive| {
            if (renderer.meshBuffer(primitive)) |buffer| self.count(buffer) else |_| {}
            var material = thing.own(self);
            thing.stylize(self, &material, false);
            return self.ask(thing, &material, .{});
        }
        if (!asset_path.isAssetRef(name)) return;
        const ref = asset_path.parseRef(name);
        const asset = renderer.assets.mesh(ref.path) orelse return;
        const variant: ?u32 = if (mesh.variant_len > 0) asset.model.findVariant(mesh.getVariant()) else null;
        for (asset.model.primitives, asset.buffers) |*primitive, *buffer| {
            if (ref.fragment) |fragment| if (!std.mem.eql(u8, primitive.name, fragment)) continue;
            self.count(buffer);
            const skinned = thing.animated and primitive.skin != null and buffer.skin_vertex_buffer != null;
            var material = renderer.modelMaterial(asset, primitive.wear(variant), thing.choice, thing.overrides);
            thing.stylize(self, &material, skinned);
            self.ask(thing, &material, .{ .skinned = skinned, .uv1 = buffer.uv_pair_buffer != null and material.readsSecondUv() });
        }
    }

    fn count(self: *Walk, mesh: *const forward.MeshBuffer) void {
        self.counted.draws += 1;
        self.counted.triangles += world_instances.meshTriangles(mesh.*);
    }

    /// Have made what a mesh in `material` is drawn through, in every picture.
    fn ask(self: *Walk, thing: *const Thing, material: *const world_materials.ResolvedMaterial, mesh: struct { skinned: bool = false, uv1: bool = false, ground: bool = false }) void {
        const owner = &self.renderer.pipeline;
        const translucent = material.isTranslucent();
        const parts = material.surface.parts();
        var variant = forward.LitVariant{
            .toon = false,
            .holes = translucent or material.params.alpha_cutoff > 0,
            .skinned = mesh.skinned,
            .translucent = translucent,
            .double_sided = material.double_sided,
            .uv1 = mesh.uv1,
            .occlusion_map = thing.separateOcclusion(material),
            .probes = self.pictures.bounced,
            .weather = if (translucent) .none else owner.weathered,
        };
        if (thing.shaded) {
            variant.uv1 = false;
            variant.occlusion_map = false;
        } else for ([_]bool{ false, true }) |hdr| if (self.pictures.has(hdr)) {
            variant.hdr = hdr;
            if (variant.uv1 or variant.occlusion_map) self.askForPlain(variant);
            if (!parts.eql(.empty)) surface_pipeline.SurfacePipelines.ask(owner, variant, parts);
        };
        const glass = material.layers.numbers.worn().contains(.transmission);
        // As `world_decals.hasToBeKnown` has it.
        const marked = !translucent and !glass and (!thing.shaded or thing.refuses) and switch (self.asked) {
            .none => false,
            .some => thing.refuses or parts.contains(.depth),
            .all => true,
        };
        if (marked) self.askForAnswers(variant, parts);
        // And as `post_reflection_surface.isGlossy`, on a day it rains.
        const wet = if (material.surface.wear) |wear| wear.wetness > 0 else false;
        const rains = owner.weathered != .none and !translucent and !mesh.ground;
        const smooth = material.params.roughness < self.pictures.mirrors or material.maps.metallic_roughness != null or wet or rains;
        if (self.pictures.mirrors <= 0 or !smooth or glass or thing.shaded or material.params.unlit) return;
        if (self.renderer.reflections == null) self.renderer.reflections = .init(self.renderer.device, self.renderer.queue);
        _ = self.renderer.reflections.?.surfaces.ask(owner, .ofLit(variant), parts);
    }

    /// Note the plain pipeline of such a mesh and its twin, for when it starts
    /// to fade.
    fn askForPlain(self: *Walk, variant: forward.LitVariant) void {
        const lit = &self.renderer.pipeline.lit;
        if (!lit.plain_ready) return;
        for ([_]bool{ variant.holes, true }) |holes| {
            var one = variant;
            one.holes = holes;
            if (lit.get(one) != null or std.mem.indexOfScalar(forward.LitVariant, self.plain.items, one) != null) continue;
            self.plain.append(self.arena, one) catch return;
        }
    }

    /// What tells the decals of such a mesh (`gpu/decal_surface.zig`).
    fn askForAnswers(self: *Walk, variant: forward.LitVariant, parts: surface_pipeline.PartSet) void {
        const renderer = self.renderer;
        self.answered = true;
        if (renderer.decal_surface == null) renderer.decal_surface = .init(renderer.device, renderer.queue);
        _ = renderer.decal_surface.?.pass.ask(&renderer.pipeline, .ofLit(variant), parts);
    }
};

/// One entity that is drawn, and what is asked of it once for all its meshes.
const Thing = struct {
    choice: world_materials.MaterialChoice,
    overrides: ?*const Material,
    face: ?*const components.FaceShading,
    /// It has a shader of the game's own.
    shaded: bool,
    /// It takes no decals.
    refuses: bool,
    animated: bool,

    /// And sets what the entity wears (`WorldRenderer.surface_wear`).
    fn of(walk: *Walk, world: *const World, entity: Entity, material: []const u8, refuses: bool) Thing {
        const renderer = walk.renderer;
        renderer.surface_wear = world_surface.wearOf(renderer, world, entity);
        const overrides = world.getComponent(entity, Material) orelse renderer.materialFileFor(material);
        return .{
            .choice = renderer.materialChoice(material),
            .overrides = overrides,
            .face = world.getComponent(entity, components.FaceShading),
            .shaded = if (overrides) |own_material| own_material.getShader().len > 0 else false,
            .refuses = refuses,
            .animated = world.getComponent(entity, components.Animator) != null or world.getComponent(entity, components.AnimationLayers) != null,
        };
    }

    /// The material of what has none in a file.
    fn own(self: *const Thing, walk: *Walk) world_materials.ResolvedMaterial {
        return walk.renderer.resolveMaterial(self.choice.material, self.choice.texture, self.overrides, self.choice.filter);
    }

    /// Its style and its wear, but for the shader of a game's own, which is not
    /// compiled for this.
    fn stylize(self: *const Thing, walk: *Walk, material: *world_materials.ResolvedMaterial, skinned: bool) void {
        if (!self.shaded) walk.renderer.stylizeMaterial(material, self.overrides, self.face, math.identity(), null, skinned);
    }

    /// `ResolvedMaterial.occlusion_map`, which goes by the pictures: here one
    /// stands in for all, so the names say whether two are the same.
    fn separateOcclusion(self: *const Thing, material: *const world_materials.ResolvedMaterial) bool {
        const named = self.overrides orelse return material.occlusion_map;
        if (named.getOcclusionTexture().len == 0) return material.occlusion_map;
        return material.params.occlusion > 0 and !std.mem.eql(u8, named.getOcclusionTexture(), named.getMetallicRoughnessTexture());
    }
};
