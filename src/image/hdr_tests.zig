//! The Radiance decoder against files built byte by byte: the three scanline
//! encodings, both orientations, the exposure, the box filter — and every way
//! a hostile or broken file is refused before it can allocate or read past its
//! end (docs/RENDERING.md → "Environment").
const std = @import("std");
const hdr = @import("hdr.zig");

const allocator = std.testing.allocator;

/// A header and a resolution line, as `encode` would write them.
fn headerFor(buffer: []u8, width: u32, height: u32) []const u8 {
    return std.fmt.bufPrint(buffer, "#?RADIANCE\nFORMAT=32-bit_rle_rgbe\n\n-Y {d} +X {d}\n", .{ height, width }) catch unreachable;
}

/// `count` RGB triples, each `value`.
fn filled(comptime count: usize, value: [3]f32) [count * 3]f32 {
    var out: [count * 3]f32 = undefined;
    for (0..count) |index| @memcpy(out[index * 3 ..][0..3], &value);
    return out;
}

test "RGBE: 128 at exponent 129 is exactly one, and an exponent of 0 is black" {
    try std.testing.expectEqual([3]f32{ 1, 0.5, 0 }, hdr.rgbeToFloat(.{ 128, 64, 0, 129 }));
    try std.testing.expectEqual([3]f32{ 0, 0, 0 }, hdr.rgbeToFloat(.{ 200, 200, 200, 0 }));
    // Round trip: the shared exponent keeps ~1 % of the brightest channel.
    const back = hdr.rgbeToFloat(hdr.floatToRgbe(.{ 3.5, 1.25, 0.02 }));
    try std.testing.expectApproxEqRel(@as(f32, 3.5), back[0], 0.01);
    try std.testing.expectApproxEqRel(@as(f32, 1.25), back[1], 0.01);
    try std.testing.expectApproxEqAbs(@as(f32, 0.02), back[2], 0.02);
    // A NaN or a negative channel is stored as nothing, never as garbage.
    try std.testing.expectEqual([4]u8{ 0, 0, 0, 0 }, hdr.floatToRgbe(.{ std.math.nan(f32), -1, 0 }));
}

test "a flat file decodes pixel for pixel, rows top to bottom" {
    var header_buffer: [64]u8 = undefined;
    const header = headerFor(&header_buffer, 2, 2);
    const pixels = [_]u8{
        128, 0, 0, 129, // (0,0) red 1
        0, 128, 0, 129, // (1,0) green 1
        0, 0, 128, 130, // (0,1) blue 2
        128, 128, 128, 128, // (1,1) grey 0.5
    };
    const bytes = try std.mem.concat(allocator, u8, &.{ header, &pixels });
    defer allocator.free(bytes);

    var image = try hdr.decode(allocator, bytes, .{});
    defer image.deinit(allocator);
    try std.testing.expectEqual(@as(u32, 2), image.width);
    try std.testing.expectEqual(@as(u32, 2), image.height);
    try std.testing.expectEqual([3]f32{ 1, 0, 0 }, image.at(0, 0));
    try std.testing.expectEqual([3]f32{ 0, 1, 0 }, image.at(1, 0));
    try std.testing.expectEqual([3]f32{ 0, 0, 2 }, image.at(0, 1));
    try std.testing.expectEqual([3]f32{ 0.5, 0.5, 0.5 }, image.at(1, 1));
}

