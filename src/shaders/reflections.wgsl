// Screen-space reflections (docs/RENDERING.md -> "Screen-space reflections",
// `gpu/post_reflections.zig`): full-screen passes over what
// `reflection_surface.wgsl` wrote about the glossy surfaces.
//
//   fs_nearest_first / fs_nearest_next   the depth buffer's nearest-depth pyramid
//   fs_trace                             each glossy pixel's mirror ray, walked
//                                        through the pyramid
//   fs_trace_over_time                   the same, and the mean of the last frames'
//   fs_reduce                            the trace at half size, again and again
//   fs_resolve                           the trace blurred by roughness and put
//                                        in the place of the sky's reflection
//   fs_copy                              the source as it is
//
// Every read is a `textureLoad` or a `textureSampleLevel`, which WGSL allows
// in per-pixel branches.

struct ReflectVsOut {
    @builtin(position) clip_position: vec4<f32>,
};

@vertex
fn vs_reflect(@builtin(vertex_index) vertex_index: u32) -> ReflectVsOut {
    let x = f32((vertex_index << 1u) & 2u);
    let y = f32(vertex_index & 2u);
    var out: ReflectVsOut;
    out.clip_position = vec4<f32>(x * 2.0 - 1.0, 1.0 - y * 2.0, 0.0, 1.0);
    return out;
}

struct ReflectUniforms {
    // View to clip, clip to view, world to view.
    proj: mat4x4<f32>,
    inv_proj: mat4x4<f32>,
    view: mat4x4<f32>,
    // .xy width, height; .zw 1/width, 1/height.
    size: vec4<f32>,
    // .x strength, .y distance (metres), .z thickness (metres), .w the
    // roughness from which nothing mirrors.
    params: vec4<f32>,
    // .x the pyramid's levels (the depth buffer itself included), .y pixels
    // per unit of slope (a metre at one metre), .z 1 for an orthographic
    // camera, .w the trace's last mip.
    shape: vec4<f32>,
};

@group(0) @binding(0) var<uniform> rx: ReflectUniforms;
// The picture the rays read (the trace), the one under the reflection (the
// resolve), or what a reduction halves.
@group(0) @binding(1) var rx_source: texture_2d<f32>;
@group(0) @binding(2) var rx_depth: texture_depth_2d;
@group(0) @binding(3) var rx_surface: texture_2d<f32>;
@group(0) @binding(4) var rx_replaced: texture_2d<f32>;
@group(0) @binding(5) var rx_weight: texture_2d<f32>;
// The pyramid from its second level on, or the one level a reduction halves.
@group(0) @binding(6) var rx_nearest: texture_2d<f32>;
// The trace: .rgb what the ray met x how sure, .a how sure.
@group(0) @binding(7) var rx_trace: texture_2d<f32>;
// The trace: .x the ray's length in metres x how sure, .y 1 where a glossy
// surface is and its ray's end is known.
@group(0) @binding(8) var rx_reach: texture_2d<f32>;
@group(0) @binding(9) var rx_sampler: sampler;

// ─── The nearest-depth pyramid ─────────────────────────────────────────────

/// How far past its own 2x2 a halved texel must look: an odd row or column at
/// the far edge belongs to the last texel.
fn odd_extent(pixel: vec2<i32>, size: vec2<i32>) -> vec2<i32> {
    let half_size = max(size / 2, vec2<i32>(1));
    let last = pixel == half_size - 1;
    let odd = (size & vec2<i32>(1)) == vec2<i32>(1);
    return select(vec2<i32>(1), vec2<i32>(2), last & odd);
}

@fragment
fn fs_nearest_first(in: ReflectVsOut) -> @location(0) vec4<f32> {
    let pixel = vec2<i32>(in.clip_position.xy);
    let size = vec2<i32>(textureDimensions(rx_depth));
    let extent = odd_extent(pixel, size);
    var nearest: f32 = 1.0;
    for (var y: i32 = 0; y <= extent.y; y = y + 1) {
        for (var x: i32 = 0; x <= extent.x; x = x + 1) {
            let at = min(pixel * 2 + vec2<i32>(x, y), size - 1);
            nearest = min(nearest, textureLoad(rx_depth, at, 0));
        }
    }
    return vec4<f32>(nearest);
}

