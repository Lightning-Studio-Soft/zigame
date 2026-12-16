// GPU Surface Nets mesh extraction compute shader.
//
// Two-pass approach:
//   Pass 1 (count_vertices): Count cells with sign changes, write vertex positions.
//   Pass 2 (emit_triangles): Connect adjacent surface cells into quads/triangles.
//
// Bind group 0:
//   @binding(0) uniform params — resolution, cell_size, origin, iso_level
//   @binding(1) storage read — f32 SDF distances (resolution^3)
//   @binding(2) storage rw — vertex positions + normals output (max_vertices * 8 floats)
//   @binding(3) storage rw — index output (max_indices * u32)
//   @binding(4) storage rw — counters: [vertex_count, index_count]
//   @binding(5) storage rw — cell_to_vertex map (resolution^3 → vertex index, 0xFFFFFFFF = none)

// WARNING: `origin` comes FIRST on purpose. A `vec3f` is 16-BYTE ALIGNED in
// WGSL, so a scalar in front of it pushes it to offset 16 and the whole struct
// to 48 bytes, while the Zig `GpuMeshParams` beside it stays 32 — wgpu then
// refuses the bind group ("bound with size 32 where the shader expects 48")
// and its default error handler aborts the process. In this order the two
// layouts agree field for field, exactly as `SdfParams` in sdf_eval.wgsl does,
// and `mesh_compute_tests.zig` reads this text back to keep them that way.
struct MeshParams {
    origin: vec3f,
    cell_size: f32,
    resolution: u32,
    iso_level: f32,
    _pad0: u32,
    _pad1: u32,
}

struct Vertex {
    pos: vec3f,
    normal: vec3f,
}

@group(0) @binding(0) var<uniform> params: MeshParams;
@group(0) @binding(1) var<storage, read> distances: array<f32>;
@group(0) @binding(2) var<storage, read_write> vertices: array<f32>;
@group(0) @binding(3) var<storage, read_write> indices: array<u32>;
@group(0) @binding(4) var<storage, read_write> counters: array<atomic<u32>>;
@group(0) @binding(5) var<storage, read_write> cell_vertex_map: array<u32>;

fn grid_index(x: u32, y: u32, z: u32) -> u32 {
    return z * params.resolution * params.resolution + y * params.resolution + x;
}

fn sample_sdf(x: u32, y: u32, z: u32) -> f32 {
    return distances[grid_index(x, y, z)];
}

// Check if a cell has a sign change on any of its 8 corners.
fn has_sign_change(x: u32, y: u32, z: u32) -> bool {
    let d000 = sample_sdf(x, y, z);
    let d100 = sample_sdf(x + 1, y, z);
    let d010 = sample_sdf(x, y + 1, z);
    let d110 = sample_sdf(x + 1, y + 1, z);
    let d001 = sample_sdf(x, y, z + 1);
    let d101 = sample_sdf(x + 1, y, z + 1);
    let d011 = sample_sdf(x, y + 1, z + 1);
    let d111 = sample_sdf(x + 1, y + 1, z + 1);

    let has_neg = (d000 < 0.0) || (d100 < 0.0) || (d010 < 0.0) || (d110 < 0.0) ||
                 (d001 < 0.0) || (d101 < 0.0) || (d011 < 0.0) || (d111 < 0.0);
    let has_pos = (d000 >= 0.0) || (d100 >= 0.0) || (d010 >= 0.0) || (d110 >= 0.0) ||
                 (d001 >= 0.0) || (d101 >= 0.0) || (d011 >= 0.0) || (d111 >= 0.0);

    return has_neg && has_pos;
}

