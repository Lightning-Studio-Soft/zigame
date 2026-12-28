// The second pass of `air.wgsl`, which says what it does. Concatenated after
// `scene_uniforms.wgsl`, `environment.wgsl` and `air.wgsl`.

@group(2) @binding(0) var light_in: texture_3d<f32>;
@group(2) @binding(1) var light_before: texture_3d<f32>;
@group(2) @binding(2) var between_cells: sampler;
@group(2) @binding(3) var kept_out: texture_storage_3d<rgba16float, write>;
@group(2) @binding(4) var atlas_out: texture_storage_2d<rgba16float, write>;

/// The fog of a cell that was spared, in what the next frame remembers: nobody saw it, and what it showed was a guess.
/// So far below nothing that the least share of it in a mix of cells tells.
const UNKNOWN: f32 = -60000.0;

/// What a cell and the cells around it show now.
struct Box {
    low: vec4<f32>,
    high: vec4<f32>,
};

/// What a cell shows now: the signs of its fog and its red say something else (`steadied`, `UNKNOWN`).
fn light_of(cell: vec3<i32>) -> vec4<f32> {
    return abs(textureLoad(light_in, cell, 0));
}

/// The box of a cell and its eight neighbours of the same slice.
fn box_around(cell: vec3<i32>) -> Box {
    let last = vec2<i32>(air.cells.xy) - 1;
    let now = light_of(cell);
    var box = Box(now, now);
    for (var index = 0; index < 9; index = index + 1) {
        if (index == 4) {
            continue;
        }
        let near = light_of(vec3<i32>(clamp(cell.xy + vec2<i32>(index % 3, index / 3) - 1, vec2<i32>(0), last), cell.z));
        box.low = min(box.low, near);
        box.high = max(box.high, near);
    }
    return box;
}

/// The share of the frame before that the cell around `point` keeps, which ends at the view depth `end` and is
/// `length` metres long: less where something that moved stands between it and a light.
fn kept_at(point: vec3<f32>, uv: vec2<f32>, end: f32, length: f32) -> f32 {
    var share = air.jitter.w;
    if (air.others.z < 1.0) {
        return share;
    }
    let wide = max(length * 0.5, distance(cell_point(uv + 1.0 / vec2<f32>(air.cells.xy), end), cell_point(uv, end)));
    for (var i = 0u; i < u32(air.others.z); i = i + 1u) {
        let one_moved = air.moves[i];
        var way = one_moved.light.xyz - point * one_moved.light.w;
        way = select(way, vec3<f32>(1e-6), abs(way) < vec3<f32>(1e-6));
        let one = (one_moved.low.xyz - wide - point) / way;
        let other = (one_moved.high.xyz + wide - point) / way;
        let into = min(one, other);
        let out_of = max(one, other);
        let first = max(max(into.x, into.y), max(into.z, 0.0));
        let last = min(min(out_of.x, out_of.y), out_of.z);
        // A lamp is at 1 of the way, and what stands behind it throws no shadow here.
        if (first <= last && (first <= 1.0 || one_moved.light.w < 0.5)) {
            share = min(share, air.others.w);
        }
    }
    return share;
}

/// What the frame before kept at `at` in its grid by the cells of it that are no guess; its fog is below 0 where
/// those say too little.
fn known_before(at: vec3<f32>) -> vec4<f32> {
    let last = vec3<i32>(textureDimensions(light_before)) - 1;
    let place = at * vec3<f32>(last + 1) - 0.5;
    let first = vec3<i32>(floor(place));
    let way = place - floor(place);
    var sum = vec4<f32>(0.0);
    var known = 0.0;
    for (var index = 0; index < 8; index = index + 1) {
        let corner = vec3<i32>(index & 1, (index >> 1u) & 1, index >> 2u);
        let one = textureLoad(light_before, clamp(first + corner, vec3<i32>(0), last), 0);
        if (one.w >= 0.0) {
            let sides = mix(1.0 - way, way, vec3<f32>(corner));
            let share = sides.x * sides.y * sides.z;
            sum = sum + one * share;
            known = known + share;
        }
    }
    return select(sum / max(known, 1e-6), vec4<f32>(UNKNOWN), known < 0.25);
}

