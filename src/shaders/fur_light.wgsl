// The renderer supplies clustered direct light, the sky, shadows and air.
// The strand functions return linear radiance for both output paths.
fn fur_level(v: FurIn, low: f32, reach: f32) -> f32 { return fur_height(v, low, reach); }

// The light from all around at a hair that faces `hair`: the sky's, or with light that bounces what arrives at the skin it grows from.
// The picture of that light shows the body and no hair.
fn fur_around(s: Shell, normal: vec3<f32>, hair: vec3<f32>) -> vec3<f32> {
    if (PROBE_LIT) {
        let nearer = probe_nearer(s.skin.xyz, dpdx(s.skin.xyz), dpdy(s.skin.xyz));
        let found = probe_matte(probe_light_here(s.skin.xyz + nearer, normal, hair, hair, false), hair);
        if (probe_lacks() > 0.0) {
            return probe_comes(found, sh_irradiance(hair) * env.lighting.y);
        }
        return found;
    }
    if (env_active()) {
        return sh_irradiance(hair) * env.lighting.y;
    }
    return vec3<f32>(scene.ambient);
}

// Where a hair asks for the shadow of a light in direction `to`. A fine map holds the coat's own shells: asked from between them, all
// that is deeper lies in full shade, in dark blotches (how dark it is down there `strand_deep` says). So it asks from where the light on
// its way to it meets the outermost of them (`way`). What lies on the coat stands between that place
// and the light, so its shadow falls on the hair. Asked from straight above the hair, a hand on combed fur threw none.
// Light that comes in lower than `FUR_LOW` goes through the coat for so long that the place would lie beyond what stands beside: the
// rest of the way leads straight out. And the coat's round side would shade itself where the light only just reaches it, for a hair
// has light until it is turned well away (`turned`): there the place lies further out, by a share of the hair's length.
// `most` keeps the place before a lamp close by.
const FUR_LOW: f32 = 0.12;
const FUR_TURNED: f32 = 0.4;
// How far the undercoat rises beside shorter hair, in metres a metre: `steep` in fur/undercoat.zig.
const FUR_STEEP: f32 = 0.5;
// A sun that comes in lower than this finds the slopes of the undercoat in its way, and its round side.
const FUR_GRAZED: f32 = 0.35;
// A shell's triangles stand off the round thing they are of, in metres.
const FUR_CLEAR: f32 = 0.001;
// Hair counts as long as the longest is within this share of the coat's length.
const FUR_NEAR: f32 = 0.2;
// Two steps of the depth in the maps a hair asks (`MapDepth.short`): nothing in them shades itself.
const FUR_DEPTH: f32 = 2.0 / 65536.0;

// How the shells in the shadow map climb along the skin, in metres a metre, and beside that the texels of the length map in `FUR_NEAR`.
// They are drawn from corner to corner of the mesh, so over short hair beside long they stand higher than the map says. Asked before a hair
// that is not there leaves the pixel: after it, it costs registers.
fn fur_climb(s: Shell) -> vec2<u32> {
    let du = dpdx(s.uv);
    let dv = dpdy(s.uv);
    let across = dpdx(s.world);
    let down = dpdy(s.world);
    let size = vec2<f32>(textureDimensions(fur_shape));
    let texels = sqrt(abs(du.x * dv.y - du.y * dv.x) * size.x * size.y / max(length(cross(across, down)), 1e-14));
    let normal = normalize(s.normal);
    let px = across - normal * dot(normal, across);
    let py = down - normal * dot(normal, down);
    let n = cross(px, py);
    // What a metre along the skin is in pixels, across and down.
    let ax = cross(py, n) / max(dot(n, n), 1e-24);
    let ay = cross(n, px) / max(dot(n, n), 1e-24);
    let climb = dpdx(s.height.y) * ax + dpdy(s.height.y) * ay;
    return vec2<u32>(pack2x16float(climb.xy), pack2x16float(vec2<f32>(climb.z, FUR_NEAR * s.size.x * texels)));
}

// What each light needs to find where its way meets the outermost shell. In turn: how that climbs, the length it is drawn for, and how
// far above this hair it lies as it is drawn, as for the longest hair of the coat, and as for the longest near the place. In half floats,
// for they are kept through all the lights.
fn fur_way(s: Shell, normal: vec3<f32>, near: f32, climb: vec2<u32>) -> vec4<u32> {
    let top = s.skin.w;
    let high = dot(s.world - s.skin.xyz, normal) - FUR_CLEAR;
    return vec4<u32>(pack2x16float(unpack2x16float(climb.x) * top), pack2x16float(vec2<f32>(unpack2x16float(climb.y).x * top, s.height.y)),
        pack2x16float(vec2<f32>(s.height.y, s.size.x) * top - high), pack2x16float(vec2<f32>(max(near * top - high, 0.0), 3.5 * sqrt(max(s.height.x, 0.0)))));
}

