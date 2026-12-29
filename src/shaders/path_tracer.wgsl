// The picture as light itself would make it (docs/RENDERING.md -> "Path
// tracing"): from every pixel paths are followed back from surface to surface,
// each meeting lit by the scene's lights with a ray that asks whether they reach
// it, until a path finds the sky or fades out. Slow, and right: what the engine's
// quick ways of lighting are measured against. The sky behind it all and the air
// before it are `path_shown.wgsl`'s.
//
// Concatenated after `scene_uniforms.wgsl`, `environment.wgsl` and
// `trace_scene.wgsl` (bind group 1). The surfaces answer light as `pbr.wgsl`'s
// do (`calculate_light_pbr`), so the two pictures differ in how light gets
// around and in nothing else. Filled by `gpu/path_tracer.zig`.

const PATH_PI: f32 = 3.14159265359;

struct PathFrame {
    // The camera's view-projection, undone for places measured from the camera.
    to_world: mat4x4<f32>,
    // Where it is.
    eye: vec3<f32>,
    spare: u32,
    // The whole picture, and the row its sums begin at.
    size: vec2<u32>,
    first_row: u32,
    // How often a path may bounce.
    bounces: u32,
    // The pixels of this dispatch, and the samples each gets.
    corner: vec2<u32>,
    extent: vec2<u32>,
    first_sample: u32,
    samples: u32,
    // PATH_JITTER, PATH_MATTE.
    flags: u32,
    // How rough a surface at least is, once a matte one lies between it and the camera.
    blunt: f32,
};

// Samples fall anywhere in their pixel; without it, in its middle.
const PATH_JITTER: u32 = 1u;
// Every surface is matte: its colour in every direction and no shine.
const PATH_MATTE: u32 = 2u;

@group(0) @binding(20) var<uniform> path_frame: PathFrame;
// The light every sample brought, and in w how many of them the picture shows.
@group(0) @binding(21) var<storage, read_write> path_sums: array<vec4<f32>>;
// .x how far the pixel's middle sees, .y how many samples saw open sky, .z how far
// what the others met is, all of them together.
@group(0) @binding(22) var<storage, read_write> path_seen: array<vec4<f32>>;

// ─── Numbers to choose with ────────────────────────────────────────────────
//
// Sobol's points, shuffled and scrambled by hashes so that every pixel and every
// choice has its own (Burley, "Practical Hash-based Owen Scrambling", 2020).

struct Choices {
    sample: u32,
    seed: u32,
    made: u32,
};

fn path_hash(value: u32) -> u32 {
    var mixed = value * 747796405u + 2891336453u;
    mixed = ((mixed >> ((mixed >> 28u) + 4u)) ^ mixed) * 277803737u;
    return (mixed >> 22u) ^ mixed;
}

fn path_scramble(value: u32, seed: u32) -> u32 {
    var mixed = reverseBits(value) + seed;
    mixed ^= mixed * 0x6c50b47cu;
    mixed ^= mixed * 0xb82f1e52u;
    mixed ^= mixed * 0xc7afe638u;
    mixed ^= mixed * 0x8d22f6e6u;
    return reverseBits(mixed);
}

// The next point of the unit square.
fn choose(choices: ptr<function, Choices>) -> vec2<f32> {
    let seed = path_hash((*choices).seed + (*choices).made * 0x9e3779b9u);
    (*choices).made += 1u;
    let index = path_scramble((*choices).sample, seed);
    var second = 0u;
    var column = 0x80000000u;
    for (var left = index; left != 0u; left = left >> 1u) {
        if ((left & 1u) != 0u) {
            second ^= column;
        }
        column ^= column >> 1u;
    }
    let point = vec2<u32>(
        path_scramble(reverseBits(index), path_hash(seed ^ 0x51633e2du)),
        path_scramble(second, path_hash(seed ^ 0x68bc21ebu)),
    );
    // The top 24 bits, so that the result is always below 1.
    return vec2<f32>(point >> vec2<u32>(8u)) * (1.0 / 16777216.0);
}

// A point of the unit disc, evenly.
fn on_disc(point: vec2<f32>) -> vec2<f32> {
    let angle = point.y * 2.0 * PATH_PI;
    return vec2<f32>(cos(angle), sin(angle)) * sqrt(point.x);
}

// ─── What a surface does with light ────────────────────────────────────────

