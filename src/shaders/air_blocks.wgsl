// The sun's map as the air asks it (docs/RENDERING.md → "Air that light shines through",
// gpu/air_blocks.zig): for a block of texels which share of it lies in front, how deep that
// front is, and how deep what lies behind it is. A cell of the air is wider than a shaft and the
// board beside it: one texel says yes or no, a block says how much. Concatenated with
// `air_sheet.wgsl`, which says where a block goes.

struct Tile {
    // One of 16x16 blocks of the finest size: which of its layer's, 8 bits along and 8 down, and
    // above them the layer.
    at: u32,
    // Texels from a place in the sheet to the map's own (gpu/air_block_turns.zig), 16 bits along
    // and 16 down.
    back: u32,
    // How much deeper a place lies in the sheet than in the map, as a part of its depth.
    deeper: f32,
};

struct Work {
    // Texels along the side of the map.
    side: u32,
    // Blocks of size 1 along a layer.
    across: u32,
    spare: vec2<u32>,
    // What to make, a workgroup each.
    tiles: array<Tile>,
};

@group(0) @binding(0) var<storage, read> work: Work;
@group(0) @binding(1) var sun_map: texture_depth_2d_array;
@group(0) @binding(2) var around: sampler;
@group(0) @binding(3) var blocks_out: texture_storage_2d<r32uint, write>;

const TILE: u32 = 16u;

/// What a block may lose before it says so, as a part of the map's depth.
const MOST_LOST: f32 = 0.01;

/// Depths no farther apart than this part of the map's are one.
const ONE_SURFACE: f32 = 0.001;

// A block: .x how deep its front begins, .y how deep what is behind that begins, .z the front's share,
// .w 1 when that is too little to say (`block_of`).
var<workgroup> made: array<vec4<f32>, 256>;

// This workgroup's tile: its layer, the texels along a block of that layer's finest size (2 to 16),
// and `Tile.back` and `deeper`.
var<private> tile_layer: u32;
var<private> block_side: u32;
var<private> tile_back: vec2<u32>;
var<private> tile_deeper: f32;

/// One word of it: the front with 12 bits, .w with one, what is behind with 13, the share with 6.
fn packed(block: vec4<f32>) -> u32 {
    let depths = vec2<u32>(saturate(block.xy) * vec2<f32>(4095.0, 8191.0));
    return (depths.x << 20u) | (u32(block.w) << 19u) | (depths.y << 6u) | u32(saturate(block.z) * 63.0 + 0.5);
}

