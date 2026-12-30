// The middle shell follows the comb like the visible hair. The second
// fills holes between bent locks. Full retains detailed strand shadows.
struct FurLight { view_proj: mat4x4<f32> };
@group(0) @binding(0) var<uniform> scene: FurLight;
fn fur_level(v: FurIn, low: f32, reach: f32) -> f32 {
    if (v.controls.z == 0.0) { return 0.92 - f32(v.layer)*0.145; }
    return FUR_THROWS - f32(v.layer)*0.27;
}

@fragment fn fs_fur_shadow(s: Shell) {
    let cut = textureSampleLevel(fur_shape,fur_sampler,s.uv,0.0).a * s.size.x;
    if (cut < 0.0006 || s.height.x > cut) { discard; }
}

@fragment fn fs_fur_detailed_shadow(s: Shell) {
    let hair = fur_sample(s,0.0);
}

fn fur_clip(world: vec3<f32>) -> vec4<f32> {
    return scene.view_proj * vec4<f32>(world,1.0);
}
