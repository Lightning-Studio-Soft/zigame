// The screen-space effects between the scene and the composite
// (docs/RENDERING.md -> "Screen-space effects", `gpu/post_effects.zig`):
// ambient occlusion, temporal anti-aliasing, motion blur and depth of field,
// from the depth buffer and the motion vectors. Every pass is one full-screen
// triangle over the HDR (linear, un-tone-mapped) image, reading the main
// pass's depth with textureLoad; `fx` holds every pass's numbers for the
// frame, written once.

struct FxVsOut {
    @builtin(position) clip_position: vec4<f32>,
    @location(0) uv: vec2<f32>,
};

@vertex
fn vs_fx(@builtin(vertex_index) vertex_index: u32) -> FxVsOut {
    let x = f32((vertex_index << 1u) & 2u);
    let y = f32(vertex_index & 2u);
    var out: FxVsOut;
    out.clip_position = vec4<f32>(x * 2.0 - 1.0, 1.0 - y * 2.0, 0.0, 1.0);
    out.uv = vec2<f32>(x, y);
    return out;
}

struct EffectsUniforms {
    // Clip to view space (the camera's projection, inverted).
    inv_proj: mat4x4<f32>,
    // View to clip space.
    proj: mat4x4<f32>,
    // This frame's clip space to the previous frame's, for a point that did
    // not move (camera motion only).
    reproject: mat4x4<f32>,
    // .xy 1/width, 1/height; .zw width, height.
    texel: vec4<f32>,
    // .x strength, .y radius (metres), .z bias (metres).
    ssao: vec4<f32>,
    // .x largest blur radius (pixels), .y focus distance, .z focus range (metres).
    dof: vec4<f32>,
    // .x shutter (motion blur), .y TAA's current-frame weight, .zw the frame's
    // jitter in uv.
    motion: vec4<f32>,
    // .x 1 when the TAA history is valid, .y 1 when motion vectors are bound,
    // .z the frame index, .w 1 when the layers' change is bound.
    flags: vec4<f32>,
    // Edge lines: .x strength, .y thickness (pixels), .z the relative depth
    // step that is an edge, .w the normal cosine under which neighbours are one.
    edges: vec4<f32>,
    // .rgb the edge lines' colour.
    edge_color: vec4<f32>,
    // .x the Kuwahara radius in pixels.
    paint: vec4<f32>,
    // God rays: .xy the sun in uv, .z strength, .w decay per sample.
    sun: vec4<f32>,
    // .rgb the sun's colour x intensity, .w 1 when it is in front of the camera.
    sun_color: vec4<f32>,
    // .xy the depth's pixels in one of the picture's (motion blur alone reads
    // the depth and the motion under a larger picture).
    under: vec4<f32>,
};

@group(0) @binding(0) var<uniform> fx: EffectsUniforms;
@group(0) @binding(1) var fx_source: texture_2d<f32>;
@group(0) @binding(2) var fx_depth: texture_depth_2d;
@group(0) @binding(3) var fx_aux: texture_2d<f32>;
@group(0) @binding(4) var fx_exact: texture_2d<f32>;
@group(0) @binding(5) var fx_sampler: sampler;
// Where a layer without a surface changed, in .g (`layer_change.wgsl`).
@group(0) @binding(6) var fx_layers: texture_2d<f32>;

fn fx_pixel(position: vec4<f32>) -> vec2<i32> {
    return vec2<i32>(position.xy);
}

fn fx_clamp_pixel(pixel: vec2<i32>) -> vec2<i32> {
    return clamp(pixel, vec2<i32>(0), vec2<i32>(fx.texel.zw) - 1);
}

/// The view-space position the depth buffer holds at `pixel` (right-handed:
/// the camera looks down -z).
fn fx_view_position(pixel: vec2<i32>) -> vec3<f32> {
    let depth = textureLoad(fx_depth, fx_clamp_pixel(pixel), 0);
    let uv = (vec2<f32>(pixel) + 0.5) * fx.texel.xy;
    let clip = vec4<f32>(uv.x * 2.0 - 1.0, 1.0 - uv.y * 2.0, depth, 1.0);
    let view = fx.inv_proj * clip;
    return view.xyz / view.w;
}

/// Distance in front of the camera the depth buffer holds at `pixel`.
fn fx_linear_depth(pixel: vec2<i32>) -> f32 {
    return -fx_view_position(pixel).z;
}

/// Interleaved gradient noise: a well-spread value in [0, 1) per pixel.
fn fx_noise(pixel: vec2<i32>) -> f32 {
    let p = vec2<f32>(pixel);
    return fract(52.9829189 * fract(dot(p, vec2<f32>(0.06711056, 0.00583715))));
}

// ─── SSAO ──────────────────────────────────────────────────────────────────

const SSAO_SAMPLES: u32 = 16u;
// `PostProcess.ssao` = 1 raises the open fraction to this power.
const SSAO_POWER: f32 = 2.5;
// The largest number a half float holds.
const SSAO_FARTHEST: f32 = 65504.0;

/// The distance from the camera of one of every four pixels, the even rows'
/// even columns. The samples below land all over a circle of the picture, and
/// a quarter of its depth stays in the GPU's cache where the whole does not.
@fragment
fn fs_distances(in: FxVsOut) -> @location(0) vec4<f32> {
    return vec4<f32>(fx_linear_depth(fx_pixel(in.clip_position) * 2), 0.0, 0.0, 0.0);
}

