/// Forward render pipeline — instanced rendering with clustered PBR lighting and multi-shadow.
///
/// Features:
/// - Instanced mesh drawing (vertex + instance buffers)
/// - Storage buffer for dynamic light count
/// - Clustered forward lighting (16×9×24 grid)
/// - Shadows: one orthographic cascade for the sun, cubemaps for point lights
/// - Shadow budget: up to 8 local shadow-casting lights per frame
/// - Configurable clear color
///
/// GPU Bind Group Layout (Group 0):
/// - Binding 0: SceneUniforms (uniform)
/// - Binding 1: GpuLight array (storage, read-only)
/// - Binding 2: Cluster light indices (storage, read-only)
/// - Binding 3: Cluster offsets (storage, read-only)
/// - Binding 4: ShadowData (uniform)
/// - Binding 5: sun shadow map (texture_depth_2d_array, one layer per cascade)
/// - Binding 6: Point shadow maps (texture_depth_cube_array)
/// - Binding 7: Shadow sampler (comparison)
/// - Binding 8: EnvUniforms (uniform; all zero without an `Environment`)
/// - Binding 9: the prefiltered sky (equirect, RGBA16Float, mips = roughness)
/// - Binding 10: an HDRI sky's background (1×1 black otherwise)
/// - Binding 11: the BRDF lookup table
/// - Binding 12: the environment sampler (repeat around, clamp top/bottom)
/// - Binding 13: spot shadow maps (texture_depth_2d_array, MAX_SPOT_SHADOWS
///   layers once a spot casts; a 1×1 placeholder layer until then)
/// - Binding 14: the style buffer (`StyleParams` storage: a toon or face-shaded
///   surface's parameters, read by the instance's `flags.w`; entry 0 is PBR)
///
/// Material Bind Group (Group 1, per draw; `assets/texture.zig` builds them):
/// - Binding 0: base-colour texture (texture_2d<f32>, sRGB)
/// - Binding 1: the shared material sampler (filtering, repeat)
/// - Binding 2: metallic-roughness texture (linear, glTF packing: G/B)
/// - Binding 3: tangent-space normal map (linear)
/// - Binding 4: emissive texture (sRGB)
/// - Binding 5: a toon material's ramp (sRGB; 1×1 white when none)
/// - Binding 6: a face's SDF shadow map (linear; 1×1 white when none)
/// A draw without maps binds `default_material_bind_group` (1×1 white for the
/// colour slots, 1×1 flat normal for the normal slot), so one pipeline serves
/// textured and untextured meshes.
///
/// Pipeline variants: `LitPipelines`. Translucency
/// is source-alpha blending with the depth write off, so the translucent draws
/// must arrive sorted back-to-front (`gpu/world_renderer.zig` does the sort);
/// double-sided drops back-face culling.
const std = @import("std");
const builtin = @import("builtin");
const wgpu = @import("wgpu");
const pipeline_share = @import("pipeline_share.zig");
const passes = @import("passes.zig");
const gpu_errors = @import("gpu_errors.zig");
const gpu_types = @import("gpu_types.zig");
const texture_mod = @import("../assets/texture.zig");
const Buffer = @import("buffer.zig").Buffer;
const math = @import("../math/vec.zig");
const scene_mod = @import("../scene/scene.zig");
const cluster_mod = @import("cluster.zig");
const constants = @import("constants.zig");
const culling = @import("culling.zig");
const custom_module = @import("custom_module.zig");
const reflection_pass = @import("post_reflection_surface.zig");
const shadow_cull = @import("shadow_cull.zig");
const shadow_atlas = @import("shadow_atlas.zig");
const shadow_keep = @import("shadow_keep.zig");
const shadow_system = @import("shadow_system.zig");
const gltf = @import("../assets/gltf.zig");
const outline_normals = @import("outline_normals.zig");
const env_uniforms = @import("../environment/uniforms.zig");
const environment_maps = @import("environment_maps.zig");
const submit = @import("submit.zig");
const jobs = @import("../util/jobs.zig");
const adapter_class = @import("adapter_class.zig");
const lit_ahead = @import("lit_ahead.zig");
const software_surface = @import("software_surface.zig");
const sun_asks = @import("sun_asks.zig");
const sun_blocks_mod = @import("sun_blocks.zig");
const layered_pipeline = @import("layered_pipeline.zig");
const surface_pipeline = @import("surface_pipeline.zig");
const morph_pass = @import("morph_pass.zig");
const pipeline_builder = @import("pipeline_builder.zig");
const height_ground = @import("height_ground.zig");
const water_pipeline = @import("water_pipeline.zig");
const surface_layers = @import("../assets/surface_layers.zig");

const SceneUniforms = gpu_types.SceneUniforms;
const GpuLight = @import("../scene/light/light.zig").GpuLight;
const InstanceData = gpu_types.InstanceData;
const Vertex = @import("../scene/mesh/mesh.zig").Vertex;
const INITIAL_LIGHT_CAPACITY = constants.INITIAL_LIGHT_CAPACITY;
const TOTAL_CLUSTERS = constants.TOTAL_CLUSTERS;
const CSM_CASCADE_COUNT = constants.CSM_CASCADE_COUNT;
const MAX_SUN_CASCADES = constants.MAX_SUN_CASCADES;
const CSM_CASCADE_SIZE = constants.CSM_CASCADE_SIZE;
const MAX_SHADOW_CASTING_LIGHTS = constants.MAX_SHADOW_CASTING_LIGHTS;
const POINT_SHADOW_SIZE = constants.POINT_SHADOW_SIZE;
const MAX_SPOT_SHADOWS = constants.MAX_SPOT_SHADOWS;
const SPOT_SHADOW_SIZE = constants.SPOT_SHADOW_SIZE;
const ClusterOffset = cluster_mod.ClusterOffset;
const GpuShadowData = shadow_system.GpuShadowData;
const JOINT_DRAW_STRIDE_BYTES = constants.JOINT_DRAW_STRIDE_BYTES;
const INITIAL_JOINT_DRAW_CAPACITY = constants.INITIAL_JOINT_DRAW_CAPACITY;

/// Draw command — references a mesh and instance range.
pub const DrawCommand = struct {
    vertex_buffer: wgpu.WGPUBuffer,
    vertex_count: u32,
    index_buffer: ?wgpu.WGPUBuffer,
    index_count: u32,
    instance_buffer: wgpu.WGPUBuffer,
    instance_offset: u32,
    instance_count: u32,
    /// Where each instance was drawn last, at the same index, for a draw whose
    /// instances are not in the frame's own buffer (`gpu/kept_gather.zig`): 1.0's
    /// motion vectors draw every one of them (`gpu/mesh_velocity.zig`).
    previous_buffer: ?wgpu.WGPUBuffer = null,
    /// The roughness of the least rough of its lit instances, infinite with
    /// none, where only the GPU has them; null: read them (`isGlossy`).
    smoothest: ?f32 = null,
    /// How many of its instances the camera sees, counted from the first, where
    /// only the GPU knows (`gpu/kept_hide.zig`): the arguments of the camera's
    /// own calls, `seen_at` bytes into this buffer. Null: all of them. The
    /// shadow passes draw `instance_count` either way.
    seen_args: ?wgpu.WGPUBuffer = null,
    seen_at: u64 = 0,
    /// Group 1 (the four maps + the sampler) for the main pass; null binds the
    /// pipeline's all-fallback group (untextured).
    material_bind_group: wgpu.WGPUBindGroup = null,
    /// `material_bind_group` has a metallic-roughness map, so a pixel may be
    /// smoother than its instance's roughness says (what the screen-space
    /// reflections ask before they draw it again).
    roughness_map: bool = false,
    /// `material_bind_group` has an occlusion map that is not the red channel
    /// of its metallic-roughness one (`LitVariant.occlusion_map`).
    occlusion_map: bool = false,
    /// Both of the mesh's UV layouts (`MeshBuffer.uv_pair_buffer`), set on a
    /// draw with a map laid out by the second (`LitVariant.uv1`).
    uv_pair_buffer: ?wgpu.WGPUBuffer = null,
    /// What its instances wear over metal and roughness: a clear coat, glass
    /// (docs/RENDERING.md → "Surface layers"). Their numbers are each
    /// instance's entry of `LayeredPipelines.upload`, named by `flags.w`.
    layers: surface_layers.LayerSet = .empty,
    /// The maps of those layers, if they have any.
    layer_textures: ?*layered_pipeline.LayerTextures = null,
    /// What its surfaces are beyond their maps: depth from a height map
    /// (docs/RENDERING.md → "Depth in a surface"). Their numbers are each
    /// instance's entry of `SurfacePipelines.upload`, named by `flags.w`.
    surface: surface_pipeline.PartSet = .empty,
    /// The mask and the vertex colours of what lies on it (docs/RENDERING.md →
    /// "Wear").
    wear: surface_pipeline.WearMaps = .{},
    /// A height-mapped terrain's materials (docs/RENDERING.md → "Ground
    /// materials"): drawn through `GroundPipelines` with this group 3, or
    /// null for every other surface.
    ground: ?*const height_ground.Ground = null,
    /// Water one sees into (docs/RENDERING.md → "Water one sees into"), or null for
    /// every other surface. This draw is its place among the blended ones and no
    /// more: `gpu/world_water.zig` draws it, pixel by pixel.
    water: ?*const water_pipeline.Surface = null,

    /// Whether the shadow passes draw this command (`MeshRenderer.cast_shadows`).
    cast_shadows: bool = true,
    /// The light goes through it all the same, as through a window: of what is
    /// drawn of the casters it is only in the map that stops the rain.
    lets_light: bool = false,
    /// Alpha-blended: drawn with the depth write off, after every opaque draw.
    /// The caller is responsible for the back-to-front order.
    translucent: bool = false,
    /// An instanced coat. Its colour slot holds UV edge samples.
    fur: bool = false,
    /// Depth samples for an instanced coat.
    fur_shadow_layers: u8 = 0,
    /// Its undercoat alone, for the pass that draws that (`fur_pipeline.Pipelines.encodeUndercoat`).
    undercoat_group: wgpu.WGPUBindGroup = null,
    /// Draw back faces too (`Material.double_sided`).
    double_sided: bool = false,
    /// An instance of this draw has a toon or face-shaded material, so it
    /// needs the pipeline that can shade one (`LitVariant.toon`). Left true
    /// by a caller who does not know: that costs time, never the picture.
    toon: bool = true,
    /// An instance of this draw may leave pixels of its triangles undrawn: an
    /// alpha test, or the occluder fade. Left true by a caller who does not
    /// know: that costs time too (`LitVariant.holes`), never the picture.
    holes: bool = true,
    /// **0 means no alpha test.** Above 0 the shadow pass uses its cutout
    /// pipeline for this draw, sampling `material_bind_group`'s base colour and
    /// discarding below the cutoff, so a leaf card casts the leaf's shadow
    /// rather than the quad's (docs/RENDERING.md → "Materials").
    alpha_cutoff: f32 = 0,
    /// Skinned animation (docs/RENDERING.md → "Animation"): the second vertex
    /// buffer (joints + weights, `gltf.SkinVertex` layout, one entry per
    /// `vertex_count`), or null to draw through the unskinned pipeline at rest
    /// pose.
    skin_vertex_buffer: ?wgpu.WGPUBuffer = null,
    /// Byte offset into the shared joint storage buffer this draw's joint
    /// matrices were written at (a multiple of `constants.JOINT_DRAW_STRIDE_BYTES`).
    /// Ignored when `skin_vertex_buffer` is null.
    joint_offset: u32 = 0,
    /// For the motion vectors (docs/RENDERING.md → "Motion vectors"): the mesh's
    /// vertices as the last frame drew them, when its shape changed since.
    previous_vertex_buffer: ?wgpu.WGPUBuffer = null,
    /// And where its joints were in the last frame's joint buffer, when its
    /// pose changed since.
    previous_joint_offset: ?u32 = null,
    /// Out of the camera's view but able to throw a shadow into it
    /// (docs/RENDERING.md → "Culling"): the shadow passes draw it, the main
    /// pass skips it.
    shadow_only: bool = false,
    /// Where in the world all of it is, for the shadow maps that are kept
    /// (`gpu/world_shadows.zig`); null: it may be anywhere.
    shadow_box: ?culling.Box = null,
    /// An outline draw's hull normals (`MeshBuffer.outline_normal_buffer`);
    /// set on every draw `renderOutlines` is handed, unused by the main pass.
    outline_normal_buffer: ?wgpu.WGPUBuffer = null,
    /// Group 0 for this draw in the main and translucent passes: a
    /// reflection probe's variant (`sceneBindGroupWith`), or null for the
    /// scene's own (docs/RENDERING.md → "Reflection probes").
    scene_bind_group: ?wgpu.WGPUBindGroup = null,
    /// The mesh's `COLOR_0` as unorm8x4, one per vertex (`MeshBuffer.color_buffer`):
    /// the outline pass's and a custom material's colour slot. Null: no
    /// vertex colours (the pass then binds any buffer and reads none of it).
    color_buffer: ?wgpu.WGPUBuffer = null,
    /// A custom material's own pipelines (docs/RENDERING.md → "Custom
    /// materials"), drawn instead of the PBR variant; owned by the renderer's
    /// cache, alive for the frame.
    custom: ?*CustomPipelines = null,
    /// **A GPU-driven draw** (docs/SCALE.md → "Drawing"): a crowd whose
    /// instances a compute pass culled and counted this frame. The pass draws
    /// it through `drawIndexedIndirect` (or `drawIndirect`) with its own
    /// pipelines and group; `instance_*` are unused by the passes (the count
    /// is the GPU's; `instance_count` holds the last one read back, for the
    /// frame's stats only). Owned by `gpu/crowd_draw.zig`, alive for the frame.
    indirect: ?*const IndirectDraw = null,

    /// Whether it is glass: drawn over a copy of the opaque picture
    /// (`ForwardPipeline.renderSeeThrough`), not with it.
    pub fn seesThrough(self: *const DrawCommand) bool {
        return self.layers.contains(.transmission);
    }
};

/// The instanced call of a pass that draws what the camera sees: its buffers
/// are set, but for the indices.
pub fn encodeSeen(pass: wgpu.WGPURenderPassEncoder, draw: *const DrawCommand) void {
    if (draw.index_buffer) |indices| wgpu.wgpuRenderPassEncoderSetIndexBuffer(pass, indices, wgpu.WGPUIndexFormat_Uint32, 0, @as(u64, draw.index_count) * @sizeOf(u32));
    if (draw.seen_args) |arguments| {
        if (draw.index_buffer != null) {
            wgpu.wgpuRenderPassEncoderDrawIndexedIndirect(pass, arguments, draw.seen_at);
        } else wgpu.wgpuRenderPassEncoderDrawIndirect(pass, arguments, draw.seen_at);
    } else if (draw.index_buffer != null) {
        wgpu.wgpuRenderPassEncoderDrawIndexed(pass, draw.index_count, draw.instance_count, 0, 0, 0);
    } else wgpu.wgpuRenderPassEncoderDraw(pass, draw.vertex_count, draw.instance_count, 0, 0);
}

/// One caster list per cascade, one shared by lamps and one shared by the
/// four tiles of the sun's extra page (docs/SCALE.md → "Drawing").
pub const lamp_list: u32 = MAX_SUN_CASCADES;
pub const under_list: u32 = lamp_list + 1;
pub const indirect_shadow_lists: u32 = under_list + 1;

/// How finely a map of shadows keeps the depth. The maps that a hair asks have two bytes a texel (`ForwardPipeline.CoatMaps`), or a sun
/// with four at `high` took 320 MB for them. A pipeline draws into maps of one kind alone.
pub const MapDepth = enum {
    whole,
    short,

    pub const count = @typeInfo(MapDepth).@"enum".field_names.len;

    pub fn format(self: MapDepth) wgpu.WGPUTextureFormat {
        return switch (self) {
            .whole => wgpu.WGPUTextureFormat_Depth32Float,
            .short => wgpu.WGPUTextureFormat_Depth16Unorm,
        };
    }
};

/// The pipelines of the casters that have rows of instances: `[skinned][cutout]`.
const ShadowPipelines = [2][2]wgpu.WGPURenderPipeline;

/// What a pass needs to draw a GPU-driven draw (`DrawCommand.indirect`).
pub const IndirectDraw = struct {
    /// The main pass's pipelines, `[hdr]` — built for this frame's target by
    /// the draw's owner; group 0 and 1 are the forward pipeline's layouts.
    main: [2]?wgpu.WGPURenderPipeline,
    /// Group 2 of the main pass.
    main_group: wgpu.WGPUBindGroup,
    /// The indirect arguments, and where the main pass's are.
    args: wgpu.WGPUBuffer,
    main_offset: u64,
    /// Indexed (`drawIndexedIndirect` over the draw's index buffer) or a
    /// vertex-pulled card (`drawIndirect`, no vertex buffer).
    indexed: bool = true,
    /// The depth-only pipeline (group 0 the shadow pass's light, group 1
    /// `shadow_groups[list]`) for each kind of map, or null: the draw casts no shadow.
    /// Its owner has those for the maps of a hair once there are such maps.
    shadow: ?*const [MapDepth.count]?wgpu.WGPURenderPipeline = null,
    shadow_groups: [indirect_shadow_lists]wgpu.WGPUBindGroup = @splat(null),
    shadow_offsets: [indirect_shadow_lists]u64 = @splat(0),
    /// The depth of what the camera sees and the way it faces (group 0 its matrix, group 1
    /// `main_group`), for the picture of the bounced light, or null: it isn't in there and has the
    /// light in the air.
    seen: ?wgpu.WGPURenderPipeline = null,
    /// What the velocity pass draws it with, on frames that have one.
    motion: ?IndirectMotion = null,
    /// For a view of what the picture costs (`gpu/frame_views.zig`): which of
    /// the crowd's vertex stages it is, whether the crowd has a coarser one,
    /// and how many copies each shadow list had when they were last counted.
    stage: enum { mesh, vat, vat_lod, card } = .mesh,
    has_further: bool = false,
    shadow_copies: [indirect_shadow_lists]u32 = @splat(0),
};

/// A GPU-driven draw in the motion vectors (`gpu/velocity_pass.zig`): what its
/// vertex stage does, and the group with every instance's place on the last
/// frame (`gpu/crowd_motion.zig`).
pub const IndirectMotion = struct {
    shape: enum { mesh, animated, animated_lod, card },
    places: wgpu.WGPUBindGroup,
};

/// A joint buffer, the group that binds it, and how many draws fit in it.
pub const JointStore = struct {
    buffer: wgpu.WGPUBuffer,
    group: wgpu.WGPUBindGroup,
    capacity: u32,

    pub fn release(self: *JointStore) void {
        wgpu.wgpuBindGroupRelease(self.group);
        wgpu.wgpuBufferRelease(self.buffer);
    }
};

/// What a custom material's pipelines are made for, whatever the kind of picture.
pub const CustomShape = struct {
    skinned: bool,
    double_sided: bool = false,
    /// For frames with light probes (`ForwardPipeline.probes`).
    probes: bool = false,
    /// The shader throws pixels away where it likes: those aren't in the depth the picture of
    /// the bounced light is made from (`light_depth.zig`), so it takes the light in the air.
    cuts: bool = false,
    /// A soft sun shines, and the module has its rays.
    soft_sun: bool = false,
};

/// One compiled module shared by the main and optional reflection stages.
pub const CustomModule = struct {
    module: wgpu.WGPUShaderModule,
    mirrors: bool,
};

/// The pipelines a custom material compiled to (docs/RENDERING.md → "Custom
/// materials"): the LDR and HDR twins for one shader file, unskinned or
/// skinned, and its optional reflection pipeline. Built by
/// `buildCustomPipelines`, owned by the caller.
pub const CustomPipelines = struct {
    /// `[hdr]`. Null on a card whose driver compiles slowly
    /// (`ForwardPipeline.sparing`) while no picture of that kind was drawn.
    kinds: [2]wgpu.WGPURenderPipeline,
    /// Null for a shader without `mirror`, and on such a card while no camera
    /// mirrored the screen.
    mirror: wgpu.WGPURenderPipeline = null,
    shape: CustomShape,
    /// What those that are not there are made from.
    rest: ?Rest = null,
    /// `kinds` draw a hard sun alone (`sun_asks.Suns`), and these a soft one.
    soft: ?SoftSun = null,

    /// Made behind the frames once the scene's sun has turned soft.
    const SoftSun = struct {
        /// `[hdr]`.
        kinds: [2]pipeline_builder.Slot = @splat(.{}),
        /// `[hdr]`: the compiler took the file with a hard sun's part alone.
        refused: [2]bool = @splat(false),
        /// And whoever plays was told.
        said: bool = false,
        builder: *pipeline_builder.Builder,
        /// The game's file.
        source: []u8,
        allocator: std.mem.Allocator,
    };

    const Rest = struct {
        module: wgpu.WGPUShaderModule,
        /// The module has a mirror's stage too.
        mirrors: bool,
        allocator: std.mem.Allocator,
        instance: ?wgpu.WGPUInstance,
    };

    /// Its file changed: the device need not keep what was made of it.
    pub fn forget(self: *const CustomPipelines) void {
        for (self.kinds) |kind| pipeline_share.forgetShaderOf(kind);
    }

    /// Nothing is left to make.
    pub fn isWhole(self: *const CustomPipelines, mirrors: bool) bool {
        return self.kinds[0] != null and self.kinds[1] != null and (!mirrors or self.mirror != null);
    }

    /// It mirrors the screen, or will once its draw is made ready: a frame says
    /// what it reflects before that.
    pub fn mayMirror(self: *const CustomPipelines) bool {
        return self.mirror != null or (self.rest != null and self.rest.?.mirrors);
    }

    pub fn deinit(self: *CustomPipelines) void {
        for (self.kinds) |kind| if (kind != null) pipeline_share.releaseRenderPipeline(kind);
        if (self.mirror) |mirror| pipeline_share.releaseRenderPipeline(mirror);
        if (self.rest) |rest| pipeline_share.releaseShaderModule(rest.module);
        if (self.soft) |*soft| {
            for (&soft.kinds) |*slot| soft.builder.drop(slot);
            soft.allocator.free(soft.source);
        }
        self.* = undefined;
    }

    /// What a draw goes through under a sun of that kind, or null: the compiler
    /// refused it.
    pub fn under(self: *const CustomPipelines, soft_sun: bool, hdr: bool) wgpu.WGPURenderPipeline {
        if (soft_sun) if (self.soft) |soft| if (soft.kinds[@intFromBool(hdr)].pipeline) |there| return there;
        return self.kinds[@intFromBool(hdr)];
    }
};

/// What `buildCustomPipelines` answers: the pipelines, and what the compiler
/// says of the shader. **Not to be drawn with before it has said so**: a frame
/// with a pipeline that was refused in it is refused whole by a browser.
pub const CustomBuild = struct {
    pipelines: CustomPipelines,
    answer: *ShaderAnswer,

    pub fn deinit(self: *CustomBuild) void {
        self.pipelines.deinit();
        self.answer.release();
        self.* = undefined;
    }
};

/// The most detail levels a mesh keeps beside the full one (docs/ASSETS.md →
/// "Detail levels").
pub const most_levels = 6;
pub const most_scatter_levels = most_levels + @import("../assets/scatter_levels.zig").most;

/// A detail level on the GPU: fewer triangles over the mesh's own vertices.
pub const MeshLevel = struct {
    index_buffer: wgpu.WGPUBuffer,
    index_count: u32,
    /// How far it strays from the full mesh, in the mesh's units.
    err: f32,
};

/// Uploaded mesh on GPU — vertex and index buffers.
pub const MeshBuffer = struct {
    vertex_buffer: wgpu.WGPUBuffer,
    vertex_count: u32,
    index_buffer: ?wgpu.WGPUBuffer,
    index_count: u32,
    /// The skinned pipeline's second vertex buffer, when the primitive this
    /// buffer came from is skinned (`assets/cache.zig` uploads it alongside
    /// the geometry, from `Primitive.skin_vertices`).
    skin_vertex_buffer: ?wgpu.WGPUBuffer = null,
    /// The primitive's `COLOR_0` as unorm8x4, one entry per vertex, when the
    /// file painted one (`uploadVertexColorsTo`; docs/RENDERING.md → "Outlines").
    color_buffer: ?wgpu.WGPUBuffer = null,
    /// Both UV layouts as float32x4, one per vertex, when the primitive has a
    /// second one (`uploadUvPairsTo`): what the `uv1` pipelines read in place
    /// of the vertex's own.
    uv_pair_buffer: ?wgpu.WGPUBuffer = null,
    /// The hull's position-smoothed normals as float32x3, one per vertex
    /// (`uploadOutlineNormalsTo`, `gpu/outline_normals.zig`), for a mesh a
    /// `MeshRenderer` can name; the outline pass skips a mesh without them.
    outline_normal_buffer: ?wgpu.WGPUBuffer = null,
    /// The vertices as the last frame drew them, of a mesh rewritten since (a
    /// morph, water, cloth); not owned (`gpu/world_motion.zig`).
    previous_vertex_buffer: ?wgpu.WGPUBuffer = null,
    /// Its detail levels, finest first: `levels[0..level_count]`.
    levels: [most_scatter_levels]MeshLevel = undefined,
    level_count: u8 = 0,
    /// Ordinary draws stop at level_count. Scattered copies can go further.
    extra_count: u8 = 0,
    /// Pictures a unit of each UV layout (`assets/uv_density.zig`): what says
    /// which levels of its textures it needs. 0: all of them.
    uv_density: [2]f32 = .{ 0, 0 },
    /// The least u and v of its first UV layout, then the most: where a surface
    /// with depth ends (`Material.depth_cut`).
    uv_bounds: [4]f32 = .{ 0, 0, 1, 1 },
    /// Its box at rest, for a skinned mesh: that one is drawn without bounds.
    rest_box: ?culling.Box = null,
    /// Where a morphed copy's vertices are at rest, three numbers each, for a
    /// wear that stays on its skin (`SurfaceWear.moves`).
    rest_positions: wgpu.WGPUBuffer = null,
    /// The primitive's shapes as the pass that wears them reads them, when there
    /// is much to move (`gpu/morph_pass.zig`).
    shapes: ?morph_pass.Moves = null,

    pub fn allLevels(self: *const MeshBuffer) []const MeshLevel {
        return self.levels[0 .. self.level_count + self.extra_count];
    }

    pub fn deinit(self: *MeshBuffer) void {
        for (self.allLevels()) |level| wgpu.wgpuBufferRelease(level.index_buffer);
        wgpu.wgpuBufferRelease(self.vertex_buffer);
        if (self.index_buffer) |ib| {
            wgpu.wgpuBufferRelease(ib);
        }
        if (self.skin_vertex_buffer) |sb| {
            wgpu.wgpuBufferRelease(sb);
        }
        if (self.color_buffer) |cb| {
            wgpu.wgpuBufferRelease(cb);
        }
        if (self.outline_normal_buffer) |ob| {
            wgpu.wgpuBufferRelease(ob);
        }
        if (self.uv_pair_buffer) |ub| {
            wgpu.wgpuBufferRelease(ub);
        }
        if (self.shapes) |*moves| moves.release();
    }
};

/// Entries the style buffer (group 0, binding 14) starts with; grown by
/// `ensureStyleCapacity` before a frame's probe groups are made.
pub const initial_style_capacity: u32 = 64;

/// Bytes between two shadow passes' uniform slots: `minUniformBufferOffsetAlignment`
/// is 256 or less on every real wgpu backend (the reasoning
/// `constants.JOINT_DRAW_STRIDE_BYTES` uses), so no device-limit query.
pub const shadow_pass_slot_stride: u32 = 256;

/// The most shadow matrices in one frame: every sun cascade, four height bands, all six
/// faces of every budgeted point light and every budgeted spot.
pub const max_shadow_passes: u32 = MAX_SUN_CASCADES + 4 + MAX_SHADOW_CASTING_LIGHTS * 6 + MAX_SPOT_SHADOWS;

/// This frame's shadow-pass view-projections, one per 256-byte slot, in the
/// order the passes are recorded — written with ONE `wgpuQueueWriteBuffer`
/// before any pass is recorded.
const ShadowPassSlots = struct {
    bytes: [max_shadow_passes * shadow_pass_slot_stride]u8 = @splat(0),
    count: u32 = 0,

    fn add(self: *ShadowPassSlots, view_proj: math.Mat) void {
        std.debug.assert(self.count < max_shadow_passes);
        const matrix = math.matToBytes(view_proj);
        @memcpy(self.bytes[self.count * shadow_pass_slot_stride ..][0..matrix.len], &matrix);
        self.count += 1;
    }
};

/// A map from above as the lit shader reads it.
pub const RainMap = struct {
    buffer: wgpu.WGPUBuffer,
    size: u64,
    /// Which map it is of all ever made: a new buffer can stand at an old
    /// one's address.
    made: u32 = 0,
};

/// Pipeline configuration.
pub const ForwardConfig = struct {
    shadow_map_size: u32 = constants.DEFAULT_SHADOW_MAP_SIZE,
    clear_color: [4]f64 = .{ 0.05, 0.05, 0.08, 1.0 },
};

/// How a scene's `Weather` shows on what is lit (docs/RENDERING.md → "Wet and
/// snowed-on ground").
pub const Weathering = enum(u2) {
    /// The scene has none, and the shader holds nothing of it.
    none = 0,
    /// Darker and smoother, and white: a card that shares the computer's memory
    /// has no time for more.
    plain = 1,
    /// Puddles, their rings, snow in patches, a soft edge under a roof.
    full = 2,
};

/// One lit pipeline: which draws go through it.
pub const LitVariant = packed struct(u13) {
    /// With toon and face shading. A GPU gives every pixel the registers of
    /// the shader's worst path, so that code costs a PBR pixel a third of its
    /// time without running: a draw with no toon material goes without it
    /// (docs/RENDERING.md → "What a lit pixel costs"). A variant with it draws
    /// PBR as well, so it can always stand in.
    toon: bool,
    /// With the `discard`s: the alpha test and the occluder fade. A shader
    /// that may throw its pixel away has to run before that pixel's depth is
    /// written, so what is drawn behind it meanwhile is shaded for nothing,
    /// whether or not anything is ever thrown away. A draw that cannot
    /// (`DrawCommand.holes`) goes without; a variant with them can always
    /// stand in. Translucent draws write no depth and always keep them.
    holes: bool = true,
    skinned: bool = false,
    /// `fs_main_hdr` into `hdr_format` (linear, for post-processing), not
    /// `fs_main` into the surface's.
    hdr: bool = false,
    /// Source-alpha blending with the depth write off.
    translucent: bool = false,
    /// No back-face culling.
    double_sided: bool = false,
    /// The mesh brings a second UV layout (`MeshBuffer.uv_pair_buffer`) and
    /// some of its maps are laid out by it. Off, no pixel asks which.
    uv1: bool = false,
    /// The occlusion is a texture of its own. Off, it is the red channel of
    /// the metallic-roughness map, which the pixel has read anyway.
    occlusion_map: bool = false,
    /// The light from around comes from the light probes
    /// (`ForwardPipeline.probes`). Off, no pixel carries any of their code.
    probes: bool = false,
    /// The scene has a `Weather`, which wets this and snows on it. Off, the
    /// shader holds nothing of the weather. What blends goes without: rain on
    /// glass or on water is not seen as wet glass.
    weather: Weathering = .none,
    /// The scene's sun has a size, and a pixel asks the blocks of its map
    /// before it reads the map (`gpu/sun_blocks.zig`). Off, the shader holds
    /// nothing of the blocks. Either draws both kinds of sun, and the same
    /// picture: one stands in for the other until that is made. But where the
    /// driver compiles slowly the one without has none of a soft sun's rays
    /// (`PipelineBase.suns`), and as long as it stands in edges are hard.
    soft_sun: bool = false,
    /// A hard sun's own, with none of a soft one's rays whatever the card: a GPU gives every pixel the registers of the shader's worst
    /// path, and that was theirs (docs/RENDERING.md → "What a lit pixel costs"). It draws what the one without this does, to the
    /// byte, and that draws until it is there (`ForwardPipeline.ensureDrawn`).
    lean: bool = false,

    /// Whether a scene with this weather and this sun, and with light probes or
    /// without, draws with it: another's may be noted from before one of them changed.
    pub fn suits(self: LitVariant, weathered: Weathering, probes: bool, soft_sun: bool) bool {
        return self.probes == probes and self.soft_sun == soft_sun and (self.translucent or self.weather == weathered);
    }

    /// The one that can stand in for it.
    pub fn underOtherSun(self: LitVariant) LitVariant {
        var other = self;
        other.soft_sun = !self.soft_sun;
        other.lean = false;
        return other;
    }

    /// What a hard sun has of its own in the place of it.
    pub fn leaned(self: LitVariant) LitVariant {
        var own = self;
        own.lean = !self.soft_sun;
        return own;
    }
};

