// **Smoke and fire that flow** (docs/EFFECTS.md -> "Smoke and fire"): a small
// box of air on the graphics card, in cells. Every step the air carries itself
// and what is in it along, what is hot rises, what burns gives heat, smoke and
// room, curls are kept alive, and then the air is made to flow round itself
// instead of piling up. One cell deep, it is a flat simulation.
//
// The air's way: J. Stam, "Stable Fluids", 1999. Carried twice, there and
// back, so that it stays sharp: A. Selle et al., "An Unconditionally Stable
// MacCormack Method", 2008. The curls: R. Fedkiw et al., "Visual Simulation of
// Smoke", 2001. Fuel and room: B. Feldman et al., "Animating Suspended
// Particle Explosions", 2003.

struct Source {
    // Metres from the middle of the box's floor; how far it reaches.
    place: vec3<f32>,
    radius: f32,
    // The air's speed there; how fast it is blown outwards.
    speed: vec3<f32>,
    push: f32,
    // Smoke, heat and fuel a second; how much of it there is now, 0..1.
    gives: vec4<f32>,
    // How ragged its edge is, how wide the rags are in metres, how fast they
    // change; 1 when it is a flat disc.
    rags: vec4<f32>,
};

// `most_sources`, `effects/flow.zig`.
const MOST_SOURCES: u32 = 4u;

struct Fluid {
    // Cells across, up and deep; 1 when the floor is closed.
    cells: vec4<u32>,
    // Metres of a cell; seconds of a step; the time; how strongly curls are kept.
    size: vec4<f32>,
    // How fast heat rises (metres per second squared at a heat of one), how
    // heavy smoke is, how fast the air slows down (a second), how much room
    // what burns takes.
    rise: vec4<f32>,
    // How fast fuel burns (a second), the heat and the smoke one of it gives,
    // how fast heat goes (a second).
    burn: vec4<f32>,
    // How fast smoke goes (a second); how strongly, how finely and how fast the
    // air is stirred.
    fade: vec4<f32>,
    // The wind, and how firmly it takes the air along (a second).
    wind: vec4<f32>,
    // Cells the box itself moved in this step, as the box stood before it; how
    // many sources there are.
    moved: vec4<f32>,
    // Cosine and sine of how far the box turned round its middle in this step.
    turn: vec4<f32>,
    // Which way the light comes from in the box; how much of it one metre of
    // smoke stops.
    light: vec4<f32>,
    sources: array<Source, MOST_SOURCES>,
};

@group(0) @binding(0) var<uniform> fluid: Fluid;
@group(0) @binding(1) var smoothly: sampler;
@group(0) @binding(2) var first_air: texture_3d<f32>;
@group(0) @binding(3) var first_stuff: texture_3d<f32>;
@group(0) @binding(4) var second_air: texture_3d<f32>;
@group(0) @binding(5) var second_stuff: texture_3d<f32>;
@group(0) @binding(6) var air_out: texture_storage_3d<rgba16float, write>;
@group(0) @binding(7) var stuff_out: texture_storage_3d<rgba16float, write>;
@group(0) @binding(8) var<storage, read_write> pressure: array<f32>;
@group(0) @binding(9) var<storage, read_write> crowding: array<f32>;
@group(0) @binding(10) var<uniform> level: Level;

// One of the grids the pressure is worked out on, and the next coarser one,
// which has half as many cells each way.
struct Level {
    // Cells across, up and deep.
    cells: vec3<u32>,
    // How far past settled a round takes each cell.
    past: f32,
    // Where its numbers begin; how many pairs of cells a row has, and how many
    // numbers each of the two colours has.
    place: vec4<u32>,
    coarse_cells: vec4<u32>,
    coarse_place: vec4<u32>,
    // Outside an open wall there is no pressure, half a cell of the box from
    // the wall on every grid: how much more than a cell beside it such a wall
    // counts, and what stands past the wall for the finer grid, as a share of
    // the coarse cell before it.
    walls: vec4<f32>,
};

// What is in the air: smoke, heat, fuel, how much room it takes.

fn outside(cell: vec3<u32>) -> bool {
    return any(cell >= fluid.cells.xyz);
}

