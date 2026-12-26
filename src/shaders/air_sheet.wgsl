// Where the blocks of the sun's map lie (gpu/air_blocks.zig, docs/RENDERING.md → "Air that light
// shines through"). Concatenated before `air_blocks.wgsl`, which writes them, and `air_sun.wgsl`,
// which reads them.
//
// One sheet for all layers of the map. Size 0 is on its left, and only the first layer has it: the
// cells nearest the camera are the smallest. Beside it lie the layers, two in a row, each with its
// size 1 and, on the right of that, the wider ones above each other. Every size is half as many
// blocks along as the one before. The map goes round, so each has one more row and column that say
// what its first ones do: four neighbours are one read, also over the edge.

/// The sizes a layer has: the first 0 to 4, the others 1 to 5.
const SHEET_SIZES: u32 = 5u;

/// How many blocks of `size` lie along a layer with `across` of size 1.
fn sheet_along(size: u32, across: u32) -> u32 {
    return (across * 2u) >> size;
}

/// The finest size of a layer.
fn sheet_finest(layer: u32) -> u32 {
    return min(layer, 1u);
}

/// The place of the first block of `size`.
fn sheet_corner(layer: u32, size: u32, across: u32) -> vec2<u32> {
    if (size == 0u) {
        return vec2<u32>(0u);
    }
    var corner = vec2<u32>(across * 2u + 1u + (layer & 1u) * (across + across / 2u + 2u), (layer >> 1u) * (across + 1u));
    if (size > 1u) {
        corner = corner + vec2<u32>(across + 1u, across - (across >> (size - 2u)) + size - 2u);
    }
    return corner;
}
