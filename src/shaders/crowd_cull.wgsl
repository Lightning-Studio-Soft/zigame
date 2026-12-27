// The crowd's cull pass (docs/SCALE.md -> "Drawing"): one invocation per
// drawn instance (a unit or one of its followers). Each decides where it goes
// this frame — the mesh list the camera sees, the mid-distance mesh's list
// past its distance, the card list past the impostor distance, the list of
// every sun cascade its shadow can reach a receiver of (`reaches_cascade`)
// and of the point/spot lights its sphere reaches — appends its instance
// number to each and counts it into that list's indirect draw. It also
// decides what a mesh unit's animation shows (attacking, climbing, or walking
// and idling), once, for every pass that draws it. Nothing is sorted: an
// opaque, depth-tested draw is the same picture in any order, but for exact
// depth ties — coplanar faces of overlapping units, one mesh on one ground —
// where the first drawn wins and the atomics' order shows (a pixel or so on
// RADV; `crowd/render_tests.zig` bounds it). The CPU never
// walks the rows to draw them.

@group(0) @binding(0) var<storage, read> rows: array<u32>;
@group(0) @binding(1) var<uniform> crowd: CrowdParams;
@group(0) @binding(2) var<storage, read_write> lists: array<u32>;
@group(0) @binding(3) var<storage, read_write> args: array<atomic<u32>>;
// Where every listed instance stands, for the draw stages (`crowd_placed.wgsl`).
@group(0) @binding(4) var<storage, read_write> placed_out: array<vec4<f32>>;
// Only used if all four cascade lists are already occupied.
@group(0) @binding(5) var<storage, read_write> extra: array<u32>;

// Invocations per workgroup; `gpu/crowd_draw.zig` dispatches in rows of
// `CULL_GROUPS_X` groups so a million instances stay under the 65,535 cap.
const CULL_GROUP_SIZE: u32 = 256u;

fn push(section: u32, instance: u32) {
    let slot = atomicAdd(&args[section * ARGS_WORDS + 1u], 1u);
    lists[section * crowd.lists.x + slot] = instance;
}

// The page can see well past the first cascade, and down into a caster
// hidden from the sun. Test its own clip volumes, independently of the
// camera and cascades. Each lane is one tile. The depth range is half as
// wide as x and y, with its midpoint already subtracted from the offsets.
fn reaches_page(center: vec3<f32>, radius: f32) -> bool {
    let x = crowd.under_axes[0];
    let y = crowd.under_axes[1];
    let z = crowd.under_axes[2];
    let dx = abs(crowd.under_offsets[0] + dot(x.xyz, center)) - (1.0 + x.w * radius);
    let dy = abs(crowd.under_offsets[1] + dot(y.xyz, center)) - (1.0 + y.w * radius);
    let dz = abs(crowd.under_offsets[2] + dot(z.xyz, center)) - (0.5 + z.w * radius);
    return any(max(dx, max(dy, dz)) <= vec4<f32>(0.0));
}

// Metres from the ground point `at` to the edge of attackable `index`, 0
// inside: `Footprint.distanceTo`'s arithmetic (`crowd_draw.encodedDistance`
// mirrors this in Zig).
fn attack_distance(index: u32, at: vec2<f32>) -> f32 {
    let shape = crowd.attackables[index * 2u];
    let turn = crowd.attackables[index * 2u + 1u];
    let offset = at - shape.xy;
    if (shape.w < 0.0) {
        return max(length(offset) - shape.z, 0.0);
    }
    let local = vec2<f32>(turn.x * offset.x + turn.y * offset.y, turn.z * offset.x + turn.w * offset.y);
    return length(max(abs(local) - shape.zw, vec2<f32>(0.0)));
}

// What a mesh unit's animation shows this frame (docs/SCALE.md -> "Attack and
// climb"): the attack while it stands within the attack range of something
// its crowd attacks — the rule the simulation counts its damage by, on where
// this instance stands — else the climb while it is far enough up the pile,
// else its walk or idle. Draw-only: nothing here reaches the rows.
fn shows(placed: Placed) -> f32 {
    if (crowd.act.x > 0u && crowd.act_more.x > 0.0) {
        for (var index: u32 = 0u; index < crowd.act.x; index = index + 1u) {
            if (attack_distance(index, placed.position.xz) <= crowd.act_more.x) {
                return SHOW_ATTACK;
            }
        }
    }
    if (crowd.act_more.y > 0.0 && placed.climb > crowd.act_more.y) {
        return SHOW_CLIMB;
    }
    return SHOW_MOVE;
}