fn air_at(from_air: texture_3d<f32>, place: vec3<f32>) -> vec4<f32> {
    return textureSampleLevel(from_air, smoothly, place / vec3<f32>(fluid.cells.xyz), 0.0);
}

fn air_in(from_air: texture_3d<f32>, cell: vec3<i32>) -> vec3<f32> {
    return textureLoad(from_air, clamp(cell, vec3<i32>(0), vec3<i32>(fluid.cells.xyz) - 1), 0).xyz;
}

// A flat simulation has no depth to move in.
fn flat_out(way: vec3<f32>) -> vec3<f32> {
    return select(way, vec3<f32>(way.xy, 0.0), fluid.cells.z == 1u);
}

fn middle_line() -> vec3<f32> {
    return 0.5 * vec3<f32>(f32(fluid.cells.x), 0.0, f32(fluid.cells.z));
}

// The box moves and turns, the air stays: where in the box as it stood before
// the step the place is that is at `here` now.
fn stood_at(here: vec3<f32>) -> vec3<f32> {
    let off = here - middle_line();
    return vec3<f32>(off.x * fluid.turn.x + off.z * fluid.turn.y, off.y, off.z * fluid.turn.x - off.x * fluid.turn.y) + middle_line() + fluid.moved.xyz;
}


// A direction as the box stood before the step, as it stands now.
fn turned_back(way: vec3<f32>) -> vec3<f32> {
    return vec3<f32>(way.x * fluid.turn.x - way.z * fluid.turn.y, way.y, way.z * fluid.turn.x + way.x * fluid.turn.y);
}

// How far what comes to the place `there` came in this step, in cells.
fn came_along(there: vec3<f32>) -> vec3<f32> {
    let scale = fluid.size.y / fluid.size.x;
    let halfway = air_at(first_air, there - 0.5 * scale * air_at(first_air, there).xyz).xyz;
    return flat_out(scale * halfway);
}

// Nothing in the box, and all of it still.
@compute @workgroup_size(4, 4, 4)
fn cs_empty(@builtin(global_invocation_id) cell: vec3<u32>) {
    if (outside(cell)) {
        return;
    }
    textureStore(air_out, cell, vec4<f32>(0.0));
    textureStore(stuff_out, cell, vec4<f32>(0.0));
    pressure[slot(cell)] = 0.0;
}

@compute @workgroup_size(4, 4, 4)
fn cs_carry(@builtin(global_invocation_id) cell: vec3<u32>) {
    if (outside(cell)) {
        return;
    }
    let stood = stood_at(vec3<f32>(cell) + 0.5);
    let from_there = stood - came_along(stood);
    textureStore(air_out, cell, vec4<f32>(turned_back(air_at(first_air, from_there).xyz), 0.0));
    textureStore(stuff_out, cell, air_at(first_stuff, from_there));
}

// ─── Noise ───────────────────────────────────────────────────────────────────

fn shuffled(value: vec3<u32>) -> vec3<u32> {
    // M. Jarzynski and M. Olano, "Hash Functions for GPU Rendering", 2020.
    var mixed = value * 1664525u + 1013904223u;
    mixed.x = mixed.x + mixed.y * mixed.z;
    mixed.y = mixed.y + mixed.z * mixed.x;
    mixed.z = mixed.z + mixed.x * mixed.y;
    mixed = mixed ^ (mixed >> vec3<u32>(16u));
    mixed.x = mixed.x + mixed.y * mixed.z;
    mixed.y = mixed.y + mixed.z * mixed.x;
    mixed.z = mixed.z + mixed.x * mixed.y;
    return mixed;
}

fn corner_noise(cell: vec3<i32>) -> vec3<f32> {
    return vec3<f32>(shuffled(bitcast<vec3<u32>>(cell)) >> vec3<u32>(8u)) / 8388608.0 - 1.0;
}