@fragment
fn fs_nearest_next(in: ReflectVsOut) -> @location(0) vec4<f32> {
    let pixel = vec2<i32>(in.clip_position.xy);
    let size = vec2<i32>(textureDimensions(rx_nearest));
    let extent = odd_extent(pixel, size);
    var nearest: f32 = 1.0;
    for (var y: i32 = 0; y <= extent.y; y = y + 1) {
        for (var x: i32 = 0; x <= extent.x; x = x + 1) {
            let at = min(pixel * 2 + vec2<i32>(x, y), size - 1);
            nearest = min(nearest, textureLoad(rx_nearest, at, 0).r);
        }
    }
    return vec4<f32>(nearest);
}

/// The nearest depth in cell `cell` of level `level`.
fn nearest_depth(cell: vec2<i32>, level: i32) -> f32 {
    if (level == 0) {
        return textureLoad(rx_depth, clamp(cell, vec2<i32>(0), vec2<i32>(rx.size.xy) - 1), 0);
    }
    let size = vec2<i32>(textureDimensions(rx_nearest, level - 1));
    return textureLoad(rx_nearest, clamp(cell, vec2<i32>(0), size - 1), level - 1).r;
}

// ─── Positions ─────────────────────────────────────────────────────────────

/// The view-space position of `pixel` (in pixels) at depth `depth`.
fn view_position(pixel: vec2<f32>, depth: f32) -> vec3<f32> {
    let uv = pixel * rx.size.zw;
    let view = rx.inv_proj * vec4<f32>(uv.x * 2.0 - 1.0, 1.0 - uv.y * 2.0, depth, 1.0);
    return view.xyz / view.w;
}

/// Metres in front of the camera for a depth buffer's value.
fn metres(depth: f32) -> f32 {
    let z = rx.inv_proj[2][2] * depth + rx.inv_proj[3][2];
    let w = rx.inv_proj[2][3] * depth + rx.inv_proj[3][3];
    return -z / w;
}

/// Pixels and depth of a view-space position: a straight line in view space is
/// a straight line here too.
fn screen_position(view: vec3<f32>) -> vec3<f32> {
    let clip = rx.proj * vec4<f32>(view, 1.0);
    let ndc = clip.xyz / clip.w;
    return vec3<f32>((ndc.x * 0.5 + 0.5) * rx.size.x, (0.5 - ndc.y * 0.5) * rx.size.y, ndc.z);
}

/// `reflection_surface.wgsl`'s `octahedral`, undone.
fn surface_normal(code: vec2<f32>) -> vec3<f32> {
    var normal = vec3<f32>(code, 1.0 - abs(code.x) - abs(code.y));
    let fold = max(-normal.z, 0.0);
    normal = vec3<f32>(normal.xy + select(vec2<f32>(fold), vec2<f32>(-fold), normal.xy >= vec2<f32>(0.0)), normal.z);
    return normalize(normal);
}

fn view_direction(world: vec3<f32>) -> vec3<f32> {
    return (rx.view * vec4<f32>(world, 0.0)).xyz;
}

/// The way the camera looks through a view-space position.
fn looking_at(view: vec3<f32>) -> vec3<f32> {
    if (rx.shape.z > 0.5) {
        return vec3<f32>(0.0, 0.0, -1.0);
    }
    return normalize(view);
}

// ─── The trace ─────────────────────────────────────────────────────────────

/// Steps a ray may take through the pyramid before it is given up.
const TRACE_STEPS: i32 = 128;

/// Along the edge of something nearer (a post by the camera) every large cell
/// holds the post, and a thousand pixels one by one are more than a ray has:
/// there it takes a twelfth of what it has come, up to 16 pixels, and where
/// that lands in something it goes back and takes them one by one.
const STRIDE_SHARE: f32 = 12.0;
const LONGEST_STRIDE: f32 = 16.0;

struct Trace {
    @location(0) color: vec4<f32>,
    @location(1) reach: vec4<f32>,
};

/// How far along a line from `start` by `step` (both in pixels) the edge of
/// the square cell of `cell` pixels lies that holds `at`.
fn cell_exit(start: vec2<f32>, inverse: vec2<f32>, forward: vec2<f32>, at: vec2<f32>, cell: f32) -> f32 {
    let edge = (floor(at / cell) + forward) * cell;
    let along = (edge - start) * inverse;
    return min(along.x, along.y);
}