fn fur_outside(s: Shell, normal: vec3<f32>, to: vec3<f32>, way: vec4<u32>, most: f32) -> vec3<f32> {
    let up = max(dot(normal, to), 0.0);
    let turned = unpack2x16float(way.y);
    let steep = dot(vec3<f32>(unpack2x16float(way.x), turned.x), to) / max(up, FUR_LOW);
    let shell = unpack2x16float(way.z);
    let below = max(min(shell.x / max(1.0 - steep, 0.05), shell.y), unpack2x16float(way.w).x);
    let out = below + FUR_TURNED * turned.y * (1.0 - min(up / FUR_LOW, 1.0));
    let along = min(out * up / max(up * up, FUR_LOW * FUR_LOW), most);
    return s.world + to * along + normal * (out - along * up);
}

// The way to the sun. The depth in its map grows away from it.
fn fur_sun() -> vec3<f32> {
    let into = shadow_data.cascade_view_proj[0];
    return -normalize(vec3<f32>(into[0].z, into[1].z, into[2].z));
}

// Turns a way by the golden angle.
const FUR_GOLDEN = mat2x2<f32>(-0.7373688, 0.6754903, -0.6754903, -0.7373688);

// An angle for every pixel, without the slanting lines of the noise that picks the hair.
fn fur_spin(pixel: vec2<f32>) -> f32 {
    let at = vec2<u32>(pixel);
    var mixed = (at.x * 1597334677u) ^ (at.y * 3812015801u);
    mixed = (mixed ^ (mixed >> 15u)) * 2246822519u;
    return 6.2831853 * f32(mixed >> 16u) / 65536.0;
}

// How much of the sun the coats leave at `place`, that of the hair itself too. Their undercoats alone are in this map (`fur/undercoat.zig`), and
// `place` lies over its own. Under a low sun it lies further out, by a share of the length `long`: else an uneven undercoat would have the
// shadows of its lumps, and the rim of a body against the sun none of the light that comes through it. `up` is how steeply the sun comes in.
// The end of the last cascade fades to lit, as for the things (`sample_sun_shadow_tent`).
fn fur_coats(place: vec3<f32>, normal: vec3<f32>, up: f32, long: f32, pixel: vec2<f32>) -> f32 {
    // Not the noise that says which hair a pixel shows (`fur_sample`).
    let noise = fract(52.9829189 * fract(dot(floor(pixel), vec2<f32>(0.00583715, 0.06711056))));
    var layer = 0u;
    var faded = 0.0;
    if (shadow_data.cascade_count > 1u) {
        let cascades = sun_cascades(place);
        if (cascades.layers == 0u) { return 1.0; }
        // The next cascade shows through before this one ends: in some of the pixels, so that it costs no second read.
        layer = cascades.index + select(0u, 1u, cascades.layers > 1u && noise < cascades.fade);
        faded = select(0.0, cascades.fade, cascades.layers == 1u);
    }
    let params = shadow_data.cascade_params[layer];
    // Out of the reach of the reads, which find a surface before itself where the sun comes in aslant. The undercoats' texels are twice as wide
    // as those of the sun's map.
    let clear = 4.0 * params.x * sqrt(saturate(1.0 - up * up)) + 0.002;
    let out = FUR_TURNED * long * (1.0 - clamp(up / FUR_GRAZED, -1.0, 1.0));
    let there = shadow_data.cascade_view_proj[layer] * vec4<f32>(place + normal * (clear + out), 1.0);
    let uv = there.xy * vec2<f32>(0.5, -0.5) + 0.5;
    if (shadow_data.sun_enabled == 0u || any(abs(uv - 0.5) > vec2<f32>(0.498))) { return 1.0; }
    let depth = there.z - max(0.002 / params.y, FUR_DEPTH);
    let side = f32(textureDimensions(sun_coats_map).x);
    if (shadow_data.sun_penumbra > 0.0) {
        // Under a sun with a size the edge is as wide as what throws it is far off. Two rounds of eight reads on a spiral that every pixel turns
        // another way: what stands before the place, and how much of it.
        let wide = shadow_data.sun_penumbra / params.z;
        let spin = fur_spin(pixel);
        var about = vec2<f32>(cos(spin), sin(spin));
        var before = vec2<f32>(0.0);
        for (var i = 0u; i < 8u; i++) {
            let far = depth - textureLoad(sun_coats_map, vec2<i32>(saturate(uv + about * (0.5 * wide * sqrt((f32(i) + noise) / 8.0))) * (side - 1.0)), layer, 0);
            before += select(vec2<f32>(0.0), vec2<f32>(far, 1.0), far > 0.0);
            about = FUR_GOLDEN * about;
        }
        if (before.y == 0.0) { return 1.0; }
        let reach = max(1.5 / side, before.x / before.y * params.y * wide);
        var seen = 0.0;
        for (var i = 0u; i < 8u; i++) {
            seen += textureSampleCompareLevel(sun_coats_map, shadow_wrap_sampler, uv + about * (reach * sqrt((f32(i) + noise) / 8.0)), layer, depth);
            about = FUR_GOLDEN * about;
        }
        return mix(seen / 8.0, 1.0, faded);
    }
    let step = vec2<f32>(0.75 / side);
    let lit = 0.25 * (textureSampleCompareLevel(sun_coats_map, shadow_wrap_sampler, uv - step, layer, depth)
        + textureSampleCompareLevel(sun_coats_map, shadow_wrap_sampler, uv + vec2<f32>(step.y, -step.x), layer, depth)
        + textureSampleCompareLevel(sun_coats_map, shadow_wrap_sampler, uv + vec2<f32>(-step.y, step.x), layer, depth)
        + textureSampleCompareLevel(sun_coats_map, shadow_wrap_sampler, uv + step, layer, depth));
    return mix(lit, 1.0, faded);
}

