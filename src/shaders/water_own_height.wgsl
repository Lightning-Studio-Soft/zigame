// A surface as a project's own `fn water_height(at: vec2<f32>) -> f32` has it. Lower
// than `Water.shader_reach` says it may be, there is no water at that place.

fn water_lifted(place: vec2<f32>, world: vec2<f32>, wide: f32) -> f32 {
    let high = water_height(world);
    return select(min(high, water_data.reach.w), -1e9, high < -water_data.reach.z);
}

fn water_leans(place: vec2<f32>, world: vec2<f32>, wide: f32) -> vec3<f32> {
    let off = clamp(wide, 0.05, 3.0);
    let east = water_height(world + vec2<f32>(off, 0.0)) - water_height(world - vec2<f32>(off, 0.0));
    let south = water_height(world + vec2<f32>(0.0, off)) - water_height(world - vec2<f32>(0.0, off));
    // The world's ways, as the water has them.
    let rises = vec3<f32>(east, 0.0, south) / (2.0 * off);
    return vec3<f32>(dot(rises, water_data.along.xyz), dot(rises, water_data.across.xyz), 0.0);
}