/// The surface normal at `pixel`, from the depth buffer: the view-space
/// neighbours on each axis, taking the nearer-in-depth side so a silhouette
/// does not bend the normal of the surface behind it.
fn fx_view_normal(pixel: vec2<i32>, center: vec3<f32>) -> vec3<f32> {
    let left = fx_view_position(pixel + vec2<i32>(-1, 0));
    let right = fx_view_position(pixel + vec2<i32>(1, 0));
    let up = fx_view_position(pixel + vec2<i32>(0, -1));
    let down = fx_view_position(pixel + vec2<i32>(0, 1));
    var along_x = right - center;
    if (abs(left.z - center.z) < abs(right.z - center.z)) {
        along_x = center - left;
    }
    var along_y = center - up;
    if (abs(down.z - center.z) < abs(up.z - center.z)) {
        along_y = down - center;
    }
    // Screen y grows downward: x cross (-y) faces the camera.
    return normalize(cross(along_x, -along_y));
}

/// How much of the occlusion `center` keeps: none where its radius is under two
/// texels of the half-size distances, or where one step of the depth buffer is
/// more than the bias. Past either the samples measure the buffer's steps, not
/// the surface, and a hill kilometres away fills with specks and lines.
fn ssao_reach(center: vec3<f32>, depth: f32, pixel: vec2<i32>) -> f32 {
    // 1 for an orthographic camera, which draws a radius as large at any distance.
    let away = (fx.proj * vec4<f32>(center, 1.0)).w;
    let texels = fx.ssao.y * fx.proj[1][1] * fx.texel.w * 0.25 / max(away, 1e-4);
    let uv = (vec2<f32>(pixel) + 0.5) * fx.texel.xy;
    // Two steps of a 32-bit float just under one, where nearly all distances are.
    let nearer = fx.inv_proj * vec4<f32>(uv.x * 2.0 - 1.0, 1.0 - uv.y * 2.0, depth - 1.2e-7, 1.0);
    let step_size = abs(nearer.z / nearer.w - center.z);
    return smoothstep(2.0, 4.0, texels) * (1.0 - smoothstep(0.25, 1.0, step_size / fx.ssao.z));
}

/// Ambient occlusion at the same one of every four pixels: 1 open, 0 hidden,
/// and the pixel's distance, for `fs_ssao_apply` to know it by. 16
/// samples in the hemisphere around the depth-rebuilt normal, turned per pixel
/// by interleaved gradient noise; a sample counts where the depth buffer's
/// surface lies in front of it, faded out when that surface is further than
/// the radius (a wall far behind an edge hides nothing).
@fragment
fn fs_ssao(in: FxVsOut) -> @location(0) vec4<f32> {
    let texel = fx_pixel(in.clip_position);
    let pixel = texel * 2;
    let depth = textureLoad(fx_depth, pixel, 0);
    if (depth >= 1.0) {
        return vec4<f32>(1.0, SSAO_FARTHEST, 0.0, 0.0);
    }
    let center = fx_view_position(pixel);
    let reach = ssao_reach(center, depth, pixel);
    if (reach <= 0.0) {
        return vec4<f32>(1.0, min(-center.z, SSAO_FARTHEST), 0.0, 0.0);
    }
    let normal = fx_view_normal(pixel, center);
    // A tangent frame around the normal, turned by the pixel's noise.
    let angle = fx_noise(texel) * 6.2831853;
    var helper = vec3<f32>(0.0, 1.0, 0.0);
    if (abs(normal.y) > 0.9) {
        helper = vec3<f32>(1.0, 0.0, 0.0);
    }
    let tangent0 = normalize(cross(helper, normal));
    let bitangent0 = cross(normal, tangent0);
    let tangent = tangent0 * cos(angle) + bitangent0 * sin(angle);
    let bitangent = cross(normal, tangent);
    let radius = fx.ssao.y;
    let bias = fx.ssao.z;
    var occlusion: f32 = 0.0;
    for (var i: u32 = 0u; i < SSAO_SAMPLES; i = i + 1u) {
        // A Fibonacci spiral over the hemisphere, denser near the centre.
        let t = (f32(i) + 0.5) / f32(SSAO_SAMPLES);
        let phi = f32(i) * 2.39996323;
        let lift = sqrt(1.0 - t);
        let spread = sqrt(t);
        let scale = mix(0.15, 1.0, t * t);
        let offset = (tangent * (cos(phi) * spread) + bitangent * (sin(phi) * spread) + normal * lift) * (radius * scale);
        let sample_point = center + offset;
        let projected = fx.proj * vec4<f32>(sample_point, 1.0);
        let ndc = projected.xy / projected.w;
        let uv = vec2<f32>(ndc.x * 0.5 + 0.5, 0.5 - ndc.y * 0.5);
        if (uv.x < 0.0 || uv.x >= 1.0 || uv.y < 0.0 || uv.y >= 1.0) {
            continue;
        }
        let scene_z = -textureLoad(fx_exact, vec2<i32>(uv * fx.texel.zw * 0.5), 0).r;
        let in_front = select(0.0, 1.0, scene_z >= sample_point.z + bias);
        let near_enough = smoothstep(0.0, 1.0, radius / max(abs(center.z - scene_z), 1e-4));
        occlusion = occlusion + in_front * near_enough;
    }
    // Strength is an exponent, as most engines' "intensity": 0 leaves the
    // surface alone, 1 deepens a crease that is 10 % hidden to 23 % darker.
    let open = 1.0 - reach * occlusion / f32(SSAO_SAMPLES);
    return vec4<f32>(pow(open, SSAO_POWER * fx.ssao.x), min(-center.z, SSAO_FARTHEST), 0.0, 0.0);
}

