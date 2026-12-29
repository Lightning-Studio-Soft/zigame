// Air that light shines through (docs/RENDERING.md → "Air that light shines
// through"): two compute passes over a grid shaped like the view.
//
// `cs_light` asks every cell how much fog it holds (by height, by noise the
// wind carries, by the `FogVolume`s around it) and how much light that fog
// sends to the camera: the sun through its shadow cascades, the lights of the
// cell's cluster through the shadow maps they have, and the light from all
// around. `cs_sum` steadies that with the frame before, held to what the
// cell's neighbours show now so nothing leaves a trail, and adds it up away
// from the camera into the atlas every scene shader reads (`environment.wgsl`,
// `air_at`).
//
// Concatenated after `scene_uniforms.wgsl`, `environment.wgsl` and
// `light_probes.wgsl`: group 0 is a compute twin of the scene's, without the
// atlas. `environment/air.zig` is the CPU twin of the formulas.

/// Where something moved of late, and the light it stands before (gpu/air_moves.zig).
struct AirMove {
    low: vec4<f32>,
    high: vec4<f32>,
    // The way to the sun, .w 0; or where a lamp is, .w 1.
    light: vec4<f32>,
};

struct AirParams {
    // The rays through the grid (`Rays` in `environment/air.zig`): .xyz the camera,
    // .w 1 when all of them go its way (orthographic).
    eye: vec4<f32>,
    // .xyz the camera's forward axis.
    forward: vec4<f32>,
    // .xyz in the middle of the picture, and what a whole NDC x and y add to it.
    ray_middle: vec4<f32>,
    ray_across: vec4<f32>,
    ray_up: vec4<f32>,
    previous_view_proj: mat4x4<f32>,
    // .xyz cells; .w samples a cell takes that the frame before did not see.
    cells: vec4<u32>,
    // .xyz this frame's place in a cell, .w the share the frame before keeps.
    jitter: vec4<f32>,
    // .rgb the air's colour, .w the noise's strength.
    color: vec4<f32>,
    // .xyz how far the wind has carried the noise, .w its size in metres.
    wind: vec4<f32>,
    // .xyz the previous camera, .w the local lights' strength.
    previous_eye: vec4<f32>,
    // .xyz its forward axis, .w its reach.
    previous_forward: vec4<f32>,
    // .x volumes, .y ambient strength, .z how many of `moves` there are, .w the share
    // the frame before keeps behind them.
    others: vec4<f32>,
    // .x points of the sun's map a cell asks in place of its blocks (a test's; 0: none),
    // .y blocks along that map (air_sheet.wgsl; 0: none). Where this frame has drawn the depth of what hides the
    // most (air_seen.wgsl), .z and .w say what that depth is at a view depth (`behind_all` in air_sun.wgsl). 0 and
    // 0 elsewhere: every cell asks for all of itself.
    sun_map: vec4<f32>,
    // Of each layer of the sun's map: .xy from a place in it to the one in the sheet of its blocks. A
    // quarter of them may be of an older map (gpu/air_block_turns.zig): what to add then, across, down and
    // in depth, each a vector to take times the place from the middle of the layer, and 1.
    sheet_shift: array<vec4<f32>, 4>,
    sheet_turned: array<vec4<f32>, 48>,
    // Last: they are written when the frame's shadow maps are planned.
    moves: array<AirMove, 8>,
};

struct AirVolume {
    row_x: vec4<f32>,
    row_y: vec4<f32>,
    row_z: vec4<f32>,
    // .xyz the middle, .w the radius of a ball around it.
    bounds: vec4<f32>,
    // .rgb colour, .w density.
    medium: vec4<f32>,
    // .x 1 = sphere, .y softness.
    shape: vec4<f32>,
};

@group(1) @binding(0) var<uniform> air: AirParams;

/// The ray at `uv` (0 … 1, y down): the way for a metre of view depth, or, before
/// an orthographic camera, from the camera to where it begins.
fn cell_ray(uv: vec2<f32>) -> vec3<f32> {
    let ndc = vec2<f32>(uv.x * 2.0 - 1.0, 1.0 - uv.y * 2.0);
    return air.ray_middle.xyz + air.ray_across.xyz * ndc.x + air.ray_up.xyz * ndc.y;
}

/// The world point at `uv` and view `depth`. ⚠ Never by way of the far plane,
/// which 32 bits cannot place: every cell would swim as the camera turns.
fn cell_point(uv: vec2<f32>, depth: f32) -> vec3<f32> {
    let ray = cell_ray(uv);
    if (air.eye.w > 0.5) {
        return air.eye.xyz + (ray + air.forward.xyz * depth);
    }
    return air.eye.xyz + ray * depth;
}

