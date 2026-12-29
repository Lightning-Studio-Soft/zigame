// What a screen-space reflection needs to know about the surface at a pixel
// (docs/RENDERING.md -> "Screen-space reflections", `gpu/post_reflections.zig`),
// concatenated after `pbr.wgsl` behind the same two vertex stages: the glossy
// meshes drawn a second time, against the depth the main pass left, into three
// targets.
//
//   surface   .xy the shading normal (octahedral, world space), .z the depth's
//             rounded half, .w the roughness (0: nothing that reflects here)
//   replaced  .rgb the sky's or the probe's reflection `shade` put in this
//             pixel, exactly; .w the rest of the depth
//   weight    .rgb the square root of what a reflected radiance is multiplied
//             by on its way into this pixel
//
// The reflection the screen gives then takes the place of the one the sky or
// the probe gave: pixel + found x (screen x weight - replaced).

struct ReflectionSurface {
    @location(0) surface: vec4<f32>,
    @location(1) replaced: vec4<f32>,
    @location(2) weight: vec4<f32>,
};

/// A unit vector in two signed numbers (Cigolle et al. 2014).
fn octahedral(direction: vec3<f32>) -> vec2<f32> {
    let flat_xy = direction.xy / (abs(direction.x) + abs(direction.y) + abs(direction.z));
    if (direction.z >= 0.0) {
        return flat_xy;
    }
    let side = select(vec2<f32>(-1.0), vec2<f32>(1.0), flat_xy >= vec2<f32>(0.0));
    return (vec2<f32>(1.0) - abs(flat_xy.yx)) * side;
}

/// The split sum's scale and bias without its table (Karis 2014), for a scene
/// with no Environment, which has none bound.
fn reflection_brdf(n_dot_v: f32, roughness: f32) -> vec2<f32> {
    let r = roughness * vec4<f32>(-1.0, -0.0275, -0.572, 0.022) + vec4<f32>(1.0, 0.0425, 1.04, -0.04);
    let a004 = min(r.x * r.x, exp2(-9.28 * n_dot_v)) * r.x + r.y;
    return vec2<f32>(-1.04, 1.04) * a004 + r.zw;
}

/// `shade`'s first half again — the same discards, the same normal, the same
/// roughness — and of its light only the reflection.
fn reflection_surface(in: VertexOut, translucent: bool) -> ReflectionSurface {
    let geometric_normal = normalize(in.world_normal);
    let maps = read_maps(in);
    var albedo = in.material.xyz * maps.base.rgb;
    let alpha = in.material.w * maps.base.a;
    // ONE `discard`, as `shade_maps` has it.
    let cut_out = in.alpha_cutoff > 0.0 && alpha < in.alpha_cutoff;
    if (cut_out || faded_out(in.fade, in.clip_position.xy)) {
        discard;
    }

    var metallic = clamp(in.pbr.x * maps.surface.b, 0.0, 1.0);
    var roughness = max(in.pbr.y * maps.surface.g, 0.04);
    var occlusion = maps.occlusion;
    var normal = mapped_normal(in, geometric_normal, maps);
    if (LIT_WEATHER) {
        let out = env_weathered(in.world_position, geometric_normal, env_weather_share(in.pbr.w), Weathered(albedo, metallic, roughness, occlusion, normal, 0.0, 0.0));
        albedo = out.albedo;
        metallic = out.metallic;
        roughness = out.roughness;
        occlusion = out.occlusion;
        normal = out.normal;
    }
    return reflection_of(in, albedo, select(1.0, saturate(alpha), translucent), metallic, roughness, normal, occlusion);
}

/// The reflection on a surface that is so at this pixel. `opacity` is how much
/// of its colour reaches the picture: a translucent one's alpha.
fn reflection_of(in: VertexOut, albedo: vec3<f32>, opacity: f32, metallic: f32, roughness: f32, normal: vec3<f32>, occlusion: f32) -> ReflectionSurface {
    let view_dir = normalize(scene.camera_pos - in.world_position);
    let asks = in.world_position + probe_nearer(in.world_position, dpdx(in.world_position), dpdy(in.world_position));
    let f0 = mix(vec3<f32>(0.04), albedo, metallic);
    let n_dot_v = max(dot(normal, view_dir), 0.0);
    let fresnel = fresnel_schlick_roughness(n_dot_v, f0, roughness);
    let share = occlusion * (1.0 - fog_factor(in.world_position)) * air_through(in.world_position) * opacity;

    var weight: vec3<f32>;
    var replaced: vec3<f32>;
    if (env_active()) {
        let brdf = env_brdf(n_dot_v, roughness);
        // As `ambient_image_based` weighs it, or `probe_ambient`.
        weight = select(fresnel, f0, PROBE_LIT) * brdf.x + brdf.y;
        let mirror = reflect(-view_dir, normal);
        if (PROBE_LIT) {
            let around = probe_light_here(asks, normalize(in.world_normal), normal, probe_lean(mirror, normal, roughness), roughness < PROBE_DULL);
            replaced = probe_mirror(around, mirror, normal, roughness) * weight;
            if (probe_lacks() > 0.0) {
                let without = fresnel * brdf.x + brdf.y;
                replaced = probe_comes(replaced, env_specular_sample(mirror, roughness) * without * env.lighting.z);
                weight = mix(weight, without, probe_lacks());
            }
        } else {
            replaced = env_specular_sample(mirror, roughness) * weight * env.lighting.z;
        }
    } else {
        // No Environment: the flat ambient term is all the light from around
        // a surface has, and the metal's share of it stood in for a reflection.
        let brdf = reflection_brdf(n_dot_v, roughness);
        weight = fresnel * brdf.x + brdf.y;
        replaced = albedo * scene.ambient * metallic;
    }

    // The depth in two half floats: its rounded value and what rounding lost.
    let depth = in.clip_position.z;
    let coarse = unpack2x16float(pack2x16float(vec2<f32>(depth, 0.0))).x;
    var out: ReflectionSurface;
    out.surface = vec4<f32>(octahedral(normal), coarse, select(roughness, 0.0, in.unlit > 0.5));
    out.replaced = vec4<f32>(replaced * share, depth - coarse);
    out.weight = vec4<f32>(sqrt(saturate(weight * share)), 1.0);
    return out;
}

@fragment
fn fs_reflection_surface(in: VertexOut, @builtin(front_facing) is_front: bool) -> ReflectionSurface {
    var surf = in;
    if (!is_front) {
        surf.world_normal = -surf.world_normal;
    }
    return reflection_surface(surf, false);
}

@fragment
fn fs_reflection_surface_translucent(in: VertexOut, @builtin(front_facing) is_front: bool) -> ReflectionSurface {
    var surf = in;
    if (!is_front) {
        surf.world_normal = -surf.world_normal;
    }
    return reflection_surface(surf, true);
}
