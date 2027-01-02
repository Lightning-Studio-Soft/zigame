//! Draws an ECS `World` with the `ForwardPipeline`: every entity with a
//! `Transform` + `MeshRenderer` becomes one instance per drawn mesh (a
//! primitive, or every primitive of a glTF file under `assets/`), every
//! `Light` component a light, and the camera is whatever the caller passes (the
//! editor's fly camera, or `gameCamera(world)` for the scene's own view). Shared by
//! the editor preview (into the pane's texture) and the headless screenshot path
//! (into a texture that is read back), so what the agent renders is what the
//! preview shows.
//!
//! The parts, by file: `world_camera.zig` (the game camera and its post-process
//! parameters), `world_materials.zig` (a mesh's material and the per-draw
//! styles), `world_visibility.zig` (culling, occlusion and the follow camera's
//! fades), `world_decals.zig` (decals and whose surfaces they lie on),
//! `world_lighting.zig` (reflection probes, 2D lights and the lights),
//! `world_terrain.zig` (`Terrain`, a planet's chunks and `Water`),
//! `world_instances.zig` (the mesh draws, batching, translucency and the
//! crowds), `world_particles.zig` (particles and ribbons), `world_sprites.zig`
//! (sprites and tile maps) and `world_skinning.zig` (skinned and morphed
//! meshes). Their methods are re-declared on `WorldRenderer`; this file keeps
//! the type, its state, `init`/`deinit` and `render`, the frame's order.
//!
//! Materials: `MeshRenderer.material` picks the colour in one word (a preset,
//! `#rrggbb`, a PNG); an optional `Material` component next to it spells the
//! surface out (metallic, roughness, emission, opacity, the four maps) and
//! multiplies its `base_color` into whatever that word resolved to.
//! `resolveMaterial` is the one place the two meet — see `docs/RENDERING.md` →
//! "Materials" for the precedence table. Alpha below 1 moves the draw into the
//! sorted translucent pass; `unlit` takes it out of the shadow passes.
//!
//! Assets: `MeshRenderer.mesh` may be `assets/x.glb` (or `.gltf`, optionally
//! `#Node` for one node) and `MeshRenderer.material` may be `assets/x.png` (the
//! base-colour texture). Both go through the `AssetCache` this renderer owns
//! (`assets/cache.zig`): loaded on first use, remembered when they fail, and
//! dropped by `invalidateAsset` when the file changes on disk. `setAssetRoot`
//! must name the project before any asset can load.
//!
//! Hierarchy: every `Transform` in the ECS is a **local** transform, relative
//! to the entity's `parent`. `render` runs `scene/world_matrices.zig`'s one
//! pass at the top of the frame and every collect loop, here and in the parts,
//! reads `self.world_matrices.worldOf(entity)` — never the raw component. That
//! is what makes moving a parent move its children on screen
//! (docs/RENDERING.md → "Hierarchy").
//!
//! Environment: a scene's `Environment` component (docs/RENDERING.md →
//! "Environment") adds a sky pass, image-based lighting and fog, and picks the
//! sun's shadow map size. It is read from the world on every frame and its
//! GPU maps are cached by what they were built from (`environment_maps.zig`)
//! — never kept as renderer defaults, so a renderer that draws another
//! session's world draws that world's sky. A scene without one renders
//! as before (recorded pictures: `environment_render_tests.zig`).
//!
//! Colour space: the target is `RGBA8Unorm`. The PBR shader tone-maps and
//! gamma-encodes explicitly (`pbr.wgsl`), so the texture holds display-referred
//! values — what dvui's own textures hold and what a PNG expects.
const std = @import("std");
const builtin = @import("builtin");
const wgpu = @import("wgpu");
const zm = @import("zmath");
const math = @import("../math/vec.zig");
const Transform = @import("../math/transform.zig").Transform;
const World = @import("../ecs/world.zig").World;
const Entity = @import("../ecs/sparse_set.zig").Entity;
const Viewer = @import("../ecs/viewer.zig").Viewer;
const components = @import("../components/mod.zig");
const rendering_settings = @import("../project/rendering_settings.zig");
const perf = @import("../harness/perf.zig");
const gpu_types = @import("gpu_types.zig");
const constants = @import("constants.zig");
const forward = @import("forward_pipeline.zig");
const shadow = @import("shadow_system.zig");
const LampNumbers = @import("lamp_numbers.zig").LampNumbers;
const light_picture = @import("light_picture.zig");
const shadow_contact = @import("shadow_contact.zig");
const scene_mod = @import("../scene/scene.zig");
const world_matrices_mod = @import("../scene/world_matrices.zig");
const smooth_motion = @import("../scene/smooth_motion.zig");
const camera_mod = @import("../scene/camera/camera.zig");
const DirectionalLight = @import("../scene/light/directional.zig").DirectionalLight;
const PointLight = @import("../scene/light/point.zig").PointLight;
const SpotLight = @import("../scene/light/spot.zig").SpotLight;
const mesh_mod = @import("../scene/mesh/mesh.zig");
const trace = @import("../util/trace.zig");
const primitive_mesh = @import("../scene/mesh/primitive.zig");
const asset_cache = @import("../assets/cache.zig");
const asset_path = @import("../assets/asset_path.zig");
const material_file = @import("../assets/material_file.zig");
const texture_mod = @import("../assets/texture.zig");
const gltf = @import("../assets/gltf.zig");
const model_bounds = @import("../assets/model_bounds.zig");
const tilemap_chunks = @import("../assets/tilemap_chunks.zig");
const procgen_terrain = @import("../procgen/terrain.zig");
const planet = @import("../procgen/planet.zig");
const film_lens = @import("../story/film_lens.zig");
const animation = @import("../animation/animation.zig");
const particles = @import("../particles/particles.zig");
const crowd_mod = @import("../crowd/crowd.zig");
const crowd_draw_mod = @import("crowd_draw.zig");
const particle_pipeline_mod = @import("particle_pipeline.zig");
const pipeline_share = @import("pipeline_share.zig");
const small_particles_mod = @import("small_particles.zig");
const gpu_particles_mod = @import("gpu_particles.zig");
const world_effects = @import("world_effects.zig");
const sprite_pipeline_mod = @import("sprite_pipeline.zig");
const software_surface = @import("software_surface.zig");
const post_pipeline_mod = @import("post_pipeline.zig");
const layered_pipeline = @import("layered_pipeline.zig");
const light_behind = @import("light_behind.zig");
const lit_ahead = @import("lit_ahead.zig");
const passes = @import("passes.zig");
const picture_work = @import("../harness/picture_work.zig");
const post_effects_mod = @import("post_effects.zig");
const layer_change_mod = @import("layer_change.zig");
const moved_panes_mod = @import("moved_panes.zig");
const upscaler_mod = @import("upscaler.zig");
const temporal_upscaler_mod = @import("temporal_upscaler.zig");
const FrameRate = @import("frame_rate.zig").FrameRate;
const frame_past = @import("frame_past.zig");
const gpu_errors = @import("gpu_errors.zig");
const FrameSize = @import("render_scale.zig").FrameSize;
const post_reflections_mod = @import("post_reflections.zig");
const world_reflections = @import("world_reflections.zig");
const mesh_velocity_mod = @import("mesh_velocity.zig");
const sprite_motion_mod = @import("sprite_motion.zig");
const velocity_pass_mod = @import("velocity_pass.zig");
const taa_jitter = @import("taa_jitter.zig");
const overlay_pipeline_mod = @import("overlay_pipeline.zig");
const decal_pipeline_mod = @import("decal_pipeline.zig");
const decal_surface_mod = @import("decal_surface.zig");
const world_decals = @import("world_decals.zig");
const reflection_probes = @import("reflection_probes.zig");
const environment_maps_mod = @import("environment_maps.zig");
const bounced_light = @import("bounced_light.zig");
const env_uniforms = @import("../environment/uniforms.zig");
const atmosphere = @import("../environment/atmosphere.zig");
const sky_model = @import("../environment/sky_model.zig");
const culling = @import("culling.zig");
const occlusion_mod = @import("occlusion.zig");
const occluder_fade = @import("occluder_fade.zig");
const world_detail = @import("world_detail.zig");
const world_surface = @import("world_surface.zig");
const world_warmup = @import("world_warmup.zig");
const world_textures = @import("world_textures.zig");
const texture_need = @import("../assets/texture_need.zig");
const uv_density = @import("../assets/uv_density.zig");
const frame_views = @import("frame_views.zig");
const transparency = @import("transparency.zig");
const cube_lut = @import("../assets/cube_lut.zig");
const shader_check = @import("../project/shader_check.zig");

/// The composite pass's per-frame parameters, re-exported so tests (and any
/// host) can name the type `activePostParams` returns without reaching into
/// `gpu/post_pipeline.zig`.
pub const PostParams = post_pipeline_mod.Params;

const Vec = math.Vec;
const Mat = math.Mat;
const Camera = camera_mod.Camera;
const InstanceData = gpu_types.InstanceData;
const Texture = asset_cache.Texture;
const log = @import("../util/log.zig").scoped(.render);
const world_camera = @import("world_camera.zig");
const world_air = @import("world_air.zig");
const world_clouds = @import("world_clouds.zig");
const world_lightning = @import("world_lightning.zig");
const world_downfall = @import("world_downfall.zig");
const weather_rules = @import("../environment/weather.zig");
const haze_mod = @import("../environment/haze.zig");
const sky_clouds = @import("../environment/clouds.zig");
const world_materials = @import("world_materials.zig");
const world_visibility = @import("world_visibility.zig");
const world_lighting = @import("world_lighting.zig");
const world_terrain = @import("world_terrain.zig");
const world_water = @import("world_water.zig");
const water_shader = @import("water_shader.zig");
const height_terrain = @import("height_terrain.zig");
const height_ground = @import("height_ground.zig");
const height_scatter = @import("height_scatter.zig");
const height_window = @import("height_window.zig");
const kept_hide = @import("kept_hide.zig");
const world_cloth = @import("world_cloth.zig");
const world_instances = @import("world_instances.zig");
const world_hiding = @import("world_hiding.zig");
const world_kept = @import("world_kept.zig");
const world_shadows = @import("world_shadows.zig");
const world_particles = @import("world_particles.zig");
const world_sprites = @import("world_sprites.zig");
const world_motion = @import("world_motion.zig");
const morph_pass = @import("morph_pass.zig");
const world_skinning = @import("world_skinning.zig");

/// Format of the offscreen colour targets.
pub const target_format = wgpu.WGPUTextureFormat_RGBA8Unorm;
/// Clear colour of the targets (display-referred, see the file comment).
pub const clear_color = [4]f64{ 0.075, 0.08, 0.10, 1.0 };
pub const z_near: f32 = 0.1;
pub const z_far: f32 = 100.0;

/// Side of the `plane` primitive in metres.
pub const plane_size = primitive_mesh.plane_size;
/// The primitive meshes a `MeshRenderer.mesh` name can select.
pub const Primitive = primitive_mesh.Primitive;

/// An offscreen colour target the pipeline renders into. Usable as a dvui
/// texture (`TextureBinding`) and as a readback source (`CopySrc`).
pub const ColorTarget = struct {
    texture: wgpu.WGPUTexture,
    view: wgpu.WGPUTextureView,
    width: u32,
    height: u32,

    pub fn create(device: wgpu.WGPUDevice, width: u32, height: u32) error{TextureCreate}!ColorTarget {
        const desc = wgpu.WGPUTextureDescriptor{
            .nextInChain = null,
            .label = wgpu.WGPUStringView{ .data = "world_color", .length = 11 },
            .usage = wgpu.WGPUTextureUsage_RenderAttachment | wgpu.WGPUTextureUsage_TextureBinding | wgpu.WGPUTextureUsage_CopySrc,
            .dimension = wgpu.WGPUTextureDimension_2D,
            .size = .{ .width = width, .height = height, .depthOrArrayLayers = 1 },
            .format = target_format,
            .mipLevelCount = 1,
            .sampleCount = 1,
            .viewFormatCount = 0,
            .viewFormats = null,
        };
        const texture = wgpu.wgpuDeviceCreateTexture(device, &desc) orelse return error.TextureCreate;
        const view = wgpu.wgpuTextureCreateView(texture, null) orelse {
            wgpu.wgpuTextureRelease(texture);
            return error.TextureCreate;
        };
        return .{ .texture = texture, .view = view, .width = width, .height = height };
    }

    pub fn deinit(self: *ColorTarget) void {
        wgpu.wgpuTextureViewRelease(self.view);
        wgpu.wgpuTextureRelease(self.texture);
        self.* = undefined;
    }
};

// In `world_camera.zig`; re-declared here.
pub const EntityCamera = world_camera.EntityCamera;
pub const hasActiveCamera = world_camera.hasActiveCamera;
pub const gameCamera = world_camera.gameCamera;
pub const gameCameraAt = world_camera.gameCameraAt;
pub const activePostParams = world_camera.activePostParams;
pub const activePostParamsWithSettings = world_camera.activePostParamsWithSettings;
const styleBound = world_camera.styleBound;
const activeLutPath = world_camera.activeLutPath;
const sunOnScreen = world_camera.sunOnScreen;

/// A placed instance's matrix: its three scaled axes as the rows and its
/// position as the translation (row vectors, like `Transform.toMat4`).
pub fn placedMatrix(axis_x: [3]f32, axis_y: [3]f32, axis_z: [3]f32, position: [3]f32) Mat {
    return .{
        math.vec4(axis_x[0], axis_x[1], axis_x[2], 0),
        math.vec4(axis_y[0], axis_y[1], axis_y[2], 0),
        math.vec4(axis_z[0], axis_z[1], axis_z[2], 0),
        math.vec4(position[0], position[1], position[2], 1),
    };
}

/// **The atmosphere sky's frame** for a render from `camera` (world space),
/// or null when the scene's `Environment` is not an atmosphere: the air
/// wraps the scene's first `Planet` (the lowest id), or an earth-sized one
/// under y = 0 when there is none.
fn atmosphereFrame(world: *const World, matrices: *const world_matrices_mod.WorldMatrices, camera: Vec) ?atmosphere.Frame {
    const environment = components.environment_mod.active(world) orelse return null;
    if (environment.sky != .atmosphere) return null;
    const round = planetOf(world, matrices);
    // Over flat land by the height over it, wherever a floating origin has gone.
    // A game of 1.0.0 has it over y = 0 (`project/behaviour.zig`).
    const land: f32 = if (round == null and world.sky_follows_origin) sky_clouds.landHeight(world) else 0;
    return atmosphere.Frame.of(environment, .{ camera[0], camera[1] - land, camera[2] }, round);
}

/// The scene's first `Planet` (the lowest id), which its air and its clouds
/// go round; null over flat ground.
pub fn planetOf(world: *const World, matrices: *const world_matrices_mod.WorldMatrices) ?atmosphere.Planet {
    var lowest: ?Entity = null;
    for (world.entitiesWith(components.Planet)) |entity| {
        if (lowest == null or entity < lowest.?) lowest = entity;
    }
    const entity = lowest orelse return null;
    const component = world.getComponent(entity, components.Planet).?;
    const matrix = matrices.worldOf(entity);
    return .{ .center = .{ matrix[3][0], matrix[3][1], matrix[3][2] }, .radius = component.radius };
}

/// The environment the lighting is built from under an atmosphere sky: a
/// gradient of the colours the air shows at the camera, each rounded to a
/// 64th of its power of two, so a sun moving by a hair keeps the maps it had
/// and a new hour builds new ones.
fn litAsGradient(component: *const components.Environment, frame: *const atmosphere.Frame) components.Environment {
    const gradient = frame.gradientAt();
    var out = component.*;
    out.sky = .gradient;
    out.zenith_color = roundedColor(gradient.zenith);
    out.horizon_color = roundedColor(gradient.horizon);
    out.ground_color = roundedColor(gradient.ground);
    return out;
}

fn roundedColor(rgb: [3]f32) Vec {
    var out: [4]f32 = .{ 0, 0, 0, 1 };
    for (0..3) |channel| {
        const value = rgb[channel];
        if (!(value > 1e-6)) continue;
        const exponent = @floor(@log2(value));
        const unit = @exp2(exponent) / 64;
        out[channel] = @round(value / unit) * unit;
    }
    return out;
}

// In `world_materials.zig`; re-declared here.
pub const materialFor = world_materials.materialFor;
pub const default_material = world_materials.default_material;
const materialFromGltf = world_materials.materialFromGltf;
const CustomEntry = world_materials.CustomEntry;
const LutEntry = world_materials.LutEntry;

// In `world_instances.zig`; re-declared here.
const PendingDraw = world_instances.PendingDraw;
const PendingOpaque = world_instances.PendingOpaque;

// In `world_sprites.zig`; re-declared here.
const TilemapBuild = world_sprites.TilemapBuild;
const StreamedTilemap = world_sprites.StreamedTilemap;

// In `world_skinning.zig`; re-declared here.
const JointUpload = world_skinning.JointUpload;
const PoseCacheEntry = world_skinning.PoseCacheEntry;
const MorphKey = world_skinning.MorphKey;
const MorphBuffer = world_skinning.MorphBuffer;

/// **What one `render` drew**, for the perf overlay and `get_perf`:
/// `WorldRenderer.frameStats`.
pub const FrameStats = struct {
    /// One per mesh draw, per sprite run and per particle-emitter run. The
    /// shadow and post-processing passes are not counted.
    draw_calls: u32 = 0,
    /// Triangles the mesh draws covered, instances included; those the GPU left
    /// out of them are `hidden`.
    triangles: u64 = 0,
    /// The `MeshRenderer` entity whose meshes had the most triangles, and how
    /// many — what a render budget warning names.
    heaviest_entity: ?Entity = null,
    heaviest_triangles: u64 = 0,
    /// What the renderer holds on the GPU (`WorldRenderer.gpuMemory`): every
    /// cached texture, mips included, and every vertex and index buffer —
    /// the perf overlay's `GPU textures` and `meshes` memory categories.
    texture_bytes: u64 = 0,
    mesh_bytes: u64 = 0,
    /// How far the textures' levels are from what the picture asks for.
    textures: perf.TextureUse = .{},
    /// Mesh instances in the picture (every instance of every counted draw).
    instances: u64 = 0,
    /// How many of them, and of the triangles, the GPU left out behind something
    /// else (docs/RENDERING.md → "What hides what"), as last read back: a few
    /// frames behind the picture, and never in a browser.
    hidden: kept_hide.Hidden = .{},
    /// What frustum culling skipped (docs/RENDERING.md → "Culling").
    culled: culling.Stats = .{},
    /// Every crowd's GPU-driven counts (docs/SCALE.md → "Drawing"), as last
    /// read back — a frame behind the picture.
    crowd: crowd_draw_mod.Counts = .{},
    /// `MeshRenderer` entities the occluder fade drew through (docs/RENDERING.md
    /// → "Fading what is in the way"): standing between the game camera and its
    /// `FollowCamera`'s target, or right in front of the lens.
    faded: u32 = 0,
};