/// Two by two texels of the half-size occlusion, (x, y) to (x + 1, y + 1) for
/// `corner` = (x, y) + 1: each one's share times its occlusion, and its share.
/// Its share is the column's times the row's, and far smaller the more its
/// distance differs from `distance`: none at 10 %, so the darkening does not
/// spill across a silhouette, and a half at 0.3 %, so that where a cube stands
/// on a floor the floor's pixels take the floor's.
fn ssao_block(corner: vec2<f32>, columns: vec2<f32>, rows: vec2<f32>, distance: f32) -> vec2<f32> {
    let uv = corner / vec2<f32>(textureDimensions(fx_aux));
    // A gather goes round: (x, y + 1), (x + 1, y + 1), (x + 1, y), (x, y).
    let open = textureGather(0, fx_aux, fx_sampler, uv);
    let off = abs(textureGather(1, fx_aux, fx_sampler, uv) - distance) / distance;
    let alike = step(off, vec4<f32>(0.1)) / (1.0 + off * 300.0);
    let share = columns.xyyx * rows.yyxx * alike;
    return vec2<f32>(dot(share, open), dot(share, vec4<f32>(1.0)));
}

/// The occlusion at this pixel, from the half-size texels around it, multiplied
/// into the scene. The window is three texels wide and slides with the pixel, so
/// neither the noise of each texel nor the texels themselves show.
@fragment
fn fs_ssao_apply(in: FxVsOut) -> @location(0) vec4<f32> {
    let pixel = fx_pixel(in.clip_position);
    let color = textureLoad(fx_source, pixel, 0);
    let distance = min(fx_linear_depth(pixel), SSAO_FARTHEST);
    // Texel h was taken at pixel 2h: an odd pixel is halfway to the next one.
    let texel = vec2<f32>(pixel / 2);
    let between = vec2<f32>(pixel % 2) * 0.5;
    let first = 1.0 - between;
    let sum = ssao_block(texel, vec2<f32>(first.x, 1.0), vec2<f32>(first.y, 1.0), distance)
        + ssao_block(texel + vec2<f32>(2.0, 0.0), vec2<f32>(1.0, between.x), vec2<f32>(first.y, 1.0), distance)
        + ssao_block(texel + vec2<f32>(0.0, 2.0), vec2<f32>(first.x, 1.0), vec2<f32>(1.0, between.y), distance)
        + ssao_block(texel + vec2<f32>(2.0, 2.0), vec2<f32>(1.0, between.x), vec2<f32>(1.0, between.y), distance);
    // Nothing around it at its distance (a wire against the sky): left alone.
    let open = select(1.0, sum.x / sum.y, sum.y > 0.0);
    return vec4<f32>(color.rgb * open, color.a);
}

// ─── Depth of field ───────────────────────────────────────────────────────

const DOF_TAPS: u32 = 32u;

/// How many pixels of blur radius a point `distance` metres away gets: none
/// inside the sharp band (`focus_range` deep around `focus_distance`), growing
/// to the full radius over another `focus_range` either side.
fn dof_radius(distance: f32) -> f32 {
    let gap = abs(distance - fx.dof.y) - fx.dof.z * 0.5;
    return clamp(gap / max(fx.dof.z, 1e-3), 0.0, 1.0) * fx.dof.x;
}

/// Four pixels as one: their colours, each counted by how blurred it is, and
/// the widest of their blurs. A pixel in focus gives a blurred one nothing.
@fragment
fn fs_dof_half(in: FxVsOut) -> @location(0) vec4<f32> {
    let first = fx_pixel(in.clip_position) * 2;
    var total = vec4<f32>(0.0);
    var widest: f32 = 0.0;
    for (var i: i32 = 0; i < 4; i = i + 1) {
        let pixel = fx_clamp_pixel(first + vec2<i32>(i & 1, i >> 1u));
        let radius = dof_radius(fx_linear_depth(pixel));
        total = total + vec4<f32>(textureLoad(fx_source, pixel, 0).rgb, 1.0) * (radius + 1e-3);
        widest = max(widest, radius);
    }
    return vec4<f32>(total.rgb / total.a, widest);
}

/// A gather over a Vogel disk as wide as this texel's own blur, at half size. A
/// tap counts in proportion to how far ITS blur reaches back toward this texel,
/// so something in focus (no blur) never smears into the blurred background
/// around it. The sky (depth 1) is as far as it gets.
@fragment
fn fs_dof(in: FxVsOut) -> @location(0) vec4<f32> {
    let texel = fx_pixel(in.clip_position);
    let last = vec2<i32>(textureDimensions(fx_source)) - 1;
    let center = textureLoad(fx_source, texel, 0);
    // In pixels of the whole picture, two to a texel.
    let radius = center.a;
    if (radius < 0.5) {
        return center;
    }
    var total = vec4<f32>(center.rgb, 1.0);
    for (var i: u32 = 0u; i < DOF_TAPS; i = i + 1u) {
        let distance = sqrt((f32(i) + 0.5) / f32(DOF_TAPS)) * radius;
        let theta = f32(i) * 2.39996323;
        let offset = vec2<f32>(cos(theta), sin(theta)) * distance * 0.5;
        let tap = textureLoad(fx_source, clamp(texel + vec2<i32>(round(offset)), vec2<i32>(0), last), 0);
        total = total + vec4<f32>(tap.rgb, 1.0) * clamp(tap.a - distance + 1.0, 0.0, 1.0);
    }
    return vec4<f32>(total.rgb / total.a, radius);
}

