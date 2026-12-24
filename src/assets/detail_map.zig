//! **A normal map for close up, and what each smaller level of it leaves out**
//! (docs/RENDERING.md → "Close and far").
//!
//! - Bumps too small for a pixel do not go away, they spread the light: from
//!   afar a gritty stone is dull, not polished. A smaller level holds how the
//!   bumps under a texel lean on average, which is hardly at all, and the grit
//!   would be gone with it.
//! - So every level keeps in blue how far the slopes under a texel are from
//!   their mean, and the shader adds that to the roughness (Toksvig 2005,
//!   "Mipmapping Normal Maps"; Olano and Baker 2010, "LEAN Mapping"). Red and
//!   green are the mean normal's x and y, as any normal map's.
//!
//! Pure: no GPU. Core tier.
const std = @import("std");
const mip_chain = @import("mip_chain.zig");

/// A steeper slope is a wall, or noise.
const steepest = 4;

/// What lies under one texel: the mean slope both ways, and the mean of its
/// square.
const Under = @Vector(3, f32);

/// Turn `chain`, a tangent-space normal map in RGBA8 with every level built,
/// into this. Its level 0 leaves nothing out.
pub fn spread(allocator: std.mem.Allocator, chain: *mip_chain.Chain) error{OutOfMemory}!void {
    std.debug.assert(chain.coding == .rgba8);
    const levels = chain.levels();
    if (levels.len == 0) return;
    const first = levels[0];
    // Two levels' worth, one read and one written: the larger is level 1's.
    const largest = @as(usize, mip_chain.halved(first.width)) * mip_chain.halved(first.height);
    const memory = try allocator.alloc(Under, largest * 2);
    defer allocator.free(memory);
    var above = memory[0..largest];
    var here = memory[largest..];
    for (levels[1..], levels[0 .. levels.len - 1], 0..) |level, wider, index| {
        for (0..level.height) |row| for (0..level.width) |column| {
            var under: Under = @splat(0);
            for ([_]usize{ row * 2, row * 2 + 1 }) |y| for ([_]usize{ column * 2, column * 2 + 1 }) |x| {
                const from = @min(y, wider.height - 1) * wider.width + @min(x, wider.width - 1);
                under += if (index == 0) slopeOf(wider.rgba[from * 4 ..][0..4].*) else above[from];
            };
            under /= @splat(4);
            here[row * level.width + column] = under;
            level.rgba[(row * level.width + column) * 4 ..][0..4].* = stored(under);
        };
        std.mem.swap([]Under, &above, &here);
    }
    // Last: the level under it is made of the picture as it came.
    for (0..@as(usize, first.width) * first.height) |index| {
        const texel = first.rgba[index * 4 ..][0..4];
        texel.* = stored(slopeOf(texel.*));
    }
}

fn slopeOf(texel: [4]u8) Under {
    var normal: [3]f32 = undefined;
    for (&normal, texel[0..3]) |*value, byte| value.* = @as(f32, @floatFromInt(byte)) / 127.5 - 1;
    const up = @max(normal[2], 1e-3);
    const across = std.math.clamp(normal[0] / up, -steepest, steepest);
    const down = std.math.clamp(normal[1] / up, -steepest, steepest);
    return .{ across, down, across * across + down * down };
}

fn stored(under: Under) [4]u8 {
    const long = @sqrt(under[0] * under[0] + under[1] * under[1] + 1);
    const left_out = @sqrt(@max(under[2] - under[0] * under[0] - under[1] * under[1], 0));
    return .{ byteOf((under[0] / long + 1) / 2), byteOf((under[1] / long + 1) / 2), byteOf(left_out), 255 };
}

fn byteOf(value: f32) u8 {
    return @intFromFloat(@round(std.math.clamp(value, 0, 1) * 255));
}

test {
    _ = @import("detail_map_tests.zig");
}
