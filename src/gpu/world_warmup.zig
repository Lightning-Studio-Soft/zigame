//! **What a scene is drawn through, made before it is seen** (docs/RENDERING.md
//! → "Spikes"): the pipelines of surfaces with depth, detail or wear, of lit
//! decals, of fur and of what a decal or a reflection has to know of a surface, for all
//! a world holds, shown or not, and for the prefabs it names. Where the driver
//! takes seconds for one lit pipeline (`lit_ahead.zig`), the plain ones too: what
//! the scene shows is waited for, the rest is made behind the frames.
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
const bounced_light = @import("bounced_light.zig");
const custom_ahead = @import("custom_ahead.zig");
const light_behind = @import("light_behind.zig");
const forward = @import("forward_pipeline.zig");
const lit_ahead = @import("lit_ahead.zig");
const post_pipeline = @import("post_pipeline.zig");
const decal_pipeline = @import("decal_pipeline.zig");
const surface_pass = @import("post_reflection_surface.zig");
const water_ahead = @import("water_ahead.zig");
const surface_pipeline = @import("surface_pipeline.zig");
const asset_path = @import("../assets/asset_path.zig");
const prefab = @import("../scene/prefab.zig");
const rendering_settings = @import("../project/rendering_settings.zig");
const world_air = @import("world_air.zig");
const world_camera = @import("world_camera.zig");
const world_downfall = @import("world_downfall.zig");
const world_instances = @import("world_instances.zig");
const world_lighting = @import("world_lighting.zig");
const world_materials = @import("world_materials.zig");
const world_renderer = @import("world_renderer.zig");
const world_shadows = @import("world_shadows.zig");
const world_surface = @import("world_surface.zig");
const world_water = @import("world_water.zig");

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
    self.assets.prepare.scatter = @import("model_scatter.zig").inScene(world);
    self.follows_all = settings.resolution != null or self.assets.prepare.scatter;
    self.shades_all = world.shaders_on_every_surface;
    const builder = &self.pipeline.builder;
    builder.begin(self.allocator, true);
    // A window goes without light that bounces while that is made.
    const environment = components.environment_mod.active(world);
    const asked: components.EnvironmentBouncedLight = if (environment) |component| self.frame_rate.levelOf(settings).bounces(component.bounced_light) else .off;
    _ = light_behind.ready(self, asked, wait and !seen);
    const bounced = light_behind.shownOf(self, asked);
    // Which of them it asks for: a scene with a `Weather` has its own, and one with
    // bounced light too. Both are known first, or a host that warmed up makes them twice.
    var pictures = Pictures.of(world, settings);
    pictures.bounced = bounced != .off;
    const probes = self.pipeline.probes;
    defer self.pipeline.probes = probes;
    self.pipeline.probes = pictures.bounced;
    self.pipeline.water.detail = self.frame_rate.levelOf(settings).water();
    world_downfall.choose(self, world, environment != null, settings);
    // And one whose sun has a size.
    const sun = world_lighting.castingSun(world);
    // A lower picture quality draws it as a point, and what is made for a wide one would draw on.
    const has_size = sun.penumbraPerMetre() > 0;
    self.pipeline.soft_sun = has_size and !self.frame_rate.levelOf(settings).hardSun();
    if (has_size) _ = self.pipeline.sun_blocks.warmUp(sun.sunMeets(world_lighting.sunMapSize(world)));
    if (!seen) self.pipeline.new_scene = true;

    // All of it is asked for before any of it is waited for.
    builder.gathers = true;
    defer builder.gathers = false;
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
    // And what makes their light. With no room for it the frame tells.
    if (!seen and self.pipeline.lit.plain_ready) bounced_light.warmUp(self, bounced) catch {};
    // With no memory left the frames ask.
    walk.gather(world) catch {};
    // First, so that they are made beside all else.
    const kinds = [2]bool{ walk.pictures.begins(false), walk.pictures.begins(true) };
    // Where the driver compiles slowly a window's first frame has the processors to itself, and
    // water is begun after it.
    const water_later = wait and !seen and self.pipeline.sparing and !self.measured;
    for (walk.worlds.items) |one| {
        self.screen_shaders.warm(self, one, false);
        if (!water_later) self.water_shaders.warm(self, one, kinds, false);
    }
    // What another scene might have been drawn with next is not this one's.
    if (!seen) self.pipeline.ahead.expected = .empty;
    walk.go();
    // In a window's first frame flat water stands in for it, but where the driver has it kept.
    const waits_for_water = wait and !seen and !self.pipeline.sparing and !self.measured;
    const water_ends = water_ahead.now() + @as(i96, self.pipeline.water.first_frame_ms) * std.time.ns_per_ms;
    if (waits_for_water and walk.has_water) water_ahead.order(&self.pipeline, kinds);
    self.warmKept(walk.counted.draws, walk.counted.triangles, walk.pictures.moving);
    self.warmShadowMaps();
    // Where the driver compiles slowly no picture waits for the fog's blocks: the first frame has them made.
    const blocks = !self.pipeline.sparing and world_air.warm(self, world, settings);
    // Auto may have less of the scene's water drawn while a person plays.
    if (!seen and self.frame_rate.mayChangeLevel(settings)) for (world.entitiesWith(components.Water)) |entity| {
        if (world.getComponent(entity, components.Water).?.clarity > 0) self.pipeline.water.warmChops(self.device);
    };
    if (!wait or seen) {
        self.pipeline.ahead.expected.setUnion(walk.shown);
        return;
    }
    if (walk.plain.items.len > 0) self.pipeline.ensureLitTogether(walk.plain.items);
    walk.makeShown();
    lit_ahead.expectRest(&self.pipeline);
    if (self.pipeline.sparing) builder.finishNeeded() else builder.finishScene();
    if (blocks) if (self.air.?.air.coming) |coming| coming.finish();
    self.screen_shaders.warm(self, world, true);
    if (!water_later) self.water_shaders.warm(self, world, kinds, true);
    if (waits_for_water and walk.has_water) water_ahead.waitFor(&self.pipeline, self.allocator, kinds, water_ends);
}

