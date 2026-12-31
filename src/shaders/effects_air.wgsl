// **A live box of smoke or fire in the picture** (docs/EFFECTS.md -> "Smoke and
// fire"): along each line of sight through the box, how much smoke stops what
// is behind it, how much of the world's light it sends here, and how much fire
// is seen through it. It ends where the world begins, so a wall or the ground
// may stand in it. One cell deep, it stands on a card and there is nothing to
// walk through.
//
// `effects_veil.wgsl` with the scene it looks at (group 0),
// `effects_common.wgsl`, `effects_depth.wgsl` and `effects_air_box.wgsl` are in
// front. What is written is already multiplied by how solid it is, like a
// particle.

// The most steps along a line of sight (`most_strides`, `gpu/effects_air.zig`).
const MOST_STEPS: u32 = 64u;

@group(1) @binding(0) var<uniform> look: Look;
@group(1) @binding(1) var<uniform> box: AirBox;
@group(1) @binding(2) var smoothly: sampler;
@group(1) @binding(3) var stuff: texture_3d<f32>;
@group(1) @binding(4) var lit_cells: texture_3d<f32>;
@group(1) @binding(5) var depth_map: texture_depth_2d;
// The most fire a look through the box saw, in parts of 1024 cells of a heat
// of one.
@group(1) @binding(6) var<storage, read> hottest: array<u32>;

@vertex
fn vs_air(@builtin(vertex_index) vertex: u32) -> @builtin(position) vec4<f32> {
    let across = f32(vertex & 1u);
    let up = f32(vertex >> 1u);
    return vec4<f32>(mix(box.rect.x, box.rect.z, across), mix(box.rect.y, box.rect.w, up), box.more.x, 1.0);
}

// Another number for every pixel, evenly spread among its neighbours
// (J. Jimenez, "Next Generation Post Processing in Call of Duty: Advanced
// Warfare", 2014): each line of sight begins a little further on than the
// next, and what would be rings is grain.
fn grain(pixel: vec2<f32>) -> f32 {
    return fract(52.9829189 * fract(dot(pixel, vec2<f32>(0.06711056, 0.00583715))));
}

fn flame_of(heat: f32) -> vec3<f32> {
    let place = clamp(heat, 0.0, 1.0) * 31.0;
    let low = min(u32(place), 30u);
    let cooler = box.flame[low];
    let color = cooler + (box.flame[low + 1u] - cooler) * (place - f32(low));
    return color.rgb * color.a;
}

@fragment
fn fs_air(@builtin(position) at: vec4<f32>) -> @location(0) vec4<f32> {
    // The line of sight: a step of one is a metre in front of the camera.
    let screen = vec2<f32>(at.x / look.size.x * 2.0 - 1.0, 1.0 - at.y / look.size.y * 2.0) * look.reach.xy;
    let aside = look.right.xyz * screen.x + look.up.xyz * screen.y;
    let perspective = look.eye.w > 0.5;
    let from_here = look.eye.xyz + select(aside, vec3<f32>(0.0), perspective);
    let way = look.forward.xyz + select(vec3<f32>(0.0), aside, perspective);
    let start = into_box((from_here - box.place.xyz) / box.place.w) / box.size.xyz + vec3<f32>(0.5, 0.0, 0.5);
    let along = into_box(way / box.place.w) / box.size.xyz;

    var first = look.reach.z;
    var last = min(look.reach.w, seen_depth(at.xy));
    let behind = last;
    let on_card = box.turn.z > 0.5;
    // Whether the line goes by the box, or ends before it. (Such a pixel is
    // thrown away at the end, in the one place where any is: docs/RENDERING.md
    // -> "Traps".)
    var misses = false;
    if (on_card) {
        // Where the line goes through the middle of the box.
        first = max(first, (0.5 - start.z) / select(along.z, 1e-6, abs(along.z) < 1e-6));
        let there = start + along * first;
        misses = first > last || any(there.xy < vec2<f32>(0.0)) || any(there.xy > vec2<f32>(1.0));
    } else {
        let safe = select(along, vec3<f32>(1e-6), abs(along) < vec3<f32>(1e-6));
        let near_sides = (vec3<f32>(0.0) - start) / safe;
        let far_sides = (vec3<f32>(1.0) - start) / safe;
        let enters = min(near_sides, far_sides);
        let leaves = max(near_sides, far_sides);
        first = max(first, max(enters.x, max(enters.y, enters.z)));
        last = min(last, min(leaves.x, min(leaves.y, leaves.z)));
        misses = first >= last;
    }

    // Metres at the box's own size to one step along the line.
    let metres = length(way) / box.place.w;
    var through = 1.0;
    var seen = vec3<f32>(0.0);
    var fire = 0.0;
    // How far off what is seen of it lies, on the whole: added up, and by how
    // much of it.
    var far = first;
    var by = 1.0;
    if (misses) {
        // There is nothing of it here.
    } else if (on_card) {
        // As thick as its pours are wide.
        let there = start + along * first;
        let one = textureSampleLevel(stuff, smoothly, vec3<f32>(there.xy, 0.5), 0.0);
        let left = saturate((behind - first) / max(box.look.y, 1e-4));
        through = exp(-one.x * box.color.w * box.more.y * left);
        seen = textureSampleLevel(lit_cells, smoothly, vec3<f32>(there.xy, 0.5), 0.0).rgb * (1.0 - through);
        fire = one.y * box.size.w * left;
    } else {
        // One step a cell and a quarter, or as many as it may take.
        let cells = length(along * (last - first) * box.cells.xyz);
        let steps = clamp(ceil(cells * 0.8), 2.0, box.cells.w);
        let stride = (last - first) / steps;
        let long = stride * metres;
        far = first * 1e-4;
        by = 1e-4;
        var now = first + stride * grain(at.xy);
        for (var number = 0u; number < min(u32(steps), MOST_STEPS); number = number + 1u) {
            let there = start + along * now;
            let one = textureSampleLevel(stuff, smoothly, there, 0.0);
            if (one.x > 0.001 || one.y > 0.001) {
                let left = saturate((behind - now) / max(box.look.y, 1e-4));
                let glows = through * one.y * long * left;
                fire = fire + glows;
                let stopped = 1.0 - exp(-one.x * box.color.w * long * left);
                let some = glows + through * stopped;
                far = far + now * some;
                by = by + some;
                if (stopped > 0.0) {
                    seen = seen + textureSampleLevel(lit_cells, smoothly, there, 0.0).rgb * (through * stopped);
                    through = through * (1.0 - stopped);
                    if (through < 0.01) {
                        through = 0.0;
                        break;
                    }
                }
            }
            now = now + stride;
        }
    }

    // The most there is comes out as bright as it gets; next to nothing is
    // warm smoke, no fire.
    let burns = box.look.x > 0.0;
    let most = max(f32(hottest[0]) / 1024.0, 0.05) * box.size.w;
    let heat = select(0.0, saturate((1.0 - exp(-2.66 * fire / most)) * 1.04 - 0.04), burns);
    let glowing = flame_of(heat) * (box.look.x * smoothstep(0.0, 0.2, heat));
    let shown_part = box.look.z;
    let solid = (1.0 - through) * shown_part;
    let veil = veil_before(from_here + way * (far / by));
    let light = (seen * box.color.rgb + glowing) * (shown_part * veil.kept) + veil.light * solid;
    let cover = max(solid, heat * shown_part);
    if (misses || cover < 0.001) {
        discard;
    }
    if (look.written.w > 0.5) {
        return vec4<f32>(light, solid);
    }
    return vec4<f32>(shown_through(light / cover, veil.light, solid / cover) * cover, solid);
}
