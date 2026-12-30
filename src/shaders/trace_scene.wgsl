// The scene rays are traced through (docs/RENDERING.md -> "The scene rays are
// traced through"): `gpu/trace_scene.zig` fills it, and every pass that traces
// includes this file and gives its bind group 1 to it. All a pass asks goes
// through `trace_closest`, `trace_seen`, `trace_blocked` and `trace_surface`:
// rays walked by the graphics card's own hardware would replace `trace_walk`
// and nothing else.
//
// Two levels: the instances' trees (one of what stands still, one of what
// moves) lead to instances, and each instance to its mesh's tree, walked in the
// mesh's own space. The walk is `gpu/trace_bvh.zig`'s `walk`, node for node.

@group(1) @binding(0) var<storage, read> trace_geometry: array<vec4<u32>>;
@group(1) @binding(1) var<storage, read> trace_world: array<vec4<u32>>;
@group(1) @binding(2) var<uniform> trace_frame: TraceFrame;
@group(1) @binding(3) var trace_tiles: texture_2d_array<f32>;

// Pictures are read smoothly between their texels (four reads instead of one).
override TRACE_SMOOTH: bool = false;

struct TraceFrame {
    // The two trees' roots among the nodes of `trace_geometry`, TRACE_NOTHING
    // without one: what stands still, and what moves.
    still_root: u32,
    moving_root: u32,
    // Where the lights begin in `trace_world`, and how many there are.
    lights_at: u32,
    light_count: u32,
    // Texels along a picture of `trace_tiles`, and pictures along a layer.
    tile_size: u32,
    tiles_across: u32,
    // How many of the lights, the first of them, are suns.
    sun_count: u32,
    // How far from a lamp its shadow maps begin, in metres.
    lamp_near: f32,
    // Where the things that glow begin in `trace_world`, and how many there are (`trace_glow`).
    glows_at: u32,
    glow_count: u32,
    unused: vec2<u32>,
};

const TRACE_NOTHING: u32 = 0xffffffffu;
const TRACE_LEAF: u32 = 0x80000000u;
const TRACE_FIRST: u32 = 0x0fffffffu;
const TRACE_FAR: f32 = 3.0e38;
const TRACE_EDGE_SLACK: f32 = 1.0e-6;
const TRACE_STACK: u32 = 64u;
// As many steps as a walk takes at most: more than four times those through a wood of 2,000 crowns with 40,000 leaves each. A damaged
// tree may lead back to itself, and the card would go round in it for ever.
const TRACE_STEPS: u32 = 16384u;
const TRACE_NO_TILE: u32 = 0xffffu;

// An instance's words in `trace_world` (`gpu/trace_scene.zig`'s `recordOf`), and
// the bits of its flags.
const TRACE_INSTANCE_WORDS: u32 = 8u;
const TRACE_GLOW_WORDS: u32 = 2u;
const TRACE_CASTS: u32 = 1u;
const TRACE_TWO_SIDED: u32 = 2u;
const TRACE_CUTOUT: u32 = 4u;
const TRACE_PAINTED: u32 = 8u;
const TRACE_UNLIT: u32 = 16u;
// It moved lately: where it is now says little about where it will be.
const TRACE_MOVES: u32 = 32u;
// It glows, and is no larger than the glass of a lamp (`trace_glass`).
const TRACE_SMALL_GLOW: u32 = 64u;
// It moves and is on its way: who only stands there and sways is not.
const TRACE_GOES: u32 = 128u;
// A ball around a part of somebody (`Surface.ball`): their skin lies inside of it.
const TRACE_BALL: u32 = 256u;
// Its sides look outward and shut something in (`TraceMesh.closed`): no sheet, and no room that is seen from within.
const TRACE_CLOSED: u32 = 512u;

// What a walk stops at.
const TRACE_NEAREST: u32 = 0u;
// The first thing met will do.
const TRACE_ANY: u32 = 1u;
// Only what stops light on its way (`MeshRenderer.cast_shadows`).
const TRACE_CASTERS: u32 = 2u;
// Not the backs of one-sided surfaces: what a camera sees.
const TRACE_FRONTS: u32 = 4u;
// Out of the balls around somebody: what begins on their skin begins inside of one, or of two where an arm joins the body.
const TRACE_OUT: u32 = 8u;
// From a place that may lie inside of a thing: of sides that touch, first the one that lies around that place (`trace_waits`).
const TRACE_WITHIN: u32 = 16u;