/// Every pipeline built from `pbr.wgsl`, each made the first time something
/// asks for it and kept, by `LitVariant`.
pub const LitPipelines = struct {
    table: [1 << @bitSizeOf(LitVariant)]?wgpu.WGPURenderPipeline = @splat(null),
    /// Parsed once for all of them.
    modules: LitModules = .{},
    /// The variants without toon and without holes are there
    /// (`ForwardPipeline.warmUp`). Until then every draw goes through those
    /// with them, so a host that never warms up (the browser's) compiles what
    /// it always did, and never stalls on a game's first toon material.
    plain_ready: bool = false,
    /// The same of the variants with light probes, made when those first are on.
    probes_ready: bool = false,
    /// How many have been made. Each is a full compile in a browser's GPU
    /// process, which the first seconds of a web game wait on.
    built: u32 = 0,

    /// Take in one that was made elsewhere, for good.
    pub fn put(self: *LitPipelines, v: LitVariant, made: wgpu.WGPURenderPipeline) void {
        const place = self.slot(v);
        if (place.* != null) return pipeline_share.releaseRenderPipeline(made);
        place.* = made;
        self.built += 1;
    }

    fn slot(self: *LitPipelines, v: LitVariant) *?wgpu.WGPURenderPipeline {
        return &self.table[@as(@typeInfo(LitVariant).@"struct".backing_integer.?, @bitCast(v))];
    }

    /// The pipeline `v` names, or null before it was first asked for.
    pub fn get(self: *const LitPipelines, v: LitVariant) ?wgpu.WGPURenderPipeline {
        return @constCast(self).slot(v).*;
    }

    /// The pipeline a draw that asks for `v` goes through: its own, or while
    /// that is not there the one for the other kind of sun.
    pub fn standing(self: *const LitPipelines, v: LitVariant) ?wgpu.WGPURenderPipeline {
        return self.get(v) orelse self.get(v.underOtherSun());
    }

    /// The same, but under a hard sun its own (`LitVariant.lean`) where that is there.
    pub fn drawn(self: *const LitPipelines, v: LitVariant) ?wgpu.WGPURenderPipeline {
        return self.get(v.leaned()) orelse self.standing(v);
    }

    fn deinit(self: *LitPipelines) void {
        for (self.table) |built| {
            if (built) |pipeline| pipeline_share.releaseRenderPipeline(pipeline);
        }
        self.modules.deinit();
        self.* = .{};
    }
};

/// The modules of one lit shader: for both suns or a hard one alone, unskinned
/// and skinned, each parsed when the first pipeline asks.
pub const LitModules = struct {
    made: [2][2]wgpu.WGPUShaderModule = @splat(@splat(null)),

    pub fn place(self: *LitModules, suns: sun_asks.Suns, skinned: bool) *wgpu.WGPUShaderModule {
        return &self.made[@backingInt(suns)][@intFromBool(skinned)];
    }

    pub fn deinit(self: *LitModules) void {
        for (self.made) |of_suns| for (of_suns) |module| if (module != null) pipeline_share.releaseShaderModule(module);
        self.* = .{};
    }
};

/// Work recorded after a frame's shadow passes and before its main pass, in
/// the same submit.
pub const AfterShadows = struct {
    context: *anyopaque,
    record: *const fn (*anyopaque, wgpu.WGPUCommandEncoder, *const ForwardPipeline) void,
};

/// What is recorded of a frame and not submitted yet. After a piece of it that a GPU error dropped the rest is dropped as
/// well, as if it were one (docs/RENDERING.md → "GPU errors"): the target keeps what it had, and shows no half of a picture.
pub const Submitting = struct {
    encoder: wgpu.WGPUCommandEncoder,
    /// Whether all of what was before that reached the queue.
    arrived: bool = true,

    /// Submit it, and go on in another one: the driver gives each of them the time that it has for one.
    pub fn cut(self: *Submitting, device: wgpu.WGPUDevice, queue: wgpu.WGPUQueue) void {
        self.end(queue);
        self.encoder = createEncoder(device);
    }

    fn end(self: *Submitting, queue: wgpu.WGPUQueue) void {
        if (self.arrived) {
            self.arrived = submit.submitEncoderChecked(queue, self.encoder, "frame");
        } else wgpu.wgpuCommandEncoderRelease(self.encoder);
    }
};

/// The light's picture, the last thing before the main pass: it may submit the frame up to there, in several pieces.
pub const LightStep = struct {
    context: *anyopaque,
    record: *const fn (*anyopaque, *Submitting, *const ForwardPipeline) void,
};

/// What is drawn over a picture in the middle of a frame, in a submit of its own.
pub const Over = struct {
    context: *anyopaque,
    draw: *const fn (context: *anyopaque, target: wgpu.WGPUTextureView) void,
};

/// A sky drawn in place of the plain one: its pipeline, for the frame's own
/// target format, and its group 1.
pub const SkyInstead = struct {
    pipeline: wgpu.WGPURenderPipeline,
    group: wgpu.WGPUBindGroup,
};

