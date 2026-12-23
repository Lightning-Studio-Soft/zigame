struct Haze { color: vec3<f32> }
fn air_density(height: f32) -> f32 { return height; }
fn surface(in: Surface) -> vec4<f32> {
    /* let step = 0.5;
    return in.co