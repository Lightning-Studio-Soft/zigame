//! **A picture in a few thousand texels, on the CPU**, for whoever has to know what is in
//! it once the picture itself is on the GPU: how much of a thing glows by the picture it
//! wears (`gpu/glow_share.zig`). It is one of the picture's own smaller levels, kept as it
//! was read, in a few kilobytes, and turned into numbers for the first who asks.
//!
//! Shared by those who hold it: the texture, and what is made from that.
const std = @import("std");
const mip_chain = @import("mip_chain.zig");
const block_decode = @import("../image/block_decode.zig");

const Allocator = std.mem.Allocator;

/// The most texels one has: 64 by 64, or a picture twice as wide as high at 128 by 64.
pub const most_texels = 8192;

pub const SmallPicture = struct {
    allocator: Allocator,
    holders: u32 = 1,
    width: u32,
    height: u32,
    coding: mip_chain.Coding,
    encoding: mip_chain.Encoding,
    bytes: []u8,
    /// `brightness`, once somebody asked.
    lights: ?[]f32 = null,
    /// A block of it can't be read: nobody tries again.
    damaged: bool = false,

    /// The largest level of `chain` that is small enough. Null when it has none, as a
    /// large picture without smaller levels, or no colours, or when there is no memory.
    pub fn of(allocator: Allocator, chain: *const mip_chain.Chain, encoding: mip_chain.Encoding) ?*SmallPicture {
        if (chain.coding != .rgba8 and chain.coding != .bc7) return null;
        const level = for (chain.levels()) |level| {
            if (@as(u64, level.width) * level.height <= most_texels) break level;
        } else return null;
        const self = allocator.create(SmallPicture) catch return null;
        const bytes = allocator.dupe(u8, level.rgba) catch {
            allocator.destroy(self);
            return null;
        };
        self.* = .{ .allocator = allocator, .width = level.width, .height = level.height, .coding = chain.coding, .encoding = encoding, .bytes = bytes };
        return self;
    }

    /// One more holds it, and lets go of it again with `release`.
    pub fn retain(self: *SmallPicture) *SmallPicture {
        self.holders += 1;
        return self;
    }

    pub fn release(self: *SmallPicture) void {
        self.holders -= 1;
        if (self.holders > 0) return;
        const allocator = self.allocator;
        allocator.free(self.bytes);
        if (self.lights) |lights| allocator.free(lights);
        allocator.destroy(self);
    }

    /// The brightest of each texel's three colours, linear, row by row. Null when there is
    /// no memory for it, or a block of it is damaged.
    pub fn brightness(self: *SmallPicture) ?[]const f32 {
        if (self.lights) |lights| return lights;
        if (self.damaged) return null;
        const lights = self.allocator.alloc(f32, @as(usize, self.width) * self.height) catch return null;
        const whole = switch (self.coding) {
            .bc7 => self.readBlocks(lights),
            else => self.readTexels(lights),
        };
        if (!whole) {
            self.allocator.free(lights);
            self.damaged = true;
            return null;
        }
        self.lights = lights;
        return lights;
    }

    fn readTexels(self: *const SmallPicture, lights: []f32) bool {
        for (lights, 0..) |*light, index| light.* = self.brightest(self.bytes[index * 4 ..][0..4].*);
        return true;
    }

    fn readBlocks(self: *const SmallPicture, lights: []f32) bool {
        const across = (self.width + 3) / 4;
        for (0..(self.height + 3) / 4) |row| for (0..across) |column| {
            const pixels = block_decode.decodeBc7(self.bytes[(row * across + column) * 16 ..][0..16]) orelse return false;
            for (pixels, 0..) |pixel, index| {
                const at = [2]usize{ column * 4 + index % 4, row * 4 + index / 4 };
                if (at[0] < self.width and at[1] < self.height) lights[at[1] * self.width + at[0]] = self.brightest(pixel);
            }
        };
        return true;
    }

    fn brightest(self: *const SmallPicture, pixel: [4]u8) f32 {
        return mip_chain.toLinear(@max(pixel[0], pixel[1], pixel[2]), self.encoding);
    }

    /// How bright `lights` is where a texture coordinate lies, the picture repeated.
    pub fn lightAt(self: *const SmallPicture, lights: []const f32, uv: [2]f32) f32 {
        const column = texelAt(uv[0], self.width);
        const row = texelAt(uv[1], self.height);
        return lights[row * self.width + column];
    }
};

fn texelAt(along: f32, texels: u32) usize {
    const inside = along - @floor(along);
    if (!(inside >= 0)) return 0;
    return @min(@as(usize, @intFromFloat(inside * @as(f32, @floatFromInt(texels)))), texels - 1);
}

test {
    _ = @import("small_picture_tests.zig");
}