/// Forward rendering pipeline with instancing, clustered lighting, and multi-shadow.
pub const ForwardPipeline = struct {
    device: wgpu.WGPUDevice,
    queue: wgpu.WGPUQueue,

    lit: LitPipelines = .{},
    /// The pipelines of surfaces with layers; empty until one is drawn.
    layered: layered_pipeline.LayeredPipelines = .{},
    /// This frame's lit surfaces take the light from around from the light
    /// probes, whose texture stands at binding 11 (`gpu/light_probes.zig`).
    /// `useProbes` sets it.
    probes: bool = false,
    /// The pipelines of surfaces with depth; empty until one is drawn.
    surfaced: surface_pipeline.SurfacePipelines = .{},
    /// The pipelines of terrains with ground materials; empty until one is drawn.
    ground: height_ground.GroundPipelines = .{},
    /// The pipelines of water one sees into; empty until some is drawn.
    water: water_pipeline.WaterPipelines = .{},
    /// Makes pipelines beside the frame in a live window: those of depth, wear and lit decals, and whatever
    /// a sun that turns soft asks for.
    builder: pipeline_builder.Builder = .{},
    /// The driver takes seconds for one lit pipeline: a frame has only those made
    /// that it draws with, and the rest come behind it (`gpu/lit_ahead.zig`).
    sparing: bool = false,
    /// Windows draws in software: its driver gets a soft sun's rays wrong in some shaders of a game's own
    /// (`keepsHardSun`), and in the ground's (`height_ground.sunsOf`).
    misreads_rays: bool = false,
    /// What the device was made on as this was begun (`software_surface.fits`).
    begun_on: software_surface.Driver = .unnamed,
    ahead: lit_ahead.Plan = .{},
    /// The picture that is drawn now goes through post-processing
    /// (`WorldRenderer.render` says): the kind of a custom material it needs.
    picture_hdr: bool = false,
    /// And its camera mirrors the screen (`PostProcess.ssr`): on a slow card the
    /// mirror of a custom material is made for such a picture alone.
    picture_mirrors: bool = false,
    /// What throws a shadow. The skinned ones follow the animated pose rather than the
    /// file's rest pose. The cutout ones have a fragment stage that samples the base
    /// colour and discards below the instance's cutoff (the material is group 2 of a
    /// skinned one): only cutout draws use them, so an ordinary shadow never runs a
    /// fragment shader.
    shadow_pipelines: ShadowPipelines,
    /// The same for the maps a hair asks, made with the first of them.
    short_shadow_pipelines: ?ShadowPipelines = null,
    /// The sky pass (docs/RENDERING.md → "Environment"): one full-screen
    /// triangle drawn first in the main pass, depth compare Always and no
    /// depth write. LDR and HDR, like the mesh pipelines; only a scene with
    /// an `Environment` draws it.
    sky_pipeline: wgpu.WGPURenderPipeline,
    sky_pipeline_hdr: ?wgpu.WGPURenderPipeline = null,
    /// What this frame puts between its shadow passes and its main pass, and
    /// the sky it draws in place of the plain one (`gpu/world_air.zig`): set
    /// before `renderWithSky`, which takes them.
    after_shadows: ?AfterShadows = null,
    sky_instead: ?SkyInstead = null,
    /// The clouds' own (`gpu/world_clouds.zig`): recorded after those, and
    /// drawn over the sky and every solid thing.
    before_main: ?AfterShadows = null,
    over_sky: ?SkyInstead = null,
    /// The rain's own (`gpu/world_downfall.zig`), after both.
    last_before_main: ?AfterShadows = null,
    /// The picture of the light that has bounced (`gpu/light_picture.zig`), right before the
    /// main pass, whose surfaces read it.
    light_step: ?LightStep = null,
    /// This frame's scene has a `Weather` (`LitVariant.weather`), and what is
    /// out in it is wet enough to mirror (`post_reflection_surface.zig`).
    weathered: Weathering = .none,
    /// The scene's sun has a size (`world_shadows.chooseSun`): which pipelines are made for it.
    soft_sun: bool = false,
    /// A person watches these frames (`WorldRenderer.render` says): none waits for a
    /// pipeline while the one for the other kind of sun stands in.
    watched: bool = false,
    /// These frames are drawn to be measured (`WorldRenderer.measured`).
    measured: bool = false,
    /// This card draws faster with a hard sun's lean pipelines (`Adapter.gainsByLean`).
    leans: bool = true,
    /// The first frame of a scene, which may take its time.
    new_scene: bool = false,
    wet: bool = false,
    rain_map: ?RainMap = null,
    fur: @import("fur_pipeline.zig").Pipelines = .{},
    /// The outline pass's pipelines (docs/RENDERING.md → "Outlines"),
    /// `[skinned][hdr]`, each built the first frame an outline of that kind is
    /// drawn (`ensureOutlinePipeline`).
    outline_pipelines: [2][2]?wgpu.WGPURenderPipeline = .{ .{ null, null }, .{ null, null } },
    /// The frame's style buffer (`gpu_types.StyleParams`, group 0 binding 14;
    /// docs/RENDERING.md → "Toon shading"): entry 0 is PBR and never read.
    style_buffer: wgpu.WGPUBuffer,
    /// Capacity in entries; `ensureStyleCapacity` grows it 2x.
    style_capacity: u32,
    /// The HDR intermediate's format, for the variants built on first use.
    hdr_format: wgpu.WGPUTextureFormat,
    /// The final target's format, for the skinned LDR variant.
    surface_format: wgpu.WGPUTextureFormat,
    /// `EnvUniforms` (group 0, binding 8), rewritten every frame — all zero
    /// for a scene with no `Environment`, which is the shaders' signal to keep
    /// the path they had before one existed.
    env_uniform_buffer: wgpu.WGPUBuffer,
    /// Something toon is in this picture: the next one has what such surfaces ask the light probes worked out before (`bounced_light.toonTold`).
    drew_toon: bool = false,
    /// Repeat around (a panorama wraps), clamp top and bottom, trilinear.
    env_sampler: wgpu.WGPUSampler,
    /// A 1×1 black map bound to bindings 9–11 until a scene has an
    /// `Environment` (a scene without one never samples them).
    env_placeholder: environment_maps.GpuTexture,
    /// The views bindings 9, 10 and 11 hold right now (borrowed from
    /// `gpu/environment_maps.zig` or the placeholder). `bindEnvironmentMaps`
    /// rebuilds the scene bind group only when one of them changes.
    env_views: [3]wgpu.WGPUTextureView,
    /// Which build of the maps `env_views` came from (`bindEnvironmentMaps`).
    env_generation: u32 = 0,
    /// Moves every time the scene bind group is rebuilt (a grown light
    /// buffer, a new shadow map, new environment maps): a reflection probe's
    /// variant of it (`sceneBindGroupWith`) is rebuilt when this moves.
    scene_group_generation: u64 = 0,
    /// Side of the sun's shadow map right now — `ensureSunShadowSize` follows
    /// the scene's `Environment.shadow_quality` (4096 without one).
    sun_shadow_size: u32 = CSM_CASCADE_SIZE,
    /// Layers of the sun's map right now: one per cascade the sun asks for
    /// (`Light.shadow_cascades`, docs/RENDERING.md → "Cascades").
    sun_shadow_layers: u32 = CSM_CASCADE_COUNT,
    /// How many textures there have been for the sun's maps: a new one may have the address of the last.
    sun_shadow_made: u32 = 0,
    /// What is known of the sun's map in blocks, for a sun with a size.
    sun_blocks: sun_blocks_mod.SunBlocks,
    /// Whether a game's own shader looks into the sun's map itself.
    sun_map_read: bool = false,

    // Bind groups
    scene_bind_group_layout: wgpu.WGPUBindGroupLayout,
    scene_bind_group: wgpu.WGPUBindGroup,
    shadow_bind_group_layout: wgpu.WGPUBindGroupLayout,
    shadow_bind_group: wgpu.WGPUBindGroup,
    /// Group 1 layout every material bind group (`assets/texture.zig`) targets.
    material_bind_group_layout: wgpu.WGPUBindGroupLayout,
    /// The sampler every mesh/particle material map is read through.
    material_sampler: wgpu.WGPUSampler,
    /// The sampler a `Sprite`/`Tilemap` asks for with `filter = "nearest"`.
    material_sampler_nearest: wgpu.WGPUSampler,
    /// The sampler of the marks that effects leave (`Filter.lying`).
    material_sampler_lying: wgpu.WGPUSampler,
    /// 1×1 fallbacks for the unbound slots of a material.
    white_texture: texture_mod.Texture,
    flat_normal_texture: texture_mod.Texture,
    /// Bound for draws with no maps at all (every slot a fallback).
    default_material_bind_group: wgpu.WGPUBindGroup,

    // Buffers
    uniform_buffer: wgpu.WGPUBuffer,
    light_buffer: wgpu.WGPUBuffer,
    light_buffer_capacity: u32,
    cluster_indices_buffer: wgpu.WGPUBuffer,
    cluster_indices_capacity: u32,
    cluster_offsets_buffer: wgpu.WGPUBuffer,
    shadow_data_buffer: wgpu.WGPUBuffer, // GpuShadowData uniform
    shadow_atlas_buffer: wgpu.WGPUBuffer, // GpuAtlas uniform
    shadow_pass_uniform_buffer: wgpu.WGPUBuffer, // one light VP per 256-byte slot, per pass (`ShadowPassSlots`)

    // Skinned animation: the shared joint storage buffer (docs/RENDERING.md →
    // "Animation"). Group 2 in the main pass, group 1 in the skinned shadow
    // pass — same buffer, same bind group, bound with a per-draw dynamic
    // offset either way.
    joint_bind_group_layout: wgpu.WGPUBindGroupLayout,
    joint_buffer: wgpu.WGPUBuffer,
    /// Capacity in `constants.JOINT_DRAW_STRIDE_BYTES` slots (one per skinned
    /// draw alive this frame), not bytes.
    joint_buffer_capacity: u32,
    /// How many times `ensureJointCapacity` has been called, ever. The
    /// invariant it exists to make observable: **at most once per frame**.
    /// Calling it from inside the draw/upload loop releases the buffer every
    /// earlier `uploadJoints` wrote into, silently blanking those draws
    /// (`gpu/skinned_render_tests.zig` asserts the delta across one frame).
    joint_capacity_requests: u32 = 0,
    joint_bind_group: wgpu.WGPUBindGroup,

    // Depth texture (main pass)
    depth_texture: wgpu.WGPUTexture,
    depth_view: wgpu.WGPUTextureView,
    /// Moves on every `resize`, so a caller holding a bind group over
    /// `depth_view` can tell the view is new even when the new one landed at
    /// the old one's address (`overlay_surface.OverlaySurface.ensure`).
    depth_generation: u64 = 0,
    /// The depth texture already holds the depth of some of the draws the next
    /// main pass draws, a step further back than it draws them: the pass starts
    /// from it (`world_hiding.layOutOnGpu`), and not from the far plane.
    depth_begun: bool = false,
    /// What the GPU does ahead of the next frame's passes, recorded already
    /// (`world_hiding.layOutOnGpu`). They follow in it, so a GPU error drops
    /// both or neither, and it is null again.
    begun: ?wgpu.WGPUCommandEncoder = null,
    /// Whether the last frame was submitted (docs/RENDERING.md → "GPU errors").
    arrived: bool = true,

    // The sun's shadow map: a depth array, one layer per cascade (the passes
    // make a view of their layer per frame, like the cube faces).
    csm_texture: wgpu.WGPUTexture,
    csm_view: wgpu.WGPUTextureView,
    /// The sun's map with only the things in it, and one with only the undercoats (`fur/undercoat.zig`): what a hair asks (`ensureCoatMaps`).
    /// There are none while the scene has no coat.
    things_texture: wgpu.WGPUTexture = null,
    things_view: wgpu.WGPUTextureView = null,
    coats_texture: wgpu.WGPUTexture = null,
    coats_view: wgpu.WGPUTextureView = null,
    coat_maps: CoatMaps = .none,
    /// How many of the sun's cascades the coats in view reach: the others are not drawn.
    coat_reach: u32 = 0,
    /// Counts the pairs made, and the frames in which a smaller one would have done.
    coat_maps_made: u32 = 0,
    coat_maps_rest: u32 = 0,
    /// What of the draws the pass at hand takes: all, the things alone, or the undercoats alone.
    part: enum { all, things, undercoats } = .all,

    // Point light shadow cubemap array
    point_shadow_texture: wgpu.WGPUTexture,
    point_shadow_view: wgpu.WGPUTextureView,

    /// Spot shadow maps (docs/RENDERING.md → "Spot lights"): a 2D depth array of
    /// `MAX_SPOT_SHADOWS` layers of `SPOT_SHADOW_SIZE`², made the first frame a
    /// spot casts (`ensureSpotShadowMaps`) — until then binding 13 holds a 1×1
    /// one-layer placeholder, so a scene without a casting spot pays nothing.
    spot_shadow_texture: wgpu.WGPUTexture,
    spot_shadow_view: wgpu.WGPUTextureView,
    /// This frame's shadow passes when the maps are kept from frame to frame
    /// (`gpu/world_shadows.zig`); `renderWithSky` takes it.
    shadow_work: ?shadow_cull.Work = null,
    /// How many layers `spot_shadow_texture` has; 0 while it is no real array.
    spot_shadow_layers: u32 = 0,
    /// An extra layer after all the spot or atlas pages. Never takes a lamp's slot.
    sun_under: bool = false,

    // Shadow sampler (comparison)
    shadow_sampler: wgpu.WGPUSampler,
    shadow_wrap_sampler: wgpu.WGPUSampler,

    config: ForwardConfig,
    /// The HDR pipeline variants' own clear colour (docs/RENDERING.md →
    /// "Post-processing"): `config.clear_color` is a **display-referred**
    /// value written straight into the LDR target with no shader involved at
    /// all (a clear, not a draw) — background pixels never go through
    /// `fs_main`'s tone map/gamma. The post-processing composite pass has no
    /// such exemption: it runs over every pixel of the HDR intermediate,
    /// background included. Clearing the HDR texture with `config.clear_color`
    /// directly would tone-map and gamma-encode an already-display-referred
    /// value a SECOND time — computed once at `init` via `inverseAcesGamma`,
    /// this is the *linear* colour that produces `config.clear_color` again
    /// after exactly one ACES tone map and one gamma encode (the composite
    /// pass's defaults), so a default `PostProcess`'s background matches the
    /// LDR path's. A non-default tone map (`reinhard`/`none`) or a non-zero
    /// exposure will still shift the background slightly — the inversion is
    /// exact for ACES only, a documented, minor scope cut.
    hdr_clear_color: [4]f64,
    width: u32,
    height: u32,

    /// Initialize the forward pipeline with multi-shadow support. `hdr_format`
    /// is the colour format of the HDR intermediate the post-processing pass
    /// reads (`gpu/post_pipeline.hdr_format`) — used only to build the HDR
    /// pipeline variants (docs/RENDERING.md → "Post-processing").
    pub fn init(device: wgpu.WGPUDevice, queue: wgpu.WGPUQueue, surface_format: wgpu.WGPUTextureFormat, hdr_format: wgpu.WGPUTextureFormat, width: u32, height: u32, config: ForwardConfig) ForwardPipeline {
        // --- Buffers ---
        const uniform_buffer = createBuffer(device, "scene_uniforms", wgpu.WGPUBufferUsage_Uniform | wgpu.WGPUBufferUsage_CopyDst, @sizeOf(SceneUniforms));

        const initial_capacity = INITIAL_LIGHT_CAPACITY;
        const light_buf_size = @as(u64, initial_capacity) * @sizeOf(GpuLight);
        const light_buffer = createBuffer(device, "lights_storage", wgpu.WGPUBufferUsage_Storage | wgpu.WGPUBufferUsage_CopyDst, light_buf_size);

        const initial_indices_capacity: u32 = TOTAL_CLUSTERS * 8;
        const cluster_indices_buffer = createBuffer(device, "cluster_indices", wgpu.WGPUBufferUsage_Storage | wgpu.WGPUBufferUsage_CopyDst, @as(u64, initial_indices_capacity) * @sizeOf(u32));
        const cluster_offsets_buffer = createBuffer(device, "cluster_offsets", wgpu.WGPUBufferUsage_Storage | wgpu.WGPUBufferUsage_CopyDst, @as(u64, TOTAL_CLUSTERS) * @sizeOf(ClusterOffset));

        const shadow_data_buffer = createBuffer(device, "shadow_data", wgpu.WGPUBufferUsage_Uniform | wgpu.WGPUBufferUsage_CopyDst, @sizeOf(GpuShadowData));
        // A new buffer holds zeros: no atlas.
        const shadow_atlas_buffer = createBuffer(device, "shadow_atlas", wgpu.WGPUBufferUsage_Uniform | wgpu.WGPUBufferUsage_CopyDst, @sizeOf(shadow_atlas.GpuAtlas));
        // One 256-byte slot per shadow pass of a frame, bound by dynamic offset
        // (see `shadow_pass_slot_stride`).
        const shadow_pass_uniform_buffer = createBuffer(device, "shadow_pass_uniform", wgpu.WGPUBufferUsage_Uniform | wgpu.WGPUBufferUsage_CopyDst, @as(u64, max_shadow_passes) * shadow_pass_slot_stride);

        // --- Shadow textures ---
        // CSM: 2D texture array with CSM_CASCADE_COUNT layers
        const csm_texture = createDepthTextureArray(device, CSM_CASCADE_SIZE, CSM_CASCADE_SIZE, CSM_CASCADE_COUNT, .whole, "csm_depth");
        // The sampled views must carry the dimension the bind group layout declares
        // (2DArray / CubeArray); a default view of a layered texture does not.
        const csm_view = createLayeredView(csm_texture, wgpu.WGPUTextureViewDimension_2DArray, CSM_CASCADE_COUNT, "csm_view");

        // Point light cubemap array: cube array with MAX_SHADOW_CASTING_LIGHTS entries
        const point_shadow_texture = createDepthCubeArray(device, POINT_SHADOW_SIZE, MAX_SHADOW_CASTING_LIGHTS, "point_shadow_depth");
        const point_shadow_view = createLayeredView(point_shadow_texture, wgpu.WGPUTextureViewDimension_CubeArray, MAX_SHADOW_CASTING_LIGHTS * 6, "point_shadow_view");
        // The spot array's placeholder (see `spot_shadow_texture`).
        const spot_shadow_texture = createDepthTextureArray(device, 1, 1, 1, .whole, "spot_shadow_placeholder");
        const spot_shadow_view = createLayeredView(spot_shadow_texture, wgpu.WGPUTextureViewDimension_2DArray, 1, "spot_shadow_view");

        // Shadow sampler (comparison)
        const sampler_desc = wgpu.WGPUSamplerDescriptor{
            .nextInChain = null,
            .label = wgpu.WGPUStringView{ .data = "shadow_sampler", .length = 14 },
            .addressModeU = wgpu.WGPUAddressMode_ClampToEdge,
            .addressModeV = wgpu.WGPUAddressMode_ClampToEdge,
            .addressModeW = wgpu.WGPUAddressMode_ClampToEdge,
            .magFilter = wgpu.WGPUFilterMode_Linear,
            .minFilter = wgpu.WGPUFilterMode_Linear,
            .mipmapFilter = wgpu.WGPUMipmapFilterMode_Nearest,
            .lodMinClamp = 0.0,
            .lodMaxClamp = 1.0,
            .compare = wgpu.WGPUCompareFunction_LessEqual,
            .maxAnisotropy = 1,
        };
        const shadow_sampler = wgpu.wgpuDeviceCreateSampler(device, &sampler_desc);
        // The same for the sun's map, which goes round at its edges while it is kept.
        var wrap_desc = sampler_desc;
        wrap_desc.label = wgpu.WGPUStringView{ .data = "shadow_wrap", .length = 11 };
        wrap_desc.addressModeU = wgpu.WGPUAddressMode_Repeat;
        wrap_desc.addressModeV = wgpu.WGPUAddressMode_Repeat;
        const shadow_wrap_sampler = wgpu.wgpuDeviceCreateSampler(device, &wrap_desc);

        // Depth texture for main pass
        const depth_texture = createDepthTexture(device, width, height, "depth");
        const depth_view = wgpu.wgpuTextureCreateView(depth_texture, null);

        // --- Environment (docs/RENDERING.md → "Environment") ---
        const env_uniform_buffer = createBuffer(device, "env_uniforms", wgpu.WGPUBufferUsage_Uniform | wgpu.WGPUBufferUsage_CopyDst, @sizeOf(env_uniforms.EnvUniforms));
        wgpu.wgpuQueueWriteBuffer(queue, env_uniform_buffer, 0, std.mem.asBytes(&env_uniforms.disabled), @sizeOf(env_uniforms.EnvUniforms));
        const env_sampler_desc = wgpu.WGPUSamplerDescriptor{
            .nextInChain = null,
            .label = wgpu.WGPUStringView{ .data = "env_sampler", .length = 11 },
            .addressModeU = wgpu.WGPUAddressMode_Repeat,
            .addressModeV = wgpu.WGPUAddressMode_ClampToEdge,
            .addressModeW = wgpu.WGPUAddressMode_ClampToEdge,
            .magFilter = wgpu.WGPUFilterMode_Linear,
            .minFilter = wgpu.WGPUFilterMode_Linear,
            .mipmapFilter = wgpu.WGPUMipmapFilterMode_Linear,
            .lodMinClamp = 0.0,
            .lodMaxClamp = 32.0,
            .compare = wgpu.WGPUCompareFunction_Undefined,
            .maxAnisotropy = 1,
        };
        const env_sampler = wgpu.wgpuDeviceCreateSampler(device, &env_sampler_desc);
        const env_placeholder = environment_maps.placeholder(device, queue, "env_placeholder");
        const env_views = [3]wgpu.WGPUTextureView{ env_placeholder.view, env_placeholder.view, env_placeholder.view };
        const env_texture_entry = BindingType{ .texture = .{ .nextInChain = null, .sampleType = wgpu.WGPUTextureSampleType_Float, .viewDimension = wgpu.WGPUTextureViewDimension_2D, .multisampled = @intFromBool(false) } };
        // The style buffer (docs/RENDERING.md → "Toon shading"): entry 0 zero.
        const style_buffer = createBuffer(device, "styles_storage", wgpu.WGPUBufferUsage_Storage | wgpu.WGPUBufferUsage_CopyDst, @as(u64, initial_style_capacity) * @sizeOf(gpu_types.StyleParams));
        wgpu.wgpuQueueWriteBuffer(queue, style_buffer, 0, std.mem.asBytes(&gpu_types.StyleParams.none), @sizeOf(gpu_types.StyleParams));

        // --- Scene bind group layout (group 0) ---
        // Matches WGSL: bindings 0-15
        const scene_bgl_entries = [_]wgpu.WGPUBindGroupLayoutEntry{
            // binding 0: SceneUniforms (uniform)
            bindGroupLayoutEntry(0, wgpu.WGPUShaderStage_Vertex | wgpu.WGPUShaderStage_Fragment, .{ .uniform = .{ .nextInChain = null, .type = wgpu.WGPUBufferBindingType_Uniform, .hasDynamicOffset = @intFromBool(false), .minBindingSize = @sizeOf(SceneUniforms) } }),
            // binding 1: Lights storage
            bindGroupLayoutEntry(1, wgpu.WGPUShaderStage_Fragment, .{ .storage = .{ .nextInChain = null, .type = wgpu.WGPUBufferBindingType_ReadOnlyStorage, .hasDynamicOffset = @intFromBool(false), .minBindingSize = 0 } }),
            // binding 2: Cluster light indices (storage)
            bindGroupLayoutEntry(2, wgpu.WGPUShaderStage_Fragment, .{ .storage = .{ .nextInChain = null, .type = wgpu.WGPUBufferBindingType_ReadOnlyStorage, .hasDynamicOffset = @intFromBool(false), .minBindingSize = 0 } }),
            // binding 3: Cluster offsets (storage)
            bindGroupLayoutEntry(3, wgpu.WGPUShaderStage_Fragment, .{ .storage = .{ .nextInChain = null, .type = wgpu.WGPUBufferBindingType_ReadOnlyStorage, .hasDynamicOffset = @intFromBool(false), .minBindingSize = 0 } }),
            // binding 4: ShadowData uniform
            bindGroupLayoutEntry(4, wgpu.WGPUShaderStage_Fragment, .{ .uniform = .{ .nextInChain = null, .type = wgpu.WGPUBufferBindingType_Uniform, .hasDynamicOffset = @intFromBool(false), .minBindingSize = @sizeOf(GpuShadowData) } }),
            // binding 5: CSM shadow map (texture_depth_2d_array)
            bindGroupLayoutEntry(5, wgpu.WGPUShaderStage_Fragment, .{ .texture = .{ .nextInChain = null, .sampleType = wgpu.WGPUTextureSampleType_Depth, .viewDimension = wgpu.WGPUTextureViewDimension_2DArray, .multisampled = @intFromBool(false) } }),
            // binding 6: Point shadow maps (texture_depth_cube_array)
            bindGroupLayoutEntry(6, wgpu.WGPUShaderStage_Fragment, .{ .texture = .{ .nextInChain = null, .sampleType = wgpu.WGPUTextureSampleType_Depth, .viewDimension = wgpu.WGPUTextureViewDimension_CubeArray, .multisampled = @intFromBool(false) } }),
            // binding 7: Shadow sampler (comparison)
            bindGroupLayoutEntry(7, wgpu.WGPUShaderStage_Fragment, .{ .sampler = .{ .nextInChain = null, .type = wgpu.WGPUSamplerBindingType_Comparison } }),
            // bindings 8-12: the Environment (uniforms, three maps, their sampler)
            bindGroupLayoutEntry(8, wgpu.WGPUShaderStage_Fragment, .{ .uniform = .{ .nextInChain = null, .type = wgpu.WGPUBufferBindingType_Uniform, .hasDynamicOffset = @intFromBool(false), .minBindingSize = @sizeOf(env_uniforms.EnvUniforms) } }),
            bindGroupLayoutEntry(9, wgpu.WGPUShaderStage_Fragment, env_texture_entry),
            bindGroupLayoutEntry(10, wgpu.WGPUShaderStage_Fragment, env_texture_entry),
            bindGroupLayoutEntry(11, wgpu.WGPUShaderStage_Fragment, env_texture_entry),
            bindGroupLayoutEntry(12, wgpu.WGPUShaderStage_Fragment, .{ .sampler = .{ .nextInChain = null, .type = wgpu.WGPUSamplerBindingType_Filtering } }),
            // binding 13: spot shadow maps (texture_depth_2d_array)
            bindGroupLayoutEntry(13, wgpu.WGPUShaderStage_Fragment, .{ .texture = .{ .nextInChain = null, .sampleType = wgpu.WGPUTextureSampleType_Depth, .viewDimension = wgpu.WGPUTextureViewDimension_2DArray, .multisampled = @intFromBool(false) } }),
            // binding 14: the style buffer (toon / face shading; storage)
            bindGroupLayoutEntry(14, wgpu.WGPUShaderStage_Fragment, .{ .storage = .{ .nextInChain = null, .type = wgpu.WGPUBufferBindingType_ReadOnlyStorage, .hasDynamicOffset = @intFromBool(false), .minBindingSize = @sizeOf(gpu_types.StyleParams) } }),
            // binding 16: the lamps' maps in the spots' array (`gpu/shadow_atlas.zig`)
            bindGroupLayoutEntry(16, wgpu.WGPUShaderStage_Fragment, .{ .uniform = .{ .nextInChain = null, .type = wgpu.WGPUBufferBindingType_Uniform, .hasDynamicOffset = @intFromBool(false), .minBindingSize = @sizeOf(shadow_atlas.GpuAtlas) } }),
            // binding 15: the sun map's own comparison sampler
            bindGroupLayoutEntry(15, wgpu.WGPUShaderStage_Fragment, .{ .sampler = .{ .nextInChain = null, .type = wgpu.WGPUSamplerBindingType_Comparison } }),
            // binding 17: the map from above, while the ground is wet or snowed on (storage)
            bindGroupLayoutEntry(17, wgpu.WGPUShaderStage_Fragment, .{ .storage = .{ .nextInChain = null, .type = wgpu.WGPUBufferBindingType_ReadOnlyStorage, .hasDynamicOffset = @intFromBool(false), .minBindingSize = 0 } }),
        };
        const scene_bgl_desc = wgpu.WGPUBindGroupLayoutDescriptor{
            .nextInChain = null,
            .label = wgpu.WGPUStringView{ .data = "scene_bgl", .length = 9 },
            .entryCount = scene_bgl_entries.len,
            .entries = &scene_bgl_entries,
        };
        const scene_bind_group_layout = pipeline_share.bindGroupLayout(device, &scene_bgl_desc);

        // Scene bind group
        const scene_bg_entries = [_]wgpu.WGPUBindGroupEntry{
            bindGroupEntry(0, .{ .buffer = .{ .buffer = uniform_buffer, .offset = 0, .size = @sizeOf(SceneUniforms) } }),
            bindGroupEntry(1, .{ .buffer = .{ .buffer = light_buffer, .offset = 0, .size = light_buf_size } }),
            bindGroupEntry(2, .{ .buffer = .{ .buffer = cluster_indices_buffer, .offset = 0, .size = @as(u64, initial_indices_capacity) * @sizeOf(u32) } }),
            bindGroupEntry(3, .{ .buffer = .{ .buffer = cluster_offsets_buffer, .offset = 0, .size = @as(u64, TOTAL_CLUSTERS) * @sizeOf(ClusterOffset) } }),
            bindGroupEntry(4, .{ .buffer = .{ .buffer = shadow_data_buffer, .offset = 0, .size = @sizeOf(GpuShadowData) } }),
            bindGroupEntry(5, .{ .textureView = csm_view }),
            bindGroupEntry(6, .{ .textureView = point_shadow_view }),
            bindGroupEntry(7, .{ .sampler = shadow_sampler }),
            bindGroupEntry(15, .{ .sampler = shadow_wrap_sampler }),
            bindGroupEntry(16, .{ .buffer = .{ .buffer = shadow_atlas_buffer, .offset = 0, .size = @sizeOf(shadow_atlas.GpuAtlas) } }),
            bindGroupEntry(8, .{ .buffer = .{ .buffer = env_uniform_buffer, .offset = 0, .size = @sizeOf(env_uniforms.EnvUniforms) } }),
            bindGroupEntry(9, .{ .textureView = env_views[0] }),
            bindGroupEntry(10, .{ .textureView = env_views[1] }),
            bindGroupEntry(11, .{ .textureView = env_views[2] }),
            bindGroupEntry(12, .{ .sampler = env_sampler }),
            bindGroupEntry(13, .{ .textureView = spot_shadow_view }),
            bindGroupEntry(14, .{ .buffer = .{ .buffer = style_buffer, .offset = 0, .size = @as(u64, initial_style_capacity) * @sizeOf(gpu_types.StyleParams) } }),
            bindGroupEntry(17, .{ .buffer = .{ .buffer = cluster_offsets_buffer, .offset = 0, .size = @as(u64, TOTAL_CLUSTERS) * @sizeOf(ClusterOffset) } }),
        };
        const scene_bg_desc = wgpu.WGPUBindGroupDescriptor{
            .nextInChain = null,
            .label = wgpu.WGPUStringView{ .data = "scene_bg", .length = 8 },
            .layout = scene_bind_group_layout,
            .entryCount = scene_bg_entries.len,
            .entries = &scene_bg_entries,
        };
        const scene_bind_group = wgpu.wgpuDeviceCreateBindGroup(device, &scene_bg_desc);

        // --- Shadow pass bind group layout (per-pass light VP, dynamic offset) ---
        const shadow_bgl_entries = [_]wgpu.WGPUBindGroupLayoutEntry{
            bindGroupLayoutEntry(0, wgpu.WGPUShaderStage_Vertex, .{ .uniform = .{ .nextInChain = null, .type = wgpu.WGPUBufferBindingType_Uniform, .hasDynamicOffset = @intFromBool(true), .minBindingSize = 64 } }),
        };
        const shadow_bgl_desc = wgpu.WGPUBindGroupLayoutDescriptor{
            .nextInChain = null,
            .label = wgpu.WGPUStringView{ .data = "shadow_bgl", .length = 10 },
            .entryCount = shadow_bgl_entries.len,
            .entries = &shadow_bgl_entries,
        };
        const shadow_bind_group_layout = pipeline_share.bindGroupLayout(device, &shadow_bgl_desc);

        const shadow_bg_entries = [_]wgpu.WGPUBindGroupEntry{
            bindGroupEntry(0, .{ .buffer = .{ .buffer = shadow_pass_uniform_buffer, .offset = 0, .size = 64 } }),
        };
        const shadow_bg_desc = wgpu.WGPUBindGroupDescriptor{
            .nextInChain = null,
            .label = wgpu.WGPUStringView{ .data = "shadow_bg", .length = 9 },
            .layout = shadow_bind_group_layout,
            .entryCount = shadow_bg_entries.len,
            .entries = &shadow_bg_entries,
        };
        const shadow_bind_group = wgpu.wgpuDeviceCreateBindGroup(device, &shadow_bg_desc);

        // --- Material bind group layout (group 1: seven maps + one sampler) ---
        const material_texture_entry = BindingType{ .texture = .{ .nextInChain = null, .sampleType = wgpu.WGPUTextureSampleType_Float, .viewDimension = wgpu.WGPUTextureViewDimension_2D, .multisampled = @intFromBool(false) } };
        const material_bgl_entries = [_]wgpu.WGPUBindGroupLayoutEntry{
            bindGroupLayoutEntry(texture_mod.binding_base_color, wgpu.WGPUShaderStage_Fragment, material_texture_entry),
            bindGroupLayoutEntry(texture_mod.binding_sampler, wgpu.WGPUShaderStage_Fragment, .{ .sampler = .{ .nextInChain = null, .type = wgpu.WGPUSamplerBindingType_Filtering } }),
            bindGroupLayoutEntry(texture_mod.binding_metallic_roughness, wgpu.WGPUShaderStage_Fragment, material_texture_entry),
            bindGroupLayoutEntry(texture_mod.binding_normal, wgpu.WGPUShaderStage_Fragment, material_texture_entry),
            bindGroupLayoutEntry(texture_mod.binding_emissive, wgpu.WGPUShaderStage_Fragment, material_texture_entry),
            // Phase 22: a toon ramp and a face's SDF shadow map (1x1 white when unused).
            bindGroupLayoutEntry(texture_mod.binding_ramp, wgpu.WGPUShaderStage_Fragment, material_texture_entry),
            bindGroupLayoutEntry(texture_mod.binding_face_shadow, wgpu.WGPUShaderStage_Fragment, material_texture_entry),
            bindGroupLayoutEntry(texture_mod.binding_occlusion, wgpu.WGPUShaderStage_Fragment, material_texture_entry),
        };
        const material_bgl_desc = wgpu.WGPUBindGroupLayoutDescriptor{
            .nextInChain = null,
            .label = wgpu.WGPUStringView{ .data = "material_bgl", .length = 12 },
            .entryCount = material_bgl_entries.len,
            .entries = &material_bgl_entries,
        };
        const material_bind_group_layout = pipeline_share.bindGroupLayout(device, &material_bgl_desc);
        const material_sampler = texture_mod.createSampler(device, .linear);
        const material_sampler_nearest = texture_mod.createSampler(device, .nearest);
        const material_sampler_lying = texture_mod.createSampler(device, .lying);
        // White works for base colour, metallic-roughness and emissive alike: all
        // three are multiplied in, and 255 reads as 1.0 through either format.
        const white_texture = texture_mod.Texture.solid(device, queue, .{ 255, 255, 255, 255 }, .linear);
        const flat_normal_texture = texture_mod.Texture.solid(device, queue, texture_mod.flat_normal_pixel, .linear);
        const material_context = texture_mod.MaterialContext{
            .layout = material_bind_group_layout,
            .sampler = material_sampler,
            .sampler_nearest = material_sampler_nearest,
            .sampler_lying = material_sampler_lying,
            .white = white_texture.view,
            .flat_normal = flat_normal_texture.view,
        };
        const default_material_bind_group = texture_mod.createMaterialBindGroup(device, material_context, (texture_mod.MaterialMaps{}).views(material_context), .linear);

        // --- Joint bind group layout + buffer (docs/RENDERING.md → "Animation") ---
        // One binding: the shared joint storage buffer, read-only, with a
        // per-draw dynamic offset — the group index differs by pass (2 in the
        // main pass, 1 in the skinned shadow pass) but the layout content is
        // identical, so one `WGPUBindGroupLayout` serves both pipelines.
        const joint_bgl_entries = [_]wgpu.WGPUBindGroupLayoutEntry{
            bindGroupLayoutEntry(0, wgpu.WGPUShaderStage_Vertex, .{ .storage = .{ .nextInChain = null, .type = wgpu.WGPUBufferBindingType_ReadOnlyStorage, .hasDynamicOffset = @intFromBool(true), .minBindingSize = JOINT_DRAW_STRIDE_BYTES } }),
        };
        const joint_bgl_desc = wgpu.WGPUBindGroupLayoutDescriptor{
            .nextInChain = null,
            .label = wgpu.WGPUStringView{ .data = "joint_bgl", .length = 9 },
            .entryCount = joint_bgl_entries.len,
            .entries = &joint_bgl_entries,
        };
        const joint_bind_group_layout = pipeline_share.bindGroupLayout(device, &joint_bgl_desc);
        const joint_buffer = createBuffer(device, "joints_storage", wgpu.WGPUBufferUsage_Storage | wgpu.WGPUBufferUsage_CopyDst, @as(u64, INITIAL_JOINT_DRAW_CAPACITY) * JOINT_DRAW_STRIDE_BYTES);
        const joint_bind_group = createJointBindGroup(device, joint_bind_group_layout, joint_buffer);

        // --- Pipelines ---
        const shadow_pipelines = createShadowPipelines(device, shadow_bind_group_layout, joint_bind_group_layout, material_bind_group_layout, .whole);

        const sky_pipeline = createSkyPipeline(device, scene_bind_group_layout, null, sky_shader_src, surface_format, "fs_sky");

        var self: ForwardPipeline = .{
            .device = device,
            .queue = queue,
            .shadow_pipelines = shadow_pipelines,
            .sky_pipeline = sky_pipeline,
            .style_buffer = style_buffer,
            .style_capacity = initial_style_capacity,
            .hdr_format = hdr_format,
            .surface_format = surface_format,
            .env_uniform_buffer = env_uniform_buffer,
            .env_sampler = env_sampler,
            .env_placeholder = env_placeholder,
            .env_views = env_views,
            .scene_bind_group_layout = scene_bind_group_layout,
            .scene_bind_group = scene_bind_group,
            .shadow_bind_group_layout = shadow_bind_group_layout,
            .shadow_bind_group = shadow_bind_group,
            .material_bind_group_layout = material_bind_group_layout,
            .material_sampler = material_sampler,
            .material_sampler_nearest = material_sampler_nearest,
            .material_sampler_lying = material_sampler_lying,
            .white_texture = white_texture,
            .flat_normal_texture = flat_normal_texture,
            .default_material_bind_group = default_material_bind_group,
            .uniform_buffer = uniform_buffer,
            .light_buffer = light_buffer,
            .light_buffer_capacity = initial_capacity,
            .cluster_indices_buffer = cluster_indices_buffer,
            .cluster_indices_capacity = initial_indices_capacity,
            .cluster_offsets_buffer = cluster_offsets_buffer,
            .sun_blocks = .init(device, queue),
            .shadow_data_buffer = shadow_data_buffer,
            .shadow_atlas_buffer = shadow_atlas_buffer,
            .shadow_pass_uniform_buffer = shadow_pass_uniform_buffer,
            .joint_bind_group_layout = joint_bind_group_layout,
            .joint_buffer = joint_buffer,
            .joint_buffer_capacity = INITIAL_JOINT_DRAW_CAPACITY,
            .joint_bind_group = joint_bind_group,
            .depth_texture = depth_texture,
            .depth_view = depth_view,
            .csm_texture = csm_texture,
            .csm_view = csm_view,
            .point_shadow_texture = point_shadow_texture,
            .point_shadow_view = point_shadow_view,
            .spot_shadow_texture = spot_shadow_texture,
            .spot_shadow_view = spot_shadow_view,
            .shadow_sampler = shadow_sampler,
            .shadow_wrap_sampler = shadow_wrap_sampler,
            .config = config,
            // The default look (`aces`, exposure 0); `setHdrClearColor` keeps
            // it in step with whatever the active camera actually asks for.
            .hdr_clear_color = hdrClearColor(config.clear_color, .aces, 0),
            .width = width,
            .height = height,
        };
        self.misreads_rays = adapter_class.current().isWindowsSoftware();
        self.begun_on = software_surface.driver.load(.acquire);
        self.sparing = lit_ahead.possible and adapter_class.current().compilesSlowly();
        if (self.sparing) self.builder.least = lit_ahead.least_crew;
        self.leans = adapter_class.current().gainsByLean();
        // What any frame can be drawn with, before the first one.
        if (!self.sparing) self.ensureLitSet(true, false);
        return self;
    }

    /// Upload scene data (uniforms + lights + cluster data) to GPU.
    /// Grows storage buffers dynamically if more capacity is needed.
    pub fn uploadScene(self: *ForwardPipeline, scene_data: *const scene_mod.SceneData) void {
        wgpu.wgpuQueueWriteBuffer(self.queue, self.uniform_buffer, 0, scene_data.uniformBytes().ptr, scene_data.uniformBytes().len);

        if (scene_data.light_count > 0) {
            // Grow light buffer if needed (2x strategy)
            if (scene_data.light_count > self.light_buffer_capacity) {
                var new_capacity = self.light_buffer_capacity;
                while (new_capacity < scene_data.light_count) {
                    new_capacity *= 2;
                }
                self.growBuffers(new_capacity, self.cluster_indices_capacity);
            }
            wgpu.wgpuQueueWriteBuffer(self.queue, self.light_buffer, 0, scene_data.lightBytes().ptr, scene_data.lightBytes().len);
        }

        // Upload cluster data
        const cd = &scene_data.cluster_data;
        // Grow cluster indices buffer if needed
        const needed_indices: u32 = @intCast(cd.light_indices.len);
        if (needed_indices > self.cluster_indices_capacity) {
            var new_cap = self.cluster_indices_capacity;
            while (new_cap < needed_indices) {
                new_cap *= 2;
            }
            self.growBuffers(self.light_buffer_capacity, new_cap);
        }

        const indices_bytes = cd.indicesBytes();
        if (indices_bytes.len > 0) {
            wgpu.wgpuQueueWriteBuffer(self.queue, self.cluster_indices_buffer, 0, indices_bytes.ptr, indices_bytes.len);
        }
        const offsets_bytes = cd.offsetsBytes();
        wgpu.wgpuQueueWriteBuffer(self.queue, self.cluster_offsets_buffer, 0, offsets_bytes.ptr, offsets_bytes.len);
    }

    /// Upload shadow frame data (CSM + local shadow matrices) to the GPU uniform buffer.
    pub fn uploadShadowData(self: *ForwardPipeline, frame: *const shadow_system.ShadowFrameData) void {
        var gpu_data = shadow_system.toGpuShadowData(frame);
        for (&gpu_data.cascade_params, 0..) |*params, layer| params[3] = self.sun_blocks.firstOf(layer);
        const bytes: *const [@sizeOf(GpuShadowData)]u8 = @ptrCast(&gpu_data);
        wgpu.wgpuQueueWriteBuffer(self.queue, self.shadow_data_buffer, 0, bytes, @sizeOf(GpuShadowData));
    }

    /// Where the lamps' maps are; null when each has a map of its own again.
    pub fn uploadShadowAtlas(self: *ForwardPipeline, table: ?*const shadow_atlas.GpuAtlas) void {
        const none: [4]u32 = @splat(0);
        const bytes: []const u8 = if (table) |held| std.mem.asBytes(held) else std.mem.asBytes(&none);
        wgpu.wgpuQueueWriteBuffer(self.queue, self.shadow_atlas_buffer, 0, bytes.ptr, bytes.len);
    }

    /// Write this frame's `EnvUniforms` (`environment/uniforms.zig`): the
    /// packed `Environment`, or `env_uniforms.disabled` for a scene without one.
    pub fn uploadEnvironment(self: *ForwardPipeline, uniforms: *const env_uniforms.EnvUniforms) void {
        wgpu.wgpuQueueWriteBuffer(self.queue, self.env_uniform_buffer, 0, std.mem.asBytes(uniforms), @sizeOf(env_uniforms.EnvUniforms));
    }

    /// Bind the environment's three maps (null: the 1×1 placeholder) from
    /// build `generation` of `gpu/environment_maps.zig`. The scene bind group
    /// is rebuilt only when the generation or a view changes, so a still scene
    /// costs nothing per frame.
    ///
    /// ⚠ **Not by pointer alone.** A rebuild destroys and releases the old
    /// maps, and wgpu-native can hand the new view back at the SAME address:
    /// comparing pointers then keeps a bind group that still names the
    /// destroyed texture, and the next submit is a Rust panic across the FFI
    /// (found switching an HDRI sky to a gradient in the cache test).
    pub fn bindEnvironmentMaps(self: *ForwardPipeline, specular: ?wgpu.WGPUTextureView, background: ?wgpu.WGPUTextureView, brdf_lut: ?wgpu.WGPUTextureView, generation: u32) void {
        const wanted = [3]wgpu.WGPUTextureView{
            specular orelse self.env_placeholder.view,
            background orelse self.env_placeholder.view,
            brdf_lut orelse self.env_placeholder.view,
        };
        if (generation == self.env_generation and std.mem.eql(wgpu.WGPUTextureView, &wanted, &self.env_views)) return;
        self.env_views = wanted;
        self.env_generation = generation;
        wgpu.wgpuBindGroupRelease(self.scene_bind_group);
        self.rebuildSceneBindGroup();
    }

    /// Resize the sun's shadow map to `size`² (`Environment.shadow_quality`),
    /// keeping its layer count.
    pub fn ensureSunShadowSize(self: *ForwardPipeline, size: u32) void {
        self.ensureSunShadowMap(size, self.sun_shadow_layers);
    }

    /// The sun's map as `layers` layers of `size`² — one per cascade. A no-op
    /// when both already match; otherwise the old map is destroyed AND released
    /// (docs/RENDERING.md → "Traps") and the scene bind group rebuilt around
    /// the new one.
    pub fn ensureSunShadowMap(self: *ForwardPipeline, size: u32, layers: u32) void {
        const wanted_layers = std.math.clamp(layers, 1, MAX_SUN_CASCADES);
        if (size == 0 or (size == self.sun_shadow_size and wanted_layers == self.sun_shadow_layers)) return;
        wgpu.wgpuBindGroupRelease(self.scene_bind_group);
        wgpu.wgpuTextureViewRelease(self.csm_view);
        wgpu.wgpuTextureDestroy(self.csm_texture);
        wgpu.wgpuTextureRelease(self.csm_texture);
        self.csm_texture = createDepthTextureArray(self.device, size, size, wanted_layers, .whole, "csm_depth");
        self.csm_view = createLayeredView(self.csm_texture, wgpu.WGPUTextureViewDimension_2DArray, wanted_layers, "csm_view");
        self.sun_shadow_size = size;
        self.sun_shadow_made +%= 1;
        self.sun_shadow_layers = wanted_layers;
        self.rebuildSceneBindGroup();
    }

    /// The size of the maps a hair asks: texels along a side of the things' one and of the undercoats', and how many of the sun's cascades
    /// they have.
    pub const CoatMaps = struct {
        things: u32,
        coats: u32,
        layers: u32,

        pub const none: CoatMaps = .{ .things = 0, .coats = 0, .layers = 0 };
        /// For a coat that no sun with a shadow shines on.
        pub const least: CoatMaps = .{ .things = 1, .coats = 1, .layers = 1 };

        /// For the first `layers` of the maps of `side` texels that a sun has. The undercoat is smooth: half as many a side do. The things'
        /// map has all: with half, the step off a surface is longer than a post is thick, and the light shone in at its foot.
        pub fn of(side: u32, layers: u32) CoatMaps {
            return if (layers == 0) least else .{ .things = side, .coats = side / 2, .layers = layers };
        }

        pub fn bytes(self: CoatMaps) u64 {
            return (@as(u64, self.things) * self.things + @as(u64, self.coats) * self.coats) * self.layers * @sizeOf(u16);
        }

        fn suits(self: CoatMaps, wanted: CoatMaps) bool {
            return self.layers >= wanted.layers and (wanted.layers == 0 or wanted.things == least.things or (self.things == wanted.things and self.coats == wanted.coats));
        }
    };

    /// Frames in which smaller maps for the coats would do, until they are let go.
    pub const coat_maps_keep = 240;

    /// Have the maps a hair asks, for at least `wanted`. Larger ones stay for a while: a sun may get its cascades back, and what throws its coat
    /// off may put it on again.
    pub fn ensureCoatMaps(self: *ForwardPipeline, wanted: CoatMaps) void {
        self.coat_maps_rest = if (std.meta.eql(self.coat_maps, wanted)) 0 else self.coat_maps_rest +| 1;
        if (self.coat_maps.suits(wanted) and self.coat_maps_rest <= coat_maps_keep) return;
        self.releaseCoatMaps();
        self.coat_maps_rest = 0;
        self.coat_maps = wanted;
        if (wanted.layers == 0) return;
        self.ensureShortShadows();
        self.things_texture = createDepthTextureArray(self.device, wanted.things, wanted.things, wanted.layers, .short, "things_depth");
        self.things_view = createLayeredView(self.things_texture, wgpu.WGPUTextureViewDimension_2DArray, wanted.layers, "things_view");
        self.coats_texture = createDepthTextureArray(self.device, wanted.coats, wanted.coats, wanted.layers, .short, "undercoats_depth");
        self.coats_view = createLayeredView(self.coats_texture, wgpu.WGPUTextureViewDimension_2DArray, wanted.layers, "undercoats_view");
        self.coat_maps_made +%= 1;
    }

    /// Have what throws shadows into those maps.
    pub fn ensureShortShadows(self: *ForwardPipeline) void {
        if (self.short_shadow_pipelines == null) self.short_shadow_pipelines = createShadowPipelines(self.device, self.shadow_bind_group_layout, self.joint_bind_group_layout, self.material_bind_group_layout, .short);
    }

    fn releaseCoatMaps(self: *ForwardPipeline) void {
        if (self.things_texture == null) return;
        for ([_]wgpu.WGPUTextureView{ self.things_view, self.coats_view }) |view| wgpu.wgpuTextureViewRelease(view);
        for ([_]wgpu.WGPUTexture{ self.things_texture, self.coats_texture }) |texture| {
            wgpu.wgpuTextureDestroy(texture);
            wgpu.wgpuTextureRelease(texture);
        }
        self.things_texture = null;
        self.coats_texture = null;
    }

    /// Whether this frame's soft sun asks the blocks of its map (`gpu/sun_blocks.zig`), and the room for
    /// them behind the clusters: held only for a sun with a size. True when that made the buffer another
    /// one, and the scene has to be uploaded again. A probe's capture draws maps of its own without them.
    pub fn askSunBlocks(self: *ForwardPipeline, frame: *const shadow_system.ShadowFrameData, capturing: bool) bool {
        const blocks = &self.sun_blocks;
        const soft = frame.has_directional and frame.sun_penumbra > 0 and sun_blocks_mod.SunBlocks.suits(self.sun_shadow_size);
        blocks.asked = soft and !capturing and blocks.on;
        if (capturing or !blocks.resize(if (soft) self.sun_shadow_size else 0, self.sun_shadow_layers, frame.sun_meets)) return false;
        wgpu.wgpuBufferRelease(self.cluster_offsets_buffer);
        const usage = wgpu.WGPUBufferUsage_Storage | wgpu.WGPUBufferUsage_CopyDst;
        self.cluster_offsets_buffer = createBuffer(self.device, "cluster_offsets", usage, @as(u64, TOTAL_CLUSTERS) * @sizeOf(ClusterOffset) + blocks.bytes());
        wgpu.wgpuBindGroupRelease(self.scene_bind_group);
        self.rebuildSceneBindGroup();
        return true;
    }

    /// What of the sun's map this frame draws is known, or null, all of it: which of its layers are worth
    /// their blocks (`SunBlocks.plan`), told to the lit shader.
    pub fn planSunBlocks(self: *ForwardPipeline, frame: *const shadow_system.ShadowFrameData, drawn: ?*const [constants.MAX_SUN_CASCADES]shadow_keep.Region) void {
        if (self.sun_blocks.side == 0) return;
        self.sun_blocks.plan(drawn, @as(u64, self.width) * self.height);
        self.uploadShadowData(frame);
    }

    /// Build the pipeline `v` names unless it is there.
    pub fn ensureLit(self: *ForwardPipeline, v: LitVariant) void {
        const slot = self.lit.slot(v);
        if (slot.* != null) return;
        slot.* = self.base().createLit(self.litModule(v), v);
        self.lit.built += 1;
    }

    /// Have what a draw goes through there: its own pipeline, but for a frame
    /// that a person watches while another stands in. Then its own is made behind.
    /// A hard sun's lean one no frame waits for. Those that a person watches have it made behind them for what they show (`coming`: what
    /// may be drawn next, and has none made), those that are measured between two of them (`lit_ahead.catchUp`), and others do without.
    fn ensureDrawn(self: *ForwardPipeline, v: LitVariant, coming: bool) void {
        if (v.soft_sun or !self.hasLean()) return if (self.standsIn(v)) lit_ahead.standIn(self, v) else self.ensureLit(v);
        if (self.leansAtOnce()) return self.ensureLit(v.leaned());
        if (self.lit.drawn(v) == null) self.ensureLit(v);
        if ((self.watched or self.measured) and !coming) lit_ahead.expect(self, v.leaned());
    }

    /// Whether a hard sun has lean pipelines beside the others. Where one takes seconds all are as lean (`PipelineBase.suns`).
    pub fn hasLean(self: *const ForwardPipeline) bool {
        return self.leans and !self.sparing;
    }

    /// Whether they are made in the place of the others, by the frame that draws with them: where nothing is made behind the frames, in a
    /// browser.
    fn leansAtOnce(self: *const ForwardPipeline) bool {
        return !lit_ahead.possible and self.hasLean();
    }

    /// Whether a frame that a person watches draws `v` with the pipeline for the
    /// other kind of sun and goes on.
    pub fn standsIn(self: *const ForwardPipeline, v: LitVariant) bool {
        return self.watched and self.lit.get(v) == null and self.lit.standing(v) != null;
    }

    /// The same of a pipeline that is made in the frame that asks for it (a
    /// crowd's, layers, ground materials): a scene's first frame makes its own.
    pub fn makesDo(self: *const ForwardPipeline) bool {
        return self.watched and !self.new_scene;
    }

    /// Whether a shader that is made now for the scene's sun can draw no soft one
    /// (`PipelineBase.suns`): the kind of those that are no `LitVariant`'s.
    pub fn hardSunOnly(self: *const ForwardPipeline) bool {
        return self.sparing and !self.soft_sun;
    }

    /// Whether a pipeline for such a sun has to be made behind the frames in which
    /// the one for the other kind stands in: that one draws hard edges. Any other
    /// is as good.
    pub fn misses(self: *const ForwardPipeline, soft_sun: bool) bool {
        return self.sparing and soft_sun;
    }

    /// Whether a picture of this moment has a soft sun's shadows with a hard edge somewhere,
    /// for as long as their own shaders are being made. What keeps such a picture takes it again.
    pub fn hardStandsIn(self: *const ForwardPipeline) bool {
        return self.misses(self.soft_sun) and (lit_ahead.standsFor(self) or self.builder.standsFor());
    }

    /// What a draw goes through, of two pipelines that are the same but for the sun:
    /// `own`, which `recipe` makes, or `other`. While a person watches, that one stands
    /// in, and `own` is made behind the frames if it is `missed`; else the frame makes it.
    pub fn eitherOf(self: *ForwardPipeline, own: *pipeline_builder.Slot, other: ?*const pipeline_builder.Slot, missed: bool, recipe: pipeline_builder.Recipe) wgpu.WGPURenderPipeline {
        const stand_in: wgpu.WGPURenderPipeline = if (other) |slot| slot.pipeline else null;
        if (own.pipeline == null) {
            if (stand_in == null or !self.makesDo()) {
                self.builder.now(own, recipe);
            } else if (missed) self.builder.behind(own, recipe);
        }
        return if (own.pipeline) |there| there else stand_in;
    }

    /// The module that every lit pipeline of such a mesh and sun is made from.
    pub fn litModule(self: *ForwardPipeline, v: LitVariant) wgpu.WGPUShaderModule {
        const suns = self.base().suns(v);
        const module = self.lit.modules.place(suns, v.skinned);
        if (module.* == null) module.* = createLitModule(self.device, suns, v.skinned);
        return module.*;
    }

    /// `ensureLit` for many at once, each named once, on several threads: a
    /// compile is tens of milliseconds where the driver has none of them
    /// cached, and each fills its own slot.
    pub fn ensureLitTogether(self: *ForwardPipeline, variants: []const LitVariant) void {
        const Work = struct {
            pipeline: *ForwardPipeline,
            variants: []const LitVariant,
            next: std.atomic.Value(usize) = .init(0),

            fn run(work: *@This()) void {
                while (true) {
                    const index = work.next.fetchAdd(1, .monotonic);
                    if (index >= work.variants.len) return;
                    const v = work.variants[index];
                    const self_ = work.pipeline;
                    const slot = self_.lit.slot(v);
                    if (slot.* == null) slot.* = self_.base().createLit(self_.lit.modules.place(self_.base().suns(v), v.skinned).*, v);
                }
            }
        };
        for (variants) |v| {
            // The modules first: the threads only read them.
            _ = self.litModule(v);
            if (self.lit.get(v) == null) self.lit.built += 1;
        }
        var work = Work{ .pipeline = self, .variants = variants };
        if (builtin.single_threaded) return work.run();
        var helpers: [jobs.max_threads - 1]std.Thread = undefined;
        var count: usize = 0;
        // This thread works too, so a machine that has none to spare is only
        // slower.
        while (count + 1 < jobs.defaultThreadCount()) : (count += 1) {
            helpers[count] = std.Thread.spawn(.{}, Work.run, .{&work}) catch break;
        }
        work.run();
        for (helpers[0..count]) |helper| helper.join();
    }

    /// The four unskinned variants, and the HDR sky: together, so a
    /// mesh that turns translucent mid-game compiles nothing.
    pub fn ensureLitSet(self: *ForwardPipeline, toon: bool, hdr: bool) void {
        for ([_]bool{ false, true }) |translucent| {
            for ([_]bool{ false, true }) |double_sided| {
                const v = LitVariant{ .toon = toon, .hdr = hdr, .translucent = translucent, .double_sided = double_sided, .probes = self.probes, .weather = if (translucent) .none else self.weathered, .soft_sun = self.soft_sun };
                // Nobody draws it yet, so the one for the other kind of sun will do.
                if (self.lit.drawn(v) == null) self.ensureLit(if (self.leansAtOnce()) v.leaned() else v);
            }
        }
        if (hdr) self.ensureHdrSky();
    }

    pub fn ensureHdrSky(self: *ForwardPipeline) void {
        if (self.sky_pipeline_hdr != null) return;
        self.sky_pipeline_hdr = createSkyPipeline(self.device, self.scene_bind_group_layout, null, sky_shader_src, self.hdr_format, "fs_sky_hdr");
    }

    /// Every pipeline variant `draws` will be drawn through, built now if it
    /// has not been: before anything is recorded.
    fn ensureVariantsFor(self: *ForwardPipeline, draws: []const DrawCommand, hdr: bool) void {
        if (comptime lit_ahead.possible) if (self.sparing) return lit_ahead.ensureFor(self, draws, hdr);
        self.ensureLitSet(true, hdr);
        for (draws) |draw| {
            if (draw.custom != null or draw.indirect != null) continue;
            var variant = self.litVariant(draw, hdr);
            self.ensureDrawn(variant, false);
            // With its twin: a wall that starts to fade changes pipelines in
            // that frame, which must find it there and not compile it.
            variant.holes = true;
            self.ensureDrawn(variant, true);
        }
        layered_pipeline.LayeredPipelines.prepare(self, draws, hdr);
        surface_pipeline.SurfacePipelines.prepare(self, draws, hdr);
        height_ground.GroundPipelines.prepare(self, draws, hdr);
    }

    /// What a pipeline of the main pass is made over.
    pub fn base(self: *const ForwardPipeline) PipelineBase {
        return .{
            .device = self.device,
            .scene = self.scene_bind_group_layout,
            .material = self.material_bind_group_layout,
            .joints = self.joint_bind_group_layout,
            .formats = .{ self.surface_format, self.hdr_format },
            .sparing = self.sparing,
            .misreads_rays = self.misreads_rays,
        };
    }

    /// What a draw with ground materials, layers or a surface of its own goes
    /// through; null for any other, and while its own is being made.
    pub fn ownPipelineFor(self: *const ForwardPipeline, draw: DrawCommand, hdr: bool) ?wgpu.WGPURenderPipeline {
        return self.ground.pipelineFor(self, draw, hdr) orelse
            self.layered.pipelineFor(self, draw, hdr) orelse
            self.surfaced.pipelineFor(self, draw, hdr);
    }

    /// The pipeline `draw` goes through.
    pub fn litVariant(self: *const ForwardPipeline, draw: DrawCommand, hdr: bool) LitVariant {
        return .{
            .toon = draw.toon or !self.lit.plain_ready,
            .holes = draw.holes or draw.translucent or !self.lit.plain_ready,
            .skinned = draw.skin_vertex_buffer != null,
            .hdr = hdr,
            .translucent = draw.translucent,
            .double_sided = draw.double_sided,
            .uv1 = draw.uv_pair_buffer != null,
            .occlusion_map = draw.occlusion_map,
            .probes = self.probes,
            .weather = if (draw.translucent) .none else self.weathered,
            .soft_sun = self.soft_sun,
        };
    }

    /// Whether the frame about to be drawn has light probes. A host that warmed
    /// its pipelines up has these too from the first frame with them.
    pub fn useProbes(self: *ForwardPipeline, on: bool) void {
        self.probes = on;
        if (on and self.lit.plain_ready and !self.lit.probes_ready) self.warmUp();
    }

    /// **Every pipeline this object builds on first use, built now**: each
    /// variant a draw can ask for (`litVariant`), skinned or not, toon or not,
    /// with holes or without, LDR and HDR. What a native window host calls
    /// before its first frame (`WorldRenderer.warmUp`), so the first skinned
    /// mesh, the first post-processed frame or the first toon material
    /// mid-game does not stall on a shader compile. The variants for a second
    /// UV layout and for an occlusion texture of its own are not among them: a
    /// scene has those made that its materials name (`WorldRenderer.warmScene`),
    /// and the first model that brings one compiles it, as it loads. A scene with
    /// a `Weather` has its own in the place of the solid ones
    /// (`WorldRenderer.warmUpFor`). The web never
    /// calls it: a pipeline compiled at start-up is time a browser game waits
    /// on before it draws anything. Nor are they made here where the driver
    /// takes seconds for each (`sparing`): there the frames say which they need,
    /// and the rest are made behind them.
    pub fn warmUp(self: *ForwardPipeline) void {
        self.lit.plain_ready = true;
        if (self.probes) self.lit.probes_ready = true;
        if (self.sparing) {
            self.ahead.all = true;
            return;
        }
        var variants: [most_warmed]LitVariant = undefined;
        self.ensureLitTogether(warmedVariants(self.weathered, self.probes, self.soft_sun, &variants));
        // The HDR sky.
        self.ensureLitSet(true, true);
    }

    /// Make the spot shadow array real (`MAX_SPOT_SHADOWS` layers of
    /// `SPOT_SHADOW_SIZE`²) the first time a spot casts, replacing binding 13's
    /// placeholder and rebuilding the scene bind group; a no-op afterwards.
    pub fn ensureSpotShadowMaps(self: *ForwardPipeline) void {
        _ = self.ensureSpotShadowPages(MAX_SPOT_SHADOWS);
    }

    /// The same with at least `layers` of them. True when it is another texture
    /// now, with nothing in it.
    pub fn ensureSpotShadowPages(self: *ForwardPipeline, layers: u32) bool {
        if (self.spot_shadow_layers >= layers) return false;
        self.resizeSpotPages(layers);
        return true;
    }

    /// Reserve one more page for a soft sun and release it when disabled.
    /// A change invalidates every map in this array.
    pub fn setSunUnder(self: *ForwardPipeline, enabled: bool) bool {
        if (enabled == self.sun_under) return false;
        self.sun_under = enabled;
        self.resizeSpotPages(self.spot_shadow_layers);
        return true;
    }

    fn resizeSpotPages(self: *ForwardPipeline, layers: u32) void {
        wgpu.wgpuBindGroupRelease(self.scene_bind_group);
        wgpu.wgpuTextureViewRelease(self.spot_shadow_view);
        // Released, never destroyed: this runs inside the frame's render,
        // after each reflection probe's group 0 was built around the
        // placeholder, and the draws inside a probe still name it. The last
        // of those groups frees it (`environment_land_tests.zig`).
        wgpu.wgpuTextureRelease(self.spot_shadow_texture);
        const pages = layers + @as(u32, @intFromBool(self.sun_under));
        const side: u32 = if (pages == 0) 1 else SPOT_SHADOW_SIZE;
        self.spot_shadow_texture = createDepthTextureArray(self.device, side, side, @max(pages, 1), .whole, "spot_shadow_depth");
        self.spot_shadow_view = createLayeredView(self.spot_shadow_texture, wgpu.WGPUTextureViewDimension_2DArray, @max(pages, 1), "spot_shadow_view");
        self.spot_shadow_layers = layers;
        self.rebuildSceneBindGroup();
    }

    /// Point the HDR path's clear at `tonemap`/`exposure`: the background of
    /// a post-processed frame then matches the LDR path's for every tone
    /// mapper, not only the default ACES (see `hdrClearColor`). Cheap enough
    /// to call per frame — three quadratic solves.
    pub fn setHdrClearColor(self: *ForwardPipeline, tonemap: ClearTonemap, exposure: f32) void {
        self.hdr_clear_color = hdrClearColor(self.config.clear_color, tonemap, exposure);
    }

    /// Ensure the shared joint buffer holds at least `needed_draws` slots
    /// (`constants.JOINT_DRAW_STRIDE_BYTES` each — one per skinned draw alive
    /// this frame), growing 2x and rebuilding the bind group when it does not.
    ///
    /// ⚠ **Call this at most once per frame, before the first `uploadJoints`.**
    /// A grow releases the old buffer, so every pose already written into it
    /// is lost and the bind group is rebuilt around a fresh, zero-filled one —
    /// which reads as "the 9th skinned character collapses the first 8", with
    /// no validation error. `gpu/world_renderer.zig` therefore stages poses on
    /// the CPU during `collectInstances` and calls this exactly once, from
    /// `render`, with the frame's final count.
    pub fn ensureJointCapacity(self: *ForwardPipeline, needed_draws: u32) void {
        self.joint_capacity_requests +|= 1;
        if (needed_draws <= self.joint_buffer_capacity) return;
        var new_capacity = self.joint_buffer_capacity;
        while (new_capacity < needed_draws) new_capacity *= 2;
        wgpu.wgpuBindGroupRelease(self.joint_bind_group);
        wgpu.wgpuBufferRelease(self.joint_buffer);
        self.joint_buffer = createBuffer(self.device, "joints_storage", wgpu.WGPUBufferUsage_Storage | wgpu.WGPUBufferUsage_CopyDst, @as(u64, new_capacity) * JOINT_DRAW_STRIDE_BYTES);
        self.joint_bind_group = createJointBindGroup(self.device, self.joint_bind_group_layout, self.joint_buffer);
        self.joint_buffer_capacity = new_capacity;
    }

    /// Hand over the joints this frame drew with, for the next frame's motion
    /// vectors to read (`gpu/world_motion.zig`), and take `spare` in their
    /// place: the ones handed over before, or null for a new buffer. Only
    /// between frames: the poses in the buffer go with it.
    pub fn swapJoints(self: *ForwardPipeline, spare: ?JointStore) JointStore {
        const drawn = JointStore{ .buffer = self.joint_buffer, .group = self.joint_bind_group, .capacity = self.joint_buffer_capacity };
        const next = spare orelse blk: {
            const buffer = createBuffer(self.device, "joints_storage", wgpu.WGPUBufferUsage_Storage | wgpu.WGPUBufferUsage_CopyDst, @as(u64, drawn.capacity) * JOINT_DRAW_STRIDE_BYTES);
            break :blk JointStore{ .buffer = buffer, .group = createJointBindGroup(self.device, self.joint_bind_group_layout, buffer), .capacity = drawn.capacity };
        };
        self.joint_buffer = next.buffer;
        self.joint_bind_group = next.group;
        self.joint_buffer_capacity = next.capacity;
        return drawn;
    }

    /// Write one skinned draw's joint matrices (row-major `math.Mat`,
    /// column-major-uploaded like every other GPU matrix — `math.matToColMajor`)
    /// at `byte_offset` into the shared joint buffer. `byte_offset` must be a
    /// multiple of `constants.JOINT_DRAW_STRIDE_BYTES` and `joints.len` must
    /// not exceed `constants.MAX_JOINTS_PER_DRAW` — the caller
    /// (`gpu/world_renderer.zig`) guarantees both from `ensureJointCapacity`
    /// and the glTF skin's own joint count.
    pub fn uploadJoints(self: *ForwardPipeline, byte_offset: u32, joints: []const math.Mat) void {
        var scratch: [constants.MAX_JOINTS_PER_DRAW][16]f32 = undefined;
        for (joints, 0..) |joint, i| scratch[i] = math.matToColMajor(joint);
        const bytes: []const u8 = @as([*]const u8, @ptrCast(&scratch))[0 .. joints.len * 64];
        wgpu.wgpuQueueWriteBuffer(self.queue, self.joint_buffer, byte_offset, bytes.ptr, bytes.len);
    }

    /// What `assets/cache.zig` needs to build a material bind group against this
    /// pipeline: the group-1 layout, the shared sampler and the fallback views.
    pub fn materialContext(self: *const ForwardPipeline) texture_mod.MaterialContext {
        return .{
            .layout = self.material_bind_group_layout,
            .sampler = self.material_sampler,
            .sampler_nearest = self.material_sampler_nearest,
            .sampler_lying = self.material_sampler_lying,
            .white = self.white_texture.view,
            .flat_normal = self.flat_normal_texture.view,
        };
    }

    /// Grow light and/or cluster indices buffers and recreate the scene bind group.
    fn growBuffers(self: *ForwardPipeline, new_light_capacity: u32, new_indices_capacity: u32) void {
        const light_changed = new_light_capacity != self.light_buffer_capacity;
        const indices_changed = new_indices_capacity != self.cluster_indices_capacity;

        if (!light_changed and !indices_changed) return;

        // Release old bind group (will be recreated)
        wgpu.wgpuBindGroupRelease(self.scene_bind_group);

        if (light_changed) {
            wgpu.wgpuBufferRelease(self.light_buffer);
            const new_size = @as(u64, new_light_capacity) * @sizeOf(GpuLight);
            self.light_buffer = createBuffer(self.device, "lights_storage", wgpu.WGPUBufferUsage_Storage | wgpu.WGPUBufferUsage_CopyDst, new_size);
            self.light_buffer_capacity = new_light_capacity;
        }

        if (indices_changed) {
            wgpu.wgpuBufferRelease(self.cluster_indices_buffer);
            const new_size = @as(u64, new_indices_capacity) * @sizeOf(u32);
            self.cluster_indices_buffer = createBuffer(self.device, "cluster_indices", wgpu.WGPUBufferUsage_Storage | wgpu.WGPUBufferUsage_CopyDst, new_size);
            self.cluster_indices_capacity = new_indices_capacity;
        }

        // Recreate bind group with new buffers
        self.rebuildSceneBindGroup();
    }

    /// The map from above the lit surfaces read (`gpu/downfall.zig`), or null
    /// while nothing is wet or snowed on: a buffer the group has anyway then
    /// stands in its place, and nobody reads it. ⚠ Like `ensureStyleCapacity`,
    /// before anything of the frame captures a group 0.
    pub fn bindRainMap(self: *ForwardPipeline, map: ?RainMap) void {
        if (std.meta.eql(self.rain_map, map)) return;
        self.rain_map = map;
        wgpu.wgpuBindGroupRelease(self.scene_bind_group);
        self.rebuildSceneBindGroup();
    }

    fn rainMapEntry(self: *const ForwardPipeline) wgpu.WGPUBindGroupEntry {
        const map = self.rain_map orelse RainMap{ .buffer = self.cluster_offsets_buffer, .size = @as(u64, TOTAL_CLUSTERS) * @sizeOf(ClusterOffset) };
        return bindGroupEntry(17, .{ .buffer = .{ .buffer = map.buffer, .offset = 0, .size = map.size } });
    }

    /// Recreate the scene bind group (after buffer resize).
    fn rebuildSceneBindGroup(self: *ForwardPipeline) void {
        const scene_bg_entries = [_]wgpu.WGPUBindGroupEntry{
            bindGroupEntry(0, .{ .buffer = .{ .buffer = self.uniform_buffer, .offset = 0, .size = @sizeOf(SceneUniforms) } }),
            bindGroupEntry(1, .{ .buffer = .{ .buffer = self.light_buffer, .offset = 0, .size = @as(u64, self.light_buffer_capacity) * @sizeOf(GpuLight) } }),
            bindGroupEntry(2, .{ .buffer = .{ .buffer = self.cluster_indices_buffer, .offset = 0, .size = @as(u64, self.cluster_indices_capacity) * @sizeOf(u32) } }),
            bindGroupEntry(3, .{ .buffer = .{ .buffer = self.cluster_offsets_buffer, .offset = 0, .size = @as(u64, TOTAL_CLUSTERS) * @sizeOf(ClusterOffset) + self.sun_blocks.bytes() } }),
            bindGroupEntry(4, .{ .buffer = .{ .buffer = self.shadow_data_buffer, .offset = 0, .size = @sizeOf(GpuShadowData) } }),
            bindGroupEntry(5, .{ .textureView = self.csm_view }),
            bindGroupEntry(6, .{ .textureView = self.point_shadow_view }),
            bindGroupEntry(7, .{ .sampler = self.shadow_sampler }),
            bindGroupEntry(15, .{ .sampler = self.shadow_wrap_sampler }),
            bindGroupEntry(16, .{ .buffer = .{ .buffer = self.shadow_atlas_buffer, .offset = 0, .size = @sizeOf(shadow_atlas.GpuAtlas) } }),
            bindGroupEntry(8, .{ .buffer = .{ .buffer = self.env_uniform_buffer, .offset = 0, .size = @sizeOf(env_uniforms.EnvUniforms) } }),
            bindGroupEntry(9, .{ .textureView = self.env_views[0] }),
            bindGroupEntry(10, .{ .textureView = self.env_views[1] }),
            bindGroupEntry(11, .{ .textureView = self.env_views[2] }),
            bindGroupEntry(12, .{ .sampler = self.env_sampler }),
            bindGroupEntry(13, .{ .textureView = self.spot_shadow_view }),
            bindGroupEntry(14, .{ .buffer = .{ .buffer = self.style_buffer, .offset = 0, .size = @as(u64, self.style_capacity) * @sizeOf(gpu_types.StyleParams) } }),
            self.rainMapEntry(),
        };
        const scene_bg_desc = wgpu.WGPUBindGroupDescriptor{
            .nextInChain = null,
            .label = wgpu.WGPUStringView{ .data = "scene_bg", .length = 8 },
            .layout = self.scene_bind_group_layout,
            .entryCount = scene_bg_entries.len,
            .entries = &scene_bg_entries,
        };
        self.scene_bind_group = wgpu.wgpuDeviceCreateBindGroup(self.device, &scene_bg_desc);
        self.scene_group_generation +%= 1;
    }

    /// Room for `needed` style entries (index 0 included) in the style buffer,
    /// grown 2x and the scene bind group rebuilt when there is not.
    /// ⚠ Call it BEFORE the frame's probe groups are made and before any draw
    /// captures a group 0 (`WorldRenderer.render` does, from a cheap upper
    /// bound on the styled entities): a rebuild releases the group the draws
    /// already collected would name.
    pub fn ensureStyleCapacity(self: *ForwardPipeline, needed: u32) void {
        if (needed <= self.style_capacity) return;
        var new_capacity = self.style_capacity;
        while (new_capacity < needed) new_capacity *= 2;
        wgpu.wgpuBindGroupRelease(self.scene_bind_group);
        wgpu.wgpuBufferRelease(self.style_buffer);
        self.style_buffer = createBuffer(self.device, "styles_storage", wgpu.WGPUBufferUsage_Storage | wgpu.WGPUBufferUsage_CopyDst, @as(u64, new_capacity) * @sizeOf(gpu_types.StyleParams));
        self.style_capacity = new_capacity;
        self.rebuildSceneBindGroup();
    }

    /// Write the frame's styles (entry 0 first: PBR, all zero) — at most
    /// `style_capacity` of them; the caller reserved room with
    /// `ensureStyleCapacity`.
    pub fn uploadStyles(self: *ForwardPipeline, styles: []const gpu_types.StyleParams) void {
        if (styles.len == 0) return;
        const count = @min(styles.len, self.style_capacity);
        const bytes = std.mem.sliceAsBytes(styles[0..count]);
        wgpu.wgpuQueueWriteBuffer(self.queue, self.style_buffer, 0, bytes.ptr, bytes.len);
    }

    /// A reflection probe's variant of the scene bind group
    /// (docs/RENDERING.md → "Reflection probes"): every binding the scene's
    /// own holds right now, except its `EnvUniforms` (binding 8), the
    /// prefiltered panorama (9) and the BRDF table (11). The caller owns it
    /// and rebuilds it when `scene_group_generation` moves.
    pub fn sceneBindGroupWith(self: *const ForwardPipeline, env_buffer: wgpu.WGPUBuffer, specular: wgpu.WGPUTextureView, brdf_lut: wgpu.WGPUTextureView) wgpu.WGPUBindGroup {
        const entries = [_]wgpu.WGPUBindGroupEntry{
            bindGroupEntry(0, .{ .buffer = .{ .buffer = self.uniform_buffer, .offset = 0, .size = @sizeOf(SceneUniforms) } }),
            bindGroupEntry(1, .{ .buffer = .{ .buffer = self.light_buffer, .offset = 0, .size = @as(u64, self.light_buffer_capacity) * @sizeOf(GpuLight) } }),
            bindGroupEntry(2, .{ .buffer = .{ .buffer = self.cluster_indices_buffer, .offset = 0, .size = @as(u64, self.cluster_indices_capacity) * @sizeOf(u32) } }),
            bindGroupEntry(3, .{ .buffer = .{ .buffer = self.cluster_offsets_buffer, .offset = 0, .size = @as(u64, TOTAL_CLUSTERS) * @sizeOf(ClusterOffset) + self.sun_blocks.bytes() } }),
            bindGroupEntry(4, .{ .buffer = .{ .buffer = self.shadow_data_buffer, .offset = 0, .size = @sizeOf(GpuShadowData) } }),
            bindGroupEntry(5, .{ .textureView = self.csm_view }),
            bindGroupEntry(6, .{ .textureView = self.point_shadow_view }),
            bindGroupEntry(7, .{ .sampler = self.shadow_sampler }),
            bindGroupEntry(15, .{ .sampler = self.shadow_wrap_sampler }),
            bindGroupEntry(16, .{ .buffer = .{ .buffer = self.shadow_atlas_buffer, .offset = 0, .size = @sizeOf(shadow_atlas.GpuAtlas) } }),
            bindGroupEntry(8, .{ .buffer = .{ .buffer = env_buffer, .offset = 0, .size = @sizeOf(env_uniforms.EnvUniforms) } }),
            bindGroupEntry(9, .{ .textureView = specular }),
            bindGroupEntry(10, .{ .textureView = self.env_views[1] }),
            bindGroupEntry(11, .{ .textureView = brdf_lut }),
            bindGroupEntry(12, .{ .sampler = self.env_sampler }),
            // The spot shadow maps: a probe's reflection is shadowed like the scene.
            bindGroupEntry(13, .{ .textureView = self.spot_shadow_view }),
            // The styles: a toon surface is toon in a probe's reflection too.
            bindGroupEntry(14, .{ .buffer = .{ .buffer = self.style_buffer, .offset = 0, .size = @as(u64, self.style_capacity) * @sizeOf(gpu_types.StyleParams) } }),
            self.rainMapEntry(),
        };
        const desc = wgpu.WGPUBindGroupDescriptor{
            .nextInChain = null,
            .label = wgpu.WGPUStringView{ .data = "probe_scene_bg", .length = 14 },
            .layout = self.scene_bind_group_layout,
            .entryCount = entries.len,
            .entries = &entries,
        };
        return wgpu.wgpuDeviceCreateBindGroup(self.device, &desc);
    }

    /// Upload instances to a pre-allocated instance buffer.
    pub fn uploadInstances(self: *ForwardPipeline, buffer: wgpu.WGPUBuffer, instances: []const InstanceData) void {
        const bytes: []const u8 = @as([*]const u8, @ptrCast(instances.ptr))[0 .. instances.len * @sizeOf(InstanceData)];
        wgpu.wgpuQueueWriteBuffer(self.queue, buffer, 0, bytes.ptr, bytes.len);
    }

    /// Upload a mesh to GPU. Caller owns the returned MeshBuffer.
    pub fn uploadMesh(self: *ForwardPipeline, mesh: anytype) MeshBuffer {
        return uploadMeshTo(self.device, mesh);
    }

    /// Create an instance buffer for the given capacity.
    pub fn createInstanceBuffer(self: *ForwardPipeline, max_instances: u32) wgpu.WGPUBuffer {
        return createBuffer(self.device, "instances", wgpu.WGPUBufferUsage_Vertex | wgpu.WGPUBufferUsage_Storage | wgpu.WGPUBufferUsage_CopyDst, @as(u64, max_instances) * @sizeOf(InstanceData));
    }

    /// Render a frame: the shadow passes, then the main pass.
    ///
    /// `shadow_frame` is what `shadow_system.buildShadowFrame` produced this frame;
    /// pass null to skip shadow rendering entirely (the shader then reads whatever the
    /// last `uploadShadowData` left, so the two calls belong together).
    ///
    /// `draws` is rendered **in order** and each draw selects its pipeline variant
    /// from its own `translucent`/`double_sided` flags, so translucency is correct
    /// only if the caller put the opaque draws first and sorted the rest
    /// back-to-front.
    ///
    /// `hdr` selects the HDR variants (`LitVariant.hdr`: linear,
    /// un-tone-mapped output into `target_view`, which must then be
    /// `gpu/post_pipeline.hdr_format`) instead of the LDR ones — set by
    /// `WorldRenderer.render` only while a camera's `PostProcess` is active
    /// (docs/RENDERING.md → "Post-processing"). Shadow passes are unaffected:
    /// they have no colour target.
    pub fn render(self: *ForwardPipeline, target_view: wgpu.WGPUTextureView, draws: []const DrawCommand, shadow_frame: ?*const shadow_system.ShadowFrameData, hdr: bool) void {
        self.renderWithSky(target_view, draws, shadow_frame, hdr, false);
    }

    /// `render`, drawing the `Environment`'s sky when `sky` is set
    /// (docs/RENDERING.md → "Environment"): one full-screen triangle behind
    /// everything, after the opaque meshes, in the same pass. The caller has
    /// uploaded this frame's `EnvUniforms` (`uploadEnvironment`).
    pub fn renderWithSky(self: *ForwardPipeline, target_view: wgpu.WGPUTextureView, draws: []const DrawCommand, shadow_frame: ?*const shadow_system.ShadowFrameData, hdr: bool, sky: bool) void {
        self.ensureVariantsFor(draws, hdr);
        const encoder = self.begun orelse createEncoder(self.device);
        self.begun = null;

        // --- Shadow passes ---
        // Those of maps that are kept are planned already, and most often none.
        const kept_work = self.shadow_work;
        self.shadow_work = null;
        if (kept_work) |work| {
            work.drawer.encode(encoder, &work, self);
            self.sun_blocks.record(encoder, self.csm_view, self.cluster_offsets_buffer);
        } else if (shadow_frame) |frame| {
            // ⚠ Every pass of the frame gets its OWN uniform slot, written once
            // before any pass is recorded and bound by dynamic offset. They used
            // to share one 64-byte buffer rewritten per pass — and every
            // `wgpuQueueWriteBuffer` before the one submit lands before ANY
            // recorded pass runs, so every pass read the last matrix: each cube
            // face was drawn from the -Z face's view and the sun's cascade from
            // the last point light's, which erased the sun's shadow whenever a
            // point light cast (`local_shadow_render_tests.zig`).
            var slots: ShadowPassSlots = .{};
            const cascades: u32 = if (frame.has_directional) @min(frame.cascade_count, self.sun_shadow_layers) else 0;
            for (frame.cascades[0..cascades]) |cascade| slots.add(cascade.view_proj);
            if (frame.under) |*under| for (under.matrices) |matrix| slots.add(matrix);
            for (0..frame.local_shadow_count) |light_idx| {
                const local = &frame.local_shadows[light_idx];
                for (0..local.face_count) |face_idx| slots.add(local.face_view_projs[face_idx]);
            }
            for (frame.spot_shadows[0..frame.spot_shadow_count]) |spot| slots.add(spot.view_proj);
            if (frame.spot_shadow_count > 0) self.ensureSpotShadowMaps();
            if (slots.count > 0) {
                wgpu.wgpuQueueWriteBuffer(self.queue, self.shadow_pass_uniform_buffer, 0, &slots.bytes, @as(usize, slots.count) * shadow_pass_slot_stride);
            }

            var slot: u32 = 0;
            // The sun's cascades, one layer each. Skipped when nothing casts: the
            // shader is told by `sun_enabled` and never samples the stale map.
            passes.ofSun();
            for (0..cascades) |cascade| {
                const layer_view = createArrayLayerView(self.csm_texture, @intCast(cascade), "csm_cascade");
                defer wgpu.wgpuTextureViewRelease(layer_view);
                self.renderShadowPass(encoder, slot, layer_view, "sun_shadow", draws, @intCast(cascade));
                if (self.coat_maps.coats * 2 == self.sun_shadow_size and cascade < self.coat_reach and hasCoat(draws)) {
                    const things_view = createArrayLayerView(self.things_texture, @intCast(cascade), "things_cascade");
                    defer wgpu.wgpuTextureViewRelease(things_view);
                    const coats_view = createArrayLayerView(self.coats_texture, @intCast(cascade), "coats_cascade");
                    defer wgpu.wgpuTextureViewRelease(coats_view);
                    defer self.part = .all;
                    self.part = .things;
                    self.renderShadowPass(encoder, slot, things_view, "sun_things", draws, @intCast(cascade));
                    self.part = .undercoats;
                    self.renderShadowPass(encoder, slot, coats_view, "sun_undercoats", draws, @intCast(cascade));
                }
                slot += 1;
            }

            if (frame.under != null) {
                const view = createArrayLayerView(self.spot_shadow_texture, self.spot_shadow_layers, "sun_under");
                defer wgpu.wgpuTextureViewRelease(view);
                self.shadowPage(encoder, slot, view, "sun_under", draws, under_list, 4);
                slot += 4;
            }

            // Point light cubemap passes, one per face of each budgeted light.
            for (0..frame.local_shadow_count) |light_idx| {
                const local = &frame.local_shadows[light_idx];
                passes.ofLight(local.light_index);
                for (0..local.face_count) |face_idx| {
                    const layer: u32 = @intCast(light_idx * 6 + face_idx);
                    const face_view = createArrayLayerView(self.point_shadow_texture, layer, "point_face");
                    defer wgpu.wgpuTextureViewRelease(face_view);
                    self.renderShadowPass(encoder, slot, face_view, "point_shadow", draws, lamp_list);
                    slot += 1;
                }
            }

            // One perspective pass per budgeted spot, into its own array layer.
            for (0..frame.spot_shadow_count) |spot_index| {
                const layer_view = createArrayLayerView(self.spot_shadow_texture, @intCast(spot_index), "spot_layer");
                defer wgpu.wgpuTextureViewRelease(layer_view);
                passes.ofLight(frame.spot_shadows[spot_index].light_index);
                self.renderShadowPass(encoder, slot, layer_view, "spot_shadow", draws, lamp_list);
                slot += 1;
            }
            passes.ofNobody();
            self.sun_blocks.record(encoder, self.csm_view, self.cluster_offsets_buffer);
        }

        if (self.after_shadows) |step| step.record(step.context, encoder, self);
        self.after_shadows = null;
        if (self.before_main) |step| step.record(step.context, encoder, self);
        self.before_main = null;
        if (self.last_before_main) |step| step.record(step.context, encoder, self);
        self.last_before_main = null;
        var frame = Submitting{ .encoder = encoder };
        if (self.light_step) |step| step.record(step.context, &frame, self);
        self.light_step = null;

        // --- Main pass ---
        {
            // `hdr_clear_color` (not `config.clear_color`) for the HDR path —
            // see that field's doc comment for why the same raw value would
            // be tone-mapped and gamma-encoded twice.
            const clear_color = if (hdr) self.hdr_clear_color else self.config.clear_color;
            const color_attachment = wgpu.WGPURenderPassColorAttachment{
                .view = target_view,
                .depthSlice = wgpu.WGPU_DEPTH_SLICE_UNDEFINED,
                .resolveTarget = null,
                .loadOp = wgpu.WGPULoadOp_Clear,
                .storeOp = wgpu.WGPUStoreOp_Store,
                .clearValue = .{
                    .r = clear_color[0],
                    .g = clear_color[1],
                    .b = clear_color[2],
                    .a = clear_color[3],
                },
            };
            const depth_attachment = wgpu.WGPURenderPassDepthStencilAttachment{
                .view = self.depth_view,
                .depthLoadOp = if (self.depth_begun) wgpu.WGPULoadOp_Load else wgpu.WGPULoadOp_Clear,
                .depthStoreOp = wgpu.WGPUStoreOp_Store,
                .depthClearValue = 1.0,
                .depthReadOnly = @intFromBool(false),
                .stencilLoadOp = wgpu.WGPULoadOp_Undefined,
                .stencilStoreOp = wgpu.WGPUStoreOp_Undefined,
                .stencilClearValue = 0,
                .stencilReadOnly = @intFromBool(true),
            };
            self.depth_begun = false;
            const main_desc = wgpu.WGPURenderPassDescriptor{
                .nextInChain = null,
                .label = wgpu.WGPUStringView{ .data = "main", .length = 4 },
                .colorAttachmentCount = 1,
                .colorAttachments = &color_attachment,
                .depthStencilAttachment = &depth_attachment,
                .occlusionQuerySet = null,
                .timestampWrites = null,
            };
            const pass = passes.beginRender(frame.encoder, &main_desc);
            wgpu.wgpuRenderPassEncoderSetBindGroup(pass, 0, self.scene_bind_group, 0, null);

            // Only re-set the pipeline when the variant actually changes: with the
            // draws grouped opaque-then-translucent that is at most a handful of
            // switches per frame instead of one per draw. Group 0 (scene) and
            // group 1 (material) stay bound across a skinned/unskinned switch —
            // both pipelines share the exact same `scene_bind_group_layout` and
            // `material_bind_group_layout` objects, so the sub-layouts are
            // identical and WebGPU keeps the bind groups valid.
            var current: ?wgpu.WGPURenderPipeline = null;
            var bound_scene = self.scene_bind_group;
            // After what hides it and before what shows it through: a sky
            // pixel under a mesh is never shaded. Its depth is the far plane's.
            var sky_left = sky;
            for (draws) |draw| {
                // A caster the camera cannot see: its shadow was drawn above.
                // Glass shows what this pass draws, so it waits for it.
                if (draw.shadow_only or draw.seesThrough()) continue;
                if (sky_left and draw.translucent) {
                    self.encodeSky(pass, hdr, &current, &bound_scene);
                    sky_left = false;
                }
                self.encodeMainDraw(pass, draw, hdr, &current, &bound_scene);
            }
            if (sky_left) self.encodeSky(pass, hdr, &current, &bound_scene);

            passes.endRender(pass);
        }

        // Submit, and give both handles back: this runs every frame the
        // preview draws, and it leaked an encoder and a command buffer each
        // time (`submit_tests.zig`).
        frame.end(self.queue);
        self.arrived = frame.arrived;
    }

    /// The `Environment`'s sky, where nothing has been drawn yet. Its layout is
    /// group 0 alone — the `scene_bind_group_layout` every mesh pipeline starts
    /// with, so the groups the meshes bound stay valid.
    fn encodeSky(self: *const ForwardPipeline, pass: wgpu.WGPURenderPassEncoder, hdr: bool, current: *?wgpu.WGPURenderPipeline, bound_scene: *wgpu.WGPUBindGroup) void {
        // Not a reflection probe's, which the last mesh may have left.
        if (bound_scene.* != self.scene_bind_group) {
            wgpu.wgpuRenderPassEncoderSetBindGroup(pass, 0, self.scene_bind_group, 0, null);
            bound_scene.* = self.scene_bind_group;
        }
        const sky_pipeline = if (self.sky_instead) |instead| instead.pipeline else if (hdr) self.sky_pipeline_hdr.? else self.sky_pipeline;
        wgpu.wgpuRenderPassEncoderSetPipeline(pass, sky_pipeline);
        if (self.sky_instead) |instead| wgpu.wgpuRenderPassEncoderSetBindGroup(pass, 1, instead.group, 0, null);
        wgpu.wgpuRenderPassEncoderDraw(pass, 3, 1, 0, 0);
        current.* = sky_pipeline;
        const over = self.over_sky orelse return;
        wgpu.wgpuRenderPassEncoderSetPipeline(pass, over.pipeline);
        wgpu.wgpuRenderPassEncoderSetBindGroup(pass, 1, over.group, 0, null);
        wgpu.wgpuRenderPassEncoderDraw(pass, 3, 1, 0, 0);
        current.* = over.pipeline;
    }

    /// One draw of the main pass (or the translucent pass): its pipeline
    /// variant — set only when it differs from `current` — its material, its
    /// buffers, and the instanced call.
    fn encodeMainDraw(self: *const ForwardPipeline, pass: wgpu.WGPURenderPassEncoder, draw: DrawCommand, hdr: bool, current: *?wgpu.WGPURenderPipeline, bound_scene: *wgpu.WGPUBindGroup) void {
        // A draw inside a reflection probe reflects the probe: its own group 0.
        const scene_group = draw.scene_bind_group orelse self.scene_bind_group;
        if (scene_group != bound_scene.*) {
            wgpu.wgpuRenderPassEncoderSetBindGroup(pass, 0, scene_group, 0, null);
            bound_scene.* = scene_group;
        }
        if (draw.fur) {
            current.* = self.fur.encode(self, pass, &draw, if (hdr) .hdr else .ldr);
            return;
        }
        if (draw.indirect) |indirect| return self.encodeIndirectDraw(pass, draw, indirect, hdr, current);
        const skinned = draw.skin_vertex_buffer != null;
        // It exists by now: `renderWithSky` and `renderTranslucent` build what
        // their draws need before recording (`ensureVariantsFor`).
        // A custom material brings its own pair (docs/RENDERING.md → "Custom
        // materials"), and so do one with layers and a terrain with ground
        // materials (docs/RENDERING.md → "Ground materials").
        const custom = if (draw.custom) |pair| pair.under(self.soft_sun, hdr) else null;
        const grounded = if (draw.custom == null) self.ground.pipelineFor(self, draw, hdr) else null;
        const layered = if (draw.custom == null and grounded == null) self.layered.pipelineFor(self, draw, hdr) else null;
        const surfaced = if (draw.custom == null and grounded == null and layered == null) self.surfaced.pipelineFor(self, draw, hdr) else null;
        const pipeline = if (custom != null)
            custom
        else if (grounded) |with_ground|
            with_ground
        else if (layered) |with_layers|
            with_layers
        else if (surfaced) |with_depth|
            with_depth
        else
            self.lit.drawn(self.litVariant(draw, hdr)).?;
        if (current.* != pipeline) {
            wgpu.wgpuRenderPassEncoderSetPipeline(pass, pipeline);
            current.* = pipeline;
        }
        wgpu.wgpuRenderPassEncoderSetBindGroup(pass, 1, draw.material_bind_group orelse self.default_material_bind_group, 0, null);
        wgpu.wgpuRenderPassEncoderSetVertexBuffer(pass, 0, draw.vertex_buffer, 0, @as(u64, draw.vertex_count) * @sizeOf(Vertex));
        wgpu.wgpuRenderPassEncoderSetVertexBuffer(pass, 1, draw.instance_buffer, @as(u64, draw.instance_offset) * @sizeOf(InstanceData), @as(u64, draw.instance_count) * @sizeOf(InstanceData));
        if (custom != null and !skinned) bindCustomColors(pass, &draw);
        if (skinned) {
            wgpu.wgpuRenderPassEncoderSetVertexBuffer(pass, 2, draw.skin_vertex_buffer.?, 0, @as(u64, draw.vertex_count) * @sizeOf(gltf.SkinVertex));
            var dynamic_offset: u32 = draw.joint_offset;
            wgpu.wgpuRenderPassEncoderSetBindGroup(pass, 2, self.joint_bind_group, 1, &dynamic_offset);
        }
        if (layered != null or surfaced != null) {
            // Its layout counts four groups, so an unskinned one binds the
            // joints too and never reads them.
            const unused: u32 = 0;
            if (!skinned) wgpu.wgpuRenderPassEncoderSetBindGroup(pass, 2, self.joint_bind_group, 1, &unused);
            wgpu.wgpuRenderPassEncoderSetBindGroup(pass, 3, if (surfaced != null) self.surfaced.groupFor(draw) else self.layered.groupFor(draw), 0, null);
        }
        if (grounded != null) {
            const unused: u32 = 0;
            wgpu.wgpuRenderPassEncoderSetBindGroup(pass, 2, self.joint_bind_group, 1, &unused);
            wgpu.wgpuRenderPassEncoderSetBindGroup(pass, 3, draw.ground.?.group, 0, null);
        }
        if (custom == null) if (draw.uv_pair_buffer) |uvs| {
            wgpu.wgpuRenderPassEncoderSetVertexBuffer(pass, uvPairSlot(skinned), uvs, 0, @as(u64, draw.vertex_count) * uv_pair_stride);
        };
        encodeSeen(pass, &draw);
    }

    /// A GPU-driven draw in the main pass (docs/SCALE.md → "Drawing"): its
    /// own pipeline over the same group 0 and 1, its group 2, and the call
    /// whose instance count the cull pass wrote.
    fn encodeIndirectDraw(self: *const ForwardPipeline, pass: wgpu.WGPURenderPassEncoder, draw: DrawCommand, indirect: *const IndirectDraw, hdr: bool, current: *?wgpu.WGPURenderPipeline) void {
        const pipeline = indirect.main[@intFromBool(hdr)] orelse return;
        if (current.* != pipeline) {
            wgpu.wgpuRenderPassEncoderSetPipeline(pass, pipeline);
            current.* = pipeline;
        }
        wgpu.wgpuRenderPassEncoderSetBindGroup(pass, 1, draw.material_bind_group orelse self.default_material_bind_group, 0, null);
        wgpu.wgpuRenderPassEncoderSetBindGroup(pass, 2, indirect.main_group, 0, null);
        if (!indirect.indexed) {
            wgpu.wgpuRenderPassEncoderDrawIndirect(pass, indirect.args, indirect.main_offset);
            return;
        }
        wgpu.wgpuRenderPassEncoderSetVertexBuffer(pass, 0, draw.vertex_buffer, 0, @as(u64, draw.vertex_count) * @sizeOf(Vertex));
        wgpu.wgpuRenderPassEncoderSetIndexBuffer(pass, draw.index_buffer.?, wgpu.WGPUIndexFormat_Uint32, 0, @as(u64, draw.index_count) * @sizeOf(u32));
        wgpu.wgpuRenderPassEncoderDrawIndexedIndirect(pass, indirect.args, indirect.main_offset);
    }

    /// The translucent draws, in a pass of their own after the opaque one
    /// (docs/RENDERING.md → "Transparency"): the colour and depth the main
    /// pass left are loaded, never cleared, and `draws` are drawn in the order
    /// given — the caller sorts them back to front and may interleave other
    /// passes (a particle emitter behind a pane) between two calls. The same
    /// pipelines and bind groups as the main pass, so a translucent draw here
    /// is the pixels it was when it shared the main pass. No-op with no draws.
    pub fn renderTranslucent(self: *ForwardPipeline, target_view: wgpu.WGPUTextureView, draws: []const DrawCommand, hdr: bool) void {
        if (draws.len == 0) return;
        self.renderOver(target_view, draws, hdr, "translucent");
    }

    /// The glass among the opaque `draws`, over the picture without it
    /// (docs/RENDERING.md → "Surface layers"), which the caller has handed to
    /// `LayeredPipelines.takeBehind`. It writes depth as any solid surface.
    pub fn renderSeeThrough(self: *ForwardPipeline, target_view: wgpu.WGPUTextureView, draws: []const DrawCommand, hdr: bool) void {
        self.renderOver(target_view, draws, hdr, "glass");
    }

    fn renderOver(self: *ForwardPipeline, target_view: wgpu.WGPUTextureView, draws: []const DrawCommand, hdr: bool, name: []const u8) void {
        const glass = std.mem.eql(u8, name, "glass");
        self.ensureVariantsFor(draws, hdr);
        const encoder = createEncoder(self.device);
        const color_attachment = wgpu.WGPURenderPassColorAttachment{
            .view = target_view,
            .depthSlice = wgpu.WGPU_DEPTH_SLICE_UNDEFINED,
            .resolveTarget = null,
            .loadOp = wgpu.WGPULoadOp_Load,
            .storeOp = wgpu.WGPUStoreOp_Store,
            .clearValue = .{ .r = 0, .g = 0, .b = 0, .a = 1 },
        };
        // Loaded AND writable: a skinned draw with alpha below 1 still draws
        // through the opaque skinned pipeline (docs/RENDERING.md →
        // "Animation", the scope cut), which writes depth.
        const depth_attachment = wgpu.WGPURenderPassDepthStencilAttachment{
            .view = self.depth_view,
            .depthLoadOp = wgpu.WGPULoadOp_Load,
            .depthStoreOp = wgpu.WGPUStoreOp_Store,
            .depthClearValue = 1.0,
            .depthReadOnly = @intFromBool(false),
            .stencilLoadOp = wgpu.WGPULoadOp_Undefined,
            .stencilStoreOp = wgpu.WGPUStoreOp_Undefined,
            .stencilClearValue = 0,
            .stencilReadOnly = @intFromBool(true),
        };
        const desc = wgpu.WGPURenderPassDescriptor{
            .nextInChain = null,
            .label = wgpu.WGPUStringView{ .data = name.ptr, .length = name.len },
            .colorAttachmentCount = 1,
            .colorAttachments = &color_attachment,
            .depthStencilAttachment = &depth_attachment,
            .occlusionQuerySet = null,
            .timestampWrites = null,
        };
        const pass = passes.beginRender(encoder, &desc);
        wgpu.wgpuRenderPassEncoderSetBindGroup(pass, 0, self.scene_bind_group, 0, null);
        var current: ?wgpu.WGPURenderPipeline = null;
        var bound_scene = self.scene_bind_group;
        for (draws) |draw| {
            if (glass and (draw.shadow_only or !draw.seesThrough())) continue;
            self.encodeMainDraw(pass, draw, hdr, &current, &bound_scene);
        }
        passes.endRender(pass);
        submit.submitEncoder(self.queue, encoder, name);
    }

    /// The outline pass (docs/RENDERING.md → "Outlines"): every `Outline`'s
    /// inverted hull, after the opaque pass and before the decals, loading
    /// the colour and depth the main pass left. Each draw's `InstanceData` is
    /// read as the line's colour and width (`shaders/outline.wgsl`); its
    /// `color_buffer` is the vertex-colour slot. No-op with no draws.
    pub fn renderOutlines(self: *ForwardPipeline, target_view: wgpu.WGPUTextureView, draws: []const DrawCommand, hdr: bool) void {
        if (draws.len == 0) return;
        for (draws) |draw| self.ensureOutlinePipeline(draw.skin_vertex_buffer != null, hdr);
        const encoder = createEncoder(self.device);
        const color_attachment = wgpu.WGPURenderPassColorAttachment{
            .view = target_view,
            .depthSlice = wgpu.WGPU_DEPTH_SLICE_UNDEFINED,
            .resolveTarget = null,
            .loadOp = wgpu.WGPULoadOp_Load,
            .storeOp = wgpu.WGPUStoreOp_Store,
            .clearValue = .{ .r = 0, .g = 0, .b = 0, .a = 1 },
        };
        const depth_attachment = wgpu.WGPURenderPassDepthStencilAttachment{
            .view = self.depth_view,
            .depthLoadOp = wgpu.WGPULoadOp_Load,
            .depthStoreOp = wgpu.WGPUStoreOp_Store,
            .depthClearValue = 1.0,
            .depthReadOnly = @intFromBool(false),
            .stencilLoadOp = wgpu.WGPULoadOp_Undefined,
            .stencilStoreOp = wgpu.WGPUStoreOp_Undefined,
            .stencilClearValue = 0,
            .stencilReadOnly = @intFromBool(true),
        };
        const desc = wgpu.WGPURenderPassDescriptor{
            .nextInChain = null,
            .label = wgpu.WGPUStringView{ .data = "outlines", .length = 8 },
            .colorAttachmentCount = 1,
            .colorAttachments = &color_attachment,
            .depthStencilAttachment = &depth_attachment,
            .occlusionQuerySet = null,
            .timestampWrites = null,
        };
        const pass = passes.beginRender(encoder, &desc);
        wgpu.wgpuRenderPassEncoderSetBindGroup(pass, 0, self.scene_bind_group, 0, null);
        var current: ?wgpu.WGPURenderPipeline = null;
        for (draws) |draw| {
            const skinned = draw.skin_vertex_buffer != null;
            const pipeline = self.outline_pipelines[@intFromBool(skinned)][@intFromBool(hdr)].?;
            if (current != pipeline) {
                wgpu.wgpuRenderPassEncoderSetPipeline(pass, pipeline);
                current = pipeline;
            }
            wgpu.wgpuRenderPassEncoderSetVertexBuffer(pass, 0, draw.vertex_buffer, 0, @as(u64, draw.vertex_count) * @sizeOf(Vertex));
            wgpu.wgpuRenderPassEncoderSetVertexBuffer(pass, 1, draw.instance_buffer, @as(u64, draw.instance_offset) * @sizeOf(InstanceData), @as(u64, draw.instance_count) * @sizeOf(InstanceData));
            // The colour slot: real colours, or any buffer of enough bytes the
            // shader is told (flags.y = 0) not to read.
            wgpu.wgpuRenderPassEncoderSetVertexBuffer(pass, 2, draw.color_buffer orelse draw.vertex_buffer, 0, @as(u64, draw.vertex_count) * 4);
            // The hull normals (`pushOutline` never queues a draw without them).
            const hull_normals = draw.outline_normal_buffer orelse continue;
            wgpu.wgpuRenderPassEncoderSetVertexBuffer(pass, 3, hull_normals, 0, @as(u64, draw.vertex_count) * 12);
            if (skinned) {
                wgpu.wgpuRenderPassEncoderSetVertexBuffer(pass, 4, draw.skin_vertex_buffer.?, 0, @as(u64, draw.vertex_count) * @sizeOf(gltf.SkinVertex));
                var joint_offset: u32 = draw.joint_offset;
                wgpu.wgpuRenderPassEncoderSetBindGroup(pass, 1, self.joint_bind_group, 1, &joint_offset);
            }
            if (draw.index_buffer) |index_buffer| {
                wgpu.wgpuRenderPassEncoderSetIndexBuffer(pass, index_buffer, wgpu.WGPUIndexFormat_Uint32, 0, @as(u64, draw.index_count) * @sizeOf(u32));
                wgpu.wgpuRenderPassEncoderDrawIndexed(pass, draw.index_count, draw.instance_count, 0, 0, 0);
            } else {
                wgpu.wgpuRenderPassEncoderDraw(pass, draw.vertex_count, draw.instance_count, 0, 0);
            }
        }
        passes.endRender(pass);
        submit.submitEncoder(self.queue, encoder, "outlines");
    }

    /// Build the outline pipeline for `skinned` × `hdr` on first use.
    fn ensureOutlinePipeline(self: *ForwardPipeline, skinned: bool, hdr: bool) void {
        const slot = &self.outline_pipelines[@intFromBool(skinned)][@intFromBool(hdr)];
        if (slot.* != null) return;
        slot.* = createOutlinePipeline(
            self.device,
            self.scene_bind_group_layout,
            self.joint_bind_group_layout,
            if (hdr) self.hdr_format else self.surface_format,
            skinned,
            if (hdr) "fs_outline_hdr" else "fs_outline",
        );
    }

    /// Compile a custom material (docs/RENDERING.md → "Custom materials"):
    /// the engine's module with `source` (the project's `.wgsl`) in it
    /// (`custom_module.zig`), built into its LDR and HDR pipelines under an
    /// error scope. What the compiler says of it is in the build's `answer`:
    /// at once from wgpu-native, in a later task of the page from a browser.
    /// `instance` lets a wgpu-native that did not answer at once be waited for.
    pub fn buildCustomPipelines(
        self: *ForwardPipeline,
        allocator: std.mem.Allocator,
        source: []const u8,
        skinned: bool,
        double_sided: bool,
        instance: ?wgpu.WGPUInstance,
    ) error{OutOfMemory}!CustomBuild {
        const answer = try ShaderAnswer.create(allocator);
        answer.push(self.device);
        const soft = self.softSunOf(allocator, source) catch |err| {
            answer.pop(self.device, instance);
            answer.release();
            return err;
        };
        const shader = self.createCustomModule(allocator, source, skinned) catch |err| {
            if (soft) |held| allocator.free(held.source);
            answer.pop(self.device, instance);
            answer.release();
            return err;
        };
        // What takes seconds is made for the picture that is drawn now.
        const kinds = [2]bool{ !self.sparing or !self.picture_hdr, !self.sparing or self.picture_hdr };
        var pipelines = self.createCustomKinds(shader, self.shapeOf(source, skinned, double_sided), kinds, !self.sparing or self.picture_mirrors);
        pipelines.soft = soft;
        answer.pop(self.device, instance);
        if (self.sparing) {
            pipelines.rest = .{ .module = shader.module, .mirrors = shader.mirrors, .allocator = allocator, .instance = instance };
        } else pipeline_share.releaseShaderModule(shader.module);
        return .{ .pipelines = pipelines, .answer = answer };
    }

    /// What the pipelines of `source` are made for in the frames that are drawn now.
    pub fn shapeOf(self: *const ForwardPipeline, source: []const u8, skinned: bool, double_sided: bool) CustomShape {
        return .{ .skinned = skinned, .double_sided = double_sided, .probes = self.probes, .cuts = std.mem.indexOf(u8, source, "discard") != null, .soft_sun = self.soft_sun and self.customSuns(source) == .both };
    }

    /// Which suns the module of a game's `source` is made for now. One that asks a
    /// soft sun's part for something itself has it whatever the sun.
    fn customSuns(self: *const ForwardPipeline, source: []const u8) sun_asks.Suns {
        return if ((self.hardSunOnly() or self.keepsHardSun(source)) and !sun_asks.namesTheRays(source)) .hard else .both;
    }

    /// Whether a game's `source` has a hard edge under a soft sun too, on Direct3D 12: one that asks the sun
    /// about another place, water's for its bed, or too often about its own, in a `Weather` once less, takes its
    /// old compiler half a minute with the rays. And Windows' software driver gets them wrong sooner
    /// (docs/RENDERING.md -> "Traps"). Whether light bounces has no say in it: that comes in later, in shaders
    /// made from the text of those before it (`pipeline_share.Twin`).
    fn keepsHardSun(self: *const ForwardPipeline, source: []const u8) bool {
        const has_weather = self.weathered != .none;
        if (self.misreads_rays) return !sun_asks.raysAreRight(source, has_weather);
        return self.sparing and !sun_asks.raysAreWorthIt(source, has_weather);
    }

    /// What it takes to draw `source` under a soft sun later, if what is made of it now
    /// cannot.
    pub fn softSunOf(self: *ForwardPipeline, allocator: std.mem.Allocator, source: []const u8) error{OutOfMemory}!?CustomPipelines.SoftSun {
        if (self.customSuns(source) == .both or self.keepsHardSun(source)) return null;
        return .{ .builder = &self.builder, .source = try allocator.dupe(u8, source), .allocator = allocator };
    }

    /// The engine's module with `source` in it, for a mesh of that kind. What the
    /// compiler says of it is in the scope that is open.
    pub fn createCustomModule(self: *ForwardPipeline, allocator: std.mem.Allocator, source: []const u8, skinned: bool) error{OutOfMemory}!CustomModule {
        if (std.mem.indexOf(u8, source, "sun_shadow_map") != null) self.sun_map_read = true;
        const engine = custom_module.Engine.material(source, skinned, self.customSuns(source));
        const module_source = try custom_module.composeWith(allocator, engine, source);
        defer allocator.free(module_source);
        return .{ .module = createShaderModule(self.device, "custom_material", module_source), .mirrors = engine.mirrors };
    }

    /// The pipelines of such a module, on whatever thread. Warm-up and first use
    /// both build the extra stage under the custom shader's error scope. Its
    /// targets are the same for every camera.
    pub fn createCustomKinds(self: *const ForwardPipeline, shader: CustomModule, shape: CustomShape, kinds: [2]bool, mirrors: bool) CustomPipelines {
        var made = CustomPipelines{ .kinds = @splat(null), .shape = shape };
        for (&made.kinds, kinds, [_]CustomKind{ .ldr, .hdr }) |*kind, wanted, which| {
            if (wanted) kind.* = self.createCustomKind(shader.module, shape, which);
        }
        if (shader.mirrors and mirrors) made.mirror = self.createCustomKind(shader.module, shape, .mirror);
        return made;
    }

    fn createCustomKind(self: *const ForwardPipeline, shader: wgpu.WGPUShaderModule, shape: CustomShape, kind: CustomKind) wgpu.WGPURenderPipeline {
        return self.base().createCustom(shader, shape, kind, self.weathered, shape.soft_sun);
    }

    /// Have the kind of a custom material there that this picture asks for, and
    /// its mirror. The compiler has taken its module and another kind of it;
    /// should it refuse one all the same, the draw is a plain surface from then
    /// on, or mirrors nothing.
    pub fn ensureCustom(self: *ForwardPipeline, custom: *CustomPipelines, hdr: bool) void {
        self.ensureRest(custom, hdr);
        if (!self.soft_sun) return;
        const soft = if (custom.soft) |*soft| soft else return;
        const own = &soft.kinds[@intFromBool(hdr)];
        if (own.pipeline != null or soft.refused[@intFromBool(hdr)] or custom.kinds[@intFromBool(hdr)] == null) return;
        // The order has a copy of its own: the file may change meanwhile.
        const source = if (own.order == null) pipeline_share.allocator.dupe(u8, soft.source) catch return else &.{};
        const recipe: pipeline_builder.Recipe = .{ .custom = .{ .base = self.base(), .source = source, .shape = custom.shape, .hdr = hdr, .weather = self.weathered } };
        // The biggest of all: not even a new scene waits for it.
        if (self.watched) self.builder.behind(own, recipe) else self.builder.now(own, recipe);
        if (own.pipeline == null and own.order == null) soft.refused[@intFromBool(hdr)] = true;
    }

    /// What is still to be made of its module, but for the kind of picture that nobody draws.
    fn ensureRest(self: *ForwardPipeline, custom: *CustomPipelines, hdr: bool) void {
        const rest = custom.rest orelse return;
        const kind = &custom.kinds[@intFromBool(hdr)];
        if (kind.* == null) self.makeLate(custom, kind, if (hdr) .hdr else .ldr);
        if (rest.mirrors and self.picture_mirrors and custom.rest != null and custom.mirror == null) self.makeLate(custom, &custom.mirror, .mirror);
        if (custom.rest) |left| if (custom.isWhole(left.mirrors)) letRestGo(custom);
    }

    fn letRestGo(custom: *CustomPipelines) void {
        pipeline_share.releaseShaderModule(custom.rest.?.module);
        custom.rest = null;
    }

    /// `kind` can't be made. Without its mirror a surface is drawn as before, for
    /// either kind of picture, so the module stays for those.
    fn giveUp(custom: *CustomPipelines, kind: CustomKind) void {
        if (kind == .mirror) custom.rest.?.mirrors = false else letRestGo(custom);
    }

    /// One pipeline of a module that is there already. A refusal is said once,
    /// and that kind is not asked for again.
    fn makeLate(self: *ForwardPipeline, custom: *CustomPipelines, into: *wgpu.WGPURenderPipeline, kind: CustomKind) void {
        const rest = custom.rest.?;
        const answer = ShaderAnswer.create(rest.allocator) catch return giveUp(custom, kind);
        defer answer.release();
        answer.push(self.device);
        const made = self.createCustomKind(rest.module, custom.shape, kind);
        answer.pop(self.device, rest.instance);
        if (answer.isIn() and answer.problem() == null) {
            into.* = made;
            return;
        }
        pipeline_share.releaseRenderPipeline(made);
        giveUp(custom, kind);
        const said = answer.problem() orelse "the compiler did not answer";
        switch (kind) {
            .ldr, .hdr => std.log.err("a custom material does not compile for a picture {s} post-processing; drawn without its shader: {s}", .{ if (kind == .hdr) "with" else "without", said }),
            .mirror => std.log.warn("the mirror of a custom material does not compile; it mirrors nothing: {s}", .{said}),
        }
    }

    fn hasCoat(draws: []const DrawCommand) bool {
        for (draws) |*draw| if (draw.fur) return true;
        return false;
    }

    /// One depth-only pass into `view` from the light view-projection already
    /// written at uniform `slot` (`ShadowPassSlots`). Only draws that opted into
    /// casting (`DrawCommand.cast_shadows`) and let no light through contribute. `indirect_list` is
    /// which of a GPU-driven draw's shadow lists this pass draws: the sun
    /// cascade's index, `lamp_list` for a point face or spot, or `under_list` for the page.
    fn renderShadowPass(
        self: *ForwardPipeline,
        encoder: wgpu.WGPUCommandEncoder,
        slot: u32,
        view: wgpu.WGPUTextureView,
        label: []const u8,
        draws: []const DrawCommand,
        indirect_list: u32,
    ) void {
        self.shadowPage(encoder, slot, view, label, draws, indirect_list, 1);
    }

    fn shadowPage(self: *ForwardPipeline, encoder: wgpu.WGPUCommandEncoder, slot: u32, view: wgpu.WGPUTextureView, label: []const u8, draws: []const DrawCommand, indirect_list: u32, comptime parts: u32) void {
        const attachment = wgpu.WGPURenderPassDepthStencilAttachment{
            .view = view,
            .depthLoadOp = wgpu.WGPULoadOp_Clear,
            .depthStoreOp = wgpu.WGPUStoreOp_Store,
            .depthClearValue = 1.0,
            .depthReadOnly = @intFromBool(false),
            .stencilLoadOp = wgpu.WGPULoadOp_Undefined,
            .stencilStoreOp = wgpu.WGPUStoreOp_Undefined,
            .stencilClearValue = 0,
            .stencilReadOnly = @intFromBool(true),
        };
        const desc = wgpu.WGPURenderPassDescriptor{
            .nextInChain = null,
            .label = wgpu.WGPUStringView{ .data = label.ptr, .length = label.len },
            .colorAttachmentCount = 0,
            .colorAttachments = null,
            .depthStencilAttachment = &attachment,
            .occlusionQuerySet = null,
            .timestampWrites = null,
        };
        const pass = passes.beginRender(encoder, &desc);
        var current: wgpu.WGPURenderPipeline = null;
        for (0..parts) |tile| {
            if (parts > 1) {
                const side = SPOT_SHADOW_SIZE / 2;
                const x: u32 = @intCast((tile % 2) * side);
                const y: u32 = @intCast((tile / 2) * side);
                wgpu.wgpuRenderPassEncoderSetViewport(pass, @floatFromInt(x), @floatFromInt(y), @floatFromInt(side), @floatFromInt(side), 0, 1);
                wgpu.wgpuRenderPassEncoderSetScissorRect(pass, x, y, side, side);
            }
            const dynamic_offset: u32 = (slot + @as(u32, @intCast(tile))) * shadow_pass_slot_stride;
            wgpu.wgpuRenderPassEncoderSetBindGroup(pass, 0, self.shadow_bind_group, 1, &dynamic_offset);
            for (draws) |*draw| switch (self.part) {
                .all => if (!draw.lets_light) self.encodeShadowDraw(pass, draw, indirect_list, .whole, &current),
                .things => if (!draw.lets_light and !draw.fur) self.encodeShadowDraw(pass, draw, indirect_list, .short, &current),
                .undercoats => if (draw.fur and draw.cast_shadows) self.fur.encodeUndercoat(self, pass, draw),
            };
        }
        passes.endRender(pass);
    }

    /// One draw into a shadow pass whose light is bound as group 0. `indirect_list`
    /// names the casters of a GPU-driven draw, `depth` the kind of the map, `current`
    /// the pipeline that is set.
    pub fn encodeShadowDraw(self: *const ForwardPipeline, pass: wgpu.WGPURenderPassEncoder, draw: *const DrawCommand, indirect_list: u32, depth: MapDepth, current: *wgpu.WGPURenderPipeline) void {
        if (!draw.cast_shadows) return;
        if (draw.fur) {
            current.* = self.fur.encode(self, pass, draw, .shadow);
            return;
        }
        if (draw.indirect) |indirect| {
            // A GPU-driven draw: its own depth-only pipeline (group 0 is
            // the same light layout, so the bind group above stays), the
            // list the cull pass filled for this pass as group 1.
            const pipeline = (indirect.shadow orelse return)[@backingInt(depth)] orelse return;
            if (current.* != pipeline) {
                wgpu.wgpuRenderPassEncoderSetPipeline(pass, pipeline);
                current.* = pipeline;
            }
            wgpu.wgpuRenderPassEncoderSetBindGroup(pass, 1, indirect.shadow_groups[indirect_list], 0, null);
            if (!indirect.indexed) {
                // A card's shadow: vertex-pulled, no buffers.
                wgpu.wgpuRenderPassEncoderDrawIndirect(pass, indirect.args, indirect.shadow_offsets[indirect_list]);
                return;
            }
            wgpu.wgpuRenderPassEncoderSetVertexBuffer(pass, 0, draw.vertex_buffer, 0, @as(u64, draw.vertex_count) * @sizeOf(Vertex));
            wgpu.wgpuRenderPassEncoderSetIndexBuffer(pass, draw.index_buffer.?, wgpu.WGPUIndexFormat_Uint32, 0, @as(u64, draw.index_count) * @sizeOf(u32));
            wgpu.wgpuRenderPassEncoderDrawIndexedIndirect(pass, indirect.args, indirect.shadow_offsets[indirect_list]);
            return;
        }
        const skinned = draw.skin_vertex_buffer != null;
        const cutout = draw.alpha_cutoff > 0;
        // Group 0 (the light VP) stays valid across this switch — every
        // shadow pipeline starts its layout with `shadow_bind_group_layout`.
        const pipeline = (if (depth == .short) &self.short_shadow_pipelines.? else &self.shadow_pipelines)[@intFromBool(skinned)][@intFromBool(cutout)];
        if (current.* != pipeline) {
            wgpu.wgpuRenderPassEncoderSetPipeline(pass, pipeline);
            current.* = pipeline;
        }
        wgpu.wgpuRenderPassEncoderSetVertexBuffer(pass, 0, draw.vertex_buffer, 0, @as(u64, draw.vertex_count) * @sizeOf(Vertex));
        wgpu.wgpuRenderPassEncoderSetVertexBuffer(pass, 1, draw.instance_buffer, @as(u64, draw.instance_offset) * @sizeOf(InstanceData), @as(u64, draw.instance_count) * @sizeOf(InstanceData));
        if (skinned) {
            wgpu.wgpuRenderPassEncoderSetVertexBuffer(pass, 2, draw.skin_vertex_buffer.?, 0, @as(u64, draw.vertex_count) * @sizeOf(gltf.SkinVertex));
            var joint_offset: u32 = draw.joint_offset;
            // Group 1 in the shadow pass (see `createSkinShadowPipeline`'s doc comment).
            wgpu.wgpuRenderPassEncoderSetBindGroup(pass, 1, self.joint_bind_group, 1, &joint_offset);
        }
        // The alpha-tested variants read the base colour, so they need the
        // very same group-1 layout the main pass uses — group 2 when the
        // joints already took group 1.
        if (cutout) {
            const material = draw.material_bind_group orelse self.default_material_bind_group;
            wgpu.wgpuRenderPassEncoderSetBindGroup(pass, if (skinned) 2 else 1, material, 0, null);
        }
        if (draw.index_buffer) |index_buffer| {
            wgpu.wgpuRenderPassEncoderSetIndexBuffer(pass, index_buffer, wgpu.WGPUIndexFormat_Uint32, 0, @as(u64, draw.index_count) * @sizeOf(u32));
            wgpu.wgpuRenderPassEncoderDrawIndexed(pass, draw.index_count, draw.instance_count, 0, 0, 0);
        } else {
            wgpu.wgpuRenderPassEncoderDraw(pass, draw.vertex_count, draw.instance_count, 0, 0);
        }
    }

    /// Resize depth texture on window resize.
    pub fn resize(self: *ForwardPipeline, width: u32, height: u32) void {
        if (width == 0 or height == 0) return;
        self.width = width;
        self.height = height;

        // Recreate depth texture. ⚠ Destroy AND release — see `deinit`.
        wgpu.wgpuTextureViewRelease(self.depth_view);
        wgpu.wgpuTextureDestroy(self.depth_texture);
        wgpu.wgpuTextureRelease(self.depth_texture);
        self.depth_texture = createDepthTexture(self.device, width, height, "depth");
        self.depth_view = wgpu.wgpuTextureCreateView(self.depth_texture, null);
        self.depth_generation +%= 1;
    }

    pub fn deinit(self: *ForwardPipeline) void {
        self.builder.deinit();
        self.ahead.deinit();
        self.lit.deinit();
        self.layered.deinit();
        self.surfaced.deinit();
        self.ground.deinit();
        self.water.deinit();
        for (self.shadow_pipelines) |pair| for (pair) |pipeline| pipeline_share.releaseRenderPipeline(pipeline);
        if (self.short_shadow_pipelines) |both| for (both) |pair| for (pair) |pipeline| pipeline_share.releaseRenderPipeline(pipeline);
        pipeline_share.releaseRenderPipeline(self.sky_pipeline);
        if (self.sky_pipeline_hdr) |pipeline| pipeline_share.releaseRenderPipeline(pipeline);
        self.fur.deinit();
        for (self.outline_pipelines) |variants| {
            for (variants) |pipeline| if (pipeline) |built| pipeline_share.releaseRenderPipeline(built);
        }
        wgpu.wgpuBufferRelease(self.style_buffer);
        wgpu.wgpuBindGroupRelease(self.joint_bind_group);
        pipeline_share.releaseBindGroupLayout(self.joint_bind_group_layout);
        wgpu.wgpuBufferRelease(self.joint_buffer);
        wgpu.wgpuBindGroupRelease(self.default_material_bind_group);
        self.white_texture.deinit();
        self.flat_normal_texture.deinit();
        wgpu.wgpuSamplerRelease(self.material_sampler);
        wgpu.wgpuSamplerRelease(self.material_sampler_nearest);
        wgpu.wgpuSamplerRelease(self.material_sampler_lying);
        pipeline_share.releaseBindGroupLayout(self.material_bind_group_layout);
        wgpu.wgpuBindGroupRelease(self.scene_bind_group);
        pipeline_share.releaseBindGroupLayout(self.scene_bind_group_layout);
        wgpu.wgpuBindGroupRelease(self.shadow_bind_group);
        pipeline_share.releaseBindGroupLayout(self.shadow_bind_group_layout);
        wgpu.wgpuBufferRelease(self.uniform_buffer);
        wgpu.wgpuBufferRelease(self.light_buffer);
        wgpu.wgpuBufferRelease(self.cluster_indices_buffer);
        wgpu.wgpuBufferRelease(self.cluster_offsets_buffer);
        self.sun_blocks.deinit();
        wgpu.wgpuBufferRelease(self.shadow_data_buffer);
        wgpu.wgpuBufferRelease(self.shadow_atlas_buffer);
        wgpu.wgpuBufferRelease(self.shadow_pass_uniform_buffer);
        wgpu.wgpuBufferRelease(self.env_uniform_buffer);
        wgpu.wgpuSamplerRelease(self.env_sampler);
        self.env_placeholder.deinit();
        // ⚠ **`wgpuTextureDestroy` is not `wgpuTextureRelease`.** Destroy frees
        // the GPU allocation; the `WGPUTexture` OBJECT keeps its user reference
        // and stays in wgpu-native's registry for good, and on this backend the
        // allocation's bookkeeping goes with it. Nothing else can see that: dvui's
        // maps stay flat, every allocator's leak check stays clean, and there is
        // still free VRAM by any measure that counts bytes. Three textures a
        // pipeline — a 2048x2048 cascade map, a 512x512x48 cube array and the main
        // depth buffer, ~67 MB — times the hundreds of `WorldRenderer`s a test
        // suite builds took the shared device from 4 to 579 live textures in one
        // run and killed `zig build test:all` at the first 2450x1505 backdrop
        // (`gpu/headless_tests.zig` is the gate; `post_pipeline.Surface.deinit`
        // learned the same lesson on the bloom mips).
        wgpu.wgpuTextureViewRelease(self.depth_view);
        wgpu.wgpuTextureDestroy(self.depth_texture);
        wgpu.wgpuTextureRelease(self.depth_texture);
        self.releaseCoatMaps();
        wgpu.wgpuTextureViewRelease(self.csm_view);
        wgpu.wgpuTextureDestroy(self.csm_texture);
        wgpu.wgpuTextureRelease(self.csm_texture);
        wgpu.wgpuTextureViewRelease(self.point_shadow_view);
        wgpu.wgpuTextureDestroy(self.point_shadow_texture);
        wgpu.wgpuTextureRelease(self.point_shadow_texture);
        wgpu.wgpuTextureViewRelease(self.spot_shadow_view);
        wgpu.wgpuTextureDestroy(self.spot_shadow_texture);
        wgpu.wgpuTextureRelease(self.spot_shadow_texture);
        wgpu.wgpuSamplerRelease(self.shadow_sampler);
        wgpu.wgpuSamplerRelease(self.shadow_wrap_sampler);
    }
};