test "run-length scanlines decode to the same pixels as flat ones" {
    // 40 wide so the encoder uses new-style RLE, with runs AND literals.
    const width = 40;
    const height = 3;
    var rgb: [width * height * 3]f32 = undefined;
    for (0..height) |row| {
        for (0..width) |column| {
            const index = (row * width + column) * 3;
            // Long runs on the left, a ramp (literals) on the right.
            const value: f32 = if (column < 20) 0.25 * @as(f32, @floatFromInt(row + 1)) else @as(f32, @floatFromInt(column)) * 0.1;
            rgb[index] = value;
            rgb[index + 1] = value * 0.5;
            rgb[index + 2] = 2.0;
        }
    }
    const flat = try hdr.encode(allocator, width, height, &rgb, .flat);
    defer allocator.free(flat);
    const rle = try hdr.encode(allocator, width, height, &rgb, .rle);
    defer allocator.free(rle);
    // The runs actually compressed something, so the RLE path really ran.
    try std.testing.expect(rle.len < flat.len);

    var from_flat = try hdr.decode(allocator, flat, .{});
    defer from_flat.deinit(allocator);
    var from_rle = try hdr.decode(allocator, rle, .{});
    defer from_rle.deinit(allocator);
    try std.testing.expectEqualSlices(f32, from_flat.pixels, from_rle.pixels);
    try std.testing.expectApproxEqRel(@as(f32, 0.75), from_rle.at(3, 2)[0], 0.01);
    try std.testing.expectApproxEqRel(@as(f32, 3.9), from_rle.at(39, 0)[0], 0.01);
}

test "an old-style run repeats the previous pixel" {
    var header_buffer: [64]u8 = undefined;
    const header = headerFor(&header_buffer, 5, 1);
    // One pixel, then `1, 1, 1, 4`: four more copies of it.
    const pixels = [_]u8{ 128, 64, 32, 129, 1, 1, 1, 4 };
    const bytes = try std.mem.concat(allocator, u8, &.{ header, &pixels });
    defer allocator.free(bytes);
    var image = try hdr.decode(allocator, bytes, .{});
    defer image.deinit(allocator);
    for (0..5) |column| try std.testing.expectEqual([3]f32{ 1, 0.5, 0.25 }, image.at(@intCast(column), 0));
}

test "+Y files are stored bottom-up and come out top-down" {
    const top = "#?RADIANCE\n\n+Y 2 +X 1\n";
    // The FIRST stored row is the bottom one.
    const pixels = [_]u8{ 0, 0, 128, 129, 128, 0, 0, 129 };
    const bytes = try std.mem.concat(allocator, u8, &.{ top, &pixels });
    defer allocator.free(bytes);
    var image = try hdr.decode(allocator, bytes, .{});
    defer image.deinit(allocator);
    try std.testing.expectEqual([3]f32{ 1, 0, 0 }, image.at(0, 0));
    try std.testing.expectEqual([3]f32{ 0, 0, 1 }, image.at(0, 1));
}

test "EXPOSURE is divided back out, and a missing FORMAT line is RGBE" {
    const top = "#?RGBE\n# a comment\nEXPOSURE=2\nSOFTWARE=hand\n\n-Y 1 +X 1\n";
    const bytes = try std.mem.concat(allocator, u8, &.{ top, &[_]u8{ 128, 128, 128, 130 } });
    defer allocator.free(bytes);
    var image = try hdr.decode(allocator, bytes, .{});
    defer image.deinit(allocator);
    // Stored 2.0, exposure 2: the radiance is 1.
    try std.testing.expectEqual([3]f32{ 1, 1, 1 }, image.at(0, 0));
}

