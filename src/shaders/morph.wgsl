// The points of a mesh moved by the shapes it wears (`gpu/morph_pass.zig`,
// docs/RENDERING.md → "Animation" → "Morph targets"). Each vertex goes through
// the shapes that move it in the order of their numbers, as
// `animation.morph.apply` adds them up on the processor.

// Numbers of one vertex: position, normal, UV (`scene/mesh/mesh.zig`).
const vertex_stride = 8u;

struct Worn {
    vertices: u32,
    // Numbers of one move: 6 with the normal's turn, 3 without.
    stride: u32,
    // A shape that turns normals is worn.
    turns: u32,
    reserved: u32,
    weights: array<f32>,
}

@group(0) @binding(0) var<storage, read> rest: array<f32>;
@group(0) @binding(1) var<storage, read> first: array<u32>;
@group(0) @binding(2) var<storage, read> shapes: array<u32>;
@group(0) @binding(3) var<storage, read> moves: array<f32>;
@group(0) @binding(4) var<storage, read> worn: Worn;
@group(0) @binding(5) var<storage, read_write> shown: array<f32>;

@compute @workgroup_size(64)
fn cs_wear(@builtin(global_invocation_id) id: vec3u) {
    let vertex = id.x;
    if (vertex >= worn.vertices) {
        return;
    }
    let at = vertex * vertex_stride;
    var position = vec3f(rest[at], rest[at + 1u], rest[at + 2u]);
    var normal = vec3f(rest[at + 3u], rest[at + 4u], rest[at + 5u]);
    let end = first[vertex + 1u];
    for (var index = first[vertex]; index < end; index++) {
        let shape = (shapes[index >> 1u] >> ((index & 1u) * 16u)) & 0xffffu;
        let weight = worn.weights[shape];
        if (weight == 0.0) {
            continue;
        }
        let begin = index * worn.stride;
        position += weight * vec3f(moves[begin], moves[begin + 1u], moves[begin + 2u]);
        if (worn.stride == 6u) {
            normal += weight * vec3f(moves[begin + 3u], moves[begin + 4u], moves[begin + 5u]);
        }
    }
    if (worn.turns != 0u) {
        let size = length(normal);
        if (size > 1e-9) {
            normal /= size;
        }
    }
    shown[at] = position.x;
    shown[at + 1u] = position.y;
    shown[at + 2u] = position.z;
    shown[at + 3u] = normal.x;
    shown[at + 4u] = normal.y;
    shown[at + 5u] = normal.z;
    shown[at + 6u] = rest[at + 6u];
    shown[at + 7u] = rest[at + 7u];
}