/// The lit shader `text`, which ends with `sun_asks.own`, with another end.
pub fn asking(comptime text: []const u8, comptime end: []const u8) []const u8 {
    return text[0 .. text.len - sun_asks.own.len] ++ end;
}

/// The main mesh shader: every unskinned `LitPipelines` variant.
pub const main_shader_src = @embedFile("../shaders/scene_uniforms.wgsl") ++ @embedFile("../shaders/environment.wgsl") ++ @embedFile("../shaders/light_probes.wgsl") ++ @embedFile("../shaders/vertex_io.wgsl") ++ @embedFile("../shaders/standard_vs.wgsl") ++ @embedFile("../shaders/tonemap.wgsl") ++ @embedFile("../shaders/sun_meets.wgsl") ++ @embedFile("../shaders/pbr.wgsl") ++ sun_asks.own;
/// The same for what draws no surface of its own, a decal and the contact shadows.
pub const alone_shader_src = asking(main_shader_src, sun_asks.alone);
/// The skinned twin: the same `pbr.wgsl` behind the skinning vertex stage.
pub const skin_main_shader_src = @embedFile("../shaders/scene_uniforms.wgsl") ++ @embedFile("../shaders/environment.wgsl") ++ @embedFile("../shaders/light_probes.wgsl") ++ @embedFile("../shaders/vertex_io_skin.wgsl") ++ @embedFile("../shaders/standard_skin_vs.wgsl") ++ @embedFile("../shaders/tonemap.wgsl") ++ @embedFile("../shaders/sun_meets.wgsl") ++ @embedFile("../shaders/pbr.wgsl") ++ sun_asks.own;
/// The sky pass.
pub const sky_shader_src = @embedFile("../shaders/scene_uniforms.wgsl") ++ @embedFile("../shaders/environment.wgsl") ++ @embedFile("../shaders/tonemap.wgsl") ++ @embedFile("../shaders/sky.wgsl");
/// The sky behind the air (docs/RENDERING.md → "Air that light shines through").
pub const sky_air_shader_src = sky_shader_src ++ @embedFile("../shaders/sky_air.wgsl");
/// The outline pass (docs/RENDERING.md → "Outlines").
const outline_shader_src = @embedFile("../shaders/scene_uniforms.wgsl") ++ @embedFile("../shaders/environment.wgsl") ++ @embedFile("../shaders/tonemap.wgsl") ++ @embedFile("../shaders/outline.wgsl");
/// What the compiler says of a shader build, its first message. **Only what this
/// thread has built**: another one's shader may be refused at any moment, and the
/// scopes of a device are one pile for all its threads (`pipeline_share.pushScope`).
/// So wgpu-native is heard without a scope (`gpu_errors.Aside`), at once. A browser
/// has one thread, and answers a scope in a later task of the page, when everything
/// that asked may be gone: **the answer has a place of its own**.
pub const ShaderAnswer = struct {
    allocator: std.mem.Allocator,
    aside: if (in_browser) void else gpu_errors.Aside = if (in_browser) {} else .{},
    /// How many scopes have not answered yet.
    due: u8 = 0,
    failed: bool = false,
    /// Nobody waits any more: the last scope to answer frees this.
    abandoned: bool = false,
    length: usize = 0,
    message: [4096]u8 = undefined,

    /// What a build is watched for. A browser has a second compiler, the
    /// graphics driver's, and its refusal is an internal error.
    const watched = [_]wgpu.WGPUErrorFilter{ wgpu.WGPUErrorFilter_Internal, wgpu.WGPUErrorFilter_Validation };
    const in_browser = builtin.cpu.arch.isWasm();

    pub fn create(allocator: std.mem.Allocator) error{OutOfMemory}!*ShaderAnswer {
        const self = try allocator.create(ShaderAnswer);
        self.* = .{ .allocator = allocator };
        return self;
    }

    /// Whoever asked is done with it.
    pub fn release(self: *ShaderAnswer) void {
        if (self.due == 0) return self.allocator.destroy(self);
        self.abandoned = true;
    }

    /// Whether everything asked has been answered.
    pub fn isIn(self: *const ShaderAnswer) bool {
        return self.due == 0;
    }

    /// The compiler's first message; null when it takes the shader.
    pub fn problem(self: *const ShaderAnswer) ?[]const u8 {
        return if (self.failed) self.message[0..self.length] else null;
    }

    /// From here to `pop`, on this thread. It stays where it is meanwhile.
    pub fn push(self: *ShaderAnswer, device: wgpu.WGPUDevice) void {
        if (comptime !in_browser) return self.aside.begin();
        for (watched) |filter| pipeline_share.pushScope(device, filter);
    }

    pub fn pop(self: *ShaderAnswer, device: wgpu.WGPUDevice, instance: ?wgpu.WGPUInstance) void {
        if (comptime !in_browser) {
            self.aside.end();
            return self.take(self.aside.message());
        }
        for (watched) |_| {
            self.due += 1;
            pipeline_share.popScope(device, .{
                .nextInChain = null,
                .mode = wgpu.WGPUCallbackMode_AllowProcessEvents,
                .callback = &hear,
                .userdata1 = @ptrCast(self),
                .userdata2 = null,
            });
        }
        const asked = instance orelse return;
        var polls: u32 = 0;
        while (!self.isIn() and polls < 4096) : (polls += 1) wgpu.wgpuInstanceProcessEvents(asked);
    }

    /// One scope's answer.
    pub fn hear(
        _: wgpu.WGPUPopErrorScopeStatus,
        error_type: wgpu.WGPUErrorType,
        text: wgpu.WGPUStringView,
        userdata1: ?*anyopaque,
        _: ?*anyopaque,
    ) callconv(.c) void {
        const self: *ShaderAnswer = @ptrCast(@alignCast(userdata1));
        self.due -= 1;
        if (error_type != wgpu.WGPUErrorType_NoError) self.take(if (text.data) |data| data[0..text.length] else "(no message)");
        if (self.due == 0 and self.abandoned) self.allocator.destroy(self);
    }

    /// Keep the first `words`; none: nothing went wrong.
    fn take(self: *ShaderAnswer, words: []const u8) void {
        if (words.len == 0 or self.failed) return;
        self.failed = true;
        self.length = @min(words.len, self.message.len);
        @memcpy(self.message[0..self.length], words[0..self.length]);
    }
};

