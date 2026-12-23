// The pyramid (docs/RENDERING.md -> "What hides what"): the depth of this
// frame's occluders (`depth_occluder.wgsl`), reduced to the FARTHEST depth of
// every 2x2 block, level after level, down to one texel. What has its nearest
// point farther than the farthest occluder over every pixel it could cover is
// hidden behind them (`depth_hidden.wgsl`).
//
// The levels live in one storage buffer, one after the other: texel (x, y) of
// a level is float `offset + y * width + x`. Texel (x, y) of level L covers
// the screen pixels [x, x + 1] * 2^(L + 1) (clamped to the screen), so a
// level's size is the one before it halved, rounded up.

struct HizLevel {
    // Where the level read starts, its width and height; level 0 reads the
    // depth texture and ignores the offset.
    source_offset: u32,
    source_width: u32,
    source_height: u32,
    // Where the level written starts, its width and height.
    target_offset: u32,
    target_width: u32,
    target_height: u32,
    padding_a: u32,
    padding_b: u32,
};

@group(0) @binding(0) var scene_depth: texture_depth_2d;
@group(0) @binding(1) var<storage, read_write> pyramid: array<f32>;
@group(0) @binding(2) var<uniform> level: HizLevel;
// The same occluders seen from less than a pixel beside.
@group(0) @binding(3) var beside_depth: texture_depth_2d;

// Level 0: the farthest of each 2x2 block of the depth texture (an edge block
// of an odd-sized screen reads its last row or column twice).
@compute @workgroup_size(8, 8)
fn cs_hiz_first(@builtin(global_invocation_id) id: vec3<u32>) {
    if (id.x >= level.target_width || id.y >= level.target_height) {
        return;
    }
    let last = vec2<i32>(i32(level.source_width) - 1, i32(level.source_height) - 1);
    let base = vec2<i32>(id.xy) * 2;
    var farthest = 0.0;
    for (var row = 0; row < 2; row = row + 1) {
        for (var column = 0; column < 2; column = column + 1) {
            let texel = min(base + vec2<i32>(column, row), last);
            farthest = max(farthest, textureLoad(scene_depth, texel, 0));
        }
    }
    pyramid[level.target_offset + id.y * level.target_width + id.x] = farthest;
}

// The same, the farther of both looks.
@compute @workgroup_size(8, 8)
fn cs_hiz_first_of_both(@builtin(global_invocation_id) id: vec3<u32>) {
    if (id.x >= level.target_width || id.y >= level.target_height) {
        return;
    }
    let last = vec2<i32>(i32(level.source_width) - 1, i32(level.source_height) - 1);
    let base = vec2<i32>(id.xy) * 2;
    var farthest = 0.0;
    for (var row = 0; row < 2; row = row + 1) {
        for (var column = 0; column < 2; column = column + 1) {
            let texel = min(base + vec2<i32>(column, row), last);
            farthest = max(farthest, max(textureLoad(scene_depth, texel, 0), textureLoad(beside_depth, texel, 0)));
        }
    }
    pyramid[level.target_offset + id.y * level.target_width + id.x] = farthest;
}

// Every further level: the farthest of each 2x2 block of the level before.
@compute @workgroup_size(8, 8)
fn cs_hiz_down(@builtin(global_invocation_id) id: vec3<u32>) {
    if (id.x >= level.target_width || id.y >= level.target_height) {
        return;
    }
    let last = vec2<u32>(level.source_width - 1u, level.source_height - 1u);
    let base = id.xy * 2u;
    var farthest = 0.0;
    for (var row = 0u; row < 2u; row = row + 1u) {
        for (var column = 0u; column < 2u; column = column + 1u) {
            let texel = min(base + vec2<u32>(column, row), last);
            farthest = max(farthest, pyramid[level.source_offset + texel.y * level.source_width + texel.x]);
        }
    }
    pyramid[level.target_offset + id.y * level.target_width + id.x] = farthest;
}