/// The surface's own normal at `pixel` from the depth buffer, taking the
/// nearer neighbour on each axis.
fn depth_normal(pixel: vec2<i32>) -> vec3<f32> {
    let at = vec2<f32>(pixel) + 0.5;
    let center = view_position(at, nearest_depth(pixel, 0));
    let left = view_position(at + vec2<f32>(-1.0, 0.0), nearest_depth(pixel + vec2<i32>(-1, 0), 0));
    let right = view_position(at + vec2<f32>(1.0, 0.0), nearest_depth(pixel + vec2<i32>(1, 0), 0));
    let up = view_position(at + vec2<f32>(0.0, -1.0), nearest_depth(pixel + vec2<i32>(0, -1), 0));
    let down = view_position(at + vec2<f32>(0.0, 1.0), nearest_depth(pixel + vec2<i32>(0, 1), 0));
    let along_x = select(right - center, center - left, abs(left.z - center.z) < abs(right.z - center.z));
    let along_y = select(up - center, center - down, abs(down.z - center.z) < abs(up.z - center.z));
    return normalize(cross(along_x, along_y));
}

// Whether what is a single pixel wide or high is mirrored like anything else. A
// project without a `rendering.resolution` block has 1.0's picture, which leaves
// most of it out (`Reflections.trace`).
override SMALL_THINGS: bool = false;

/// Whether what stands at `pixel`, `here` metres away, is a single pixel wide or
/// high there: what is beside it stands further behind it than a thing is deep. A
/// lamp down the street has no neighbour to tell by which way its face is turned; of
/// one that has, close by, half the pixels are turned to the ray.
fn stands_alone(pixel: vec2<i32>, here: f32) -> bool {
    let left = metres(nearest_depth(pixel + vec2<i32>(-1, 0), 0));
    let right = metres(nearest_depth(pixel + vec2<i32>(1, 0), 0));
    let up = metres(nearest_depth(pixel + vec2<i32>(0, -1), 0));
    let down = metres(nearest_depth(pixel + vec2<i32>(0, 1), 0));
    return max(min(left, right), min(up, down)) > here + rx.params.z;
}

/// One mirror ray per glossy pixel. The ray is a straight line in pixels and
/// depth, so it is walked cell by cell through the nearest-depth pyramid: past
/// any cell whose nearest surface lies behind the whole of the ray's stretch
/// in it, down to single pixels where one may be in the way. What it meets
/// counts where the ray goes in at the face the camera sees, or passes less
/// than the thickness behind it; a ray that goes further behind walks on.
@fragment
fn fs_trace(in: ReflectVsOut) -> Trace {
    return trace_from(in.clip_position.xy);
}

