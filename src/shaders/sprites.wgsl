// Sprite / tilemap quads (docs/RENDERING.md → "Sprites and tilemaps").
//
// Fully procedural quad geometry, same pattern as `particles.wgsl`: there is
// no mesh vertex buffer, only the per-instance `SpriteIn` (one entry per
// sprite or tile), and the four corners come from `@builtin(vertex_index)`
// against a 4-vertex triangle strip. Group 0 is the same `scene_uniforms.wgsl`
// bind group the forward pipeline uploads every frame (only `view_proj` and
// `camera_pos` are read); group 1 reuses the forward pipeline's material
// layout (`gpu/forward_pipeline.zig`'s `material_bind_group_layout`), so a
// sprite's texture goes through the exact same `AssetCache.materialGroup`
// memoization a `MeshRenderer` or particle emitter's does — only binding 0
// (the texture) and binding 1 (the sampler, `linear` or `nearest` per
// `Sprite.filter`/`Tilemap.filter`) are ever read here.
//
// Unlike a particle, a sprite quad is NOT always camera-facing: `center.w`
// selects per-instance between the entity's own `right`/`up` basis (already
// computed on the CPU from its `Transform`, the 2D default) and a
// camera-facing basis computed here (`Sprite.billboard = true`), reusing only
// the LENGTH of the supplied `right`/`up` as the half-extent.

struct SpriteIn {
    @builtin(vertex_index) vertex_index: u32,
    @location(0) center: vec4<f32>,
    @location(1) right: vec4<f32>,
    @location(2) up: vec4<f32>,
    @location(3) uv_rect: vec4<f32>,
    @location(4) color: vec4<f32>,
};

struct VertexOut {
    @builtin(position) clip_position: vec4<f32>,
    @location(0) uv: vec2<f32>,
    @location(1) color: vec4<f32>,
    // Where the quad corner is, for the fog (`environment.wgsl`) and the 2D lights.
    @location(2) world_position: vec3<f32>,
    // The picture's frame in the world, for a normal map (docs/RENDERING.md →
    // "2D lighting"): its +x, its up (green) and the quad's facing.
    @location(3) tangent: vec3<f32>,
    @location(4) bitangent: vec3<f32>,
    @location(5) normal: vec3<f32>,
    // .x 1 = ignores the 2D lights, .y the normal map's strength (0: none).
    @location(6) @interpolate(flat) lighting: vec2<f32>,
};

// ─── 2D lights (group 2; docs/RENDERING.md → "2D lighting") ────────────────
// Mirrors `gpu/sprite_pipeline.zig`'s `Lights2D` byte for byte (800 bytes).
// ALL ZERO means the scene has no `Light2D`: every sprite then draws exactly
// as it did before 2D lighting existed.

const MAX_LIGHTS_2D: u32 = 16u;

struct Light2D {
    // .xyz world position, .w radius (m).
    position_radius: vec4<f32>,
    // .rgb linear colour, .w intensity.
    color_intensity: vec4<f32>,
    // .x falloff exponent, .y height above the sprite plane (m).
    params: vec4<f32>,
};

struct Lights2D {
    // .x 1 when the scene has any Light2D, .y the point lights that follow.
    header: vec4<f32>,
    // .rgb every ambient light summed.
    ambient: vec4<f32>,
    lights: array<Light2D, 16>,
};

@group(2) @binding(0) var<uniform> lights_2d: Lights2D;

/// The light falling on a sprite pixel at `world_position`: the ambient sum
/// plus every point light's pool, each `saturate(1 - d / radius)` raised to
/// its falloff. With a normal map (`relief`) each point light also counts by
/// how squarely the bent `surface_normal` faces it — the light lifted
/// `height` metres off the sprite's plane; a flat sprite takes the pool alone.
fn light_2d(world_position: vec3<f32>, surface_normal: vec3<f32>, plane_normal: vec3<f32>, relief: bool) -> vec3<f32> {
    var total = lights_2d.ambient.rgb;
    let count = min(u32(lights_2d.header.y), MAX_LIGHTS_2D);
    for (var index: u32 = 0u; index < count; index = index + 1u) {
        let light = lights_2d.lights[index];
        let to_light = light.position_radius.xyz - world_position;
        let reach = saturate(1.0 - length(to_light) / max(light.position_radius.w, 0.0001));
        let pool = pow(reach, max(light.params.x, 0.1));
        var facing = 1.0;
        if (relief) {
            let direction = normalize(to_light + plane_normal * light.params.y);
            facing = max(dot(surface_normal, direction), 0.0);
        }
        total += light.color_intensity.rgb * light.color_intensity.w * pool * facing;
    }
    return total;
}

/// `rgba` as the 2D lights leave it: untouched in a scene without a
/// `Light2D` (the uniform's header is 0 — the old picture, bit for bit) and
/// for a sprite that opted out; lit otherwise.
fn apply_lights_2d(in: VertexOut, rgba: vec4<f32>, normal_texel: vec4<f32>) -> vec4<f32> {
    if (lights_2d.header.x < 0.5 || in.lighting.x > 0.5) {
        return rgba;
    }
    let strength = in.lighting.y;
    let tangent_normal = normal_texel.xyz * 2.0 - 1.0;
    let plane_normal = normalize(in.normal);
    let bent = normalize(
        normalize(in.tangent) * (tangent_normal.x * strength) +
            normalize(in.bitangent) * (tangent_normal.y * strength) +
            plane_normal * tangent_normal.z,
    );
    return vec4<f32>(rgba.rgb * light_2d(in.world_position, bent, plane_normal, strength > 0.0), rgba.a);
}

