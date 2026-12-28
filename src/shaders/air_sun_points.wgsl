// What stands in for `air_sun.wgsl` where the sun's map isn't cut into blocks (docs/RENDERING.md → "Air that light
// shines through"): every point of a cell asks the map by itself (`sun_reaches`), and none of this is asked. A pass
// without the blocks' part compiles in less than half the time where a driver takes seconds for one.

const SUN_BY_CELL: bool = false;

var<private> sun_unseen: bool;
var<private> sun_cell: vec4<f32>;

fn behind_all(column: vec2<u32>, depth: f32) -> bool {
    return false;
}

fn sun_asked_of(uv: vec2<f32>, start: f32, end: f32) {
}

fn sun_here() -> f32 {
    return 1.0;
}
