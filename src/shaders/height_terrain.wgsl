// The vertices of one tile of a height map (docs/RENDERING.md → "Height maps"):
// `gpu/height_terrain.zig` hands it the samples under the tile and its border,
// this writes the 65 x 65 vertices the forward and shadow passes then draw as
// any mesh. `terrain/height_tiles.zig` says the same in `vertex` and `morph`,
// and `height_terrain_tests.zig` holds the two together.
//
// **What keeps the edges closed**: a vertex is worked out from its own place on
// the map and nothing of its tile, so two tiles of a level agree on the edge
// they share; and a vertex that has slid all the way IS the coarser level's, not
// nearly it, which is why the two ends of the blend are written out.

struct Frame {
    // The eye over the map, metres of the world: x, z, its height over the
    // ground that matters; metres of one step of a sample.
    eye: vec4f,
    // Metres of the world between samples along x and z, of the terrain's own
    // space between samples, and half its side there.
    grid: vec4f,
    // The last sample's column (and row).
    last: vec4u,
    // Per level: where its vertices start to slide, and what a metre is worth.
    morph: array<vec4f, 8>,
}

struct Tile {
    // First sample's column and row, samples between vertices, level.
    place: vec4u,
    // 69 x 69 samples from two vertices before the first, two to a word.
    samples: array<u32>,
}

@group(0) @binding(0) var<uniform> frame: Frame;
@group(0) @binding(1) var<storage, read> tile: Tile;
@group(0) @binding(2) var<storage, read_write> vertices: array<f32>;

const across: u32 = 65u;
const window: u32 = 69u;

// The sample under a vertex, held to the map's edge.
fn sample_of(vertex: vec2i) -> vec2f {
    let at = vec2i(tile.place.xy) + vertex * i32(tile.place.z);
    return vec2f(clamp(at, vec2i(0), vec2i(i32(frame.last.x))));
}

fn height_of(vertex: vec2i) -> f32 {
    let index = u32(vertex.y + 2) * window + u32(vertex.x + 2);
    let word = tile.samples[index / 2u];
    return f32((word >> ((index & 1u) * 16u)) & 0xffffu) * frame.eye.w;
}

fn place_of(vertex: vec2i) -> vec3f {
    let at = sample_of(vertex) * frame.grid.z - vec2f(frame.grid.w);
    return vec3f(at.x, height_of(vertex), at.y);
}

// The slope at a vertex over `reach` vertices each way.
fn normal_of(vertex: vec2i, reach: i32) -> vec3f {
    let right = vertex + vec2i(reach, 0);
    let left = vertex - vec2i(reach, 0);
    let front = vertex + vec2i(0, reach);
    let back = vertex - vec2i(0, reach);
    // Past the map's edge both ends are the edge: no slope.
    let wide = max((sample_of(right).x - sample_of(left).x) * frame.grid.z, 1e-6);
    let deep = max((sample_of(front).y - sample_of(back).y) * frame.grid.z, 1e-6);
    return normalize(vec3f(
        (height_of(left) - height_of(right)) / wide,
        1.0,
        (height_of(back) - height_of(front)) / deep,
    ));
}

@compute @workgroup_size(64)
fn cs_main(@builtin(global_invocation_id) id: vec3u) {
    let index = id.x;
    if (index >= across * across) {
        return;
    }
    let vertex = vec2i(i32(index % across), i32(index / across));
    let coarser = vertex & vec2i(-2);
    let sample = sample_of(vertex);
    let off = sample * frame.grid.xy - frame.eye.xy;
    let distance = sqrt(off.x * off.x + off.y * off.y + frame.eye.z * frame.eye.z);
    let slide = frame.morph[tile.place.w];
    let part = clamp((distance - slide.x) * slide.y, 0.0, 1.0);

    var position = place_of(vertex);
    var normal = normal_of(vertex, 1);
    if (part >= 1.0) {
        position = place_of(coarser);
        normal = normal_of(coarser, 2);
    } else if (part > 0.0) {
        position = position * (1.0 - part) + place_of(coarser) * part;
        normal = normalize(normal * (1.0 - part) + normal_of(coarser, 2) * part);
    }
    let side = 2.0 * frame.grid.w;
    let base = index * 8u;
    vertices[base] = position.x;
    vertices[base + 1u] = position.y;
    vertices[base + 2u] = position.z;
    vertices[base + 3u] = normal.x;
    vertices[base + 4u] = normal.y;
    vertices[base + 5u] = normal.z;
    vertices[base + 6u] = (position.x + frame.grid.w) / side;
    vertices[base + 7u] = (position.z + frame.grid.w) / side;
}