/// Upload a primitive's `COLOR_0` (docs/RENDERING.md → "Outlines") as the
/// outline and custom pipelines' colour slot: unorm8x4, one per vertex, same
/// order as `uploadMeshTo`'s. A worn surface reads it as a list instead: its
/// pipeline has no slot left. Caller owns the returned buffer.
pub fn uploadVertexColorsTo(device: wgpu.WGPUDevice, colors: []const [4]u8) wgpu.WGPUBuffer {
    const bytes: []const u8 = @as([*]const u8, @ptrCast(colors.ptr))[0 .. colors.len * 4];
    return createBufferWithData(device, "vertex_colors", wgpu.WGPUBufferUsage_Vertex | wgpu.WGPUBufferUsage_Storage, bytes);
}

/// Bytes of one vertex's two UV layouts.
pub const uv_pair_stride = @sizeOf([4]f32);

/// The vertex buffer slot of the UV pairs: after the mesh, the instances and,
/// for a skinned draw, the joints.
pub fn uvPairSlot(skinned: bool) u32 {
    return if (skinned) 3 else 2;
}

/// The vertex attribute the `uv1` pipelines read their UVs by, at the
/// location the others read the vertex's own pair by.
const uv_pair_attributes = [_]wgpu.WGPUVertexAttribute{
    .{ .format = wgpu.WGPUVertexFormat_Float32x4, .offset = 0, .shaderLocation = 2 },
};

