/// GPU pipeline constants — shared between Zig and WGSL.
///
/// All numeric configuration for the rendering pipeline lives here.
/// WGSL shaders must use matching values (enforced by the cluster shader header).
/// Cluster grid dimensions for clustered forward lighting.
pub const CLUSTER_X: u32 = 16;
pub const CLUSTER_Y: u32 = 9;
pub const CLUSTER_Z: u32 = 24;
pub const TOTAL_CLUSTERS: u32 = CLUSTER_X * CLUSTER_Y * CLUSTER_Z;

/// Initial storage buffer capacity for lights. Grows dynamically — no hard limit.
pub const INITIAL_LIGHT_CAPACITY: u32 = 16;

/// Near offset for cluster Z-slicing.
/// Pushes the first slice boundary away from the camera near plane,
/// preventing wasted cluster resolution on the very close area.
pub const NEAR_OFFSET: f32 = 9.5;

/// Default shadow map resolution (pixels).
pub const DEFAULT_SHADOW_MAP_SIZE: u32 = 4096;

// ─── Shadow System ──────────────────────────────────────────────────────────

/// Cascades in the directional (sun) shadow map.
///
/// One today: a single orthographic cascade fitted to the near part of the camera
/// frustum (`SUN_SHADOW_DISTANCE`), which costs one 4096² depth pass per frame.
/// The map is still a `texture_depth_2d_array`, so adding cascades is a matter of
/// raising this number, splitting the frustum and selecting a layer in `pbr.wgsl`.
pub const CSM_CASCADE_COUNT: u32 = 1;

/// The most cascades a sun can ask for (`Light.shadow_cascades`); each is one
/// layer of the sun's depth array, at the `Environment.shadow_quality` size.
pub const MAX_SUN_CASCADES: u32 = 4;

/// Resolution of each CSM cascade (square texture per cascade).
pub const CSM_CASCADE_SIZE: u32 = DEFAULT_SHADOW_MAP_SIZE;

/// How far from the camera the sun's shadow map reaches, in metres. The cascade is
/// fitted to the frustum slice `[near, SUN_SHADOW_DISTANCE]`; past it, geometry is
/// lit without a shadow test. Smaller = sharper shadows over a smaller area.
pub const SUN_SHADOW_DISTANCE: f32 = 40.0;

/// How far *above* that slice (towards the sun) a caster can stand and still be
/// captured, in metres. It is the depth the sun's orthographic box adds in front of
/// the shadowed volume.
pub const SUN_CASTER_EXTENT: f32 = 50.0;

// The depth bias, the slope bias and the normal offset are tuning numbers only the
// fragment shader reads, so they live next to the code that uses them in
// `shaders/pbr.wgsl` (`SUN_DEPTH_BIAS`, `SUN_SLOPE_BIAS`, `SUN_NORMAL_OFFSET_TEXELS`).

/// Maximum number of local lights (point/spot) that cast shadows per frame.
/// Sorted by importance — closest/brightest get priority.
pub const MAX_SHADOW_CASTING_LIGHTS: u32 = 8;

/// Resolution of each point light shadow cubemap face.
pub const POINT_SHADOW_SIZE: u32 = 512;

/// Near plane of a point light's cubemap faces, in metres. `pbr.wgsl` repeats this
/// value to rebuild the same depth encoding when it samples.
pub const POINT_SHADOW_NEAR: f32 = 0.1;

/// Maximum number of spot lights that cast shadows per frame, chosen by the same
/// importance as point lights (docs/RENDERING.md → "Spot lights"). Each owns one
/// layer of a 2D depth array, made the first frame a spot casts.
pub const MAX_SPOT_SHADOWS: u32 = 8;

/// Resolution of each spot light's shadow map (square). A spot's single
/// projection covers far less of the world than a cube face does, so it gets
/// twice a cube face's side for the same texel density at the cone's edge.
pub const SPOT_SHADOW_SIZE: u32 = 1024;

/// Near plane of a spot light's shadow projection, in metres.
pub const SPOT_SHADOW_NEAR: f32 = 0.1;

// ─── Skinned animation (docs/RENDERING.md → "Animation") ───────────────────

/// Joints one skinned draw's slice of the shared joint storage buffer can
/// hold. Both fixture rigs (RiggedSimple: 2, Fox: 24) fit comfortably, a
/// Mixamo-style rig (~65 bones) too, and a character whose hair has bones:
/// CharLab's carry 156 (44 body joints, 112 in the hair), past the 128 this
/// was, which drew them at rest with no clip playing. A slot is 16 KiB; the
/// upload writes only the joints a skin has.
pub const MAX_JOINTS_PER_DRAW: u32 = 256;

/// Bytes one skinned draw's slice occupies: `MAX_JOINTS_PER_DRAW * 64`
/// (`mat4x4<f32>`). Chosen as a multiple of 256 — the `minStorageBufferOffsetAlignment`
/// every real wgpu backend reports — so the shared buffer's per-draw dynamic
/// offset is always alignment-safe without querying device limits at runtime.
pub const JOINT_DRAW_STRIDE_BYTES: u64 = @as(u64, MAX_JOINTS_PER_DRAW) * 64;

/// Initial capacity of the shared joint buffer, in `JOINT_DRAW_STRIDE_BYTES`
/// slots (one per skinned draw alive this frame). Grows like the light buffer.
pub const INITIAL_JOINT_DRAW_CAPACITY: u32 = 8;
