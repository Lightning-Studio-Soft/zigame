// The crowd's depth-only shadow stages (docs/SCALE.md -> "Drawing"): group 0
// is the shadow pass's light view-projection (the forward pipeline's own
// `shadow_bind_group`, a dynamic offset per pass), group 1 the crowd's group
// with the list the cull pass filled for THIS pass — a sun cascade's, or the
// point/spot lights'. A mesh unit's matrix is the main pass's, so the shadow
// is the unit's; a card past the impostor distance casts its outline or its
// quad (below) into every one of those maps.

struct ShadowUniforms {
    light_view_proj: mat4x4<f32>,
};

@group(0) @binding(0) var<uniform> shadow: ShadowUniforms;

@group(1) @binding(0) var<storage, read> placed_records: array<vec4<f32>>;
@group(1) @binding(1) var<uniform> crowd: CrowdParams;
@group(1) @binding(2) var<storage, read> list: array<u32>;
@group(1) @binding(3) var<storage, read> vat_frames: array<vec4<f32>>;

struct ShadowIn {
    @location(0) position: vec3<f32>,
    @builtin(instance_index) instance: u32,
    @builtin(vertex_index) vertex: u32,
};

// A unit's matrix for a centred primitive, as `crowd_model` in crowd_vs.wgsl has it.
fn crowd_shadow_model(placed: Placed) -> mat4x4<f32> {
    let wide = crowd.size.x;
    let tall = crowd.size.y;
    let hx = placed.facing.x;
    let hz = placed.facing.y;
    return mat4x4<f32>(
        vec4<f32>(hx * wide, 0.0, hz * wide, 0.0),
        vec4<f32>(0.0, tall, 0.0, 0.0),
        vec4<f32>(-hz * wide, 0.0, hx * wide, 0.0),
        vec4<f32>(placed.position.x, placed.position.y + crowd.inverse.w, placed.position.z, 1.0),
    );
}

@vertex
fn vs_crowd_shadow(in: ShadowIn) -> @builtin(position) vec4<f32> {
    let model = crowd_shadow_model(crowd_fetch(list[in.instance]));
    return shadow.light_view_proj * (model * vec4<f32>(in.position, 1.0));
}

// The same for a glTF character, as `vat_model` has it.
fn crowd_shadow_vat_model(placed: Placed) -> mat4x4<f32> {
    let scale = crowd.size.x;
    let hx = placed.facing.x;
    let hz = placed.facing.y;
    return mat4x4<f32>(
        vec4<f32>(hz * scale, 0.0, -hx * scale, 0.0),
        vec4<f32>(0.0, scale, 0.0, 0.0),
        vec4<f32>(hx * scale, 0.0, hz * scale, 0.0),
        vec4<f32>(placed.position.x, placed.position.y + crowd.inverse.w, placed.position.z, 1.0),
    );
}

// A vertex-animated caster of `vertices` a frame.
fn crowd_vat_shadow(in: ShadowIn, vertices: u32) -> vec4<f32> {
    let placed = crowd_fetch(list[in.instance]);
    let model = crowd_shadow_vat_model(placed);
    // The frames the main pass shows, blended the same way.
    let frame = vat_frame(placed);
    let first = vat_frames[(frame.first * vertices + in.vertex) * 2u].xyz;
    let second = vat_frames[(frame.second * vertices + in.vertex) * 2u].xyz;
    let position = mix(first, second, frame.blend);
    return shadow.light_view_proj * (model * vec4<f32>(position, 1.0));
}

@vertex
fn vs_crowd_shadow_vat(in: ShadowIn) -> @builtin(position) vec4<f32> {
    return crowd_vat_shadow(in, crowd.vat.x);
}

// The mid-distance mesh's shadow: its own vertices in its own frames.
@vertex
fn vs_crowd_shadow_vat_lod(in: ShadowIn) -> @builtin(position) vec4<f32> {
    return crowd_vat_shadow(in, crowd.act.y);
}