fn trace_from(place: vec2<f32>) -> Trace {
    let nothing = Trace(vec4<f32>(0.0), vec4<f32>(0.0));
    let pixel = vec2<i32>(place);
    let surface = textureLoad(rx_surface, pixel, 0);
    if (surface.w <= 0.0 || surface.w >= rx.params.w) {
        return nothing;
    }
    let missed = Trace(vec4<f32>(0.0), vec4<f32>(0.0, 1.0, 0.0, 0.0));
    let depth = surface.z + textureLoad(rx_replaced, pixel, 0).w;
    let origin = view_position(place, depth);
    let normal = view_direction(surface_normal(surface.xy));
    let ray = reflect(looking_at(origin), normal);

    // The ray's far end, short of the near plane when it comes back.
    var length_metres = rx.params.y;
    let near = metres(0.0);
    if (ray.z > 0.0) {
        length_metres = min(length_metres, (-origin.z - near) * 0.98 / ray.z);
    }
    if (length_metres <= 0.0) {
        return missed;
    }
    let start = vec3<f32>(place, depth);
    let end = screen_position(origin + ray * length_metres);
    var delta = end - start;
    // A ray along the view covers no pixels: nothing on screen is in it.
    if (max(abs(delta.x), abs(delta.y)) < 1.0) {
        return missed;
    }
    delta = vec3<f32>(select(delta.xy, vec2<f32>(1e-5), abs(delta.xy) < vec2<f32>(1e-5)), delta.z);
    let inverse = 1.0 / delta.xy;
    let forward = select(vec2<f32>(0.0), vec2<f32>(1.0), delta.xy > vec2<f32>(0.0));
    // Where the line leaves the picture, or the depth buffer's range.
    let edges = (forward * rx.size.xy - start.xy) * inverse;
    var last = min(1.0, min(edges.x, edges.y));
    if (end.z > 1.0) {
        last = min(last, (1.0 - start.z) / delta.z);
    }
    // A hundredth of a pixel past a cell's edge, to land in the next one.
    let nudge = 0.01 * min(abs(inverse.x), abs(inverse.y));

    let top = i32(rx.shape.x) - 1;
    var level: i32 = 0;
    // Pixels gone behind something nearer, how far off the ray and that thing
    // were when it went there, and whether it came out behind a farther one.
    var behind: i32 = 0;
    var hid_at: f32 = 0.0;
    var hidden_by: f32 = 0.0;
    var hidden = false;
    // Larger cells refused since one was free, the smallest of them, and the
    // free steps taken meanwhile.
    var refused: i32 = 0;
    var refused_level: i32 = top;
    var free: i32 = 0;
    // The last free step, whether it was a stride, and where they start over.
    var jumped = false;
    // The surface's own pixel is not in its own way.
    var along = cell_exit(start.xy, inverse, forward, start.xy, 1.0) + nudge;
    var found = false;
    var surface_depth: f32 = 1.0;
    var leave: f32 = 0.0;
    var enter_depth: f32 = 0.0;
    var before = along;
    var rested = along;
    let pixels = max(abs(delta.x), abs(delta.y));
    for (var i: i32 = 0; i < TRACE_STEPS; i = i + 1) {
        if (along >= last) {
            break;
        }
        let at = start + delta * along;
        let cell = f32(1 << u32(level));
        let edge = min(cell_exit(start.xy, inverse, forward, at.xy, cell), last);
        surface_depth = nearest_depth(vec2<i32>(floor(at.xy / cell)), level);
        var stride: f32 = 0.0;
        if (refused >= 2) {
            stride = min(floor((along - rested) * pixels / STRIDE_SHARE), LONGEST_STRIDE) / pixels;
        }
        let striding = along + stride > edge;
        leave = edge;
        var deepest = max(at.z, start.z + delta.z * edge);
        if (striding) {
            leave = min(along + stride, last);
            deepest = at.z;
        }
        if (deepest < surface_depth) {
            // In front of everything here.
            before = along;
            jumped = striding;
            along = leave + nudge;
            behind = 0;
            free = free + 1;
            if (level >= refused_level) {
                refused = 0;
            }
            if (refused < 2 || free % 4 == 0) {
                level = min(level + 1, top);
            }
            continue;
        }
        if (level > 0) {
            refused = refused + 1;
            refused_level = level;
            level = level - 1;
            continue;
        }
        if (jumped) {
            along = before;
            rested = before;
            jumped = false;
            continue;
        }
        leave = edge;
        let leave_depth = start.z + delta.z * leave;
        enter_depth = at.z;
        let here = metres(surface_depth);
        if (metres(min(at.z, leave_depth)) <= here + rx.params.z) {
            found = true;
            break;
        }
        if (behind == 0) {
            hid_at = metres(at.z);
        } else if (here > hidden_by + rx.params.z && here > hid_at) {
            // It hid in front of this surface and came out behind it: they
            // met where the nearer thing covers it. The first of it that can
            // be seen stands in for the part that cannot.
            found = true;
            hidden = true;
            break;
        }
        hidden_by = here;
        // Behind something nearer the camera: on past it, a little faster the
        // longer it lasts.
        behind = behind + 1;
        along = cell_exit(start.xy, inverse, forward, at.xy, f32(1 << u32(min(behind / 8, 3)))) + nudge;
    }
    if (!found && behind > 0) {
        // It went on behind something: what it met there is not the sky, it
        // is not on screen. The pixels around may know.
        return nothing;
    }
    if (!found || surface_depth >= 1.0) {
        return missed;
    }

    // Where in the pixel the ray goes through the surface.
    var hit = along;
    if (abs(delta.z) > 1e-7) {
        hit = clamp((surface_depth - start.z) / delta.z, along, max(leave, along));
    }
    let at = start + delta * hit;
    let uv = at.xy * rx.size.zw;
    let there = view_position(at.xy, at.z);
    let travelled = length(there - origin);

    // How sure: not a face turned away from the ray (its colour is not on
    // screen), not near the edge of the picture, not at the end of the ray,
    // not deep behind what it passed, and not a ray on its way back to the
    // camera, most of which leaves the screen past it.
    let facing = -dot(depth_normal(vec2<i32>(at.xy)), ray);
    var sure = smoothstep(0.0, 0.15, facing);
    if (SMALL_THINGS && stands_alone(vec2<i32>(at.xy), metres(surface_depth))) {
        sure = 0.5;
    }
    let margin = min(uv, vec2<f32>(1.0) - uv);
    sure = sure * smoothstep(0.0, 0.08, margin.x) * smoothstep(0.0, 0.08, margin.y);
    sure = sure * (1.0 - smoothstep(0.75, 1.0, travelled / rx.params.y));
    var past = metres(min(enter_depth, start.z + delta.z * leave)) - metres(surface_depth);
    if (hidden) {
        past = 0.0;
    }
    let known = 1.0 - smoothstep(0.5, 1.0, past / rx.params.z);
    sure = sure * known;
    sure = sure * (1.0 - smoothstep(0.5, 0.9, ray.z));

    // The met pixel's own colour: on its border a filtered read is half its
    // neighbour's, which the ray passed.
    let met = clamp(vec2<i32>(floor(at.xy)), vec2<i32>(0), vec2<i32>(rx.size.xy) - 1);
    let color = min(textureLoad(rx_source, met, 0).rgb, vec3<f32>(1.0e4));
    return Trace(vec4<f32>(color * sure, sure), vec4<f32>(travelled * sure, known, 0.0, 0.0));
}