// Where two things touch, a side of each lies in one plane. A ray meets both at the same distance, and rounding said which came first: one card
// had a probe in a floor go out where another kept it. By so many metres a side counts farther for every one that goes before it. More than
// what rounding makes of a place 100 metres from the origin for a ray that goes at the side straight. A few of those that graze one may
// still take the other, and nobody asks them how far off it is (`PROBE_STRAIGHT`).
const TRACE_TOUCH: f32 = 5.0e-5;

struct TraceHit {
    // Lengths of the ray's direction to the hit; the ray's limit without one.
    at: f32,
    // TRACE_NOTHING when nothing was met.
    instance: u32,
    triangle: u32,
    // The weights of the triangle's second and third corner.
    second: f32,
    third: f32,
    // The surface faces away from where the ray came from.
    behind: bool,
};

// What a surface is where a ray met it.
struct TraceSurface {
    position: vec3<f32>,
    // The triangle's own normal and the smooth one, both on the ray's side.
    face: vec3<f32>,
    normal: vec3<f32>,
    // Linear colour. An unlit surface has none: what it shows is its glow.
    base: vec3<f32>,
    metallic: f32,
    roughness: f32,
    glow: vec3<f32>,
    // The ray met its back.
    behind: bool,
};

// The nodes a walk has yet to visit (`trace_bvh.stack_size`), and room for the three more that the last step puts there in a tree
// too deep.
var<private> trace_stack: array<u32, TRACE_STACK + 3u>;

fn trace_bytes(word: u32) -> vec4<f32> {
    return vec4<f32>((vec4<u32>(word) >> vec4<u32>(0u, 8u, 16u, 24u)) & vec4<u32>(255u));
}

// 1 / direction, with the smallest number instead of a 0 (0 * inf is no number).
fn trace_inverse(direction: vec3<f32>) -> vec3<f32> {
    let least = vec3<f32>(1.0e-18);
    let signed_least = select(least, -least, direction < vec3<f32>(0.0));
    return 1.0 / select(direction, signed_least, abs(direction) < least);
}

// How much farther a side of a thing with these `flags` counts, by its turn among those in one plane:
// 1. the front of a sheet: the wall of a room, not the back of the wall next door, nor that of the house it lines;
// 2. the back of a closed thing: in a crate on a floor one is in the crate, in the floor under it in the floor;
// 3. the back of a sheet: the ground one is under;
// 4. the front of a closed thing: what stands on that ground.
fn trace_waits(flags: u32, front: bool) -> f32 {
    let closed = (flags / TRACE_CLOSED) & 1u;
    return TRACE_TOUCH * f32(select(2u - closed, 3u * closed, front));
}