struct Matter {
    normal: vec3<f32>,
    // Unit, to where the path came from.
    view: vec3<f32>,
    base: vec3<f32>,
    metallic: f32,
    roughness: f32,
    f0: vec3<f32>,
};

fn matte_only() -> bool {
    return (path_frame.flags & PATH_MATTE) != 0u;
}

// `calculate_light_pbr` without the light: how much of what comes from `toward`
// goes to the viewer, the slant included. `around` is for light from all sides,
// which the ambient's table (`ibl.zig`) lets hide in a rough surface's own dips
// a little less than the lamps' formula does.
fn answer(matter: Matter, toward: vec3<f32>, around: bool) -> vec3<f32> {
    let n_dot_l = max(dot(matter.normal, toward), 0.0);
    if (matte_only()) {
        return matter.base / PATH_PI * n_dot_l;
    }
    let between = normalize(matter.view + toward);
    let n_dot_v = max(dot(matter.normal, matter.view), 0.001);
    let n_dot_h = max(dot(matter.normal, between), 0.0);
    let h_dot_v = max(dot(between, matter.view), 0.0);
    let alpha = matter.roughness * matter.roughness;
    let alpha2 = alpha * alpha;
    let spread = n_dot_h * n_dot_h * (alpha2 - 1.0) + 1.0;
    let distribution = alpha2 / (PATH_PI * spread * spread);
    let rough = matter.roughness + 1.0;
    let hidden = select(rough * rough / 8.0, alpha * 0.5, around);
    let geometry = n_dot_v / (n_dot_v * (1.0 - hidden) + hidden) * (n_dot_l / (n_dot_l * (1.0 - hidden) + hidden));
    let fresnel = matter.f0 + (vec3<f32>(1.0) - matter.f0) * pow(saturate(1.0 - h_dot_v), 5.0);
    let shine = distribution * geometry * fresnel / (4.0 * n_dot_v * n_dot_l + 0.0001);
    let matte = (vec3<f32>(1.0) - fresnel) * (1.0 - matter.metallic) * matter.base / PATH_PI;
    return (matte + shine) * n_dot_l;
}

fn brightness(color: vec3<f32>) -> f32 {
    return dot(color, vec3<f32>(0.2126, 0.7152, 0.0722));
}

// How often a bounce follows the shine rather than the matte half.
fn shine_share(matter: Matter) -> f32 {
    if (matte_only()) {
        return 0.0;
    }
    let n_dot_v = max(dot(matter.normal, matter.view), 0.0);
    let shine = brightness(matter.f0 + (vec3<f32>(1.0) - matter.f0) * pow(1.0 - n_dot_v, 5.0));
    let matte = brightness(matter.base) * (1.0 - matter.metallic);
    return clamp(shine / max(shine + matte, 1.0e-6), 0.1, select(0.9, 1.0, matte <= 0.0));
}

// How likely `toward` is, the way `bounce` chooses.
fn likelihood(matter: Matter, share: f32, toward: vec3<f32>) -> f32 {
    let matte = max(dot(matter.normal, toward), 0.0) / PATH_PI;
    if (share <= 0.0) {
        return matte;
    }
    let between = normalize(matter.view + toward);
    let n_dot_v = max(dot(matter.normal, matter.view), 1.0e-4);
    let n_dot_h = max(dot(matter.normal, between), 0.0);
    let alpha = matter.roughness * matter.roughness;
    let alpha2 = alpha * alpha;
    let spread = n_dot_h * n_dot_h * (alpha2 - 1.0) + 1.0;
    let distribution = alpha2 / (PATH_PI * spread * spread);
    // The normals the viewer sees (Heitz 2018), over the half vector's stretch.
    let shine = distribution / (2.0 * (n_dot_v + sqrt(alpha2 + (1.0 - alpha2) * n_dot_v * n_dot_v)));
    return mix(matte, shine, share);
}

struct Bounce {
    toward: vec3<f32>,
    // It followed the shine.
    shine: bool,
};

