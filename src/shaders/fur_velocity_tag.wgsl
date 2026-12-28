// RG16Float stores at most +/-4 screens of motion, or (16,16) for
// camera motion. Pack the magnitude of a fur vector's y (0..0x4400 in
// half bits) into 0x5000..0x7200, preserving sign and all but one low
// bit. Even zero has a normal representation. Other writers, including
// sprites with a flag in x, keep exactly the same bits.
fn tag_fur(moved: vec2<f32>) -> vec2<f32> {
    let bits = pack2x16float(moved);
    let magnitude = (bits & 0x7fff0000u) >> 1u;
    return unpack2x16float((bits & 0x8000ffffu) | (0x50000000u + (magnitude & 0xffff0000u)));
}

fn is_fur(stored: vec2<f32>) -> bool {
    return abs(stored.y) >= 32.0;
}

fn read_motion(stored: vec2<f32>) -> vec2<f32> {
    let bits = pack2x16float(stored);
    let magnitude = ((bits & 0x7fff0000u) - 0x50000000u) << 1u;
    return select(stored, unpack2x16float((bits & 0x8000ffffu) | magnitude), is_fur(stored));
}