fn trace_walk(ray_from: vec3<f32>, ray_along: vec3<f32>, limit: f32, wanted: u32) -> TraceHit {
    var found = TraceHit(limit, TRACE_NOTHING, 0u, 0.0, 0.0, false);
    let ray_inverse = trace_inverse(ray_along);
    var origin = ray_from;
    var along = ray_along;
    var inverse = ray_inverse;
    // The instance whose mesh is being walked: its first node, shapes, looks and flags.
    var instance = TRACE_NOTHING;
    var mesh = vec4<u32>(0u);
    // How many wait while that mesh is still being walked.
    var outside = 0u;
    var waiting = 0u;
    var node = trace_frame.still_root;
    if (trace_frame.moving_root != TRACE_NOTHING) {
        if (node == TRACE_NOTHING) {
            node = trace_frame.moving_root;
        } else {
            trace_stack[0] = trace_frame.moving_root;
            waiting = 1u;
        }
    }
    // In a damaged tree what was met until then is what there is.
    for (var step_number = 0u; node != TRACE_NOTHING && step_number < TRACE_STEPS && waiting <= TRACE_STACK; step_number += 1u) {
        if ((node & TRACE_LEAF) == 0u) {
            let at = (mesh.x + node) * 4u;
            let head = trace_geometry[at];
            let sides = trace_geometry[at + 1u];
            let depths = trace_geometry[at + 2u];
            let children = trace_geometry[at + 3u];
            let step = bitcast<vec3<f32>>(((head.www >> vec3<u32>(0u, 8u, 16u)) & vec3<u32>(255u)) << vec3<u32>(23u));
            let scale = step * inverse;
            let base = (bitcast<vec3<f32>>(head.xyz) - origin) * inverse;
            let turned = inverse < vec3<f32>(0.0);
            let near_x = trace_bytes(select(sides.x, sides.y, turned.x)) * scale.x + base.x;
            let near_y = trace_bytes(select(sides.z, sides.w, turned.y)) * scale.y + base.y;
            let near_z = trace_bytes(select(depths.x, depths.y, turned.z)) * scale.z + base.z;
            let far_x = trace_bytes(select(sides.y, sides.x, turned.x)) * scale.x + base.x;
            let far_y = trace_bytes(select(sides.w, sides.z, turned.y)) * scale.y + base.y;
            let far_z = trace_bytes(select(depths.y, depths.x, turned.z)) * scale.z + base.z;
            let near = max(max(near_x, near_y), max(near_z, vec4<f32>(0.0)));
            let far = min(min(far_x, far_y), min(far_z, vec4<f32>(found.at)));
            let entered = (near <= far) & (children != vec4<u32>(TRACE_NOTHING));
            // The nearest is walked into first; how the others wait matters little.
            var order = select(vec4<f32>(TRACE_FAR), near, entered);
            var next = children;
            if (order.x > order.y) { order = order.yxzw; next = next.yxzw; }
            if (order.z > order.w) { order = order.xywz; next = next.xywz; }
            if (order.x > order.z) { order = order.zyxw; next = next.zyxw; }
            if (order.w < TRACE_FAR) { trace_stack[waiting] = next.w; waiting += 1u; }
            if (order.z < TRACE_FAR) { trace_stack[waiting] = next.z; waiting += 1u; }
            if (order.y < TRACE_FAR) { trace_stack[waiting] = next.y; waiting += 1u; }
            if (order.x < TRACE_FAR) {
                node = next.x;
                continue;
            }
        } else if (instance == TRACE_NOTHING) {
            let record = (node & TRACE_FIRST) * TRACE_INSTANCE_WORDS;
            let place = trace_world[record + 3u];
            if ((wanted & TRACE_CASTERS) == 0u || (place.w & TRACE_CASTS) != 0u) {
                let row_x = bitcast<vec4<f32>>(trace_world[record]);
                let row_y = bitcast<vec4<f32>>(trace_world[record + 1u]);
                let row_z = bitcast<vec4<f32>>(trace_world[record + 2u]);
                instance = node & TRACE_FIRST;
                mesh = place;
                origin = vec3<f32>(dot(row_x.xyz, ray_from) + row_x.w, dot(row_y.xyz, ray_from) + row_y.w, dot(row_z.xyz, ray_from) + row_z.w);
                along = vec3<f32>(dot(row_x.xyz, ray_along), dot(row_y.xyz, ray_along), dot(row_z.xyz, ray_along));
                inverse = trace_inverse(along);
                outside = waiting;
                node = 0u;
                continue;
            }
        } else {
            let first = node & TRACE_FIRST;
            let end = first + ((node >> 28u) & 7u) + 1u;
            for (var triangle = first; triangle < end; triangle += 1u) {
                let at = mesh.y + triangle * 3u;
                let corner = bitcast<vec3<f32>>(trace_geometry[at].xyz);
                let edge_ab = bitcast<vec3<f32>>(trace_geometry[at + 1u].xyz);
                let edge_ac = bitcast<vec3<f32>>(trace_geometry[at + 2u].xyz);
                let across = cross(along, edge_ac);
                let determinant = dot(edge_ab, across);
                let over = 1.0 / determinant;
                let offset = origin - corner;
                let second = dot(offset, across) * over;
                let around = cross(offset, edge_ab);
                let third = dot(along, around) * over;
                let distance = dot(edge_ac, around) * over;
                let counts = distance + select(0.0, trace_waits(mesh.w, determinant > 0.0), (wanted & TRACE_WITHIN) != 0u);
                if (determinant != 0.0 && min(second, third) >= -TRACE_EDGE_SLACK && second + third <= 1.0 + TRACE_EDGE_SLACK && distance > 0.0 && counts < found.at) {
                    let behind = determinant < 0.0;
                    if ((wanted & TRACE_FRONTS) != 0u && behind && (mesh.w & TRACE_TWO_SIDED) == 0u) {
                        continue;
                    }
                    if ((wanted & TRACE_OUT) != 0u && behind && (mesh.w & TRACE_BALL) != 0u) {
                        continue;
                    }
                    if ((mesh.w & TRACE_CUTOUT) != 0u && !trace_there(instance, mesh.z + triangle, second, third)) {
                        continue;
                    }
                    found = TraceHit(counts, instance, triangle, second, third, behind);
                }
            }
            if ((wanted & TRACE_ANY) != 0u && found.instance != TRACE_NOTHING) {
                break;
            }
        }
        if (instance != TRACE_NOTHING && waiting == outside) {
            instance = TRACE_NOTHING;
            mesh = vec4<u32>(0u);
            origin = ray_from;
            along = ray_along;
            inverse = ray_inverse;
        }
        if (waiting == 0u) {
            break;
        }
        waiting -= 1u;
        node = trace_stack[waiting];
    }
    return found;
}