// Compute surface vertex position via edge interpolation averaging.
fn compute_vertex_pos(x: u32, y: u32, z: u32) -> vec3f {
    let base = params.origin + vec3f(f32(x), f32(y), f32(z)) * params.cell_size;

    // Sample 8 corners
    let corners = array<f32, 8>(
        sample_sdf(x, y, z),
        sample_sdf(x + 1, y, z),
        sample_sdf(x, y + 1, z),
        sample_sdf(x + 1, y + 1, z),
        sample_sdf(x, y, z + 1),
        sample_sdf(x + 1, y, z + 1),
        sample_sdf(x, y + 1, z + 1),
        sample_sdf(x + 1, y + 1, z + 1),
    );

    // Corner positions relative to base
    let offsets = array<vec3f, 8>(
        vec3f(0.0, 0.0, 0.0),
        vec3f(1.0, 0.0, 0.0),
        vec3f(0.0, 1.0, 0.0),
        vec3f(1.0, 1.0, 0.0),
        vec3f(0.0, 0.0, 1.0),
        vec3f(1.0, 0.0, 1.0),
        vec3f(0.0, 1.0, 1.0),
        vec3f(1.0, 1.0, 1.0),
    );

    // 12 edges of a cube: pairs of corner indices
    let edges = array<vec2u, 12>(
        vec2u(0, 1), vec2u(2, 3), vec2u(4, 5), vec2u(6, 7), // X edges
        vec2u(0, 2), vec2u(1, 3), vec2u(4, 6), vec2u(5, 7), // Y edges
        vec2u(0, 4), vec2u(1, 5), vec2u(2, 6), vec2u(3, 7), // Z edges
    );

    var sum = vec3f(0.0);
    var count = 0.0;

    for (var i = 0u; i < 12u; i++) {
        let a = edges[i].x;
        let b = edges[i].y;
        let da = corners[a];
        let db = corners[b];

        // Edge crosses surface?
        if ((da < 0.0) != (db < 0.0)) {
            // Interpolate position along edge
            let t = da / (da - db);
            let edge_pos = mix(offsets[a], offsets[b], vec3f(t));
            sum += edge_pos;
            count += 1.0;
        }
    }

    if (count > 0.0) {
        return base + (sum / count) * params.cell_size;
    }
    return base + vec3f(0.5) * params.cell_size;
}

// Compute normal from SDF gradient (central differences).
fn compute_normal(pos: vec3f) -> vec3f {
    let eps = params.cell_size * 0.5;
    // Convert world position back to grid-local for sampling
    let local = (pos - params.origin) / params.cell_size;
    let ix = u32(clamp(local.x, 0.0, f32(params.resolution - 2)));
    let iy = u32(clamp(local.y, 0.0, f32(params.resolution - 2)));
    let iz = u32(clamp(local.z, 0.0, f32(params.resolution - 2)));

    // Use grid neighbors for gradient
    let dx = sample_sdf(min(ix + 1, params.resolution - 1), iy, iz) - sample_sdf(max(ix, 1) - 1, iy, iz);
    let dy = sample_sdf(ix, min(iy + 1, params.resolution - 1), iz) - sample_sdf(ix, max(iy, 1) - 1, iz);
    let dz = sample_sdf(ix, iy, min(iz + 1, params.resolution - 1)) - sample_sdf(ix, iy, max(iz, 1) - 1);

    let n = vec3f(dx, dy, dz);
    let len = length(n);
    if (len > 0.001) {
        return n / len;
    }
    return vec3f(0.0, 1.0, 0.0);
}

// Pass 1: Identify surface cells, compute vertex positions, assign vertex indices.
@compute @workgroup_size(4, 4, 4)
fn count_vertices(@builtin(global_invocation_id) id: vec3u) {
    let x = id.x;
    let y = id.y;
    let z = id.z;
    let res_minus_1 = params.resolution - 1u;

    if (x >= res_minus_1 || y >= res_minus_1 || z >= res_minus_1) {
        cell_vertex_map[grid_index(x, y, z)] = 0xFFFFFFFFu;
        return;
    }

    if (!has_sign_change(x, y, z)) {
        cell_vertex_map[grid_index(x, y, z)] = 0xFFFFFFFFu;
        return;
    }

    // Allocate vertex index atomically
    let vi = atomicAdd(&counters[0], 1u);
    cell_vertex_map[grid_index(x, y, z)] = vi;

    // Compute and store vertex position + normal
    let pos = compute_vertex_pos(x, y, z);
    let normal = compute_normal(pos);

    let base_idx = vi * 6u; // 6 floats per vertex (pos xyz + normal xyz)
    vertices[base_idx + 0u] = pos.x;
    vertices[base_idx + 1u] = pos.y;
    vertices[base_idx + 2u] = pos.z;
    vertices[base_idx + 3u] = normal.x;
    vertices[base_idx + 4u] = normal.y;
    vertices[base_idx + 5u] = normal.z;
}

