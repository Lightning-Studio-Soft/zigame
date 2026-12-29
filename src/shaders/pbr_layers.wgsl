// The layers a surface can have over plain metal and roughness
// (docs/RENDERING.md -> "Surface layers"): a clear coat, sheen, coloured or
// weak highlights, brushed metal, a thin film, glass and thin leaves. The glTF
// extensions' models (KHR_materials_*), over this engine's own highlight, so a
// layer at 0 is the plain surface.
//
// After `pbr.wgsl` in a module of its own (`gpu/layered_pipeline.zig`): the
// shader every other surface is drawn with does not hold a line of it. Each
// layer is an `override`, so a material pays for the ones it has.

override LAYER_SPECULAR: bool = false;
override LAYER_COAT: bool = false;
override LAYER_SHEEN: bool = false;
override LAYER_ANISOTROPY: bool = false;
override LAYER_IRIDESCENCE: bool = false;
override LAYER_TRANSMISSION: bool = false;
override LAYER_DIFFUSE_TRANSMISSION: bool = false;

// ─── What a material gives (group 3) ────────────────────────────────────────

/// The maps that are colours, one a layer.
@group(3) @binding(0) var layer_colors: texture_2d_array<f32>;
/// The maps that are numbers, one a layer.
@group(3) @binding(1) var layer_numbers: texture_2d_array<f32>;
/// The frame so far, its opaque half, linear, each level half the one before.
@group(3) @binding(2) var scene_behind: texture_2d<f32>;
@group(3) @binding(3) var scene_behind_sampler: sampler;
/// The frame's layered materials, by the instance's `flags.w` (a surface with
/// layers has no toon style).
@group(3) @binding(4) var<storage, read> layer_params: array<Layers>;

/// The numbers of a material's layers. Mirrors `LayerParams` in
/// `gpu/layered_pipeline.zig`, 128 bytes.
struct Layers {
    // .x how much coat, .y its roughness, .z its normal map's scale, .w maps.
    coat: vec4<f32>,
    // .rgb the sheen's colour, .w its roughness.
    sheen: vec4<f32>,
    // .rgb the reflectance head-on (from the index of refraction, tinted), .w the highlight's strength.
    specular: vec4<f32>,
    // .x how much passes through, .y the index of refraction, .z the thickness in metres, .w maps.
    transmission: vec4<f32>,
    // .rgb what a metre inside takes away, .w maps.
    absorption: vec4<f32>,
    // .x strength, .yz the direction's cosine and sine, .w maps.
    anisotropy: vec4<f32>,
    // .x strength, .y the film's index of refraction, .zw its thinnest and thickest, in nanometres.
    iridescence: vec4<f32>,
    // .rgb the colour of the light that comes through, .w how much does.
    diffuse_transmission: vec4<f32>,
};

/// The `slot`th map code a lane holds, five bits each: 0 is no map, else one
/// more than twice its array layer, plus 1 when the second UV layout lays it out.
fn map_code(lane: f32, slot: u32) -> u32 {
    return (u32(lane + 0.5) >> (slot * 5u)) & 31u;
}

fn code_uv(in: VertexOut, code: u32) -> vec2<f32> {
    return select(in.uv.xy, in.uv.zw, code != 0u && ((code - 1u) & 1u) == 1u);
}

/// Map `code` of the numbers, white without one. In uniform control flow.
fn number_map(in: VertexOut, code: u32) -> vec4<f32> {
    let texel = textureSampleBias(layer_numbers, material_sampler, code_uv(in, code), i32((max(code, 1u) - 1u) >> 1u), scene.mip_bias);
    return select(vec4<f32>(1.0), texel, code != 0u);
}

/// Map `code` of the colours, white without one. In uniform control flow.
fn color_map(in: VertexOut, code: u32) -> vec3<f32> {
    let texel = textureSampleBias(layer_colors, material_sampler, code_uv(in, code), i32((max(code, 1u) - 1u) >> 1u), scene.mip_bias);
    return select(vec3<f32>(1.0), texel.rgb, code != 0u);
}

