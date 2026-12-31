// What every crowd shader shares (docs/SCALE.md -> "Drawing"): the crowd's
// parameters, the list sections, a hash, a placed unit, the vertex animation
// frame and the impostor cells. Where a unit stands is worked out ONCE a
// frame, by the cull pass (`crowd_rows.wgsl`), and written to the placed
// records every draw stage reads (`crowd_placed.wgsl`), so what the cull
// decided and what the draw places can never disagree.
//
// A drawn INSTANCE is a row and a follower number: instance `i` is row
// `i / (followers + 1)`, follower `i % (followers + 1)` — follower 0 is the
// unit itself.

const ROW_X: u32 = 0u;
const ROW_Y: u32 = 1u;
const ROW_Z: u32 = 2u;
const ROW_HX: u32 = 3u;
const ROW_HZ: u32 = 4u;
const ROW_PHASE: u32 = 5u;
const ROW_VX: u32 = 6u;
const ROW_VZ: u32 = 7u;
const ROW_CLIMB: u32 = 8u;
const ROW_ID: u32 = 9u;
const ROW_STATE: u32 = 10u;

// The list sections, in the order `gpu/crowd_draw.zig` lays them out: the
// mesh units the camera sees, the cards past the impostor distance, one list
// of mesh casters per sun cascade, the mesh casters a point or spot light
// reaches, one list of card casters per sun cascade, the card casters a
// point or spot light reaches (a unit past the impostor distance throws its
// card's shadow: six vertices, not a mesh), then the mid-distance mesh's:
// the camera's, one per sun cascade, and the point/spot casters.
const SECTION_MESH: u32 = 0u;
const SECTION_IMPOSTOR: u32 = 1u;
const SECTION_CASCADE: u32 = 2u;
const SECTION_LOCAL: u32 = 6u;
const SECTION_CARD_CASCADE: u32 = 7u;
const SECTION_CARD_LOCAL: u32 = 11u;
const SECTION_LOD: u32 = 12u;
const SECTION_LOD_CASCADE: u32 = 13u;
const SECTION_LOD_LOCAL: u32 = 17u;
// Separate counts for mesh, card and mid-distance casters on the sun's page.
const SECTION_UNDER: u32 = 18u;
// The args slot past the lists, read by no draw: word 1 counts the instances
// the camera's frustum kept and the occluders hid.
const OCCLUDED_SLOT: u32 = 21u;

// What a unit's animation shows (`Placed.state`), decided once a frame by the
// cull pass: walking or idling by its speed, attacking what it stands in
// reach of, or climbing the pile.
const SHOW_MOVE: f32 = 0.0;
const SHOW_ATTACK: f32 = 1.0;
const SHOW_CLIMB: f32 = 2.0;
// Words per indirect-args slot: indexed (index count, instance count, first
// index, base vertex, first instance) — a non-indexed slot uses the first four
// the same way, so the instance count is word 1 in both.
const ARGS_WORDS: u32 = 5u;

const TAU: f32 = 6.2831853;

