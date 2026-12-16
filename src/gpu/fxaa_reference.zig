//! The reference FXAA the renderer's pass is measured against
//! (docs/RENDERING.md → "Post-processing" → "FXAA"): NVIDIA FXAA 3.11 by
//! Timothy Lottes (2011), `FxaaPixelShader`'s PC quality path at its default
//! preset 12 (five search steps: 1.0, 1.5, 2.0, 4.0, 12.0) with its default
//! tuning (subpix 0.75, edge threshold 0.166, edge threshold min 0.0833),
//! transliterated line for line on the CPU — every `FxaaTexTop` a bilinear
//! fetch at a texture coordinate, every `FxaaTexOff` the texel at an integer
//! offset — so `shaders/fxaa.wgsl` can be compared with it pixel for pixel on
//! the same input.
//!
//! Luma is `dot(rgb, (0.299, 0.587, 0.114))` of the fetched (display-referred)
//! colour, computed where 3.11 would read it from alpha: luma is linear in rgb,
//! so it commutes with the bilinear fetch exactly.
const std = @import("std");

/// FXAA 3.11's three tuning knobs, at their documented defaults.
pub const Settings = struct {
    /// How much sub-pixel aliasing to remove (1.0 upper limit, 0.75 default).
    subpix: f32 = 0.75,
    /// The minimum local contrast, relative to the brightest neighbour, an
    /// edge needs (0.166 default).
    edge_threshold: f32 = 0.166,
    /// Below this absolute contrast nothing is processed (0.0833 default).
    edge_threshold_min: f32 = 0.0833,
};

/// The comparisons one pixel's evaluation made that landed on their
/// threshold. FXAA branches on comparisons that flat colours land EXACTLY on —
/// a span end fetching 72.25/255 against a gradient threshold of 52.25/255, a
/// span that runs out with its end luma at exactly 0 — and there the answer
/// depends on the last bit of rounding, which no two implementations share (a
/// GPU's bilinear unit and fused multiply-adds; the two ends of one span can
/// round opposite ways). Every such comparison is numbered in the order it is
/// met (`ties`), and bit i of `flip` makes tie i go the other way — so
/// `answers` can list every result FXAA may legitimately give for a pixel.
pub const Probe = struct {
    /// How many near-tie comparisons the evaluation met.
    ties: u32 = 0,
    /// Which of them (by order met) to decide the other way.
    flip: u32 = 0,

    /// How close a comparison has to be to count as a tie: relative to the
    /// values, plus an absolute floor for comparisons against zero. An exact
    /// tie computed in f32 through FXAA's sums lands within ~2e-5 of its
    /// threshold (measured); the smallest real luma step between two 8-bit
    /// colours is 0.114/255 = 4.5e-4, twenty times more than this ever flags
    /// at FXAA's thresholds, so only genuine ties are named.
    const relative: f32 = 1e-4;
    const absolute: f32 = 1e-5;

    /// `result`, unless `left` and `right` are a near tie this probe was
    /// told to flip.
    fn decide(self: ?*Probe, result: bool, left: f32, right: f32) bool {
        const probe = self orelse return result;
        if (@abs(left - right) > relative * @max(@abs(left), @abs(right)) + absolute) return result;
        const index = probe.ties;
        probe.ties += 1;
        if (index < 32 and (probe.flip >> @intCast(index)) & 1 == 1) return !result;
        return result;
    }

    /// `left >= right`, as the probe decides a near tie.
    fn atLeast(self: ?*Probe, left: f32, right: f32) bool {
        return decide(self, left >= right, left, right);
    }

    /// `left < right`, as the probe decides a near tie.
    fn below(self: ?*Probe, left: f32, right: f32) bool {
        return decide(self, left < right, left, right);
    }
};

/// Every result FXAA may give for one pixel: its own, and the ones each way of
/// deciding its near ties gives (up to 2^8 combinations of the first eight).
pub const Answers = struct {
    list: [16][3]u8 = undefined,
    count: usize = 0,

    /// Whether `rgb` is one of them, within `tolerance` per channel.
    pub fn contains(self: *const Answers, rgb: [3]u8, tolerance: u8) bool {
        for (self.list[0..self.count]) |answer| {
            var close = true;
            for (0..3) |channel| {
                if (@abs(@as(i32, answer[channel]) - @as(i32, rgb[channel])) > tolerance) close = false;
            }
            if (close) return true;
        }
        return false;
    }

    fn add(self: *Answers, rgb: [3]u8) void {
        if (self.contains(rgb, 0) or self.count == self.list.len) return;
        self.list[self.count] = rgb;
        self.count += 1;
    }
};

