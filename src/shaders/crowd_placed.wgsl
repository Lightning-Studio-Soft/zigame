// A placed unit, as the cull pass left it this frame (docs/SCALE.md ->
// "Drawing"): two vec4 a drawn instance — (x, y, z, phase) and (hx, hz,
// speed, what its animation shows). The including module declares
// `placed_records`.

fn crowd_fetch(instance: u32) -> Placed {
    let first = placed_records[instance * 2u];
    let second = placed_records[instance * 2u + 1u];
    var placed: Placed;
    placed.position = first.xyz;
    placed.phase = first.w;
    placed.facing = second.xy;
    placed.speed = second.z;
    placed.state = second.w;
    placed.climb = 0.0;
    placed.alive = true;
    return placed;
}