struct CrowdParams {
    // x: rows to read, y: followers per unit, z: the rows' field stride
    // (capacity), w: instances (rows x (followers + 1)).
    counts: vec4<u32>,
    // x: words per list section, y: sun cascades culled for, z: point/spot
    // reach spheres, w: 1 when the camera frustum culls (0 draws everything).
    lists: vec4<u32>,
    // x: drawn width (2 radius), y: drawn height, z: the cull sphere's
    // radius, w: impostor distance (0: never a card).
    size: vec4<f32>,
    // x: 1 / width, y: 1 / height, z: the cull sphere's height above the
    // feet, w: 1 when the primitive is centred (lifted by half its height).
    inverse: vec4<f32>,
    // Followers: x: spacing behind the leader, y: sideways spread, z: bob
    // height, w: follower hash seed (as bits).
    follow: vec4<f32>,
    // xyz: the camera; w: the frame's clock in seconds (the idle clip's).
    camera: vec4<f32>,
    // The camera frustum, six planes (xyz normal, w distance), normalised.
    planes: array<vec4<f32>, 6>,
    // Up to four sun cascades, six planes each.
    cascade_planes: array<vec4<f32>, 24>,
    // The four tiles share three projection axes. Each offset vector
    // holds one coordinate of all four translations.
    under_axes: array<vec4<f32>, 3>,
    under_offsets: array<vec4<f32>, 3>,
    // Up to sixteen point/spot reaches (xyz centre, w radius): every point
    // light with a cube map and every spot with a map this frame.
    spheres: array<vec4<f32>, 16>,
    // The material every unit wears: rgb albedo + alpha.
    albedo: vec4<f32>,
    // x metallic, y roughness, z occlusion strength, w receives shadows (0 / 1).
    pbr: vec4<f32>,
    // rgb emitted radiance, w normal-map scale (always 0 here).
    emissive: vec4<f32>,
    // x unlit, y alpha cutoff, z style index, w unused.
    flags: vec4<f32>,
    // Vertex animation (`assets/vat.zig`): x vertices per frame, y the walk
    // clip's first frame, z its frames, w the idle clip's first frame.
    vat: vec4<u32>,
    // x the idle clip's frames, y bake rate (frames per second), z metres a
    // walk cycle covers (0: the clip plays at its own rate), w the speed below
    // which a unit idles.
    vat_more: vec4<f32>,
    // Impostor atlas: x yaw cells, y pitch cells, z the card's half size,
    // w the card centre's height above the feet.
    atlas: vec4<f32>,
    // The unit's box, half extents in its own frame (drawn size), about the
    // card centre: what a card's shadow covers.
    box: vec4<f32>,
    // xyz the camera's forward axis (a receiver's view depth is along it);
    // w 1 when each sun cascade keeps only the casters that can shadow its
    // slice (`reaches_cascade`).
    slices: vec4<f32>,
    // xyz the direction the sun's light travels; w the lowest point any
    // receiver of the frame has (no shadow travels below it).
    sun: vec4<f32>,
    // Per sun cascade: x, y the view depths of the receivers that sample it
    // (its slice and the blend band before it), z how far around a receiver
    // its lookup reads, in metres.
    cascade_slabs: array<vec4<f32>, 4>,
    // The model's own look (`Crowd.look` = model): x 1 when every vertex
    // wears its primitive's material; y the vec4 of `vat_frames` the looks
    // start at, two a vertex: albedo + metal, glow + roughness.
    look: vec4<u32>,
    // The attack clip's first frame and frames (0: none), the climb's.
    clips: vec4<u32>,
    // x the attackables in `attackables`, y the mid-distance mesh's
    // vertices, z where its looks start in its own frames, w 1 when units
    // past `act_more.z` draw it.
    act: vec4<u32>,
    // x the attack range (0: no attack shown), y how far up the pile a unit
    // shows the climb (0: never), z the mid-distance mesh's distance, w how
    // far a mid-distance unit casts its mesh's shadow (past it, its quad).
    act_more: vec4<f32>,
    // The camera again, with .w 1; the way to one without perspective, with .w 0.
    eye: vec4<f32>,
    // What the units attack, two vec4 each: (centre x, centre z, half x,
    // half z; half z below 0 for a disc of radius half x) and the turn into
    // its own frame (local x = a dx + b dz, local z = c dx + d dz).
    attackables: array<vec4<f32>, 64>,
};

// The way from `at` to the eye, as `scene_to_eye` has it for the passes that have no `scene`.
fn crowd_to_eye(at: vec3<f32>) -> vec3<f32> {
    return normalize(crowd.eye.xyz - at * crowd.eye.w);
}

// lowbias32 (Chris Wellons): a well-mixed 32-bit hash, integer ops only.
fn crowd_hash(value: u32) -> u32 {
    var bits = value;
    bits = bits ^ (bits >> 16u);
    bits = bits * 0x7feb352du;
    bits = bits ^ (bits >> 15u);
    bits = bits * 0x846ca68bu;
    bits = bits ^ (bits >> 16u);
    return bits;
}

fn unit_float(bits: u32) -> f32 {
    return f32(bits >> 8u) * (1.0 / 16777216.0);
}

// Where one drawn instance stands this frame.
struct Placed {
    // The feet.
    position: vec3<f32>,
    // Facing on the ground, a unit vector (x, z).
    facing: vec2<f32>,
    // Walk cycle, [0, 1).
    phase: f32,
    // Metres per second over the ground (the leader's, for a follower).
    speed: f32,
    alive: bool,
    // Metres the unit stands up the pile (the leader's, for a follower).
    climb: f32,
    // What its animation shows: SHOW_MOVE, SHOW_ATTACK or SHOW_CLIMB.
    state: f32,
};

// Which two baked frames of the vertex animation an instance shows and how
// far between them: the attack or the climb clip on the frame's clock
// (offset by the unit's phase, so a front of attackers strikes out of step)
// when the cull pass said so; else the walk clip at the unit's own walk phase
// while it moves, the idle clip on the frame's clock (`camera.w`, offset by
// the phase so a still crowd is out of step) while it stands.
struct VatFrame {
    first: u32,
    second: u32,
    blend: f32,
};

fn vat_frame(placed: Placed) -> VatFrame {
    return vat_frame_at(placed, crowd.camera.w);
}