// ─── A card's shadow ────────────────────────────────────────────────────────
//
// Past the impostor distance a unit casts a quad: turned to the light, no wider
// or taller than the unit's box seen from the light, and pushed away from the
// light just past every point of the unit's own card — so a card never
// shadows itself, and no further, so the shadow still starts at the unit's
// feet (pushed a whole half size, a quad under a high sun stood below the
// ground next to its unit and shaded only a sliver beyond it). Six vertices
// where a mesh caster is its whole vertex count.
//
// The quad is cut to the unit's outline, read from the atlas the cards are
// drawn from (`fs_card_shadow_cut`). Past `cut_shadow_cap` units it is a
// rectangle as large as that outline and lying as it does
// (`crowd_outline.wgsl`), and has no fragment stage, so early depth testing is
// kept (cut, a dense swarm's was all overdraw). Never the whole box: a person's
// is several times the person's own shadow, a dark field that begins where the
// cards do.
//
// The pass's matrix says which light it is. An orthographic one (a sun
// cascade) has clip w = 1 everywhere: the light comes from where its depth
// shrinks. A perspective one (a point light's cube face, a spot) has its eye
// where clip x, y and w all vanish: the quad turns to that point, and grows
// by how much further from it than the unit it stands, so seen from the light
// it covers what the unit covers.

// A unit's quad: its middle and its half axes, to the right and up as the
// light sees it.
struct CardQuad {
    center: vec3<f32>,
    right: vec3<f32>,
    up: vec3<f32>,
    // The light: the way to it from the unit, or for a lamp its place (w = 1).
    to_light: vec3<f32>,
    lamp: vec4<f32>,
    // How far in front of the quad the unit begins, towards the light.
    reach: f32,
    // Under this height nothing of the quad stays.
    low: f32,
    // The half axes in cells of the atlas, and which cell: the one nearest the
    // way the light comes.
    inside: vec2<f32>,
    cell: vec2<f32>,
};

