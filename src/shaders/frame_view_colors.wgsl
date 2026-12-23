// The numbers of a view (`frame_views.wgsl`) as its colours, in place of the
// picture, and the boxes of what was hidden over it. Colours are the display's
// own: nothing here converts one (docs/RENDERING.md -> "Views of what a
// picture costs"; gpu/frame_views.zig).

// Mirrors `frame_views.zig`'s `Colors` byte for byte (240 bytes).
struct ViewColors {
    // .x how many steps, .y 1 when the numbers carry no shape.
    head: vec4<f32>,
    empty: vec4<f32>,
    // .rgb the colour, .w the number it starts at.
    steps: array<vec4<f32>, 8>,
    boxes: vec4<f32>,
    view_proj: mat4x4<f32>,
};

@group(0) @binding(0) var<uniform> colors: ViewColors;
@group(0) @binding(1) var numbers: texture_2d<f32>;

@vertex
fn vs_picture(@builtin(vertex_index) index: u32) -> @builtin(position) vec4<f32> {
    var positions = array<vec2<f32>, 3>(vec2<f32>(-1.0, -1.0), vec2<f32>(3.0, -1.0), vec2<f32>(-1.0, 3.0));
    return vec4<f32>(positions[index], 0.0, 1.0);
}

@fragment
fn fs_picture(@builtin(position) position: vec4<f32>) -> @location(0) vec4<f32> {
    let texel = textureLoad(numbers, vec2<i32>(position.xy), 0);
    if (texel.w <= 0.0) {
        return vec4<f32>(colors.empty.rgb, 1.0);
    }
    var at = 0u;
    let count = u32(colors.head.x);
    while (at + 1u < count && texel.x >= colors.steps[at + 1u].w) {
        at = at + 1u;
    }
    let light = select(mix(0.5, 1.0, texel.y), 1.0, colors.head.y > 0.5);
    return vec4<f32>(colors.steps[at].rgb * light, 1.0);
}

// --- The boxes: their edges, two pixels wide, through everything. ---

struct BoxIn {
    @builtin(vertex_index) index: u32,
    // One of each a box.
    @location(0) low: vec3<f32>,
    @location(1) high: vec3<f32>,
};

struct BoxOut {
    @builtin(position) clip_position: vec4<f32>,
    // -1 to 1 along each axis of the box.
    @location(0) inside: vec3<f32>,
};

@vertex
fn vs_box(in: BoxIn) -> BoxOut {
    // Two triangles a face: the face's axis and side, then the corner on it.
    let face = in.index / 6u;
    var corners = array<vec2<f32>, 6>(vec2<f32>(-1.0, -1.0), vec2<f32>(1.0, -1.0), vec2<f32>(1.0, 1.0), vec2<f32>(-1.0, -1.0), vec2<f32>(1.0, 1.0), vec2<f32>(-1.0, 1.0));
    let corner = corners[in.index % 6u];
    let side = select(-1.0, 1.0, (face & 1u) == 1u);
    var inside = vec3<f32>(side, corner.x, corner.y);
    if (face / 2u == 1u) {
        inside = vec3<f32>(corner.x, side, corner.y);
    } else if (face / 2u == 2u) {
        inside = vec3<f32>(corner.x, corner.y, side);
    }
    var out: BoxOut;
    out.clip_position = colors.view_proj * vec4<f32>(mix(in.low, in.high, inside * 0.5 + 0.5), 1.0);
    out.inside = inside;
    return out;
}

@fragment
fn fs_box(in: BoxOut) -> @location(0) vec4<f32> {
    let width = fwidth(in.inside) * 2.0;
    let near = step(vec3<f32>(0.9999) - width, abs(in.inside));
    // A point of a face is at the end of one axis; on an edge it is at the end
    // of two.
    if (near.x + near.y + near.z < 1.5) {
        discard;
    }
    return vec4<f32>(colors.boxes.rgb, 1.0);
}
