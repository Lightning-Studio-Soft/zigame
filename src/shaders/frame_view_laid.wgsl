// The view of how fine a picture is, on a surface whose maps do not lie where
// its mesh's UVs say (`surface_layout.wgsl`): in metres, or larger far off.
//
// After `surface_layout.wgsl` and `frame_views.wgsl`.

// What a mesh's vertex stage hands over, as far as this reads it.
struct ViewLaid {
    @builtin(position) clip_position: vec4<f32>,
    @location(0) world_position: vec3<f32>,
    @location(1) world_normal: vec3<f32>,
    @location(2) uv: vec4<f32>,
    @location(3) material: vec4<f32>,
    @location(8) alpha_cutoff: f32,
    @location(9) style: f32,
    @location(11) @interpolate(flat) fade: f32,
};

@fragment
fn fs_laid_texels(in: ViewLaid) -> @location(0) vec4<f32> {
    let shape = view_shape(in.world_position);
    let dp_dx = dpdx(in.world_position);
    let dp_dy = dpdy(in.world_position);
    let id = u32(in.style + 0.5);
    let normal = normalize(in.world_normal);
    var uv = in.uv.xy;
    var dx = dpdx(in.uv.xy);
    var dy = dpdy(in.uv.xy);
    var lay = lay_of(normal, dp_dx, dp_dy, dx, dy);
    if (SURFACE_WORLD) {
        // Of the three sides, the one it faces most squarely.
        let point = vec4<f32>(in.world_position, 1.0);
        let at = vec3<f32>(dot(surfaces[id].place_x, point), dot(surfaces[id].place_y, point), dot(surfaces[id].place_z, point));
        let facing = vec3<f32>(dot(surfaces[id].place_x.xyz, normal), dot(surfaces[id].place_y.xyz, normal), dot(surfaces[id].place_z.xyz, normal));
        let square = abs(facing);
        let axis = select(select(2u, 1u, square.y >= square.z), 0u, square.x >= max(square.y, square.z));
        let side = side_at(axis, at, facing, id);
        lay = side.lay;
        uv = side.uv;
        dx = uv_along(lay, dp_dx);
        dy = uv_along(lay, dp_dy);
    }
    if (SURFACE_FAR) {
        // Between two sizes, the one there is more of.
        let sizes = grain_of(in.world_position, lay, surfaces[id].range.z);
        let often = select(sizes.x, sizes.y, sizes.z > 0.5);
        uv = uv * often;
        dx = dx * often;
        dy = dy * often;
    }
    let texels = view_texels(dx, dy);
    let alpha = textureSampleGrad(view_picture, view_sampler, uv, dx, dy).a * in.material.w;
    if ((in.alpha_cutoff > 0.0 && alpha < in.alpha_cutoff) || faded_out(in.fade, in.clip_position.xy)) {
        discard;
    }
    return vec4<f32>(texels, shape, 0.0, 1.0);
}
