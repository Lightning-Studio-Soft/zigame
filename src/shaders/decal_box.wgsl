// What every shader of a decal shares (docs/RENDERING.md → "Decals"): the box
// it is drawn as, and what lies under a pixel of it. Group 2 is the decal
// pass's own: the scene's depth, the way back from it into the world, and what
// `decal_surface.wgsl` wrote of the surfaces, for a frame whose decals have to
// know more of them than how far they are (`gpu/decal_surface.zig`).

// The surfaces were written.
override DECAL_SURFACES: bool = false;

struct DecalFrame {
    inv_view_proj: mat4x4<f32>,
    // .xy the target's size in pixels.
    screen: vec4<f32>,
};

@group(2) @binding(0) var scene_depth: texture_depth_2d;
@group(2) @binding(1) var<uniform> decal_frame: DecalFrame;
@group(2) @binding(2) var surface_under: texture_2d<u32>;

// A face's normal and the two axes across it (u x v = normal), so each
// triangle below is wound counter-clockwise seen from outside — the winding
// contract every mesh keeps (docs/RENDERING.md).
const FACE_U = array<vec3<f32>, 6>(
    vec3<f32>(0.0, 1.0, 0.0), vec3<f32>(0.0, 0.0, 1.0),
    vec3<f32>(0.0, 0.0, 1.0), vec3<f32>(1.0, 0.0, 0.0),
    vec3<f32>(1.0, 0.0, 0.0), vec3<f32>(0.0, 1.0, 0.0),
);
const FACE_V = array<vec3<f32>, 6>(
    vec3<f32>(0.0, 0.0, 1.0), vec3<f32>(0.0, 1.0, 0.0),
    vec3<f32>(1.0, 0.0, 0.0), vec3<f32>(0.0, 0.0, 1.0),
    vec3<f32>(0.0, 1.0, 0.0), vec3<f32>(1.0, 0.0, 0.0),
);
const FACE_N = array<vec3<f32>, 6>(
    vec3<f32>(1.0, 0.0, 0.0), vec3<f32>(-1.0, 0.0, 0.0),
    vec3<f32>(0.0, 1.0, 0.0), vec3<f32>(0.0, -1.0, 0.0),
    vec3<f32>(0.0, 0.0, 1.0), vec3<f32>(0.0, 0.0, -1.0),
);
// Two triangles per face: (-,-) (+,-) (+,+) and (-,-) (+,+) (-,+).
const CORNER = array<vec2<f32>, 6>(
    vec2<f32>(-0.5, -0.5), vec2<f32>(0.5, -0.5), vec2<f32>(0.5, 0.5),
    vec2<f32>(-0.5, -0.5), vec2<f32>(0.5, 0.5), vec2<f32>(-0.5, 0.5),
);

/// One of the 36 corners of the unit box's triangles.
fn box_corner(vertex_index: u32) -> vec3<f32> {
    let face = vertex_index / 6u;
    let corner = CORNER[vertex_index % 6u];
    return FACE_N[face] * 0.5 + FACE_U[face] * corner.x + FACE_V[face] * corner.y;
}

/// Where in the world a point of the picture (in pixels) is at `depth`.
fn world_at(at: vec2<f32>, depth: f32) -> vec3<f32> {
    let ndc = vec2<f32>(
        at.x / decal_frame.screen.x * 2.0 - 1.0,
        1.0 - at.y / decal_frame.screen.y * 2.0,
    );
    let world = decal_frame.inv_view_proj * vec4<f32>(ndc, depth, 1.0);
    return world.xyz / world.w;
}

/// The surface under a pixel, as `decal_surface.wgsl` wrote it.
struct Under {
    // Whether a mesh wrote it: a crowd's do not, nor do those with a shader of
    // the game's own.
    known: bool,
    // Its own normal and roughness.
    normal: vec3<f32>,
    roughness: f32,
    // Whose it is: 0 nobody's, 1 it takes no decal, from 2 on one of the
    // parents that have decals of their own (`gpu/world_decals.zig`).
    receiver: u32,
    unlit: bool,
    shadows: bool,
    // Metres it lies behind its mesh along the eye's ray: a surface with depth.
    behind: f32,
};

fn under_at(pixel: vec2<i32>) -> Under {
    let packed = textureLoad(surface_under, pixel, 0).xy;
    var under: Under;
    under.known = (packed.y & 1024u) != 0u;
    under.roughness = f32(packed.x >> 24u) / 255.0;
    under.receiver = packed.y & 1023u;
    under.unlit = (packed.y & 2048u) != 0u;
    under.shadows = (packed.y & 4096u) == 0u;
    under.behind = f32(packed.y >> 13u) * 0.0001;
    let folded = vec2<f32>(vec2<u32>(packed.x, packed.x >> 12u) & vec2<u32>(4095u)) / 2047.0 - 1.0;
    var normal = vec3<f32>(folded, 1.0 - abs(folded.x) - abs(folded.y));
    if (normal.z < 0.0) {
        let side = select(vec2<f32>(-1.0), vec2<f32>(1.0), folded >= vec2<f32>(0.0));
        normal = vec3<f32>((1.0 - abs(folded.yx)) * side, normal.z);
    }
    under.normal = normalize(normal);
    return under;
}

/// Whether a decal for the receivers `whose.x` to `whose.y` (0: anyone) lies on
/// the surface.
fn lies_on(under: Under, whose: vec2<f32>) -> bool {
    let first = u32(whose.x + 0.5);
    if (first == 0u) {
        return under.receiver != 1u;
    }
    return under.receiver >= first && under.receiver <= u32(whose.y + 0.5);
}

/// `world`, a point of the mesh at a pixel, moved to where its surface is.
fn sunk(world: vec3<f32>, at: vec2<f32>, under: Under) -> vec3<f32> {
    if (under.behind <= 0.0) {
        return world;
    }
    return world + normalize(world - world_at(at, 0.0)) * under.behind;
}

/// How much of a mark on the ground the snow hides, 0 to 1: what lies on the
/// ground itself (`pbr.wgsl`, `env_weathered`) at the mean of its patches, with
/// one read of the map, for a decal is a thin thing on what is lit already.
fn under_snow(point: vec3<f32>, facing: vec3<f32>) -> f32 {
    if (env.wet_state.y <= 0.0) {
        return 0.0;
    }
    let size = env.wet_map.w;
    let here = vec4<f32>(point + facing * 0.15, 1.0);
    let flat = vec2<f32>(dot(env.wet_map_u, here), dot(env.wet_map_v, here)) / env.wet_map.x + 0.5;
    var open = 1.0;
    if (size > 0.0 && all(abs(flat - 0.5) < vec2<f32>(0.49))) {
        let at = vec2<u32>(flat * size);
        let top = env.wet_map.y - env_rain_map[at.y * u32(size) + at.x] * env.wet_map.z;
        let away = env_from_map_place(point);
        let edge = max(abs(dot(env.wet_map_u.xyz, away)), abs(dot(env.wet_map_v.xyz, away))) * 2.0 / env.wet_map.x;
        open = 1.0 - saturate((top - dot(env.wet_map_up, here) - 0.25) * 4.0) * saturate((0.81 - edge) * 8.0);
    }
    let hold = smoothstep(0.35, 0.75, dot(facing, env.wet_map_up.xyz));
    return smoothstep(0.275, 0.575, env.wet_state.y * open * hold);
}