/// The blurred picture over the sharp one: at this pixel, between the four
/// half-size texels around it, those about as blurred as it is. A blur of a
/// pixel or two is finer than those texels, so it fades in from the sharp one.
@fragment
fn fs_dof_apply(in: FxVsOut) -> @location(0) vec4<f32> {
    let pixel = fx_pixel(in.clip_position);
    let center = textureLoad(fx_source, pixel, 0);
    let radius = dof_radius(fx_linear_depth(pixel));
    if (radius < 0.5) {
        return center;
    }
    let last = vec2<i32>(textureDimensions(fx_aux)) - 1;
    let first = (pixel + 1) / 2 - 1;
    // A texel's middle is the corner its four pixels share.
    let between = select(vec2<f32>(0.75), vec2<f32>(0.25), pixel % 2 == vec2<i32>(1));
    var total = vec4<f32>(0.0);
    for (var i: i32 = 0; i < 4; i = i + 1) {
        let corner = vec2<i32>(i & 1, i >> 1u);
        let tap = textureLoad(fx_aux, clamp(first + corner, vec2<i32>(0), last), 0);
        let side = mix(1.0 - between, between, vec2<f32>(corner));
        let share = side.x * side.y * select(0.0, 1.0, tap.a >= 0.5) / (1.0 + abs(tap.a - radius));
        total = total + vec4<f32>(tap.rgb, 1.0) * share;
    }
    // The texel this pixel is in is blurred at least as much, so there is one.
    return vec4<f32>(mix(center.rgb, total.rgb / total.a, clamp((radius - 0.5) / 1.5, 0.0, 1.0)), center.a);
}

// ─── Motion ────────────────────────────────────────────────────────────────

// This pipeline is for a project with a `rendering.resolution` block
// (docs/RENDERING.md -> "Render scale"): its motion vectors are `velocity.wgsl`'s,
// its picture may be larger than its depth, and TAA hears of the layers that
// changed. Off, these passes are 1.0's to the last bit, and an older game's
// picture with them. A constant, because the same sums beside a branch that is
// never taken were rounded another way on some pixels.
override FOLLOWS_ALL: bool = false;

// What the motion vectors hold where nothing moved by itself is further than
// any motion goes (`no_own_motion` in gpu/velocity_pass.zig).
const OWN_MOTION_BELOW: f32 = 8.0;

/// The depth's pixel under one of the picture's.
fn fx_under(pixel: vec2<i32>) -> vec2<i32> {
    if (!FOLLOWS_ALL) {
        return pixel;
    }
    return vec2<i32>((vec2<f32>(pixel) + 0.5) * fx.under.xy);
}

/// Distance in front of the camera of what is under `pixel`.
fn fx_distance_under(pixel: vec2<i32>) -> f32 {
    if (!FOLLOWS_ALL) {
        return fx_linear_depth(pixel);
    }
    let clip = vec4<f32>(0.0, 0.0, textureLoad(fx_depth, fx_under(pixel), 0), 1.0);
    let view = fx.inv_proj * clip;
    return -view.z / view.w;
}

/// How far (in uv) the surface at `pixel` moved on screen since the last
/// frame: its motion vector where it moved by itself, else the camera's own
/// motion, from this pixel's depth reprojected into the last frame's clip
/// space.
fn fx_motion(pixel: vec2<i32>) -> vec2<f32> {
    let under = fx_under(pixel);
    if (fx.flags.y > 0.5) {
        let stored = textureLoad(fx_exact, under, 0);
        let moved_itself = stored.x < OWN_MOTION_BELOW;
        // 1.0's say in .a where a mesh wrote.
        let wrote = stored.a > 0.5;
        if (select(wrote, moved_itself, FOLLOWS_ALL)) {
            return select(stored.xy, read_motion(stored.xy), FOLLOWS_ALL);
        }
    }
    let depth = textureLoad(fx_depth, under, 0);
    let uv = (vec2<f32>(pixel) + 0.5) * fx.texel.xy;
    let clip = vec4<f32>(uv.x * 2.0 - 1.0, 1.0 - uv.y * 2.0, depth, 1.0);
    let previous = fx.reproject * clip;
    let previous_ndc = previous.xy / previous.w;
    return uv - vec2<f32>(previous_ndc.x * 0.5 + 0.5, 0.5 - previous_ndc.y * 0.5);
}

const MOTION_TAPS: f32 = 24.0;
// How many pixels square share one search for the fastest motion near them:
// `motion_block` in gpu/post_effects.zig.
const MOTION_BLOCK: i32 = 8;
// The longest smear, in pixels (a very fast pan would otherwise sample half
// the screen); also how far the neighbourhood search reaches.
const MOTION_MAX_PIXELS: f32 = 48.0;

/// The shutter's share of this pixel's motion, in pixels, capped.
fn fx_motion_pixels(pixel: vec2<i32>) -> vec2<f32> {
    let streak = fx_motion(pixel) * fx.texel.zw * fx.motion.x;
    let length_pixels = length(streak);
    if (length_pixels > MOTION_MAX_PIXELS) {
        return streak * (MOTION_MAX_PIXELS / length_pixels);
    }
    return streak;
}

/// 1 when depth `a` is behind (further than) `b`, fading over a few percent
/// of the distance.
fn fx_behind(a: f32, b: f32) -> f32 {
    return clamp(1.0 - (b - a) / max(0.05 * a, 0.01), 0.0, 1.0);
}

// Speeds under half a pixel count as half a pixel (the paper's floor): a
// still pixel's cone and cylinder must stay finite.
fn fx_cone(distance: f32, speed: f32) -> f32 {
    return clamp(1.0 - distance / max(speed, 0.5), 0.0, 1.0);
}

