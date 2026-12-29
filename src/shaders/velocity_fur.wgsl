// Share the shell geometry, even through wind or a changed skin pose.
// Only fragments matching the visible depth write a motion vector.
@group(3) @binding(0) var<storage, read> previous_fur_joints: array<mat4x4<f32>>;
fn fur_clip(world: vec3<f32>) -> vec4<f32> { return motion.raster * vec4<f32>(world,1.0); }
fn fur_level(v: FurIn, low: f32, reach: f32) -> f32 { return fur_height(v, low, reach); }

struct FurMotion {
    @location(0) position: vec3<f32>,
    @location(1) old_position: vec3<f32>,
    @location(2) x: vec4<f32>,
    @location(3) y: vec4<f32>,
    @location(4) z: vec4<f32>,
    @location(5) length_height: vec4<f32>,
    @location(6) old_x: vec4<f32>,
    @location(7) old_y: vec4<f32>,
    @location(8) old_z: vec4<f32>,
    @location(9) comb: vec4<f32>,
    @location(10) wind: vec4<f32>,
    @location(13) normal: vec3<f32>,
    @location(14) taps: vec4<u32>,
    @location(15) uv: vec2<f32>,
};

fn fur_model(x: vec4<f32>, y: vec4<f32>, z: vec4<f32>) -> mat4x4<f32> {
    return transpose(mat4x4<f32>(x,y,z,vec4<f32>(0.0,0.0,0.0,1.0)));
}

fn fur_motion(v: FurMotion, now: mat4x4<f32>, old: mat4x4<f32>) -> VelocityOut {
    var input: FurIn;
    input.normal = v.normal;
    input.uv = v.uv;
    input.taps = v.taps;
    input.size.x = v.length_height.x;
    input.controls.w = v.length_height.y;
    input.controls.z = v.length_height.z;
    input.comb = v.comb;
    input.position = v.position;
    input.wind = vec4<f32>(v.wind.xyz,motion.clocks.x);
    let here = shell_vertex(input,now).world;
    input.position = v.old_position;
    input.wind.w = motion.clocks.y;
    let there = shell_vertex(input,old).world;
    return velocity_out(vec4<f32>(here,1.0),vec4<f32>(there,1.0));
}

@fragment fn fs_fur_velocity(in: VelocityOut) -> @location(0) vec2<f32> {
    return tag_fur(visible_velocity(in));
}

@vertex fn vs_fur_motion(v: FurMotion) -> VelocityOut {
    return fur_motion(v,fur_model(v.x,v.y,v.z),fur_model(v.old_x,v.old_y,v.old_z));
}

@vertex fn vs_skin_fur_motion(v: FurMotion, @location(11) j: vec4<u32>, @location(12) w: vec4<f32>) -> VelocityOut {
    let skin = fur_joints[j.x]*w.x + fur_joints[j.y]*w.y + fur_joints[j.z]*w.z + fur_joints[j.w]*w.w;
    let old = previous_fur_joints[j.x]*w.x + previous_fur_joints[j.y]*w.y
            + previous_fur_joints[j.z]*w.z + previous_fur_joints[j.w]*w.w;
    return fur_motion(v,fur_model(v.x,v.y,v.z)*skin,fur_model(v.old_x,v.old_y,v.old_z)*old);
}
