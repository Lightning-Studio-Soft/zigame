// The small shapes of the clouds, made once for a renderer that draws any
// (docs/RENDERING.md → "Clouds"): a cube of 64 texels a side that goes on at
// its edges. .r round heaps, .g smaller ones, both from the distance to the
// nearest of scattered points (S. Worley, "A Cellular Texture Basis
// Function", SIGGRAPH 1996), turned over.

@group(0) @binding(0) var shapes_out: texture_storage_3d<rgba8unorm, write>;

fn scattered(cell: vec3<i32>, cells: i32, salt: u32) -> vec3<f32> {
    var hash = vec3<u32>(((cell % cells) + cells) % cells) + salt * 1013u;
    hash = hash * 1664525u + 1013904223u;
    hash.x = hash.x + hash.y * hash.z;
    hash.y = hash.y + hash.z * hash.x;
    hash.z = hash.z + hash.x * hash.y;
    hash = hash ^ (hash >> vec3<u32>(16u));
    hash.x = hash.x + hash.y * hash.z;
    hash.y = hash.y + hash.z * hash.x;
    hash.z = hash.z + hash.x * hash.y;
    return vec3<f32>(hash >> vec3<u32>(8u)) / 16777216.0;
}

/// 1 at a point, 0 far from all of them.
fn heaps(at: vec3<f32>, cells: i32, salt: u32) -> f32 {
    let scaled = at * f32(cells);
    let base = vec3<i32>(floor(scaled));
    let part = fract(scaled);
    var nearest = 4.0;
    for (var z = -1; z <= 1; z = z + 1) {
        for (var y = -1; y <= 1; y = y + 1) {
            for (var x = -1; x <= 1; x = x + 1) {
                let beside = vec3<i32>(x, y, z);
                let away = vec3<f32>(beside) + scattered(base + beside, cells, salt) - part;
                nearest = min(nearest, dot(away, away));
            }
        }
    }
    return saturate(1.0 - sqrt(nearest));
}

@compute @workgroup_size(4, 4, 4)
fn cs_cloud_noise(@builtin(global_invocation_id) id: vec3<u32>) {
    let at = (vec3<f32>(id) + 0.5) / 64.0;
    let round = heaps(at, 4, 1u) * 0.6 + heaps(at, 8, 2u) * 0.27 + heaps(at, 16, 3u) * 0.13;
    let small = heaps(at, 6, 4u) * 0.55 + heaps(at, 12, 5u) * 0.3 + heaps(at, 24, 6u) * 0.15;
    // Spread over the whole range of a byte.
    textureStore(shapes_out, id, vec4<f32>(saturate((round - 0.1) / 0.65), saturate((small - 0.1) / 0.65), 0.0, 1.0));
}