// Quad corners in [-1, 1] local space, one per triangle-strip vertex.
const CORNERS = array<vec2<f32>, 4>(
    vec2<f32>(-1.0, -1.0),
    vec2<f32>(1.0, -1.0),
    vec2<f32>(-1.0, 1.0),
    vec2<f32>(1.0, 1.0),
);

@vertex
fn vs_main(in: SpriteIn) -> VertexOut {
    let corner = CORNERS[in.vertex_index];

    var right: vec3<f32>;
    var up: vec3<f32>;
    if (in.center.w > 0.5) {
        // Billboard: camera-facing, same construction as particles.wgsl —
        // only the magnitude of the supplied basis carries through.
        let to_camera_full = scene.camera_pos - in.center.xyz;
        let dist = max(length(to_camera_full), 0.0001);
        let to_camera = select(to_camera_full / dist, scene_to_eye(in.center.xyz), scene.orthographic == 1u);
        var reference = vec3<f32>(0.0, 1.0, 0.0);
        if (abs(dot(to_camera, reference)) > 0.999) {
            reference = vec3<f32>(1.0, 0.0, 0.0);
        }
        let cam_right = normalize(cross(reference, to_camera));
        let cam_up = cross(to_camera, cam_right);
        right = cam_right * length(in.right.xyz);
        up = cam_up * length(in.up.xyz);
    } else {
        right = in.right.xyz;
        up = in.up.xyz;
    }

    let world_position = in.center.xyz + corner.x * right + corner.y * up;

    var out: VertexOut;
    out.clip_position = scene.view_proj * vec4<f32>(world_position, 1.0);
    // corner.y = +1 is the quad's local "up" (top); the texture's v = 0 row is
    // its own top (how a PNG's rows are stored), so v must run opposite to
    // corner.y — this is the engine's fixed convention, independent of any
    // per-sprite flip baked into `uv_rect` by the CPU collector.
    let uv01 = vec2<f32>(corner.x * 0.5 + 0.5, 0.5 - corner.y * 0.5);
    out.uv = in.uv_rect.xy + uv01 * in.uv_rect.zw;
    out.color = in.color;
    out.world_position = world_position;
    // The picture's +x and up in the world: a flipped sheet (a negative UV
    // scale) mirrors them, so a normal map flips with the art.
    out.tangent = right * select(1.0, -1.0, in.uv_rect.z < 0.0);
    out.bitangent = up * select(1.0, -1.0, in.uv_rect.w < 0.0);
    out.normal = cross(right, up);
    out.lighting = vec2<f32>(in.right.w, in.up.w);
    return out;
}

@group(1) @binding(0) var sprite_texture: texture_2d<f32>;
@group(1) @binding(1) var sprite_sampler: sampler;
// The material layout's normal-map slot: the sprite's `SpriteLighting`
// normal map, or the flat 1x1 fallback every other material binds.
@group(1) @binding(3) var sprite_normal: texture_2d<f32>;

@fragment
fn fs_main(in: VertexOut) -> @location(0) vec4<f32> {
    // Base-colour convention: sRGB on upload (sample comes back linear), the
    // component's own colour factor multiplies it in linear space, then one
    // gamma encode at the end — the same "unlit" convention `pbr.wgsl` and
    // `particles.wgsl` already use, so a sprite composites correctly against
    // the already gamma-encoded pixels the opaque pass left behind.
    let sampled = textureSampleBias(sprite_texture, sprite_sampler, in.uv, scene.mip_bias);
    // Read in uniform control flow, before any branch (WGSL's rule; Tint
    // refuses the module otherwise), whether or not a light uses it.
    let normal_texel = textureSampleBias(sprite_normal, sprite_sampler, in.uv, scene.mip_bias);
    let rgba = apply_lights_2d(in, in.color * sampled, normal_texel);
    // Fog (docs/RENDERING.md → "Environment"): 0 without an Environment. A
    // sprite is not tone-mapped, so it fades toward the fog colour AS a lit
    // surface in full fog shows it.
    var rgb = rgba.rgb;
    let fog = fog_factor(in.world_position);
    if (fog > 0.0) {
        rgb = mix(rgb, aces_filmic(env.fog_color.rgb), fog);
    }
    rgb = air_over_shown(rgb, in.world_position);
    return vec4<f32>(pow(saturate(rgb), vec3<f32>(1.0 / 2.2)), rgba.a);
}

/// HDR variant: identical sampling, but skips the gamma encode. Selected by
/// `SpritePipeline`'s HDR pipeline variant when a camera's `PostProcess` is
/// active (docs/RENDERING.md → "Post-processing") — see `particles.wgsl`'s
/// `fs_main_hdr` for why.
@fragment
fn fs_main_hdr(in: VertexOut) -> @location(0) vec4<f32> {
    let sampled = textureSampleBias(sprite_texture, sprite_sampler, in.uv, scene.mip_bias);
    let normal_texel = textureSampleBias(sprite_normal, sprite_sampler, in.uv, scene.mip_bias);
    let rgba = apply_lights_2d(in, in.color * sampled, normal_texel);
    let fog = fog_factor(in.world_position);
    var rgb = rgba.rgb;
    if (fog > 0.0) {
        rgb = mix(rgb, env.fog_color.rgb, fog);
    }
    return vec4<f32>(air_over(rgb, in.world_position), rgba.a);
}