// Pass 2: Emit quads (as 2 triangles) between adjacent surface cells.
@compute @workgroup_size(4, 4, 4)
fn emit_triangles(@builtin(global_invocation_id) id: vec3u) {
    let x = id.x;
    let y = id.y;
    let z = id.z;
    let res_minus_1 = params.resolution - 1u;

    if (x >= res_minus_1 || y >= res_minus_1 || z >= res_minus_1) {
        return;
    }

    let cell_idx = grid_index(x, y, z);
    let v0 = cell_vertex_map[cell_idx];
    if (v0 == 0xFFFFFFFFu) {
        return;
    }

    let d0 = sample_sdf(x, y, z);

    // Check X edge: connect (x,y,z) with (x+1,y,z)
    if (x + 1 < res_minus_1) {
        let d1 = sample_sdf(x + 1, y, z);
        if ((d0 < 0.0) != (d1 < 0.0)) {
            // Connect 4 cells sharing this edge
            if (y > 0 && z > 0) {
                let va = cell_vertex_map[grid_index(x, y - 1, z)];
                let vb = cell_vertex_map[grid_index(x, y - 1, z - 1)];
                let vc = cell_vertex_map[grid_index(x, y, z - 1)];

                if (va != 0xFFFFFFFFu && vb != 0xFFFFFFFFu && vc != 0xFFFFFFFFu) {
                    let idx = atomicAdd(&counters[1], 6u);
                    if (d0 < 0.0) {
                        indices[idx + 0u] = v0; indices[idx + 1u] = va; indices[idx + 2u] = vb;
                        indices[idx + 3u] = v0; indices[idx + 4u] = vb; indices[idx + 5u] = vc;
                    } else {
                        indices[idx + 0u] = v0; indices[idx + 1u] = vb; indices[idx + 2u] = va;
                        indices[idx + 3u] = v0; indices[idx + 4u] = vc; indices[idx + 5u] = vb;
                    }
                }
            }
        }
    }

    // Check Y edge: connect (x,y,z) with (x,y+1,z)
    if (y + 1 < res_minus_1) {
        let d1 = sample_sdf(x, y + 1, z);
        if ((d0 < 0.0) != (d1 < 0.0)) {
            if (x > 0 && z > 0) {
                let va = cell_vertex_map[grid_index(x - 1, y, z)];
                let vb = cell_vertex_map[grid_index(x - 1, y, z - 1)];
                let vc = cell_vertex_map[grid_index(x, y, z - 1)];

                if (va != 0xFFFFFFFFu && vb != 0xFFFFFFFFu && vc != 0xFFFFFFFFu) {
                    let idx = atomicAdd(&counters[1], 6u);
                    if (d0 < 0.0) {
                        indices[idx + 0u] = v0; indices[idx + 1u] = vb; indices[idx + 2u] = va;
                        indices[idx + 3u] = v0; indices[idx + 4u] = vc; indices[idx + 5u] = vb;
                    } else {
                        indices[idx + 0u] = v0; indices[idx + 1u] = va; indices[idx + 2u] = vb;
                        indices[idx + 3u] = v0; indices[idx + 4u] = vb; indices[idx + 5u] = vc;
                    }
                }
            }
        }
    }

    // Check Z edge: connect (x,y,z) with (x,y,z+1)
    if (z + 1 < res_minus_1) {
        let d1 = sample_sdf(x, y, z + 1);
        if ((d0 < 0.0) != (d1 < 0.0)) {
            if (x > 0 && y > 0) {
                let va = cell_vertex_map[grid_index(x - 1, y, z)];
                let vb = cell_vertex_map[grid_index(x - 1, y - 1, z)];
                let vc = cell_vertex_map[grid_index(x, y - 1, z)];

                if (va != 0xFFFFFFFFu && vb != 0xFFFFFFFFu && vc != 0xFFFFFFFFu) {
                    let idx = atomicAdd(&counters[1], 6u);
                    if (d0 < 0.0) {
                        indices[idx + 0u] = v0; indices[idx + 1u] = va; indices[idx + 2u] = vb;
                        indices[idx + 3u] = v0; indices[idx + 4u] = vb; indices[idx + 5u] = vc;
                    } else {
                        indices[idx + 0u] = v0; indices[idx + 1u] = vb; indices[idx + 2u] = va;
                        indices[idx + 3u] = v0; indices[idx + 4u] = vc; indices[idx + 5u] = vb;
                    }
                }
            }
        }
    }
}
