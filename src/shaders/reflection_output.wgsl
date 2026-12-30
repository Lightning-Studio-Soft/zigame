// What a screen-space reflection needs to know about the surface at a pixel
// (docs/RENDERING.md -> "Screen-space reflections", `gpu/post_reflections.zig`),
// shared by the lit and custom passes. Both draw against the main pass's depth.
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

/// The same three targets for a lit surface and a project's own mirror.
fn reflection_output(depth: f32, normal: vec3<f32>, roughness: f32, weight: vec3<f32>, replaced: vec3<f32>) -> ReflectionSurface {
    // The depth in two half floats: its rounded value and what rounding lost. Rounded by its bits, for NVIDIA's Vulkan driver takes a
    // number that is packed and unpacked at once for the number itself (`kept_halves` in sun_blocks.wgsl), and nothing seemed lost.
    let coarse = select(bitcast<f32>((bitcast<u32>(depth) + 0x1000u) & 0xffffe000u), 0.0, depth < 6.103515625e-5);
    var out: ReflectionSurface;
    out.surface = vec4<f32>(octahedral(normal), coarse, roughness);
    out.replaced = vec4<f32>(replaced, depth - coarse);
    out.weight = vec4<f32>(sqrt(saturate(weight)), 1.0);
    return out;
}