// Three numbers from -1 to 1 that wander from place to place.
fn wander(place: vec3<f32>) -> vec3<f32> {
    let low = floor(place);
    let inside = place - low;
    let part = inside * inside * (3.0 - 2.0 * inside);
    let cell = vec3<i32>(low);
    let near_low = mix(corner_noise(cell), corner_noise(cell + vec3<i32>(1, 0, 0)), part.x);
    let near_high = mix(corner_noise(cell + vec3<i32>(0, 1, 0)), corner_noise(cell + vec3<i32>(1, 1, 0)), part.x);
    let far_low = mix(corner_noise(cell + vec3<i32>(0, 0, 1)), corner_noise(cell + vec3<i32>(1, 0, 1)), part.x);
    let far_high = mix(corner_noise(cell + vec3<i32>(0, 1, 1)), corner_noise(cell + vec3<i32>(1, 1, 1)), part.x);
    return mix(mix(near_low, near_high, part.y), mix(far_low, far_high, part.y), part.z);
}

// A turn that leaves no axis on an axis. The noise above lies on a lattice;
// two layers of it, each turned, show none.
const turned = mat3x3<f32>(0.4926, 0.7926, -0.3593, -0.6365, 0.6097, 0.4724, 0.5935, -0.0040, 0.8049);

fn wander_twice(place: vec3<f32>) -> vec3<f32> {
    let once = turned * place;
    return 0.7 * wander(once) + 0.45 * wander(turned * once * 2.1 + 5.3);
}

// ─── Sharper, and what pushes it ─────────────────────────────────────────────

struct Around {
    least: vec4<f32>,
    most: vec4<f32>,
};

// The least and the most of the eight cells round `place`.
fn around(from_air: texture_3d<f32>, place: vec3<f32>) -> Around {
    let low = vec3<i32>(floor(place - 0.5));
    let last = vec3<i32>(fluid.cells.xyz) - 1;
    var out = Around(vec4<f32>(1e9), vec4<f32>(-1e9));
    for (var corner = 0; corner < 8; corner = corner + 1) {
        let cell = clamp(low + vec3<i32>(corner & 1, (corner >> 1u) & 1, corner >> 2u), vec3<i32>(0), last);
        let one = textureLoad(from_air, cell, 0);
        out.least = min(out.least, one);
        out.most = max(out.most, one);
    }
    return out;
}