// ─── The trace over time ───────────────────────────────────────────────────

// One ray a pixel finds a lamp down the street by luck, and the streak of light under
// it would come and go with every frame. So the trace of a picture that is rebuilt over
// time is the mean of the last ones: read where the last frame had the image of what is
// mirrored, which is as far behind the surface as the thing is before it.
struct PastUniforms {
    // This frame's view space to the last frame's clip space.
    to_last: mat4x4<f32>,
    // .x 1 with a last frame to go on from, .y 1 with what moved by itself on it.
    goes_on: vec4<f32>,
};

@group(1) @binding(0) var<uniform> past: PastUniforms;
@group(1) @binding(1) var past_trace: texture_2d<f32>;
@group(1) @binding(2) var past_reach: texture_2d<f32>;
// .x how many traces are in the mean, 0 for one that shows something that moves; .y how
// far away the surface was, in metres.
@group(1) @binding(3) var past_held: texture_2d<f32>;
// What moved by itself on the last frame, and what did not (`velocity.wgsl`).
@group(1) @binding(4) var past_motion: texture_2d<f32>;

// The most traces a mean holds. A polished surface has one: its ray meets the same
// thing every time, and nothing is told by the last.
const MOST_TRACES: f32 = 8.0;

struct TraceOverTime {
    @location(0) color: vec4<f32>,
    @location(1) reach: vec4<f32>,
    @location(2) held: vec4<f32>,
};

// Where the last frame had a view-space position: .xy from 0 to 1, .z how far away; 0
// where it was off the picture.
fn on_the_last(view: vec3<f32>) -> vec3<f32> {
    let clip = past.to_last * vec4<f32>(view, 1.0);
    let uv = vec2<f32>(clip.x, -clip.y) / max(clip.w, 1.0e-4) * 0.5 + 0.5;
    let inside = clip.w > 0.0 && all(uv == saturate(uv));
    return select(vec3<f32>(0.0), vec3<f32>(uv, clip.w), inside);
}

fn texel_at(uv: vec2<f32>, size: vec2<u32>) -> vec2<i32> {
    return clamp(vec2<i32>(uv * vec2<f32>(size)), vec2<i32>(0), vec2<i32>(size) - 1);
}

fn moved_by_itself(uv: vec2<f32>) -> bool {
    return past.goes_on.y > 0.5 && textureLoad(past_motion, texel_at(uv, textureDimensions(past_motion)), 0).x < 8.0;
}