// ─── The layers' models ─────────────────────────────────────────────────────

fn max3(v: vec3<f32>) -> f32 {
    return max(max(v.r, v.g), v.b);
}

fn pow5(x: f32) -> f32 {
    let x2 = x * x;
    return x2 * x2 * x;
}

/// GGX stretched along the grain: `at` and `ab` are its widths along the
/// tangent and across it.
fn distribution_ggx_stretched(n_dot_h: f32, t_dot_h: f32, b_dot_h: f32, at: f32, ab: f32) -> f32 {
    let a2 = at * ab;
    let f = vec3<f32>(ab * t_dot_h, at * b_dot_h, a2 * n_dot_h);
    let w2 = a2 / dot(f, f);
    return a2 * w2 * w2 / PI;
}

/// The stretched lobe's shadowing, over `4 (n.l) (n.v)`.
fn visibility_stretched(n_dot_l: f32, n_dot_v: f32, b_dot_v: f32, t_dot_v: f32, t_dot_l: f32, b_dot_l: f32, at: f32, ab: f32) -> f32 {
    let view = n_dot_l * length(vec3<f32>(at * t_dot_v, ab * b_dot_v, n_dot_v));
    let light = n_dot_v * length(vec3<f32>(at * t_dot_l, ab * b_dot_l, n_dot_l));
    return clamp(0.5 / max(view + light, 1e-5), 0.0, 1.0);
}

/// Charlie's distribution (Estevez and Kulla 2017): fibres that catch the
/// light at the silhouette.
fn distribution_sheen(n_dot_h: f32, alpha: f32) -> f32 {
    let inverse = 1.0 / alpha;
    let sin2 = max(1.0 - n_dot_h * n_dot_h, 0.0078125);
    return (2.0 + inverse) * pow(sin2, inverse * 0.5) / (2.0 * PI);
}

fn sheen_lambda_curve(x: f32, alpha: f32) -> f32 {
    let t = (1.0 - alpha) * (1.0 - alpha);
    let a = mix(21.5473, 25.3245, t);
    let b = mix(3.82987, 3.32435, t);
    let c = mix(0.19823, 0.16801, t);
    let d = mix(-1.97760, -1.27393, t);
    let e = mix(-4.32054, -4.85967, t);
    return a / (1.0 + b * pow(x, c)) + d * x + e;
}

fn sheen_lambda(cosine: f32, alpha: f32) -> f32 {
    if (cosine < 0.5) {
        return exp(sheen_lambda_curve(cosine, alpha));
    }
    return exp(2.0 * sheen_lambda_curve(0.5, alpha) - sheen_lambda_curve(1.0 - cosine, alpha));
}

fn visibility_sheen(n_dot_l: f32, n_dot_v: f32, alpha: f32) -> f32 {
    return clamp(1.0 / ((1.0 + sheen_lambda(n_dot_v, alpha) + sheen_lambda(n_dot_l, alpha)) * 4.0 * n_dot_v * n_dot_l), 0.0, 1.0);
}

/// How much of a light from everywhere the sheen sends to the eye, and so how
/// much less reaches what is under it: the lobe above integrated over the
/// hemisphere and fitted, within 0.04 of the integral from roughness 0.1 up.
fn sheen_albedo(cosine: f32, roughness: f32) -> f32 {
    let r = max(roughness, 0.1);
    let inverse = 1.0 / r;
    let x = saturate(cosine);
    return saturate(exp(
        (-0.638 + 0.252 * r + 0.117 * inverse)
            + x * (0.132 - 0.456 * r - 1.222 * inverse)
            + x * x * x * (2.548 - 0.647 * r - 1.703 * inverse),
    ));
}