@compute @workgroup_size(4, 4, 4)
fn cs_sharpen(@builtin(global_invocation_id) cell: vec3<u32>) {
    if (outside(cell)) {
        return;
    }
    let here = vec3<f32>(cell) + 0.5;
    let seconds = fluid.size.y;
    let stood = stood_at(here);
    let along = came_along(stood);
    let from_there = stood - along;
    // Carried on and back again it should be what it was: half of what is
    // missing was lost on the way here.
    let back = here + turned_back(along);
    let carried_air = textureLoad(second_air, cell, 0);
    let carried_stuff = textureLoad(second_stuff, cell, 0);
    let stood_stuff = air_at(first_stuff, stood);
    let back_stuff = air_at(second_stuff, back);
    var air = carried_air;
    var stuff = carried_stuff;
    // (Where there is nothing to see, there is nothing to keep sharp.)
    if (any(carried_stuff.xyz + stood_stuff.xyz + back_stuff.xyz > vec3<f32>(0.001))) {
        air = carried_air + 0.5 * (air_at(first_air, stood) - air_at(second_air, back));
        stuff = carried_stuff + 0.5 * (stood_stuff - back_stuff);
        // Where that is more or less than anything it came from, it is a wave
        // that was never there: the plain carry stands. (Cut off at the limit
        // instead, it leaves streaks along the grid.)
        let air_near = around(first_air, from_there);
        let stuff_near = around(first_stuff, from_there);
        // (While the box turns, before and after are no longer the same way.)
        air = select(carried_air, air, (air >= air_near.least) & (air <= air_near.most) & vec4<bool>(fluid.turn.y == 0.0));
        stuff = max(select(carried_stuff, stuff, (stuff >= stuff_near.least) & (stuff <= stuff_near.most)), vec4<f32>(0.0));
    }

    var speed = air.xyz;
    var smoke = stuff.x;
    var heat = stuff.y;
    var fuel = stuff.z;
    // Metres from the middle of the floor.
    let place = vec3<f32>(here.x - 0.5 * f32(fluid.cells.x), here.y, here.z - 0.5 * f32(fluid.cells.z)) * fluid.size.x;

    // What burns gives heat and smoke, and takes room.
    let burnt = fuel * (1.0 - exp(-fluid.burn.x * seconds));
    fuel = fuel - burnt;
    heat = heat + burnt * fluid.burn.y;
    smoke = smoke + burnt * fluid.burn.z;
    let room = burnt * fluid.rise.w / seconds;

    // The hotter, the faster it cools.
    heat = max(heat * exp(-fluid.burn.w * seconds * (0.5 + heat)) - 0.06 * fluid.burn.w * seconds, 0.0);
    smoke = max(smoke * exp(-fluid.fade.x * seconds) - 0.02 * fluid.fade.x * seconds, 0.0);

    let there = saturate(smoke * 2.0 + heat * 2.0);
    speed.y = speed.y + (fluid.rise.x * heat - fluid.rise.y * smoke) * seconds;
    if (fluid.fade.y > 0.0) {
        let stir = wander_twice(place * fluid.fade.z + vec3<f32>(0.0, -fluid.size.z * fluid.fade.w, fluid.size.z * fluid.fade.w * 0.7));
        speed = speed + stir * (fluid.fade.y * there * seconds);
    }
    speed = mix(fluid.wind.xyz, speed, exp(-fluid.wind.w * seconds));
    speed = speed * exp(-fluid.rise.z * seconds);

    for (var index = 0u; index < min(u32(fluid.moved.w), MOST_SOURCES); index = index + 1u) {
        let source = fluid.sources[index];
        if (source.gives.w <= 0.0) {
            continue;
        }
        var off = place - source.place;
        if (fluid.cells.z == 1u) {
            off.z = 0.0;
        }
        if (source.rags.w > 0.5) {
            // A disc: as thin as two cells.
            off.y = off.y * source.radius / max(2.0 * fluid.size.x, 1e-4);
        }
        let away = length(off) / max(source.radius, 1e-4);
        if (away > 1.0 + 1.2 * source.rags.x) {
            continue;
        }
        let ragged = wander_twice(place / max(source.rags.y, 1e-3) + vec3<f32>(3.1, fluid.size.z * source.rags.z, 7.7)).x;
        let far = away + ragged * source.rags.x;
        let inside = saturate((1.0 - far) * 4.0) * source.gives.w;
        if (inside <= 0.0) {
            continue;
        }
        smoke = smoke + source.gives.x * inside * seconds;
        heat = heat + source.gives.y * inside * seconds;
        fuel = fuel + source.gives.z * inside * seconds;
        let outwards = off / max(length(off), 1e-4) * source.push;
        speed = mix(speed, source.speed + outwards, inside * (1.0 - exp(-20.0 * seconds)));
    }
    speed = flat_out(speed);
    if (fluid.cells.w == 1u && cell.y == 0u) {
        speed.y = max(speed.y, 0.0);
    }

    // Nothing is cut off at the walls: it thins out before them, and over a
    // longer way below the top, which is where most of it goes.
    let edge = min(here.x, f32(fluid.cells.x) - here.x);
    let deep_edge = select(min(here.z, f32(fluid.cells.z) - here.z), 1e3, fluid.cells.z == 1u);
    let low_edge = select(here.y, 1e3, fluid.cells.w == 1u);
    let high_edge = (f32(fluid.cells.y) - here.y) * 4.0 / max(0.2 * f32(fluid.cells.y), 4.0);
    let keep = saturate((min(min(edge, deep_edge), min(low_edge, high_edge)) - 0.5) / 4.0);
    let kept = mix(exp(-12.0 * seconds), 1.0, keep);
    textureStore(air_out, cell, vec4<f32>(speed, 0.0));
    textureStore(stuff_out, cell, vec4<f32>(min(smoke, 8.0) * kept, min(heat, 4.0) * kept, min(fuel, 8.0) * kept, room));
}

// ─── Curls ───────────────────────────────────────────────────────────────────

@compute @workgroup_size(4, 4, 4)
fn cs_spin(@builtin(global_invocation_id) cell: vec3<u32>) {
    if (outside(cell)) {
        return;
    }
    let here = vec3<i32>(cell);
    let across = air_in(first_air, here + vec3<i32>(1, 0, 0)) - air_in(first_air, here - vec3<i32>(1, 0, 0));
    let above = air_in(first_air, here + vec3<i32>(0, 1, 0)) - air_in(first_air, here - vec3<i32>(0, 1, 0));
    let deep = air_in(first_air, here + vec3<i32>(0, 0, 1)) - air_in(first_air, here - vec3<i32>(0, 0, 1));
    let spin = vec3<f32>(above.z - deep.y, deep.x - across.z, across.y - above.x) * (0.5 / fluid.size.x);
    textureStore(air_out, cell, vec4<f32>(spin, length(spin)));
}

