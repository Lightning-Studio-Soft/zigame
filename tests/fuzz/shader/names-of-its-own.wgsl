// Stripes along world X, one metre apart.
fn stripe(at: f32) -> bool {
    return fract(at) < 0.5;
}

fn surface(in: Surface) -> vec4<f32> {
    let light = pbr_lighting(in);
    return vec4<f32>(select(vec3<f32>(0.03), light, stripe(in.world_position.x)), in.alpha);
}
