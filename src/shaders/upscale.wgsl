// The scene's picture, made the size of the screen (docs/RENDERING.md ->
// "Render scale"; gpu/upscaler.zig). Two ways, one full-screen pass each:
//
//   fs_enlarge   a smaller picture: each shown pixel from the twelve drawn
//                ones around it, weighed along the edge that runs through them
//   fs_reduce    a larger picture: each shown pixel the average of the drawn
//                ones under it
//
// The enlarging filter is steering kernel regression (Takeda, Farsiu and
// Milanfar, "Kernel Regression for Image Processing and Reconstruction", 2007)
// with Keys' cubic (1981) across the edge: the gradients of the four nearest
// pixels say which way an edge runs, the kernel follows it, and the answer
// stays between those four, so nothing rings.
//
// Light has no upper end, so one bright pixel would outweigh its neighbours:
// the filters work on `bounded` colours and hand back light.

struct UpscaleUniforms {
    // .xy the drawn picture's size in pixels, .zw the shown one's.
    size: vec4<f32>,
    // .x 1 when the picture holds light, 0 when it holds what a screen shows.
    flags: vec4<f32>,
};

@group(0) @binding(0) var<uniform> up: UpscaleUniforms;
@group(0) @binding(1) var up_picture: texture_2d<f32>;

@vertex
fn vs_upscale(@builtin(vertex_index) index: u32) -> @builtin(position) vec4<f32> {
    let corner = vec2<f32>(f32((index << 1u) & 2u), f32(index & 2u));
    return vec4<f32>(corner * 2.0 - 1.0, 0.0, 1.0);
}

/// Light squeezed into 0..1; what a screen shows is there already.
fn bounded(color: vec3<f32>) -> vec3<f32> {
    // The same sums for both. A branch here would be one for every read of the
    // picture, and the reads would wait for one another.
    let light = clamp(color, vec3<f32>(0.0), vec3<f32>(65504.0));
    return light / (1.0 + max(max(light.r, light.g), light.b) * up.flags.x);
}

/// `bounded`, undone.
fn unbounded(color: vec3<f32>) -> vec3<f32> {
    if (up.flags.x < 0.5) {
        return color;
    }
    return color / max(1.0 - max(max(color.r, color.g), color.b), 1.0 / 65504.0);
}

/// How bright a `bounded` colour looks.
fn brightness(color: vec3<f32>) -> f32 {
    let luma = dot(color, vec3<f32>(0.2126, 0.7152, 0.0722));
    return select(luma, sqrt(luma), up.flags.x > 0.5);
}

fn drawn_at(at: vec2<i32>) -> vec3<f32> {
    return bounded(textureLoad(up_picture, clamp(at, vec2<i32>(0), vec2<i32>(up.size.xy) - 1), 0).rgb);
}

/// Keys' cubic: 1 at 0, 0 at every other whole step, and 0 from 2 on.
fn cubic(x: f32) -> f32 {
    let away = abs(x);
    let near = 1.0 + away * away * (1.5 * away - 2.5);
    let far = 2.0 + away * (away * (2.5 - 0.5 * away) - 4.0);
    return select(select(0.0, far, away < 2.0), near, away < 1.0);
}

/// Which way the picture changes, and how surely.
struct Edge {
    // Unit, across the edge.
    across: vec2<f32>,
    // 0 where it changes every way or none, 1 on a straight edge.
    straight: f32,
};

/// The weight of a pixel `offset` away.
fn weight_of(edge: Edge, offset: vec2<f32>) -> f32 {
    let across = dot(offset, edge.across);
    let along = dot(offset, vec2<f32>(-edge.across.y, edge.across.x));
    let any_way = cubic(length(offset));
    let followed = cubic(across) * max(1.0 - abs(along) * 0.5, 0.0);
    return mix(any_way, followed, edge.straight);
}