/// The thin film's colour (Belcour and Barla 2017, as KHR_materials_iridescence
/// gives it): what the film and the surface under it, `base_f0`, reflect
/// together at `cosine`, `thickness` in nanometres.
fn thin_film(film_ior: f32, cosine: f32, thickness: f32, base_f0: vec3<f32>) -> vec3<f32> {
    // A film of no thickness is no film.
    let ior = mix(1.0, film_ior, smoothstep(0.0, 0.03, thickness));
    let sin2 = (1.0 - cosine * cosine) / (ior * ior);
    let cos2 = 1.0 - sin2;
    if (cos2 < 0.0) {
        return vec3<f32>(1.0);
    }
    let inside = sqrt(cos2);
    let r0 = pow2((ior - 1.0) / (ior + 1.0));
    let r12 = r0 + (1.0 - r0) * pow5(saturate(1.0 - cosine));
    let t121 = 1.0 - r12;
    let phi12 = select(0.0, PI, ior < 1.0);
    let phi21 = PI - phi12;
    // The base as an index of refraction, for the second boundary.
    let root = sqrt(clamp(base_f0, vec3<f32>(0.0), vec3<f32>(0.9999)));
    let base_ior = (1.0 + root) / (1.0 - root);
    let ratio = (base_ior - ior) / (base_ior + ior);
    let r1 = ratio * ratio;
    let r23 = r1 + (vec3<f32>(1.0) - r1) * pow5(saturate(1.0 - inside));
    let phi23 = select(vec3<f32>(0.0), vec3<f32>(PI), base_ior < vec3<f32>(ior));
    let path = 2.0 * ior * thickness * inside;
    let phi = vec3<f32>(phi21) + phi23;
    let r123 = clamp(r12 * r23, vec3<f32>(1e-5), vec3<f32>(0.9999));
    let r123_root = sqrt(r123);
    let rs = t121 * t121 * r23 / (vec3<f32>(1.0) - r123);
    var color = vec3<f32>(r12) + rs;
    var c = rs - t121;
    for (var m: i32 = 1; m <= 2; m = m + 1) {
        c = c * r123_root;
        color = color + c * 2.0 * film_sensitivity(f32(m) * path, f32(m) * phi);
    }
    return max(color, vec3<f32>(0.0));
}

fn pow2(x: f32) -> f32 {
    return x * x;
}

/// How red, green and blue answer a path difference in nanometres: the eye's
/// curves in Fourier space, then XYZ to linear sRGB.
fn film_sensitivity(path: f32, shift: vec3<f32>) -> vec3<f32> {
    let phase = 2.0 * PI * path * 1.0e-9;
    let value = vec3<f32>(5.4856e-13, 4.4201e-13, 5.2481e-13);
    let position = vec3<f32>(1.6810e+06, 1.7953e+06, 2.2084e+06);
    let variance = vec3<f32>(4.3278e+09, 9.3046e+09, 6.6121e+09);
    var xyz = value * sqrt(2.0 * PI * variance) * cos(position * phase + shift) * exp(-(phase * phase) * variance);
    xyz.x = xyz.x + 9.7470e-14 * sqrt(2.0 * PI * 4.5282e+09) * cos(2.2399e+06 * phase + shift.x) * exp(-4.5282e+09 * phase * phase);
    xyz = xyz / 1.0685e-7;
    return vec3<f32>(
        dot(vec3<f32>(3.2404542, -1.5371385, -0.4985314), xyz),
        dot(vec3<f32>(-0.9692660, 1.8760108, 0.0415560), xyz),
        dot(vec3<f32>(0.0556434, -0.2040259, 1.0572252), xyz),
    );
}

