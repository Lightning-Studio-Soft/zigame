// The drops, flakes and splashes `downfall.wgsl` placed, over the scene and
// behind whatever stands before them. Six corners each, made here: no vertex
// buffer. Concatenated after `tonemap.wgsl` and `downfall_frame.wgsl`.

@group(0) @binding(0) var<uniform> fall: FallFrame;
@group(0) @binding(1) var<storage, read> drops: array<FallDrop>;
// The scene's own depth, at the size it was drawn: what hides a drop laid over
// the whole picture (docs/RENDERING.md -> "Small particles").
@group(0) @binding(2) var drawn_depth: texture_depth_2d;

struct FallOut {
    @builtin(position) position: vec4<f32>,
    // Along it and across it, each -1 to 1.
    @location(0) at: vec2<f32>,
    // .x half its length over its thickness, .y what it is, .z how old.
    @location(1) @interpolate(flat) shape: vec3<f32>,
    @location(2) @interpolate(flat) light: vec4<f32>,
    // A splash's own numbers, 0 to 1.
    @location(3) @interpolate(flat) own: vec3<f32>,
};

@vertex
fn vs_downfall(@builtin(vertex_index) vertex: u32) -> FallOut {
    var out: FallOut;
    let drop = drops[vertex / 6u];
    if (drop.light.w <= 0.0) {
        out.position = vec4<f32>(0.0, 0.0, 2.0, 1.0);
        return out;
    }
    let number = vertex % 6u;
    let corner = vec2<f32>(select(-1.0, 1.0, number == 1u || number == 2u || number == 4u), select(-1.0, 1.0, number == 2u || number == 4u || number == 5u));
    let kind = floor(drop.reach.w);
    var thick = drop.place.w;
    if (kind == FALL_SPLASH) {
        thick = thick * (0.6 + 0.8 * drop.reach.x);
    }
    let ray = fall_ray(drop.place.xyz);
    // As long as it looks from here, and never shorter than it is thick.
    var along = drop.reach.xyz - ray * dot(drop.reach.xyz, ray);
    if (kind == FALL_SPLASH) {
        along = fall.up.xyz * thick;
    }
    let long = length(along);
    var way = fall.up.xyz;
    if (long > 1e-5) {
        way = along / long;
    }
    let half_long = max(long, 0.0) + select(thick, 0.0, kind == FALL_SPLASH);
    let across = normalize(cross(ray, way) + vec3<f32>(1e-6, 0.0, 0.0));
    var point = drop.place.xyz + way * (corner.y * half_long) + across * (corner.x * thick);
    if (kind == FALL_SPLASH) {
        // It stands on the ground.
        point = point + way * half_long;
    }
    out.position = fall.view_proj * vec4<f32>(point, 1.0);
    if (kind == FALL_BOLT) {
        // Seen behind everything, also farther away than the camera sees.
        out.position.z = min(out.position.z, out.position.w * 0.999999);
    }
    out.at = vec2<f32>(corner.x, corner.y);
    out.shape = vec3<f32>(half_long / thick, kind, fract(drop.reach.w));
    out.light = drop.light;
    out.own = drop.reach.xyz;
    return out;
}

