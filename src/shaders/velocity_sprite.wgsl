// The motion vectors' sprite stage (docs/RENDERING.md -> "Screen-space effects"
// -> "Motion vectors", `gpu/sprite_motion.zig`), after `velocity.wgsl`: the quads
// `sprites.wgsl` draws, each where it is and where it was. A sprite leaves no depth
// for `fs_velocity` to look for, so this looks at the picture on it: a pixel
// belongs to the last sprite that covers it by half or more.
//
// A sprite that shows another part of its picture than on the last frame has moved
// like the rest of it, but where the two parts differ, and where only the last one
// covered what is behind, the last frame shows nothing of what is here now, and the
// last digit of its motion says so (`as_kept`).

struct SpriteIn {
    @builtin(vertex_index) vertex_index: u32,
    @location(0) center: vec4<f32>,
    @location(1) right: vec4<f32>,
    @location(2) up: vec4<f32>,
    @location(3) uv_rect: vec4<f32>,
    @location(4) color: vec4<f32>,
    @location(5) center_before: vec4<f32>,
    @location(6) right_before: vec4<f32>,
    @location(7) up_before: vec4<f32>,
    // Nothing (0 by 0) when it was not there, or was another picture.
    @location(8) uv_rect_before: vec4<f32>,
};

struct SpriteOut {
    @builtin(position) clip_position: vec4<f32>,
    @location(0) now: vec3<f32>,
    @location(1) before: vec3<f32>,
    @location(2) uv: vec2<f32>,
    @location(3) alpha: f32,
    @location(4) uv_before: vec2<f32>,
    // 1 where it may show something else than on the last frame, 2 where it does
    // whatever that was.
    @location(5) turned: f32,
};


fn uv_at(corner: vec2<f32>, rect: vec4<f32>) -> vec2<f32> {
    return rect.xy + vec2<f32>(corner.x * 0.5 + 0.5, 0.5 - corner.y * 0.5) * rect.zw;
}

const QUAD = array<vec2<f32>, 4>(
    vec2<f32>(-1.0, -1.0),
    vec2<f32>(1.0, -1.0),
    vec2<f32>(-1.0, 1.0),
    vec2<f32>(1.0, 1.0),
);

// A corner of a quad in the world; one whose `center.w` is 1 faces the camera at
// `eye` (`vs_main` of `sprites.wgsl`).
fn corner_at(corner: vec2<f32>, center: vec4<f32>, right: vec3<f32>, up: vec3<f32>, eye: vec4<f32>) -> vec4<f32> {
    let to_eye = eye.xyz - center.xyz * eye.w;
    let to_camera = to_eye / max(length(to_eye), 0.0001);
    let steep = abs(to_camera.y) > 0.999;
    let side = normalize(cross(select(vec3<f32>(0.0, 1.0, 0.0), vec3<f32>(1.0, 0.0, 0.0), steep), to_camera));
    let faces = center.w > 0.5;
    let across = select(right, side * length(right), faces);
    let along = select(up, cross(to_camera, side) * length(up), faces);
    return vec4<f32>(center.xyz + corner.x * across + corner.y * along, 1.0);
}

@vertex
fn vs_velocity_sprite(in: SpriteIn) -> SpriteOut {
    let corner = QUAD[in.vertex_index];
    let placed = velocity_out(
        corner_at(corner, in.center, in.right.xyz, in.up.xyz, motion.eye),
        corner_at(corner, in.center_before, in.right_before.xyz, in.up_before.xyz, motion.eye_before),
    );
    var out: SpriteOut;
    out.clip_position = placed.clip_position;
    out.now = placed.now;
    out.before = placed.before;
    out.uv = uv_at(corner, in.uv_rect);
    out.uv_before = uv_at(corner, in.uv_rect_before);
    out.turned = select(select(0.0, 1.0, any(in.uv_rect != in.uv_rect_before)), 2.0, all(in.uv_rect_before.zw == vec2<f32>(0.0)));
    out.alpha = in.color.a;
    return out;
}

@group(1) @binding(0) var sprite_texture: texture_2d<f32>;
@group(1) @binding(1) var sprite_sampler: sampler;

@fragment
fn fs_velocity_sprite(in: SpriteOut) -> @location(0) vec2<f32> {
    let shows = textureSample(sprite_texture, sprite_sampler, in.uv);
    let showed = textureSample(sprite_texture, sprite_sampler, in.uv_before);
    let seen = textureLoad(scene_depth, vec2<i32>(in.clip_position.xy), 0);
    let covers = shows.a * in.alpha >= 0.5;
    let covered = in.turned > 0.5 && in.turned < 1.5 && showed.a * in.alpha >= 0.5;
    let differ = in.turned > 1.5 || (in.turned > 0.5 && any(abs(shows - showed) > vec4<f32>(0.1)));
    if ((!covers && !(covered && differ)) || in.clip_position.z >= seen) {
        discard;
    }
    return as_kept(motion_between(in.now, in.before), differ);
}