/// Where the frame before kept `point`: .xyz in its grid (0 … 1), .w 0 when it
/// did not see the point.
fn seen_before(point: vec3<f32>) -> vec4<f32> {
    if (air.jitter.w <= 0.0) {
        return vec4<f32>(0.0);
    }
    let depth = dot(point - air.previous_eye.xyz, air.previous_forward.xyz);
    let clip = air.previous_view_proj * vec4<f32>(point, 1.0);
    if (depth <= 0.0 || depth >= air.previous_forward.w || clip.w <= 0.0) {
        return vec4<f32>(0.0);
    }
    let ndc = clip.xy / clip.w;
    if (any(abs(ndc) > vec2<f32>(1.0))) {
        return vec4<f32>(0.0);
    }
    let slice = log(1.0 + depth / air.previous_forward.w * (exp(AIR_CURVE) - 1.0)) / AIR_CURVE;
    return vec4<f32>(ndc.x * 0.5 + 0.5, 0.5 - ndc.y * 0.5, slice, 1.0);
}

// ─── What is in a cell ──────────────────────────────────────────────────────

@group(1) @binding(1) var<storage, read> volumes: array<AirVolume, 128>;
@group(1) @binding(2) var light_out: texture_storage_3d<rgba16float, write>;

fn lattice(at: vec3<i32>) -> f32 {
    // The lattice repeats every 256 cells, as `windOffset` does.
    let wrapped = vec3<u32>(at & vec3<i32>(255));
    var hash = (wrapped.x * 1597334677u) ^ (wrapped.y * 3812015801u) ^ (wrapped.z * 2798796415u);
    hash = (hash ^ (hash >> 15u)) * 2246822519u;
    hash = hash ^ (hash >> 13u);
    return f32(hash & 0xffffu) / 65535.0;
}

fn value_noise(point: vec3<f32>) -> f32 {
    let cell = floor(point);
    let base = vec3<i32>(cell);
    let t = point - cell;
    let s = t * t * (3.0 - 2.0 * t);
    let low = mix(
        mix(lattice(base), lattice(base + vec3<i32>(1, 0, 0)), s.x),
        mix(lattice(base + vec3<i32>(0, 1, 0)), lattice(base + vec3<i32>(1, 1, 0)), s.x), s.y);
    let high = mix(
        mix(lattice(base + vec3<i32>(0, 0, 1)), lattice(base + vec3<i32>(1, 0, 1)), s.x),
        mix(lattice(base + vec3<i32>(0, 1, 1)), lattice(base + vec3<i32>(1, 1, 1)), s.x), s.y);
    return mix(low, high, s.z);
}

/// How much thicker or thinner the noise makes the air: 1 on average.
fn drift(point: vec3<f32>) -> f32 {
    if (air.color.w <= 0.0) {
        return 1.0;
    }
    let at = (point - air.wind.xyz) / air.wind.w;
    let cloud = value_noise(at) * 0.65 + value_noise(at * 2.0 + 17.0) * 0.35;
    // Value noise keeps near its middle: stretched, so that gaps open.
    let shaped = saturate((cloud - 0.5) * 2.2 + 0.5);
    return max(1.0 + air.color.w * (shaped * 2.0 - 1.0), 0.0);
}

var<workgroup> near_volumes: array<atomic<u32>, 4>;

/// How much of volume `index` stands at `point`.
fn volume_share(index: u32, point: vec3<f32>) -> f32 {
    let at = vec4<f32>(point, 1.0);
    let volume = volumes[index];
    let local = vec3<f32>(dot(volume.row_x, at), dot(volume.row_y, at), dot(volume.row_z, at));
    let edge = max(volume.shape.y, 0.001);
    if (volume.shape.x > 0.5) {
        return 1.0 - smoothstep(1.0 - edge, 1.0, length(local));
    }
    let sides = 1.0 - smoothstep(vec3<f32>(1.0 - edge), vec3<f32>(1.0), abs(local));
    return sides.x * sides.y * sides.z;
}

