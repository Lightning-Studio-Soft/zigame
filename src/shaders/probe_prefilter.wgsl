// Reflection probes (docs/RENDERING.md → "Reflection probes"): one mip of a
// probe's prefiltered panorama, filtered on the GPU from the six faces the
// probe captured.
//
// The panorama has the exact layout of the sky's (`environment/ibl.zig`):
// equirectangular, -Z at the centre, +Y at the top, mip i = the lobe of
// roughness i / 5 — so `pbr.wgsl` samples a probe with the very function it
// samples the sky with (`env_specular_sample`), unchanged. Each texel's
// direction is taken back into the WORLD through the scene's HDRI turn
// (`capture.rotation`, the inverse of `env_panorama_direction`), so the
// lookup that turns a world reflection vector into the sky's panorama lands
// on the probe's texel for that world direction.
//
// The faces hold the display-referred LDR picture every render writes
// (tone-mapped ACES, gamma 2.2); `decode` inverts both to get linear
// radiance back. Brighter than the curve can say is lost (a light seen in a
// probe reflects at most `max_radiance`).

struct Capture {
    // .x cos, .y sin of the scene's HDRI yaw (1, 0 without one); .z how much of the capture the panorama has, for one that
    // goes over from `before`; .w unused.
    rotation: vec4<f32>,
};

struct Level {
    // .x roughness (0 at mip 0), .y samples, .z the mip, .w unused.
    params: vec4<f32>,
};

@group(0) @binding(0) var probe_cube: texture_cube<f32>;
@group(0) @binding(1) var probe_sampler: sampler;
@group(0) @binding(2) var<uniform> capture: Capture;
@group(0) @binding(3) var before: texture_2d<f32>;
@group(1) @binding(0) var<uniform> level: Level;

struct PrefilterOut {
    @builtin(position) clip_position: vec4<f32>,
    @location(0) uv: vec2<f32>,
};

const PI: f32 = 3.14159265359;
const max_radiance: f32 = 64.0;

@vertex
fn vs_main(@builtin(vertex_index) vertex_index: u32) -> PrefilterOut {
    // One triangle covering the target: uv (0,0) at the top-left.
    let corner = vec2<f32>(f32((vertex_index << 1u) & 2u), f32(vertex_index & 2u));
    var out: PrefilterOut;
    out.clip_position = vec4<f32>(corner * 2.0 - 1.0, 0.0, 1.0);
    out.uv = vec2<f32>(corner.x, 1.0 - corner.y);
    return out;
}

/// `sky.zig`'s `directionOfUv`: the panorama direction of a texel.
fn direction_of_uv(uv: vec2<f32>) -> vec3<f32> {
    let theta = uv.y * PI;
    let phi = (uv.x - 0.5) * 2.0 * PI;
    let sin_theta = sin(theta);
    return vec3<f32>(sin_theta * sin(phi), cos(theta), -sin_theta * cos(phi));
}

/// The world direction a panorama direction stands for: the inverse of
/// `environment.wgsl`'s `env_panorama_direction`.
fn world_of_panorama(direction: vec3<f32>) -> vec3<f32> {
    let cos_yaw = capture.rotation.x;
    let sin_yaw = capture.rotation.y;
    return vec3<f32>(
        cos_yaw * direction.x + sin_yaw * direction.z,
        direction.y,
        -sin_yaw * direction.x + cos_yaw * direction.z,
    );
}

/// `forward_pipeline.inverseAces`: the smallest x with aces_filmic(x) = t.
fn inverse_aces(t: f32) -> f32 {
    let wanted = clamp(t, 0.0, 0.9999);
    let quad_a = 2.43 * wanted - 2.51;
    let quad_b = 0.59 * wanted - 0.03;
    let quad_c = 0.14 * wanted;
    let discriminant = max(quad_b * quad_b - 4.0 * quad_a * quad_c, 0.0);
    let root_one = (-quad_b + sqrt(discriminant)) / (2.0 * quad_a);
    let root_two = (-quad_b - sqrt(discriminant)) / (2.0 * quad_a);
    let low = min(root_one, root_two);
    let high = max(root_one, root_two);
    return select(max(high, 0.0), low, low >= 0.0);
}

/// Linear radiance from a captured, display-referred texel.
fn decode(texel: vec3<f32>) -> vec3<f32> {
    let tone_mapped = pow(clamp(texel, vec3<f32>(0.0), vec3<f32>(1.0)), vec3<f32>(2.2));
    return min(vec3<f32>(inverse_aces(tone_mapped.r), inverse_aces(tone_mapped.g), inverse_aces(tone_mapped.b)), vec3<f32>(max_radiance));
}