/// What is behind the surface, seen through it: the opaque picture where the
/// bent ray leaves the glass, blurred by its roughness, less what the glass
/// takes on the way.
fn seen_through(world_position: vec3<f32>, normal: vec3<f32>, view_dir: vec3<f32>, layers: Layers, thickness: f32, roughness: f32) -> vec3<f32> {
    let ior = layers.transmission.y;
    let bent = refract(-view_dir, normal, 1.0 / ior);
    let ray = select(-view_dir, normalize(bent), dot(bent, bent) > 1e-6) * thickness;
    let clip = scene.view_proj * vec4<f32>(world_position + ray, 1.0);
    let uv = vec2<f32>(clip.x, -clip.y) / max(clip.w, 1e-4) * 0.5 + 0.5;
    let size = vec2<f32>(textureDimensions(scene_behind));
    // Glass of index 1 bends nothing, however rough.
    let spread = roughness * clamp(ior * 2.0 - 2.0, 0.0, 1.0);
    let behind = textureSampleLevel(scene_behind, scene_behind_sampler, uv, log2(size.x) * spread).rgb;
    return behind * exp(-layers.absorption.rgb * length(ray));
}

// ─── Shading ────────────────────────────────────────────────────────────────

/// `shade` for a surface with layers: the same maps, light list, shadows and
/// fog, the layers laid over (and, for glass and leaves, through) the base.
fn shade_layers(in: VertexOut) -> Shaded {
    // Every read that takes its own derivatives, before the first branch on
    // the pixel (see `read_maps`); the branches here are on constants.
    let maps = read_maps(in);
    let layers = layer_params[u32(in.style + 0.5)];
    var coat_weight = layers.coat.x;
    var coat_roughness = layers.coat.y;
    var coat_texel = vec3<f32>(0.0, 0.0, 1.0);
    var coat_duv_dx = vec2<f32>(0.0);
    var coat_duv_dy = vec2<f32>(0.0);
    if (LAYER_COAT) {
        coat_weight = coat_weight * number_map(in, map_code(layers.coat.w, 0u)).r;
        coat_roughness = coat_roughness * number_map(in, map_code(layers.coat.w, 1u)).g;
        let code = map_code(layers.coat.w, 2u);
        let texel = number_map(in, code).xyz * 2.0 - 1.0;
        coat_texel = select(coat_texel, texel, code != 0u);
        coat_duv_dx = dpdx(code_uv(in, code));
        coat_duv_dy = dpdy(code_uv(in, code));
    }
    var sheen_color = layers.sheen.rgb;
    var sheen_roughness = layers.sheen.w;
    if (LAYER_SHEEN) {
        sheen_color = sheen_color * color_map(in, map_code(layers.transmission.w, 2u));
        sheen_roughness = sheen_roughness * number_map(in, map_code(layers.transmission.w, 3u)).a;
    }
    var specular_f0 = vec3<f32>(0.04);
    var specular_weight = 1.0;
    if (LAYER_SPECULAR) {
        specular_weight = layers.specular.w * number_map(in, map_code(layers.absorption.w, 0u)).a;
        specular_f0 = min(layers.specular.rgb * color_map(in, map_code(layers.absorption.w, 1u)), vec3<f32>(1.0)) * specular_weight;
    }
    var transmission = layers.transmission.x;
    var thickness = layers.transmission.z;
    if (LAYER_TRANSMISSION) {
        transmission = transmission * number_map(in, map_code(layers.transmission.w, 0u)).r;
        thickness = thickness * number_map(in, map_code(layers.transmission.w, 1u)).g;
    }
    var grain = layers.anisotropy.yz;
    var stretch = layers.anisotropy.x;
    if (LAYER_ANISOTROPY) {
        let code = map_code(layers.absorption.w, 2u);
        let texel = number_map(in, code).xyz;
        if (code != 0u) {
            let turned = texel.xy * 2.0 - 1.0;
            grain = vec2<f32>(grain.x * turned.x - grain.y * turned.y, grain.y * turned.x + grain.x * turned.y);
            stretch = stretch * texel.z;
        }
    }
    var film = layers.iridescence.x;
    var film_thickness = layers.iridescence.w;
    if (LAYER_IRIDESCENCE) {
        film = film * number_map(in, map_code(layers.absorption.w, 3u)).r;
        film_thickness = mix(layers.iridescence.z, layers.iridescence.w, number_map(in, map_code(layers.anisotropy.w, 0u)).g);
    }
    var through = layers.diffuse_transmission.w;
    var through_color = layers.diffuse_transmission.rgb;
    if (LAYER_DIFFUSE_TRANSMISSION) {
        through = through * number_map(in, map_code(layers.anisotropy.w, 1u)).a;
        through_color = through_color * color_map(in, map_code(layers.anisotropy.w, 2u));
    }

    // From here as `shade_maps`.
    let geometric_normal = normalize(in.world_normal);
    let view_dir = normalize(scene.camera_pos - in.world_position);
    var albedo = in.material.xyz * maps.base.rgb;
    let alpha = in.material.w * maps.base.a;
    let cut_out = in.alpha_cutoff > 0.0 && alpha < in.alpha_cutoff;
    // ONE `discard`, as there: with two in a row an Apple GPU wrote the pixels
    // it was to throw away, black and with their depth.
    if (LIT_HOLES && (cut_out || faded_out(in.fade, in.clip_position.xy))) {
        discard;
    }
    let emissive = in.emissive.xyz * maps.emissive;
    let fog = fog_factor(in.world_position);
    var metallic = clamp(in.pbr.x * maps.surface.b, 0.0, 1.0);
    var roughness = max(in.pbr.y * maps.surface.g, 0.04);
    var ao = maps.occlusion;
    let receives_shadows = in.receive_shadows > 0.5;
    var normal = mapped_normal(in, geometric_normal, maps);
    if (LIT_WEATHER) {
        let out = env_weathered(in.world_position, geometric_normal, env_weather_share(in.pbr.w), Weathered(albedo, metallic, roughness, ao, normal, 0.0, 0.0));
        albedo = out.albedo;
        metallic = out.metallic;
        roughness = out.roughness;
        ao = out.occlusion;
        normal = out.normal;
        // Snow hides the layers with the rest.
        let bare = 1.0 - out.snow;
        coat_weight = coat_weight * bare;
        sheen_color = sheen_color * bare;
        transmission = transmission * bare;
        stretch = stretch * bare;
        film = film * bare;
        through = through * bare;
    }
    let n_dot_v = max(dot(normal, view_dir), 0.001);

    var f0 = mix(specular_f0, albedo, metallic);
    let f90 = mix(specular_weight, 1.0, metallic);
    var film_color = vec3<f32>(0.0);
    if (LAYER_IRIDESCENCE) {
        film_color = thin_film(layers.iridescence.y, n_dot_v, film_thickness, f0);
    }

    // The grain's axes: along the mesh's u, turned by the rotation.
    var tangent = vec3<f32>(0.0);
    var bitangent = vec3<f32>(0.0);
    var along = roughness * roughness;
    let across = along;
    if (LAYER_ANISOTROPY) {
        let frame = grain_frame(normal, maps);
        tangent = normalize(frame[0] * grain.x + frame[1] * grain.y);
        bitangent = cross(normal, tangent);
        along = mix(along, 1.0, stretch * stretch);
    }

    var coat_normal = geometric_normal;
    var coat_fresnel = 0.0;
    var coat_n_dot_v = 1.0;
    coat_roughness = clamp(coat_roughness, 0.04, 1.0);
    if (LAYER_COAT) {
        if (map_code(layers.coat.w, 2u) != 0u) {
            coat_normal = bend_normal(geometric_normal, maps.dp_dx, maps.dp_dy, coat_duv_dx, coat_duv_dy, normalize(vec3<f32>(coat_texel.xy * layers.coat.z, coat_texel.z)));
        }
        coat_n_dot_v = max(dot(coat_normal, view_dir), 0.001);
        coat_fresnel = coat_weight * (0.04 + 0.96 * pow5(saturate(1.0 - coat_n_dot_v)));
    }

    // What the sheen takes from under it, at this view.
    var under_sheen = 1.0;
    if (LAYER_SHEEN) {
        under_sheen = 1.0 - max3(sheen_color) * sheen_albedo(n_dot_v, sheen_roughness);
    }

    // The light from around: the sky's with an Environment, the flat term
    // without one, as the plain surface has it.
    var ambient_diffuse = vec3<f32>(scene.ambient);
    var ambient_behind = ambient_diffuse;
    var ambient_specular = vec3<f32>(0.0);
    var ambient_coat = vec3<f32>(scene.ambient);
    var diffuse_share = vec3<f32>(1.0);
    var reflected_share = f0;
    if (env_active()) {
        var mirror = reflect(-view_dir, normal);
        if (LAYER_ANISOTROPY) {
            // Bent toward the grain, so the sky smears across it.
            let plane = cross(bitangent, view_dir);
            let grain_normal = cross(plane, bitangent);
            let bend = 1.0 - stretch * (1.0 - roughness);
            let bent = normalize(mix(grain_normal, normal, bend * bend * bend * bend));
            mirror = reflect(-view_dir, bent);
        }
        var fresnel = f0;
        if (!PROBE_LIT || probe_lacks() > 0.0) {
            fresnel = f0 + (max(vec3<f32>(1.0 - roughness) * f90, f0) - f0) * pow5(saturate(1.0 - n_dot_v));
        }
        if (PROBE_LIT) {
            fresnel = mix(f0, fresnel, probe_lacks());
        }
        if (LAYER_IRIDESCENCE) {
            fresnel = mix(fresnel, film_color, film);
        }
        let brdf = env_brdf(n_dot_v, roughness);
        reflected_share = fresnel * brdf.x + brdf.y * f90;
        diffuse_share = (vec3<f32>(1.0) - fresnel) * (1.0 - metallic);
        if (!PROBE_LIT || probe_lacks() > 0.0) {
            ambient_diffuse = sh_irradiance(normal) * env.lighting.y;
            ambient_behind = sh_irradiance(-normal) * env.lighting.y;
            ambient_specular = env_specular_sample(mirror, roughness) * reflected_share * env.lighting.z;
            if (LAYER_COAT) {
                ambient_coat = env_specular_sample(reflect(-view_dir, coat_normal), coat_roughness) * env.lighting.z;
            }
        }
        if (PROBE_LIT) {
            // The light probes', as `probe_ambient` has it.
            let asks = in.world_position + probe_nearer(in.world_position, maps.dp_dx, maps.dp_dy);
            var around: ProbeLight;
            if (LAYER_TRANSMISSION) {
                // Glass is not in the picture of that light.
                around = probe_in_air(in.world_position, normal, probe_lean(mirror, normal, roughness));
            } else {
                around = probe_light_here(asks, geometric_normal, normal, probe_lean(mirror, normal, roughness), true);
            }
            let found = probe_matte(around, normal);
            let shine = probe_mirror(around, mirror, normal, roughness) * reflected_share;
            var behind = vec3<f32>(0.0);
            if (LAYER_DIFFUSE_TRANSMISSION) {
                behind = probe_behind(in.world_position, geometric_normal, found, around.share);
            }
            var coat = vec3<f32>(0.0);
            if (LAYER_COAT) {
                coat = probe_mirror(around, reflect(-view_dir, coat_normal), coat_normal, coat_roughness);
            }
            if (probe_lacks() > 0.0) {
                ambient_diffuse = probe_comes(found, ambient_diffuse);
                ambient_behind = probe_comes(behind, ambient_behind);
                ambient_specular = probe_comes(shine, ambient_specular);
                ambient_coat = probe_comes(coat, ambient_coat);
            } else {
                ambient_diffuse = found;
                ambient_behind = behind;
                ambient_specular = shine;
                ambient_coat = coat;
            }
        }
    }

    // The base's body: its own colour, with what comes through in its place.
    var body = albedo * diffuse_share * ambient_diffuse;
    let dielectric = 1.0 - metallic;
    if (LAYER_DIFFUSE_TRANSMISSION) {
        through = through * dielectric;
        body = mix(body, through_color * diffuse_share * ambient_behind, through);
    }
    // Occlusion is of light from around; what is seen through is not that.
    body = body * ao;
    if (LAYER_TRANSMISSION) {
        transmission = transmission * dielectric;
        // The roughness before the floor the highlight keeps: clear glass is clear.
        let behind = seen_through(in.world_position, normal, view_dir, layers, thickness, saturate(in.pbr.y * maps.surface.g));
        body = mix(body, behind * albedo * (vec3<f32>(1.0) - min(reflected_share, vec3<f32>(1.0))), transmission);
    }
    var color = (body + ambient_specular * ao) * under_sheen;
    if (LAYER_SHEEN) {
        color = color + ambient_diffuse * sheen_color * sheen_albedo(n_dot_v, sheen_roughness) * ao;
    }
    var coat_light = ambient_coat * coat_fresnel * ao;

    let cluster = cluster_offsets[get_cluster_index(in.clip_position)];
    for (var i: u32 = 0u; i < cluster.count; i = i + 1u) {
        let light_idx = cluster_light_indices[cluster.offset + i];
        let light = lights[light_idx];
        let light_dir = light_direction(light, in.world_position);
        let facing = dot(normal, light_dir);
        // A leaf is lit from behind too, and its shadow looked up from there.
        var shadow_normal = normal;
        if (LAYER_DIFFUSE_TRANSMISSION && facing < 0.0) {
            shadow_normal = -normal;
        }
        let shadow = light_shadow(light, light_idx, in.world_position, shadow_normal, receives_shadows);
        let radiance = light_radiance(light, in.world_position) * shadow;

        let half_dir = normalize(view_dir + light_dir);
        let n_dot_l = max(facing, 0.0);
        let n_dot_h = max(dot(normal, half_dir), 0.0);
        let h_dot_v = max(dot(half_dir, view_dir), 0.0);

        var lobe: f32;
        if (LAYER_ANISOTROPY) {
            lobe = distribution_ggx_stretched(n_dot_h, dot(tangent, half_dir), dot(bitangent, half_dir), along, across)
                * visibility_stretched(n_dot_l, n_dot_v, dot(bitangent, view_dir), dot(tangent, view_dir), dot(tangent, light_dir), dot(bitangent, light_dir), along, across);
        } else {
            lobe = distribution_ggx(n_dot_h, roughness) * geometry_smith(n_dot_v, n_dot_l, roughness) / (4.0 * n_dot_v * n_dot_l + 0.0001);
        }
        var fresnel = f0 + (vec3<f32>(f90) - f0) * pow5(saturate(1.0 - h_dot_v));
        if (LAYER_IRIDESCENCE) {
            fresnel = mix(fresnel, film_color, film);
        }
        var diffuse = (vec3<f32>(1.0) - fresnel) * dielectric * albedo / PI * n_dot_l;
        if (LAYER_DIFFUSE_TRANSMISSION) {
            diffuse = mix(diffuse, through_color / PI * max(-facing, 0.0), through);
        }
        if (LAYER_TRANSMISSION) {
            diffuse = diffuse * (1.0 - transmission);
        }
        var lit = diffuse + fresnel * lobe * n_dot_l;
        if (LAYER_SHEEN) {
            let alpha_sheen = max(sheen_roughness, 0.07) * max(sheen_roughness, 0.07);
            let fibres = distribution_sheen(n_dot_h, alpha_sheen) * visibility_sheen(max(n_dot_l, 0.001), n_dot_v, alpha_sheen);
            let kept = min(under_sheen, 1.0 - max3(sheen_color) * sheen_albedo(n_dot_l, sheen_roughness));
            lit = lit * kept + sheen_color * fibres * n_dot_l;
        }
        color = color + lit * radiance;
        if (LAYER_COAT) {
            let coat_n_dot_l = max(dot(coat_normal, light_dir), 0.0);
            let coat_n_dot_h = max(dot(coat_normal, half_dir), 0.0);
            let coat_lobe = distribution_ggx(coat_n_dot_h, coat_roughness) * geometry_smith(coat_n_dot_v, coat_n_dot_l, coat_roughness) / (4.0 * coat_n_dot_v * coat_n_dot_l + 0.0001);
            coat_light = coat_light + coat_weight * (0.04 + 0.96 * pow5(saturate(1.0 - h_dot_v))) * coat_lobe * coat_n_dot_l * radiance;
        }
    }
    color = color + emissive;
    // The coat is over all of it, the glow included.
    if (LAYER_COAT) {
        color = color * (1.0 - coat_fresnel) + coat_light;
    }
    return Shaded(color, alpha, false, fog);
}

