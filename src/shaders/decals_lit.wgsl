// Decals that are lit (docs/RENDERING.md → "Decals"): a picture with the maps
// of a material, which takes the light as the surface it lies on does. After
// `pbr.wgsl`, whose lights, shadows and ambient these are, and `decal_box.wgsl`.
//
// Everything is worked out from the depth and never from a screen derivative:
// where a surface ends the pixels beside it are of another, and a derivative
// across the two draws a line round everything a decal lies on.

// It tints what it lies on and changes how that takes the light, and is no
// surface of its own (`Blend.multiply`).
override DECAL_TINTS: bool = false;

struct LitDecalIn {
    @builtin(vertex_index) vertex_index: u32,
    @location(0) model_c0: vec4<f32>,
    @location(1) model_c1: vec4<f32>,
    @location(2) model_c2: vec4<f32>,
    @location(3) model_c3: vec4<f32>,
    @location(4) inverse_c0: vec4<f32>,
    @location(5) inverse_c1: vec4<f32>,
    @location(6) inverse_c2: vec4<f32>,
    @location(7) inverse_c3: vec4<f32>,
    @location(8) color: vec4<f32>,
    // .x normal fade (0..1); .y and .z whose surfaces it lies on (`lies_on`);
    // .w what it has and is, as `HAS_*` and `IS_*`.
    @location(9) params: vec4<f32>,
    // .x metallic, .y roughness, .z normal-map strength, .w occlusion strength.
    @location(10) surface: vec4<f32>,
    // .rgb emitted radiance.
    @location(11) emissive: vec4<f32>,
    // The part of the maps it shows: .xy how much of them, .zw from where on.
    @location(12) uv: vec4<f32>,
};

// A roughness of its own, for one that only tints.
const HAS_ROUGHNESS: u32 = 1u;
// An occlusion map of its own, not the red of the metallic-roughness map.
const HAS_OCCLUSION_MAP: u32 = 2u;
// Of a material no light falls on, whatever it lies on.
const IS_UNLIT: u32 = 4u;

struct LitDecalOut {
    @builtin(position) clip_position: vec4<f32>,
    // The rows of what takes the world into the box.
    @location(0) @interpolate(flat) into_x: vec4<f32>,
    @location(1) @interpolate(flat) into_y: vec4<f32>,
    @location(2) @interpolate(flat) into_z: vec4<f32>,
    @location(3) @interpolate(flat) color: vec4<f32>,
    @location(4) @interpolate(flat) params: vec4<f32>,
    @location(5) @interpolate(flat) surface: vec4<f32>,
    @location(6) @interpolate(flat) emissive: vec4<f32>,
    @location(7) @interpolate(flat) uv: vec4<f32>,
    // In the world: where the picture's right and its top are, and the box's up.
    @location(8) @interpolate(flat) right: vec3<f32>,
    @location(9) @interpolate(flat) top: vec3<f32>,
    @location(10) @interpolate(flat) axis: vec3<f32>,
};

@vertex
fn vs_lit_decal(in: LitDecalIn) -> LitDecalOut {
    let model = mat4x4<f32>(in.model_c0, in.model_c1, in.model_c2, in.model_c3);
    let into = transpose(mat4x4<f32>(in.inverse_c0, in.inverse_c1, in.inverse_c2, in.inverse_c3));
    var out: LitDecalOut;
    out.clip_position = scene.view_proj * (model * vec4<f32>(box_corner(in.vertex_index), 1.0));
    out.into_x = into[0];
    out.into_y = into[1];
    out.into_z = into[2];
    out.color = in.color;
    out.params = in.params;
    out.surface = in.surface;
    out.emissive = in.emissive;
    out.uv = in.uv;
    out.right = normalize(in.model_c0.xyz);
    out.top = -normalize(in.model_c2.xyz);
    out.axis = normalize(in.model_c1.xyz);
    return out;
}