/// The fog at `point`: .rgb what it scatters per metre, .w what it takes away.
fn fog_at(point: vec3<f32>, masks: vec4<u32>) -> vec4<f32> {
    let base = air_density(point.y) * drift(point);
    var color = air.color.rgb * base;
    var added = base;
    var taken = 0.0;
    for (var word = 0u; word < 4u; word = word + 1u) {
        var left = masks[word];
        while (left != 0u) {
            let bit = firstTrailingBit(left);
            left = left & (left - 1u);
            let index = word * 32u + bit;
            let density = volumes[index].medium.w * volume_share(index, point);
            if (density > 0.0) {
                color = color + volumes[index].medium.rgb * density;
                added = added + density;
            } else {
                taken = taken - density;
            }
        }
    }
    let total = max(added - taken, 0.0);
    return vec4<f32>(color * (total / max(added, 1e-9)), total);
}

/// The fog per metre in a cell, all over it: `cell` is `uv` of its middle and the depths it lies between. Of
/// a mist that ends within a metre the middle of a cell far away tells nothing, and the picture shows the
/// slices of cells as stripes.
fn density_in_cell(cell: vec4<f32>) -> f32 {
    let depth = (cell.z + cell.w) * 0.5;
    let middle = cell_point(cell.xy, depth).y;
    let along = abs(cell_point(cell.xy, cell.w).y - cell_point(cell.xy, cell.z).y);
    let aside = abs(cell_point(cell.xy + vec2<f32>(0.0, 1.0 / f32(air.cells.y)), depth).y - middle)
        + abs(cell_point(cell.xy + vec2<f32>(1.0 / f32(air.cells.x), 0.0), depth).y - middle);
    if ((along + aside) * env.air_medium.z < 0.25) {
        return air_density(middle);
    }
    // All along the longer of the two, at three places (Gauss's) of the other.
    let half = max(along, aside) * 0.5;
    let out = min(along, aside) * 0.3873;
    return (air_optical_depth(middle - half, middle + half, 1.0) * 8.0
        + (air_optical_depth(middle - out - half, middle - out + half, 1.0) + air_optical_depth(middle + out - half, middle + out + half, 1.0)) * 5.0) / 18.0;
}

// ─── What lights it ─────────────────────────────────────────────────────────

/// The sun at `point`: one comparison in the cascade it falls in.
fn sun_reaches(point: vec3<f32>) -> f32 {
    if (shadow_data.sun_enabled == 0u) {
        return 1.0;
    }
    let count = clamp(shadow_data.cascade_count, 1u, 4u);
    var index = 0u;
    if (count > 1u) {
        let depth = dot(point - scene.camera_pos, shadow_data.camera_forward.xyz);
        index = count;
        for (var i = 0u; i < count; i = i + 1u) {
            if (depth <= shadow_data.cascade_splits[i]) {
                index = i;
                break;
            }
        }
        if (index >= count) {
            return 1.0;
        }
    }
    let clip = shadow_data.cascade_view_proj[index] * vec4<f32>(point, 1.0);
    let at = clip.xyz / clip.w;
    let uv = vec2<f32>(at.x * 0.5 + 0.5, -at.y * 0.5 + 0.5);
    if (any(uv < vec2<f32>(0.0)) || any(uv > vec2<f32>(1.0)) || at.z < 0.0 || at.z > 1.0) {
        return 1.0;
    }
    // A kept map goes round its layer: `sun_lit` in pbr.wgsl.
    let half_texel = 0.5 / f32(textureDimensions(sun_shadow_map).x);
    let inside = clamp(uv, vec2<f32>(half_texel), vec2<f32>(1.0 - half_texel)) + shadow_data.cascade_offsets[index].xy;
    return textureSampleCompareLevel(sun_shadow_map, shadow_wrap_sampler, inside, i32(index), at.z - 0.02 / shadow_data.cascade_params[index].y);
}

fn map_of(owners: array<vec4<u32>, 2>, count: u32, light: u32) -> i32 {
    var maps = owners;
    for (var i = 0u; i < min(count, 8u); i = i + 1u) {
        if (maps[i / 4u][i % 4u] == light) {
            return i32(i);
        }
    }
    return -1;
}

/// How much of a light with maps in the atlas (docs/RENDERING.md -> "More
/// lights with shadows") reaches a point in the air, by its maps of now or
/// those before. One tap: the cells blur it as they blur everything.
fn atlas_reaches(entry: i32, latest: bool, point: vec3<f32>, spot: bool) -> f32 {
    let at = shadow_atlas_at(entry, latest, spot, point);
    if (at.distance == 0.0) {
        return 1.0;
    }
    let lens = shadow_atlas.lights[entry].lens;
    // Two centimetres before the point.
    let bias = 0.02 * lens.x / at.distance;
    let depth = lens.y * (at.distance - lens.x - bias) / (at.distance * (lens.y - lens.x));
    return shadow_atlas_tap(at.uv, at.place, at.page, depth);
}

