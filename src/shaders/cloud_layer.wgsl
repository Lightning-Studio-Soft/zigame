// The clouds over the scene (docs/RENDERING.md → "Clouds"): what
// `clouds.wgsl` left for each ray, laid over the sky and over whatever stands
// farther away than the clouds do, inside the main pass and after its solid
// things. The depth it is tested with is the clouds' own, so a tower before
// them keeps its edge whatever the picture of the clouds is as large as.
// Concatenated after `sky.wgsl`.

@group(1) @binding(0) var cloud_light: texture_2d<f32>;
@group(1) @binding(1) var cloud_distance: texture_2d<f32>;

/// The beginning of `CloudFrame` in `clouds.wgsl`.
struct CloudRays {
    inv_view_proj: mat4x4<f32>,
};
@group(1) @binding(2) var<uniform> cloud_rays: CloudRays;

/// What lightning inside a cloud sends out through the piece of it at
/// `world_pos`, seen along `direction`: brightest over it, and more where the
/// cloud is thin. It is laid over the picture of the clouds and not walked with
/// them: they are walked over several frames, and a flash would stay in them.
fn clouds_lit_up(world_pos: vec3<f32>, direction: vec3<f32>) -> vec3<f32> {
    // From below the folds are those of the underside, a smooth one: how far
    // the walk came differs from ray to ray.
    var point = world_pos;
    let eye = env_cloud_place(scene.camera_pos);
    let under = env.clouds_layer.x + 0.1 * (env.clouds_layer.y - env.clouds_layer.x);
    var up = vec3<f32>(0.0, 1.0, 0.0);
    if (env.clouds_planet.w > 0.0) {
        up = normalize(scene.camera_pos - env.clouds_planet.xyz);
    }
    let rise = max(abs(dot(direction, up)), 0.02);
    var far = length(world_pos - scene.camera_pos);
    if (eye.w < under) {
        far = (under - eye.w) / rise;
        point = scene.camera_pos + direction * far;
    }
    let way = point - env.lightning.xyz;
    let near = 1.0 / (1.0 + dot(way, way) / 1.2e6);
    let place = env_cloud_place(point);
    // Far away many of them share a pixel.
    let blur = far * 0.006 / rise / env.clouds_moved.w;
    let large = mix(env_cloud_octave(place.xyz, 512.0, 11u), 0.5, saturate(blur / 256.0 - 0.5));
    let small = mix(env_cloud_octave(place.xyz, 256.0, 12u), 0.5, saturate(blur / 128.0 - 0.5));
    let thin = smoothstep(0.25, 0.75, 0.55 * large + 0.45 * small);
    return vec3<f32>(0.74, 0.84, 1.0) * (env.lightning.w * near * (0.25 + 0.95 * thin));
}

struct CloudPixel {
    @location(0) color: vec4<f32>,
    @builtin(frag_depth) depth: f32,
};

/// .rgb the light of the clouds at a pixel behind the air before them, .a the
/// share of what is behind them that they hide.
fn clouds_at(ndc: vec2<f32>) -> CloudPixel {
    let size = vec2<f32>(textureDimensions(cloud_light));
    let texel = vec2<f32>(ndc.x * 0.5 + 0.5, 0.5 - ndc.y * 0.5) * size;
    // Four soft looks around it: nine rays, which between them have looked at
    // nine places of every step.
    var sum = vec4<f32>(0.0);
    for (var corner = 0u; corner < 4u; corner = corner + 1u) {
        let aside = vec2<f32>(f32(corner & 1u), f32(corner >> 1u)) - 0.5;
        sum = sum + textureSampleLevel(cloud_light, env_sampler, clamp(texel + aside, vec2<f32>(0.5), size - 0.5) / size, 0.0) * 0.25;
    }
    let hides = 1.0 - sum.a;
    if (hides < 0.002) {
        discard;
    }
    let ray = vec2<i32>(clamp(texel, vec2<f32>(0.0), size - 1.0));
    let distance = textureLoad(cloud_distance, ray, 0).r;
    let near_point = cloud_rays.inv_view_proj * vec4<f32>(ndc, 0.0, 1.0);
    let far_point = cloud_rays.inv_view_proj * vec4<f32>(ndc, 1.0, 1.0);
    let direction = normalize(far_point.xyz / far_point.w - near_point.xyz / near_point.w);
    let world_pos = scene.camera_pos + direction * distance;
    var light = sum.rgb;
    if (!air_none()) {
        let air = air_before(world_pos);
        light = light * air.through + air.light * hides;
    }
    light = env_haze_over(light, direction, hides);
    if (env.lightning.w > 0.0) {
        // The haze before it takes a part and scatters some of that this way.
        let lit = clouds_lit_up(world_pos, direction) * hides;
        light = light + mix(lit, env_haze_over(lit, direction, 0.0), 0.6);
    }
    let clip = scene.view_proj * vec4<f32>(world_pos, 1.0);
    var out: CloudPixel;
    out.color = vec4<f32>(light, hides);
    // Farther than the camera sees is as far as its sky.
    out.depth = select(1.0, clamp(clip.z / clip.w, 0.0, 1.0), clip.w > 0.0);
    return out;
}

@fragment
fn fs_clouds(in: SkyOut) -> CloudPixel {
    var out = clouds_at(in.ndc);
    let shown = pow(saturate(aces_filmic(out.color.rgb / out.color.a)), vec3<f32>(1.0 / 2.2));
    out.color = vec4<f32>(shown * out.color.a, out.color.a);
    return out;
}

@fragment
fn fs_clouds_hdr(in: SkyOut) -> CloudPixel {
    return clouds_at(in.ndc);
}
