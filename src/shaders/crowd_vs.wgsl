// The crowd's main-pass stages (docs/SCALE.md -> "Drawing"), spliced between
// `vertex_io.wgsl` and `pbr.wgsl` like a custom material's, so every unit is
// lit by the very `shade` a `MeshRenderer` is. Group 2 is the crowd's own:
// the placed records the cull pass wrote, its parameters, the list it filled
// for this draw, the vertex animation frames and the impostor atlas. An
// instance reads its number from the list, its placement from the records
// (`crowd_fetch`) and builds the matrix part 1's CPU path built
// (`WorldRenderer.collectCrowdsOnCpu`), so the picture is the same.

@group(2) @binding(0) var<storage, read> placed_records: array<vec4<f32>>;
@group(2) @binding(1) var<uniform> crowd: CrowdParams;
@group(2) @binding(2) var<storage, read> list: array<u32>;
@group(2) @binding(3) var<storage, read> vat_frames: array<vec4<f32>>;
@group(2) @binding(4) var impostor_atlas: texture_2d<f32>;
@group(2) @binding(5) var impostor_sampler: sampler;
// The card's look (`Crowd.look` = model), premultiplied by coverage: albedo
// + metal, glow + roughness.
@group(2) @binding(6) var impostor_albedo: texture_2d<f32>;
@group(2) @binding(7) var impostor_glow: texture_2d<f32>;

struct CrowdVertexIn {
    @location(0) position: vec3<f32>,
    @location(1) normal: vec3<f32>,
    @location(2) uv: vec2<f32>,
    @builtin(instance_index) instance: u32,
    @builtin(vertex_index) vertex: u32,
};