fn card_quad(instance: u32) -> CardQuad {
    let placed = crowd_fetch(list[instance]);
    let hx = placed.facing.x;
    let hz = placed.facing.y;
    var axis_x = vec3<f32>(hx, 0.0, hz);
    var axis_z = vec3<f32>(-hz, 0.0, hx);
    if (crowd.vat.x > 0u) {
        axis_x = vec3<f32>(hz, 0.0, -hx);
        axis_z = vec3<f32>(hx, 0.0, hz);
    }
    let matrix = shadow.light_view_proj;
    let unit_center = placed.position + vec3<f32>(0.0, crowd.atlas.w, 0.0);
    let half = crowd.atlas.z;
    let row_w = vec4<f32>(matrix[0].w, matrix[1].w, matrix[2].w, matrix[3].w);
    var to_light: vec3<f32>;
    var light_distance = 0.0;
    var quad: CardQuad;
    if (dot(row_w.xyz, row_w.xyz) < 1e-12) {
        let depth_grows = vec3<f32>(matrix[0].z, matrix[1].z, matrix[2].z);
        to_light = -normalize(depth_grows);
    } else {
        let row_x = vec4<f32>(matrix[0].x, matrix[1].x, matrix[2].x, matrix[3].x);
        let row_y = vec4<f32>(matrix[0].y, matrix[1].y, matrix[2].y, matrix[3].y);
        let across = cross(row_y.xyz, row_w.xyz);
        let eye = -(row_x.w * across + row_y.w * cross(row_w.xyz, row_x.xyz) + row_w.w * cross(row_x.xyz, row_y.xyz)) / dot(row_x.xyz, across);
        let offset = eye - unit_center;
        light_distance = max(length(offset), 1e-4);
        to_light = offset / light_distance;
        quad.lamp = vec4<f32>(eye, 1.0);
    }

    // The unit's own card, as `vs_impostor` stands it: facing the camera
    // (from below, a side cell), as big as the unit's box seen that way. How
    // far its corners reach along the light is how far the quad steps back.
    let to_camera = crowd_to_eye(unit_center);
    // Its yaw's sine and cosine, without the angle: every vertex in every map does this.
    let level = vec2<f32>(dot(to_camera, axis_x), dot(to_camera, axis_z));
    let away = length(level);
    let yaw = select(vec2<f32>(0.0, 1.0), level / max(away, 1e-6), away > 1e-6);
    let rise = clamp(to_camera.y, 0.0, 1.0);
    let run = sqrt(1.0 - rise * rise);
    let card_forward = vec3<f32>(yaw.x * run, rise, yaw.y * run);
    let card_local_right = vec3<f32>(yaw.y, 0.0, -yaw.x);
    let card_local_up = cross(card_forward, card_local_right);
    let card_reach = min(vec2<f32>(dot(abs(card_local_right), crowd.box.xyz), dot(abs(card_local_up), crowd.box.xyz)), vec2<f32>(half));
    let card_right = axis_x * card_local_right.x + axis_z * card_local_right.z;
    let card_up = axis_x * card_local_up.x + vec3<f32>(0.0, card_local_up.y, 0.0) + axis_z * card_local_up.z;
    let push = abs(dot(card_right, to_light)) * card_reach.x + abs(dot(card_up, to_light)) * card_reach.y + half * 0.05;
    // Seen from a point light the quad, further away, must be bigger.
    var grow = 1.0;
    if (light_distance > 0.0) {
        grow = (light_distance + push) / max(light_distance, half);
    }

    // The light in the unit's frame, and the quad's axes there.
    let local_light = vec3<f32>(dot(to_light, axis_x), to_light.y, dot(to_light, axis_z));
    var local_right = cross(vec3<f32>(0.0, 1.0, 0.0), local_light);
    if (dot(local_right, local_right) < 1e-6) {
        local_right = vec3<f32>(1.0, 0.0, 0.0);
    }
    local_right = normalize(local_right);
    let local_up = cross(local_light, local_right);
    // The box's outline from the light, along each quad axis.
    let box = crowd.box.xyz;
    let across_box = dot(abs(local_right), box);
    let along_box = dot(abs(local_up), box);
    let right = axis_x * local_right.x + vec3<f32>(0.0, local_right.y, 0.0) + axis_z * local_right.z;
    let up = axis_x * local_up.x + vec3<f32>(0.0, local_up.y, 0.0) + axis_z * local_up.z;
    quad.center = unit_center - to_light * push;
    quad.right = right * (across_box * grow);
    quad.up = up * (along_box * grow);
    quad.to_light = to_light;
    quad.reach = push + dot(abs(local_light), box);
    quad.low = placed.position.y + box.y * CARD_SHADOW_LIFT;
    // The quad's axes are a cell's seen from the light, as a card's are seen from
    // the camera (`vs_impostor`); a cell frames the unit's whole sphere.
    quad.inside = vec2<f32>(across_box, along_box) / half * 0.5;
    let turn = 6.283185307179586; // `TAU` is the main module's
    let light_yaw = round(atan2(local_light.x, local_light.z) / (turn / crowd.atlas.x));
    let light_pitch = round(asin(clamp(local_light.y, 0.0, 1.0)) / ((turn * 0.25) / max(crowd.atlas.y - 1.0, 1.0)));
    quad.cell = vec2<f32>((light_yaw + crowd.atlas.x) % crowd.atlas.x, light_pitch);
    return quad;
}

// A quad lies on the ground where it would stand under it. Pushed back from the
// light the lower part of a long creature's is under the ground, which it throws
// no shadow on. So what is too low comes towards the light until it isn't: seen
// from the light nothing moves. To a little above the feet (`CARD_SHADOW_LIFT`),
// or the ground that rises there, or a coarse map, takes the shadow away. Under
// that height a unit is lit as just above it (`CARD_LIT_FROM`): its foot would
// stand behind its own shadow.
fn above_ground(quad: CardQuad, at: vec3<f32>) -> vec3<f32> {
    let missing = quad.low - at.y;
    var to_light = quad.to_light;
    if (quad.lamp.w > 0.0) {
        to_light = normalize(quad.lamp.xyz - at);
    }
    if (missing <= 0.0 || to_light.y < 1e-3) {
        return at;
    }
    return at + to_light * min(missing / to_light.y, quad.reach);
}

