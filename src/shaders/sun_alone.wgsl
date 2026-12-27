// **What asks for the sun alone** (gpu/sun_asks.zig): a decal and the contact shadows, which draw no surface of their own whose pixels
// could have asked together (`sun_see`, sun_meets.wgsl), and a game's own shader that asks for another place than it draws.

/// How much of the sun comes to `place` on the surface of `normal` in cascade `index`, a soft one's by rays of its own.
fn sun_meets_again(index: u32, place: vec3<f32>, normal: vec3<f32>, tent: i32) -> f32 {
    let phi = shadow_noise(place);
    let look = sun_meets_look(index, place, normal, tent, phi, 0u, SUN_MEETS_ALONE);
    return sun_meets_end(place, normal, look, i32(index), look.rays, phi, f32(SUN_MEETS_RAYS / SUN_MEETS_ALONE));
}
