// The fragment stages of the views of what a picture costs
// (docs/RENDERING.md -> "Views of what a picture costs"; gpu/frame_views.zig):
// each answers the view's question with a number. They run behind the frame's
// own vertex stages (a mesh, a skinned one, a crowd's, a sprite, a particle),
// so each reads no more of what those hand over than it needs.
//
// .x is the number. .y is how bright the surface is, from its own shape, so
// that a person sees what they are looking at. .w is above 0 where anything
// was drawn.
//
// `scene_uniforms.wgsl` is prepended, or the crowd's own stages, which have it.

// The base colour picture of whatever is drawn: a material's, a sprite's.
@group(1) @binding(0) var view_picture: texture_2d<f32>;
@group(1) @binding(1) var view_sampler: sampler;

// What every mesh's vertex stage hands over (`vertex_io.wgsl`), as far as a
// view reads it.
struct ViewSurface {
    @builtin(position) clip_position: vec4<f32>,
    @location(0) world_position: vec3<f32>,
    @location(2) uv: vec4<f32>,
    @location(3) material: vec4<f32>,
    @location(7) unlit: f32,
    @location(8) alpha_cutoff: f32,
    @location(11) @interpolate(flat) fade: f32,
};

struct ViewSprite {
    @location(0) uv: vec2<f32>,
};

// How bright a surface is: the more it faces the camera, the brighter. Flat
// over each triangle, so a detail level shows in the picture too.
fn view_shape(world_position: vec3<f32>) -> f32 {
    let normal = normalize(cross(dpdx(world_position), dpdy(world_position)));
    return abs(dot(normal, normalize(scene.camera_pos - world_position)));
}

// The pixels an alpha test or a fade leaves out.
fn view_hole(in: ViewSurface) -> bool {
    let alpha = textureSample(view_picture, view_sampler, in.uv.xy).a * in.material.w;
    return (in.alpha_cutoff > 0.0 && alpha < in.alpha_cutoff) || faded_out(in.fade, in.clip_position.xy);
}

// --- One number for the whole draw: the pass's blend constant is it. ---

@fragment
fn fs_number(in: ViewSurface) -> @location(0) vec4<f32> {
    let shape = view_shape(in.world_position);
    if (view_hole(in)) {
        discard;
    }
    return vec4<f32>(1.0, shape, 0.0, 1.0);
}

// --- How often: every fragment adds one. ---

@fragment
fn fs_count() -> @location(0) vec4<f32> {
    return vec4<f32>(1.0, 0.0, 0.0, 1.0);
}

// What has holes, in two halves: the pixels it covers hide what is behind
// them, the ones it leaves out were shaded all the same and hide nothing.
@fragment
fn fs_count_solid(in: ViewSurface) -> @location(0) vec4<f32> {
    if (view_hole(in)) {
        discard;
    }
    return vec4<f32>(1.0, 0.0, 0.0, 1.0);
}

@fragment
fn fs_count_holes(in: ViewSurface) -> @location(0) vec4<f32> {
    if (!view_hole(in)) {
        discard;
    }
    return vec4<f32>(1.0, 0.0, 0.0, 1.0);
}

// --- How many lights reach a place. ---

fn view_lights_at(place: vec3<f32>) -> f32 {
    var count = 0.0;
    for (var index: u32 = 0u; index < scene.light_count; index = index + 1u) {
        let light = lights[index];
        if (light.color_intensity.w <= 0.0) {
            continue;
        }
        let kind = u32(light.direction_kind.w + 0.5);
        if (kind != 0u) {
            let to_light = light.position_range.xyz - place;
            let away = length(to_light);
            if (light.position_range.w > 0.0 && away >= light.position_range.w) {
                continue;
            }
            if (kind == 2u && dot(normalize(light.direction_kind.xyz), -to_light / max(away, 0.0001)) <= light.params.y) {
                continue;
            }
        }
        count = count + 1.0;
    }
    return count;
}

@fragment
fn fs_lights(in: ViewSurface) -> @location(0) vec4<f32> {
    let shape = view_shape(in.world_position);
    if (view_hole(in)) {
        discard;
    }
    // What is unlit has its colour whatever shines on it.
    return vec4<f32>(select(view_lights_at(in.world_position), 0.0, in.unlit > 0.5), shape, 0.0, 1.0);
}

// --- How many texels lie under a pixel, along one side. ---

// Of the picture as it is on the graphics card: where only its smaller levels
// are there, those are what the surface is drawn with.

// The side of the square with the area of the pixel's footprint, where the
// layout changes by `dx` and `dy` across it: a floor seen at a low angle has
// many texels one way and few the other.
fn view_texels(dx: vec2<f32>, dy: vec2<f32>) -> f32 {
    let size = vec2<f32>(textureDimensions(view_picture));
    let across = dx * size;
    let down = dy * size;
    // One texel is a colour and no picture.
    if (size.x * size.y <= 1.0) {
        return 0.0;
    }
    return max(sqrt(abs(across.x * down.y - across.y * down.x)), 0.002);
}

@fragment
fn fs_texels(in: ViewSurface) -> @location(0) vec4<f32> {
    let shape = view_shape(in.world_position);
    let texels = view_texels(dpdx(in.uv.xy), dpdy(in.uv.xy));
    if (view_hole(in)) {
        discard;
    }
    return vec4<f32>(texels, shape, 0.0, 1.0);
}

@fragment
fn fs_sprite_texels(in: ViewSprite) -> @location(0) vec4<f32> {
    let texels = view_texels(dpdx(in.uv), dpdy(in.uv));
    if (textureSample(view_picture, view_sampler, in.uv).a <= 0.0) {
        discard;
    }
    return vec4<f32>(texels, 1.0, 0.0, 1.0);
}