test "max_output_width box-filters while decoding" {
    // 8 x 4, left half 0, right half 4: halved to 4 x 2, then quartered to 2 x 1.
    const width = 8;
    const height = 4;
    var rgb: [width * height * 3]f32 = undefined;
    for (0..height) |row| {
        for (0..width) |column| {
            const value: f32 = if (column < 4) 0 else 4;
            @memcpy(rgb[(row * width + column) * 3 ..][0..3], &[3]f32{ value, value, value });
        }
    }
    const bytes = try hdr.encode(allocator, width, height, &rgb, .rle);
    defer allocator.free(bytes);

    var half = try hdr.decode(allocator, bytes, .{ .max_output_width = 4 });
    defer half.deinit(allocator);
    try std.testing.expectEqual(@as(u32, 4), half.width);
    try std.testing.expectEqual(@as(u32, 2), half.height);
    try std.testing.expectEqual([3]f32{ 0, 0, 0 }, half.at(1, 1));
    try std.testing.expectEqual([3]f32{ 4, 4, 4 }, half.at(2, 0));

    var quarter = try hdr.decode(allocator, bytes, .{ .max_output_width = 2 });
    defer quarter.deinit(allocator);
    try std.testing.expectEqual(@as(u32, 2), quarter.width);
    try std.testing.expectEqual(@as(u32, 1), quarter.height);
    try std.testing.expectEqual([3]f32{ 4, 4, 4 }, quarter.at(1, 0));

    // A width that does not divide: 8 into 3 is a factor of 3, and the last
    // (two-pixel) block is averaged over two pixels, not three.
    var odd = try hdr.decode(allocator, bytes, .{ .max_output_width = 3 });
    defer odd.deinit(allocator);
    try std.testing.expectEqual(@as(u32, 3), odd.width);
    try std.testing.expectEqual([3]f32{ 4, 4, 4 }, odd.at(2, 0));
}

test "wrong header: not a Radiance file" {
    const png_signature = [_]u8{ 0x89, 'P', 'N', 'G', '\r', '\n', 0x1a, '\n' };
    try std.testing.expectError(error.NotRadiance, hdr.decode(allocator, &png_signature, .{}));
    try std.testing.expectError(error.NotRadiance, hdr.decode(allocator, "P6\n2 2\n255\n", .{}));
    try std.testing.expectError(error.Truncated, hdr.decode(allocator, "#", .{}));
    try std.testing.expect(!hdr.looksLikeHdr("RIFF"));
    try std.testing.expect(hdr.looksLikeHdr("#?RADIANCE\n"));
}

test "wrong header: XYZ pixels, a rotated image, a nonsense resolution" {
    try std.testing.expectError(error.UnsupportedFormat, hdr.parseHeader("#?RADIANCE\nFORMAT=32-bit_rle_xyze\n\n-Y 1 +X 1\n"));
    try std.testing.expectError(error.UnsupportedOrientation, hdr.parseHeader("#?RADIANCE\n\n+X 4 -Y 2\n"));
    try std.testing.expectError(error.UnsupportedOrientation, hdr.parseHeader("#?RADIANCE\n\n-Y 2 -X 4\n"));
    try std.testing.expectError(error.BadResolution, hdr.parseHeader("#?RADIANCE\n\n-Y 0 +X 4\n"));
    try std.testing.expectError(error.BadResolution, hdr.parseHeader("#?RADIANCE\n\n-Y two +X 4\n"));
    try std.testing.expectError(error.BadResolution, hdr.parseHeader("#?RADIANCE\n\n-Y 2\n"));
    try std.testing.expectError(error.BadResolution, hdr.parseHeader("#?RADIANCE\n\nwidth 4 height 2\n"));
    try std.testing.expectError(error.Malformed, hdr.parseHeader("#?RADIANCE\nEXPOSURE=0\n\n-Y 1 +X 1\n"));
    try std.testing.expectError(error.Malformed, hdr.parseHeader("#?RADIANCE\nEXPOSURE=nan\n\n-Y 1 +X 1\n"));
}

test "oversized: a side past the limit is refused before anything is allocated" {
    // `testing.failing_allocator` would fail any allocation: the refusal has
    // to come from the header alone.
    try std.testing.expectError(error.TooLarge, hdr.decode(std.testing.failing_allocator, "#?RADIANCE\n\n-Y 1 +X 16385\n", .{}));
    try std.testing.expectError(error.TooLarge, hdr.decode(std.testing.failing_allocator, "#?RADIANCE\n\n-Y 8193 +X 16\n", .{}));
    try std.testing.expectError(error.TooLarge, hdr.decode(std.testing.failing_allocator, "#?RADIANCE\n\n-Y 99999999999 +X 16\n", .{}));
    // A header that never ends is not read for ever.
    const endless = try allocator.alloc(u8, hdr.max_header_bytes + 64);
    defer allocator.free(endless);
    @memcpy(endless[0..11], "#?RADIANCE\n");
    for (endless[11..], 0..) |*byte, index| byte.* = if (index % 16 == 15) '\n' else 'x';
    try std.testing.expectError(error.Malformed, hdr.parseHeader(endless));
}