fn fx_cylinder(distance: f32, speed: f32) -> f32 {
    let floored = max(speed, 0.5);
    return 1.0 - smoothstep(0.95 * floored, 1.05 * floored, distance);
}

/// The motion at the middle of each 8x8 block of pixels.
@fragment
fn fs_motion_blocks(in: FxVsOut) -> @location(0) vec4<f32> {
    let middle = fx_pixel(in.clip_position) * MOTION_BLOCK + MOTION_BLOCK / 2;
    return vec4<f32>(fx_motion_pixels(fx_clamp_pixel(middle)), 0.0, 0.0);
}

/// The fastest motion within 48 px of each block: a 5x5 grid, 24 px apart. Read
/// from the blocks, which the GPU's cache holds: the same grid over the depth
/// and the motion vectors read nearly all of both again for each of its rows.
@fragment
fn fs_motion_fastest(in: FxVsOut) -> @location(0) vec4<f32> {
    let block = fx_pixel(in.clip_position);
    let last = vec2<i32>(textureDimensions(fx_aux)) - 1;
    var fastest = vec2<f32>(0.0);
    for (var y: i32 = -2; y <= 2; y = y + 1) {
        for (var x: i32 = -2; x <= 2; x = x + 1) {
            let there = clamp(block + vec2<i32>(x, y) * (24 / MOTION_BLOCK), vec2<i32>(0), last);
            let streak = textureLoad(fx_aux, there, 0).xy;
            if (dot(streak, streak) > dot(fastest, fastest)) {
                fastest = streak;
            }
        }
    }
    return vec4<f32>(fastest, 0.0, 0.0);
}

/// McGuire et al.'s reconstruction filter ("A Reconstruction Filter for
/// Plausible Motion Blur", 2012): the fastest motion nearby
/// (`fs_motion_fastest`) sets the streak, so the still background around a
/// moving object blurs over it too. Each tap along that streak, one for each
/// pixel of it up to 24, counts where the tap's own motion carries it over
/// this pixel and it is in front, where this pixel's motion carries it over the
/// tap and the tap is behind, or where both blur together.
@fragment
fn fs_motion_blur(in: FxVsOut) -> @location(0) vec4<f32> {
    let pixel = fx_pixel(in.clip_position);
    let center = textureLoad(fx_source, pixel, 0);
    let center_streak = fx_motion_pixels(pixel);
    var dominant = textureLoad(fx_aux, pixel / MOTION_BLOCK, 0).xy;
    if (dot(center_streak, center_streak) > dot(dominant, dominant)) {
        dominant = center_streak;
    }
    let dominant_length = length(dominant);
    if (dominant_length < 0.5) {
        return center;
    }
    let taps = clamp(ceil(dominant_length), 4.0, MOTION_TAPS);
    let center_speed = length(center_streak);
    let center_depth = fx_distance_under(pixel);
    // This pixel counts for as much against few taps as against all of them.
    var weight = taps / MOTION_TAPS / max(center_speed, 0.5);
    var total = center.rgb * weight;
    let jitter = fx_noise(pixel) - 0.5;
    for (var i: f32 = 0.0; i < taps; i = i + 1.0) {
        let t = mix(-1.0, 1.0, (i + 0.5 + jitter) / taps);
        let offset = dominant * (t * 0.5);
        let distance = length(offset);
        let tap = fx_clamp_pixel(pixel + vec2<i32>(round(offset)));
        let tap_speed = length(fx_motion_pixels(tap));
        let tap_depth = fx_distance_under(tap);
        let tap_in_front = fx_behind(center_depth, tap_depth);
        let tap_behind = fx_behind(tap_depth, center_depth);
        let alpha = tap_in_front * fx_cone(distance, tap_speed) + tap_behind * fx_cone(distance, center_speed) + fx_cylinder(distance, tap_speed) * fx_cylinder(distance, center_speed) * 2.0;
        let uv = (vec2<f32>(pixel) + 0.5 + offset) * fx.texel.xy;
        total = total + textureSampleLevel(fx_source, fx_sampler, uv, 0.0).rgb * alpha;
        weight = weight + alpha;
    }
    return vec4<f32>(total / weight, center.a);
}

// ─── TAA ───────────────────────────────────────────────────────────────────

/// Colours are compared and blended with Karis's weighting (`c / (1 + max)`),
/// so one very bright pixel in the history cannot keep a whole neighbourhood
/// alight.
fn taa_compress(color: vec3<f32>) -> vec3<f32> {
    return color / (1.0 + max(color.r, max(color.g, color.b)));
}

fn taa_expand(color: vec3<f32>) -> vec3<f32> {
    return color / max(1.0 - max(color.r, max(color.g, color.b)), 1e-4);
}