fn spin_in(cell: vec3<i32>) -> f32 {
    return textureLoad(second_air, clamp(cell, vec3<i32>(0), vec3<i32>(fluid.cells.xyz) - 1), 0).w;
}

@compute @workgroup_size(4, 4, 4)
fn cs_swirl(@builtin(global_invocation_id) cell: vec3<u32>) {
    if (outside(cell)) {
        return;
    }
    let here = vec3<i32>(cell);
    var speed = textureLoad(first_air, cell, 0).xyz;
    let stuff = textureLoad(first_stuff, cell, 0);
    // Speeds that change sign from cell to cell are nothing the pressure can
    // see (it looks two cells apart), so they would stay and draw a pattern:
    // a little of each cell's speed goes to its neighbours.
    var beside = air_in(first_air, here + vec3<i32>(1, 0, 0)) + air_in(first_air, here - vec3<i32>(1, 0, 0))
        + air_in(first_air, here + vec3<i32>(0, 1, 0)) + air_in(first_air, here - vec3<i32>(0, 1, 0));
    if (fluid.cells.z > 1u) {
        beside = beside + air_in(first_air, here + vec3<i32>(0, 0, 1)) + air_in(first_air, here - vec3<i32>(0, 0, 1));
        beside = beside / 6.0;
    } else {
        beside = beside / 4.0;
    }
    speed = mix(speed, beside, 0.1);
    if (fluid.size.w > 0.0) {
        let uphill = vec3<f32>(
            spin_in(here + vec3<i32>(1, 0, 0)) - spin_in(here - vec3<i32>(1, 0, 0)),
            spin_in(here + vec3<i32>(0, 1, 0)) - spin_in(here - vec3<i32>(0, 1, 0)),
            spin_in(here + vec3<i32>(0, 0, 1)) - spin_in(here - vec3<i32>(0, 0, 1)),
        );
        let steep = length(uphill);
        if (steep > 1e-5) {
            let push = cross(uphill / steep, textureLoad(second_air, cell, 0).xyz) * fluid.size.x;
            speed = speed + flat_out(push) * (fluid.size.w * fluid.size.y);
        }
    }
    textureStore(air_out, cell, vec4<f32>(speed, 0.0));
    textureStore(stuff_out, cell, stuff);
}

// ─── Air does not pile up ────────────────────────────────────────────────────

// The pressure that lets no air pile up, by a few rounds on the box's own cells
// and a few more on each of a row of coarser grids (A. Brandt, "Multi-Level
// Adaptive Solutions to Boundary-Value Problems", 1977): what is wrong over many
// cells takes many rounds on the fine grid and hardly any on a coarse one.
//
// The cells are coloured like a chess board, so that all of one colour can be
// settled at once: each has only the other colour round it. Each colour's
// numbers lie together, in the order of the cells, two cells of a row to a
// pair.
fn slot_in(cells: vec3<u32>, place: vec4<u32>, cell: vec3<u32>) -> u32 {
    let color = (cell.x + cell.y + cell.z) & 1u;
    return place.x + color * place.z + (cell.z * cells.y + cell.y) * place.y + (cell.x >> 1u);
}

fn slot(cell: vec3<u32>) -> u32 {
    return slot_in(level.cells, level.place, cell);
}

@compute @workgroup_size(4, 4, 4)
fn cs_crowd(@builtin(global_invocation_id) cell: vec3<u32>) {
    if (outside(cell)) {
        return;
    }
    let here = vec3<i32>(cell);
    var below = air_in(first_air, here - vec3<i32>(0, 1, 0)).y;
    if (fluid.cells.w == 1u && cell.y == 0u) {
        // Nothing comes through the floor.
        below = -air_in(first_air, here).y;
    }
    var gain = air_in(first_air, here + vec3<i32>(1, 0, 0)).x - air_in(first_air, here - vec3<i32>(1, 0, 0)).x
        + air_in(first_air, here + vec3<i32>(0, 1, 0)).y - below;
    if (fluid.cells.z > 1u) {
        gain = gain + air_in(first_air, here + vec3<i32>(0, 0, 1)).z - air_in(first_air, here - vec3<i32>(0, 0, 1)).z;
    }
    let place = slot(cell);
    crowding[place] = 0.5 * gain * fluid.size.x - textureLoad(first_stuff, cell, 0).w * fluid.size.x * fluid.size.x;
    // Near enough to what it was a step ago to start from.
    pressure[place] = pressure[place] * 0.85;
}

