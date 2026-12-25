// How much smoke lies on a way through a cloud (docs/EFFECTS.md -> "Lit
// smoke"): a cloud's thickness falls off from its middle as a bell does
// (`Cloud`, `effects_cloud.wgsl`), so it is known without walking there.
// `effects_common.wgsl` is in front.

fn spread_of(cloud: Cloud, way: vec3<f32>) -> vec3<f32> {
    return cloud.main.xyz * way + vec3<f32>(
        cloud.mixed.x * way.y + cloud.mixed.y * way.z,
        cloud.mixed.x * way.x + cloud.mixed.z * way.z,
        cloud.mixed.y * way.x + cloud.mixed.z * way.y,
    );
}

// The share of a bell that lies before `at`, from -1 to 1.
fn before_in_bell(at: f32) -> f32 {
    return tanh(clamp(1.2 * at, -9.0, 9.0));
}

// How thick the cloud is between a puff that lies `off` its middle and a light
// `off_by` metres away, which way `way` is.
fn thickness(cloud: Cloud, off: vec3<f32>, way: vec3<f32>, off_by: f32) -> f32 {
    let turned = spread_of(cloud, way);
    let tight = max(dot(way, turned), 1e-9);
    let along = dot(off, turned);
    let beside = max(dot(off, spread_of(cloud, off)) - along * along / tight, 0.0);
    let scale = inverseSqrt(2.0 * tight);
    let ends = before_in_bell((along + tight * min(off_by, 1e4)) * scale);
    return cloud.main.w * inverseSqrt(tight) * exp(-0.5 * beside) * max(ends - before_in_bell(along * scale), 0.0);
}