fn bounce(matter: Matter, share: f32, choices: ptr<function, Choices>) -> Bounce {
    let sides = trace_sides(matter.normal);
    let point = choose(choices);
    let which = choose(choices).x;
    var next: Bounce;
    if (which >= share) {
        let across = on_disc(point);
        let up = sqrt(max(1.0 - dot(across, across), 0.0));
        next = Bounce(normalize(sides * across + matter.normal * up), false);
    } else {
        // A normal the viewer sees, of the surface's tiny facets (Heitz 2018).
        let alpha = matter.roughness * matter.roughness;
        let seen = vec3<f32>(dot(matter.view, sides[0]), dot(matter.view, sides[1]), max(dot(matter.view, matter.normal), 1.0e-4));
        let stretched = normalize(vec3<f32>(alpha * seen.xy, seen.z));
        let flat_length = dot(stretched.xy, stretched.xy);
        var side = vec3<f32>(1.0, 0.0, 0.0);
        if (flat_length > 1.0e-14) {
            side = vec3<f32>(-stretched.y, stretched.x, 0.0) * inverseSqrt(flat_length);
        }
        let other = cross(stretched, side);
        var across = on_disc(point);
        let blend = 0.5 * (1.0 + stretched.z);
        across.y = mix(sqrt(max(1.0 - across.x * across.x, 0.0)), across.y, blend);
        let facing = side * across.x + other * across.y + stretched * sqrt(max(1.0 - dot(across, across), 0.0));
        let facet = normalize(vec3<f32>(alpha * facing.xy, max(facing.z, 1.0e-6)));
        let normal = sides * facet.xy + matter.normal * facet.z;
        next = Bounce(normalize(reflect(-matter.view, normal)), true);
    }
    return next;
}

// ─── A path ────────────────────────────────────────────────────────────────

// What the lights bring straight to a surface and on to the viewer: every sun,
// and one lamp chosen by how much it would bring if nothing stood in its way.
fn straight_light(matter: Matter, position: vec3<f32>, leaving: vec3<f32>, choices: ptr<function, Choices>) -> vec3<f32> {
    let place = choose(choices);
    var pick = choose(choices).x;
    var total = vec3<f32>(0.0);
    var chosen = TRACE_NOTHING;
    var chosen_light = vec3<f32>(0.0);
    var weights = 0.0;
    for (var index = 0u; index < trace_frame.light_count; index++) {
        let light = trace_light(index, position);
        let brings = answer(matter, light.toward, false) * light.color;
        let weight = brightness(brings);
        if (weight <= 0.0) {
            continue;
        }
        if (light.sun) {
            if (trace_lit(light, leaving, on_disc(place))) {
                total += brings * env_cloud_shade(position, light.toward);
            }
            continue;
        }
        weights += weight;
        let chance = weight / weights;
        if (pick < chance) {
            pick = pick / chance;
            chosen = index;
            chosen_light = brings / weight;
        } else {
            pick = (pick - chance) / (1.0 - chance);
        }
    }
    if (chosen != TRACE_NOTHING && trace_lit(trace_light(chosen, position), leaving, on_disc(place))) {
        total += chosen_light * weights;
    }
    return total;
}

// The sky a path finds after a bounce: the one the ambient light is made from,
// which has no sun in it (the scene's lights are its sun).
fn found_sky(along: vec3<f32>, blur: f32, shine: bool) -> vec3<f32> {
    if (!env_active()) {
        return vec3<f32>(scene.ambient);
    }
    return env_specular_sample(along, blur) * select(env.lighting.y, env.lighting.z, shine);
}

fn look_from(pixel: vec2<u32>, inside: vec2<f32>) -> array<vec3<f32>, 2> {
    let across = (vec2<f32>(pixel) + inside) / vec2<f32>(path_frame.size) * 2.0 - 1.0;
    let near = path_frame.to_world * vec4<f32>(across.x, -across.y, 0.0, 1.0);
    let far = path_frame.to_world * vec4<f32>(across.x, -across.y, 1.0, 1.0);
    return array<vec3<f32>, 2>(path_frame.eye + near.xyz / near.w, path_frame.eye + far.xyz / far.w);
}

// What one sample found.
struct PathFound {
    light: vec3<f32>,
    // How far the first thing is, or one of these two.
    at: f32,
};

// Open sky.
const PATH_SKY: f32 = -1.0;
// Nothing this picture shows: what was drawn there stays.
const PATH_DRAWN: f32 = -2.0;

