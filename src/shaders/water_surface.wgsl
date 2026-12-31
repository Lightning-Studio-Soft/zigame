// Where the eye meets a water one sees into (docs/RENDERING.md -> "How the surface
// is found"). After `water.wgsl`. One triangle over the picture: every pixel goes
// along its own ray to the surface, so a sea reaches the horizon, its edge against
// the lens is as sharp as the picture, and no grid has to carry the waves.
//
// What comes after says how high the surface is (`water_lifted`), how it leans
// (`water_leans`) and what is seen of it (`water`): the engine's own, or a project's.

/// What a project's `fn water(in: Water) -> vec4<f32>` is told of its pixel.
struct Water {
    /// Whether the eye meets the surface here, before anything that stands in its way.
    met: bool,
    /// Whether that is from below.
    below: bool,
    /// Where in the world it does; what stands there where it does not.
    world_position: vec3<f32>,
    /// Metres from the eye to that place.
    distance: f32,
    /// The way the surface faces there, out of the water, whichever side is seen.
    normal: vec3<f32>,
    /// How uneven it stays by the large waves that are too far off to be drawn.
    uneven: f32,
    /// From the eye on, of length one.
    ray: vec3<f32>,
    /// Metres of the surface that a pixel covers.
    footprint: f32,
    /// The place in the picture, 0 to 1 from its upper left corner, and a pixel of it.
    uv: vec2<f32>,
    pixel_size: vec2<f32>,
    /// The picture here without the water, as light.
    color: vec3<f32>,
    /// What stands there: where, how many metres from the eye, and whether that is
    /// only the sky.
    behind_position: vec3<f32>,
    behind_distance: f32,
    sky: bool,
    /// Metres of water over the eye; less than 0 for an eye over the water.
    eye_depth: f32,
    /// Seconds on the scene's clock.
    time: f32,
    camera_position: vec3<f32>,
    /// The pixel as the lights are looked up by it: its place and depth.
    pixel: vec4<f32>,
};

/// The way one pixel looks, and how the water has it: along, over its rest and across.
struct WaterPath {
    from_world: vec3<f32>,
    way_world: vec3<f32>,
    from_water: vec3<f32>,
    way_water: vec3<f32>,
};

fn water_path(uv: vec2<f32>) -> WaterPath {
    let near = water_data.near_from.xyz + water_data.near_x.xyz * uv.x + water_data.near_y.xyz * uv.y;
    let far = water_data.far_from.xyz + water_data.far_x.xyz * uv.x + water_data.far_y.xyz * uv.y;
    let start = scene.camera_pos + near;
    let way = normalize(far - near);
    return WaterPath(start, way, water_within(start), vec3<f32>(dot(water_data.along.xyz, way), dot(water_data.over.xyz, way), dot(water_data.across.xyz, way)));
}

/// A place in the world as the water has it.
fn water_within(place: vec3<f32>) -> vec3<f32> {
    let at = vec4<f32>(place, 1.0);
    return vec3<f32>(dot(water_data.along, at), dot(water_data.over, at), dot(water_data.across, at));
}

/// How wide a pixel is `far` metres off.
fn water_pixel(far: f32) -> f32 {
    return water_data.lens.x * far + water_data.lens.y;
}

/// The picture's depth at `place`, and one over what it was divided by. By how far ahead
/// of the eye that is, and not by the scene's own matrix: kilometres from the world's
/// middle its two halves are each rounded to a millimetre, and before a lens of ten
/// centimetres that is a hundredth of every distance.
fn water_depth_at(place: vec3<f32>) -> vec2<f32> {
    let ahead = dot(place - scene.camera_pos, water_data.forward.xyz);
    let over = water_data.deep.z + water_data.deep.w * ahead;
    return vec2<f32>(clamp((water_data.deep.x + water_data.deep.y * ahead) / over, 0.0, 1.0), 1.0 / over);
}

/// Metres over the surface `far` along `path`, less than 0 under it.
fn water_over(path: WaterPath, far: f32) -> f32 {
    let at = path.from_water + path.way_water * far;
    let world = path.from_world + path.way_world * far;
    return at.y - water_lifted(at.xz, world.xz, water_pixel(far));
}