// The pressure in the cells round `cell`, and how many of them there are.
fn pressed_by(cell: vec3<u32>) -> vec2<f32> {
    let color = (cell.x + cell.y + cell.z) & 1u;
    let row = level.place.y;
    let sheet = row * level.cells.y;
    let there = level.place.x + (1u - color) * level.place.z + cell.z * sheet + cell.y * row + (cell.x >> 1u);
    let right_half = cell.x & 1u;
    let open = level.walls.x;
    var sum = 0.0;
    var sides = 6.0;
    if (cell.x > 0u) { sum = sum + pressure[there + right_half - 1u]; } else { sides = sides + open; }
    if (cell.x + 1u < level.cells.x) { sum = sum + pressure[there + right_half]; } else { sides = sides + open; }
    // A closed floor pushes back as hard as it is pushed.
    if (cell.y > 0u) { sum = sum + pressure[there - row]; } else { sides = sides + select(open, -1.0, fluid.cells.w == 1u); }
    if (cell.y + 1u < level.cells.y) { sum = sum + pressure[there + row]; } else { sides = sides + open; }
    if (level.cells.z > 1u) {
        if (cell.z > 0u) { sum = sum + pressure[there - sheet]; } else { sides = sides + open; }
        if (cell.z + 1u < level.cells.z) { sum = sum + pressure[there + sheet]; } else { sides = sides + open; }
    } else {
        sides = sides - 2.0;
    }
    return vec2<f32>(sum, sides);
}

// Settle pair `id`'s cell of one colour. A little past it: that settles
// sooner (D. Young, "Iterative Methods for Solving Partial Difference
// Equations", 1954).
fn press(id: vec3<u32>, color: u32) {
    let cell = vec3<u32>(id.x * 2u + ((id.y + id.z + color) & 1u), id.yz);
    if (any(cell >= level.cells)) {
        return;
    }
    let place = slot(cell);
    let near = pressed_by(cell);
    let settled = (near.x - crowding[place]) / near.y;
    pressure[place] = pressure[place] + level.past * (settled - pressure[place]);
}

@compute @workgroup_size(4, 4, 4)
fn cs_press_even(@builtin(global_invocation_id) id: vec3<u32>) {
    press(id, 0u);
}

@compute @workgroup_size(4, 4, 4)
fn cs_press_odd(@builtin(global_invocation_id) id: vec3<u32>) {
    press(id, 1u);
}

// What is still wrong in each cell, handed to the next coarser grid.
@compute @workgroup_size(4, 4, 4)
fn cs_coarser(@builtin(global_invocation_id) id: vec3<u32>) {
    if (any(id >= level.coarse_cells.xyz)) {
        return;
    }
    let deep = select(2u, 1u, level.cells.z == 1u);
    var wrong = 0.0;
    for (var inside = 0u; inside < 4u * deep; inside = inside + 1u) {
        let cell = id * vec3<u32>(2u, 2u, deep) + vec3<u32>(inside & 1u, (inside >> 1u) & 1u, inside >> 2u);
        let near = pressed_by(cell);
        let place = slot(cell);
        wrong = wrong + crowding[place] - near.x + near.y * pressure[place];
    }
    // The mean of what is in it, for cells twice as wide (four times the area).
    let coarse = slot_in(level.coarse_cells.xyz, level.coarse_place, id);
    crowding[coarse] = wrong / f32(deep);
    pressure[coarse] = 0.0;
}

