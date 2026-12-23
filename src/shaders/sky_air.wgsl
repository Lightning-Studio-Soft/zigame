// The sky behind the air (docs/RENDERING.md → "Air that light shines
// through"): `sky.wgsl`'s pass for a frame with air. The air's atlas stands
// where the scene's shaders otherwise find an HDRI, so the panorama comes in a
// group of this pass's own. Concatenated after `sky.wgsl`.

@group(1) @binding(0) var sky_panorama: texture_2d<f32>;

fn sky_behind(direction: vec3<f32>, blur: f32) -> vec3<f32> {
    if (env.sky_zenith.w > 1.5 && env.sky_zenith.w < 2.5) {
        let uv = equirect_uv(env_panorama_direction(direction));
        return textureSampleLevel(sky_panorama, env_sampler, uv, 0.0).rgb * env.rotation.z;
    }
    if (sky_full()) {
        // A pixel's width, for discs and stars with smooth edges.
        return sky_whole(direction, blur) * env.rotation.z;
    }
    return sky_radiance(direction);
}

fn sky_through_air(ndc: vec2<f32>) -> vec3<f32> {
    // From the camera: where it is stays out of the matrix.
    let near = env.inv_view_proj * vec4<f32>(ndc, 0.0, 1.0);
    let direction = sky_direction(ndc);
    let behind = sky_behind(direction, max(length(dpdx(direction)), length(dpdy(direction))));
    if (env.air_grid.x < 0.5) {
        return env_haze_over(behind, direction, 1.0);
    }
    let fog = air_at(scene.camera_pos + near.xyz / near.w + direction * env.air_medium.w);
    return behind * fog.through + fog.light;
}

@fragment
fn fs_sky_air(in: SkyOut) -> @location(0) vec4<f32> {
    let color = aces_filmic(sky_through_air(in.ndc));
    return vec4<f32>(air_smooth(pow(saturate(color), vec3<f32>(1.0 / 2.2)), in.clip_position), 1.0);
}

@fragment
fn fs_sky_air_hdr(in: SkyOut) -> @location(0) vec4<f32> {
    return vec4<f32>(sky_through_air(in.ndc), 1.0);
}