@compute @workgroup_size(256)
fn cs_cull(@builtin(global_invocation_id) id: vec3<u32>, @builtin(num_workgroups) groups: vec3<u32>) {
    let instance = id.x + id.y * groups.x * CULL_GROUP_SIZE;
    if (instance >= crowd.counts.w) {
        return;
    }
    let placed = crowd_place(instance);
    if (!placed.alive) {
        return;
    }
    let center = placed.position + vec3<f32>(0.0, crowd.inverse.z, 0.0);
    let radius = crowd.size.z;
    var listed = false;
    let seen_from = distance(center, crowd.camera.xyz);
    let far = crowd.size.w > 0.0 && seen_from > crowd.size.w;
    // Between the two, the mid-distance mesh: the model's frames and scale,
    // fewer triangles. It casts its own shadow while it is near enough for
    // the shadow to be a creature on screen (`act_more.w`, twice its
    // distance); past that, its card's quad, as a card does — the meshes'
    // shadows were most of the frame inside the million.
    let mid = !far && crowd.act.w != 0u && seen_from > crowd.act_more.z;
    let quad_shadow = far || (mid && seen_from > crowd.act_more.w);
    // A card casts a quad (`vs_card_shadow`) as wide and tall as the unit's
    // box seen from the light: off the light's line through the centre its
    // corners reach sqrt(2) times the sphere's radius — and from a point
    // light, which sees the quad further away than the unit and grows it,
    // well under four times (it steps back at most 1.46 radii and grows at
    // most 1.5 times from three radii out).
    var caster_radius = radius;
    var local_radius = radius;
    if (quad_shadow) {
        caster_radius = radius * 1.4143;
        local_radius = radius * 4.0;
    }
    var mesh_section = SECTION_MESH;
    var cascade_section = SECTION_CASCADE;
    var local_section = SECTION_LOCAL;
    if (far) {
        mesh_section = SECTION_IMPOSTOR;
    } else if (mid) {
        mesh_section = SECTION_LOD;
        cascade_section = SECTION_LOD_CASCADE;
        local_section = SECTION_LOD_LOCAL;
    }
    if (quad_shadow) {
        cascade_section = SECTION_CARD_CASCADE;
        local_section = SECTION_CARD_LOCAL;
    }
    if (crowd.lists.w == 0u || sphere_in_planes(0u, center, radius, false)) {
        // Behind this frame's occluders (`depth_hidden.wgsl`): not drawn,
        // only counted. Its shadow may still show, so the lists below stay.
        if (crowd.lists.w != 0u && occluded(center, radius)) {
            atomicAdd(&args[OCCLUDED_SLOT * ARGS_WORDS + 1u], 1u);
        } else {
            push(mesh_section, instance);
            listed = true;
        }
    }
    for (var cascade: u32 = 0u; cascade < crowd.lists.y; cascade = cascade + 1u) {
        if (crowd.lists.w == 0u || (sphere_in_planes(cascade * 6u, center, radius, true) && reaches_cascade(cascade, center, caster_radius))) {
            push(cascade_section + cascade, instance);
            listed = true;
        }
    }
    if (crowd.under_axes[0].w > 0.0) {
        // The page's depth grows straight down. vs_card_shadow sees the
        // horizontal box and pushes it down by 0.05 to 1.05 card radii.
        // About the midpoint its corners reach at most sqrt(1 + 0.5²).
        let card_y = crowd.atlas.w - 0.55 * crowd.atlas.z;
        let page_center = select(center, placed.position + vec3<f32>(0.0, card_y, 0.0), quad_shadow);
        let page_radius = select(radius, crowd.atlas.z * 1.12, quad_shadow);
        if (crowd.lists.w == 0u || crowd.slices.w == 0.0 || reaches_page(page_center, page_radius)) {
            let kind = select(select(0u, 2u, mid), 1u, quad_shadow);
            let slot = atomicAdd(&args[(SECTION_UNDER + kind) * ARGS_WORDS + 1u], 1u);
            if (crowd.lists.y < 4u) {
                lists[(cascade_section + 3u) * crowd.lists.x + slot] = instance;
            } else {
                extra[kind * crowd.lists.x + slot] = instance;
            }
            listed = true;
        }
    }
    for (var index: u32 = 0u; index < crowd.lists.z; index = index + 1u) {
        let reach = crowd.spheres[index];
        if (crowd.lists.w == 0u || distance(center, reach.xyz) <= reach.w + local_radius) {
            // A card throws its quad here too, as it does into the sun's maps.
            push(local_section, instance);
            listed = true;
            break;
        }
    }
    // Placed once here, read by every draw stage that lists it — what its
    // animation shows with it, so its shadow strikes when it does. A card
    // shows nothing (its atlas is one pose).
    if (listed) {
        var state = SHOW_MOVE;
        if (!far && crowd.vat.x > 0u) {
            state = shows(placed);
        }
        placed_out[instance * 2u] = vec4<f32>(placed.position, placed.phase);
        placed_out[instance * 2u + 1u] = vec4<f32>(placed.facing, placed.speed, state);
    }
}