/// Metres of water over `place`, less than 0 over the surface.
fn water_deep(place: vec3<f32>) -> f32 {
    let at = water_within(place);
    return water_lifted(at.xz, place.xz, 0.0) - at.y;
}

const WATER_STEPS: u32 = 48u;
const WATER_HALVINGS: u32 = 7u;
/// Near enough: a quarter of what a pixel covers of the surface.
const WATER_NEAR_ENOUGH: f32 = 0.25;

/// Metres along `path` to the surface, for an eye outside of all its waves that looks
/// down (or up) more steeply than they `rises`, metres a metre of the way: such a ray meets
/// them once, wherever it is, so nothing has to be searched. From where the water would be at
/// rest, by how far off that is and how fast it nears: two or three looks in place of
/// thirteen, and one where the water is at rest.
fn water_straight_to(path: WaterPath, rises: f32) -> f32 {
    let down = path.way_water.y;
    let enough = WATER_NEAR_ENOUGH / (abs(down) + rises);
    var at = -path.from_water.y / down;
    var over = water_over(path, at);
    var rate = down;
    for (var i: u32 = 0u; i < 6u; i = i + 1u) {
        let step = -over / rate;
        let next = at + step;
        if (abs(step) < enough * water_pixel(next)) {
            return next;
        }
        let there = water_over(path, next);
        rate = clamp((there - over) / step, down - rises, down + rises);
        at = next;
        over = there;
    }
    return at - over / rate;
}

/// Metres along `path` to where it first comes through the surface, and .y whether
/// from below. .x is less than 0 where it does not before `limit`.
fn water_meets(path: WaterPath, limit: f32) -> vec2<f32> {
    // Into the box the surface never leaves, and out of it.
    let box_low = vec3<f32>(-water_data.reach.x, -water_data.reach.z, -water_data.reach.y);
    let box_high = vec3<f32>(water_data.reach.x, water_data.reach.w, water_data.reach.y);
    let way = select(path.way_water, vec3<f32>(1e-7), abs(path.way_water) < vec3<f32>(1e-7));
    let one = (box_low - path.from_water) / way;
    let other = (box_high - path.from_water) / way;
    let first = min(one, other);
    let last = max(one, other);
    var low = max(max(first.x, first.y), max(first.z, 0.0));
    let end = min(min(last.x, last.y), min(last.z, limit));
    let nowhere = vec2<f32>(-1.0, 0.0);
    if (low >= end) {
        return nowhere;
    }
    let rises = water_data.lens.w * length(path.way_water.xz);
    // A file's own surface may have a wall in it, and is searched for.
    let is_known = water_data.forward.w > 0.0;
    let from_over = path.from_water.y > water_data.reach.w && path.way_water.y < 0.0;
    let from_under = path.from_water.y < -water_data.reach.z && path.way_water.y > 0.0;
    if (is_known && (from_over || from_under) && abs(path.way_water.y) > 1.02 * rises) {
        let found = water_straight_to(path, rises);
        return select(nowhere, vec2<f32>(found, select(0.0, 1.0, from_under)), found >= low && found < end);
    }
    var before = water_over(path, low);
    let side = select(-1.0, 1.0, before >= 0.0);
    before = before * side;
    // No faster than this does it come nearer.
    let nears = rises - side * way.y;
    if (nears <= 0.0) {
        return nowhere;
    }
    // As far as it is sure to be free at least, and on where that is next to nothing:
    // a crest thinner than a step so far off is thinner than a pixel.
    let march = water_data.march;
    var high = low;
    var after = 1.0;
    var longest = 4.0 * march.x;
    for (var i: u32 = 0u; i < WATER_STEPS; i = i + 1u) {
        let late = max(f32(i) - 20.0, 0.0);
        let far = min(max(before / nears, march.x + march.y * low), longest) + march.z * late * late;
        longest = longest * march.w + march.x + march.y * low;
        high = min(end, low + far);
        after = side * water_over(path, high);
        if (after <= 0.0 || high >= end) {
            break;
        }
        low = high;
        before = after;
    }
    if (after > 0.0 && high < end) {
        high = end;
        after = side * water_over(path, high);
    }
    if (after > 0.0) {
        return nowhere;
    }
    // Where the line between both ends crosses it, and every third time their middle, until
    // one of them is so near that no pixel tells.
    let enough = select(0.0, WATER_NEAR_ENOUGH * water_pixel(low) / (abs(path.way_water.y) + rises), is_known);
    for (var i: u32 = 0u; i < WATER_HALVINGS; i = i + 1u) {
        if ((high - low) * min(before, -after) <= enough * (before - after)) {
            break;
        }
        let share = select(clamp(before / max(before - after, 1e-9), 0.04, 0.96), 0.5, i % 3u == 2u);
        let middle = mix(low, high, share);
        let there = side * water_over(path, middle);
        if (there > 0.0) {
            low = middle;
            before = there;
        } else {
            high = middle;
            after = there;
        }
    }
    return vec2<f32>(mix(low, high, before / max(before - after, 1e-9)), select(0.0, 1.0, side < 0.0));
}