/// `coat_past` of `temporal.wgsl`, for the plain smoothing: the past of a pixel of
/// fur, moved by what the patch around it was off by. .w is the least share the
/// new picture must have: all of it where the patch showed something else.
fn coat_past(history: vec3<f32>, pixel: vec2<i32>, previous_uv: vec2<f32>) -> vec4<f32> {
    var now = vec3<f32>(0.0);
    var squares = vec3<f32>(0.0);
    var was = vec3<f32>(0.0);
    var low = vec3<f32>(1e9);
    var high = vec3<f32>(-1e9);
    var way = vec2<f32>(1.0, 0.0);
    for (var i: i32 = 0; i < 16; i = i + 1) {
        let look = round(1.2 * sqrt(f32(i) + 0.5) * way);
        way = vec2<f32>(-0.73737 * way.x - 0.67549 * way.y, 0.67549 * way.x - 0.73737 * way.y);
        let one = taa_compress(textureLoad(fx_source, fx_clamp_pixel(pixel + vec2<i32>(look)), 0).rgb);
        now += one;
        squares += one * one;
        low = min(low, one);
        high = max(high, one);
        was += taa_compress(textureSampleLevel(fx_aux, fx_sampler, previous_uv + look * fx.texel.xy, 0.0).rgb);
    }
    now /= 16.0;
    let wrong = was / 16.0 - now;
    let beyond = max(abs(wrong) - 0.7 * sqrt(max(squares / 16.0 - now * now, vec3<f32>(0.0)) / 16.0), vec3<f32>(0.0));
    let moved = clamp(history - sign(wrong) * max(beyond - 0.004, vec3<f32>(0.0)), low, high);
    return vec4<f32>(moved, smoothstep(0.08, 0.24, max(beyond.r, max(beyond.g, beyond.b))));
}

/// The history reprojected to this pixel along its motion (taken at the
/// nearest-depth pixel of the 3x3, so an edge moves with the object in front),
/// clamped to the colour range of this frame's 3x3 neighbourhood (what the
/// history holds that this frame cannot — a ghost — is cut off), blended with
/// this frame by `fx.motion.y`, or by as much as a layer without a surface (a
/// spark, a sprite, glass) changed there. No history, or a reprojection off
/// screen: this frame as it is.
@fragment
fn fs_taa(in: FxVsOut) -> @location(0) vec4<f32> {
    let pixel = fx_pixel(in.clip_position);
    let current = textureLoad(fx_source, pixel, 0);
    if (fx.flags.x < 0.5) {
        return current;
    }
    var low = vec3<f32>(1e9);
    var high = vec3<f32>(-1e9);
    var nearest_depth: f32 = 2.0;
    var nearest = pixel;
    for (var y: i32 = -1; y <= 1; y = y + 1) {
        for (var x: i32 = -1; x <= 1; x = x + 1) {
            let tap = fx_clamp_pixel(pixel + vec2<i32>(x, y));
            let color = taa_compress(textureLoad(fx_source, tap, 0).rgb);
            low = min(low, color);
            high = max(high, color);
            let depth = textureLoad(fx_depth, tap, 0);
            if (depth < nearest_depth) {
                nearest_depth = depth;
                nearest = tap;
            }
        }
    }
    let uv = (vec2<f32>(pixel) + 0.5) * fx.texel.xy;
    let previous_uv = uv - fx_motion(nearest);
    if (previous_uv.x < 0.0 || previous_uv.x > 1.0 || previous_uv.y < 0.0 || previous_uv.y > 1.0) {
        return current;
    }
    if (FOLLOWS_ALL && fx.flags.y > 0.5) {
        // A sprite shows another part of its picture (`as_kept` of `velocity.wgsl`).
        if ((pack2x16float(textureLoad(fx_exact, fx_under(pixel), 0).xy) & 1u) == 1u) {
            return current;
        }
    }
    // A missed shell sample is another observation of the same fringe.
    // Keep following the front hair, unless something is in front of it.
    let fur = FOLLOWS_ALL && fx.flags.y > 0.5 && is_fur(textureLoad(fx_exact, fx_under(nearest), 0).xy);
    let slack = select(vec3<f32>(0.0), vec3<f32>(0.12), fur);
    var history = clamp(taa_compress(textureSampleLevel(fx_aux, fx_sampler, previous_uv, 0.0).rgb), low - slack, high + slack);
    var share = fx.motion.y;
    if (fur) {
        let right = coat_past(history, pixel, previous_uv);
        history = right.xyz;
        share = max(share, right.w);
    }
    if (FOLLOWS_ALL && fx.flags.w > 0.5) {
        share = max(share, min(textureSampleLevel(fx_layers, fx_sampler, uv, 0.0).g, 1.0));
    }
    if (!fur && FOLLOWS_ALL && fx.flags.y > 0.5 && textureLoad(fx_exact, fx_under(nearest), 0).x < OWN_MOTION_BELOW) {
        // Behind the edge of what moves by itself the past is that of what was
        // beside it before: a pale rim around a leg that crosses the ground's own
        // shadow. A little of it is enough to smooth the edge. A sprite leaves no
        // depth, and is in front of nothing here.
        let apart = length((fx_motion(nearest) - fx_motion(pixel)) / fx.texel.xy);
        let behind = step(fx_linear_depth(nearest), 0.98 * fx_linear_depth(pixel));
        share = max(share, 0.7 * behind * smoothstep(0.25, 1.0, apart));
    }
    let blended = mix(history, taa_compress(current.rgb), share);
    return vec4<f32>(taa_expand(blended), current.a);
}

// ─── The stylized passes (docs/RENDERING.md -> "Stylized post") ────────────