fn quantize(rgb: [3]f32) [3]u8 {
    var out: [3]u8 = undefined;
    for (0..3) |channel| out[channel] = @intFromFloat(@round(std.math.clamp(rgb[channel], 0, 1) * 255.0));
    return out;
}

/// `answers` for the pixel at (`column`, `row`).
pub fn answers(image: Image, column: i64, row: i64, settings: Settings) Answers {
    var result: Answers = .{};
    var first: Probe = .{};
    result.add(quantize(pixelProbed(image, column, row, settings, &first)));
    const combinations = @as(u32, 1) << @intCast(@min(first.ties, 8));
    var flip: u32 = 1;
    while (flip < combinations) : (flip += 1) {
        var probe: Probe = .{ .flip = flip };
        result.add(quantize(pixelProbed(image, column, row, settings, &probe)));
    }
    return result;
}

/// Preset 12's search steps (`FXAA_QUALITY__P0` … `P4`).
pub const quality_steps = [_]f32{ 1.0, 1.5, 2.0, 4.0, 12.0 };

/// A tightly packed RGBA8 image.
pub const Image = struct {
    pixels: []const u8,
    width: u32,
    height: u32,

    fn texel(self: Image, x: i64, y: i64) [3]f32 {
        const column: usize = @intCast(std.math.clamp(x, 0, @as(i64, self.width) - 1));
        const row: usize = @intCast(std.math.clamp(y, 0, @as(i64, self.height) - 1));
        const index = (row * self.width + column) * 4;
        return .{
            @as(f32, @floatFromInt(self.pixels[index])) / 255.0,
            @as(f32, @floatFromInt(self.pixels[index + 1])) / 255.0,
            @as(f32, @floatFromInt(self.pixels[index + 2])) / 255.0,
        };
    }

    /// `FxaaTexTop`: a clamp-to-edge bilinear fetch at texture coordinate `uv`.
    fn fetch(self: Image, uv: [2]f32) [3]f32 {
        const tx = uv[0] * @as(f32, @floatFromInt(self.width)) - 0.5;
        const ty = uv[1] * @as(f32, @floatFromInt(self.height)) - 0.5;
        const x0 = @floor(tx);
        const y0 = @floor(ty);
        const fx = tx - x0;
        const fy = ty - y0;
        const ix: i64 = @intFromFloat(x0);
        const iy: i64 = @intFromFloat(y0);
        const a = self.texel(ix, iy);
        const b = self.texel(ix + 1, iy);
        const c = self.texel(ix, iy + 1);
        const d = self.texel(ix + 1, iy + 1);
        var out: [3]f32 = undefined;
        for (0..3) |channel| {
            const top = a[channel] + (b[channel] - a[channel]) * fx;
            const bottom = c[channel] + (d[channel] - c[channel]) * fx;
            out[channel] = top + (bottom - top) * fy;
        }
        return out;
    }
};

/// The luma FXAA judges edges by.
pub fn luma(rgb: [3]f32) f32 {
    return rgb[0] * 0.299 + rgb[1] * 0.587 + rgb[2] * 0.114;
}

/// FXAA 3.11 over `image`; the caller owns the RGBA8 result (alpha 255).
pub fn apply(allocator: std.mem.Allocator, image: Image, settings: Settings) ![]u8 {
    const out = try allocator.alloc(u8, @as(usize, image.width) * image.height * 4);
    for (0..image.height) |row| {
        for (0..image.width) |column| {
            const rgb = quantize(pixel(image, @intCast(column), @intCast(row), settings));
            const index = (row * image.width + column) * 4;
            @memcpy(out[index..][0..3], &rgb);
            out[index + 3] = 255;
        }
    }
    return out;
}