fn follow(pixel: vec2<u32>, sample: u32) -> PathFound {
    var choices = Choices(sample, path_hash(pixel.x + path_hash(pixel.y)), 0u);
    let place = choose(&choices);
    let ends = look_from(pixel, select(vec2<f32>(0.5), place, (path_frame.flags & PATH_JITTER) != 0u));
    let reach = length(ends[1] - ends[0]);
    let along = (ends[1] - ends[0]) / reach;
    let hit = trace_seen(ends[0], along, reach);
    var found = PathFound(vec3<f32>(0.0), select(PATH_DRAWN, PATH_SKY, env_active()));
    if (hit.instance != TRACE_NOTHING) {
        // A surface without lighting is a drawing, not a place: the picture keeps it.
        found.at = PATH_DRAWN;
        if ((trace_world[hit.instance * TRACE_INSTANCE_WORDS + 3u].w & TRACE_UNLIT) == 0u) {
            found = follow_on(ends[0], along, hit, &choices);
        }
    }
    return found;
}

// From what the first ray met, `begins` from its place `way`, to where the light comes from.
fn follow_on(begins: vec3<f32>, way: vec3<f32>, met: TraceHit, choices: ptr<function, Choices>) -> PathFound {
    var leaving = begins;
    var along = way;
    var hit = met;
    let first = hit.at;
    var light = vec3<f32>(0.0);
    var carried = vec3<f32>(1.0);
    var blunt = 0.04;
    var fog = 0.0;
    // Nothing but mirrors so far: what is met now is seen, not only felt.
    var seen = true;
    for (var step = 0u; ; step++) {
        let surface = trace_surface(hit, leaving, along);
        if (step == 0u) {
            fog = fog_factor(surface.position);
        }
        if (seen || !trace_glass(hit.instance)) {
            light += carried * surface.glow;
        }
        var matter: Matter;
        matter.normal = surface.normal;
        matter.view = -along;
        matter.base = surface.base;
        matter.metallic = clamp(surface.metallic, 0.0, 1.0);
        matter.roughness = max(surface.roughness, blunt);
        matter.f0 = mix(vec3<f32>(0.04), surface.base, matter.metallic);
        leaving = trace_leave(surface);
        light += carried * straight_light(matter, surface.position, leaving, choices);
        if (step >= path_frame.bounces) {
            break;
        }

        let share = shine_share(matter);
        let next = bounce(matter, share, choices);
        let likely = likelihood(matter, share, next.toward);
        if (likely <= 0.0) {
            break;
        }
        carried *= answer(matter, next.toward, true) / likely;
        // A smooth normal can send a ray into the flat triangle it leans on.
        along = next.toward - 2.0 * min(dot(next.toward, surface.face), 0.0) * surface.face;
        if (!next.shine) {
            blunt = max(blunt, path_frame.blunt);
            seen = false;
        }

        // Paths that carry little are stopped at random, the others count for them.
        let most = max(max(carried.r, carried.g), carried.b);
        if (step >= 3u) {
            let stays = min(most, 0.95);
            if (choose(choices).x >= stays) {
                break;
            }
            carried /= stays;
        }
        if (most <= 0.0) {
            break;
        }

        hit = trace_closest(leaving, along, TRACE_SUN_FAR);
        if (hit.instance == TRACE_NOTHING) {
            // Read a little blurred by the paths that would only blur it: a bright spot in it is noise to them.
            let blur = select(0.25, select(0.0, 0.1, blunt > 0.04), next.shine);
            light += carried * found_sky(along, blur, next.shine);
            break;
        }
    }
    return PathFound(mix(light, env.fog_color.rgb, fog), first);
}

@compute @workgroup_size(8, 8)
fn follow_paths(@builtin(global_invocation_id) id: vec3<u32>) {
    if (any(id.xy >= path_frame.extent)) {
        return;
    }
    let pixel = path_frame.corner + id.xy;
    let slot = (pixel.y - path_frame.first_row) * path_frame.size.x + pixel.x;
    var sum = vec4<f32>(0.0);
    var seen = vec4<f32>(0.0);
    if (path_frame.first_sample > 0u) {
        sum = path_sums[slot];
        seen = path_seen[slot];
    } else {
        let ends = look_from(pixel, vec2<f32>(0.5));
        let reach = length(ends[1] - ends[0]);
        seen.x = min(trace_seen(ends[0], (ends[1] - ends[0]) / reach, reach).at, reach);
    }
    for (var taken = 0u; taken < path_frame.samples; taken++) {
        let found = follow(pixel, path_frame.first_sample + taken);
        if (found.at >= 0.0) {
            sum += vec4<f32>(found.light, 1.0);
            seen.z += found.at;
        } else if (found.at == PATH_SKY) {
            seen.y += 1.0;
        }
    }
    path_sums[slot] = sum;
    path_seen[slot] = seen;
}