// The nearest surface along a ray, before `limit` lengths of `along`.
fn trace_closest(ray_from: vec3<f32>, ray_along: vec3<f32>, limit: f32) -> TraceHit {
    return trace_walk(ray_from, ray_along, limit, TRACE_NEAREST);
}

// The nearest surface a camera would show along a ray.
fn trace_seen(ray_from: vec3<f32>, ray_along: vec3<f32>, limit: f32) -> TraceHit {
    return trace_walk(ray_from, ray_along, limit, TRACE_FRONTS);
}

// The same from a place that may lie inside of a thing (`TRACE_WITHIN`), `ray_along` one metre long.
fn trace_closest_within(ray_from: vec3<f32>, ray_along: vec3<f32>, limit: f32) -> TraceHit {
    var hit = trace_walk(ray_from, ray_along, limit, TRACE_WITHIN);
    if (hit.instance != TRACE_NOTHING) {
        hit.at -= trace_waits(trace_world[hit.instance * TRACE_INSTANCE_WORDS + 3u].w, !hit.behind);
    }
    return hit;
}

// Whether anything that casts a shadow stands between a point and what is
// `limit` lengths of `along` away.
fn trace_blocked(ray_from: vec3<f32>, ray_along: vec3<f32>, limit: f32) -> bool {
    return trace_walk(ray_from, ray_along, limit, TRACE_ANY | TRACE_CASTERS).instance != TRACE_NOTHING;
}

// The same two from a place that a camera sees, which may be on somebody's skin (`TRACE_OUT`).
fn trace_closest_out(ray_from: vec3<f32>, ray_along: vec3<f32>, limit: f32) -> TraceHit {
    return trace_walk(ray_from, ray_along, limit, TRACE_OUT);
}

fn trace_blocked_out(ray_from: vec3<f32>, ray_along: vec3<f32>, limit: f32) -> bool {
    return trace_walk(ray_from, ray_along, limit, TRACE_ANY | TRACE_CASTERS | TRACE_OUT).instance != TRACE_NOTHING;
}

// ─── What a surface looks like ─────────────────────────────────────────────

// One texel of a picture, `texel` counted from its corner and around its edges.
fn trace_texel(tile: u32, texel: vec2<i32>) -> vec4<f32> {
    let size = i32(trace_frame.tile_size);
    let across = trace_frame.tiles_across;
    let inside = tile % (across * across);
    let corner = vec2<i32>(i32(inside % across), i32(inside / across)) * size;
    let wrapped = clamp(((texel % size) + size) % size, vec2<i32>(0), vec2<i32>(size - 1));
    let value = textureLoad(trace_tiles, corner + wrapped, i32(tile / (across * across)), 0);
    return vec4<f32>(value.rgb * value.rgb, value.a);
}

// A picture where a surface wears it; `without` when it has none.
fn trace_picture(tile: u32, uv: vec2<f32>, without: vec4<f32>) -> vec4<f32> {
    if (tile == TRACE_NO_TILE) {
        return without;
    }
    let place = fract(uv) * f32(trace_frame.tile_size);
    if (!TRACE_SMOOTH) {
        return trace_texel(tile, vec2<i32>(floor(place)));
    }
    let corner = floor(place - 0.5);
    let weight = place - 0.5 - corner;
    let first = vec2<i32>(corner);
    let above = mix(trace_texel(tile, first), trace_texel(tile, first + vec2<i32>(1, 0)), weight.x);
    let below = mix(trace_texel(tile, first + vec2<i32>(0, 1)), trace_texel(tile, first + vec2<i32>(1, 1)), weight.x);
    return mix(above, below, weight.y);
}