fn write_block(at: vec2<u32>, size: u32, block: vec4<f32>) {
    let to = vec2<i32>(sheet_corner(tile_layer, size, work.across) + at);
    let value = vec4<u32>(packed(block), 0u, 0u, 0u);
    textureStore(blocks_out, to, value);
    // The first ones once more past the last.
    let again = vec2<i32>(select(vec2<u32>(0u), vec2<u32>(sheet_along(size, work.across)), at == vec2<u32>(0u)));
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

// What a block is made of: depths, and how much of it lies at each.
var<private> depths: array<vec4<f32>, 8>;
var<private> shares: array<vec4<f32>, 8>;

fn least(four: vec4<f32>) -> f32 {
    return min(min(four.x, four.y), min(four.z, four.w));
}

fn most(four: vec4<f32>) -> f32 {
    return max(max(four.x, four.y), max(four.z, four.w));
}

/// The block of the first `rows` of them. It can only say two depths, and there may be more to say:
/// leaves, the boards behind them, the ground behind those. So it is cut at the middle of its range and
/// each half at its own, and of those four depths the block keeps the two that leave the light behind
/// each the most as it is. Where that still loses some, it says so, and the cells ask the map.
fn block_of(rows: u32) -> vec4<f32> {
    let none = vec4<f32>(0.0);
    let one = vec4<f32>(1.0);
    var near = 1.0;
    var far = 0.0;
    for (var i = 0u; i < rows; i = i + 1u) {
        let some = shares[i] > none;
        near = min(near, least(select(one, depths[i], some)));
        far = max(far, most(select(none, depths[i], some)));
    }
    // Most blocks lie on one surface, and there is nothing to cut.
    if (far - near <= ONE_SURFACE) {
        return vec4<f32>(near, near, 1.0, 0.0);
    }
    let middle = vec4<f32>((near + far) * 0.5);
    var front_end = near;
    var behind = far;
    for (var i = 0u; i < rows; i = i + 1u) {
        let some = shares[i] > none;
        let back = depths[i] > middle;
        front_end = max(front_end, most(select(none, depths[i], some & !back)));
        behind = min(behind, least(select(one, depths[i], some & back)));
    }
    let first_cut = vec4<f32>((near + front_end) * 0.5);
    let last_cut = vec4<f32>((behind + far) * 0.5);
    // Where each of the four begins, and the light that is left behind the first three.
    var begins_at = vec4<f32>(near, behind, behind, far);
    var left = vec3<f32>(0.0);
    for (var i = 0u; i < rows; i = i + 1u) {
        let some = shares[i] > none;
        let second = depths[i] > first_cut;
        let fourth = depths[i] > last_cut;
        begins_at.y = min(begins_at.y, least(select(one, depths[i], some & second)));
        begins_at.w = min(begins_at.w, least(select(one, depths[i], some & fourth)));
        left = left + vec3<f32>(
            dot(select(none, shares[i], second), one),
            dot(select(none, shares[i], depths[i] > middle), one),
            dot(select(none, shares[i], fourth), one),
        );
    }
    // What is lost by leaving one out, held against the light that should be there; light where there
    // should be none counts twice.
    let deep = begins_at.yzw - begins_at.xyz;
    // Counted twice in a block joined of four others, where the losses of those four add up unseen.
    let too_dark = deep * left / (left + 0.02) * select(1.0, 2.0, rows == 2u);
    let too_light = 2.0 * deep * (1.0 - left) / (left + 0.02);
    let both = deep.y * (left.y - left.z) / (left.y + 0.02);
    var lost = too_dark.y + too_dark.z;
    var block = vec3<f32>(begins_at.xy, left.x);
    if (too_light.x + too_dark.z < lost) {
        lost = too_light.x + too_dark.z;
        block = vec3<f32>(begins_at.yz, left.y);
    }
    if (too_light.x + both < lost) {
        lost = too_light.x + both;
        block = vec3<f32>(begins_at.yw, left.z);
    }
    if (too_light.x + too_light.y < lost) {
        lost = too_light.x + too_light.y;
        block = vec3<f32>(begins_at.zw, left.z);
    }
    return vec4<f32>(block.xy, 1.0 - block.z, select(0.0, 1.0, lost > MOST_LOST));
}

/// A block of the finest size: all texels of one of 2x2 or 4x4. Of a wider one as many squares of
/// 2x2 as lie along it, each in a pair of rows and one of columns of its own: a board that lies
/// along the map is never missed, however thin.
fn from_map(at: vec2<u32>) -> vec4<f32> {
    let texel = 1.0 / f32(work.side);
    let squares = select(max(block_side / 2u, 4u), 1u, block_side == 2u);
    for (var i = 0u; i < squares; i = i + 1u) {
        var pair = vec2<u32>(i & 1u, i >> 1u);
        if (block_side > 4u) {
            pair = vec2<u32>(i, (i + 1u) * (squares / 2u) % (squares + 1u) - 1u);
        }
        // The corner between the four texels of a pair of rows and one of columns.
        let corner = (vec2<f32>(at * block_side + pair * 2u + tile_back) + 1.0) * texel;
        let read = textureGather(sun_map, around, corner, tile_layer);
        depths[i] = read + tile_deeper;
        shares[i] = vec4<f32>(0.25 / f32(squares));
    }
    return block_of(squares);
}

/// Four blocks as one.
fn joined(a: vec4<f32>, b: vec4<f32>, c: vec4<f32>, d: vec4<f32>) -> vec4<f32> {
    let fronts = vec4<f32>(a.z, b.z, c.z, d.z);
    depths[0] = vec4<f32>(a.x, b.x, c.x, d.x);
    depths[1] = vec4<f32>(a.y, b.y, c.y, d.y);
    shares[0] = fronts * 0.25;
    shares[1] = (1.0 - fronts) * 0.25;
    return block_of(2u);
}

/// 16x16 blocks of the finest size, and what of the wider ones is made from them alone.
@compute @workgroup_size(16, 16)
fn cs_blocks(
    @builtin(workgroup_id) group: vec3<u32>,
    @builtin(local_invocation_id) local: vec3<u32>,
) {
    let wanted = work.tiles[group.x];
    let tile = vec2<u32>(wanted.at & 255u, (wanted.at >> 8u) & 255u);
    tile_layer = wanted.at >> 16u;
    tile_back = vec2<u32>(wanted.back & 65535u, wanted.back >> 16u);
    tile_deeper = wanted.deeper;
    let first_size = sheet_finest(tile_layer);
    block_side = (work.side / work.across) >> (1u - first_size);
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