// ⚠ The registers are used up. With bounced light a pixel needs 119 on a Radeon (RDNA 3.5) before they are given out, and 120 is
// the most that fits: with 121 it takes 144, and 10 groups run at once instead of 12. Count again after a change here or in what the lights ask:
// `RADV_DEBUG=shaderstats` on Linux with Mesa, "Pre-Sched VGPRs" and "Subgroups per SIMD" of the largest pixel shader.
fn fur_radiance(s: Shell) -> vec3<f32> {
    let climb = fur_climb(s);
    let hair = fur_sample(s,s.sample_info.y);
    if (faded_out(s.controls.y,s.clip.xy)) { discard; }
    let dye = textureSampleLevel(fur_color,fur_sampler,s.uv,0.0).rgb;
    let normal = normalize(s.normal);
    let tangent = normalize(s.tangent);
    // Every lit surface asks for the sun once, before its lights. A hair that is not there has asked nothing by now.
    let long = textureSampleLevel(fur_shape,fur_sampler,s.uv,0.0).a * s.size.x;
    // The levels under the map hold the longest hair of their texels (`fur/longest.zig`). A map of one texel has none.
    let near = max(textureSampleLevel(fur_shape,fur_sampler,s.uv,log2(max(unpack2x16float(climb.y).y, 1.0))).a * s.size.x, long);
    let way = fur_way(s,normal,near,climb);
    let high = dot(s.world - s.skin.xyz, normal);
    // Combed hair leads away from its root, and the undercoat may stand higher there: at most so much, by the way it is made.
    let beside = s.under + FUR_STEEP * length(s.world - s.skin.xyz - normal * high);
    let to_sun = fur_sun();
    let up = dot(normal, to_sun);
    let coats = fur_coats(s.world + normal * max(min(beside, FUR_THROWS * s.size.x) - high, 0.0), normal, up, s.height.y, s.clip.xy);
    // In the sun's map are the things alone, so there the hair asks from itself. Skin that is turned away from the sun is asked from up to 10 cm
    // further out (`SUN_MEETS_TURNED`), which is past the jaw over a neck: such hair asks as if its skin stood along the light.
    let along = normal - to_sun * min(0.999 * up, 0.0);
    // A surface is asked from up to two texels before it (`SUN_MEETS_TEXELS`), and a hair stands so far before the skin already: on a coarse map
    // it goes as much nearer to the skin, or the shadow of a jaw would pass under it.
    let place = s.world - normal * clamp(high, 0.0, 2.0 * cascade_params(0u).x * sqrt(saturate(1.0 - up * up)));
    sun_normal_see(along,place);
    sun_see(along,place,s.clip.xy,SHADOW_TENT_PBR,s.controls.x>0.5);
    let eye = scene_to_eye(s.world);
    let ambient = fur_around(s, normal, strand_normal(hair,normal,tangent));
    let color = strand_color(hair,dye,s.root,s.tip);
    var total = strand_ambient(hair,color,ambient,normal,eye);
    let cluster = cluster_offsets[get_cluster_index(s.clip)];
    for (var index=0u; index<cluster.count; index++) {
        let id = cluster_light_indices[cluster.offset+index];
        let light = lights[id];
        let dir = light_direction(light,s.world);
        let to_lamp = fur_outside(s,normal,dir,way,0.5 * distance(light.position_range.xyz,s.world));
        let sun = u32(light.direction_kind.w)==0u;
        let asked = select(to_lamp,place,sun);
        let furred = select(1.0,coats,sun && light.params.z > 0.5 && s.controls.x > 0.5);
        // A hair sees the light until the skin it stands on is turned well away, and the shorter it is, the sooner it gets dark. The map of the
        // things says where the body itself hides the light, but for the short hair with a hard edge. Against the sun the light comes through
        // the hair of the rim, so there it is full sooner and ends later.
        let against = saturate(-dot(eye, dir));
        let turned = mix(smoothstep(-unpack2x16float(way.w).y * (1.0 + 0.5 * against), mix(0.6, 0.2, against), dot(normal, dir)), 1.0, smoothstep(0.8, 0.95, against));
        let shadow = light_shadow(light,id,asked,select(normal,normalize(along),sun),s.controls.x>0.5) * furred * turned;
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
