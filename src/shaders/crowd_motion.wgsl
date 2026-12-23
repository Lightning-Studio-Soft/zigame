// Where every drawn instance of a crowd stood on the last frame
// (docs/RENDERING.md -> "Motion vectors", `gpu/crowd_motion.zig`), for the
// velocity pass. The rows move when units die, so a place is kept by the
// unit's slot — the low bits of its id — with the whole id and the frame
// beside it: a slot given to another unit, or a unit not placed on the last
// frame, is nobody's past, and stands where it stands.
//
// Concatenated after `crowd_common.wgsl` and `crowd_rows.wgsl`.

@group(0) @binding(0) var<storage, read> rows: array<u32>;
@group(0) @binding(1) var<uniform> crowd: CrowdParams;
// This frame's records, for what a unit's animation shows (`cs_cull` decided).
@group(0) @binding(2) var<storage, read> placed_now: array<vec4<f32>>;
// Three vec4 an instance, by slot: (x, y, z, phase), (hx, hz, speed, what it
// shows), (id, frame). Whole numbers, so no backend tidies an id away as a NaN.
@group(0) @binding(3) var<storage, read_write> history: array<vec4<u32>>;
// Two vec4 an instance, as `crowd_placed.wgsl` lays them out.
@group(0) @binding(4) var<storage, read_write> placed_before: array<vec4<f32>>;

struct CrowdMotionFrame {
    // This frame's number and the one a place must carry to be its past.
    now: u32,
    before: u32,
    spare_0: u32,
    spare_1: u32,
};
@group(0) @binding(5) var<uniform> motion_frame: CrowdMotionFrame;

// The bits of an id that are its slot (`crowd/units.zig`).
const SLOT_MASK: u32 = 0xFFFFFu;
const MOTION_GROUP_SIZE: u32 = 256u;

@compute @workgroup_size(256)
fn cs_crowd_motion(@builtin(global_invocation_id) id: vec3<u32>, @builtin(num_workgroups) groups: vec3<u32>) {
    let instance = id.x + id.y * groups.x * MOTION_GROUP_SIZE;
    if (instance >= crowd.counts.w) {
        return;
    }
    let placed = crowd_place(instance);
    if (!placed.alive) {
        return;
    }
    let per_unit = crowd.counts.y + 1u;
    let row = instance / per_unit;
    let unit = rows[ROW_ID * crowd.counts.z + row];
    let first = vec4<f32>(placed.position, placed.phase);
    let second = vec4<f32>(placed.facing, placed.speed, placed_now[instance * 2u + 1u].w);
    let at = ((unit & SLOT_MASK) * per_unit + (instance - row * per_unit)) * 3u;
    let mark = history[at + 2u];
    if (mark.x == unit && mark.y == motion_frame.before) {
        placed_before[instance * 2u] = bitcast<vec4<f32>>(history[at]);
        placed_before[instance * 2u + 1u] = bitcast<vec4<f32>>(history[at + 1u]);
    } else {
        placed_before[instance * 2u] = first;
        placed_before[instance * 2u + 1u] = second;
    }
    history[at] = bitcast<vec4<u32>>(first);
    history[at + 1u] = bitcast<vec4<u32>>(second);
    history[at + 2u] = vec4<u32>(unit, motion_frame.now, 0u, 0u);
}