/// The surface's axes along its u and up its picture, the way v falls: the
/// mesh's UVs as the pixel's neighbours see them, as `bend_normal` has its
/// own. Any pair will do where they collapse.
fn grain_frame(normal: vec3<f32>, maps: Maps) -> mat2x3<f32> {
    let spread = maps.duv_dx.x * maps.duv_dy.y - maps.duv_dy.x * maps.duv_dx.y;
    let turn = select(-1.0, 1.0, spread >= 0.0);
    var along = (maps.duv_dy.y * maps.dp_dx - maps.duv_dx.y * maps.dp_dy) * turn;
    let down = (maps.duv_dx.x * maps.dp_dy - maps.duv_dy.x * maps.dp_dx) * turn;
    along = along - normal * dot(normal, along);
    if (dot(along, along) < 1e-16) {
        let helper = select(vec3<f32>(1.0, 0.0, 0.0), vec3<f32>(0.0, 1.0, 0.0), abs(normal.x) > 0.9);
        along = helper - normal * dot(normal, helper);
    }
    let tangent = normalize(along);
    // A mirrored layout has its picture's up on the other side.
    let up = cross(normal, tangent);
    return mat2x3<f32>(tangent, select(up, -up, dot(up, down) > 0.0));
}

/// The side of the surface that its shadow is looked up from: a leaf is lit from behind too.
fn sun_side(normal: vec3<f32>) -> vec3<f32> {
    return select(normal, -normal, LAYER_DIFFUSE_TRANSMISSION && dot(normal, sun_meets_away()) > 0.0);
}

