// The crowd's rows, read by the cull pass alone (docs/SCALE.md -> "Drawing").
// They are the simulation's own arrays, copied once a frame without a CPU walk
// (`gpu/crowd_draw.zig`): field f of row i is word `f * stride + i` of `rows`,
// and the alive byte of row i is byte `i % 4` of word `ROW_STATE * stride +
// i / 4`. The including module declares `rows` and `crowd`.

fn row_f32(field: u32, row: u32) -> f32 {
    return bitcast<f32>(rows[field * crowd.counts.z + row]);
}

fn row_alive(row: u32) -> bool {
    let word = rows[ROW_STATE * crowd.counts.z + row / 4u];
    return ((word >> ((row % 4u) * 8u)) & 0xFFu) == 0u;
}

fn crowd_place(instance: u32) -> Placed {
    let per_unit = crowd.counts.y + 1u;
    let row = instance / per_unit;
    let follower = instance - row * per_unit;
    var placed: Placed;
    placed.alive = row_alive(row);
    let x = row_f32(ROW_X, row);
    let y = row_f32(ROW_Y, row);
    let z = row_f32(ROW_Z, row);
    let hx = row_f32(ROW_HX, row);
    let hz = row_f32(ROW_HZ, row);
    placed.position = vec3<f32>(x, y, z);
    placed.facing = vec2<f32>(hx, hz);
    placed.phase = row_f32(ROW_PHASE, row);
    placed.speed = length(vec2<f32>(row_f32(ROW_VX, row), row_f32(ROW_VZ, row)));
    placed.climb = row_f32(ROW_CLIMB, row);
    placed.state = SHOW_MOVE;
    let id = rows[ROW_ID * crowd.counts.z + row];
    if (follower == 0u) {
        // A vertex-animated unit walks out of step by an offset of its own
        // (`crowd_draw.leaderPhaseOffset`): a wave spawns on one phase, and
        // would march in step. Constant per unit, so a planted foot stays.
        if (crowd.vat.x > 0u) {
            placed.phase = fract(placed.phase + unit_float(crowd_hash(id ^ 0x5BD1E995u ^ bitcast<u32>(crowd.follow.w))));
        }
        return placed;
    }
    // A follower: behind its leader in a loose file, a little to one side,
    // out of step — every number from the unit's stable id, so a follower
    // keeps its place through every reap and reorder of the rows.
    let first = crowd_hash(id ^ (follower * 0x9E3779B9u) ^ bitcast<u32>(crowd.follow.w));
    let second = crowd_hash(first);
    let third = crowd_hash(second);
    let back = crowd.follow.x * (f32(follower) * 0.75 + unit_float(first));
    let side = crowd.follow.y * (unit_float(second) - 0.5);
    let across = vec2<f32>(-hz, hx);
    let offset = -placed.facing * back + across * side;
    placed.phase = fract(placed.phase + unit_float(third));
    placed.position = vec3<f32>(x + offset.x, y + crowd.follow.z * abs(sin(TAU * placed.phase)), z + offset.y);
    return placed;
}

