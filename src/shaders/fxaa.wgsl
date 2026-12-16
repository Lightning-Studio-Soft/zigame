// FXAA 3.11 (NVIDIA, Timothy Lottes 2011), `FxaaPixelShader`'s PC quality
// path at its default preset 12 — search steps 1.0, 1.5, 2.0, 4.0, 12.0 —
// with the default tuning (subpix 0.75, edge threshold 0.166, edge threshold
// min 0.0833), line for line (docs/RENDERING.md -> "Post-processing" ->
// "FXAA"). Runs on the composite's display-referred output; luma is
// dot(rgb, (0.299, 0.587, 0.114)) of each fetch, where 3.11 reads it from
// alpha (luma is linear in rgb, so it commutes with the bilinear fetch).
// `gpu/fxaa_reference.zig` is the same code on the CPU, and
// `gpu/post_fxaa_render_tests.zig` holds this pass to it pixel for pixel.
//
// Every fetch is `textureSampleLevel` (explicit level 0), which WGSL allows
// in non-uniform control flow — the search below branches per pixel.

struct FxaaVsOut {
    @builtin(position) clip_position: vec4<f32>,
    @location(0) uv: vec2<f32>,
};

@vertex
fn vs_fxaa(@builtin(vertex_index) vertex_index: u32) -> FxaaVsOut {
    let x = f32((vertex_index << 1u) & 2u);
    let y = f32(vertex_index & 2u);
    var out: FxaaVsOut;
    out.clip_position = vec4<f32>(x * 2.0 - 1.0, 1.0 - y * 2.0, 0.0, 1.0);
    out.uv = vec2<f32>(x, y);
    return out;
}

struct FxaaUniforms {
    // .xy = 1/width, 1/height of the source; .z subpix, .w edge threshold.
    rcp_frame: vec4<f32>,
    // .x edge threshold min.
    tuning: vec4<f32>,
};

@group(0) @binding(0) var<uniform> fxaa_params: FxaaUniforms;
@group(0) @binding(1) var fxaa_source: texture_2d<f32>;
@group(0) @binding(2) var fxaa_sampler: sampler;

fn fxaa_luma(rgb: vec3<f32>) -> f32 {
    return dot(rgb, vec3<f32>(0.299, 0.587, 0.114));
}

fn fxaa_top(pos: vec2<f32>) -> vec3<f32> {
    return textureSampleLevel(fxaa_source, fxaa_sampler, pos, 0.0).rgb;
}