// A unit's placement for a centred primitive: the local X axis faces the
// unit, Y is up, `size` wide and tall, lifted to stand on its feet — the
// rows of part 1's matrix, as WGSL columns.
fn crowd_model(placed: Placed) -> mat4x4<f32> {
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

// Its normal matrix: the rotation over the scale's inverse.
fn crowd_normal_matrix(placed: Placed) -> mat3x3<f32> {
    let hx = placed.facing.x;
    let hz = placed.facing.y;
    let across = crowd.inverse.x;
    let up = crowd.inverse.y;
    return mat3x3<f32>(
        vec3<f32>(hx * across, 0.0, hz * across),
        vec3<f32>(0.0, up, 0.0),
        vec3<f32>(-hz * across, 0.0, hx * across),
    );
}

// A glTF character faces +Z: its Z axis turns to the unit's facing, X to its
// right, one uniform scale (`size.x`), feet on the row's y.
fn vat_model(placed: Placed) -> mat4x4<f32> {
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

// A baked vertex (position, normal) for `vertex` at `frame`, of a mesh of
// `vertices` a frame (the model's, or its mid-distance mesh's in its own
// frames — the same frame numbers).
fn vat_vertex(frame: VatFrame, vertex: u32, vertices: u32) -> array<vec3<f32>, 2> {
    let first = (frame.first * vertices + vertex) * 2u;
    let second = (frame.second * vertices + vertex) * 2u;
    let position = mix(vat_frames[first].xyz, vat_frames[second].xyz, frame.blend);
    let normal = mix(vat_frames[first + 1u].xyz, vat_frames[second + 1u].xyz, frame.blend);
    return array<vec3<f32>, 2>(position, normal);
}

fn crowd_vertex_out(world_pos: vec4<f32>, world_normal: vec3<f32>, uv: vec2<f32>) -> VertexOut {
    var out: VertexOut;
    out.clip_position = scene.view_proj * world_pos;
    out.world_position = world_pos.xyz;
    out.world_normal = world_normal;
    out.uv = vec4<f32>(uv, 0.0, 0.0);
    out.material = crowd.albedo;
    out.pbr = vec4<f32>(crowd.pbr.xyz, crowd.flags.w);
    out.receive_shadows = crowd.pbr.w;
    out.emissive = crowd.emissive;
    out.unlit = crowd.flags.x;
    out.alpha_cutoff = crowd.flags.y;
    out.style = crowd.flags.z;
    out.color = vec4<f32>(1.0);
    return out;
}

@vertex
fn vs_crowd(in: CrowdVertexIn) -> VertexOut {
    let placed = crowd_fetch(list[in.instance]);
    let model = crowd_model(placed);
    let normal_mat = crowd_normal_matrix(placed);
    let world_pos = model * vec4<f32>(in.position, 1.0);
    let world_normal = normalize(normal_mat * in.normal);
    // `uv * (1, 1) + (0, 0)` is the uv itself: the crowd's material has no
    // UV transform, exactly as part 1's instances carried none.
    return crowd_vertex_out(world_pos, world_normal, in.uv);
}

// A vertex-animated unit: `vertices` a frame in `vat_frames`, its looks from
// `looks` on.
fn crowd_vat_vertex(in: CrowdVertexIn, vertices: u32, looks: u32) -> VertexOut {
    let placed = crowd_fetch(list[in.instance]);
    let frame = vat_frame(placed);
    let baked = vat_vertex(frame, in.vertex, vertices);
    let model = vat_model(placed);
    let world_pos = model * vec4<f32>(baked[0], 1.0);
    // Uniform scale: the rotation alone turns a normal.
    let rotation = mat3x3<f32>(model[0].xyz, model[1].xyz, model[2].xyz);
    let world_normal = normalize(rotation * baked[1]);
    var out = crowd_vertex_out(world_pos, world_normal, in.uv);
    // The model's own look: this vertex's primitive's material, as an entity
    // draws it (the material boundaries are split vertices, so nothing bleeds).
    if (crowd.look.x == 1u) {
        let at = looks + in.vertex * 2u;
        let surface = vat_frames[at];
        let glow = vat_frames[at + 1u];
        out.material = vec4<f32>(surface.rgb, crowd.albedo.w);
        out.pbr = vec4<f32>(surface.w, glow.w, crowd.pbr.z, crowd.flags.w);
        out.emissive = vec4<f32>(glow.rgb, crowd.emissive.w);
    }
    return out;
}

@vertex
fn vs_crowd_vat(in: CrowdVertexIn) -> VertexOut {
    return crowd_vat_vertex(in, crowd.vat.x, crowd.look.y);
}

// The mid-distance mesh (docs/SCALE.md -> "A mid-distance mesh"): its own
// vertices and looks, bound as `vat_frames` for its sections, placed, scaled
// and posed by the model's numbers.
@vertex
fn vs_crowd_vat_lod(in: CrowdVertexIn) -> VertexOut {
    var out = crowd_vat_vertex(in, crowd.act.y, crowd.act.z);
    // Past `act_more.w` it throws a card's shadow (crowd_cull.wgsl), whose low part
    // lies in front of its feet: they are lit just above that, as a card's are.
    let feet = crowd_fetch(list[in.instance]).position;
    if (distance(feet + vec3<f32>(0.0, crowd.inverse.z, 0.0), crowd.camera.xyz) > crowd.act_more.w) {
        out.world_position.y = max(out.world_position.y, feet.y + crowd.box.y * CARD_LIT_FROM);
    }
    return out;
}

// ─── Impostors ──────────────────────────────────────────────────────────────
//
// Past `size.w` a unit is a card facing the camera, cut from the four atlas
// cells baked around the way the camera sees it and blended
// (`crowd_bake.wgsl` baked the cells: yaw around the unit x pitch from the
// side to straight above). A cell holds the unit's own normals and coverage,
// so the card is lit by `shade` like the mesh it stands for.

struct ImpostorOut {
    @builtin(position) @invariant clip_position: vec4<f32>,
    @location(0) world_position: vec3<f32>,
    // Where in a cell this point of the card is, [0, 1] across and down.
    @location(1) inside: vec2<f32>,
    // The four cells around the view: (yaw, next yaw, pitch, next pitch),
    // and how far toward the next yaw and pitch it is.
    @location(2) @interpolate(flat) cells: vec4<f32>,
    @location(3) @interpolate(flat) weights: vec2<f32>,
    // The unit's local axes in the world, to turn the baked normal.
    @location(4) axis_x: vec3<f32>,
    @location(5) axis_z: vec3<f32>,
    // The middle of the unit's box.
    @location(6) @interpolate(flat) middle: vec3<f32>,
};

// The unit's local X and Z axes in the world (unit vectors).
fn local_axes(placed: Placed) -> array<vec3<f32>, 2> {
    let hx = placed.facing.x;
    let hz = placed.facing.y;
    if (crowd.vat.x > 0u) {
        return array<vec3<f32>, 2>(vec3<f32>(hz, 0.0, -hx), vec3<f32>(hx, 0.0, hz));
    }
    return array<vec3<f32>, 2>(vec3<f32>(hx, 0.0, hz), vec3<f32>(-hz, 0.0, hx));
}

// The six corners of a card, as (x, y) in [-1, 1].
fn card_corner(vertex: u32) -> vec2<f32> {
    var corners = array<vec2<f32>, 6>(
        vec2<f32>(-1.0, -1.0), vec2<f32>(1.0, -1.0), vec2<f32>(1.0, 1.0),
        vec2<f32>(-1.0, -1.0), vec2<f32>(1.0, 1.0), vec2<f32>(-1.0, 1.0),
    );
    return corners[vertex % 6u];
}

@vertex
fn vs_impostor(@builtin(vertex_index) vertex: u32, @builtin(instance_index) instance: u32) -> ImpostorOut {
    let placed = crowd_fetch(list[instance]);
    let axes = local_axes(placed);
    let center = placed.position + vec3<f32>(0.0, crowd.atlas.w, 0.0);
    let to_camera = scene_to_eye(center);
    // The view in the unit's frame; from below, the side cells.
    let yaw = atan2(dot(to_camera, axes[0]), dot(to_camera, axes[1]));
    let pitch = asin(clamp(to_camera.y, 0.0, 1.0));
    let yaw_cells = crowd.atlas.x;
    let pitch_cells = crowd.atlas.y;
    let yaw_at = yaw / (TAU / yaw_cells);
    let pitch_at = pitch / ((TAU * 0.25) / max(pitch_cells - 1.0, 1.0));
    let yaw_low = floor(yaw_at);
    let pitch_low = min(floor(pitch_at), pitch_cells - 1.0);
    var out: ImpostorOut;
    out.cells = vec4<f32>(
        (yaw_low % yaw_cells + yaw_cells) % yaw_cells,
        ((yaw_low + 1.0) % yaw_cells + yaw_cells) % yaw_cells,
        pitch_low,
        min(pitch_low + 1.0, pitch_cells - 1.0),
    );
    out.weights = vec2<f32>(yaw_at - yaw_low, clamp(pitch_at - pitch_low, 0.0, 1.0));
    // The card faces the camera exactly; its right stays level.
    let forward = vec3<f32>(sin(yaw) * cos(pitch), sin(pitch), cos(yaw) * cos(pitch));
    let local_right = vec3<f32>(cos(yaw), 0.0, -sin(yaw));
    let local_up = cross(forward, local_right);
    let right = axes[0] * local_right.x + axes[1] * local_right.z;
    let up = axes[0] * local_up.x + vec3<f32>(0.0, local_up.y, 0.0) + axes[1] * local_up.z;
    // Only as big as the unit's box seen this way (the cell frames the whole
    // sphere around it): a card is mostly unit, not mostly discarded corners.
    let half = crowd.atlas.z;
    let reach = vec2<f32>(dot(abs(local_right), crowd.box.xyz), dot(abs(local_up), crowd.box.xyz));
    let extent = min(reach, vec2<f32>(half)) / half;
    let corner = card_corner(vertex) * extent;
    let world = center + (right * corner.x + up * corner.y) * half;
    out.clip_position = scene.view_proj * vec4<f32>(world, 1.0);
    out.world_position = world;
    out.middle = center;
    out.inside = vec2<f32>(corner.x * 0.5 + 0.5, 0.5 - corner.y * 0.5);
    out.axis_x = axes[0];
    out.axis_z = axes[1];
    return out;
}

// The atlas at `inside` of cell (yaw, pitch).
fn atlas_sample(yaw: f32, pitch: f32, inside: vec2<f32>) -> vec4<f32> {
    let cell_size = vec2<f32>(1.0 / crowd.atlas.x, 1.0 / crowd.atlas.y);
    return textureSample(impostor_atlas, impostor_sampler, (vec2<f32>(yaw, pitch) + inside) * cell_size);
}

// The four cells around the view: each one's normal and coverage, and their
// blend (the card's coverage). Order: (yaw, pitch), (next yaw, pitch), (yaw,
// next pitch), (next yaw, next pitch).
struct ImpostorCells {
    samples: array<vec4<f32>, 4>,
    blended: vec4<f32>,
};

fn impostor_cells(in: ImpostorOut) -> ImpostorCells {
    var cells: ImpostorCells;
    cells.samples[0] = atlas_sample(in.cells.x, in.cells.z, in.inside);
    cells.samples[1] = atlas_sample(in.cells.y, in.cells.z, in.inside);
    cells.samples[2] = atlas_sample(in.cells.x, in.cells.w, in.inside);
    cells.samples[3] = atlas_sample(in.cells.y, in.cells.w, in.inside);
    let low = mix(cells.samples[0], cells.samples[1], in.weights.x);
    let high = mix(cells.samples[2], cells.samples[3], in.weights.x);
    cells.blended = mix(low, high, in.weights.y);
    return cells;
}

// The unit's own normal at this point of the card: the mean of the cells that
// cover it, and as short as they disagree. The nearest one's alone would change
// the light of a whole rank at once, where the view passes the middle of two.
fn impostor_normal(in: ImpostorOut, cells: ImpostorCells) -> vec3<f32> {
    let low = vec2<f32>(1.0 - in.weights.x, in.weights.x) * (1.0 - in.weights.y);
    let high = vec2<f32>(1.0 - in.weights.x, in.weights.x) * in.weights.y;
    let part = vec4<f32>(low, high) * vec4<f32>(cells.samples[0].a, cells.samples[1].a, cells.samples[2].a, cells.samples[3].a);
    let sum = cells.samples[0].xyz * part.x + cells.samples[1].xyz * part.y + cells.samples[2].xyz * part.z + cells.samples[3].xyz * part.w;
    return sum / max(part.x + part.y + part.z + part.w, 1e-3) * 2.0 - 1.0;
}

// One cell's look at `inside`: albedo + metal, glow + roughness (still
// premultiplied by coverage). Explicit level 0 (the atlas has one): allowed
// where the coverage test made control flow non-uniform.
fn look_sample(yaw: f32, pitch: f32, inside: vec2<f32>) -> array<vec4<f32>, 2> {
    let cell_size = vec2<f32>(1.0 / crowd.atlas.x, 1.0 / crowd.atlas.y);
    let at = (vec2<f32>(yaw, pitch) + inside) * cell_size;
    return array<vec4<f32>, 2>(
        textureSampleLevel(impostor_albedo, impostor_sampler, at, 0.0),
        textureSampleLevel(impostor_glow, impostor_sampler, at, 0.0),
    );
}

// The card's look, un-premultiplied: albedo + metal, glow (still compressed)
// + roughness. The cell nearest the view alone — two samples, its own
// coverage from `cells` to divide by — where that cell covers this point;
// near a silhouette it may not, and then the four cells blended like the
// coverage and divided by the blended coverage. (Blending all four always was
// eight samples a fragment, 5.5 ms for a million cards.)
fn impostor_look(in: ImpostorOut, cells: ImpostorCells) -> array<vec4<f32>, 2> {
    let next_yaw = in.weights.x >= 0.5;
    let next_pitch = in.weights.y >= 0.5;
    let nearest = select(0u, 1u, next_yaw) + select(0u, 2u, next_pitch);
    let coverage = cells.samples[nearest].a;
    if (coverage >= 0.5) {
        let near = look_sample(select(in.cells.x, in.cells.y, next_yaw), select(in.cells.z, in.cells.w, next_pitch), in.inside);
        return array<vec4<f32>, 2>(near[0] / coverage, near[1] / coverage);
    }
    let low_low = look_sample(in.cells.x, in.cells.z, in.inside);
    let high_low = look_sample(in.cells.y, in.cells.z, in.inside);
    let low_high = look_sample(in.cells.x, in.cells.w, in.inside);
    let high_high = look_sample(in.cells.y, in.cells.w, in.inside);
    let albedo = mix(mix(low_low[0], high_low[0], in.weights.x), mix(low_high[0], high_high[0], in.weights.x), in.weights.y);
    let glow = mix(mix(low_low[1], high_low[1], in.weights.x), mix(low_high[1], high_high[1], in.weights.x), in.weights.y);
    let blended = max(cells.blended.a, 1e-3);
    return array<vec4<f32>, 2>(albedo / blended, glow / blended);
}

// How much of the light on a card is taken to be the sky's: as much as makes
// people, foxes and cubes under a plain sun as light as their models.
const IMPOSTOR_SKY: f32 = 0.25;

// Where the light meets what this point of the card shows: on the near side of
// the ellipsoid that fills the unit's box. The card itself stands in the
// unit's middle, where a neighbour's shadow falls that never reaches the
// unit's front: in a crowd seen from above a quarter of the cards were dark.
// Never outside the box, where a wall may be between it and the unit, and never
// lower than its own shadow stands: that is in front of its foot (`above_ground`).
fn card_place(in: ImpostorOut) -> vec3<f32> {
    let away = -scene_to_eye(in.world_position);
    let off = in.world_position - in.middle;
    let o = vec3<f32>(dot(off, in.axis_x), off.y, dot(off, in.axis_z)) / crowd.box.xyz;
    let d = vec3<f32>(dot(away, in.axis_x), away.y, dot(away, in.axis_z)) / crowd.box.xyz;
    let a = dot(d, d);
    let b = dot(o, d);
    // Past its edge the nearest point to it on the way there.
    let within = max(b * b - a * (dot(o, o) - 1.0), 0.0);
    let lowest = vec3<f32>(-1.0, CARD_LIT_FROM - 1.0, -1.0);
    let near = clamp(o - d * ((b + sqrt(within)) / a), lowest, vec3<f32>(1.0)) * crowd.box.xyz;
    return in.middle + in.axis_x * near.x + vec3<f32>(0.0, near.y, 0.0) + in.axis_z * near.z;
}

fn impostor_surface(in: ImpostorOut, cells: ImpostorCells, look: array<vec4<f32>, 2>) -> VertexOut {
    let local_normal = impostor_normal(in, cells);
    // Cells that say the opposite of each other leave none: up, then.
    let world_normal = normalize(in.axis_x * local_normal.x + vec3<f32>(0.0, local_normal.y + 1e-4, 0.0) + in.axis_z * local_normal.z);
    var surface = crowd_vertex_out(vec4<f32>(card_place(in), 1.0), world_normal, vec2<f32>(0.5, 0.5));
    surface.clip_position = in.clip_position;
    if (crowd.look.x == 1u) {
        surface.material = vec4<f32>(look[0].rgb, crowd.albedo.w);
        surface.pbr = vec4<f32>(look[0].a, look[1].a, crowd.pbr.z, crowd.flags.w);
        // The glow was baked compressed (g / (1 + g)): expanded after the
        // blend.
        let compressed = min(look[1].rgb, vec3<f32>(0.999));
        surface.emissive = vec4<f32>(compressed / (vec3<f32>(1.0) - compressed), crowd.emissive.w);
    }
    // Four places of the unit lit by one normal, their mean at its full length,
    // were a figure without its dark undersides: its cards were a tenth lighter
    // than its models. The light on them together is that normal's times its length;
    // but for the sky's part, which comes from all sides.
    if (surface.unlit <= 0.5) {
        let together = mix(1.0, min(length(local_normal), 1.0), 1.0 - IMPOSTOR_SKY);
        surface.material = vec4<f32>(surface.material.rgb * together, surface.material.a);
    }
    return surface;
}

@fragment
fn fs_impostor(in: ImpostorOut) -> @location(0) vec4<f32> {
    // The coverage first: a `discard` demotes the invocation to a helper
    // (WGSL), so `shade`'s samples stay in uniform control flow, and a quad
    // wholly off the unit never pays for the lighting.
    let cells = impostor_cells(in);
    let texel = cells.blended;
    if (texel.a < 0.5) {
        discard;
    }
    var look = array<vec4<f32>, 2>(vec4<f32>(0.0), vec4<f32>(0.0));
    if (crowd.look.x == 1u) {
        look = impostor_look(in, cells);
    }
    let surface = impostor_surface(in, cells, look);
    sun_see(surface.world_normal, surface.world_position, in.clip_position.xy, sun_tent_of(surface.style), surface.receive_shadows > 0.5 && surface.unlit <= 0.5);
    toon_see(surface);
    let shaded = shade(surface);
    var color = shaded.color;
    if (!shaded.unlit) {
        if (shaded.fog > 0.0) {
            color = mix(color, env.fog_color.rgb, shaded.fog);
        }
        color = aces_filmic(air_over(color, in.world_position));
    } else {
        if (shaded.fog > 0.0) {
            color = mix(color, aces_filmic(env.fog_color.rgb), shaded.fog);
        }
        color = air_over_shown(color, in.world_position);
    }
    color = pow(saturate(color), vec3<f32>(1.0 / 2.2));
    return vec4<f32>(color, shaded.alpha);
}

@fragment
fn fs_impostor_hdr(in: ImpostorOut) -> @location(0) vec4<f32> {
    let cells = impostor_cells(in);
    let texel = cells.blended;
    if (texel.a < 0.5) {
        discard;
    }
    var look = array<vec4<f32>, 2>(vec4<f32>(0.0), vec4<f32>(0.0));
    if (crowd.look.x == 1u) {
        look = impostor_look(in, cells);
    }
    let surface = impostor_surface(in, cells, look);
    sun_see(surface.world_normal, surface.world_position, in.clip_position.xy, sun_tent_of(surface.style), surface.receive_shadows > 0.5 && surface.unlit <= 0.5);
    toon_see(surface);
    let shaded = shade(surface);
    var color = shaded.color;
    if (shaded.fog > 0.0) {
        color = mix(color, env.fog_color.rgb, shaded.fog);
    }
    return vec4<f32>(air_over(color, in.world_position), shaded.alpha);
}
