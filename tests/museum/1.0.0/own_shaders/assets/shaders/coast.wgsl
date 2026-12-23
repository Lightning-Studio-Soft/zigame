// Wet rock and sand: the engine's own light laid on in steps, the sky's on the edges, and the
// sea's air between it and the camera.

const SKY_VIEW: f32 = 0.6;
const step: f32 = 0.25;

struct ProbeLight {
    toward: vec3<f32>,
    amount: f32,
}

// How thick the air is at a height, in metres.
fn air_density(height: f32) -> f32 {
    return exp(-max(height, 0.0) * 0.35);
}

// What is seen of the sky in a direction, a little brighter toward the sun.
fn sky_view(direction: vec3<f32>) -> vec3<f32> {
    let toward_sun = max(dot(direction, env.sun.xyz), 0.0);
    return sky_radiance(direction) * (SKY_VIEW + 0.4 * pow(toward_sun, 8.0));
}

// The light a probe holds, on a surface that faces `normal`.
fn probe_light(probe: ProbeLight, normal: vec3<f32>) -> vec3<f32> {
    return sky_view(probe.toward) * max(dot(normal, probe.toward), 0.0) * probe.amount;
}

// A vertex's colour under a light.
fn lit_vertex(color: vec4<f32>, light: vec3<f32>) -> vec3<f32> {
    return color.rgb * light;
}

fn surface(in: Surface) -> vec4<f32> {
    let lit = pbr_lighting(in);
    // The lamps and the sun, in steps.
    let direct = direct_light(in);
    let level = dot(direct, vec3<f32>(0.2126, 0.7152, 0.0722));
    let stepped = direct * (floor(level / step) * step) / max(level, 0.001);
    let bounce = probe_light(ProbeLight(normalize(vec3<f32>(0.3, 0.8, -0.5)), 0.5), in.normal);
    let painted = lit_vertex(vec4<f32>(in.base_color, 1.0) * in.color, stepped * 0.4 + bounce + ambient_light(in));
    // The sky on the edges, sharper where the rock is wet.
    let facing = max(dot(in.normal, in.view_dir), 0.0);
    let shine = env_specular_sample(reflect(-in.view_dir, in.normal), in.roughness) * fresnel_schlick(facing, vec3<f32>(0.04));
    // Foam that comes and goes.
    let foam = smoothstep(0.92, 1.0, sin(in.world_position.x * 1.7 + in.world_position.z * 0.6 + in.time));
    var color = mix(lit, painted, 0.6) + shine * 0.5 + in.emissive + vec3<f32>(foam * 0.08);
    // The air on the way to the camera.
    let away = length(scene.camera_pos - in.world_position);
    let air = 1.0 - exp(-away * 0.012 * air_density(in.world_position.y));
    color = mix(color, sky_view(-in.view_dir), air);
    return vec4<f32>(color, in.alpha);
}