// The rectangle a unit's outline is as large as in one cell of the atlas: its
// middle from the cell's, and half of each side, in cells across and down. All
// zero where the cell is empty.
struct CardOutline {
    middle: vec2<f32>,
    along: vec2<f32>,
    across: vec2<f32>,
};
@group(1) @binding(8) var<storage, read> outlines: array<CardOutline>;

// A strip of six vertices, two at the quad's high end, two at its low one, and two
// where it goes under that height: there it folds. Without the fold it would run
// straight from its high end to the moved low one, in front of the unit.
// `middle`, and `along` and `across` to the middles of two sides, in cells across
// and down from the cell's middle, as what this gives is.
fn strip_corner(quad: CardQuad, vertex: u32, middle: vec2<f32>, along: vec2<f32>, across: vec2<f32>) -> vec2<f32> {
    var down = along;
    var side = across;
    if (abs(across.y) > abs(along.y)) {
        down = across;
        side = along;
    }
    if (down.y < 0.0) {
        down = -down;
    }
    let edge = middle + select(-side, side, (vertex & 1u) == 1u);
    // `right` is level, so a corner's height is `up`'s alone.
    let fall = quad.up.y / quad.inside.y;
    let high = quad.center.y - fall * (edge.y - down.y);
    let low = quad.center.y - fall * (edge.y + down.y);
    let fold = select(select(1.0, 0.0, high < quad.low), clamp((high - quad.low) / (high - low), 0.0, 1.0), high - low > 1e-5);
    let row = vertex / 2u;
    return edge + down * (select(select(1.0, fold, row == 1u), 0.0, row == 0u) * 2.0 - 1.0);
}

fn quad_place(quad: CardQuad, inside: vec2<f32>) -> vec3<f32> {
    let at = inside / quad.inside;
    return quad.center + quad.right * at.x - quad.up * at.y;
}

@vertex
fn vs_card_shadow(@builtin(vertex_index) vertex: u32, @builtin(instance_index) instance: u32) -> @builtin(position) vec4<f32> {
    let quad = card_quad(instance);
    let outline = outlines[u32(quad.cell.y * crowd.atlas.x + quad.cell.x)];
    let inside = strip_corner(quad, vertex, outline.middle, outline.along, outline.across);
    return shadow.light_view_proj * vec4<f32>(above_ground(quad, quad_place(quad, inside)), 1.0);
}

struct CardShadow {
    @builtin(position) clip_position: vec4<f32>,
    // Where in a cell of the atlas, [0, 1] across and down, and which cell.
    @location(0) inside: vec2<f32>,
    @location(1) @interpolate(flat) cell: vec2<f32>,
};

@group(1) @binding(4) var card_atlas: texture_2d<f32>;
@group(1) @binding(5) var card_sampler: sampler;

@vertex
fn vs_card_shadow_cut(@builtin(vertex_index) vertex: u32, @builtin(instance_index) instance: u32) -> CardShadow {
    let quad = card_quad(instance);
    let inside = strip_corner(quad, vertex, vec2<f32>(0.0), vec2<f32>(0.0, quad.inside.y), vec2<f32>(quad.inside.x, 0.0));
    var out: CardShadow;
    out.clip_position = shadow.light_view_proj * vec4<f32>(above_ground(quad, quad_place(quad, inside)), 1.0);
    out.inside = 0.5 + inside;
    out.cell = quad.cell;
    return out;
}

@fragment
fn fs_card_shadow_cut(in: CardShadow) {
    let at = (in.cell + in.inside) / crowd.atlas.xy;
    if (textureSampleLevel(card_atlas, card_sampler, at, 0.0).a < 0.5) {
        discard;
    }
}
