// What is seen of a water one sees into, from over it and from in it. After
// `water_surface.wgsl`. A project's own `fn water` may begin with `water_shaded(in)`.

/// The light on a surface of this `color` and `roughness` where the eye meets the
/// water: the sky's, the sun's and every lamp's, in the shadow of what stands there.
fn water_lit(in: Water, color: vec3<f32>, normal: vec3<f32>, roughness: f32) -> Shaded {
    var pixel: VertexOut;
    pixel.clip_position = in.pixel;
    pixel.world_position = in.world_position;
    pixel.world_normal = normal;
    pixel.material = vec4<f32>(color, 1.0);
    pixel.pbr = vec4<f32>(0.0, roughness, 0.0, 0.0);
    pixel.receive_shadows = 1.0;
    pixel.color = vec4<f32>(1.0);
    var maps: Maps;
    maps.base = vec4<f32>(1.0);
    maps.surface = vec3<f32>(1.0);
    maps.occlusion = 1.0;
    maps.tangent_normal = vec3<f32>(0.0, 0.0, 1.0);
    return shade_maps(pixel, maps);
}

/// From over it.
fn shade_water(in: Water, chop: vec3<f32>, waded: vec4<f32>) -> vec3<f32> {
    let at = in.world_position;
    let footprint = in.footprint;
    let view_dir = -in.ray;

    // The small waves, and the rings of the rain, over the large ones.
    let rings = env_rings(at.xz * 2.5) * (0.35 * (1.0 - smoothstep(0.02, 0.08, footprint)));
    let slope = chop.xy + rings;
    var normal = normalize(in.normal - vec3<f32>(slope.x, 0.0, slope.y) - waded.xyz);
    // No wave shows its back.
    normal = normalize(normal + view_dir * max(0.03 - dot(normal, view_dir), 0.0));
    let rough = water_data.lens.z * water_data.lens.z;
    let roughness = clamp(pow(rough * rough + 2.0 * (chop.z + in.uneven), 0.25), 0.04, 0.6);

    // The floor where the light that comes up through this pixel left it. The
    // picture has it drawn without water, so it is looked for where it is.
    let screen = in.uv;
    let straight = vec4<f32>(in.behind_position, select(0.0, 1.0, in.sky));
    let deepest = 2.0 * water_data.color.w + 1.0;
    let down = clamp(at.y - straight.y, 0.0, deepest);
    let bent = refract(-view_dir, normal, 1.0 / WATER_INDEX);
    let steepness = max(-bent.y, 0.3);
    let place = water_place(at + bent * (down / steepness));
    var uv = screen;
    var under = straight;
    if (place.z > 0.05) {
        // The picture shows what is before a rock there, where the bent ray goes
        // behind it: the farther off the ray, the less the picture is bent, or the
        // rock has a second outline round it.
        let met = water_floor(place.xy).xyz - at;
        let off = length(met - bent * max(dot(met, bent), 0.0));
        let fits = 1.0 - smoothstep(0.15, 0.5, off / (length(met) + 0.05));
        // And there is no picture past its edge: the nearer to that, the shorter the
        // way there, so it is never reached and nothing is seen twice.
        let shift = (place.xy - screen) * fits;
        let room = select(screen, 1.0 - screen, shift > vec2<f32>(0.0));
        let bent_uv = screen + shift * (1.0 - exp(-room / max(abs(shift), vec2<f32>(1e-5))));
        let moved = water_floor(bent_uv);
        // Not what stands before the water, or out of it.
        if (moved.y < at.y + 0.01 && dot(moved.xyz - at, view_dir) < 0.02) {
            uv = bent_uv;
            under = moved;
        }
    }
    let depth = clamp(at.y - under.y, 0.0, deepest);
    let left = exp(-water_takes() * depth / steepness);
    var seen = water_picture(uv);

    // The sun through the small waves, where it reaches the floor.
    if (water_data.sun.w >= 0.0 && water_data.sun.y > 0.05 && water_data.look.w * max(water_data.look.z, water_data.ripples.w) > 0.0 && under.w < 1.0) {
        let into = refract(-water_data.sun.xyz, vec3<f32>(0.0, 1.0, 0.0), 1.0 / WATER_INDEX);
        // Where the bent ray comes down, and not where the picture had it: near the
        // picture's edge that is another place, and the pattern would be drawn out.
        let floor_at = at + bent * (depth / steepness);
        let came_in = floor_at - into * (depth / max(-into.y, 0.2));
        let bright = water_caustics(floor_at.xz, depth, into, footprint) * water_rings_light(came_in, (1.0 - 1.0 / WATER_INDEX) * min(depth, 1.5));
        let share = water_data.look.w * water_sun_at(under.xyz) * smoothstep(0.0, 0.1, depth) * exp(-depth / (water_data.color.w + 0.5));
        seen = seen * max(1.0 + share * (bright - 1.0), 0.3);
    }

    // The surface: what the water itself scatters, and foam where there is some.
    let cover = max(water_shore(at.xz, down), min(waded.w, 1.0));
    let foam = water_foam_drawn(at.xz, cover, footprint);
    var own = water_lit(in, mix(water_data.color.rgb * (1.0 - left), WATER_FOAM_COLOR, foam), normal, mix(roughness, 0.9, foam));
    if (foam < 0.9 && roughness < 0.45) {
        own.color = water_with_mirrored(in, normal, roughness, foam, own.color);
    }
    let through = left * (1.0 - water_fresnel(max(dot(normal, view_dir), 0.0))) * (1.0 - foam);
    return water_together(own, at, seen, through);
}

