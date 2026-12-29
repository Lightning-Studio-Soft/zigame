// Group 0 is the frame's own scene, lights and environment. The picture
// can be larger than its depth buffer. Always locate a sample by UV.
struct ScreenUniforms {
    clip_to_eye: mat4x4<f32>,
    values: array<vec4<f32>, 4>,
    grain: vec4<f32>,
};

@group(1) @binding(0) var<uniform> screen_data: ScreenUniforms;
@group(1) @binding(1) var screen_picture: texture_2d<f32>;
@group(1) @binding(2) var screen_depth: texture_depth_2d;
@group(1) @binding(3) var screen_clamp: sampler;
@group(1) @binding(4) var shader_texture1: texture_2d<f32>;
@group(1) @binding(5) var shader_texture2: texture_2d<f32>;
@group(1) @binding(6) var shader_sampler: sampler;

struct Screen {
    color: vec3<f32>,
    uv: vec2<f32>,
    pixel_size: vec2<f32>,
    distance: f32,
    sky: bool,
    world_position: vec3<f32>,
    ray: vec3<f32>,
    normal: vec3<f32>,
    time: f32,
    camera_position: vec3<f32>,
    sun_direction: vec3<f32>,
    sun_light: vec3<f32>,
    fog_color: vec4<f32>,
    fog_params: vec4<f32>,
    fog_params2: vec4<f32>,
    values: array<f32, 16>,
};

fn screen_color(uv: vec2<f32>) -> vec3<f32> {
    return textureSampleLevel(screen_picture, screen_clamp, uv, 0.0).rgb;
}

// Depth on a triangle is a plane in screen coordinates. When one depth
// texel spans several output pixels, follow the slope on this side of a
// silhouette. Repeating the nearest depth draws stripes on a receding floor.
fn screen_slope(at: vec2<i32>, step_xy: vec2<i32>, last: vec2<i32>, center: f32) -> f32 {
    let ahead = textureLoad(screen_depth, min(at + step_xy, last), 0) - center;
    let back = center - textureLoad(screen_depth, max(at - step_xy, vec2<i32>(0)), 0);
    let slope = select(back, ahead, abs(ahead) < abs(back));
    return select(0.0, slope, ahead * back > 0.0);
}

fn screen_depth_at(uv: vec2<f32>) -> f32 {
    let size = textureDimensions(screen_depth);
    let last = vec2<i32>(size) - 1;
    let pixel = uv * vec2<f32>(size);
    let at = clamp(vec2<i32>(pixel), vec2<i32>(0), last);
    let depth = textureLoad(screen_depth, at, 0);
    if (all(size >= textureDimensions(screen_picture)) || depth >= 1.0) { return depth; }
    let slope = vec2<f32>(screen_slope(at, vec2<i32>(1, 0), last, depth),
                          screen_slope(at, vec2<i32>(0, 1), last, depth));
    let delta = clamp(pixel - (vec2<f32>(at) + 0.5), vec2<f32>(-0.5), vec2<f32>(0.5));
    return clamp(depth + dot(delta, slope), 0.0, 0.99999994);
}

// Invert a view with its translation removed. Subtracting the camera from
// two large world positions would lose the difference between neighbours.
fn screen_offset(uv: vec2<f32>, depth: f32) -> vec3<f32> {
    let clip = vec4<f32>(uv.x * 2.0 - 1.0, 1.0 - uv.y * 2.0, depth, 1.0);
    let eye = screen_data.clip_to_eye * clip;
    return eye.xyz / max(eye.w, 1e-8);
}

fn screen_distance(uv: vec2<f32>) -> f32 {
    let at = saturate(uv);
    return length(screen_offset(at, screen_depth_at(at)));
}

// Pick the neighbour on this side of a depth break on each axis.
fn screen_tangent(uv: vec2<f32>, step_uv: vec2<f32>, center: vec3<f32>) -> vec3<f32> {
    let ahead = uv + step_uv;
    let back = uv - step_uv;
    let a = screen_offset(ahead, screen_depth_at(ahead)) - center;
    let b = center - screen_offset(back, screen_depth_at(back));
    return select(b, a, dot(a, a) < dot(b, b));
}

fn screen_normal(uv: vec2<f32>) -> vec3<f32> {
    let at = saturate(uv);
    let depth = screen_depth_at(at);
    if (depth >= 1.0) { return vec3<f32>(0.0); }
    let center = screen_offset(at, depth);
    let step_uv = 1.0 / vec2<f32>(textureDimensions(screen_depth));
    let right = screen_tangent(at, vec2<f32>(step_uv.x, 0.0), center);
    let up = screen_tangent(at, vec2<f32>(0.0, -step_uv.y), center);
    let normal = cross(right, up);
    return normal * inverseSqrt(max(dot(normal, normal), 1e-30));
}

@vertex
fn vs_screen(@builtin(vertex_index) index: u32) -> @builtin(position) vec4<f32> {
    let uv = vec2<f32>(f32((index << 1u) & 2u), f32(index & 2u));
    return vec4<f32>(uv.x * 2.0 - 1.0, 1.0 - uv.y * 2.0, 0.0, 1.0);
}

@fragment
fn fs_screen(@builtin(position) pixel: vec4<f32>) -> @location(0) vec4<f32> {
    var input: Screen;
    input.pixel_size = 1.0 / vec2<f32>(textureDimensions(screen_picture));
    input.uv = pixel.xy * input.pixel_size;
    let here = textureLoad(screen_picture, vec2<i32>(pixel.xy), 0);
    input.color = here.rgb;
    let depth = screen_depth_at(input.uv);
    let offset = screen_offset(input.uv, depth);
    input.distance = length(offset);
    input.sky = depth >= 1.0;
    input.world_position = scene.camera_pos + offset;
    input.ray = normalize(offset);
    if (scene.orthographic != 0u) {
        input.ray = normalize(screen_offset(input.uv, 1.0) - screen_offset(input.uv, 0.0));
    }
    input.normal = screen_normal(input.uv);
    input.time = scene.time;
    input.camera_position = scene.camera_pos;
    for (var index = 0u; index < scene.light_count; index++) {
        let light = lights[index];
        if (light.direction_kind.w == 0.0) {
            input.sun_direction = -light.direction_kind.xyz;
            input.sun_light = light.color_intensity.rgb * light.color_intensity.w;
            break;
        }
    }
    input.fog_color = env.fog_color;
    input.fog_params = env.fog_params;
    input.fog_params2 = env.fog_params2;
    // Into an array of its own first: Direct3D's older compiler has no write by a running index into one that a structure has.
    var values: array<f32, 16>;
    for (var lane = 0u; lane < 16u; lane++) {
        values[lane] = screen_data.values[lane / 4u][lane % 4u];
    }
    input.values = values;
    var result = screen(input);
    // For the display stage keep grain after the project, before FXAA: as strong as the composite's own, which adds it
    // ahead of the display's curve.
    if (screen_data.grain.x > 0.0) {
        let p = pixel.xy + screen_data.grain.y * vec2<f32>(37.0, 17.0);
        var h = fract(p.xyx * 0.1031);
        h += dot(h, h.yzx + 33.33);
        let noise = fract((h.x + h.y) * h.z) - 0.5;
        let light = pow(max(result, vec3<f32>(0.0)), vec3<f32>(2.2)) + noise * screen_data.grain.x * 0.25;
        result = pow(saturate(light), vec3<f32>(1.0 / 2.2));
    }
    return vec4<f32>(result, here.a);
}
