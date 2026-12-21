// A warm tint over the engine's own lighting.
fn surface(in: Surface) -> vec4<f32> {
    let lit = pbr_lighting(in);
    return vec4<f32>(lit.rgb * vec3<f32>(1.0, 0.85, 0.7), in.alpha);
}