const uv_pair_layout = wgpu.WGPUVertexBufferLayout{ .arrayStride = uv_pair_stride, .stepMode = wgpu.WGPUVertexStepMode_Vertex, .attributeCount = uv_pair_attributes.len, .attributes = &uv_pair_attributes };

/// Finish `buffers` (the mesh, the instances, the joints, one spare) for a
/// pipeline: with `uv1` the UVs come from the pairs, at `uvPairSlot`, and the
/// mesh's own, its last attribute, is left out. Returns how many it takes.
pub fn placeUvPairs(buffers: *[4]wgpu.WGPUVertexBufferLayout, skinned: bool, uv1: bool) usize {
    const count: usize = if (skinned) 3 else 2;
    if (!uv1) return count;
    buffers[0].attributeCount -= 1;
    buffers[uvPairSlot(skinned)] = uv_pair_layout;
    return count + 1;
}

/// Each vertex's own UV and its `uvs1`, side by side. Null when the scratch
/// allocation fails: the mesh then lays every map out by its own UVs.
pub fn uploadUvPairsTo(device: wgpu.WGPUDevice, allocator: std.mem.Allocator, vertices: []const Vertex, uvs1: []const [2]f32) ?wgpu.WGPUBuffer {
    const pairs = allocator.alloc([4]f32, vertices.len) catch return null;
    defer allocator.free(pairs);
    for (pairs, vertices, uvs1) |*pair, vertex, second| pair.* = .{ vertex.u, vertex.v, second[0], second[1] };
    return createBufferWithData(device, "uv_pairs", wgpu.WGPUBufferUsage_Vertex, std.mem.sliceAsBytes(pairs));
}

/// The outline hull's normals for `vertices` (docs/RENDERING.md →
/// "Outlines"): smoothed over every vertex that shares a position
/// (`gpu/outline_normals.zig`), so a flat-shaded box gets one closed hull
/// and a continuous line, uploaded as float32x3, one per vertex. Null when
/// the scratch allocation fails (the mesh then draws no outline, logged by
/// the caller's silence — a rare, non-fatal loss).
pub fn uploadOutlineNormalsTo(device: wgpu.WGPUDevice, allocator: std.mem.Allocator, vertices: []const Vertex) ?wgpu.WGPUBuffer {
    if (vertices.len == 0) return null;
    const normals = outline_normals.smooth(allocator, vertices) catch return null;
    defer allocator.free(normals);
    const bytes: []const u8 = @as([*]const u8, @ptrCast(normals.ptr))[0 .. normals.len * 12];
    return createBufferWithData(device, "outline_normals", wgpu.WGPUBufferUsage_Vertex, bytes);
}

/// The outline pipeline (docs/RENDERING.md → "Outlines"): the mesh's
/// position and normal (slot 0), the instance's model, colour and width
/// (slot 1), the vertex colours (slot 2, unorm8x4) and, skinned, the skin
/// influences (slot 3) with the joints as group 1. Front faces culled, depth
/// tested and written, no blending.
fn createOutlinePipeline(
    device: wgpu.WGPUDevice,
    scene_bgl: wgpu.WGPUBindGroupLayout,
    joint_bgl: wgpu.WGPUBindGroupLayout,
    color_format: wgpu.WGPUTextureFormat,
    skinned: bool,
    fragment_entry: []const u8,
) wgpu.WGPURenderPipeline {
    const shader = createShaderModule(device, "outline_shader", outline_shader_src);
    defer pipeline_share.releaseShaderModule(shader);
    // The mesh's position alone: the hull is pushed along the SMOOTHED
    // normals of slot 3, never the shading normals.
    const vertex_attrs = [_]wgpu.WGPUVertexAttribute{
        .{ .format = wgpu.WGPUVertexFormat_Float32x3, .offset = 0, .shaderLocation = 0 },
    };
    const hull_normal_attrs = [_]wgpu.WGPUVertexAttribute{
        .{ .format = wgpu.WGPUVertexFormat_Float32x3, .offset = 0, .shaderLocation = 1 },
    };
    const instance_attrs = [_]wgpu.WGPUVertexAttribute{
        .{ .format = wgpu.WGPUVertexFormat_Float32x4, .offset = 0, .shaderLocation = 3 },
        .{ .format = wgpu.WGPUVertexFormat_Float32x4, .offset = 16, .shaderLocation = 4 },
        .{ .format = wgpu.WGPUVertexFormat_Float32x4, .offset = 32, .shaderLocation = 5 },
        .{ .format = wgpu.WGPUVertexFormat_Float32x4, .offset = 48, .shaderLocation = 6 },
        .{ .format = wgpu.WGPUVertexFormat_Float32x4, .offset = 112, .shaderLocation = 10 },
        .{ .format = wgpu.WGPUVertexFormat_Float32x4, .offset = 128, .shaderLocation = 11 },
    };
    const color_attrs = [_]wgpu.WGPUVertexAttribute{
        .{ .format = wgpu.WGPUVertexFormat_Unorm8x4, .offset = 0, .shaderLocation = 2 },
    };
    const skin_attrs = [_]wgpu.WGPUVertexAttribute{
        .{ .format = wgpu.WGPUVertexFormat_Uint16x4, .offset = 0, .shaderLocation = 14 },
        .{ .format = wgpu.WGPUVertexFormat_Float32x4, .offset = 8, .shaderLocation = 15 },
    };
    const vertex_layouts = [_]wgpu.WGPUVertexBufferLayout{
        .{ .arrayStride = @sizeOf(Vertex), .stepMode = wgpu.WGPUVertexStepMode_Vertex, .attributeCount = vertex_attrs.len, .attributes = &vertex_attrs },
        .{ .arrayStride = @sizeOf(InstanceData), .stepMode = wgpu.WGPUVertexStepMode_Instance, .attributeCount = instance_attrs.len, .attributes = &instance_attrs },
        .{ .arrayStride = 4, .stepMode = wgpu.WGPUVertexStepMode_Vertex, .attributeCount = color_attrs.len, .attributes = &color_attrs },
        .{ .arrayStride = 12, .stepMode = wgpu.WGPUVertexStepMode_Vertex, .attributeCount = hull_normal_attrs.len, .attributes = &hull_normal_attrs },
        .{ .arrayStride = @sizeOf(gltf.SkinVertex), .stepMode = wgpu.WGPUVertexStepMode_Vertex, .attributeCount = skin_attrs.len, .attributes = &skin_attrs },
    };
    const layouts_used: []const wgpu.WGPUBindGroupLayout = if (skinned)
        &[_]wgpu.WGPUBindGroupLayout{ scene_bgl, joint_bgl }
    else
        &[_]wgpu.WGPUBindGroupLayout{scene_bgl};
    const pl_desc = wgpu.WGPUPipelineLayoutDescriptor{
        .nextInChain = null,
        .label = wgpu.WGPUStringView{ .data = "outline_pl", .length = 10 },
        .bindGroupLayoutCount = layouts_used.len,
        .bindGroupLayouts = layouts_used.ptr,
    };
    const pipeline_layout = pipeline_share.pipelineLayout(device, &pl_desc);
    defer pipeline_share.releasePipelineLayout(pipeline_layout);
    const blend_state = wgpu.WGPUBlendState{
        .color = .{ .srcFactor = wgpu.WGPUBlendFactor_One, .dstFactor = wgpu.WGPUBlendFactor_Zero, .operation = wgpu.WGPUBlendOperation_Add },
        .alpha = .{ .srcFactor = wgpu.WGPUBlendFactor_One, .dstFactor = wgpu.WGPUBlendFactor_Zero, .operation = wgpu.WGPUBlendOperation_Add },
    };
    const color_target = wgpu.WGPUColorTargetState{ .nextInChain = null, .format = color_format, .blend = &blend_state, .writeMask = wgpu.WGPUColorWriteMask_All };
    const depth_stencil = wgpu.WGPUDepthStencilState{
        .nextInChain = null,
        .format = wgpu.WGPUTextureFormat_Depth32Float,
        .depthWriteEnabled = @intFromBool(true),
        .depthCompare = wgpu.WGPUCompareFunction_Less,
        .stencilFront = .{ .compare = wgpu.WGPUCompareFunction_Always, .failOp = wgpu.WGPUStencilOperation_Keep, .depthFailOp = wgpu.WGPUStencilOperation_Keep, .passOp = wgpu.WGPUStencilOperation_Keep },
        .stencilBack = .{ .compare = wgpu.WGPUCompareFunction_Always, .failOp = wgpu.WGPUStencilOperation_Keep, .depthFailOp = wgpu.WGPUStencilOperation_Keep, .passOp = wgpu.WGPUStencilOperation_Keep },
        .stencilReadMask = 0xFF,
        .stencilWriteMask = 0xFF,
        .depthBias = 0,
        .depthBiasSlopeScale = 0,
        .depthBiasClamp = 0,
    };
    const vertex_entry: []const u8 = if (skinned) "vs_outline_skin" else "vs_outline";
    const pipeline_desc = wgpu.WGPURenderPipelineDescriptor{
        .nextInChain = null,
        .label = wgpu.WGPUStringView{ .data = "outline", .length = 7 },
        .layout = pipeline_layout,
        .vertex = .{
            .nextInChain = null,
            .module = shader,
            .entryPoint = wgpu.WGPUStringView{ .data = vertex_entry.ptr, .length = vertex_entry.len },
            .constantCount = 0,
            .constants = null,
            .bufferCount = if (skinned) vertex_layouts.len else vertex_layouts.len - 1,
            .buffers = &vertex_layouts,
        },
        .primitive = .{
            .nextInChain = null,
            .topology = wgpu.WGPUPrimitiveTopology_TriangleList,
            .stripIndexFormat = wgpu.WGPUIndexFormat_Undefined,
            .frontFace = wgpu.WGPUFrontFace_CCW,
            // The inverted hull: only the back faces, pushed out past the
            // silhouette, are drawn.
            .cullMode = wgpu.WGPUCullMode_Front,
            .unclippedDepth = @intFromBool(false),
        },
        .depthStencil = &depth_stencil,
        .multisample = .{ .nextInChain = null, .count = 1, .mask = 0xFFFFFFFF, .alphaToCoverageEnabled = @intFromBool(false) },
        .fragment = &.{
            .nextInChain = null,
            .module = shader,
            .entryPoint = wgpu.WGPUStringView{ .data = fragment_entry.ptr, .length = fragment_entry.len },
            .constantCount = 0,
            .constants = null,
            .targetCount = 1,
            .targets = &color_target,
        },
    };
    return pipeline_share.renderPipeline(device, &pipeline_desc);
}

/// Both passes bind COLOR_0 at slot 2 on an unskinned custom mesh. With
/// flags.w zero the shader ignores it, so the vertex buffer can stand in.
pub fn bindCustomColors(pass: wgpu.WGPURenderPassEncoder, draw: *const DrawCommand) void {
    wgpu.wgpuRenderPassEncoderSetVertexBuffer(pass, 2, draw.color_buffer orelse draw.vertex_buffer, 0, @as(u64, draw.vertex_count) * 4);
}

pub const CustomKind = enum { ldr, hdr, mirror };

/// A custom material's pipeline (docs/RENDERING.md → "Custom materials"):
/// `createMainPipeline`'s opaque single-sided layout with `shader` (the
/// module `buildCustomPipelines` composed), plus the vertex-colour slot
/// (unskinned: slot 2, location 14) or the skin slot and the joints group
/// (skinned, as `createSkinMainPipeline`).
fn createCustomPipeline(
    device: wgpu.WGPUDevice,
    shader: wgpu.WGPUShaderModule,
    scene_bgl: wgpu.WGPUBindGroupLayout,
    material_bgl: wgpu.WGPUBindGroupLayout,
    joint_bgl: wgpu.WGPUBindGroupLayout,
    color_format: wgpu.WGPUTextureFormat,
    shape: CustomShape,
    weather: Weathering,
    soft_sun: bool,
    kind: CustomKind,
) wgpu.WGPURenderPipeline {
    const fragment_entry: []const u8 = switch (kind) {
        .ldr => "fs_custom",
        .hdr => "fs_custom_hdr",
        .mirror => "fs_custom_mirror",
    };
    const vertex_attrs = [_]wgpu.WGPUVertexAttribute{
        .{ .format = wgpu.WGPUVertexFormat_Float32x3, .offset = 0, .shaderLocation = 0 },
        .{ .format = wgpu.WGPUVertexFormat_Float32x3, .offset = 12, .shaderLocation = 1 },
        .{ .format = wgpu.WGPUVertexFormat_Float32x2, .offset = 24, .shaderLocation = 2 },
    };
    const instance_attrs = [_]wgpu.WGPUVertexAttribute{
        .{ .format = wgpu.WGPUVertexFormat_Float32x4, .offset = 0, .shaderLocation = 3 },
        .{ .format = wgpu.WGPUVertexFormat_Float32x4, .offset = 16, .shaderLocation = 4 },
        .{ .format = wgpu.WGPUVertexFormat_Float32x4, .offset = 32, .shaderLocation = 5 },
        .{ .format = wgpu.WGPUVertexFormat_Float32x4, .offset = 48, .shaderLocation = 6 },
        .{ .format = wgpu.WGPUVertexFormat_Float32x4, .offset = 64, .shaderLocation = 7 },
        .{ .format = wgpu.WGPUVertexFormat_Float32x4, .offset = 80, .shaderLocation = 8 },
        .{ .format = wgpu.WGPUVertexFormat_Float32x4, .offset = 96, .shaderLocation = 9 },
        .{ .format = wgpu.WGPUVertexFormat_Float32x4, .offset = 112, .shaderLocation = 10 },
        .{ .format = wgpu.WGPUVertexFormat_Float32x4, .offset = 128, .shaderLocation = 11 },
        .{ .format = wgpu.WGPUVertexFormat_Float32x4, .offset = 144, .shaderLocation = 12 },
        .{ .format = wgpu.WGPUVertexFormat_Float32x4, .offset = 160, .shaderLocation = 13 },
    };
    const color_attrs = [_]wgpu.WGPUVertexAttribute{
        .{ .format = wgpu.WGPUVertexFormat_Unorm8x4, .offset = 0, .shaderLocation = 14 },
    };
    const skin_attrs = [_]wgpu.WGPUVertexAttribute{
        .{ .format = wgpu.WGPUVertexFormat_Uint16x4, .offset = 0, .shaderLocation = 14 },
        .{ .format = wgpu.WGPUVertexFormat_Float32x4, .offset = 8, .shaderLocation = 15 },
    };
    const third: wgpu.WGPUVertexBufferLayout = if (shape.skinned)
        .{ .arrayStride = @sizeOf(gltf.SkinVertex), .stepMode = wgpu.WGPUVertexStepMode_Vertex, .attributeCount = skin_attrs.len, .attributes = &skin_attrs }
    else
        .{ .arrayStride = 4, .stepMode = wgpu.WGPUVertexStepMode_Vertex, .attributeCount = color_attrs.len, .attributes = &color_attrs };
    const vertex_layouts = [_]wgpu.WGPUVertexBufferLayout{
        .{ .arrayStride = @sizeOf(Vertex), .stepMode = wgpu.WGPUVertexStepMode_Vertex, .attributeCount = vertex_attrs.len, .attributes = &vertex_attrs },
        .{ .arrayStride = @sizeOf(InstanceData), .stepMode = wgpu.WGPUVertexStepMode_Instance, .attributeCount = instance_attrs.len, .attributes = &instance_attrs },
        third,
    };
    const layouts_used: []const wgpu.WGPUBindGroupLayout = if (shape.skinned)
        &[_]wgpu.WGPUBindGroupLayout{ scene_bgl, material_bgl, joint_bgl }
    else
        &[_]wgpu.WGPUBindGroupLayout{ scene_bgl, material_bgl };
    const pl_desc = wgpu.WGPUPipelineLayoutDescriptor{
        .nextInChain = null,
        .label = wgpu.WGPUStringView{ .data = "custom_pl", .length = 9 },
        .bindGroupLayoutCount = layouts_used.len,
        .bindGroupLayouts = layouts_used.ptr,
    };
    const pipeline_layout = pipeline_share.pipelineLayout(device, &pl_desc);
    defer pipeline_share.releasePipelineLayout(pipeline_layout);
    const blend_state = wgpu.WGPUBlendState{
        .color = .{ .srcFactor = wgpu.WGPUBlendFactor_One, .dstFactor = wgpu.WGPUBlendFactor_Zero, .operation = wgpu.WGPUBlendOperation_Add },
        .alpha = .{ .srcFactor = wgpu.WGPUBlendFactor_One, .dstFactor = wgpu.WGPUBlendFactor_Zero, .operation = wgpu.WGPUBlendOperation_Add },
    };
    const color_target = wgpu.WGPUColorTargetState{ .nextInChain = null, .format = color_format, .blend = &blend_state, .writeMask = wgpu.WGPUColorWriteMask_All };
    const mirror_targets = comptime reflection_pass.colorTargets(&reflection_pass.formats);
    const targets: []const wgpu.WGPUColorTargetState = if (kind == .mirror) &mirror_targets else &.{color_target};
    const depth_stencil = if (kind == .mirror) reflection_pass.depthState(false) else wgpu.WGPUDepthStencilState{
        .nextInChain = null,
        .format = wgpu.WGPUTextureFormat_Depth32Float,
        .depthWriteEnabled = @intFromBool(true),
        .depthCompare = wgpu.WGPUCompareFunction_Less,
        .stencilFront = .{ .compare = wgpu.WGPUCompareFunction_Always, .failOp = wgpu.WGPUStencilOperation_Keep, .depthFailOp = wgpu.WGPUStencilOperation_Keep, .passOp = wgpu.WGPUStencilOperation_Keep },
        .stencilBack = .{ .compare = wgpu.WGPUCompareFunction_Always, .failOp = wgpu.WGPUStencilOperation_Keep, .depthFailOp = wgpu.WGPUStencilOperation_Keep, .passOp = wgpu.WGPUStencilOperation_Keep },
        .stencilReadMask = 0xFF,
        .stencilWriteMask = 0xFF,
        .depthBias = 0,
        .depthBiasSlopeScale = 0,
        .depthBiasClamp = 0,
    };
    const vertex_entry: []const u8 = if (shape.skinned) "vs_main" else "vs_custom";
    // `custom_material.wgsl` hands `shade` style 0: never toon.
    const lit_constants = litConstants(false, true) ++ probeConstants(shape.probes, shape.cuts) ++ weatherConstants(weather, !shape.skinned) ++ sunConstants(soft_sun);
    const pipeline_desc = wgpu.WGPURenderPipelineDescriptor{
        .nextInChain = null,
        .label = wgpu.WGPUStringView{ .data = "custom_material", .length = 15 },
        .layout = pipeline_layout,
        .vertex = .{
            .nextInChain = null,
            .module = shader,
            .entryPoint = wgpu.WGPUStringView{ .data = vertex_entry.ptr, .length = vertex_entry.len },
            .constantCount = 0,
            .constants = null,
            .bufferCount = vertex_layouts.len,
            .buffers = &vertex_layouts,
        },
        .primitive = .{
            .nextInChain = null,
            .topology = wgpu.WGPUPrimitiveTopology_TriangleList,
            .stripIndexFormat = wgpu.WGPUIndexFormat_Undefined,
            .frontFace = wgpu.WGPUFrontFace_CCW,
            .cullMode = if (shape.double_sided) wgpu.WGPUCullMode_None else wgpu.WGPUCullMode_Back,
            .unclippedDepth = @intFromBool(false),
        },
        .depthStencil = &depth_stencil,
        .multisample = .{ .nextInChain = null, .count = 1, .mask = 0xFFFFFFFF, .alphaToCoverageEnabled = @intFromBool(false) },
        .fragment = &.{
            .nextInChain = null,
            .module = shader,
            .entryPoint = wgpu.WGPUStringView{ .data = fragment_entry.ptr, .length = fragment_entry.len },
            .constantCount = lit_constants.len,
            .constants = &lit_constants,
            .targetCount = targets.len,
            .targets = targets.ptr,
        },
    };
    return pipeline_share.renderPipeline(device, &pipeline_desc);
}