/// Edge lines: a line of `edge_color` wherever the depth jumps by more than a
/// share of itself, or the depth-rebuilt normals of two neighbours disagree —
/// every silhouette and crease at once, without an `Outline` per mesh. The
/// sky is as far as it gets, so a silhouette against it is an edge too.
@fragment
fn fs_edges(in: FxVsOut) -> @location(0) vec4<f32> {
    let pixel = fx_pixel(in.clip_position);
    let color = textureLoad(fx_source, pixel, 0);
    let step_px = max(i32(round(fx.edges.y)), 1);
    let center = fx_view_position(pixel);
    let depth = -center.z;
    let normal = fx_view_normal(pixel, center);
    var depth_edge: f32 = 0.0;
    var normal_edge: f32 = 0.0;
    var offsets = array<vec2<i32>, 4>(vec2<i32>(step_px, 0), vec2<i32>(-step_px, 0), vec2<i32>(0, step_px), vec2<i32>(0, -step_px));
    for (var i: u32 = 0u; i < 4u; i = i + 1u) {
        let tap = fx_clamp_pixel(pixel + offsets[i]);
        let tap_position = fx_view_position(tap);
        let tap_depth = -tap_position.z;
        // Relative to the nearer of the two, so a far wall behind a near
        // edge counts once, not by its own great depth.
        let nearer = max(min(depth, tap_depth), 1e-3);
        depth_edge = max(depth_edge, abs(tap_depth - depth) / nearer);
        let tap_normal = fx_view_normal(tap, tap_position);
        normal_edge = max(normal_edge, 1.0 - dot(normal, tap_normal));
    }
    let depth_line = smoothstep(fx.edges.z, fx.edges.z * 2.0, depth_edge);
    let normal_line = smoothstep(1.0 - fx.edges.w, (1.0 - fx.edges.w) * 1.5, normal_edge);
    let line = max(depth_line, normal_line) * fx.edges.x;
    return vec4<f32>(mix(color.rgb, fx.edge_color.rgb, line), color.a);
}

// Painterly: the Kuwahara filter. Four square windows meet at each pixel (one
// per quadrant, `radius` wide); the pixel takes the mean of the window with the
// least variance, so an edge between two flat regions stays an edge while the
// regions themselves flatten into brush strokes.
//
// Every pixel's four windows are windows of other pixels too, and a window is
// its rows put together. So each row's mean and spread are worked out once
// (`fs_paint_rows`), each window's from its rows (`fs_paint_windows`), and the
// pixel reads the four it needs (`fs_paint`): 23 texels at radius 8 instead of
// 324 (docs/RENDERING.md -> "Stylized post").

/// Windows start up to this far left of and above the picture (the largest
/// radius), so the two tables are that much larger than it.
const PAINT_MARGIN: i32 = 8;

fn paint_radius() -> i32 {
    return clamp(i32(round(fx.paint.x)), 0, PAINT_MARGIN);
}

/// A row or a window: its mean colour and how far its texels stray from it
/// (the standard deviation, which half floats hold over a far wider range than
/// the variance).
struct PaintTexels {
    mean: vec3<f32>,
    variance: f32,
}

fn paint_texels(texels: vec4<f32>) -> PaintTexels {
    return PaintTexels(texels.rgb, texels.a * texels.a);
}

/// The `radius + 1` texels from here rightwards, past the picture's edge its
/// last one again.
@fragment
fn fs_paint_rows(in: FxVsOut) -> @location(0) vec4<f32> {
    let radius = paint_radius();
    let start = fx_pixel(in.clip_position) - vec2<i32>(PAINT_MARGIN, 0);
    let last = i32(fx.texel.z) - 1;
    let first = textureLoad(fx_source, vec2<i32>(clamp(start.x, 0, last), start.y), 0).rgb;
    var sum = first;
    var squares = dot(first, first);
    // Written out: a loop's own count costs as much as the read in it.
    if (radius >= 1) {
        let texel = textureLoad(fx_source, vec2<i32>(clamp(start.x + 1, 0, last), start.y), 0).rgb;
        sum = sum + texel;
        squares = squares + dot(texel, texel);
    }
    if (radius >= 2) {
        let texel = textureLoad(fx_source, vec2<i32>(clamp(start.x + 2, 0, last), start.y), 0).rgb;
        sum = sum + texel;
        squares = squares + dot(texel, texel);
    }
    if (radius >= 3) {
        let texel = textureLoad(fx_source, vec2<i32>(clamp(start.x + 3, 0, last), start.y), 0).rgb;
        sum = sum + texel;
        squares = squares + dot(texel, texel);
    }
    if (radius >= 4) {
        let texel = textureLoad(fx_source, vec2<i32>(clamp(start.x + 4, 0, last), start.y), 0).rgb;
        sum = sum + texel;
        squares = squares + dot(texel, texel);
    }
    if (radius >= 5) {
        let texel = textureLoad(fx_source, vec2<i32>(clamp(start.x + 5, 0, last), start.y), 0).rgb;
        sum = sum + texel;
        squares = squares + dot(texel, texel);
    }
    if (radius >= 6) {
        let texel = textureLoad(fx_source, vec2<i32>(clamp(start.x + 6, 0, last), start.y), 0).rgb;
        sum = sum + texel;
        squares = squares + dot(texel, texel);
    }
    if (radius >= 7) {
        let texel = textureLoad(fx_source, vec2<i32>(clamp(start.x + 7, 0, last), start.y), 0).rgb;
        sum = sum + texel;
        squares = squares + dot(texel, texel);
    }
    if (radius >= 8) {
        let texel = textureLoad(fx_source, vec2<i32>(clamp(start.x + 8, 0, last), start.y), 0).rgb;
        sum = sum + texel;
        squares = squares + dot(texel, texel);
    }
    let count = f32(radius + 1);
    let mean = sum / count;
    return vec4<f32>(mean, sqrt(max(squares / count - dot(mean, mean), 0.0)));
}

