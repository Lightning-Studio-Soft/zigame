// Post-processing (docs/RENDERING.md → "Post-processing"): a bloom chain
// (threshold → 4-level downsample/upsample, half-res) plus one full-screen
// composite pass — exposure → bloom add → tone map → colour grade →
// vignette → chromatic aberration → film grain — that turns the world's HDR
// intermediate into the final display-referred image. FXAA is its own pass
// after this one (`fxaa.wgsl`, the reference FXAA 3.11).
// `aces_filmic`/`reinhard_tonemap` come from `tonemap.wgsl`, concatenated
// ahead of this file by `gpu/post_pipeline.zig`.
//
// Every pass shares one fully procedural full-screen triangle (`vs_main`,
// `@builtin(vertex_index)`, no vertex buffer — the same "no mesh, generate
// the geometry in the shader" shape `particles.wgsl`/`sprites.wgsl` already
// use for their billboards) so there is exactly one vertex stage in this file.

struct VsOut {
    @builtin(position) clip_position: vec4<f32>,
    @location(0) uv: vec2<f32>,
};

@vertex
fn vs_main(@builtin(vertex_index) vertex_index: u32) -> VsOut {
    // A triangle that covers the whole clip-space square and then some: for
    // vertex_index 0,1,2 this yields (0,0), (2,0), (0,2) in `uv`-space —
    // clipped to the screen, the visible portion is exactly one full-screen
    // quad, with no seam down the diagonal a two-triangle quad would have.
    let x = f32((vertex_index << 1u) & 2u);
    let y = f32(vertex_index & 2u);
    var out: VsOut;
    out.clip_position = vec4<f32>(x * 2.0 - 1.0, 1.0 - y * 2.0, 0.0, 1.0);
    out.uv = vec2<f32>(x, y);
    return out;
}

// ─── Bloom chain: threshold, then 4-level downsample/upsample ─────────────
//
// `blur` is rewritten once per frame (before any pass in the chain records)
// with every pass's own texel size / threshold at its own 256-byte-aligned
// slot, and each pass binds it with a dynamic offset — the same scheme
// `gpu/forward_pipeline.zig` already uses for the shared joint buffer, and
// for the same reason: a bind group's buffer binding is resolved once, not
// re-read per draw, so rewriting ONE buffer N times before ONE submit would
// leave every pass reading whatever the LAST write left (`gpu/post_pipeline.zig`
// documents this at the Zig call site).
struct BlurUniforms {
    // .xy = the SOURCE texture's texel size (1/width, 1/height); .z = the
    // luminance threshold (`fs_threshold` only); .w unused.
    params: vec4<f32>,
};

@group(0) @binding(0) var<uniform> blur: BlurUniforms;
@group(0) @binding(1) var blur_source: texture_2d<f32>;
@group(0) @binding(2) var blur_sampler: sampler;

/// HDR (full res) → bloom mip 0 (half res): keep only the excess luminance
/// above `bloom_threshold`, preserving hue (scaling the whole sample by the
/// ratio of excess to total luma rather than subtracting per channel, so a
/// saturated colour does not shift hue as it crosses the threshold).
@fragment
fn fs_threshold(in: VsOut) -> @location(0) vec4<f32> {
    let c = textureSample(blur_source, blur_sampler, in.uv).rgb;
    let threshold = blur.params.z;
    let luma = max(c.r, max(c.g, c.b));
    let excess = max(luma - threshold, 0.0);
    let scale = excess / max(luma, 1e-5);
    return vec4<f32>(c * scale, 1.0);
}

/// One mip → the next, half its resolution: a 4-tap box average offset by a
/// quarter of a source texel each way (the standard dual-filter/Kawase
/// downsample — alias-resistant without a wide, expensive kernel).
@fragment
fn fs_downsample(in: VsOut) -> @location(0) vec4<f32> {
    let t = blur.params.xy * 0.5;
    let a = textureSample(blur_source, blur_sampler, in.uv + vec2<f32>(-t.x, -t.y)).rgb;
    let b = textureSample(blur_source, blur_sampler, in.uv + vec2<f32>(t.x, -t.y)).rgb;
    let c = textureSample(blur_source, blur_sampler, in.uv + vec2<f32>(-t.x, t.y)).rgb;
    let d = textureSample(blur_source, blur_sampler, in.uv + vec2<f32>(t.x, t.y)).rgb;
    return vec4<f32>((a + b + c + d) * 0.25, 1.0);
}