/// How far the surface goes on one pixel `way`: by whichever neighbour is
/// nearer to this one's depth, for the other may be of something else. In a
/// corner that can be the other wall, and a shadow that is asked for beside
/// the surface (sun_meets.wgsl) needs the right one: there it is the side whose
/// next two pixels lie in a line with this one.
fn step_over(pixel: vec2<i32>, way: vec2<i32>, here: vec3<f32>, depth: f32) -> vec3<f32> {
    let most = vec2<i32>(decal_frame.screen.xy) - 1;
    let next = min(pixel + way, most);
    let last = max(pixel - way, vec2<i32>(0));
    let next_depth = textureLoad(scene_depth, next, 0);
    let last_depth = textureLoad(scene_depth, last, 0);
    var further = vec2<f32>(abs(next_depth - depth), abs(last_depth - depth));
    let beyond = pixel + 2 * way;
    let before = pixel - 2 * way;
    if (shadows_meet() && all(beyond <= most) && all(before >= vec2<i32>(0))) {
        further = abs(vec2<f32>(2.0 * next_depth - textureLoad(scene_depth, beyond, 0), 2.0 * last_depth - textureLoad(scene_depth, before, 0)) - depth);
    }
    let forward = any(next != pixel) && (all(last == pixel) || further.x <= further.y);
    if (forward) {
        return world_at(vec2<f32>(next) + 0.5, next_depth) - here;
    }
    return here - world_at(vec2<f32>(last) + 0.5, last_depth);
}

/// What the decal is at a pixel, and what is under it.
struct Mark {
    // How much of it there is: 0 where it does not lie.
    cover: f32,
    albedo: vec3<f32>,
    metallic: f32,
    roughness: f32,
    occlusion: f32,
    emissive: vec3<f32>,
    // The surface's normal, and that with the decal's own bumps on it.
    under: vec3<f32>,
    normal: vec3<f32>,
    under_roughness: f32,
    // Where it lies, and the point of the mesh the pixel shows: over it, where
    // the surface has depth.
    world: vec3<f32>,
    over: vec3<f32>,
    depth: f32,
    unlit: bool,
    shadows: bool,
};

/// The smaller of two pictures' sides, where the second is a picture: one of a
/// single texel stands in for a map the decal does not have.
fn smaller(sides: vec2<u32>, other: vec2<u32>) -> vec2<u32> {
    return select(sides, min(sides, other), other.x * other.y > 1u);
}

/// The sides of the smallest picture it has.
fn smallest_picture() -> vec2<f32> {
    var sides = smaller(vec2<u32>(16384u), textureDimensions(base_color_texture));
    sides = smaller(sides, textureDimensions(metallic_roughness_texture));
    sides = smaller(sides, textureDimensions(normal_map_texture));
    sides = smaller(sides, textureDimensions(emissive_texture));
    return vec2<f32>(smaller(sides, textureDimensions(occlusion_texture)));
}

