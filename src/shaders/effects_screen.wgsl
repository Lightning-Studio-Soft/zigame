// What an effect does to the whole picture (docs/EFFECTS.md -> "Screen
// effects", "Heat and shock waves"): each pass reads a copy of the picture and
// writes the picture. `effects_common.wgsl` and `effects_depth.wgsl` are in
// front.

struct Veil {
    color: vec3<f32>,
    flash: f32,
    // Where a blur runs away from, in shares of the picture.
    middle: vec2<f32>,
    edge: f32,
    tint: f32,
    grey: f32,
    blur: f32,
    split: f32,
    // How much of the flash whoever looks has asked for.
    share: f32,
};

// `most_veils`, `gpu/effects_screen.zig`.
const MOST_VEILS: u32 = 4u;

struct Veils {
    // How many there are, how bright their colours are written.
    count: vec4<f32>,
    list: array<Veil, MOST_VEILS>,
};

@group(0) @binding(0) var<uniform> look: Look;
@group(0) @binding(1) var<uniform> veils: Veils;
@group(0) @binding(2) var behind: texture_2d<f32>;
@group(0) @binding(3) var offsets: texture_2d<f32>;
@group(0) @binding(4) var depth_map: texture_depth_2d;
@group(0) @binding(5) var picture_sampler: sampler;

@vertex
fn vs_whole(@builtin(vertex_index) vertex: u32) -> @builtin(position) vec4<f32> {
    let corner = vec2<f32>(f32((vertex << 1u) & 2u), f32(vertex & 2u));
    return vec4<f32>(corner * 2.0 - 1.0, 0.0, 1.0);
}

@fragment
fn fs_copy(@builtin(position) at: vec4<f32>) -> @location(0) vec4<f32> {
    return textureLoad(behind, vec2<i32>(at.xy), 0);
}

fn seen_through(uv: vec2<f32>) -> vec3<f32> {
    return textureSampleLevel(behind, picture_sampler, uv, 0.0).rgb;
}

const MOST_PUSH: f32 = 0.1;

@fragment
fn fs_bent(@builtin(position) at: vec4<f32>) -> @location(0) vec4<f32> {
    let uv = at.xy / look.size.xy;
    let sum = textureSampleLevel(offsets, picture_sampler, uv, 0.0);
    let long = length(sum.xy);
    var moved = long >= 1e-5;
    var push = sum.xy * min(1.0, MOST_PUSH / max(long, 1e-5));
    // What stands before the hot air is not seen through it: where the moved
    // place shows something nearer, it is moved less, or not at all.
    let air = sum.z / max(sum.w, 1e-6);
    let last = look.size.xy - 1.0;
    if (moved && seen_depth(clamp((uv + push) * look.size.xy, vec2<f32>(0.0), last)) < air - 0.05) {
        push = push * 0.4;
        moved = seen_depth(clamp((uv + push) * look.size.xy, vec2<f32>(0.0), last)) >= air - 0.05;
    }
    // One place throws a pixel away, never two (docs/RENDERING.md -> "Traps").
    if (!moved) {
        discard;
    }
    // Glass and hot air bend blue a little more than red.
    let red = seen_through(uv + push * 0.94).r;
    let both = seen_through(uv + push);
    let blue = seen_through(uv + push * 1.06).b;
    return vec4<f32>(red, both.g, blue, 1.0);
}

// Another number for every pixel, even over any few that lie together (J.
// Jimenez, "Next Generation Post Processing in Call of Duty", 2014).
fn grain(pixel: vec2<f32>) -> f32 {
    return fract(52.9829189 * fract(dot(pixel, vec2<f32>(0.06711056, 0.00583715))));
}

// How bright `light` looks on the screen, 0 to 1: near to what the post pass
// makes of it.
fn looks(light: vec3<f32>) -> vec3<f32> {
    let held = max(light, vec3<f32>(0.0));
    return pow(held / (held + 0.3), vec3<f32>(1.0 / 2.2));
}

// `share` of the way from `plain` to `lit` in what is seen: a quarter of the
// light of a flash is still nearly white.
fn part_way(plain: vec3<f32>, lit: vec3<f32>, share: f32) -> vec3<f32> {
    // Without the post pass what is written is what is seen.
    if (veils.count.z <= 1.0) {
        return mix(plain, lit, share);
    }
    let held = min(pow(mix(looks(plain), looks(lit), share), vec3<f32>(2.2)), vec3<f32>(0.9999));
    return 0.3 * held / (1.0 - held);
}

@fragment
fn fs_veil(@builtin(position) at: vec4<f32>) -> @location(0) vec4<f32> {
    let uv = at.xy / look.size.xy;
    let count = min(u32(veils.count.x), MOST_VEILS);
    var blur = 0.0;
    var split = 0.0;
    var middle = vec2<f32>(0.5);
    for (var index = 0u; index < count; index = index + 1u) {
        if (veils.list[index].blur > blur) {
            blur = veils.list[index].blur;
            middle = veils.list[index].middle;
        }
        split = max(split, veils.list[index].split);
    }
    var color: vec3<f32>;
    if (blur > 0.002 || split > 0.002) {
        // The picture runs away from the middle, its colours a little apart.
        let taps = select(1u, 14u, blur > 0.002);
        let start = grain(at.xy);
        let fringe = (uv - 0.5) * (split * 0.035);
        var sum = vec3<f32>(0.0);
        for (var tap = 0u; tap < taps; tap = tap + 1u) {
            let share = (f32(tap) + start) / f32(taps);
            let place = middle + (uv - middle) * (1.0 - blur * 0.22 * share);
            if (split > 0.002) {
                sum = sum + vec3<f32>(seen_through(place + fringe).r, seen_through(place).g, seen_through(place - fringe).b);
            } else {
                sum = sum + seen_through(place);
            }
        }
        color = sum / f32(taps);
    } else {
        color = textureLoad(behind, vec2<i32>(at.xy), 0).rgb;
    }
    // How far out it is: 0 in the middle, 1 in a corner.
    let out = length(uv - 0.5) * 1.414;
    for (var index = 0u; index < count; index = index + 1u) {
        let veil = veils.list[index];
        let bright = dot(color, vec3<f32>(0.2126, 0.7152, 0.0722));
        color = mix(color, vec3<f32>(bright), veil.grey);
        color = color * mix(vec3<f32>(1.0), veil.color, veil.tint);
        color = mix(color, veil.color * veils.count.y, veil.edge * smoothstep(0.35, 1.0, out));
        let lit = mix(color, veil.color * veils.count.z, veil.flash);
        if (veil.share < 1.0) {
            color = part_way(color, lit, veil.share);
        } else {
            color = lit;
        }
    }
    return vec4<f32>(color, 1.0);
}