/// A smaller mip → the next larger one, ADDED onto whatever is already
/// there (the pipeline's blend state is `SrcFactor=One, DstFactor=One`,
/// `LoadOp=Load`): a 9-tap tent filter over the smaller mip, the standard
/// upsample half of a dual-filter bloom, so the result is a widening blur
/// rather than a blocky one.
@fragment
fn fs_upsample(in: VsOut) -> @location(0) vec4<f32> {
    let t = blur.params.xy;
    var sum = textureSample(blur_source, blur_sampler, in.uv).rgb * 4.0;
    sum += textureSample(blur_source, blur_sampler, in.uv + vec2<f32>(t.x, 0.0)).rgb * 2.0;
    sum += textureSample(blur_source, blur_sampler, in.uv + vec2<f32>(-t.x, 0.0)).rgb * 2.0;
    sum += textureSample(blur_source, blur_sampler, in.uv + vec2<f32>(0.0, t.y)).rgb * 2.0;
    sum += textureSample(blur_source, blur_sampler, in.uv + vec2<f32>(0.0, -t.y)).rgb * 2.0;
    sum += textureSample(blur_source, blur_sampler, in.uv + vec2<f32>(t.x, t.y)).rgb;
    sum += textureSample(blur_source, blur_sampler, in.uv + vec2<f32>(-t.x, t.y)).rgb;
    sum += textureSample(blur_source, blur_sampler, in.uv + vec2<f32>(t.x, -t.y)).rgb;
    sum += textureSample(blur_source, blur_sampler, in.uv + vec2<f32>(-t.x, -t.y)).rgb;
    return vec4<f32>(sum / 16.0, 1.0);
}

// ─── Composite: exposure → bloom → tone map → grade → vignette → CA → grain → FXAA

struct PostUniforms {
    // .x = exposure (EV, applied as 2^x), .y = bloom strength, .z =
    // bloom_threshold (unused here — the bloom chain already applied it),
    // .w = vignette strength.
    params0: vec4<f32>,
    // .x = saturation, .y = contrast, .z = chromatic_aberration, .w = film_grain.
    params1: vec4<f32>,
    // .x = grain_time (already includes PostProcess.grain_seed), .y =
    // tonemap mode (0 aces, 1 reinhard, 2 none) as a float index, .z = fxaa
    // (0/1), .w = 1 adds the noise that keeps bands out.
    params2: vec4<f32>,
    // .rgb = colour tint, .a unused.
    color_tint: vec4<f32>,
    // .xy = the FINAL target's texel size (1/width, 1/height); .zw = its
    // size in pixels.
    texel_size: vec4<f32>,
    // The stylized set (docs/RENDERING.md -> "Stylized post"): .x pixel block
    // size (0 or 1 = off), .y posterize levels (0 = off), .z dither strength,
    // .w halftone strength.
    stylize0: vec4<f32>,
    // .x halftone pitch (pixels), .y CRT scanlines, .z CRT curvature, .w speed lines.
    stylize1: vec4<f32>,
    // .x 1 during an impact frame, .y its style (0 invert, 1 posterize, 2
    // both), .z LUT strength (0 = none), .w the LUT's size.
    stylize2: vec4<f32>,
};

@group(0) @binding(0) var<uniform> post: PostUniforms;
@group(0) @binding(1) var hdr_texture: texture_2d<f32>;
@group(0) @binding(2) var bloom_texture: texture_2d<f32>;
@group(0) @binding(3) var post_sampler: sampler;
// The colour grading LUT (the identity when the frame has none).
@group(0) @binding(4) var lut_texture: texture_3d<f32>;

const LUMA = vec3<f32>(0.2126, 0.7152, 0.0722);

/// The 4x4 Bayer matrix's threshold at a pixel, 0..1 (ordered dithering).
fn bayer4(pixel: vec2<f32>) -> f32 {
    let x = u32(pixel.x) % 4u;
    let y = u32(pixel.y) % 4u;
    // Row-major Bayer 4x4, values 0..15.
    var matrix = array<u32, 16>(0u, 8u, 2u, 10u, 12u, 4u, 14u, 6u, 3u, 11u, 1u, 9u, 15u, 7u, 13u, 5u);
    return (f32(matrix[y * 4u + x]) + 0.5) / 16.0;
}