/// Bytes a mesh's vertex and index buffers hold on the GPU.
fn meshBytes(mesh: *const forward.MeshBuffer) u64 {
    var indices: u64 = if (mesh.index_buffer != null) @as(u64, mesh.index_count) * @sizeOf(u32) else 0;
    for (mesh.allLevels()) |level| indices += @as(u64, level.index_count) * @sizeOf(u32);
    const uv_pairs: u64 = if (mesh.uv_pair_buffer != null) @as(u64, mesh.vertex_count) * forward.uv_pair_stride else 0;
    return @as(u64, mesh.vertex_count) * @sizeOf(mesh_mod.Vertex) + uv_pairs + indices;
}

/// `WorldRenderer.gpuMemory`'s answer, and the cache key it was computed at.
const GpuMemory = struct {
    textures: u64 = 0,
    meshes: u64 = 0,
    /// `AssetCache.loads`, `.generation` and the primitives built, when this
    /// was summed: a new load, an invalidation or a new primitive re-sums it.
    key: [4]u64 = .{ std.math.maxInt(u64), 0, 0, 0 },
};

// In `world_terrain.zig`; re-declared here.
const ChunkBufferKey = world_terrain.ChunkBufferKey;
const ChunkBuffer = world_terrain.ChunkBuffer;
const TerrainMesh = world_terrain.TerrainMesh;
const WaterMesh = world_terrain.WaterMesh;
const ClothMesh = world_cloth.ClothMesh;

const initial_instance_capacity: u32 = 64;
/// Strip vertices the ribbon/trail buffer starts with (six per segment).
const initial_strip_capacity: u32 = 384;
const primitive_count = @typeInfo(Primitive).@"enum".field_names.len;