// Where a hit is in its material's pictures. `look` is the triangle's word.
fn trace_uv(record: u32, look: vec4<u32>, second: f32, third: f32) -> vec2<f32> {
    let box = bitcast<vec4<f32>>(trace_world[record + 6u]);
    let first_uv = unpack2x16unorm(look.x);
    let inside = first_uv + (unpack2x16unorm(look.y) - first_uv) * second + (unpack2x16unorm(look.z) - first_uv) * third;
    return box.xy + inside * box.zw;
}

// Whether a cutout has anything where a ray met it.
fn trace_there(instance: u32, look_at: u32, second: f32, third: f32) -> bool {
    let record = instance * TRACE_INSTANCE_WORDS;
    let uv = trace_uv(record, trace_geometry[look_at], second, third);
    let alpha = unpack2x16unorm(trace_world[record + 5u].w);
    let tile = trace_world[record + 7u].x & 0xffffu;
    return trace_picture(tile, uv, vec4<f32>(1.0)).a * alpha.x >= alpha.y;
}

fn trace_normal(word: u32) -> vec3<f32> {
    let flat = unpack2x16snorm(word);
    let up = 1.0 - abs(flat.x) - abs(flat.y);
    let folded = max(-up, 0.0);
    let side = flat - select(vec2<f32>(-folded), vec2<f32>(folded), flat >= vec2<f32>(0.0));
    return normalize(vec3<f32>(side, up));
}

// `normal` leaned by a normal map's texel, over how the picture's coordinates grow there.
fn trace_bend(normal: vec3<f32>, grow_u: vec3<f32>, grow_v: vec3<f32>, texel: vec3<f32>, scale: f32) -> vec3<f32> {
    var leaning = texel * 2.0 - 1.0;
    if (texel.z <= 0.0) {
        leaning.z = sqrt(max(1.0 - dot(leaning.xy, leaning.xy), 0.0));
    }
    let along_u = grow_u - normal * dot(normal, grow_u);
    let along_v = grow_v - normal * dot(normal, grow_v);
    let long = max(dot(along_u, along_u), dot(along_v, along_v));
    if (long <= 0.0) {
        return normal;
    }
    let lean = normalize(vec3<f32>(leaning.xy * scale, leaning.z));
    return normalize((along_u * lean.x - along_v * lean.y) * inverseSqrt(long) + normal * lean.z);
}