/// The stylized stages that read the display-referred, gamma-encoded picture
/// (docs/RENDERING.md -> "Stylized post"): LUT grade, posterize + dither,
/// halftone, CRT scanlines, speed lines, the impact frame. Every stage is a
/// uniform branch, so a frame with none pays a few compares.
fn stylize(input: vec3<f32>, pixel: vec2<f32>, uv: vec2<f32>) -> vec3<f32> {
    var color = input;
    // LUT: the picture's own values index the cube (texel centres, so a
    // 0 or a 1 lands on the first or last entry, not half a step past it).
    let lut_strength = post.stylize2.z;
    if (lut_strength > 0.0) {
        let size = post.stylize2.w;
        let coord = color * ((size - 1.0) / size) + vec3<f32>(0.5 / size);
        let graded = textureSampleLevel(lut_texture, post_sampler, coord, 0.0).rgb;
        color = mix(color, graded, lut_strength);
    }
    // Posterize, with an ordered dither pushing each pixel across the
    // level boundaries by the Bayer pattern.
    let levels = post.stylize0.y;
    if (levels >= 2.0) {
        var offset: f32 = 0.0;
        if (post.stylize0.z > 0.0) {
            // Pixel art dithers in its own big pixels: with `pixelate` on,
            // the pattern steps per block, so a block stays one colour
            // (docs/RENDERING.md -> "Art styles").
            let block = post.stylize0.x;
            let cell = select(pixel, floor(pixel / block), block > 1.0);
            offset = (bayer4(cell) - 0.5) * post.stylize0.z;
        }
        let steps = levels - 1.0;
        color = clamp(round(color * steps + vec3<f32>(offset)) / steps, vec3<f32>(0.0), vec3<f32>(1.0));
    }
    // Halftone: a dot per cell whose radius grows as the cell darkens.
    let halftone = post.stylize0.w;
    if (halftone > 0.0) {
        let pitch = max(post.stylize1.x, 2.0);
        let cell = fract(pixel / pitch) - vec2<f32>(0.5);
        let dist = length(cell) * 2.0;
        let luma = dot(color, LUMA);
        let radius = sqrt(max(1.0 - luma, 0.0));
        let ink = 1.0 - smoothstep(radius - 0.15, radius + 0.15, dist);
        let dotted = mix(vec3<f32>(1.0), color * 0.15, ink);
        color = mix(color, dotted, halftone);
    }
    // CRT scanlines: every other row darker.
    let crt = post.stylize1.y;
    if (crt > 0.0) {
        let line = 0.5 + 0.5 * sin(pixel.y * 3.14159265);
        color = color * (1.0 - crt * 0.6 * line);
    }
    // Speed lines: streaks in angular buckets racing outward from the
    // centre, a new set every twentieth of a second.
    let speed = post.stylize1.w;
    if (speed > 0.0) {
        let from_centre = uv - vec2<f32>(0.5);
        let angle = atan2(from_centre.y, from_centre.x);
        let count = 72.0;
        let along = angle / 6.2831853 * count;
        let bucket = floor(along);
        let tick = floor(post.params2.x * 20.0);
        let noise = hash12(vec2<f32>(bucket, tick));
        let thin = 0.06 + 0.12 * noise;
        let on = step(0.5, noise) * (1.0 - step(thin, abs(fract(along) - 0.5) * 2.0 - (1.0 - thin * 2.0)));
        let radial = length(from_centre) * 1.4142135;
        let start = 1.0 - 0.7 * speed;
        let reach = smoothstep(start, 1.0, radial);
        color = mix(color, vec3<f32>(1.0), on * reach * min(speed * 1.5, 1.0));
    }
    // The impact frame, as much of it as whoever looks has asked for.
    let impact = post.stylize2.x;
    if (impact > 0.0) {
        let before = color;
        let style = u32(post.stylize2.y + 0.5);
        if (style == 0u || style == 2u) {
            color = vec3<f32>(1.0) - color;
        }
        if (style == 1u || style == 2u) {
            color = vec3<f32>(step(0.5, dot(color, LUMA)));
        }
        if (impact < 1.0) {
            color = mix(before, color, impact);
        }
    }
    return color;
}

/// A cheap hash → [0,1), stable per integer pixel coordinate and animated by
/// `t` (`post.params2.x`), for film grain.
fn hash12(p: vec2<f32>) -> f32 {
    var p3 = fract(vec3<f32>(p.x, p.y, p.x) * 0.1031);
    p3 += dot(p3, p3.yzx + 33.33);
    return fract((p3.x + p3.y) * p3.z);
}

/// Saturation, contrast and tint — the colour grade.
fn applyGrade(color: vec3<f32>, saturation: f32, contrast: f32) -> vec3<f32> {
    let luma = dot(color, LUMA);
    var graded = mix(vec3<f32>(luma), color, saturation);
    graded = (graded - vec3<f32>(0.5)) * contrast + vec3<f32>(0.5);
    graded = graded * post.color_tint.rgb;
    return saturate(graded);
}

