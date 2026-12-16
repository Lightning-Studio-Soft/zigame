// A round-cornered window's corners (src/gpu/window_corners.zig): after the
// frame is drawn, each corner square is cut to the window's rounded outline
// and the frame's two rings are drawn back along it. Two draws:
//   fs_cut    the frame times the coverage of the outline inset by both
//             rings (blend: Zero, SrcAlpha): whatever was drawn outside the
//             content's arc is gone;
//   fs_rings  the outer ring, then the inner one, added where the cut left
//             nothing (blend: One, One), premultiplied.

struct Shape {
    size: vec2f,
    radius: f32,
    band: f32,
    outer: vec4f,
    inner: vec4f,
};

@group(0) @binding(0) var<uniform> shape: Shape;

@vertex
fn vs_main(@builtin(vertex_index) index: u32) -> @builtin(position) vec4f {
    let uv = vec2f(f32((index << 1u) & 2u), f32(index & 2u));
    return vec4f(uv * 2.0 - 1.0, 0.0, 1.0);
}

// How far the pixel centre `p` is from the window's two nearest edges.
fn inset(p: vec2f) -> vec2f {
    return min(p, shape.size - p);
}

// How much of the pixel at `q` lies inside the outline drawn `by` pixels in
// from the window's, with its radius shrunk to match.
fn coverage(q: vec2f, by: f32) -> f32 {
    let r = max(shape.radius - by, 0.0);
    let from_centre = max(vec2f(shape.radius) - q, vec2f(0.0));
    return clamp(r - length(from_centre) + 0.5, 0.0, 1.0);
}

fn in_corner(p: vec2f) -> bool {
    let q = inset(p);
    return q.x < shape.radius && q.y < shape.radius;
}

@fragment
fn fs_cut(@builtin(position) position: vec4f) -> @location(0) vec4f {
    if (!in_corner(position.xy)) {
        discard;
    }
    return vec4f(0.0, 0.0, 0.0, coverage(inset(position.xy), 2.0 * shape.band));
}

@fragment
fn fs_rings(@builtin(position) position: vec4f) -> @location(0) vec4f {
    if (!in_corner(position.xy)) {
        discard;
    }
    let q = inset(position.xy);
    let outline = coverage(q, 0.0);
    let ring = coverage(q, shape.band);
    let content = coverage(q, 2.0 * shape.band);
    return shape.outer * (outline - ring) + shape.inner * (ring - content);
}
