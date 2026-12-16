// SDF evaluation compute shader prelude.
// The engine prepends this to the user's SDF function.
// User provides: fn sdf_distance(p: vec3f) -> f32
//
// Bind group 0:
//   @binding(0) uniform params — grid origin, cell size, resolution, seed
//   @binding(1) storage output — f32 distance field (resolution^3)

struct SdfParams {
    origin: vec3f,
    cell_size: f32,
    resolution: u32,
    seed: i32,
    _pad0: u32,
    _pad1: u32,
}

@group(0) @binding(0) var<uniform> params: SdfParams;
@group(0) @binding(1) var<storage, read_write> distances: array<f32>;

// Utility: 3D index → flat array index
fn grid_index(x: u32, y: u32, z: u32) -> u32 {
    return z * params.resolution * params.resolution + y * params.resolution + x;
}

// Utility: grid coord → world position
fn grid_to_world(x: u32, y: u32, z: u32) -> vec3f {
    return params.origin + vec3f(f32(x), f32(y), f32(z)) * params.cell_size;
}

@compute @workgroup_size(4, 4, 4)
fn main(@builtin(global_invocation_id) id: vec3u) {
    let x = id.x;
    let y = id.y;
    let z = id.z;

    if (x >= params.resolution || y >= params.resolution || z >= params.resolution) {
        return;
    }

    let world_pos = grid_to_world(x, y, z);
    let dist = sdf_distance(world_pos);

    // Normalize by cell size for consistent gradients
    distances[grid_index(x, y, z)] = dist / params.cell_size;
}