fn lamp_reaches(light: GpuLight, index: u32, point: vec3<f32>, spot: bool) -> f32 {
    if (light.params.z < 0.5) {
        return 1.0;
    }
    if (shadow_atlas.head.x != 0u) {
        let entry = shadow_atlas_entry(index);
        if (entry < 0) {
            return 1.0;
        }
        let blend = shadow_atlas.lights[entry].position_blend.w;
        let now = atlas_reaches(entry, true, point, spot);
        if (blend >= 1.0) {
            return now;
        }
        return mix(atlas_reaches(entry, false, point, spot), now, blend);
    }
    if (spot) {
        let map = map_of(shadow_data.spot_indices, shadow_data.spot_count, index);
        if (map < 0) {
            return 1.0;
        }
        let clip = shadow_data.spot_view_proj[map] * vec4<f32>(point, 1.0);
        if (clip.w <= 0.0) {
            return 1.0;
        }
        let at = clip.xyz / clip.w;
        let uv = vec2<f32>(at.x * 0.5 + 0.5, -at.y * 0.5 + 0.5);
        if (any(uv < vec2<f32>(0.0)) || any(uv > vec2<f32>(1.0)) || at.z > 1.0) {
            return 1.0;
        }
        return textureSampleCompareLevel(spot_shadow_maps, shadow_sampler, uv, map, at.z - lamp_shadow_bias(0.0005, 0.02, shadow_data.spot_params[map].y, shadow_data.spot_params[map].z, clip.w));
    }
    let map = map_of(shadow_data.light_indices, shadow_data.local_shadow_count, index);
    if (map < 0) {
        return 1.0;
    }
    let away = point - light.position_range.xyz;
    let axis = max(max(abs(away.x), abs(away.y)), abs(away.z));
    let far = max(light.position_range.w, 0.2);
    if (axis <= POINT_SHADOW_NEAR || axis >= far) {
        return 1.0;
    }
    let depth = far * (axis - POINT_SHADOW_NEAR) / (axis * (far - POINT_SHADOW_NEAR));
    return textureSampleCompareLevel(point_shadow_maps, shadow_sampler, normalize(away), map, depth - lamp_shadow_bias(0.002, 0.02, POINT_SHADOW_NEAR, far, axis));
}

/// The cluster a cell reads its lights from: `get_cluster_index` in pbr.wgsl,
/// from a view depth.
fn cluster_of(uv: vec2<f32>, depth: f32) -> u32 {
    let tiles = vec2<f32>(f32(scene.cluster_x), f32(scene.cluster_y));
    let tile = min(vec2<u32>(uv * tiles), vec2<u32>(scene.cluster_x - 1u, scene.cluster_y - 1u));
    let near = max(scene.cluster_z_near, 0.0) + 9.5;
    let slice = u32(f32(scene.cluster_z) * log(max(depth, near) / near) / scene.cluster_log_ratio);
    return tile.x + tile.y * scene.cluster_x + min(slice, scene.cluster_z - 1u) * scene.cluster_x * scene.cluster_y;
}

/// Whether nothing but the sun lights the cluster of a point: no lamp.
fn only_the_sun(uv: vec2<f32>, depth: f32) -> bool {
    let cluster = cluster_offsets[cluster_of(uv, depth)];
    var lamps = 0u;
    for (var i = 0u; i < cluster.count; i = i + 1u) {
        lamps = lamps + select(1u, 0u, lights[cluster_light_indices[cluster.offset + i]].direction_kind.w < 0.5);
    }
    return lamps == 0u;
}

/// The light from all around at a point in the air. The one place the air asks
/// for it: the sky's mean, and where light bounces what the probes know instead,
/// so that a closed room has no fog that glows with the sky.
fn light_around(point: vec3<f32>) -> vec3<f32> {
    let sky = max(env.sh[0].rgb * 0.282095, vec3<f32>(0.0)) * env.lighting.y;
    if (!PROBE_LIT) {
        return sky * air.others.y;
    }
    let found = probe_mean(point);
    let light = found.rgb + sky * found.w;
    if (probe_lacks() > 0.0) {
        return probe_comes(light, sky) * air.others.y;
    }
    return light * air.others.y;
}

