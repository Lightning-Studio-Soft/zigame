//! The pictures of one material's layers, ready for the GPU (docs/RENDERING.md
//! → "Surface layers"): a shader stage reads at most sixteen textures and a
//! plain surface's take thirteen, so the fourteen maps the layers may have go
//! into two texture arrays, the colours in one and the numbers in the other.
//! An array's pictures are one size, so a smaller one is stretched.
//!
//! Core layer: no GPU, no C.
const std = @import("std");
const gltf = @import("gltf.zig");
const gltf_material = @import("gltf_material.zig");
const mip_chain = @import("mip_chain.zig");
const surface_layers = @import("surface_layers.zig");
const texture_cook = @import("texture_cook.zig");

const Allocator = std.mem.Allocator;
const Map = gltf_material.Map;

/// Pictures one array can hold, as many as the shader's code for a map can
/// name (`LayerParams`).
pub const max_pictures = 15;

/// The decoded pictures of a model's images, level 0 only, kept while its
/// materials' arrays are made from them.
pub const Pictures = struct {
    ctx: *anyopaque,
    /// Image `index` as RGBA8, or null for one that cannot be shown.
    pictureFn: *const fn (ctx: *anyopaque, index: u32) ?mip_chain.Level,
};

pub const LayerMaps = struct {
    colors: []mip_chain.Chain = &.{},
    numbers: []mip_chain.Chain = &.{},
    /// Which picture of its array each map is.
    layer: std.EnumArray(Map, ?u4) = .initFill(null),

    pub fn deinit(self: *LayerMaps, allocator: Allocator) void {
        for (self.colors) |*chain| chain.deinit(allocator);
        for (self.numbers) |*chain| chain.deinit(allocator);
        allocator.free(self.colors);
        allocator.free(self.numbers);
        self.* = undefined;
    }

    /// The arrays of `material`, or null when its layers read no picture.
    pub fn build(allocator: Allocator, material: *const gltf.Material, pictures: Pictures, mips: bool) error{OutOfMemory}!?LayerMaps {
        var out = LayerMaps{};
        errdefer out.deinit(allocator);
        out.colors = try out.array(allocator, material, pictures, mips, .srgb);
        out.numbers = try out.array(allocator, material, pictures, mips, .linear);
        if (out.colors.len + out.numbers.len == 0) return null;
        return out;
    }

    /// What each picture of `numbers` holds.
    pub fn numberRoles(self: *const LayerMaps) [max_pictures]texture_cook.Role {
        var roles: [max_pictures]texture_cook.Role = @splat(.numbers);
        if (self.layer.get(.clearcoat_normal)) |index| roles[index] = .whole_normal;
        return roles;
    }

    /// The pictures of the maps in one colour space, each once.
    fn array(self: *LayerMaps, allocator: Allocator, material: *const gltf.Material, pictures: Pictures, mips: bool, encoding: mip_chain.Encoding) error{OutOfMemory}![]mip_chain.Chain {
        var images: [max_pictures]u32 = undefined;
        var sources: [max_pictures]mip_chain.Level = undefined;
        var count: u4 = 0;
        var width: u32 = 1;
        var height: u32 = 1;
        for (surface_layers.Layer.named_maps) |named| {
            if (named.map.isColor() != (encoding == .srgb)) continue;
            const image = material.imageOf(named.map) orelse continue;
            if (std.mem.indexOfScalar(u32, images[0..count], image)) |known| {
                self.layer.set(named.map, @intCast(known));
                continue;
            }
            const picture = pictures.pictureFn(pictures.ctx, image) orelse continue;
            if (count == max_pictures) break;
            images[count] = image;
            sources[count] = picture;
            width = @max(width, picture.width);
            height = @max(height, picture.height);
            self.layer.set(named.map, count);
            count += 1;
        }
        if (count == 0) return &.{};
        const chains = try allocator.alloc(mip_chain.Chain, count);
        var built: usize = 0;
        errdefer {
            for (chains[0..built]) |*chain| chain.deinit(allocator);
            allocator.free(chains);
        }
        for (chains, sources[0..count]) |*chain, source| {
            const rgba = try stretched(allocator, source, width, height);
            chain.* = try mip_chain.build(allocator, rgba, width, height, encoding, mips);
            built += 1;
        }
        return chains;
    }
};

