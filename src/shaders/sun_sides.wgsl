// **Every pixel has asked for itself** how much of a soft sun comes to it (`sun_see`, sun_meets.wgsl), and a hard one is asked about
// light by light, for that may be from the other side of a leaf that lets it through: a game's own shader ends with this
// (`sun_asks.sides`, gpu/sun_asks.zig).

/// How much of a hard sun comes to `place` on the surface of `normal` in cascade `index`.
fn sun_meets_again(index: u32, place: vec3<f32>, normal: vec3<f32>, tent: i32) -> f32 {
    let at = sun_meets_at(index, place, normal);
    if (!at.inside) {
        return 1.0;
    }
    return sun_meets_hard(index, place, normal, at, tent, env.lighting.w > 0.5);
}