fn fall_seen(in: FallOut) -> vec4<f32> {
    var share: f32;
    if (in.shape.y == FALL_SPLASH) {
        // A thin crown from the side, there for a tenth of a second, and a
        // drop or two thrown out of it. Its foot is as round as the ground
        // seen from the eye, its rim uneven, and its sides are where one looks
        // through the most water.
        let age = in.shape.z * 2.6;
        let foot = 0.15 + 0.4 * age;
        let out_there = abs(in.at.x);
        let up = in.at.y + 1.0 - 0.25 * foot * (1.0 - sqrt(saturate(1.0 - in.at.x * in.at.x / (foot * foot))));
        let rim = 0.75 + 0.25 * sin(in.at.x * (9.0 + 5.0 * in.own.x) + in.own.y * 6.28);
        let high = (0.35 + 0.4 * in.own.z) * 4.0 * age * (1.0 - age) * rim;
        let part = saturate(up / max(high, 1e-3));
        // Leaning out more the higher it is, and to one side.
        let wall = foot * (1.0 + 0.5 * part * part) + sign(in.at.x) * (in.own.y - 0.5) * 0.3 * part;
        let off = (out_there - wall) / (0.05 + 0.03 * part);
        let side = exp(-off * off);
        let film = 0.22 * (1.0 - smoothstep(wall - 0.06, wall, out_there));
        share = max(side * (1.0 - 0.6 * part), film) * (1.0 - smoothstep(0.55, 1.0, part)) * step(0.0, up);
        let flies = age * 1.2;
        let falls = flies * (1.0 - 0.7 * flies);
        let one = vec2<f32>((in.own.y - 0.5) * 1.5 * flies, (2.6 + 1.6 * in.own.x) * falls);
        share = max(share, 0.8 * (1.0 - smoothstep(0.03, 0.1, length(vec2<f32>(in.at.x, in.at.y + 1.0) - one))));
        if (in.own.z > 0.5) {
            let other = vec2<f32>((0.5 - in.own.x) * 1.8 * flies, (1.6 + 1.2 * in.own.y) * falls);
            share = max(share, 0.8 * (1.0 - smoothstep(0.02, 0.08, length(vec2<f32>(in.at.x, in.at.y + 1.0) - other))));
        }
        share = share * saturate((1.0 - age) * 3.0);
    } else {
        // Round at both ends, soft all around.
        let along = max(abs(in.at.y) * in.shape.x - (in.shape.x - 1.0), 0.0);
        let away = min(length(vec2<f32>(in.at.x, along)), 1.0);
        share = 1.0 - away * away;
        if (in.shape.y == FALL_FLAKE) {
            // No edge at all.
            share = share * share * (3.0 - 2.0 * share);
        }
        if (in.shape.y == FALL_BOLT) {
            share = sqrt(share);
        }
        if (in.shape.y == FALL_VEIL) {
            let ends = 1.0 - in.at.y * in.at.y;
            share = (1.0 - in.at.x * in.at.x) * ends;
            share = share * share;
        }
    }
    let hides = in.light.w * share;
    if (hides < 0.002) {
        discard;
    }
    return vec4<f32>(in.light.rgb, hides);
}

fn fall_shown(seen: vec4<f32>) -> vec4<f32> {
    let shown = pow(saturate(aces_filmic(seen.rgb)), vec3<f32>(1.0 / 2.2));
    return vec4<f32>(shown * seen.a, seen.a);
}

@fragment
fn fs_downfall(in: FallOut) -> @location(0) vec4<f32> {
    return fall_shown(fall_seen(in));
}

@fragment
fn fs_downfall_hdr(in: FallOut) -> @location(0) vec4<f32> {
    let seen = fall_seen(in);
    return vec4<f32>(seen.rgb * seen.a, seen.a);
}

// Whether something of the scene stands before a drop over the whole picture. That
// one adds nothing, and is no second `discard` after `fall_seen`'s: some graphics
// cards draw black where work is left to do after two (`pbr.wgsl` has one, too).
fn fall_hidden(position: vec4<f32>) -> bool {
    let at = vec2<i32>(floor(position.xy * fall.drawn.xy + fall.drawn.zw));
    return position.z > textureLoad(drawn_depth, clamp(at, vec2<i32>(0), vec2<i32>(textureDimensions(drawn_depth)) - 1), 0);
}

@fragment
fn fs_downfall_whole(in: FallOut) -> @location(0) vec4<f32> {
    let seen = fall_seen(in);
    if (fall_hidden(in.position)) {
        return vec4<f32>(0.0);
    }
    return fall_shown(seen);
}

@fragment
fn fs_downfall_whole_hdr(in: FallOut) -> @location(0) vec4<f32> {
    let seen = fall_seen(in);
    if (fall_hidden(in.position)) {
        return vec4<f32>(0.0);
    }
    return vec4<f32>(seen.rgb * seen.a, seen.a);
}