fn coarse_pressure(cell: vec3<i32>) -> f32 {
    let last = vec3<i32>(level.coarse_cells.xyz) - 1;
    var share = 1.0;
    if (cell.x < 0 || cell.x > last.x) { share = share * level.walls.y; }
    if (cell.y > last.y || (cell.y < 0 && fluid.cells.w == 0u)) { share = share * level.walls.y; }
    if (cell.z < 0 || cell.z > last.z) { share = share * level.walls.y; }
    return share * pressure[slot_in(level.coarse_cells.xyz, level.coarse_place, vec3<u32>(clamp(cell, vec3<i32>(0), last)))];
}

// What the coarser grid found, added between its cells.
@compute @workgroup_size(4, 4, 4)
fn cs_finer(@builtin(global_invocation_id) cell: vec3<u32>) {
    if (any(cell >= level.cells)) {
        return;
    }
    let is_flat = level.cells.z == 1u;
    let near = vec3<i32>(cell / vec3<u32>(2u, 2u, select(2u, 1u, is_flat)));
    let next = near + vec3<i32>(cell & vec3<u32>(1u)) * 2 - 1;
    var sum = 0.0;
    for (var corner = 0; corner < 8; corner = corner + 1) {
        let far = vec3<bool>((corner & 1) != 0, (corner & 2) != 0, (corner & 4) != 0);
        if (is_flat && far.z) {
            break;
        }
        let shares = select(vec3<f32>(0.75), vec3<f32>(0.25), far);
        let share = shares.x * shares.y * select(shares.z, 1.0, is_flat);
        sum = sum + share * coarse_pressure(select(near, next, far));
    }
    let place = slot(cell);
    pressure[place] = pressure[place] + sum;
}

fn pressure_in(cell: vec3<i32>, own: f32) -> f32 {
    if (cell.y < 0 && fluid.cells.w == 1u) {
        return own;
    }
    if (any(cell < vec3<i32>(0)) || any(cell >= vec3<i32>(fluid.cells.xyz))) {
        return 0.0;
    }
    return pressure[slot(vec3<u32>(cell))];
}

@compute @workgroup_size(4, 4, 4)
fn cs_free(@builtin(global_invocation_id) cell: vec3<u32>) {
    if (outside(cell)) {
        return;
    }
    let here = vec3<i32>(cell);
    let own = pressure[slot(cell)];
    var slope = vec3<f32>(
        pressure_in(here + vec3<i32>(1, 0, 0), own) - pressure_in(here - vec3<i32>(1, 0, 0), own),
        pressure_in(here + vec3<i32>(0, 1, 0), own) - pressure_in(here - vec3<i32>(0, 1, 0), own),
        pressure_in(here + vec3<i32>(0, 0, 1), own) - pressure_in(here - vec3<i32>(0, 0, 1), own),
    );
    var speed = textureLoad(first_air, cell, 0).xyz - flat_out(slope) * (0.5 / fluid.size.x);
    if (fluid.cells.w == 1u && cell.y == 0u) {
        speed.y = max(speed.y, 0.0);
    }
    // Faster than four cells a step it would tear.
    let fastest = 4.0 * fluid.size.x / fluid.size.y;
    speed = speed * min(1.0, fastest / max(length(speed), 1e-5));
    textureStore(air_out, cell, vec4<f32>(speed, 0.0));
}

// ─── What the light leaves ───────────────────────────────────────────────────

// How much of the light, and how much of the sky above, gets to each cell.
@compute @workgroup_size(4, 4, 4)
fn cs_shade(@builtin(global_invocation_id) cell: vec3<u32>) {
    if (outside(cell)) {
        return;
    }
    let here = vec3<f32>(cell) + 0.5;
    var sunny = 0.0;
    var open = 0.0;
    var reach = 1.2;
    var gone = 0.0;
    for (var tap = 0; tap < 9; tap = tap + 1) {
        // Longer strides further off: what is near matters most.
        let far = gone + 0.5 * reach;
        sunny = sunny + air_at(first_stuff, here + fluid.light.xyz * far).x * reach;
        if (tap < 5) {
            open = open + air_at(first_stuff, here + vec3<f32>(0.0, far * 1.5, 0.0)).x * reach * 1.5;
        }
        gone = gone + reach;
        reach = reach * 1.35;
    }
    let stops = fluid.light.w * fluid.size.x;
    textureStore(air_out, cell, vec4<f32>(exp(-sunny * stops), exp(-open * stops), 0.0, 0.0));
}