@fragment
fn fs_fxaa(in: FxaaVsOut) -> @location(0) vec4<f32> {
    let rcp_frame = fxaa_params.rcp_frame.xy;
    let subpix = fxaa_params.rcp_frame.z;
    let edge_threshold = fxaa_params.rcp_frame.w;
    let edge_threshold_min = fxaa_params.tuning.x;
    // The pixel's own centre, as 3.11's `pos` (the interpolated uv is it).
    let texel = vec2<i32>(in.clip_position.xy);
    var pos_m = (vec2<f32>(texel) + 0.5) * rcp_frame;

    let rgby_m = textureSampleLevel(fxaa_source, fxaa_sampler, pos_m, 0.0).rgb;
    let luma_m = fxaa_luma(rgby_m);
    var luma_s = fxaa_luma(textureSampleLevel(fxaa_source, fxaa_sampler, pos_m, 0.0, vec2<i32>(0, 1)).rgb);
    let luma_e = fxaa_luma(textureSampleLevel(fxaa_source, fxaa_sampler, pos_m, 0.0, vec2<i32>(1, 0)).rgb);
    var luma_n = fxaa_luma(textureSampleLevel(fxaa_source, fxaa_sampler, pos_m, 0.0, vec2<i32>(0, -1)).rgb);
    let luma_w = fxaa_luma(textureSampleLevel(fxaa_source, fxaa_sampler, pos_m, 0.0, vec2<i32>(-1, 0)).rgb);

    let max_sm = max(luma_s, luma_m);
    let min_sm = min(luma_s, luma_m);
    let max_esm = max(luma_e, max_sm);
    let min_esm = min(luma_e, min_sm);
    let max_wn = max(luma_n, luma_w);
    let min_wn = min(luma_n, luma_w);
    let range_max = max(max_wn, max_esm);
    let range_min = min(min_wn, min_esm);
    let range_max_scaled = range_max * edge_threshold;
    let range = range_max - range_min;
    let range_max_clamped = max(edge_threshold_min, range_max_scaled);
    if (range < range_max_clamped) {
        return vec4<f32>(rgby_m, 1.0);
    }

    let luma_nw = fxaa_luma(textureSampleLevel(fxaa_source, fxaa_sampler, pos_m, 0.0, vec2<i32>(-1, -1)).rgb);
    let luma_se = fxaa_luma(textureSampleLevel(fxaa_source, fxaa_sampler, pos_m, 0.0, vec2<i32>(1, 1)).rgb);
    let luma_ne = fxaa_luma(textureSampleLevel(fxaa_source, fxaa_sampler, pos_m, 0.0, vec2<i32>(1, -1)).rgb);
    let luma_sw = fxaa_luma(textureSampleLevel(fxaa_source, fxaa_sampler, pos_m, 0.0, vec2<i32>(-1, 1)).rgb);

    let luma_ns = luma_n + luma_s;
    let luma_we = luma_w + luma_e;
    let subpix_rcp_range = 1.0 / range;
    let subpix_nswe = luma_ns + luma_we;
    let edge_horz1 = (-2.0 * luma_m) + luma_ns;
    let edge_vert1 = (-2.0 * luma_m) + luma_we;
    let luma_nese = luma_ne + luma_se;
    let luma_nwne = luma_nw + luma_ne;
    let edge_horz2 = (-2.0 * luma_e) + luma_nese;
    let edge_vert2 = (-2.0 * luma_n) + luma_nwne;
    let luma_nwsw = luma_nw + luma_sw;
    let luma_swse = luma_sw + luma_se;
    let edge_horz4 = (abs(edge_horz1) * 2.0) + abs(edge_horz2);
    let edge_vert4 = (abs(edge_vert1) * 2.0) + abs(edge_vert2);
    let edge_horz3 = (-2.0 * luma_w) + luma_nwsw;
    let edge_vert3 = (-2.0 * luma_s) + luma_swse;
    let edge_horz = abs(edge_horz3) + edge_horz4;
    let edge_vert = abs(edge_vert3) + edge_vert4;

    let subpix_nwswnese = luma_nwsw + luma_nese;
    var length_sign = rcp_frame.x;
    let horz_span = edge_horz >= edge_vert;
    let subpix_a = subpix_nswe * 2.0 + subpix_nwswnese;

    if (!horz_span) {
        luma_n = luma_w;
        luma_s = luma_e;
    } else {
        length_sign = rcp_frame.y;
    }
    let subpix_b = (subpix_a * (1.0 / 12.0)) - luma_m;

    let gradient_n = luma_n - luma_m;
    let gradient_s = luma_s - luma_m;
    var luma_nn = luma_n + luma_m;
    let luma_ss = luma_s + luma_m;
    let pair_n = abs(gradient_n) >= abs(gradient_s);
    let gradient = max(abs(gradient_n), abs(gradient_s));
    if (pair_n) {
        length_sign = -length_sign;
    }
    let subpix_c = saturate(abs(subpix_b) * subpix_rcp_range);

    var pos_b = pos_m;
    var off_np = vec2<f32>(rcp_frame.x, 0.0);
    if (!horz_span) {
        off_np = vec2<f32>(0.0, rcp_frame.y);
        pos_b.x = pos_b.x + length_sign * 0.5;
    } else {
        pos_b.y = pos_b.y + length_sign * 0.5;
    }

    var pos_n = pos_b - off_np * 1.0;
    var pos_p = pos_b + off_np * 1.0;
    let subpix_d = ((-2.0) * subpix_c) + 3.0;
    var luma_end_n = fxaa_luma(fxaa_top(pos_n));
    let subpix_e = subpix_c * subpix_c;
    var luma_end_p = fxaa_luma(fxaa_top(pos_p));

    if (!pair_n) {
        luma_nn = luma_ss;
    }
    let gradient_scaled = gradient * 1.0 / 4.0;
    let luma_mm = luma_m - luma_nn * 0.5;
    let subpix_f = subpix_d * subpix_e;
    let luma_mltzero = luma_mm < 0.0;

    luma_end_n = luma_end_n - luma_nn * 0.5;
    luma_end_p = luma_end_p - luma_nn * 0.5;
    var done_n = abs(luma_end_n) >= gradient_scaled;
    var done_p = abs(luma_end_p) >= gradient_scaled;
    if (!done_n) {
        pos_n = pos_n - off_np * 1.5;
    }
    var done_np = (!done_n) || (!done_p);
    if (!done_p) {
        pos_p = pos_p + off_np * 1.5;
    }

    // Preset 12's remaining steps, each only while an end is still searching.
    var steps = array<f32, 3>(2.0, 4.0, 12.0);
    for (var step_index: u32 = 0u; step_index < 3u; step_index = step_index + 1u) {
        if (!done_np) {
            break;
        }
        let step = steps[step_index];
        if (!done_n) {
            luma_end_n = fxaa_luma(fxaa_top(pos_n)) - luma_nn * 0.5;
        }
        if (!done_p) {
            luma_end_p = fxaa_luma(fxaa_top(pos_p)) - luma_nn * 0.5;
        }
        done_n = abs(luma_end_n) >= gradient_scaled;
        done_p = abs(luma_end_p) >= gradient_scaled;
        if (!done_n) {
            pos_n = pos_n - off_np * step;
        }
        done_np = (!done_n) || (!done_p);
        if (!done_p) {
            pos_p = pos_p + off_np * step;
        }
    }

    var dst_n = pos_m.x - pos_n.x;
    var dst_p = pos_p.x - pos_m.x;
    if (!horz_span) {
        dst_n = pos_m.y - pos_n.y;
        dst_p = pos_p.y - pos_m.y;
    }

    let good_span_n = (luma_end_n < 0.0) != luma_mltzero;
    let span_length = (dst_p + dst_n);
    let good_span_p = (luma_end_p < 0.0) != luma_mltzero;
    let span_length_rcp = 1.0 / span_length;

    let direction_n = dst_n < dst_p;
    let dst = min(dst_n, dst_p);
    let good_span = select(good_span_p, good_span_n, direction_n);
    let subpix_g = subpix_f * subpix_f;
    let pixel_offset = (dst * (-span_length_rcp)) + 0.5;
    let subpix_h = subpix_g * subpix;

    let pixel_offset_good = select(0.0, pixel_offset, good_span);
    let pixel_offset_subpix = max(pixel_offset_good, subpix_h);
    if (!horz_span) {
        pos_m.x = pos_m.x + pixel_offset_subpix * length_sign;
    } else {
        pos_m.y = pos_m.y + pixel_offset_subpix * length_sign;
    }
    return vec4<f32>(fxaa_top(pos_m), 1.0);
}
