// What an emitter's curves say at a place along a particle's life and at its
// speed (docs/EFFECTS.md -> "How it runs"): a row of its table, read between
// two of its numbers. `effects_common.wgsl` is in front, and whoever has this
// one has `emitters` and `tables`.

fn row_at(which: u32, row: u32, along: f32) -> vec4<f32> {
    let place = clamp(along, 0.0, 1.0) * 31.0;
    let low = min(u32(place), 30u);
    let start = (emitters[which].refer.x + row) * 32u + low;
    let first = tables[start];
    return first + (tables[start + 1u] - first) * (place - f32(low));
}

// What a particle's curves make of it now: how many times its size, its glow
// and its heat, and its colour.
struct Looks {
    scale: vec4<f32>,
    color: vec4<f32>,
};

// `along` its life and as fast as it is, in an effect that plays `size` times
// as large (`params.lookAt`).
fn looks_at(which: u32, along: f32, velocity: vec3<f32>, size: f32) -> Looks {
    var out: Looks;
    out.scale = row_at(which, ROW_SCALE, along);
    out.color = row_at(which, ROW_COLOR, along);
    if ((emitters[which].places.w & FLAG_BY_SPEED) != 0u) {
        let range = emitters[which].by_speed;
        let share = (length(velocity) / max(size, 1e-6) - range.x) * range.y;
        out.scale = out.scale * row_at(which, ROW_SPEED_SCALE, share);
        out.color = out.color * row_at(which, ROW_SPEED_COLOR, share);
    }
    return out;
}