/// `source` at `width` x `height`, blended between its pixels and across
/// its edges (a map repeats).
fn stretched(allocator: Allocator, source: mip_chain.Level, width: u32, height: u32) error{OutOfMemory}![]u8 {
    if (source.width == width and source.height == height) return allocator.dupe(u8, source.rgba);
    const out = try allocator.alloc(u8, @as(usize, width) * height * 4);
    for (0..height) |row| {
        const y = Span.of(row, height, source.height);
        for (0..width) |column| {
            const x = Span.of(column, width, source.width);
            const corners = [4]usize{ y.low * source.width + x.low, y.low * source.width + x.high, y.high * source.width + x.low, y.high * source.width + x.high };
            const weights = [4]f32{ (1 - y.share) * (1 - x.share), (1 - y.share) * x.share, y.share * (1 - x.share), y.share * x.share };
            for (0..4) |channel| {
                var sum: f32 = 0;
                for (corners, weights) |corner, weight| sum += weight * @as(f32, @floatFromInt(source.rgba[corner * 4 + channel]));
                out[(row * width + column) * 4 + channel] = @intFromFloat(@round(sum));
            }
        }
    }
    return out;
}

/// The two source pixels one destination pixel lies between.
const Span = struct {
    low: usize,
    high: usize,
    share: f32,

    fn of(index: usize, count: u32, source: u32) Span {
        const at = (@as(f32, @floatFromInt(index)) + 0.5) * @as(f32, @floatFromInt(source)) / @as(f32, @floatFromInt(count)) - 0.5;
        const floor = @floor(at);
        const low: i64 = @intFromFloat(floor);
        return .{ .low = @intCast(@mod(low, source)), .high = @intCast(@mod(low + 1, source)), .share = at - floor };
    }
};

test "gltf_material: a material's layer maps become two arrays, each picture once and all one size" {
    const testing = std.testing;
    const Held = struct {
        small: [4]u8 = .{ 10, 20, 30, 40 },
        big: [16]u8 = .{ 0, 0, 0, 255, 200, 0, 0, 255, 0, 200, 0, 255, 200, 200, 0, 255 },

        fn picture(ctx: *anyopaque, index: u32) ?mip_chain.Level {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            return switch (index) {
                0 => .{ .width = 1, .height = 1, .rgba = &self.small },
                1 => .{ .width = 2, .height = 2, .rgba = &self.big },
                else => null,
            };
        }
    };
    var held = Held{};
    const pictures = Pictures{ .ctx = &held, .pictureFn = Held.picture };
    var material = gltf.Material{};
    try testing.expectEqual(@as(?LayerMaps, null), try LayerMaps.build(testing.allocator, &material, pictures, true));

    material.images.set(.clearcoat, 0);
    material.images.set(.clearcoat_roughness, 0);
    material.images.set(.thickness, 1);
    material.images.set(.sheen_color, 0);
    // One the file holds no picture for leaves its map out.
    material.images.set(.transmission, 7);
    var maps = (try LayerMaps.build(testing.allocator, &material, pictures, true)).?;
    defer maps.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 1), maps.colors.len);
    try testing.expectEqual(@as(usize, 2), maps.numbers.len);
    try testing.expectEqual(maps.layer.get(.clearcoat).?, maps.layer.get(.clearcoat_roughness).?);
    try testing.expect(maps.layer.get(.thickness).? != maps.layer.get(.clearcoat).?);
    try testing.expectEqual(@as(?u4, null), maps.layer.get(.transmission));
    const coat = maps.numbers[maps.layer.get(.clearcoat).?];
    try testing.expectEqual(@as(u32, 2), coat.width());
    for (0..4) |pixel| try testing.expectEqualSlices(u8, &held.small, coat.levels()[0].rgba[pixel * 4 ..][0..4]);
    // A picture at another size is blended, its edges into each other.
    const wide = try stretched(testing.allocator, .{ .width = 2, .height = 2, .rgba = &held.big }, 4, 2);
    defer testing.allocator.free(wide);
    try testing.expectEqualSlices(u8, &.{ 50, 0, 0, 255, 50, 0, 0, 255, 150, 0, 0, 255, 150, 0, 0, 255 }, wide[0..16]);
    const steady_memory = @import("../util/steady_memory.zig");
    try testing.checkAllAllocationFailures(steady_memory.allocator, struct {
        fn run(allocator: Allocator, worn: *const gltf.Material, from: Pictures) !void {
            var built = (try LayerMaps.build(allocator, worn, from, false)).?;
            built.deinit(allocator);
        }
    }.run, .{ &material, pictures });
}