/// All that is known of the pixel at `position`.
fn water_at(position: vec4<f32>) -> Water {
    var out: Water;
    out.pixel_size = water_data.size.zw;
    out.uv = position.xy * out.pixel_size;
    out.time = scene.time;
    out.camera_position = scene.camera_pos;
    out.eye_depth = water_deep(scene.camera_pos);
    out.color = water_picture(out.uv);
    let path = water_path(out.uv);
    out.ray = path.way_world;
    let behind = water_floor(out.uv);
    out.behind_position = behind.xyz;
    out.sky = behind.w >= 1.0;
    let to_start = length(path.from_world - scene.camera_pos);
    let limit = select(max(dot(behind.xyz - path.from_world, path.way_world), 0.0), 1e9, out.sky);
    out.behind_distance = limit + to_start;
    let found = water_meets(path, limit);
    out.met = found.x >= 0.0;
    out.below = found.y > 0.5;
    out.world_position = behind.xyz;
    out.distance = out.behind_distance;
    out.normal = vec3<f32>(0.0, 1.0, 0.0);
    out.pixel = vec4<f32>(position.xy, behind.w, 1.0);
    if (out.met) {
        let at = path.from_water + path.way_water * found.x;
        out.world_position = path.from_world + path.way_world * found.x;
        out.distance = found.x + to_start;
        let wide = water_pixel(out.distance);
        // By the surface at rest first: what a wave shows depends on how much of it a pixel covers.
        let flat_facing = max(abs(path.way_water.y), 0.004);
        let leans = water_leans(at.xz, out.world_position.xz, 0.5 * wide * (1.0 + 1.0 / flat_facing));
        out.normal = normalize(water_data.over.xyz - water_data.along.xyz * leans.x - water_data.across.xyz * leans.y);
        out.uneven = leans.z;
        out.footprint = 0.5 * wide * (1.0 + 1.0 / max(abs(dot(path.way_world, out.normal)), 0.004));
        out.pixel = vec4<f32>(position.xy, water_depth_at(out.world_position));
    }
    return out;
}

@vertex
fn vs_water(@builtin(vertex_index) index: u32) -> @builtin(position) vec4<f32> {
    let corner = vec2<f32>(f32((index << 1u) & 2u), f32(index & 2u));
    return vec4<f32>(corner * 2.0 - 1.0, 0.0, 1.0);
}

struct WaterDrawn {
    @location(0) color: vec4<f32>,
    /// Of the surface, so what is drawn after it knows how far off it is.
    @builtin(frag_depth) depth: f32,
};

fn water_drawn(position: vec4<f32>) -> WaterDrawn {
    let in = water_at(position);
    let shown = water(in);
    if (shown.a <= 0.0) {
        discard;
    }
    // The land keeps the depth it has.
    return WaterDrawn(vec4<f32>(mix(in.color, shown.rgb, min(shown.a, 1.0)), 1.0), in.pixel.z);
}

@fragment
fn fs_water(@builtin(position) position: vec4<f32>) -> WaterDrawn {
    var drawn = water_drawn(position);
    let color = pow(saturate(aces_filmic(drawn.color.rgb)), vec3<f32>(1.0 / 2.2));
    drawn.color = vec4<f32>(air_smooth(color, position), 1.0);
    return drawn;
}

@fragment
fn fs_water_hdr(@builtin(position) position: vec4<f32>) -> WaterDrawn {
    return water_drawn(position);
}