/// `FxaaPixelShader`'s quality path for the pixel at (`column`, `row`).
pub fn pixel(image: Image, column: i64, row: i64, settings: Settings) [3]f32 {
    return pixelProbed(image, column, row, settings, null);
}

/// `pixel`, with its near-tie comparisons counted and decided by `probe`.
pub fn pixelProbed(image: Image, column: i64, row: i64, settings: Settings, probe: ?*Probe) [3]f32 {
    const rcp_x = 1.0 / @as(f32, @floatFromInt(image.width));
    const rcp_y = 1.0 / @as(f32, @floatFromInt(image.height));
    var pos_m = [2]f32{ (@as(f32, @floatFromInt(column)) + 0.5) * rcp_x, (@as(f32, @floatFromInt(row)) + 0.5) * rcp_y };

    const rgby_m = image.texel(column, row);
    const luma_m = luma(rgby_m);
    var luma_s = luma(image.texel(column, row + 1));
    const luma_e = luma(image.texel(column + 1, row));
    var luma_n = luma(image.texel(column, row - 1));
    const luma_w = luma(image.texel(column - 1, row));

    const max_sm = @max(luma_s, luma_m);
    const min_sm = @min(luma_s, luma_m);
    const max_esm = @max(luma_e, max_sm);
    const min_esm = @min(luma_e, min_sm);
    const max_wn = @max(luma_n, luma_w);
    const min_wn = @min(luma_n, luma_w);
    const range_max = @max(max_wn, max_esm);
    const range_min = @min(min_wn, min_esm);
    const range_max_scaled = range_max * settings.edge_threshold;
    const range = range_max - range_min;
    const range_max_clamped = @max(settings.edge_threshold_min, range_max_scaled);
    if (Probe.below(probe, range, range_max_clamped)) return rgby_m;

    const luma_nw = luma(image.texel(column - 1, row - 1));
    const luma_se = luma(image.texel(column + 1, row + 1));
    const luma_ne = luma(image.texel(column + 1, row - 1));
    const luma_sw = luma(image.texel(column - 1, row + 1));

    const luma_ns = luma_n + luma_s;
    const luma_we = luma_w + luma_e;
    const subpix_rcp_range = 1.0 / range;
    const subpix_nswe = luma_ns + luma_we;
    const edge_horz1 = (-2.0 * luma_m) + luma_ns;
    const edge_vert1 = (-2.0 * luma_m) + luma_we;
    const luma_nese = luma_ne + luma_se;
    const luma_nwne = luma_nw + luma_ne;
    const edge_horz2 = (-2.0 * luma_e) + luma_nese;
    const edge_vert2 = (-2.0 * luma_n) + luma_nwne;
    const luma_nwsw = luma_nw + luma_sw;
    const luma_swse = luma_sw + luma_se;
    const edge_horz4 = (@abs(edge_horz1) * 2.0) + @abs(edge_horz2);
    const edge_vert4 = (@abs(edge_vert1) * 2.0) + @abs(edge_vert2);
    const edge_horz3 = (-2.0 * luma_w) + luma_nwsw;
    const edge_vert3 = (-2.0 * luma_s) + luma_swse;
    const edge_horz = @abs(edge_horz3) + edge_horz4;
    const edge_vert = @abs(edge_vert3) + edge_vert4;

    const subpix_nwswnese = luma_nwsw + luma_nese;
    var length_sign = rcp_x;
    const horz_span = Probe.atLeast(probe, edge_horz, edge_vert);
    const subpix_a = subpix_nswe * 2.0 + subpix_nwswnese;

    if (!horz_span) luma_n = luma_w;
    if (!horz_span) luma_s = luma_e;
    if (horz_span) length_sign = rcp_y;
    const subpix_b = (subpix_a * (1.0 / 12.0)) - luma_m;

    const gradient_n = luma_n - luma_m;
    const gradient_s = luma_s - luma_m;
    var luma_nn = luma_n + luma_m;
    const luma_ss = luma_s + luma_m;
    const pair_n = Probe.atLeast(probe, @abs(gradient_n), @abs(gradient_s));
    const gradient = @max(@abs(gradient_n), @abs(gradient_s));
    if (pair_n) length_sign = -length_sign;
    const subpix_c = std.math.clamp(@abs(subpix_b) * subpix_rcp_range, 0.0, 1.0);

    var pos_b = pos_m;
    const off_np = [2]f32{ if (!horz_span) 0.0 else rcp_x, if (horz_span) 0.0 else rcp_y };
    if (!horz_span) pos_b[0] += length_sign * 0.5;
    if (horz_span) pos_b[1] += length_sign * 0.5;

    var pos_n = [2]f32{ pos_b[0] - off_np[0] * quality_steps[0], pos_b[1] - off_np[1] * quality_steps[0] };
    var pos_p = [2]f32{ pos_b[0] + off_np[0] * quality_steps[0], pos_b[1] + off_np[1] * quality_steps[0] };
    const subpix_d = ((-2.0) * subpix_c) + 3.0;
    var luma_end_n = luma(image.fetch(pos_n));
    const subpix_e = subpix_c * subpix_c;
    var luma_end_p = luma(image.fetch(pos_p));

    if (!pair_n) luma_nn = luma_ss;
    const gradient_scaled = gradient * 1.0 / 4.0;
    const luma_mm = luma_m - luma_nn * 0.5;
    const subpix_f = subpix_d * subpix_e;
    const luma_mltzero = Probe.below(probe, luma_mm, 0.0);

    luma_end_n -= luma_nn * 0.5;
    luma_end_p -= luma_nn * 0.5;
    var done_n = Probe.atLeast(probe, @abs(luma_end_n), gradient_scaled);
    var done_p = Probe.atLeast(probe, @abs(luma_end_p), gradient_scaled);
    if (!done_n) {
        pos_n[0] -= off_np[0] * quality_steps[1];
        pos_n[1] -= off_np[1] * quality_steps[1];
    }
    var done_np = (!done_n) or (!done_p);
    if (!done_p) {
        pos_p[0] += off_np[0] * quality_steps[1];
        pos_p[1] += off_np[1] * quality_steps[1];
    }

    // Steps 2 .. 4, each only while an end is still searching.
    for (quality_steps[2..]) |step| {
        if (!done_np) break;
        if (!done_n) luma_end_n = luma(image.fetch(pos_n));
        if (!done_p) luma_end_p = luma(image.fetch(pos_p));
        if (!done_n) luma_end_n = luma_end_n - luma_nn * 0.5;
        if (!done_p) luma_end_p = luma_end_p - luma_nn * 0.5;
        if (!done_n) done_n = Probe.atLeast(probe, @abs(luma_end_n), gradient_scaled);
        if (!done_p) done_p = Probe.atLeast(probe, @abs(luma_end_p), gradient_scaled);
        if (!done_n) {
            pos_n[0] -= off_np[0] * step;
            pos_n[1] -= off_np[1] * step;
        }
        done_np = (!done_n) or (!done_p);
        if (!done_p) {
            pos_p[0] += off_np[0] * step;
            pos_p[1] += off_np[1] * step;
        }
    }

    var dst_n = pos_m[0] - pos_n[0];
    var dst_p = pos_p[0] - pos_m[0];
    if (!horz_span) dst_n = pos_m[1] - pos_n[1];
    if (!horz_span) dst_p = pos_p[1] - pos_m[1];

    const good_span_n = Probe.below(probe, luma_end_n, 0.0) != luma_mltzero;
    const span_length = (dst_p + dst_n);
    const good_span_p = Probe.below(probe, luma_end_p, 0.0) != luma_mltzero;
    const span_length_rcp = 1.0 / span_length;

    const direction_n = Probe.below(probe, dst_n, dst_p);
    const dst = @min(dst_n, dst_p);
    const good_span = if (direction_n) good_span_n else good_span_p;
    const subpix_g = subpix_f * subpix_f;
    const pixel_offset = (dst * (-span_length_rcp)) + 0.5;
    const subpix_h = subpix_g * settings.subpix;

    const pixel_offset_good = if (good_span) pixel_offset else 0.0;
    const pixel_offset_subpix = @max(pixel_offset_good, subpix_h);
    if (!horz_span) pos_m[0] += pixel_offset_subpix * length_sign;
    if (horz_span) pos_m[1] += pixel_offset_subpix * length_sign;
    return image.fetch(pos_m);
}

test {
    _ = @import("fxaa_reference_tests.zig");
}