// The surface `hit` met. Only for a hit whose `instance` is one.
fn trace_surface(hit: TraceHit, ray_from: vec3<f32>, ray_along: vec3<f32>) -> TraceSurface {
    let record = hit.instance * TRACE_INSTANCE_WORDS;
    let row_x = bitcast<vec4<f32>>(trace_world[record]).xyz;
    let row_y = bitcast<vec4<f32>>(trace_world[record + 1u]).xyz;
    let row_z = bitcast<vec4<f32>>(trace_world[record + 2u]).xyz;
    let mesh = trace_world[record + 3u];
    let paint = trace_world[record + 4u];
    let shine = trace_world[record + 5u];
    let tiles = trace_world[record + 7u];
    let at = mesh.y + hit.triangle * 3u;
    let corner = trace_geometry[at];
    let edge_ab = trace_geometry[at + 1u];
    let edge_ac = trace_geometry[at + 2u];
    let look = trace_geometry[mesh.z + hit.triangle];
    let uv = trace_uv(record, look, hit.second, hit.third);
    let side = select(1.0, -1.0, hit.behind);

    var surface: TraceSurface;
    surface.position = ray_from + ray_along * hit.at;
    surface.behind = hit.behind;
    // The rows take the world to the mesh, so their transpose takes a normal back.
    let face = cross(bitcast<vec3<f32>>(edge_ab.xyz), bitcast<vec3<f32>>(edge_ac.xyz));
    surface.face = normalize(row_x * face.x + row_y * face.y + row_z * face.z) * side;
    let smooth_normal = trace_normal(corner.w) * (1.0 - hit.second - hit.third) + trace_normal(edge_ab.w) * hit.second + trace_normal(edge_ac.w) * hit.third;
    let turned = row_x * smooth_normal.x + row_y * smooth_normal.y + row_z * smooth_normal.z;
    let long = length(turned);
    surface.normal = select(surface.face, turned / max(long, 1.0e-20) * side, long > 1.0e-20);
    if ((tiles.y >> 16u) != TRACE_NO_TILE) {
        // How the picture's coordinates grow across the triangle, as pbr.wgsl's `bend_normal` has them.
        let box = bitcast<vec4<f32>>(trace_world[record + 6u]);
        let first_uv = unpack2x16unorm(look.x);
        let grow_ab = (unpack2x16unorm(look.y) - first_uv) * box.zw;
        let grow_ac = (unpack2x16unorm(look.z) - first_uv) * box.zw;
        let over_ab = cross(bitcast<vec3<f32>>(edge_ac.xyz), face);
        let over_ac = cross(face, bitcast<vec3<f32>>(edge_ab.xyz));
        let grow_u = over_ab * grow_ab.x + over_ac * grow_ac.x;
        let grow_v = over_ab * grow_ab.y + over_ac * grow_ac.y;
        let texel = trace_picture(tiles.y >> 16u, uv, vec4<f32>(0.5, 0.5, 1.0, 1.0)).rgb;
        surface.normal = trace_bend(
            surface.normal,
            row_x * grow_u.x + row_y * grow_u.y + row_z * grow_u.z,
            row_x * grow_v.x + row_y * grow_v.y + row_z * grow_v.z,
            texel,
            bitcast<f32>(tiles.z),
        );
    }

    let numbers = unpack2x16unorm(paint.w);
    var base = bitcast<vec3<f32>>(paint.xyz) * trace_picture(tiles.x & 0xffffu, uv, vec4<f32>(1.0)).rgb;
    if ((mesh.w & TRACE_PAINTED) != 0u) {
        base *= unpack4x8unorm(look.w).rgb;
    }
    let packed = trace_picture(tiles.y & 0xffffu, uv, vec4<f32>(1.0));
    surface.metallic = numbers.x * packed.b;
    surface.roughness = numbers.y * packed.g;
    surface.glow = bitcast<vec3<f32>>(shine.xyz) * trace_picture(tiles.x >> 16u, uv, vec4<f32>(1.0)).rgb;
    let unlit = (mesh.w & TRACE_UNLIT) != 0u;
    surface.base = select(base, vec3<f32>(0.0), unlit);
    surface.glow += select(vec3<f32>(0.0), base, unlit);
    return surface;
}

// Where a ray that leaves a surface starts: off it by more than the numbers there can be wrong.
fn trace_leave(surface: TraceSurface) -> vec3<f32> {
    let size = max(max(abs(surface.position.x), abs(surface.position.y)), abs(surface.position.z));
    return surface.position + surface.face * (2.0e-4 + size * 4.0e-6);
}

// ─── Lights ────────────────────────────────────────────────────────────────

const TRACE_LIGHT_WORDS: u32 = 4u;
// How far away a sun is, for a shadow ray.
const TRACE_SUN_FAR: f32 = 1.0e5;

// A light as it reaches a point nothing stands in front of.
struct TraceLight {
    // Unit, from the point to the light.
    toward: vec3<f32>,
    // How far it is; TRACE_SUN_FAR for a sun.
    reach: f32,
    // How much of that, the last of it, nothing is in the way of; 0 for a sun.
    near: f32,
    // What a surface that faces it receives: `light_radiance` in pbr.wgsl.
    color: vec3<f32>,
    // Half its size: metres, or for a sun the tangent of half its angle.
    size: f32,
    sun: bool,
    casts: bool,
};

fn trace_light(index: u32, position: vec3<f32>) -> TraceLight {
    let at = trace_frame.lights_at + index * TRACE_LIGHT_WORDS;
    let direction_kind = bitcast<vec4<f32>>(trace_world[at]);
    let color_intensity = bitcast<vec4<f32>>(trace_world[at + 1u]);
    let position_range = bitcast<vec4<f32>>(trace_world[at + 2u]);
    let params = bitcast<vec4<f32>>(trace_world[at + 3u]);
    var light: TraceLight;
    light.color = color_intensity.xyz * color_intensity.w;
    light.casts = params.z > 0.5;
    if (direction_kind.w < 0.5) {
        light.sun = true;
        light.toward = normalize(-direction_kind.xyz);
        light.reach = TRACE_SUN_FAR;
        light.size = tan(radians(clamp(params.w, 0.0, 10.0)) * 0.5);
    } else {
        let offset = position_range.xyz - position;
        light.reach = max(length(offset), 1.0e-4);
        light.toward = offset / light.reach;
        light.size = max(params.w, 0.0);
        var share = 1.0;
        if (position_range.w > 0.0) {
            let ratio = light.reach / position_range.w;
            let window = saturate(1.0 - ratio * ratio * ratio * ratio);
            share = window * window / (light.reach * light.reach + 1.0);
        }
        // Its shadow maps begin on the sides of a cube around it, a spot's on a plane before
        // it. The bulb it stands in is nearer than that.
        let ways = abs(light.toward);
        var ahead = max(max(ways.x, ways.y), ways.z);
        if (direction_kind.w > 1.5) {
            ahead = dot(-light.toward, normalize(direction_kind.xyz));
            share *= smoothstep(params.y, params.x, ahead);
        }
        light.near = trace_frame.lamp_near / max(ahead, 0.01);
        light.color *= share;
    }
    return light;
}

