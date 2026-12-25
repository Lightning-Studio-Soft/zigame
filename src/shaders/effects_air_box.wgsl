// A live box of smoke or fire as whoever draws or lights it reads it
// (docs/EFFECTS.md -> "Smoke and fire"): `BoxData` of gpu/effects_air.zig,
// field by field. In front of `effects_air.wgsl` and `effects_air_light.wgsl`,
// which name it `box`.

struct AirBox {
    // The middle of its floor; how large it is drawn.
    place: vec4<f32>,
    // Cosine and sine of how far it is turned; 1 when it is one cell deep and
    // stands on a card; how much of the smoke is lit by the world.
    turn: vec4<f32>,
    // Metres across, up and deep at its own size; metres of a cell.
    size: vec4<f32>,
    // Cells across, up and deep; steps through it at most.
    cells: vec4<f32>,
    // The smoke's own colour; how much light a metre of it stops.
    color: vec4<f32>,
    // How bright its fire is; metres over which it fades where it meets
    // something; how much of all of it there is.
    look: vec4<f32>,
    // The part of the picture it can be in: left, bottom, right, top.
    rect: vec4<f32>,
    // The depth of its nearest corner; how thick the smoke on a card is; how
    // far to the east and the south its top leans, for each metre it is high.
    more: vec4<f32>,
    // The fire's colours from cool to hot.
    flame: array<vec4<f32>, 32>,
};

// Where in the world `here` is, a place in shares of the box.
fn world_of(here: vec3<f32>) -> vec3<f32> {
    let local = (here - vec3<f32>(0.5, 0.0, 0.5)) * box.size.xyz;
    return box.place.xyz + box.place.w * vec3<f32>(
        local.x * box.turn.x + local.z * box.turn.y + box.more.z * local.y,
        local.y,
        local.z * box.turn.x - local.x * box.turn.y + box.more.w * local.y,
    );
}

// A direction of the world as the box has it. (One that leans is slanted, and
// a straight line through it is a straight line in it.)
fn into_box(leaning: vec3<f32>) -> vec3<f32> {
    let way = vec3<f32>(leaning.x - box.more.z * leaning.y, leaning.y, leaning.z - box.more.w * leaning.y);
    return vec3<f32>(way.x * box.turn.x - way.z * box.turn.y, way.y, way.z * box.turn.x + way.x * box.turn.y);
}

// How much of the light comes through so much smoke. Light that was scattered
// again and again on its way goes further than a straight ray (M. Wrenninge et
// al., "Oz: The Great and Volumetric", 2013): `six_way.zig` counts it the same
// way for a sheet.
fn arriving(depth: f32) -> f32 {
    var out = 0.0;
    var light = 1.0;
    var reach = 1.0;
    for (var bounce = 0; bounce < 4; bounce = bounce + 1) {
        out = out + light * exp(-reach * depth);
        light = light * 0.55;
        reach = reach * 0.38;
    }
    return out / 2.018875;
}