fn hammersley(index: u32, count: u32) -> vec2<f32> {
    return vec2<f32>(f32(index) / f32(count), f32(reverseBits(index)) * (1.0 / 4294967296.0));
}

/// Half a texel inside the edge of a face, so a filtered read never blends in
/// the neighbour: turned over, the two faces do not meet there.
fn inside_face(value: f32, major: f32) -> f32 {
    let limit = abs(major) * (1.0 - 1.0 / f32(textureDimensions(probe_cube).x));
    return clamp(value, -limit, limit);
}

/// What the probe saw in world direction `direction`. The faces were drawn
/// with a framebuffer's row 0 at the top and a GL cube map's up vectors, so
/// each is stored upside down (`shadow_system.buildPointLightMatrices` flips
/// its projection for the same table; a lit picture cannot, its triangles
/// would turn their backs): read it turned over.
fn captured(direction: vec3<f32>) -> vec3<f32> {
    let size = abs(direction);
    var at = direction;
    if (size.y >= size.x && size.y >= size.z) {
        at = vec3<f32>(inside_face(direction.x, direction.y), direction.y, inside_face(-direction.z, direction.y));
    } else if (size.x >= size.z) {
        at = vec3<f32>(direction.x, inside_face(-direction.y, direction.x), inside_face(direction.z, direction.x));
    } else {
        at = vec3<f32>(inside_face(direction.x, direction.z), inside_face(-direction.y, direction.z), direction.z);
    }
    return decode(textureSampleLevel(probe_cube, probe_sampler, at, 0.0).rgb);
}

/// `ibl.zig`'s `importanceSampleGgx` (perceptual roughness, alpha = r²),
/// taken into the frame around `normal`.
fn sample_ggx(point: vec2<f32>, normal: vec3<f32>, roughness: f32) -> vec3<f32> {
    let alpha = roughness * roughness;
    let phi = 2.0 * PI * point.x;
    let cos_theta = sqrt((1.0 - point.y) / (1.0 + (alpha * alpha - 1.0) * point.y));
    let sin_theta = sqrt(max(0.0, 1.0 - cos_theta * cos_theta));
    let half_tangent = vec3<f32>(sin_theta * cos(phi), sin_theta * sin(phi), cos_theta);
    var up = vec3<f32>(1.0, 0.0, 0.0);
    if (abs(normal.z) < 0.999) {
        up = vec3<f32>(0.0, 0.0, 1.0);
    }
    let tangent = normalize(cross(up, normal));
    let bitangent = cross(normal, tangent);
    return normalize(tangent * half_tangent.x + bitangent * half_tangent.y + normal * half_tangent.z);
}

// `probe_seen` and `probe_comes` in light_probes.wgsl: about how bright light is on the screen, and evenly from one to the other.
const SEEN_ROOT: f32 = 0.8;
const SEEN_HALF: f32 = 0.25;
fn seen(light: vec3<f32>) -> vec3<f32> {
    let root = pow(max(light, vec3<f32>(0.0)), vec3<f32>(SEEN_ROOT));
    return root / (root + SEEN_HALF);
}

@fragment
fn fs_main(in: PrefilterOut) -> @location(0) vec4<f32> {
    let found = filtered(in);
    if (capture.rotation.z >= 1.0) {
        return vec4<f32>(found, 1.0);
    }
    let was = textureLoad(before, vec2<i32>(in.clip_position.xy), i32(level.params.z)).rgb;
    let between = mix(seen(was), seen(found), capture.rotation.z);
    return vec4<f32>(pow(SEEN_HALF * between / (1.0 - between), vec3<f32>(1.0 / SEEN_ROOT)), 1.0);
}

fn filtered(in: PrefilterOut) -> vec3<f32> {
    let normal = world_of_panorama(direction_of_uv(in.uv));
    let roughness = level.params.x;
    if (roughness <= 0.0) {
        return captured(normal);
    }
    // The lobe around `normal`, with V = N (the split sum's assumption, as
    // the sky's chain makes it).
    let count = u32(level.params.y);
    var total = vec3<f32>(0.0);
    var weight = 0.0;
    for (var index: u32 = 0u; index < count; index = index + 1u) {
        let half_vector = sample_ggx(hammersley(index, count), normal, roughness);
        let light = 2.0 * dot(normal, half_vector) * half_vector - normal;
        let n_dot_l = dot(normal, light);
        if (n_dot_l > 0.0) {
            total += captured(light) * n_dot_l;
            weight += n_dot_l;
        }
    }
    if (weight <= 0.0) {
        return captured(normal);
    }
    return total / weight;
}
