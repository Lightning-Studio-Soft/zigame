//! Fuzz target: an Adobe `.cube` 3D colour LUT (`assets/cube_lut.zig`) — a
//! grading file read by `zigame check` and the composite pass. What parses is
//! sampled across corners and out-of-range colours and converted to RGBA8
//! upload bytes.
const std = @import("std");
const fuzz = @import("../fuzz.zig");
const common = @import("common.zig");
const cube_lut = @import("../../assets/cube_lut.zig");

const Allocator = std.mem.Allocator;
const Target = fuzz.Target;

/// An Adobe `.cube` 3D LUT (`assets/cube_lut.zig`).
pub const target = Target{
    .name = "cube_lut",
    .format = .text,
    .run = runCubeLut,
    .dictionary = &.{
        "TITLE",      "LUT_3D_SIZE", "LUT_1D_SIZE", "DOMAIN_MIN",
        "DOMAIN_MAX", "0.0",         "1.0",         "-1.0",
        "2",          "17",          "33",          "65",
        "66",         "1e38",        "-1e38",       "nan",
        "inf",        "\n",
    },
};

fn runCubeLut(allocator: Allocator, input: []const u8) anyerror!void {
    var diag: cube_lut.Diag = .{};
    var lut = try cube_lut.parse(allocator, input, &diag);
    defer lut.deinit();

    const expected_rgb = @as(usize, lut.size) * lut.size * lut.size * 3;
    if (lut.rgb.len != expected_rgb) {
        return common.oracle("cube_lut: parsed rgb length does not match size^3 * 3", input, "");
    }
    const probes = [_][3]f32{
        .{ 0.0, 0.0, 0.0 },
        .{ 0.5, 0.25, 0.75 },
        .{ 1.0, 1.0, 1.0 },
        .{ -1.0, 2.0, 1e38 },
    };
    for (probes) |probe| {
        const colour = lut.sample(probe);
        for (colour) |lane| {
            if (!std.math.isFinite(lane)) {
                return common.oracle("cube_lut: sample returned a non-finite lane", input, "");
            }
        }
    }
    const rgba = try lut.toRgba8(allocator);
    defer allocator.free(rgba);
    if (rgba.len != @as(usize, lut.size) * lut.size * lut.size * 4) {
        return common.oracle("cube_lut: toRgba8 length does not match size^3 * 4", input, "");
    }
}
