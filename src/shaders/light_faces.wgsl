// The way a surface faces, as the picture of the light that has bounced takes it
// (docs/RENDERING.md → "The picture of the light"): the depth's pass writes it beside the depth
// (light_depth.wgsl, crowd_seen.wgsl), and light_picture.wgsl reads it. Smoothly, by its vertices, in
// nine bits each way, and how far beside that its triangle faces, in six each, the finer the less that
// is: on a flat wall the two are the same to the last bit.
//
// Which of its two sides one sees isn't kept, for the picture knows where the camera is. So each is
// folded with the smooth way's upper side, where no edge of the fold is: on a ceiling the last bit of
// a zero would throw a way from one corner of the square to the other.

const PROBE_FACES_SMOOTH: f32 = 510.0;
const PROBE_FACES_BESIDE: f32 = 31.0;
// Beside those the mark of a surface whose normal map turns what it mirrors.
const PROBE_FACES_TURNS: u32 = 0x40000000u;
// And that of one so dull that hardly any of its light is what it mirrors: what stands before that
// needs no look of its own.
const PROBE_FACES_DULL: u32 = 0x80000000u;

// `probe_fold`, turned by an eighth: all that faces up fills the square from -1 to 1.
fn probe_faces_fold(way: vec3<f32>) -> vec2<f32> {
    var flat = way.xz / max(abs(way.x) + abs(way.y) + abs(way.z), 1.0e-20);
    if (way.y < 0.0) {
        flat = (1.0 - abs(flat.yx)) * select(vec2<f32>(-1.0), vec2<f32>(1.0), flat >= vec2<f32>(0.0));
    }
    return vec2<f32>(flat.x + flat.y, flat.x - flat.y);
}

fn probe_faces_unfold(at: vec2<f32>) -> vec3<f32> {
    let flat = vec2<f32>(at.x + at.y, at.x - at.y) * 0.5;
    let up = 1.0 - abs(flat.x) - abs(flat.y);
    let folded = max(-up, 0.0);
    let side = flat - select(vec2<f32>(-folded), vec2<f32>(folded), flat >= vec2<f32>(0.0));
    return normalize(vec3<f32>(side.x, up, side.y));
}

// `triangle` is square to it, on either side and of any length.
fn probe_faces_pack(smooth_way: vec3<f32>, triangle: vec3<f32>) -> u32 {
    let upper = select(smooth_way, -smooth_way, smooth_way.y < 0.0);
    let around = vec2<u32>(round((probe_faces_fold(upper) * 0.5 + 0.5) * PROBE_FACES_SMOOTH));
    let kept = vec2<f32>(around) * (2.0 / PROBE_FACES_SMOOTH) - 1.0;
    let beside = clamp(probe_faces_fold(select(triangle, -triangle, dot(triangle, upper) < 0.0)) - kept, vec2<f32>(-1.0), vec2<f32>(1.0));
    // Less than the smooth way itself is told in is none.
    let tells = select(sqrt(abs(beside)), vec2<f32>(0.0), abs(beside) < vec2<f32>(1.1 / PROBE_FACES_SMOOTH));
    let steps = vec2<u32>(vec2<i32>(round(tells * sign(beside) * PROBE_FACES_BESIDE)) + 32);
    return around.x | (around.y << 9u) | (steps.x << 18u) | (steps.y << 24u);
}

struct ProbeFaces {
    // Smoothly, and as its triangle does.
    around: vec3<f32>,
    triangle: vec3<f32>,
};

fn probe_faces_read(kept: u32) -> ProbeFaces {
    let around = vec2<f32>((vec2<u32>(kept) >> vec2<u32>(0u, 9u)) & vec2<u32>(511u)) * (2.0 / PROBE_FACES_SMOOTH) - 1.0;
    let steps = (vec2<f32>((vec2<u32>(kept) >> vec2<u32>(18u, 24u)) & vec2<u32>(63u)) - 32.0) / PROBE_FACES_BESIDE;
    return ProbeFaces(probe_faces_unfold(around), probe_faces_unfold(around + steps * abs(steps)));
}