/// The cell, which shows `now`, steadied with the frame before, held to `box`: `now` when that
/// frame did not see this point. It ends at the view depth `end` and is `length` metres long.
fn steadied(now: vec4<f32>, point: vec3<f32>, box: Box, uv: vec2<f32>, end: f32, length: f32) -> vec4<f32> {
    let at = seen_before(point);
    if (at.w < 0.5) {
        return now;
    }
    var before = textureSampleLevel(light_before, between_cells, at.xyz, 0.0);
    if (before.w < 0.0) {
        before = known_before(at.xyz);
        if (before.w < 0.0) {
            return now;
        }
    }
    return mix(now, clamp(before, box.low, box.high), kept_at(point, uv, end, length));
}

/// `light` and `through` after `length` more metres of `fog`, dimmed by itself.
fn through_slice(light: vec3<f32>, through: f32, fog: vec4<f32>, length: f32) -> vec4<f32> {
    let passes = exp(-fog.w * length);
    var share = length;
    if (fog.w > 1e-6) {
        share = (1.0 - passes) / fog.w;
    }
    return vec4<f32>(light + through * fog.rgb * share, through * passes);
}

@compute @workgroup_size(8, 8, 1)
fn cs_sum(@builtin(global_invocation_id) id: vec3<u32>) {
    if (any(id.xy >= air.cells.xy)) {
        return;
    }
    let cells = vec3<f32>(air.cells.xyz);
    let uv = (vec2<f32>(id.xy) + 0.5) / cells.xy;
    // Metres along this ray for each metre of view depth.
    let slant = select(length(cell_ray(uv)), 1.0, air.eye.w > 0.5);
    let columns = u32(env.air_grid.w);
    var light = vec3<f32>(0.0);
    var through = 1.0;
    var start = 0.0;
    var in_front = vec4<f32>(0.0);
    var box_in_front = Box(vec4<f32>(0.0), vec4<f32>(0.0));
    var has_box = false;
    for (var z = 0u; z < air.cells.z; z = z + 1u) {
        let end = air_slice_depth(f32(z + 1u) / cells.z);
        let cell = vec3<i32>(vec3<u32>(id.xy, z));
        let length = (end - start) * slant;
        let raw = textureLoad(light_in, cell, 0);
        var fog = abs(raw);
        // The sign of its fog says that a cell knows what is in it (`plain` in air.wgsl), and most do: those need
        // neither the frame before nor their neighbours.
        let steady = raw.w < 0.0;
        if (!steady) {
            // The history is held to what this cell, its neighbours and those of
            // the slice in front show now: at the edge of a shadow a sample or two
            // say "dark" by chance, and fewer would throw it away for that. Never
            // to the slice behind, whose light may stand behind a wall.
            let around = box_around(cell);
            if (!has_box) {
                box_in_front = around;
                if (z > 0u) {
                    box_in_front = box_around(vec3<i32>(cell.xy, cell.z - 1));
                }
            }
            let box = Box(min(around.low, box_in_front.low), max(around.high, box_in_front.high));
            box_in_front = around;
            fog = steadied(fog, cell_point(uv, air_slice_depth((f32(z) + 0.5) / cells.z)), box, uv, end, length);
        }
        has_box = !steady;
        textureStore(kept_out, cell, select(fog, vec4<f32>(0.0, 0.0, 0.0, UNKNOWN), raw.r < 0.0));
        if (z == 0u) {
            in_front = fog;
        }
        // What a surface inside this slice is shown: all the slices in front of
        // it, and this one as if it were like the last of them. Its own light
        // may stand behind the surface.
        let shown = through_slice(light, through, in_front, length);
        let tile = vec2<u32>(z % columns, z / columns) * air.cells.xy;
        textureStore(atlas_out, vec2<i32>(tile + id.xy), vec4<f32>(min(shown.rgb, vec3<f32>(60000.0)), shown.a));
        let whole = through_slice(light, through, fog, length);
        light = whole.rgb;
        through = whole.a;
        in_front = fog;
        start = end;
    }
}
