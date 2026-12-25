// How softly something meets what stands behind it (docs/EFFECTS.md -> "How it
// runs"). `effects_depth.wgsl` is in front; whoever comes after names
// `facing_map`, which `effects_facing.wgsl` has written.

// Which way something flat looks that these two lie in, as the camera names
// it: to its right, up and away from it.
fn flat_way(first: vec3<f32>, second: vec3<f32>) -> vec3<f32> {
    let way = cross(first, second);
    return as_seen(way / max(length(way), 1e-20));
}

// `way` as the camera names it.
fn as_seen(way: vec3<f32>) -> vec3<f32> {
    return vec3<f32>(dot(way, look.right.xyz), dot(way, look.up.xyz), dot(way, look.forward.xyz));
}

// How far a surface goes across something flat: 0 lies along it, 1 is a floor
// it stands on.
fn across_of(surface: vec4<f32>, way: vec3<f32>) -> f32 {
    return max(length(cross(surface.gba * 2.0 - 1.0, way)), 0.15);
}

// How much is left of something flat that looks `way`, `in_depth` metres off.
// `soft` metres before the surface behind it, it begins to fade. Less than
// nothing is a share of its own size: so many metres of itself, counted from
// the line it is cut along. What lies along a wall is cut nowhere, and stays
// as bright as it is however near the wall.
fn softness(in_depth: f32, pixel: vec2<f32>, soft: f32, way: vec3<f32>) -> f32 {
    if (soft == 0.0) {
        return 1.0;
    }
    let room = seen_depth(pixel) - in_depth;
    if (room <= 0.0) {
        return 0.0;
    }
    let surface = textureLoad(facing_map, vec2<i32>(pixel), 0);
    let off = room * surface.r * surface.r;
    if (soft > 0.0) {
        return saturate(off / soft);
    }
    return smoothstep(0.0, 1.0, off / (across_of(surface, way) * -soft));
}

// What turns to the camera, a glow, a puff or a beam, stands for something
// round (docs/EFFECTS.md -> "Lit smoke"): a ball of `ball.w` metres round
// `ball.xyz`, or round the place of an axis that is nearest. How much of it is
// before what one sees at a pixel, `seen` metres off, whose place on the
// picture's own plane is `place`: from nothing where the ball begins there to
// all of it at its middle. So nothing lies over what is outside the ball, and
// what stands behind its middle changes nothing.
fn ball_before(seen: f32, place: vec3<f32>, ball: vec4<f32>) -> f32 {
    let sees = look.eye.w > 0.5;
    let start = select(place.z, length(place), sees);
    let ahead = select(vec3<f32>(0.0, 0.0, 1.0), place / max(start, 1e-6), sees);
    let to_middle = ball.xyz - place;
    let along = dot(to_middle, ahead);
    let beside = to_middle - ahead * along;
    // (A picture has corners, and a ball has none: there it is as good as flat.)
    let half = sqrt(max(ball.w * ball.w - dot(beside, beside), 0.02 * ball.w * ball.w));
    let left = saturate(1.0 + (seen - (start + along) * ahead.z) / max(half * ahead.z, 1e-6));
    // Halfway between a straight line, which looks steep where it is dark, and
    // `smoothstep`, which is steep where a glow is at its brightest.
    return left * (0.5 + left * (1.5 - left));
}

// How much of the middle of something round one sees, 0 to 1: a few looks at
// places within a third of it. Behind a wall there is no ball to see before
// that wall. What the middle lies on or is just in, as that of a flash where a
// bullet hit is, does not hide it.
fn middle_seen(middle: vec3<f32>, right: vec3<f32>, up: vec3<f32>, soft: f32) -> f32 {
    let sees = look.eye.w > 0.5;
    let large = max(length(right), length(up)) / (look.right.w * select(1.0, max(middle.z, 1e-4), sees));
    let looks = select(select(1u, 5u, large > 4.0), 16u, large > 24.0);
    var sum = 0.0;
    for (var index = 0u; index < looks; index = index + 1u) {
        // Places in a circle, as a sunflower has its seeds.
        let turn = f32(index) * 2.3999632;
        let out = select(0.0, sqrt((f32(index) + 0.5) / f32(looks)) / 3.0, looks > 1u);
        let spot = middle + right * (cos(turn) * out) + up * (sin(turn) * out);
        if (spot.z <= look.reach.z) {
            sum = sum + 1.0;
            continue;
        }
        // (What stands at the picture's edge goes on past it, for all one knows.)
        let on = clamp(spot.xy / (look.reach.xy * select(1.0, spot.z, sees)), vec2<f32>(-0.999), vec2<f32>(0.999));
        let pixel = (on * vec2<f32>(0.5, -0.5) + 0.5) * vec2<f32>(textureDimensions(depth_map));
        let seen = seen_depth(pixel);
        if (!(seen < spot.z)) {
            sum = sum + 1.0;
            continue;
        }
        let from_there = middle - vec3<f32>(on * look.reach.xy * select(1.0, seen, sees), seen);
        let slack = min(-soft, 0.1) + 0.02 * length(from_there);
        let side = dot(from_there, normalize(textureLoad(facing_map, vec2<i32>(pixel), 0).gba * 2.0 - 1.0));
        sum = sum + smoothstep(-slack, -0.25 * slack, side);
    }
    return sum / f32(looks);
}

// How much is left of a pixel of something flat (`softness`), or of the ball
// round `ball`, drawn out by `long` to either side, as far as its middle is
// seen (`share`).
fn left_of(in_depth: f32, pixel: vec2<f32>, soft: f32, way: vec3<f32>, aside: vec2<f32>, ball: vec4<f32>, long: vec3<f32>, share: f32) -> f32 {
    if (share <= 0.0) {
        return softness(in_depth, pixel, soft, way);
    }
    let seen = seen_depth(pixel);
    // Most of the smoke in the open: what it is before is farther behind it
    // than the ball reaches, and nothing has to be worked out.
    if (share >= 1.0 && seen > in_depth + ball.w) {
        return 1.0;
    }
    let place = vec3<f32>(aside, in_depth);
    let out = dot(place - ball.xyz, long) / max(dot(long, long), 1e-12);
    let round = ball_before(seen, place, vec4<f32>(ball.xyz + long * clamp(out, -1.0, 1.0), ball.w));
    if (share >= 1.0) {
        return round;
    }
    return mix(softness(in_depth, pixel, soft, way), round, share);
}

// How near a corner of what stands for a ball says it is, `depth` metres off
// and `radius` large: as near as that ball comes, for each pixel sees for itself
// what is before it. The card runs straight from corner to corner, and what it
// says between them is never too far as long as the ball comes to none of them
// nearer than the camera sees. Where it does, or a corner is behind the camera
// (`nearest` is the nearest one's depth), all of the card is as near as can be.
fn let_by(clip: vec4<f32>, depth: f32, radius: f32, nearest: f32) -> vec4<f32> {
    let front = look.reach.z * 1.001;
    let near = select(front, depth - radius, nearest - radius > front);
    let written = select(near * look.size.z + look.size.w, look.size.z + look.size.w / near, look.eye.w > 0.5);
    return vec4<f32>(clip.xy, written * clip.w, clip.w);
}