@fragment
fn fs_layers(in: VertexOut, @builtin(front_facing) is_front: bool) -> @location(0) vec4<f32> {
    var surf = in;
    if (!is_front) {
        surf.world_normal = -surf.world_normal;
    }
    sun_normal_see(surf.world_normal, surf.world_position);
    sun_see(sun_side(surf.world_normal), surf.world_position, in.clip_position.xy, SHADOW_TENT_PBR, in.receive_shadows > 0.5);
    let shaded = shade_layers(surf);
    var color = shaded.color;
    if (shaded.fog > 0.0) {
        color = mix(color, env.fog_color.rgb, shaded.fog);
    }
    return vec4<f32>(pow(saturate(aces_filmic(air_over(color, in.world_position))), vec3<f32>(1.0 / 2.2)), shaded.alpha);
}

@fragment
fn fs_layers_hdr(in: VertexOut, @builtin(front_facing) is_front: bool) -> @location(0) vec4<f32> {
    var surf = in;
    if (!is_front) {
        surf.world_normal = -surf.world_normal;
    }
    sun_normal_see(surf.world_normal, surf.world_position);
    sun_see(sun_side(surf.world_normal), surf.world_position, in.clip_position.xy, SHADOW_TENT_PBR, in.receive_shadows > 0.5);
    let shaded = shade_layers(surf);
    var color = shaded.color;
    if (shaded.fog > 0.0) {
        color = mix(color, env.fog_color.rgb, shaded.fog);
    }
    return vec4<f32>(air_over(color, in.world_position), shaded.alpha);
}
