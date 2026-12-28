// The renderer supplies clustered direct light, the sky, shadows and air.
// The strand functions return linear radiance for both output paths.
fn fur_level(v: FurIn, cut: f32) -> f32 { return fur_height(v, cut); }

fn fur_radiance(s: Shell) -> vec3<f32> {
    let hair = fur_sample(s,s.sample_info.y);
    if (faded_out(s.controls.y,s.clip.xy)) { discard; }
    let dye = textureSampleLevel(fur_color,fur_sampler,s.uv,0.0).rgb;
    let normal = normalize(s.normal);
    let tangent = normalize(s.tangent);
    // Every lit surface asks for the sun once, before its lights. A hair that is not there has asked nothing by now.
    sun_normal_see(s.normal,s.world);
    sun_see(s.normal,s.world,s.clip.xy,SHADOW_TENT_PBR,s.controls.x>0.5);
    let eye = normalize(scene.camera_pos-s.world);
    var ambient = vec3<f32>(scene.ambient);
    if (env_active()) {
        ambient = sh_irradiance(strand_normal(hair,normal,tangent)) * env.lighting.y;
    }
    let color = strand_color(hair,dye,s.root,s.tip);
    var total = strand_ambient(hair,color,ambient,normal,eye);
    let cluster = cluster_offsets[get_cluster_index(s.clip)];
    for (var index=0u; index<cluster.count; index++) {
        let id = cluster_light_indices[cluster.offset+index];
        let light = lights[id];
        let dir = light_direction(light,s.world);
        let shadow = light_shadow(light,id,s.world,normal,s.controls.x>0.5);
        total += light_radiance(light,s.world) * strand_light(hair,color,normal,tangent,eye,dir,shadow,s.comb.w);
    }
    return air_over(mix(total,env.fog_color.rgb,fog_factor(s.world)),s.world);
}

@fragment fn fs_fur(s: Shell) -> @location(0) vec4<f32> {
    return vec4<f32>(pow(saturate(aces_filmic(fur_radiance(s))),vec3<f32>(1.0/2.2)),1.0);
}

@fragment fn fs_fur_hdr(s: Shell) -> @location(0) vec4<f32> {
    return vec4<f32>(fur_radiance(s),1.0);
}

fn fur_clip(world: vec3<f32>) -> vec4<f32> {
    return scene.view_proj * vec4<f32>(world,1.0);
}
