//! The `.cube` reader as numbers: the warm fixture parses to the function it
//! was written from, the trilinear sample lands between entries, the RGBA8
//! bytes are in texture order, and every malformed file is refused with its
//! line.
const std = @import("std");
const cube_lut = @import("cube_lut.zig");
const toon_fixtures = @import("toon_fixtures.zig");

const testing = std.testing;
const allocator = testing.allocator;

test "the warm .cube parses: size, domain, corner entries, a grey warmed" {
    const text = try toon_fixtures.warmCube(allocator, 8);
    defer allocator.free(text);
    var lut = try cube_lut.parse(allocator, text, null);
    defer lut.deinit();
    try testing.expectEqual(@as(u32, 8), lut.size);
    try testing.expectEqual(@as(usize, 8 * 8 * 8 * 3), lut.rgb.len);
    // Black stays black; white keeps green, clamps red and lowers blue.
    const black = lut.at(0, 0, 0);
    try testing.expectEqual(@as(f32, 0), black[0] + black[1] + black[2]);
    const white = lut.at(7, 7, 7);
    try testing.expectApproxEqAbs(@as(f32, 1.0), white[0], 1e-5);
    try testing.expectApproxEqAbs(@as(f32, 1.0), white[1], 1e-5);
    try testing.expectApproxEqAbs(toon_fixtures.warm_blue_gain, white[2], 1e-5);
    // A mid grey, sampled between entries, is what the fixture's function says.
    const grey = lut.sample(.{ 0.5, 0.5, 0.5 });
    const want = toon_fixtures.warmAt(.{ 0.5, 0.5, 0.5 });
    for (0..3) |channel| try testing.expectApproxEqAbs(want[channel], grey[channel], 0.02);
    // Red varies fastest: entry (1, 0, 0) is red 1/7, not green.
    const first_red = lut.at(1, 0, 0);
    try testing.expect(first_red[0] > 0.1 and first_red[1] == 0);
}

test "toRgba8 is texture order with opaque alpha" {
    const text = try toon_fixtures.warmCube(allocator, 2);
    defer allocator.free(text);
    var lut = try cube_lut.parse(allocator, text, null);
    defer lut.deinit();
    const bytes = try lut.toRgba8(allocator);
    defer allocator.free(bytes);
    try testing.expectEqual(@as(usize, 8 * 4), bytes.len);
    // Entry 1 is red = 1: (255, 0, 0, 255) after the red gain clamps.
    try testing.expectEqual([4]u8{ 255, 0, 0, 255 }, bytes[4..8].*);
    // Entry 4 is blue = 1: blue lowered by the gain.
    const blue: u8 = @intFromFloat(@round(toon_fixtures.warm_blue_gain * 255.0));
    try testing.expectEqual([4]u8{ 0, 0, blue, 255 }, bytes[16..20].*);
}

test "a domain other than 0..1 is honoured by sample" {
    const text = "LUT_3D_SIZE 2\nDOMAIN_MIN 0 0 0\nDOMAIN_MAX 2 2 2\n0 0 0\n1 0 0\n0 1 0\n1 1 0\n0 0 1\n1 0 1\n0 1 1\n1 1 1\n";
    var lut = try cube_lut.parse(allocator, text, null);
    defer lut.deinit();
    const half = lut.sample(.{ 1, 1, 1 });
    for (0..3) |channel| try testing.expectApproxEqAbs(@as(f32, 0.5), half[channel], 1e-5);
}

test "malformed files are refused with their line" {
    var diag = cube_lut.Diag{};
    try testing.expectError(error.InvalidSize, cube_lut.parse(allocator, "TITLE \"x\"\n0 0 0\n", &diag));
    try testing.expectEqual(@as(usize, 2), diag.line);
    try testing.expectError(error.Unsupported, cube_lut.parse(allocator, "LUT_1D_SIZE 4\n", &diag));
    try testing.expectError(error.InvalidSize, cube_lut.parse(allocator, "LUT_3D_SIZE 1\n", &diag));
    try testing.expectError(error.InvalidSize, cube_lut.parse(allocator, "LUT_3D_SIZE 4096\n", &diag));
    try testing.expectError(error.InvalidRow, cube_lut.parse(allocator, "LUT_3D_SIZE 2\n0 0 0\n0 0\n", &diag));
    try testing.expectEqual(@as(usize, 3), diag.line);
    try testing.expectError(error.InvalidRow, cube_lut.parse(allocator, "LUT_3D_SIZE 2\n0 0 zero\n", &diag));
    try testing.expectError(error.InvalidRow, cube_lut.parse(allocator, "LUT_3D_SIZE 2\nnan 0 0\n", &diag));
    try testing.expectError(error.Truncated, cube_lut.parse(allocator, "LUT_3D_SIZE 2\n0 0 0\n1 0 0\n", &diag));
    try testing.expect(std.mem.indexOf(u8, diag.message(), "needs 8") != null);
    try testing.expectError(error.InvalidSize, cube_lut.parse(allocator, "", &diag));
}

test "adversarial-b3: cube_lut.parse refuses inputs larger than max_bytes instead of truncating" {
    const oversized = try allocator.alloc(u8, cube_lut.max_bytes + 64);
    defer allocator.free(oversized);
    @memset(oversized, '\n');
    const valid = "LUT_3D_SIZE 2\n0 0 0\n1 0 0\n0 1 0\n1 1 0\n0 0 1\n1 0 1\n0 1 1\n1 1 1\n";
    @memcpy(oversized[0..valid.len], valid);
    var diag = cube_lut.Diag{};
    try testing.expectError(error.InvalidSize, cube_lut.parse(allocator, oversized, &diag));
}

test "adversarial-b3: cube_lut refuses duplicate LUT_3D_SIZE and stays finite on huge domains" {
    // Two LUT_3D_SIZE lines: previously kept 27 rows while reporting size 2.
    var diag = cube_lut.Diag{};
    const dup = "LUT_3D_SIZE 2\n0 0 0\n1 0 0\n0 1 0\n1 1 0\n0 0 1\n1 0 1\n0 1 1\n1 1 1\nLUT_3D_SIZE 3\n";
    try testing.expectError(error.InvalidSize, cube_lut.parse(allocator, dup, &diag));

    // A domain whose span overflows f32 previously produced +inf/+inf = NaN and panicked @intFromFloat.
    const huge_domain = "LUT_3D_SIZE 2\nDOMAIN_MIN -3e38 -3e38 -3e38\nDOMAIN_MAX 3e38 3e38 3e38\n0 0 0\n1 0 0\n0 1 0\n1 1 0\n0 0 1\n1 0 1\n0 1 1\n1 1 1\n";
    var lut = try cube_lut.parse(allocator, huge_domain, &diag);
    defer lut.deinit();
    const out = lut.sample(.{ 1e38, -1e38, std.math.nan(f32) });
    for (out) |lane| try testing.expect(std.math.isFinite(lane));
}
