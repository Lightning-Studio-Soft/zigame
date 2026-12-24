// What falls out of the sky, one frame of it (docs/RENDERING.md → "Rain, snow
// and sand"): the numbers `downfall.wgsl` places and lights the drops with and
// `downfall_draw.wgsl` draws them with. Mirrors `Params` in `gpu/downfall.zig`
// byte for byte.

struct FallLayer {
    // .xyz metres a second, .w metres along each side of the box around the
    // camera that these fill.
    // For a bolt the cloud it comes out of.
    velocity: vec4<f32>,
    // .xyz how far they have come, within one box; .w what they are.
    // For a bolt the ground it goes to.
    moved: vec4<f32>,
    // .x half as thick as one, in metres, .y the seconds of its way it shows,
    // .z how much of what is behind it hides, .w how many of them there are.
    shape: vec4<f32>,
    // .rgb their colour, .w how much light goes straight on through them.
    color: vec4<f32>,
    // .x the first of them in `drops`, .y how many places they have, .z
    // a bolt's own number, .w which of its kind's layers it is: its places come
    // from that.
    places: vec4<u32>,
};

const FALL_DROP: f32 = 0.0;
const FALL_FLAKE: f32 = 1.0;
const FALL_SPLASH: f32 = 2.0;
const FALL_VEIL: f32 = 3.0;
const FALL_BOLT: f32 = 4.0;

struct FallFrame {
    view_proj: mat4x4<f32>,
    // .xyz the camera, .w how much a pixel covers a metre away.
    eye: vec4<f32>,
    // .xyz the camera's own metres a second, .w 1 for an orthographic one, which
    // sees every drop from the same side and as large as it is.
    eye_velocity: vec4<f32>,
    // .xyz away from the ground, .w the angle flakes sway by.
    up: vec4<f32>,
    // The map from above: metres along its u, along its v and over its middle,
    // each `dot(axis.xyz, point) + axis.w`.
    map_u: vec4<f32>,
    map_v: vec4<f32>,
    map_up: vec4<f32>,
    // .x metres along a side, .y how high over its middle it begins, .z how
    // many metres down it sees, .w texels along a side.
    map: vec4<f32>,
    // .x whole lives of a splash so far, .y the part of the next.
    splash: vec4<f32>,
    // Drops over a whole picture that was drawn at another size: .xy the scene's
    // pixels to one of it, .zw how far the frame's jitter moved the scene, in its
    // pixels.
    drawn: vec4<f32>,
    // .x layers, .y drops in all of them.
    count: vec4<u32>,
    layers: array<FallLayer, 10>,
};

/// The way the camera looks at `point`.
fn fall_ray(point: vec3<f32>) -> vec3<f32> {
    if (fall.eye_velocity.w > 0.5) {
        return normalize(vec3<f32>(fall.view_proj[0].z, fall.view_proj[1].z, fall.view_proj[2].z));
    }
    return normalize(point - fall.eye.xyz);
}

/// One drop where it is: nothing of it shows with .w of `light` at 0.
struct FallDrop {
    // .xyz its middle, .w half as thick as it is.
    place: vec4<f32>,
    // .xyz from its middle to its front, .w what it is and how old, in one.
    reach: vec4<f32>,
    // .rgb the light it sends, .w how much it hides.
    light: vec4<f32>,
};
