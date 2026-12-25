// Soft pictures drawn at half the resolution, and how they come back
// (docs/EFFECTS.md -> "Budgets"). `effects_common.wgsl` and
// `effects_facing.wgsl` are in front.
//
// Kopf et al., "Joint Bilateral Upsampling", 2007: a pixel takes what was
// drawn for its neighbours that are as far off as it is itself and look the
// same way, so smoke behind a post ends at the post, and at its foot.

@group(0) @binding(0) var<uniform> look: Look;
@group(0) @binding(1) var depth_map: texture_depth_2d;
@group(0) @binding(2) var half_depth: texture_depth_2d;
@group(0) @binding(3) var half_picture: texture_2d<f32>;
@group(0) @binding(4) var facing_map: texture_2d<f32>;
@group(0) @binding(5) var half_facing: texture_2d<f32>;

struct Shrunk {
    @builtin(frag_depth) depth: f32,
    @location(0) facing: vec4<f32>,
};

// Of the four pixels under one of the small picture the nearest, in the next
// one the farthest, like a chess board: wherever two things meet there is one
// of each close by. How far off it is is asked in the middle of the four, on
// the surface that pixel shows: across a floor both then say the same.
@fragment
fn fs_shrink(@builtin(position) at: vec4<f32>) -> Shrunk {
    let own = vec2<i32>(at.xy);
    let first = own * 2;
    let farthest = ((own.x + own.y) & 1) == 0;
    var best = first;
    var depth = depth_at(first);
    for (var corner = 1; corner < 4; corner = corner + 1) {
        let pixel = first + vec2<i32>(corner & 1, corner >> 1u);
        let other = depth_at(pixel);
        if (other != depth && (other > depth) == farthest) {
            best = pixel;
            depth = other;
        }
    }
    let surface = flat_at(best);
    let off = vec2<f32>(first - best) + 0.5;
    return Shrunk(
        saturate(surface.here + surface.right * off.x + surface.down * off.y),
        facing_of(surface, best),
    );
}

fn metres(depth: f32) -> f32 {
    if (look.eye.w > 0.5) {
        return look.size.w / (depth - look.size.z);
    }
    return (depth - look.size.w) / look.size.z;
}

@fragment
fn fs_lay(@builtin(position) at: vec4<f32>) -> @location(0) vec4<f32> {
    let own = metres(textureLoad(depth_map, vec2<i32>(at.xy), 0));
    let own_facing = textureLoad(facing_map, vec2<i32>(at.xy), 0).r;
    let spot = at.xy * 0.5 - 0.5;
    let low = floor(spot);
    let part = spot - low;
    let last = vec2<i32>(textureDimensions(half_picture)) - 1;
    var sum = vec4<f32>(0.0);
    var weights = 0.0;
    for (var corner = 0; corner < 4; corner = corner + 1) {
        let step = vec2<i32>(corner & 1, corner >> 1u);
        let cell = clamp(vec2<i32>(low) + step, vec2<i32>(0), last);
        let share = mix(1.0 - part, part, vec2<f32>(step));
        let off = 30.0 * (metres(textureLoad(half_depth, cell, 0)) - own) / max(own, 0.01);
        let turned = 12.0 * (textureLoad(half_facing, cell, 0).r - own_facing);
        let weight = (share.x * share.y + 0.001) / (1.0 + off * off + turned * turned);
        sum = sum + textureLoad(half_picture, cell, 0) * weight;
        weights = weights + weight;
    }
    let one = sum / max(weights, 1e-9);
    if (all(one == vec4<f32>(0.0))) {
        discard;
    }
    return one;
}