pub const WorldRenderer = struct {
    allocator: std.mem.Allocator,
    device: wgpu.WGPUDevice,
    queue: wgpu.WGPUQueue,
    pipeline: forward.ForwardPipeline,
    /// Uploaded on first use, indexed by `Primitive`.
    meshes: [primitive_count]?forward.MeshBuffer = @splat(null),
    /// Meshes and textures from `assets/` (see the file comment).
    assets: asset_cache.AssetCache,
    instance_buffer: wgpu.WGPUBuffer,
    instance_capacity: u32,
    /// Per-frame scratch (reset each render).
    frame_arena: std.heap.ArenaAllocator,
    builder: scene_mod.Scene,
    instances: std.ArrayList(InstanceData) = .empty,
    draws: std.ArrayList(forward.DrawCommand) = .empty,
    /// Alpha-blended draws, collected apart and appended after the opaque ones
    /// in back-to-front order (blending is only correct that way).
    translucent: std.ArrayList(PendingDraw) = .empty,
    /// `translucent`'s indices, farthest first (`DepthKey`).
    translucent_order: std.ArrayList(u32) = .empty,
    /// Render passes the last frame spent on translucent meshes beyond the
    /// main pass: 0 when they rode it (no decal, no emitter behind a pane).
    translucent_passes: u32 = 0,
    /// Opaque unskinned draws waiting to be batched (`PendingOpaque`).
    opaque_pending: std.ArrayList(PendingOpaque) = .empty,
    /// On: a draw nothing changed about is kept from the last frame
    /// (docs/RENDERING.md → "Kept draws"). Off: every draw is collected anew
    /// every frame, the picture the kept ones are held to, byte for byte
    /// (`kept_draws_render_tests.zig`).
    keep_draws: bool = true,
    kept: world_kept.Keeping = .{},
    /// On: a shadow map is only drawn where something in it changed
    /// (docs/RENDERING.md → "Kept shadow maps"). Off: every map whole, every
    /// frame, the picture the kept ones are held to.
    keep_shadow_maps: bool = true,
    shadow_maps: world_shadows.Maps = .{},
    /// What is behind something else is not drawn (docs/RENDERING.md → "What
    /// hides what"); `hiding.mode` `.never` draws it all, the picture the other
    /// is held to (`world_occlusion_render_tests.zig`).
    hiding: world_hiding.Hiding,
    /// How many of `draws` belong to the opaque (main) pass; the rest are the
    /// sorted translucent draws, drawn in their own pass after it
    /// (docs/RENDERING.md → "Transparency").
    opaque_count: usize = 0,
    /// For each sorted translucent item, the index in `draws` of the draw
    /// that holds it (a merged run holds several).
    translucent_item_draw: std.ArrayList(u32) = .empty,
    /// Each emitter draw's distance from the camera (its particles' centre),
    /// parallel to `particle_draws` as collected — what the transparency plan
    /// places it among the translucent meshes by.
    particle_depths: std.ArrayList(f32) = .empty,
    /// The last `gpuMemory` sum, kept until the asset cache changes.
    gpu_memory: GpuMemory = .{},
    /// Mesh names already reported as unknown, so the log is not flooded.
    warned_unknown_mesh: bool = false,
    warned_unknown_fur_part: bool = false,
    warned_unknown_variant: bool = false,
    /// Skinned draws staged for the shared joint buffer so far THIS frame
    /// (docs/RENDERING.md → "Animation") — reset each `collectInstances`, used
    /// to hand out the next `constants.JOINT_DRAW_STRIDE_BYTES` slot.
    joint_draw_count: u32 = 0,
    /// Every skinned draw's evaluated pose, staged on the CPU during
    /// `collectInstances` and uploaded in one go afterwards. **The collect
    /// loop must never grow the GPU joint buffer**: growing it releases the
    /// buffer every earlier `uploadJoints` call wrote into, so draw 9 would
    /// silently blank draws 1..8 (`ForwardPipeline.ensureJointCapacity` is
    /// therefore called exactly once per frame, from `render`, after the
    /// count is final — the same shape the instance/sprite/particle buffers
    /// already use).
    joint_uploads: std.ArrayList(JointUpload) = .empty,
    /// **The pose cache** (docs/RENDERING.md → "Animation" → "The pose
    /// cache"): every skin pose evaluated THIS frame, by model, skin and
    /// recipe. A second primitive of the same skin, or another entity in the
    /// same state, reuses the slot the first one uploaded instead of
    /// evaluating and uploading the same matrices again. Reset each
    /// `collectInstances`.
    pose_cache: std.AutoHashMapUnmanaged(u64, PoseCacheEntry) = .empty,
    /// Skin poses actually evaluated last frame (cache misses) — the number
    /// the pose-cache tests read.
    pose_evaluations: u32 = 0,
    /// The skins already warned about as past the joint cap, by model path
    /// and skin (`world_skinning.overCapKey`): each draws unskinned, at its
    /// rest pose, and says so once for the renderer's life, not every frame.
    skins_over_cap: std.AutoHashMapUnmanaged(u64, void) = .empty,
    /// Per-entity copies of morphed primitives (docs/RENDERING.md →
    /// "Animation" → "Morph targets"), by entity and primitive.
    morph_buffers: std.AutoHashMapUnmanaged(MorphKey, MorphBuffer) = .empty,
    /// What moves the vertices of those with much to move (`gpu/morph_pass.zig`).
    morphs: morph_pass.MorphPass = .{},
    /// The particle billboard pass (docs/RENDERING.md → "Particles"): its own
    /// pipelines, the procedural default dot texture, and a separate,
    /// separately-grown instance buffer (particles never share the mesh
    /// `InstanceData` layout).
    particle_pipeline: particle_pipeline_mod.ParticlePipeline,
    particle_instance_buffer: wgpu.WGPUBuffer,
    particle_instance_capacity: u32,
    /// Per-frame scratch: every live particle across every emitter, grouped
    /// into contiguous per-emitter runs by `particle_draws` (`collectParticles`).
    particle_instances: std.ArrayList(gpu_types.ParticleInstance) = .empty,
    particle_draws: std.ArrayList(particle_pipeline_mod.DrawCommand) = .empty,
    /// Ribbon and trail strips (docs/RENDERING.md → "Particles" → "Ribbons
    /// and trails"): every corner this frame, built facing the camera by
    /// `particles/ribbon.zig`, and the vertex buffer they are uploaded into
    /// (grown 2× on demand).
    strip_vertices: std.ArrayList(particle_pipeline_mod.StripVertex) = .empty,
    strip_buffer: wgpu.WGPUBuffer,
    strip_capacity: u32,
    /// GPU-simulated emitters (docs/RENDERING.md → "Particles" → "GPU
    /// simulation"): their buffers, stepped by a compute pass each frame.
    gpu_particles: gpu_particles_mod.GpuParticles,
    /// The effects that play (docs/EFFECTS.md → "How it runs").
    effect_draw: world_effects.WorldEffects,
    /// Draws the last frame made by sorting particles across emitters (0 when
    /// every emitter kept its own run) — `crossSortedParticleDraws`.
    particle_cross_sorted_draws: u32 = 0,
    /// The sprite/tilemap pass (docs/RENDERING.md → "Sprites and tilemaps"):
    /// drawn after opaque meshes and before particles, its own instance
    /// buffer (never shares `InstanceData`'s or `ParticleInstance`'s layout).
    sprite_pipeline: sprite_pipeline_mod.SpritePipeline,
    sprite_instance_buffer: wgpu.WGPUBuffer,
    sprite_instance_capacity: u32,
    /// Per-frame scratch: every `Sprite` and non-empty `Tilemap` cell, sorted
    /// by layer then y and grouped into contiguous same-texture runs by
    /// `sprite_draws` (`collectSprites`).
    sprite_instances: std.ArrayList(gpu_types.SpriteInstance) = .empty,
    sprite_draws: std.ArrayList(sprite_pipeline_mod.DrawCommand) = .empty,
    /// One-shot warnings so a broken scene does not flood the log every frame.
    warned_unknown_tileset: bool = false,
    warned_unknown_map: bool = false,
    warned_tile_out_of_sheet: bool = false,
    /// Built tile instances per `Tilemap` entity (docs/RENDERING.md →
    /// "Sprites and tilemaps"). A 128x128 map is 16k quads to place, and
    /// nothing about them changes between two frames of a still scene, so the
    /// list is built once and reused until its `TilemapSignature` changes.
    tilemap_builds: std.AutoHashMapUnmanaged(Entity, TilemapBuild) = .empty,
    /// Frame counter the build cache marks entries with, so builds whose
    /// entity no longer has a `Tilemap` are dropped instead of leaking.
    frame_index: u64 = 0,
    /// How many tilemap entry lists have been built from scratch, ever —
    /// the number `gpu/sprite_render_tests.zig` asserts does NOT move on an
    /// unchanged second frame.
    tilemap_builds_total: u32 = 0,
    /// When a map streams and how many of its chunks stay built
    /// (`assets/tilemap_chunks.zig`); tests lower the threshold to stream a
    /// small map, or raise it to build a big one whole.
    tilemap_streaming: tilemap_chunks.Options = .{},
    /// Every streamed (big) tilemap's kept chunks, by entity.
    tilemap_streams: std.AutoHashMapUnmanaged(Entity, StreamedTilemap) = .empty,
    /// One warning when a view shows more of a map than the chunk budget.
    warned_stream_budget: bool = false,
    /// The decal pass (docs/RENDERING.md → "Decals"): drawn after the opaque
    /// pass and before any translucent draw, projecting onto its depth.
    decal_pipeline: decal_pipeline_mod.DecalPipeline,
    /// Per-frame scratch: every visible `Decal`'s instance, in landing order,
    /// grouped into runs by `decal_draws` (`planDecals`).
    decal_instances: std.ArrayList(decal_pipeline_mod.DecalInstance) = .empty,
    decal_draws: std.ArrayList(decal_pipeline_mod.DrawCommand) = .empty,
    /// What the frame's meshes ask about its decals (`gpu/world_decals.zig`).
    decal_plan: world_decals.Plan = .{},
    /// And which of them its decals ask about.
    decal_marks: world_decals.Marks = .{},
    /// What the decals have to know of the surfaces under them: made by the
    /// first frame that needs it, and this frame's, if it did.
    decal_surface: ?decal_surface_mod.DecalSurface = null,
    decal_surfaces: ?decal_pipeline_mod.Picture = null,
    /// They have to know, and what draws it is still being made.
    decal_surfaces_wait: bool = false,
    /// The scene whose pipelines were asked for before it was drawn.
    warmed: world_warmup.Warmed = .{},
    /// Post-processing (docs/RENDERING.md → "Post-processing"): the HDR
    /// intermediate, the bloom chain and the composite pass. Built
    /// unconditionally (cheap: pipeline objects only) but its resizable
    /// resources (the HDR texture, the bloom mips) are created lazily by
    /// `PostPipeline.ensureSize`, the first frame some camera's `PostProcess`
    /// is actually active — a scene that never uses it allocates none of them.
    post: post_pipeline_mod.PostPipeline,
    /// The project shaders that see the whole picture, loaded on demand.
    screen_shaders: @import("screen_shader.zig").Cache = .{},
    /// The screen-space effects between the scene and the composite (SSAO;
    /// docs/RENDERING.md → "Screen-space effects"), made the first frame one
    /// is asked for — a renderer that never uses them compiles none of it.
    effects: ?post_effects_mod.PostEffects = null,
    /// Air that light shines through (`gpu/world_air.zig`), made the first
    /// frame an `Environment` asks for it.
    air: ?world_air.State = null,
    /// The clouds of the sky (`gpu/world_clouds.zig`), made the first frame a
    /// scene has any.
    clouds: ?world_clouds.State = null,
    /// The share of the sun's light that comes through this frame's clouds, on
    /// average over the land; 1 without any.
    sun_through: f32 = 1,
    /// Rain, snow and sand (`gpu/world_downfall.zig`), made the first frame any
    /// falls.
    downfall: ?world_downfall.State = null,
    /// Screen-space reflections (docs/RENDERING.md → "Screen-space
    /// reflections"), made the first frame that has any.
    reflections: ?post_reflections_mod.Reflections = null,
    /// Times every pass of a frame a host asked it to (docs/TESTING.md → "GPU
    /// time, pass by pass").
    frame_clock: passes.FrameClock = .{},
    /// Draws a window's frames as large as the GPU has time for, in a project
    /// or for a player that asks for a frame rate (docs/RENDERING.md → "Holding
    /// a frame rate"). The host turns it on; it is the renderer's own state,
    /// not the project's.
    frame_rate: FrameRate = .{},
    /// What the processor makes for a picture beside its models, for the host
    /// that gives it a clock (docs/TESTING.md → "Why is it slow?").
    work: picture_work.PictureWork = .{},
    /// Motion vectors (docs/RENDERING.md → "Screen-space effects" → "Motion
    /// vectors"): made the first frame motion blur (or TAA) asks for them.
    velocity: ?velocity_pass_mod.VelocityPass = null,
    /// The same as 1.0 drew them, for a project without a
    /// `rendering.resolution` block.
    mesh_velocity: ?mesh_velocity_mod.MeshVelocity = null,
    /// Where a layer without a surface (a spark, a sprite, glass) changed, for
    /// whatever keeps a history; made the first frame that has one.
    layer_change: ?layer_change_mod.LayerChange = null,
    /// This frame's see-through meshes that are not where they were on the last,
    /// on one that follows everything.
    moved_panes: std.ArrayList(moved_panes_mod.Pane) = .empty,
    /// What draws small particles onto the whole picture (docs/RENDERING.md →
    /// "Small particles"). Null until a frame drawn smaller has particles.
    small_particles: ?small_particles_mod.SmallParticles = null,
    /// Makes the scene's picture the size of the screen; made the first frame
    /// drawn at another (docs/RENDERING.md → "Render scale").
    upscaler: ?upscaler_mod.Upscaler = null,
    /// Rebuilds it from this frame and the ones before; made the first frame
    /// that asks for it (docs/RENDERING.md → "Render scale" → "Over time").
    temporal: ?temporal_upscaler_mod.TemporalUpscaler = null,
    /// `effects` at the screen's size, for motion blur over a rebuilt picture.
    shown_effects: ?post_effects_mod.PostEffects = null,
    /// The past of the other line of frames, the window's or the readbacks',
    /// and which this one is (`frame_past.zig`).
    past_aside: frame_past.FramePast = .{},
    /// Work of its last frame never reached the card (`frame_past.lost`).
    past_lacks: bool = false,
    past_of_readbacks: bool = false,
    /// Whether this frame records each instance's previous model matrix and
    /// draws motion vectors (`PostParams.wantsVelocity`).
    velocity_frame: bool = false,
    /// Whether they follow everything that moves (`velocity_pass.zig`), as in a
    /// project with render scale or scattered models, or use 1.0 motion vectors.
    follows_all: bool = false,
    /// One previous model matrix per entry of `instances`, in step with it,
    /// on velocity frames only.
    instance_previous: std.ArrayList(velocity_pass_mod.PreviousModel) = .empty,
    /// One per entry of `opaque_pending`, by its `order`.
    pending_previous: std.ArrayList(velocity_pass_mod.PreviousModel) = .empty,
    /// The poses, shapes and particles the last velocity frame drew.
    motion: world_motion.Motion = .{},
    /// Every entity's world matrix as the last velocity frame had it, and which
    /// ids there were; valid only for the very next frame of the same world
    /// (`previous_frame`, `previous_world`, and its `write_revision` then).
    previous_matrices: std.ArrayList(Mat) = .empty,
    previous_covered: std.ArrayList(bool) = .empty,
    /// Which of them it drew, on one that follows everything (`shown`).
    previous_shown: std.ArrayList(bool) = .empty,
    /// The `WorldMatrices.revision` they are of: the next frame copies only
    /// what moved after it.
    previous_moves: u64 = 0,
    previous_frame: u64 = 0,
    previous_world: u64 = 0,
    previous_revision: u64 = 0,
    /// `assets.generation` then: a file that landed since is drawn otherwise.
    previous_assets: u32 = 0,
    /// The size of the screen it was drawn for. On one of another shape every
    /// point was elsewhere, though nothing moved: the vectors that follow
    /// everything start over there, 1.0's do not.
    previous_screen: [2]u32 = @splat(0),
    /// Which ids this frame draws (`noteShown`); empty on one that keeps nothing.
    shown: std.ArrayList(bool) = .empty,
    /// The camera the last velocity frame was seen through (unjittered), and
    /// the same standing at the origin, for the sky.
    previous_view_proj: Mat = math.identity(),
    /// …in which shot of its films (`shotOf`).
    previous_shot: u64 = 0,
    previous_sky_proj: Mat = math.identity(),
    previous_eye: math.Vec = math.vec3_zero,
    /// Which sprites moved by themselves since that frame, and from where.
    sprite_motion: sprite_motion_mod.SpriteMotion = .{},
    /// The frames rendered for a viewer (not a probe's capture): what TAA's
    /// jitter and history and the motion vectors' history count by.
    view_frame: u64 = 0,
    /// One warning for an instance path that forgot its previous model.
    warned_previous_mismatch: bool = false,
    /// The editor's gizmo overlay:
    /// world-space lines and triangles drawn last, after post-processing and
    /// before the caller's HUD, depth-tested against the frame just rendered.
    overlay: overlay_pipeline_mod.OverlayPipeline,
    /// Every entity's world matrix for this frame (docs/RENDERING.md →
    /// "Hierarchy"). Refreshed once at the top of `render`; every collect loop
    /// reads it instead of the entity's own (local) `Transform`.
    world_matrices: world_matrices_mod.WorldMatrices,
    /// What the overlay pass draws this frame, or null — the shipped default.
    /// Only `editor/preview_pane.zig` ever sets it, so `zigame run`, `zigame
    /// screenshot` and the MCP screenshot tool render exactly as before: the
    /// pass is skipped entirely, no encoder, no submit.
    overlay_batch: ?*const overlay_pipeline_mod.Batch = null,
    /// The `Environment`'s GPU maps — the prefiltered sky, an HDRI background
    /// and the BRDF table — cached by the sky they were built from
    /// (docs/RENDERING.md → "Environment"). Nothing is built until a scene
    /// has an `Environment`.
    environment_maps: environment_maps_mod.EnvironmentMaps,
    /// Light that bounces (docs/RENDERING.md → "Bounced light").
    bounced: bounced_light.BouncedLight = .{},
    /// Make the next pictures by following light's paths (docs/RENDERING.md →
    /// "Path tracing"): seconds each, so only a still asks. Null draws as always.
    path_traced: ?@import("path_tracer.zig").Options = null,
    /// The shadow-casting sun's cascade settings for this frame, from its
    /// `Light` (`collectLights`; the defaults when no sun casts).
    frame_sun: shadow.SunSettings = .{},
    /// Whether what lets light through throws a shadow all the same, as in 1.0
    /// (`glass_lets_light_in` in project/behaviour.zig). Told by the world of each frame.
    glass_casts: bool = false,
    /// Whether a material's own shader is drawn on a `Terrain`, and on both sides
    /// where the material is `double_sided` (`shaders_on_every_surface` there).
    shades_all: bool = true,
    /// Whether the scene's first directional light is switched off
    /// (`collectLights`): the god rays are that sun's, so there are none.
    first_sun_dark: bool = false,
    /// Reflection probes (docs/RENDERING.md → "Reflection probes"): the
    /// prefilter shared by all, and each probe entity's capture.
    probe_prefilter: reflection_probes.Prefilter,
    probes: reflection_probes.Captures = .empty,
    /// A still picture's own, and whether this picture shows those
    /// (`shownCaptures`).
    still_probes: reflection_probes.Captures = .empty,
    still_probes_shown: bool = false,
    /// True while a probe's faces are being rendered: no post-processing, no
    /// overlay, no probe capture inside it, and every draw reflects the sky.
    capturing: bool = false,
    /// While `capturing`: the probe is a `realtime` one that has a picture already,
    /// so the lamps' shadows of the frame before do for this one.
    capturing_again: bool = false,
    /// The group 0 the draws being collected bind: the probe their entity
    /// stands in, or null for the scene's.
    draw_scene_group: ?wgpu.WGPUBindGroup = null,
    /// Where the entity stands whose draws are being collected, all of a
    /// model's parts alike; null: each draw by itself.
    surface_frame: ?Mat = null,
    /// What lies on it (docs/RENDERING.md → "Wear"), or null.
    surface_wear: ?*const components.SurfaceWear = null,
    /// Probe captures taken, ever (each is six renders + the prefilter).
    probe_captures_total: u32 = 0,
    /// Every `Terrain`'s mesh and every `Water`'s grid, by entity; pruned
    /// when the entity loses its component (docs/RENDERING.md → "Terrain and
    /// water").
    terrain_meshes: std.AutoHashMapUnmanaged(Entity, TerrainMesh) = .empty,
    /// The tiles of every `Terrain` on a height map (docs/RENDERING.md →
    /// "Height maps").
    height_terrains: height_terrain.Field = .{},
    /// The ground materials of every height-mapped `Terrain` with
    /// `TerrainMaterials`, by entity (docs/RENDERING.md → "Ground materials"),
    /// each where its draws can point at it; pruned when not drawn.
    grounds: std.AutoHashMapUnmanaged(Entity, *height_ground.Ground) = .empty,
    /// What the volumes set into them are drawn with, this frame.
    window_looks: height_window.Looks = .empty,
    /// What grows on them (docs/RENDERING.md → "What grows on the ground").
    height_scatter: height_scatter.Cache = .{},
    /// **The procedural worlds' chunks** (docs/PROCGEN.md → "Drawing"): the
    /// Session's registry, set by the host; null draws none, so a host that
    /// never heard of planets renders exactly as before.
    chunk_source: ?*planet.Registry = null,
    /// **This frame, drawn between the last two fixed steps**
    /// (docs/RENDERING.md -> "Smooth motion"): a window host sets it for its
    /// live frame — the editor's preview, `zigame run`, a packaged game — and
    /// clears it after (`Session.presentation`). Null — every screenshot,
    /// `probe_pixels`, golden, capture and bench — draws the world exactly as
    /// the last step left it, so a picture never depends on when it was taken.
    presentation: ?smooth_motion.Presentation = null,
    /// Build everything the camera wants before drawing (a headless
    /// screenshot is complete); the editor streams per frame and leaves it off.
    chunk_stream_on_render: bool = false,
    /// Every chunk part on the GPU, by entity, chunk and part; pruned when
    /// not drawn this frame.
    chunk_buffers: std.AutoHashMapUnmanaged(ChunkBufferKey, ChunkBuffer) = .empty,
    /// Chunk parts uploaded, ever — what a test reads to see an unchanged
    /// planet upload nothing.
    chunk_uploads_total: u32 = 0,
    /// Chunk parts let go of, ever.
    chunk_drops_total: u32 = 0,
    /// **The atmosphere sky's frame for this render** (docs/RENDERING.md →
    /// "Atmosphere"): the camera over the scene's first planet and the sun,
    /// or null when the scene's sky is not `atmosphere`. Worked out from the
    /// world at the top of every render, never kept between them.
    atmosphere_frame: ?atmosphere.Frame = null,
    /// Where the sun stands for this render's lamps, in a world with a
    /// `NightLight` (`world_lighting.nightLevel`).
    day: ?@import("../environment/daylight.zig").Day = null,
    /// The full sky of this render, when `Environment.atmosphere_model` asks
    /// for it, and the tables it walks (docs/RENDERING.md → "The full sky").
    full_sky: ?sky_model.Sky = null,
    /// Where the full sky's sun stood in the frame before, and whether it is
    /// somewhere else altogether in this one (`world_air.noteSun`).
    sun_before: ?[3]f32 = null,
    sun_jumped: bool = false,
    /// Which of the host's views the next render draws, for the air's history:
    /// a host that draws two through one renderer names the second. Never told
    /// by the texture, which a window's swapchain hands out anew each frame.
    /// Only the air has a history for each: two live views drawn in turns share
    /// one set of light probes and spoil each other's bounced light. Give each
    /// a renderer of its own.
    air_view: u32 = 0,
    sky_tables: ?*sky_model.Tables = null,
    water_meshes: std.AutoHashMapUnmanaged(Entity, WaterMesh) = .empty,
    /// This frame's water one sees into (`world_water.zig`).
    looks: world_water.Looks = .{},
    /// The files the project's own waters are drawn by (`water_shader.zig`).
    water_shaders: water_shader.Files = .{},
    cloth_meshes: std.AutoHashMapUnmanaged(Entity, ClothMesh) = .empty,
    /// Reusable scratch buffer for `smooth_motion` sub-frame cloth interpolation.
    cloth_interp_scratch: std.ArrayList(mesh_mod.Vertex) = .empty,
    /// The `time` this frame renders at (the scene clock the water rolls with).
    frame_time: f32 = 0,
    fur_sample: f32 = 0,
    /// Quality for this draw only. A probe or readback has its own settings.
    picture_quality: rendering_settings.Resolution.Quality = .project,
    fur_view: @import("detail_choice.zig").View = .{},
    /// What whoever looks at this frame's world has asked of its picture.
    viewer: Viewer = .{},
    /// Terrain meshes built from scratch, ever (docs/RENDERING.md →
    /// "Terrain and water") — what a test reads to see an unchanged terrain
    /// is not rebuilt.
    terrain_builds_total: u32 = 0,
    /// The heaviest mesh of the last `collectInstances` (`frameStats`).
    heaviest_entity: ?Entity = null,
    heaviest_triangles: u64 = 0,
    /// Frustum culling (docs/RENDERING.md → "Culling"): on by default. Off,
    /// every instance is drawn as before culling existed — what the tests
    /// compare a culled frame against, pixel for pixel.
    culling_enabled: bool = true,
    /// What culling skipped in the last `render` (`frameStats().culled`).
    cull_stats: culling.Stats = .{},
    /// This frame's view volume, and what receives a shadow in it; null view
    /// (culling off, or outside `render`) draws everything.
    cull_view: ?culling.Frustum = null,
    /// What a world position is multiplied by for its depth along the view
    /// (the w of its clip position): what opaque draws are ordered by.
    /// The same for every position under an orthographic camera.
    view_depth: [4]f32 = .{ 0, 0, 0, 1 },
    /// How much a metre upwards on the screen adds to the y of a clip position:
    /// what a width in pixels is in the world is worked out with it.
    view_up: f32 = 0,
    cull_reach: culling.ShadowReach = .{},
    /// Occlusion culling's buffer (docs/RENDERING.md → "Occlusion culling"),
    /// allocated the first frame a scene has an `Occluder`; `occlusion_active`
    /// says whether this frame filled it.
    occlusion: ?*occlusion_mod.Buffer = null,
    occlusion_active: bool = false,
    /// Made the first time a scene asks for contact shadows.
    contact_pass: ?shadow_contact.ContactPass = null,
    /// The soft shade where things touch, of the light that has bounced; null until a
    /// picture has such light.
    light_picture: ?light_picture.LightPicture = null,
    /// Whose each of the frame's lights is, in their order. In the frame's arena.
    light_entities: []const Entity = &.{},
    lamp_numbers: LampNumbers = .{},
    /// What `cull_reach` lists: the sun, and the spot and point lights with a map
    /// (`shadow_atlas.Atlas` has room for its own). The last is the map from
    /// above (`world_downfall.zig`).
    cull_lights: [1 + constants.MAX_SPOT_SHADOWS + constants.MAX_SHADOW_CASTING_LIGHTS + 1]culling.ShadowLight = undefined,
    /// What the maps of the sun and the spots hold.
    cull_volumes: [constants.MAX_SUN_CASCADES + constants.MAX_SPOT_SHADOWS]culling.Frustum = undefined,
    /// Each primitive's box in its own frame, measured when it is built.
    mesh_bounds: [primitive_count]?culling.Box = @splat(null),
    /// Each glTF primitive's box in its own frame (before its node
    /// transform), by the primitive's address, measured on first use; emptied
    /// whenever `AssetCache.generation` moves (a reload frees the old models,
    /// and a new one could land at a freed address).
    primitive_bounds: std.AutoHashMapUnmanaged(usize, ?culling.Box) = .empty,
    primitive_bounds_generation: u32 = 0,
    /// Phase 22 (docs/RENDERING.md → "Toon shading"): this frame's styles,
    /// entry 0 the PBR one, deduplicated by their bytes (`style_lookup`) so a
    /// hundred crates in one toon material are one entry.
    styles: std.ArrayList(gpu_types.StyleParams) = .empty,
    style_lookup: std.AutoHashMapUnmanaged(u64, u32) = .empty,
    /// This frame's surfaces with layers (docs/RENDERING.md → "Surface
    /// layers"), kept as the styles are: entry 0 the plain one, each set of
    /// numbers once. Empty until a surface wears one.
    layer_params: std.ArrayList(layered_pipeline.LayerParams) = .empty,
    layer_lookup: std.AutoHashMapUnmanaged(u64, u32) = .empty,
    /// This frame's surfaces with depth, kept the same way.
    surfaces: world_surface.FrameSurfaces = .{},
    /// Whether this frame draws glass.
    sees_through: bool = false,
    /// One warning when a frame styles more surfaces than the buffer was
    /// reserved for (the extra ones draw PBR).
    warned_style_overflow: bool = false,
    /// This frame's outline hulls (docs/RENDERING.md → "Outlines"), drawn in
    /// their own pass after the opaque one.
    outline_draws: std.ArrayList(forward.DrawCommand) = .empty,
    fur_cache: @import("fur_maps.zig").Cache = .{},
    fur_draws: std.ArrayList(forward.DrawCommand) = .empty,
    /// Custom materials by shader path (docs/RENDERING.md → "Custom materials").
    custom_pipelines: std.StringHashMapUnmanaged(*CustomEntry) = .empty,
    /// Shader files that failed, ever (the number a test reads).
    custom_failures: u32 = 0,
    /// A shader is with a browser that has not said yet whether it compiles
    /// (`takeShaderAnswers`).
    shaders_waiting: bool = false,
    /// A browser has answered for a shader since the probes took their pictures.
    probes_owed: bool = false,
    /// For a test, a browser that has not answered: while this is on, what the
    /// compiler has said of a shader is not heard.
    shaders_unheard: bool = false,
    /// The wgpu instance, when the host has one (`setInstance`): a wgpu-native
    /// that did not answer at once about a custom shader is asked again by it.
    instance: ?wgpu.WGPUInstance = null,
    /// The active camera's LUT (docs/RENDERING.md → "Stylized post").
    lut: ?LutEntry = null,
    /// **Crowds, drawn from the GPU** (docs/SCALE.md → "Drawing"): every
    /// crowd's rows, its cull pass and its indirect draws.
    crowd_draw: crowd_draw_mod.CrowdDraw,
    /// This frame's view for the crowds' cull passes (`render` sets it).
    crowd_cull: crowd_draw_mod.Cull = .{},
    /// Whether this frame's target is the HDR intermediate.
    crowd_hdr: bool = false,
    /// On: crowds are drawn GPU-driven. Off: part 1's path — every row walked
    /// on the CPU into one instanced draw — which the GPU path's pixel tests
    /// are measured against (`crowd/render_tests.zig`).
    crowd_gpu_driven: bool = true,
    /// On: a sun cascade lists only the crowd casters whose shadow can land
    /// on a receiver that samples it (`crowd_draw.cascadeSlabs`). Off: every
    /// caster in the cascade's light volume — the reference.
    crowd_cascade_slices: bool = true,
    /// On: the crowds' cull passes leave out every instance this frame's
    /// occluders hide (`hiding`'s pyramid; docs/SCALE.md → "Occlusion"). Off:
    /// the camera's frustum alone — the reference its pixel tests compare
    /// against.
    crowd_hiz: bool = true,
    /// The lowest point of every shadow receiver collected so far this frame
    /// (`noteReceiver`): what the crowds' cascade test lets a shadow travel to.
    receiver_floor: f32 = 0,
    /// **The occluder fade** (docs/RENDERING.md → "Fading what is in the
    /// way"): every mesh's eased fade by entity id, moved by the scene clock
    /// each frame the game camera draws. Never read from a readback.
    fades: occluder_fade.Fades = .{},
    /// This frame's share of each entity's pixels the fade removes, by id;
    /// empty when nothing fades this frame (another camera drawing, a probe's
    /// capture, no `FollowCamera` asking).
    fade_shares: std.ArrayList(f32) = .empty,
    /// How many meshes this frame faded (`frameStats().faded`).
    faded_count: u32 = 0,
    /// **True while a readback renders** — a screenshot, `probe_pixels`, a
    /// golden (`headless.renderWithScreens` sets it): every fade shows where
    /// it is going, never halfway, and the eased table is left as it was. A
    /// picture never depends on how long ago the camera moved.
    readback: bool = false,
    /// Successive samples of one still share their instant and their history.
    sampling_photo: bool = false,
    /// **The assets are another renderer's**, lent for this picture (`model_views.zig`).
    /// That one says how much memory their textures may take, takes what was loaded and
    /// counts the frames by it. A picture over its window waits for none of their levels.
    borrows: bool = false,
    /// The scene's `Environment` lights it and is not drawn behind it: a picture with
    /// nothing round what is in it (`model_views.zig`).
    hide_sky: bool = false,
    /// With `readback`: whether this picture is the next of a film, and goes on
    /// from the one before it (`Session.picture`). Any other stands alone: with a
    /// `rendering.resolution` block it has no past at all, so two screenshots of
    /// one moment are the same picture, whatever was drawn before either
    /// (docs/RENDERING.md → "Render scale").
    film: bool = false,
    /// With `film`: which one (`Session.film`), so that the light of the last film
    /// is not that of the next one's first picture.
    film_number: u64 = 0,
    /// **True while a picture is drawn to be measured** (`measured_frame.zig`),
    /// at another size than a window that goes on through this renderer, from
    /// another camera, or of another game. It goes on from the measured one
    /// before it, so it costs what a window's does, and the window's own past
    /// is left as it is (`frame_past.zig`), and so is its bounced light.
    measured: bool = false,
    /// How large the last frame was drawn and shown. A probe's faces are none.
    frame_size: FrameSize = .native(1, 1),
    /// Detail levels (docs/ASSETS.md → "Detail levels"): which one each mesh
    /// shows. Off until a host that draws live asks (`setAssetUse`).
    detail: world_detail.Detail = .{},
    /// This frame's camera, for what each draw needs of its textures.
    texture_view: texture_need.View = .{},
    /// A view of what the picture costs, in its place (docs/RENDERING.md →
    /// "Views of what a picture costs"). None, and nothing kept, until asked.
    views: frame_views.Views = .{},

    /// Create the pipeline (depth-sized to a placeholder; `render` resizes it).
    /// Call `setAssetRoot` before rendering scenes that reference `assets/`.
    pub fn init(allocator: std.mem.Allocator, device: wgpu.WGPUDevice, queue: wgpu.WGPUQueue) WorldRenderer {
        const began = pipeline_share.now(device);
        var pipeline = forward.ForwardPipeline.init(device, queue, target_format, post_pipeline_mod.hdr_format, 16, 16, .{ .clear_color = clear_color });
        const instance_buffer = pipeline.createInstanceBuffer(initial_instance_capacity);
        const builder = scene_mod.Scene.init(allocator);
        const particle_pipeline = particle_pipeline_mod.ParticlePipeline.init(
            device,
            queue,
            target_format,
            post_pipeline_mod.hdr_format,
            pipeline.scene_bind_group_layout,
            pipeline.material_bind_group_layout,
        );
        const particle_instance_buffer = particle_pipeline.createInstanceBuffer(initial_instance_capacity);
        const strip_buffer = particle_pipeline.createStripBuffer(initial_strip_capacity);
        const sprite_pipeline = sprite_pipeline_mod.SpritePipeline.init(
            device,
            queue,
            target_format,
            post_pipeline_mod.hdr_format,
            pipeline.scene_bind_group_layout,
            pipeline.material_bind_group_layout,
        );
        const sprite_instance_buffer = sprite_pipeline.createInstanceBuffer(initial_instance_capacity);
        const decal_pipeline = decal_pipeline_mod.DecalPipeline.init(
            device,
            queue,
            target_format,
            post_pipeline_mod.hdr_format,
            pipeline.scene_bind_group_layout,
            pipeline.material_bind_group_layout,
        );
        const post = post_pipeline_mod.PostPipeline.init(device, queue, target_format);
        const overlay = overlay_pipeline_mod.OverlayPipeline.init(device, queue, target_format);
        return .{
            .allocator = allocator,
            .device = device,
            .queue = queue,
            .pipeline = pipeline,
            .assets = asset_cache.AssetCache.init(allocator, device, queue, pipeline.materialContext()),
            .instance_buffer = instance_buffer,
            .instance_capacity = initial_instance_capacity,
            .frame_arena = std.heap.ArenaAllocator.init(allocator),
            .builder = builder,
            .particle_pipeline = particle_pipeline,
            .particle_instance_buffer = particle_instance_buffer,
            .particle_instance_capacity = initial_instance_capacity,
            .strip_buffer = strip_buffer,
            .strip_capacity = initial_strip_capacity,
            .gpu_particles = gpu_particles_mod.GpuParticles.init(allocator, device, queue),
            .effect_draw = world_effects.WorldEffects.init(allocator, device, queue),
            .sprite_pipeline = sprite_pipeline,
            .sprite_instance_buffer = sprite_instance_buffer,
            .sprite_instance_capacity = initial_instance_capacity,
            .decal_pipeline = decal_pipeline,
            .probe_prefilter = reflection_probes.Prefilter.init(device, queue),
            .post = post,
            .overlay = overlay,
            .world_matrices = world_matrices_mod.WorldMatrices.init(allocator),
            .environment_maps = environment_maps_mod.EnvironmentMaps.init(allocator, device, queue),
            .crowd_draw = crowd_draw_mod.CrowdDraw.init(allocator, device, queue),
            .hiding = .init(device, queue),
            .bounced = .{ .behind = .{ .since = began, .kept = pipeline_share.isKept(device) } },
        };
    }

    pub fn deinit(self: *WorldRenderer) void {
        // Its threads read what is released below, and make what is lent to them.
        self.bounced.behind.deinit(self);
        self.pipeline.builder.deinit();
        self.lamp_numbers.deinit(self.allocator);
        self.frame_clock.deinit();
        self.assets.deinit();
        for (&self.meshes) |*slot| {
            if (slot.*) |*mesh| mesh.deinit();
            slot.* = null;
        }
        wgpu.wgpuBufferRelease(self.instance_buffer);
        self.instances.deinit(self.allocator);
        self.draws.deinit(self.allocator);
        self.translucent.deinit(self.allocator);
        self.translucent_order.deinit(self.allocator);
        self.opaque_pending.deinit(self.allocator);
        self.kept.deinit(self.allocator);
        self.shadow_maps.deinit(self.allocator);
        self.hiding.deinit();
        self.translucent_item_draw.deinit(self.allocator);
        self.particle_depths.deinit(self.allocator);
        self.primitive_bounds.deinit(self.allocator);
        if (self.occlusion) |buffer| self.allocator.destroy(buffer);
        self.dropTerrainAndWater();
        self.dropCloths();
        self.dropChunkBuffers();
        self.chunk_buffers.deinit(self.allocator);
        reflection_probes.dropCaptures(&self.probes, self.allocator);
        reflection_probes.dropCaptures(&self.still_probes, self.allocator);
        self.probe_prefilter.deinit();
        self.terrain_meshes.deinit(self.allocator);
        self.water_meshes.deinit(self.allocator);
        self.looks.deinit(self.allocator);
        self.cloth_meshes.deinit(self.allocator);
        self.cloth_interp_scratch.deinit(self.allocator);
        self.joint_uploads.deinit(self.allocator);
        self.pose_cache.deinit(self.allocator);
        self.skins_over_cap.deinit(self.allocator);
        world_skinning.dropMorphBuffers(self, self.allocator);
        self.morph_buffers.deinit(self.allocator);
        self.morphs.deinit(self.allocator);
        self.detail.choices.deinit(self.allocator);
        self.views.deinit(self.allocator);
        self.particle_instances.deinit(self.allocator);
        self.particle_draws.deinit(self.allocator);
        wgpu.wgpuBufferRelease(self.particle_instance_buffer);
        self.strip_vertices.deinit(self.allocator);
        wgpu.wgpuBufferRelease(self.strip_buffer);
        self.gpu_particles.deinit();
        self.effect_draw.deinit();
        self.particle_pipeline.deinit();
        self.sprite_instances.deinit(self.allocator);
        self.sprite_draws.deinit(self.allocator);
        self.dropTilemapBuilds();
        self.tilemap_builds.deinit(self.allocator);
        self.dropTilemapStreams();
        self.tilemap_streams.deinit(self.allocator);
        wgpu.wgpuBufferRelease(self.sprite_instance_buffer);
        self.sprite_pipeline.deinit();
        self.decal_instances.deinit(self.allocator);
        self.decal_draws.deinit(self.allocator);
        self.decal_plan.deinit(self.allocator);
        self.decal_marks.deinit(self.allocator);
        if (self.decal_surface) |*surface| surface.deinit();
        self.decal_pipeline.deinit();
        self.post.deinit();
        if (self.effects) |*effects| effects.deinit();
        if (self.air) |*air| air.deinit();
        if (self.clouds) |*clouds| clouds.deinit();
        if (self.downfall) |*downfall| downfall.deinit(self.allocator);
        if (self.reflections) |*reflections| reflections.deinit();
        if (self.velocity) |*pass| pass.deinit();
        if (self.mesh_velocity) |*pass| pass.deinit();
        if (self.layer_change) |*marks| marks.deinit();
        self.moved_panes.deinit(self.allocator);
        if (self.small_particles) |*small| small.deinit();
        if (self.upscaler) |*upscaler| upscaler.deinit();
        if (self.temporal) |*temporal| temporal.deinit();
        if (self.shown_effects) |*effects| effects.deinit();
        self.past_aside.deinit(self.allocator);
        self.motion.deinit(self.allocator);
        self.instance_previous.deinit(self.allocator);
        self.pending_previous.deinit(self.allocator);
        self.previous_matrices.deinit(self.allocator);
        self.previous_covered.deinit(self.allocator);
        self.previous_shown.deinit(self.allocator);
        self.shown.deinit(self.allocator);
        self.sprite_motion.deinit(self.allocator);
        self.overlay.deinit();
        self.environment_maps.deinit();
        if (self.sky_tables) |tables| self.allocator.destroy(tables);
        self.bounced.deinit();
        self.styles.deinit(self.allocator);
        self.style_lookup.deinit(self.allocator);
        self.layer_params.deinit(self.allocator);
        self.layer_lookup.deinit(self.allocator);
        self.surfaces.deinit(self.allocator);
        self.outline_draws.deinit(self.allocator);
        self.fur_draws.deinit(self.allocator);
        self.fur_cache.deinit(self.allocator);
        self.dropCustomPipelines();
        self.custom_pipelines.deinit(self.allocator);
        self.dropLut();
        self.crowd_draw.deinit();
        self.fades.deinit(self.allocator);
        self.fade_shares.deinit(self.allocator);
        self.pipeline.deinit();
        self.builder.deinit();
        self.world_matrices.deinit();
        self.frame_arena.deinit();
        if (self.contact_pass) |*pass| pass.deinit();
        if (self.light_picture) |*picture| picture.deinit();
    }

    /// The wgpu instance this renderer's device belongs to, so that what the
    /// compiler says of a custom shader can be polled for (`ShaderAnswer`). A
    /// browser has nothing to poll: it answers in its own time.
    pub fn setInstance(self: *WorldRenderer, instance: wgpu.WGPUInstance) void {
        self.instance = instance;
    }

    pub fn dropCustomPipelines(self: *WorldRenderer) void {
        self.screen_shaders.deinit(self.allocator);
        self.water_shaders.deinit(self.allocator);
        var entries = self.custom_pipelines.valueIterator();
        while (entries.next()) |entry| {
            entry.*.deinit(self.allocator);
            self.allocator.destroy(entry.*);
        }
        self.custom_pipelines.clearRetainingCapacity();
    }

    pub fn dropLut(self: *WorldRenderer) void {
        if (self.lut) |*entry| entry.deinit(self.allocator);
        self.lut = null;
    }

    /// The project whose `assets/` the scene refers to (absolute root). Drops
    /// every cached asset.
    pub fn setAssetRoot(self: *WorldRenderer, root: []const u8) void {
        self.fur_cache.deinit(self.allocator);
        self.assets.setRoot(root) catch |err| log.err("asset root not set ({s}); assets will not load", .{@errorName(err)});
        // Shaders and LUTs are read from the root too.
        self.forgetKept();
        self.dropCustomPipelines();
        self.dropLut();
        // An HDRI path now names a file in another project.
        self.environment_maps.forget();
    }

    /// Load assets in the background from now on (the editor's preview and
    /// `zigame run`'s window), or synchronously again — the default, and what
    /// every readback uses for its render (docs/ASSETS.md → "Loading in the
    /// background").
    pub fn setAssetLoading(self: *WorldRenderer, loading: asset_cache.Loading) void {
        self.assets.setLoading(loading);
    }

    /// A model file is being made: draw a plain box in its place until `invalidateAsset`.
    pub fn expectAsset(self: *WorldRenderer, path: []const u8, box: gltf.Bounds) void {
        self.assets.expect(path, box);
    }

    /// A file under `assets/` changed on disk: forget it so the next frame reloads it.
    pub fn invalidateAsset(self: *WorldRenderer, path: []const u8) void {
        self.fur_cache.invalidate(path);
        self.assets.invalidate(path);
        // The HDRI an `Environment` is lit by is an asset too.
        self.environment_maps.invalidate(path);
        self.effect_draw.pictures.fileChanged(path);
        // A custom material's shader and a LUT are read by this renderer
        // itself: a changed file is recompiled or reloaded on the next frame.
        var buffer: [asset_path.max_path_len]u8 = undefined;
        const key = asset_path.normalize(&buffer, path) orelse return;
        self.screen_shaders.invalidate(self.allocator, key);
        self.water_shaders.invalidate(self.allocator, key);
        if (self.custom_pipelines.fetchRemove(key)) |removed| {
            self.forgetKept();
            removed.value.forget();
            removed.value.deinit(self.allocator);
            self.allocator.destroy(removed.value);
        }
        if (self.lut) |entry| {
            if (std.mem.eql(u8, entry.path, key)) self.dropLut();
        }
    }

    /// **What the last `render` drew** — read after it returns, before the
    /// next one clears the lists it counts.
    /// **What the renderer holds on the GPU**: every texture in the asset
    /// cache (colour and linear, and the ones inside glTF models), mips
    /// included, and every vertex and index buffer — the primitives it built
    /// and every model's. Summed only when the cache has changed since the
    /// last call (a load, an invalidation, a new primitive), so asking every
    /// frame costs a comparison.
    pub fn gpuMemory(self: *WorldRenderer) struct { textures: u64, meshes: u64 } {
        var built: u64 = 0;
        for (self.meshes) |slot| {
            if (slot != null) built += 1;
        }
        const key = [4]u64{ self.assets.loads, self.assets.generation, built, self.assets.views_changed };
        if (!std.mem.eql(u64, &key, &self.gpu_memory.key)) {
            var sum: GpuMemory = .{ .key = key };
            for (self.assets.textureMaps()) |map| {
                var entries = map.valueIterator();
                while (entries.next()) |entry| {
                    if (entry.*) |texture| sum.textures += texture.byteCount();
                }
            }
            var models = self.assets.meshes.valueIterator();
            while (models.next()) |entry| {
                const model = entry.* orelse continue;
                for (model.buffers) |*buffer| sum.meshes += meshBytes(buffer);
                for (model.textures) |*slot| {
                    if (slot.*) |*texture| sum.textures += texture.byteCount();
                }
                for (model.layers) |*slot| if (slot.*) |*layers| {
                    for ([_]*const ?texture_mod.Texture{ &layers.colors, &layers.numbers }) |array| {
                        if (array.*) |*texture| sum.textures += texture.byteCount();
                    }
                };
            }
            for (&self.meshes) |*slot| {
                if (slot.*) |*mesh| sum.meshes += meshBytes(mesh);
            }
            self.gpu_memory = sum;
        }
        return .{ .textures = self.gpu_memory.textures + self.fur_cache.texture_bytes, .meshes = self.gpu_memory.meshes + self.fur_cache.edge_bytes };
    }

    pub fn frameStats(self: *const WorldRenderer) FrameStats {
        var triangles: u64 = 0;
        var instances: u64 = 0;
        var mesh_draws: usize = 0;
        for (self.draws.items) |draw| {
            // A shadow-only caster is not in the picture (docs/RENDERING.md
            // → "Culling"): the main pass never issues it.
            if (draw.shadow_only) continue;
            const corners: u64 = if (draw.index_buffer != null) draw.index_count else draw.vertex_count;
            triangles += corners / 3 * @max(draw.instance_count, 1);
            instances += draw.instance_count;
            mesh_draws += 1;
        }
        const commands = mesh_draws + self.sprite_draws.items.len + self.particle_draws.items.len + self.decal_draws.items.len + self.outline_draws.items.len;
        return .{
            .draw_calls = @intCast(@min(commands, std.math.maxInt(u32))),
            .triangles = triangles,
            .instances = instances,
            .hidden = self.hiding.hidden,
            .culled = self.cull_stats,
            .heaviest_entity = self.heaviest_entity,
            .heaviest_triangles = self.heaviest_triangles,
            // The sum as of the last render (`render` refreshes it).
            .texture_bytes = self.gpu_memory.textures + self.fur_cache.texture_bytes,
            .mesh_bytes = self.gpu_memory.meshes + self.fur_cache.edge_bytes,
            .textures = self.assets.textureUse(self.gpu_memory.textures),
            .crowd = self.crowd_draw.totals(),
            .faded = self.faded_count,
        };
    }

    /// **Build now what the renderer otherwise builds on first use**: the
    /// skinned and HDR pipelines and FXAA (docs/RENDERING.md -> "Smooth
    /// motion" -> "Spikes"). The native window hosts — the editor and the
    /// game window — call it once before their first frame, so a skinned
    /// mesh or post-processing that first appears mid-game costs no frame;
    /// the browser game never does (its start-up waits on every compile).
    pub fn warmUp(self: *WorldRenderer) void {
        self.pipeline.warmUp();
        self.post.warmUp();
        world_downfall.warmUp(self);
    }

    /// `warmUp` for a host that has its first scene: one with a `Weather`, or a
    /// sun that has a size, is drawn by other pipelines, built in the place of those it never asks for.
    pub fn warmUpFor(self: *WorldRenderer, world: *const World, settings: rendering_settings.Settings) void {
        self.assets.prepare.scatter = @import("model_scatter.zig").inScene(world);
        self.follows_all = settings.resolution != null or self.assets.prepare.scatter;
        world_downfall.choose(self, world, components.environment_mod.active(world) != null, settings);
        const sun = world_lighting.castingSun(world);
        const has_size = sun.penumbraPerMetre() > 0;
        self.pipeline.soft_sun = has_size and !self.frame_rate.levelOf(settings).hardSun();
        if (has_size) _ = self.pipeline.sun_blocks.warmUp(sun.sunMeets(world_lighting.sunMapSize(world)));
        self.warmUp();
    }

    /// Whether this render gets a path-traced picture ready and shows nothing
    /// (`path_tracer.Part.start`): what only its look needs is left out.
    pub fn startsPaths(self: *const WorldRenderer) bool {
        return if (self.path_traced) |options| options.part == .start else false;
    }

    /// Render `world` from `camera` into `target`. `time` is the scene's simulated
    /// seconds (shader animation).
    pub fn render(self: *WorldRenderer, world: *const World, camera: Camera, target: *const ColorTarget, time: f32) !void {
        return self.renderWithSettings(world, camera, target, time, .{});
    }

    /// Dropped work whose place in a frame is empty though the frame before had something
    /// there. Effects that have been left out for want of room are not among it.
    fn missingWork(self: *const WorldRenderer) u32 {
        return gpu_errors.unmadeSubmits() -% self.effect_draw.left_out;
    }

    /// Render with this project's fallback; settings belong to this call so a
    /// screenshot of another session cannot change the next preview frame.
    pub fn renderWithSettings(self: *WorldRenderer, world: *const World, camera: Camera, target: *const ColorTarget, time: f32, asked: rendering_settings.Settings) !void {
        if (builtin.is_test and !software_surface.fits(self.pipeline.begun_on)) return error.BegunOnAnotherDriver;
        // Every host's render goes through here: one Tracy zone covers them
        // all (`util/trace.zig`; nothing at all without `-Dtracy=true`).
        const zone = trace.zone(@src(), "render");
        defer zone.end();
        // A window that holds a frame rate chooses this frame's scale itself.
        var settings = self.frame_rate.begin(self, world, target.width, target.height, asked);
        defer self.frame_rate.end(self);
        // The level says what a window spares. A path-traced picture spares nothing.
        const quality: rendering_settings.Resolution.Quality = if (self.path_traced != null) .project else if (settings.resolution) |resolution| resolution.quality else .project;
        if (quality == .minimum) settings.resolution.?.upscaler = .spatial;
        // **A project without a `rendering.resolution` block is drawn as 1.0
        // drew it, to the byte**: one line of frames for the window and the
        // pictures asked for, and motion vectors for whole meshes alone
        // (docs/RENDERING.md → "Motion vectors"). No 1.0 game scatters models,
        // and a scene that does takes the main pass's depth and motion for what
        // moved in it alone.
        self.assets.prepare.scatter = @import("model_scatter.zig").inScene(world);
        const follows_all = settings.resolution != null or self.assets.prepare.scatter;
        self.follows_all = follows_all;
        // Only the resolution setting asks for independent stills. Taking
        // camera motion from depth for scatter must not turn off TAA between
        // successive screenshots in a project without that setting.
        const alone = settings.resolution != null and self.readback and !self.film;
        const other_line = !self.capturing and frame_past.choose(self, follows_all and (self.readback or self.measured));
        if ((alone or self.past_lacks) and !self.capturing) frame_past.startAfresh(self);
        const missing = self.missingWork();
        defer if (!self.capturing and self.missingWork() != missing) frame_past.lost(self);
        // Before anything is drawn, the probes' pictures too.
        if (!self.capturing) self.takeShaderAnswers();
        if (!self.capturing) self.bounced.open(&self.pipeline, .of(self), camera.position(), shadow.viewForward(camera.viewMatrix()));
        // Reflection probes that need a capture take it first, each by six
        // renders of this same world (docs/RENDERING.md → "Reflection probes").
        if (!self.capturing) {
            world_air.noteSun(self, world);
            // A live window goes on while a pipeline is made, and so does a
            // picture that is timed in its place; one that is read back loads
            // nothing beside it, and waits for this too.
            self.pipeline.builder.begin(self.allocator, self.assets.loading == .background or (self.work.clock != null and !self.readback));
            lit_ahead.begin(&self.pipeline);
            self.pipeline.watched = lit_ahead.possible and self.assets.loading == .background and !self.measured and !self.readback;
            self.pipeline.measured = self.measured;
            self.pipeline.surfaced.waits = self.pipeline.sparing and !self.measured;
            // Paths go to what is around by themselves.
            if (!self.startsPaths()) try self.captureProbes(world, time, settings);
        }
        defer if (!self.capturing) {
            lit_ahead.end(&self.pipeline, self.pipeline.watched, self.assets.root);
            light_behind.end(self);
            self.pipeline.new_scene = false;
        };
        self.picture_quality = quality;
        // The scene and its effects are drawn at `size.width` by `height`, the
        // rest at the target's own size (docs/RENDERING.md → "Render scale"). A
        // path-traced picture has every pixel: each gets paths of its own.
        const size: FrameSize = if (self.capturing or self.path_traced != null) .native(target.width, target.height) else .of(settings.resolution, target.width, target.height);
        if (size.width != self.pipeline.width or size.height != self.pipeline.height) {
            self.pipeline.resize(size.width, size.height);
        }
        if (!self.capturing) self.frame_size = size;
        // A picture rebuilt over time is one of its own even at the screen's
        // size; one drawn at another size always is.
        const rebuilds = !self.capturing and !alone and settings.resolution != null and size.rebuilt(settings.resolution, world_sprites.isFlat(world, camera.projectionMatrix(size.aspect())));
        const apart = rebuilds or size.resized();
        if (apart and self.upscaler == null) self.upscaler = .init(self.device, self.queue, self.pipeline.surface_format);
        if (rebuilds and self.temporal == null) self.temporal = .init(self.device, self.queue, self.pipeline.surface_format);
        // What a window rebuilt so far is large, and no use to one that rebuilds
        // no more. Nor are the upscaler's pictures to one drawn at its own size; a
        // picture somebody asked for leaves them to the window's next frame.
        if (!self.capturing) {
            if (!rebuilds) if (self.temporal) |*temporal| temporal.forget();
            if (!apart and !self.past_of_readbacks) if (self.upscaler) |*upscaler| upscaler.dropSurfaces();
        }
        _ = self.frame_arena.reset(.retain_capacity);
        const arena = self.frame_arena.allocator();
        self.frame_index +%= 1;
        // The frames a viewer sees, which TAA's jitter and history and the
        // motion vectors count; a reflection probe's capture renders are not
        // among them (they also move `frame_index`).
        if (!self.capturing) self.view_frame +%= 1;
        self.frame_time = time;
        if (!self.borrows) self.assets.setTextureRules(.of(settings.textures));
        self.viewer = world.viewer;
        // Whatever the background loader finished since the last frame is
        // uploaded now, on this thread, before anything is looked up. The
        // sky's maps (their build has a worker of its own) are only taken
        // here: `environment_maps.prepare` uploads them right before the bind
        // below, since the pipeline names the old ones until then.
        const bringing = self.work.begin(self.assets.isBringing());
        // Once a frame, however many sides of a probe are drawn before it and
        // 3D models of the screens after it: the stream counts frames by it.
        if (!self.capturing and !self.borrows) self.assets.pump();
        if (self.assets.loading == .synchronous) self.assets.finishPending();
        self.work.end(.loading, bringing);
        self.environment_maps.pump();

        // Locals in the file, worlds in the frame: one pass, before anything
        // reads a position (docs/RENDERING.md → "Hierarchy"). An unchanged
        // scene costs one comparison and recomputes nothing. A live frame
        // composes what moved in the last step from between its two ends
        // ("Smooth motion").
        _ = try self.world_matrices.updateWith(world, self.presentation);

        const width_f: f32 = @floatFromInt(size.width);
        const height_f: f32 = @floatFromInt(size.height);
        const aspect = size.aspect();

        // TAA shifts the scene's camera by a fraction of a pixel every frame
        // (docs/RENDERING.md → "TAA"); everything else — the shadow fit, the
        // motion vectors, the screen-space effects — keeps the true camera.
        // A picture rebuilt over time moves it too, and needs no TAA.
        const paths = if (self.capturing) null else self.path_traced;
        var early_post = activePostParamsWithSettings(world, time, settings);
        if (paths != null) early_post = bounced_light.withoutGuesses(early_post);
        if (quality == .minimum) {
            if (early_post) |*post| {
                post.ssao = 0;
                post.fxaa = false;
                post.bloom = 0;
            }
        }
        if (alone and early_post != null) early_post.?.taa = false;
        self.pipeline.picture_hdr = early_post != null and !self.capturing;
        self.pipeline.picture_mirrors = self.pipeline.picture_hdr and early_post.?.ssr > 0;
        const age: u32 = if (rebuilds) self.temporal.?.begin(.{ .frame = self.view_frame, .world = shotOf(world), .time = time, .readback = self.readback and !self.sampling_photo, .size = size, .view = camera.viewMatrix() }) else 0;
        const jitters = rebuilds or (!self.capturing and early_post != null and early_post.?.taa);
        // A single readback has no history to smooth a changing sample.
        self.fur_sample = if (jitters and (!self.readback or self.film) and !self.capturing) @floatFromInt(self.view_frame % 1024) else 0;
        const jitter: [2]f32 = if (rebuilds) temporal_upscaler_mod.TemporalUpscaler.jitter(age, size) else if (jitters) taa_jitter.offset(self.view_frame) else .{ 0, 0 };
        // What is a pixel or two wide and somewhere else on the next frame goes
        // onto the whole picture, when that is another one than the scene is drawn
        // in (docs/RENDERING.md → "Small particles"), unless something is done to
        // all the scene that it would be left out of.
        // At minimum the final composite's filtered read does the enlargement.
        // All effects, including small particles, stay on the drawn picture.
        const direct = quality == .minimum and early_post != null and size.width < size.shown_width;
        const onto_whole = follows_all and !self.capturing and !direct and
            (early_post == null or !(early_post.?.depth_of_field > 0 or early_post.?.painterly > 0));
        const leaves_small = onto_whole and (rebuilds or size.width < size.shown_width);
        // A drop is as wide as a pixel that is shown: averaged out of a larger
        // picture it would be thinner, and less of it.
        const shows_drops: world_downfall.Shows = if (onto_whole and (rebuilds or size.resized())) .whole else if (!rebuilds and !self.capturing and early_post != null and early_post.?.taa) .smoothed else .scene;
        const jittered = taa_jitter.JitteredCamera{ .base = camera, .pixels = jitter, .width = width_f, .height = height_f, .aspect = aspect };
        const scene_camera = if (jitters or size.resized()) jittered.camera() else camera;

        // The atmosphere sky's camera and sun, before the lights: the scene's
        // first directional light is re-aimed at that sun.
        self.atmosphere_frame = atmosphereFrame(world, &self.world_matrices, camera.position());
        const looking_up = self.work.begin(self.atmosphere_frame != null);
        self.full_sky = world_air.skyOf(self, world);
        self.work.end(.air, if (self.full_sky != null) looking_up else null);

        // Lights.
        self.builder.reset();
        _ = self.builder.setCamera(scene_camera);
        try self.collectLights(arena, world);
        if (quality.hardSun()) self.frame_sun.softness = 0;
        // Which effects this camera sees, and the lights they throw.
        const finding_effects = self.work.begin(world_effects.WorldEffects.anyIn(world));
        try self.effect_draw.begin(self, arena, world, camera, scene_camera);
        self.work.end(.drawn_effects, finding_effects);
        _ = self.builder.setAmbient(0.18).setTime(time).setScreen(width_f, height_f);
        var data = (try self.builder.build(arena)) orelse return;
        data.uniforms.mip_bias = size.textureBias() + (if (age > 0) temporal_upscaler_mod.texture_bias else 0);
        data.uniforms.gradient_scale = @exp2(data.uniforms.mip_bias);
        self.pipeline.uploadScene(&data);

        // Shadows. The cascade is fitted to THIS camera's own frustum, so the
        // matrices must come from its projection, never from the module's defaults.
        const view = camera.viewMatrix();
        const proj = camera.projectionMatrix(aspect);
        const view_proj = zm.mul(view, proj);
        const camera_view = shadow.CameraView{
            .position = camera.position(),
            .forward = shadow.viewForward(view),
            .view_proj = view_proj,
            .inv_view_proj = zm.inverse(view_proj),
        };
        // The scene's Environment (docs/RENDERING.md → "Environment"), or
        // null: then the sun keeps its 4096² map, the shaders get an all-zero
        // `EnvUniforms` and no sky pass is drawn — the frame as it was before
        // the component existed.
        const environment = components.environment_mod.active(world);
        world_downfall.choose(self, world, environment != null, settings);
        self.pipeline.soft_sun = self.frame_sun.penumbraPerMetre() > 0;
        // One layer per cascade the sun asks for (docs/RENDERING.md → "Cascades").
        const map_size = world_lighting.sunMapSize(world);
        self.pipeline.ensureSunShadowMap(if (quality == .minimum) @min(map_size, components.environment_mod.ShadowQuality.low.mapSize()) else map_size, self.frame_sun.sanitized().cascades);
        var frame = shadow.buildShadowFrameWith(
            data.gpu_lights[0..data.light_count],
            camera_view,
            self.frame_sun,
            self.pipeline.sun_shadow_size,
        );
        if (self.pipeline.askSunBlocks(&frame, self.capturing)) self.pipeline.uploadScene(&data);
        self.pipeline.uploadShadowData(&frame);
        // Which meshes stand between the game camera and its FollowCamera's
        // target (docs/RENDERING.md → "Fading what is in the way") — before
        // occlusion, because a wall drawn faded hides nothing behind it.
        try self.prepareFades(world, camera.position(), time);
        // What the camera sees and what receives a shadow, for every collect
        // loop below (docs/RENDERING.md → "Culling").
        self.prepareCulling(view_proj, &frame, data.gpu_lights[0..data.light_count]);
        try self.prepareOcclusion(world, view_proj, camera.position());
        var environment_uniforms = env_uniforms.disabled;
        try bounced_light.begin(self, world, if (environment) |component| quality.bounces(component.bounced_light) else .off);
        if (self.bounced.behind.coming != null) self.frame_rate.leaveOut(self);
        // Traced paths have that light by themselves, but not what a reflection probe shows.
        const shades = self.bounced.used != null and (self.capturing or self.path_traced == null);
        self.looks.sky = world_water.skyLight(null);
        if (environment) |component| {
            // An atmosphere sky lights the scene as the gradient it makes at
            // the camera (`atmosphere.Frame.gradientAt`), rounded so the
            // lighting is rebuilt as the sun moves, not every frame.
            var lit_as = component.*;
            const full_sky = if (self.full_sky) |*held| held else null;
            if (self.atmosphere_frame) |*sky_frame| if (full_sky == null) {
                lit_as = litAsGradient(component, sky_frame);
            };
            if (quality == .minimum) lit_as.shadow_quality = .low;
            const value = &lit_as;
            self.looks.sky = world_water.skyLight(value);
            // The HDRI loads the way every asset does: in the background on
            // the editor's preview and `zigame run`'s window, resolved before
            // the frame everywhere else and in every readback.
            var maps = try self.environment_maps.prepare(value, .{
                .root = self.assets.root,
                .reader = self.assets.reader,
                .background = self.assets.loading == .background,
                .moment = if (full_sky != null) .of(component, &self.atmosphere_frame.?) else null,
                .jumped = self.sun_jumped,
                .named = self.bounced.job != null,
            });
            // With light that bounces, its probes stand where the table does, air or not, and
            // below them the picture of it.
            try bounced_light.makeRoom(self, if (shades) .{ size.width, size.height } else null);
            maps.brdf_lut = self.bounced.tableOf(maps.brdf_lut);
            maps.generation +%= self.bounced.generation;
            const brighter = if (full_sky) |now| world_air.follow(now, &maps) else 1;
            // A weather's haze (docs/RENDERING.md → "Weather"): more of the
            // scene's own air, else fog, once the light under it is known.
            const haze = if (weather_rules.now(world)) |now| haze_mod.Haze.of(&now) else null;
            var hazy = component.*;
            // The height the fog thins from is over the land as well.
            if (component.air and planetOf(world, &self.world_matrices) == null) hazy.air_height += sky_clouds.landHeight(world);
            if (haze) |*held| if (component.air) held.intoAir(&hazy);
            const airing = self.work.begin(component.air or full_sky != null);
            const air = world_air.begin(self, .{
                .world = world,
                .environment = &hazy,
                .maps = &maps,
                .camera = camera,
                .view_proj = view_proj,
                .target = target,
                .time = time,
                .settings = settings,
                .lights = data.gpu_lights[0..data.light_count],
                // A probe's capture is drawn without the camera's post effects.
                .hdr = early_post != null and !self.capturing,
                .drawn_height = size.height,
            });
            self.work.end(.air, airing);
            if (air == null) self.pipeline.bindEnvironmentMaps(maps.specular, maps.background, maps.brdf_lut, maps.generation);
            environment_uniforms = env_uniforms.pack(value, &maps.sh, environment_maps_mod.max_lod, maps.hdri_ready);
            bounced_light.describe(self, &environment_uniforms);
            environment_uniforms.probe_toon = bounced_light.toonTold(self, data.gpu_lights[0..data.light_count], if (shades) .{ size.width, size.height } else null);
            if (shades) {
                environment_uniforms.probe_picture = bounced_light.pictureTold(self, .{ size.width, size.height });
                environment_uniforms.probe_air = bounced_light.airTold(self, &.{ .view = view, .projection = proj, .eye = camera_view.position, .forward = camera_view.forward, .reach = 0 }, .{ size.width, size.height });
            }
            if (self.atmosphere_frame) |*sky_frame| env_uniforms.packAtmosphere(&environment_uniforms, sky_frame);
            // A picture rebuilt over time takes every sample for one of its shifted camera's, the sky's too.
            const lens = if (rebuilds) scene_camera.projectionMatrix(aspect) else proj;
            // `sky_air.wgsl` and the full sky look from zero. The sky of 1.0.0
            // keeps the matrix it had.
            environment_uniforms.inv_view_proj = math.matToColMajor(zm.inverse(if (air != null) env_uniforms.skyProjection(view, lens) else if (rebuilds) zm.mul(view, lens) else view_proj));
            environment_uniforms.lighting[2] *= brighter;
            if (air) |lookup| {
                environment_uniforms.air = lookup.air;
                environment_uniforms.full_sky = lookup.sky;
            }
            const seen = world_air.Input{
                .world = world,
                .environment = &hazy,
                .maps = &maps,
                .camera = camera,
                .view_proj = view_proj,
                .target = target,
                .time = time,
                .settings = settings,
                .lights = data.gpu_lights[0..data.light_count],
                .hdr = early_post != null and !self.capturing,
                .drawn_height = size.height,
                .drops = .{ .on = shows_drops, .size = size, .jitter = jitter },
            };
            world_clouds.begin(self, seen, &environment_uniforms);
            world_lightning.begin(self, seen, &environment_uniforms);
            if (haze) |*held| if (!component.air) world_downfall.hazeOver(self, seen, held, &environment_uniforms);
            world_downfall.begin(self, seen, &environment_uniforms);
        } else {
            world_air.off(self);
            world_clouds.off(self);
            world_downfall.off(self);
        }
        self.pipeline.uploadEnvironment(&environment_uniforms);
        // Before the first texture is loaded, which the kept draws may do.
        self.beginTextures(view_proj, camera.position(), &size, data.uniforms.mip_bias);
        // The draws kept from the last frame, brought up to this one
        // (docs/RENDERING.md → "Kept draws").
        // Light that bounces goes through clear glass: behind a pane that throws a shadow a wall would be lit by a patch of sun that isn't there.
        self.glass_casts = !world.glass_lets_light_in and !self.pipeline.probes;
        self.shades_all = world.shaders_on_every_surface;
        self.syncKept(arena, world, camera.position());
        // Its shadow maps from the frames before, where they hold what this one
        // wants (docs/RENDERING.md → "Kept shadow maps").
        if (try self.chooseShadowMaps(arena, &frame, data.gpu_lights[0..data.light_count], camera.position(), world)) {
            self.pipeline.uploadShadowData(&frame);
            self.prepareCulling(view_proj, &frame, data.gpu_lights[0..data.light_count]);
        } else if (frame.under != null) {
            self.pipeline.uploadShadowData(&frame);
        }
        world_visibility.reachForCustom(self, world);
        world_downfall.reach(self, world);
        // Room for every style this frame could make BEFORE any group 0 is
        // handed out (docs/RENDERING.md → "Toon shading"): a grown buffer
        // rebuilds the scene bind group, which every probe group and every
        // collected draw would otherwise name stale.
        self.pipeline.ensureStyleCapacity(if (self.kept.ready) self.kept.table.styleBound() else styleBound(world));
        // Every probe's own group 0, current for this frame's buffers and sky.
        if (!self.capturing) try self.prepareProbeGroups(if (environment != null) &environment_uniforms else null);

        // Post-processing (docs/RENDERING.md → "Post-processing"): with no
        // active camera, no `PostProcess`, or `enabled = false`, `post_params`
        // is null and every pass below renders straight into `target.view`
        // exactly as it always has — no intermediate, no cost. Active, every
        // pass instead renders into the HDR intermediate and the composite
        // pass (after particles, below) writes the graded result into
        // `target.view` for the HUD/screenshot path to pick up unchanged.
        // A probe's capture is the scene itself, not the camera's look.
        var post_params = if (self.capturing) null else early_post;
        if (post_params) |*params| params.smooth_bands = environment_uniforms.air.grid[0] > 0.5 or self.full_sky != null;
        const hdr = post_params != null;
        var color_view = if (post_params) |params| blk: {
            // The HDR clear has to survive THIS frame's tone map and
            // exposure, not just the default ACES at 0 EV, or the background
            // shifts the moment a camera picks another curve
            // (`ForwardPipeline.hdrClearColor`).
            self.pipeline.setHdrClearColor(switch (params.tonemap) {
                .aces => .aces,
                .reinhard => .reinhard,
                .none => .none,
            }, params.exposure);
            self.post.ensureSizes(size);
            break :blk self.post.hdrView();
        } else if (apart) self.upscaler.?.screenView(size) else target.view;

        // Motion vectors need every instance's previous model matrix, recorded
        // while collecting; the history is good only for the very next frame
        // of the same world.
        self.velocity_frame = rebuilds or (if (post_params) |params| params.wantsVelocity() else false);
        const world_identity = world.write_revision >> 40;
        const screen = [2]u32{ size.shown_width, size.shown_height };
        const same_screen = !follows_all or std.mem.eql(u32, &self.previous_screen, &screen);
        const history_valid = self.velocity_frame and self.previous_frame +% 1 == self.view_frame and self.previous_world == world_identity and same_screen;
        // A reflection probe draws the world before the frame does, and what
        // moved still has its way behind it afterwards.
        if (!history_valid and !(self.capturing and follows_all)) self.previous_matrices.clearRetainingCapacity();
        try self.beginShown(world, self.velocity_frame and follows_all, history_valid);
        // What is kept knows what moved since the last frame there was, which was
        // the other line's: this one goes on from its own.
        if (other_line and history_valid and self.kept.ready) try self.noteKeptMoved();
        // Across a film's cut what moved moved, and the camera did not: it is
        // another picture (docs/STORY.md → "The picture"), with no past of its own.
        const shot = shotOf(world);
        const same_shot = history_valid and shot == self.previous_shot;
        const previous_view_proj = if (same_shot) self.previous_view_proj else view_proj;
        const sky_proj = env_uniforms.skyProjection(view, proj);
        const previous_sky_proj = if (same_shot) self.previous_sky_proj else sky_proj;
        if (!self.capturing) self.motion.beginFrame(self.allocator, self.velocity_frame and follows_all, history_valid);

        // The crowds' cull passes see what this frame draws: the camera's
        // frustum, the sun's cascades and the lights with a shadow map
        // (docs/SCALE.md → "Drawing").
        self.crowd_draw.beginFrame();
        self.crowd_cull = crowd_draw_mod.cullFor(view_proj, camera.position(), &frame, data.gpu_lights[0..data.light_count], time, self.culling_enabled);
        self.reachCrowds(&self.crowd_cull);
        self.crowd_cull.slices = self.crowd_cascade_slices;
        self.crowd_hdr = hdr;

        // Instances.
        self.beginDetail(view_proj, camera.position(), size.detailHeight());
        // Fur also scales in a film or a still, independently of mesh LOD.
        const eye = camera_view.position;
        self.fur_view = .of(.{ view_proj[0], view_proj[1], view_proj[2], view_proj[3] }, .{ eye[0], eye[1], eye[2] }, size.detailHeight());
        self.decal_plan.view_proj = view_proj;
        const culled = self.cull_stats;
        // Through the scene's own view-projection: the matrix the main pass
        // draws with, the frame's shift included.
        const scene_view_proj = Mat{ data.uniforms.vp_c0, data.uniforms.vp_c1, data.uniforms.vp_c2, data.uniforms.vp_c3 };
        self.beginHiding(world, scene_view_proj, view_proj, size.width, size.height);
        self.morphs.begin(&self.morph_buffers);
        if (!world.wears_every_shape) self.assets.tellHeldBack(animation.morph.first_shapes);
        if (self.assets.moves_shapes and self.pipeline.builder.beside) _ = self.morphs.ready(self.allocator, self.device, &self.pipeline.builder);
        try self.collectInstances(arena, world, camera.position());
        // Again when it waited for its textures (docs/ASSETS.md → "Streamed
        // textures"): once to ask every draw, once to bind what came.
        for (0..5) |_| {
            if (!try self.texturesChanged()) break;
            self.cull_stats = culled;
            self.crowd_draw.beginFrame();
            // What came is in other bind groups than the kept draws name.
            self.syncKept(arena, world, camera.position());
            try self.collectInstances(arena, world, camera.position());
        }
        // Glass shows a copy of the picture behind it (docs/RENDERING.md →
        // "Surface layers"), which a window's own target cannot give: a frame
        // with glass and no intermediate is drawn on one, then shown.
        const glass = self.sees_through and !self.capturing;
        const glass_format = self.pipeline.surface_format;
        // So does an effect that bends or tints it (docs/EFFECTS.md), and water
        // one sees into (docs/RENDERING.md → "Water one sees into").
        const on_screen = (glass or self.looks.any() or self.effect_draw.needsCopy()) and !hdr and !apart;
        if (on_screen) color_view = self.pipeline.layered.screenView(self.device, self.queue, glass_format, target.width, target.height);
        // Every morphed copy that is drawn below is written now.
        self.morphs.finish(self.device, self.queue, &self.morph_buffers);
        // A crowd (or a baked model) no longer in the world gives its buffers back.
        self.crowd_draw.endFrame();
        // Particles are collected BEFORE any translucent draw: an emitter
        // behind a pane is drawn before the pane (docs/RENDERING.md →
        // "Transparency"), so the plan needs every emitter's depth first.
        try self.collectParticles(arena, world, camera.position(), data.gpu_lights[0..data.light_count]);
        self.noteBillboardDepths(camera.position());
        // GPU-simulated emitters: step them to this frame's time (one compute
        // submit, before any particle pass reads their buffers) and draw each
        // straight from its buffer, after the CPU billboards.
        const stepping = self.work.begin(world.entitiesWith(components.ParticleEmitter).len != 0);
        // The last render of a path-traced picture is of a moment that is over: the
        // particles of the game that went on are not stepped back to it.
        if (self.path_traced == null or self.path_traced.?.part != .end) try self.gpu_particles.update(world, &self.world_matrices, time, &self.particle_pipeline);
        self.work.end(.drawn_particles, stepping);
        try self.collectGpuParticles(world, camera.position());
        // Ribbons and trails: strips built on the CPU, drawn in the same pass
        // after the billboards (docs/RENDERING.md → "Particles").
        try self.collectStrips(arena, world, camera.position());
        const translucent_plan = try self.planTranslucent(arena);
        errdefer self.shadow_maps.forget();
        self.fur_cache.bind(self, &frame, .{ camera.position()[0], camera.position()[1], camera.position()[2] });
        try self.planShadowMaps(arena, &frame, if (environment) |value| value.shadow_memory else components.environment_mod.default_shadow_memory);
        self.pipeline.planSunBlocks(&frame, if (self.shadow_maps.work) |*work| &work.sun else null);
        world_air.drewSun(self, &frame);
        world_air.plannedShadows(self, data.gpu_lights[0..data.light_count]);
        if (self.instances.items.len > self.instance_capacity) {
            var capacity = self.instance_capacity;
            while (capacity < self.instances.items.len) capacity *= 2;
            const before = self.instance_buffer;
            wgpu.wgpuBufferRelease(self.instance_buffer);
            self.instance_buffer = self.pipeline.createInstanceBuffer(capacity);
            self.instance_capacity = capacity;
            for (self.draws.items) |*draw| if (draw.instance_buffer == before) {
                draw.instance_buffer = self.instance_buffer;
            };
            for (self.outline_draws.items) |*draw| draw.instance_buffer = self.instance_buffer;
        }
        if (self.instances.items.len > 0) {
            self.pipeline.uploadInstances(self.instance_buffer, self.instances.items);
        }
        // This frame's styles, entry 0 (PBR) included.
        self.pipeline.uploadStyles(self.styles.items);
        self.pipeline.layered.upload(self.device, self.queue, self.layer_params.items);
        self.pipeline.surfaced.upload(self.allocator, self.device, self.queue, self.surfaces.params.items, self.surfaces.wears.items, self.assets.views_changed);
        if (self.velocity_frame) try self.checkPrevious();
        if (self.drawsAllMotion()) self.meshVelocity().upload(self.instance_previous.items);
        // The shared joint buffer, sized ONCE now that the frame's skinned
        // draw count is final. Growing it inside the collect loop released
        // the buffer earlier poses had already been written into, so the 9th
        // skinned draw blanked the first 8 (`INITIAL_JOINT_DRAW_CAPACITY` is
        // 8) — the collect loop only stages, it never touches the GPU.
        if (self.joint_draw_count > 0) {
            const sending = self.work.begin(true);
            defer self.work.end(.poses, sending);
            self.pipeline.ensureJointCapacity(self.joint_draw_count);
            for (self.joint_uploads.items) |upload| {
                self.pipeline.uploadJoints(upload.offset, upload.joints);
            }
        }
        const sending_particles = self.work.begin(self.particle_instances.items.len + self.strip_vertices.items.len != 0);
        if (self.particle_instances.items.len > self.particle_instance_capacity) {
            var capacity = self.particle_instance_capacity;
            while (capacity < self.particle_instances.items.len) capacity *= 2;
            wgpu.wgpuBufferRelease(self.particle_instance_buffer);
            self.particle_instance_buffer = self.particle_pipeline.createInstanceBuffer(capacity);
            self.particle_instance_capacity = capacity;
        }
        if (self.particle_instances.items.len > 0) {
            self.particle_pipeline.uploadInstances(self.particle_instance_buffer, self.particle_instances.items);
        }
        if (self.strip_vertices.items.len > self.strip_capacity) {
            var capacity = self.strip_capacity;
            while (capacity < self.strip_vertices.items.len) capacity *= 2;
            wgpu.wgpuBufferRelease(self.strip_buffer);
            self.strip_buffer = self.particle_pipeline.createStripBuffer(capacity);
            self.strip_capacity = capacity;
        }
        if (self.strip_vertices.items.len > 0) {
            self.particle_pipeline.uploadStrips(self.strip_buffer, self.strip_vertices.items);
        }
        self.work.end(.drawn_particles, sending_particles);
        // The opaque pass (and every shadow pass) takes the opaque draws.
        // Decals need that depth before any translucent draw, and an emitter
        // behind a pane goes between two translucent runs; with neither, the
        // translucent draws ride the main pass as they always did — one
        // pass, one submit (docs/RENDERING.md → "Transparency").
        const steps = translucent_plan.before_sprites;
        // Reflections stand between the two as well: they are worked out on
        // the opaque picture and lie under the glass.
        const reflects = self.planReflections(post_params, proj, view, size.width, size.height, follows_all, if (follows_all and jitters) .{
            .frame = self.view_frame,
            .world = shot,
            .to_last = zm.mul(zm.inverse(view), previous_view_proj),
            .follows = same_shot and (age > 0 or !rebuilds),
            .motion = if (self.velocity != null and self.velocity.?.drew) self.velocity.?.view else null,
        } else null);
        // What touches what, in the opaque picture alone (docs/RENDERING.md →
        // "Contact shadows"). Off, no pass.
        // Traced paths find what touches what by themselves.
        const contact_reach = if (environment != null and !self.capturing and paths == null and !quality.economical()) shadow_contact.reachOf(environment.?.contact_shadows) else 0;
        const contact = contact_reach > 0 and self.opaque_count > 0;
        const contact_reads = contact and !hdr;
        if (!contact_reads and !self.capturing) if (self.contact_pass) |*pass| pass.letGo();
        if (!self.looks.any() and !self.capturing) self.pipeline.water.rest();
        if (!shades and !self.capturing) if (self.light_picture) |*picture| picture.letGo();
        const opaque_view = if (contact_reads) self.contactPicture(size.width, size.height) else color_view;
        // What has no surface to follow marks where the past must not be trusted
        // (docs/RENDERING.md → "Motion vectors"), so it is drawn apart.
        const draws_layers = self.drawsLayers();
        const keeps_history = rebuilds or (follows_all and post_params != null and post_params.?.keepsHistory());
        const marks_layers = keeps_history and (draws_layers or (self.layer_change != null and self.layer_change.?.lingers(self.view_frame, shot)));
        const one_pass = contact_reach == 0 and self.decal_draws.items.len == 0 and steps.len == 1 and steps[0] == .meshes and !reflects.any() and !glass and paths == null and !self.looks.any() and !marks_layers;
        const main_draws = if (one_pass) self.draws.items else self.draws.items[0..self.opaque_count];
        // Before what follows, behind which nothing may fail.
        const learning = self.work.begin(self.bounced.used != null or self.bounced.behind.coming != null);
        try bounced_light.learn(self, arena, world, data.gpu_lights[0..data.light_count], &environment_uniforms);
        if (environment != null) try bounced_light.learnAhead(self, arena, world, data.gpu_lights[0..data.light_count], &environment_uniforms);
        self.work.end(.bounced_light, learning);
        const contact_view = shadow_contact.ContactPass.View{ .view = view, .projection = proj, .eye = camera_view.position, .forward = camera_view.forward, .reach = contact_reach };
        if (shades) try bounced_light.preparePicture(self, &contact_view, view_proj, main_draws, self.draws.items, .{ size.width, size.height });
        // The kept draws' instances and the crowds, now that every opaque draw
        // and its instances are uploaded; and first of all what hides them
        // (docs/RENDERING.md → "What hides what"). The passes are recorded
        // right behind it: nothing that can fail may stand between the two.
        for (self.fur_draws.items) |*draw| self.pipeline.fur.prepare(&self.pipeline, draw, hdr);
        try self.layOutOnGpu();
        self.beginShadowMaps();
        world_downfall.ready(self, main_draws);
        self.pipeline.renderWithSky(opaque_view, main_draws, &frame, hdr, environment != null and !self.hide_sky);
        self.laidOut(self.pipeline.arrived);
        self.endShadowMaps(self.pipeline.arrived);
        if (!self.pipeline.arrived) {
            world_downfall.lost(self);
            world_clouds.lost(self);
        }
        if (paths) |options| {
            try bounced_light.paintPaths(self, arena, .{
                .world = world,
                .camera = camera,
                .time = time,
                .eye = .{ camera.position()[0], camera.position()[1], camera.position()[2] },
                .view_proj = view_proj,
                .lights = data.gpu_lights[0..data.light_count],
                .scene = &data.uniforms,
                .environment = &environment_uniforms,
                .width = target.width,
                .height = target.height,
            }, color_view, hdr, options);
            if (self.startsPaths()) return;
        }
        if (contact) self.drawContactShadows(color_view, &contact_view, size.width, size.height, hdr);

        // The outlines (docs/RENDERING.md → "Outlines"): every `Outline`'s
        // inverted hull over the opaque picture, before the decals. No
        // outline, no pass.
        self.pipeline.renderOutlines(color_view, self.outline_draws.items, hdr);

        try self.drawDecalSurfaces(arena, size.width, size.height, hdr);

        // Where the picture is from here on: a frame with reflections moves it
        // to the reflections' own surface and back (docs/RENDERING.md →
        // "Screen-space reflections"); any other draws on where it was.
        var picture_view = color_view;
        if (reflects.solid) picture_view = self.reflectSolid(picture_view, post_params.?.ssr_max_roughness, zm.inverse(view_proj), size.width, size.height);

        // Decals, onto the opaque depth just written and under every
        // translucent draw (docs/RENDERING.md → "Decals"). No decal, no pass.
        self.drawDecals(picture_view, zm.inverse(view_proj), size.width, size.height, hdr);

        // Layers before the sprites: glass, a pane, an emitter behind one.
        const layers_first = marks_layers and (glass or steps.len > 1 or self.draws.items.len > self.opaque_count);
        if (marks_layers) {
            if (self.layer_change == null) self.layer_change = layer_change_mod.LayerChange.init(self.device, self.queue);
            self.layer_change.?.beginFrame();
        }
        if (layers_first) self.layer_change.?.takeLuma(.surfaces, picture_view, self.pipeline.depth_view, size.width, size.height);

        // Glass, over a copy of everything so far (docs/RENDERING.md →
        // "Surface layers"). No glass, no copy and no pass.
        if (glass) {
            self.pipeline.layered.takeBehind(self.device, self.queue, glass_format, picture_view, size.width, size.height, !hdr, world_downfall.behindGlass(self));
            self.pipeline.renderSeeThrough(picture_view, self.draws.items[0..self.opaque_count], hdr);
        }

        // The translucent meshes, back to front, with every emitter and every
        // effect that stands behind one of them drawn in its place among them
        // (docs/RENDERING.md → "Transparency"). A scene with no pane before
        // one draws them all, in one pass, before the sprites.
        self.translucent_passes = 0;
        const water_lens = scene_camera.projectionMatrix(aspect);
        const water_scene: world_water.Scene = .{ .picture = picture_view, .width = size.width, .height = size.height, .hdr = hdr, .view_proj = scene_view_proj, .lens = water_lens, .from_clip = zm.inverse(env_uniforms.skyProjection(view, water_lens)), .eye = camera_view.position, .forward = camera_view.forward, .lights = data.gpu_lights[0..data.light_count] };
        self.pipeline.water.detail = quality.water();
        world_water.begin(self, water_scene);
        if (!one_pass) for (steps) |step| switch (step) {
            .meshes => |range| {
                self.translucent_passes += world_water.drawAmong(self, self.translucentDraws(range), water_scene);
            },
            .particles => |range| self.renderParticles(picture_view, range, hdr, false),
            .effects => |layer| {
                const drawing = self.work.begin(true);
                try self.effect_draw.draw(self, picture_view, hdr, layer, leaves_small);
                self.work.end(.drawn_effects, drawing);
            },
        };
        if (reflects.translucent) picture_view = self.reflectTranslucent(picture_view, post_params.?.ssr_max_roughness);

        // Sprites/tilemaps: a separate pass, after opaque + translucent mesh
        // geometry and before particles (docs/RENDERING.md → "Sprites and
        // tilemaps"), loading (never clearing) the same colour and depth
        // targets. `scene_bind_group` is already current for this camera.
        try self.collectSprites(arena, world, tilemap_chunks.Frustum.fromViewProj(view_proj), camera.position());
        const drawing_sprites = self.work.begin(self.sprite_draws.items.len != 0);
        if (self.sprite_instances.items.len > self.sprite_instance_capacity) {
            var capacity = self.sprite_instance_capacity;
            while (capacity < self.sprite_instances.items.len) capacity *= 2;
            wgpu.wgpuBufferRelease(self.sprite_instance_buffer);
            self.sprite_instance_buffer = self.sprite_pipeline.createInstanceBuffer(capacity);
            self.sprite_instance_capacity = capacity;
        }
        if (self.sprite_instances.items.len > 0) {
            self.sprite_pipeline.uploadInstances(self.sprite_instance_buffer, self.sprite_instances.items);
        }
        // The scene's 2D lights (docs/RENDERING.md → "2D lighting"): all zero
        // without a `Light2D`, and the sprites draw exactly as before.
        if (self.sprite_draws.items.len > 0) {
            const lights_2d = self.collectLights2D(world, camera.position());
            self.sprite_pipeline.uploadLights(&lights_2d);
        }
        const sprites_drawn = self.sprite_draws.items.len > 0;
        if (layers_first and sprites_drawn) self.layer_change.?.takeLuma(.before_sprites, picture_view, self.pipeline.depth_view, size.width, size.height);
        self.sprite_pipeline.render(
            self.pipeline.scene_bind_group,
            picture_view,
            self.pipeline.depth_view,
            self.sprite_instance_buffer,
            self.sprite_draws.items,
            hdr,
        );
        self.work.end(.sprites, drawing_sprites);
        if (marks_layers and (sprites_drawn or !layers_first)) self.layer_change.?.takeLuma(.after_sprites, picture_view, self.pipeline.depth_view, size.width, size.height);

        // Particles: a separate pass, after opaque + translucent geometry,
        // loading (never clearing) the same colour and depth targets
        // (docs/RENDERING.md → "Particles") — every emitter nearer than
        // every translucent mesh, which in most scenes is all of them.
        // The small ones go onto the whole picture (`leaves_small`).
        self.renderParticles(picture_view, translucent_plan.after_sprites, hdr, leaves_small);
        // Effects, sorted among themselves (docs/EFFECTS.md → "How it runs"):
        // those with no glass or water before them.
        const drawing_effects = self.work.begin(world_effects.WorldEffects.anyIn(world));
        try self.effect_draw.draw(self, picture_view, hdr, self.effect_draw.layers - 1, leaves_small);
        self.work.end(.drawn_effects, drawing_effects);
        // Rain and snow, nearer than nearly all of that, unless this is a
        // picture that is still to be smoothed, rebuilt or made larger.
        if (shows_drops == .scene) world_downfall.show(self, picture_view, hdr);

        // The composite pass: bloom (only while `bloom > 0`) → exposure →
        // tone map → grade → vignette → chromatic aberration → grain → FXAA,
        // reading the HDR intermediate every pass above just filled and
        // writing the final, display-referred image into `target.view` — the
        // same target the HUD overlay and the screenshot path read next, so
        // both see the post-processed picture (docs/RENDERING.md →
        // "Post-processing").
        if (on_screen) self.pipeline.layered.showScreen(self.device, self.queue, target.view);
        // Where everything was on the last frame, for the effects and the
        // picture rebuilt over time (docs/RENDERING.md → "Motion vectors").
        var velocity_view: ?wgpu.WGPUTextureView = null;
        // This frame's clip space to the last frame's, for a point that
        // stood still: where the camera alone moved it.
        const reproject = if (follows_all) velocity_pass_mod.reprojection(view_proj, previous_view_proj) else zm.mul(zm.inverse(view_proj), previous_view_proj);
        if (self.drawsAllMotion()) {
            velocity_view = self.meshVelocity().render(self.draws.items, view_proj, previous_view_proj, size.width, size.height);
        } else if (self.velocity_frame) {
            velocity_view = try self.velocityFor(self.past_of_readbacks).render(.{
                .draws = self.draws.items[0..self.opaque_count],
                .outlines = self.outline_draws.items,
                .fur_layout = self.pipeline.fur.map_layout,
                .builder = &self.pipeline.builder,
                .tag_still_fur = jitters,
                .instances = self.instances.items,
                .previous = self.instance_previous.items,
                .instance_buffer = self.instance_buffer,
                .movers = self.kept.movers,
                .depth = self.pipeline.depth_view,
                .raster = scene_view_proj,
                .view_proj = view_proj,
                .previous_view_proj = previous_view_proj,
                .time = time,
                .previous_time = if (self.motion.kept) self.motion.time_before else time,
                .joints = .{
                    .layout = self.pipeline.joint_bind_group_layout,
                    .now = self.pipeline.joint_bind_group,
                    .before = if (self.motion.joints_before) |joints| joints.group else self.pipeline.joint_bind_group,
                },
                .crowds = &self.crowd_draw,
                .continues = self.motion.kept,
                .sprites = self.spritesToFollow(reproject),
                .eye = camera.position(),
                .previous_eye = if (same_shot) self.previous_eye else camera.position(),
                .width = size.width,
                .height = size.height,
            });
        }
        const layers_view: ?wgpu.WGPUTextureView = if (marks_layers) self.layer_change.?.takeLayers(.{
            .picture = picture_view,
            .depth = self.pipeline.depth_view,
            .velocity = velocity_view,
            .width = size.width,
            .height = size.height,
            .reproject = reproject,
            .frame = self.view_frame,
            .world = shot,
            .any = draws_layers,
            .moved = .of(self.moved_panes.items, view_proj, previous_view_proj, size.width, size.height),
        }) else null;
        var sizing = Sizing{
            .size = size,
            .age = if (rebuilds) age else null,
            .inputs = .{
                .picture = picture_view,
                .depth = self.pipeline.depth_view,
                .velocity = velocity_view,
                .layers = layers_view,
                .size = size,
                .holds = if (hdr) .light else .shown,
                .reproject = reproject,
                .reproject_sky = velocity_pass_mod.reprojection(sky_proj, previous_sky_proj),
                .projection = proj,
                .jitter = jitter,
                .exposure = if (post_params) |params| params.exposure else 0,
                .sharpness = if (settings.resolution) |resolution| resolution.sharpness else 0,
            },
        };
        if (!hdr and apart) self.showSized(&sizing, target.view);
        if (!hdr and leaves_small) self.renderSmallParticles(target.view, false, translucent_plan.after_sprites, size, jitter);
        if (!hdr) self.effect_draw.drawSmall(self, target.view, false, size, jitter);
        if (!hdr and shows_drops == .whole) world_downfall.show(self, target.view, false);
        if (post_params) |params| {
            // Screen-space effects first (SSAO), over the scene's HDR; the
            // composite then reads whatever they left — the HDR intermediate
            // itself when none is asked for. A rebuilt picture is its own
            // TAA, and is blurred along its motion once it is whole: what is
            // smeared has no place of its own to look for in the past.
            var source = picture_view;
            var effects = post_effects_mod.Inputs{
                .scene = source,
                .depth = self.pipeline.depth_view,
                .velocity = velocity_view,
                .follows_all = follows_all,
                .layers = layers_view,
                .width = size.width,
                .height = size.height,
                .params = params,
                .projection = proj,
                .reproject = reproject,
                .frame = self.view_frame,
                .world = shot,
                // The sun on screen, for the god rays (null: none, or behind).
                .sun = if (params.god_rays > 0 and !self.first_sun_dark) sunOnScreen(data.gpu_lights[0..data.light_count], camera.position(), view_proj) else null,
            };
            if (rebuilds) {
                effects.params.taa = false;
                effects.params.motion_blur = 0;
            }
            if (shows_drops == .smoothed) effects.over = world_downfall.overSmoothed(self);
            if (effects.params.wantsEffects()) {
                if (self.effects == null) self.effects = post_effects_mod.PostEffects.init(self.device, self.queue);
                source = self.effects.?.run(effects);
            }
            if (apart and !direct) {
                sizing.inputs.picture = source;
                source = self.lightSized(&sizing);
            }
            if (leaves_small) self.renderSmallParticles(source, true, translucent_plan.after_sprites, size, jitter);
            self.effect_draw.drawSmall(self, source, true, size, jitter);
            if (shows_drops == .whole) world_downfall.show(self, source, true);
            if (rebuilds and params.motion_blur > 0) {
                if (self.shown_effects == null) self.shown_effects = post_effects_mod.PostEffects.init(self.device, self.queue);
                effects.scene = source;
                effects.params = .{ .motion_blur = params.motion_blur };
                effects.width = size.shown_width;
                effects.height = size.shown_height;
                effects.drawn = .{ size.width, size.height };
                source = self.shown_effects.?.run(effects);
            }
            // The active camera's LUT, when it names one that reads.
            const lut = if (params.lut_strength > 0) self.lutFor(activeLutPath(world)) else null;
            // The whole picture, after TAA and resizing. The display stage reads
            // the composite before grain and FXAA. A refused shader changes nothing.
            var display: ?@import("screen_shader.zig").Pass = null;
            if (world_camera.activeScreen(world)) |look| {
                const lens = scene_camera.projectionMatrix(aspect);
                if (self.screen_shaders.prepare(self, look, zm.inverse(env_uniforms.skyProjection(view, lens)), params)) |pass| {
                    switch (look.shader_stage) {
                        .before_tonemap => source = pass.linear(source),
                        .after_tonemap => display = pass,
                    }
                }
            }
            self.post.renderFrom(target.view, params, target.width, target.height, source, lut, display);
        }

        // The editor's gizmo overlay, last: it draws into the FINAL,
        // display-referred target (so it is never tone-mapped or graded) and
        // tests against the depth the opaque pass left, so a handle behind a
        // crate comes back faded rather than solid. Null for every host but the
        // editor preview — no pass, no cost.
        if (self.capturing) return;
        if (jitters and self.views.shown != .none) {
            // A view is made of this frame alone: without the shift that makes
            // the picture's frames differ, it stands still. All that needed the
            // shift is on its way to the graphics card already.
            data.uniforms.vp_c0 = view_proj[0];
            data.uniforms.vp_c1 = view_proj[1];
            data.uniforms.vp_c2 = view_proj[2];
            data.uniforms.vp_c3 = view_proj[3];
            self.pipeline.uploadScene(&data);
        }
        try self.views.draw(self, world, target, &frame, view_proj);
        if (self.overlay_batch) |batch| {
            self.overlay.render(target.view, self.pipeline.depth_view, self.pipeline.depth_generation, batch, view_proj, size);
        }

        if (self.kept.ready) self.kept.table.forgetMoved();
        // What the next velocity frame measures motion from.
        if (self.velocity_frame) {
            try self.keepMatrices();
            self.previous_frame = self.view_frame;
            self.previous_world = world_identity;
            self.previous_revision = world.write_revision;
            self.previous_assets = self.assets.generation;
            self.previous_screen = screen;
            self.previous_view_proj = view_proj;
            self.previous_shot = shot;
            self.previous_sky_proj = sky_proj;
            self.previous_eye = camera.position();
            if (follows_all) {
                std.mem.swap(std.ArrayList(bool), &self.shown, &self.previous_shown);
                self.motion.endFrame(self, time);
            }
        }
    }

    /// How a frame's picture is made the size of the screen.
    const Sizing = struct {
        size: FrameSize,
        /// How many frames of this view came before it, on one that is rebuilt
        /// over time; null on one that is not.
        age: ?u32,
        inputs: temporal_upscaler_mod.Inputs,
    };

    /// The scene of a frame without post-processing, onto its target.
    fn showSized(self: *WorldRenderer, sizing: *const Sizing, target: wgpu.WGPUTextureView) void {
        const from_past = sizing.age != null and sizing.age.? > 0;
        if (sizing.age != null) self.temporal.?.add(sizing.inputs, if (from_past) target else null);
        if (!from_past) self.upscaler.?.show(sizing.size, target);
    }

    /// The scene and its effects at the screen's size, for the composite.
    fn lightSized(self: *WorldRenderer, sizing: *const Sizing) wgpu.WGPUTextureView {
        const from_past = sizing.age != null and sizing.age.? > 0;
        const whole: ?wgpu.WGPUTextureView = if (from_past) self.upscaler.?.wholeView(sizing.size) else null;
        if (sizing.age != null) self.temporal.?.add(sizing.inputs, whole);
        if (whole) |view| return view;
        return if (sizing.size.resized()) self.upscaler.?.light(sizing.size, sizing.inputs.picture) else sizing.inputs.picture;
    }

    /// Which world a frame shows, and which shot of its films (`story/film_lens.zig`):
    /// the past of another picture is not this one's.
    pub fn shotOf(world: *const World) u64 {
        return (world.write_revision >> 40) | @as(u64, film_lens.cutsIn(world)) << 24;
    }

    /// A scene can be warmed between two pictures that keep separate motion
    /// histories. Prepare the pass the next frame will draw with.
    pub fn velocityFor(self: *WorldRenderer, readbacks: bool) *velocity_pass_mod.VelocityPass {
        const slot = if (readbacks == self.past_of_readbacks) &self.velocity else &self.past_aside.velocity;
        if (slot.* == null) {
            slot.* = .init(self.allocator, self.device, self.queue);
            slot.*.?.crowd_motion.line = @intFromBool(readbacks);
        }
        return &slot.*.?;
    }

    /// 1.0's motion vectors.
    pub fn meshVelocity(self: *WorldRenderer) *mesh_velocity_mod.MeshVelocity {
        if (self.mesh_velocity == null) self.mesh_velocity = .init(self.device, self.queue);
        return &self.mesh_velocity.?;
    }

    /// Whether this frame draws every instance's motion and not only what moved, as
    /// 1.0 did: then each takes where it was to the GPU along.
    pub fn drawsAllMotion(self: *const WorldRenderer) bool {
        return self.velocity_frame and !self.follows_all;
    }

    /// This frame's matrices into `previous_matrices`: those that moved since
    /// the last velocity frame, or all of them when it was no frame ago.
    fn keepMatrices(self: *WorldRenderer) !void {
        const limit = self.world_matrices.matrices.items.len;
        var moves: @TypeOf(self.world_matrices.movedSince(0)) = if (self.previous_matrices.items.len == limit) self.world_matrices.movedSince(self.previous_moves) else .all;
        switch (moves) {
            .none => {},
            .some => |*moved| while (moved.next()) |entity| {
                self.previous_matrices.items[entity] = self.world_matrices.matrices.items[entity];
                self.previous_covered.items[entity] = self.world_matrices.covers(entity);
            },
            .all => {
                try self.previous_matrices.resize(self.allocator, limit);
                try self.previous_covered.resize(self.allocator, limit);
                @memcpy(self.previous_matrices.items, self.world_matrices.matrices.items);
                for (self.previous_covered.items, 0..) |*covered, entity| covered.* = self.world_matrices.covers(@intCast(entity));
            },
        }
        self.previous_moves = self.world_matrices.revision;
    }

    /// Have the kept draws look again at whatever moved since this line's last
    /// velocity frame (`frame_past.zig`).
    fn noteKeptMoved(self: *WorldRenderer) !void {
        var moves = self.world_matrices.movedSince(self.previous_moves);
        switch (moves) {
            .none => {},
            .some => |*moved| while (moved.next()) |entity| try self.kept.table.noteMoved(self.allocator, entity),
            .all => for (0..self.kept.table.states.items.len) |entity| try self.kept.table.noteMoved(self.allocator, @intCast(entity)),
        }
    }

    /// Where `entity`, which this frame draws, was drawn on the last velocity
    /// frame: the start of its motion. `current` when there is no such frame, or
    /// it was not on it.
    pub fn previousWorld(self: *WorldRenderer, entity: Entity, current: Mat) Mat {
        self.noteShown(entity);
        return self.lastWorld(entity, current);
    }

    /// `previousWorld` for one that is noted already.
    pub fn lastWorld(self: *const WorldRenderer, entity: Entity, current: Mat) Mat {
        return if (self.velocity_frame and self.wasShown(entity)) self.previous_matrices.items[entity] else current;
    }

    /// Note that this frame draws `entity`, in or out of the picture.
    pub fn noteShown(self: *WorldRenderer, entity: Entity) void {
        const index: usize = entity;
        if (index < self.shown.items.len) self.shown.items[index] = true;
    }

    /// Whether the last velocity frame drew `entity`. One that was hidden then, or
    /// has since been given the id of something that is gone, comes from nowhere;
    /// for 1.0's motion vectors it is enough that the id was there.
    pub fn wasShown(self: *const WorldRenderer, entity: Entity) bool {
        const index: usize = entity;
        if (index >= self.previous_matrices.items.len) return false;
        if (!self.follows_all) return self.previous_covered.items[index];
        return index < self.previous_shown.items.len and self.previous_shown.items[index];
    }

    /// Start the list of what this frame draws, empty unless `keeps`, and forget
    /// whatever died since the last one: its id may be another thing's by now.
    fn beginShown(self: *WorldRenderer, world: *const World, keeps: bool, continues: bool) !void {
        if (self.capturing) return;
        self.shown.clearRetainingCapacity();
        if (!keeps or !continues) self.previous_shown.clearRetainingCapacity();
        if (!keeps) return;
        try self.shown.appendNTimes(self.allocator, false, self.world_matrices.matrices.items.len);
        const known = self.previous_shown.items;
        var changes = world.entityChangesSince(self.previous_revision);
        switch (changes) {
            .none => {},
            .some => |*changed| while (changed.next()) |entity| {
                if (entity < known.len and world.bornAfter(entity, self.previous_revision)) known[entity] = false;
            },
            .all => for (known, 0..) |*shown, entity| {
                if (world.bornAfter(@intCast(entity), self.previous_revision)) shown.* = false;
            },
        }
    }

    /// The sprites to draw motion vectors for, or null when the picture behind
    /// them says where all of them were (`sprite_motion.zig`).
    fn spritesToFollow(self: *const WorldRenderer, reproject: Mat) ?sprite_motion_mod.Draws {
        if (self.sprite_draws.items.len == 0) return null;
        return .{
            .draws = self.sprite_draws.items,
            .instances = self.sprite_instance_buffer,
            .before = self.sprite_motion.before.items,
            .first = self.sprite_motion.from(reproject) orelse return null,
            .materials = self.pipeline.material_bind_group_layout,
        };
    }

    /// Whether this frame draws anything that leaves neither a depth nor a motion
    /// vector: blended meshes, glass, particles, rain (`layer_change.zig`).
    fn drawsLayers(self: *const WorldRenderer) bool {
        return self.draws.items.len > self.opaque_count or self.sees_through or self.particle_draws.items.len > 0 or self.effect_draw.any() or world_downfall.falls(self);
    }

    /// Every path that appends an instance must append its previous model too,
    /// or the velocity pass reads another instance's (or past the end). A path
    /// that forgot is caught here: the frame falls back to "nothing moved"
    /// rather than wrong motion.
    fn checkPrevious(self: *WorldRenderer) !void {
        if (self.instance_previous.items.len == self.instances.items.len) return;
        if (!self.warned_previous_mismatch) {
            log.warn("motion vectors: {d} previous models for {d} instances; this frame has camera motion only", .{ self.instance_previous.items.len, self.instances.items.len });
            self.warned_previous_mismatch = true;
        }
        self.instance_previous.clearRetainingCapacity();
        for (self.instances.items) |instance| {
            try self.instance_previous.append(self.allocator, .{ .columns = instance.model_c0 ++ instance.model_c1 ++ instance.model_c2 ++ instance.model_c3 });
        }
    }

    // In `world_visibility.zig`; re-declared as methods.
    pub const prepareCulling = world_visibility.prepareCulling;
    pub const visibilityOf = world_visibility.visibilityOf;
    pub const isUnseen = world_visibility.isUnseen;
    pub const occludedBox = world_visibility.occludedBox;
    pub const prepareOcclusion = world_visibility.prepareOcclusion;
    pub const prepareFades = world_visibility.prepareFades;
    pub const fadeShareOf = world_visibility.fadeShareOf;
    pub const targetFocus = world_visibility.targetFocus;
    pub const meshCrosses = world_visibility.meshCrosses;
    pub const entityBox = world_visibility.entityBox;
    pub const primitiveBounds = world_visibility.primitiveBounds;

    // In `world_reflections.zig`; re-declared as methods.
    pub const planReflections = world_reflections.planReflections;
    pub const reflectSolid = world_reflections.reflectSolid;
    pub const reflectTranslucent = world_reflections.reflectTranslucent;

    // In `world_decals.zig`; re-declared as methods.
    pub const planDecals = world_decals.planDecals;
    pub const receiverOf = world_decals.receiverOf;
    pub const askedByDecals = world_decals.askedByDecals;
    pub const markDraw = world_decals.markDraw;
    pub const markRow = world_decals.markRow;
    pub const drawDecalSurfaces = world_decals.drawDecalSurfaces;
    pub const drawDecals = world_decals.drawDecals;

    // In `world_lighting.zig`; re-declared as methods.
    pub const captureProbes = world_lighting.captureProbes;
    pub const shownCaptures = world_lighting.shownCaptures;
    pub const warmScene = world_warmup.warmScene;
    pub const prepareProbeGroups = world_lighting.prepareProbeGroups;
    pub const probeGroupFor = world_lighting.probeGroupFor;
    pub const probeFor = world_lighting.probeFor;
    pub const spriteLighting = world_lighting.spriteLighting;
    pub const collectLights2D = world_lighting.collectLights2D;
    pub const collectLights = world_lighting.collectLights;

    // In `world_terrain.zig`; re-declared as methods.
    pub const collectTerrains = world_terrain.collectTerrains;
    pub const collectChunks = world_terrain.collectChunks;
    pub const pushPlaced = world_terrain.pushPlaced;
    pub const pruneChunkBuffers = world_terrain.pruneChunkBuffers;
    pub const dropChunkBuffers = world_terrain.dropChunkBuffers;
    pub const collectWaters = world_terrain.collectWaters;
    pub const buildWater = world_terrain.buildWater;
    pub const writeWater = world_terrain.writeWater;
    pub const dropWater = world_terrain.dropWater;
    pub const pruneMeshes = world_terrain.pruneMeshes;
    pub const dropTerrainAndWater = world_terrain.dropTerrainAndWater;

    // In `world_cloth.zig`; re-declared as methods.
    pub const collectCloths = world_cloth.collectCloths;
    pub const pruneClothMeshes = world_cloth.pruneClothMeshes;
    pub const dropCloths = world_cloth.dropCloths;

    // In `world_kept.zig`; re-declared as methods.
    pub const warmKept = world_kept.warmKept;
    pub const syncKept = world_kept.syncKept;
    pub const forgetKept = world_kept.forgetKept;
    pub const collectKept = world_kept.collectKept;
    pub const flushKept = world_kept.flushKept;
    pub const gatherKept = world_kept.gatherKept;
    pub const keptMovers = world_kept.keptMovers;
    // In `world_shadows.zig`; re-declared as methods.
    pub const warmShadowMaps = world_shadows.warmShadowMaps;
    pub const chooseShadowMaps = world_shadows.chooseShadowMaps;
    pub const reachCrowds = world_shadows.reachCrowds;
    pub const shadowLayer = world_shadows.shadowLayer;
    pub const contactPicture = world_shadows.contactPicture;
    pub const drawContactShadows = world_shadows.drawContactShadows;
    pub const planShadowMaps = world_shadows.planShadowMaps;
    pub const beginShadowMaps = world_shadows.beginShadowMaps;
    pub const endShadowMaps = world_shadows.endShadowMaps;
    pub const casterMark = world_kept.casterMark;
    pub const castersChangedSince = world_kept.castersChangedSince;
    // In `world_hiding.zig`; re-declared as methods.
    pub const beginHiding = world_hiding.beginHiding;
    pub const chooseAmongPicks = world_hiding.chooseAmongPicks;
    pub const lookBeside = world_hiding.lookBeside;
    pub const chooseAmongPending = world_hiding.chooseAmongPending;
    pub const layOutOnGpu = world_hiding.layOutOnGpu;
    pub const laidOut = world_hiding.laidOut;

    // In `world_instances.zig`; re-declared as methods.
    pub const collectInstances = world_instances.collectInstances;
    pub const collectEntity = world_instances.collectEntity;
    pub const madeDraw = world_instances.madeDraw;
    pub const planTranslucent = world_instances.planTranslucent;
    pub const flushTranslucent = world_instances.flushTranslucent;
    pub const translucentDraws = world_instances.translucentDraws;
    pub const flushOpaque = world_instances.flushOpaque;
    pub const pushPlaceholder = world_instances.pushPlaceholder;
    pub const noteHeaviest = world_instances.noteHeaviest;
    pub const meshTriangles = world_instances.meshTriangles;
    pub const collectCrowds = world_instances.collectCrowds;
    pub const collectCrowdsOnCpu = world_instances.collectCrowdsOnCpu;
    pub const noteReceiver = world_instances.noteReceiver;
    pub const pushDraw = world_instances.pushDraw;
    pub const pushDrawWithin = world_instances.pushDrawWithin;

    // In `world_particles.zig`; re-declared as methods.
    pub const renderParticles = world_particles.renderParticles;
    pub const renderSmallParticles = world_particles.renderSmallParticles;
    pub const collectMeshParticles = world_particles.collectMeshParticles;
    pub const meshParticleParts = world_particles.meshParticleParts;
    pub const max_cross_sorted_particle_draws = world_particles.max_cross_sorted_particle_draws;
    pub const crossSortedParticleDraws = world_particles.crossSortedParticleDraws;
    pub const collectParticles = world_particles.collectParticles;
    pub const drawRunsByMeanDepth = world_particles.drawRunsByMeanDepth;
    pub const noteBillboardDepths = world_particles.noteBillboardDepths;
    pub const collectGpuParticles = world_particles.collectGpuParticles;
    pub const collectStrips = world_particles.collectStrips;
    pub const sortRun = world_particles.sortRun;
    pub const particleTexture = world_particles.particleTexture;

    // In `world_sprites.zig`; re-declared as methods.
    pub const appendTilemap = world_sprites.appendTilemap;
    pub const appendStreamedTilemap = world_sprites.appendStreamedTilemap;
    pub const tilemapStreamStats = world_sprites.tilemapStreamStats;
    pub const buildTilemapEntries = world_sprites.buildTilemapEntries;
    pub const pruneTilemapBuilds = world_sprites.pruneTilemapBuilds;
    pub const pruneTilemapStreams = world_sprites.pruneTilemapStreams;
    pub const dropTilemapStreams = world_sprites.dropTilemapStreams;
    pub const dropTilemapBuilds = world_sprites.dropTilemapBuilds;
    pub const collectSprites = world_sprites.collectSprites;
    pub const spriteFilter = world_sprites.spriteFilter;

    // In `world_skinning.zig`; re-declared as methods.
    pub const planFor = world_skinning.planFor;
    pub const bodyFor = world_skinning.bodyFor;
    pub const withLine = world_skinning.withLine;
    pub const skinnedJointOffset = world_skinning.skinnedJointOffset;
    pub const morphedBuffer = world_skinning.morphedBuffer;
    pub const pruneMorphBuffers = world_skinning.pruneMorphBuffers;

    // In `world_detail.zig`; re-declared as methods.
    pub const setAssetUse = world_detail.setAssetUse;
    // In `world_textures.zig`; re-declared as methods.
    pub const beginTextures = world_textures.beginTextures;
    pub const texturesChanged = world_textures.texturesChanged;
    pub const beginTurn = world_textures.beginTurn;
    pub const askInTurn = world_textures.askInTurn;
    pub const askUnsaid = world_textures.askUnsaid;
    pub const askAgain = world_textures.askAgain;
    pub const forgetTurns = world_textures.forgetTurns;
    pub const askTextures = world_textures.askTextures;
    pub const beginDetail = world_detail.beginDetail;
    pub const partsOf = world_detail.partsOf;

    // In `world_materials.zig`; re-declared as methods.
    pub const resolveMaterial = world_materials.resolveMaterial;
    pub const resolveMaterialMaps = world_materials.resolveMaterialMaps;
    pub const stylizeMaterial = world_materials.stylizeMaterial;
    pub const internStyle = world_materials.internStyle;
    pub const internLayers = world_materials.internLayers;
    pub const headMatrix = world_materials.headMatrix;
    pub const customFor = world_materials.customFor;
    pub const takeShaderAnswers = world_materials.takeShaderAnswers;
    pub const pushOutline = world_materials.pushOutline;
    pub const lutFor = world_materials.lutFor;
    pub const materialFileFor = world_materials.materialFileFor;
    pub const materialChoice = world_materials.materialChoice;
    pub const modelMaterial = world_materials.modelMaterial;

    // ─── Phase 22: toon, face shading, hit flash, custom materials, outlines ───
    // In `world_materials.zig`.

    pub fn meshBuffer(self: *WorldRenderer, primitive: Primitive) !*const forward.MeshBuffer {
        const slot = &self.meshes[@backingInt(primitive)];
        if (slot.* == null) {
            var cpu = try primitive.build(self.allocator);
            defer cpu.deinit();
            slot.* = self.pipeline.uploadMesh(&cpu);
            // The hull normals an `Outline` pushes along (docs/RENDERING.md →
            // "Outlines"): smoothed, so a cube's line is continuous.
            slot.*.?.outline_normal_buffer = forward.uploadOutlineNormalsTo(self.device, self.allocator, cpu.vertices);
            slot.*.?.uv_density[0] = uv_density.of(cpu.vertices, cpu.indices);
            // Its box, for culling (docs/RENDERING.md → "Culling").
            self.mesh_bounds[@backingInt(primitive)] = culling.boxOfVertices(cpu.vertices);
        }
        return &slot.*.?;
    }
};