/// `own` with the land and what stands in the water mirrored in it: the sky's share
/// of the reflection out, the picture's in.
fn water_with_mirrored(in: Water, normal: vec3<f32>, roughness: f32, foam: f32, own: vec3<f32>) -> vec3<f32> {
    let way = reflect(in.ray, normal);
    let mirrored = water_mirrored(in.world_position, normalize(vec3<f32>(way.x, max(way.y, 0.02), way.z)));
    let sure = mirrored.w * (1.0 - foam) * (1.0 - smoothstep(0.25, 0.45, roughness));
    if (sure <= 0.0) {
        return own;
    }
    let n_dot_v = max(dot(normal, -in.ray), 0.0);
    var share = vec3<f32>(water_fresnel(n_dot_v));
    var color = own;
    if (env_active()) {
        let brdf = env_brdf(n_dot_v, roughness);
        share = (fresnel_schlick_roughness(n_dot_v, vec3<f32>(0.04), roughness) * brdf.x + brdf.y);
        color = max(color - water_sky_mirrored(in.world_position, way, normal, n_dot_v, roughness) * sure, vec3<f32>(0.0));
    }
    return color + mirrored.rgb * share * sure;
}

/// From below: the world above through a round window straight up, the water
/// itself mirrored past its edge.
fn shade_water_under(in: Water, chop: vec3<f32>, waded: vec4<f32>) -> vec3<f32> {
    let at = in.world_position;
    let view_dir = -in.ray;
    let normal = -normalize(in.normal - vec3<f32>(chop.x, 0.0, chop.y) - waded.xyz);
    let bent = refract(-view_dir, normal, WATER_INDEX);
    var through = 0.0;
    var seen = vec3<f32>(0.0);
    if (dot(bent, bent) > 1e-6) {
        through = 1.0 - water_fresnel(dot(bent, -normal));
        // What is up there is far: only the waves move it.
        let flat_bent = refract(-view_dir, vec3<f32>(0.0, -1.0, 0.0), WATER_INDEX);
        let sway = select(vec3<f32>(0.0), bent - flat_bent, dot(flat_bent, flat_bent) > 1e-6);
        let place = water_place(at - view_dir * 2.0 + sway * 2.0);
        let uv = clamp(select(in.uv, place.xy, place.z > 0.05), vec2<f32>(0.001), vec2<f32>(0.999));
        let there = water_floor(uv);
        seen = water_picture(select(in.uv, uv, there.w >= 1.0 || there.y > at.y - 0.05));
    }
    // The light in the water comes from above, wherever one looks. Not `water_lit`:
    // for all of a surface's light once more Direct3D 12's old compiler takes minutes
    // (docs/RENDERING.md -> "Traps").
    var own: Shaded;
    own.color = water_data.color.rgb * (1.0 - through) * water_light_down(at);
    own.fog = fog_factor(at);
    return water_together(own, at, seen, vec3<f32>(through));
}

/// The engine's own look of the water: .rgb its light, .a 0 where there is none.
fn water_shaded(in: Water) -> vec4<f32> {
    if (!in.met) {
        return vec4<f32>(0.0);
    }
    let chop = water_chop(in.world_position.xz, in.footprint);
    let waded = water_rippled(in.world_position, in.footprint);
    if (in.below) {
        return vec4<f32>(shade_water_under(in, chop, waded), 1.0);
    }
    return vec4<f32>(shade_water(in, chop, waded), 1.0);
}