@fragment
fn fs_composite(in: VsOut) -> @location(0) vec4<f32> {
    let exposure_mul = exp2(post.params0.x);
    let bloom_amount = post.params0.y;
    let vignette_amount = post.params0.w;
    let saturation = post.params1.x;
    let contrast = post.params1.y;
    let ca_amount = post.params1.z;
    let grain_amount = post.params1.w;
    let grain_time = post.params2.x;
    let tonemap_mode = u32(post.params2.y + 0.5);

    // Where this pixel reads the picture from (docs/RENDERING.md -> "Stylized
    // post"): its own place, bent by the CRT's curvature, then snapped to a
    // pixel block's centre — both no-ops at their defaults.
    var uv = in.uv;
    let curvature = post.stylize1.z;
    var off_glass: f32 = 0.0;
    if (curvature > 0.0) {
        var centred = uv * 2.0 - vec2<f32>(1.0);
        centred = centred * (1.0 + curvature * 0.25 * dot(centred, centred));
        uv = centred * 0.5 + vec2<f32>(0.5);
        if (uv.x < 0.0 || uv.x > 1.0 || uv.y < 0.0 || uv.y > 1.0) {
            off_glass = 1.0;
        }
        uv = clamp(uv, vec2<f32>(0.0), vec2<f32>(1.0));
    }
    let block = post.stylize0.x;
    if (block > 1.0) {
        let grid = post.texel_size.zw / block;
        uv = (floor(uv * grid) + vec2<f32>(0.5)) / grid;
    }

    // Chromatic aberration: sample R and B of the HDR source offset outward
    // from the screen centre (G stays put — a single unshifted channel keeps
    // the image from going soft when the effect is at 0), before exposure or
    // tone mapping so the fringe is a genuine dispersion of the scene's own
    // radiance, not of an already-graded image.
    let to_edge = uv - vec2<f32>(0.5, 0.5);
    let ca_offset = to_edge * ca_amount * 0.02;
    let r = textureSample(hdr_texture, post_sampler, uv + ca_offset).r;
    let g = textureSample(hdr_texture, post_sampler, uv).g;
    let b = textureSample(hdr_texture, post_sampler, uv - ca_offset).b;
    var color = vec3<f32>(r, g, b) * exposure_mul;

    // Bloom: the half-res chain's mip 0, bilinear-upsampled to full res by
    // the sampler. Multiplying by `bloom_amount` here (rather than relying on
    // the chain not having run) means a bloom texture left over from a
    // BLOOM > 0 frame can never leak into a BLOOM == 0 one.
    let bloom_sample = textureSample(bloom_texture, post_sampler, uv).rgb;
    color += bloom_sample * bloom_amount * exposure_mul;

    if (tonemap_mode == 0u) {
        color = aces_filmic(color);
    } else if (tonemap_mode == 1u) {
        color = reinhard_tonemap(color);
    } else {
        color = saturate(color);
    }

    // Colour grade: saturation, contrast, tint — all after tone mapping, in
    // the 0..1 display-referred range a colourist actually grades in.
    color = applyGrade(color, saturation, contrast);

    // Vignette: smoothstep darkening from the centre outward. `1.4142135`
    // (√2) normalises `dist` so the frame's corner reads ~1.0 regardless of
    // aspect ratio.
    let dist = length(to_edge) * 1.4142135;
    let vignette = 1.0 - vignette_amount * smoothstep(0.3, 1.1, dist);
    color = color * vignette;

    // Film grain: an animated per-pixel hash, in gamma space (after grading)
    // like every practical grain implementation — it is meant to look like
    // sensor/print noise on the FINAL image, not on the linear scene.
    let grain = (hash12(in.clip_position.xy + vec2<f32>(grain_time * 37.0, grain_time * 17.0)) - 0.5) * grain_amount * 0.25;
    color = color + vec3<f32>(grain);

    color = pow(saturate(color), vec3<f32>(1.0 / 2.2));
    // The stylized stages work on the finished, display-referred picture
    // (a LUT expects it; a halftone dot is ink on the print).
    color = stylize(color, in.clip_position.xy, in.uv);
    // Past the CRT's glass: black.
    color = color * (1.0 - off_glass);
    // Against bands, while the full sky or the air is drawn (`tonemap.wgsl`).
    if (post.params2.w > 0.5) {
        color = color + air_half_level(in.clip_position.xy);
    }
    return vec4<f32>(color, 1.0);
}