/// What the things of a scene are drawn into.
const Pictures = struct {
    /// `[hdr]`: a camera with post-processing has the one kind, one without the
    /// other.
    cameras: [2]bool = @splat(false),
    /// Of which kind the active one is.
    hdr: bool,
    /// `[velocity]`: whether one asks where everything was in the frame before,
    /// as a camera's may and a probe's never does.
    moving: [2]bool,
    /// Only the newer motion pass follows the individual shells. A temporal
    /// upscaler needs it even when the camera has no post-processing.
    fur_motion: bool = false,
    /// A reflection probe takes its own, with no post-processing, in which no
    /// decal knows what is under it.
    probes: bool,
    /// Up to how rough a thing mirrors the screen; 0, nothing does.
    mirrors: f32 = 0,
    /// The light from around is the light probes' (`ForwardPipeline.probes`).
    bounced: bool = false,

    fn of(world: *const World, settings: rendering_settings.Settings) Pictures {
        const probes = world.entitiesWith(components.ReflectionProbe).len > 0;
        const active = world_camera.activePostParamsWithSettings(world, 0, settings);
        var out = Pictures{ .probes = probes, .moving = .{ probes, false }, .hdr = active != null };
        out.add(active);
        // And every other camera, which may be the active one later.
        for (world.entitiesWith(components.CameraComponent)) |entity| out.add(world_camera.postParamsOf(world, entity, 0, settings));
        // A shot that blurs what is not in focus does that to a game without any
        // post-processing, from one frame to the next.
        if (world.entitiesWith(components.Timeline).len + world.entitiesWith(components.Talk).len > 0) out.add(.{ .depth_of_field = 1 });
        if (settings.resolution) |resolution| out.fur_motion = out.moving[1] or resolution.upscaler == .temporal;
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

    /// Whether the scene's first frame draws one of that kind.
    fn begins(self: *const Pictures, hdr: bool) bool {
        return hdr == self.hdr or (self.probes and !hdr);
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
    /// pipeline is drawn as those are. And all they need under the first soft sun.
    plain: std.ArrayList(forward.LitVariant) = .empty,
    /// The scene itself is gone over, not a prefab it names.
    own: bool = true,
    /// What the scene shows is drawn through, where no start-up makes them all
    /// (`ForwardPipeline.sparing`).
    shown: lit_ahead.Set = .empty,
    /// And the shaders of the game's own that it shows.
    shaders: std.ArrayList(custom_ahead.Ask) = .empty,
    /// One sees into some water that the engine draws.
    has_water: bool = false,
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
        for (self.worlds.items) |world| {
            self.askForFur(world);
            self.lookAtDecals(world);
        }
        for (self.worlds.items, 0..) |world, index| {
            self.own = index == 0;
            self.askForMeshes(world);
        }
        for (self.worlds.items, 0..) |world, index| {
            self.own = index == 0;
            self.askForDecals(world);
        }
    }

    // The model may still be loading. Even an animated model can have rigid
    // parts or fall back to its rest pose, so ask for both in that case.
    fn askForFur(self: *Walk, world: *const World) void {
        const renderer = self.renderer;
        const owner = &renderer.pipeline;
        for (world.entitiesWith(components.Fur)) |entity| {
            const coat = world.getComponent(entity, components.Fur).?;
            const mesh = world.getComponent(entity, components.MeshRenderer) orelse continue;
            world_shadows.warmCoatShadows(renderer);
            const shadows = if (mesh.cast_shadows) coat.sampling(0, false).shadows else 0;
            const poses = asset_path.isAssetRef(mesh.getMesh()) and
                (world.getComponent(entity, components.Animator) != null or world.getComponent(entity, components.AnimationLayers) != null or
                    world.getComponent(entity, components.PosedBones) != null or world.getComponent(entity, components.LimbIk) != null or
                    world.getComponent(entity, components.Ragdoll) != null);
            for ([_]bool{ false, true }) |skin| {
                if (skin and !poses) continue;
                for ([_]bool{ false, true }) |hdr| {
                    if (self.pictures.has(hdr)) owner.fur.ask(owner, skin, hdr, shadows);
                }
                if (self.pictures.fur_motion) {
                    renderer.velocityFor(renderer.measured or renderer.readback).askFur(owner, skin);
                }
            }
        }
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
                .hard_sun = decal.lit and self.renderer.pipeline.hardSunOnly(),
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
        self.needs(self.own and self.pictures.begins(variant.hdr));
        defer self.needs(true);
        _ = self.renderer.decal_pipeline.ask(&self.renderer.pipeline.builder, variant);
    }

    /// Everything that is drawn in a material that can have parts.
    fn askForMeshes(self: *Walk, world: *const World) void {
        const renderer = self.renderer;
        // What it knows of who wears what is of one world.
        renderer.surfaces.begin(world);
        for (world.entitiesWith(components.MeshRenderer)) |entity| {
            const mesh = world.getComponent(entity, components.MeshRenderer).?;
            var thing = Thing.of(self, world, entity, mesh.getMaterial(), !mesh.receive_decals);
            thing.is_shown = mesh.visible;
            self.askForMesh(&thing, mesh, mesh.getMesh());
            const lod = world.getComponent(entity, components.Lod) orelse continue;
            // Drawn in its place and not beside it.
            const counted = self.counted;
            defer self.counted = counted;
            for ([_][]const u8{ lod.getMesh1(), lod.getMesh2() }) |name| if (name.len > 0) self.askForMesh(&thing, mesh, name);
        }
        for (world.entitiesWith(components.ModelScatter)) |entity| {
            const set = world.getComponent(entity, components.ModelScatter).?;
            const thing = Thing.of(self, world, entity, "", false);
            self.askForMesh(&thing, &.{}, set.getMesh());
        }
        if (world.rules_grow_models) for (world.entitiesWith(components.TerrainScatter)) |entity| {
            const set = world.getComponent(entity, components.TerrainScatter).?;
            for (set.used()) |*rule| {
                if (!asset_path.isAssetRef(rule.getMesh())) continue;
                // The adjacent Material belongs to the ground, never to a rule.
                const overrides = renderer.materialFileFor(rule.modelMaterial());
                const thing = Thing{
                    .choice = renderer.materialChoice(rule.modelMaterial()),
                    .overrides = overrides,
                    .face = null,
                    .shaded = if (overrides) |file| file.getShader().len > 0 else false,
                    .refuses = false,
                    .animated = false,
                };
                self.askForMesh(&thing, &.{}, rule.getMesh());
            }
        };
        for (world.entitiesWith(components.Terrain)) |entity| {
            var thing = Thing.of(self, world, entity, world.getComponent(entity, components.Terrain).?.getMaterial(), false);
            thing.shaded = thing.shaded and renderer.shades_all;
            var material = thing.own(self);
            // With materials of its own it is drawn by another shader.
            const ground = world.getComponent(entity, components.TerrainMaterials);
            const several = !thing.shaded and ground != null and ground.?.material_count > 0;
            self.expectShader(&thing, false, material.double_sided);
            if (several) material.surface = .{} else world_surface.putWear(renderer, thing.overrides, &material);
            self.ask(&thing, &material, .{ .ground = several });
        }
        if (self.own) for (world.entitiesWith(components.Water)) |entity| {
            const water = world.getComponent(entity, components.Water).?;
            self.has_water = self.has_water or water_ahead.isEngines(water);
            if (water.isDeep()) self.expectStandIn();
        };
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
            self.expectShader(thing, false, material.double_sided);
            return self.ask(thing, &material, .{ .styled = thing.isStyled() });
        }
        if (!asset_path.isAssetRef(name)) return;
        const ref = asset_path.parseRef(name);
        const asset = renderer.assets.mesh(ref.path) orelse return self.expectModel(thing);
        const variant: ?u32 = if (mesh.variant_len > 0) asset.model.findVariant(mesh.getVariant()) else null;
        for (asset.model.primitives, asset.buffers) |*primitive, *buffer| {
            if (ref.fragment) |fragment| if (!std.mem.eql(u8, primitive.name, fragment)) continue;
            self.count(buffer);
            const skinned = thing.animated and primitive.skin != null and buffer.skin_vertex_buffer != null;
            var material = renderer.modelMaterial(asset, primitive.wear(variant), thing.choice, thing.overrides);
            thing.stylize(self, &material, skinned);
            self.expectShader(thing, skinned, material.double_sided);
            self.ask(thing, &material, .{ .styled = thing.isStyled(), .skinned = skinned, .uv1 = buffer.uv_pair_buffer != null and material.readsSecondUv() });
        }
    }

    fn count(self: *Walk, mesh: *const forward.MeshBuffer) void {
        self.counted.draws += 1;
        self.counted.triangles += world_instances.meshTriangles(mesh.*);
    }

    /// Have made what a mesh in `material` is drawn through, in every picture.
    fn ask(self: *Walk, thing: *const Thing, material: *const world_materials.ResolvedMaterial, mesh: struct { styled: bool = false, skinned: bool = false, uv1: bool = false, ground: bool = false }) void {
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
            .soft_sun = owner.soft_sun,
        };
        if (thing.shaded) {
            variant.uv1 = false;
            variant.occlusion_map = false;
        } else for ([_]bool{ false, true }) |hdr| if (self.pictures.has(hdr)) {
            variant.hdr = hdr;
            if (owner.sparing) {
                variant.toon = mesh.styled;
                if (!mesh.ground) self.expect(thing, material, variant);
                variant.toon = false;
            } else if (owner.soft_sun and !mesh.ground) {
                // A hard sun's would stand in for them, with hard edges, until they are there.
                variant.toon = mesh.styled;
                self.askForPlain(variant);
                variant.toon = false;
            } else if (variant.uv1 or variant.occlusion_map) self.askForPlain(variant);
            if (parts.eql(.empty)) continue;
            self.needs(self.own and thing.is_shown and self.pictures.begins(hdr));
            surface_pipeline.SurfacePipelines.ask(owner, variant, parts);
        };
        self.needs(self.own and thing.is_shown);
        defer self.needs(true);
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

    /// Whether the scene's first frame needs what is ordered from now on. Where
    /// the driver is quick it waits for all of it.
    fn needs(self: *Walk, needed: bool) void {
        const owner = &self.renderer.pipeline;
        owner.builder.later = owner.sparing and !needed;
    }

    /// Note the lit pipeline that a mesh in `material` is drawn through, as
    /// `world_instances.madeDraw` has it: waited for when the first frame shows
    /// it, and made behind the frames when it may come later, as its twin may.
    fn expect(self: *Walk, thing: *const Thing, material: *const world_materials.ResolvedMaterial, variant: forward.LitVariant) void {
        const owner = &self.renderer.pipeline;
        // Whoever never warmed up asks as it draws, for others.
        if (!owner.lit.plain_ready or !material.layers.numbers.worn().eql(.empty)) return;
        const stands_in = !material.surface.parts().eql(.empty);
        var one = variant;
        if (self.own and thing.is_shown and !stands_in and self.pictures.begins(one.hdr)) self.shown.set(lit_ahead.placeOf(one));
        lit_ahead.expect(owner, one);
        one.holes = true;
        lit_ahead.expect(owner, one);
    }

    /// The same for a model that is still loading: what the scene says of it.
    /// Its own file may say more, which the frame that first shows it waits for.
    fn expectModel(self: *Walk, thing: *const Thing) void {
        const owner = &self.renderer.pipeline;
        if (thing.overrides) |own| self.expectShader(thing, thing.animated, own.double_sided);
        if (!owner.sparing or thing.shaded) return;
        var material = thing.own(self);
        thing.stylize(self, &material, thing.animated);
        const translucent = material.isTranslucent();
        for ([_]bool{ false, true }) |hdr| if (self.pictures.has(hdr)) self.expect(thing, &material, .{
            .toon = thing.isStyled(),
            .holes = translucent or material.params.alpha_cutoff > 0,
            .skinned = thing.animated,
            .hdr = hdr,
            .translucent = translucent,
            .double_sided = material.double_sided,
            .probes = self.pictures.bounced,
            .weather = if (translucent) .none else owner.weathered,
            .soft_sun = owner.soft_sun,
        });
    }

    /// Note the shader of its own that a mesh is drawn through, when the first
    /// frame shows it. One that comes later is made as it comes.
    fn expectShader(self: *Walk, thing: *const Thing, skinned: bool, double_sided: bool) void {
        if (!thing.shaded or !self.own or !thing.is_shown or !self.renderer.pipeline.sparing) return;
        const path = thing.overrides.?.getShader();
        const both = double_sided and self.renderer.shades_all;
        for (self.shaders.items) |known| if (known.skinned == skinned and known.double_sided == both and std.mem.eql(u8, known.path, path)) return;
        // The material's place may be another's by the time it is read.
        const kept = self.arena.dupe(u8, path) catch return;
        self.shaders.append(self.arena, .{ .path = kept, .skinned = skinned, .double_sided = both }) catch return;
    }

    /// Have what the first frame shows there, all of it together.
    fn makeShown(self: *Walk) void {
        if (comptime !lit_ahead.possible) return;
        const renderer = self.renderer;
        const kinds = [2]bool{ self.pictures.begins(false), self.pictures.begins(true) };
        // With no memory for them the frame makes them.
        const makings: []custom_ahead.Making = custom_ahead.begin(renderer, self.arena, self.shaders.items, kinds, self.pictures.mirrors > 0) catch &.{};
        const waters: []water_ahead.Making = if (self.has_water and renderer.measured) water_ahead.begin(renderer, self.arena, kinds) catch &.{} else &.{};
        lit_ahead.makeWith(&renderer.pipeline, &self.shown, makings, waters);
        const refused = custom_ahead.anyRefused(makings) or water_ahead.anyRefused(waters);
        water_ahead.end(waters, refused);
        const mirrors = custom_ahead.end(renderer, makings, refused);
        // The only glossy thing in view may have a shader of its own.
        if (mirrors and self.pictures.mirrors > 0 and renderer.reflections == null)
            renderer.reflections = .init(renderer.device, renderer.queue);
    }

    /// What a window draws in the place of water one sees into where the driver compiles slowly:
    /// what most of a scene's ground is drawn with too.
    fn expectStandIn(self: *Walk) void {
        const owner = &self.renderer.pipeline;
        if (!owner.sparing or self.renderer.measured) return;
        for ([_]bool{ false, true }) |hdr| if (self.pictures.begins(hdr)) {
            self.shown.set(lit_ahead.placeOf(world_water.standInOf(owner, hdr, true)));
            lit_ahead.expect(owner, world_water.standInOf(owner, hdr, false));
        };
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
    is_shown: bool = true,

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

    fn isStyled(self: *const Thing) bool {
        return !self.shaded and world_materials.isStyled(self.overrides, self.face);
    }

    /// `ResolvedMaterial.occlusion_map`, which goes by the pictures: here one
    /// stands in for all, so the names say whether two are the same.
    fn separateOcclusion(self: *const Thing, material: *const world_materials.ResolvedMaterial) bool {
        const named = self.overrides orelse return material.occlusion_map;
        if (named.getOcclusionTexture().len == 0) return material.occlusion_map;
        return material.params.occlusion > 0 and !std.mem.eql(u8, named.getOcclusionTexture(), named.getMetallicRoughnessTexture());
    }
};