test "truncated: a file cut anywhere is an error, never a read past the end" {
    const width = 16;
    const height = 4;
    const rgb = filled(width * height, .{ 0.5, 1.5, 3.0 });
    // A ramp on one channel so the RLE has literals to cut through too.
    var mixed = rgb;
    for (0..width * height) |index| mixed[index * 3] = @as(f32, @floatFromInt(index % width)) * 0.3;
    for ([_]hdr.Compression{ .flat, .rle }) |compression| {
        const bytes = try hdr.encode(allocator, width, height, &mixed, compression);
        defer allocator.free(bytes);
        const header = try hdr.parseHeader(bytes);
        // Every cut between the end of the header and the last byte.
        var cut = header.data_offset;
        while (cut < bytes.len) : (cut += 1) {
            try std.testing.expectError(error.Truncated, hdr.decode(allocator, bytes[0..cut], .{}));
        }
        // And every cut inside the header.
        cut = 0;
        while (cut < header.data_offset) : (cut += 1) {
            if (hdr.decode(allocator, bytes[0..cut], .{})) |image| {
                var owned = image;
                owned.deinit(allocator);
                return error.TestUnexpectedResult;
            } else |_| {}
        }
    }
}

test "malformed runs: past the end of the line, zero-length, the wrong width" {
    var header_buffer: [64]u8 = undefined;
    const header = headerFor(&header_buffer, 8, 1);
    // A new-style run of 9 in an 8-wide line.
    const long_run = [_]u8{ 2, 2, 0, 8, 128 + 9, 7 };
    // A literal of 0 bytes.
    const empty_literal = [_]u8{ 2, 2, 0, 8, 0 };
    // A scanline announcing it is 9 wide.
    const wrong_width = [_]u8{ 2, 2, 0, 9, 128 + 8, 1, 128 + 8, 1, 128 + 8, 1, 128 + 8, 1 };
    // An old-style run with nothing before it to repeat.
    const orphan_run = [_]u8{ 1, 1, 1, 8 };
    for ([_][]const u8{ &long_run, &empty_literal, &wrong_width, &orphan_run }) |pixels| {
        const bytes = try std.mem.concat(allocator, u8, &.{ header, pixels });
        defer allocator.free(bytes);
        try std.testing.expectError(error.Malformed, hdr.decode(allocator, bytes, .{}));
    }
}

test "encode refuses what decode would refuse" {
    const one = [_]f32{ 1, 1, 1 };
    try std.testing.expectError(error.BadResolution, hdr.encode(allocator, 0, 1, &.{}, .flat));
    try std.testing.expectError(error.BadResolution, hdr.encode(allocator, 2, 1, &one, .flat));
    try std.testing.expectError(error.TooLarge, hdr.encode(allocator, hdr.max_width + 1, 1, &one, .flat));
}

test "the fixtures' sky.hdr is a 2:1 panorama with a sun brighter than white" {
    const fixtures = @import("../assets/fixtures.zig");
    const bytes = try fixtures.skyHdr(allocator, 128);
    defer allocator.free(bytes);
    var image = try hdr.decode(allocator, bytes, .{});
    defer image.deinit(allocator);
    try std.testing.expectEqual(@as(u32, 128), image.width);
    try std.testing.expectEqual(@as(u32, 64), image.height);
    var brightest: f32 = 0;
    for (image.pixels) |value| brightest = @max(brightest, value);
    try std.testing.expect(brightest > 10);
    // The zenith row is blue, the ground rows dark.
    const top = image.at(64, 0);
    try std.testing.expect(top[2] > top[0]);
    try std.testing.expect(image.at(64, 63)[0] < 0.1);
}
