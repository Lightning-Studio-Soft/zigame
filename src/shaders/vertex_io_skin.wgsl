// Vertex input/output for the SKINNED forward pipeline (docs/RENDERING.md →
// "Animation"). `VertexOut` is byte-for-byte identical to `vertex_io.wgsl`'s,
// so `pbr.wgsl`'s fragment shader is reused unchanged; `VertexIn` gains one
// extra per-vertex attribute slot (2) carrying the joint blend.

struct VertexIn {
    // Per-vertex geometry (slot 0)
    @location(0) position: vec3<f32>,
    @location(1) normal: vec3<f32>,
    @location(2) uv: vec4<f32>,         // .xy = the first UV layout, .zw = the second (0, 1 for a mesh with one)
    // Per-instance (slot 1)
    @location(3) model_c0: vec4<f32>,
    @location(4) model_c1: vec4<f32>,
    @location(5) model_c2: vec4<f32>,
    @location(6) model_c3: vec4<f32>,
    @location(7) normal_c0: vec4<f32>,  // .w = metallic
    @location(8) normal_c1: vec4<f32>,  // .w = roughness
    @location(9) normal_c2: vec4<f32>,  // .w = occlusion strength
    @location(10) material: vec4<f32>,  // .xyz = albedo, .w = alpha
    @location(11) flags: vec4<f32>,     // .x = receive shadows + fade (packed), .y = unlit, .z = alpha cutoff, .w = style index
    @location(12) emissive: vec4<f32>,  // .xyz = emitted radiance, .w = normal-map scale
    @location(13) uv_transform: vec4<f32>, // .xy = UV scale, .zw = UV offset
    // Per-vertex skin (slot 2): indices into THIS DRAW's slice of the shared
    // joint storage buffer (gpu/forward_pipeline.zig binds it with a dynamic
    // offset per draw), weights renormalised to sum 1 by assets/gltf.zig.
    // `uint16x4` decodes to `vec4<u32>` in WGSL regardless of the 16-bit
    // storage width (WebGPU's vertex-format rule, not a shader choice here).
    @location(14) joints: vec4<u32>,
    @location(15) weights: vec4<f32>,
};

struct VertexOut {
    // To the last bit where every pass puts it that draws this body again (`vertex_io.wgsl`).
    @builtin(position) @invariant clip_position: vec4<f32>,
    @location(0) world_position: vec3<f32>,
    @location(1) world_normal: vec3<f32>,
    @location(2) uv: vec4<f32>,         // .xy = the first UV layout (transformed), .zw = the second
    @location(3) material: vec4<f32>,   // .xyz = albedo, .w = alpha
    @location(4) pbr: vec4<f32>,        // .x = metallic, .y = roughness, .z = occlusion strength, .w = maps of the second UV layout
    @location(5) receive_shadows: f32,  // 0 or 1, flat across the primitive
    @location(6) emissive: vec4<f32>,   // .xyz = emitted radiance, .w = normal-map scale
    @location(7) unlit: f32,            // 0 or 1, flat across the primitive
    @location(8) alpha_cutoff: f32,     // 0 = no alpha test; above it, discard below
    @location(9) style: f32,            // index into `styles` (0 = PBR), flat across the primitive
    @location(10) color: vec4<f32>,     // the vertex colour (COLOR_0), white without one
    @location(11) @interpolate(flat) fade: f32, // share of pixels the occluder fade removes (0 = none)
};
