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
    // How many texels from a block's middle the level read knows.
    knows: u32,
    pad0: u32,
    pad1: u32,
};

@group(0) @binding(0) var<uniform> part: Part;
@group(0) @binding(1) var<storage, read_write> blocks: array<vec2<f32>>;
// The same as the entry points of `Bound` take it.
@group(0) @binding(1) var<storage, read_write> bounds: array<u32>;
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

/// What a block knows in a project whose shadows meet what throws them (sun_soft.wgsl). A pixel's own ground, aslant to the
/// light, is before itself a texel further on; so the nearest depth says nothing there. A plane does: `before` at the block's
/// middle and `slope` deeper a texel further on, and nothing within reach lies before it. It is the block's own ground where that
/// is flat, and else the nearest depth.
struct Bound {
    before: f32,
    slope: vec2<f32>,
    farthest: f32,
};

// A slope is kept as two halves, a texel's step of a map a few hundred metres deep times this (`SUN_BLOCK_SLOPE` in sun_soft.wgsl).
const SLOPE: f32 = 65536.0;

// `slope` times that, as its halves hold it. Rounded by its bits: NVIDIA's Vulkan driver takes a number that is packed and unpacked at once
// for the number itself, and the plane was held against a slope that no pixel reads.
fn kept_halves(slope: vec2<f32>) -> vec2<f32> {
    let whole = clamp(slope * SLOPE, vec2<f32>(-60000.0), vec2<f32>(60000.0));
    let halves = bitcast<vec2<f32>>((bitcast<vec2<u32>>(whole) + 0x1000u) & vec2<u32>(0xffffe000u));
    // Below this a half has fewer digits: next to no slope at all.
    return select(halves, vec2<f32>(0.0), abs(whole) < vec2<f32>(6.103515625e-5));
}

fn kept_slope(slope: vec2<f32>) -> u32 {
    return pack2x16float(kept_halves(slope));
}

fn write_bound(at: vec2<u32>, bound: Bound) {
    let first = (part.write_at + at.y * part.side + at.x) * 3u;
    bounds[first] = bitcast<u32>(bound.before);
    bounds[first + 1u] = kept_slope(bound.slope);
    bounds[first + 2u] = bitcast<u32>(bound.farthest);
}

fn bound_beside(at: vec2<u32>, across: i32, down: i32) -> Bound {
    let there = (vec2<i32>(at) + vec2<i32>(across, down) + i32(part.side)) % i32(part.side);
    let first = (part.read_at + u32(there.y) * part.side + u32(there.x)) * 3u;
    return Bound(bitcast<f32>(bounds[first]), unpack2x16float(bounds[first + 1u]) / SLOPE, bitcast<f32>(bounds[first + 2u]));
}

@compute @workgroup_size(8, 8)
fn cs_first_bound(@builtin(global_invocation_id) id: vec3<u32>) {
    if (id.x >= part.size.x || id.y >= part.size.y) {
        return;
    }
    let at = (part.first + id.xy) % part.side;
    let texel = 1.0 / f32(textureDimensions(sun_map).x);
    let first = vec2<i32>(at) * BLOCK;
    let layer = i32(part.layer);
    // The slope between the block's corners, as it will be read back: what the plane is held against below is what a pixel sees.
    let last = BLOCK - 1;
    let a = textureLoad(sun_map, first, layer, 0);
    let b = textureLoad(sun_map, first + vec2<i32>(last, 0), layer, 0);
    let c = textureLoad(sun_map, first + vec2<i32>(0, last), layer, 0);
    let d = textureLoad(sun_map, first + vec2<i32>(last), layer, 0);
    let slope = kept_halves(vec2<f32>(b - a + d - c, c - a + d - b) / f32(2 * last)) / SLOPE;
    var nearest: f32 = 1.0;
    var farthest: f32 = 0.0;
    var before: f32 = 4.0;
    for (var y = -FIRST_REACH; y < BLOCK + FIRST_REACH; y += 2) {
        for (var x = -FIRST_REACH; x < BLOCK + FIRST_REACH; x += 2) {
            let corner = vec2<f32>(first + vec2<i32>(x + 1, y + 1)) * texel;
            let four = textureGather(sun_map, around, corner, part.layer);
            // From the block's middle to the first of the four's, and in a gather's order from there on.
            let off = vec2<f32>(vec2<i32>(x, y) - BLOCK / 2) + 0.5;
            let run = dot(off, slope);
            let over = four - run - vec4<f32>(slope.y, slope.x + slope.y, slope.x, 0.0);
            before = min(before, min(min(over.x, over.y), min(over.z, over.w)));
            nearest = min(nearest, min(min(four.x, four.y), min(four.z, four.w)));
            farthest = max(farthest, max(max(four.x, four.y), max(four.z, four.w)));
        }
    }
    let flat_ground = before > nearest;
    write_bound(at, Bound(select(nearest, before, flat_ground), select(vec2<f32>(0.0), slope, flat_ground), farthest));
}

/// Take in what the block `across` and `down` from this one knows: into a plane of `slope` through this block's middle (.x), into
/// one that faces the light (.y), and the farthest depth (.z).
fn taken_in(known: vec3<f32>, at: vec2<u32>, across: i32, down: i32, slope: vec2<f32>) -> vec3<f32> {
    let other = bound_beside(at, across, down);
    let off = vec2<f32>(vec2<i32>(across, down) * BLOCK);
    let knows = f32(part.knows);
    let apart = abs(other.slope - slope);
    let aslant = abs(other.slope);
    return vec3<f32>(
        min(known.x, other.before - dot(slope, off) - (apart.x + apart.y) * knows),
        min(known.y, other.before - (aslant.x + aslant.y) * knows),
        max(known.z, other.farthest),
    );
}

fn write_taken(at: vec2<u32>, known: vec3<f32>, slope: vec2<f32>) {
    let flat_ground = known.x > known.y;
    write_bound(at, Bound(select(known.y, known.x, flat_ground), select(vec2<f32>(0.0), slope, flat_ground), known.z));
}

@compute @workgroup_size(8, 8)
fn cs_second_bound(@builtin(global_invocation_id) id: vec3<u32>) {
    if (id.x >= part.size.x || id.y >= part.size.y) {
        return;
    }
    let at = (part.first + id.xy) % part.side;
    let slope = bound_beside(at, 0, 0).slope;
    var known = vec3<f32>(4.0, 4.0, 0.0);
    for (var y = -1; y <= 1; y++) {
        for (var x = -1; x <= 1; x++) {
            known = taken_in(known, at, x, y, slope);
        }
    }
    write_taken(at, known, slope);
}

@compute @workgroup_size(8, 8)
fn cs_wider_bound(@builtin(global_invocation_id) id: vec3<u32>) {
    if (id.x >= part.size.x || id.y >= part.size.y) {
        return;
    }
    let at = (part.first + id.xy) % part.side;
    let far = i32(part.apart);
    let slope = bound_beside(at, 0, 0).slope;
    var known = vec3<f32>(4.0, 4.0, 0.0);
    known = taken_in(known, at, -far, -far, slope);
    known = taken_in(known, at, far, -far, slope);
    known = taken_in(known, at, -far, far, slope);
    known = taken_in(known, at, far, far, slope);
    write_taken(at, known, slope);
}