@fragment
fn fs_trace_over_time(in: ReflectVsOut) -> TraceOverTime {
    let now = trace_from(in.clip_position.xy);
    let pixel = vec2<i32>(in.clip_position.xy);
    let surface = textureLoad(rx_surface, pixel, 0);
    if (surface.w <= 0.0 || surface.w >= rx.params.w) {
        return TraceOverTime(now.color, now.reach, vec4<f32>(0.0));
    }
    let origin = view_position(in.clip_position.xy, surface.z + textureLoad(rx_replaced, pixel, 0).w);
    let away = -origin.z;
    let stood = on_the_last(origin);
    if (past.goes_on.x < 0.5 || stood.z <= 0.0) {
        return TraceOverTime(now.color, now.reach, vec4<f32>(1.0, away, 0.0, 0.0));
    }

    // What moves by itself, before this surface or as this surface, is not where the
    // camera's own motion says it was: it is shown as this frame has it.
    let moving = TraceOverTime(now.color, now.reach, vec4<f32>(0.0, away, 0.0, 0.0));
    if (moved_by_itself(stood.xy)) {
        return moving;
    }
    let looking = looking_at(origin);
    var reach: f32 = 0.0;
    if (now.color.a > 0.0) {
        reach = now.reach.x / now.color.a;
        let ray = reflect(looking, view_direction(surface_normal(surface.xy)));
        let met = on_the_last(origin + ray * reach);
        if (met.z > 0.0 && moved_by_itself(met.xy)) {
            return moving;
        }
    } else {
        // This ray met nothing: as far as the last ones went.
        let here = texel_at(stood.xy, textureDimensions(past_trace));
        reach = textureLoad(past_reach, here, 0).x / max(textureLoad(past_trace, here, 0).a, 1.0e-4);
    }

    let image = on_the_last(origin + looking * reach);
    let from_there = texel_at(image.xy, textureDimensions(past_trace));
    let held = textureLoad(past_held, from_there, 0);
    let same_surface_then = image.z > 0.0 && (rx.shape.z > 0.5 || abs(held.y - stood.z) < 0.1 * stood.z);
    let most = mix(1.0, MOST_TRACES, smoothstep(0.02, 0.12, surface.w));
    let count = select(0.0, min(held.x, most - 1.0), same_surface_then);
    let share = 1.0 / (count + 1.0);
    return TraceOverTime(
        mix(textureLoad(past_trace, from_there, 0), now.color, share),
        mix(textureLoad(past_reach, from_there, 0), now.reach, share),
        vec4<f32>(count + 1.0, away, 0.0, 0.0),
    );
}

/// Both halves of the trace at half size: the mean of four.
@fragment
fn fs_reduce(in: ReflectVsOut) -> Trace {
    let size = vec2<f32>(textureDimensions(rx_trace));
    let uv = in.clip_position.xy * 2.0 / size;
    return Trace(
        textureSampleLevel(rx_trace, rx_sampler, uv, 0.0),
        textureSampleLevel(rx_reach, rx_sampler, uv, 0.0),
    );
}

// ─── The resolve ───────────────────────────────────────────────────────────

const SEARCH_TAPS: i32 = 8;
const BLUR_TAPS: i32 = 16;

/// The widest a reflection is blurred, as a share of the picture's height.
const WIDEST_BLUR: f32 = 0.09;

/// How many pixels around a point `away` metres off a surface's lobe
/// gathers from what stands `reach` metres along the mirror ray: the lobe's
/// width there, seen from as far away as the image stands.
fn blur_radius(spread: f32, reach: f32, away: f32) -> f32 {
    var pixels = rx.shape.y * spread * reach;
    if (rx.shape.z < 0.5) {
        pixels = pixels / (away + reach);
    }
    return min(pixels, WIDEST_BLUR * rx.size.y);
}

/// Tap `index` of `count` on a Vogel disk.
fn disk_tap(index: i32, count: i32) -> vec2<f32> {
    let radius = sqrt((f32(index) + 0.5) / f32(count));
    let angle = f32(index) * 2.39996323;
    return vec2<f32>(cos(angle), sin(angle)) * radius;
}

/// Whether the surface at `at` is the one the pixel being shaded belongs to:
/// 1 on its plane and turned the same way, 0 on another.
fn same_surface(at: vec2<f32>, position: vec3<f32>, normal: vec3<f32>, away: f32) -> f32 {
    let pixel = clamp(vec2<i32>(at), vec2<i32>(0), vec2<i32>(rx.size.xy) - 1);
    let other = textureLoad(rx_surface, pixel, 0);
    if (other.w <= 0.0) {
        return 0.0;
    }
    let turned = dot(view_direction(surface_normal(other.xy)), normal);
    let there = view_position(vec2<f32>(pixel) + 0.5, other.z + textureLoad(rx_replaced, pixel, 0).w);
    let off_plane = abs(dot(there - position, normal));
    return smoothstep(0.7, 0.9, turned) * (1.0 - smoothstep(0.02, 0.06, off_plane / away));
}