test {
    _ = @import("world_air.zig");
    _ = @import("world_clouds.zig");
    _ = @import("world_downfall.zig");
    _ = @import("post_params_tests.zig");
    _ = @import("world_camera.zig");
    // Crowds drawn GPU-driven (docs/SCALE.md → "Drawing"), and the Phase 25
    // part 2 gate: a million drawn at 1080p.
    _ = @import("crowd_draw.zig");
    _ = @import("gate25b_tests.zig");
    // Opaque draws batched into instanced runs (docs/RENDERING.md -> "Batching").
    _ = @import("batching_tests.zig");
    // What did not change since the last frame is not collected again (-> "Kept draws").
    _ = @import("kept_draws.zig");
    _ = @import("caster_changes.zig");
    _ = @import("kept_growth.zig");
    _ = @import("kept_draws_render_tests.zig");
    _ = @import("kept_draws_random_tests.zig");
    _ = @import("kept_motion_render_tests.zig");
    _ = @import("shadow_render_tests.zig");
    _ = @import("world_shadows.zig");
    _ = @import("shadow_keep.zig");
    _ = @import("skinned_render_tests.zig");
    _ = @import("material_render_tests.zig");
    _ = @import("gltf_material_render_tests.zig");
    _ = @import("surface_layers_render_tests.zig");
    _ = @import("surface_render_tests.zig");
    _ = @import("small_copies_render_tests.zig");
    _ = @import("small_copies_flat_render_tests.zig");
    _ = @import("small_copies_metres_render_tests.zig");
    _ = @import("small_copies_deep_render_tests.zig");
    _ = @import("surface_layout_render_tests.zig");
    _ = @import("surface_wear_render_tests.zig");
    _ = @import("surface_wear_place_render_tests.zig");
    _ = @import("surface_air_render_tests.zig");
    _ = @import("first_use_render_tests.zig");
    _ = @import("world_decals.zig");
    _ = @import("animation_render_tests.zig");
    // A skin pose evaluated once per frame per state (docs/RENDERING.md →
    // "Animation" → "The pose cache").
    _ = @import("pose_cache_render_tests.zig");
    _ = @import("animation_layers_render_tests.zig");
    // Foot IK bends the drawn leg toward the tick's targets.
    _ = @import("foot_ik_render_tests.zig");
    // The limb IK gate, drawn: the climb as a strip (docs/RENDERING.md).
    _ = @import("climb_render_tests.zig");
    _ = @import("climb_voxel_render_tests.zig");
    // A character that falls and gets up, its mesh on its body (docs/PHYSICS.md).
    _ = @import("ragdoll_gate_render_tests.zig");
    _ = @import("ragdoll_render_tests.zig");
    // Bones turned by hand, poses from a file, long chains (docs/RENDERING.md).
    _ = @import("pose_render_tests.zig");
    // Morph targets move the vertices their weights say.
    _ = @import("morph_render_tests.zig");
    _ = @import("morph_pass_tests.zig");
    _ = @import("morph_bench_tests.zig");
    _ = @import("world_shapes_tests.zig");
    // GPU-simulated particles: counted on the device, drawn, not the world's.
    _ = @import("gpu_particles_render_tests.zig");
    _ = @import("particle_render_tests.zig");
    _ = @import("sprite_render_tests.zig");
    _ = @import("hierarchy_render_tests.zig");
    _ = @import("winding_render_tests.zig");
    _ = @import("post_render_tests.zig");
    _ = @import("screen_shader_render_tests.zig");
    _ = @import("overlay_pipeline.zig");
    // The debug draw on a real device: at the collider, not the mesh; 2D;
    // contacts; nothing asked is byte for byte; the cost.
    _ = @import("debug_draw_render_tests.zig");
    // The Phase 24 gate's overlay screenshot (docs/FIGHTING.md).
    _ = @import("fight_overlay_render_tests.zig");
    _ = @import("net_layers_render_tests.zig");
    _ = @import("net_kept_render_tests.zig");
    _ = @import("environment_render_tests.zig");
    // The HDRI's decode and lighting built in the background: the fallback,
    // the slow disk, the readback, the hot reload.
    _ = @import("environment_async_render_tests.zig");
    _ = @import("render_stats_tests.zig");
    // Frustum culling: counted, and pixel-equal to a frame drawn whole.
    _ = @import("culling_render_tests.zig");
    // Reflection probes: a mirror ball reflects the room it stands in.
    _ = @import("probe_render_tests.zig");
    // Occlusion culling: what a marked wall hides leaves the draw lists, and
    // what anything hides is left out with nothing marked.
    _ = @import("occlusion_render_tests.zig");
    _ = @import("depth_pyramid.zig");
    _ = @import("occluder_choice.zig");
    _ = @import("kept_hide.zig");
    _ = @import("world_hiding.zig");
    _ = @import("world_occlusion_render_tests.zig");
    _ = @import("unseen_render_tests.zig");
    // The occluder fade: what stands between the game camera and its target
    // is drawn through a screen door, and nothing else changes.
    _ = @import("occluder_fade_render_tests.zig");
    _ = @import("detail_render_tests.zig");
    // The views of what a picture costs: each number against a scene made for it.
    _ = @import("frame_views.zig");
    _ = @import("block_texture_tests.zig");
    // The textures whose large levels come and go within a budget, and what
    // each draw asks of them (docs/ASSETS.md → "Streamed textures").
    _ = @import("texture_stream.zig");
    _ = @import("world_textures.zig");
    // Translucent meshes: their own pass, merged runs, sorted across queues.
    _ = @import("transparency_render_tests.zig");
    // Level of detail: the mesh by distance, hidden past the cull distance.
    _ = @import("lod_render_tests.zig");
    // Decals: projected onto the opaque depth, inside their box only.
    _ = @import("decal_render_tests.zig");
    // 2D lights and normal-mapped sprites.
    _ = @import("sprite_light_render_tests.zig");
    // Terrain from noise, water from the clock.
    _ = @import("terrain_water_render_tests.zig");
    _ = world_water;
    _ = @import("water_pipeline.zig");
    _ = @import("height_terrain_tests.zig");
    _ = @import("height_terrain_flight_tests.zig");
    _ = @import("height_cliff_tests.zig");
    _ = @import("height_ground_tests.zig");
    _ = @import("height_scatter_tests.zig");
    // A planet's streamed chunks (docs/PROCGEN.md).
    _ = @import("planet_render_tests.zig");
    _ = @import("chunk_join_render_tests.zig");
    // A volume set into a landscape (docs/PROCGEN.md).
    _ = @import("height_window_tests.zig");
    _ = @import("hillside_render_tests.zig");
    // The atmosphere sky, and a planet's scatter and ruins (Phase 27 part 2).
    _ = @import("atmosphere_render_tests.zig");
    _ = @import("eye_render_tests.zig");
    _ = @import("sky_height_render_tests.zig");
    // Phase 22's gate: toon + outline + face shading against a reference, the
    // plain scene against its pre-Phase-22 hash, a 4K replay capture.
    _ = @import("gate22_tests.zig");
    // Phase 22, measured: the toon bands, the outline's width, the face
    // shadow's side, every stylized post stage, custom materials, captures.
    _ = @import("toon_render_tests.zig");
    _ = @import("outline_render_tests.zig");
    _ = @import("fur_render_tests.zig");
    _ = @import("fur_own_shadow_tests.zig");
    _ = @import("face_shading_render_tests.zig");
    _ = @import("stylized_post_render_tests.zig");
    // The art styles, each rendered and told apart (docs/RENDERING.md -> "Art styles").
    _ = @import("art_style_render_tests.zig");
    _ = @import("custom_material_render_tests.zig");
    _ = @import("capture_render_tests.zig");
    _ = @import("play_look_render_tests.zig");
    _ = @import("mesh_order_render_tests.zig");
    // Every pipeline built on Direct3D 12 through FXC (docs/RENDERING.md -> "Traps").
    _ = @import("d3d12_fxc_lit_tests.zig");
    _ = @import("d3d12_fxc_surface_tests.zig");
    _ = @import("d3d12_fxc_water_tests.zig");
    _ = @import("d3d12_fxc_fur_tests.zig");
    _ = @import("d3d12_fxc_frame_tests.zig");
    // A second renderer on one device compiles nothing the first has
    // (docs/RENDERING.md -> "Pipelines made once a device").
    _ = @import("pipeline_share.zig");
}

