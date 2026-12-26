// The sun's map as the air asks it (docs/RENDERING.md → "Air that light shines through",
// gpu/air_blocks.zig): for a block of texels which share of it lies in front, how deep that
// front is, and how deep what lies behind it is. A cell of the air is wider than a shaft and the
// board beside it: one texel says yes or no, a block says how much. Concatenated with
// `air_sheet.wgsl`, which says where a block goes.

struct Part {
    // Tiles of 16x16 blocks of the finest size: the first to make, and how many.
    first: vec2<u32>,
    size: vec2<u32>,
    // Texels along the side of the map and of a block of this layer's finest size (2 to 16).
    side: u32,
    block: u32,
    layer: u32,
    // Blocks of size 1 along a layer.
    across: u32,
};

@group(0) @binding(0) var<uniform> part: Part;
@group(0) @binding(1) var sun_map: texture_depth_2d_array;
@group(0) @binding(2) var around: sampler;
@group(0) @binding(3) var blocks_out: texture_storage_2d<r32uint, write>;

const TILE: u32 = 16u;

// A block: .x how deep its front begins, .y how deep what is behind that begins, .z the front's share.
var<workgroup> made: array<vec3<f32>, 256>;

/// One word of it: the two depths with 13 bits each, the share with 6.
fn packed(block: vec3<f32>) -> u32 {
    let depths = vec2<u32>(saturate(block.xy) * 8191.0);
    return (depths.x << 19u) | (depths.y << 6u) | u32(saturate(block.z) * 63.0 + 0.5);
}

fn write_block(at: vec2<u32>, size: u32, block: vec3<f32>) {
    let to = vec2<i32>(sheet_corner(part.layer, size, part.across) + at);
    let value = vec4<u32>(packed(block), 0u, 0u, 0u);
    textureStore(blocks_out, to, value);
    // The first ones once more past the last.
    let again = vec2<i32>(select(vec2<u32>(0u), vec2<u32>(sheet_along(size, part.across)), at == vec2<u32>(0u)));
    if (again.x > 0) {
        textureStore(blocks_out, to + vec2<i32>(again.x, 0), value);
    }
    if (again.y > 0) {
        textureStore(blocks_out, to + vec2<i32>(0, again.y), value);
    }
    if (again.x > 0 && again.y > 0) {
        textureStore(blocks_out, to + again, value);
    }
}

/// A block of the finest size: all texels of one of 2x2 or 4x4. Of a wider one as many squares of
/// 2x2 as lie along it, each in a pair of rows and one of columns of its own: a board that lies
/// along the map is never missed, however thin.
fn from_map(at: vec2<u32>) -> vec3<f32> {
    let texel = 1.0 / f32(part.side);
    var four: array<vec4<f32>, 8>;
    let squares = select(max(part.block / 2u, 4u), 1u, part.block == 2u);
    var near = 1.0;
    var far = 0.0;
    for (var i = 0u; i < squares; i = i + 1u) {
        var pair = vec2<u32>(i & 1u, i >> 1u);
        if (part.block > 4u) {
            pair = vec2<u32>(i, (i + 1u) * (squares / 2u) % (squares + 1u) - 1u);
        }
        // The corner between the four texels of a pair of rows and one of columns.
        let corner = (vec2<f32>(at * part.block + pair * 2u) + 1.0) * texel;
        let read = textureGather(sun_map, around, corner, part.layer);
        four[i] = read;
        near = min(near, min(min(read.x, read.y), min(read.z, read.w)));
        far = max(far, max(max(read.x, read.y), max(read.z, read.w)));
    }
    let middle = (near + far) * 0.5;
    var behind = 1.0;
    var count = 0.0;
    for (var i = 0u; i < squares; i = i + 1u) {
        let back = four[i] > vec4<f32>(middle);
        count = count + dot(select(vec4<f32>(0.0), vec4<f32>(1.0), back), vec4<f32>(1.0));
        let only = select(vec4<f32>(1.0), four[i], back);
        behind = min(behind, min(min(only.x, only.y), min(only.z, only.w)));
    }
    return vec3<f32>(near, select(near, behind, count > 0.0), 1.0 - count / f32(squares * 4u));
}

/// Four blocks as one: what of them lies in the nearer half of all their depths is its front.
fn joined(a: vec3<f32>, b: vec3<f32>, c: vec3<f32>, d: vec3<f32>) -> vec3<f32> {
    let fronts = vec4<f32>(a.x, b.x, c.x, d.x);
    let backs = vec4<f32>(a.y, b.y, c.y, d.y);
    let shares = vec4<f32>(a.z, b.z, c.z, d.z);
    let near = min(min(fronts.x, fronts.y), min(fronts.z, fronts.w));
    let last = max(max(backs.x, backs.y), max(backs.z, backs.w));
    let middle = (near + last) * 0.5;
    let front_back = fronts > vec4<f32>(middle);
    let back_back = backs > vec4<f32>(middle);
    let share = dot(select(shares, vec4<f32>(0.0), front_back) + select(1.0 - shares, vec4<f32>(0.0), back_back), vec4<f32>(0.25));
    let some = shares < vec4<f32>(1.0);
    let a_front = select(vec4<f32>(1.0), fronts, front_back);
    let a_back = select(vec4<f32>(1.0), backs, back_back & some);
    let all = min(a_front, a_back);
    let behind = min(min(all.x, all.y), min(all.z, all.w));
    return vec3<f32>(near, select(near, behind, share < 1.0), share);
}

/// 16x16 blocks of the finest size, and what of the wider ones is made from them alone.
@compute @workgroup_size(16, 16)
fn cs_blocks(
    @builtin(workgroup_id) group: vec3<u32>,
    @builtin(local_invocation_id) local: vec3<u32>,
) {
    let tile = (part.first + group.xy) % (part.side / part.block / TILE);
    let first_size = sheet_finest(part.layer);
    let finest = from_map(tile * TILE + local.xy);
    made[local.y * TILE + local.x] = finest;
    write_block(tile * TILE + local.xy, first_size, finest);
    for (var size = 1u; size < SHEET_SIZES; size = size + 1u) {
        workgroupBarrier();
        // Of this size `side` lie along the tile. Each is left where the first of its four was.
        let step = 1u << size;
        let side = TILE >> size;
        if (all(local.xy < vec2<u32>(side))) {
            let half = step >> 1u;
            let first = local.xy * step;
            let row = first.y * TILE;
            let below = (first.y + half) * TILE;
            let block = joined(made[row + first.x], made[row + first.x + half], made[below + first.x], made[below + first.x + half]);
            // Its four are read by nobody else, and this place by nobody before the barrier.
            made[row + first.x] = block;
            write_block(tile * side + local.xy, first_size + size, block);
        }
    }
}