// Two directions square to `along` and to each other (Duff and others 2017).
fn trace_sides(along: vec3<f32>) -> mat2x3<f32> {
    let way = select(-1.0, 1.0, along.z >= 0.0);
    let fold = -1.0 / (way + along.z);
    let both = along.x * along.y * fold;
    return mat2x3<f32>(
        vec3<f32>(1.0 + way * along.x * along.x * fold, way * both, -way * along.x),
        vec3<f32>(both, way + along.y * along.y * fold, -along.y),
    );
}

// Whether `light` reaches `leaving`, by way of the point `across` of its disc
// (a point of the unit disc; the middle is where a light without a size is).
//
// One ray and one way out, whatever kind of light it is: with a ray and a `return`
// for each, Direct3D 12's old compiler makes path-traced pictures black
// (docs/RENDERING.md -> "Traps").
fn trace_lit(light: TraceLight, leaving: vec3<f32>, across: vec2<f32>) -> bool {
    var toward = light.toward;
    var reach = light.reach;
    if (light.size > 0.0) {
        let far_away = select(light.size, light.size * light.reach, light.sun);
        let offset = light.toward * light.reach + trace_sides(light.toward) * across * far_away;
        reach = length(offset);
        toward = offset / reach;
    }
    var lit = true;
    if (light.casts) {
        lit = !trace_blocked(leaving, toward, max(reach - light.near, 0.0));
    }
    return lit;
}

fn trace_most(word: u32) -> f32 {
    let bytes = trace_bytes(word);
    return max(max(bytes.x, bytes.y), max(bytes.z, bytes.w));
}

// Whether what a ray met is a lamp's glass: a small thing that glows, with a lamp in
// it or right beside it. Its glow is how the lamp looks. What it throws on others is
// the lamp's light: its own would count that twice, and by the few rays that find
// something so small.
fn trace_glass(instance: u32) -> bool {
    let record = instance * TRACE_INSTANCE_WORDS;
    let mesh = trace_world[record + 3u];
    if ((mesh.w & TRACE_SMALL_GLOW) == 0u) {
        return false;
    }
    let row_x = bitcast<vec4<f32>>(trace_world[record]);
    let row_y = bitcast<vec4<f32>>(trace_world[record + 1u]);
    let row_z = bitcast<vec4<f32>>(trace_world[record + 2u]);
    // The first node of its mesh's tree has the box around the mesh in it.
    let head = trace_geometry[mesh.x * 4u];
    let sides = trace_geometry[mesh.x * 4u + 1u];
    let depths = trace_geometry[mesh.x * 4u + 2u];
    let step = bitcast<vec3<f32>>(((head.www >> vec3<u32>(0u, 8u, 16u)) & vec3<u32>(255u)) << vec3<u32>(23u));
    let beside = trace_frame.lamp_near * vec3<f32>(length(row_x.xyz), length(row_y.xyz), length(row_z.xyz));
    let low = bitcast<vec3<f32>>(head.xyz) - beside;
    let high = low + beside * 2.0 + step * vec3<f32>(trace_most(sides.y), trace_most(sides.w), trace_most(depths.y));
    for (var index = trace_frame.sun_count; index < trace_frame.light_count; index++) {
        let lamp = vec4<f32>(bitcast<vec3<f32>>(trace_world[trace_frame.lights_at + index * TRACE_LIGHT_WORDS + 2u].xyz), 1.0);
        let at = vec3<f32>(dot(row_x, lamp), dot(row_y, lamp), dot(row_z, lamp));
        if (all(at >= low) && all(at <= high)) {
            return true;
        }
    }
    return false;
}