/// The light one unit of fog at `point` sends to the camera, `around` of it from
/// all around. `blur` is half the cell's size: a lamp inside a cell lights all of
/// it, not one point.
fn light_at(point: vec3<f32>, uv: vec2<f32>, depth: f32, blur: f32, around: vec3<f32>) -> vec3<f32> {
    let forward = env.air_forward.w;
    // The cell's own ray, never the way from the camera to the point: far from the
    // middle of the world 32 bits put a near point on the camera itself, no way
    // leads there, and its cell would be a speck of blinding light.
    var ray = normalize(cell_ray(uv));
    if (scene.orthographic == 1u) {
        ray = env.air_forward.xyz;
    }
    var sum = around;
    let cluster = cluster_offsets[cluster_of(uv, depth)];
    for (var i = 0u; i < cluster.count; i = i + 1u) {
        let index = cluster_light_indices[cluster.offset + i];
        let light = lights[index];
        let kind = u32(light.direction_kind.w);
        var strength = light.color_intensity.xyz * light.color_intensity.w * air.previous_eye.w;
        if (kind == 0u) {
            let onward = normalize(light.direction_kind.xyz);
            var lit = 1.0;
            if (light.params.z > 0.5) {
                // The share of the cell, where the sun's map is cut into blocks; else this point of it.
                if (air.sun_map.x + air.sun_map.y > 0.0 && !sun_unseen) {
                    lit = sun_here();
                } else {
                    lit = sun_reaches(point);
                }
            }
            lit = lit * env_cloud_shade(point, -onward);
            if (lit > 0.0) {
                sum = sum + strength * (lit * air_phase(-dot(ray, onward), forward));
            }
            continue;
        }
        let from_lamp = point - light.position_range.xyz;
        let distance = max(length(from_lamp), 0.001);
        let range = light.position_range.w;
        let ratio = min(distance / max(range, 0.001), 1.0);
        let window = 1.0 - ratio * ratio * ratio * ratio;
        let spread = max(distance, blur);
        var share = window * window / (spread * spread + 1.0);
        let onward = from_lamp / distance;
        if (kind == 2u) {
            share = share * smoothstep(light.params.y, light.params.x, dot(onward, normalize(light.direction_kind.xyz)));
        }
        if (share <= 1e-5) {
            continue;
        }
        share = share * lamp_reaches(light, index, point, kind == 2u);
        sum = sum + strength * (share * air_phase(-dot(ray, onward), forward));
    }
    return sum;
}

/// A place of its own for every cell to begin at (a PCG hash of three words):
/// with one place for all, a shadow's edge steps across the picture cell by
/// cell, in stripes.
fn cell_offset(cell: vec3<u32>) -> vec3<f32> {
    var hash = cell * 1664525u + 1013904223u;
    hash.x = hash.x + hash.y * hash.z;
    hash.y = hash.y + hash.z * hash.x;
    hash.z = hash.z + hash.x * hash.y;
    hash = hash ^ (hash >> vec3<u32>(16u));
    hash.x = hash.x + hash.y * hash.z;
    hash.y = hash.y + hash.z * hash.x;
    hash.z = hash.z + hash.x * hash.y;
    return vec3<f32>(hash >> vec3<u32>(8u)) / 16777216.0;
}

/// Points spread through a cell from `start`: the plastic number's sequence.
fn spread_in_cell(start: vec3<f32>, index: u32) -> vec3<f32> {
    return fract(start + f32(index) * vec3<f32>(0.8191725, 0.6710436, 0.5497005));
}