/// Which curve `shaders/postprocess.wgsl`'s composite pass will apply, for
/// the purpose of undoing it on the clear colour. A local mirror of
/// `gpu/post_pipeline.Tonemap` so this file stays independent of the post
/// pass (`gpu/world_renderer.zig` maps between them in one switch).
pub const ClearTonemap = enum { aces, reinhard, none };

/// The **linear** colour to clear the HDR intermediate with so that the
/// composite pass reproduces the display-referred `clear_color` exactly.
///
/// The LDR path writes `clear_color` into the target through the render
/// pass's `clearValue`, with no shader involved — background pixels never see
/// a tone map. The composite pass has no such exemption: it runs over every
/// pixel of the HDR intermediate, so clearing it with the raw value would
/// tone-map and gamma-encode an already-display-referred colour a second time
/// (a channel of 0.10 came back as 99/255 instead of 25/255). Undoing
/// exposure and the selected curve here is what keeps the background put when
/// a camera turns post-processing on, changes `tonemap`, or dials `exposure`.
///
/// The result is capped at `max_hdr_clear`: `RGBA16Float` tops out at 65504,
/// and a large negative exposure would otherwise ask for a value that stores
/// as `inf` and comes back as a white background. Past that cap the
/// background is approximate — a documented, extreme-setting edge.
pub fn hdrClearColor(clear: [4]f64, tonemap: ClearTonemap, exposure: f32) [4]f64 {
    const gain = std.math.pow(f64, 2.0, @as(f64, exposure));
    return .{
        inverseComposite(clear[0], tonemap, gain),
        inverseComposite(clear[1], tonemap, gain),
        inverseComposite(clear[2], tonemap, gain),
        clear[3],
    };
}

/// Largest linear value the HDR clear may ask for. Well inside `f16`'s 65504
/// and far past anything a tone mapper distinguishes from "white".
const max_hdr_clear: f64 = 4096.0;

/// Solve `pow(tonemap(x * gain), 1/2.2) = target` for `x`.
fn inverseComposite(target: f64, tonemap: ClearTonemap, gain: f64) f64 {
    if (target <= 0 or gain <= 0) return 0;
    const tone_mapped = std.math.pow(f64, std.math.clamp(target, 0.0, 1.0), 2.2);
    const linear = switch (tonemap) {
        .aces => inverseAces(tone_mapped),
        // `x / (1 + x)` inverts to `y / (1 - y)`; y = 1 is the curve's
        // asymptote, so nudge it off the pole rather than dividing by zero.
        .reinhard => blk: {
            const y = @min(tone_mapped, 0.999);
            break :blk y / (1.0 - y);
        },
        // `saturate` is the identity over the 0..1 a clear colour lives in.
        .none => tone_mapped,
    };
    return @min(linear / gain, max_hdr_clear);
}

/// Solve `saturate(aces_filmic(x)) = t` for the smallest non-negative `x`, by
/// inverting ACES's rational (degree 2/2) form directly — the exact curve
/// `shaders/tonemap.wgsl`'s `aces_filmic` computes, so the constants below
/// (`a`..`e`) must match it. `aces_filmic(x) = t` is one quadratic in `x`
/// (`(c*t - a)*x^2 + (d*t - b)*x + e*t = 0`), solved exactly — no iteration,
/// and it runs once per frame at most (`hdrClearColor`), on three channels.
fn inverseAces(target: f64) f64 {
    if (target <= 0) return 0;
    const t = std.math.clamp(target, 0.0, 1.0);
    const a: f64 = 2.51;
    const b: f64 = 0.03;
    const c: f64 = 2.43;
    const d: f64 = 0.59;
    const e: f64 = 0.14;
    const quad_a = c * t - a;
    const quad_b = d * t - b;
    const quad_c = e * t;
    if (@abs(quad_a) < 1e-12) {
        return if (@abs(quad_b) < 1e-12) 0 else @max(0, -quad_c / quad_b);
    }
    const discriminant = quad_b * quad_b - 4 * quad_a * quad_c;
    if (discriminant < 0) return 0;
    const sqrt_disc = @sqrt(discriminant);
    const root1 = (-quad_b + sqrt_disc) / (2 * quad_a);
    const root2 = (-quad_b - sqrt_disc) / (2 * quad_a);
    const lo = @min(root1, root2);
    const hi = @max(root1, root2);
    // The physically meaningful root is the smaller non-negative one (ACES
    // is monotonic increasing for x >= 0 over the range this is ever called
    // with: a clear colour in 0..1).
    if (lo >= 0) return lo;
    if (hi >= 0) return hi;
    return 0;
}

// --- Helper functions ---

/// Upload a CPU mesh (anything with `vertices: []const Vertex` and
/// `indices: []const u32`) to `device`. Caller owns the returned MeshBuffer.
pub fn uploadMeshTo(device: wgpu.WGPUDevice, mesh: anytype) MeshBuffer {
    return uploadMeshFor(device, mesh, 0);
}

/// `uploadMeshTo`, its vertices used for `more` than to be drawn from.
pub fn uploadMeshFor(device: wgpu.WGPUDevice, mesh: anytype, more: wgpu.WGPUBufferUsage) MeshBuffer {
    const vert_data: []const u8 = @as([*]const u8, @ptrCast(mesh.vertices.ptr))[0 .. mesh.vertices.len * @sizeOf(Vertex)];
    const vb = createBufferWithData(device, "mesh_verts", @intCast(wgpu.WGPUBufferUsage_Vertex | more), vert_data);

    var ib: ?wgpu.WGPUBuffer = null;
    var idx_count: u32 = 0;
    if (mesh.indices.len > 0) {
        ib = uploadIndicesTo(device, mesh.indices);
        idx_count = @intCast(mesh.indices.len);
    }

    return .{
        .vertex_buffer = vb,
        .vertex_count = @intCast(mesh.vertices.len),
        .index_buffer = ib,
        .index_count = idx_count,
        .uv_bounds = uvBounds(mesh.vertices),
    };
}

/// The least u and v of `vertices`, then the most.
fn uvBounds(vertices: anytype) [4]f32 {
    var least: @Vector(2, f32) = @splat(std.math.inf(f32));
    var most = -least;
    for (vertices) |*vertex| {
        const uv = @Vector(2, f32){ vertex.u, vertex.v };
        least = @min(least, uv);
        most = @max(most, uv);
    }
    return if (@reduce(.And, least <= most)) .{ least[0], least[1], most[0], most[1] } else .{ 0, 0, 1, 1 };
}

/// A list of triangles as an index buffer. Caller releases it.
pub fn uploadIndicesTo(device: wgpu.WGPUDevice, indices: []const u32) wgpu.WGPUBuffer {
    return createBufferWithData(device, "mesh_indices", wgpu.WGPUBufferUsage_Index, std.mem.sliceAsBytes(indices));
}

/// Upload a primitive's `SkinVertex` array (docs/RENDERING.md → "Animation")
/// as the skinned pipeline's second vertex buffer — one entry per entry of
/// the primitive's own `uploadMeshTo` output, same order. Caller owns the
/// returned buffer.
pub fn uploadSkinVerticesTo(device: wgpu.WGPUDevice, skin_vertices: []const gltf.SkinVertex) wgpu.WGPUBuffer {
    const bytes: []const u8 = @as([*]const u8, @ptrCast(skin_vertices.ptr))[0 .. skin_vertices.len * @sizeOf(gltf.SkinVertex)];
    return createBufferWithData(device, "skin_verts", wgpu.WGPUBufferUsage_Vertex, bytes);
}

fn createJointBindGroup(device: wgpu.WGPUDevice, layout: wgpu.WGPUBindGroupLayout, buffer: wgpu.WGPUBuffer) wgpu.WGPUBindGroup {
    const entries = [_]wgpu.WGPUBindGroupEntry{
        bindGroupEntry(0, .{ .buffer = .{ .buffer = buffer, .offset = 0, .size = JOINT_DRAW_STRIDE_BYTES } }),
    };
    const desc = wgpu.WGPUBindGroupDescriptor{
        .nextInChain = null,
        .label = wgpu.WGPUStringView{ .data = "joint_bg", .length = 8 },
        .layout = layout,
        .entryCount = entries.len,
        .entries = &entries,
    };
    return wgpu.wgpuDeviceCreateBindGroup(device, &desc);
}

fn createBuffer(device: wgpu.WGPUDevice, label: []const u8, usage: u32, size: u64) wgpu.WGPUBuffer {
    const desc = wgpu.WGPUBufferDescriptor{
        .nextInChain = null,
        .label = wgpu.WGPUStringView{ .data = label.ptr, .length = label.len },
        .usage = usage,
        .size = size,
        .mappedAtCreation = @intFromBool(false),
    };
    return wgpu.wgpuDeviceCreateBuffer(device, &desc);
}

fn createBufferWithData(device: wgpu.WGPUDevice, label: []const u8, usage: u32, data: []const u8) wgpu.WGPUBuffer {
    const desc = wgpu.WGPUBufferDescriptor{
        .nextInChain = null,
        .label = wgpu.WGPUStringView{ .data = label.ptr, .length = label.len },
        .usage = usage | wgpu.WGPUBufferUsage_CopyDst,
        .size = data.len,
        .mappedAtCreation = @intFromBool(true),
    };
    const handle = wgpu.wgpuDeviceCreateBuffer(device, &desc);
    const mapped = wgpu.wgpuBufferGetMappedRange(handle, 0, data.len);
    if (mapped) |ptr| {
        const dest: [*]u8 = @ptrCast(ptr);
        @memcpy(dest[0..data.len], data);
    }
    wgpu.wgpuBufferUnmap(handle);
    return handle;
}

pub fn createDepthTexture(device: wgpu.WGPUDevice, width: u32, height: u32, label: []const u8) wgpu.WGPUTexture {
    const desc = wgpu.WGPUTextureDescriptor{
        .nextInChain = null,
        .label = wgpu.WGPUStringView{ .data = label.ptr, .length = label.len },
        .usage = wgpu.WGPUTextureUsage_RenderAttachment | wgpu.WGPUTextureUsage_TextureBinding,
        .dimension = wgpu.WGPUTextureDimension_2D,
        .size = .{ .width = width, .height = height, .depthOrArrayLayers = 1 },
        .format = wgpu.WGPUTextureFormat_Depth32Float,
        .mipLevelCount = 1,
        .sampleCount = 1,
        .viewFormatCount = 0,
        .viewFormats = null,
    };
    return wgpu.wgpuDeviceCreateTexture(device, &desc);
}

fn createDepthTextureArray(device: wgpu.WGPUDevice, width: u32, height: u32, layers: u32, depth: MapDepth, label: []const u8) wgpu.WGPUTexture {
    const desc = wgpu.WGPUTextureDescriptor{
        .nextInChain = null,
        .label = wgpu.WGPUStringView{ .data = label.ptr, .length = label.len },
        .usage = wgpu.WGPUTextureUsage_RenderAttachment | wgpu.WGPUTextureUsage_TextureBinding,
        .dimension = wgpu.WGPUTextureDimension_2D,
        .size = .{ .width = width, .height = height, .depthOrArrayLayers = layers },
        .format = depth.format(),
        .mipLevelCount = 1,
        .sampleCount = 1,
        .viewFormatCount = 0,
        .viewFormats = null,
    };
    return wgpu.wgpuDeviceCreateTexture(device, &desc);
}

fn createDepthCubeArray(device: wgpu.WGPUDevice, size: u32, cube_count: u32, label: []const u8) wgpu.WGPUTexture {
    // Cubemap array: each cube = 6 layers. Total layers = cube_count * 6.
    const desc = wgpu.WGPUTextureDescriptor{
        .nextInChain = null,
        .label = wgpu.WGPUStringView{ .data = label.ptr, .length = label.len },
        .usage = wgpu.WGPUTextureUsage_RenderAttachment | wgpu.WGPUTextureUsage_TextureBinding,
        .dimension = wgpu.WGPUTextureDimension_2D,
        .size = .{ .width = size, .height = size, .depthOrArrayLayers = cube_count * 6 },
        .format = wgpu.WGPUTextureFormat_Depth32Float,
        .mipLevelCount = 1,
        .sampleCount = 1,
        .viewFormatCount = 0,
        .viewFormats = null,
    };
    return wgpu.wgpuDeviceCreateTexture(device, &desc);
}

fn createLayeredView(texture: wgpu.WGPUTexture, dimension: wgpu.WGPUTextureViewDimension, layer_count: u32, label: []const u8) wgpu.WGPUTextureView {
    const desc = wgpu.WGPUTextureViewDescriptor{
        .nextInChain = null,
        .label = wgpu.WGPUStringView{ .data = label.ptr, .length = label.len },
        // The texture's own (`MapDepth`).
        .format = wgpu.WGPUTextureFormat_Undefined,
        .dimension = dimension,
        .baseMipLevel = 0,
        .mipLevelCount = 1,
        .baseArrayLayer = 0,
        .arrayLayerCount = layer_count,
        .aspect = wgpu.WGPUTextureAspect_DepthOnly,
    };
    return wgpu.wgpuTextureCreateView(texture, &desc);
}

pub fn createArrayLayerView(texture: wgpu.WGPUTexture, layer: u32, label: []const u8) wgpu.WGPUTextureView {
    const desc = wgpu.WGPUTextureViewDescriptor{
        .nextInChain = null,
        .label = wgpu.WGPUStringView{ .data = label.ptr, .length = label.len },
        // The texture's own (`MapDepth`).
        .format = wgpu.WGPUTextureFormat_Undefined,
        .dimension = wgpu.WGPUTextureViewDimension_2D,
        .baseMipLevel = 0,
        .mipLevelCount = 1,
        .baseArrayLayer = layer,
        .arrayLayerCount = 1,
        .aspect = wgpu.WGPUTextureAspect_DepthOnly,
    };
    return wgpu.wgpuTextureCreateView(texture, &desc);
}

fn createEncoder(device: wgpu.WGPUDevice) wgpu.WGPUCommandEncoder {
    const desc = wgpu.WGPUCommandEncoderDescriptor{
        .nextInChain = null,
        .label = wgpu.WGPUStringView{ .data = "frame", .length = 5 },
    };
    return wgpu.wgpuDeviceCreateCommandEncoder(device, &desc);
}

/// `pbr.wgsl` behind the vertex stage of a plain or a skinned mesh.
pub fn createLitModule(device: wgpu.WGPUDevice, suns: sun_asks.Suns, skinned: bool) wgpu.WGPUShaderModule {
    if (skinned) return createLitShader(device, "skin_main_shader", skin_main_shader_src, suns);
    return createLitShader(device, "main_shader", main_shader_src, suns);
}

/// The module of a lit shader, which ends as `sun_asks.zig` has it, for such `suns`.
pub fn createLitShader(device: wgpu.WGPUDevice, name: []const u8, source: []const u8, suns: sun_asks.Suns) wgpu.WGPUShaderModule {
    if (suns == .hard) if (sun_asks.hardOnly(pipeline_share.allocator, source)) |shorter| {
        defer pipeline_share.allocator.free(shorter);
        return createShaderModule(device, name, shorter);
    };
    return createShaderModule(device, name, source);
}

/// How many `warmedVariants` can be.
pub const most_warmed = 64;

/// Each variant a draw can ask for in a scene with this weather and sun, but for those
/// with a second UV layout or an occlusion texture of its own.
pub fn warmedVariants(weathered: Weathering, probes: bool, soft_sun: bool, buffer: *[most_warmed]LitVariant) []const LitVariant {
    var count: usize = 0;
    for (0..buffer.len) |bits| {
        const v = LitVariant{
            .toon = bits & 1 != 0,
            .holes = bits & 2 != 0,
            .skinned = bits & 4 != 0,
            .hdr = bits & 8 != 0,
            .translucent = bits & 16 != 0,
            .double_sided = bits & 32 != 0,
            .probes = probes,
            // In a scene with a `Weather` no solid draw asks for the others.
            .weather = if (bits & 16 != 0) .none else weathered,
            .soft_sun = soft_sun,
        };
        // A blended draw always keeps its holes.
        if (v.translucent and !v.holes) continue;
        buffer[count] = v;
        count += 1;
    }
    return buffer[0..count];
}

/// What a pipeline has besides the plain surface's when its module holds the
/// layers: their bind group (3), entry point and switches.
pub const LayeredStage = struct {
    layout: wgpu.WGPUBindGroupLayout,
    vertex_entry: []const u8 = plain_vertex_entry,
    fragment_entry: []const u8,
    constants: []const wgpu.WGPUConstantEntry,
};

const plain_vertex_entry = "vs_main";

/// What every pipeline of the main pass is made over, on whatever thread.
pub const PipelineBase = struct {
    device: wgpu.WGPUDevice,
    scene: wgpu.WGPUBindGroupLayout,
    material: wgpu.WGPUBindGroupLayout,
    joints: wgpu.WGPUBindGroupLayout,
    /// `[hdr]`.
    formats: [2]wgpu.WGPUTextureFormat,
    /// (`ForwardPipeline.sparing`)
    sparing: bool,
    /// (`ForwardPipeline.misreads_rays`)
    misreads_rays: bool,

    /// Which suns the module of `v` has to draw. The rays of a soft one are a third
    /// of what a driver that compiles slowly has to do for a scene without one.
    pub fn suns(self: PipelineBase, v: LitVariant) sun_asks.Suns {
        return if (v.lean or (self.sparing and !v.soft_sun)) .hard else .both;
    }

    /// `v` of the plain surface, from its module (`createLitModule`).
    pub fn createLit(self: PipelineBase, module: wgpu.WGPUShaderModule, v: LitVariant) wgpu.WGPURenderPipeline {
        const create = if (v.skinned) &createSkinMainPipeline else &createMainPipeline;
        return create(self.device, self.scene, self.material, self.joints, module, self.formats[@intFromBool(v.hdr)], v, null);
    }

    /// One of a game's own shader, from its module (`custom_module.compose`).
    pub fn createCustom(self: PipelineBase, module: wgpu.WGPUShaderModule, shape: CustomShape, kind: CustomKind, weather: Weathering, soft_sun: bool) wgpu.WGPURenderPipeline {
        return createCustomPipeline(self.device, module, self.scene, self.material, self.joints, self.formats[@intFromBool(kind == .hdr)], shape, weather, soft_sun, kind);
    }

    /// A pipeline whose `module` holds more after `pbr.wgsl`: the layers
    /// (`gpu/layered_pipeline.zig`), depth (`gpu/surface_pipeline.zig`).
    pub fn createLayered(self: PipelineBase, module: wgpu.WGPUShaderModule, v: LitVariant, stage: LayeredStage) wgpu.WGPURenderPipeline {
        const create = if (v.skinned) &createSkinMainPipeline else &createMainPipeline;
        return create(self.device, self.scene, self.material, self.joints, module, self.formats[@intFromBool(v.hdr)], v, stage);
    }
};

fn vertexEntry(layered: ?LayeredStage) wgpu.WGPUStringView {
    const name = if (layered) |stage| stage.vertex_entry else plain_vertex_entry;
    return .{ .data = name.ptr, .length = name.len };
}

/// The entry point and the switches of `v`'s fragment stage, with `layered`'s.
const LitFragment = struct {
    entry: wgpu.WGPUStringView,
    constants: [24]wgpu.WGPUConstantEntry = undefined,
    count: usize,

    fn of(v: LitVariant, layered: ?LayeredStage) LitFragment {
        const own = variantConstants(v);
        var out = LitFragment{ .entry = litEntry(v), .count = own.len };
        @memcpy(out.constants[0..own.len], &own);
        if (layered) |stage| {
            out.entry = .{ .data = stage.fragment_entry.ptr, .length = stage.fragment_entry.len };
            @memcpy(out.constants[own.len..][0..stage.constants.len], stage.constants);
            out.count += stage.constants.len;
        }
        return out;
    }
};

fn litEntry(v: LitVariant) wgpu.WGPUStringView {
    const name: []const u8 = if (v.hdr) "fs_main_hdr" else "fs_main";
    return .{ .data = name.ptr, .length = name.len };
}

/// `pbr.wgsl`'s `override`s `LIT_TOON` and `LIT_HOLES`, for any pipeline whose
/// module holds it.
pub fn litConstants(toon: bool, holes: bool) [2]wgpu.WGPUConstantEntry {
    return .{ constantEntry("LIT_TOON", toon), constantEntry("LIT_HOLES", holes) };
}

/// Every switch of `pbr.wgsl` that `v` decides.
fn variantConstants(v: LitVariant) [11]wgpu.WGPUConstantEntry {
    return litConstants(v.toon, v.holes) ++ mapConstants(v.uv1, v.occlusion_map) ++ probeConstants(v.probes, v.translucent) ++ weatherConstants(v.weather, !v.skinned) ++ sunConstants(v.soft_sun);
}

/// Whether the light from around comes from the light probes, for any pipeline
/// whose module asks for it (`LitVariant.probes`), and whether that is the light in
/// the air: what isn't in the picture of that light has it (`light_depth.holds`). The
/// two forms of a pipeline differ in the first alone (`pipeline_share.Twin`).
pub fn probeConstants(on: bool, in_air: bool) [2]wgpu.WGPUConstantEntry {
    return .{ constantEntry("PROBE_LIT", on), constantEntry("PROBE_IN_AIR", in_air) };
}

/// The three switches of the weather on a surface (docs/RENDERING.md → "Wet and
/// snowed-on ground"), for any pipeline whose module holds `pbr.wgsl`: whether
/// there is one, how much of it is shown, and whether water stands and snow
/// lies on what is drawn.
pub fn weatherConstants(weather: Weathering, lies: bool) [3]wgpu.WGPUConstantEntry {
    return .{ constantEntry("LIT_WEATHER", weather != .none), constantEntry("LIT_WEATHER_PLAIN", weather == .plain), constantEntry("LIT_WEATHER_LIES", lies) };
}

/// The switches of a sun with a size (docs/RENDERING.md → "Soft shadows"), for any
/// pipeline whose module holds `pbr.wgsl`: whether there is one, and whether the
/// pixels of a quad share its rays, which one driver cannot do.
pub fn sunConstants(soft_sun: bool) [2]wgpu.WGPUConstantEntry {
    return .{ constantEntry("LIT_SOFT_SUN", soft_sun), constantEntry("SUN_SHARES_RAYS", !adapter_class.current().readsForDrawnPixelsOnly()) };
}

/// The two switches about a material's maps, for any pipeline whose module
/// holds `pbr.wgsl`.
pub fn mapConstants(uv1: bool, occlusion_map: bool) [2]wgpu.WGPUConstantEntry {
    return .{ constantEntry("LIT_UV1", uv1), constantEntry("LIT_OCCLUSION_MAP", occlusion_map) };
}

pub fn constantEntry(comptime name: []const u8, on: bool) wgpu.WGPUConstantEntry {
    return .{ .nextInChain = null, .key = .{ .data = name.ptr, .length = name.len }, .value = if (on) 1 else 0 };
}

fn createMainPipeline(
    device: wgpu.WGPUDevice,
    scene_bgl: wgpu.WGPUBindGroupLayout,
    material_bgl: wgpu.WGPUBindGroupLayout,
    joint_bgl: wgpu.WGPUBindGroupLayout,
    shader: wgpu.WGPUShaderModule,
    color_format: wgpu.WGPUTextureFormat,
    variant: LitVariant,
    layered: ?LayeredStage,
) wgpu.WGPURenderPipeline {
    // Only the layers' group comes after the joints', which nothing reads here.
    const bind_group_layouts = [_]wgpu.WGPUBindGroupLayout{ scene_bgl, material_bgl, joint_bgl, if (layered) |stage| stage.layout else null };
    const group_count: usize = if (layered != null) 4 else 2;

    // Vertex buffer layouts
    const vertex_attrs = [_]wgpu.WGPUVertexAttribute{
        .{ .format = wgpu.WGPUVertexFormat_Float32x3, .offset = 0, .shaderLocation = 0 }, // position
        .{ .format = wgpu.WGPUVertexFormat_Float32x3, .offset = 12, .shaderLocation = 1 }, // normal
        .{ .format = wgpu.WGPUVertexFormat_Float32x2, .offset = 24, .shaderLocation = 2 }, // uv
    };
    const instance_attrs = [_]wgpu.WGPUVertexAttribute{
        .{ .format = wgpu.WGPUVertexFormat_Float32x4, .offset = 0, .shaderLocation = 3 }, // model_c0
        .{ .format = wgpu.WGPUVertexFormat_Float32x4, .offset = 16, .shaderLocation = 4 }, // model_c1
        .{ .format = wgpu.WGPUVertexFormat_Float32x4, .offset = 32, .shaderLocation = 5 }, // model_c2
        .{ .format = wgpu.WGPUVertexFormat_Float32x4, .offset = 48, .shaderLocation = 6 }, // model_c3
        .{ .format = wgpu.WGPUVertexFormat_Float32x4, .offset = 64, .shaderLocation = 7 }, // normal_c0
        .{ .format = wgpu.WGPUVertexFormat_Float32x4, .offset = 80, .shaderLocation = 8 }, // normal_c1
        .{ .format = wgpu.WGPUVertexFormat_Float32x4, .offset = 96, .shaderLocation = 9 }, // normal_c2
        .{ .format = wgpu.WGPUVertexFormat_Float32x4, .offset = 112, .shaderLocation = 10 }, // material
        .{ .format = wgpu.WGPUVertexFormat_Float32x4, .offset = 128, .shaderLocation = 11 }, // flags
        .{ .format = wgpu.WGPUVertexFormat_Float32x4, .offset = 144, .shaderLocation = 12 }, // emissive
        .{ .format = wgpu.WGPUVertexFormat_Float32x4, .offset = 160, .shaderLocation = 13 }, // uv transform
    };

    var vertex_layouts = [_]wgpu.WGPUVertexBufferLayout{
        .{ .arrayStride = @sizeOf(Vertex), .stepMode = wgpu.WGPUVertexStepMode_Vertex, .attributeCount = vertex_attrs.len, .attributes = &vertex_attrs },
        .{ .arrayStride = @sizeOf(InstanceData), .stepMode = wgpu.WGPUVertexStepMode_Instance, .attributeCount = instance_attrs.len, .attributes = &instance_attrs },
        undefined,
        undefined,
    };
    const vertex_buffer_count = placeUvPairs(&vertex_layouts, false, variant.uv1);

    const pl_desc = wgpu.WGPUPipelineLayoutDescriptor{
        .nextInChain = null,
        .label = wgpu.WGPUStringView{ .data = "main_pl", .length = 7 },
        .bindGroupLayoutCount = group_count,
        .bindGroupLayouts = &bind_group_layouts,
    };
    const pipeline_layout = pipeline_share.pipelineLayout(device, &pl_desc);
    defer pipeline_share.releasePipelineLayout(pipeline_layout);

    // Opaque writes the fragment as-is; translucent is the classic
    // src.a * src + (1 - src.a) * dst, which is only correct back-to-front.
    const blend_state = if (variant.translucent) wgpu.WGPUBlendState{
        .color = .{ .srcFactor = wgpu.WGPUBlendFactor_SrcAlpha, .dstFactor = wgpu.WGPUBlendFactor_OneMinusSrcAlpha, .operation = wgpu.WGPUBlendOperation_Add },
        .alpha = .{ .srcFactor = wgpu.WGPUBlendFactor_One, .dstFactor = wgpu.WGPUBlendFactor_OneMinusSrcAlpha, .operation = wgpu.WGPUBlendOperation_Add },
    } else wgpu.WGPUBlendState{
        .color = .{ .srcFactor = wgpu.WGPUBlendFactor_One, .dstFactor = wgpu.WGPUBlendFactor_Zero, .operation = wgpu.WGPUBlendOperation_Add },
        .alpha = .{ .srcFactor = wgpu.WGPUBlendFactor_One, .dstFactor = wgpu.WGPUBlendFactor_Zero, .operation = wgpu.WGPUBlendOperation_Add },
    };
    const color_target = wgpu.WGPUColorTargetState{
        .nextInChain = null,
        .format = color_format,
        .blend = &blend_state,
        .writeMask = wgpu.WGPUColorWriteMask_All,
    };

    const depth_stencil = wgpu.WGPUDepthStencilState{
        .nextInChain = null,
        .format = wgpu.WGPUTextureFormat_Depth32Float,
        // Translucent geometry still tests against the opaque depth but must not
        // write, or the nearer of two blended surfaces would hide the farther one.
        .depthWriteEnabled = @intFromBool(!variant.translucent),
        .depthCompare = wgpu.WGPUCompareFunction_Less,
        .stencilFront = .{ .compare = wgpu.WGPUCompareFunction_Always, .failOp = wgpu.WGPUStencilOperation_Keep, .depthFailOp = wgpu.WGPUStencilOperation_Keep, .passOp = wgpu.WGPUStencilOperation_Keep },
        .stencilBack = .{ .compare = wgpu.WGPUCompareFunction_Always, .failOp = wgpu.WGPUStencilOperation_Keep, .depthFailOp = wgpu.WGPUStencilOperation_Keep, .passOp = wgpu.WGPUStencilOperation_Keep },
        .stencilReadMask = 0xFF,
        .stencilWriteMask = 0xFF,
        .depthBias = 0,
        .depthBiasSlopeScale = 0,
        .depthBiasClamp = 0,
    };

    const fragment = LitFragment.of(variant, layered);
    const pipeline_desc = wgpu.WGPURenderPipelineDescriptor{
        .nextInChain = null,
        .label = wgpu.WGPUStringView{ .data = "main", .length = 4 },
        .layout = pipeline_layout,
        .vertex = .{
            .nextInChain = null,
            .module = shader,
            .entryPoint = vertexEntry(layered),
            .constantCount = 0,
            .constants = null,
            .bufferCount = vertex_buffer_count,
            .buffers = &vertex_layouts,
        },
        .primitive = .{
            .nextInChain = null,
            .topology = wgpu.WGPUPrimitiveTopology_TriangleList,
            .stripIndexFormat = wgpu.WGPUIndexFormat_Undefined,
            .frontFace = wgpu.WGPUFrontFace_CCW,
            .cullMode = if (variant.double_sided) wgpu.WGPUCullMode_None else wgpu.WGPUCullMode_Back,
            .unclippedDepth = @intFromBool(false),
        },
        .depthStencil = &depth_stencil,
        .multisample = .{ .nextInChain = null, .count = 1, .mask = 0xFFFFFFFF, .alphaToCoverageEnabled = @intFromBool(false) },
        .fragment = &.{
            .nextInChain = null,
            .module = shader,
            .entryPoint = fragment.entry,
            .constantCount = fragment.count,
            .constants = &fragment.constants,
            .targetCount = 1,
            .targets = &color_target,
        },
    };

    return pipeline_share.renderPipeline(device, &pipeline_desc);
}

