// The small waves of water one sees into, drawn once a frame for a lower picture
// quality (docs/RENDERING.md -> "Water one sees into"; `gpu/water_chops.zig`): three
// squares of three waves each, which go on at their edges. `water.wgsl` reads them in
// place of working out nine waves three times for every pixel.

struct Chops {
    /// .xy how often each goes round along its square and across it, whole numbers, .z
    /// where it is now, radians, .w a turn as radians a metre.
    waves: array<vec4<f32>, 9>,
};

@group(0) @binding(0) var<uniform> chops: Chops;
/// Of each square how the surface leans, .rg, and in the three layers after those how
/// that changes along and across, .rgb: waves as steep as they are long.
@group(0) @binding(1) var squares: texture_storage_2d_array<rgba16float, write>;

@compute @workgroup_size(8, 8, 1)
fn cs_chops(@builtin(global_invocation_id) id: vec3<u32>) {
    let at = (vec2<f32>(id.xy) + 0.5) / vec2<f32>(textureDimensions(squares).xy);
    var lean = vec2<f32>(0.0);
    var curve = vec3<f32>(0.0);
    for (var i: u32 = 0u; i < 3u; i = i + 1u) {
        let wave = chops.waves[id.z * 3u + i];
        let way = wave.xy * wave.w;
        let number = length(way);
        let phase = 6.2831853 * dot(wave.xy, at) + wave.z;
        lean = lean + way / number * cos(phase);
        curve = curve + vec3<f32>(way.x * way.x, way.x * way.y, way.y * way.y) / number * sin(phase);
    }
    textureStore(squares, id.xy, id.z, vec4<f32>(lean, 0.0, 0.0));
    textureStore(squares, id.xy, id.z + 3u, vec4<f32>(curve, 0.0));
}