test "materials: presets, hex colours and the default" {
    const blue = materialFor("blue");
    try std.testing.expect(blue.albedo[2] > blue.albedo[0]);
    const hex = materialFor("#ff0000");
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), hex.albedo[0], 0.001);
    try std.testing.expectApproxEqAbs(@as(f32, 0.0), hex.albedo[1], 0.001);
    const fallback = materialFor("");
    try std.testing.expectApproxEqAbs(@as(f32, 0.8), fallback.albedo[0], 0.001);
    try std.testing.expectApproxEqAbs(@as(f32, 0.8), materialFor("#zzzzzz").albedo[0], 0.001);
}

test "materialFromGltf carries the factors over and clamps them" {
    const source = gltf.Material{ .base_color = .{ 0.2, 0.4, 0.6, 1 }, .metallic = 2.0, .roughness = -1.0 };
    const material = materialFromGltf(&source);
    try std.testing.expectApproxEqAbs(@as(f32, 0.4), material.albedo[1], 0.001);
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), material.metallic, 0.001);
    try std.testing.expectApproxEqAbs(@as(f32, 0.0), material.roughness, 0.001);
}

test "materialFromGltf carries the file's glow: an emissive material lights itself, a plain one does not" {
    const glowing = gltf.Material{ .base_color = .{ 1, 0.42, 0.12, 1 }, .emissive = .{ 6, 2.16, 0.48 } };
    const lit = materialFromGltf(&glowing);
    try std.testing.expectApproxEqAbs(@as(f32, 6), lit.emissive[0], 0.001);
    try std.testing.expectApproxEqAbs(@as(f32, 2.16), lit.emissive[1], 0.001);
    try std.testing.expectApproxEqAbs(@as(f32, 0.48), lit.emissive[2], 0.001);
    const plain = materialFromGltf(&gltf.Material{});
    try std.testing.expectEqual(@as(f32, 0), plain.emissive[0] + plain.emissive[1] + plain.emissive[2]);
}