/// The skinned main pipeline (docs/RENDERING.md → "Animation"): opaque,
/// single-sided only — one variant, not the unskinned pipeline's
/// `[translucent][double_sided]` four. Same vertex + instance buffer layouts
/// as `createMainPipeline`, plus a third buffer (slot 2, `gltf.SkinVertex`:
/// joints then weights) and a third bind group layout (joints, group 2).
fn createSkinMainPipeline(
    device: wgpu.WGPUDevice,
    scene_bgl: wgpu.WGPUBindGroupLayout,
    material_bgl: wgpu.WGPUBindGroupLayout,
    joint_bgl: wgpu.WGPUBindGroupLayout,
    shader: wgpu.WGPUShaderModule,
    color_format: wgpu.WGPUTextureFormat,
    variant: LitVariant,
    layered: ?LayeredStage,
) wgpu.WGPURenderPipeline {
    const bind_group_layouts = [_]wgpu.WGPUBindGroupLayout{ scene_bgl, material_bgl, joint_bgl, if (layered) |stage| stage.layout else null };
    const group_count: usize = if (layered != null) 4 else 3;

    const vertex_attrs = [_]wgpu.WGPUVertexAttribute{
        .{ .format = wgpu.WGPUVertexFormat_Float32x3, .offset = 0, .shaderLocation = 0 },
        .{ .format = wgpu.WGPUVertexFormat_Float32x3, .offset = 12, .shaderLocation = 1 },
        .{ .format = wgpu.WGPUVertexFormat_Float32x2, .offset = 24, .shaderLocation = 2 },
    };
    const instance_attrs = [_]wgpu.WGPUVertexAttribute{
        .{ .format = wgpu.WGPUVertexFormat_Float32x4, .offset = 0, .shaderLocation = 3 },
        .{ .format = wgpu.WGPUVertexFormat_Float32x4, .offset = 16, .shaderLocation = 4 },
        .{ .format = wgpu.WGPUVertexFormat_Float32x4, .offset = 32, .shaderLocation = 5 },
        .{ .format = wgpu.WGPUVertexFormat_Float32x4, .offset = 48, .shaderLocation = 6 },
        .{ .format = wgpu.WGPUVertexFormat_Float32x4, .offset = 64, .shaderLocation = 7 },
        .{ .format = wgpu.WGPUVertexFormat_Float32x4, .offset = 80, .shaderLocation = 8 },
        .{ .format = wgpu.WGPUVertexFormat_Float32x4, .offset = 96, .shaderLocation = 9 },
        .{ .format = wgpu.WGPUVertexFormat_Float32x4, .offset = 112, .shaderLocation = 10 },
        .{ .format = wgpu.WGPUVertexFormat_Float32x4, .offset = 128, .shaderLocation = 11 },
        .{ .format = wgpu.WGPUVertexFormat_Float32x4, .offset = 144, .shaderLocation = 12 },
        .{ .format = wgpu.WGPUVertexFormat_Float32x4, .offset = 160, .shaderLocation = 13 },
    };
    // `gltf.SkinVertex`: `joints: [4]u16` (offset 0), `weights: [4]f32` (offset 8).
    const skin_attrs = [_]wgpu.WGPUVertexAttribute{
        .{ .format = wgpu.WGPUVertexFormat_Uint16x4, .offset = 0, .shaderLocation = 14 },
        .{ .format = wgpu.WGPUVertexFormat_Float32x4, .offset = 8, .shaderLocation = 15 },
    };

    var vertex_layouts = [_]wgpu.WGPUVertexBufferLayout{
        .{ .arrayStride = @sizeOf(Vertex), .stepMode = wgpu.WGPUVertexStepMode_Vertex, .attributeCount = vertex_attrs.len, .attributes = &vertex_attrs },
        .{ .arrayStride = @sizeOf(InstanceData), .stepMode = wgpu.WGPUVertexStepMode_Instance, .attributeCount = instance_attrs.len, .attributes = &instance_attrs },
        .{ .arrayStride = @sizeOf(gltf.SkinVertex), .stepMode = wgpu.WGPUVertexStepMode_Vertex, .attributeCount = skin_attrs.len, .attributes = &skin_attrs },
        undefined,
    };
    const vertex_buffer_count = placeUvPairs(&vertex_layouts, true, variant.uv1);

    const pl_desc = wgpu.WGPUPipelineLayoutDescriptor{
        .nextInChain = null,
        .label = wgpu.WGPUStringView{ .data = "skin_main_pl", .length = 12 },
        .bindGroupLayoutCount = group_count,
        .bindGroupLayouts = &bind_group_layouts,
    };
    const pipeline_layout = pipeline_share.pipelineLayout(device, &pl_desc);
    defer pipeline_share.releasePipelineLayout(pipeline_layout);

    const blend_state = if (variant.translucent)
        wgpu.WGPUBlendState{
            .color = .{ .srcFactor = wgpu.WGPUBlendFactor_SrcAlpha, .dstFactor = wgpu.WGPUBlendFactor_OneMinusSrcAlpha, .operation = wgpu.WGPUBlendOperation_Add },
            .alpha = .{ .srcFactor = wgpu.WGPUBlendFactor_One, .dstFactor = wgpu.WGPUBlendFactor_OneMinusSrcAlpha, .operation = wgpu.WGPUBlendOperation_Add },
        }
    else
        wgpu.WGPUBlendState{
            .color = .{ .srcFactor = wgpu.WGPUBlendFactor_One, .dstFactor = wgpu.WGPUBlendFactor_Zero, .operation = wgpu.WGPUBlendOperation_Add },
            .alpha = .{ .srcFactor = wgpu.WGPUBlendFactor_One, .dstFactor = wgpu.WGPUBlendFactor_Zero, .operation = wgpu.WGPUBlendOperation_Add },
        };
    const color_target = wgpu.WGPUColorTargetState{
        .nextInChain = null,
        .format = color_format,
        .blend = &blend_state,
        .writeMask = wgpu.WGPUColorWriteMask_All,
    };
    const depth_stencil = wgpu.WGPUDepthStencilState{
        .nextInChain = null,
        .format = wgpu.WGPUTextureFormat_Depth32Float,
        .depthWriteEnabled = @intFromBool(!variant.translucent),
        .depthCompare = wgpu.WGPUCompareFunction_Less,
        .stencilFront = .{ .compare = wgpu.WGPUCompareFunction_Always, .failOp = wgpu.WGPUStencilOperation_Keep, .depthFailOp = wgpu.WGPUStencilOperation_Keep, .passOp = wgpu.WGPUStencilOperation_Keep },
        .stencilBack = .{ .compare = wgpu.WGPUCompareFunction_Always, .failOp = wgpu.WGPUStencilOperation_Keep, .depthFailOp = wgpu.WGPUStencilOperation_Keep, .passOp = wgpu.WGPUStencilOperation_Keep },
        .stencilReadMask = 0xFF,
        .stencilWriteMask = 0xFF,
        .depthBias = 0,
        .depthBiasSlopeScale = 0,
        .depthBiasClamp = 0,
    };

    const fragment = LitFragment.of(variant, layered);
    const pipeline_desc = wgpu.WGPURenderPipelineDescriptor{
        .nextInChain = null,
        .label = wgpu.WGPUStringView{ .data = "skin_main", .length = 9 },
        .layout = pipeline_layout,
        .vertex = .{
            .nextInChain = null,
            .module = shader,
            .entryPoint = vertexEntry(layered),
            .constantCount = 0,
            .constants = null,
            .bufferCount = vertex_buffer_count,
            .buffers = &vertex_layouts,
        },
        .primitive = .{
            .nextInChain = null,
            .topology = wgpu.WGPUPrimitiveTopology_TriangleList,
            .stripIndexFormat = wgpu.WGPUIndexFormat_Undefined,
            .frontFace = wgpu.WGPUFrontFace_CCW,
            .cullMode = if (variant.double_sided) wgpu.WGPUCullMode_None else wgpu.WGPUCullMode_Back,
            .unclippedDepth = @intFromBool(false),
        },
        .depthStencil = &depth_stencil,
        .multisample = .{ .nextInChain = null, .count = 1, .mask = 0xFFFFFFFF, .alphaToCoverageEnabled = @intFromBool(false) },
        .fragment = &.{
            .nextInChain = null,
            .module = shader,
            .entryPoint = fragment.entry,
            .constantCount = fragment.count,
            .constants = &fragment.constants,
            .targetCount = 1,
            .targets = &color_target,
        },
    };

    return pipeline_share.renderPipeline(device, &pipeline_desc);
}

/// The sky pass pipeline (docs/RENDERING.md → "Environment"): no vertex
/// buffers (`vs_sky` makes a full-screen triangle from the vertex index), no
/// culling, depth compare Always with the write off — it is drawn first and
/// every mesh lands on top — against the main pass's depth format.
pub fn createSkyPipeline(
    device: wgpu.WGPUDevice,
    scene_bgl: wgpu.WGPUBindGroupLayout,
    /// Group 1, for a sky with pictures of its own.
    own_bgl: wgpu.WGPUBindGroupLayout,
    shader_src: []const u8,
    color_format: wgpu.WGPUTextureFormat,
    fragment_entry: []const u8,
) wgpu.WGPURenderPipeline {
    return createSkyPipelineWith(device, scene_bgl, own_bgl, shader_src, color_format, fragment_entry, .replaces);
}

/// Whether what a sky pipeline draws stands in place of what is there, or over
/// it: light already multiplied by the share it hides, that share in alpha.
pub const SkyBlend = enum { replaces, over };

pub fn createSkyPipelineWith(
    device: wgpu.WGPUDevice,
    scene_bgl: wgpu.WGPUBindGroupLayout,
    own_bgl: wgpu.WGPUBindGroupLayout,
    shader_src: []const u8,
    color_format: wgpu.WGPUTextureFormat,
    fragment_entry: []const u8,
    blend: SkyBlend,
) wgpu.WGPURenderPipeline {
    const shader = createShaderModule(device, "sky_shader", shader_src);
    defer pipeline_share.releaseShaderModule(shader);
    const bind_group_layouts = [_]wgpu.WGPUBindGroupLayout{ scene_bgl, own_bgl };
    const pl_desc = wgpu.WGPUPipelineLayoutDescriptor{
        .nextInChain = null,
        .label = wgpu.WGPUStringView{ .data = "sky_pl", .length = 6 },
        .bindGroupLayoutCount = if (own_bgl == null) 1 else 2,
        .bindGroupLayouts = &bind_group_layouts,
    };
    const pipeline_layout = pipeline_share.pipelineLayout(device, &pl_desc);
    defer pipeline_share.releasePipelineLayout(pipeline_layout);

    const behind: wgpu.WGPUBlendFactor = switch (blend) {
        .replaces => wgpu.WGPUBlendFactor_Zero,
        .over => wgpu.WGPUBlendFactor_OneMinusSrcAlpha,
    };
    const blend_state = wgpu.WGPUBlendState{
        .color = .{ .srcFactor = wgpu.WGPUBlendFactor_One, .dstFactor = behind, .operation = wgpu.WGPUBlendOperation_Add },
        .alpha = .{ .srcFactor = wgpu.WGPUBlendFactor_One, .dstFactor = behind, .operation = wgpu.WGPUBlendOperation_Add },
    };
    const color_target = wgpu.WGPUColorTargetState{
        .nextInChain = null,
        .format = color_format,
        .blend = &blend_state,
        .writeMask = wgpu.WGPUColorWriteMask_All,
    };
    const depth_stencil = wgpu.WGPUDepthStencilState{
        .nextInChain = null,
        .format = wgpu.WGPUTextureFormat_Depth32Float,
        .depthWriteEnabled = @intFromBool(false),
        .depthCompare = wgpu.WGPUCompareFunction_LessEqual,
        .stencilFront = .{ .compare = wgpu.WGPUCompareFunction_Always, .failOp = wgpu.WGPUStencilOperation_Keep, .depthFailOp = wgpu.WGPUStencilOperation_Keep, .passOp = wgpu.WGPUStencilOperation_Keep },
        .stencilBack = .{ .compare = wgpu.WGPUCompareFunction_Always, .failOp = wgpu.WGPUStencilOperation_Keep, .depthFailOp = wgpu.WGPUStencilOperation_Keep, .passOp = wgpu.WGPUStencilOperation_Keep },
        .stencilReadMask = 0xFF,
        .stencilWriteMask = 0xFF,
        .depthBias = 0,
        .depthBiasSlopeScale = 0,
        .depthBiasClamp = 0,
    };
    const pipeline_desc = wgpu.WGPURenderPipelineDescriptor{
        .nextInChain = null,
        .label = wgpu.WGPUStringView{ .data = "sky", .length = 3 },
        .layout = pipeline_layout,
        .vertex = .{
            .nextInChain = null,
            .module = shader,
            .entryPoint = wgpu.WGPUStringView{ .data = "vs_sky", .length = 6 },
            .constantCount = 0,
            .constants = null,
            .bufferCount = 0,
            .buffers = null,
        },
        .primitive = .{
            .nextInChain = null,
            .topology = wgpu.WGPUPrimitiveTopology_TriangleList,
            .stripIndexFormat = wgpu.WGPUIndexFormat_Undefined,
            .frontFace = wgpu.WGPUFrontFace_CCW,
            .cullMode = wgpu.WGPUCullMode_None,
            .unclippedDepth = @intFromBool(false),
        },
        .depthStencil = &depth_stencil,
        .multisample = .{ .nextInChain = null, .count = 1, .mask = 0xFFFFFFFF, .alphaToCoverageEnabled = @intFromBool(false) },
        .fragment = &.{
            .nextInChain = null,
            .module = shader,
            .entryPoint = wgpu.WGPUStringView{ .data = fragment_entry.ptr, .length = fragment_entry.len },
            .constantCount = 0,
            .constants = null,
            .targetCount = 1,
            .targets = &color_target,
        },
    };
    return pipeline_share.renderPipeline(device, &pipeline_desc);
}

/// What throws a shadow into maps of one kind.
fn createShadowPipelines(device: wgpu.WGPUDevice, light: wgpu.WGPUBindGroupLayout, joints: wgpu.WGPUBindGroupLayout, material: wgpu.WGPUBindGroupLayout, depth: MapDepth) ShadowPipelines {
    const plain = @embedFile("../shaders/shadow_pass.wgsl");
    const skinned = @embedFile("../shaders/shadow_pass_skin.wgsl");
    return .{
        .{ createShadowPipeline(device, light, null, plain, depth), createShadowPipeline(device, light, material, plain, depth) },
        .{ createSkinShadowPipeline(device, light, joints, null, skinned, depth), createSkinShadowPipeline(device, light, joints, material, skinned, depth) },
    };
}

/// The unskinned shadow pipeline. `material_bgl` null builds the plain,
/// **fragment-less** variant every ordinary shadow draw uses; passing the main
/// pass's material layout builds the cutout variant, whose fragment shader
/// samples the base colour and discards below the instance's alpha cutoff.
fn createShadowPipeline(device: wgpu.WGPUDevice, bgl: wgpu.WGPUBindGroupLayout, material_bgl: ?wgpu.WGPUBindGroupLayout, shader_src: []const u8, map: MapDepth) wgpu.WGPURenderPipeline {
    const shader = createShaderModule(device, "shadow_shader", shader_src);
    defer pipeline_share.releaseShaderModule(shader);

    // Same vertex layouts as main pipeline
    const vertex_attrs = [_]wgpu.WGPUVertexAttribute{
        .{ .format = wgpu.WGPUVertexFormat_Float32x3, .offset = 0, .shaderLocation = 0 },
        .{ .format = wgpu.WGPUVertexFormat_Float32x3, .offset = 12, .shaderLocation = 1 },
        .{ .format = wgpu.WGPUVertexFormat_Float32x2, .offset = 24, .shaderLocation = 2 },
    };
    const instance_attrs = [_]wgpu.WGPUVertexAttribute{
        .{ .format = wgpu.WGPUVertexFormat_Float32x4, .offset = 0, .shaderLocation = 3 },
        .{ .format = wgpu.WGPUVertexFormat_Float32x4, .offset = 16, .shaderLocation = 4 },
        .{ .format = wgpu.WGPUVertexFormat_Float32x4, .offset = 32, .shaderLocation = 5 },
        .{ .format = wgpu.WGPUVertexFormat_Float32x4, .offset = 48, .shaderLocation = 6 },
        .{ .format = wgpu.WGPUVertexFormat_Float32x4, .offset = 64, .shaderLocation = 7 },
        .{ .format = wgpu.WGPUVertexFormat_Float32x4, .offset = 80, .shaderLocation = 8 },
        .{ .format = wgpu.WGPUVertexFormat_Float32x4, .offset = 96, .shaderLocation = 9 },
        .{ .format = wgpu.WGPUVertexFormat_Float32x4, .offset = 112, .shaderLocation = 10 },
        .{ .format = wgpu.WGPUVertexFormat_Float32x4, .offset = 128, .shaderLocation = 11 },
        .{ .format = wgpu.WGPUVertexFormat_Float32x4, .offset = 144, .shaderLocation = 12 },
        .{ .format = wgpu.WGPUVertexFormat_Float32x4, .offset = 160, .shaderLocation = 13 },
    };

    const vertex_layouts = [_]wgpu.WGPUVertexBufferLayout{
        .{ .arrayStride = @sizeOf(Vertex), .stepMode = wgpu.WGPUVertexStepMode_Vertex, .attributeCount = vertex_attrs.len, .attributes = &vertex_attrs },
        .{ .arrayStride = @sizeOf(InstanceData), .stepMode = wgpu.WGPUVertexStepMode_Instance, .attributeCount = instance_attrs.len, .attributes = &instance_attrs },
    };

    const layouts_used: []const wgpu.WGPUBindGroupLayout = if (material_bgl) |material|
        &[_]wgpu.WGPUBindGroupLayout{ bgl, material }
    else
        &[_]wgpu.WGPUBindGroupLayout{bgl};
    const pl_desc = wgpu.WGPUPipelineLayoutDescriptor{
        .nextInChain = null,
        .label = wgpu.WGPUStringView{ .data = "shadow_pl", .length = 9 },
        .bindGroupLayoutCount = layouts_used.len,
        .bindGroupLayouts = layouts_used.ptr,
    };
    const pipeline_layout = pipeline_share.pipelineLayout(device, &pl_desc);
    defer pipeline_share.releasePipelineLayout(pipeline_layout);

    const depth_stencil = wgpu.WGPUDepthStencilState{
        .nextInChain = null,
        .format = map.format(),
        .depthWriteEnabled = @intFromBool(true),
        .depthCompare = wgpu.WGPUCompareFunction_Less,
        .stencilFront = .{ .compare = wgpu.WGPUCompareFunction_Always, .failOp = wgpu.WGPUStencilOperation_Keep, .depthFailOp = wgpu.WGPUStencilOperation_Keep, .passOp = wgpu.WGPUStencilOperation_Keep },
        .stencilBack = .{ .compare = wgpu.WGPUCompareFunction_Always, .failOp = wgpu.WGPUStencilOperation_Keep, .depthFailOp = wgpu.WGPUStencilOperation_Keep, .passOp = wgpu.WGPUStencilOperation_Keep },
        .stencilReadMask = 0xFF,
        .stencilWriteMask = 0xFF,
        // The bias is applied in `pbr.wgsl` instead: on a float depth format the
        // hardware bias unit is implementation-defined, so a value tuned here would
        // not survive a backend change.
        .depthBias = 0,
        .depthBiasSlopeScale = 0,
        .depthBiasClamp = 0,
    };

    const pipeline_desc = wgpu.WGPURenderPipelineDescriptor{
        .nextInChain = null,
        .label = wgpu.WGPUStringView{ .data = "shadow", .length = 6 },
        .layout = pipeline_layout,
        .vertex = .{
            .nextInChain = null,
            .module = shader,
            .entryPoint = wgpu.WGPUStringView{ .data = "vs_shadow", .length = 9 },
            .constantCount = 0,
            .constants = null,
            .bufferCount = vertex_layouts.len,
            .buffers = &vertex_layouts,
        },
        .primitive = .{
            .nextInChain = null,
            .topology = wgpu.WGPUPrimitiveTopology_TriangleList,
            .stripIndexFormat = wgpu.WGPUIndexFormat_Undefined,
            .frontFace = wgpu.WGPUFrontFace_CCW,
            // No culling: single-sided geometry (the `plane` primitive, glTF walls)
            // must cast too. Acne is handled by the normal offset + slope bias.
            .cullMode = wgpu.WGPUCullMode_None,
            .unclippedDepth = @intFromBool(false),
        },
        .depthStencil = &depth_stencil,
        .multisample = .{ .nextInChain = null, .count = 1, .mask = 0xFFFFFFFF, .alphaToCoverageEnabled = @intFromBool(false) },
        // A fragment stage with **no colour targets**: it exists only so an
        // alpha-tested surface can `discard`. The plain variant has none at
        // all, so a normal shadow draw never runs a fragment shader.
        .fragment = if (material_bgl == null) null else &cutout_fragment_state(shader),
    };

    return pipeline_share.renderPipeline(device, &pipeline_desc);
}

/// The fragment state of a cutout shadow pipeline: `fs_shadow_cutout`, zero
/// colour targets.
fn cutout_fragment_state(shader: wgpu.WGPUShaderModule) wgpu.WGPUFragmentState {
    return .{
        .nextInChain = null,
        .module = shader,
        .entryPoint = wgpu.WGPUStringView{ .data = "fs_shadow_cutout", .length = 16 },
        .constantCount = 0,
        .constants = null,
        .targetCount = 0,
        .targets = null,
    };
}

/// The skinned shadow pipeline: same skin blend as `createSkinMainPipeline`,
/// vertex-only, `[shadow_bgl, joint_bgl]` (group 1 is the joints — the shadow
/// pass has no material bind group to make it group 2).
fn createSkinShadowPipeline(device: wgpu.WGPUDevice, shadow_bgl: wgpu.WGPUBindGroupLayout, joint_bgl: wgpu.WGPUBindGroupLayout, material_bgl: ?wgpu.WGPUBindGroupLayout, shader_src: []const u8, map: MapDepth) wgpu.WGPURenderPipeline {
    const shader = createShaderModule(device, "skin_shadow_shader", shader_src);
    defer pipeline_share.releaseShaderModule(shader);

    const vertex_attrs = [_]wgpu.WGPUVertexAttribute{
        .{ .format = wgpu.WGPUVertexFormat_Float32x3, .offset = 0, .shaderLocation = 0 },
        .{ .format = wgpu.WGPUVertexFormat_Float32x3, .offset = 12, .shaderLocation = 1 },
        .{ .format = wgpu.WGPUVertexFormat_Float32x2, .offset = 24, .shaderLocation = 2 },
    };
    const instance_attrs = [_]wgpu.WGPUVertexAttribute{
        .{ .format = wgpu.WGPUVertexFormat_Float32x4, .offset = 0, .shaderLocation = 3 },
        .{ .format = wgpu.WGPUVertexFormat_Float32x4, .offset = 16, .shaderLocation = 4 },
        .{ .format = wgpu.WGPUVertexFormat_Float32x4, .offset = 32, .shaderLocation = 5 },
        .{ .format = wgpu.WGPUVertexFormat_Float32x4, .offset = 48, .shaderLocation = 6 },
        .{ .format = wgpu.WGPUVertexFormat_Float32x4, .offset = 64, .shaderLocation = 7 },
        .{ .format = wgpu.WGPUVertexFormat_Float32x4, .offset = 80, .shaderLocation = 8 },
        .{ .format = wgpu.WGPUVertexFormat_Float32x4, .offset = 96, .shaderLocation = 9 },
        .{ .format = wgpu.WGPUVertexFormat_Float32x4, .offset = 112, .shaderLocation = 10 },
        .{ .format = wgpu.WGPUVertexFormat_Float32x4, .offset = 128, .shaderLocation = 11 },
        .{ .format = wgpu.WGPUVertexFormat_Float32x4, .offset = 144, .shaderLocation = 12 },
        .{ .format = wgpu.WGPUVertexFormat_Float32x4, .offset = 160, .shaderLocation = 13 },
    };
    const skin_attrs = [_]wgpu.WGPUVertexAttribute{
        .{ .format = wgpu.WGPUVertexFormat_Uint16x4, .offset = 0, .shaderLocation = 14 },
        .{ .format = wgpu.WGPUVertexFormat_Float32x4, .offset = 8, .shaderLocation = 15 },
    };
    const vertex_layouts = [_]wgpu.WGPUVertexBufferLayout{
        .{ .arrayStride = @sizeOf(Vertex), .stepMode = wgpu.WGPUVertexStepMode_Vertex, .attributeCount = vertex_attrs.len, .attributes = &vertex_attrs },
        .{ .arrayStride = @sizeOf(InstanceData), .stepMode = wgpu.WGPUVertexStepMode_Instance, .attributeCount = instance_attrs.len, .attributes = &instance_attrs },
        .{ .arrayStride = @sizeOf(gltf.SkinVertex), .stepMode = wgpu.WGPUVertexStepMode_Vertex, .attributeCount = skin_attrs.len, .attributes = &skin_attrs },
    };

    const layouts_used: []const wgpu.WGPUBindGroupLayout = if (material_bgl) |material|
        &[_]wgpu.WGPUBindGroupLayout{ shadow_bgl, joint_bgl, material }
    else
        &[_]wgpu.WGPUBindGroupLayout{ shadow_bgl, joint_bgl };
    const pl_desc = wgpu.WGPUPipelineLayoutDescriptor{
        .nextInChain = null,
        .label = wgpu.WGPUStringView{ .data = "skin_shadow_pl", .length = 14 },
        .bindGroupLayoutCount = layouts_used.len,
        .bindGroupLayouts = layouts_used.ptr,
    };
    const pipeline_layout = pipeline_share.pipelineLayout(device, &pl_desc);
    defer pipeline_share.releasePipelineLayout(pipeline_layout);

    const depth_stencil = wgpu.WGPUDepthStencilState{
        .nextInChain = null,
        .format = map.format(),
        .depthWriteEnabled = @intFromBool(true),
        .depthCompare = wgpu.WGPUCompareFunction_Less,
        .stencilFront = .{ .compare = wgpu.WGPUCompareFunction_Always, .failOp = wgpu.WGPUStencilOperation_Keep, .depthFailOp = wgpu.WGPUStencilOperation_Keep, .passOp = wgpu.WGPUStencilOperation_Keep },
        .stencilBack = .{ .compare = wgpu.WGPUCompareFunction_Always, .failOp = wgpu.WGPUStencilOperation_Keep, .depthFailOp = wgpu.WGPUStencilOperation_Keep, .passOp = wgpu.WGPUStencilOperation_Keep },
        .stencilReadMask = 0xFF,
        .stencilWriteMask = 0xFF,
        // Bias handled in `pbr.wgsl`, same reasoning as `createShadowPipeline`.
        .depthBias = 0,
        .depthBiasSlopeScale = 0,
        .depthBiasClamp = 0,
    };

    const pipeline_desc = wgpu.WGPURenderPipelineDescriptor{
        .nextInChain = null,
        .label = wgpu.WGPUStringView{ .data = "skin_shadow", .length = 11 },
        .layout = pipeline_layout,
        .vertex = .{
            .nextInChain = null,
            .module = shader,
            .entryPoint = wgpu.WGPUStringView{ .data = "vs_shadow", .length = 9 },
            .constantCount = 0,
            .constants = null,
            .bufferCount = vertex_layouts.len,
            .buffers = &vertex_layouts,
        },
        .primitive = .{
            .nextInChain = null,
            .topology = wgpu.WGPUPrimitiveTopology_TriangleList,
            .stripIndexFormat = wgpu.WGPUIndexFormat_Undefined,
            .frontFace = wgpu.WGPUFrontFace_CCW,
            .cullMode = wgpu.WGPUCullMode_None,
            .unclippedDepth = @intFromBool(false),
        },
        .depthStencil = &depth_stencil,
        .multisample = .{ .nextInChain = null, .count = 1, .mask = 0xFFFFFFFF, .alphaToCoverageEnabled = @intFromBool(false) },
        .fragment = if (material_bgl == null) null else &cutout_fragment_state(shader),
    };

    return pipeline_share.renderPipeline(device, &pipeline_desc);
}

pub fn createShaderModule(device: wgpu.WGPUDevice, label: []const u8, source: []const u8) wgpu.WGPUShaderModule {
    var wgsl = wgpu.WGPUShaderSourceWGSL{
        .chain = .{ .next = null, .sType = wgpu.WGPUSType_ShaderSourceWGSL },
        .code = wgpu.WGPUStringView{ .data = source.ptr, .length = source.len },
    };
    const desc = wgpu.WGPUShaderModuleDescriptor{
        .nextInChain = @ptrCast(&wgsl),
        .label = wgpu.WGPUStringView{ .data = label.ptr, .length = label.len },
    };
    return pipeline_share.shaderModule(device, &desc);
}

// Helper for creating bind group layout entries with different binding types
const BindingType = union(enum) {
    uniform: wgpu.WGPUBufferBindingLayout,
    storage: wgpu.WGPUBufferBindingLayout,
    texture: wgpu.WGPUTextureBindingLayout,
    sampler: wgpu.WGPUSamplerBindingLayout,
};

pub fn bindGroupLayoutEntry(binding: u32, visibility: u32, binding_type: BindingType) wgpu.WGPUBindGroupLayoutEntry {
    // Unused parts must be all-zero (`*_BindingNotUsed`); `*_Undefined` is 1 and
    // makes wgpu treat the entry as a buffer AND a texture AND a sampler binding.
    var entry = wgpu.WGPUBindGroupLayoutEntry{
        .nextInChain = null,
        .binding = binding,
        .visibility = visibility,
        .buffer = std.mem.zeroes(wgpu.WGPUBufferBindingLayout),
        .sampler = std.mem.zeroes(wgpu.WGPUSamplerBindingLayout),
        .texture = std.mem.zeroes(wgpu.WGPUTextureBindingLayout),
        .storageTexture = std.mem.zeroes(wgpu.WGPUStorageTextureBindingLayout),
    };

    switch (binding_type) {
        .uniform => |u| {
            entry.buffer = .{ .nextInChain = null, .type = wgpu.WGPUBufferBindingType_Uniform, .hasDynamicOffset = u.hasDynamicOffset, .minBindingSize = u.minBindingSize };
        },
        .storage => |s| {
            entry.buffer = .{ .nextInChain = null, .type = wgpu.WGPUBufferBindingType_ReadOnlyStorage, .hasDynamicOffset = s.hasDynamicOffset, .minBindingSize = s.minBindingSize };
        },
        .texture => |t| {
            entry.texture = t;
        },
        .sampler => |s| {
            entry.sampler = s;
        },
    }
    return entry;
}

const BindGroupEntryValue = union(enum) {
    buffer: struct {
        buffer: wgpu.WGPUBuffer,
        offset: u64,
        size: u64,
    },
    textureView: wgpu.WGPUTextureView,
    sampler: wgpu.WGPUSampler,
};

pub fn bindGroupEntry(binding: u32, value: BindGroupEntryValue) wgpu.WGPUBindGroupEntry {
    var entry = wgpu.WGPUBindGroupEntry{
        .nextInChain = null,
        .binding = binding,
        .buffer = null,
        .offset = 0,
        .size = 0,
        .sampler = null,
        .textureView = null,
    };

    switch (value) {
        .buffer => |b| {
            entry.buffer = b.buffer;
            entry.offset = b.offset;
            entry.size = b.size;
        },
        .textureView => |tv| {
            entry.textureView = tv;
        },
        .sampler => |s| {
            entry.sampler = s;
        },
    }
    return entry;
}

test {
    // The house convention (AGENTS.md): a `_tests.zig` sibling is pulled in by
    // the file it tests. This one was missing, so `gpu/forward_pipeline_tests.zig`
    // was in the build by NO path at all — six tests that had never compiled
    // (docs/TESTING.md -> "A test file nobody imports").
    _ = @import("forward_pipeline_tests.zig");
    // Named here, so a filtered build finds its tests (docs/TESTING.md ->
    // "A test file a filter cannot find").
    _ = @import("lit_ahead.zig");
    _ = @import("sun_blocks.zig");
}
