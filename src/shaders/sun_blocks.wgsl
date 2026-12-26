// The sun's map in blocks (docs/RENDERING.md → "Soft shadows", gpu/sun_blocks.zig): for every block of
// 8x8 texels the nearest and the farthest depth within reach of it, once for each of five reaches. The
// lit shader (`sun_known` in pbr.wgsl) asks them before it reads the map itself.
//
// A block's number goes round with the map: what the map holds past its edge is what it holds at the other.

struct Part {
    // Blocks: where the part to write begins, and its sides.
    first: vec2<u32>,
    size: vec2<u32>,
    // Blocks along a side of the map.
    side: u32,
    // Where in `blocks` the level read begins and the one written.
    read_at: u32,
    write_at: u32,
    // How many blocks beside its middle a wider reach looks.
    apart: u32,
    layer: u32,
    pad0: u32,
    pad1: u32,
    pad2: u32,
};

@group(0) @binding(0) var<uniform> part: Part;
@group(0) @binding(1) var<storage, read_write> blocks: array<vec2<f32>>;
@group(0) @binding(2) var sun_map: texture_depth_2d_array;
@group(0) @binding(3) var around: sampler;

const BLOCK: i32 = 8;
// The first level's reach: every block is read with two texels on each side.
const FIRST_REACH: i32 = 2;

fn joined(known: vec2<f32>, other: vec2<f32>) -> vec2<f32> {
    return vec2<f32>(min(known.x, other.x), max(known.y, other.y));
}

fn block_beside(at: vec2<u32>, across: i32, down: i32) -> vec2<f32> {
    let there = (vec2<i32>(at) + vec2<i32>(across, down) + i32(part.side)) % i32(part.side);
    return blocks[part.read_at + u32(there.y) * part.side + u32(there.x)];
}

fn write_block(at: vec2<u32>, value: vec2<f32>) {
    blocks[part.write_at + at.y * part.side + at.x] = value;
}

/// The first level, from the map: four texels a read, 36 reads for the 12x12.
@compute @workgroup_size(8, 8)
fn cs_first(@builtin(global_invocation_id) id: vec3<u32>) {
    if (id.x >= part.size.x || id.y >= part.size.y) {
        return;
    }
    let at = (part.first + id.xy) % part.side;
    let texel = 1.0 / f32(textureDimensions(sun_map).x);
    var value = vec2<f32>(1.0, 0.0);
    for (var y = -FIRST_REACH; y < BLOCK + FIRST_REACH; y += 2) {
        for (var x = -FIRST_REACH; x < BLOCK + FIRST_REACH; x += 2) {
            // The corner between four texels.
            let corner = vec2<f32>(vec2<i32>(at) * BLOCK + vec2<i32>(x + 1, y + 1)) * texel;
            let four = textureGather(sun_map, around, corner, part.layer);
            let two = vec4<f32>(min(four.xy, four.zw), max(four.xy, four.zw));
            value = joined(value, vec2<f32>(min(two.x, two.y), max(two.z, two.w)));
        }
    }
    write_block(at, value);
}

/// The second, from the first: the block and its eight neighbours.
@compute @workgroup_size(8, 8)
fn cs_second(@builtin(global_invocation_id) id: vec3<u32>) {
    if (id.x >= part.size.x || id.y >= part.size.y) {
        return;
    }
    let at = (part.first + id.xy) % part.side;
    var value = vec2<f32>(1.0, 0.0);
    for (var y = -1; y <= 1; y++) {
        for (var x = -1; x <= 1; x++) {
            value = joined(value, block_beside(at, x, y));
        }
    }
    write_block(at, value);
}

/// Every wider one, from the one before: what four blocks beside this one know covers all between them.
@compute @workgroup_size(8, 8)
fn cs_wider(@builtin(global_invocation_id) id: vec3<u32>) {
    if (id.x >= part.size.x || id.y >= part.size.y) {
        return;
    }
    let at = (part.first + id.xy) % part.side;
    let far = i32(part.apart);
    let upper = joined(block_beside(at, -far, -far), block_beside(at, far, -far));
    let lower = joined(block_beside(at, -far, far), block_beside(at, far, far));
    write_block(at, joined(upper, lower));
}
