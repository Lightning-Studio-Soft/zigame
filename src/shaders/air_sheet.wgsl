// Where the blocks of the shadow maps lie (gpu/air_blocks.zig, docs/RENDERING.md → "Air that light
// shines through"). Concatenated before `air_blocks.wgsl`, which writes them, and `air_sun.wgsl` and
// `air_lamps.wgsl`, which read them.
//
// Every layer of a map has five sizes of blocks, each half as many along as the one before: the
// finest, and on its right the others above each other. Each has one more row and column that say
// what its first ones do, because the sun's map goes round: four neighbours are one read, also over
// the edge.
//
// The sun has a sheet, and the lamps have one. In the sun's the layers lie two in a row, and on the
// left of them the first one's own size 0, twice as fine: the cells nearest the camera are the
// smallest. In the lamps' the spots' pages lie four in a row, and below them the faces of the other
// lamps, eight in a row and half as many blocks along. How fine they are changes with how many there
// are, and the texture's width says it.

/// The sizes a layer has: the sun's first 0 to 4, all others 1 to 5.
const SHEET_SIZES: u32 = 5u;

/// How many blocks of `size` lie along a layer with `across` of size 1.
fn sheet_along(size: u32, across: u32) -> u32 {
    return (across * 2u) >> size;
}

/// The place of the first block of `size`, for a layer whose blocks begin at `corner`.
fn sheet_place(corner: vec2<u32>, size: u32, across: u32) -> vec2<u32> {
    if (size == 0u) {
        return vec2<u32>(0u);
    }
    if (size == 1u) {
        return corner;
    }
    return corner + vec2<u32>(across + 1u, across - (across >> (size - 2u)) + size - 2u);
}

/// Where the blocks of a layer of the sun's map begin.
fn sheet_sun(layer: u32, across: u32) -> vec2<u32> {
    return vec2<u32>(across * 2u + 1u + (layer & 1u) * (across + across / 2u + 2u), (layer >> 1u) * (across + 1u));
}

/// Where those of a page of the spots' maps begin.
fn sheet_page(page: u32, across: u32) -> vec2<u32> {
    return vec2<u32>((page & 3u) * (across + across / 2u + 2u), (page >> 2u) * (across + 2u));
}

/// Where those of a lamp's face begin; `across` lie along it, twice as many along a page, and there
/// are `rows` of pages.
fn sheet_face(face: u32, across: u32, rows: u32) -> vec2<u32> {
    return vec2<u32>((face & 7u) * (across + across / 2u + 2u), rows * 2u * (across + 1u) + (face >> 3u) * (across + 2u));
}

/// Blocks of size 1 along a page, in a sheet of the lamps' this wide (`lampSidesOf` in
/// air_blocks.zig); 0 when there are none.
fn lamps_across(width: u32) -> u32 {
    return (max(width, 16u) - 16u) / 6u;
}

/// The rows of pages in it.
fn lamps_rows(width: u32) -> u32 {
    return (max(width, 16u) - 16u) % 6u;
}