fn mark_at(in: LitDecalOut) -> Mark {
    let at = in.clip_position.xy;
    let pixel = vec2<i32>(at);
    var mark: Mark;
    mark.depth = textureLoad(scene_depth, pixel, 0);
    let mesh_at = world_at(at, mark.depth);
    let across = step_over(pixel, vec2<i32>(1, 0), mesh_at, mark.depth);
    let along = step_over(pixel, vec2<i32>(0, 1), mesh_at, mark.depth);
    // y runs down the screen, so this points back at the camera.
    let facet = normalize(cross(along, across));
    if (PROBE_LIT) {
        // As the mesh under the decal asks: over the heights.
        probe_own_position = mesh_at + probe_nearer(mesh_at, across, along);
    }
    // The sun's map holds what is drawn, not its bumps.
    sun_normal_see(facet, mesh_at);

    mark.world = mesh_at;
    mark.over = mesh_at;
    mark.under = facet;
    mark.under_roughness = 0.6;
    mark.shadows = true;
    var taken = in.params.y < 0.5;
    if (DECAL_SURFACES) {
        let under = under_at(pixel);
        taken = lies_on(under, in.params.yz);
        if (under.known) {
            mark.world = sunk(mesh_at, at, under);
            mark.under = under.normal;
            // In a corner the face that was read back may be of neither wall, and turn away from the sun that shines on this one. At the
            // picture's border there are too few pixels on one side to tell the walls apart.
            let map_z = shadow_data.cascade_view_proj[0];
            let inside = min(pixel, vec2<i32>(decal_frame.screen.xy) - 1 - pixel);
            if (min(inside.x, inside.y) < 2 || dot(facet, vec3<f32>(map_z[0].z, map_z[1].z, map_z[2].z)) > 0.0) {
                sun_normal_see(under.normal, mesh_at);
            }
            mark.under_roughness = under.roughness;
            mark.unlit = under.unlit;
            mark.shadows = under.shadows;
        }
    }

    let point = vec4<f32>(mark.world, 1.0);
    let local = vec3<f32>(dot(in.into_x, point), dot(in.into_y, point), dot(in.into_z, point));
    if (mark.depth >= 1.0 || !taken || any(abs(local) > vec3<f32>(0.5))) {
        return mark;
    }

    // The picture spans local X (width) and Z (height; its top row at -Z). It is
    // read as sharp as the screen, however large the scene is drawn.
    let shows = in.uv.xy * scene.gradient_scale;
    let grow_x = vec2<f32>(dot(in.into_x.xyz, across), dot(in.into_z.xyz, across)) * shows;
    let grow_y = vec2<f32>(dot(in.into_x.xyz, along), dot(in.into_z.xyz, along)) * shows;
    // A picture may be a part of a larger one: half a texel stays off its edge.
    let size = smallest_picture();
    let texels = max(max(length(grow_x * size), length(grow_y * size)), 1.0);
    let rim = min(vec2<f32>(0.5 * texels) / max(size * abs(in.uv.xy), vec2<f32>(1e-6)), vec2<f32>(0.5));
    let uv = clamp(local.xz + 0.5, rim, 1.0 - rim) * in.uv.xy + in.uv.zw;

    let base = textureSampleGrad(base_color_texture, material_sampler, uv, grow_x, grow_y);
    // A floor's decal fades off the sides of what it lies on: 1 facing the
    // projection axis, 0 turned 90 degrees or more away from it.
    let facing = saturate(dot(facet, in.axis) * 2.0);
    // How much of the weather it takes, as what it lies on does.
    let share = in.emissive.w;
    mark.cover = in.color.a * base.a * mix(1.0, facing, in.params.x) * (1.0 - share * under_snow(mark.world, facet));
    if (mark.cover <= 0.0) {
        return mark;
    }
    mark.albedo = in.color.rgb * base.rgb;
    mark.emissive = in.emissive.rgb * textureSampleGrad(emissive_texture, material_sampler, uv, grow_x, grow_y).rgb;

    let has = u32(in.params.w + 0.5);
    mark.unlit = mark.unlit || (has & IS_UNLIT) != 0u;
    let surface = textureSampleGrad(metallic_roughness_texture, material_sampler, uv, grow_x, grow_y).rgb;
    mark.metallic = clamp(in.surface.x * surface.b, 0.0, 1.0);
    mark.roughness = max(in.surface.y * surface.g, 0.04);
    if (DECAL_TINTS && (has & HAS_ROUGHNESS) == 0u) {
        mark.roughness = mark.under_roughness;
    }
    var occlusion = surface.r;
    if ((has & HAS_OCCLUSION_MAP) != 0u) {
        occlusion = textureSampleGrad(occlusion_texture, material_sampler, uv, grow_x, grow_y).r;
    }
    mark.occlusion = 1.0 + in.surface.w * (occlusion - 1.0);
    // Rain makes it darker and smoother, and stands on none. One that tints
    // lies on something that is wet already.
    if (!DECAL_TINTS && !mark.unlit && env.wet_state.x * share > 0.0) {
        let wet = env_weathered_plain(mark.world, facet, share, Weathered(mark.albedo, mark.metallic, mark.roughness, mark.occlusion, mark.under, 0.0, 0.0));
        mark.albedo = wet.albedo;
        mark.roughness = wet.roughness;
    }

    // Its bumps, on top of the surface's own.
    mark.normal = mark.under;
    if (in.surface.z != 0.0) {
        let bump = texel_normal(textureSampleGrad(normal_map_texture, material_sampler, uv, grow_x, grow_y).xyz);
        let lean = in.right * bump.x + in.top * bump.y;
        mark.normal = normalize(mark.under * max(bump.z, 0.05) + (lean - mark.under * dot(mark.under, lean)) * in.surface.z);
    }
    return mark;
}

/// The light a point of the decal sends to the eye, and the light the same
/// point would with the surface's own bumps and roughness.
struct Lit {
    marked: vec3<f32>,
    bare: vec3<f32>,
};

fn ambient_on(albedo: vec3<f32>, metallic: f32, roughness: f32, normal: vec3<f32>, view_dir: vec3<f32>, f0: vec3<f32>) -> vec3<f32> {
    if (env_active()) {
        return ambient_image_based(normal, view_dir, albedo, metallic, roughness, f0);
    }
    return albedo * scene.ambient;
}

