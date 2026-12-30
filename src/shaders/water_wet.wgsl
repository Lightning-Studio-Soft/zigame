// What water one sees into has wetted (docs/RENDERING.md -> "Water one sees
// into"): what is in it down to its floor and a strip over its edge, darker. One triangle over
// the opaque picture, multiplied onto it (`gpu/water_below.zig`).

/// Mirrors `Wet` in `gpu/water_below.zig`.
struct Wet {
    /// From clip space to metres from the eye along the world's axes.
    from_clip: mat4x4<f32>,
    /// `dot(along, vec4(point, 1))` is how many metres along the water a point is, from
    /// its middle; `over` its surface, and `across`. The point as seen from the eye.
    along: vec4<f32>,
    over: vec4<f32>,
    across: vec4<f32>,
    /// .xy half its size, .z how high the strip reaches, .w how dark it is.
    size: vec4<f32>,
    /// .x metres of water under its surface.
    deep: vec4<f32>,
};

@group(0) @binding(0) var<uniform> wet: Wet;
@group(0) @binding(1) var wet_depth: texture_depth_2d;

@vertex
fn vs_wet(@builtin(vertex_index) index: u32) -> @builtin(position) vec4<f32> {
    let corner = vec2<f32>(f32((index << 1u) & 2u), f32(index & 2u));
    return vec4<f32>(corner * 2.0 - 1.0, 0.0, 1.0);
}

fn wet_chance(square: vec2<f32>) -> f32 {
    var v = bitcast<vec2<u32>>(vec2<i32>(square));
    v = v * 1664525u + 1013904223u;
    v.x = v.x + v.y * 1664525u;
    v.y = v.y + v.x * 1664525u;
    v = v ^ (v >> vec2<u32>(16u));
    v.x = v.x + v.y * 1664525u;
    return f32((v.x ^ (v.x >> 16u)) >> 8u) / 16777215.0;
}

fn wet_patches(at: vec2<f32>) -> f32 {
    let square = floor(at);
    let part = at - square;
    let blend = part * part * (3.0 - 2.0 * part);
    let low = mix(wet_chance(square), wet_chance(square + vec2<f32>(1.0, 0.0)), blend.x);
    let high = mix(wet_chance(square + vec2<f32>(0.0, 1.0)), wet_chance(square + vec2<f32>(1.0, 1.0)), blend.x);
    return mix(low, high, blend.y);
}

/// The floor itself is wet however it is rounded, and a ceiling under it dry.
const WET_FLOOR: vec2<f32> = vec2<f32>(0.04, 0.12);

/// Metres over the water's edge, and of those for each metre from the eye: about a pixel. The
/// wall of a pool stands right on the edge, and by its rounding each pixel of it is in the
/// water or beside it.
const WET_EDGE: vec2<f32> = vec2<f32>(0.002, 0.002);

fn wet_share(at: vec4<f32>) -> f32 {
    let pixel = vec2<i32>(at.xy);
    let depth = textureLoad(wet_depth, pixel, 0);
    if (depth >= 1.0) {
        return 0.0;
    }
    let size = vec2<f32>(textureDimensions(wet_depth));
    let uv = at.xy / size;
    let there = wet.from_clip * vec4<f32>(uv.x * 2.0 - 1.0, 1.0 - uv.y * 2.0, depth, 1.0);
    let point = vec4<f32>(there.xyz / there.w, 1.0);
    let place = vec3<f32>(dot(wet.along, point), dot(wet.over, point), dot(wet.across, point));
    let past_floor = -place.y - wet.deep.x;
    let edge = WET_EDGE.x + WET_EDGE.y * length(point.xyz);
    if (any(abs(place.xz) > wet.size.xy + vec2<f32>(edge)) || past_floor >= WET_FLOOR.y) {
        return 0.0;
    }
    // Each wave came up as far as it could, and no two came as far.
    let top = wet.size.z * (0.45 + 0.4 * wet_patches(place.xz * 0.45) + 0.35 * wet_patches(place.xz * 2.1 + 7.0));
    return (1.0 - smoothstep(top * 0.55, top, place.y)) * (1.0 - smoothstep(WET_FLOOR.x, WET_FLOOR.y, past_floor)) * wet.size.w;
}

/// Water between the grains keeps the light in: what is wet is darker, and its
/// colour deeper.
const WET_COLOR: vec3<f32> = vec3<f32>(0.44, 0.42, 0.4);

@fragment
fn fs_wet(@builtin(position) at: vec4<f32>) -> @location(0) vec4<f32> {
    return vec4<f32>(mix(vec3<f32>(1.0), WET_COLOR, wet_share(at)), 1.0);
}

/// Onto a picture as the screen shows it.
@fragment
fn fs_wet_shown(@builtin(position) at: vec4<f32>) -> @location(0) vec4<f32> {
    return vec4<f32>(pow(mix(vec3<f32>(1.0), WET_COLOR, wet_share(at)), vec3<f32>(1.0 / 2.2)), 1.0);
}
