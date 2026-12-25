// How far off what is behind something is, and the curve a picture is shown by
// (docs/EFFECTS.md -> "How it runs"): for every effect's pixel, whatever it is
// drawn as. The shader this is put in front of names `look` and `depth_map`.

// Metres in front of the camera of what was drawn before.
fn seen_depth(pixel: vec2<f32>) -> f32 {
    let depth = textureLoad(depth_map, vec2<i32>(pixel), 0);
    if (look.eye.w > 0.5) {
        return look.size.w / (depth - look.size.z);
    }
    return (depth - look.size.w) / look.size.z;
}

// The world's own curve (`tonemap.wgsl`), for a picture nothing comes after.
fn shown(light: vec3<f32>) -> vec3<f32> {
    let color = max(light, vec3<f32>(0.0));
    let mapped = saturate((color * (2.51 * color + 0.03)) / (color * (2.43 * color + 0.59) + 0.14));
    return pow(mapped, vec3<f32>(1.0 / 2.2));
}

// What `light` adds to such a picture where the air before it already puts
// `air`, and only the `hidden` part of that is its own: on a bright haze the
// little that comes through is next to nothing, as it is on a wall behind it.
fn shown_through(light: vec3<f32>, air: vec3<f32>, hidden: f32) -> vec3<f32> {
    let there = air * (1.0 - hidden);
    return shown(light + there) - shown(there);
}