/// The trace, blurred, in the place of the sky's or the probe's reflection.
/// A rough surface's lobe widens with the distance to what it mirrors, so the
/// blur does: sharp where a thing touches the floor, soft above. Nothing that
/// is not this surface is read into it, so nothing rings a nearer object.
@fragment
fn fs_resolve(in: ReflectVsOut) -> @location(0) vec4<f32> {
    let pixel = vec2<i32>(in.clip_position.xy);
    let picture = textureLoad(rx_source, pixel, 0);
    let surface = textureLoad(rx_surface, pixel, 0);
    if (surface.w <= 0.0 || surface.w >= rx.params.w) {
        return picture;
    }
    let replaced = textureLoad(rx_replaced, pixel, 0);
    var reflected = textureLoad(rx_trace, pixel, 0);
    let own = textureLoad(rx_reach, pixel, 0).xy;

    let position = view_position(in.clip_position.xy, surface.z + replaced.w);
    let away = max(-position.z, 1e-3);
    let normal = view_direction(surface_normal(surface.xy));
    // A GGX lobe's half width as a slope: twice the half vector's.
    let spread = 2.0 * surface.w * surface.w;

    // The lobe is drawn out along the plane the ray turns in, and narrower
    // across it the flatter the view: the streak under a light on a wet road.
    let facing = clamp(-dot(looking_at(position), normal), 0.15, 1.0);
    var tall = screen_position(position + normal * away * 0.01).xy - in.clip_position.xy;
    if (dot(tall, tall) < 1e-6) {
        tall = vec2<f32>(0.0, 1.0);
    }
    tall = normalize(tall);
    let wide = vec2<f32>(-tall.y, tall.x) * facing;

    // How far what is mirrored around here stands, for the pixels whose own
    // ray found nothing: an edge blurs on both sides.
    let widest = blur_radius(spread, rx.params.y, away);
    if (widest > 0.5) {
        var reach = own.x * 8.0;
        var found = reflected.a * 8.0;
        let search_mip = clamp(log2(widest * sqrt(3.14159 * facing / f32(SEARCH_TAPS))), 0.0, rx.shape.w);
        for (var i: i32 = 0; i < SEARCH_TAPS; i = i + 1) {
            let tap = disk_tap(i, SEARCH_TAPS) * widest;
            let uv = (in.clip_position.xy + wide * tap.x + tall * tap.y) * rx.size.zw;
            reach = reach + textureSampleLevel(rx_reach, rx_sampler, uv, search_mip).x;
            found = found + textureSampleLevel(rx_trace, rx_sampler, uv, search_mip).a;
        }
        if (found <= 1e-4) {
            return picture;
        }
        let radius = blur_radius(spread, reach / found, away);
        if (radius > 0.5) {
            // A mip coarser than the taps are apart: a small bright thing is
            // one soft spot, not one for each tap that finds it.
            let mip = clamp(log2(radius * sqrt(3.14159 * facing / f32(BLUR_TAPS))) + 1.0, 0.0, rx.shape.w);
            var total = vec4<f32>(0.0);
            var weight: f32 = 0.0;
            for (var i: i32 = 0; i < BLUR_TAPS; i = i + 1) {
                let tap = disk_tap(i, BLUR_TAPS);
                let at = in.clip_position.xy + (wide * tap.x + tall * tap.y) * radius;
                let share = exp(-1.5 * dot(tap, tap)) * same_surface(at, position, normal, away);
                let uv = at * rx.size.zw;
                total = total + textureSampleLevel(rx_trace, rx_sampler, uv, mip) * share;
                weight = weight + textureSampleLevel(rx_reach, rx_sampler, uv, mip).y * share;
            }
            if (weight > 1e-3) {
                let blurred = total / weight;
                reflected = mix(reflected, blurred, smoothstep(0.5, 1.5, radius));
            }
        }
    }

    let glossy = 1.0 - smoothstep(0.5 * rx.params.w, rx.params.w, surface.w);
    let encoded = textureLoad(rx_weight, pixel, 0).rgb;
    let change = reflected.rgb * encoded * encoded - reflected.a * replaced.rgb;
    return vec4<f32>(max(picture.rgb + change * glossy * rx.params.x, vec3<f32>(0.0)), picture.a);
}

@fragment
fn fs_copy(in: ReflectVsOut) -> @location(0) vec4<f32> {
    return textureLoad(rx_source, vec2<i32>(in.clip_position.xy), 0);
}