// `vat_frame` on another clock: the last frame's, for the motion vectors.
fn vat_frame_at(placed: Placed, clock: f32) -> VatFrame {
    var frame: VatFrame;
    let moving = placed.speed > crowd.vat_more.w && crowd.vat.z > 0u;
    var start = crowd.vat.w;
    var count = u32(crowd.vat_more.x);
    if (placed.state == SHOW_ATTACK && crowd.clips.y > 0u) {
        start = crowd.clips.x;
        count = crowd.clips.y;
    } else if (placed.state == SHOW_CLIMB && crowd.clips.w > 0u) {
        start = crowd.clips.z;
        count = crowd.clips.w;
    }
    var cycle = fract(clock * crowd.vat_more.y / max(f32(count), 1.0) + placed.phase);
    if (placed.state == SHOW_MOVE && (moving || count == 0u)) {
        start = crowd.vat.y;
        count = max(crowd.vat.z, 1u);
        cycle = placed.phase;
    }
    let position = cycle * f32(count);
    let whole = min(u32(floor(position)), count - 1u);
    frame.first = start + whole;
    frame.second = start + (whole + 1u) % count;
    frame.blend = position - f32(whole);
    return frame;
}

// One impostor atlas cell's view in the unit's frame (docs/SCALE.md ->
// "Impostors"): `forward` from the unit toward the viewer, the card's `right`
// and `up`. Cell (yaw, pitch) looks from `yaw` around the unit (0 is the
// unit's +Z) and `pitch` above the ground, from the side (0) to straight down.
// The bake (`crowd_bake.wgsl`) and the card (`crowd_vs.wgsl`) share it.
struct CellView {
    forward: vec3<f32>,
    right: vec3<f32>,
    up: vec3<f32>,
    cell: vec2<u32>,
};

fn cell_basis(yaw_index: u32, pitch_index: u32) -> CellView {
    let yaw_cells = u32(crowd.atlas.x);
    let pitch_cells = u32(crowd.atlas.y);
    let yaw = f32(yaw_index) * TAU / f32(yaw_cells);
    let pitch = f32(pitch_index) * (TAU * 0.25) / f32(max(pitch_cells, 2u) - 1u);
    var view: CellView;
    view.forward = vec3<f32>(sin(yaw) * cos(pitch), sin(pitch), cos(yaw) * cos(pitch));
    view.right = vec3<f32>(cos(yaw), 0.0, -sin(yaw));
    view.up = cross(view.forward, view.right);
    view.cell = vec2<u32>(yaw_index, pitch_index);
    return view;
}

// True when a caster's shadow can land on a receiver that samples sun cascade
// `cascade` (docs/SCALE.md -> "Drawing"). A receiver it shadows is somewhere
// along the light from the caster's sphere — widened by how far around a
// receiver the lookup reads — and above the frame's lowest receiver, so the
// shadow travels at most from the sphere's top down to that floor. Along the
// camera's axis that sweep covers one interval of view depths; the cascade is
// sampled only by receivers in its slab. Conservative: it keeps a caster
// whenever any receiver of the slab could read it.
fn reaches_cascade(cascade: u32, center: vec3<f32>, radius: f32) -> bool {
    if (crowd.slices.w == 0.0) {
        return true;
    }
    let slab = crowd.cascade_slabs[cascade];
    let wide = radius + slab.z;
    let depth = dot(center - crowd.camera.xyz, crowd.slices.xyz);
    var reach = 1e30;
    if (crowd.sun.y < -1e-4) {
        reach = min(max(center.y + wide - crowd.sun.w, 0.0) / -crowd.sun.y, 1e30);
    }
    let travel = reach * dot(crowd.sun.xyz, crowd.slices.xyz);
    let nearest = depth - wide + min(travel, 0.0);
    let farthest = depth + wide + max(travel, 0.0);
    return farthest >= slab.x && nearest <= slab.y;
}

// True when a sphere is not wholly behind any of six planes.
fn sphere_in_planes(first: u32, center: vec3<f32>, radius: f32, cascade: bool) -> bool {
    for (var plane: u32 = 0u; plane < 6u; plane = plane + 1u) {
        var equation: vec4<f32>;
        if (cascade) {
            equation = crowd.cascade_planes[first + plane];
        } else {
            equation = crowd.planes[plane];
        }
        if (dot(equation.xyz, center) + equation.w < -radius) {
            return false;
        }
    }
    return true;
}

// How far above a unit's feet nothing of its card's shadow stands lower, of half
// the unit's height (`above_ground` in crowd_shadow.wgsl).
const CARD_SHADOW_LIFT: f32 = 0.35;
// From where up a unit that throws one is lit, a little above that.
const CARD_LIT_FROM: f32 = CARD_SHADOW_LIFT + 0.05;
