// Sea air. Each helper here is called what the engine calls one of its own.
const step: f32 = 0.25;
const LIT_HAZE = 0.6;
var<private> kind: u32 = 0u;

struct Haze {
    color: vec3<f32>,
    @size(16) amount: f32,
}

/* How thick the air is. /* In metres. */ */
fn air_density(height: f32) -> f32 {
    return exp(-max(height, 0.0) * 0.35);
}

fn surface(in: Surface) -> vec4<f32> {
    let haze = Haze(vec3<f32>(0.6, 0.7, 0.8), air_density(in.world_position.y));
    let bands = floor(in.uv.x / step) * step * LIT_HAZE;
    switch kind {
        case 0u: { return vec4<f32>(haze.color * haze.amount * bands, 1.0); }
        default: { return in.color; }
    }
}