@fragment
fn fs_enlarge(@builtin(position) position: vec4<f32>) -> @location(0) vec4<f32> {
    let at = position.xy * up.size.xy / up.size.zw - 0.5;
    let corner = floor(at);
    let part = at - corner;
    let base = vec2<i32>(corner);
    // The four nearest and the eight beside them (the far corners weigh nothing).
    let n0 = drawn_at(base + vec2<i32>(0, -1));
    let n1 = drawn_at(base + vec2<i32>(1, -1));
    let w0 = drawn_at(base + vec2<i32>(-1, 0));
    let c00 = drawn_at(base);
    let c10 = drawn_at(base + vec2<i32>(1, 0));
    let e0 = drawn_at(base + vec2<i32>(2, 0));
    let w1 = drawn_at(base + vec2<i32>(-1, 1));
    let c01 = drawn_at(base + vec2<i32>(0, 1));
    let c11 = drawn_at(base + vec2<i32>(1, 1));
    let e1 = drawn_at(base + vec2<i32>(2, 1));
    let s0 = drawn_at(base + vec2<i32>(0, 2));
    let s1 = drawn_at(base + vec2<i32>(1, 2));

    // The gradients at the four nearest, as one tensor: which way they agree on.
    let l00 = brightness(c00);
    let l10 = brightness(c10);
    let l01 = brightness(c01);
    let l11 = brightness(c11);
    let g00 = vec2<f32>(l10 - brightness(w0), l01 - brightness(n0));
    let g10 = vec2<f32>(brightness(e0) - l00, l11 - brightness(n1));
    let g01 = vec2<f32>(l11 - brightness(w1), brightness(s0) - l00);
    let g11 = vec2<f32>(brightness(e1) - l01, brightness(s1) - l10);
    let share = vec4<f32>((1.0 - part.x) * (1.0 - part.y), part.x * (1.0 - part.y), (1.0 - part.x) * part.y, part.x * part.y);
    let xx = dot(share, vec4<f32>(g00.x * g00.x, g10.x * g10.x, g01.x * g01.x, g11.x * g11.x));
    let yy = dot(share, vec4<f32>(g00.y * g00.y, g10.y * g10.y, g01.y * g01.y, g11.y * g11.y));
    let xy = dot(share, vec4<f32>(g00.x * g00.y, g10.x * g10.y, g01.x * g01.y, g11.x * g11.y));
    let spread = sqrt((xx - yy) * (xx - yy) + 4.0 * xy * xy);
    var edge: Edge;
    let lean = vec2<f32>(xx - yy + spread, 2.0 * xy);
    let size = dot(lean, lean);
    edge.across = select(vec2<f32>(0.0, 1.0), lean * inverseSqrt(max(size, 1.0e-20)), size > 1.0e-12);
    // Under a step of about 3/255 it is noise that leans, not an edge.
    edge.straight = spread / (xx + yy + 1.0e-6) * smoothstep(1.0e-4, 1.0e-3, xx + yy);

    var sum = vec4<f32>(0.0);
    sum = sum + vec4<f32>(n0, 1.0) * weight_of(edge, vec2<f32>(0.0, -1.0) - part);
    sum = sum + vec4<f32>(n1, 1.0) * weight_of(edge, vec2<f32>(1.0, -1.0) - part);
    sum = sum + vec4<f32>(w0, 1.0) * weight_of(edge, vec2<f32>(-1.0, 0.0) - part);
    sum = sum + vec4<f32>(c00, 1.0) * weight_of(edge, -part);
    sum = sum + vec4<f32>(c10, 1.0) * weight_of(edge, vec2<f32>(1.0, 0.0) - part);
    sum = sum + vec4<f32>(e0, 1.0) * weight_of(edge, vec2<f32>(2.0, 0.0) - part);
    sum = sum + vec4<f32>(w1, 1.0) * weight_of(edge, vec2<f32>(-1.0, 1.0) - part);
    sum = sum + vec4<f32>(c01, 1.0) * weight_of(edge, vec2<f32>(0.0, 1.0) - part);
    sum = sum + vec4<f32>(c11, 1.0) * weight_of(edge, vec2<f32>(1.0, 1.0) - part);
    sum = sum + vec4<f32>(e1, 1.0) * weight_of(edge, vec2<f32>(2.0, 1.0) - part);
    sum = sum + vec4<f32>(s0, 1.0) * weight_of(edge, vec2<f32>(0.0, 2.0) - part);
    sum = sum + vec4<f32>(s1, 1.0) * weight_of(edge, vec2<f32>(1.0, 2.0) - part);
    let least = min(min(c00, c10), min(c01, c11));
    let most = max(max(c00, c10), max(c01, c11));
    return vec4<f32>(unbounded(clamp(sum.rgb / max(sum.a, 0.05), least, most)), 1.0);
}

@fragment
fn fs_reduce(@builtin(position) position: vec4<f32>) -> @location(0) vec4<f32> {
    // The shown pixel's square on the drawn picture, and how much of each
    // drawn pixel lies in it.
    let stride = up.size.xy / up.size.zw;
    let low = (position.xy - 0.5) * stride;
    let high = low + stride;
    let first = vec2<i32>(floor(low));
    let last = min(vec2<i32>(ceil(high)) - 1, first + 3);
    var sum = vec4<f32>(0.0);
    for (var y = first.y; y <= last.y; y = y + 1) {
        for (var x = first.x; x <= last.x; x = x + 1) {
            let texel = vec2<f32>(f32(x), f32(y));
            let covered = max(min(texel + 1.0, high) - max(texel, low), vec2<f32>(0.0));
            sum = sum + vec4<f32>(drawn_at(vec2<i32>(x, y)), 1.0) * covered.x * covered.y;
        }
    }
    return vec4<f32>(unbounded(sum.rgb / max(sum.a, 1.0e-4)), 1.0);
}