/// The `radius + 1` rows from here downwards: a window's variance is its rows'
/// own and how far the rows stray from each other.
@fragment
fn fs_paint_windows(in: FxVsOut) -> @location(0) vec4<f32> {
    let radius = paint_radius();
    let start = fx_pixel(in.clip_position) - vec2<i32>(0, PAINT_MARGIN);
    let last = i32(fx.texel.w) - 1;
    let first = paint_texels(textureLoad(fx_aux, vec2<i32>(start.x, clamp(start.y, 0, last)), 0));
    var sum = first.mean;
    var squares = dot(first.mean, first.mean) + first.variance;
    if (radius >= 1) {
        let row = paint_texels(textureLoad(fx_aux, vec2<i32>(start.x, clamp(start.y + 1, 0, last)), 0));
        sum = sum + row.mean;
        squares = squares + dot(row.mean, row.mean) + row.variance;
    }
    if (radius >= 2) {
        let row = paint_texels(textureLoad(fx_aux, vec2<i32>(start.x, clamp(start.y + 2, 0, last)), 0));
        sum = sum + row.mean;
        squares = squares + dot(row.mean, row.mean) + row.variance;
    }
    if (radius >= 3) {
        let row = paint_texels(textureLoad(fx_aux, vec2<i32>(start.x, clamp(start.y + 3, 0, last)), 0));
        sum = sum + row.mean;
        squares = squares + dot(row.mean, row.mean) + row.variance;
    }
    if (radius >= 4) {
        let row = paint_texels(textureLoad(fx_aux, vec2<i32>(start.x, clamp(start.y + 4, 0, last)), 0));
        sum = sum + row.mean;
        squares = squares + dot(row.mean, row.mean) + row.variance;
    }
    if (radius >= 5) {
        let row = paint_texels(textureLoad(fx_aux, vec2<i32>(start.x, clamp(start.y + 5, 0, last)), 0));
        sum = sum + row.mean;
        squares = squares + dot(row.mean, row.mean) + row.variance;
    }
    if (radius >= 6) {
        let row = paint_texels(textureLoad(fx_aux, vec2<i32>(start.x, clamp(start.y + 6, 0, last)), 0));
        sum = sum + row.mean;
        squares = squares + dot(row.mean, row.mean) + row.variance;
    }
    if (radius >= 7) {
        let row = paint_texels(textureLoad(fx_aux, vec2<i32>(start.x, clamp(start.y + 7, 0, last)), 0));
        sum = sum + row.mean;
        squares = squares + dot(row.mean, row.mean) + row.variance;
    }
    if (radius >= 8) {
        let row = paint_texels(textureLoad(fx_aux, vec2<i32>(start.x, clamp(start.y + 8, 0, last)), 0));
        sum = sum + row.mean;
        squares = squares + dot(row.mean, row.mean) + row.variance;
    }
    let count = f32(radius + 1);
    let mean = sum / count;
    return vec4<f32>(mean, sqrt(max(squares / count - dot(mean, mean), 0.0)));
}

/// The mean of the flattest of the pixel's four windows.
@fragment
fn fs_paint(in: FxVsOut) -> @location(0) vec4<f32> {
    let pixel = fx_pixel(in.clip_position);
    // The window that starts here reaches right and down.
    let here = pixel + PAINT_MARGIN;
    let radius = paint_radius();
    var best = textureLoad(fx_aux, here - radius, 0);
    let above = textureLoad(fx_aux, here - vec2<i32>(0, radius), 0);
    if (above.a < best.a) {
        best = above;
    }
    let left = textureLoad(fx_aux, here - vec2<i32>(radius, 0), 0);
    if (left.a < best.a) {
        best = left;
    }
    let below = textureLoad(fx_aux, here, 0);
    if (below.a < best.a) {
        best = below;
    }
    return vec4<f32>(best.rgb, textureLoad(fx_source, pixel, 0).a);
}

const GOD_RAY_SAMPLES: u32 = 48u;

/// God rays: screen-space light shafts (Mitchell's radial blur). From this
/// pixel toward the sun, every sample that lands on the sky (depth 1 — where
/// the sun shines through) adds light, fading by `sun.w` per step, so what
/// stands between the pixel and the sun casts a dark shaft and open sky
/// streams light.
@fragment
fn fs_god_rays(in: FxVsOut) -> @location(0) vec4<f32> {
    let pixel = fx_pixel(in.clip_position);
    let color = textureLoad(fx_source, pixel, 0);
    if (fx.sun_color.w < 0.5) {
        return color;
    }
    let uv = (vec2<f32>(pixel) + 0.5) * fx.texel.xy;
    let toward_sun = fx.sun.xy - uv;
    let step = toward_sun / f32(GOD_RAY_SAMPLES);
    var sample_uv = uv;
    var illumination: f32 = 1.0;
    var total: f32 = 0.0;
    for (var i: u32 = 0u; i < GOD_RAY_SAMPLES; i = i + 1u) {
        sample_uv = sample_uv + step;
        if (sample_uv.x < 0.0 || sample_uv.x > 1.0 || sample_uv.y < 0.0 || sample_uv.y > 1.0) {
            break;
        }
        let tap = fx_clamp_pixel(vec2<i32>(sample_uv * fx.texel.zw));
        let depth = textureLoad(fx_depth, tap, 0);
        let sky = select(0.0, 1.0, depth >= 1.0);
        total = total + sky * illumination;
        illumination = illumination * fx.sun.w;
    }
    // Rays fade as the sun leaves the picture, so nothing pops at its edge.
    let sun_on_screen = 1.0 - smoothstep(0.5, 1.5, length(fx.sun.xy - vec2<f32>(0.5)) * 1.4142135);
    let rays = total / f32(GOD_RAY_SAMPLES) * fx.sun.z * sun_on_screen;
    return vec4<f32>(color.rgb + fx.sun_color.rgb * rays, color.a);
}
