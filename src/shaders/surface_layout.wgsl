// Where the maps of a surface lie (docs/RENDERING.md -> "Close and far"): as
// its mesh's UVs say, or in metres from three sides, and larger where a repeat
// gets small on the screen. For the surface itself (`pbr_surface.wgsl`) and for
// the view of how fine its picture is (`frame_view_laid.wgsl`), each after this.
//
// After `scene_uniforms.wgsl`.

// The maps again, larger, where a repeat gets small on the screen.
override SURFACE_FAR: bool = false;
// Laid out in metres from three sides, whatever the mesh's UVs are.
override SURFACE_WORLD: bool = false;

/// The numbers of one surface. Mirrors `SurfaceParams` in
/// `gpu/surface_pipeline.zig`, 176 bytes.
struct Surface {
    // .x how far under the mesh black lies, in metres; .y how dark a height's
    // shadow is; .z how hard the heights bend the normal (0: the normal map
    // does); .w 1 where `away` is not 0.
    depth: vec4<f32>,
    // The mesh's first UV layout as it is read here: .xy the least, .zw the most.
    bounds: vec4<f32>,
    // .x how often the detail repeats in one repeat of the maps; .y how hard it
    // bends the normal; .z how many times larger the maps are laid each time a
    // repeat is that many times smaller on the screen; .w which of `wears` it has.
    range: vec4<f32>,
    // Laid out in metres: .xy repeats a metre, .zw what is added to that.
    tile: vec4<f32>,
    // The metres it is laid out in: the rows of what takes a point there.
    place_x: vec4<f32>,
    place_y: vec4<f32>,
    place_z: vec4<f32>,
    // Laid out in a world whose origin has moved: the repeats of the maps to
    // there, .x what u takes along x, .y along z, .z what v takes along y, .w
    // along z. The sum of the four, each of twelve bits (`turned`).
    away: array<vec4<f32>, 4>,
};

/// The frame's surfaces, by the instance's `flags.w`: none of them is toon.
@group(3) @binding(0) var<storage, read> surfaces: array<Surface>;

/// What a metre over the surface does to a layout of the maps.
struct Lay {
    // The way u grows, and v, a metre.
    along_u: vec3<f32>,
    along_v: vec3<f32>,
};

/// From how the position and the UV change across the pixel quad, as
/// `bend_normal` has its frame. All 0 where they do not.
fn lay_of(normal: vec3<f32>, dp_dx: vec3<f32>, dp_dy: vec3<f32>, duv_dx: vec2<f32>, duv_dy: vec2<f32>) -> Lay {
    let across_x = cross(dp_dy, normal);
    let across_y = cross(normal, dp_dx);
    let area = dot(dp_dx, across_x);
    var lay: Lay;
    if (abs(area) > 1e-20) {
        lay.along_u = (across_x * duv_dx.x + across_y * duv_dy.x) / area;
        lay.along_v = (across_x * duv_dx.y + across_y * duv_dy.y) / area;
    }
    return lay;
}

/// How far the UV goes with a metre along `way`.
fn uv_along(lay: Lay, way: vec3<f32>) -> vec2<f32> {
    return vec2<f32>(dot(lay.along_u, way), dot(lay.along_v, way));
}

/// A layout of the maps, and in metres the side it is on: which way u and v go
/// along the place's own axes.
struct Side {
    lay: Lay,
    uv: vec2<f32>,
    across: vec3<f32>,
    down: vec3<f32>,
};

/// The side that faces along `axis` (0 x, 1 y, 2 z), as someone before it sees
/// it: u to the right and v down; on a floor and a ceiling v goes to +z.
fn side_at(axis: u32, at: vec3<f32>, facing: vec3<f32>, id: u32) -> Side {
    let forward = select(vec3<f32>(-1.0), vec3<f32>(1.0), facing >= vec3<f32>(0.0));
    var across = vec3<f32>(forward.z, 0.0, 0.0);
    var down = vec3<f32>(0.0, -1.0, 0.0);
    if (axis == 0u) {
        across = vec3<f32>(0.0, 0.0, -forward.x);
    } else if (axis == 1u) {
        across = vec3<f32>(forward.y, 0.0, 0.0);
        down = vec3<f32>(0.0, 0.0, 1.0);
    }
    let tile = surfaces[id].tile;
    let x = surfaces[id].place_x.xyz;
    let y = surfaces[id].place_y.xyz;
    let z = surfaces[id].place_z.xyz;
    var side: Side;
    side.across = across;
    side.down = down;
    side.uv = vec2<f32>(dot(across, at), dot(down, at)) * tile.xy + tile.zw;
    side.lay.along_u = (x * across.x + y * across.y + z * across.z) * tile.x;
    side.lay.along_v = (x * down.x + y * down.y + z * down.z) * tile.y;
    return side;
}

// A repeat of the maps smaller than this in the picture, of its height, gives
// way to a larger one.
const WIDEST_REPEAT: f32 = 0.2;

/// Each time a repeat gets `step` times smaller, the maps are laid `step` times
/// larger, so one is never smaller than `WIDEST_REPEAT / step`. By how far off
/// it is, whatever way it faces and however many pixels there are: nothing
/// changes as the eye turns, or in a picture drawn at half its size. .x is how
/// often the nearer size is laid, .y the farther, .z that one's share.
fn grain_of(at: vec3<f32>, lay: Lay, step: f32) -> vec3<f32> {
    // The metres that are as high there as the picture is.
    var high = 2.0 / length(vec3<f32>(scene.view_proj[0].y, scene.view_proj[1].y, scene.view_proj[2].y));
    if (scene.orthographic == 0u) {
        high = high * length(scene.camera_pos - at);
    }
    let repeats = high * sqrt(length(cross(lay.along_u, lay.along_v)));
    let octave = max(log2(max(repeats * WIDEST_REPEAT, 1e-6)) / log2(step), 0.0);
    let whole = floor(octave);
    let near = exp2(-whole * log2(step));
    return vec3<f32>(near, near / step, smoothstep(0.25, 1.0, octave - whole));
}