test "materialFromGltf carries the file's alpha test: a cut-out decal stays cut out, an opaque one has none" {
    const decal = materialFromGltf(&gltf.Material{ .alpha_cutoff = 0.5 });
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), decal.alpha_cutoff, 0.001);
    try std.testing.expectEqual(@as(f32, 0), materialFromGltf(&gltf.Material{}).alpha_cutoff);
}

test "materialFromGltf carries KHR_materials_unlit: flat colour, whatever the light" {
    try std.testing.expect(materialFromGltf(&gltf.Material{ .unlit = true }).unlit);
    try std.testing.expect(!materialFromGltf(&gltf.Material{}).unlit);
}

test "keptCutoff: an art style keeping the base keeps the glTF's cut-out; its own test or no keep_base wins" {
    const base = materialFromGltf(&gltf.Material{ .alpha_cutoff = 0.5 });
    // What an art style adds: keep_base, alpha blend at 1, no test of its own.
    var styled = components.MaterialComponent{ .keep_base = true, .alpha_mode = .blend };
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), world_materials.keptCutoff(base, &styled), 0.001);
    // Without keep_base the component's own (none) wins.
    styled.keep_base = false;
    try std.testing.expectEqual(@as(f32, 0), world_materials.keptCutoff(base, &styled));
    // A component's own cut-out wins over the base's.
    var own = components.MaterialComponent{ .keep_base = true, .alpha_mode = .cutout, .alpha_cutoff = 0.3 };
    try std.testing.expectApproxEqAbs(own.effectiveCutoff(), world_materials.keptCutoff(base, &own), 0.001);
    // No base: the component's.
    try std.testing.expectEqual(@as(f32, 0), world_materials.keptCutoff(null, &styled));
}

test "gameCamera picks the highest-priority active camera and falls back" {
    var world = World.init(std.testing.allocator);
    defer world.deinit();
    const fallback = gameCamera(&world);
    try std.testing.expect(fallback.pos[2] > 0);

    const low = try world.createNamedEntity("Low");
    try world.setComponent(low, Transform, Transform.ident.translate(math.vec3(0, 1, 0)));
    try world.setComponent(low, components.CameraComponent, .{ .priority = 0 });
    const high = try world.createNamedEntity("High");
    try world.setComponent(high, Transform, Transform.ident.translate(math.vec3(0, 9, 0)));
    try world.setComponent(high, components.CameraComponent, .{ .priority = 5 });
    const off = try world.createNamedEntity("Off");
    try world.setComponent(off, Transform, Transform.ident.translate(math.vec3(0, 99, 0)));
    try world.setComponent(off, components.CameraComponent, .{ .priority = 50, .active = false });

    const chosen = gameCamera(&world);
    try std.testing.expectApproxEqAbs(@as(f32, 9), chosen.pos[1], 0.001);
    // Identity rotation looks down -Z.
    try std.testing.expectApproxEqAbs(@as(f32, -1), chosen.forward[2], 0.001);
}
