// Who is on their way, as the picture of the light is told of them (`gpu/light_movers.zig`).

// The middle of their box, half its size, and the way they go, as long as the share of it that holds. In .w of the first two their
// first limb, and the one after their last.
struct ProbeMover {
    middle: vec4<f32>,
    half: vec4<f32>,
    way: vec4<f32>,
};

// A limb of theirs: its middle, how it is turned, and half its size.
struct ProbeLimb {
    middle: vec4<f32>,
    turn: vec4<f32>,
    half: vec4<f32>,
};

// How far off a limb a surface is all that body's, as clothes are, and from where on not at all, in metres.
const PROBE_LIMB: vec2<f32> = vec2<f32>(0.04, 0.1);

// How much of a surface at `place` is this limb's.
fn probe_limb_has(limb: ProbeLimb, place: vec3<f32>) -> f32 {
    let from_it = place - limb.middle.xyz;
    // Along the limb's own sides.
    let there = from_it + 2.0 * cross(cross(from_it, limb.turn.xyz) + limb.turn.w * from_it, limb.turn.xyz);
    return 1.0 - smoothstep(PROBE_LIMB.x, PROBE_LIMB.y, length(max(abs(there) - limb.half.xyz, vec3<f32>(0.0))));
}