@compute @workgroup_size(4, 4, 4)
fn cs_light(
    @builtin(global_invocation_id) cell: vec3<u32>,
    @builtin(workgroup_id) group: vec3<u32>,
    @builtin(local_invocation_index) place: u32,
) {
    // Which volumes come near these 64 cells: each cell asks two.
    if (place < 4u) {
        atomicStore(&near_volumes[place], 0u);
    }
    workgroupBarrier();
    let cells = vec3<f32>(air.cells.xyz);
    let volume_count = u32(air.others.x);
    if (volume_count > 0u) {
        let low = vec3<f32>(group * 4u) / cells;
        let high = min(vec3<f32>(group * 4u + 4u) / cells, vec3<f32>(1.0));
        let near = air_slice_depth(low.z);
        let far = air_slice_depth(high.z);
        let middle = cell_point((low.xy + high.xy) * 0.5, (near + far) * 0.5);
        var reach = 0.0;
        for (var corner = 0u; corner < 8u; corner = corner + 1u) {
            let uv = select(low.xy, high.xy, vec2<bool>((corner & 1u) != 0u, (corner & 2u) != 0u));
            reach = max(reach, distance(middle, cell_point(uv, select(near, far, (corner & 4u) != 0u))));
        }
        for (var index = place; index < volume_count; index = index + 64u) {
            let bounds = volumes[index].bounds;
            if (distance(bounds.xyz, middle) < bounds.w + reach) {
                atomicOr(&near_volumes[index / 32u], 1u << (index % 32u));
            }
        }
    }
    workgroupBarrier();
    if (any(cell >= air.cells.xyz)) {
        return;
    }
    let masks = vec4<u32>(
        atomicLoad(&near_volumes[0]), atomicLoad(&near_volumes[1]),
        atomicLoad(&near_volumes[2]), atomicLoad(&near_volumes[3]));
    var sum = vec4<f32>(0.0);
    let middle = (vec3<f32>(cell) + 0.5) / cells;
    let ahead = air_slice_depth(middle.z);
    // Where the sun's map is cut into blocks (`air_quality` high):
    // in plain fog, no volume and no lumps, that only the sun and the sky light, a cell's middle says what
    // is in all of it, for which share of it the sun reaches the cell knows (`sun_here`). Nothing there is a
    // matter of chance: it shows what is there now, and the sign of its fog says so (`steadied`).
    let plain = SUN_BY_CELL && air.sun_map.y > 0.0 && air.sun_map.x < 1.0 && air.color.w <= 0.0 && all(masks == vec4<u32>(0u)) && only_the_sun(middle.xy, ahead);
    // Nobody sees what lies behind this frame's walls: one point of it says enough. A wall is not shown the light of the
    // cell it stands in either (`cs_sum`), but for the first.
    sun_unseen = plain && behind_all(cell.xy, air_slice_depth((f32(cell.z) + select(1.0, 0.0, cell.z == 0u)) / cells.z));
    // Two samples elsewhere where the frame before helps out, more where it cannot. With
    // one, a cell at a lamp's shadow's edge and all around it say "dark" by chance
    // now and then, and lose what they remember.
    var samples = 1u;
    if (!plain) {
        samples = select(max(air.cells.w, 2u), 2u, seen_before(cell_point(middle.xy, ahead)).w > 0.5);
    }
    let start = air.jitter.xyz + cell_offset(cell);
    // Asked for once a cell, and only where there is fog: it changes over metres. At the cell's near end:
    // where a wall goes through the cell, that is on the camera's side of it.
    var around = vec4<f32>(0.0);
    // Of the first slice only its near part (below).
    sun_asked_of(middle.xy, air_slice_depth(f32(cell.z) / cells.z), air_slice_depth((f32(cell.z) + select(1.0, 0.25, cell.z == 0u)) / cells.z));
    for (var i = 0u; i < samples; i = i + 1u) {
        var place = spread_in_cell(start, i);
        if (samples == 2u) {
            // Across the cell from the first; the next step is the next frame's.
            place = fract(start + f32(i) * 0.5);
        }
        if (plain) {
            place = vec3<f32>(0.5);
        }
        if (cell.z == 0u) {
            // The first slice has none in front to stand in for it at a
            // surface (`cs_sum`): only its near part is looked at.
            place.z = place.z * 0.25;
        }
        let at = (vec3<f32>(cell) + place) / cells;
        let depth = air_slice_depth(at.z);
        let point = cell_point(at.xy, depth);
        var fog: vec4<f32>;
        if (plain) {
            fog = vec4<f32>(air.color.rgb, 1.0) * density_in_cell(sun_cell);
        } else {
            fog = fog_at(point, masks);
        }
        if (fog.w > 1e-7) {
            let blur = 0.5 * (air_slice_depth((f32(cell.z) + 1.0) / cells.z) - air_slice_depth(f32(cell.z) / cells.z));
            if (around.w == 0.0) {
                around = vec4<f32>(light_around(cell_point(middle.xy, air_slice_depth(f32(cell.z) / cells.z))), 1.0);
            }
            sum = sum + vec4<f32>(fog.rgb * light_at(point, at.xy, depth, blur, around.rgb), fog.w);
        }
    }
    let made = min(sum / f32(samples), vec4<f32>(60000.0));
    // The sign of its red says that it was spared, and what it shows is a guess (`UNKNOWN` in air_sum.wgsl).
    let red = select(made.r, -max(made.r, 1e-4), sun_unseen);
    textureStore(light_out, cell, vec4<f32>(red, made.gb, select(made.w, -made.w, plain)));
}