fn light_on(mark: Mark, at: vec2<f32>) -> Lit {
    let view_dir = normalize(scene.camera_pos - mark.world);
    let f0 = mix(vec3<f32>(0.04), mark.albedo, mark.metallic);
    if (PROBE_LIT) {
        // `ambient_image_based` doesn't ask where it is (`mark_at`), nor which way.
        probe_own_face = mark.under;
    }
    var lit: Lit;
    lit.marked = ambient_on(mark.albedo, mark.metallic, mark.roughness, mark.normal, view_dir, f0) * mark.occlusion;
    if (DECAL_TINTS) {
        lit.bare = ambient_on(mark.albedo, mark.metallic, mark.under_roughness, mark.under, view_dir, f0);
    }
    let cluster = cluster_offsets[get_cluster_index(vec4<f32>(at, mark.depth, 1.0))];
    for (var i: u32 = 0u; i < cluster.count; i = i + 1u) {
        let light_idx = cluster_light_indices[cluster.offset + i];
        let light = lights[light_idx];
        // The shadow maps hold the mesh and not its heights: a point under the
        // mesh would lie in its shadow.
        let shadow = light_shadow(light, light_idx, mark.over, mark.normal, mark.shadows);
        lit.marked += calculate_light_pbr(light, mark.world, mark.normal, view_dir, mark.albedo, mark.metallic, mark.roughness, f0) * shadow;
        if (DECAL_TINTS) {
            lit.bare += calculate_light_pbr(light, mark.world, mark.under, view_dir, mark.albedo, mark.metallic, mark.under_roughness, f0) * shadow;
        }
    }
    return lit;
}

// ─── A surface of its own ───────────────────────────────────────────────────

/// The decal's radiance, before the fog and the air.
fn painted(mark: Mark, at: vec2<f32>) -> vec3<f32> {
    if (mark.unlit) {
        return mark.albedo + mark.emissive;
    }
    return light_on(mark, at).marked + mark.emissive;
}

@fragment
fn fs_lit_decal(in: LitDecalOut) -> @location(0) vec4<f32> {
    let mark = mark_at(in);
    if (mark.cover <= 0.0) {
        discard;
    }
    let fog = fog_factor(mark.world);
    var color = painted(mark, in.clip_position.xy);
    // As `fs_main`: a lit pixel meets the fog and the air as radiance, an unlit
    // one as the picture shows it. What is under the decal has met them too, so
    // the mix of both is behind them once.
    if (!mark.unlit) {
        color = aces_filmic(air_over(mix(color, env.fog_color.rgb, fog), mark.world));
    } else {
        color = air_over_shown(mix(color, aces_filmic(env.fog_color.rgb), fog), mark.world);
    }
    return vec4<f32>(pow(saturate(color), vec3<f32>(1.0 / 2.2)), mark.cover);
}

@fragment
fn fs_lit_decal_hdr(in: LitDecalOut) -> @location(0) vec4<f32> {
    let mark = mark_at(in);
    if (mark.cover <= 0.0) {
        discard;
    }
    let color = mix(painted(mark, in.clip_position.xy), env.fog_color.rgb, fog_factor(mark.world));
    return vec4<f32>(air_over(color, mark.world), mark.cover);
}

// ─── A tint of what is under it ─────────────────────────────────────────────
//
// The blend state is `2 x src x dst`: the output is half of what the surface is
// multiplied by, so that a bump turned to the light makes it lighter too.

/// The most a tint makes a surface lighter.
const MOST_LIGHTER: f32 = 8.0;

fn tint_of(in: LitDecalOut, mark: Mark) -> vec3<f32> {
    var tint = mark.albedo;
    if (!mark.unlit) {
        // On grey: what color the surface has is not known here.
        var grey = mark;
        grey.albedo = vec3<f32>(0.5);
        grey.metallic = 0.0;
        let lit = light_on(grey, in.clip_position.xy);
        tint = tint * min(lit.marked / max(lit.bare, vec3<f32>(1e-4)), vec3<f32>(MOST_LIGHTER));
    }
    return mix(vec3<f32>(1.0), tint, mark.cover * (1.0 - fog_factor(mark.world)) * air_through(mark.world));
}

@fragment
fn fs_tint_decal(in: LitDecalOut) -> @location(0) vec4<f32> {
    let mark = mark_at(in);
    if (mark.cover <= 0.0) {
        discard;
    }
    return vec4<f32>(pow(tint_of(in, mark), vec3<f32>(1.0 / 2.2)) * 0.5, 1.0);
}

@fragment
fn fs_tint_decal_hdr(in: LitDecalOut) -> @location(0) vec4<f32> {
    let mark = mark_at(in);
    if (mark.cover <= 0.0) {
        discard;
    }
    return vec4<f32>(tint_of(in, mark) * 0.5, 1.0);
}
